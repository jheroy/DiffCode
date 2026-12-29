import CryptoKit
import Foundation
import Observation

/// What the middle list column shows: local changes, AI change groups, commit log, or the repository file tree.
enum ProjectTab: String { case changes, groups, log, files }

/// The Changes tab comparing the working tree with another commit or branch instead of HEAD:
/// everything that changed since then, committed or not, as when reviewing what an agent did.
/// Or comparing two commits with each other, picked together in the Log or the Git graph.
struct Comparison: Equatable {
    /// What was picked: a full ref name or a commit hash. Resolved again on each refresh, since a branch moves.
    var target: String
    /// "main", "a1b2c3d".
    var title: String
    /// Compare with where HEAD and `target` forked, so commits made on `target` since then do not show, reversed.
    var forkPoint: Bool
    /// The commit compared with.
    var base: String
    /// The newer end, when two commits are compared; nil for the working tree.
    var other: End?
    /// The stash shown, when the list holds what a stash put aside (against the commit it was made on).
    var stash: StashEntry?

    struct End: Equatable {
        var target: String
        var title: String
        var hash: String
    }

    /// The commit on the right, or nil for the working tree.
    var head: String? { other?.hash }
}

/// The Changes tab temporarily displaying the changed files from a specific Agent turn or session,
/// so the user can step through them in order without disturbing local working-tree changes.
struct TurnChangesScope: Equatable, Sendable {
    var title: String
    var subtitle: String?
    var files: [TurnChangedFile]
    /// Precomputed `FileChange` entries aligned by `path` with `files` (deduplicated, order-preserving).
    var changes: [FileChange]
    /// Optional explicit repository/worktree root path that owns these changed files.
    var repoRootPath: String?

    init(title: String, subtitle: String? = nil, files: [TurnChangedFile], repoRootPath: String? = nil) {
        var seen: Set<String> = []
        var uniqueFiles: [TurnChangedFile] = []
        uniqueFiles.reserveCapacity(files.count)
        for file in files {
            if seen.insert(file.path).inserted {
                uniqueFiles.append(file)
            }
        }
        self.title = title
        self.files = uniqueFiles
        self.changes = uniqueFiles.map(\.asFileChange)
        self.subtitle = subtitle ?? Self.summarySubtitle(for: uniqueFiles)
        self.repoRootPath = repoRootPath
    }

    func turnFile(forPath path: String) -> TurnChangedFile? {
        files.first { $0.path == path }
    }

    static func summarySubtitle(for files: [TurnChangedFile]) -> String {
        let count = files.count
        let fileCountText = count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件")
        let totalAdd = files.reduce(0) { $0 + $1.additions }
        let totalDel = files.reduce(0) { $0 + $1.deletions }
        if totalAdd > 0 || totalDel > 0 {
            return "\(fileCountText) · +\(totalAdd) -\(totalDel)"
        }
        return fileCountText
    }
}

/// A repository in the sidebar, with its live status and per-project UI state.
@MainActor
@Observable
final class Project: Identifiable {
    let id: UUID
    let url: URL
    var name: String

    var status = RepoStatus() {
        didSet {
            changesVersion &+= 1
            cachedChangesByPath = nil
            cachedGroupSnapshot = nil
        }
    }
    var hasLoaded = false
    var isRefreshing = false
    var errorMessage: String?
    /// The sandbox no longer opens this project's folder (Mac App Store edition): it stays listed, but nothing in it
    /// can be read until the user grants it again.
    var needsAccess = false

    /// A linked work tree shown under its repository: the project of the main work tree.
    var worktreeOf: UUID?
    /// Listed because git has it as a work tree, not because the user added it: never saved, and gone with the work tree.
    var isDerived = false
    /// Folded away in the sidebar (only a derived work tree is): no watching and no status until it is in sight.
    @ObservationIgnored var isDormant = false
    /// When the folder git keeps its work trees in last changed, as of the last look at them (nil: never looked).
    @ObservationIgnored var worktreesStamp: Date??

    var tab: ProjectTab = .changes
    /// Tracks whether the user explicitly chose a tab for this project.
    @ObservationIgnored var hasUserChosenTab = false

    // Local changes
    var selectedChangeID: String?
    /// Every selected row of the Changes list, for commands that act on several files. Includes `selectedChangeID`.
    var selectedChangeIDs: Set<String> = []
    var collapsed: Set<String> = []
    var filter = ""

    // Commit
    /// Ticks the user changed. Everything else follows the default: tracked changes ticked, unversioned files not.
    var commitOverrides: [String: Bool] = [:] {
        didSet { onInclusionChanged?() }
    }
    /// Changed lines left out of the next commit, by file: the rest of a ticked file goes in.
    var excludedLines: [String: Set<ChangeLine>] = [:] {
        didSet { onInclusionChanged?() }
    }
    /// Called when what goes into the next commit changes, so the viewer's ticks follow.
    @ObservationIgnored var onInclusionChanged: (() -> Void)?
    var commitMessage = ""
    var isCommitting = false
    /// Whether AI commit message generation (`agy`) is currently running for this project.
    var isGeneratingCommitMessage = false
    @ObservationIgnored var commitMessageGenerationTask: Task<Void, Never>?
    /// Monotonic token isolating each AI commit generation attempt so a late `defer` from a cancelled
    /// request can never clear a newer request's spinner, task handle, or generated text.
    @ObservationIgnored var commitMessageGenerationID = 0
    /// The last commit made here in this session, while it can still be undone.
    var lastCommit: WorkingTree.CommitResult?
    /// The next commit replaces the last one (Amend), starting from its message.
    var amend = false
    /// Remote branches that already have the commit Amend would replace.
    var amendPushedTo: [String] = []
    /// What was in the message box before Amend filled in the last commit's message, and that message.
    @ObservationIgnored var amendDraft: (before: String, filled: String)?

    /// Branch and remote target waiting for a push once auto-pull conflicts are resolved in 3-way merge.
    struct PendingPushAfterPull: Equatable, Sendable {
        var branch: String
        var target: String
        var remote: String?
    }

    // Branches and remotes
    /// What is running against the repository's branches or remotes, shown by the branch: "Pushing…".
    var activity: String?
    /// A network operation, which can be stopped; a checkout runs to its end.
    var activityCancellable = false
    @ObservationIgnored var activityTask: Task<Void, Never>?
    /// Set when an auto-pull before push stopped on conflicts; cleared or resumed once conflicts are resolved.
    @ObservationIgnored var pendingPushAfterPull: PendingPushAfterPull?
    /// `.git`, or a linked worktree's own directory, where git keeps the marker of a merge in progress.
    @ObservationIgnored private(set) var gitDirectory: URL?
    /// What the left side shows for a file in conflict.
    var conflictBase: ConflictBase = .head
    /// Conflict signature dismissed by the user so background refreshes do not repeatedly re-open 3-way merge.
    @ObservationIgnored var dismissedConflictSignature: String?
    /// Most recently observed conflict signature from `status`.
    @ObservationIgnored var lastConflictSignature: String?
    /// Tracks whether `hasLoaded` was already true before the most recent `refresh()` completed.
    @ObservationIgnored var hadLoadedBeforeLastRefresh = false
    /// The merge message put in the box, so that it goes again if the merge is abandoned rather than committed.
    @ObservationIgnored private var prefilledMessage: String?

    /// A file opened as plain file content (from the tree, search, LSP jump, or the viewer header's Open File action)
    /// rather than picked in Changes, Groups, or Log. Stays in plain-file view even when the file has local changes.
    var browsedPath: String? {
        didSet {
            if browsedPath == nil {
                browsedPreservesChangesSelection = false
            }
        }
    }
    /// True when `browsedPath` was opened via an LSP jump, so viewing an unchanged file keeps the Changes list
    /// selection anchored on the diff file the user jumped from instead of clearing it.
    @ObservationIgnored var browsedPreservesChangesSelection = false
    /// Last persisted Markdown rendered preview preference for this project before its `WorktreeWorkspaceState` exists.
    @ObservationIgnored var preferredMarkdownRendered: Bool?
    /// Last persisted integrated Agent workspace visibility for this project before its `WorktreeWorkspaceState` exists.
    @ObservationIgnored var preferredAgentPaneVisible: Bool?

    // Files
    var treeSelectedID: String?
    /// Every selected row of the repository file tree (⌘-click, ⇧-click, ⌘A). Includes `treeSelectedID`.
    var treeSelectedIDs: Set<String> = []
    var treeExpanded: Set<String> = []
    /// Expanded symlinked directory rows (and nested subdirectories inside them) in the Changes/Compare trees.
    var expandedSymlinks: Set<String> = []
    /// Bumped whenever lazily loaded children of a symlinked directory finish loading.
    var symlinkVersion: UInt64 = 0
    var treeFilter = ""
    var treeMatches: [Fuzzy.Ranked] = []
    /// Bumped whenever the file index is rebuilt.
    var treeVersion = 0
    var isLoadingTree = false
    /// Bumped to scroll the tree to its selection.
    var treeRevealToken = 0
    /// The row that was just located, highlighted briefly.
    var treeFlashID: String?

    // Log
    var commits: [Commit] = [] {
        didSet {
            logGraphVersion &+= 1
            cachedLogGraph = nil
        }
    }
    /// Every selected commit (⌘-click, ⇧-click, ⌘A). Includes `selectedCommitID` when one is active.
    var selectedCommitIDs: Set<String> = []
    var logQuery = ""
    /// Selected authors to filter the Log by (OR across selected entries).
    var logAuthors: [AuthorFilter] = []
    /// Cached authors available in the current Log scope for the author picker.
    var availableLogAuthors: [LogAuthor] = []
    var isLoadingLogAuthors = false
    var logAllBranches = false
    /// A branch or tag whose history the Log lists instead of HEAD's (a full ref name), picked in the Git graph.
    var logRef: String?
    var hasMoreCommits = true
    var isLoadingLog = false
    var selectedCommitID: String? {
        didSet {
            if let id = selectedCommitID {
                if !selectedCommitIDs.contains(id) {
                    selectedCommitIDs = [id]
                }
            } else if !selectedCommitIDs.isEmpty {
                selectedCommitIDs = []
            }
        }
    }
    var commitFiles: [FileChange] = []
    var commitSelectionIsNonContiguous = false
    @ObservationIgnored var commitFileSteps: [String: [FileCommitStep]] = [:]
    var commitSkippedMergeCount = 0
    var commitBody = ""
    var isLoadingCommit = false
    var selectedCommitFileID: String?
    var commitCollapsed: Set<String> = []

    // History
    /// The Log lists this file's (or these lines') commits instead of a branch's.
    var history: HistoryFilter?
    /// The path the history's file had in each commit listed (it may have been renamed).
    @ObservationIgnored var historyPaths: [String: String] = [:]

    // Log tabs
    var logTabs: [LogTab]
    var activeLogTabID: UUID
    var logRevealToken = 0
    @ObservationIgnored var logTabMRU: [UUID] = []
    @ObservationIgnored var needsLogSelectionRestore = false
    @ObservationIgnored var hasLoadedCommitSelection = false
    /// Prevents passive Log tab loads from overwriting existing main-window content until the user clicks a commit or file.
    @ObservationIgnored var suppressPassiveLogViewerSync = false

    // AI Hunk Grouping
    enum AIGroupRetryTarget: Sendable {
        case workingTree
        case comparison(AIHunkGroupingSource.ComparisonSource)
        case commits([String])
    }

    /// Independent AI grouping sessions (working tree, branch/commit/stash comparison, or selected log commits).
    var aiGroupSessions: [AIGroupSession] = [] {
        didSet {
            if Self.groupSessionLayoutsChanged(from: oldValue, to: aiGroupSessions) {
                aiGroupVersion &+= 1
                cachedGroupHunkFilters = [:]
                cachedGroupSnapshot = nil
            }
        }
    }
    /// Currently selected AI grouping session, or `nil` when viewing the creation empty state.
    var activeGroupSessionID: UUID? = nil {
        didSet {
            if activeGroupSessionID != oldValue {
                aiGroupVersion &+= 1
                cachedGroupSnapshot = nil
            }
        }
    }
    var isGeneratingGroups = false
    /// Session ID being regenerated in place, or `nil` when creating a new session.
    var generatingGroupSessionID: UUID? = nil
    /// Source of the active AI grouping request, for accurate progress display in the UI.
    var generatingGroupSource: AIHunkGroupingSource? = nil
    /// Monotonic token preventing stale/cancelled AI grouping tasks from mutating state.
    @ObservationIgnored var aiGroupGenerationToken: UInt64 = 0
    @ObservationIgnored var aiGroupGenerationTask: Task<Void, Never>?
    @ObservationIgnored var lastFailedGroupTarget: AIGroupRetryTarget?
    var aiGroupError: String? = nil
    var selectedGroupRowID: String? = nil
    var groupCollapsed: Set<String> = []
    var isCommittingGroup: Bool = false
    /// Group ID whose commit message is currently being generated by AI, if any.
    var generatingGroupCommitID: UUID? = nil
    /// Monotonic token preventing stale/cancelled group commit message generation tasks from mutating state.
    @ObservationIgnored var groupCommitMessageToken: UInt64 = 0
    @ObservationIgnored var groupCommitMessageTask: Task<Void, Never>?

