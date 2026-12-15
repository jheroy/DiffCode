import CryptoKit
import Foundation

// MARK: - Errors & Models

/// Errors thrown while collecting changes, generating an AI code review report, or writing it to disk.
enum AIReviewError: Error, LocalizedError, Equatable, Sendable {
    case unavailableInAppStore
    case noChangesToReview
    case emptyResponse
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailableInAppStore:
            return L("AI code review is unavailable in the Mac App Store edition.",
                     "Mac App Store 版本不支持 AI 代码审查。")
        case .noChangesToReview:
            return L("There are no changes to review.",
                     "当前没有可审查的变更。")
        case .emptyResponse:
            return L("AI returned an empty code review report.",
                     "AI 返回的代码审查报告为空。")
        case .writeFailed(let detail):
            return L("Failed to save review report: \(detail)",
                     "保存代码审查报告失败：\(detail)")
        }
    }
}

/// Configurable prompt preset used when invoking AI Code Review.
struct AIReviewPromptPreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var prompt: String
    var isBuiltInDefault: Bool
    /// When `true` and reviewing a live DiffCode session's changes, the review session enables `dif` CLI control,
    /// sends actionable issues back to the source session to fix, and re-verifies once fixes complete.
    var autoFixInSourceSession: Bool

    init(
        id: UUID = UUID(),
        name: String,
        prompt: String,
        isBuiltInDefault: Bool = false,
        autoFixInSourceSession: Bool = false
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.isBuiltInDefault = isBuiltInDefault
        self.autoFixInSourceSession = isBuiltInDefault ? false : autoFixInSourceSession
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, prompt, isBuiltInDefault, autoFixInSourceSession
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        prompt = try c.decode(String.self, forKey: .prompt)
        isBuiltInDefault = try c.decodeIfPresent(Bool.self, forKey: .isBuiltInDefault) ?? false
        let rawAutoFix = try c.decodeIfPresent(Bool.self, forKey: .autoFixInSourceSession) ?? false
        autoFixInSourceSession = isBuiltInDefault ? false : rawAutoFix
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Untitled Prompt", "未命名提示词") : trimmed
    }
}

/// Source-session metadata & optional closed-loop fix-and-reverify capability passed into session-scoped AI reviews.
struct AIReviewSourceSessionContext: Equatable, Sendable {
    var reference: SessionReference
    var reviewThreadID: UUID?
    var autoFixInSourceSession: Bool
    var canUseDifCLI: Bool
    var effectiveRuntimeMode: RuntimeMode
    var isFollowUpReview: Bool

    init(
        reference: SessionReference,
        reviewThreadID: UUID? = nil,
        autoFixInSourceSession: Bool = false,
        canUseDifCLI: Bool = false,
        effectiveRuntimeMode: RuntimeMode = .readOnly,
        isFollowUpReview: Bool = false
    ) {
        self.reference = reference
        self.reviewThreadID = reviewThreadID
        self.autoFixInSourceSession = autoFixInSourceSession
        self.canUseDifCLI = canUseDifCLI
        self.effectiveRuntimeMode = effectiveRuntimeMode
        self.isFollowUpReview = isFollowUpReview
    }
}

/// Resolved execution modes for a session-scoped AI review thread.
struct SessionReviewExecutionPlan: Equatable, Sendable {
    var cliControlMode: CLIControlMode
    var runtimeMode: RuntimeMode
    var autoFixEnabled: Bool

    static func resolve(
        sourceThreadRuntimeMode: RuntimeMode?,
        configuredReviewRuntimeMode: RuntimeMode,
        presetAutoFix: Bool,
        isDifCLISkillDisabled: Bool,
        supportsLocalShellCLI: Bool = true,
        isAppStore: Bool = AppEnvironment.isAppStore
    ) -> SessionReviewExecutionPlan {
        guard presetAutoFix,
              supportsLocalShellCLI,
              !isDifCLISkillDisabled,
              !isAppStore,
              sourceThreadRuntimeMode != nil else {
            return SessionReviewExecutionPlan(
                cliControlMode: .off,
                runtimeMode: configuredReviewRuntimeMode,
                autoFixEnabled: false
            )
        }
        guard configuredReviewRuntimeMode != .disabled else {
            return SessionReviewExecutionPlan(
                cliControlMode: .off,
                runtimeMode: .disabled,
                autoFixEnabled: false
            )
        }
        let sourceMode = sourceThreadRuntimeMode ?? .approvalRequired
        let minModeForDifSend: RuntimeMode = sourceMode.allowsFileEdits ? sourceMode : .approvalRequired
        let effectiveRuntimeMode = configuredReviewRuntimeMode.exceeds(minModeForDifSend)
            ? configuredReviewRuntimeMode
            : minModeForDifSend
        return SessionReviewExecutionPlan(
            cliControlMode: .enabled,
            runtimeMode: effectiveRuntimeMode,
            autoFixEnabled: true
        )
    }
}

/// Pure eligibility and anti-loop rules for automatically triggering AI review after a coding session finishes.
enum AutoReviewTriggerPolicy {
    static let reviewSenderBanner = "[Message from another DiffCode code review session]"