    // AI Code Review
    enum AIReviewTarget: Equatable, Hashable, Sendable {
        case workingTree
        case comparison
        case commits
        case group(UUID)
        case session(UUID)

        var targetKind: String {
            switch self {
            case .workingTree: return "workingTree"
            case .comparison: return "comparison"
            case .commits: return "commits"
            case .group: return "group"
            case .session: return "session"
            }
        }

        var groupID: UUID? {
            if case .group(let id) = self { return id }
            return nil
        }

        var sessionID: UUID? {
            if case .session(let id) = self { return id }
            return nil
        }
    }

    /// Which target (working tree, comparison, AI group, or grouping session) is currently being reviewed by AI.
    var activeReviewTarget: AIReviewTarget? = nil
    var aiReviewError: String? = nil
    @ObservationIgnored var aiReviewToken: UInt64 = 0
    @ObservationIgnored var aiReviewTask: Task<Void, Never>?
    var activeReviewThreadID: UUID? = nil
    @ObservationIgnored var activeReviewTurnID: UUID? = nil
    var activeGroupingThreadID: UUID? = nil
    @ObservationIgnored var activeGroupingTurnID: UUID? = nil

    /// Recent and live AI agent conversations for Code Review and AI Grouping (most recent first).
    var agentConversations: [AgentConversation] = []
    var lastReviewConversationID: UUID? = nil
    var lastGroupingConversationID: UUID? = nil

    var activeReviewConversation: AgentConversation? {
        if let activeReviewTarget,
           let matching = agentConversations.first(where: { $0.kind == .review && $0.reviewTarget == activeReviewTarget }) {
            return matching
        }
        if let lastReviewConversationID,
           let matching = agentConversations.first(where: { $0.id == lastReviewConversationID }) {
            return matching
        }
        return agentConversations.first { $0.kind == .review }
    }

    var activeGroupingConversation: AgentConversation? {
        if let lastGroupingConversationID,
           let matching = agentConversations.first(where: { $0.id == lastGroupingConversationID }) {
            return matching
        }
        return agentConversations.first { $0.kind == .grouping }
    }

    func reviewConversation(for target: AIReviewTarget) -> AgentConversation? {
        agentConversations.first { $0.kind == .review && $0.reviewTarget == target }
    }

    func reviewConversation(forGroupID groupID: UUID) -> AgentConversation? {
        reviewConversation(for: .group(groupID))
    }

    var isReviewing: Bool { activeReviewTarget != nil }
    var isReviewingChanges: Bool {
        activeReviewTarget == .workingTree || activeReviewTarget == .comparison
    }
    var isReviewingCommits: Bool { activeReviewTarget == .commits }
    func isReviewing(groupID: UUID) -> Bool { activeReviewTarget == .group(groupID) }
    func isReviewing(sessionID: UUID) -> Bool { activeReviewTarget == .session(sessionID) }

    private struct SessionGroupKey: Hashable {
        let sessionID: UUID
        let groupID: UUID
    }

    /// Cached indexes for O(1) lookups and avoiding O(N*M) tree rebuilds across SwiftUI renders / project switches.
    @ObservationIgnored private var changesVersion: UInt64 = 0
    @ObservationIgnored private var aiGroupVersion: UInt64 = 0
    @ObservationIgnored private var cachedChangesByPath: [String: FileChange]?
    @ObservationIgnored private var logGraphVersion: UInt64 = 0
    @ObservationIgnored private var cachedLogGraph: (version: UInt64, isFiltered: Bool, rows: [GraphRow], laneCount: Int)?
    @ObservationIgnored private var cachedGroupHunkFilters: [SessionGroupKey: [String: GroupHunkFilter]] = [:]
    @ObservationIgnored private var cachedGroupSnapshot: (key: GroupSnapshotKey, snapshot: GroupChangesSnapshot)?

    private struct GroupSnapshotKey: Equatable {
        let aiGroupVersion: UInt64
        let changesVersion: UInt64
        let sessionID: UUID
        let groupID: UUID
        let flat: Bool
        let collapsed: Set<String>
    }

    /// Precomputed bottom-pane model for the currently selected AI group (cached per `(session, group, changesVersion, flat, collapsed)`).
    struct GroupChangesSnapshot {
        let sessionID: UUID
        let isCommittable: Bool
        let group: AIHunkGroup
        let changes: [FileChange]
        let rows: [ChangeRow]
        let hunksByPath: [String: [Int]]
        let folderIDs: Set<String>
        let totalAdditions: Int
        let totalDeletions: Int
    }

    // Comparison
    /// The Changes tab lists what differs from this commit instead of the local changes.
    var comparison: Comparison?
    var compareChanges: [FileChange] = []
    var compareSelectedID: String?
    var compareCollapsed: Set<String> = []
    var isLoadingCompare = false
    var compareError: String?

    // Temporary Agent turn / session changes preview
    /// When set, the Changes tab temporarily displays this turn/session's changed files instead of local changes.
    var turnChanges: TurnChangesScope?
    var turnChangesSelectedID: String?
    var turnChangesCollapsed: Set<String> = []
    var turnChangesFilter = ""

    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var lspFileCoalescer: LSPWatchedFileCoalescer?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var logLoadGeneration = 0
    @ObservationIgnored private var logAuthorsTask: Task<Void, Never>?
    @ObservationIgnored private var logAuthorsScopeKey: String?
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var commitLoadGeneration = 0
    @ObservationIgnored private var loadedCommitSelectionIDs: Set<String> = []
    @ObservationIgnored private var loadingCommitSelectionIDs: [String]?
    @ObservationIgnored private var pendingCommitCompletions: [() -> Void] = []
    @ObservationIgnored private var compareTask: Task<Void, Never>?
    private struct FileIndexRefreshJob {
        let id: UInt64
        let generation: UInt64
        let task: Task<[String], Never>
    }

    @ObservationIgnored private var fileIndex: [String]?
    @ObservationIgnored private var fileIndexStale = true
    @ObservationIgnored private var fileIndexGeneration: UInt64 = 0
    @ObservationIgnored private var fileIndexTaskNextID: UInt64 = 0
    @ObservationIgnored private var fileIndexTask: FileIndexRefreshJob?
    @ObservationIgnored private(set) var treeIndex: FileTreeIndex?
    @ObservationIgnored private var treeTask: Task<Void, Never>?
    @ObservationIgnored private var treeFilterTask: Task<Void, Never>?
    @ObservationIgnored private var treeFilterCancelFlag: SearchCancelFlag?
    @ObservationIgnored private var treeFilterShowHidden = true
    @ObservationIgnored private var treeReloadQueued = false
    @ObservationIgnored private var treeStamp: String?
    @ObservationIgnored private var treeForceReload = false
    /// Lazily loaded direct children for expanded symlinked directories (and subdirectories inside them).
    @ObservationIgnored var symlinkChildren: [String: [SymlinkSupport.DirectoryEntry]] = [:]
    @ObservationIgnored private var symlinkLoading: Set<String> = []
    @ObservationIgnored private var symlinkLoadGeneration: UInt64 = 0
    /// Set while the window is hidden; the refresh runs when it comes back.
    @ObservationIgnored var needsRefreshWhenVisible = false

    /// Called on the main thread after each status refresh.
    @ObservationIgnored var onRefreshed: ((Project) -> Void)?
    /// Called on the main thread when Log tabs, filters, or selections change.
    @ObservationIgnored var onLogStateChanged: ((Project) -> Void)?
    /// Called on the main thread when watched files change (before the debounced refresh).
    @ObservationIgnored var isVisibleProvider: () -> Bool = { true }

    static let logPageSize = 200

    /// Derives a deterministic RFC 4122 v5-style UUID from a canonical repository/worktree path
    /// so saved agent threads keep matching their owning project across app restarts.
    nonisolated static func stableID(forCanonicalPath canonicalPath: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("diffcode.project:\(canonicalPath)".utf8)))
        var bytes = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x50
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }

    nonisolated static func stableID(for url: URL) -> UUID {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
        return stableID(forCanonicalPath: canonical)
    }

    init(url: URL) {
        let initialTab = LogTab()
        self.logTabs = [initialTab]
        self.activeLogTabID = initialTab.id
        let standardized = url.standardizedFileURL
        self.id = Self.stableID(for: standardized)
        self.url = standardized
        self.name = url.lastPathComponent
    }

    var changes: [FileChange] { status.changes }

    /// Whether `change` goes into the next commit.
    func isIncluded(_ change: FileChange) -> Bool {
        commitOverrides[change.path] ?? (change.kind != .untracked)
    }

    var includedChanges: [FileChange] { changes.filter(isIncluded) }

    /// A file's tick in the Changes list: mixed when some of its lines stay out of the commit.
    func inclusion(_ change: FileChange) -> Inclusion {
        guard isIncluded(change) else { return .off }
        return excludedLines[change.path]?.isEmpty == false ? .mixed : .on
    }

    /// The files of `changes` that are on disk, to drag out of the window.
    func existingURLs(_ changes: [FileChange]) -> [URL] {
        changes.compactMap { change in
            guard change.kind != .deleted else { return nil }
            let url = url.appendingPathComponent(change.path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    /// Ticks or unticks whole files: lines picked in them before are forgotten.
    func setIncluded(_ included: Bool, _ changes: [FileChange]) {
        var overrides = commitOverrides, excluded = excludedLines
        for change in changes {
            let standard = change.kind != .untracked
            overrides[change.path] = included == standard ? nil : included
            excluded[change.path] = nil
        }
        if overrides != commitOverrides { commitOverrides = overrides }
        if excluded != excludedLines { excludedLines = excluded }
    }

    /// Starts a new AI commit message generation attempt, returning its unique token.
    func beginCommitMessageGeneration() -> Int {
        commitMessageGenerationTask?.cancel()
        commitMessageGenerationID += 1
        isGeneratingCommitMessage = true
        return commitMessageGenerationID
    }

    /// Clears generation state only when `token` is still the active generation attempt.
    @discardableResult
    func finishCommitMessageGeneration(token: Int) -> Bool {
        guard commitMessageGenerationID == token else { return false }
        isGeneratingCommitMessage = false
        commitMessageGenerationTask = nil
        return true
    }

    /// Cancels any active AI commit message generation and invalidates its token immediately.
    func cancelCommitMessageGeneration() {
        commitMessageGenerationID += 1
        commitMessageGenerationTask?.cancel()
        commitMessageGenerationTask = nil
        isGeneratingCommitMessage = false
    }

    private static func groupSessionLayoutsChanged(from old: [AIGroupSession], to new: [AIGroupSession]) -> Bool {
        guard old.count == new.count else { return true }
        for (lhs, rhs) in zip(old, new) {
            if lhs.id != rhs.id
                || lhs.source != rhs.source
                || lhs.result != rhs.result
                || lhs.files != rhs.files
                || lhs.selectedGroupID != rhs.selectedGroupID {
                return true
            }
        }
        return false
    }

    var activeAIGroupSession: AIGroupSession? {
        guard let id = activeGroupSessionID else { return nil }
        return aiGroupSessions.first { $0.id == id }
    }

    func aiGroupSession(id: UUID) -> AIGroupSession? {
        aiGroupSessions.first { $0.id == id }
    }

    var aiGroupResult: AIHunkGroupingResult? {
        activeAIGroupSession?.result
    }

    var groupsTabBadgeCount: Int? {
        if let active = activeAIGroupSession {
            return active.result.groups.count
        }
        return aiGroupSessions.isEmpty ? nil : aiGroupSessions.count
    }

    var selectedGroupID: UUID? {
        get { activeAIGroupSession?.selectedGroupID }
        set { mutateActiveAIGroupSession { $0.selectedGroupID = newValue } }
    }

    var selectedGroupFilePath: String? {
        get { activeAIGroupSession?.selectedGroupFilePath }
        set { mutateActiveAIGroupSession { $0.selectedGroupFilePath = newValue } }
    }

    var selectedGroupHunkIndex: Int? {
        get { activeAIGroupSession?.selectedGroupHunkIndex }
        set { mutateActiveAIGroupSession { $0.selectedGroupHunkIndex = newValue } }
    }

    private func mutateActiveAIGroupSession(_ body: (inout AIGroupSession) -> Void) {
        guard let id = activeGroupSessionID else { return }
        mutateAIGroupSession(id: id, body)
    }

    func mutateAIGroupSession(id: UUID, _ body: (inout AIGroupSession) -> Void) {
        guard let idx = aiGroupSessions.firstIndex(where: { $0.id == id }) else { return }
        var copy = aiGroupSessions[idx]
        body(&copy)
        if copy != aiGroupSessions[idx] {
            aiGroupSessions[idx] = copy
        }
    }

    /// Starts a new AI hunk grouping attempt, cancelling any running one and returning its unique token.
    func beginAIGroupGeneration(sessionID: UUID? = nil, source: AIHunkGroupingSource) -> UInt64 {
        aiGroupGenerationTask?.cancel()
        aiGroupGenerationToken &+= 1
        isGeneratingGroups = true
        generatingGroupSessionID = sessionID
        generatingGroupSource = source
        aiGroupError = nil
        return aiGroupGenerationToken
    }

    /// Clears grouping spinner/task handle only if `token` still matches the active request.
    @discardableResult
    func finishAIGroupGeneration(token: UInt64) -> Bool {
        guard aiGroupGenerationToken == token else { return false }
        isGeneratingGroups = false
        generatingGroupSessionID = nil
        generatingGroupSource = nil
        aiGroupGenerationTask = nil
        activeGroupingTurnID = nil
        return true
    }

    /// Cancels any active AI hunk grouping request and invalidates its token immediately.
    func cancelAIGroupGeneration(includeGroupCommitMessage: Bool = true) {
        aiGroupGenerationToken &+= 1
        aiGroupGenerationTask?.cancel()
        aiGroupGenerationTask = nil
        activeGroupingTurnID = nil
        isGeneratingGroups = false
        generatingGroupSessionID = nil
        generatingGroupSource = nil
        if let conv = activeGroupingConversation, let last = conv.latestTurn, last.status.isRunning {
            conv.finishTurn(last.id, status: .cancelled)
        }
        if includeGroupCommitMessage {
            cancelGroupCommitMessageGeneration()
        }
    }

    /// Returns the commit message draft for `group`, falling back to its generated title + summary.
    func commitMessage(for group: AIHunkGroup) -> String {
        guard let session = activeAIGroupSession, session.isCommittable else {
            return AIHunkGrouper.defaultCommitMessage(for: group)
        }
        return session.groupCommitMessages[group.id.uuidString] ?? AIHunkGrouper.defaultCommitMessage(for: group)
    }

    /// Updates the commit message draft for `group`, removing redundant overrides matching the default text.
    func setCommitMessage(_ text: String, for group: AIHunkGroup) {
        guard let session = activeAIGroupSession, session.isCommittable else { return }
        let key = group.id.uuidString
        let defaultText = AIHunkGrouper.defaultCommitMessage(for: group)
        mutateAIGroupSession(id: session.id) { s in
            if text == defaultText {
                s.groupCommitMessages.removeValue(forKey: key)
            } else if s.groupCommitMessages[key] != text {
                s.groupCommitMessages[key] = text
            }
        }
    }

    /// Whether `group` has a user-edited or AI-regenerated commit message differing from its default group description.
    func isGroupCommitMessageCustomized(for group: AIHunkGroup) -> Bool {
        guard let session = activeAIGroupSession,
              session.isCommittable,
              let draft = session.groupCommitMessages[group.id.uuidString] else { return false }
        return draft != AIHunkGrouper.defaultCommitMessage(for: group)
    }

    /// Restores `group`'s commit message back to `AIHunkGrouper.defaultCommitMessage(for:)`.
    func resetCommitMessage(for group: AIHunkGroup) {
        guard let session = activeAIGroupSession, session.isCommittable else { return }
        let key = group.id.uuidString
        mutateAIGroupSession(id: session.id) { s in
            s.groupCommitMessages.removeValue(forKey: key)
        }
    }

    /// Starts a new AI commit message generation attempt for `groupID`, cancelling any running one.
    func beginGroupCommitMessageGeneration(for groupID: UUID) -> UInt64 {
        groupCommitMessageTask?.cancel()
        groupCommitMessageToken &+= 1
        generatingGroupCommitID = groupID
        return groupCommitMessageToken
    }

    /// Clears group commit message generation state only if `token` still matches the active request.
    @discardableResult
    func finishGroupCommitMessageGeneration(token: UInt64) -> Bool {
        guard groupCommitMessageToken == token else { return false }
        generatingGroupCommitID = nil
        groupCommitMessageTask = nil
        return true
    }

    /// Cancels any active AI commit message generation for a group and invalidates its token immediately.
    func cancelGroupCommitMessageGeneration() {
        groupCommitMessageToken &+= 1
        groupCommitMessageTask?.cancel()
        groupCommitMessageTask = nil
        generatingGroupCommitID = nil
    }

    /// Registers a new live AI conversation at the head of `agentConversations` (retaining up to 20 per project).
    func registerAgentConversation(_ conversation: AgentConversation) {
        agentConversations.removeAll { $0.id == conversation.id }
        agentConversations.insert(conversation, at: 0)
        if agentConversations.count > 20 {
            let dropped = agentConversations.dropFirst(20)
            for item in dropped {
                item.followUpToken &+= 1
                item.followUpTask?.cancel()
                item.followUpTask = nil
            }
            agentConversations = Array(agentConversations.prefix(20))
        }
        switch conversation.kind {
        case .review:
            lastReviewConversationID = conversation.id
        case .grouping:
            lastGroupingConversationID = conversation.id
        }
    }

    /// Cancels all running follow-up tasks across this project's agent conversations.
    func cancelAllAgentFollowUps() {
        for conversation in agentConversations {
            conversation.followUpToken &+= 1
            conversation.followUpTask?.cancel()
            conversation.followUpTask = nil
            if let lastTurn = conversation.latestTurn, lastTurn.status.isRunning {
                conversation.finishTurn(lastTurn.id, status: .cancelled)
            }
        }
    }

    /// Starts a new AI code review run for `target`, cancelling any prior run and returning its token.
    func beginAIReview(target: AIReviewTarget) -> UInt64 {
        aiReviewTask?.cancel()
        aiReviewToken &+= 1
        aiReviewError = nil
        activeReviewTarget = target
        return aiReviewToken
    }

    /// Clears review state only if `token` still matches the active review run.
    @discardableResult
    func finishAIReview(token: UInt64) -> Bool {
        guard aiReviewToken == token else { return false }
        activeReviewTarget = nil
        aiReviewTask = nil
        activeReviewTurnID = nil
        return true
    }

    /// Cancels any active AI code review run and invalidates its token immediately.
    func cancelAIReview() {
        aiReviewToken &+= 1
        aiReviewTask?.cancel()
        aiReviewTask = nil
        activeReviewTarget = nil
        activeReviewTurnID = nil
        if let conv = activeReviewConversation, let last = conv.latestTurn, last.status.isRunning {
            conv.finishTurn(last.id, status: .cancelled)
        }
    }

    /// Clears all AI grouping sessions, selections, drafts, and error state.
    func clearAIGroups() {
        cancelAIGroupGeneration(includeGroupCommitMessage: true)
        aiGroupSessions = []
        activeGroupSessionID = nil
        aiGroupError = nil
        lastFailedGroupTarget = nil
        selectedGroupRowID = nil
        groupCollapsed.removeAll()
    }

    /// Removes only working-tree grouping sessions (leaving comparison and commit-log sessions intact).
    func removeWorkingTreeAIGroupSessions() {
        guard aiGroupSessions.contains(where: \.isCommittable) else { return }
        if case .workingTree = generatingGroupSource {
            cancelAIGroupGeneration(includeGroupCommitMessage: true)
        } else {
            cancelGroupCommitMessageGeneration()
        }
        let previousActiveID = activeGroupSessionID
        let previousIndex = previousActiveID.flatMap { id in
            aiGroupSessions.firstIndex { $0.id == id }
        }
        aiGroupSessions.removeAll { $0.isCommittable }
        if let previousActiveID, !aiGroupSessions.contains(where: { $0.id == previousActiveID }) {
            if aiGroupSessions.isEmpty {
                activeGroupSessionID = nil
            } else {
                let nextIdx = min(max(0, previousIndex ?? 0), aiGroupSessions.count - 1)
                activeGroupSessionID = aiGroupSessions[nextIdx].id
            }
            groupCollapsed.removeAll()
            selectedGroupRowID = activeAIGroupSession?.selectedGroupFilePath.map(ChangeRow.fileID)
        }
    }

    /// Captures a serializable snapshot of all active AI grouping sessions and drafts.
    func persistedAIGroupState(headOIDOverride: String? = nil) -> PersistedAIGroupState? {
        let validSessions: [AIGroupSession] = aiGroupSessions.compactMap { session in
            guard !session.result.groups.isEmpty else { return nil }
            var sanitized = session
            if session.isCommittable {
                let groupsByID = Dictionary(uniqueKeysWithValues: session.result.groups.map { ($0.id, $0) })
                var serializedDrafts: [String: String] = [:]
                for (rawID, draft) in session.groupCommitMessages {
                    guard let uuid = UUID(uuidString: rawID),
                          let group = groupsByID[uuid],
                          draft != AIHunkGrouper.defaultCommitMessage(for: group) else { continue }
                    serializedDrafts[rawID] = draft
                }
                sanitized.groupCommitMessages = serializedDrafts
                sanitized.headOID = headOIDOverride ?? status.headOID ?? session.headOID
            } else {
                sanitized.groupCommitMessages = [:]
            }
            return sanitized
        }
        guard !validSessions.isEmpty else { return nil }
        let activeID = activeGroupSessionID.flatMap { id in
            validSessions.contains(where: { $0.id == id }) ? id : nil
        } ?? validSessions.first?.id
        return PersistedAIGroupState(sessions: validSessions, activeSessionID: activeID)
    }

    /// Restores previously persisted AI grouping sessions, validating active session, group, file, hunk, and drafts.
    func restoreAIGroupState(_ state: PersistedAIGroupState) {
        var restoredSessions: [AIGroupSession] = []
        restoredSessions.reserveCapacity(state.sessions.count)

        for rawSession in state.sessions where !rawSession.result.groups.isEmpty {
            var session = rawSession
            let groupsByID = Dictionary(uniqueKeysWithValues: session.result.groups.map { ($0.id, $0) })
            if session.isCommittable {
                var restoredDrafts: [String: String] = [:]
                for (rawID, draft) in session.groupCommitMessages {
                    guard let uuid = UUID(uuidString: rawID),
                          let group = groupsByID[uuid],
                          draft != AIHunkGrouper.defaultCommitMessage(for: group) else { continue }
                    restoredDrafts[rawID] = draft
                }
                session.groupCommitMessages = restoredDrafts
            } else {
                session.groupCommitMessages = [:]
            }

            let activeGroup = session.selectedGroupID.flatMap { groupsByID[$0] } ?? session.result.groups.first
            session.selectedGroupID = activeGroup?.id

            if let activeGroup {
                let matchedFile = session.selectedGroupFilePath.flatMap { path in
                    activeGroup.files.first { $0.path == path } ?? activeGroup.files.first
                }
                if let file = matchedFile {
                    session.selectedGroupFilePath = file.path
                    if let savedHunk = session.selectedGroupHunkIndex, file.hunkIndices.contains(savedHunk) {
                        session.selectedGroupHunkIndex = savedHunk
                    } else {
                        session.selectedGroupHunkIndex = file.hunkIndices.first ?? 0
                    }
                } else {
                    session.selectedGroupFilePath = nil
                    session.selectedGroupHunkIndex = nil
                }
            } else {
                session.selectedGroupFilePath = nil
                session.selectedGroupHunkIndex = nil
            }
            restoredSessions.append(session)
        }

        guard !restoredSessions.isEmpty else { return }
        aiGroupSessions = restoredSessions
        aiGroupError = nil
        groupCollapsed.removeAll()

        let resolvedActiveID = state.activeSessionID.flatMap { id in
            restoredSessions.contains(where: { $0.id == id }) ? id : nil
        } ?? restoredSessions.first?.id
        activeGroupSessionID = resolvedActiveID
        selectedGroupRowID = activeAIGroupSession?.selectedGroupFilePath.map(ChangeRow.fileID)
    }

    /// O(1) lookup of a working-tree `FileChange` by repository-relative path, cached per `changesVersion`.
    func change(forPath path: String) -> FileChange? {
        if let cached = cachedChangesByPath {
            return cached[path]
        }
        let dict = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        cachedChangesByPath = dict
        return dict[path]
    }

    /// Currently active AI group within `activeAIGroupSession`.
    var activeAIGroup: AIHunkGroup? {
        activeAIGroupSession?.activeGroup
    }

    /// Returns the resolved group filter belonging to the currently selected AI group for `path`,
    /// or `nil` when not viewing the Groups tab, browsing a plain file, or when `path` is not part of the active group.
    func highlightedGroupHunks(for path: String) -> GroupHunkFilter? {
        guard tab == .groups,
              browsedPath == nil,
              let session = activeAIGroupSession,
              let groupID = session.selectedGroupID ?? session.activeGroup?.id else {
            return nil
        }
        return groupHunkFilters(for: session.id, groupID: groupID)[path]
    }

    private func groupHunkFilters(for sessionID: UUID, groupID: UUID) -> [String: GroupHunkFilter] {
        let key = SessionGroupKey(sessionID: sessionID, groupID: groupID)
        if let cached = cachedGroupHunkFilters[key] {
            return cached
        }
        guard let session = aiGroupSession(id: sessionID),
              let group = session.result.groups.first(where: { $0.id == groupID }) else {
            return [:]
        }
        let allGroups = session.result.groups
        let built = Dictionary(
            group.files.map { ($0.path, $0.hunkFilter(groupID: groupID, in: allGroups)) },
            uniquingKeysWith: { first, second in first.merged(with: second) }
        )
        cachedGroupHunkFilters[key] = built
        return built
    }

    private func resolvedFileChange(for path: String, in session: AIGroupSession) -> FileChange {
        if session.isCommittable, let live = change(forPath: path) {
            return live
        }
        return session.change(forPath: path)
            ?? FileChange(path: path, oldPath: nil, kind: .modified, additions: nil, deletions: nil)
    }

    /// Returns the cached `GroupChangesSnapshot` for the active AI group, avoiding O(N*M) lookups
    /// and repeated `ChangeTree.rows` builds across SwiftUI redraws and project switches.
    func groupChangesSnapshot(flat: Bool) -> GroupChangesSnapshot? {
        guard let session = activeAIGroupSession,
              let group = session.activeGroup else { return nil }
        let key = GroupSnapshotKey(
            aiGroupVersion: aiGroupVersion,
            changesVersion: changesVersion,
            sessionID: session.id,
            groupID: group.id,
            flat: flat,
            collapsed: groupCollapsed
        )
        if let cached = cachedGroupSnapshot, cached.key == key {
            return cached.snapshot
        }

        var groupChanges: [FileChange] = []
        groupChanges.reserveCapacity(group.files.count)
        var hunksByPath: [String: [Int]] = [:]
        hunksByPath.reserveCapacity(group.files.count)
        var totalAdditions = 0
        var totalDeletions = 0

        for file in group.files {
            let resolved = resolvedFileChange(for: file.path, in: session)
            groupChanges.append(resolved)
            hunksByPath[file.path] = file.hunkIndices
            totalAdditions += resolved.additions ?? 0
            totalDeletions += resolved.deletions ?? 0
        }

        let rows = ChangeTree.rows(
            changes: groupChanges,
            flat: flat,
            collapsed: groupCollapsed,
            filter: "",
            splitUnversioned: false
        )
        let folderIDs: Set<String> = flat ? [] : Self.commitFolderIDs(for: groupChanges)

        let snapshot = GroupChangesSnapshot(
            sessionID: session.id,
            isCommittable: session.isCommittable,
            group: group,
            changes: groupChanges,
            rows: rows,
            hunksByPath: hunksByPath,
            folderIDs: folderIDs,
            totalAdditions: totalAdditions,
            totalDeletions: totalDeletions
        )
        cachedGroupSnapshot = (key, snapshot)
        return snapshot
    }

    /// Files of `group` in the same display order used by the bottom changes tree/list.
    func orderedGroupFiles(for group: AIHunkGroup, in session: AIGroupSession? = nil, flat: Bool) -> [AIHunkGroupFile] {
        guard !group.files.isEmpty else { return [] }
        let targetSession = session ?? activeAIGroupSession
        let byPath = Dictionary(group.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let groupChanges = group.files.map { file in
            if let targetSession {
                return resolvedFileChange(for: file.path, in: targetSession)
            }
            return change(forPath: file.path)
                ?? FileChange(path: file.path, oldPath: nil, kind: .modified, additions: nil, deletions: nil)
        }
        let ordered = ChangeTree.orderedFiles(changes: groupChanges, flat: flat, filter: "", splitUnversioned: false)
        return ordered.compactMap { byPath[$0.path] }
    }

    /// Builds the exact `DiffRequest` for opening `filePath` inside `session`.
    func diffRequest(for filePath: String, in session: AIGroupSession, ignoreWhitespace: Bool) -> DiffRequest? {
        switch session.source {
        case .workingTree:
            if let live = change(forPath: filePath) {
                return request(for: live, ignoreWhitespace: ignoreWhitespace)
            }
            if !hasLoaded, let snap = session.change(forPath: filePath) {
                return request(for: snap, ignoreWhitespace: ignoreWhitespace)
            }
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(filePath).path) {
                return DiffRequest(root: url, path: filePath, oldPath: nil, kind: nil, source: .file)
            }
            return nil

        case .comparison(let comp):
            let resolved = session.change(forPath: filePath)
                ?? FileChange(path: filePath, oldPath: nil, kind: .modified, additions: nil, deletions: nil)
            var source: DiffRequest.Source = comp.headHash.map { .commit(hash: $0, parent: comp.baseHash) }
                ?? .worktree(base: comp.baseHash)
            if comp.isStash, resolved.kind == .untracked, let untracked = comp.stashUntrackedHash {
                source = .commit(hash: untracked, parent: comp.baseHash)
            }
            return DiffRequest(
                root: url,
                path: resolved.path,
                oldPath: resolved.oldPath,
                kind: resolved.kind,
                source: source,
                ignoreWhitespace: ignoreWhitespace
            )

        case .commits(let commits):
            let resolved = session.change(forPath: filePath)
                ?? FileChange(path: filePath, oldPath: nil, kind: .modified, additions: nil, deletions: nil)
            if commits.isNonContiguous, let steps = commits.fileSteps[filePath], !steps.isEmpty {
                if steps.count == 1 {
                    let step = steps[0]
                    return DiffRequest(
                        root: url,
                        path: step.path,
                        oldPath: step.oldPath,
                        kind: step.kind,
                        source: .commit(hash: step.hash, parent: step.parent),
                        ignoreWhitespace: ignoreWhitespace
                    )
                }
                return DiffRequest(
                    root: url,
                    path: resolved.path,
                    oldPath: resolved.oldPath,
                    kind: resolved.kind,
                    source: .commitSteps(steps),
                    ignoreWhitespace: ignoreWhitespace
                )
            }
            guard let newestHash = commits.commitHashes.first else { return nil }
            return DiffRequest(
                root: url,
                path: resolved.path,
                oldPath: resolved.oldPath,
                kind: resolved.kind,
                source: .commit(hash: newestHash, parent: commits.oldestParentHash),
                ignoreWhitespace: ignoreWhitespace
            )
        }
    }

    func collapseAllGroupFolders(flat: Bool) {
        guard let snapshot = groupChangesSnapshot(flat: flat) else { return }
        groupCollapsed = snapshot.folderIDs
    }

    func expandAllGroupFolders() {
        groupCollapsed.removeAll()
    }

    /// "main", "origin/main", "v1.0" for the Log's branch filter.
    var logRefLabel: String? {
        logRef.map { ref in
            for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where ref.hasPrefix(prefix) {
                return String(ref.dropFirst(prefix.count))
            }
            return ref
        }
    }
    var branchLabel: String {
        status.branch ?? (status.headOID.map { String($0.prefix(7)) } ?? (status.isInitial ? L("no commits", "无提交") : "—"))
    }

    // MARK: Watching and refresh

    func startWatching() {
        guard watcher == nil, !needsAccess, !isDormant else { return }
        var extraGitRoots: [URL] = []
        if let dirs = Git.resolveLocalGitDirectories(in: url) {
            if gitDirectory == nil { gitDirectory = dirs.gitDir }
            extraGitRoots.append(dirs.gitDir)
            extraGitRoots.append(dirs.commonDir.appendingPathComponent("refs"))
        } else if let gitDirectory {
            extraGitRoots.append(gitDirectory)
        }
        let coalescer = LSPWatchedFileCoalescer(root: url) { lspEvents in
            await LSPManager.shared.didChangeWatchedFiles(lspEvents)
        }
        self.lspFileCoalescer = coalescer
        watcher = FileWatcher(
            root: url,
            extraGitRoots: extraGitRoots,
            shouldTrackFileEvent: { path in
                guard AppEnvironment.hasLSP else { return false }
                return coalescer.shouldTrack(path: path)
            },
            onFileEvents: { events in
                guard AppEnvironment.hasLSP, !events.isEmpty else { return }
                coalescer.enqueue(events)
            },
            onStructureChange: { [weak self] in
                let project = self
                DispatchQueue.main.async {
                    guard let self = project else { return }
                    self.markFileIndexStale()
                    self.treeForceReload = true
                }
            }
        ) { [weak self] _, gitStateChanged in
            let project = self
            DispatchQueue.main.async {
                guard let self = project else { return }
                if gitStateChanged {
                    self.markFileIndexStale()
                    self.markLogStale(includeActiveTab: !self.commits.isEmpty || self.isLoadingLog)
                }
                self.scheduleRefresh()
            }
        }
    }

    func stopWatching() {
        lspFileCoalescer?.cancel()
        lspFileCoalescer = nil
        watcher?.stop()
        watcher = nil
    }

    /// Cancels all in-flight asynchronous tasks and clears persistence/refresh callbacks
    /// so a removed project can never write back stale state or trigger side effects.
    func cancelPendingOperations() {
        onLogStateChanged = nil
        onRefreshed = nil
        onInclusionChanged = nil

        refreshQueued = false
        refreshScheduled = false
        needsRefreshWhenVisible = false
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false

        logTask?.cancel()
        logTask = nil
        logLoadGeneration &+= 1
        isLoadingLog = false

        logAuthorsTask?.cancel()
        logAuthorsTask = nil
        isLoadingLogAuthors = false

        commitTask?.cancel()
        commitTask = nil
        commitLoadGeneration += 1
        loadingCommitSelectionIDs = nil
        pendingCommitCompletions.removeAll()
        isLoadingCommit = false

        compareTask?.cancel()
        compareTask = nil
        isLoadingCompare = false

        fileIndexTask?.task.cancel()
        fileIndexTask = nil

        treeReloadQueued = false
        treeTask?.cancel()
        treeTask = nil
        isLoadingTree = false

        treeFilterCancelFlag?.cancel()
        treeFilterCancelFlag = nil
        treeFilterTask?.cancel()
        treeFilterTask = nil

        activityTask?.cancel()
        activityTask = nil
        activity = nil
        activityCancellable = false

        cancelCommitMessageGeneration()
        cancelAIGroupGeneration(includeGroupCommitMessage: true)
        cancelAIReview()
        cancelAllAgentFollowUps()
    }

    @ObservationIgnored var logStale = false
    @ObservationIgnored private var logMutationGeneration: UInt64 = 0
    @ObservationIgnored private var cachedCommonDirKey: String?

    /// Whether the active Log tab should load (either still empty and idle, or explicitly marked stale).
    var needsLogLoad: Bool { (commits.isEmpty && !isLoadingLog) || logStale }

    /// Canonical path of the Git common directory shared by this project and its linked worktrees.
    var commonDirKey: String {
        if let cachedCommonDirKey { return cachedCommonDirKey }
        if let local = Git.resolveLocalGitDirectories(in: url) {
            let key = local.commonDir.standardizedFileURL.resolvingSymlinksInPath().path
            cachedCommonDirKey = key
            return key
        }
        return Git.canonicalCommonDirKey(for: url)
    }

    /// Marks cached commit history as stale so switching to the Log tab (or finishing a refresh) reloads it.
    func markLogStale(includeActiveTab: Bool = true) {
        logAuthorsScopeKey = nil
        markInactiveLogTabsStale()
        guard includeActiveTab else { return }
        logMutationGeneration &+= 1
        logStale = true
    }

    /// Reloads the active Log tab after Git history or branch references changed, preserving loaded depth
    /// and any surviving selection without resurrecting rewritten commits or hijacking scroll position.
    func reloadLogAfterGitChange() {
        loadLog(
            reset: true,
            atLeast: max(Self.logPageSize, min(commits.count, 2000))
        )
    }

    struct GitMetadataRefreshProbe: Sendable {
        let projectID: UUID
        let rootURL: URL
        let gitDirectory: URL?
        let lastRefresh: Date
    }

    /// Captures immutable inputs so git metadata freshness checks can run off the main thread.
    func gitMetadataRefreshProbe(allowDormant: Bool = false) -> GitMetadataRefreshProbe? {
        guard lastRefresh > .distantPast, !needsAccess, allowDormant || !isDormant else { return nil }
        return GitMetadataRefreshProbe(
            projectID: id,
            rootURL: url,
            gitDirectory: gitDirectory,
            lastRefresh: lastRefresh
        )
    }

    /// Background-safe check for whether a repository's git index or HEAD changed since `lastRefresh`.
    nonisolated static func hasNewerGitMetadata(at root: URL, gitDirectory: URL?, since lastRefresh: Date) -> Bool {
        guard lastRefresh > .distantPast else { return false }
        let resolvedGitDir = gitDirectory ?? Git.resolveLocalGitDirectories(in: root)?.gitDir
        guard let gitDir = resolvedGitDir else { return false }
        let fm = FileManager.default
        let candidates = [
            gitDir.appendingPathComponent("index").path,
            gitDir.appendingPathComponent("HEAD").path,
            gitDir.appendingPathComponent("logs/HEAD").path,
        ]
        for path in candidates {
            if let mtime = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
               mtime > lastRefresh {
                return true
            }
        }
        return false
    }

    /// Returns whether this project's git index or HEAD changed since its last status refresh.
    func hasNewerGitMetadataThanLastRefresh() -> Bool {
        Self.hasNewerGitMetadata(at: url, gitDirectory: gitDirectory, since: lastRefresh)
    }

    /// Coalesces bursts of file events (a build can produce thousands) into at most ~1 refresh/second.
    func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        let delay = max(0.25, 1.0 - Date().timeIntervalSince(lastRefresh))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            if self.isVisibleProvider() {
                self.refresh()
            } else {
                self.needsRefreshWhenVisible = true
            }
        }
    }

    func refresh(allowDormant: Bool = false) {
        guard !needsAccess, allowDormant || !isDormant else { return }
        if refreshTask != nil {
            refreshQueued = true
            return
        }
        isRefreshing = true
        needsRefreshWhenVisible = false
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if self.gitDirectory == nil { self.gitDirectory = await Git.gitDirectory(in: self.url) }
                guard !Task.isCancelled else { return }
                let fresh = try await Git.status(in: self.url, gitDirectory: self.gitDirectory)
                guard !Task.isCancelled else { return }
                // A merge that stopped for conflicts has its commit message ready; it goes in the box, as in the IDE.
                if fresh.operation == .merge, self.status.operation != .merge,
                   self.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let directory = self.gitDirectory, let prepared = Git.preparedMessage(in: directory) {
                    self.commitMessage = prepared
                    self.prefilledMessage = prepared
                } else if fresh.operation != .merge, let prefilled = self.prefilledMessage {
                    if self.commitMessage == prefilled { self.commitMessage = "" }
                    self.prefilledMessage = nil
                }
                if fresh != self.status { self.status = fresh }
                if fresh.conflictCount == 0 {
                    self.dismissedConflictSignature = nil
                }
                // Ticks of files that are no longer changed mean nothing, and must not come back if the file changes again.
                let paths = Set(fresh.changes.map(\.path))
                if self.commitOverrides.keys.contains(where: { !paths.contains($0) }) {
                    self.commitOverrides = self.commitOverrides.filter { paths.contains($0.key) }
                }
                if self.excludedLines.keys.contains(where: { !paths.contains($0) }) {
                    self.excludedLines = self.excludedLines.filter { paths.contains($0.key) }
                }
                self.errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            self.hadLoadedBeforeLastRefresh = self.hasLoaded
            self.hasLoaded = true
            self.isRefreshing = false
            self.lastRefresh = Date()
            self.refreshTask = nil
            if self.logStale, self.tab == .log {
                self.reloadLogAfterGitChange()
            }
            // Files edited, or a commit made: what differs from the commit compared with changes too.
            // Two commits compared with each other stay as they are.
            if let comparison = self.comparison, comparison.other == nil { self.loadComparison() }
            self.onRefreshed?(self)
            if self.refreshQueued {
                self.refreshQueued = false
                self.scheduleRefresh()
            }
        }
    }

    /// Refreshes git status immediately and awaits completion so external-open callers inspect up-to-date `changes`.
    func refreshAndWait() async {
        guard !needsAccess, !isDormant else { return }
        if let running = refreshTask {
            await running.value
        }
        refreshQueued = false
        refresh()
        if let running = refreshTask {
            await running.value
        }
    }

    // MARK: Requests

    func request(for change: FileChange, ignoreWhitespace: Bool) -> DiffRequest {
        let base = change.kind == .conflicted ? conflictBase.rev : (status.isInitial ? Git.emptyTree : "HEAD")
        return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                           source: .worktree(base: base), ignoreWhitespace: ignoreWhitespace)
    }

    func request(for change: FileChange, in commit: Commit, ignoreWhitespace: Bool) -> DiffRequest {
        DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                    source: .commit(hash: commit.hash, parent: commit.parents.first), ignoreWhitespace: ignoreWhitespace)
    }

    /// Diff request for `change` across `commits` (ordered newest first): for one commit, against its first parent;
    /// for contiguous commits, from the oldest commit's first parent to the newest commit; for non-contiguous
    /// selections, only the selected commits' steps for this file.
    func request(for change: FileChange, in commits: [Commit], ignoreWhitespace: Bool) -> DiffRequest? {
        guard let newest = commits.first, let oldest = commits.last else { return nil }
        if commitSelectionIsNonContiguous, let steps = commitFileSteps[change.path], !steps.isEmpty {
            if steps.count == 1 {
                let step = steps[0]
                return DiffRequest(root: url, path: step.path, oldPath: step.oldPath, kind: step.kind,
                                   source: .commit(hash: step.hash, parent: step.parent), ignoreWhitespace: ignoreWhitespace)
            }
            return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                               source: .commitSteps(steps), ignoreWhitespace: ignoreWhitespace)
        }
        return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                           source: .commit(hash: newest.hash, parent: oldest.parents.first), ignoreWhitespace: ignoreWhitespace)
    }

    var selectedCommit: Commit? {
        guard let id = selectedCommitID else { return nil }
        return commits.first { $0.id == id }
    }

    /// Selected commits in list order (newest first).
    var selectedCommits: [Commit] {
        if !selectedCommitIDs.isEmpty {
            let ordered = commits.filter { selectedCommitIDs.contains($0.id) }
            if !ordered.isEmpty { return ordered }
        }
        return selectedCommit.map { [$0] } ?? []
    }

    /// Ordered hashes of the active commit selection, for observing single and multi-selection changes together.
    var commitSelectionIDs: [String] {
        selectedCommits.map(\.id)
    }

    // MARK: Log & Log Tabs

    /// Updates `selectedCommitIDs` before `selectedCommitID` so `selectedCommitID.didSet` never drops multi-selection.
    func setCommitSelection(primary: String?, ids: Set<String>) {
        var normalized = ids
        if let primary {
            normalized.insert(primary)
        }
        let resolvedPrimary = primary ?? normalized.first
        if selectedCommitIDs != normalized {
            selectedCommitIDs = normalized
        }
        if selectedCommitID != resolvedPrimary {
            selectedCommitID = resolvedPrimary
        }
    }

    /// Returns the live snapshot for the active Log tab, or the stored snapshot for any inactive tab.
    func liveLogTabSnapshot(for id: UUID) -> LogTab {
        guard id == activeLogTabID else {
            return logTabs.first(where: { $0.id == id }) ?? LogTab(id: id)
        }
        let stored = logTabs.first(where: { $0.id == id })
        return LogTab(
            id: id,
            history: history,
            logQuery: logQuery,
            logAuthors: logAuthors,
            logAllBranches: logAllBranches,
            logRef: logRef,
            selectedCommitID: selectedCommitID,
            selectedCommitIDs: selectedCommitIDs,
            selectedCommitFileID: selectedCommitFileID,
            commitCollapsed: commitCollapsed,
            needsSelectionRestore: needsLogSelectionRestore,
            commits: commits,
            historyPaths: historyPaths,
            hasMoreCommits: hasMoreCommits,
            commitFiles: commitFiles,
            commitSelectionIsNonContiguous: commitSelectionIsNonContiguous,
            commitFileSteps: commitFileSteps,
            commitSkippedMergeCount: commitSkippedMergeCount,
            commitBody: commitBody,
            loadedCommitSelectionIDs: loadedCommitSelectionIDs,
            hasLoadedCommitSelection: hasLoadedCommitSelection,
            isStale: logStale || (stored?.isStale ?? false)
        )
    }

    /// Writes the Project's active Log properties into `logTabs` for `activeLogTabID`.
    func syncActiveLogTabFromLive() {
        let snapshot = liveLogTabSnapshot(for: activeLogTabID)
        if let index = logTabs.firstIndex(where: { $0.id == activeLogTabID }) {
            logTabs[index] = snapshot
        } else {
            logTabs.append(snapshot)
        }
    }

    /// Loads `tab` into the Project's live Log properties and cancels any previous tab's in-flight tasks.
    func applyLogTabToLive(_ tab: LogTab) {
        logTask?.cancel()
        logTask = nil
        logLoadGeneration &+= 1
        isLoadingLog = false

        logAuthorsTask?.cancel()
        logAuthorsTask = nil
        isLoadingLogAuthors = false
        logAuthorsScopeKey = nil

        commitTask?.cancel()
        commitTask = nil
        commitLoadGeneration += 1
        loadingCommitSelectionIDs = nil
        pendingCommitCompletions.removeAll()
        isLoadingCommit = false

        activeLogTabID = tab.id
        history = tab.history
        historyPaths = tab.historyPaths
        logQuery = tab.logQuery
        logAuthors = tab.logAuthors
        logAllBranches = tab.logAllBranches
        logRef = tab.logRef
        commits = tab.commits
        hasMoreCommits = tab.hasMoreCommits
        commitFiles = tab.commitFiles
        commitSelectionIsNonContiguous = tab.commitSelectionIsNonContiguous
        commitFileSteps = tab.commitFileSteps
        commitSkippedMergeCount = tab.commitSkippedMergeCount
        commitBody = tab.commitBody
        selectedCommitFileID = tab.selectedCommitFileID
        commitCollapsed = tab.commitCollapsed
        loadedCommitSelectionIDs = tab.loadedCommitSelectionIDs
        hasLoadedCommitSelection = tab.hasLoadedCommitSelection
        needsLogSelectionRestore = tab.needsSelectionRestore
        logStale = tab.isStale

        setCommitSelection(primary: tab.selectedCommitID, ids: tab.selectedCommitIDs)
        logRevealToken &+= 1
    }

    /// Returns cached commit graph rows and lane count for the active Log commits, recomputing only when `commits` or filter mode changes.
    func logGraph() -> (rows: [GraphRow], laneCount: Int) {
        let currentCommits = commits
        let isFiltered = history != nil
            || !logQuery.trimmingCharacters(in: .whitespaces).isEmpty
            || !logAuthors.isEmpty
        if let cached = cachedLogGraph,
           cached.version == logGraphVersion,
           cached.isFiltered == isFiltered {
            return (cached.rows, cached.laneCount)
        }
        let rows = CommitGraph.layout(currentCommits, knownParentsOnly: isFiltered)
        let laneCount = min(GitGraphModel.maxLanes, max(1, rows.lazy.map(\.width).max() ?? 1))
        cachedLogGraph = (logGraphVersion, isFiltered, rows, laneCount)
        return (rows, laneCount)
    }

    /// Switches to another Log tab if it exists and is not already active.
    @discardableResult
    func switchLogTab(to id: UUID) -> Bool {
        guard id != activeLogTabID,
              let targetIndex = logTabs.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let outgoingID = activeLogTabID
        syncActiveLogTabFromLive()
        logTabMRU.removeAll { $0 == outgoingID || $0 == id }
        logTabMRU.append(outgoingID)
        applyLogTabToLive(logTabs[targetIndex])
        return true
    }

    /// Appends `tab` to `logTabs` and activates it, preserving the outgoing tab in MRU order.
    func addAndActivateLogTab(_ tab: LogTab) {
        let outgoingID = activeLogTabID
        syncActiveLogTabFromLive()
        logTabMRU.removeAll { $0 == outgoingID || $0 == tab.id }
        logTabMRU.append(outgoingID)
        logTabs.append(tab)
        applyLogTabToLive(tab)
    }

    /// Closes `id` (or resets the sole tab to a clean default Log tab).
    func closeLogTab(_ id: UUID) -> (changedActive: Bool, resetOnlyTab: Bool) {
        syncActiveLogTabFromLive()
        guard let index = logTabs.firstIndex(where: { $0.id == id }) else {
            return (false, false)
        }
        if logTabs.count == 1 {
            let fresh = LogTab()
            logTabs = [fresh]
            logTabMRU.removeAll()
            applyLogTabToLive(fresh)
            return (true, true)
        }
        let wasActive = (id == activeLogTabID)
        logTabs.remove(at: index)
        logTabMRU.removeAll { $0 == id }
        if wasActive {
            let nextID = logTabMRU.last(where: { candidate in logTabs.contains { $0.id == candidate } })
                ?? logTabs[max(0, index - 1)].id
            if let nextTab = logTabs.first(where: { $0.id == nextID }) {
                applyLogTabToLive(nextTab)
            }
            return (true, false)
        }
        return (false, false)
    }

    func markInactiveLogTabsStale() {
        for index in logTabs.indices where logTabs[index].id != activeLogTabID && !logTabs[index].commits.isEmpty {
            logTabs[index].isStale = true
        }
    }

    func persistedLogState() -> PersistedLogState? {
        syncActiveLogTabFromLive()
        if tab == .changes, logTabs.count == 1, !logTabs[0].hasPersistableState {
            return nil
        }
        return PersistedLogState(
            activeProjectTab: tab.rawValue,
            activeTabID: activeLogTabID,
            tabs: logTabs.map { $0.persisted() }
        )
    }

    func restoreLogState(_ state: PersistedLogState) {
        guard !state.tabs.isEmpty else { return }
        let restored = state.tabs.map { LogTab(persisted: $0) }
        logTabs = restored
        logTabMRU.removeAll()
        let activeTab = state.activeTabID.flatMap { targetID in restored.first { $0.id == targetID } } ?? restored[0]
        applyLogTabToLive(activeTab)
        if let rawTab = state.activeProjectTab {
            let decoded = ProjectTab(rawValue: rawTab)
            let resolved: ProjectTab = if let decoded, !(AppEnvironment.isAppStore && decoded == .groups) {
                decoded
            } else {
                .changes
            }
            tab = resolved
            if resolved != .changes {
                hasUserChosenTab = true
            }
        }
    }

    func toggleLogAuthor(_ author: AuthorFilter) {
        needsLogSelectionRestore = false
        if let index = logAuthors.firstIndex(of: author) {
            logAuthors.remove(at: index)
        } else {
            logAuthors.append(author)
        }
        onLogStateChanged?(self)
        loadLog(reset: true)
    }

    func addLogAuthors(_ authors: [AuthorFilter]) {
        let existing = Set(logAuthors)
        let additions = authors.filter { !existing.contains($0) }
        guard !additions.isEmpty else { return }
        needsLogSelectionRestore = false
        logAuthors.append(contentsOf: additions)
        onLogStateChanged?(self)
        loadLog(reset: true)
    }

    func removeLogAuthor(_ author: AuthorFilter) {
        let countBefore = logAuthors.count
        logAuthors.removeAll { $0 == author }
        if logAuthors.count != countBefore {
            needsLogSelectionRestore = false
            onLogStateChanged?(self)
            loadLog(reset: true)
        }
    }

    func clearLogAuthors() {
        guard !logAuthors.isEmpty else { return }
        needsLogSelectionRestore = false
        logAuthors.removeAll()
        onLogStateChanged?(self)
        loadLog(reset: true)
    }

    func loadLogAuthors(force: Bool = false) {
        let scopeKey = [
            status.headOID ?? "",
            logAllBranches ? "1" : "0",
            logRef ?? "",
            history?.path ?? "",
            history?.rev ?? "",
            history?.lines.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "",
        ].joined(separator: "\u{1F}")
        if !force, logAuthorsScopeKey == scopeKey, !availableLogAuthors.isEmpty, !logStale {
            return
        }
        logAuthorsTask?.cancel()
        isLoadingLogAuthors = true
        let all = logAllBranches
        let ref = logRef
        let history = self.history
        let knownPaths = historyPaths
        logAuthorsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result: [LogAuthor]
            if let history {
                let scopeAll = history.rev == "HEAD" && all
                let scopeRef: String? = history.rev != "HEAD" ? history.rev : (scopeAll ? nil : ref)
                let paths = Array(Set(knownPaths.values).union([history.path])).sorted()
                result = (try? await Git.authors(in: self.url, allBranches: scopeAll, ref: scopeRef, paths: paths)) ?? []
            } else {
                result = (try? await Git.authors(in: self.url, allBranches: all, ref: ref)) ?? []
            }
            if Task.isCancelled { return }
            self.availableLogAuthors = result
            self.logAuthorsScopeKey = scopeKey
            self.isLoadingLogAuthors = false
        }
    }

    /// - Parameters:
    ///   - atLeast: load this many commits in one go, so a commit picked further down (in the Git graph) is in the list.
    ///   - restorePrimary: optional primary commit hash to preserve/locate after resetting.
    ///   - restoreSelection: optional full commit hash set to preserve/locate after resetting.
    ///   - completion: runs once the page is in place, unless a newer load replaced this one.
    func loadLog(
        reset: Bool,
        atLeast: Int = 0,
        restorePrimary: String? = nil,
        restoreSelection: Set<String> = [],
        completion: (() -> Void)? = nil
    ) {
        if isLoadingLog, !reset { return }
        logTask?.cancel()
        logLoadGeneration &+= 1
        let generation = logLoadGeneration
        let mutationGeneration = logMutationGeneration
        let targetTabID = activeLogTabID
        isLoadingLog = true
        if reset {
            logStale = false
            logAuthorsScopeKey = nil
        }

        let skip = reset ? 0 : commits.count
        let query = logQuery, authors = logAuthors, all = logAllBranches, ref = logRef, history = self.history
        let initialLimit = max(Self.logPageSize, atLeast)
        let knowsPaths = !historyPaths.isEmpty

        let desiredPrimary = reset ? (restorePrimary ?? (needsLogSelectionRestore ? selectedCommitID : nil)) : nil
        var desiredSelection: Set<String> = reset
            ? (!restoreSelection.isEmpty ? restoreSelection : (needsLogSelectionRestore ? selectedCommitIDs : []))
            : []
        if let desiredPrimary {
            desiredSelection.insert(desiredPrimary)
        }

        let repoURL = url

        func fetchPage(pageLimit: Int, needsPaths: Bool) async -> (commits: [Commit], paths: [String: String]) {
            if let history {
                if let lines = history.lines {
                    async let loadedCommits = Git.lineHistory(history.path, lines: lines, rev: history.rev, in: repoURL,
                                                              skip: skip, limit: pageLimit, query: query, authors: authors)
                    // `git log -L` cannot name the file in each commit; the file's own history can.
                    let loadedPaths: [String: String]
                    if needsPaths {
                        loadedPaths = (try? await Git.fileHistory(history.path, in: repoURL, skip: 0, limit: 5000, scope: [history.rev]))?.paths ?? [:]
                    } else {
                        loadedPaths = [:]
                    }
                    return ((try? await loadedCommits) ?? [], loadedPaths)
                } else {
                    let scope = history.rev != "HEAD" ? [history.rev] : (all ? Git.allBranchesScope(includeInternalRefs: false) : (ref.map { [$0] } ?? []))
                    let result = try? await Git.fileHistory(history.path, in: repoURL, skip: skip, limit: pageLimit,
                                                            query: query, authors: authors, scope: scope)
                    return (result?.commits ?? [], result?.paths ?? [:])
                }
            } else {
                let loaded = (try? await Git.log(in: repoURL, skip: skip, limit: pageLimit, query: query, authors: authors,
                                                 allBranches: all, ref: ref)) ?? []
                return (loaded, [:])
            }
        }

        logTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var effectiveLimit = initialLimit
            let first = await fetchPage(pageLimit: effectiveLimit, needsPaths: reset || !knowsPaths)
            if Task.isCancelled || self.logLoadGeneration != generation || self.activeLogTabID != targetTabID { return }

            var page = first.commits
            var paths = first.paths
            var rawPageCount = page.count

            if reset, !desiredSelection.isEmpty {
                var missing = desiredSelection.subtracting(Set(page.map(\.hash)))
                if !missing.isEmpty, rawPageCount >= effectiveLimit, effectiveLimit < 2000 {
                    effectiveLimit = 2000
                    let deeper = await fetchPage(pageLimit: effectiveLimit, needsPaths: false)
                    if Task.isCancelled || self.logLoadGeneration != generation || self.activeLogTabID != targetTabID { return }
                    page = deeper.commits
                    if !deeper.paths.isEmpty { paths = deeper.paths }
                    rawPageCount = page.count
                    missing = desiredSelection.subtracting(Set(page.map(\.hash)))
                }
                if !missing.isEmpty {
                    var extra = await Git.commits(hashes: Array(missing), in: repoURL)
                    if Task.isCancelled || self.logLoadGeneration != generation || self.activeLogTabID != targetTabID { return }
                    if !authors.isEmpty {
                        let allowed = Set(authors)
                        extra = extra.filter { allowed.contains(AuthorFilter.from($0)) }
                    }
                    let existing = Set(page.map(\.hash))
                    let uniqueExtra = extra.filter { !existing.contains($0.hash) }.sorted { $0.date > $1.date }
                    if !uniqueExtra.isEmpty {
                        if history != nil {
                            page.insert(contentsOf: uniqueExtra, at: 0)
                        } else {
                            page.append(contentsOf: uniqueExtra)
                        }
                    }
                }
            }

            if reset { self.historyPaths = paths } else { self.historyPaths.merge(paths) { old, _ in old } }
            if reset {
                self.commits = page
            } else {
                let known = Set(self.commits.map(\.hash))
                self.commits += page.filter { !known.contains($0.hash) }
            }
            self.hasMoreCommits = rawPageCount >= effectiveLimit
            self.isLoadingLog = false
            let becameStaleWhileLoading = self.logMutationGeneration != mutationGeneration
            let nextStale = reset ? becameStaleWhileLoading : (self.logStale || becameStaleWhileLoading)
            self.logStale = nextStale
            self.needsLogSelectionRestore = false

            if reset {
                if !desiredSelection.isEmpty {
                    let known = Set(self.commits.map(\.id))
                    let surviving = desiredSelection.intersection(known)
                    if !surviving.isEmpty {
                        let resolvedPrimary = (desiredPrimary.flatMap { surviving.contains($0) ? $0 : nil })
                            ?? self.commits.first(where: { surviving.contains($0.id) })?.id
                        self.setCommitSelection(primary: resolvedPrimary, ids: surviving)
                        if self.loadedCommitSelectionIDs != surviving {
                            self.clearCommitSelectionDetails(preserveSelectionMetadata: true)
                        }
                        self.logRevealToken &+= 1
                    } else {
                        let firstID = self.commits.first?.id
                        self.setCommitSelection(primary: firstID, ids: firstID.map { [$0] } ?? [])
                        self.clearCommitSelectionDetails()
                    }
                } else if self.selectedCommitID == nil && self.selectedCommitIDs.isEmpty {
                    self.setCommitSelection(primary: nil, ids: [])
                    self.clearCommitSelectionDetails()
                } else {
                    let known = Set(self.commits.map(\.id))
                    var surviving = self.selectedCommitIDs.intersection(known)
                    if surviving.isEmpty, let id = self.selectedCommitID, known.contains(id) {
                        surviving = [id]
                    }
                    if surviving.isEmpty {
                        self.setCommitSelection(primary: nil, ids: [])
                        self.clearCommitSelectionDetails()
                    } else {
                        let resolvedPrimary = (self.selectedCommitID.flatMap { surviving.contains($0) ? $0 : nil })
                            ?? self.commits.first(where: { surviving.contains($0.id) })?.id
                        self.setCommitSelection(primary: resolvedPrimary, ids: surviving)
                        if self.loadedCommitSelectionIDs != Set(self.commitSelectionIDs) {
                            self.clearCommitSelectionDetails()
                        }
                    }
                }
            }

            if let idx = self.logTabs.firstIndex(where: { $0.id == targetTabID }) {
                self.logTabs[idx].isStale = nextStale
            }
            self.syncActiveLogTabFromLive()
            if reset && becameStaleWhileLoading && self.tab == .log && !self.needsAccess && !self.isDormant {
                self.loadLog(
                    reset: true,
                    atLeast: max(Self.logPageSize, min(self.commits.count, 2000)),
                    completion: completion
                )
                return
            }
            completion?()
            self.onLogStateChanged?(self)
        }
    }

    private func clearCommitSelectionDetails(preserveSelectionMetadata: Bool = false) {
        commitTask?.cancel()
        commitTask = nil
        commitLoadGeneration += 1
        loadingCommitSelectionIDs = nil
        pendingCommitCompletions.removeAll()
        isLoadingCommit = false
        commitFiles = []
        commitSelectionIsNonContiguous = false
        commitFileSteps = [:]
        commitSkippedMergeCount = 0
        commitBody = ""
        if !preserveSelectionMetadata {
            selectedCommitFileID = nil
            commitCollapsed.removeAll()
        }
        loadedCommitSelectionIDs = []
        hasLoadedCommitSelection = false
    }

    /// Loads the file list of the selected commit or commit range. `completion` runs once the list is in place.
    func loadSelectedCommit(force: Bool = false, completion: @escaping () -> Void) {
        let targetTabID = activeLogTabID
        let selected = selectedCommits
        guard let primary = selected.first else {
            clearCommitSelectionDetails()
            syncActiveLogTabFromLive()
            completion()
            return
        }

        let selectionIDs = selected.map(\.id)
        let selectionSet = Set(selectionIDs)

        if !force, hasLoadedCommitSelection, loadedCommitSelectionIDs == selectionSet {
            commitTask?.cancel()
            commitTask = nil
            commitLoadGeneration += 1
            loadingCommitSelectionIDs = nil
            pendingCommitCompletions.removeAll()
            isLoadingCommit = false
            completion()
            return
        }

        if !force, isLoadingCommit, loadingCommitSelectionIDs == selectionIDs {
            pendingCommitCompletions.append(completion)
            return
        }

        commitTask?.cancel()
        commitLoadGeneration += 1
        let generation = commitLoadGeneration
        loadingCommitSelectionIDs = selectionIDs
        pendingCommitCompletions = [completion]
        isLoadingCommit = true
        let isInitialRestore = loadedCommitSelectionIDs.isEmpty

        commitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let summaryResult = Git.commitSelectionSummary(selected, in: self.url)
            async let bodyResult: String = selected.count == 1 ? Git.commitBody(primary.hash, in: self.url) : ""
            let summary = (try? await summaryResult) ?? CommitSelectionSummary(
                isNonContiguous: false, files: [], fileSteps: [:], skippedMergeCount: 0
            )
            let files = summary.files
            let body = await bodyResult
            if Task.isCancelled
                || self.commitLoadGeneration != generation
                || self.activeLogTabID != targetTabID
                || self.commitSelectionIDs != selectionIDs {
                return
            }

            self.isLoadingCommit = false
            self.loadingCommitSelectionIDs = nil
            self.commitSelectionIsNonContiguous = summary.isNonContiguous
            self.commitFileSteps = summary.fileSteps
            self.commitSkippedMergeCount = summary.skippedMergeCount
            self.commitFiles = files
            self.commitBody = body

            // Reset collapsed folders when switching to an unrelated commit selection; otherwise prune stale IDs.
            if !self.loadedCommitSelectionIDs.isEmpty && self.loadedCommitSelectionIDs.isDisjoint(with: selectionSet) {
                self.commitCollapsed.removeAll()
            } else {
                self.commitCollapsed.formIntersection(Self.commitFolderIDs(for: files))
            }
            self.loadedCommitSelectionIDs = selectionSet
            self.hasLoadedCommitSelection = true

            let keep = self.selectedCommitFileID.flatMap { id in
                files.contains { ChangeRow.fileID($0.path) == id } ? id : nil
            }
            if isInitialRestore, let keep {
                self.selectedCommitFileID = keep
            } else if let history = self.history {
                // A file's history shows that file in each commit, under whatever name it had there.
                let candidates: [String] = selected.count == 1
                    ? [self.historyPaths[primary.hash] ?? history.path, history.path]
                    : selected.compactMap { self.historyPaths[$0.hash] } + [history.path]
                if let file = files.first(where: { candidates.contains($0.path) })
                    ?? files.first(where: { f in f.oldPath.map { candidates.contains($0) } ?? false }) {
                    self.selectedCommitFileID = ChangeRow.fileID(file.path)
                } else {
                    self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(changes: files, flat: false, filter: "", splitUnversioned: false)
                        .first.map { ChangeRow.fileID($0.path) }
                }
            } else {
                self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(changes: files, flat: false, filter: "", splitUnversioned: false)
                    .first.map { ChangeRow.fileID($0.path) }
            }

            self.syncActiveLogTabFromLive()
            let completions = self.pendingCommitCompletions
            self.pendingCommitCompletions.removeAll()
            completions.forEach { $0() }
        }
    }

    /// Directory row IDs for `files` when grouped by directory (`splitUnversioned: false`).
    nonisolated static func commitFolderIDs(for files: [FileChange]) -> Set<String> {
        let rows = ChangeTree.rows(changes: files, flat: false, collapsed: [], filter: "", splitUnversioned: false)
        return Set(rows.compactMap { row -> String? in
            if case .directory = row.kind { return row.id }
            return nil
        })
    }

    var commitFolderIDs: Set<String> {
        Self.commitFolderIDs(for: commitFiles)
    }

    func collapseAllCommitFolders() {
        commitCollapsed = commitFolderIDs
        onLogStateChanged?(self)
    }

    func expandAllCommitFolders() {
        commitCollapsed.removeAll()
        onLogStateChanged?(self)
    }

    // MARK: Comparison

    /// Lists what differs from the commit compared with, resolving it again first: a branch may have moved,
    /// and a fork point moves with HEAD.
    func loadComparison() {
        guard let comparison else {
            compareTask?.cancel()
            compareChanges = []
            isLoadingCompare = false
            return
        }
        compareTask?.cancel()
        if compareChanges.isEmpty { isLoadingCompare = true }
        compareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var current = comparison
            let resolved = comparison.forkPoint
                ? await Git.mergeBase("HEAD", comparison.target, in: self.url)
                : await Git.resolveCommit(comparison.target, in: self.url)
            if let resolved { current.base = resolved }
            if let other = comparison.other, let hash = await Git.resolveCommit(other.target, in: self.url) {
                current.other?.hash = hash
            }
            let files = if let stash = comparison.stash {
                try? await Git.stashFiles(stash, in: self.url)
            } else {
                try? await Git.compareFiles(base: current.base, head: current.head, in: self.url)
            }
            guard !Task.isCancelled, let active = self.comparison, active.target == comparison.target,
                  active.forkPoint == comparison.forkPoint else { return }
            if current != active { self.comparison = current }
            if let files {
                if files != self.compareChanges { self.compareChanges = files }
                self.compareError = resolved == nil ? L("\(comparison.title) no longer exists · showing the last commit found",
                                                        "\(comparison.title) 已不存在 · 显示的是上次找到的提交") : nil
            } else {
                self.compareError = L("Could not compare with \(comparison.title)", "无法与 \(comparison.title) 比较")
            }
            self.isLoadingCompare = false
            self.onRefreshed?(self)
        }
    }

    /// The local change or compared file shown for `path` while comparing.
    func comparedChange(_ path: String) -> FileChange? {
        compareChanges.first { $0.path == path }
    }

    func request(compared change: FileChange, with comparison: Comparison, ignoreWhitespace: Bool) -> DiffRequest {
        var source: DiffRequest.Source = comparison.head.map { .commit(hash: $0, parent: comparison.base) } ?? .worktree(base: comparison.base)
        // A stash's new files are in a commit of their own.
        if change.kind == .untracked, let untracked = comparison.stash?.untracked {
            source = .commit(hash: untracked, parent: comparison.base)
        }
        return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind, source: source,
                           ignoreWhitespace: ignoreWhitespace)
    }

    // MARK: File index (Go to File)

    /// Every file in the repository (including `.gitignore`d files). Serves the cached list instantly and refreshes it when stale.
    /// Pass `allowStale: true` (used by Cmd-P) to return an existing cache immediately while refreshing in the background.
    func files(allowStale: Bool = false) async -> [String] {
        while !Task.isCancelled {
            if let cached = fileIndex {
                if !fileIndexStale { return cached }
                if allowStale {
                    warmFileIndexIfNeeded()
                    return cached
                }
            }
            let job: FileIndexRefreshJob
            if let running = fileIndexTask, running.generation == fileIndexGeneration {
                job = running
            } else {
                if let running = fileIndexTask {
                    running.task.cancel()
                    fileIndexTask = nil
                }
                job = startFileIndexRefreshTask()
            }
            let list = await job.task.value
            if job.task.isCancelled {
                // Preempted by a newer generation: retry unless this caller itself was cancelled.
                continue
            }
            return list
        }
        return fileIndex ?? []
    }

    /// Proactively refreshes the file index in the background without blocking the caller.
    func warmFileIndexIfNeeded() {
        guard fileIndex == nil || fileIndexStale else { return }
        if let running = fileIndexTask {
            if running.generation == fileIndexGeneration { return }
            running.task.cancel()
            fileIndexTask = nil
        }
        _ = startFileIndexRefreshTask()
    }

    var hasActiveFileIndexRefresh: Bool { fileIndexTask != nil }

    /// Awaits any in-flight background file index refresh (including a newer generation that preempted it),
    /// then returns the latest cached `fileIndex` even if the refresh already completed before this call.
    func awaitActiveFileIndexRefresh() async -> [String]? {
        while !Task.isCancelled {
            guard let running = fileIndexTask else {
                return fileIndex
            }
            let list = await running.task.value
            if running.task.isCancelled {
                continue
            }
            if fileIndexTask == nil {
                return fileIndex ?? list
            }
        }
        return nil
    }

    @discardableResult
    private func startFileIndexRefreshTask() -> FileIndexRefreshJob {
        fileIndexTaskNextID &+= 1
        let jobID = fileIndexTaskNextID
        let generation = fileIndexGeneration
        let url = self.url
        let task = Task<[String], Never> { [weak self] in
            let list = await Git.listFiles(in: url, includeIgnored: true)
            guard !Task.isCancelled else { return [] }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.fileIndexTask?.id == jobID else { return }
                self.fileIndex = list
                if self.fileIndexGeneration == generation {
                    self.fileIndexStale = false
                }
                self.fileIndexTask = nil
            }
            return list
        }
        let job = FileIndexRefreshJob(id: jobID, generation: generation, task: task)
        fileIndexTask = job
        return job
    }

    /// Tracked and untracked non-ignored files, used by symbol indexing to avoid scanning build/vendor directories.
    func symbolIndexFiles() async -> [String] {
        await Git.listFiles(in: url, includeIgnored: false)
    }

    var cachedFiles: [String]? { fileIndex }

    private func markFileIndexStale() {
        fileIndexGeneration &+= 1
        fileIndexStale = true
    }

    /// Forces the next `files()` call, and the tree, to list the repository again.
    func invalidateFiles() {
        markFileIndexStale()
        treeForceReload = true
    }

    // MARK: File tree

    /// Changes whenever the set of files in the working tree may have: HEAD moved, or something was added,
    /// removed, renamed or is untracked. Edits to tracked files leave it alone, so an agent rewriting
    /// files never makes the tree list the repository again.
    private var listingStamp: String {
        var stamp = status.headOID ?? "-"
        for change in status.changes where change.kind != .modified || change.symlink != nil {
            let linkTag = change.symlink.map { ":\($0.targetKind.rawValue)" } ?? ""
            stamp += "\n\(change.kind.rawValue)\(linkTag) \(change.path)"
        }
        return stamp
    }

    /// Builds the tree from the current file listing; a no-op when the tree is already up to date.
    /// Waits for the first status, which the listing is keyed on; the refresh that delivers it calls again.
    func loadTree() {
        guard hasLoaded else { return }
        let stamp = listingStamp
        if treeIndex != nil, !treeForceReload, stamp == treeStamp { return }
        if treeTask != nil {
            treeReloadQueued = true
            return
        }
        let forced = treeForceReload
        if treeIndex != nil { markFileIndexStale() }
        treeForceReload = false
        treeStamp = stamp
        isLoadingTree = treeIndex == nil
        if forced {
            var expandedPaths = Set(treeExpanded.filter { symlinkChildren[$0] != nil })
            for id in expandedSymlinks {
                if id.hasPrefix("f:") {
                    expandedPaths.insert(String(id.dropFirst(2)))
                } else if id.hasPrefix("ld:") {
                    let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 { expandedPaths.insert(String(parts[2])) }
                }
            }
            symlinkLoadGeneration &+= 1
            symlinkChildren.removeAll()
            symlinkLoading.removeAll()
            symlinkVersion &+= 1
            for path in expandedPaths {
                loadSymlinkChildrenIfNeeded(path)
            }
        }
        treeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let first = self.treeIndex == nil
            let repoURL = self.url
            async let listTask = self.files()
            async let symlinksTask = SymlinkSupport.collectSymlinks(in: repoURL)
            let list = await listTask
            var symlinks = await symlinksTask
            guard !Task.isCancelled else { return }
            for change in self.status.changes {
                if let info = change.symlink {
                    symlinks[change.path] = info
                }
            }
            if list != self.treeIndex?.paths || symlinks != self.treeIndex?.symlinks {
                let capturedSymlinks = symlinks
                let index = await Task.detached(priority: .userInitiated) {
                    FileTreeIndex(paths: list, symlinks: capturedSymlinks)
                }.value
                self.treeIndex = index
                self.treeVersion += 1
                if !self.treeFilter.isEmpty { self.updateTreeFilter(showHidden: self.treeFilterShowHidden) }
            }
            self.isLoadingTree = false
            self.treeTask = nil
            // A file located before the tree existed can only be scrolled to now.
            if first, self.treeSelectedID != nil { self.treeRevealToken += 1 }
            if self.treeReloadQueued {
                self.treeReloadQueued = false
                self.loadTree()
            }
        }
    }

    /// Lazily loads direct children of a symlinked directory (or a subdirectory inside one) off the main thread.
    func loadSymlinkChildrenIfNeeded(_ relativePath: String, force: Bool = false) {
        guard !relativePath.isEmpty else { return }
        if !force, symlinkChildren[relativePath] != nil { return }
        guard symlinkLoading.insert(relativePath).inserted else { return }
        let root = url
        let generation = symlinkLoadGeneration
        Task { @MainActor [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                SymlinkSupport.listChildren(ofRelativePath: relativePath, in: root)
            }.value
            guard let self, self.symlinkLoadGeneration == generation else { return }
            self.symlinkLoading.remove(relativePath)
            self.symlinkChildren[relativePath] = entries
            self.symlinkVersion &+= 1
            self.treeVersion += 1
        }
    }

    /// The rows the tree shows right now: the fuzzy matches while filtering, otherwise the open directories.
    func treeRows(showHidden: Bool = true) -> [TreeRow] {
        guard let index = treeIndex else { return [] }
        if !treeFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            return FileTree.rows(matches: treeMatches, changes: changes, showHidden: showHidden, symlinks: index.symlinks)
        }
        return FileTree.rows(index: index, expanded: treeExpanded, changes: changes, showHidden: showHidden,
                             symlinkChildren: symlinkChildren)
    }

    func syncTreeFilterShowHidden(_ showHidden: Bool) {
        guard treeFilterShowHidden != showHidden else { return }
        treeFilterShowHidden = showHidden
        if !treeFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            updateTreeFilter(showHidden: showHidden)
        }
    }

    func updateTreeFilter(showHidden: Bool = true) {
        treeFilterShowHidden = showHidden
        treeFilterCancelFlag?.cancel()
        treeFilterCancelFlag = nil
        treeFilterTask?.cancel()
        treeFilterTask = nil
        let query = treeFilter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let index = treeIndex else {
            treeMatches = []
            return
        }
        let paths = showHidden ? index.paths : index.nonHiddenPaths
        let cancelFlag = SearchCancelFlag()
        treeFilterCancelFlag = cancelFlag
        treeFilterTask = Task { @MainActor [weak self] in
            let ranked = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    Fuzzy.rank(query: query, in: paths, limit: 200, isCancelled: { cancelFlag.isCancelled })
                }.value
            } onCancel: {
                cancelFlag.cancel()
            }
            guard let self, !Task.isCancelled, !cancelFlag.isCancelled else { return }
            self.treeMatches = ranked
            // Keep the selection on a visible row so ↩ always opens something.
            let idForPath: (String) -> String = { path in
                let isDir = self.treeIndex?.symlinks[path]?.isDirectory == true
                    || self.changes.first(where: { $0.path == path })?.symlink?.isDirectory == true
                return isDir ? TreeRow.directoryID(path) : TreeRow.fileID(path)
            }
            if !ranked.contains(where: { idForPath($0.path) == self.treeSelectedID }) {
                self.treeSelectedID = ranked.first.map { idForPath($0.path) }
            }
        }
    }

    /// Opens the directories above `path`, selects it and scrolls it into view.
    /// Returns false when the working tree has no such file.
    @discardableResult
    func revealInTree(_ path: String, flash: Bool) -> Bool {
        if let index = treeIndex, !index.paths.contains(path) {
            let existsInSymlink = symlinkChildren.values.contains { entries in entries.contains { $0.path == path } }
            if !existsInSymlink { return false }
        }
        if !treeFilter.isEmpty {
            treeFilter = ""
            treeMatches = []
        }
        for directory in FileTree.ancestors(of: path) { treeExpanded.insert(directory) }
        let isDir = treeIndex?.symlinks[path]?.isDirectory == true
            || changes.first(where: { $0.path == path })?.symlink?.isDirectory == true
        let id = isDir ? TreeRow.directoryID(path) : TreeRow.fileID(path)
        treeSelectedID = id
        treeSelectedIDs = [id]
        treeRevealToken += 1
        if flash {
            treeFlashID = id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                if self?.treeFlashID == id { self?.treeFlashID = nil }
            }
        }
        return true
    }
}