    /// Extracts the UUID from `Sender Session ID: \`<UUID>\`` injected by `LocalCLIControlServer.handleSessionSend`.
    static func extractCrossSessionSenderID(from text: String?) -> UUID? {
        guard let text, !text.isEmpty else { return nil }
        let marker = "Sender Session ID: `"
        guard let startRange = text.range(of: marker) else { return nil }
        let afterMarker = text[startRange.upperBound...]
        guard let endQuote = afterMarker.firstIndex(of: "`") else { return nil }
        let rawUUID = String(afterMarker[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
        return UUID(uuidString: rawUUID)
    }

    /// Returns `true` when `turn` was dispatched by a `.review` session (e.g., asking the source session to fix bugs),
    /// preventing an auto-review loop while the review session is waiting to re-verify.
    static func isDispatchedByReviewSession(
        turn: AgentTurnRecord,
        senderThreadOrigin: AgentThreadOrigin? = nil
    ) -> Bool {
        if senderThreadOrigin == .review {
            return true
        }
        if let fullPrompt = turn.fullPrompt, fullPrompt.contains(reviewSenderBanner) {
            return true
        }
        if turn.userMessage.contains(reviewSenderBanner) {
            return true
        }
        return false
    }

    /// Resolves the latest valid reviewed turn index in `turns` by checking both in-memory and persisted
    /// watermarks, ignoring any dangling/stale turn IDs (e.g. after rollback/rewind) and taking the later index.
    static func resolvedLastReviewedTurnIndex(
        in turns: [AgentTurnRecord],
        inMemoryLastReviewedTurnID: UUID?,
        persistedLastReviewedTurnID: UUID?
    ) -> Int? {
        let inMemoryIdx = inMemoryLastReviewedTurnID.flatMap { id in
            turns.lastIndex(where: { $0.id == id })
        }
        let persistedIdx = persistedLastReviewedTurnID.flatMap { id in
            turns.lastIndex(where: { $0.id == id })
        }
        switch (inMemoryIdx, persistedIdx) {
        case let (a?, b?):
            return max(a, b)
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    /// Evaluates whether `thread` should automatically trigger a changed-files review after `finishedTurn` completes.
    /// Returns the merged session changed files when eligible, or `nil` when auto-review should be skipped.
    static func eligibleChangedFiles(
        for thread: AgentThreadRecord,
        finishedTurn: AgentTurnRecord,
        lastReviewedTurnID: UUID?,
        lastCompletedReviewStartedAt: Date? = nil,
        hasActiveReviewForThread: Bool,
        senderThreadOrigin: AgentThreadOrigin? = nil,
        isAppStore: Bool = AppEnvironment.isAppStore
    ) -> [TurnChangedFile]? {
        guard !isAppStore else { return nil }
        guard thread.autoReviewOnFinish else { return nil }
        guard thread.supportsAutoReviewOnFinish else { return nil }
        guard !thread.isRunning, thread.queuedMessages.isEmpty else { return nil }
        guard finishedTurn.status == .completed else { return nil }
        guard !hasActiveReviewForThread else { return nil }
        guard !isDispatchedByReviewSession(turn: finishedTurn, senderThreadOrigin: senderThreadOrigin) else {
            return nil
        }

        let unreviewedTurns: [AgentTurnRecord]
        if let lastIdx = resolvedLastReviewedTurnIndex(
            in: thread.turns,
            inMemoryLastReviewedTurnID: lastReviewedTurnID,
            persistedLastReviewedTurnID: thread.lastReviewedTurnID
        ) {
            // Exact turn watermark is present: trust it directly and NEVER overlay `lastCompletedReviewStartedAt`,
            // so manual follow-up Q&A turns in the review session cannot swallow unreviewed edits in the source thread.
            let nextIdx = thread.turns.index(after: lastIdx)
            unreviewedTurns = nextIdx < thread.turns.endIndex ? Array(thread.turns[nextIdx...]) : []
        } else {
            // Legacy fallback when no valid persisted/in-memory watermark exists:
            // exclude historical turns that finished before a completed review started.
            unreviewedTurns = thread.turns.filter { turn in
                if let lastCompletedReviewStartedAt {
                    let turnCompletedAt = turn.finishedAt ?? turn.startedAt
                    if turnCompletedAt <= lastCompletedReviewStartedAt {
                        return false
                    }
                }
                return true
            }
        }

        let hasNewFileChanges = unreviewedTurns.contains {
            !$0.changedFiles.isEmpty && !isDispatchedByReviewSession(turn: $0)
        }
        guard hasNewFileChanges else { return nil }

        let merged = TurnChangedFile.mergeOrdered(thread.turns.flatMap(\.changedFiles))
        return merged.isEmpty ? nil : merged
    }

    /// Returns `true` when a thread has auto-review enabled and should hold its turn-completion notification
    /// until auto-review eligibility is evaluated (and if triggered, until the entire review workflow finishes).
    static func shouldDeferCompletionNotification(
        for thread: AgentThreadRecord?,
        isAppStore: Bool = AppEnvironment.isAppStore
    ) -> Bool {
        guard !isAppStore, let thread else { return false }
        guard thread.origin != .subagent else { return false }
        guard !thread.isArchived, !thread.isSettled else { return false }
        return thread.autoReviewOnFinish && thread.supportsAutoReviewOnFinish
    }

    /// Compacts a review report's Markdown into a concise single-line preview suitable for push/banner notifications.
    static func summarizeReviewMarkdownForNotification(_ markdown: String, maxLength: Int = 200) -> String {
        guard maxLength > 0 else { return "" }
        var inCodeFence = false
        var activeFenceChar: Character? = nil
        var activeFenceLength = 0
        var lines: [String] = []
        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = trimmed.first, first == "`" || first == "~" {
                let runLength = trimmed.prefix(while: { $0 == first }).count
                if runLength >= 3 {
                    if !inCodeFence {
                        inCodeFence = true
                        activeFenceChar = first
                        activeFenceLength = runLength
                    } else if activeFenceChar == first && runLength >= activeFenceLength {
                        let rest = trimmed.dropFirst(runLength).trimmingCharacters(in: .whitespacesAndNewlines)
                        if rest.isEmpty {
                            inCodeFence = false
                            activeFenceChar = nil
                            activeFenceLength = 0
                        }
                    }
                    continue
                }
            }
            if inCodeFence || trimmed.isEmpty {
                continue
            }
            let withoutHeading = trimmed.drop(while: { $0 == "#" || $0 == " " || $0 == ">" || $0 == "-" || $0 == "*" })
            let cleaned = String(withoutHeading).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                lines.append(cleaned)
            }
        }
        let collapsed = lines.joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxLength {
            return collapsed
        }
        let cutoff = max(1, maxLength - 1)
        return String(collapsed.prefix(cutoff)) + "…"
    }
}

/// Live repository HEAD/branch context supplied when reviewing changes.
struct AIReviewRepoContext: Equatable, Sendable {
    var branch: String?
    var headOID: String?

    init(branch: String? = nil, headOID: String? = nil) {
        self.branch = branch
        self.headOID = headOID
    }
}

/// Target scope for an AI code review generation pass.
enum AIReviewScope: Sendable {
    case workingTree(
        files: [FileChange],
        excludedLines: [String: Set<ChangeLine>],
        isInitial: Bool,
        isPartialSelection: Bool
    )
    case comparison(AIHunkGroupingSource.ComparisonSource, files: [FileChange])
    case commits(AIHunkGroupingSource.CommitsSource, files: [FileChange])
    case group(
        group: AIHunkGroup,
        allGroups: [AIHunkGroup],
        source: AIHunkGroupingSource,
        files: [FileChange],
        isInitial: Bool
    )
    case session(
        source: AIHunkGroupingSource,
        groups: [AIHunkGroup],
        files: [FileChange],
        isInitial: Bool
    )

    var displayTitle: String {
        switch self {
        case .workingTree(_, _, _, let isPartial):
            return isPartial
                ? L("Selected Working Tree Changes", "工作区已勾选变更")
                : L("Working Tree Changes", "工作区未提交变更")
        case .comparison(let comp, _):
            if comp.isStash {
                return L("Stash: \(comp.title)", "Stash：\(comp.title)")
            }
            if let headTitle = comp.headTitle {
                return "\(comp.title) → \(headTitle)"
            }
            return comp.forkPoint
                ? L("Since fork from \(comp.title) → Working Tree", "自与 \(comp.title) 分叉 → 工作区")
                : L("Compare \(comp.title) → Working Tree", "对比 \(comp.title) → 工作区")
        case .commits(let commits, _):
            return AIHunkGroupingSource.commits(commits).detailTitle
        case .group(let group, _, _, _, _):
            let trimmed = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L("AI Group", "AI 分组") : trimmed
        case .session(let source, _, _, _):
            return L("Group Session: \(source.detailTitle)", "分组集：\(source.detailTitle)")
        }
    }

    var filenameSlug: String {
        switch self {
        case .workingTree(_, _, _, let isPartial):
            return isPartial ? "working-tree-selected" : "working-tree"
        case .comparison(let comp, _):
            return comp.isStash ? "stash-\(comp.title)" : "compare-\(comp.title)"
        case .commits(let commits, _):
            if commits.commitHashes.count == 1, let sha = commits.commitHashes.first {
                return "commit-\(sha.prefix(7))"
            }
            return "commits-\(commits.commitHashes.count)"
        case .group(let group, _, _, _, _):
            return "group-\(group.name)"
        case .session(let source, _, _, _):
            return "session-\(source.tabTitle)"
        }
    }

    private struct ScopedCommitsInfo {
        let commits: AIHunkGroupingSource.CommitsSource
        let totalSelectedCount: Int
        let snapshotHeadHash: String?
    }

    private static func scopedCommitsInfo(
        for group: AIHunkGroup,
        source commits: AIHunkGroupingSource.CommitsSource,
        resolvedHashes: [String]? = nil
    ) -> ScopedCommitsInfo {
        let total = commits.commitHashes.count
        let groupPaths = Set(group.files.map(\.path))
        let filteredSteps = commits.fileSteps.filter { groupPaths.contains($0.key) }

        if let resolvedHashes {
            let allowed = Set(resolvedHashes)
            let filtered = commits.commitHashes.filter { allowed.contains($0) }
            if !filtered.isEmpty {
                let narrowed = filtered.count < total
                let singleSubject = filtered.count == 1 && !narrowed ? commits.primarySubject : nil
                let scoped = AIHunkGroupingSource.CommitsSource(
                    commitHashes: filtered,
                    oldestParentHash: commits.oldestParentHash,
                    isNonContiguous: narrowed ? (filtered.count > 1 ? commits.isNonContiguous : false) : commits.isNonContiguous,
                    primarySubject: singleSubject,
                    skippedMergeCount: narrowed ? 0 : commits.skippedMergeCount,
                    fileSteps: filteredSteps
                )
                return ScopedCommitsInfo(
                    commits: scoped,
                    totalSelectedCount: total,
                    snapshotHeadHash: narrowed ? commits.commitHashes.first : nil
                )
            }
        }

        if commits.isNonContiguous && !commits.fileSteps.isEmpty {
            var matchingHashes: Set<String> = []
            var matchedSteps: [FileCommitStep] = []
            for path in groupPaths {
                if let steps = commits.fileSteps[path] {
                    for step in steps {
                        matchingHashes.insert(step.hash)
                        matchedSteps.append(step)
                    }
                }
            }
            let filtered = commits.commitHashes.filter { matchingHashes.contains($0) }
            if !filtered.isEmpty {
                let narrowed = filtered.count < total
                if filtered.count == 1, let onlyHash = filtered.first {
                    let onlyParent = matchedSteps.first(where: { $0.hash == onlyHash })?.parent
                    let scoped = AIHunkGroupingSource.CommitsSource(
                        commitHashes: filtered,
                        oldestParentHash: onlyParent,
                        isNonContiguous: false,
                        primarySubject: narrowed ? nil : commits.primarySubject,
                        skippedMergeCount: 0,
                        fileSteps: filteredSteps
                    )
                    return ScopedCommitsInfo(
                        commits: scoped,
                        totalSelectedCount: total,
                        snapshotHeadHash: nil
                    )
                }
                let scoped = AIHunkGroupingSource.CommitsSource(
                    commitHashes: filtered,
                    oldestParentHash: nil,
                    isNonContiguous: true,
                    primarySubject: nil,
                    skippedMergeCount: narrowed ? 0 : commits.skippedMergeCount,
                    fileSteps: filteredSteps
                )
                return ScopedCommitsInfo(
                    commits: scoped,
                    totalSelectedCount: total,
                    snapshotHeadHash: nil
                )
            }
        }

        return ScopedCommitsInfo(commits: commits, totalSelectedCount: total, snapshotHeadHash: nil)
    }

    /// Returns the commit hashes that will actually be listed in the prompt context (up to 50),
    /// applying `.group` file-touch filtering when applicable.
    func commitHashesForContextDisplay(resolvedGroupCommitHashes: [String]? = nil) -> [String] {
        switch self {
        case .workingTree, .comparison:
            return []
        case .commits(let commits, _):
            return Array(commits.commitHashes.prefix(50))
        case .group(let group, _, .commits(let commits), _, _):
            let info = Self.scopedCommitsInfo(
                for: group,
                source: commits,
                resolvedHashes: resolvedGroupCommitHashes
            )
            return Array(info.commits.commitHashes.prefix(50))
        case .group:
            return []
        case .session(.commits(let commits), _, _, _):
            return Array(commits.commitHashes.prefix(50))
        case .session:
            return []
        }
    }

    var promptContextLines: [String] {
        promptContextLines()
    }

    func promptContextLines(
        repoContext: AIReviewRepoContext = .init(),
        isChinese: Bool = true,
        resolvedGroupCommitHashes: [String]? = nil,
        commitSubjects: [String: String] = [:]
    ) -> [String] {
        var lines: [String] = []
        let source: AIHunkGroupingSource
        let isInitialRepo: Bool
        var scopedCommits: ScopedCommitsInfo? = nil

        switch self {
        case .workingTree(let files, _, let isInitial, let isPartial):
            source = .workingTree
            isInitialRepo = isInitial
            if isChinese {
                lines.append(isPartial
                    ? "审查范围：工作区中已勾选准备提交的变更（共 \(files.count) 个文件）。"
                    : "审查范围：工作区全部未提交变更（共 \(files.count) 个文件）。")
            } else {
                lines.append(isPartial
                    ? "Review scope: selected working-tree changes staged for commit (\(files.count) file(s))."
                    : "Review scope: all uncommitted working-tree changes (\(files.count) file(s)).")
            }

        case .comparison(let comp, let files):
            source = .comparison(comp)
            isInitialRepo = false
            if isChinese {
                if comp.isStash {
                    lines.append("审查范围：Stash「\(comp.title)」（共 \(files.count) 个文件）。")
                } else if let headTitle = comp.headTitle {
                    lines.append("审查范围：分支/提交对比 \(comp.title) → \(headTitle)（共 \(files.count) 个文件）。")
                } else {
                    lines.append("审查范围：与 \(comp.title) 对比当前工作区（共 \(files.count) 个文件）。")
                }
            } else {
                if comp.isStash {
                    lines.append("Review scope: Stash \"\(comp.title)\" (\(files.count) file(s)).")
                } else if let headTitle = comp.headTitle {
                    lines.append("Review scope: branch/commit comparison \(comp.title) → \(headTitle) (\(files.count) file(s)).")
                } else {
                    lines.append("Review scope: compare \(comp.title) → working tree (\(files.count) file(s)).")
                }
            }

        case .commits(let commits, let files):
            source = .commits(commits)
            isInitialRepo = false
            if isChinese {
                lines.append("审查范围：历史提交 \(source.detailTitle)（共 \(files.count) 个文件）。")
            } else {
                lines.append("Review scope: commit history \(source.detailTitle) (\(files.count) file(s)).")
            }

        case .group(let group, _, let src, _, let isInitial):
            isInitialRepo = isInitial
            if case .commits(let commits) = src {
                let info = Self.scopedCommitsInfo(
                    for: group,
                    source: commits,
                    resolvedHashes: resolvedGroupCommitHashes
                )
                scopedCommits = info
                source = .commits(info.commits)
                if isChinese {
                    lines.append("审查范围：AI 逻辑分组「\(group.name)」")
                    if info.commits.commitHashes.count < info.totalSelectedCount {
                        lines.append("变更来源：本分组涉及 \(info.commits.commitHashes.count) 个提交（筛选自已选 \(info.totalSelectedCount) 个提交）")
                    } else {
                        lines.append("变更来源：\(source.detailTitle)")
                    }
                    let summary = group.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !summary.isEmpty {
                        lines.append("分组摘要：\(summary)")
                    }
                } else {
                    lines.append("Review scope: AI logical group \"\(group.name)\"")
                    if info.commits.commitHashes.count < info.totalSelectedCount {
                        lines.append("Change source: \(info.commits.commitHashes.count) commit(s) touching this group (filtered from \(info.totalSelectedCount) selected)")
                    } else {
                        lines.append("Change source: \(source.detailTitle)")
                    }
                    let summary = group.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !summary.isEmpty {
                        lines.append("Group summary: \(summary)")
                    }
                }
            } else {
                source = src
                if isChinese {
                    lines.append("审查范围：AI 逻辑分组「\(group.name)」")
                    lines.append("变更来源：\(src.detailTitle)")
                    let summary = group.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !summary.isEmpty {
                        lines.append("分组摘要：\(summary)")
                    }
                } else {
                    lines.append("Review scope: AI logical group \"\(group.name)\"")
                    lines.append("Change source: \(src.detailTitle)")
                    let summary = group.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !summary.isEmpty {
                        lines.append("Group summary: \(summary)")
                    }
                }
            }

        case .session(let src, let groups, _, let isInitial):
            source = src
            isInitialRepo = isInitial
            if isChinese {
                lines.append("审查范围：完整 AI 分组会话（\(src.detailTitle)，共 \(groups.count) 个逻辑分组）")
            } else {
                lines.append("Review scope: full AI grouping session (\(src.detailTitle), \(groups.count) logical group(s))")
            }
            for (index, group) in groups.prefix(12).enumerated() {
                let summary = group.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let brief = summary.isEmpty ? "" : " — \(summary)"
                lines.append("  \(index + 1). \(group.name)\(brief)")
            }
            if groups.count > 12 {
                lines.append(isChinese
                    ? "  ... 其余 \(groups.count - 12) 个分组"
                    : "  ... and \(groups.count - 12) more group(s)")
            }
        }

        lines.append(contentsOf: Self.gitRevisionContextLines(
            for: source,
            isInitial: isInitialRepo,
            repoContext: repoContext,
            isChinese: isChinese,
            totalSelectedCommitCount: scopedCommits?.totalSelectedCount,
            snapshotHeadHash: scopedCommits?.snapshotHeadHash,
            commitSubjects: commitSubjects
        ))
        return lines
    }

    /// Concise Git revision summary rendered in the Markdown report metadata header.
    func revisionSummary(
        repoContext: AIReviewRepoContext = .init(),
        resolvedGroupCommitHashes: [String]? = nil
    ) -> String? {
        switch self {
        case .workingTree(_, _, let isInitial, _):
            return Self.revisionSummary(for: .workingTree, isInitial: isInitial, repoContext: repoContext)
        case .comparison(let comp, _):
            return Self.revisionSummary(for: .comparison(comp), isInitial: false, repoContext: repoContext)
        case .commits(let commits, _):
            return Self.revisionSummary(for: .commits(commits), isInitial: false, repoContext: repoContext)
        case .group(let group, _, let source, _, let isInitial):
            if case .commits(let commits) = source {
                let info = Self.scopedCommitsInfo(
                    for: group,
                    source: commits,
                    resolvedHashes: resolvedGroupCommitHashes
                )
                return Self.revisionSummary(for: .commits(info.commits), isInitial: isInitial, repoContext: repoContext)
            }
            return Self.revisionSummary(for: source, isInitial: isInitial, repoContext: repoContext)
        case .session(let source, _, _, let isInitial):
            return Self.revisionSummary(for: source, isInitial: isInitial, repoContext: repoContext)
        }
    }

    private static func revisionSummary(
        for source: AIHunkGroupingSource,
        isInitial: Bool,
        repoContext: AIReviewRepoContext
    ) -> String? {
        switch source {
        case .workingTree:
            guard !isInitial, let head = repoContext.headOID, !head.isEmpty else { return nil }
            if let branch = repoContext.branch, !branch.isEmpty {
                return "\(branch) @ \(head.prefix(7))"
            }
            return "HEAD \(head.prefix(7))"

        case .comparison(let comp):
            if comp.isStash {
                if let head = comp.headHash, !head.isEmpty {
                    return "\(comp.baseHash.prefix(7))..\(head.prefix(7))"
                }
                return String(comp.baseHash.prefix(7))
            }
            if let headHash = comp.headHash, !headHash.isEmpty {
                return "\(comp.baseHash.prefix(7))..\(headHash.prefix(7))"
            }
            if let head = repoContext.headOID, !head.isEmpty {
                return "\(comp.baseHash.prefix(7)) → WT (\(head.prefix(7)))"
            }
            return "\(comp.baseHash.prefix(7)) → WT"

        case .commits(let commits):
            if commits.commitHashes.count == 1, let sha = commits.commitHashes.first {
                return String(sha.prefix(7))
            }
            if !commits.isNonContiguous,
               let newest = commits.commitHashes.first,
               let oldest = commits.commitHashes.last {
                return "\(oldest.prefix(7))..\(newest.prefix(7))"
            }
            guard !commits.commitHashes.isEmpty else { return nil }
            let preview = commits.commitHashes.prefix(3).map { String($0.prefix(7)) }.joined(separator: ", ")
            let suffix = commits.commitHashes.count > 3 ? ", …" : ""
            return "\(commits.commitHashes.count) commits (\(preview)\(suffix))"
        }
    }

    private static func gitRevisionContextLines(
        for source: AIHunkGroupingSource,
        isInitial: Bool,
        repoContext: AIReviewRepoContext,
        isChinese: Bool,
        totalSelectedCommitCount: Int? = nil,
        snapshotHeadHash: String? = nil,
        commitSubjects: [String: String] = [:]
    ) -> [String] {
        var lines: [String] = []
        let maxListedCommits = 50

        func appendCommitList(_ hashes: [String], labelZh: String, labelEn: String) {
            let total = hashes.count
            lines.append(isChinese ? labelZh : labelEn)
            for (idx, sha) in hashes.prefix(maxListedCommits).enumerated() {
                if let subject = commitSubjects[sha], !subject.isEmpty {
                    lines.append("  \(idx + 1). \(sha)  \(subject)")
                } else {
                    lines.append("  \(idx + 1). \(sha)")
                }
            }
            if total > maxListedCommits {
                lines.append(isChinese
                    ? "  ... 其余 \(total - maxListedCommits) 个提交省略"
                    : "  ... and \(total - maxListedCommits) more commit(s) omitted")
            }
        }

        switch source {
        case .workingTree:
            if isInitial {
                lines.append(isChinese
                    ? "Git 基线：初始仓库（尚无 HEAD 提交），当前仅包含工作区未提交文件。"
                    : "Git baseline: initial repository (no HEAD commit yet); changes exist only in the working tree.")
            } else {
                let branchDesc = repoContext.branch.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (isChinese ? "(分离头指针 detached HEAD)" : "(detached HEAD)")
                let headSHA = repoContext.headOID.flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
                if isChinese {
                    lines.append("当前分支：\(branchDesc)")
                    lines.append("当前 HEAD 提交号：\(headSHA)")
                    lines.append("查询提示：目标内容在磁盘工作区，可直接读取文件；基准版本可通过 `git show \(headSHA):<path>` 查询。")
                } else {
                    lines.append("Current branch: \(branchDesc)")
                    lines.append("Current HEAD commit SHA: \(headSHA)")
                    lines.append("Query hint: target changes are in the working tree on disk; inspect the base file with `git show \(headSHA):<path>`.")
                }
            }

        case .comparison(let comp):
            let distinctRef = (comp.targetRef != comp.title && comp.targetRef != comp.baseHash) ? comp.targetRef : nil
            if comp.isStash {
                if isChinese {
                    lines.append("Stash 名称：\(comp.title)")
                    lines.append("基准提交号（baseHash）：\(comp.baseHash)")
                    if let headHash = comp.headHash, !headHash.isEmpty {
                        lines.append("Stash 提交号（headHash）：\(headHash)")
                    }
                    if let untracked = comp.stashUntrackedHash, !untracked.isEmpty {
                        lines.append("Stash 未跟踪提交号（stashUntrackedHash）：\(untracked)")
                    }
                    let targetHint = comp.headHash ?? comp.baseHash
                    lines.append("查询提示：磁盘工作区与 Stash 快照可能不同；请用 `git show \(targetHint):<path>` 与 `git show \(comp.baseHash):<path>` 查询当时文件。")
                } else {
                    lines.append("Stash name: \(comp.title)")
                    lines.append("Base commit SHA (baseHash): \(comp.baseHash)")
                    if let headHash = comp.headHash, !headHash.isEmpty {
                        lines.append("Stash commit SHA (headHash): \(headHash)")
                    }
                    if let untracked = comp.stashUntrackedHash, !untracked.isEmpty {
                        lines.append("Stash untracked commit SHA (stashUntrackedHash): \(untracked)")
                    }
                    let targetHint = comp.headHash ?? comp.baseHash
                    lines.append("Query hint: working tree on disk may differ from the stash; query snapshots with `git show \(targetHint):<path>` and `git show \(comp.baseHash):<path>`.")
                }
            } else if let headHash = comp.headHash, !headHash.isEmpty {
                let refSuffix = distinctRef.map { " (ref: \($0))" } ?? ""
                let forkSuffix = comp.forkPoint ? (isChinese ? " [merge-base 分叉点]" : " [merge-base fork point]") : ""
                let headLabel = comp.headTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "(commit)"
                if isChinese {
                    lines.append("基准引用：\(comp.title)\(refSuffix)\(forkSuffix)")
                    lines.append("基准提交号（baseHash）：\(comp.baseHash)")
                    lines.append("目标引用：\(headLabel)")
                    lines.append("目标提交号（headHash）：\(headHash)")
                    lines.append("快照警告：当前磁盘工作区可能处于其他分支或提交；查询目标文件必须使用 `git show \(headHash):<path>`，查询基准文件使用 `git show \(comp.baseHash):<path>`。")
                } else {
                    lines.append("Base ref: \(comp.title)\(refSuffix)\(forkSuffix)")
                    lines.append("Base commit SHA (baseHash): \(comp.baseHash)")
                    lines.append("Target ref: \(headLabel)")
                    lines.append("Target commit SHA (headHash): \(headHash)")
                    lines.append("Snapshot warning: files on disk may belong to a different checkout; always inspect target files via `git show \(headHash):<path>` and base files via `git show \(comp.baseHash):<path>`.")
                }
            } else {
                let refSuffix = distinctRef.map { " (ref: \($0))" } ?? ""
                let forkSuffix = comp.forkPoint ? (isChinese ? " [merge-base 分叉点]" : " [merge-base fork point]") : ""
                let branchDesc = repoContext.branch.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (isChinese ? "(分离头指针 detached HEAD)" : "(detached HEAD)")
                let headSHA = repoContext.headOID.flatMap { $0.isEmpty ? nil : $0 }
                if isChinese {
                    lines.append("基准引用：\(comp.title)\(refSuffix)\(forkSuffix)")
                    lines.append("基准提交号（baseHash）：\(comp.baseHash)")
                    lines.append("目标范围：当前工作区（分支：\(branchDesc)" + (headSHA.map { "，HEAD 提交号：\($0)" } ?? "") + "）")
                    lines.append("查询提示：目标内容在磁盘工作区，基准历史版本请通过 `git show \(comp.baseHash):<path>` 查询。")
                } else {
                    lines.append("Base ref: \(comp.title)\(refSuffix)\(forkSuffix)")
                    lines.append("Base commit SHA (baseHash): \(comp.baseHash)")
                    lines.append("Target scope: current working tree (branch: \(branchDesc)" + (headSHA.map { ", HEAD SHA: \($0)" } ?? "") + ")")
                    lines.append("Query hint: target files live in the working tree on disk; inspect the base snapshot via `git show \(comp.baseHash):<path>`.")
                }
            }

        case .commits(let commits):
            let narrowedSuffixZh = (totalSelectedCommitCount.map { $0 > commits.commitHashes.count } ?? false)
                ? "（从已选 \(totalSelectedCommitCount!) 个提交中筛选出与本分组相关的提交）"
                : ""
            let narrowedSuffixEn = (totalSelectedCommitCount.map { $0 > commits.commitHashes.count } ?? false)
                ? " (filtered to commits touching this group from \(totalSelectedCommitCount!) selected)"
                : ""

            if commits.commitHashes.count == 1, let sha = commits.commitHashes.first {
                let parentDesc = commits.oldestParentHash.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (isChinese ? "(无父提交 / 根提交)" : "(no parent / root commit)")
                let resolvedSubject = commits.primarySubject.flatMap { $0.isEmpty ? nil : $0 } ?? commitSubjects[sha]
                let endpointSHA = snapshotHeadHash.flatMap { $0.isEmpty ? nil : $0 } ?? sha
                if isChinese {
                    lines.append("目标提交号（完整 SHA）：\(sha)\(narrowedSuffixZh)")
                    if let subject = resolvedSubject, !subject.isEmpty {
                        lines.append("提交标题：\(subject)")
                    }
                    if endpointSHA != sha {
                        lines.append("区间终点快照提交号：\(endpointSHA)")
                    }
                    lines.append("基准父提交号（parent SHA）：\(parentDesc)")
                    var hint = "快照警告：审查对象为历史提交，磁盘工作区可能已变更；请使用 `git show \(endpointSHA)` 或 `git show \(endpointSHA):<path>` 查询目标版本"
                    if let parent = commits.oldestParentHash, !parent.isEmpty {
                        hint += "，使用 `git show \(parent):<path>` 查询修改前版本。"
                    } else {
                        hint += "。"
                    }
                    lines.append(hint)
                } else {
                    lines.append("Target commit SHA: \(sha)\(narrowedSuffixEn)")
                    if let subject = resolvedSubject, !subject.isEmpty {
                        lines.append("Commit subject: \(subject)")
                    }
                    if endpointSHA != sha {
                        lines.append("Range end snapshot SHA: \(endpointSHA)")
                    }
                    lines.append("Base parent commit SHA: \(parentDesc)")
                    var hint = "Snapshot warning: reviewing a historical commit whose files may differ from disk; inspect it via `git show \(endpointSHA)` or `git show \(endpointSHA):<path>`"
                    if let parent = commits.oldestParentHash, !parent.isEmpty {
                        hint += " and the parent via `git show \(parent):<path>`."
                    } else {
                        hint += "."
                    }
                    lines.append(hint)
                }
            } else if !commits.isNonContiguous {
                let newest = snapshotHeadHash.flatMap { $0.isEmpty ? nil : $0 } ?? commits.commitHashes.first ?? "(unknown)"
                let oldest = commits.commitHashes.last ?? newest
                let parentDesc = commits.oldestParentHash.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (isChinese ? "(无父提交 / 根提交)" : "(no parent / root commit)")
                let skipNote = commits.skippedMergeCount > 0
                    ? (isChinese ? "（已跳过 \(commits.skippedMergeCount) 个合并提交）" : " (\(commits.skippedMergeCount) merge commit(s) skipped)")
                    : ""
                if isChinese {
                    let headerPrefix = narrowedSuffixZh.isEmpty
                        ? "连续历史提交区间：共 \(commits.commitHashes.count) 个提交\(skipNote)"
                        : "本分组相关提交：共 \(commits.commitHashes.count) 个提交\(narrowedSuffixZh)\(skipNote)"
                    lines.append(headerPrefix)
                    lines.append("最新目标提交号（newest SHA）：\(newest)")
                    lines.append("最早涉及提交号（oldest SHA）：\(oldest)")
                    lines.append("区间基准父提交号（oldestParentHash）：\(parentDesc)")
                    appendCommitList(
                        commits.commitHashes,
                        labelZh: narrowedSuffixZh.isEmpty ? "完整提交列表（按最新 → 最早排列）：" : "本分组涉及提交列表（按最新 → 最早排列）：",
                        labelEn: narrowedSuffixEn.isEmpty ? "Full commit SHAs (newest → oldest):" : "Group commit SHAs (newest → oldest):"
                    )
                    if let parent = commits.oldestParentHash, !parent.isEmpty {
                        lines.append("快照警告：请使用 `git show \(newest):<path>` 查询区间终点文件、`git show \(parent):<path>` 查询区间起点前文件，或用 `git log --oneline \(parent)..\(newest)` 追溯提交明细。")
                    } else {
                        lines.append("快照警告：请使用 `git show \(newest):<path>` 查询区间终点文件，或用 `git show <sha>` 查看任意提交详情。")
                    }
                } else {
                    let headerPrefix = narrowedSuffixEn.isEmpty
                        ? "Contiguous historical commit range: \(commits.commitHashes.count) commit(s)\(skipNote)"
                        : "Group-relevant commits: \(commits.commitHashes.count) commit(s)\(narrowedSuffixEn)\(skipNote)"
                    lines.append(headerPrefix)
                    lines.append("Newest target commit SHA: \(newest)")
                    lines.append("Oldest touching commit SHA: \(oldest)")
                    lines.append("Range base parent SHA (oldestParentHash): \(parentDesc)")
                    appendCommitList(
                        commits.commitHashes,
                        labelZh: narrowedSuffixZh.isEmpty ? "完整提交列表（按最新 → 最早排列）：" : "本分组涉及提交列表（按最新 → 最早排列）：",
                        labelEn: narrowedSuffixEn.isEmpty ? "Full commit SHAs (newest → oldest):" : "Group commit SHAs (newest → oldest):"
                    )
                    if let parent = commits.oldestParentHash, !parent.isEmpty {
                        lines.append("Snapshot warning: inspect range end files via `git show \(newest):<path>`, base files via `git show \(parent):<path>`, or commit details via `git log --oneline \(parent)..\(newest)`.")
                    } else {
                        lines.append("Snapshot warning: inspect range end files via `git show \(newest):<path>` or individual commits via `git show <sha>`.")
                    }
                }
            } else {
                let skipNote = commits.skippedMergeCount > 0
                    ? (isChinese ? "（已跳过 \(commits.skippedMergeCount) 个合并提交）" : " (\(commits.skippedMergeCount) merge commit(s) skipped)")
                    : ""
                if isChinese {
                    lines.append("非连续多选历史提交：共 \(commits.commitHashes.count) 个提交\(narrowedSuffixZh)\(skipNote)")
                    appendCommitList(
                        commits.commitHashes,
                        labelZh: narrowedSuffixZh.isEmpty ? "已选完整提交列表（按最新 → 最早排列）：" : "本分组涉及提交列表（按最新 → 最早排列）：",
                        labelEn: narrowedSuffixEn.isEmpty ? "Selected commit SHAs (newest → oldest):" : "Group commit SHAs (newest → oldest):"
                    )
                    lines.append("查询提示：每个涉及文件的标题已标注其对应的 `[commits: <SHA>, ...]`；磁盘工作区可能与历史提交不同，请优先用 `git show <SHA>` 或 `git show <SHA>:<path>` 查询对应提交快照。")
                } else {
                    lines.append("Non-contiguous historical commit selection: \(commits.commitHashes.count) commit(s)\(narrowedSuffixEn)\(skipNote)")
                    appendCommitList(
                        commits.commitHashes,
                        labelZh: narrowedSuffixZh.isEmpty ? "已选完整提交列表（按最新 → 最早排列）：" : "本分组涉及提交列表（按最新 → 最早排列）：",
                        labelEn: narrowedSuffixEn.isEmpty ? "Selected commit SHAs (newest → oldest):" : "Group commit SHAs (newest → oldest):"
                    )
                    lines.append("Query hint: each file header below lists `[commits: <SHA>, ...]`; always use `git show <SHA>` or `git show <SHA>:<path>` rather than assuming disk matches historical snapshots.")
                }
            }
        }

        return lines
    }
}

/// Collected diff section for one changed file ready for review prompt assembly.
struct AIReviewDiffFile: Equatable, Sendable {
    let path: String
    let oldPath: String?
    let kind: FileChange.Kind
    let summaryLine: String
    let header: String
    let body: String
    let hunkCount: Int
    /// First 1-based line number suitable for linking in `diffcode://` (nil for deleted/binary/metadata changes).
    let firstTargetLine: Int?
}

/// Collected context-rich diff payload across all files in an `AIReviewScope`.
struct AIReviewPayload: Equatable, Sendable {
    let title: String
    let scopeContextLines: [String]
    let files: [AIReviewDiffFile]
    let totalHunks: Int
    let revisionSummary: String?

    init(
        title: String,
        scopeContextLines: [String],
        files: [AIReviewDiffFile],
        totalHunks: Int,
        revisionSummary: String? = nil
    ) {
        self.title = title
        self.scopeContextLines = scopeContextLines
        self.files = files
        self.totalHunks = totalHunks
        self.revisionSummary = revisionSummary
    }

    var fileCount: Int { files.count }
    var firstFilePath: String? { files.first?.path }
    var firstTargetLine: Int? {
        files.first(where: { $0.firstTargetLine != nil })?.firstTargetLine
    }
}

/// Final generated Markdown review report saved to disk.
struct AIReviewResult: Equatable, Sendable {
    let markdown: String
    let fileURL: URL
    let provider: AgentProvider
    let model: String?
    let fileCount: Int
    let hunkCount: Int
    let generatedAt: Date
    let sessionID: String?
    let scopeTitle: String?
    let revisionSummary: String?
    let promptName: String?
    let changedFiles: [String]

    init(
        markdown: String,
        fileURL: URL,
        provider: AgentProvider,
        model: String?,
        fileCount: Int,
        hunkCount: Int,
        generatedAt: Date,
        sessionID: String? = nil,
        scopeTitle: String? = nil,
        revisionSummary: String? = nil,
        promptName: String? = nil,
        changedFiles: [String] = []
    ) {
        self.markdown = markdown
        self.fileURL = fileURL
        self.provider = provider
        self.model = model
        self.fileCount = fileCount
        self.hunkCount = hunkCount
        self.generatedAt = generatedAt
        self.sessionID = sessionID
        self.scopeTitle = scopeTitle
        self.revisionSummary = revisionSummary
        self.promptName = promptName
        self.changedFiles = changedFiles
    }
}

// MARK: - AI Code Reviewer

/// Collects context-rich diffs with explicit 1-based line numbers, invokes a local AI agent
/// to produce a thorough Markdown review (with conditional Mermaid diagrams & `diffcode://` magic links),
/// and saves the report to disk for opening in the user's default Markdown application.
enum AICodeReviewer {
    /// Context lines shown before and after each diff hunk.
    static let defaultContextLines = 3
    /// Maximum file size read into memory for line-level diff extraction (2 MB).
    static let defaultMaxInspectableFileBytes = 2 * 1024 * 1024
    /// Total diff body budget inside the review prompt (128 KB).
    static let defaultMaxDiffBytes = 128 * 1024
    /// Maximum characters retained per individual diff line in the prompt.
    static let defaultMaxLineCharacters = 280
    /// Default per-activity idle timeout (seconds) for AI code review generation.
    static let defaultTimeout: TimeInterval = 600
    /// Maximum number of generated Markdown reports retained per repository directory.
    static let defaultMaxRetainedFiles = 50

    // MARK: - Context-Rich Diff Collection

    /// Collects context-rich unified diffs with explicit `[L<line>]` 1-based line numbers for `scope`.
    static func collectDiff(
        repoRoot: URL,
        scope: AIReviewScope,
        repoContext: AIReviewRepoContext? = nil,
        isChinese: Bool = true,
        contextLines: Int = defaultContextLines,
        maxInspectableFileBytes: Int = defaultMaxInspectableFileBytes
    ) async throws -> AIReviewPayload {
        try Task.checkCancellation()

        var resolvedContext = repoContext ?? AIReviewRepoContext()
        let involvesWorkingTree: Bool
        switch scope {
        case .workingTree(_, _, let isInitial, _):
            involvesWorkingTree = !isInitial
        case .comparison(let comp, _):
            involvesWorkingTree = comp.headHash == nil && !comp.isStash
        case .commits:
            involvesWorkingTree = false
        case .group(_, _, let source, _, let isInitial),
             .session(let source, _, _, let isInitial):
            switch source {
            case .workingTree:
                involvesWorkingTree = !isInitial
            case .comparison(let comp):
                involvesWorkingTree = comp.headHash == nil && !comp.isStash
            case .commits:
                involvesWorkingTree = false
            }
        }
        if involvesWorkingTree && (resolvedContext.headOID?.isEmpty ?? true) {
            resolvedContext.headOID = await Git.resolveCommit("HEAD", in: repoRoot)
        }

        let entries: [(change: FileChange, filter: GroupHunkFilter?, excluded: Set<ChangeLine>, source: AIHunkGroupingSource, isInitial: Bool)]
        switch scope {
        case .workingTree(let files, let excludedLines, let isInitial, _):
            entries = files.map { change in
                (change, nil, excludedLines[change.path] ?? [], .workingTree, isInitial)
            }

        case .comparison(let comp, let files):
            let source = AIHunkGroupingSource.comparison(comp)
            entries = files.map { change in
                (change, nil, [], source, false)
            }

        case .commits(let commits, let files):
            let source = AIHunkGroupingSource.commits(commits)
            entries = files.map { change in
                (change, nil, [], source, false)
            }

        case .group(let group, let allGroups, let source, let files, let isInitial):
            let changesByPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            var orderedPaths: [String] = []
            var filtersByPath: [String: GroupHunkFilter] = [:]
            for file in group.files {
                let fileFilter = file.hunkFilter(groupID: group.id, in: allGroups)
                if let existing = filtersByPath[file.path] {
                    filtersByPath[file.path] = existing.merged(with: fileFilter)
                } else {
                    orderedPaths.append(file.path)
                    filtersByPath[file.path] = fileFilter
                }
            }
            entries = orderedPaths.compactMap { path in
                guard let filter = filtersByPath[path] else { return nil }
                if case .subset(let indices, _) = filter, indices.isEmpty {
                    return nil
                }
                let change: FileChange
                if let live = changesByPath[path] {
                    change = live
                } else if !source.isCommittable {
                    change = FileChange(path: path, oldPath: nil, kind: .modified, additions: nil, deletions: nil)
                } else {
                    return nil
                }
                return (change, filter, [], source, isInitial)
            }

        case .session(let source, _, let files, let isInitial):
            entries = files.map { change in
                (change, nil, [], source, isInitial)
            }
        }

        guard !entries.isEmpty else {
            throw AIReviewError.noChangesToReview
        }

        var buckets = [AIReviewDiffFile?](repeating: nil, count: entries.count)
        let maxConcurrency = 8

        try await withThrowingTaskGroup(of: (Int, AIReviewDiffFile?).self) { group in
            for (index, entry) in entries.enumerated() {
                if index >= maxConcurrency, let done = try await group.next() {
                    buckets[done.0] = done.1
                }
                try Task.checkCancellation()
                group.addTask {
                    try Task.checkCancellation()
                    let fileDiff = await buildReviewFileDiff(
                        for: entry.change,
                        source: entry.source,
                        isInitial: entry.isInitial,
                        groupFilter: entry.filter,
                        excludedLines: entry.excluded,
                        in: repoRoot,
                        contextLines: max(0, contextLines),
                        maxInspectableFileBytes: maxInspectableFileBytes
                    )
                    return (index, fileDiff)
                }
            }
            for try await done in group {
                buckets[done.0] = done.1
            }
        }

        let collected = buckets.compactMap { $0 }
        guard !collected.isEmpty else {
            throw AIReviewError.noChangesToReview
        }

        var resolvedGroupCommitHashes: [String]? = nil
        if case .group(let group, _, .commits(let commits), let files, _) = scope,
           !commits.isNonContiguous,
           commits.commitHashes.count > 1 {
            resolvedGroupCommitHashes = await filterContiguousCommits(
                for: group,
                source: commits,
                files: files,
                in: repoRoot
            )
        }
        let listedHashes = scope.commitHashesForContextDisplay(resolvedGroupCommitHashes: resolvedGroupCommitHashes)
        let commitSubjects = await fetchCommitSubjects(for: listedHashes, in: repoRoot)

        let totalHunks = collected.reduce(0) { $0 + $1.hunkCount }
        return AIReviewPayload(
            title: scope.displayTitle,
            scopeContextLines: scope.promptContextLines(
                repoContext: resolvedContext,
                isChinese: isChinese,
                resolvedGroupCommitHashes: resolvedGroupCommitHashes,
                commitSubjects: commitSubjects
            ),
            files: collected,
            totalHunks: totalHunks,
            revisionSummary: scope.revisionSummary(
                repoContext: resolvedContext,
                resolvedGroupCommitHashes: resolvedGroupCommitHashes
            )
        )
    }

    private static func filterContiguousCommits(
        for group: AIHunkGroup,
        source commits: AIHunkGroupingSource.CommitsSource,
        files: [FileChange],
        in repoRoot: URL
    ) async -> [String]? {
        let groupPaths = Set(group.files.map(\.path))
        guard !groupPaths.isEmpty, let newest = commits.commitHashes.first else {
            return nil
        }
        var pathSet = groupPaths
        for file in files where groupPaths.contains(file.path) {
            if let oldPath = file.oldPath, !oldPath.isEmpty {
                pathSet.insert(oldPath)
            }
        }
        let sortedPaths = pathSet.sorted()
        let allowed = Set(commits.commitHashes)
        let rangeSpec = commits.oldestParentHash.flatMap { $0.isEmpty ? nil : "\($0)..\(newest)" } ?? newest

        func runFilteredLog(excludeMerges: Bool) async -> [String] {
            var args = ["log", "--format=%H"]
            if excludeMerges {
                args.append("--no-merges")
            }
            args.append(rangeSpec)
            args.append("--")
            args.append(contentsOf: sortedPaths)
            guard let data = try? await Git.run(args, in: repoRoot) else {
                return []
            }
            let matched = Set(
                String(decoding: data, as: UTF8.self)
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            return commits.commitHashes.filter { allowed.contains($0) && matched.contains($0) }
        }

        let nonMergeFiltered = await runFilteredLog(excludeMerges: true)
        if !nonMergeFiltered.isEmpty {
            return nonMergeFiltered
        }
        let allFiltered = await runFilteredLog(excludeMerges: false)
        return allFiltered.isEmpty ? nil : allFiltered
    }

    private static func fetchCommitSubjects(for hashes: [String], in repoRoot: URL) async -> [String: String] {
        guard !hashes.isEmpty else { return [:] }
        guard let data = try? await Git.run(
            ["log", "--no-walk=unsorted", "--format=%H%x09%s"] + hashes,
            in: repoRoot
        ) else {
            return [:]
        }
        var subjects: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let tabIdx = line.firstIndex(of: "\t") else { continue }
            let hash = String(line[..<tabIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = String(line[line.index(after: tabIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !hash.isEmpty && !subject.isEmpty {
                subjects[hash] = subject
            }
        }
        return subjects
    }

    private enum LoadedSides {
        case bytes(old: Data?, new: Data?)
        case fallback(note: String)
    }

    private static func loadSides(
        for change: FileChange,
        source: AIHunkGroupingSource,
        isInitial: Bool,
        in repoRoot: URL,
        maxInspectableFileBytes: Int
    ) async -> LoadedSides {
        if change.isSubmodule {
            return .fallback(note: "[submodule]")
        }

        var oldData: Data?
        var newData: Data?

        switch source {
        case .workingTree:
            let wantOld = !isInitial && change.kind != .added && change.kind != .untracked
            let wantNew = change.kind != .deleted
            if wantOld {
                oldData = await Git.blob(rev: "HEAD", path: change.oldPath ?? change.path, in: repoRoot)
            }
            if wantNew {
                switch readWorkingTreeBytes(for: change, in: repoRoot, maxInspectableFileBytes: maxInspectableFileBytes) {
                case .data(let data): newData = data
                case .fallback(let note): return .fallback(note: note)
                }
            }

        case .comparison(let comp):
            if comp.isStash && change.kind == .untracked {
                if let untrackedRev = comp.stashUntrackedHash {
                    newData = await Git.blob(rev: untrackedRev, path: change.path, in: repoRoot)
                }
            } else {
                let wantOld = change.kind != .added && change.kind != .untracked
                let wantNew = change.kind != .deleted
                if wantOld {
                    oldData = await Git.blob(rev: comp.baseHash, path: change.oldPath ?? change.path, in: repoRoot)
                }
                if wantNew {
                    if let headHash = comp.headHash {
                        newData = await Git.blob(rev: headHash, path: change.path, in: repoRoot)
                    } else {
                        switch readWorkingTreeBytes(for: change, in: repoRoot, maxInspectableFileBytes: maxInspectableFileBytes) {
                        case .data(let data): newData = data
                        case .fallback(let note): return .fallback(note: note)
                        }
                    }
                }
            }

        case .commits(let commits):
            if commits.isNonContiguous, let steps = commits.fileSteps[change.path], !steps.isEmpty {
                if steps.count == 1 {
                    let step = steps[0]
                    let wantOld = step.kind != .added && step.parent != nil
                    let wantNew = step.kind != .deleted
                    async let oldBlob: Data? = wantOld
                        ? Git.blob(rev: step.parent!, path: step.oldPath ?? step.path, in: repoRoot)
                        : nil
                    async let newBlob: Data? = wantNew
                        ? Git.blob(rev: step.hash, path: step.path, in: repoRoot)
                        : nil
                    oldData = await oldBlob
                    newData = await newBlob
                } else {
                    let resolution = await DiffLoader.resolveCommitSteps(steps, in: repoRoot)
                    oldData = resolution.oldData
                    newData = resolution.newData
                }
            } else if let headHash = commits.commitHashes.first {
                let wantOld = change.kind != .added && commits.oldestParentHash != nil
                let wantNew = change.kind != .deleted
                async let oldBlob: Data? = wantOld
                    ? Git.blob(rev: commits.oldestParentHash!, path: change.oldPath ?? change.path, in: repoRoot)
                    : nil
                async let newBlob: Data? = wantNew
                    ? Git.blob(rev: headHash, path: change.path, in: repoRoot)
                    : nil
                oldData = await oldBlob
                newData = await newBlob
            }
        }

        if let oldData, oldData.count > maxInspectableFileBytes {
            return .fallback(note: "[large old file: \(oldData.count.byteSizeString)]")
        }
        if let newData, newData.count > maxInspectableFileBytes {
            return .fallback(note: "[large file: \(newData.count.byteSizeString)]")
        }
        if (oldData.map(TextCodec.looksBinary) ?? false) || (newData.map(TextCodec.looksBinary) ?? false) {
            let size = newData?.count ?? oldData?.count ?? 0
            return .fallback(note: "[binary file: \(size.byteSizeString)]")
        }
        if oldData == nil && newData == nil {
            return .fallback(note: "[\(change.kind.rawValue) file]")
        }
        return .bytes(old: oldData, new: newData)
    }

    private enum WorktreeReadResult {
        case data(Data)
        case fallback(String)
    }

    private static func readWorkingTreeBytes(
        for change: FileChange,
        in repoRoot: URL,
        maxInspectableFileBytes: Int
    ) -> WorktreeReadResult {
        let url = repoRoot.appendingPathComponent(change.path)
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else {
            return .fallback("[\(change.kind.rawValue) file]")
        }
        let fileType = attrs[.type] as? FileAttributeType
        if fileType == .typeSymbolicLink {
            let dest = (try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? ""
            return .fallback("[symlink -> \(dest)]")
        }
        guard fileType == .typeRegular else {
            return .fallback("[\(change.kind.rawValue) file]")
        }
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if fileSize > maxInspectableFileBytes {
            return .fallback("[large file: \(fileSize.byteSizeString)]")
        }
        guard let data = try? Data(contentsOf: url) else {
            return .fallback("[\(change.kind.rawValue) file]")
        }
        return .data(data)
    }

    private struct FilteredHunk {
        let leftStart: Int
        let leftCount: Int
        let rightStart: Int
        let rightCount: Int
        let removedIndices: [Int]
        let addedIndices: [Int]
    }

    private static func buildReviewFileDiff(
        for change: FileChange,
        source: AIHunkGroupingSource,
        isInitial: Bool,
        groupFilter: GroupHunkFilter?,
        excludedLines: Set<ChangeLine>,
        in repoRoot: URL,
        contextLines: Int,
        maxInspectableFileBytes: Int
    ) async -> AIReviewDiffFile? {
        let sides = await loadSides(
            for: change,
            source: source,
            isInitial: isInitial,
            in: repoRoot,
            maxInspectableFileBytes: maxInspectableFileBytes
        )

        let commitHashes: [String]
        if case .commits(let commits) = source,
           commits.isNonContiguous,
           let steps = commits.fileSteps[change.path],
           !steps.isEmpty {
            var seen: Set<String> = []
            commitHashes = steps.map(\.hash).filter { seen.insert($0).inserted }
        } else {
            commitHashes = []
        }

        let isPartialSelection = !excludedLines.isEmpty || (groupFilter != nil && groupFilter != .all)

        func makeFallback(_ note: String, hunkCount: Int = 1, firstTargetLine: Int? = nil) -> AIReviewDiffFile {
            let header = formatFileHeader(for: change, isPartial: isPartialSelection, commitHashes: commitHashes)
            return AIReviewDiffFile(
                path: change.path,
                oldPath: change.oldPath,
                kind: change.kind,
                summaryLine: formatSummaryLine(for: change, isPartial: isPartialSelection),
                header: header,
                body: note,
                hunkCount: hunkCount,
                firstTargetLine: firstTargetLine
            )
        }

        switch sides {
        case .fallback(let note):
            if let groupFilter, !groupFilter.includesSingleFallbackHunk {
                return nil
            }
            return makeFallback(note)

        case .bytes(let oldData, let newData):
            let oldLines = oldData.map { TextCodec.splitLines(TextCodec.decode($0)) } ?? []
            let newLines = newData.map { TextCodec.splitLines(TextCodec.decode($0)) } ?? []

            let rawHunks: [Hunk]
            if oldData == nil {
                if newLines.isEmpty {
                    if let groupFilter, !groupFilter.includesSingleFallbackHunk { return nil }
                    return makeFallback("@@ -0,0 +0,0 @@ (empty new file)", firstTargetLine: 1)
                }
                rawHunks = [Hunk(leftStart: 0, leftCount: 0, rightStart: 0, rightCount: newLines.count)]
            } else if newData == nil {
                if oldLines.isEmpty {
                    if let groupFilter, !groupFilter.includesSingleFallbackHunk { return nil }
                    return makeFallback("@@ -0,0 +0,0 @@ (empty deleted file)")
                }
                rawHunks = [Hunk(leftStart: 0, leftCount: oldLines.count, rightStart: 0, rightCount: 0)]
            } else {
                guard let computed = await DiffLoader.computeHunks(old: oldData, new: newData, ignoreWhitespace: false) else {
                    if let groupFilter, !groupFilter.includesSingleFallbackHunk { return nil }
                    return makeFallback("[binary or undiffable file]")
                }
                if computed.isEmpty {
                    if let groupFilter, !groupFilter.includesSingleFallbackHunk { return nil }
                    let note = (change.kind == .renamed && change.oldPath != nil)
                        ? "[renamed from \(change.oldPath!)]"
                        : "[file mode or metadata change]"
                    return makeFallback(note, firstTargetLine: newLines.isEmpty ? nil : 1)
                }
                rawHunks = computed
            }

            let includedRawIndices: Set<Int>
            if let groupFilter {
                includedRawIndices = groupFilter.resolved(for: rawHunks).includedRawIndices
            } else {
                includedRawIndices = Set(rawHunks.indices)
            }

            let relocatedExcluded = excludedLines.isEmpty
                ? Set<ChangeLine>()
                : WorkingTree.relocate(excludedLines, old: oldLines, new: newLines, hunks: rawHunks).lines

            var filteredHunks: [FilteredHunk] = []
            filteredHunks.reserveCapacity(includedRawIndices.count)
            for idx in rawHunks.indices where includedRawIndices.contains(idx) {
                let hunk = rawHunks[idx]
                let oldEnd = min(oldLines.count, hunk.leftStart + hunk.leftCount)
                let newEnd = min(newLines.count, hunk.rightStart + hunk.rightCount)
                let keptRemoved: [Int]
                let keptAdded: [Int]
                if relocatedExcluded.isEmpty {
                    keptRemoved = hunk.leftStart < oldEnd ? Array(hunk.leftStart..<oldEnd) : []
                    keptAdded = hunk.rightStart < newEnd ? Array(hunk.rightStart..<newEnd) : []
                } else {
                    keptRemoved = hunk.leftStart < oldEnd
                        ? (hunk.leftStart..<oldEnd).filter {
                            !relocatedExcluded.contains(ChangeLine(removed: true, line: $0, text: oldLines[$0]))
                        }
                        : []
                    keptAdded = hunk.rightStart < newEnd
                        ? (hunk.rightStart..<newEnd).filter {
                            !relocatedExcluded.contains(ChangeLine(removed: false, line: $0, text: newLines[$0]))
                        }
                        : []
                }
                guard !keptRemoved.isEmpty || !keptAdded.isEmpty else { continue }
                filteredHunks.append(FilteredHunk(
                    leftStart: hunk.leftStart,
                    leftCount: hunk.leftCount,
                    rightStart: hunk.rightStart,
                    rightCount: hunk.rightCount,
                    removedIndices: keptRemoved,
                    addedIndices: keptAdded
                ))
            }

            guard !filteredHunks.isEmpty else { return nil }

            let isPartial = !relocatedExcluded.isEmpty || filteredHunks.count < rawHunks.count
            let header = formatFileHeader(for: change, isPartial: isPartial, commitHashes: commitHashes)
            let body = formatContextHunks(
                filteredHunks,
                oldLines: oldLines,
                newLines: newLines,
                contextLines: contextLines
            )

            let firstLine: Int? = {
                guard newData != nil, !newLines.isEmpty else { return nil }
                if let firstAdded = filteredHunks.first(where: { !$0.addedIndices.isEmpty })?.addedIndices.first {
                    return firstAdded + 1
                }
                if let firstHunk = filteredHunks.first {
                    return min(newLines.count, max(1, firstHunk.rightStart + 1))
                }
                return nil
            }()

            return AIReviewDiffFile(
                path: change.path,
                oldPath: change.oldPath,
                kind: change.kind,
                summaryLine: formatSummaryLine(for: change, isPartial: isPartial),
                header: header,
                body: body,
                hunkCount: filteredHunks.count,
                firstTargetLine: firstLine
            )
        }
    }

    private static func formatFileHeader(
        for change: FileChange,
        isPartial: Bool,
        commitHashes: [String] = []
    ) -> String {
        var line = "### \(change.path) [\(change.kind.rawValue)]"
        if change.kind == .renamed, let oldPath = change.oldPath, oldPath != change.path {
            line += " (renamed from \(oldPath))"
        }
        var meta: [String] = []
        if let add = change.additions, let del = change.deletions {
            meta.append("+\(add) -\(del)")
        }
        if isPartial {
            meta.append("partial")
        }
        if !meta.isEmpty {
            line += " (\(meta.joined(separator: ", ")))"
        }
        if !commitHashes.isEmpty {
            line += " [commits: \(commitHashes.joined(separator: ", "))]"
        }
        return line
    }

    private static func formatSummaryLine(for change: FileChange, isPartial: Bool) -> String {
        var line = change.kind == .renamed && change.oldPath != nil
            ? "R \(change.oldPath!) -> \(change.path)"
            : "\(change.kind.letter) \(change.path)"
        var meta: [String] = []
        if let add = change.additions, let del = change.deletions {
            meta.append("+\(add) -\(del)")
        }
        if isPartial {
            meta.append("partial")
        }
        if !meta.isEmpty {
            line += " (\(meta.joined(separator: ", ")))"
        }
        return line
    }

    /// Formats `hunks` with `contextLines` of surrounding context and explicit 1-based line tags,
    /// coalescing overlapping or adjacent context windows cleanly.
    private static func formatContextHunks(
        _ hunks: [FilteredHunk],
        oldLines: [String],
        newLines: [String],
        contextLines: Int
    ) -> String {
        guard !hunks.isEmpty else { return "" }

        let useOldSideForContext = newLines.isEmpty && !oldLines.isEmpty
        var windows: [[FilteredHunk]] = []
        for hunk in hunks {
            if let lastGroup = windows.last, let prev = lastGroup.last {
                let overlaps: Bool
                if useOldSideForContext {
                    let prevEnd = min(oldLines.count, prev.leftStart + prev.leftCount + contextLines)
                    let nextStart = max(0, hunk.leftStart - contextLines)
                    overlaps = nextStart <= prevEnd
                } else {
                    let prevEnd = min(newLines.count, prev.rightStart + prev.rightCount + contextLines)
                    let nextStart = max(0, hunk.rightStart - contextLines)
                    overlaps = nextStart <= prevEnd
                }
                if overlaps {
                    windows[windows.count - 1].append(hunk)
                    continue
                }
            }
            windows.append([hunk])
        }

        var blocks: [String] = []
        blocks.reserveCapacity(windows.count)

        for window in windows {
            let first = window[0]
            let last = window[window.count - 1]
            var lines: [String] = []

            let leadStartNew = max(0, first.rightStart - contextLines)
            let leadEndNew = min(newLines.count, first.rightStart)
            let leadStartOld = max(0, first.leftStart - contextLines)
            let leadEndOld = min(oldLines.count, first.leftStart)

            let trailStartNew = min(newLines.count, last.rightStart + last.rightCount)
            let trailEndNew = min(newLines.count, trailStartNew + contextLines)
            let trailStartOld = min(oldLines.count, last.leftStart + last.leftCount)
            let trailEndOld = min(oldLines.count, trailStartOld + contextLines)

            let leadCount = useOldSideForContext ? max(0, leadEndOld - leadStartOld) : max(0, leadEndNew - leadStartNew)
            let trailCount = useOldSideForContext ? max(0, trailEndOld - trailStartOld) : max(0, trailEndNew - trailStartNew)

            var totalOldCount = leadCount + trailCount
            var totalNewCount = leadCount + trailCount
            for i in window.indices {
                totalOldCount += window[i].removedIndices.count
                totalNewCount += window[i].addedIndices.count
                if i + 1 < window.count {
                    let gapCount = useOldSideForContext
                        ? max(0, window[i + 1].leftStart - (window[i].leftStart + window[i].leftCount))
                        : max(0, window[i + 1].rightStart - (window[i].rightStart + window[i].rightCount))
                    totalOldCount += gapCount
                    totalNewCount += gapCount
                }
            }

            let dispOldStart = totalOldCount == 0
                ? max(0, first.leftStart - leadCount)
                : max(1, first.leftStart - leadCount + 1)
            let dispNewStart = totalNewCount == 0
                ? max(0, first.rightStart - leadCount)
                : max(1, first.rightStart - leadCount + 1)
            lines.append("@@ -\(dispOldStart),\(totalOldCount) +\(dispNewStart),\(totalNewCount) @@")

            if useOldSideForContext {
                for idx in leadStartOld..<leadEndOld {
                    lines.append("  [old L\(idx + 1)] \(clipLine(oldLines[idx]))")
                }
            } else {
                for idx in leadStartNew..<leadEndNew {
                    lines.append("  [L\(idx + 1)] \(clipLine(newLines[idx]))")
                }
            }

            for (i, hunk) in window.enumerated() {
                for idx in hunk.removedIndices {
                    lines.append("- [old L\(idx + 1)] \(clipLine(oldLines[idx]))")
                }
                for idx in hunk.addedIndices {
                    lines.append("+ [L\(idx + 1)] \(clipLine(newLines[idx]))")
                }
                if i + 1 < window.count {
                    let next = window[i + 1]
                    if useOldSideForContext {
                        let gapStart = min(oldLines.count, hunk.leftStart + hunk.leftCount)
                        let gapEnd = min(oldLines.count, next.leftStart)
                        if gapStart < gapEnd {
                            for idx in gapStart..<gapEnd {
                                lines.append("  [old L\(idx + 1)] \(clipLine(oldLines[idx]))")
                            }
                        }
                    } else {
                        let gapStart = min(newLines.count, hunk.rightStart + hunk.rightCount)
                        let gapEnd = min(newLines.count, next.rightStart)
                        if gapStart < gapEnd {
                            for idx in gapStart..<gapEnd {
                                lines.append("  [L\(idx + 1)] \(clipLine(newLines[idx]))")
                            }
                        }
                    }
                }
            }

            if useOldSideForContext {
                for idx in trailStartOld..<trailEndOld {
                    lines.append("  [old L\(idx + 1)] \(clipLine(oldLines[idx]))")
                }
            } else {
                for idx in trailStartNew..<trailEndNew {
                    lines.append("  [L\(idx + 1)] \(clipLine(newLines[idx]))")
                }
            }

            blocks.append(lines.joined(separator: "\n"))
        }

        return blocks.joined(separator: "\n")
    }

    private static func clipLine(_ line: String) -> String {
        guard line.count > defaultMaxLineCharacters else { return line }
        return String(line.prefix(defaultMaxLineCharacters)) + "…"
    }

    // MARK: - Prompt Construction

    /// Stable UUID identifying the built-in default code review prompt preset.
    static let defaultPromptPresetID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Built-in default prompt template for AI code reviews.
    /// Supports optional placeholders: `{{report_title}}`, `{{repo_root}}`, and `{{example_link}}`.
    static func defaultPromptTemplate(isChinese: Bool = true) -> String {
        if isChinese {
            return """
            你是一位资深架构师与代码审查专家。请针对下方提供的 Git 变更生成一份结构清晰、技术深入、可直接用于人工 Code Review 的 Markdown 审查报告。

            ## 严格规则
            1. **仅限只读按需查询**：分析变更时如需要查看调用方、类型定义或完整文件上下文，只允许以**只读方式**读取当前仓库内文件，或执行简单的只读 Git/检索命令（例如 `git show <提交号>:<相对路径>`、`git log`、`git grep`、`rg`、`git diff`），请勿使用写文件重定向、复杂循环脚本或切换分支命令，也不要自行把审查报告写入磁盘。
            2. **快照隔离原则**：如果“审查上下文与变更文件清单”提供了历史提交号、分支/提交对比或 Stash 提交号，当前磁盘工作区可能处于其他分支或版本；查询对应版本内容时**必须**使用上下文给出的提交号配合 `git show <提交号>:<相对路径>`，切勿直接假设磁盘文件就是目标快照。
            3. **纯粹输出正文**：直接输出完整的 Markdown 文档正文（以 `# 代码审查报告：...` 开头）；禁止在正文前输出“我先查看一下……”等过程旁白，也禁止把整份报告包在 ```markdown ... ``` 外层代码围栏中。
            4. **事实准确性**：如实总结变更，不得编造不存在的文件名、符号名或行号；行号请直接采用差异中标注的 `[L行号]`（删除行标注为 `[old L行号]`）或只读查询实际确认的真实行号。

            ## 文件定位链接规范（必须使用）
            本仓库根目录绝对路径为：`{{repo_root}}`
            报告中每次提及具体文件、函数位置、问题点或待审查位置时，**必须**生成标准可点击的文件链接，点击后可在 DiffCode 中直接跳转定位：
            - 格式：`[显示文本](file://<URL编码后的文件绝对路径>#L<1起始行号>)`（也兼容相对路径 `[显示文本](<相对路径>#L<1起始行号>)`）
            - 绝对路径拼接方式：`{{repo_root}}/<相对路径>`，空格或特殊字符需进行 URL 百分号编码。
            - 对于纯删除文件或无需定位到具体行号的整文件引用，可省略 `#L<行号>`：`[相对路径](file://<URL编码后的文件绝对路径>)`。
            - 正确示例：`{{example_link}}`

            ## 报告输出结构（按此结构输出）
            # 代码审查报告：{{report_title}}

            ## 1. 变更总览
            - 用简洁明确的语言说明本次变更的核心目的、整体改动内容以及影响范围。
            - 使用 Markdown 表格列出所有涉及的文件：`文件（带位置链接） | 变更类型 | 核心改动说明`。

            ## 2. 详细改动解析
            - 按模块或逻辑单元深入拆解每个改动做了什么、控制流/数据流/状态如何变化、关键实现细节与边界条件处理。
            - 关键函数、数据结构和核心变更行均附带文件定位链接。

            ## 3. 流程与交互图（按复杂度条件输出）
            - **触发条件**：如果本次变更属于复杂功能——即涉及 **3 个以上功能节点/分支步骤的状态流转**，或涉及 **跨服务器/跨服务/跨进程/客户端与服务端之间的数据流转**，则**必须**在本节给出清晰的 `mermaid` 流程图（`flowchart TD` / `flowchart LR`）或时序图（`sequenceDiagram`），准确体现节点、分支或跨端交互顺序。
            - **语法注意**：包含括号 `()`、方括号 `[]` 或特殊字符的 Mermaid 节点文本请使用双引号包裹（例如 `A["handle(request)"]`），避免使用原生 HTML 标签。
            - 如果本次变更较为简单（不超过 3 个功能节点且无跨服务/跨端数据流转），请**省略第 3 节**，不要强行画无意义的简单图。

            ## 4. 潜在问题与风险
            - 认真排查逻辑 Bug、并发与竞态、空值/边界条件、错误处理遗漏、性能退化、内存/资源泄漏、安全隐患或破坏性兼容问题。
            - 按严重程度分组（例如 `🔴 严重 / Bug`、`🟡 警告 / 风险`、`🔵 建议 / 优化`），每条必须包含：文件与行号定位链接、问题描述与触发条件、修复或改进建议。如果未发现明显缺陷，请明确说明并解释原因。

            ## 5. 人工审查重点关注
            - 以可勾选的清单（`- [ ] ...`）列出开发者人工 Review 时最需要重点核对的事项（核心不变量、异常分支、跨模块契约、持久化/兼容迁移、需要重点验证的测试场景），每条附带对应的文件行号链接。
            """
        } else {
            return """
            You are a senior software architect and code reviewer. Produce a thorough, actionable Markdown code review report for the Git changes provided below.

            ## Strict Rules
            1. **Read-Only Inspection Only**: When you need surrounding definitions, callers, or full file context, you MAY inspect repository files read-only or run simple read-only Git/search commands (such as `git show <sha>:<relative-path>`, `git log`, `git grep`, `rg`, `git diff`). NEVER modify, create, or delete repository files, use write redirections, run mutating shell/git commands, or write the review report to disk yourself.
            2. **Snapshot Accuracy**: When reviewing historical commits, branch/commit comparisons, or stashes, files on disk in the working tree may be at a different checkout. Always inspect those snapshots using the exact commit SHAs from the context section via `git show <target-sha>:<path>` / `git show <base-sha>:<path>`.
            3. **Clean Markdown Output**: Output the Markdown report directly (starting with `# Code Review: ...`). Do NOT prepend tool-use narration (e.g., "Let me check...") and do NOT wrap the entire response in an outer ```markdown ... ``` fence.
            4. **Be Strictly Factual**: Never invent file paths, symbol names, or line numbers. Use the explicit 1-based `[L<num>]` line numbers shown in the diff (`[old L<num>]` for deleted lines) or verified line numbers from read-only inspection.

            ## Standard File Link Specification (Required)
            The repository root path is: `{{repo_root}}`
            Whenever you reference a file, symbol, bug, or review checkpoint, you **MUST** emit a standard clickable file link so clicking it in DiffCode jumps directly to that file and line:
            - Format: `[display text](file://<percent-encoded-absolute-path>#L<1-based-line>)` (or `[display text](<relative-path>#L<1-based-line>)`)
            - Construct the absolute path as `{{repo_root}}/<relative-path>`, percent-encoding spaces and special characters in the path.
            - Omit `#L<line>` for deleted files or whole-file links: `[relative/path](file://<percent-encoded-absolute-path>)`.
            - Example: `{{example_link}}`

            ## Required Report Structure
            # Code Review: {{report_title}}

            ## 1. Summary of Changes
            - Explain clearly what changed, why, and the blast radius.
            - Include a Markdown table: `File (clickable link) | Kind | Summary`.

            ## 2. Detailed Change Breakdown
            - Explain what each module/file change does, how control flow, data flow, and state transitions change, and key implementation details, linking symbols/lines via standard `file://...#L<line>` links.

            ## 3. Flow / Sequence Diagram (Conditional)
            - **Required when complex**: If the changes implement complex logic involving **more than 3 functional nodes/branches** OR **data flow across servers, services, processes, or client-server boundaries**, you **MUST** include a valid `mermaid` flowchart (`flowchart TD` / `flowchart LR`) or sequence diagram (`sequenceDiagram`).
            - Quote Mermaid node labels containing `()` or `[]` (e.g. `A["handle(req)"]`), and avoid raw HTML tags inside labels.
            - If the change is simple (<= 3 functional nodes and single-component), omit Section 3 entirely.

            ## 4. Potential Issues & Risks
            - Identify bugs, concurrency/race conditions, edge cases, missing error handling, performance/memory regressions, security issues, or breaking compatibility changes.
            - Categorize by severity (`🔴 Critical / Bug`, `🟡 Warning / Risk`, `🔵 Suggestion`), each with a file/line link, root cause, and concrete fix recommendation.

            ## 5. Reviewer Focus Checklist
            - Provide an actionable `- [ ]` checklist of critical invariants, edge cases, compatibility concerns, and verification points the human reviewer should verify, each linked to its file and line.
            """
        }
    }

    /// Returns the built-in default preset ready for Settings initialization.
    static func defaultPromptPreset(isChinese: Bool = true) -> AIReviewPromptPreset {
        AIReviewPromptPreset(
            id: defaultPromptPresetID,
            name: isChinese ? "默认代码审查" : "Standard Review",
            prompt: defaultPromptTemplate(isChinese: isChinese),
            isBuiltInDefault: true
        )
    }

    /// Renders `template` (falling back to the built-in template when empty) by substituting placeholders
    /// and appending repository link reference info when the custom template omits `{{repo_root}}`.
    static func renderPromptInstructions(
        template: String?,
        payload: AIReviewPayload,
        repoRoot: URL,
        isChinese: Bool = true
    ) -> String {
        let canonicalRoot = repoRoot.standardizedFileURL.path
        let exampleRelPath = payload.firstFilePath ?? "Sources/App.swift"
        let exampleLine = payload.firstTargetLine ?? 42
        let exampleURLString = ExternalOpenParser.makeFileURL(
            fileURL: repoRoot.appendingPathComponent(exampleRelPath),
            line: exampleLine
        )?.absoluteString ?? "file:///path/to/file#L\(exampleLine)"
        let exampleLink = "[\(exampleRelPath):\(exampleLine)](\(exampleURLString))"

        let trimmed = template?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawTemplate = trimmed.isEmpty ? defaultPromptTemplate(isChinese: isChinese) : trimmed

        var rendered = rawTemplate
            .replacingOccurrences(of: "{{repo_root}}", with: canonicalRoot)
            .replacingOccurrences(of: "{{example_link}}", with: exampleLink)
            .replacingOccurrences(of: "{{report_title}}", with: payload.title)

        if !rendered.contains(canonicalRoot) {
            let linkReference: String
            if isChinese {
                linkReference = """
                ## 仓库路径与文件定位链接参考
                - 仓库根目录绝对路径：`\(canonicalRoot)`
                - 报告标题参考：`\(payload.title)`
                - 引用具体文件或行号时，请尽量使用可点击的 `file://` 链接，例如：`\(exampleLink)`（仅限只读分析，勿修改仓库文件，也不要自行写入报告文件到磁盘）。
                """
            } else {
                linkReference = """
                ## Repository Path & File Link Reference
                - Repository root path: `\(canonicalRoot)`
                - Review scope title: `\(payload.title)`
                - When referencing files or line numbers, emit clickable `file://` links such as `\(exampleLink)` (read-only inspection only; never mutate repository files or write report files to disk).
                """
            }
            rendered += "\n\n" + linkReference
        }
        return rendered
    }

    /// Renders the structured source-session metadata block and (when enabled) the closed-loop
    /// review -> send-to-source-for-fix -> re-verify instructions for session-scoped reviews.
    static func renderSourceSessionSection(
        _ context: AIReviewSourceSessionContext,
        isChinese: Bool = true
    ) -> String {
        let payload = (try? SharedJSONCodecs.iso8601PrettyNoSlashEncoder.encode([context.reference]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let sourceID = context.reference.id.uuidString
        let trimmedTitle = context.reference.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceTitle = trimmedTitle.isEmpty
            ? (isChinese ? "原会话" : "Source Session")
            : trimmedTitle

        var parts: [String] = []
        if context.isFollowUpReview {
            if isChinese {
                parts.append(
                    """
                    ## 后续修改继续审查说明
                    原 DiffCode 会话（会话 ID：`\(sourceID)`，标题：\(sourceTitle)）在上一轮审查结束后又进行了新一轮对话和代码修改。
                    请在当前已有审查上下文的基础上继续审查最新变更：
                    - 核查之前提出的问题是否已完整修复且无遗漏；
                    - 重点审查本轮新增或进一步修改的代码，排查新的逻辑缺陷、边界问题或回归风险；
                    - 输出基于最新代码状态的完整审查结论。
                    """
                )
            } else {
                parts.append(
                    """
                    ## Follow-Up Review on Subsequent Source Session Changes
                    The original DiffCode session (Session ID: `\(sourceID)`, Title: \(sourceTitle)) made additional edits after the previous review round finished.
                    Continue reviewing in this existing review conversation using your prior context:
                    - Verify whether previously reported issues have been properly resolved without regressions;
                    - Focus on the newly introduced or updated changes in the latest diff below for logic bugs, edge cases, or unintended side effects;
                    - Output an updated Markdown review report reflecting the latest state of the changes.
                    """
                )
            }
        }
        if isChinese {
            parts.append(
                """
                ## 被审查的原会话元数据
                以下是产出本次代码改动的 DiffCode 原会话元数据：
                ```json
                \(payload)
                ```
                """
            )
        } else {
            parts.append(
                """
                ## Source Session Metadata
                The following metadata identifies the DiffCode session that produced the changes under review:
                ```json
                \(payload)
                ```
                """
            )
        }

        if context.autoFixInSourceSession && context.canUseDifCLI {
            if let reviewThreadID = context.reviewThreadID {
                parts.append(
                    SkillRegistry.diffCodeCLIReminderPreamble(
                        threadID: reviewThreadID,
                        isChildSession: false,
                        runtimeMode: context.effectiveRuntimeMode,
                        interactionMode: .default,
                        cliControlMode: .enabled
                    )
                )
            }
            if isChinese {
                parts.append(
                    """
                    ## 原会话联动修复与复核流程（已启用自动修复闭环）
                    本次审查针对上方原 DiffCode 会话（会话 ID：`\(sourceID)`，标题：\(sourceTitle)）产生的代码改动。
                    **权限说明**：你自身仍不得直接修改、创建或删除仓库源码文件；但**允许且需要**使用 `dif` CLI 与原会话通信以完成反馈修复与复核（可使用 `dif` 或 `$DIF_BIN`）。

                    请严格按以下闭环流程执行：
                    1. **首轮审查**：结合下方 Diff 与必要的只读代码检查，全面排查逻辑 Bug、并发竞态、空值与边界条件、错误处理遗漏、性能/资源问题、安全或兼容性风险。
                    2. **发回原会话修复（仅当存在需要修复的问题时）**：
                       - 若首轮审查发现需要修复的问题，请通过 `dif` CLI 将结构化、可执行的修复清单（逐条列出精确文件路径、行号、根因说明与建议改法）发回原会话让它修复，并等待其执行完毕：
                         ```bash
                         dif session send \(sourceID) --wait --timeout 600 --stdin <<'EOF'
                         请针对本次代码审查发现的以下问题进行修复：
                         1. ...
                         EOF
                         ```
                       - 请勿由你自己直接编辑源码文件，所有代码修复统一交给原会话完成。
                    3. **修复完成后再复核一遍**：
                       - 原会话完成修复后，**必须再复核一遍最新改动**（可通过 `git diff`、`dif session diff \(sourceID)`、`dif session output \(sourceID)` 及只读读取相关文件），核实每个问题均已正确解决、未遗漏边界条件且未引入新的回归问题。
                       - 若复核后仍存在严重阻塞问题，可再反馈原会话做一次补充修复后复核；避免无休止循环，如有残余风险请在最终报告中明确标出。
                    4. **输出最终审查报告**：
                       - 若首轮审查未发现需要修复的问题，则无需给原会话发消息，直接输出完整的 Markdown 审查报告即可。
                       - 若触发了原会话修复，请在最终 Markdown 审查报告中清楚记录「首轮发现的问题」、「原会话修复情况」以及「复核结论」。
                    """
                )
            } else {
                parts.append(
                    """
                    ## Source Session Fix & Re-Verification Workflow (Auto-Fix Loop Enabled)
                    This review targets the code changes produced by the DiffCode session above (Session ID: `\(sourceID)`, Title: \(sourceTitle)).
                    **Permission Note**: You must still **never directly edit, create, or delete repository source files**; however, invoking the `dif` CLI (via `dif` or `$DIF_BIN`) to communicate with the source session for fixes and re-verification is explicitly permitted and expected.

                    Follow this closed-loop workflow strictly:
                    1. **Initial Review**: Thoroughly inspect the diff below and perform any needed read-only repository checks to identify bugs, race conditions, edge cases, missing error handling, performance/resource issues, or security/compatibility risks.
                    2. **Dispatch Findings to the Source Session for Fixing (only when actionable issues exist)**:
                       - If issues require fixing, send a clear, actionable fix list (exact file paths, line numbers, root causes, and concrete fix recommendations) back to the original session via `dif` CLI and wait for it to finish:
                         ```bash
                         dif session send \(sourceID) --wait --timeout 600 --stdin <<'EOF'
                         Please fix the following issues identified during code review:
                         1. ...
                         EOF
                         ```
                       - Do NOT edit repository source files directly yourself; delegate all code edits to the original session.
                    3. **Re-Verify After Fixes Complete**:
                       - Once the original session finishes fixing, **re-review the updated changes** (using `git diff`, `dif session diff \(sourceID)`, `dif session output \(sourceID)`, and read-only file inspection) to confirm every reported issue is properly resolved and no regressions were introduced.
                       - If critical blockers remain after re-verification, you may send one follow-up round and re-verify; avoid endless loops and clearly document any remaining risks in the final report.
                    4. **Emit Final Review Report**:
                       - If no actionable issues were found initially, skip messaging the source session and emit the final Markdown review report directly.
                       - If fixes were requested, clearly summarize the initial findings, what the source session fixed, and your final re-verification verdict in the Markdown report.
                    """
                )
            }
        }

        return parts.joined(separator: "\n\n")
    }

    /// Builds the code review prompt containing strict rules, file link specification + concrete example,
    /// conditional Mermaid flowchart/sequence-diagram instructions (or custom prompt template), optional source-session
    /// metadata / closed-loop fix instructions, and budget-bounded context diffs.
    static func buildPrompt(
        payload: AIReviewPayload,
        repoRoot: URL,
        isChinese: Bool = true,
        promptTemplate: String? = nil,
        sourceSessionContext: AIReviewSourceSessionContext? = nil,
        portableHistoryPreamble: String? = nil,
        maxDiffBytes: Int = defaultMaxDiffBytes
    ) -> String {
        let instructions = renderPromptInstructions(
            template: promptTemplate,
            payload: payload,
            repoRoot: repoRoot,
            isChinese: isChinese
        )
        let sourceSection = sourceSessionContext.map {
            renderSourceSessionSection($0, isChinese: isChinese)
        }

        let summaryLines = payload.files.map(\.summaryLine).joined(separator: "\n")
        let scopeBlock = payload.scopeContextLines.joined(separator: "\n")
        let overviewHeader = isChinese
            ? "## 审查上下文与变更文件清单（共 \(payload.fileCount) 个文件，\(payload.totalHunks) 处变更）"
            : "## Review Context & Changed Files (\(payload.fileCount) files, \(payload.totalHunks) hunks)"

        var budget = max(1024, maxDiffBytes)
        var sections: [String] = []
        sections.reserveCapacity(payload.files.count)

        for (index, file) in payload.files.enumerated() {
            let remainingFiles = max(1, payload.files.count - index)
            let perFileBudget = max(256, budget / remainingFiles)
            let headerAndBody = "\(file.header)\n\(file.body)"
            let bounded = truncateUTF8(headerAndBody, maxBytes: perFileBudget).text
            sections.append(bounded)
            budget = max(0, budget - bounded.utf8.count - 2)
        }

        let diffHeading = isChinese ? "## 带行号的变更上下文 Diff" : "## Context-Rich Diff with Line Numbers"
        let headerSections: [String] = [instructions, sourceSection].compactMap { section in
            guard let section, !section.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return section
        }
        let corePrompt = """
        \(headerSections.joined(separator: "\n\n"))

        \(overviewHeader)
        \(scopeBlock)

        ### Files
        \(summaryLines)

        \(diffHeading)

        \(sections.joined(separator: "\n\n"))
        """
        let trimmedHistory = portableHistoryPreamble?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedHistory.isEmpty else {
            return corePrompt
        }
        return "\(trimmedHistory)\n\n---\n\n\(corePrompt)"
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> (text: String, wasTruncated: Bool) {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return (text, false) }
        let limit = max(0, maxBytes)
        let worstSuffix = "\n... [truncated: omitted \(utf8.count) bytes]"
        if limit <= worstSuffix.utf8.count {
            var end = utf8.index(utf8.startIndex, offsetBy: limit)
            while end > utf8.startIndex, end.samePosition(in: text) == nil {
                end = utf8.index(before: end)
            }
            return (String(text[..<end]), true)
        }
        let contentLimit = limit - worstSuffix.utf8.count
        var end = utf8.index(utf8.startIndex, offsetBy: contentLimit)
        while end > utf8.startIndex, end.samePosition(in: text) == nil {
            end = utf8.index(before: end)
        }
        var prefix = String(text[..<end])
        if let lastNewline = prefix.lastIndex(of: "\n") {
            prefix = String(prefix[..<lastNewline])
        }
        let omitted = max(1, utf8.count - prefix.utf8.count)
        return (prefix + "\n... [truncated: omitted \(omitted) bytes]", true)
    }

    // MARK: - Markdown Cleaning & Report Storage

    /// Cleans LLM Markdown output, peeling an outer ```markdown / ```md wrapper ONLY when it wraps
    /// the entire response, so internal ```mermaid and code blocks remain intact.
    static func cleanMarkdownResponse(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count >= 3 {
            let first = lines[0].trimmingCharacters(in: .whitespaces)
            let fenceLen = first.prefix(while: { $0 == "`" }).count
            if fenceLen >= 3 {
                let lang = String(first.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces).lowercased()
                let isMarkdownFence = lang == "markdown" || lang == "md"
                var lastIdx = lines.count - 1
                while lastIdx > 0 && lines[lastIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                    lastIdx -= 1
                }
                let last = lines[lastIdx].trimmingCharacters(in: .whitespaces)
                let closingFence = String(repeating: "`", count: fenceLen)
                if last == closingFence {
                    let inner = lines[1..<lastIdx].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    let innerLooksMarkdown = inner.hasPrefix("#") || inner.hasPrefix(">") || inner.hasPrefix("- ") || inner.hasPrefix("**")
                    if isMarkdownFence || (lang.isEmpty && innerLooksMarkdown) {
                        text = inner
                    }
                }
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Inserts a concise metadata blockquote below the top-level heading (or at top) if not already present.
    private static let dateFormatterLock = NSLock()
    private static let metadataDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
    private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static func formatMetadataDate(_ date: Date) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return metadataDateFormatter.string(from: date)
    }

    private static func formatFilenameDate(_ date: Date) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return filenameDateFormatter.string(from: date)
    }

    static func withMetadataHeader(
        _ markdown: String,
        repoName: String,
        scopeTitle: String,
        revisionSummary: String? = nil,
        promptName: String? = nil,
        provider: AgentProvider,
        model: String?,
        providerDisplayName: String? = nil,
        fileCount: Int,
        hunkCount: Int,
        generatedAt: Date = Date(),
        isChinese: Bool = true
    ) -> String {
        let timestamp = formatMetadataDate(generatedAt)
        let providerLabel = providerDisplayName ?? provider.displayName
        let modelLabel = model.flatMap { $0.isEmpty ? nil : "\(providerLabel) · \($0)" } ?? providerLabel
        let trimmedRevision = revisionSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPromptName = promptName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let metaBlock: String
        if isChinese {
            let revisionPart = (trimmedRevision.map { !$0.isEmpty } ?? false) ? " ｜ **提交**：`\(trimmedRevision!)`" : ""
            let promptPart = (trimmedPromptName.map { !$0.isEmpty } ?? false) ? " ｜ **提示词**：`\(trimmedPromptName!)`" : ""
            metaBlock = "> **仓库**：`\(repoName)` ｜ **范围**：\(scopeTitle)\(revisionPart)\(promptPart) ｜ **规模**：\(fileCount) 文件 / \(hunkCount) 处变更 ｜ **模型**：`\(modelLabel)` ｜ **时间**：\(timestamp)"
        } else {
            let revisionPart = (trimmedRevision.map { !$0.isEmpty } ?? false) ? " | **Commits**: `\(trimmedRevision!)`" : ""
            let promptPart = (trimmedPromptName.map { !$0.isEmpty } ?? false) ? " | **Prompt**: `\(trimmedPromptName!)`" : ""
            metaBlock = "> **Repo**: `\(repoName)` | **Scope**: \(scopeTitle)\(revisionPart)\(promptPart) | **Changes**: \(fileCount) file(s) / \(hunkCount) hunk(s) | **Model**: `\(modelLabel)` | **Generated**: \(timestamp)"
        }

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let firstNonEmpty = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[firstNonEmpty].trimmingCharacters(in: .whitespaces).hasPrefix("# ") {
            var updated = Array(lines[...firstNonEmpty])
            updated.append("")
            updated.append(metaBlock)
            let rest = lines[(firstNonEmpty + 1)...]
            if let nextNonEmpty = rest.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                updated.append("")
                updated.append(contentsOf: lines[nextNonEmpty...])
            }
            return updated.joined(separator: "\n")
        }
        return "\(metaBlock)\n\n\(markdown)"
    }

    /// Returns the root directory storing all per-repository AI code review report folders (isolated to a temp folder under XCTest).
    static func defaultReportsRootDirectory() -> URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("reviews", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("reviews", isDirectory: true)
    }

    /// Returns a collision-resistant report storage directory for `repoRoot` by appending an 8-char SHA-256
    /// suffix of the canonical repository path to the sanitized folder name.
    static func defaultReportsDirectory(for repoRoot: URL, baseRootDirectory: URL? = nil) -> URL {
        let canonicalURL = repoRoot.standardizedFileURL.resolvingSymlinksInPath()
        let canonical = canonicalURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let shortHash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let baseName = sanitizePathComponent(canonicalURL.lastPathComponent, fallback: "repository", maxLength: 52)
        let repoFolder = "\(baseName)-\(shortHash)"
        return (baseRootDirectory ?? defaultReportsRootDirectory())
            .appendingPathComponent(repoFolder, isDirectory: true)
    }

    /// Deletes saved `.md` review reports at `paths`; anything outside `defaultReportsRootDirectory()` is left untouched.
    static func deleteManagedReports(atPaths paths: [String]) {
        let rootURL = defaultReportsRootDirectory().standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let fm = FileManager.default
        for path in paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.pathExtension.lowercased() == "md", url.path.hasPrefix(rootPath) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Counts persisted `.md` review reports stored in `repoRoot`'s dedicated report directory.
    static func reportCount(for repoRoot: URL, baseRootDirectory: URL? = nil) -> Int {
        let dir = defaultReportsDirectory(for: repoRoot, baseRootDirectory: baseRootDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return entries.filter { $0.pathExtension.lowercased() == "md" }.count
    }

    /// Deletes only `repoRoot`'s path-scoped report directory (never touches sibling repos with the same name).
    @discardableResult
    static func deleteReportsDirectory(for repoRoot: URL, baseRootDirectory: URL? = nil) -> Bool {
        let root = (baseRootDirectory ?? defaultReportsRootDirectory()).standardizedFileURL
        let dir = defaultReportsDirectory(for: repoRoot, baseRootDirectory: root).standardizedFileURL
        guard dir.deletingLastPathComponent().path == root.path else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return false }
        do {
            try fm.removeItem(at: dir)
            return true
        } catch {
            return false
        }
    }

    /// Clears all persisted review report directories/files under `reviews/` (including legacy unhashed folders).
    @discardableResult
    static func clearAllReports(in baseRootDirectory: URL? = nil) -> Int {
        let root = (baseRootDirectory ?? defaultReportsRootDirectory()).standardizedFileURL
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return 0
        }
        var removed = 0
        for entry in entries {
            if (try? fm.removeItem(at: entry)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Writes `markdown` atomically to a timestamped `.md` file inside `baseDirectory ?? defaultReportsDirectory(for: repoRoot)`
    /// and prunes oldest reports beyond `maxRetainedFiles`.
    static func writeReport(
        _ markdown: String,
        repoRoot: URL,
        scopeSlug: String,
        baseDirectory: URL? = nil,
        maxRetainedFiles: Int = defaultMaxRetainedFiles,
        now: Date = Date()
    ) throws -> URL {
        let dir = baseDirectory ?? defaultReportsDirectory(for: repoRoot)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw AIReviewError.writeFailed(error.localizedDescription)
        }

        let stamp = formatFilenameDate(now)
        let slug = sanitizePathComponent(scopeSlug, fallback: "review", maxLength: 48)

        var targetURL = dir.appendingPathComponent("\(stamp)-\(slug).md", isDirectory: false)
        var counter = 2
        while fm.fileExists(atPath: targetURL.path) {
            targetURL = dir.appendingPathComponent("\(stamp)-\(slug)-\(counter).md", isDirectory: false)
            counter += 1
        }

        do {
            try Data((markdown + "\n").utf8).write(to: targetURL, options: .atomic)
        } catch {
            throw AIReviewError.writeFailed(error.localizedDescription)
        }

        pruneOldReports(in: dir, keeping: max(1, maxRetainedFiles))
        return targetURL
    }

    private static func pruneOldReports(in dir: URL, keeping limit: Int) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let mdFiles = entries.filter { $0.pathExtension.lowercased() == "md" }
        guard mdFiles.count > limit else { return }
        let sorted = mdFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for oldURL in sorted.dropFirst(limit) {
            try? fm.removeItem(at: oldURL)
        }
    }

    static func sanitizePathComponent(_ raw: String, fallback: String, maxLength: Int = 64) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/\\:?\"<>|*#\n\r\t")
        var sanitized = trimmed
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .replacingOccurrences(of: " ", with: "-")
        while sanitized.contains("--") {
            sanitized = sanitized.replacingOccurrences(of: "--", with: "-")
        }
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        if sanitized.isEmpty {
            sanitized = fallback
        }
        if sanitized.count > maxLength {
            sanitized = String(sanitized.prefix(maxLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        }
        return sanitized.isEmpty ? fallback : sanitized
    }

    /// Thread-safe tracker recording whether a resumed review attempt emitted any substantive
    /// streaming progress (assistant/thinking text, tool calls, subagents, or interactive requests).
    private final class ResumeAttemptProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var progressed = false

        var hasSubstantiveProgress: Bool {
            lock.lock()
            defer { lock.unlock() }
            return progressed
        }

        func record(delta: ProviderStreamDelta) {
            let substantive: Bool
            switch delta {
            case .messageDelta(let text):
                substantive = !text.isEmpty
            case .thinkingDelta(let text):
                substantive = !text.isEmpty
            case .toolCallStarted,
                 .toolCallUpdated,
                 .subagentUpdated,
                 .subagentChildEvent,
                 .permissionRequested,
                 .userInputRequested:
                substantive = true
            default:
                substantive = false
            }
            guard substantive else { return }
            lock.lock()
            progressed = true
            lock.unlock()
        }

        func record(event: AgentStreamEvent) {
            let substantive: Bool
            switch event {
            case .messageDelta(let text):
                substantive = !text.isEmpty
            case .thinkingDelta(let text):
                substantive = !text.isEmpty
            case .toolActivity:
                substantive = true
            case .sessionStarted, .taskStepsUpdated, .statusNote:
                substantive = false
            }
            guard substantive else { return }
            lock.lock()
            progressed = true
            lock.unlock()
        }
    }

    /// Returns `true` only when a failed resumed review attempt emitted no substantive progress
    /// and failed with a recoverable session-resume/startup error rather than timeout, cancellation,
    /// quota/rate-limit, authentication, or environment configuration failures.
    static func shouldRetryWithoutResumeSession(error: Error, hadSubstantiveProgress: Bool) -> Bool {
        guard !hadSubstantiveProgress else { return false }
        if error is CancellationError { return false }

        func looksNonResumeError(_ text: String) -> Bool {
            let lower = text.lowercased()
            let nonResumeMarkers = [
                "unauthorized",
                "authentication",
                "invalid api key",
                "api key",
                "rate limit",
                "too many requests",
                "http 429",
                "429",
                "http 401",
                "http 403",
                "quota",
                "insufficient_quota",
                "billing",
                "timed out",
                "timeout",
                "cancelled",
                "canceled",
            ]
            return nonResumeMarkers.contains { lower.contains($0) }
        }

        if let driverError = error as? ProviderDriverError {
            switch driverError {
            case .unavailableInAppStore,
                 .notInstalled,
                 .unsupportedVersion,
                 .configurationInvalid,
                 .authenticationRequired,
                 .timedOut:
                return false
            case .sessionNotStarted:
                return true
            case .transportClosed(_, let detail),
                 .protocolError(_, let detail):
                return !looksNonResumeError(detail)
            }
        }

        if let localError = error as? LocalAgentError {
            switch localError {
            case .unavailableInAppStore,
                 .providerNotInstalled,
                 .timedOut,
                 .emptyResponse:
                return false
            case .protocolError(_, let detail),
                 .executionFailed(_, _, let detail):
                return !looksNonResumeError(detail)
            }
        }

        return !looksNonResumeError(error.localizedDescription)
    }

    // MARK: - End-to-End Generation

    /// Collects changes for `scope`, generates a Markdown review via `ProviderRegistry` (when `modelSelection`
    /// is provided on `.shared` service) or legacy `LocalAgentService`, writes it to disk, and returns `AIReviewResult`.
    static func generate(
        repoRoot: URL,
        scope: AIReviewScope,
        repoContext: AIReviewRepoContext? = nil,
        provider: AgentProvider = .agy,
        model: String? = nil,
        modelSelection: ModelSelection? = nil,
        providerDisplayName: String? = nil,
        isChinese: Bool = true,
        promptTemplate: String? = nil,
        promptName: String? = nil,
        sourceSessionContext: AIReviewSourceSessionContext? = nil,
        resumeSessionID: String? = nil,
        portableHistoryPreamble: String? = nil,
        environmentOverrides: [String: String] = [:],
        toolAccess: AgentToolAccess = .readOnly,
        runtimeMode: RuntimeMode? = nil,
        persistSession: Bool = true,
        reportsDirectory: URL? = nil,
        timeout: TimeInterval = defaultTimeout,
        service: LocalAgentService = .shared,
        providerRegistry: ProviderRegistry = .shared,
        onSummaryReady: (@Sendable (String) -> Void)? = nil,
        onPromptReady: (@Sendable (String) -> Void)? = nil,
        onEvent: AgentStreamHandler? = nil,
        onDelta: (@Sendable (ProviderStreamDelta) -> Void)? = nil,
        onRuntimeRequest: (@Sendable (_ delta: ProviderStreamDelta, _ session: any T3ProviderSession) async -> Void)? = nil
    ) async throws -> AIReviewResult {
        guard !AppEnvironment.isAppStore else {
            throw AIReviewError.unavailableInAppStore
        }
        try Task.checkCancellation()

        let payload = try await collectDiff(
            repoRoot: repoRoot,
            scope: scope,
            repoContext: repoContext,
            isChinese: isChinese
        )
        try Task.checkCancellation()

        let summaryLines = payload.scopeContextLines.prefix(4).joined(separator: "\n")
        onSummaryReady?("\(payload.title)\n\(summaryLines)")

        let normalizedResumeSessionID = TurnHandoverInfo.normalizedNonEmpty(resumeSessionID)
        let initialPortableHistory = normalizedResumeSessionID == nil ? portableHistoryPreamble : nil
        let prompt = buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: isChinese,
            promptTemplate: promptTemplate,
            sourceSessionContext: sourceSessionContext,
            portableHistoryPreamble: initialPortableHistory
        )
        onPromptReady?(prompt)
        let effectiveRuntimeMode = runtimeMode ?? RuntimeMode(toolAccess: toolAccess)
        let effectiveToolAccess = runtimeMode?.agentToolAccess ?? toolAccess

        func runGeneration(
            promptToSend: String,
            sessionIDToResume: String?,
            progressTracker: ResumeAttemptProgressTracker?
        ) async throws -> AgentGenerateResult {
            let trackedOnDelta: (@Sendable (ProviderStreamDelta) -> Void)? = {
                guard let onDelta else {
                    guard let progressTracker else { return nil }
                    return { delta in
                        progressTracker.record(delta: delta)
                    }
                }
                guard let progressTracker else { return onDelta }
                return { delta in
                    progressTracker.record(delta: delta)
                    // Suppress early startup `.turnFailed` deltas while a resume fallback retry may still succeed,
                    // so failed resume attempts never pollute the reused turn's timeline.
                    if case .turnFailed = delta, !progressTracker.hasSubstantiveProgress {
                        return
                    }
                    onDelta(delta)
                }
            }()
            let trackedOnEvent: AgentStreamHandler? = {
                guard let onEvent else {
                    guard let progressTracker else { return nil }
                    return { event in
                        progressTracker.record(event: event)
                    }
                }
                guard let progressTracker else { return onEvent }
                return { event in
                    progressTracker.record(event: event)
                    onEvent(event)
                }
            }()

            if let modelSelection, service === LocalAgentService.shared {
                return try await providerRegistry.generateTextWithStream(
                    prompt: promptToSend,
                    modelSelection: modelSelection,
                    cwd: repoRoot,
                    runtimeMode: effectiveRuntimeMode,
                    resumeSessionID: sessionIDToResume,
                    persistSession: persistSession,
                    environmentOverrides: environmentOverrides,
                    timeoutSeconds: timeout,
                    onEvent: trackedOnEvent,
                    onDelta: trackedOnDelta,
                    onRuntimeRequest: onRuntimeRequest
                )
            } else {
                let legacyOnEvent: AgentStreamHandler?
                if let trackedOnEvent {
                    legacyOnEvent = trackedOnEvent
                } else if let trackedOnDelta {
                    legacyOnEvent = { event in
                        trackedOnDelta(OrchestrationEngine.providerStreamDelta(for: event))
                    }
                } else {
                    legacyOnEvent = nil
                }
                return try await service.generateWithSession(
                    provider: provider,
                    model: model,
                    cwd: repoRoot,
                    prompt: promptToSend,
                    jsonSchema: nil,
                    toolAccess: effectiveToolAccess,
                    resumeSessionID: sessionIDToResume,
                    persistSession: persistSession,
                    timeout: timeout,
                    onEvent: legacyOnEvent
                )
            }
        }

        let generated: AgentGenerateResult
        let resumeAttemptTracker = normalizedResumeSessionID != nil ? ResumeAttemptProgressTracker() : nil
        do {
            generated = try await runGeneration(
                promptToSend: prompt,
                sessionIDToResume: normalizedResumeSessionID,
                progressTracker: resumeAttemptTracker
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Only retry without `resumeSessionID` when the resumed attempt failed before emitting any
            // substantive output/tool/subagent progress and the error is a recoverable session-resume failure.
            let hadProgress = resumeAttemptTracker?.hasSubstantiveProgress ?? false
            guard normalizedResumeSessionID != nil,
                  Self.shouldRetryWithoutResumeSession(error: error, hadSubstantiveProgress: hadProgress) else {
                throw error
            }
            let fallbackPrompt = buildPrompt(
                payload: payload,
                repoRoot: repoRoot,
                isChinese: isChinese,
                promptTemplate: promptTemplate,
                sourceSessionContext: sourceSessionContext,
                portableHistoryPreamble: portableHistoryPreamble
            )
            onPromptReady?(fallbackPrompt)
            generated = try await runGeneration(
                promptToSend: fallbackPrompt,
                sessionIDToResume: nil,
                progressTracker: nil
            )
        }
        let raw = generated.text
        try Task.checkCancellation()

        let cleaned = cleanMarkdownResponse(raw)
        guard !cleaned.isEmpty else {
            throw AIReviewError.emptyResponse
        }

        let effectiveProvider = modelSelection?.provider.legacyAgentProvider ?? provider
        let effectiveModel = modelSelection?.modelID ?? model
        let resolvedProviderLabel = providerDisplayName ?? modelSelection?.provider.displayName
        let now = Date()
        let finalMarkdown = withMetadataHeader(
            cleaned,
            repoName: repoRoot.lastPathComponent,
            scopeTitle: payload.title,
            revisionSummary: payload.revisionSummary,
            promptName: promptName,
            provider: effectiveProvider,
            model: effectiveModel,
            providerDisplayName: resolvedProviderLabel,
            fileCount: payload.fileCount,
            hunkCount: payload.totalHunks,
            generatedAt: now,
            isChinese: isChinese
        )
        let fileURL = try writeReport(
            finalMarkdown,
            repoRoot: repoRoot,
            scopeSlug: scope.filenameSlug,
            baseDirectory: reportsDirectory,
            now: now
        )
        return AIReviewResult(
            markdown: finalMarkdown,
            fileURL: fileURL,
            provider: effectiveProvider,
            model: effectiveModel,
            fileCount: payload.fileCount,
            hunkCount: payload.totalHunks,
            generatedAt: now,
            sessionID: generated.sessionID,
            scopeTitle: payload.title,
            revisionSummary: payload.revisionSummary,
            promptName: promptName,
            changedFiles: payload.files.map(\.path)
        )
    }
}