/// Coalesces FSEvents bursts into debounced, deduplicated batches for LSP watched-file notifications
/// while filtering noisy build/dependency directories and ensuring at most one delivery task runs at a time.
final class LSPWatchedFileCoalescer: @unchecked Sendable {
    static let ignoredDirectoryNames: Set<String> = [
        ".build",
        ".swiftpm",
        "DerivedData",
        "node_modules",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".next",
        ".nuxt",
        ".turbo",
        ".gradle",
        ".cargo",
        "Pods",
        "Carthage",
        ".venv",
        "venv",
        ".tox",
        ".cache",
    ]

    private let rootPrefixes: [String]
    private let debounceInterval: TimeInterval
    private let maxBatchSize: Int
    private let dispatchHandler: @Sendable ([LSPFileEvent]) async -> Void
    private let queue = DispatchQueue(label: "dif.lsp.watched-files", qos: .utility)

    private let lock = NSLock()
    private var pendingByPath: [String: FileWatcher.EventKind] = [:]
    private var pendingOrder: [String] = []
    private var debounceWorkItem: DispatchWorkItem?
    private var inFlightTask: Task<Void, Never>?
    private var cancelled = false

    init(
        root: URL,
        debounceInterval: TimeInterval = 0.25,
        maxBatchSize: Int = 2048,
        dispatch: @escaping @Sendable ([LSPFileEvent]) async -> Void
    ) {
        let std = root.standardizedFileURL.path
        let real = root.resolvingSymlinksInPath().path
        var prefixes: [String] = []
        for candidate in [std, real] where !candidate.isEmpty {
            let trimmed = candidate.hasSuffix("/") ? String(candidate.dropLast()) : candidate
            let prefix = trimmed + "/"
            if !prefixes.contains(prefix) {
                prefixes.append(prefix)
            }
        }
        self.rootPrefixes = prefixes
        self.debounceInterval = max(0.01, debounceInterval)
        self.maxBatchSize = max(1, maxBatchSize)
        self.dispatchHandler = dispatch
    }

    func shouldTrack(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var relative: Substring?
        for prefix in rootPrefixes {
            if path.hasPrefix(prefix) {
                relative = path[path.index(path.startIndex, offsetBy: prefix.count)...]
                break
            }
        }
        let inspected = relative ?? Substring(path)
        for component in inspected.split(separator: "/") {
            if Self.ignoredDirectoryNames.contains(String(component)) {
                return false
            }
        }
        return true
    }

    func enqueue(_ events: [FileWatcher.FileEvent]) {
        guard !events.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }

        var addedAny = false
        for event in events {
            guard shouldTrack(path: event.path) else { continue }
            addedAny = true
            if let existing = pendingByPath[event.path] {
                switch (existing, event.kind) {
                case (.created, .changed), (.created, .created):
                    pendingByPath[event.path] = .created
                case (.created, .deleted):
                    pendingByPath.removeValue(forKey: event.path)
                case (.deleted, .created):
                    pendingByPath[event.path] = .changed
                default:
                    pendingByPath[event.path] = event.kind
                }
            } else {
                pendingByPath[event.path] = event.kind
                pendingOrder.append(event.path)
            }
        }

        if pendingByPath.count > maxBatchSize {
            var compacted: [String] = []
            compacted.reserveCapacity(maxBatchSize)
            var kept = 0
            for path in pendingOrder.reversed() where pendingByPath[path] != nil {
                if kept < maxBatchSize {
                    compacted.append(path)
                    kept += 1
                } else {
                    pendingByPath.removeValue(forKey: path)
                }
            }
            pendingOrder = compacted.reversed()
        }

        if addedAny, !pendingByPath.isEmpty {
            scheduleFlushLocked()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let work = debounceWorkItem
        debounceWorkItem = nil
        let task = inFlightTask
        inFlightTask = nil
        pendingByPath.removeAll()
        pendingOrder.removeAll()
        lock.unlock()

        work?.cancel()
        task?.cancel()
    }

    private func scheduleFlushLocked() {
        guard !cancelled, inFlightTask == nil, debounceWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flush()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func flush() {
        lock.lock()
        debounceWorkItem = nil
        guard !cancelled, inFlightTask == nil else {
            lock.unlock()
            return
        }
        guard !pendingByPath.isEmpty else {
            pendingOrder.removeAll()
            lock.unlock()
            return
        }

        var lspEvents: [LSPFileEvent] = []
        lspEvents.reserveCapacity(pendingByPath.count)
        var emitted = Set<String>()
        emitted.reserveCapacity(pendingByPath.count)
        var hasStructuralChange = false
        for path in pendingOrder {
            guard emitted.insert(path).inserted, let kind = pendingByPath[path] else { continue }
            let changeType: LSPFileChangeType
            switch kind {
            case .created:
                changeType = .created
                hasStructuralChange = true
            case .changed:
                changeType = .changed
            case .deleted:
                changeType = .deleted
                hasStructuralChange = true
            }
            lspEvents.append(LSPFileEvent(fileURL: URL(fileURLWithPath: path), type: changeType))
        }
        pendingByPath.removeAll(keepingCapacity: true)
        pendingOrder.removeAll(keepingCapacity: true)

        guard !lspEvents.isEmpty else {
            lock.unlock()
            return
        }

        let handler = dispatchHandler
        let batch = lspEvents
        let task = Task { [weak self] in
            await handler(batch)
            self?.finishDelivery()
        }
        inFlightTask = task
        lock.unlock()

        if hasStructuralChange {
            MarkdownDocumentParser.invalidateLinkRewriteCache()
        }
    }

    private func finishDelivery() {
        lock.lock()
        inFlightTask = nil
        if !cancelled, !pendingByPath.isEmpty {
            scheduleFlushLocked()
        }
        lock.unlock()
    }
}
