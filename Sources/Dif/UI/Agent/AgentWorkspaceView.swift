import AppKit
import CoreImage
import Observation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Workspace Project Snapshot

/// Lightweight project or git worktree item surfaced in standalone Agent workspace navigation.
struct WorkspaceProjectItem: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let name: String
    let branch: String
    let path: String
    let isWorktree: Bool
    let parentID: UUID?
    let changesCount: Int
    var customIconData: Data?

    init(
        id: UUID,
        name: String,
        branch: String,
        path: String,
        isWorktree: Bool = false,
        parentID: UUID? = nil,
        changesCount: Int = 0,
        customIconData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.branch = branch
        self.path = path
        self.isWorktree = isWorktree
        self.parentID = parentID
        self.changesCount = changesCount
        self.customIconData = customIconData
    }
}

/// Branch entry shown inside the Composer branch selector for an active project/worktree.
struct WorkspaceBranchChoice: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let shortName: String
    let fullRef: String
    let isRemote: Bool
    let isHead: Bool
}

/// Target payload for presenting `AlmaRollbackFilesSheet` above layout-mode transitions.
struct RollbackFilesSheetTarget: Identifiable, Equatable, Sendable {
    var id: UUID { turn.id }
    let threadID: UUID
    let turnNumber: Int
    let turn: AgentTurnRecord
    let repoRootPath: String?
    var rollbackConversationToo: Bool = false
}

/// Ephemeral side-chat draft kept out of persistent storage until the user sends a message.
struct PendingSideChatDraft: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let parentThreadID: UUID
    let quote: String
    var personaID: String?
}

/// Ephemeral unsent draft thread persisted across restarts until the user sends or discards it.
struct AgentDraftThread: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var projectID: UUID?
    var repoRootPath: String?
    var worktreePath: String?
    var createNewWorktree: Bool
    var baseBranch: String? = nil
    var draftText: String
    var pendingAttachments: [ChatAttachment]
    var modelSelection: ModelSelection
    var runtimeMode: RuntimeMode
    var interactionMode: InteractionMode
    var personaID: String?
    var createdAt: Date
    var updatedAt: Date

    var hasUserContent: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
    }

    var sidebarPreviewTitle: String {
        let singleLine = ImageReferenceCodec.plainDisplayString(
            from: AssistantCitationCodec.plainDisplayString(
                from: SessionReferenceCodec.plainDisplayString(from: draftText)
            ),
            attachments: pendingAttachments
        )
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !singleLine.isEmpty {
            return singleLine
        }
        if let first = pendingAttachments.first {
            return pendingAttachments.count == 1
                ? first.name
                : "\(first.name) +\(pendingAttachments.count - 1)"
        }
        return L("New Agent Thread", "新建 Agent 会话")
    }

    /// Compact prefix-truncated draft title with trailing ellipsis for top header bars.
    var headerPreviewTitle: String {
        guard hasUserContent else { return sidebarPreviewTitle }
        return ThreadTitleService.truncatedTitlePreview(sidebarPreviewTitle)
    }
}

/// Lightweight sidebar projection for `AgentThreadRecord` so 30Hz streaming updates to turn text,
/// thinking tokens, or tool outputs never invalidate sidebar views when visible metadata is unchanged.
struct SidebarThreadSummary: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let origin: AgentThreadOrigin
    let parentThreadID: UUID?
    let projectID: UUID?
    let worktreePath: String?
    let repoRootPath: String?
    let isRunning: Bool
    let isPinned: Bool
    let isArchived: Bool
    let isSettled: Bool
    let hasUnread: Bool
    let latestTurnStatus: AgentTurnStatus?
    let pendingInputKind: AgentThreadPendingInputKind?
    let dotIndicatorPhase: AlmaDotIndicatorPhase
    let subagentCount: Int
    let activeSubagentCount: Int
    let updatedAtBucket: Int
    let updatedAt: Date

    init(from thread: AgentThreadRecord) {
        self.id = thread.id
        self.title = thread.title
        self.origin = thread.origin
        self.parentThreadID = thread.parentThreadID
        self.projectID = thread.projectID
        self.worktreePath = thread.worktreePath
        self.repoRootPath = thread.repoRootPath
        self.isRunning = thread.isRunning
        self.isPinned = thread.isPinned
        self.isArchived = thread.isArchived
        self.isSettled = thread.isSettled
        self.hasUnread = thread.hasUnread
        self.latestTurnStatus = (thread.latestTurnStatus == .waitingApproval)
            ? .waitingApproval
            : (thread.turns.last?.status ?? thread.latestTurnStatus)
        self.pendingInputKind = thread.pendingInputKind
        self.dotIndicatorPhase = thread.isRunning ? AlmaDotIndicatorPhase.resolve(for: thread) : .circleOrbit
        let counts = thread.subagentCounts
        self.subagentCount = counts.total
        self.activeSubagentCount = counts.active
        self.updatedAtBucket = Int(floor(thread.updatedAt.timeIntervalSince1970 / 60.0))
        self.updatedAt = thread.updatedAt
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.origin == rhs.origin
            && lhs.parentThreadID == rhs.parentThreadID
            && lhs.projectID == rhs.projectID
            && lhs.worktreePath == rhs.worktreePath
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.isRunning == rhs.isRunning
            && lhs.isPinned == rhs.isPinned
            && lhs.isArchived == rhs.isArchived
            && lhs.isSettled == rhs.isSettled
            && lhs.hasUnread == rhs.hasUnread
            && lhs.latestTurnStatus == rhs.latestTurnStatus
            && lhs.pendingInputKind == rhs.pendingInputKind
            && lhs.dotIndicatorPhase == rhs.dotIndicatorPhase
            && lhs.subagentCount == rhs.subagentCount
            && lhs.activeSubagentCount == rhs.activeSubagentCount
            && lhs.updatedAtBucket == rhs.updatedAtBucket
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(title)
        hasher.combine(origin)
        hasher.combine(parentThreadID)
        hasher.combine(projectID)
        hasher.combine(worktreePath)
        hasher.combine(repoRootPath)
        hasher.combine(isRunning)
        hasher.combine(isPinned)
        hasher.combine(isArchived)
        hasher.combine(isSettled)
        hasher.combine(hasUnread)
        hasher.combine(latestTurnStatus)
        hasher.combine(pendingInputKind)
        hasher.combine(dotIndicatorPhase)
        hasher.combine(subagentCount)
        hasher.combine(activeSubagentCount)
        hasher.combine(updatedAtBucket)
    }
}

// MARK: - View Model

/// Decoupled observable state and action bridge for `AgentWorkspaceView` and `AgentStandaloneWindowView`.
@MainActor
@Observable
final class AgentWorkspaceViewModel {
    enum AgentCloseOutcome: Equatable {
        case none
        case closedImagePreview
        case closedSubagentPreview
        case closedProjectPicker
        case closedSideChat
        case closedDraft
        case closedThread
    }

    // Thread & conversation state
    var threads: [AgentThreadRecord] = [] {
        didSet {
            pruneCachesForRemovedThreads()
            refreshSidebarSummaries()
            refreshSidebarUnsentDraftIDs()
        }
    }
    /// Lightweight active (unsettled, non-archived, non-child) thread summaries for `SidebarView`.
    /// Only mutates when sidebar-visible metadata actually changes, insulating the sidebar from 30Hz streaming text deltas.
    private(set) var sidebarActiveThreads: [SidebarThreadSummary] = []
    /// Lightweight settled (non-child, archive-filtered) thread summaries for `SidebarView`.
    private(set) var sidebarSettledThreads: [SidebarThreadSummary] = []
    /// Thread IDs that currently hold non-empty unsent composer text or attachments.
    /// Only changes on empty <-> non-empty transitions so typing does not redraw the sidebar on every keystroke.
    private(set) var sidebarThreadIDsWithUnsentDraft: Set<UUID> = []

    var selectedThreadID: UUID? {
        didSet {
            if let id = selectedThreadID {
                hasClosedActiveSession = false
                requestHydrationIfNeeded(for: id, includeParent: true)
            }
            refreshSidebarUnsentDraftIDs()
        }
    }
    var draftThreads: [AgentDraftThread] = []
    var activeDraftID: UUID? = nil {
        didSet {
            refreshSidebarUnsentDraftIDs()
        }
    }
    var pendingDraft: AgentDraftThread? = nil
    var hasClosedActiveSession: Bool = false {
        didSet {
            refreshSidebarUnsentDraftIDs()
        }
    }
    var includeArchivedThreads: Bool = false {
        didSet {
            refreshSidebarSummaries()
        }
    }
    var layoutMode: AgentWorkspaceLayoutMode = .rightPane
    var chatWidthMode: AgentChatWidthMode = .comfortable

    /// Right sidebar mode always uses `.full` width (ignoring `.narrow` / `.comfortable`),
    /// while `.replaceViewer` and `.detachedWindow` apply the selected `chatWidthMode`.
    var effectiveChatWidthMode: AgentChatWidthMode {
        layoutMode == .rightPane ? .full : chatWidthMode
    }
    var activeSideChatThreadID: UUID? = nil {
        didSet {
            if let id = activeSideChatThreadID {
                requestHydrationIfNeeded(for: id, includeParent: true)
            }
        }
    }
    var isSideChatMinimizedToOrb: Bool = false
    var pendingSideChatDraft: PendingSideChatDraft? = nil
    var threadIDsWithUnsentInput: Set<UUID> = [] {
        didSet {
            refreshSidebarUnsentDraftIDs()
        }
    }

    @ObservationIgnored var isSendingCurrentComposer = false
    @ObservationIgnored var lastDispatchedSendAt: CFTimeInterval = 0
    struct TimelineScrollMemory: Equatable, Sendable {
        var offsetY: CGFloat
        var wasAtBottom: Bool
    }

    @ObservationIgnored var isMainComposerFocused = false
    @ObservationIgnored var isSideChatComposerFocused = false
    @ObservationIgnored var suppressDraftPersistence = false
    @ObservationIgnored var isAwaitingInitialDraftHydration = false
    @ObservationIgnored var restoredPersistedActiveSelectionOnLaunch = false
    @ObservationIgnored var onDraftStateChanged: ((PersistedAgentDraftState, Bool) -> Void)? = nil
    @ObservationIgnored var unsentComposerByThreadID: [UUID: (text: String, attachments: [ChatAttachment])] = [:]
    @ObservationIgnored var timelineVisibleWindowByThreadID: [UUID: Int] = [:]
    @ObservationIgnored var timelineScrollMemoryByThreadID: [UUID: TimelineScrollMemory] = [:]
    @ObservationIgnored private var knownThreadIDs: Set<UUID> = []
    @ObservationIgnored private var pendingGitHeadPaths: Set<String> = []
    @ObservationIgnored private var gitHeadFetchTasks: [String: Task<Void, Never>] = [:]

    func thread(forID id: UUID) -> AgentThreadRecord? {
        threads.first(where: { $0.id == id })
    }

    /// Requests on-demand hydration of `threadID` (and optionally its parent thread) when only a lightweight index stub is in memory.
    func requestHydrationIfNeeded(for threadID: UUID, includeParent: Bool = true) {
        guard let onHydrateThread else { return }
        if let existing = threads.first(where: { $0.id == threadID }) {
            if !existing.isBodyHydrated {
                onHydrateThread(threadID)
            }
            if includeParent,
               let parentID = existing.parentThreadID,
               let parent = threads.first(where: { $0.id == parentID }),
               !parent.isBodyHydrated {
                onHydrateThread(parentID)
            }
        } else {
            onHydrateThread(threadID)
        }
    }

    /// Re-fires a pending citation jump token after lazy hydration finishes so mounted timelines scroll to the target turn.
    func retriggerPendingTimelineJumpIfNeeded(for threadID: UUID) {
        guard var jump = pendingTimelineJump, jump.threadID == threadID else { return }
        nextTimelineJumpToken &+= 1
        jump.token = nextTimelineJumpToken
        pendingTimelineJump = jump
    }

    /// Collects all local attachment file paths currently referenced by live threads, drafts, and unsent composers
    /// for safe background orphan cleanup.
    func collectReferencedAttachmentPaths() -> Set<String> {
        var paths: Set<String> = []
        func record(_ attachments: [ChatAttachment]) {
            for att in attachments {
                if let path = att.path, !path.isEmpty {
                    paths.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
                }
            }
        }
        for thread in threads {
            for turn in thread.turns {
                record(turn.attachments)
                for item in turn.items {
                    if case .userSteerMessage(_, _, let steerAttachments, _) = item.kind {
                        record(steerAttachments)
                    }
                }
            }
            for queued in thread.queuedMessages {
                record(queued.attachments)
            }
        }
        for draft in draftThreads {
            record(draft.pendingAttachments)
        }
        if let pendingDraft {
            record(pendingDraft.pendingAttachments)
        }
        record(pendingAttachments)
        for entry in unsentComposerByThreadID.values {
            record(entry.attachments)
        }
        return paths
    }

    private func pruneCachesForRemovedThreads() {
        let currentIDs = Set(threads.map(\.id))
        guard currentIDs != knownThreadIDs else {
            return
        }
        let removed = knownThreadIDs.subtracting(currentIDs)
        knownThreadIDs = currentIDs
        guard !removed.isEmpty else { return }
        for threadID in removed {
            changedFilesCache.removeValue(forKey: threadID)
            changedFilesCacheOrder.removeAll { $0 == threadID }
            timelineScrollMemoryByThreadID.removeValue(forKey: threadID)
            timelineVisibleWindowByThreadID.removeValue(forKey: threadID)
            unsentComposerByThreadID.removeValue(forKey: threadID)
            threadIDsWithUnsentInput.remove(threadID)
            changedFilesAIStateByThreadID.removeValue(forKey: threadID)
        }
    }

    private func refreshSidebarSummaries() {
        var activeSource: [AgentThreadRecord] = []
        var settledSource: [AgentThreadRecord] = []
        activeSource.reserveCapacity(threads.count)
        for thread in threads where !thread.origin.isChildThread {
            if thread.isSettled {
                if includeArchivedThreads || !thread.isArchived {
                    settledSource.append(thread)
                }
            } else if !thread.isArchived {
                activeSource.append(thread)
            }
        }
        let sortOrder: (AgentThreadRecord, AgentThreadRecord) -> Bool = { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
        activeSource.sort(by: sortOrder)
        settledSource.sort(by: sortOrder)

        let nextActive = activeSource.map(SidebarThreadSummary.init(from:))
        if sidebarActiveThreads != nextActive {
            sidebarActiveThreads = nextActive
        }
        let nextSettled = settledSource.map(SidebarThreadSummary.init(from:))
        if sidebarSettledThreads != nextSettled {
            sidebarSettledThreads = nextSettled
        }
    }

    private func refreshSidebarUnsentDraftIDs() {
        var next = threadIDsWithUnsentInput
        if activeDraftID == nil {
            let activeThreadID: UUID? = {
                if let selectedThreadID, threads.contains(where: { $0.id == selectedThreadID }) {
                    return selectedThreadID
                }
                if hasClosedActiveSession { return nil }
                return sidebarActiveThreads.first?.id ?? sidebarSettledThreads.first?.id
            }()
            if let activeThreadID {
                let hasContent = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !pendingAttachments.isEmpty
                if hasContent {
                    next.insert(activeThreadID)
                } else {
                    next.remove(activeThreadID)
                }
            }
        }
        if sidebarThreadIDsWithUnsentDraft != next {
            sidebarThreadIDsWithUnsentDraft = next
        }
    }

    func recordTimelineScrollMemory(_ memory: TimelineScrollMemory, for threadID: UUID) {
        guard let thread = threads.first(where: { $0.id == threadID }),
              !thread.isRunning,
              !thread.isSettled,
              !thread.isArchived else {
            return
        }
        timelineScrollMemoryByThreadID[threadID] = memory
    }

    func clearTimelineScrollMemory(for threadID: UUID) {
        timelineScrollMemoryByThreadID.removeValue(forKey: threadID)
    }

    /// Clears the currently selected real thread or draft when switching to a worktree with no open session.
    func clearActiveSelectionForWorktreeSwitch() {
        restoredPersistedActiveSelectionOnLaunch = false
        if let currentID = selectedThread?.id {
            saveComposerForRealThread(currentID)
        } else if activeDraftID != nil {
            syncActiveDraftContent()
        }
        closeSideChat()
        activeSubagentPreview = nil
        activeDraftID = nil
        pendingDraft = nil
        selectedThreadID = nil
        hasClosedActiveSession = true
        if !draftText.isEmpty { draftText = "" }
        if !pendingAttachments.isEmpty { pendingAttachments = [] }
        composerUndoResetToken += 1
        notifyDraftStateChanged(immediate: false)
    }

    // Composer & provider controls
    var draftText: String = "" {
        didSet {
            refreshSidebarUnsentDraftIDs()
        }
    }
    var pendingAttachments: [ChatAttachment] = [] {
        didSet {
            refreshSidebarUnsentDraftIDs()
        }
    }
    var composerFocusToken: Int = 0
    var timelineFocusToken: Int = 0
    var sideChatComposerFocusToken: Int = 0
    var sideChatTimelineFocusToken: Int = 0
    var composerUndoResetToken: Int = 0
    var connectSheetToken: Int = 0
    var schedulesSheetToken: Int = 0
    var pendingRollbackTurnTarget: RollbackFilesSheetTarget? = nil
    var activeImagePreview: AgentImageLightboxTarget? = nil
    var activeSubagentPreview: AgentSubagentPreviewTarget? = nil {
        didSet {
            guard let target = activeSubagentPreview else { return }
            if let childID = resolveSubagentThreadID(
                parentThreadID: target.parentThreadID,
                subagentID: target.subagentID,
                childThreadID: target.childThreadID
            ) {
                requestHydrationIfNeeded(for: childID, includeParent: false)
            }
            if let parentID = target.parentThreadID {
                requestHydrationIfNeeded(for: parentID, includeParent: false)
            }
        }
    }
    var isSwarmBoardDrawerPresented: Bool = false
    var swarmBoardHighlightedSeq: Int? = nil
    var swarmBoardDrawerWidth: Double = 390
    struct PendingThreadWorktreeRebind: Identifiable, Equatable, Sendable {
        let id: UUID
        let threadTitle: String
        let missingPath: String?
        let preferredProjectID: UUID?
        let restoreAsActive: Bool
    }

    var newThreadProjectPickerPresented: Bool = false
    var newThreadProjectPickerFocusToken: Int = 0
    var rebindThreadProjectPickerPresented: Bool = false
    var rebindThreadProjectPickerFocusToken: Int = 0
    var pendingThreadWorktreeRebind: PendingThreadWorktreeRebind? = nil
    var recentSentTurnIDs: Set<UUID> = []
    @ObservationIgnored var lastOptimisticBubbleTurnID: UUID? = nil
    var scrollToBottomOnSendToken: Int = 0
    var sideChatScrollToBottomOnSendToken: Int = 0
    struct TimelineCitationJumpTarget: Equatable, Sendable {
        var threadID: UUID
        var turnID: UUID?
        var messageID: String = ""
        var snippetText: String = ""
        var prefix: String? = nil
        var suffix: String? = nil
        var token: Int
    }
    var pendingTimelineJump: TimelineCitationJumpTarget? = nil
    var highlightedTurnID: UUID? = nil
    @ObservationIgnored private var citationHighlightTask: Task<Void, Never>?
    @ObservationIgnored private var nextTimelineJumpToken = 0
    var availableProviders: [ProviderHealthStatus] = []
    var updatingProviderInstanceIDs: Set<String> = []
    var isCheckingProviderUpdates: Bool = false
    var providerInstances: [ProviderInstanceConfig] = []
    var availableModels: [ProviderModelDescriptor] = []
    var providerSlashCommandsByProvider: [T3ProviderKind: [ProviderSlashCommandDescriptor]] = [:]
    var availablePersonas: [AgentPersonaDefinition] = []
    var selectedPersonaID: String? = nil
    var selectedModelSelection: ModelSelection = ModelSelection()
    var selectedRuntimeMode: RuntimeMode = .approvalRequired
    var selectedInteractionMode: InteractionMode = .default
    var activeTurnSendPreference: ActiveTurnSendPreference = .steer
    var quotaByInstanceID: [String: ProviderQuotaSnapshot] = [:] {
        didSet {
            if oldValue != quotaByInstanceID {
                onQuotaByInstanceIDChanged?()
            }
        }
    }
    var refreshingQuotaInstanceIDs: Set<String> = []

    // Workspace & projects context
    var projectsSnapshot: [WorkspaceProjectItem] = []
    var activeProjectID: UUID? = nil
    var activeRepoRootPath: String?
    var activeWorktreePath: String?
    var activeBranchName: String?
    var branchCacheByWorktreePath: [String: String] = [:]
    var branchesByWorktreePath: [String: [WorkspaceBranchChoice]] = [:]
    var workspaceFiles: [String] = []

    // Auxiliary Connect, Schedules, Skills & TCC state
    var isConnectRunning: Bool = false
    var connectQRInfo: ConnectPairingQRInfo?
    var connectEndpoints: [ConnectEndpointInfo] = []
    var pairedDevices: [ConnectedClientDevice] = []
    var relayConfig: RelayConfiguration = RelayConfiguration()
    var directNotifyConfigs: [DirectNotifyConfig] = DirectNotifyChannel.allCases.map {
        DirectNotifyConfig(channel: $0)
    }
    var notificationRoutingConfig: NotificationRoutingConfig = NotificationRoutingConfig()
    var scheduledTasks: [ScheduledTaskRecord] = []
    var discoveredSkills: [SkillDefinition] = []
    var tccPermissions: MacTCCPermissionStatus = MacTCCPermissionStatus()

    // Callbacks wired by host (`AppStore` or standalone preview)
    var onOpenLink: ((URL) -> OpenURLAction.Result)?
    var onClosePanel: (() -> Void)?
    var onUserInteraction: (() -> Void)?
    var onChangeLayoutMode: ((AgentWorkspaceLayoutMode) -> Void)?
    var onChangeChatWidthMode: ((AgentChatWidthMode) -> Void)?
    var onChangeActiveTurnSendPreference: ((ActiveTurnSendPreference) -> Void)?
    var onRefreshProviderQuota: ((String, Bool) -> Void)?
    @ObservationIgnored var onQuotaByInstanceIDChanged: (() -> Void)?
    var onTestProviderUsageScript: ((ProviderInstanceConfig, String) async -> ProviderQuotaSnapshot)?
    var onSelectThread: ((UUID) -> Void)?
    var onHydrateThread: ((UUID) -> Void)?
    var onSelectDraft: ((UUID) -> Void)?
    var onDiscardDraft: ((UUID) -> Void)?
    var onMarkThreadRead: ((UUID) -> Void)?
    var onCreateThread: ((AgentThreadOrigin) -> Void)?
    var onCreateWorktreeAndThread: ((UUID?) -> Void)?
    var onCreateThreadInProject: ((UUID, Bool) -> Void)?
    var onCreateThreadWithoutProject: (() -> Void)?
    var onAddProject: (() -> Void)?
    var onSwitchThreadWorktree: ((UUID?, UUID?) -> Void)?
    var onRebindThreadWorktree: ((UUID, UUID?) -> Void)?
    var onCompleteThreadWorktreeRebind: ((UUID, UUID?, Bool, Bool) -> Void)?
    var onCancelThreadWorktreeRebind: ((UUID) -> Void)?
    var onSwitchToNoProject: ((UUID?) -> Void)?
    var onSetDraftWorkspaceMode: ((UUID?, Bool) -> Void)?
    var onSelectWorktreeBaseBranch: ((UUID?, WorkspaceBranchChoice) -> Void)?
    var onSwitchGitBranch: ((UUID?, WorkspaceBranchChoice) -> Void)?
    var onRefreshBranches: ((String) -> Void)?
    var onSelectProject: ((UUID) -> Void)?
    var onForkThread: ((UUID) -> Void)?
    var onRenameThread: ((UUID, String) -> Void)?
    var onRegenerateThreadTitle: ((UUID) -> Void)?
    var onPinThread: ((UUID, Bool) -> Void)?
    var onArchiveThread: ((UUID, Bool) -> Void)?
    var onDeleteThread: ((UUID) -> Void)?
    var onDeleteThreads: (([UUID]) -> Void)?
    var onSetThreadSettled: ((UUID, Bool) -> Void)?
    var onSetThreadPersona: ((UUID?, String?) -> Void)?
    var onSendMessage: ((UUID, String, [ChatAttachment], MessageDispatchMode) -> Void)?
    var onInterruptRun: ((UUID) -> Void)?
    var onUpdateModelSelection: ((UUID?, ModelSelection) -> Void)?
    var onUpdateRuntimeMode: ((UUID?, RuntimeMode) -> Void)?
    var onUpdateInteractionMode: ((UUID?, InteractionMode) -> Void)?
    var onResolveRuntimeRequest: ((UUID, String, RuntimeRequestResolution) -> Void)?
    var onUpdateQuestionDraft: ((UUID, String, RuntimeRequestDraft) -> Void)?
    var onRollbackCheckpoint: ((UUID, UUID, Bool) -> Void)?
    var onRewindThread: ((UUID, UUID) -> Void)?
    var onRollbackTurnFiles: ((UUID, UUID, Bool) -> Void)?
    var onOpenTurnChangedFileDiff: ((TurnChangedFile) -> Void)?
    var onOpenQuotedCodeLocation: ((AlmaUserQuotedCodeBlock) -> Void)?
    var onAICommitChangedFiles: ((UUID, [TurnChangedFile]) -> Void)?
    var onGenerateChangedFilesCommitMessage: ((UUID, [TurnChangedFile]) -> Void)?
    var onReviewChangedFiles: ((UUID, [TurnChangedFile], AIReviewPromptPreset?) -> Void)?
    var onCommitChangedFilesWithMessage: ((UUID, [TurnChangedFile], String) -> Void)?
    /// Opens the review conversation spawned from the changed files of the given source thread.
    var onOpenChangedFilesReview: ((UUID) -> Void)?
    var onCancelChangedFilesCommitMessage: ((UUID) -> Void)?
    var onCancelChangedFilesAICommit: ((UUID) -> Void)?
    var onOpenReviewReportFile: ((URL) -> Void)?
    var onOpenSideChat: ((UUID, String) -> Void)?
    var onSubmitSideChatCommand: ((UUID, String, [ChatAttachment]) -> Void)?

    func navigateToCitation(_ citation: AssistantCitation) {
        let matchedThread = threads.first(where: { $0.id == citation.threadID })
        let isSideChat = citation.sourceOrigin == .sideChat || matchedThread?.origin == .sideChat
        if isSideChat {
            if let parentID = matchedThread?.parentThreadID, selectedThreadID != parentID {
                onSelectThread?(parentID)
            }
            activeSideChatThreadID = citation.threadID
            pendingSideChatDraft = nil
        } else if selectedThreadID != citation.threadID {
            onSelectThread?(citation.threadID)
        }

        nextTimelineJumpToken &+= 1
        pendingTimelineJump = TimelineCitationJumpTarget(
            threadID: citation.threadID,
            turnID: citation.turnID,
            messageID: citation.messageID,
            snippetText: citation.text,
            prefix: citation.prefix,
            suffix: citation.suffix,
            token: nextTimelineJumpToken
        )
    }

    /// Opens a copied session reference: focuses the referenced thread when it still exists,
    /// falls back to the review report file, then shows a toast when neither is available.
    func openReferencedSession(_ reference: SessionReference) {
        if threads.contains(where: { $0.id == reference.id }) {
            openReferencedSideChat(reference.id)
            return
        }
        if reference.isReviewReport,
           let path = reference.reportFilePath,
           !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            onOpenReviewReportFile?(URL(fileURLWithPath: path))
            return
        }
        showStandaloneToast(L("Referenced session is no longer available", "引用的会话已不存在"))
    }

    func openReferencedSideChat(_ threadID: UUID) {
        guard let target = threads.first(where: { $0.id == threadID }) else {
            showStandaloneToast(L("Referenced thread is no longer available", "引用的旁聊已不存在"))
            return
        }
        if target.origin == .sideChat {
            if let parentID = target.parentThreadID, selectedThreadID != parentID {
                onSelectThread?(parentID)
            }
            pendingSideChatDraft = nil
            activeSideChatThreadID = target.id
        } else if selectedThreadID != target.id {
            onSelectThread?(target.id)
        }
    }

    func flashHighlightedTurn(_ turnID: UUID) {
        citationHighlightTask?.cancel()
        highlightedTurnID = turnID
        citationHighlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            if self?.highlightedTurnID == turnID {
                self?.highlightedTurnID = nil
            }
        }
    }

    static func updatingCitation(
        _ target: AssistantCitation,
        newComment: String?,
        in text: String
    ) -> String {
        let targetURL = target.encodeURL()
        var updated = target
        updated.comment = newComment?.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.comment?.isEmpty == true { updated.comment = nil }
        let updatedToken = updated.encodeMarkdownLink()
        let oldToken = target.encodeMarkdownLink()
        if text.contains(oldToken) {
            return text.replacingOccurrences(of: oldToken, with: updatedToken)
        }
        if text.contains(targetURL) {
            return text.replacingOccurrences(of: targetURL, with: updated.encodeURL())
        }
        return text
    }

    static func removingCitation(_ target: AssistantCitation, from text: String) -> String {
        let oldToken = target.encodeMarkdownLink()
        var result = text.replacingOccurrences(of: oldToken, with: "")
        result = result.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        return result.trimmingCharacters(in: .newlines)
    }

    // Changed-files AI background workflow state (per thread) & result modal overlay
    var changedFilesAIStateByThreadID: [UUID: AgentChangedFilesAITaskState] = [:]
    var activeChangedFilesAIOverlay: AgentChangedFilesAIResultOverlayTarget? = nil
    var standaloneToastMessage: String? = nil
    @ObservationIgnored private var standaloneToastTask: Task<Void, Never>?

    func changedFilesAIState(for threadID: UUID) -> AgentChangedFilesAITaskState {
        changedFilesAIStateByThreadID[threadID] ?? AgentChangedFilesAITaskState()
    }

    func updateChangedFilesAIState(for threadID: UUID, _ mutate: (inout AgentChangedFilesAITaskState) -> Void) {
        var state = changedFilesAIStateByThreadID[threadID] ?? AgentChangedFilesAITaskState()
        mutate(&state)
        if state.isIdle {
            changedFilesAIStateByThreadID.removeValue(forKey: threadID)
        } else {
            changedFilesAIStateByThreadID[threadID] = state
        }
    }

    var onShowWorkspaceToast: ((String) -> Void)?

    func showStandaloneToast(_ message: String, duration: TimeInterval = 3.0) {
        if layoutMode != .detachedWindow, let onShowWorkspaceToast {
            onShowWorkspaceToast(message)
            return
        }
        standaloneToastTask?.cancel()
        standaloneToastMessage = message
        standaloneToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            if self?.standaloneToastMessage == message {
                self?.standaloneToastMessage = nil
            }
        }
    }

    func warnIfCodexSteeringWithImages(
        _ addedAttachments: [ChatAttachment],
        isSideChat: Bool = false,
        sideChatThread: AgentThreadRecord? = nil
    ) {
        guard addedAttachments.contains(where: { $0.kind == .image }) else { return }
        let targetThread = isSideChat ? sideChatThread : selectedThread
        let provider = targetThread?.modelSelection.provider ?? selectedModelSelection.provider
        let isRunning = targetThread?.isRunning ?? false
        let isSteering = isSideChat ? isRunning : (isRunning && activeTurnSendPreference == .steer)
        guard provider == .codex && isSteering else { return }
        showStandaloneToast(
            L(
                "Codex does not support images while steering. Switch to Queue or wait for the active turn to finish.",
                "Codex 在插队状态下暂不支持发送图片，请切换为「排队」或等待当前轮次结束。"
            ),
            duration: 4.0
        )
    }
    var onBringBackSideChat: ((UUID) -> Void)?
    var onOpenSubagentThread: ((UUID) -> Void)?

    // Queue management
    var onEditQueuedMessage: ((UUID, UUID, String) -> Void)?
    var onPromoteQueuedMessageToSteer: ((UUID, UUID) -> Void)?
    var onRemoveQueuedMessage: ((UUID, UUID) -> Void)?
    var onReorderQueuedMessage: ((UUID, UUID, Int) -> Void)?

    // Provider, settings, attachment & workspace hooks
    var onOpenSettingsTab: ((String) -> Void)?
    var onSaveProviderInstance: ((ProviderInstanceConfig) -> Void)?
    var onRemoveProviderInstance: ((String) -> Void)?
    var onProbeProviderHealth: ((ProviderInstanceConfig) -> Void)?
    var onRefreshProviders: (() -> Void)?
    var onCheckProviderUpdates: (() -> Void)?
    var onUpdateProviderCLI: ((ProviderInstanceConfig, String?) -> Void)?
    var onUpdateAllProviderCLIs: (() -> Void)?
    var onResetProviderSessions: ((T3ProviderKind, String?) -> Void)?
    var onCaptureScreenshot: (() -> Void)?
    var onAttachFiles: (() -> Void)?
    var onRefreshWorkspaceFiles: (() -> Void)?

    // Connect & notify hooks
    var onToggleConnectServer: ((Bool) -> Void)?
    var onGeneratePairingQR: (() -> Void)?
    var onApproveDevice: ((String, Bool) -> Void)?
    var onRevokeDevice: ((String) -> Void)?
    var onUpdateRelayConfig: ((RelayConfiguration) -> Void)?
    var onSaveDirectNotifyConfig: ((DirectNotifyConfig) -> Void)?
    var onTestDirectNotify: ((DirectNotifyConfig) -> Void)?
    var onUpdateNotificationRoutingConfig: ((NotificationRoutingConfig) -> Void)?

    // Schedules, Skills & TCC hooks
    var onStartTask: ((ScheduledTaskRecord) -> Void)?
    var onSaveScheduledTask: ((ScheduledTaskRecord) -> Void)?
    var onToggleScheduledTask: ((UUID, Bool) -> Void)?
    var onDeleteScheduledTask: ((UUID) -> Void)?
    var onToggleSkillEnabled: ((String, Bool) -> Void)?
    var onReloadSkills: (() -> Void)?
    var onRefreshTCCPermissions: (() -> Void)?
    var onOpenTCCSettings: ((String) -> Void)?

    init() {}

    func markRecentSentTurn(_ turnID: UUID) {
        recentSentTurnIDs.insert(turnID)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            self?.recentSentTurnIDs.remove(turnID)
        }
    }

    func consumeLastOptimisticBubbleTurnID() -> UUID? {
        defer { lastOptimisticBubbleTurnID = nil }
        return lastOptimisticBubbleTurnID
    }

    func acknowledgeActiveThreadInteraction() {
        onUserInteraction?()
        if let selectedID = selectedThreadID,
           threads.first(where: { $0.id == selectedID })?.hasUnread == true {
            onMarkThreadRead?(selectedID)
        }
        if let sideID = activeSideChatThreadID,
           threads.first(where: { $0.id == sideID })?.hasUnread == true {
            onMarkThreadRead?(sideID)
        }
    }

    var visibleThreads: [AgentThreadRecord] {
        let filtered = threads.filter { thread in
            if thread.origin.isChildThread && thread.id != selectedThreadID {
                return false
            }
            return includeArchivedThreads || !thread.isArchived
        }
        return filtered.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var unsettledThreads: [AgentThreadRecord] {
        visibleThreads.filter { !$0.origin.isChildThread && !$0.isSettled }
    }

    var settledThreads: [AgentThreadRecord] {
        visibleThreads.filter { !$0.origin.isChildThread && $0.isSettled }
    }

    /// Returns visible main threads scoped to a DiffCode project/worktree, optionally including linked worktrees under the same repo root.
    func threads(
        forProjectID projectID: UUID,
        projectPath: String,
        repoRootPath: String?,
        includeLinkedWorktrees: Bool
    ) -> [AgentThreadRecord] {
        let canonicalProject = Self.canonicalPath(projectPath)
        let canonicalRepoRoot = repoRootPath.map(Self.canonicalPath) ?? canonicalProject
        return visibleThreads.filter { thread in
            guard !thread.origin.isChildThread else { return false }
            if thread.projectID == projectID { return true }
            if let wt = thread.worktreePath, Self.canonicalPath(wt) == canonicalProject {
                return true
            }
            if includeLinkedWorktrees {
                if let repo = thread.repoRootPath, Self.canonicalPath(repo) == canonicalRepoRoot {
                    return true
                }
                if let wt = thread.worktreePath, Self.canonicalPath(wt) == canonicalRepoRoot {
                    return true
                }
            }
            return false
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        CanonicalPathCache.resolve(path)
    }

    /// Resolves the live or cached branch name for a given repository/worktree `path` or `projectID`.
    /// Never performs synchronous disk I/O on the main thread; cache misses trigger an async `.git/HEAD` fetch.
    func resolvedBranchName(forPath path: String?, projectID: UUID? = nil) -> String? {
        if let ownerPath = ProviderInstanceConfig.nonEmpty(path) {
            let key = Self.canonicalPath(ownerPath)
            if let cached = branchCacheByWorktreePath[key], !cached.isEmpty {
                return cached
            }
            if let projectMatch = projectsSnapshot.first(where: { Self.canonicalPath($0.path) == key }),
               !projectMatch.branch.isEmpty {
                return projectMatch.branch
            }
            if let cachedHead = cachedGitHeadBranchOrScheduleFetch(atWorktreePath: ownerPath, canonicalKey: key),
               !cachedHead.isEmpty {
                return cachedHead
            }
        }
        if let projectID,
           let projectMatch = projectsSnapshot.first(where: { $0.id == projectID }),
           !projectMatch.branch.isEmpty {
            return projectMatch.branch
        }
        return nil
    }

    static func resolvedWorkspaceProjectItem(
        forThread thread: AgentThreadRecord?,
        draft: AgentDraftThread?,
        projects: [WorkspaceProjectItem],
        activeProjectID: UUID?,
        activeWorktreePath: String?,
        activeRepoRootPath: String?
    ) -> WorkspaceProjectItem? {
        guard !projects.isEmpty else { return nil }

        func matchByPath(_ rawPath: String?) -> WorkspaceProjectItem? {
            guard let path = ProviderInstanceConfig.nonEmpty(rawPath) else { return nil }
            let canon = canonicalPath(path)
            let matches = projects.filter { canonicalPath($0.path) == canon }
            return matches.first(where: { !$0.isWorktree }) ?? matches.first
        }

        if let thread {
            if thread.projectID == nil && thread.repoRootPath == nil {
                return nil
            }
            if let byWorktree = matchByPath(thread.worktreePath) {
                return byWorktree
            }
            if let pid = thread.projectID,
               let byID = projects.first(where: { $0.id == pid }) {
                return byID
            }
            if let byRepo = matchByPath(thread.repoRootPath) {
                return byRepo
            }
            return nil
        }

        if let draft {
            if draft.projectID == nil && draft.repoRootPath == nil {
                return nil
            }
            if let byWorktree = matchByPath(draft.worktreePath) {
                return byWorktree
            }
            if let pid = draft.projectID,
               let byID = projects.first(where: { $0.id == pid }) {
                return byID
            }
            if let byRepo = matchByPath(draft.repoRootPath) {
                return byRepo
            }
            return nil
        }

        if let byWorktree = matchByPath(activeWorktreePath) {
            return byWorktree
        }
        if let pid = activeProjectID,
           let byID = projects.first(where: { $0.id == pid }) {
            return byID
        }
        if let byRepo = matchByPath(activeRepoRootPath) {
            return byRepo
        }
        return projects.first
    }

    static func effectiveExistingWorkspacePath(
        worktreePath: String?,
        repoRootPath: String?,
        resolvedProjectPath: String?,
        isNoProject: Bool,
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        let wt = ProviderInstanceConfig.nonEmpty(worktreePath)
        let repo = ProviderInstanceConfig.nonEmpty(repoRootPath)
        let proj = ProviderInstanceConfig.nonEmpty(resolvedProjectPath)
        if isNoProject {
            return wt
        }
        if let wt, pathExists(wt) {
            return wt
        }
        if let proj, pathExists(proj) {
            return proj
        }
        if let repo, pathExists(repo) {
            return repo
        }
        return wt ?? proj ?? repo
    }

    static func isBoundWorktreeMissingOnDisk(
        worktreePath: String?,
        isNoProject: Bool,
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        guard !isNoProject,
              let wt = ProviderInstanceConfig.nonEmpty(worktreePath) else {
            return false
        }
        return !pathExists(wt)
    }

    /// Resolves the branch pill label pinned to `thread`'s owning worktree (or active draft target).
    func branchLabel(forThread thread: AgentThreadRecord?, pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        guard let thread else {
            if let draft = activeDraft {
                if draft.projectID == nil && draft.repoRootPath == nil {
                    return nil
                }
                let resolvedProject = Self.resolvedWorkspaceProjectItem(
                    forThread: nil,
                    draft: draft,
                    projects: projectsSnapshot,
                    activeProjectID: activeProjectID,
                    activeWorktreePath: activeWorktreePath,
                    activeRepoRootPath: activeRepoRootPath
                )
                let ownerPath = Self.effectiveExistingWorkspacePath(
                    worktreePath: draft.worktreePath,
                    repoRootPath: draft.repoRootPath,
                    resolvedProjectPath: resolvedProject?.path,
                    isNoProject: false,
                    pathExists: pathExists
                )
                if draft.createNewWorktree {
                    if let base = ProviderInstanceConfig.nonEmpty(draft.baseBranch)
                        ?? resolvedBranchName(
                            forPath: ownerPath,
                            projectID: resolvedProject?.id ?? draft.projectID
                        ) {
                        return L("New Worktree from \(base)", "从 \(base) 新建 Worktree")
                    }
                    return L("New Worktree", "新建 Worktree")
                }
                if let ownerPath {
                    if let resolved = resolvedBranchName(forPath: ownerPath, projectID: resolvedProject?.id ?? draft.projectID) {
                        return resolved
                    }
                    return (ownerPath as NSString).lastPathComponent
                }
            }
            if let branch = activeBranchName, !branch.isEmpty {
                return branch
            }
            if let path = activeWorktreePath, !path.isEmpty {
                return (path as NSString).lastPathComponent
            }
            return nil
        }

        if thread.projectID == nil && thread.repoRootPath == nil {
            return nil
        }

        let resolvedProject = Self.resolvedWorkspaceProjectItem(
            forThread: thread,
            draft: nil,
            projects: projectsSnapshot,
            activeProjectID: activeProjectID,
            activeWorktreePath: activeWorktreePath,
            activeRepoRootPath: activeRepoRootPath
        )
        let ownerPath = Self.effectiveExistingWorkspacePath(
            worktreePath: thread.worktreePath,
            repoRootPath: thread.repoRootPath,
            resolvedProjectPath: resolvedProject?.path,
            isNoProject: false,
            pathExists: pathExists
        )
        if let ownerPath {
            let canonicalOwner = Self.canonicalPath(ownerPath)
            if let match = projectsSnapshot.first(where: { Self.canonicalPath($0.path) == canonicalOwner }) {
                if !match.branch.isEmpty { return match.branch }
            }
            if let cached = branchCacheByWorktreePath[canonicalOwner], !cached.isEmpty {
                return cached
            }
            if let headBranch = cachedGitHeadBranchOrScheduleFetch(atWorktreePath: ownerPath, canonicalKey: canonicalOwner),
               !headBranch.isEmpty {
                return headBranch
            }
            return (ownerPath as NSString).lastPathComponent
        }

        if let pid = resolvedProject?.id ?? thread.projectID,
           let proj = projectsSnapshot.first(where: { $0.id == pid }),
           !proj.branch.isEmpty {
            return proj.branch
        }
        return nil
    }

    private nonisolated static let gitHeadBranchLock = NSLock()
    nonisolated(unsafe) private static var gitHeadBranchCache: [String: (branch: String?, at: CFAbsoluteTime)] = [:]

    private func cachedGitHeadBranchOrScheduleFetch(atWorktreePath path: String, canonicalKey: String) -> String? {
        let now = CFAbsoluteTimeGetCurrent()
        Self.gitHeadBranchLock.lock()
        let entry = Self.gitHeadBranchCache[path]
        Self.gitHeadBranchLock.unlock()

        if let entry, (now - entry.at) < 5.0 {
            return entry.branch
        }

        if !pendingGitHeadPaths.contains(path) {
            pendingGitHeadPaths.insert(path)
            gitHeadFetchTasks[path]?.cancel()
            gitHeadFetchTasks[path] = Task { @MainActor [weak self] in
                let resolved = await Task.detached(priority: .utility) {
                    Self.readGitHeadBranchOffMainThread(atWorktreePath: path)
                }.value
                guard let self else { return }
                self.pendingGitHeadPaths.remove(path)
                self.gitHeadFetchTasks.removeValue(forKey: path)
                if let resolved, !resolved.isEmpty, self.branchCacheByWorktreePath[canonicalKey] != resolved {
                    self.branchCacheByWorktreePath[canonicalKey] = resolved
                }
            }
        }
        return entry?.branch
    }

    private nonisolated static func readGitHeadBranchOffMainThread(atWorktreePath path: String) -> String? {
        let now = CFAbsoluteTimeGetCurrent()
        let resolved: String? = {
            let rootURL = URL(fileURLWithPath: path, isDirectory: true)
            let dotGit = rootURL.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir) else { return nil }
            let headURL: URL
            if isDir.boolValue {
                headURL = dotGit.appendingPathComponent("HEAD")
            } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
                      let line = content.components(separatedBy: .newlines).first(where: { $0.hasPrefix("gitdir:") }) {
                let rawGitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedDir = rawGitDir.hasPrefix("/")
                    ? URL(fileURLWithPath: rawGitDir, isDirectory: true)
                    : rootURL.appendingPathComponent(rawGitDir, isDirectory: true)
                headURL = resolvedDir.appendingPathComponent("HEAD")
            } else {
                return nil
            }
            guard let head = try? String(contentsOf: headURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !head.isEmpty else { return nil }
            if head.hasPrefix("ref: refs/heads/") {
                return String(head.dropFirst("ref: refs/heads/".count))
            }
            if head.hasPrefix("ref: ") {
                return (String(head.dropFirst("ref: ".count)) as NSString).lastPathComponent
            }
            return head.count >= 8 ? String(head.prefix(8)) : head
        }()

        gitHeadBranchLock.lock()
        if gitHeadBranchCache.count >= 256 {
            gitHeadBranchCache.removeAll(keepingCapacity: true)
        }
        gitHeadBranchCache[path] = (resolved, now)
        gitHeadBranchLock.unlock()
        return resolved
    }

    var visibleDraftThreads: [AgentDraftThread] {
        draftThreads
            .filter(\.hasUserContent)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var activeDraft: AgentDraftThread? {
        if activeDraftID == nil, hasClosedActiveSession {
            return nil
        }
        guard activeDraftID != nil || (selectedThreadID == nil && visibleThreads.isEmpty) else {
            return nil
        }
        if let activeDraftID {
            if let saved = draftThreads.first(where: { $0.id == activeDraftID }) {
                return saved
            }
            if let pendingDraft, pendingDraft.id == activeDraftID {
                return pendingDraft
            }
        }
        return pendingDraft
    }

    var hasActiveDraftInput: Bool {
        selectedThread == nil && (activeDraft?.hasUserContent == true
            || !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !pendingAttachments.isEmpty)
    }

    var selectedThread: AgentThreadRecord? {
        if activeDraftID != nil {
            return nil
        }
        if let selectedThreadID, let match = threads.first(where: { $0.id == selectedThreadID }) {
            return match
        }
        if hasClosedActiveSession {
            return nil
        }
        return visibleThreads.first
    }

    /// Opens an empty new-thread composer for `(projectID, repoRootPath, worktreePath)` without creating
    /// a persisted thread or worktree on disk (no sidebar item appears until the user enters text/attachments).
    func beginNewDraft(
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        createNewWorktree: Bool,
        baseBranch: String? = nil,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        personaID: String?
    ) {
        if let currentThreadID = selectedThread?.id {
            saveComposerForRealThread(currentThreadID)
        } else if activeDraftID != nil {
            syncActiveDraftContent()
        }

        let now = Date()
        let resolvedWorktreePath = worktreePath ?? repoRootPath
        let resolvedBaseBranch: String? = createNewWorktree
            ? (ProviderInstanceConfig.nonEmpty(baseBranch)
                ?? resolvedBranchName(forPath: resolvedWorktreePath, projectID: projectID))
            : nil
        let fresh = AgentDraftThread(
            id: UUID(),
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: resolvedWorktreePath,
            createNewWorktree: createNewWorktree,
            baseBranch: resolvedBaseBranch,
            draftText: "",
            pendingAttachments: [],
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            personaID: personaID,
            createdAt: now,
            updatedAt: now
        )
        hasClosedActiveSession = false
        restoredPersistedActiveSelectionOnLaunch = false
        selectedThreadID = nil
        pendingDraft = fresh
        activeDraftID = fresh.id
        selectedModelSelection = modelSelection
        selectedRuntimeMode = runtimeMode
        selectedInteractionMode = interactionMode
        selectedPersonaID = personaID
        if !draftText.isEmpty { draftText = "" }
        if !pendingAttachments.isEmpty { pendingAttachments = [] }
        composerUndoResetToken += 1
        composerFocusToken += 1
    }

    /// Synchronizes current composer text/attachments into `draftThreads` (shown in sidebar only when non-empty)
    /// or `pendingDraft` (hidden until the user enters content).
    func syncActiveDraftContent() {
        guard !isSendingCurrentComposer, selectedThread == nil else { return }
        let hasComposerContent = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
        if hasClosedActiveSession {
            guard hasComposerContent else { return }
            hasClosedActiveSession = false
        }
        let now = Date()
        var current: AgentDraftThread = {
            if let existing = activeDraft {
                return existing
            }
            return AgentDraftThread(
                id: activeDraftID ?? UUID(),
                projectID: activeProjectID,
                repoRootPath: activeRepoRootPath,
                worktreePath: activeWorktreePath ?? activeRepoRootPath,
                createNewWorktree: false,
                draftText: "",
                pendingAttachments: [],
                modelSelection: selectedModelSelection,
                runtimeMode: selectedRuntimeMode,
                interactionMode: selectedInteractionMode,
                personaID: selectedPersonaID,
                createdAt: now,
                updatedAt: now
            )
        }()

        let textChanged = current.draftText != draftText
        let attachmentsChanged = current.pendingAttachments != pendingAttachments
        current.draftText = draftText
        current.pendingAttachments = pendingAttachments
        current.modelSelection = selectedModelSelection
        current.runtimeMode = selectedRuntimeMode
        current.interactionMode = selectedInteractionMode
        current.personaID = selectedPersonaID
        if textChanged || attachmentsChanged {
            current.updatedAt = now
        }
        activeDraftID = current.id

        if current.hasUserContent {
            pendingDraft = nil
            if let idx = draftThreads.firstIndex(where: { $0.id == current.id }) {
                draftThreads[idx] = current
            } else {
                draftThreads.insert(current, at: 0)
            }
        } else {
            draftThreads.removeAll { $0.id == current.id }
            pendingDraft = current
        }
        notifyDraftStateChanged(immediate: false)
    }

    func updateActiveDraftWorktree(
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        createNewWorktree: Bool,
        baseBranch: String? = nil
    ) {
        guard selectedThread == nil else { return }
        let resolvedWorktreePath = worktreePath ?? repoRootPath
        let resolvedBaseBranch: String? = createNewWorktree
            ? (ProviderInstanceConfig.nonEmpty(baseBranch)
                ?? resolvedBranchName(forPath: resolvedWorktreePath, projectID: projectID))
            : nil
        if var draft = activeDraft {
            draft.projectID = projectID
            draft.repoRootPath = repoRootPath
            draft.worktreePath = resolvedWorktreePath
            draft.createNewWorktree = createNewWorktree
            draft.baseBranch = resolvedBaseBranch
            draft.updatedAt = Date()
            persistDraftUpdate(draft)
        } else {
            beginNewDraft(
                projectID: projectID,
                repoRootPath: repoRootPath,
                worktreePath: worktreePath,
                createNewWorktree: createNewWorktree,
                baseBranch: resolvedBaseBranch,
                modelSelection: selectedModelSelection,
                runtimeMode: selectedRuntimeMode,
                interactionMode: selectedInteractionMode,
                personaID: selectedPersonaID
            )
        }
    }

    func updateActiveDraftWorkspaceMode(createNewWorktree: Bool, baseBranch: String? = nil) {
        guard selectedThread == nil else { return }
        if var draft = activeDraft {
            draft.createNewWorktree = createNewWorktree
            if createNewWorktree {
                draft.baseBranch = ProviderInstanceConfig.nonEmpty(baseBranch)
                    ?? ProviderInstanceConfig.nonEmpty(draft.baseBranch)
                    ?? resolvedBranchName(
                        forPath: ProviderInstanceConfig.nonEmpty(draft.worktreePath) ?? ProviderInstanceConfig.nonEmpty(draft.repoRootPath),
                        projectID: draft.projectID
                    )
            } else {
                draft.baseBranch = nil
            }
            draft.updatedAt = Date()
            persistDraftUpdate(draft)
        } else {
            let targetPath = activeWorktreePath ?? activeRepoRootPath
            let resolvedBase = createNewWorktree
                ? (ProviderInstanceConfig.nonEmpty(baseBranch)
                    ?? resolvedBranchName(forPath: targetPath, projectID: activeProjectID))
                : nil
            beginNewDraft(
                projectID: activeProjectID,
                repoRootPath: activeRepoRootPath,
                worktreePath: activeWorktreePath,
                createNewWorktree: createNewWorktree,
                baseBranch: resolvedBase,
                modelSelection: selectedModelSelection,
                runtimeMode: selectedRuntimeMode,
                interactionMode: selectedInteractionMode,
                personaID: selectedPersonaID
            )
        }
    }

    func updateActiveDraftBaseBranch(_ baseBranch: String?) {
        guard selectedThread == nil, var draft = activeDraft else { return }
        draft.baseBranch = ProviderInstanceConfig.nonEmpty(baseBranch)
        draft.updatedAt = Date()
        persistDraftUpdate(draft)
    }

    private func persistDraftUpdate(_ draft: AgentDraftThread) {
        if draft.hasUserContent {
            if let idx = draftThreads.firstIndex(where: { $0.id == draft.id }) {
                draftThreads[idx] = draft
            } else {
                draftThreads.insert(draft, at: 0)
            }
            pendingDraft = nil
        } else {
            pendingDraft = draft
        }
        notifyDraftStateChanged(immediate: false)
    }

    func selectRealThread(_ threadID: UUID) {
        restoredPersistedActiveSelectionOnLaunch = false
        if selectedThreadID == threadID,
           activeDraftID == nil,
           pendingDraft == nil,
           !hasClosedActiveSession {
            return
        }
        if let currentID = selectedThread?.id, currentID != threadID {
            saveComposerForRealThread(currentID)
        } else if activeDraftID != nil {
            syncActiveDraftContent()
        }
        if hasClosedActiveSession { hasClosedActiveSession = false }
        if activeSubagentPreview != nil { activeSubagentPreview = nil }
        if activeDraftID != nil { activeDraftID = nil }
        if pendingDraft != nil { pendingDraft = nil }
        if selectedThreadID != threadID { selectedThreadID = threadID }
        restoreComposerForRealThread(threadID)
        composerUndoResetToken += 1
        notifyDraftStateChanged(immediate: false)
    }

    func selectDraft(_ draftID: UUID) {
        restoredPersistedActiveSelectionOnLaunch = false
        guard let draft = draftThreads.first(where: { $0.id == draftID }) ?? (pendingDraft?.id == draftID ? pendingDraft : nil) else {
            return
        }
        if let currentID = selectedThread?.id {
            saveComposerForRealThread(currentID)
        }
        hasClosedActiveSession = false
        selectedThreadID = nil
        pendingDraft = draft.hasUserContent ? nil : draft
        activeDraftID = draft.id
        selectedModelSelection = draft.modelSelection
        selectedRuntimeMode = draft.runtimeMode
        selectedInteractionMode = draft.interactionMode
        selectedPersonaID = draft.personaID
        draftText = draft.draftText
        pendingAttachments = draft.pendingAttachments
        composerUndoResetToken += 1
        composerFocusToken += 1
        notifyDraftStateChanged(immediate: false)
    }

    @discardableResult
    func discardDraft(_ draftID: UUID) -> AgentDraftThread? {
        let removed = draftThreads.first(where: { $0.id == draftID })
            ?? (pendingDraft?.id == draftID ? pendingDraft : nil)
        draftThreads.removeAll { $0.id == draftID }
        if pendingDraft?.id == draftID {
            pendingDraft = nil
        }
        if activeDraftID == draftID {
            activeDraftID = nil
            draftText = ""
            pendingAttachments = []
            selectedThreadID = visibleThreads.first?.id
            if let fallbackID = selectedThreadID {
                restoreComposerForRealThread(fallbackID)
            }
            composerUndoResetToken += 1
        }
        notifyDraftStateChanged(immediate: true)
        return removed
    }

    /// Closes only the active preview / picker / side-chat / draft / thread session without closing any window.
    /// Non-empty drafts stay saved in `draftThreads`; real threads save unsent composer input before deselecting.
    @discardableResult
    func closeActiveSession() -> AgentCloseOutcome {
        if activeImagePreview != nil {
            activeImagePreview = nil
            return .closedImagePreview
        }
        if activeSubagentPreview != nil {
            activeSubagentPreview = nil
            return .closedSubagentPreview
        }
        if rebindThreadProjectPickerPresented {
            if let pending = pendingThreadWorktreeRebind {
                onCancelThreadWorktreeRebind?(pending.id)
            }
            rebindThreadProjectPickerPresented = false
            pendingThreadWorktreeRebind = nil
            return .closedProjectPicker
        }
        if newThreadProjectPickerPresented {
            newThreadProjectPickerPresented = false
            return .closedProjectPicker
        }
        if hasActiveSideChat {
            closeSideChat()
            return .closedSideChat
        }
        if let draft = activeDraft ?? activeDraftID.flatMap({ id in
            draftThreads.first(where: { $0.id == id }) ?? (pendingDraft?.id == id ? pendingDraft : nil)
        }) {
            if !draft.hasUserContent {
                activeDraftID = nil
                if let onDiscardDraft {
                    onDiscardDraft(draft.id)
                } else {
                    draftThreads.removeAll { $0.id == draft.id }
                }
            } else {
                syncActiveDraftContent()
            }
            pendingDraft = nil
            activeDraftID = nil
            selectedThreadID = nil
            hasClosedActiveSession = true
            draftText = ""
            pendingAttachments = []
            composerUndoResetToken += 1
            notifyDraftStateChanged(immediate: true)
            return .closedDraft
        }
        if let current = selectedThread {
            if current.origin == .subagent, let parentID = current.parentThreadID {
                onSelectThread?(parentID)
                return .closedSideChat
            }
            saveComposerForRealThread(current.id)
            closeSideChat()
            activeDraftID = nil
            pendingDraft = nil
            selectedThreadID = nil
            hasClosedActiveSession = true
            draftText = ""
            pendingAttachments = []
            composerUndoResetToken += 1
            notifyDraftStateChanged(immediate: true)
            return .closedThread
        }
        return .none
    }

    /// Consumes and returns any matching draft context (`draftThreads` or `pendingDraft`) right when Send fires.
    func consumeDraftForSend(id: UUID) -> AgentDraftThread? {
        hasClosedActiveSession = false
        var matched: AgentDraftThread?
        if let idx = draftThreads.firstIndex(where: { $0.id == id }) {
            matched = draftThreads.remove(at: idx)
        } else if pendingDraft?.id == id {
            matched = pendingDraft
            pendingDraft = nil
        } else if activeDraftID == id {
            matched = activeDraft
            draftThreads.removeAll { $0.id == id }
            pendingDraft = nil
        }
        if activeDraftID == id {
            activeDraftID = nil
        }
        if pendingDraft?.id == id {
            pendingDraft = nil
        }
        notifyDraftStateChanged(immediate: true)
        return matched
    }

    private func saveComposerForRealThread(_ threadID: UUID) {
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasContent = hasText || !pendingAttachments.isEmpty
        if hasContent {
            unsentComposerByThreadID[threadID] = (draftText, pendingAttachments)
            if !threadIDsWithUnsentInput.contains(threadID) {
                threadIDsWithUnsentInput.insert(threadID)
            }
        } else {
            unsentComposerByThreadID.removeValue(forKey: threadID)
            threadIDsWithUnsentInput.remove(threadID)
        }
    }

    func restoreComposerForRealThread(_ threadID: UUID) {
        if let saved = unsentComposerByThreadID[threadID] {
            if draftText != saved.text { draftText = saved.text }
            if pendingAttachments != saved.attachments { pendingAttachments = saved.attachments }
            if !threadIDsWithUnsentInput.contains(threadID) {
                threadIDsWithUnsentInput.insert(threadID)
            }
        } else {
            if !draftText.isEmpty { draftText = "" }
            if !pendingAttachments.isEmpty { pendingAttachments = [] }
            threadIDsWithUnsentInput.remove(threadID)
        }
    }

    func hasUnsentInput(for threadID: UUID) -> Bool {
        sidebarThreadIDsWithUnsentDraft.contains(threadID)
    }

    func syncActiveRealThreadUnsentState(for threadID: UUID) {
        guard !isSendingCurrentComposer else { return }
        let hasContent = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
        if hasContent {
            unsentComposerByThreadID[threadID] = (draftText, pendingAttachments)
            if !threadIDsWithUnsentInput.contains(threadID) {
                threadIDsWithUnsentInput.insert(threadID)
            }
        } else {
            unsentComposerByThreadID.removeValue(forKey: threadID)
            threadIDsWithUnsentInput.remove(threadID)
        }
        notifyDraftStateChanged(immediate: false)
    }

    func clearUnsentInput(for threadID: UUID) {
        unsentComposerByThreadID.removeValue(forKey: threadID)
        threadIDsWithUnsentInput.remove(threadID)
        notifyDraftStateChanged(immediate: true)
    }

    /// Produces a serializable snapshot of all non-empty drafts, per-thread unsent inputs, and active selection.
    func persistedDraftStateSnapshot() -> PersistedAgentDraftState {
        var unsentMap: [String: PersistedUnsentComposer] = [:]
        for (id, entry) in unsentComposerByThreadID {
            let item = PersistedUnsentComposer(text: entry.text, attachments: entry.attachments)
            if item.hasUserContent {
                unsentMap[id.uuidString] = item
            }
        }
        if !isSendingCurrentComposer, activeDraftID == nil, let tid = selectedThread?.id {
            let activeItem = PersistedUnsentComposer(text: draftText, attachments: pendingAttachments)
            if activeItem.hasUserContent {
                unsentMap[tid.uuidString] = activeItem
            } else {
                unsentMap.removeValue(forKey: tid.uuidString)
            }
        }
        var drafts = draftThreads.filter(\.hasUserContent)
        if !isSendingCurrentComposer,
           selectedThread == nil,
           let currentDraft = activeDraft,
           currentDraft.hasUserContent,
           !drafts.contains(where: { $0.id == currentDraft.id }) {
            drafts.insert(currentDraft, at: 0)
        }
        let persistedActiveDraftID: UUID? = {
            guard let activeDraftID, drafts.contains(where: { $0.id == activeDraftID }) else {
                return nil
            }
            return activeDraftID
        }()
        return PersistedAgentDraftState(
            version: 1,
            draftThreads: drafts,
            unsentComposersByThreadID: unsentMap,
            activeDraftID: persistedActiveDraftID,
            selectedThreadID: persistedActiveDraftID == nil ? selectedThreadID : nil
        )
    }

    /// Restores persisted draft threads and per-thread unsent composer inputs after launch hydration.
    func restorePersistedDraftState(_ state: PersistedAgentDraftState) {
        suppressDraftPersistence = true
        isAwaitingInitialDraftHydration = false
        defer { suppressDraftPersistence = false }

        let validThreadIDs = Set(threads.map(\.id))
        var restoredUnsent: [UUID: (text: String, attachments: [ChatAttachment])] = [:]
        var restoredIDs: Set<UUID> = []
        for (rawID, entry) in state.unsentComposersByThreadID {
            guard let id = UUID(uuidString: rawID),
                  validThreadIDs.contains(id),
                  entry.hasUserContent else { continue }
            restoredUnsent[id] = (entry.text, entry.attachments)
            restoredIDs.insert(id)
        }
        unsentComposerByThreadID = restoredUnsent
        threadIDsWithUnsentInput = restoredIDs
        draftThreads = state.draftThreads.filter(\.hasUserContent)

        if let savedDraftID = state.activeDraftID,
           let savedDraft = draftThreads.first(where: { $0.id == savedDraftID }) {
            hasClosedActiveSession = false
            pendingDraft = nil
            activeDraftID = savedDraft.id
            selectedThreadID = nil
            selectedModelSelection = savedDraft.modelSelection
            selectedRuntimeMode = savedDraft.runtimeMode
            selectedInteractionMode = savedDraft.interactionMode
            selectedPersonaID = savedDraft.personaID
            draftText = savedDraft.draftText
            pendingAttachments = savedDraft.pendingAttachments
            composerUndoResetToken += 1
            restoredPersistedActiveSelectionOnLaunch = true
        } else if let savedThreadID = state.selectedThreadID,
                  threads.contains(where: { $0.id == savedThreadID && !$0.isArchived && !$0.origin.isChildThread }) {
            hasClosedActiveSession = false
            pendingDraft = nil
            activeDraftID = nil
            selectedThreadID = savedThreadID
            restoreComposerForRealThread(savedThreadID)
            composerUndoResetToken += 1
            restoredPersistedActiveSelectionOnLaunch = true
        } else {
            restoredPersistedActiveSelectionOnLaunch = false
        }
    }

    private func notifyDraftStateChanged(immediate: Bool) {
        guard !suppressDraftPersistence, !isAwaitingInitialDraftHydration else { return }
        onDraftStateChanged?(persistedDraftStateSnapshot(), immediate)
    }

    func flushDraftPersistence() {
        notifyDraftStateChanged(immediate: true)
    }

    var hasActiveSideChat: Bool {
        activeSideChatThreadID != nil || pendingSideChatDraft != nil
    }

    func closeSideChat() {
        activeSideChatThreadID = nil
        isSideChatMinimizedToOrb = false
        pendingSideChatDraft = nil
        isSideChatComposerFocused = false
    }

    /// Consumes a pending side-chat draft on first message send, promoting its ID into `activeSideChatThreadID`.
    func consumeSideChatDraftForSend(id: UUID) -> PendingSideChatDraft? {
        guard let draft = pendingSideChatDraft, draft.id == id else { return nil }
        pendingSideChatDraft = nil
        activeSideChatThreadID = draft.id
        return draft
    }

    var activeSideChatThread: AgentThreadRecord? {
        if let activeSideChatThreadID,
           let persisted = threads.first(where: { $0.id == activeSideChatThreadID }) {
            return persisted
        }
        guard let draft = pendingSideChatDraft else { return nil }
        let parent = threads.first(where: { $0.id == draft.parentThreadID })
        let compactQuote = draft.quote
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let titleSuffix = compactQuote.isEmpty ? "" : ": \(String(compactQuote.prefix(36)))"
        let now = Date()
        return AgentThreadRecord(
            id: draft.id,
            title: "Side Chat\(titleSuffix)",
            origin: .sideChat,
            projectID: parent?.projectID,
            repoRootPath: parent?.repoRootPath,
            worktreePath: parent?.worktreePath,
            providerSessionID: nil,
            providerInstanceID: parent?.providerInstanceID ?? selectedModelSelection.instanceID,
            modelSelection: parent?.modelSelection ?? selectedModelSelection,
            runtimeMode: parent?.runtimeMode ?? selectedRuntimeMode,
            interactionMode: .default,
            createdAt: now,
            updatedAt: now,
            parentThreadID: draft.parentThreadID,
            sideChatSourceQuote: draft.quote,
            personaID: draft.personaID ?? parent?.personaID
        )
    }

    /// Lightweight collision-resistant fingerprint of a thread's per-turn `changedFiles` without retaining `[AgentTurnRecord]`.
    private struct ChangedFilesFingerprint: Equatable {
        let turnCount: Int
        let totalFileCount: Int
        let digestA: UInt64
        let digestB: UInt64

        static func make(for turns: [AgentTurnRecord]) -> Self {
            var hA: UInt64 = 14695981039346656037
            var hB: UInt64 = 0xcbf29ce484222325 ^ 0x9e3779b97f4a7c15
            var totalFiles = 0

            @inline(__always)
            func mix(_ value: UInt64) {
                hA ^= value
                hA &*= 1099511628211
                hB = (hB &+ value &+ 0x9e3779b97f4a7c15) &* 0xbf58476d1ce4e5b9
                hB ^= hB >> 27
            }

            @inline(__always)
            func mixString(_ s: String?) {
                guard let s else {
                    mix(0xFFFF_FFFF)
                    return
                }
                mix(UInt64(s.utf8.count))
                for byte in s.utf8 {
                    hA ^= UInt64(byte)
                    hA &*= 1099511628211
                    hB ^= UInt64(byte) &* 0x100000001b3
                    hB = (hB << 7) | (hB >> 57)
                }
            }

            for turn in turns {
                withUnsafeBytes(of: turn.id.uuid) { raw in
                    let lo = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                    let hi = raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
                    mix(lo)
                    mix(hi)
                }
                let files = turn.changedFiles
                mix(UInt64(files.count))
                totalFiles += files.count
                for file in files {
                    mixString(file.path)
                    mixString(file.oldPath)
                    mixString(file.statusCode)
                    mix(UInt64(bitPattern: Int64(file.additions)))
                    mix(UInt64(bitPattern: Int64(file.deletions)))
                    mixString(file.fromTreeOID)
                    mixString(file.toTreeOID)
                    mix(file.isUntracked ? 1 : 0)
                }
            }
            return Self(turnCount: turns.count, totalFileCount: totalFiles, digestA: hA, digestB: hB)
        }
    }

    @ObservationIgnored
    private var changedFilesCache: [UUID: (fingerprint: ChangedFilesFingerprint, files: [TurnChangedFile])] = [:]
    @ObservationIgnored
    private var changedFilesCacheOrder: [UUID] = []

    var activeThreadAggregatedChangedFiles: [TurnChangedFile] {
        aggregatedChangedFiles(for: selectedThread)
    }

    func aggregatedChangedFiles(for thread: AgentThreadRecord?) -> [TurnChangedFile] {
        guard let thread, !thread.turns.isEmpty else { return [] }
        let fingerprint = ChangedFilesFingerprint.make(for: thread.turns)
        if let cached = changedFilesCache[thread.id], cached.fingerprint == fingerprint {
            return cached.files
        }
        let merged = TurnChangedFile.mergeOrdered(thread.turns.flatMap(\.changedFiles))
        if changedFilesCache[thread.id] == nil {
            if changedFilesCacheOrder.count >= 256 {
                let oldest = changedFilesCacheOrder.removeFirst()
                changedFilesCache.removeValue(forKey: oldest)
            }
            changedFilesCacheOrder.append(thread.id)
        }
        changedFilesCache[thread.id] = (fingerprint, merged)
        return merged
    }

    func presentImagePreview(_ attachments: [ChatAttachment], selectedID: UUID) {
        let images = attachments.filter { $0.kind == .image }
        guard !images.isEmpty else { return }
        let idx = images.firstIndex(where: { $0.id == selectedID }) ?? 0
        activeImagePreview = AgentImageLightboxTarget(attachments: images, initialIndex: idx)
    }

    func resolveSubagentThreadID(
        parentThreadID: UUID?,
        subagentID: String,
        childThreadID: UUID?
    ) -> UUID? {
        if let childThreadID {
            return childThreadID
        }
        return threads.first(where: {
            $0.origin == .subagent
                && (parentThreadID == nil || $0.parentThreadID == parentThreadID)
                && $0.subagentMetadata?.providerSubagentID == subagentID
        })?.id
    }

    func resolveSubagentChildThread(
        parentThreadID: UUID?,
        subagentID: String,
        childThreadID: UUID?,
        childSessionID: String? = nil
    ) -> AgentThreadRecord? {
        if let resolvedID = resolveSubagentThreadID(
            parentThreadID: parentThreadID,
            subagentID: subagentID,
            childThreadID: childThreadID
        ), let match = threads.first(where: { $0.id == resolvedID }) {
            return match
        }
        if let sid = childSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return threads.first(where: {
                $0.origin == .subagent
                    && (parentThreadID == nil || $0.parentThreadID == parentThreadID)
                    && $0.subagentMetadata?.childSessionID == sid
            })
        }
        return nil
    }

    func subagentLiveActivity(
        parentThreadID: UUID?,
        subagentID: String,
        childThreadID: UUID?,
        childSessionID: String?,
        status: AgentSubagentStatus
    ) -> AlmaSubagentLiveActivity {
        guard status.isActive else { return .starting }
        let child = resolveSubagentChildThread(
            parentThreadID: parentThreadID,
            subagentID: subagentID,
            childThreadID: childThreadID,
            childSessionID: childSessionID
        )
        return AlmaSubagentLiveActivity.resolve(status: status, childThread: child)
    }

    func presentSubagentSessionPreview(
        from entry: AgentThreadRecord.SubagentEntry,
        parentThread: AgentThreadRecord?
    ) {
        let resolvedChildID = resolveSubagentThreadID(
            parentThreadID: parentThread?.id,
            subagentID: entry.id,
            childThreadID: entry.childThreadID
        )
        activeSubagentPreview = AgentSubagentPreviewTarget(
            mode: .session,
            parentThreadID: parentThread?.id,
            subagentID: entry.id,
            childThreadID: resolvedChildID,
            childSessionID: entry.childSessionID,
            title: entry.title,
            role: entry.role,
            agentType: entry.agentType,
            modelID: entry.modelID,
            status: entry.status,
            prompt: entry.prompt,
            resultText: entry.resultText,
            errorMessage: entry.errorMessage,
            usage: entry.usage,
            durationMs: entry.durationMs,
            repoRootPath: parentThread?.worktreePath ?? parentThread?.repoRootPath ?? activeRepoOrWorktreeRoot
        )
    }

    func effectiveSwarmParentThread(for thread: AgentThreadRecord?) -> AgentThreadRecord? {
        guard let thread else { return nil }
        if thread.origin == .subagent, let parentID = thread.parentThreadID {
            return threads.first(where: { $0.id == parentID }) ?? thread
        }
        return thread
    }

    func effectiveSwarmBoardState(for thread: AgentThreadRecord?) -> SwarmBoardState? {
        let resolvedParent = effectiveSwarmParentThread(for: thread)
        let rawBoard: SwarmBoardState? = {
            if let direct = thread?.swarmBoardState {
                return direct
            }
            if thread?.origin == .subagent {
                return resolvedParent?.swarmBoardState
            }
            return nil
        }()
        guard let rawBoard else { return nil }
        if resolvedParent?.isSwarmHostActive == true {
            return rawBoard
        }
        return rawBoard.finalizedForEndedSession()
    }

    func openSwarmBoardDrawer(highlightedSeq: Int? = nil) {
        swarmBoardHighlightedSeq = highlightedSeq
        isSwarmBoardDrawerPresented = true
    }

    func toggleSwarmBoardDrawer() {
        if isSwarmBoardDrawerPresented {
            isSwarmBoardDrawerPresented = false
        } else {
            swarmBoardHighlightedSeq = nil
            isSwarmBoardDrawerPresented = true
        }
    }

    func presentSwarmMemberSession(
        memberName: String,
        conversationID: String?,
        for thread: AgentThreadRecord?
    ) {
        let parent = effectiveSwarmParentThread(for: thread)
        let normalizedMember = memberName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^@", with: "", options: .regularExpression)
            .lowercased()
        let entries = parent?.subagentEntries ?? []

        if let cid = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cid.isEmpty,
           let matchedByCID = entries.first(where: { $0.childSessionID == cid }) {
            presentSubagentSessionPreview(from: matchedByCID, parentThread: parent)
            return
        }

        if let matchedByHandle = entries.first(where: { entry in
            let roleLower = (entry.role ?? "").lowercased()
            let titleLower = entry.title.lowercased()
            return roleLower == "@\(normalizedMember)"
                || roleLower.hasPrefix("@\(normalizedMember) ")
                || roleLower == normalizedMember
                || titleLower == "@\(normalizedMember)"
                || titleLower.hasPrefix("@\(normalizedMember) ")
                || titleLower == normalizedMember
        }) {
            presentSubagentSessionPreview(from: matchedByHandle, parentThread: parent)
            return
        }

        if let cid = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
            let matchedChild = threads.first(where: {
                $0.origin == .subagent
                    && (parent == nil || $0.parentThreadID == parent?.id)
                    && $0.subagentMetadata?.childSessionID == cid
            })
            let meta = matchedChild?.subagentMetadata
            activeSubagentPreview = AgentSubagentPreviewTarget(
                mode: .session,
                parentThreadID: parent?.id,
                subagentID: meta?.providerSubagentID ?? "swarm:\(memberName)",
                childThreadID: matchedChild?.id,
                childSessionID: cid,
                title: matchedChild?.title ?? "@\(memberName)",
                role: meta?.role ?? "@\(memberName)",
                agentType: meta?.agentType ?? "swarm",
                modelID: meta?.modelID ?? matchedChild?.modelSelection.modelID,
                status: meta?.status ?? (matchedChild?.isRunning == true ? .running : .completed),
                prompt: meta?.prompt,
                resultText: meta?.resultText,
                errorMessage: meta?.errorMessage,
                usage: matchedChild?.turns.last?.trace,
                durationMs: {
                    if let s = meta?.startedAt, let e = meta?.finishedAt {
                        return max(0, Int(e.timeIntervalSince(s) * 1000))
                    }
                    return nil
                }(),
                repoRootPath: matchedChild?.worktreePath ?? parent?.worktreePath ?? parent?.repoRootPath ?? activeRepoOrWorktreeRoot
            )
        }
    }

    func presentSubagentSessionPreview(
        from entry: AlmaTimelineSegment.SubagentEntry,
        parentThread: AgentThreadRecord?
    ) {
        presentSubagentPreview(mode: .session, from: entry, parentThread: parentThread)
    }

    func presentSubagentResultPreview(
        from entry: AlmaTimelineSegment.SubagentEntry,
        parentThread: AgentThreadRecord?
    ) {
        presentSubagentPreview(mode: .result, from: entry, parentThread: parentThread)
    }

    private func presentSubagentPreview(
        mode: AgentSubagentPreviewTarget.Mode,
        from entry: AlmaTimelineSegment.SubagentEntry,
        parentThread: AgentThreadRecord?
    ) {
        let resolvedChildID = resolveSubagentThreadID(
            parentThreadID: parentThread?.id,
            subagentID: entry.subagentID,
            childThreadID: entry.childThreadID
        )
        activeSubagentPreview = AgentSubagentPreviewTarget(
            mode: mode,
            parentThreadID: parentThread?.id,
            subagentID: entry.subagentID,
            childThreadID: resolvedChildID,
            childSessionID: entry.childSessionID,
            title: entry.title,
            role: entry.role,
            agentType: entry.agentType,
            modelID: entry.modelID,
            status: entry.status,
            prompt: entry.prompt,
            resultText: entry.resultText,
            errorMessage: entry.errorMessage,
            usage: entry.usage,
            durationMs: entry.durationMs,
            repoRootPath: parentThread?.worktreePath ?? parentThread?.repoRootPath ?? activeRepoOrWorktreeRoot
        )
    }

    func openFullSubagentThread(_ childThreadID: UUID) {
        activeSubagentPreview = nil
        onOpenSubagentThread?(childThreadID)
    }

    var activeRepoOrWorktreeRoot: String? {
        if let thread = selectedThread {
            let isNoProject = (thread.projectID == nil && thread.repoRootPath == nil)
            let resolvedProject = Self.resolvedWorkspaceProjectItem(
                forThread: thread,
                draft: nil,
                projects: projectsSnapshot,
                activeProjectID: activeProjectID,
                activeWorktreePath: activeWorktreePath,
                activeRepoRootPath: activeRepoRootPath
            )
            return Self.effectiveExistingWorkspacePath(
                worktreePath: thread.worktreePath,
                repoRootPath: thread.repoRootPath,
                resolvedProjectPath: resolvedProject?.path,
                isNoProject: isNoProject
            ) ?? activeWorktreePath ?? activeRepoRootPath
        }
        if let draft = activeDraft {
            let isNoProject = (draft.projectID == nil && draft.repoRootPath == nil)
            let resolvedProject = Self.resolvedWorkspaceProjectItem(
                forThread: nil,
                draft: draft,
                projects: projectsSnapshot,
                activeProjectID: activeProjectID,
                activeWorktreePath: activeWorktreePath,
                activeRepoRootPath: activeRepoRootPath
            )
            return Self.effectiveExistingWorkspacePath(
                worktreePath: draft.worktreePath,
                repoRootPath: draft.repoRootPath,
                resolvedProjectPath: resolvedProject?.path,
                isNoProject: isNoProject
            ) ?? activeWorktreePath ?? activeRepoRootPath
        }
        return activeWorktreePath ?? activeRepoRootPath
    }

    var activePersona: AgentPersonaDefinition? {
        let targetID = selectedThread?.personaID ?? selectedPersonaID
        if let targetID, let match = availablePersonas.first(where: { $0.id == targetID }) {
            return match
        }
        return availablePersonas.first(where: { $0.isDefault })
    }

    var activeModelDescriptor: ProviderModelDescriptor? {
        let selection = selectedThread?.modelSelection ?? selectedModelSelection
        let scoped = availableModels.filter { $0.provider == selection.provider }
        let base = AgentModelDisplayHelpers.baseModels(from: scoped, selectedModelID: nil)
        if let matched = AgentModelDisplayHelpers.matchingBaseDescriptor(
            selectedID: selection.modelID,
            provider: selection.provider,
            baseModels: base,
            rawAvailableModels: scoped
        ) {
            return matched
        }
        return base.first(where: \.isDefault) ?? base.first ?? scoped.first(where: \.isDefault) ?? scoped.first
    }

    func activeInstance(for selection: ModelSelection) -> ProviderInstanceConfig? {
        if let instanceID = selection.instanceID,
           let exact = providerInstances.first(where: { $0.id == instanceID && $0.kind == selection.provider }) {
            return exact
        }
        let enabled = providerInstances.filter(\.isEnabled)
        return enabled.first(where: { $0.kind == selection.provider })
            ?? providerInstances.first(where: { $0.kind == selection.provider })
    }

    func providerDisplayLabel(for selection: ModelSelection) -> String {
        activeInstance(for: selection)?.label ?? selection.provider.displayName
    }

    func resolvedModelDisplayName(for selection: ModelSelection) -> String? {
        AgentModelDisplayHelpers.resolvedModelDisplayName(
            for: selection,
            instance: activeInstance(for: selection),
            availableModels: availableModels
        )
    }

    func displayTitle(for selection: ModelSelection) -> String {
        let providerLabel = providerDisplayLabel(for: selection)
        if let modelDisplay = resolvedModelDisplayName(for: selection) {
            return "\(providerLabel) · \(modelDisplay)"
        }
        return providerLabel
    }
}

// MARK: - Model & Reasoning Display Helpers

enum AgentModelDisplayHelpers {
    private static let effortSuffixPattern = #"\s*\((?:low|medium|med|high|xhigh|very[ _-]?high|max|minimal)\)\s*$"#
    private static let effortSuffixRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: effortSuffixPattern, options: [.caseInsensitive])
    }()

    /// Strips fallback effort suffixes such as `(Low)`, `(Medium)`, `(High)`, or `(XHigh)` from model display names.
    static func cleanBaseModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = effortSuffixRegex else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let stripped = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
        let result = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? trimmed : result
    }

    /// Collapses variant descriptors sharing the same base model name so the model menu stays strictly base-model only.
    static func baseModels(
        from rawModels: [ProviderModelDescriptor],
        selectedModelID: String?
    ) -> [ProviderModelDescriptor] {
        var order: [String] = []
        var grouped: [String: [ProviderModelDescriptor]] = [:]
        for model in rawModels {
            let key = cleanBaseModelName(model.name).lowercased()
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(model)
        }

        return order.compactMap { key in
            guard let variants = grouped[key], let first = variants.first else { return nil }
            let preferred = variants.first(where: { $0.id == selectedModelID })
                ?? variants.first(where: \.isDefault)
                ?? first
            let strippedPreferred = ProviderRegistry.stripEffortSuffix(id: preferred.id, name: preferred.name)
            var mergedEfforts: [String] = []
            var seenEfforts: Set<String> = []
            for variant in variants {
                let extracted = ProviderRegistry.stripEffortSuffix(id: variant.id, name: variant.name).extractedEffort
                let candidates = variant.supportedReasoningEfforts + (extracted.map { [$0] } ?? [])
                for effort in candidates {
                    let norm = effort.lowercased()
                    if seenEfforts.insert(norm).inserted {
                        mergedEfforts.append(effort)
                    }
                }
            }
            return ProviderModelDescriptor(
                id: strippedPreferred.baseID,
                name: cleanBaseModelName(strippedPreferred.baseName),
                provider: preferred.provider,
                isDefault: variants.contains(where: \.isDefault),
                supportedReasoningEfforts: mergedEfforts.isEmpty ? preferred.supportedReasoningEfforts : mergedEfforts,
                defaultReasoningEffort: preferred.defaultReasoningEffort,
                options: preferred.options,
                contextWindow: preferred.contextWindow ?? variants.compactMap(\.contextWindow).first,
                creditMultiplier: preferred.creditMultiplier ?? variants.compactMap(\.creditMultiplier).first,
                promotionLabel: preferred.promotionLabel ?? variants.compactMap(\.promotionLabel).first
            )
        }
    }

    /// Merges discovered `baseModels` with `instance`'s enabled/custom model IDs and applies any custom display name aliases.
    static func mergedModels(
        for instance: ProviderInstanceConfig?,
        kind: T3ProviderKind,
        baseModels: [ProviderModelDescriptor]
    ) -> [ProviderModelDescriptor] {
        let disabledSet = Set(instance?.disabledModelIDs ?? [])
        var result = baseModels.filter { !disabledSet.contains($0.id) }
        var existingIDs = Set(result.map(\.id))
        for rawCustom in instance?.customModelIDs ?? [] {
            let trimmed = rawCustom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !disabledSet.contains(trimmed),
                  existingIDs.insert(trimmed).inserted else { continue }
            result.append(ProviderModelDescriptor(
                id: trimmed,
                name: trimmed,
                provider: kind,
                supportedReasoningEfforts: []
            ))
        }
        let normalized = self.baseModels(from: result, selectedModelID: nil)
        guard let instance else { return normalized }
        return normalized.map { descriptor in
            var copy = descriptor
            copy.name = instance.displayName(forModelID: descriptor.id, defaultName: descriptor.name)
            return copy
        }
    }

    static func isModelMatch(
        _ baseModel: ProviderModelDescriptor,
        selectedID: String?,
        availableModels: [ProviderModelDescriptor]
    ) -> Bool {
        guard let selectedID = ProviderInstanceConfig.nonEmpty(selectedID) else { return false }
        if baseModel.id == selectedID { return true }
        let baseNormalized = ProviderRegistry.stripEffortSuffix(id: baseModel.id, name: baseModel.name).baseID
        let selectedNormalized = ProviderRegistry.stripEffortSuffix(id: selectedID, name: selectedID).baseID
        if baseNormalized.caseInsensitiveCompare(selectedNormalized) == .orderedSame {
            return true
        }
        if let selectedDesc = availableModels.first(where: { $0.id == selectedID }) {
            let cleanDesc = cleanBaseModelName(selectedDesc.name)
            if cleanDesc.caseInsensitiveCompare(baseModel.name) == .orderedSame {
                return true
            }
            let descStripped = ProviderRegistry.stripEffortSuffix(id: selectedDesc.id, name: selectedDesc.name).baseID
            if descStripped.caseInsensitiveCompare(baseNormalized) == .orderedSame {
                return true
            }
        }
        return false
    }

    /// Resolves the canonical base `ProviderModelDescriptor` matching `selectedID`,
    /// handling legacy or variant IDs such as `"gemini-4-hydrogen-low"`.
    static func matchingBaseDescriptor(
        selectedID: String?,
        provider: T3ProviderKind,
        baseModels: [ProviderModelDescriptor],
        rawAvailableModels: [ProviderModelDescriptor]
    ) -> ProviderModelDescriptor? {
        guard let selectedID = ProviderInstanceConfig.nonEmpty(selectedID) else { return nil }
        if let exact = baseModels.first(where: { $0.id == selectedID }) {
            return exact
        }
        let scoped = rawAvailableModels.filter { $0.provider == provider }
        if let matched = baseModels.first(where: {
            isModelMatch($0, selectedID: selectedID, availableModels: scoped)
        }) {
            return matched
        }
        return scoped.first(where: { $0.id == selectedID })
    }

    /// Resolves the UI display label for `selection`, prioritizing user-customized aliases over clean base names.
    static func resolvedModelDisplayName(
        for selection: ModelSelection,
        instance: ProviderInstanceConfig?,
        availableModels: [ProviderModelDescriptor]
    ) -> String? {
        guard let rawModelID = ProviderInstanceConfig.nonEmpty(selection.modelID) else {
            return nil
        }
        let scoped = availableModels.filter { $0.provider == selection.provider }
        let baseModels = baseModels(from: scoped, selectedModelID: nil)
        let instModels = mergedModels(for: instance, kind: selection.provider, baseModels: baseModels)

        if let instMatch = instModels.first(where: {
            isModelMatch($0, selectedID: rawModelID, availableModels: scoped)
        }) {
            return instMatch.name
        }

        let strippedID = ProviderRegistry.stripEffortSuffix(id: rawModelID, name: rawModelID).baseID
        let rawDescName = scoped.first(where: { $0.id == rawModelID })?.name
            ?? scoped.first(where: { $0.id == strippedID })?.name
            ?? strippedID
        let clean = cleanBaseModelName(rawDescName)
        return instance?.displayName(forModelID: rawModelID, defaultName: clean) ?? clean
    }

    /// Extracts explicit or variant-suffix reasoning effort for `selection` + optional base `descriptor`.
    static func resolvedReasoningEffort(
        for selection: ModelSelection,
        descriptor: ProviderModelDescriptor?
    ) -> String? {
        if let direct = ProviderInstanceConfig.nonEmpty(selection.reasoningEffort) {
            return direct
        }
        if let optionID = thinkingOption(in: descriptor)?.id,
           let val = ProviderInstanceConfig.nonEmpty(selection.options.first(where: { $0.optionID == optionID })?.value) {
            return val
        }
        if let rawID = ProviderInstanceConfig.nonEmpty(selection.modelID) {
            let stripped = ProviderRegistry.stripEffortSuffix(id: rawID, name: rawID)
            if let inferred = ProviderInstanceConfig.nonEmpty(stripped.extractedEffort) {
                return inferred
            }
        }
        return ProviderInstanceConfig.nonEmpty(descriptor?.defaultReasoningEffort)
    }

    /// Normalizes a `ModelSelection` to hold a base model ID while keeping reasoning effort separated.
    static func normalizedBaseSelection(
        _ selection: ModelSelection,
        availableModels: [ProviderModelDescriptor]
    ) -> ModelSelection {
        var copy = selection
        let scoped = availableModels.filter { $0.provider == selection.provider }
        let baseModels = baseModels(from: scoped, selectedModelID: nil)
        if let rawID = ProviderInstanceConfig.nonEmpty(selection.modelID) {
            if let matched = matchingBaseDescriptor(
                selectedID: rawID,
                provider: selection.provider,
                baseModels: baseModels,
                rawAvailableModels: scoped
            ) {
                copy.modelID = matched.id
                if copy.reasoningEffort == nil {
                    copy.reasoningEffort = ProviderRegistry.stripEffortSuffix(id: rawID, name: rawID).extractedEffort
                }
            } else {
                let stripped = ProviderRegistry.stripEffortSuffix(id: rawID, name: rawID)
                if stripped.baseID != rawID {
                    copy.modelID = stripped.baseID
                    if copy.reasoningEffort == nil {
                        copy.reasoningEffort = stripped.extractedEffort
                    }
                }
            }
        }
        let descriptor = matchingBaseDescriptor(
            selectedID: copy.modelID,
            provider: copy.provider,
            baseModels: baseModels,
            rawAvailableModels: scoped
        )
        if let optionID = thinkingOption(in: descriptor)?.id,
           let effort = ProviderInstanceConfig.nonEmpty(copy.reasoningEffort) {
            copy.options.removeAll { $0.optionID == optionID }
            copy.options.append(ProviderOptionSelection(optionID: optionID, value: effort))
        }
        return copy
    }

    /// Finds the reasoning/thinking option exposed by a model descriptor, if any.
    static func thinkingOption(in descriptor: ProviderModelDescriptor?) -> ProviderOptionDescriptor? {
        descriptor?.options.first(where: {
            let key = $0.id.lowercased()
            let cat = ($0.category ?? "").lowercased()
            return key.contains("thought") || key.contains("reason") || cat.contains("thought") || cat.contains("reason")
        })
    }

    /// Builds a `ModelSelection` for `targetModel` while preserving the user's chosen `reasoningEffort` when supported.
    static func selectionPreservingEffort(
        for targetModel: ProviderModelDescriptor,
        provider: T3ProviderKind,
        previous: ModelSelection,
        previousDescriptor: ProviderModelDescriptor?
    ) -> ModelSelection {
        let prevThoughtOption = thinkingOption(in: previousDescriptor)
        let previousEffort: String? = {
            if let direct = previous.reasoningEffort, !direct.isEmpty {
                return direct
            }
            if let optID = prevThoughtOption?.id,
               let val = previous.options.first(where: { $0.optionID == optID })?.value,
               !val.isEmpty {
                return val
            }
            return nil
        }()

        let nextThoughtOption = thinkingOption(in: targetModel)
        let supported: [String] = {
            if let choices = nextThoughtOption?.choices, !choices.isEmpty {
                return choices.map(\.value)
            }
            return targetModel.supportedReasoningEfforts
        }()

        let chosenEffort: String? = {
            if let previousEffort {
                if supported.isEmpty {
                    return previousEffort
                }
                if let matched = supported.first(where: { $0.caseInsensitiveCompare(previousEffort) == .orderedSame }) {
                    return matched
                }
            }
            return targetModel.defaultReasoningEffort ?? previousEffort
        }()

        let isSameProvider = (provider == previous.provider)
        var updatedOptions = isSameProvider
            ? previous.options.filter { opt in
                let key = opt.optionID.lowercased()
                return !key.contains("thought") && !key.contains("reason")
            }
            : []
        if let optionID = nextThoughtOption?.id, let chosenEffort, !chosenEffort.isEmpty {
            updatedOptions.append(ProviderOptionSelection(optionID: optionID, value: chosenEffort))
        }

        return ModelSelection(
            provider: provider,
            instanceID: isSameProvider ? previous.instanceID : nil,
            modelID: targetModel.id,
            reasoningEffort: chosenEffort,
            options: updatedOptions
        )
    }

    /// Returns the exact reasoning effort choices supported by `descriptor` (or conservative provider fallback only when unprobed).
    static func reasoningChoices(
        for descriptor: ProviderModelDescriptor?,
        provider: T3ProviderKind
    ) -> [(value: String, label: String)] {
        if let thoughtOption = thinkingOption(in: descriptor), !thoughtOption.choices.isEmpty {
            return thoughtOption.choices.map {
                ($0.value, friendlyReasoningLabel($0.value, fallback: $0.label))
            }
        }
        if let supported = descriptor?.supportedReasoningEfforts, !supported.isEmpty {
            return supported.map {
                ($0, friendlyReasoningLabel($0))
            }
        }
        // Known model without any declared reasoning efforts: do not fabricate unsupported tiers.
        if descriptor != nil {
            return []
        }
        switch provider {
        case .codex:
            return ["low", "medium", "high", "xhigh"].map { ($0, friendlyReasoningLabel($0)) }
        case .agy, .claude, .opencode:
            return ["low", "medium", "high"].map { ($0, friendlyReasoningLabel($0)) }
        default:
            return []
        }
    }

    /// Maps raw effort strings (`low`, `medium`, `high`, `xhigh`, `max`) to localized user-friendly labels.
    static func friendlyReasoningLabel(_ value: String, fallback: String? = nil) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none":
            return L("Off", "关闭")
        case "minimal", "min":
            return L("Minimal", "极低")
        case "low":
            return L("Low", "低")
        case "medium", "med":
            return L("Medium", "中")
        case "high":
            return L("High", "高")
        case "xhigh", "very_high", "very-high", "veryhigh":
            return L("Very High", "极高")
        case "max":
            return L("Max", "最高")
        default:
            if let fallback, !fallback.isEmpty {
                return fallback
            }
            return value.capitalized
        }
    }
}

// MARK: - Main Workspace View

/// Persistent, compact Alma-inspired workspace pane for multi-turn agent threads, approvals, skills, schedules, side chat, and mobile connect.
struct AgentWorkspaceView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var showConnectSheet = false
    @State private var showSchedulesSkillsSheet = false
    @State private var schedulesInitialTab: SchedulesAndSkillsSheet.Tab = .schedules
    @State private var showChangedFilesPopover = false
    @State private var composerDockHeight: CGFloat = 120
    @State private var queuedStripHeight: CGFloat = 0
    @State private var attachmentStripHeight: CGFloat = 0
    @State private var taskStepsOverlayHeight: CGFloat = 0
    @State private var sendFlightCoordinator = AgentMessageFlightCoordinator()

    private var thread: AgentThreadRecord? { viewModel.selectedThread }

    private var hasQueuedStrip: Bool {
        guard let thread, !thread.queuedMessages.isEmpty, thread.origin != .subagent else { return false }
        return true
    }

    private var hasPendingAttachments: Bool {
        thread?.origin != .subagent && !viewModel.pendingAttachments.isEmpty
    }

    private var dockInsets: AgentComposerDockInsets {
        AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: composerDockHeight,
            queuedStripHeight: queuedStripHeight,
            hasQueuedStrip: hasQueuedStrip,
            attachmentStripHeight: attachmentStripHeight,
            hasPendingAttachments: hasPendingAttachments,
            taskStepsOverlayHeight: taskStepsOverlayHeight
        )
    }

    var body: some View {
        GeometryReader { geo in
            let parentThread = viewModel.effectiveSwarmParentThread(for: thread)
            let swarmBoardState = viewModel.effectiveSwarmBoardState(for: thread)
            let showSwarmDrawer = viewModel.isSwarmBoardDrawerPresented && swarmBoardState != nil
            let useSideBySideDrawer = showSwarmDrawer && geo.size.width >= 760
            let sideBySideDrawerWidth: CGFloat = useSideBySideDrawer
                ? min(max(300, CGFloat(viewModel.swarmBoardDrawerWidth)), max(300, geo.size.width * 0.48))
                : 0
            let mainColumnWidth = useSideBySideDrawer
                ? max(320, geo.size.width - sideBySideDrawerWidth - 1)
                : geo.size.width
            let drawerOpenURL = viewModel.onOpenLink

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    threadHeaderBar
                        .frame(minWidth: 0, maxWidth: .infinity)
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                    mainConversationColumn(availableWidth: mainColumnWidth)
                }
                .frame(width: mainColumnWidth, height: geo.size.height, alignment: .top)
                .clipped()
                .overlay(alignment: .bottom) {
                    AgentTaskStepsOverlay(
                        threadID: thread?.id,
                        turnID: thread?.turns.last?.id,
                        steps: thread?.currentTurnTaskSteps ?? [],
                        isTurnActive: thread?.turns.last?.status.isActive ?? (thread?.isRunning ?? false),
                        containerWidth: mainColumnWidth,
                        containerHeight: geo.size.height,
                        chatWidthMode: viewModel.effectiveChatWidthMode,
                        composerDockHeight: dockInsets.taskStepsDockHeight,
                        onHeightChange: { newHeight in
                            if abs(newHeight - taskStepsOverlayHeight) > 0.5 {
                                taskStepsOverlayHeight = newHeight
                            }
                        }
                    )
                }
                .overlay(alignment: .bottom) {
                    AgentFloatingQuestionOverlay(
                        viewModel: viewModel,
                        thread: thread,
                        containerSize: CGSize(width: mainColumnWidth, height: geo.size.height),
                        composerDockHeight: dockInsets.floatingQuestionDockHeight
                    )
                }
                .overlay {
                    AgentSideChatOverlayHost(
                        viewModel: viewModel,
                        containerSize: CGSize(width: mainColumnWidth, height: geo.size.height)
                    )
                }

                if useSideBySideDrawer, let swarmBoardState {
                    ResizeHandle(
                        width: $viewModel.swarmBoardDrawerWidth,
                        range: 300...max(340, Double(geo.size.width * 0.48)),
                        invertDirection: true
                    )

                    AgentSwarmBoardDrawer(
                        boardState: swarmBoardState,
                        subagentEntries: parentThread?.subagentEntries ?? [],
                        repoRootPath: parentThread?.worktreePath ?? parentThread?.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot,
                        initialHighlightedSeq: viewModel.swarmBoardHighlightedSeq,
                        isCompactOverlay: false,
                        onOpenMemberSession: { memberName, conversationID in
                            viewModel.presentSwarmMemberSession(
                                memberName: memberName,
                                conversationID: conversationID,
                                for: thread
                            )
                        },
                        onOpenURL: drawerOpenURL,
                        onClose: {
                            withAnimation(.snappy(duration: 0.18)) {
                                viewModel.isSwarmBoardDrawerPresented = false
                            }
                        }
                    )
                    .id(thread?.id)
                    .frame(width: sideBySideDrawerWidth, height: geo.size.height)
                    .background(Color.difSidebar.opacity(0.62))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .clipped()
            .overlay(alignment: .trailing) {
                if showSwarmDrawer && !useSideBySideDrawer, let swarmBoardState {
                    let overlayWidth = min(max(300, geo.size.width * 0.90), 420)
                    ZStack(alignment: .trailing) {
                        Color.black.opacity(0.16)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(.snappy(duration: 0.18)) {
                                    viewModel.isSwarmBoardDrawerPresented = false
                                }
                            }

                        AgentSwarmBoardDrawer(
                            boardState: swarmBoardState,
                            subagentEntries: parentThread?.subagentEntries ?? [],
                            repoRootPath: parentThread?.worktreePath ?? parentThread?.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot,
                            initialHighlightedSeq: viewModel.swarmBoardHighlightedSeq,
                            isCompactOverlay: true,
                            onOpenMemberSession: { memberName, conversationID in
                                viewModel.presentSwarmMemberSession(
                                    memberName: memberName,
                                    conversationID: conversationID,
                                    for: thread
                                )
                            },
                            onOpenURL: drawerOpenURL,
                            onClose: {
                                withAnimation(.snappy(duration: 0.18)) {
                                    viewModel.isSwarmBoardDrawerPresented = false
                                }
                            }
                        )
                        .id(thread?.id)
                        .frame(width: overlayWidth)
                        .frame(maxHeight: .infinity)
                        .popupPanel(cornerRadius: 14)
                        .padding(.vertical, 6)
                        .padding(.trailing, 6)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay {
                if viewModel.layoutMode != .detachedWindow,
                   let subagentTarget = viewModel.activeSubagentPreview {
                    AgentSubagentPreviewOverlay(
                        viewModel: viewModel,
                        target: subagentTarget,
                        onDismiss: { viewModel.activeSubagentPreview = nil },
                        onOpenFullThread: { childThreadID in
                            viewModel.openFullSubagentThread(childThreadID)
                        }
                    )
                    .transition(.opacity.animation(.easeOut(duration: 0.14)))
                }
            }
            .overlay {
                if viewModel.layoutMode != .detachedWindow,
                   let overlayTarget = viewModel.activeChangedFilesAIOverlay {
                    changedFilesAIOverlayView(for: overlayTarget)
                        .transition(.opacity.animation(.easeOut(duration: 0.14)))
                }
            }
        }
        .background(Color.clear)
        .background(
            AgentSurfaceClickMonitorBridge {
                viewModel.acknowledgeActiveThreadInteraction()
            }
        )
        .onDisappear {
            viewModel.isMainComposerFocused = false
            viewModel.isSideChatComposerFocused = false
        }
        .sheet(isPresented: $showConnectSheet) {
            ConnectPairingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSchedulesSkillsSheet) {
            SchedulesAndSkillsSheet(viewModel: viewModel, initialTab: schedulesInitialTab)
        }
        .onChange(of: viewModel.connectSheetToken) { _, _ in
            guard viewModel.layoutMode != .detachedWindow else { return }
            showConnectSheet = true
        }
        .onChange(of: viewModel.schedulesSheetToken) { _, _ in
            guard viewModel.layoutMode != .detachedWindow else { return }
            schedulesInitialTab = .schedules
            showSchedulesSkillsSheet = true
        }
    }

    private func mainConversationColumn(availableWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            if let thread, thread.origin == .subagent {
                AgentSubagentHeaderBanner(
                    viewModel: viewModel,
                    subagentThread: thread
                )
                Rectangle().fill(Color.difHairline).frame(height: 1)
            } else if let thread {
                if thread.origin == .review || thread.origin == .grouping {
                    AgentReadOnlyContextHeaderBanner(
                        viewModel: viewModel,
                        thread: thread
                    )
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                }
                let subagentEntries = thread.subagentEntries
                if !subagentEntries.isEmpty || thread.swarmBoardState != nil {
                    AgentParentSubagentsStrip(
                        viewModel: viewModel,
                        entries: subagentEntries,
                        parentThread: thread
                    )
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                }
            }

            ZStack(alignment: .bottom) {
                AgentTimelineScrollView(
                    viewModel: viewModel,
                    thread: thread,
                    containerWidth: availableWidth,
                    bottomOverlayInset: dockInsets.timelineBottomOverlayInset
                )

                // Floating bottom dock: queued messages + composer (leaving room above for task overlays).
                VStack(spacing: 6) {
                    if let thread, !thread.queuedMessages.isEmpty, thread.origin != .subagent {
                        AgentQueuedMessagesStrip(viewModel: viewModel, thread: thread, containerWidth: availableWidth)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                                if abs(newHeight - queuedStripHeight) > 0.5 {
                                    queuedStripHeight = newHeight
                                }
                            }
                            .onDisappear {
                                queuedStripHeight = 0
                            }
                    }

                    if let thread, thread.origin == .subagent {
                        AgentSubagentFooterBar(
                            viewModel: viewModel,
                            subagentThread: thread
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            if abs(newHeight - composerDockHeight) > 0.5 {
                                composerDockHeight = newHeight
                            }
                        }
                    } else {
                        AgentComposerPanel(
                            viewModel: viewModel,
                            thread: thread,
                            containerWidth: availableWidth,
                            isFlatAlmaMode: true,
                            onComposerDockHeightChange: { newHeight in
                                if abs(newHeight - composerDockHeight) > 0.5 {
                                    composerDockHeight = newHeight
                                }
                            },
                            onAttachmentStripHeightChange: { newHeight in
                                if abs(newHeight - attachmentStripHeight) > 0.5 {
                                    attachmentStripHeight = newHeight
                                }
                            },
                            onOpenPersonasManager: {
                                if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                                    onOpenSettingsTab("agent")
                                } else {
                                    schedulesInitialTab = .personas
                                    showSchedulesSkillsSheet = true
                                }
                            }
                        )
                    }
                }

                AgentMessageFlightOverlay(coordinator: sendFlightCoordinator)
                    .environment(\.almaUseFlatSurface, true)
                    .environment(\.almaLiquidGlassEnabled, Settings.shared.agentContentLiquidGlass)
                    .zIndex(30)
            }
            .coordinateSpace(name: AgentMessageFlightSpace.name)
            .environment(\.agentMessageFlightCoordinator, sendFlightCoordinator)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    // MARK: - Header & Thread Switcher

    private var threadHeaderBar: some View {
        let changedFiles = viewModel.activeThreadAggregatedChangedFiles
        return HStack(spacing: 5) {
            AgentThreadSwitcherMenu(viewModel: viewModel, currentThread: thread)

            if !changedFiles.isEmpty {
                AgentChangedFilesPopoverButton(
                    files: changedFiles,
                    aiState: thread.map { viewModel.changedFilesAIState(for: $0.id) } ?? AgentChangedFilesAITaskState(),
                    isPresented: $showChangedFilesPopover,
                    onOpenDiff: { file in
                        viewModel.onOpenTurnChangedFileDiff?(file)
                    },
                    onAICommit: thread.map { currentThread in
                        { viewModel.onAICommitChangedFiles?(currentThread.id, changedFiles) }
                    },
                    onGenerateCommitMessage: thread.map { currentThread in
                        { viewModel.onGenerateChangedFilesCommitMessage?(currentThread.id, changedFiles) }
                    },
                    onReview: thread.map { currentThread in
                        { preset in viewModel.onReviewChangedFiles?(currentThread.id, changedFiles, preset) }
                    },
                    onManageReviewPrompts: {
                        viewModel.onOpenSettingsTab?(SettingsTab.ai.rawValue)
                    },
                    onOpenReviewResult: thread.map { currentThread in
                        { viewModel.onOpenChangedFilesReview?(currentThread.id) }
                    },
                    onOpenCommitMessageEditor: thread.map { currentThread in
                        { viewModel.activeChangedFilesAIOverlay = .commitMessage(threadID: currentThread.id) }
                    }
                )
            }

            if let thread {
                let aiState = viewModel.changedFilesAIState(for: thread.id)
                if !aiState.isIdle {
                    AgentChangedFilesAIStatusBadges(
                        threadID: thread.id,
                        state: aiState,
                        onOpenReviewResult: {
                            viewModel.onOpenChangedFilesReview?(thread.id)
                        },
                        onOpenCommitMessageEditor: {
                            viewModel.activeChangedFilesAIOverlay = .commitMessage(threadID: thread.id)
                        },
                        onOpenRunningReview: {
                            viewModel.onOpenChangedFilesReview?(thread.id)
                        },
                        onCancelCommitMessage: {
                            viewModel.onCancelChangedFilesCommitMessage?(thread.id)
                        },
                        onCancelAICommit: {
                            viewModel.onCancelChangedFilesAICommit?(thread.id)
                        },
                        onDismissReviewState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.review = .idle }
                        },
                        onDismissCommitMessageState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.commitMessage = .idle }
                        },
                        onDismissAICommitState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.aiCommit = .idle }
                        }
                    )
                }
            }

            Spacer(minLength: 4)

            if let thread {
                Button {
                    viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
                } label: {
                    Image(systemName: thread.isSettled ? "checkmark.circle.fill" : "tray.and.arrow.down")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(thread.isSettled ? Color.difAdded : Color.difText2)
                        .frame(width: UI.s(22), height: UI.s(22))
                        .liquidGlassControl(thread.isSettled ? .accent : .neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(
                    thread.isSettled
                        ? L("Reopen Thread (Mark Active)", "重新标记为待处理")
                        : L("Settle Thread (Done for Now)", "标记为已收尾")
                )

                AgentThreadActionsMenu(viewModel: viewModel, thread: thread)
            }

            Button {
                viewModel.onCreateThread?(.chat)
            } label: {
                Image(systemName: "plus")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("New Thread", "新建会话"))

            AgentTimelineStyleSwitcher()

            if viewModel.layoutMode != .rightPane {
                AgentChatWidthSwitcher(
                    currentMode: viewModel.chatWidthMode,
                    onSelect: { mode in
                        viewModel.chatWidthMode = mode
                        viewModel.onChangeChatWidthMode?(mode)
                    }
                )
            }

            AgentLayoutModeSwitcher(
                currentMode: viewModel.layoutMode,
                onSelect: { mode in
                    viewModel.layoutMode = mode
                    viewModel.onChangeLayoutMode?(mode)
                }
            )

            if let onClose = viewModel.onClosePanel {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(20), height: UI.s(20))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Close Agent Pane", "关闭 Agent 面板"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private var activeContextPillLabel: String? {
        viewModel.branchLabel(forThread: thread)
    }
}

// MARK: - Composer Workspace & Branch Controls

/// Bottom-composer bar showing `[Project / Worktree]` (editable before sending, locked after sending)
/// and `[Branch]` (switchable whenever idle / stopped), matching harness conventions.
struct AgentComposerWorkspaceControls: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    let isRunning: Bool

    private func canonical(_ raw: String?) -> String? {
        guard let raw = ProviderInstanceConfig.nonEmpty(raw) else { return nil }
        return CanonicalPathCache.resolve(raw)
    }

    private var isPendingNewWorktree: Bool {
        thread == nil && viewModel.activeDraft?.createNewWorktree == true
    }

    private var isNoProjectWorkspace: Bool {
        if let thread {
            return thread.projectID == nil && thread.repoRootPath == nil
        }
        if let draft = viewModel.activeDraft {
            return draft.projectID == nil && draft.repoRootPath == nil
        }
        return false
    }

    private var isBoundWorktreeMissingOnDisk: Bool {
        guard let boundPath = ProviderInstanceConfig.nonEmpty(thread?.worktreePath)
            ?? ProviderInstanceConfig.nonEmpty(viewModel.activeDraft?.worktreePath) else {
            return false
        }
        return AgentWorkspaceViewModel.isBoundWorktreeMissingOnDisk(
            worktreePath: boundPath,
            isNoProject: isNoProjectWorkspace
        )
    }

    private var targetWorkspacePath: String? {
        if isNoProjectWorkspace {
            return ProviderInstanceConfig.nonEmpty(thread?.worktreePath)
                ?? ProviderInstanceConfig.nonEmpty(viewModel.activeDraft?.worktreePath)
        }
        return ProviderInstanceConfig.nonEmpty(thread?.worktreePath)
            ?? ProviderInstanceConfig.nonEmpty(viewModel.activeDraft?.worktreePath)
            ?? ProviderInstanceConfig.nonEmpty(thread?.repoRootPath)
            ?? ProviderInstanceConfig.nonEmpty(viewModel.activeDraft?.repoRootPath)
            ?? ProviderInstanceConfig.nonEmpty(viewModel.activeWorktreePath)
            ?? ProviderInstanceConfig.nonEmpty(viewModel.activeRepoRootPath)
    }

    private var currentWorkspaceItem: WorkspaceProjectItem? {
        if isNoProjectWorkspace { return nil }
        return AgentWorkspaceViewModel.resolvedWorkspaceProjectItem(
            forThread: thread,
            draft: viewModel.activeDraft,
            projects: viewModel.projectsSnapshot,
            activeProjectID: viewModel.activeProjectID,
            activeWorktreePath: viewModel.activeWorktreePath,
            activeRepoRootPath: viewModel.activeRepoRootPath
        )
    }

    private var effectiveBranchTargetPath: String? {
        guard !isNoProjectWorkspace else { return nil }
        return AgentWorkspaceViewModel.effectiveExistingWorkspacePath(
            worktreePath: targetWorkspacePath,
            repoRootPath: thread?.repoRootPath ?? viewModel.activeDraft?.repoRootPath,
            resolvedProjectPath: currentWorkspaceItem?.path,
            isNoProject: false
        )
    }

    private var rootProjectItem: WorkspaceProjectItem? {
        guard let current = currentWorkspaceItem else { return nil }
        if let parentID = current.parentID,
           let parent = viewModel.projectsSnapshot.first(where: { $0.id == parentID }) {
            return parent
        }
        return current
    }

    private var canSwitchWorkspace: Bool {
        guard !viewModel.projectsSnapshot.isEmpty else { return false }
        if thread == nil { return true }
        if isRunning { return false }
        return thread?.hasPersistedTurns != true || isBoundWorktreeMissingOnDisk
    }

    var body: some View {
        let branchTargetPath = effectiveBranchTargetPath
        let branchTargetKey = canonical(branchTargetPath)
        let resolvedBaseBranch: String? = isPendingNewWorktree
            ? (ProviderInstanceConfig.nonEmpty(viewModel.activeDraft?.baseBranch)
                ?? viewModel.resolvedBranchName(
                    forPath: branchTargetPath,
                    projectID: currentWorkspaceItem?.id ?? viewModel.activeDraft?.projectID ?? viewModel.activeProjectID
                ))
            : nil
        let currentBranchText: String = {
            if isPendingNewWorktree {
                if let resolvedBaseBranch {
                    return L("From \(resolvedBaseBranch)", "基于 \(resolvedBaseBranch)")
                }
                return L("Base Branch", "选择源分支")
            }
            return viewModel.branchLabel(forThread: thread) ?? L("Branch", "分支")
        }()
        let showWorkspacePills = !viewModel.projectsSnapshot.isEmpty || thread != nil || viewModel.activeDraft != nil
        let activeSelection = thread?.modelSelection ?? viewModel.selectedModelSelection
        let activeInstance = viewModel.activeInstance(for: activeSelection)

        HStack(spacing: 6) {
            if showWorkspacePills {
                HStack(spacing: 6) {
                    projectWorktreePill
                    if isNoProjectWorkspace {
                        scratchDirectoryPill(path: targetWorkspacePath)
                    } else {
                        branchSelectorPill(
                            targetPath: branchTargetPath,
                            targetKey: branchTargetKey,
                            branchText: currentBranchText,
                            resolvedBaseBranch: resolvedBaseBranch
                        )
                        if thread == nil || (thread?.turns.isEmpty == true && !isRunning) {
                            workspaceModePill(targetPath: branchTargetPath)
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)
            }

            if let activeInstance {
                providerQuotaBar(for: activeInstance)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onAppear {
            if let branchTargetPath {
                viewModel.onRefreshBranches?(branchTargetPath)
            }
            if let activeInstance {
                viewModel.onRefreshProviderQuota?(activeInstance.id, false)
            }
        }
        .onChange(of: branchTargetKey) { _, _ in
            if let branchTargetPath {
                viewModel.onRefreshBranches?(branchTargetPath)
            }
        }
        .onChange(of: activeInstance?.id) { _, newID in
            if let newID {
                viewModel.onRefreshProviderQuota?(newID, false)
            }
        }
        .onChange(of: activeSelection) { _, newSelection in
            if newSelection.provider == .codebuddy, let activeInstance {
                viewModel.onRefreshProviderQuota?(activeInstance.id, false)
            }
        }
    }

    @ViewBuilder
    private var projectWorktreePill: some View {
        let current = currentWorkspaceItem
        let root = rootProjectItem ?? current
        let iconName = root?.name ?? "P"
        let iconPath = root?.path
        let iconData = root?.customIconData ?? current?.customIconData

        let workspaceTitle: String = {
            if isNoProjectWorkspace {
                return L("No Project", "无项目")
            }
            if let current, current.isWorktree {
                if let root, root.id != current.id {
                    return "\(root.name) / \(current.name)"
                }
                return current.name
            }
            if let current {
                return current.name
            }
            if let targetWorkspacePath {
                return (targetWorkspacePath as NSString).lastPathComponent
            }
            return L("Project", "项目")
        }()

        let pillLabel = HStack(spacing: 4.5) {
            if isNoProjectWorkspace {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difAccent)
                    .frame(width: 13, height: 13)
                    .fixedSize()
                    .opacity(canSwitchWorkspace ? 1.0 : 0.78)
            } else {
                ProjectAvatarView(
                    name: iconName,
                    repoPath: iconPath,
                    customIconData: iconData,
                    size: 13
                )
                .fixedSize()
                .opacity(canSwitchWorkspace ? 1.0 : 0.72)
            }

            Text(workspaceTitle)
                .font(.ui(size: 11, weight: .bold))
                .foregroundStyle(canSwitchWorkspace ? Color.difText : Color.difText3)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 28, alignment: .leading)

            if isBoundWorktreeMissingOnDisk {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .fixedSize()
            }

            if canSwitchWorkspace {
                Image(systemName: "chevron.down")
                    .font(.ui(size: 7.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 4)
        .frame(minWidth: 0)
        .frame(height: UI.s(21))
        .fixedSize(horizontal: false, vertical: true)

        if canSwitchWorkspace {
            let isMissingRebind = (thread != nil && thread?.turns.isEmpty == false && isBoundWorktreeMissingOnDisk)
            Menu {
                if viewModel.onSwitchToNoProject != nil || (isMissingRebind && viewModel.onRebindThreadWorktree != nil) {
                    AlignedMenuChoiceRow(
                        title: L("No Project (Temporary /tmp/)", "无项目（临时目录 /tmp/）"),
                        isSelected: isNoProjectWorkspace
                    ) {
                        if isMissingRebind, let tid = thread?.id, let onRebind = viewModel.onRebindThreadWorktree {
                            onRebind(tid, nil)
                        } else {
                            viewModel.onSwitchToNoProject?(thread?.id)
                        }
                    } icon: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                    }

                    Divider()
                }

                let roots = viewModel.projectsSnapshot.filter { !$0.isWorktree }
                let listRoots = roots.isEmpty ? viewModel.projectsSnapshot : roots
                ForEach(listRoots) { rootProj in
                    let children = viewModel.projectsSnapshot.filter { $0.isWorktree && $0.parentID == rootProj.id }
                    let rootCanon = canonical(rootProj.path)
                    let rootSelected = !isNoProjectWorkspace && !isBoundWorktreeMissingOnDisk && rootCanon == canonical(targetWorkspacePath)
                    let rootIcon = EntityIconUtils.projectMenuNSImage(
                        name: rootProj.name,
                        repoPath: rootProj.path,
                        customIconData: rootProj.customIconData,
                        pointSize: 15
                    )
                    let rootSubtitle = rootProj.branch.isEmpty ? "" : " · \(rootProj.branch)"

                    AlignedMenuChoiceRow(
                        title: "\(rootProj.name)\(rootSubtitle)",
                        isSelected: rootSelected
                    ) {
                        if isMissingRebind, let tid = thread?.id, let onRebind = viewModel.onRebindThreadWorktree {
                            onRebind(tid, rootProj.id)
                        } else {
                            viewModel.onSwitchThreadWorktree?(thread?.id, rootProj.id)
                        }
                    } icon: {
                        Image(nsImage: rootIcon)
                    }

                    ForEach(children) { wt in
                        let wtCanon = canonical(wt.path)
                        let wtSelected = !isNoProjectWorkspace && !isBoundWorktreeMissingOnDisk && wtCanon == canonical(targetWorkspacePath)
                        let wtBranch = wt.branch.isEmpty ? "" : " · \(wt.branch)"
                        AlignedMenuChoiceRow(
                            title: "  \(rootProj.name) / \(wt.name)\(wtBranch)",
                            isSelected: wtSelected
                        ) {
                            if isMissingRebind, let tid = thread?.id, let onRebind = viewModel.onRebindThreadWorktree {
                                onRebind(tid, wt.id)
                            } else {
                                viewModel.onSwitchThreadWorktree?(thread?.id, wt.id)
                            }
                        } icon: {
                            Image(nsImage: rootIcon)
                        }
                    }
                }
            } label: {
                pillLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 52)
            .difHelp(
                isBoundWorktreeMissingOnDisk
                    ? L("Original worktree no longer exists on disk. Click to mount this thread to a valid project or worktree.", "原 Worktree 目录已不存在，点击可重新挂载到有效项目或 Worktree")
                    : L("Switch Project or Worktree (editable before sending)", "切换项目或 Worktree（发送前可修改）")
            )
        } else {
            pillLabel
                .difHelp(
                    isNoProjectWorkspace
                        ? L("No-project general chat · Working directory: \(targetWorkspacePath ?? "/tmp/")", "无项目自由对话 · 工作目录：\(targetWorkspacePath ?? "/tmp/")")
                        : L("Project & Worktree locked after sending", "会话发送后已锁定项目与 Worktree")
                )
        }
    }

    @ViewBuilder
    private func scratchDirectoryPill(path: String?) -> some View {
        let displayPath = path ?? "/tmp/"
        Button {
            if let path {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "folder")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
                Text(displayPath)
                    .font(.code(10.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 28, alignment: .leading)
            }
            .padding(.horizontal, 4)
            .frame(minWidth: 0)
            .frame(height: UI.s(21))
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .difHelp(L("Temporary working directory: \(displayPath) (click to reveal in Finder)", "临时工作目录：\(displayPath)（点击在 Finder 中显示）"))
    }

    @ViewBuilder
    private func branchSelectorPill(
        targetPath: String?,
        targetKey: String?,
        branchText: String,
        resolvedBaseBranch: String?
    ) -> some View {
        let branches = targetKey.flatMap { viewModel.branchesByWorktreePath[$0] } ?? []
        let localBranches = branches.filter { !$0.isRemote }
        let remoteBranches = Array(branches.filter(\.isRemote).prefix(25))
        let canSwitchBranch = !isRunning && targetPath != nil

        let labelView = HStack(spacing: 3.5) {
            Image(systemName: "arrow.triangle.branch")
                .font(.ui(size: 9.5, weight: .semibold))
                .foregroundStyle(canSwitchBranch ? Color.difAccent : Color.difText3)
                .fixedSize()
                .opacity(canSwitchBranch ? 1.0 : 0.72)
            Text(branchText)
                .font(.code(10.5))
                .foregroundStyle(canSwitchBranch ? Color.difText : Color.difText3)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 28, alignment: .leading)
            if canSwitchBranch {
                Image(systemName: "chevron.down")
                    .font(.ui(size: 7.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 4)
        .frame(minWidth: 0)
        .frame(height: UI.s(21))
        .fixedSize(horizontal: false, vertical: true)

        if canSwitchBranch, let targetPath {
            Menu {
                if localBranches.isEmpty && remoteBranches.isEmpty {
                    Button {
                        viewModel.onRefreshBranches?(targetPath)
                    } label: {
                        Label(L("Refresh Branches", "刷新分支列表"), systemImage: "arrow.clockwise")
                    }
                } else {
                    if !localBranches.isEmpty {
                        Section(
                            isPendingNewWorktree
                                ? L("Base Branch (Local)", "源分支（本地）")
                                : L("Local Branches", "本地分支")
                        ) {
                            ForEach(localBranches) { branch in
                                let isBranchSelected = isPendingNewWorktree
                                    ? (resolvedBaseBranch != nil ? branch.shortName == resolvedBaseBranch : branch.isHead)
                                    : (branch.isHead || branch.shortName == branchText)
                                AlignedMenuChoiceRow(
                                    title: branch.shortName,
                                    isSelected: isBranchSelected
                                ) {
                                    if isPendingNewWorktree {
                                        if let onSelect = viewModel.onSelectWorktreeBaseBranch {
                                            onSelect(thread?.id, branch)
                                        } else {
                                            viewModel.updateActiveDraftBaseBranch(branch.shortName)
                                        }
                                    } else {
                                        viewModel.onSwitchGitBranch?(thread?.id, branch)
                                    }
                                } icon: {
                                    Image(systemName: "arrow.triangle.branch")
                                }
                            }
                        }
                    }

                    if !remoteBranches.isEmpty {
                        Section(
                            isPendingNewWorktree
                                ? L("Base Branch (Remote)", "源分支（远程）")
                                : L("Remote Branches", "远程分支")
                        ) {
                            ForEach(remoteBranches) { branch in
                                let isBranchSelected = isPendingNewWorktree && resolvedBaseBranch == branch.shortName
                                AlignedMenuChoiceRow(
                                    title: branch.shortName,
                                    isSelected: isBranchSelected
                                ) {
                                    if isPendingNewWorktree {
                                        if let onSelect = viewModel.onSelectWorktreeBaseBranch {
                                            onSelect(thread?.id, branch)
                                        } else {
                                            viewModel.updateActiveDraftBaseBranch(branch.shortName)
                                        }
                                    } else {
                                        viewModel.onSwitchGitBranch?(thread?.id, branch)
                                    }
                                } icon: {
                                    Image(systemName: "globe")
                                }
                            }
                        }
                    }

                    Divider()

                    Button {
                        viewModel.onRefreshBranches?(targetPath)
                    } label: {
                        Label(L("Refresh Branches", "刷新分支"), systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                labelView
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 52)
            .difHelp(
                isPendingNewWorktree
                    ? L("Choose base branch for the new worktree (created on send)", "选择新建 Worktree 所基于的源分支（发送时创建）")
                    : L("Switch branch of this worktree", "切换当前 Worktree 所在分支")
            )
        } else {
            labelView
                .difHelp(
                    isRunning
                        ? L("Wait for agent to stop before switching branches", "Agent 停止工作后才可切换分支")
                        : (targetPath ?? branchText)
                )
        }
    }

    @ViewBuilder
    private func workspaceModePill(targetPath: String?) -> some View {
        Menu {
            AlignedMenuChoiceRow(
                title: L("Current Directory", "当前目录"),
                isSelected: !isPendingNewWorktree
            ) {
                if let onSetMode = viewModel.onSetDraftWorkspaceMode {
                    onSetMode(thread?.id, false)
                } else {
                    viewModel.updateActiveDraftWorkspaceMode(createNewWorktree: false, baseBranch: nil)
                }
            } icon: {
                Image(systemName: "folder")
            }

            AlignedMenuChoiceRow(
                title: L("New Worktree", "新建 Worktree"),
                isSelected: isPendingNewWorktree
            ) {
                if let onSetMode = viewModel.onSetDraftWorkspaceMode {
                    onSetMode(thread?.id, true)
                } else {
                    viewModel.updateActiveDraftWorkspaceMode(createNewWorktree: true, baseBranch: nil)
                }
            } icon: {
                Image(systemName: "square.on.square")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isPendingNewWorktree ? "square.on.square" : "folder")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(isPendingNewWorktree ? Color.difAccent : Color.difText2)
                    .fixedSize()
                Text(isPendingNewWorktree ? L("New Worktree", "新建 Worktree") : L("Current Directory", "当前目录"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(isPendingNewWorktree ? Color.difAccent : Color.difText2)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.ui(size: 7.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(21))
            .almaGlassChip()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .difHelp(
            isPendingNewWorktree
                ? L("Will create a new worktree from the selected branch when sending", "发送时将基于当前选中分支新建 Worktree")
                : L("Run directly in \(targetPath ?? "selected directory"), or switch to New Worktree", "直接在当前选中目录运行，或切换为新建 Worktree")
        )
    }

    @State private var showQuotaDetailPopover = false

    @ViewBuilder
    private func providerQuotaBar(for instance: ProviderInstanceConfig) -> some View {
        let snapshot = viewModel.quotaByInstanceID[instance.id]
        let visibleItems = snapshot.map {
            ProviderQuotaService.visibleItems(from: $0, config: instance)
        } ?? []
        let isRefreshing = viewModel.refreshingQuotaInstanceIDs.contains(instance.id)

        if !visibleItems.isEmpty || isRefreshing {
            let grouped = Self.groupQuotaItemsForDisplay(visibleItems)
            HStack(spacing: 5) {
                ForEach(grouped) { group in
                    Button {
                        showQuotaDetailPopover = true
                        if let fetchedAt = snapshot?.fetchedAt,
                           Date().timeIntervalSince(fetchedAt) >= 45 {
                            viewModel.onRefreshProviderQuota?(instance.id, false)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if let brand = group.brandIcon {
                                ProviderQuotaBrandGlyphView(brand: brand, size: UI.s(11.5))
                            }
                            ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 {
                                    Text("·")
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText3)
                                }
                                HStack(spacing: 2.5) {
                                    if group.brandIcon == nil, let label = item.shortLabel, !label.isEmpty {
                                        Text(label)
                                            .font(.ui(size: 10, weight: .medium))
                                            .foregroundStyle(Color.difText2)
                                    } else if group.brandIcon != nil, let short = item.shortLabel, !short.isEmpty {
                                        Text(short)
                                            .font(.code(9.5, weight: .medium))
                                            .foregroundStyle(Color.difText3)
                                    }
                                    Text(Self.compactQuotaValueText(for: item))
                                        .font(.code(10, weight: .semibold))
                                        .foregroundStyle(Self.quotaValueColor(for: item))
                                }
                            }
                        }
                        .padding(.horizontal, 7)
                        .frame(height: UI.s(21))
                        .almaGlassChip()
                    }
                    .buttonStyle(.plain)
                    .help(Self.quotaTooltip(for: group.items, source: snapshot?.sourceDescription))
                }

                if isRefreshing && visibleItems.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.5)
                        .frame(width: 12, height: 12)
                        .help(L("Fetching quota…", "正在获取配额…"))
                }
            }
            .fixedSize(horizontal: true, vertical: true)
            .popover(isPresented: $showQuotaDetailPopover, arrowEdge: .top) {
                AgentProviderQuotaDetailPopover(
                    instance: instance,
                    snapshot: snapshot,
                    visibleItems: visibleItems,
                    isRefreshing: isRefreshing,
                    onRefresh: {
                        viewModel.onRefreshProviderQuota?(instance.id, true)
                    }
                )
            }
        }
    }

    private struct QuotaDisplayGroup: Identifiable {
        let id: String
        let brandIcon: ProviderQuotaIconBrand?
        let items: [ProviderQuotaItem]
    }

    private static func groupQuotaItemsForDisplay(_ items: [ProviderQuotaItem]) -> [QuotaDisplayGroup] {
        var groups: [QuotaDisplayGroup] = []
        for item in items {
            if let brand = item.brandIcon,
               let lastIdx = groups.indices.last,
               groups[lastIdx].brandIcon == brand {
                let updated = groups[lastIdx].items + [item]
                groups[lastIdx] = QuotaDisplayGroup(id: groups[lastIdx].id, brandIcon: brand, items: updated)
            } else if let brand = item.brandIcon,
                      let existingIdx = groups.firstIndex(where: { $0.brandIcon == brand }) {
                let updated = groups[existingIdx].items + [item]
                groups[existingIdx] = QuotaDisplayGroup(id: groups[existingIdx].id, brandIcon: brand, items: updated)
            } else {
                groups.append(QuotaDisplayGroup(id: item.id, brandIcon: item.brandIcon, items: [item]))
            }
        }
        return groups
    }

    private static func compactQuotaValueText(for item: ProviderQuotaItem) -> String {
        if let valueText = item.valueText, !valueText.isEmpty {
            return valueText
        }
        if let rem = item.effectiveRemainingPercent {
            return "\(Int(rem.rounded()))%"
        }
        return "--"
    }

    private static func quotaValueColor(for item: ProviderQuotaItem) -> Color {
        guard let rem = item.effectiveRemainingPercent else {
            return .difText
        }
        if rem < 20 { return .difRemoved }
        if rem < 50 { return .orange }
        return .difAdded
    }

    nonisolated static func quotaTooltip(for items: [ProviderQuotaItem], source: String?) -> String {
        let lines = items.map { item -> String in
            var parts: [String] = [item.title]
            if let rem = item.effectiveRemainingPercent {
                parts.append(L("Remaining \(Int(rem.rounded()))%", "剩余 \(Int(rem.rounded()))%"))
            }
            if let value = item.valueText, !value.isEmpty {
                parts.append(value)
            }
            if let resetAt = item.resetAt {
                parts.append(formatResetSummary(resetAt))
            }
            if let detail = item.detail, !detail.isEmpty {
                parts.append(detail)
            }
            return parts.joined(separator: " · ")
        }
        let footer = L("Click for details", "点击查看详细配额与重置时间")
        if let source, !source.isEmpty {
            return (lines + ["\(source) · \(footer)"]).joined(separator: "\n")
        }
        return (lines + [footer]).joined(separator: "\n")
    }

    nonisolated static func formatResetSummary(_ date: Date, relativeTo now: Date = Date()) -> String {
        let rel = formatResetRelative(date, relativeTo: now)
        let exact = formatResetExactTime(date, relativeTo: now)
        return L("Resets in \(rel) (\(exact))", "将于 \(rel)重置（\(exact)）")
    }

    nonisolated static func formatResetExactTime(_ date: Date, relativeTo now: Date = Date()) -> String {
        let calendar = Calendar.current
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        if calendar.isDate(date, inSameDayAs: now) {
            return String(format: "%02d:%02d", h, m)
        }
        let mo = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%02d-%02d %02d:%02d", mo, d, h, m)
    }

    nonisolated static func formatResetRelative(_ date: Date, relativeTo now: Date = Date()) -> String {
        let diff = max(0, Int(date.timeIntervalSince(now)))
        if diff < 60 {
            return L("<1m", "1分钟内")
        }
        let days = diff / 86_400
        let hours = (diff % 86_400) / 3600
        let mins = (diff % 3600) / 60
        if days > 0 {
            return L("\(days)d \(hours)h", "\(days)天\(hours)小时后")
        }
        if hours > 0 {
            return L("\(hours)h \(mins)m", "\(hours)小时\(mins)分钟后")
        }
        return L("\(mins)m", "\(mins)分钟后")
    }
}

private struct AgentProviderQuotaDetailPopover: View {
    let instance: ProviderInstanceConfig
    let snapshot: ProviderQuotaSnapshot?
    let visibleItems: [ProviderQuotaItem]
    let isRefreshing: Bool
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderIconView(
                    instance: instance,
                    kind: instance.kind,
                    size: UI.s(18)
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(instance.label)
                        .font(.ui(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                    if let source = snapshot?.sourceDescription, !source.isEmpty {
                        Text(source)
                            .font(.ui(size: 10))
                            .foregroundStyle(Color.difText3)
                    }
                }
                Spacer(minLength: 8)
                Button(action: onRefresh) {
                    HStack(spacing: 4) {
                        if isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.ui(size: 10, weight: .semibold))
                        }
                        Text(L("Refresh", "刷新"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
                .difHelp(L("Refresh provider quota usage", "刷新当前 Provider 用量配额"))
            }

            if let errorMessage = snapshot?.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                    Text(errorMessage)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                        .lineLimit(3)
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .almaGlassPanel(.toolError, cornerRadius: 8)
            }

            if visibleItems.isEmpty {
                Text(L("No quota metrics available yet.", "暂无可展示的用量数据。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(visibleItems) { item in
                        quotaDetailRow(item)
                    }
                }
            }

            if let fetchedAt = snapshot?.fetchedAt {
                HStack {
                    Text(L("Updated at \(formatTimestamp(fetchedAt))", "更新于 \(formatTimestamp(fetchedAt))"))
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                }
            }
        }
        .padding(12)
        .frame(width: UI.s(310))
    }

    private func quotaDetailRow(_ item: ProviderQuotaItem) -> some View {
        let rem = item.effectiveRemainingPercent
        let used = item.usedPercent ?? rem.map { max(0, min(100, 100 - $0)) }
        let barColor: Color = {
            guard let rem else { return .difAccent }
            if rem < 20 { return .difRemoved }
            if rem < 50 { return .orange }
            return .difAdded
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let brand = item.brandIcon {
                    ProviderQuotaBrandGlyphView(brand: brand, size: UI.s(13))
                }
                Text(item.title)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                if let short = item.shortLabel, !short.isEmpty {
                    Text(short)
                        .font(.code(9, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .almaGlassChip()
                }
                Spacer(minLength: 4)
                if let value = item.valueText, !value.isEmpty {
                    Text(value)
                        .font(.code(11, weight: .semibold))
                        .foregroundStyle(barColor)
                } else if let rem {
                    Text(L("\(Int(rem.rounded()))% left", "剩余 \(Int(rem.rounded()))%"))
                        .font(.code(11, weight: .semibold))
                        .foregroundStyle(barColor)
                }
            }

            if let rem {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.difChip.opacity(0.65))
                        Capsule()
                            .fill(barColor.opacity(0.85))
                            .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, rem / 100)))))
                    }
                }
                .frame(height: 5)
            }

            HStack(spacing: 8) {
                if let used {
                    Text(L("Used \(Int(used.rounded()))%", "已用 \(Int(used.rounded()))%"))
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                }
                Spacer(minLength: 4)
                if let resetAt = item.resetAt {
                    Label {
                        Text(AgentComposerWorkspaceControls.formatResetSummary(resetAt))
                            .font(.code(9.5))
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.ui(size: 9))
                    }
                    .foregroundStyle(Color.difText2)
                } else {
                    Text(L("No reset window reported", "未提供重置时间"))
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                }
            }

            if let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(.ui(size: 10))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .almaGlassWell(.toolRow, cornerRadius: 8)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func formatTimestamp(_ date: Date) -> String {
        Self.timestampFormatter.string(from: date)
    }
}

/// Shared menu items for thread actions (reused by header menu and standalone window right-click menu).
struct AgentThreadContextMenuItems: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord

    var body: some View {
        Button {
            AgentSnapshotClipboard.copySessionID(thread.id)
        } label: {
            Label(L("Copy Session ID", "复制会话 ID"), systemImage: "number")
        }

        Button {
            AgentSnapshotClipboard.copySessionMetadata(thread)
        } label: {
            Label(L("Copy Session", "复制会话"), systemImage: "doc.on.doc")
        }

        Divider()

        Button {
            viewModel.onRegenerateThreadTitle?(thread.id)
        } label: {
            Label(L("Regenerate Title (AI)", "AI 重新生成标题"), systemImage: "wand.and.stars")
        }

        Divider()

        Button {
            viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
        } label: {
            Label(
                thread.isSettled ? L("Reopen as Active", "重新标记为待处理") : L("Mark Settled", "标记为已收尾"),
                systemImage: thread.isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle"
            )
        }

        Button {
            viewModel.onPinThread?(thread.id, !thread.isPinned)
        } label: {
            Label(
                thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"),
                systemImage: thread.isPinned ? "pin.slash" : "pin"
            )
        }

        Button {
            viewModel.onForkThread?(thread.id)
        } label: {
            Label(L("Fork Thread", "分支会话"), systemImage: "arrow.branch")
        }

        Button {
            viewModel.onArchiveThread?(thread.id, !thread.isArchived)
        } label: {
            Label(
                thread.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话"),
                systemImage: "archivebox"
            )
        }

        Divider()

        Button(role: .destructive) {
            viewModel.onDeleteThread?(thread.id)
        } label: {
            Label(L("Delete Thread", "删除会话"), systemImage: "trash")
        }
    }
}

/// Grouped thread switcher menu separating Pinned, Active (Unsettled), and Settled threads.
struct AgentThreadSwitcherMenu: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let currentThread: AgentThreadRecord?

    var body: some View {
        let drafts = viewModel.visibleDraftThreads
        let visible = viewModel.visibleThreads
        var pinned: [AgentThreadRecord] = []
        var active: [AgentThreadRecord] = []
        var settled: [AgentThreadRecord] = []
        pinned.reserveCapacity(4)
        active.reserveCapacity(visible.count)
        settled.reserveCapacity(visible.count)
        for item in visible {
            if item.isPinned {
                pinned.append(item)
            } else if !item.origin.isChildThread {
                if item.isSettled {
                    settled.append(item)
                } else {
                    active.append(item)
                }
            }
        }

        return Menu {
            if !drafts.isEmpty {
                Section(L("Drafts", "草稿")) {
                    ForEach(drafts) { draft in
                        AlignedMenuChoiceRow(
                            title: draft.headerPreviewTitle,
                            isSelected: currentThread == nil && viewModel.activeDraftID == draft.id
                        ) {
                            viewModel.onSelectDraft?(draft.id)
                        } icon: {
                            Image(systemName: "square.and.pencil")
                        }
                    }
                }
            }

            if !pinned.isEmpty {
                Section(L("Pinned", "已置顶")) {
                    ForEach(pinned) { item in
                        threadMenuRow(item)
                    }
                }
            }

            if !active.isEmpty {
                let primaryActive = Array(active.prefix(12))
                let extraActive = Array(active.dropFirst(12))
                Section(L("Active", "待处理")) {
                    ForEach(primaryActive) { item in
                        threadMenuRow(item)
                    }
                    if !extraActive.isEmpty {
                        Menu(L("More Active (\(extraActive.count))…", "更多待处理 (\(extraActive.count))…")) {
                            ForEach(extraActive) { item in
                                threadMenuRow(item)
                            }
                        }
                    }
                }
            }

            if !settled.isEmpty {
                let primarySettled = Array(settled.prefix(6))
                let extraSettled = Array(settled.dropFirst(6))
                Section(L("Settled", "已收尾")) {
                    ForEach(primarySettled) { item in
                        threadMenuRow(item)
                    }
                    if !extraSettled.isEmpty {
                        Menu(L("Older Settled (\(extraSettled.count))…", "更多已收尾 (\(extraSettled.count))…")) {
                            ForEach(extraSettled) { item in
                                threadMenuRow(item)
                            }
                        }
                    }
                }
            }

            if !visible.isEmpty {
                Divider()
            }

            Button {
                viewModel.includeArchivedThreads.toggle()
            } label: {
                Label(
                    viewModel.includeArchivedThreads
                        ? L("Hide Archived", "隐藏已归档")
                        : L("Show Archived", "显示已归档"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button {
                viewModel.onCreateThread?(.chat)
            } label: {
                Label(L("New Thread", "新建会话"), systemImage: "plus")
            }
        } label: {
            HStack(spacing: 5) {
                if let pendingInput = currentThread?.pendingInputKind {
                    AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
                } else if let currentThread, currentThread.isRunning {
                    AlmaWorkingDotGrid(phase: AlmaDotIndicatorPhase.resolve(for: currentThread))
                } else if currentThread?.hasUnread == true {
                    Circle()
                        .fill(Color.difAccent)
                        .frame(width: 6.5, height: 6.5)
                } else if currentThread == nil && viewModel.activeDraft?.hasUserContent == true {
                    Image(systemName: "square.and.pencil")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.orange)
                } else if currentThread == nil && viewModel.activeDraft == nil && viewModel.hasClosedActiveSession {
                    Image(systemName: "bubble.left")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                } else if currentThread?.origin == .review {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                } else if currentThread?.origin == .grouping {
                    Image(systemName: "rectangle.3.group")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                } else {
                    Image(systemName: currentThread?.isSettled == true ? "checkmark.circle.fill" : "sparkles")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(currentThread?.isSettled == true ? Color.difAdded : Color.difAccent)
                }

                let isShowingDraftPreview = currentThread == nil && viewModel.activeDraft?.hasUserContent == true
                Text(
                    currentThread?.title
                        ?? (isShowingDraftPreview ? viewModel.activeDraft?.headerPreviewTitle : nil)
                        ?? (viewModel.activeDraft == nil && viewModel.hasClosedActiveSession
                            ? L("No Active Thread", "无打开会话")
                            : L("New Agent Thread", "新建 Agent 会话"))
                )
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(isShowingDraftPreview ? .tail : .middle)
                    .frame(maxWidth: UI.s(210), alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.ui(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(24))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .difHelp(L("Switch or create agent threads", "切换或新建 Agent 会话"))
    }

    private func threadMenuRow(_ item: AgentThreadRecord) -> some View {
        let iconName: String = if item.isRunning {
            "bolt.horizontal.circle.fill"
        } else if item.isPinned {
            "pin.fill"
        } else if item.isSettled {
            "checkmark.circle.fill"
        } else if item.origin == .review {
            "doc.text.magnifyingglass"
        } else if item.origin == .grouping {
            "rectangle.3.group"
        } else {
            "sparkles"
        }
        let rawTitle = item.isRunning ? "\(item.title) ●" : item.title
        let compactTitle = rawTitle.count > 44 ? String(rawTitle.prefix(41)) + "…" : rawTitle
        return AlignedMenuChoiceRow(
            title: compactTitle,
            isSelected: item.id == currentThread?.id
        ) {
            if let onSelect = viewModel.onSelectThread {
                onSelect(item.id)
            } else {
                viewModel.selectRealThread(item.id)
                viewModel.onMarkThreadRead?(item.id)
            }
        } icon: {
            Image(systemName: iconName)
        }
    }
}

/// Thread actions dropdown menu shared by pane and standalone headers.
struct AgentThreadActionsMenu: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord

    @State private var showRenamePopover = false
    @State private var renameDraft = ""
    @FocusState private var renameFieldFocused: Bool

    var body: some View {
        Menu {
            Button {
                renameDraft = thread.title
                DispatchQueue.main.async {
                    showRenamePopover = true
                }
            } label: {
                Label(L("Rename Thread…", "重命名会话…"), systemImage: "pencil")
            }

            Button {
                viewModel.onRegenerateThreadTitle?(thread.id)
            } label: {
                Label(L("Regenerate Title (AI)", "AI 重新生成标题"), systemImage: "wand.and.stars")
            }

            Divider()

            Button {
                viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
            } label: {
                Label(
                    thread.isSettled ? L("Reopen as Active", "重新标记为待处理") : L("Mark Settled", "标记为已收尾"),
                    systemImage: thread.isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }

            Button {
                viewModel.onPinThread?(thread.id, !thread.isPinned)
            } label: {
                Label(
                    thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"),
                    systemImage: thread.isPinned ? "pin.slash" : "pin"
                )
            }

            Button {
                viewModel.onForkThread?(thread.id)
            } label: {
                Label(L("Fork Thread", "分支会话"), systemImage: "arrow.branch")
            }

            Button {
                viewModel.onArchiveThread?(thread.id, !thread.isArchived)
            } label: {
                Label(
                    thread.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button(role: .destructive) {
                viewModel.onDeleteThread?(thread.id)
            } label: {
                Label(L("Delete Thread", "删除会话"), systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(Color.difText2)
                .frame(width: UI.s(22), height: UI.s(22))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .difHelp(L("Thread Actions", "会话操作"))
        .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
            renameThreadPopover
        }
    }

    private var renameThreadPopover: some View {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(L("Rename Thread", "重命名会话"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                Button {
                    showRenamePopover = false
                    viewModel.onRegenerateThreadTitle?(thread.id)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "wand.and.stars")
                            .font(.ui(size: 10))
                        Text(L("AI Title", "AI 生成"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.difSelection.opacity(0.55)))
                }
                .buttonStyle(.plain)
                .help(L("Regenerate Title (AI)", "AI 重新生成标题"))
            }

            TextField(L("Thread title…", "输入会话标题…"), text: $renameDraft)
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
                .foregroundStyle(Color.difText)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.difPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 1)
                )
                .focused($renameFieldFocused)
                .onSubmit {
                    commitRename()
                }

            HStack(spacing: 6) {
                Spacer()
                Button {
                    showRenamePopover = false
                } label: {
                    Text(L("Cancel", "取消"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Cancel renaming without saving", "取消重命名"))

                Button {
                    commitRename()
                } label: {
                    Text(L("Save", "保存"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(trimmed.isEmpty ? Color.difText3 : Color.difAccent)
                        .padding(.horizontal, 11)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(trimmed.isEmpty ? .neutral : .accent, in: Capsule(), interactive: !trimmed.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty)
                .difHelp(trimmed.isEmpty ? L("Enter a non-empty thread title", "请输入会话标题") : L("Save thread title", "保存会话标题"))
            }
        }
        .padding(12)
        .frame(width: 280)
        .onAppear {
            renameDraft = thread.title
            DispatchQueue.main.async {
                renameFieldFocused = true
            }
        }
    }

    private func commitRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showRenamePopover = false
        viewModel.onRenameThread?(thread.id, trimmed)
    }
}

/// Compact 3-mode layout switcher (`右侧边栏` / `主视图居中` / `独立新窗口`).
struct AgentLayoutModeSwitcher: View {
    let currentMode: AgentWorkspaceLayoutMode
    let onSelect: (AgentWorkspaceLayoutMode) -> Void

    var body: some View {
        HStack(spacing: 1) {
            ForEach(AgentWorkspaceLayoutMode.allCases) { mode in
                let active = currentMode == mode
                Button {
                    onSelect(mode)
                } label: {
                    Image(systemName: symbol(for: mode))
                        .font(.ui(size: 10, weight: active ? .bold : .medium))
                        .foregroundStyle(active ? Color.difAccent : Color.difText2)
                        .frame(width: UI.s(20), height: UI.s(19))
                        .background(
                            Capsule()
                                .fill(active ? Color.difSelection.opacity(0.75) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .difHelp(label(for: mode))
            }
        }
        .padding(2)
        .glassRecessed(in: Capsule())
    }

    private func symbol(for mode: AgentWorkspaceLayoutMode) -> String {
        switch mode {
        case .rightPane: return "sidebar.right"
        case .replaceViewer: return "rectangle.inset.filled"
        case .detachedWindow: return "macwindow.on.rectangle"
        }
    }

    private func label(for mode: AgentWorkspaceLayoutMode) -> String {
        switch mode {
        case .rightPane: return L("Right Sidebar", "右侧边栏")
        case .replaceViewer: return L("Center Stage", "主视图居中")
        case .detachedWindow: return L("Detached Window", "独立新窗口")
        }
    }
}

/// Compact header menu for switching Agent conversation layout (`Panels` vs `Text Focused`) and card surface (`Pure Flat` vs `Frosted Liquid Glass`).
struct AgentTimelineStyleSwitcher: View {
    private var settings: Settings { Settings.shared }

    var body: some View {
        let style = settings.agentTimelineDisplayStyle
        let isGlass = settings.agentContentLiquidGlass
        Menu {
            Section(L("Display Mode", "显示模式")) {
                AlignedMenuChoiceRow(
                    title: L("Formatted Panels", "面板格式"),
                    isSelected: style == .panels
                ) {
                    settings.agentTimelineDisplayStyle = .panels
                    settings.save()
                } icon: {
                    Image(systemName: "rectangle.3.group")
                }

                AlignedMenuChoiceRow(
                    title: L("Text Focused", "文字为主"),
                    isSelected: style == .text
                ) {
                    settings.agentTimelineDisplayStyle = .text
                    settings.save()
                } icon: {
                    Image(systemName: "text.alignleft")
                }
            }

            if !AppEnvironment.isAppStore {
                Section(L("Card Surface", "卡片框质感")) {
                    AlignedMenuChoiceRow(
                        title: L("Pure Flat", "纯扁平"),
                        isSelected: !isGlass
                    ) {
                        settings.agentContentLiquidGlass = false
                        settings.save()
                    } icon: {
                        Image(systemName: "square")
                    }

                    AlignedMenuChoiceRow(
                        title: L("Frosted Liquid Glass", "磨砂液态玻璃"),
                        isSelected: isGlass
                    ) {
                        settings.agentContentLiquidGlass = true
                        settings.save()
                    } icon: {
                        Image(systemName: "sparkles.rectangle.stack")
                    }
                }
            }
        } label: {
            Image(systemName: style == .panels ? "rectangle.3.group" : "text.alignleft")
                .font(.ui(size: 10.5, weight: isGlass ? .semibold : .medium))
                .foregroundStyle(isGlass ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(22), height: UI.s(22))
                .liquidGlassControl(isGlass ? .accent : .neutral, in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .difHelp(
            L(
                "Display: \(style == .panels ? "Panels" : "Text Focused") · Surface: \(isGlass ? "Liquid Glass" : "Pure Flat")",
                "显示：\(style == .panels ? "面板格式" : "文字为主") · 质感：\(isGlass ? "磨砂液态玻璃" : "纯扁平")"
            )
        )
    }
}

/// Compact header selector for switching thread display width (`narrow` / `comfortable` / `full`) like t3code.
struct AgentChatWidthSwitcher: View {
    let currentMode: AgentChatWidthMode
    let onSelect: (AgentChatWidthMode) -> Void

    var body: some View {
        Menu {
            ForEach(AgentChatWidthMode.allCases) { mode in
                AlignedMenuChoiceRow(
                    title: label(for: mode),
                    isSelected: currentMode == mode
                ) {
                    onSelect(mode)
                } icon: {
                    Image(systemName: symbol(for: mode))
                }
            }
        } label: {
            Image(systemName: symbol(for: currentMode))
                .font(.ui(size: 10.5, weight: currentMode == .comfortable ? .medium : .semibold))
                .foregroundStyle(currentMode == .comfortable ? Color.difText2 : Color.difAccent)
                .frame(width: UI.s(22), height: UI.s(22))
                .liquidGlassControl(currentMode == .comfortable ? .neutral : .accent, in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .difHelp(L("Thread Width: \(shortTitle(for: currentMode))", "会话显示宽度：\(shortTitle(for: currentMode))"))
    }

    private func symbol(for mode: AgentChatWidthMode) -> String {
        switch mode {
        case .narrow: return "rectangle.compress.vertical"
        case .comfortable: return "arrow.left.and.right"
        case .full: return "arrow.up.left.and.arrow.down.right"
        }
    }

    private func shortTitle(for mode: AgentChatWidthMode) -> String {
        switch mode {
        case .narrow: return L("Narrow", "窄")
        case .comfortable: return L("Comfortable", "舒适")
        case .full: return L("Full Width", "全宽")
        }
    }

    private func label(for mode: AgentChatWidthMode) -> String {
        switch mode {
        case .narrow: return L("Narrow (880 pt)", "窄 (880 pt)")
        case .comfortable: return L("Comfortable (default)", "舒适（默认）")
        case .full: return L("Full Width", "全宽")
        }
    }
}

/// Shared overlay builder rendering the review-result or commit-message modal for `target`.
@MainActor
@ViewBuilder
func makeAgentChangedFilesAIOverlay(
    viewModel: AgentWorkspaceViewModel,
    target: AgentChangedFilesAIResultOverlayTarget
) -> some View {
    let targetThread = viewModel.threads.first(where: { $0.id == target.threadID })
    let state = viewModel.changedFilesAIState(for: target.threadID)
    let files = targetThread.map { TurnChangedFile.mergeOrdered($0.turns.flatMap(\.changedFiles)) } ?? []

    switch target {
    case .review(let threadID):
        if case let .completed(markdown, fileURL, filePaths, modelLabel, promptName, hunkCount, provider, modelID, finishedAt) = state.review {
            let resolvedRepoRoot = targetThread?.worktreePath ?? targetThread?.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot
            let resolvedTitle = targetThread?.title ?? ""
            AgentChangedFilesReviewResultOverlay(
                threadTitle: resolvedTitle,
                repoRootPath: resolvedRepoRoot,
                markdown: markdown,
                fileURL: fileURL,
                filePaths: filePaths,
                modelLabel: modelLabel,
                promptName: promptName,
                onDismiss: { viewModel.activeChangedFilesAIOverlay = nil },
                onRerunReview: { preset in
                    viewModel.onReviewChangedFiles?(threadID, files, preset)
                },
                onManageReviewPrompts: {
                    viewModel.onOpenSettingsTab?(SettingsTab.ai.rawValue)
                },
                onCopyMetadata: {
                    let ref = SessionReference.reviewReport(
                        id: threadID,
                        title: resolvedTitle.isEmpty ? L("Changed Files Review", "变更文件审查") : resolvedTitle,
                        projectID: targetThread?.projectID,
                        repoRootPath: resolvedRepoRoot,
                        reportFilePath: fileURL?.standardizedFileURL.path,
                        reviewScope: resolvedTitle.isEmpty ? L("Changed Files", "变更文件") : resolvedTitle,
                        reviewPromptName: promptName,
                        provider: provider,
                        modelID: modelID ?? modelLabel,
                        providerSessionID: targetThread?.providerSessionID,
                        fileCount: filePaths.count,
                        hunkCount: hunkCount,
                        changedFiles: filePaths,
                        generatedAt: finishedAt
                    )
                    AgentSnapshotClipboard.copySessionReference(ref)
                    viewModel.showStandaloneToast(
                        L("Review report metadata copied — paste into any session to continue chatting",
                          "已复制审查报告元数据，可粘贴到其他会话继续对话")
                    )
                },
                onOpenReportFile: viewModel.onOpenReviewReportFile,
                onOpenURL: viewModel.onOpenLink
            )
        }

    case .commitMessage(let threadID):
        if case let .completed(message, filePaths, finishedAt) = state.commitMessage {
            AgentChangedFilesCommitMessageOverlay(
                threadTitle: targetThread?.title ?? "",
                initialMessage: message,
                filePaths: filePaths,
                isCommitting: state.isCommittingDraft,
                onMessageChange: { updated in
                    viewModel.updateChangedFilesAIState(for: threadID) { s in
                        if case .completed = s.commitMessage {
                            s.commitMessage = .completed(message: updated, filePaths: filePaths, finishedAt: finishedAt)
                        }
                    }
                },
                onRegenerate: {
                    viewModel.onGenerateChangedFilesCommitMessage?(threadID, files)
                },
                onCommit: { finalMessage in
                    viewModel.onCommitChangedFilesWithMessage?(threadID, files, finalMessage)
                },
                onDismiss: { viewModel.activeChangedFilesAIOverlay = nil }
            )
            .id(target.id)
        }
    }
}

extension AgentWorkspaceView {
    @ViewBuilder
    fileprivate func changedFilesAIOverlayView(for target: AgentChangedFilesAIResultOverlayTarget) -> some View {
        makeAgentChangedFilesAIOverlay(viewModel: viewModel, target: target)
    }
}

// MARK: - Session Changed Files Strip & List

/// Header popover trigger summarizing all files modified in the active thread with Liquid Glass styling
/// and quick AI Commit / Generate Commit Message / AI Review actions.
struct AgentChangedFilesPopoverButton: View {
    let files: [TurnChangedFile]
    var aiState: AgentChangedFilesAITaskState = AgentChangedFilesAITaskState()
    @Binding var isPresented: Bool
    let onOpenDiff: (TurnChangedFile) -> Void
    var onAICommit: (() -> Void)? = nil
    var onGenerateCommitMessage: (() -> Void)? = nil
    var onReview: ((AIReviewPromptPreset?) -> Void)? = nil
    var onManageReviewPrompts: (() -> Void)? = nil
    var onOpenReviewResult: (() -> Void)? = nil
    var onOpenCommitMessageEditor: (() -> Void)? = nil

    private var isReviewRunning: Bool {
        if case .running = aiState.review { return true }
        return false
    }

    private var isReviewReady: Bool {
        if case .completed = aiState.review { return true }
        return false
    }

    private var isDraftRunning: Bool {
        if case .running = aiState.commitMessage { return true }
        return false
    }

    private var isDraftReady: Bool {
        if case .completed = aiState.commitMessage { return true }
        return false
    }

    private var isAICommitRunning: Bool {
        if case .running = aiState.aiCommit { return true }
        return false
    }

    var body: some View {
        let totalAdded = files.reduce(0) { $0 + $1.additions }
        let totalDeleted = files.reduce(0) { $0 + $1.deletions }

        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("\(files.count) changed", "已改 \(files.count) 个文件"))
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difText)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .difHelp(L("Modified files across this thread (+\(totalAdded) -\(totalDeleted))", "本会话已修改文件 (+\(totalAdded) -\(totalDeleted))"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            popoverContent(totalAdded: totalAdded, totalDeleted: totalDeleted)
                .modifier(LiquidGlassPopoverSurfaceModifier())
        }
    }

    private func popoverContent(totalAdded: Int, totalDeleted: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(L("Changed Files (\(files.count))", "本会话已改文件 (\(files.count))"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                if totalAdded > 0 {
                    Text("+\(totalAdded)")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difAdded)
                }
                if totalDeleted > 0 {
                    Text("-\(totalDeleted)")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Rectangle().fill(Color.difHairline.opacity(0.75)).frame(height: 1)

            ScrollView {
                AgentChangedFilesListView(files: files) { file in
                    isPresented = false
                    onOpenDiff(file)
                }
                .padding(8)
            }
            .frame(maxHeight: 260)

            if !AppEnvironment.isAppStore, (onAICommit != nil || onGenerateCommitMessage != nil || onReview != nil) {
                Rectangle().fill(Color.difHairline.opacity(0.75)).frame(height: 1)

                HStack(spacing: 6) {
                    if let onAICommit {
                        Button {
                            isPresented = false
                            onAICommit()
                        } label: {
                            HStack(spacing: 4) {
                                if isAICommitRunning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.55)
                                        .frame(width: 10, height: 10)
                                } else {
                                    Image(systemName: "sparkles")
                                        .font(.ui(size: 10, weight: .semibold))
                                }
                                Text(L("AI Commit", "AI 提交"))
                                    .font(.ui(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isAICommitRunning)
                        .difHelp(L("Generate a commit message and commit these files automatically", "自动生成提交信息并提交本会话修改的文件"))
                    }

                    if let onGenerateCommitMessage {
                        Button {
                            isPresented = false
                            if isDraftReady, let onOpenCommitMessageEditor {
                                onOpenCommitMessageEditor()
                            } else {
                                onGenerateCommitMessage()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isDraftRunning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.55)
                                        .frame(width: 10, height: 10)
                                } else {
                                    Image(systemName: isDraftReady ? "text.badge.checkmark" : "text.badge.plus")
                                        .font(.ui(size: 10, weight: .semibold))
                                }
                                Text(isDraftReady ? L("View Commit Msg", "查看提交信息") : L("Commit Msg", "生成提交信息"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(isDraftReady ? Color.difAdded : Color.difText)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isDraftRunning)
                        .difHelp(L("Generate commit message in background; click badge when ready to edit and commit", "后台生成提交信息，完成后可查看编辑并提交"))
                    }

                    if let onReview {
                        let presets = Settings.shared.effectiveReviewPromptPresets
                        let defaultPresetID = Settings.shared.defaultReviewPromptPresetID
                        if !isReviewReady && !isReviewRunning && presets.count > 1 {
                            Menu {
                                Section(L("Choose Review Prompt", "选择审查提示词")) {
                                    ForEach(presets) { preset in
                                        Button {
                                            isPresented = false
                                            onReview(preset)
                                        } label: {
                                            if preset.id == defaultPresetID {
                                                Label(
                                                    L("\(preset.displayName) (Default)", "\(preset.displayName)（默认）"),
                                                    systemImage: "star.fill"
                                                )
                                            } else {
                                                Label(preset.displayName, systemImage: "doc.text.magnifyingglass")
                                            }
                                        }
                                    }
                                }
                                if let onManageReviewPrompts {
                                    Divider()
                                    Button {
                                        isPresented = false
                                        onManageReviewPrompts()
                                    } label: {
                                        Label(L("Manage Review Prompts…", "管理审查提示词…"), systemImage: "slider.horizontal.3")
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark.shield")
                                        .font(.ui(size: 10, weight: .semibold))
                                    Text(L("Review", "审查"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                    Image(systemName: "chevron.down")
                                        .font(.ui(size: 7.5, weight: .bold))
                                        .opacity(0.75)
                                }
                                .foregroundStyle(Color.difText)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(.neutral, in: Capsule())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .difHelp(L("Choose a prompt preset to run AI code review in background for these files", "选择审查提示词并在后台对本会话修改的文件执行 AI 代码审查"))
                        } else {
                            Button {
                                isPresented = false
                                if isReviewReady || isReviewRunning, let onOpenReviewResult {
                                    onOpenReviewResult()
                                } else {
                                    onReview(nil)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if isReviewRunning {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.55)
                                            .frame(width: 10, height: 10)
                                    } else {
                                        Image(systemName: isReviewReady ? "checkmark.shield.fill" : "checkmark.shield")
                                            .font(.ui(size: 10, weight: .semibold))
                                    }
                                    Text(isReviewRunning
                                         ? L("Reviewing…", "审查中…")
                                         : (isReviewReady ? L("View Review", "查看审查") : L("Review", "审查")))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(isReviewReady ? Color.difAdded : (isReviewRunning ? Color.indigo : Color.difText))
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(isReviewRunning ? .accent : .neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            // Without an "open review" handler, clicking while running would restart the review.
                            .disabled(isReviewRunning && onOpenReviewResult == nil)
                            .difHelp(isReviewRunning || isReviewReady
                                     ? L("Open the AI code review conversation", "打开 AI 审查会话")
                                     : L("Run AI code review in background for these files", "后台对本会话修改的文件执行 AI 代码审查"))
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 364)
        .popupPanel(cornerRadius: 14)
    }
}

private struct LiquidGlassPopoverSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.presentationBackground(.clear)
        } else {
            content
        }
    }
}

/// Reusable clickable file diff summary list used in header popovers and standalone inspector drawers.
struct AgentChangedFilesListView: View {
    let files: [TurnChangedFile]
    let onOpenDiff: (TurnChangedFile) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(files) { file in
                Button {
                    onOpenDiff(file)
                } label: {
                    HStack(spacing: 7) {
                        Text(badgeLetter(for: file))
                            .font(.code(9.5, weight: .bold))
                            .foregroundStyle(badgeColor(for: file))
                            .frame(width: 16, height: 16)
                            .background(RoundedRectangle(cornerRadius: 4).fill(badgeColor(for: file).opacity(0.14)))

                        VStack(alignment: .leading, spacing: 1) {
                            Text((file.path as NSString).lastPathComponent)
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                            let dir = (file.path as NSString).deletingLastPathComponent
                            if !dir.isEmpty {
                                Text(dir)
                                    .font(.code(9.5))
                                    .foregroundStyle(Color.difText3)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }

                        Spacer(minLength: 6)

                        HStack(spacing: 4) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .foregroundStyle(Color.difAdded)
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .foregroundStyle(Color.difRemoved)
                            }
                        }
                        .font(.code(10, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difPanel))
                }
                .buttonStyle(.plain)
                .difHelp(L("Open diff for \(file.path)", "查看 \(file.path) 的 Diff"))
            }
        }
    }

    private func badgeLetter(for file: TurnChangedFile) -> String {
        if file.isUntracked { return "U" }
        return file.statusCode.isEmpty ? "M" : String(file.statusCode.prefix(1)).uppercased()
    }

    private func badgeColor(for file: TurnChangedFile) -> Color {
        switch badgeLetter(for: file) {
        case "A", "U": return .difAdded
        case "D": return .difRemoved
        case "R": return .teal
        default: return .difAccent
        }
    }
}

// MARK: - Smooth Message Timeline & Turn Minimap

/// Zero-overhead AppKit weak view registry replacing per-frame SwiftUI `TimelineTurnFramesPreferenceKey` dictionaries.
@MainActor
final class TimelineTurnAnchorRegistry {
    private final class WeakBox {
        weak var view: NSView?
        let isHeader: Bool
        init(_ view: NSView, isHeader: Bool) {
            self.view = view
            self.isHeader = isHeader
        }
    }

    private var viewsByTurnID: [UUID: [String: WeakBox]] = [:]
    private var citationTargetViewsByID: [UUID: WeakBox] = [:]

    func registerCitationTarget(_ view: NSView, for targetID: UUID) {
        citationTargetViewsByID[targetID] = WeakBox(view, isHeader: true)
    }

    func unregisterCitationTarget(_ view: NSView, for targetID: UUID) {
        if let box = citationTargetViewsByID[targetID], box.view == nil || box.view === view {
            citationTargetViewsByID.removeValue(forKey: targetID)
        }
    }

    func citationTargetRectInDocument(for targetID: UUID, in scrollView: NSScrollView) -> CGRect? {
        guard let docView = scrollView.documentView else { return nil }
        if let box = citationTargetViewsByID[targetID],
           let view = box.view,
           view.window != nil,
           !view.isHiddenOrHasHiddenAncestor {
            return docView.convert(view.bounds, from: view)
        }
        return nil
    }

    func turnUnionRectInDocument(for turnID: UUID, in scrollView: NSScrollView) -> CGRect? {
        guard let bucket = viewsByTurnID[turnID], let docView = scrollView.documentView else {
            return nil
        }
        var unionRect = CGRect.null
        for box in bucket.values {
            guard let view = box.view,
                  view.window != nil,
                  !view.isHiddenOrHasHiddenAncestor else { continue }
            let rect = docView.convert(view.bounds, from: view)
            unionRect = unionRect.isNull ? rect : unionRect.union(rect)
        }
        return unionRect.isNull ? nil : unionRect
    }

    func register(_ view: NSView, for turnID: UUID, rowKey: String = "turn", isHeader: Bool = true) {
        var bucket = viewsByTurnID[turnID] ?? [:]
        bucket[rowKey] = WeakBox(view, isHeader: isHeader)
        viewsByTurnID[turnID] = bucket
    }

    func unregister(_ view: NSView, for turnID: UUID, rowKey: String = "turn") {
        guard var bucket = viewsByTurnID[turnID] else { return }
        if let box = bucket[rowKey], box.view == nil || box.view === view {
            bucket.removeValue(forKey: rowKey)
        }
        if bucket.isEmpty {
            viewsByTurnID.removeValue(forKey: turnID)
        } else {
            viewsByTurnID[turnID] = bucket
        }
    }

    func removeAll() {
        viewsByTurnID.removeAll(keepingCapacity: true)
        citationTargetViewsByID.removeAll(keepingCapacity: true)
    }

    func framesInViewport(of scrollView: NSScrollView) -> [UUID: CGRect] {
        let clipView = scrollView.contentView
        let clipOrigin = clipView.bounds.origin
        var result: [UUID: CGRect] = [:]
        result.reserveCapacity(viewsByTurnID.count)
        var emptyTurnIDs: [UUID] = []
        for (turnID, var bucket) in viewsByTurnID {
            var staleKeys: [String] = []
            var unionRect = CGRect.null
            for (rowKey, box) in bucket {
                guard let view = box.view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else {
                    if box.view == nil { staleKeys.append(rowKey) }
                    continue
                }
                let rectInClip = clipView.convert(view.bounds, from: view)
                let frame = CGRect(
                    x: rectInClip.minX - clipOrigin.x,
                    y: rectInClip.minY - clipOrigin.y,
                    width: rectInClip.width,
                    height: rectInClip.height
                )
                unionRect = unionRect.isNull ? frame : unionRect.union(frame)
            }
            if !staleKeys.isEmpty {
                for key in staleKeys {
                    bucket.removeValue(forKey: key)
                }
                if bucket.isEmpty {
                    emptyTurnIDs.append(turnID)
                } else {
                    viewsByTurnID[turnID] = bucket
                }
            }
            if !unionRect.isNull {
                result[turnID] = unionRect
            }
        }
        for id in emptyTurnIDs {
            viewsByTurnID.removeValue(forKey: id)
        }
        return result
    }

    func topOffsetY(forTurnID turnID: UUID, in scrollView: NSScrollView) -> CGFloat? {
        guard let docView = scrollView.documentView else {
            return nil
        }
        if let bucket = viewsByTurnID[turnID] {
            var headerOffset: CGFloat?
            var fallbackMinOffset: CGFloat?
            for box in bucket.values {
                guard let view = box.view,
                      view.window != nil,
                      !view.isHiddenOrHasHiddenAncestor else { continue }
                let rectInDoc = docView.convert(view.bounds, from: view)
                let offset: CGFloat = docView.isFlipped
                    ? max(0, rectInDoc.minY - docView.bounds.minY)
                    : max(0, docView.bounds.maxY - rectInDoc.maxY)
                if box.isHeader {
                    headerOffset = offset
                    break
                }
                fallbackMinOffset = fallbackMinOffset.map { min($0, offset) } ?? offset
            }
            if let resolved = headerOffset ?? fallbackMinOffset {
                return resolved
            }
        }
        if let citeRect = citationTargetRectInDocument(for: turnID, in: scrollView) {
            return docView.isFlipped
                ? max(0, citeRect.minY - docView.bounds.minY)
                : max(0, docView.bounds.maxY - citeRect.maxY)
        }
        return nil
    }

    /// Returns measured top-down document offsets for all currently mounted turns in `scrollView`.
    func mountedTopOffsetsY(in scrollView: NSScrollView) -> [UUID: CGFloat] {
        guard let docView = scrollView.documentView else { return [:] }
        var result: [UUID: CGFloat] = [:]
        result.reserveCapacity(viewsByTurnID.count)
        for turnID in viewsByTurnID.keys {
            if let offset = topOffsetY(forTurnID: turnID, in: scrollView, documentView: docView) {
                result[turnID] = offset
            }
        }
        return result
    }

    private func topOffsetY(forTurnID turnID: UUID, in scrollView: NSScrollView, documentView docView: NSView) -> CGFloat? {
        guard let bucket = viewsByTurnID[turnID] else { return nil }
        var headerOffset: CGFloat?
        var fallbackMinOffset: CGFloat?
        for box in bucket.values {
            guard let view = box.view,
                  view.window != nil,
                  !view.isHiddenOrHasHiddenAncestor else { continue }
            let rectInDoc = docView.convert(view.bounds, from: view)
            let offset: CGFloat = docView.isFlipped
                ? max(0, rectInDoc.minY - docView.bounds.minY)
                : max(0, docView.bounds.maxY - rectInDoc.maxY)
            if box.isHeader {
                headerOffset = offset
                break
            }
            fallbackMinOffset = fallbackMinOffset.map { min($0, offset) } ?? offset
        }
        return headerOffset ?? fallbackMinOffset
    }
}

struct TimelineTurnAnchorMarker: NSViewRepresentable {
    let turnID: UUID
    var rowKey: String = "turn"
    var isHeader: Bool = true
    var isCitationTargetOnly: Bool = false
    let registry: TimelineTurnAnchorRegistry

    final class MarkerNSView: NSView {
        var turnID: UUID = UUID()
        var rowKey: String = "turn"
        var isHeader: Bool = true
        var isCitationTargetOnly: Bool = false
        weak var registry: TimelineTurnAnchorRegistry?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                if isCitationTargetOnly {
                    registry?.registerCitationTarget(self, for: turnID)
                } else {
                    registry?.register(self, for: turnID, rowKey: rowKey, isHeader: isHeader)
                }
            } else {
                if isCitationTargetOnly {
                    registry?.unregisterCitationTarget(self, for: turnID)
                } else {
                    registry?.unregister(self, for: turnID, rowKey: rowKey)
                }
            }
        }
    }

    func makeNSView(context: Context) -> MarkerNSView {
        let view = MarkerNSView(frame: .zero)
        view.turnID = turnID
        view.rowKey = rowKey
        view.isHeader = isHeader
        view.isCitationTargetOnly = isCitationTargetOnly
        view.registry = registry
        if isCitationTargetOnly {
            registry.registerCitationTarget(view, for: turnID)
        } else {
            registry.register(view, for: turnID, rowKey: rowKey, isHeader: isHeader)
        }
        return view
    }

    func updateNSView(_ nsView: MarkerNSView, context: Context) {
        if nsView.turnID != turnID
            || nsView.rowKey != rowKey
            || nsView.isHeader != isHeader
            || nsView.isCitationTargetOnly != isCitationTargetOnly
            || nsView.registry !== registry {
            if nsView.isCitationTargetOnly {
                nsView.registry?.unregisterCitationTarget(nsView, for: nsView.turnID)
            } else {
                nsView.registry?.unregister(nsView, for: nsView.turnID, rowKey: nsView.rowKey)
            }
            nsView.turnID = turnID
            nsView.rowKey = rowKey
            nsView.isHeader = isHeader
            nsView.isCitationTargetOnly = isCitationTargetOnly
            nsView.registry = registry
            if isCitationTargetOnly {
                registry.registerCitationTarget(nsView, for: turnID)
            } else {
                registry.register(nsView, for: turnID, rowKey: rowKey, isHeader: isHeader)
            }
        }
    }

    static func dismantleNSView(_ nsView: MarkerNSView, coordinator: ()) {
        if nsView.isCitationTargetOnly {
            nsView.registry?.unregisterCitationTarget(nsView, for: nsView.turnID)
        } else {
            nsView.registry?.unregister(nsView, for: nsView.turnID, rowKey: nsView.rowKey)
        }
    }
}

private struct TimelineTurnAnchorRegistryKey: EnvironmentKey {
    static let defaultValue: TimelineTurnAnchorRegistry? = nil
}

extension EnvironmentValues {
    var timelineTurnAnchorRegistry: TimelineTurnAnchorRegistry? {
        get { self[TimelineTurnAnchorRegistryKey.self] }
        set { self[TimelineTurnAnchorRegistryKey.self] = newValue }
    }
}

private struct TimelineViewportSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

private struct MinimapCardHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Mutable reference cache for turn frames so scroll position tracking does not invalidate SwiftUI state on every pixel.
@MainActor
private final class TimelineTurnFramesCache {
    var latestThread: AgentThreadRecord?
    var frames: [UUID: CGRect] = [:]
    var measuredTurnHeightsByID: [UUID: CGFloat] = [:]
    var minimapJumpPrewarmTask: Task<Void, Never>?
    /// Per-frame scroll bookkeeping kept out of `@State` so scrolling never re-evaluates the whole timeline body.
    var lastContentOffsetY: CGFloat = 0
    var lastDistanceFromBottom: CGFloat = 0
    var lastContentHeight: CGFloat = 0
    var lastActiveTurnRefreshAt: CFTimeInterval = 0
    var lastWebScrollAt: Date? = nil
    var lastWebJumpUntil: Date = .distantPast
    var isWebProgrammaticScrolling: Bool = false
    var lastHandledTimelineJumpToken: Int? = nil
    nonisolated(unsafe) var scrollMemoryDebounceTimer: Timer?
    /// Thread currently applying a remembered non-bottom scroll offset (prevents intermediate layout passes from overwriting it).
    var restoringThreadID: UUID?
    var abortedRestoreThreadID: UUID?
    /// Thread currently executing its initial non-animated placement (bottom or saved offset) after a switch.
    var initialPlacementThreadID: UUID?
    /// Thread ID that `visibleWindowCount` currently corresponds to.
    var activeWindowThreadID: UUID?
    var lastObservedThreadID: UUID?
    var lastObservedScrollEligible: Bool = false
    var lastObservedNearBottom: Bool = true
    /// Sticky lazy/eager boundary anchor so appends & streaming never re-parent already mounted turn rows.
    var splitThreadID: UUID?
    var eagerStartTurnID: UUID?
    /// Sticky lazy/eager boundary anchor for flattened block-level rows in Alma flat mode.
    var flatSplitThreadID: UUID?
    var eagerStartFlatRowID: String?
    /// Per-turn hover relays shared across flattened assistant rows without triggering body re-evals.
    var hoverRelaysByTurnID: [UUID: AlmaHoverRelay] = [:]

    func hoverRelay(for turnID: UUID) -> AlmaHoverRelay {
        if let existing = hoverRelaysByTurnID[turnID] {
            return existing
        }
        let created = AlmaHoverRelay()
        hoverRelaysByTurnID[turnID] = created
        return created
    }
    /// Non-rendering scroll bookkeeping kept out of `@State` so switching threads or starting settle tasks never triggers a second layout pass.
    var pinnedTurnID: UUID?
    var lastAutoScrollAt: Date = .distantPast
    var lastWindowExpandAt: CFTimeInterval = 0
    var scrollThrottleTask: Task<Void, Never>?
    var postCompletionClampTask: Task<Void, Never>?
    var prewarmTask: Task<Void, Never>?
    /// Threads already hydrated in this view session; stored outside `@State` so warm switches never force a 2nd body eval.
    var warmHydratedThreadIDs: Set<UUID> = []
    /// Cached minimap markers so scrolling & active-turn updates never re-scan all turns/items every 45ms.
    private var cachedMinimapThreadID: UUID?
    private var cachedMinimapFingerprint: Int = 0
    private var cachedMinimapMarkers: [MinimapUserMarker] = []

    func minimapMarkers(for thread: AgentThreadRecord) -> [MinimapUserMarker] {
        let fp = Self.minimapMarkersFingerprint(for: thread.turns)
        if cachedMinimapThreadID == thread.id && cachedMinimapFingerprint == fp {
            return cachedMinimapMarkers
        }
        let built = MinimapTickLayout.markers(for: thread.turns)
        cachedMinimapThreadID = thread.id
        cachedMinimapFingerprint = fp
        cachedMinimapMarkers = built
        return built
    }

    func clearMinimapCache() {
        cachedMinimapThreadID = nil
        cachedMinimapFingerprint = 0
        cachedMinimapMarkers.removeAll(keepingCapacity: true)
    }

    private static func minimapMarkersFingerprint(for turns: [AgentTurnRecord]) -> Int {
        var hasher = Hasher()
        hasher.combine(turns.count)
        for turn in turns {
            hasher.combine(turn.id)
            hasher.combine(turn.status.isActive)
            hasher.combine(turn.userMessage.utf8.count)
            hasher.combine(turn.assistantMarkdown.utf8.count)
            hasher.combine(turn.changedFiles.count)
            hasher.combine(turn.items.count)
            if turn.status.isActive || !turn.items.isEmpty {
                for item in turn.items {
                    switch item.kind {
                    case .userSteerMessage(let text, _, _, _):
                        hasher.combine(item.id)
                        hasher.combine(text.utf8.count)
                    case .markdown(let text):
                        hasher.combine(item.id)
                        hasher.combine(text.utf8.count)
                    case .statusNote(let text, _), .error(let text):
                        hasher.combine(text.utf8.count)
                    default:
                        break
                    }
                }
            }
        }
        return hasher.finalize()
    }

    struct FinishedTurnDescriptorKey: Hashable {
        let turnID: UUID
        let turnNumber: Int
        let isFirstInWindow: Bool
        let hasHiddenOlderBanner: Bool
        let isWithinLast4Turns: Bool
        let itemCount: Int
        let changedFilesCount: Int
        let checkpointID: UUID?
        let status: AgentTurnStatus
        let handover: TurnHandoverInfo?
        let toolDisclosureMode: Settings.AgentToolDisclosureMode
        let markdownMaxWidthHalfPt: Int
        let relevantHighlightID: UUID?
        let isChangedFilesExpanded: Bool
        let relevantRecentSentHash: Int
        let repoRootPath: String?
        let threadID: UUID
        let parentThreadID: UUID?
    }

    private struct FinishedTurnDescriptorEntry {
        let turn: AgentTurnRecord
        let descriptors: [AlmaVirtualTimelineController.RowDescriptor]
    }

    private var finishedTurnDescriptorCache: [FinishedTurnDescriptorKey: FinishedTurnDescriptorEntry] = [:]
    private var finishedTurnDescriptorOrder: [FinishedTurnDescriptorKey] = []
    private let maxFinishedTurnDescriptorEntries = 512

    func cachedDescriptors(
        for key: FinishedTurnDescriptorKey,
        turn: AgentTurnRecord
    ) -> [AlmaVirtualTimelineController.RowDescriptor]? {
        guard let entry = finishedTurnDescriptorCache[key], entry.turn == turn else {
            return nil
        }
        return entry.descriptors
    }

    func storeDescriptors(
        _ descriptors: [AlmaVirtualTimelineController.RowDescriptor],
        for key: FinishedTurnDescriptorKey,
        turn: AgentTurnRecord
    ) {
        if finishedTurnDescriptorCache[key] == nil {
            finishedTurnDescriptorOrder.append(key)
            if finishedTurnDescriptorOrder.count > maxFinishedTurnDescriptorEntries {
                let evicted = finishedTurnDescriptorOrder.removeFirst()
                finishedTurnDescriptorCache.removeValue(forKey: evicted)
            }
        }
        finishedTurnDescriptorCache[key] = FinishedTurnDescriptorEntry(turn: turn, descriptors: descriptors)
    }

    func clearDescriptorCache() {
        finishedTurnDescriptorCache.removeAll(keepingCapacity: true)
        finishedTurnDescriptorOrder.removeAll(keepingCapacity: true)
    }

    private final class TimerCleanupBox: @unchecked Sendable {
        let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
        func invalidate() { timer.invalidate() }
    }

    deinit {
        if let timer = scrollMemoryDebounceTimer {
            let box = TimerCleanupBox(timer)
            if Thread.isMainThread {
                box.invalidate()
            } else {
                DispatchQueue.main.async { box.invalidate() }
            }
        }
    }
}

/// Pure step result for the timeline's damped spring chase integrator.
struct TimelineSpringStep: Equatable, Sendable {
    var position: CGFloat
    var velocity: CGFloat
    var isSettled: Bool
}

/// Second-order critically damped spring physics providing natural acceleration from rest and smooth deceleration into target.
enum TimelineScrollPhysics {
    /// Matches Alma's FollowAnimation (`Duration = 500ms, Bounce = 0` -> `zeta = 1.0, omega = 2π / 0.5`).
    nonisolated static let almaFollowDuration: CGFloat = 0.5
    nonisolated static let almaFollowOmega: CGFloat = (2.0 * .pi) / almaFollowDuration
    nonisolated static let almaFollowZeta: CGFloat = 1.0
    /// Smooth critically damped follow spring (`Duration = 480ms, Bounce = 0`) for live full-screen
    /// streaming line growth: glides newly wrapped lines upward smoothly without step-jump lurches.
    nonisolated static let streamingFollowDuration: CGFloat = 0.48
    nonisolated static let streamingFollowOmega: CGFloat = (2.0 * .pi) / streamingFollowDuration

    /// Fixed wall-clock duration for long-distance scroll-to-bottom transitions (e.g. sending while scrolled up).
    /// Because total duration stays fixed regardless of content length, middle travel speed scales naturally with distance.
    nonisolated static let fixedLongScrollDuration: CFTimeInterval = 0.42
    nonisolated static let minShortScrollDuration: CFTimeInterval = 0.24
    nonisolated static let shortScrollDistanceKnee: CGFloat = 180.0

    nonisolated static func easedScrollDuration(forDistance distance: CGFloat) -> CFTimeInterval {
        let d = abs(distance)
        guard d.isFinite, d > 0.5 else { return minShortScrollDuration }
        if d >= shortScrollDistanceKnee {
            return fixedLongScrollDuration
        }
        let ratio = Double(d / shortScrollDistanceKnee)
        return minShortScrollDuration + (fixedLongScrollDuration - minShortScrollDuration) * ratio
    }

    /// Fixed-horizon eased duration for user-initiated timeline click jumps across any thread length.
    nonisolated static func timelineJumpDuration(forDistance distance: CGFloat) -> CFTimeInterval {
        let d = abs(distance)
        guard d.isFinite, d > 0.5 else { return minShortScrollDuration }
        if d <= shortScrollDistanceKnee {
            let ratio = Double(d / shortScrollDistanceKnee)
            return minShortScrollDuration + (0.38 - minShortScrollDuration) * ratio
        }
        let extraRatio = min(1.0, Double((d - shortScrollDistanceKnee) / 2400.0))
        return 0.38 + 0.14 * extraRatio
    }

    /// Asymmetric ease-in / gentle ease-out curve (`E(0)=0, E'(0)=0, E(1)=1, E'(1)=0`).
    /// Starts crisply without a flat dead-zone, cruises fastest in the middle proportionally to total distance,
    /// and decelerates softly over the final stretch with zero overshoot.
    nonisolated static func asymmetricEaseInOut(_ progress: CGFloat) -> CGFloat {
        let u = min(1.0, max(0.0, progress))
        let s = 1.0 - pow(1.0 - u, 1.35)
        return s * s * (3.0 - 2.0 * s)
    }

    nonisolated static func step(
        position: CGFloat,
        velocity: CGFloat,
        target: CGFloat,
        dt: CGFloat,
        omega: CGFloat = almaFollowOmega,
        zeta: CGFloat = almaFollowZeta
    ) -> TimelineSpringStep {
        let clampedDt = min(max(dt, 0.001), 0.032)
        let effectiveZeta = max(1.0, zeta)
        let disp = position - target
        if abs(disp) < 0.35 && abs(velocity) < 3.0 {
            return TimelineSpringStep(position: target, velocity: 0, isSettled: true)
        }
        var nextPos: CGFloat
        var nextVel: CGFloat
        if abs(effectiveZeta - 1.0) < 0.0001 {
            // Exact closed-form solution for critically damped oscillator (zeta = 1.0),
            // ensuring identical zero-overshoot trajectories across 30Hz/60Hz/120Hz displays.
            let decay = exp(-omega * clampedDt)
            let c2 = velocity + omega * disp
            let nextDisp = decay * (disp + c2 * clampedDt)
            nextVel = decay * (velocity - omega * c2 * clampedDt)
            nextPos = target + nextDisp
        } else {
            let accel = -(omega * omega) * disp - (2.0 * effectiveZeta * omega) * velocity
            nextVel = velocity + accel * clampedDt
            nextPos = position + nextVel * clampedDt
        }
        if (position < target && nextPos > target) || (position > target && nextPos < target) {
            nextPos = target
            nextVel = 0
        }
        let settled = abs(nextPos - target) < 0.35 && abs(nextVel) < 3.0
        return TimelineSpringStep(
            position: settled ? target : nextPos,
            velocity: settled ? 0 : nextVel,
            isSettled: settled
        )
    }
}

/// Action chosen synchronously when `documentView` resizes in `TimelineDampedScroller.handleDocumentFrameChanged`.
enum TimelineDocumentResizeAction: Equatable, Sendable {
    case none
    case clampIfOvershot
    case pinToBottomImmediately
    case chaseBottomCriticallyDamped
}

/// Direction of a user-initiated vertical scroll gesture relative to timeline history.
enum TimelineUserScrollDirection: Equatable, Sendable {
    case none
    case up
    case down
}

/// Auto-follow state transition chosen when `clipView.bounds` changes outside programmatic scrolls.
enum TimelineClipBoundsFollowAction: Equatable, Sendable {
    case unchanged
    case detachFromBottom
    case reattachToBottom
}

/// Auto-follow state transition chosen when an AppKit live scroll gesture finishes.
enum TimelineEndLiveScrollAction: Equatable, Sendable {
    case keepDetached
    case reattachAtBottom
    case chaseBottom
    case detachFromBottom
    case keepAttachedAtRest
}

/// Auto-follow state transition chosen when the user releases the vertical scroller knob.
enum TimelineKnobReleaseAction: Equatable, Sendable {
    case reattachAtBottom
    case detachFromBottom
}

/// Resolved footer pinning & scroller follow flags for the active timeline thread.
struct TimelineFooterPinningDecision: Equatable, Sendable {
    let pinnedTurnID: UUID?
    let hasPinnedOverlayActive: Bool
    let isContinuousBottomPinEnabled: Bool
    let isAutoChaseBottomOnResizeEnabled: Bool
}

/// Target scroll position applied synchronously (without animation) when opening or switching to a thread.
enum TimelineInitialScrollPlacement: Equatable, Sendable {
    case bottom
    case topOffset(CGFloat)
}

/// Strategy resolved for a user-initiated timeline jump before starting VSync-locked easing.
struct TimelineJumpPlan: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case immediateSnap
        case directGlide
        case prepositionThenGlide
    }

    let mode: Mode
    let prepositionOffsetY: CGFloat?
    let initialTargetOffsetY: CGFloat
    let leadDistance: CGFloat
    let farThreshold: CGFloat
}

/// Drives AppKit `NSScrollView` clip origin at 120Hz with damped spring physics for Alma-like streaming & jump-to-bottom inertia.
@MainActor
final class TimelineDampedScroller {
    struct ScrollMetrics {
        let contentOffsetY: CGFloat
        let contentHeight: CGFloat
        let contentWidth: CGFloat
        let viewportHeight: CGFloat
        let distanceFromBottom: CGFloat
    }

    private weak var scrollView: NSScrollView?
    private weak var observedDocumentView: NSView?
    private weak var observedClipView: NSClipView?
    nonisolated(unsafe) private var liveScrollObserver: NSObjectProtocol?
    nonisolated(unsafe) private var endLiveScrollObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var documentFrameObserver: NSObjectProtocol?
    nonisolated(unsafe) private var scrollWheelMonitor: Any?
    nonisolated(unsafe) private var timer: Timer?
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    nonisolated(unsafe) private var manualScrollerHideTimer: Timer?
    nonisolated(unsafe) private var initialPlacementRevealWorkItem: DispatchWorkItem?
    private var isAnimationTimerActive: Bool {
        timer != nil || displayLink != nil
    }

    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var owner: TimelineDampedScroller?

        init(owner: TimelineDampedScroller) {
            self.owner = owner
        }

        @objc nonisolated func handleDisplayLink(_ link: CADisplayLink) {
            MainActor.assumeIsolated {
                self.owner?.tick()
            }
        }
    }

    private enum SpringTarget {
        case bottom
        case topOffset(CGFloat, liveOffsetProvider: (@MainActor () -> CGFloat?)?)

        var isBottom: Bool {
            if case .bottom = self { return true }
            return false
        }

        var hasLiveOffsetProvider: Bool {
            switch self {
            case .bottom:
                return false
            case .topOffset(_, let liveOffsetProvider):
                return liveOffsetProvider != nil
            }
        }
    }

    private var springTarget: SpringTarget = .bottom
    private var velocity: CGFloat = 0
    private var lastTickTime: CFTimeInterval = 0
    private var lastAppliedY: CGFloat?
    private var activeOmega: CGFloat = 9.2
    private var onSettled: (@MainActor () -> Void)?
    private var isUserLiveScrolling = false
    private var isDraggingScrollerKnob = false
    private var knobDragStartOffsetY: CGFloat = 0
    private var knobDragWasDetached = false
    private var isManualScrollerVisible = false
    private var isPaused = false
    private var lastUserScrollInputAt: CFTimeInterval = 0
    private var lastScrollerFlashAt: CFTimeInterval = 0
    private var lastObservedOffsetYForGesture: CGFloat = 0
    private var lastObservedDocHeightForGesture: CGFloat = 0
    private var lastObservedDistFromBottomForGesture: CGFloat = 0
    private var lastObservedDocHeightForFrame: CGFloat = 0
    private var lastUserWheelDirectionY: CGFloat = 0
    private var isApplyingProgrammaticScroll = false
    private var isFastJumpToBottom = false
    private var postJumpBottomSettleDeadline: CFTimeInterval = 0
    private var pendingTopExpansionBaselineHeight: CGFloat?
    private var pendingTopExpansionDeadline: CFTimeInterval = 0
    private var lastObservedDocumentHeight: CGFloat?
    private var wasContentFullBeforeResize = false
    private var isProgrammaticScrollAdjustment = false
    private var isSuppressingDocumentResizeScrollAction = false
    private var isEasedScrollActive = false
    private var easedStartY: CGFloat = 0
    private var easedStartTime: CFTimeInterval = 0
    private var easedElapsedTime: CFTimeInterval = 0
    private var easedPrevProgress: CGFloat = 0
    private var easedDuration: CFTimeInterval = TimelineScrollPhysics.fixedLongScrollDuration
    private var easedLastTargetY: CGFloat? = nil
    private var programmaticJumpGeneration: UInt64 = 0
    private var isProgrammaticTimelineJumpActive = false
    var isProgrammaticJumpInFlight: Bool { isProgrammaticTimelineJumpActive }
    var onProgrammaticJumpCleared: (@MainActor () -> Void)?
    private var postStreamGraceDeadline: CFTimeInterval = 0
    nonisolated(unsafe) private var postStreamGraceTimer: Timer?
    var isPostStreamGraceActive: Bool {
        CACurrentMediaTime() < postStreamGraceDeadline
    }
    var onPostStreamGraceExpired: (@MainActor () -> Void)?
    var onWillPerformJump: (@MainActor () -> Void)?
    var onWillPerformKeyboardJump: (@MainActor (AlmaScrollKeyAction) -> Void)?
    var onInterceptKeyboardAction: (@MainActor (AlmaScrollKeyAction) -> Bool)?
    private var lastEasedStepDelta: CGFloat = 0

    var easedScrollProgress: CGFloat {
        isEasedScrollActive ? easedPrevProgress : 1.0
    }

    var isEasedJumpFlightFarFromTarget: Bool {
        guard isEasedScrollActive,
              let scrollView,
              let docView = scrollView.documentView else {
            return false
        }
        let clipHeight = max(1, scrollView.contentView.bounds.height)
        let currentY = lastAppliedY ?? scrollView.contentView.bounds.origin.y
        let targetY: CGFloat = switch springTarget {
        case .bottom:
            bottomOriginY(for: scrollView, documentView: docView)
        case .topOffset(let offsetY, let liveOffsetProvider):
            if let easedLastTargetY {
                easedLastTargetY
            } else {
                originY(forTopOffset: liveOffsetProvider?() ?? offsetY, in: scrollView, documentView: docView)
            }
        }
        return abs(targetY - currentY) > max(CGFloat(260), clipHeight * 0.40)
    }

    var isHighVelocityJumpFlight: Bool {
        isEasedJumpFlightFarFromTarget
            || (isEasedScrollActive && isProgrammaticTimelineJumpActive && abs(lastEasedStepDelta) > 36)
    }

    var easedJumpTargetTopOffsetY: CGFloat? {
        guard isEasedScrollActive,
              let scrollView,
              let docView = scrollView.documentView else {
            return nil
        }
        switch springTarget {
        case .bottom:
            let targetOriginY = bottomOriginY(for: scrollView, documentView: docView)
            if docView.isFlipped {
                return max(0, targetOriginY - (docView.bounds.minY - scrollView.contentView.contentInsets.top))
            } else {
                let topOriginY = docView.bounds.maxY + scrollView.contentView.contentInsets.top - scrollView.contentView.bounds.height
                return max(0, topOriginY - targetOriginY)
            }
        case .topOffset(let offsetY, let liveOffsetProvider):
            return max(0, liveOffsetProvider?() ?? offsetY)
        }
    }
    private var pinnedFooterMaskLayer: CAGradientLayer?
    private var pinnedFooterMaskActive = false
    private var pinnedFooterMaskGroupEligible = false
    private var pinnedFooterCutoffFromBottom: CGFloat = 0
    private var lastAppliedMaskBounds: CGRect = .zero
    private var lastAppliedMaskCutoff: CGFloat = -1
    private var lastAppliedMaskMode: Int = 0 // 0=none, 1=opaque, 2=fade
    private var lastAppliedMaskTopDown: Bool? = nil

    /// True once the user manually scrolls away from the bottom; blocks all streaming auto-scroll until re-attached at the bottom.
    private(set) var isUserDetachedFromBottom = false
    var isScrollingUpwardByUser: Bool {
        isUserLiveScrolling && lastUserWheelDirectionY > 0
    }
    var onUserDetachmentChanged: (@MainActor (Bool) -> Void)?
    var onScrollMetricsChanged: (@MainActor (ScrollMetrics) -> Void)?
    var onContentFilledViewportChanged: (@MainActor (Bool) -> Void)?
    weak var scrollGate: AlmaScrollInteractionGate?
    private var cachedWheelYieldsToInnerScroll = false
    private var lastWheelHitTestLocation: NSPoint = .zero
    private var lastWheelHitTestAt: CFTimeInterval = 0
    private var ggKeyState = AlmaGGKeySequenceState()
    private var keyboardPageTargetTopOffsetY: CGFloat?
    var isCurrentWheelYieldingToInnerScroll: Bool { cachedWheelYieldsToInnerScroll }

    var hasPinnedOverlayActive = false
    var isContinuousBottomPinEnabled = false
    var isAutoChaseBottomOnResizeEnabled = false

    var hasContentFilledViewportNow: Bool {
        guard let scrollView, let docView = scrollView.documentView else { return false }
        return AgentTimelineScrollView.hasContentFilledViewport(
            contentHeight: docView.bounds.height,
            viewportHeight: scrollView.contentView.bounds.height
        )
    }
    /// Non-animated initial placement armed for the currently opening/switching thread.
    private(set) var initialPlacement: TimelineInitialScrollPlacement?
    private(set) var initialPlacementThreadID: UUID?
    private var initialPlacementSettleDeadline: CFTimeInterval = 0
    private var isDocumentHiddenForInitialPlacement = false
    /// Keeps the overlay scroller track above the floating composer dock so the knob is never hidden behind it.
    var scrollerBottomInset: CGFloat = 0 {
        didSet {
            if abs(scrollerBottomInset - oldValue) > 0.5 {
                applyScrollerInsets()
            }
        }
    }
    /// Until this time, document growth is pinned to the bottom synchronously (send-to-bottom "push up" behavior).
    private var synchronousFollowDeadline: CFTimeInterval = 0
    var isAttached: Bool { scrollView != nil }
    var attachedScrollView: NSScrollView? { scrollView }
    var isDraggingKnob: Bool { isDraggingScrollerKnob }
    var isActivelyUserScrolling: Bool { isUserLiveScrolling || isDraggingScrollerKnob }
    var hasRecentUserScrollInput: Bool {
        isUserLiveScrolling || isDraggingScrollerKnob || (CACurrentMediaTime() - lastUserScrollInputAt) < 0.85
    }

    func setUserDetachedFromBottom(_ detached: Bool, notify: Bool = false) {
        let changed = (isUserDetachedFromBottom != detached)
        isUserDetachedFromBottom = detached
        if detached {
            synchronousFollowDeadline = 0
            postJumpBottomSettleDeadline = 0
            cancelPostStreamGrace()
            isContinuousBottomPinEnabled = false
            isAutoChaseBottomOnResizeEnabled = false
            stop()
            if pinnedFooterMaskActive {
                pinnedFooterMaskActive = false
                syncPinnedFooterMaskInScrollView()
            }
        } else {
            lastUserWheelDirectionY = 0
        }
        if changed && notify {
            onUserDetachmentChanged?(detached)
        }
    }

    func beginPostStreamGrace(duration: CFTimeInterval = 0.35) {
        let safeDuration = max(0.05, duration)
        postStreamGraceDeadline = CACurrentMediaTime() + safeDuration
        postStreamGraceTimer?.invalidate()
        let timer = Timer(timeInterval: safeDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.postStreamGraceTimer = nil
                self.postStreamGraceDeadline = 0
                self.isAutoChaseBottomOnResizeEnabled = false
                self.onPostStreamGraceExpired?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        postStreamGraceTimer = timer
    }

    func cancelPostStreamGrace() {
        postStreamGraceDeadline = 0
        postStreamGraceTimer?.invalidate()
        postStreamGraceTimer = nil
    }

    private func reattachAtBottomFromUserScroll() {
        lastUserWheelDirectionY = 0
        lastUserScrollInputAt = 0
        setUserDetachedFromBottom(false, notify: true)
        if !isUserLiveScrolling, !isDraggingScrollerKnob,
           let scrollView, let docView = scrollView.documentView {
            let dist = currentDistanceFromBottom(in: scrollView, documentView: docView)
            if dist > 0.25 && dist <= 12.0 {
                _ = chaseBottom(omega: TimelineScrollPhysics.almaFollowOmega)
            }
        }
    }

    /// Applies or updates the 6pt bottom fade mask on `scrollView.layer?.mask`.
    /// While `isMaskGroupEligible` is true (active running turn with trace), detaching on upward scroll switches the mask
    /// to solid opaque in-place instead of tearing down `layer.mask = nil`, avoiding a first-frame GPU backing-store stall.
    func updatePinnedFooterMask(
        isActive: Bool,
        isMaskGroupEligible: Bool = false,
        cutoffFromBottom: CGFloat
    ) {
        pinnedFooterMaskActive = isActive
        pinnedFooterMaskGroupEligible = isMaskGroupEligible || isActive
        pinnedFooterCutoffFromBottom = cutoffFromBottom
        syncPinnedFooterMaskInScrollView()
    }

    static func isLayerTopDownInRoot(_ layer: CALayer) -> Bool {
        var flipped = false
        var current: CALayer? = layer
        while let cur = current {
            if cur.isGeometryFlipped {
                flipped.toggle()
            }
            current = cur.superlayer
        }
        return flipped
    }

    private static let fadeMaskColors: [CGColor] = [
        CGColor(gray: 0, alpha: 1),
        CGColor(gray: 0, alpha: 1),
        CGColor(gray: 0, alpha: 0),
        CGColor(gray: 0, alpha: 0)
    ]

    private static let solidOpaqueMaskColors: [CGColor] = [
        CGColor(gray: 0, alpha: 1),
        CGColor(gray: 0, alpha: 1),
        CGColor(gray: 0, alpha: 1),
        CGColor(gray: 0, alpha: 1)
    ]

    private func syncPinnedFooterMaskInScrollView() {
        guard let scrollView else { return }
        if isPaused || !pinnedFooterMaskGroupEligible {
            if scrollView.layer?.mask != nil || lastAppliedMaskMode != 0 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                scrollView.layer?.mask = nil
                CATransaction.commit()
                lastAppliedMaskMode = 0
                lastAppliedMaskBounds = .zero
                lastAppliedMaskCutoff = -1
                lastAppliedMaskTopDown = nil
            }
            return
        }
        let showBottomFade = pinnedFooterMaskActive && !isUserDetachedFromBottom
        if !showBottomFade {
            // If mask is already mounted for this active turn, flip colors to 100% opaque in-place (zero texture churn);
            // if not yet mounted, leave `layer.mask` nil until pinned.
            if let mask = pinnedFooterMaskLayer, scrollView.layer?.mask === mask {
                if lastAppliedMaskMode == 1 && lastAppliedMaskBounds == scrollView.bounds {
                    return
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if mask.frame != scrollView.bounds {
                    mask.frame = scrollView.bounds
                }
                mask.colors = Self.solidOpaqueMaskColors
                mask.locations = [0.0, 0.5, 0.9, 1.0]
                CATransaction.commit()
                lastAppliedMaskMode = 1
                lastAppliedMaskBounds = scrollView.bounds
            }
            return
        }
        scrollView.wantsLayer = true
        guard let hostLayer = scrollView.layer else { return }
        let bounds = hostLayer.bounds
        let viewportHeight = bounds.height
        let visibleHeight = max(0, viewportHeight - pinnedFooterCutoffFromBottom)
        guard viewportHeight > 1, visibleHeight > 0 else {
            if hostLayer.mask != nil || lastAppliedMaskMode != 0 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                hostLayer.mask = nil
                CATransaction.commit()
                lastAppliedMaskMode = 0
                lastAppliedMaskBounds = .zero
                lastAppliedMaskCutoff = -1
                lastAppliedMaskTopDown = nil
            }
            return
        }
        let layerIsTopDown = hostLayer.superlayer != nil
            ? Self.isLayerTopDownInRoot(hostLayer)
            : scrollView.isFlipped
        if lastAppliedMaskMode == 2,
           let mask = pinnedFooterMaskLayer,
           hostLayer.mask === mask,
           lastAppliedMaskBounds == bounds,
           abs(lastAppliedMaskCutoff - pinnedFooterCutoffFromBottom) <= 0.25,
           lastAppliedMaskTopDown == layerIsTopDown {
            return
        }
        let fadeSpan = min(6.0, visibleHeight)
        let fadeStart = max(0.0, visibleHeight - fadeSpan)
        let loc0 = NSNumber(value: 0.0)
        let loc1 = NSNumber(value: Double(min(1.0, max(0.0, fadeStart / viewportHeight))))
        let loc2 = NSNumber(value: Double(min(1.0, max(loc1.doubleValue + 0.0005, visibleHeight / viewportHeight))))
        let loc3 = NSNumber(value: 1.0)
        let mask = pinnedFooterMaskLayer ?? {
            let layer = CAGradientLayer()
            layer.colors = Self.fadeMaskColors
            pinnedFooterMaskLayer = layer
            return layer
        }()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if mask.frame != bounds {
            mask.frame = bounds
        }
        let expectedStart = CGPoint(x: 0.5, y: layerIsTopDown ? 0.0 : 1.0)
        let expectedEnd = CGPoint(x: 0.5, y: layerIsTopDown ? 1.0 : 0.0)
        if mask.startPoint != expectedStart { mask.startPoint = expectedStart }
        if mask.endPoint != expectedEnd { mask.endPoint = expectedEnd }
        mask.colors = Self.fadeMaskColors
        mask.locations = [loc0, loc1, loc2, loc3]
        if hostLayer.mask !== mask {
            hostLayer.mask = mask
        }
        CATransaction.commit()
        lastAppliedMaskMode = 2
        lastAppliedMaskBounds = bounds
        lastAppliedMaskCutoff = pinnedFooterCutoffFromBottom
        lastAppliedMaskTopDown = layerIsTopDown
    }

    /// Captures current document height before prepending older turns at the top so `handleDocumentFrameChanged`
    /// shifts `clipView.bounds.origin.y` by `deltaHeight` in the same CATransaction (zero visual jump).
    func armTopExpansionAnchor(windowSeconds: CFTimeInterval = 0.18) {
        guard let docView = scrollView?.documentView else { return }
        pendingTopExpansionBaselineHeight = docView.bounds.height
        pendingTopExpansionDeadline = CACurrentMediaTime() + windowSeconds
    }

    var hasPendingTopExpansionAnchor: Bool {
        pendingTopExpansionBaselineHeight != nil && CACurrentMediaTime() <= pendingTopExpansionDeadline
    }

    func clearPendingTopExpansionAnchor() {
        pendingTopExpansionBaselineHeight = nil
        pendingTopExpansionDeadline = 0
    }

    private final class DeinitCleanupBox: @unchecked Sendable {
        let timer: Timer?
        let displayLink: CADisplayLink?
        let manualScrollerHideTimer: Timer?
        let revealWorkItem: DispatchWorkItem?
        let observers: [NSObjectProtocol]
        let scrollWheelMonitor: Any?

        init(
            timer: Timer?,
            displayLink: CADisplayLink?,
            manualScrollerHideTimer: Timer?,
            revealWorkItem: DispatchWorkItem?,
            observers: [NSObjectProtocol],
            scrollWheelMonitor: Any?
        ) {
            self.timer = timer
            self.displayLink = displayLink
            self.manualScrollerHideTimer = manualScrollerHideTimer
            self.revealWorkItem = revealWorkItem
            self.observers = observers
            self.scrollWheelMonitor = scrollWheelMonitor
        }

        func cleanupOnMain() {
            timer?.invalidate()
            displayLink?.invalidate()
            manualScrollerHideTimer?.invalidate()
            revealWorkItem?.cancel()
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            if let scrollWheelMonitor {
                NSEvent.removeMonitor(scrollWheelMonitor)
            }
        }
    }

    deinit {
        let observers = [liveScrollObserver, endLiveScrollObserver, clipBoundsObserver, documentFrameObserver].compactMap { $0 }
        let box = DeinitCleanupBox(
            timer: timer,
            displayLink: displayLink,
            manualScrollerHideTimer: manualScrollerHideTimer,
            revealWorkItem: initialPlacementRevealWorkItem,
            observers: observers,
            scrollWheelMonitor: scrollWheelMonitor
        )
        if Thread.isMainThread {
            box.cleanupOnMain()
        } else {
            DispatchQueue.main.async {
                box.cleanupOnMain()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            stop()
            scrollGate?.resetImmediately()
            cachedWheelYieldsToInnerScroll = false
            manualScrollerHideTimer?.invalidate()
            manualScrollerHideTimer = nil
            initialPlacementRevealWorkItem?.cancel()
            initialPlacementRevealWorkItem = nil
            removeScrollWheelMonitor()
            syncPinnedFooterMaskInScrollView()
        } else if scrollView != nil {
            installScrollWheelMonitorIfNeeded()
            syncPinnedFooterMaskInScrollView()
        }
    }

    private func installScrollWheelMonitorIfNeeded() {
        guard !isPaused, scrollView != nil, scrollWheelMonitor == nil else { return }
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }
    }

    private func removeScrollWheelMonitor() {
        if let monitor = scrollWheelMonitor {
            NSEvent.removeMonitor(monitor)
            scrollWheelMonitor = nil
        }
        ggKeyState.reset()
    }

    /// Arms a silent, non-animated initial placement for `threadID`. Applied immediately on `NSScrollView` attach
    /// and kept pinned through initial layout reflow without showing a top-to-bottom flash.
    func armInitialPlacement(
        _ placement: TimelineInitialScrollPlacement,
        for threadID: UUID,
        settleDuration: CFTimeInterval = 0.48
    ) {
        stop()
        synchronousFollowDeadline = 0
        postJumpBottomSettleDeadline = 0
        initialPlacement = placement
        initialPlacementThreadID = threadID
        initialPlacementSettleDeadline = CACurrentMediaTime() + settleDuration
        if let scrollView {
            applyInitialPlacement(in: scrollView, allowHide: true)
        }
    }

    /// Ends the initial placement settle window and ensures the document view is visible.
    func clearInitialPlacement(for threadID: UUID? = nil) {
        guard threadID == nil || initialPlacementThreadID == threadID else { return }
        initialPlacement = nil
        initialPlacementThreadID = nil
        initialPlacementSettleDeadline = 0
        revealDocumentIfHidden()
    }

    /// Re-applies an armed initial placement once the viewport obtains a non-zero height.
    func reapplyInitialPlacementIfNeeded() {
        guard let scrollView,
              initialPlacement != nil,
              CACurrentMediaTime() < initialPlacementSettleDeadline else { return }
        applyInitialPlacement(in: scrollView, allowHide: false)
    }

    private func revealDocumentIfHidden() {
        initialPlacementRevealWorkItem?.cancel()
        initialPlacementRevealWorkItem = nil
        guard isDocumentHiddenForInitialPlacement else { return }
        isDocumentHiddenForInitialPlacement = false
        let docView = scrollView?.documentView ?? observedDocumentView
        if let docView, docView.alphaValue < 0.999 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            docView.alphaValue = 1.0
            CATransaction.commit()
        }
    }

    private func applyInitialPlacement(in scrollView: NSScrollView, allowHide: Bool) {
        guard let placement = initialPlacement,
              !isUserLiveScrolling,
              !hasRecentUserScrollInput,
              let docView = scrollView.documentView else {
            revealDocumentIfHidden()
            return
        }

        let alreadyPositioned: Bool = {
            guard docView.bounds.height > 1 else { return false }
            switch placement {
            case .bottom:
                return isAtBottom
            case .topOffset(let y):
                guard let currentY = Self.topOffsetY(of: scrollView) else { return false }
                return abs(currentY - max(0, y)) <= 1.0
            }
        }()

        if alreadyPositioned {
            revealDocumentIfHidden()
            return
        }

        if allowHide && !isDocumentHiddenForInitialPlacement {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            docView.alphaValue = 0.0
            CATransaction.commit()
            isDocumentHiddenForInitialPlacement = true
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch placement {
        case .bottom:
            snapToBottomWithoutLayoutSubtree(in: scrollView, documentView: docView)
        case .topOffset(let offsetY):
            scrollToTopOffsetWithoutLayoutSubtree(offsetY, in: scrollView, documentView: docView)
        }
        CATransaction.commit()

        let expectedThreadID = initialPlacementThreadID
        initialPlacementRevealWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let expectedThreadID, self.initialPlacementThreadID == expectedThreadID,
                   let sv = self.scrollView, let dv = sv.documentView,
                   let activePlacement = self.initialPlacement,
                   !self.isUserLiveScrolling, !self.hasRecentUserScrollInput {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    switch activePlacement {
                    case .bottom:
                        self.snapToBottomWithoutLayoutSubtree(in: sv, documentView: dv)
                    case .topOffset(let offsetY):
                        self.scrollToTopOffsetWithoutLayoutSubtree(offsetY, in: sv, documentView: dv)
                    }
                    CATransaction.commit()
                }
                self.revealDocumentIfHidden()
            }
        }
        initialPlacementRevealWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.018, execute: fallback)
    }

    private func performProgrammaticClipScroll(_ block: () -> Void) {
        let wasApplying = isApplyingProgrammaticScroll
        isApplyingProgrammaticScroll = true
        defer { isApplyingProgrammaticScroll = wasApplying }
        block()
    }

    private func snapToBottomWithoutLayoutSubtree(in scrollView: NSScrollView, documentView docView: NSView) {
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        let clipView = scrollView.contentView
        if abs(clipView.bounds.origin.y - targetY) > 0.25 {
            performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
        }
        syncScrollerVisibility()
    }

    private func originY(forTopOffset offsetY: CGFloat, in scrollView: NSScrollView, documentView docView: NSView) -> CGFloat {
        let clipView = scrollView.contentView
        let docBounds = docView.bounds
        let clipHeight = clipView.bounds.height
        let minValidY = docView.isFlipped ? (docBounds.minY - clipView.contentInsets.top) : (docBounds.minY - clipView.contentInsets.bottom)
        let maxValidY = max(
            minValidY,
            docView.isFlipped
                ? (docBounds.maxY + clipView.contentInsets.bottom - clipHeight)
                : (docBounds.maxY + clipView.contentInsets.top - clipHeight)
        )
        let desiredOriginY: CGFloat
        if docView.isFlipped {
            desiredOriginY = (docBounds.minY - clipView.contentInsets.top) + max(0, offsetY)
        } else {
            let topOriginY = docBounds.maxY + clipView.contentInsets.top - clipHeight
            desiredOriginY = topOriginY - max(0, offsetY)
        }
        return min(max(desiredOriginY, minValidY), maxValidY)
    }

    private func scrollToTopOffsetWithoutLayoutSubtree(_ offsetY: CGFloat, in scrollView: NSScrollView, documentView docView: NSView) {
        let clipView = scrollView.contentView
        let clampedY = originY(forTopOffset: offsetY, in: scrollView, documentView: docView)
        if abs(clipView.bounds.origin.y - clampedY) > 0.25 {
            performImmediateClipScroll(toY: clampedY, in: scrollView, clipView: clipView)
        }
        syncScrollerVisibility()
    }

    /// Cheap variant for high-frequency callers (probe layout / resize): only does work when the target changes.
    func attachIfNeeded(to candidate: NSScrollView) {
        guard candidate !== scrollView else { return }
        attach(to: candidate)
    }

    func attach(to candidate: NSScrollView?) {
        guard let candidate else { return }
        if candidate === scrollView {
            attachClipObserverIfNeeded(on: candidate)
            attachDocumentObserverIfNeeded(on: candidate)
            if initialPlacement != nil, CACurrentMediaTime() < initialPlacementSettleDeadline {
                applyInitialPlacement(in: candidate, allowHide: false)
            }
            syncScrollerVisibility()
            syncPinnedFooterMaskInScrollView()
            clampToBoundsIfOvershot()
            return
        }
        let preservedPlacement = initialPlacement
        let preservedThreadID = initialPlacementThreadID
        let preservedDeadline = initialPlacementSettleDeadline
        let preservedDetached = isUserDetachedFromBottom
        let preservedMaskActive = pinnedFooterMaskActive
        let preservedMaskEligible = pinnedFooterMaskGroupEligible
        let preservedMaskCutoff = pinnedFooterCutoffFromBottom
        detach()
        initialPlacement = preservedPlacement
        initialPlacementThreadID = preservedThreadID
        initialPlacementSettleDeadline = preservedDeadline
        isUserDetachedFromBottom = preservedDetached
        pinnedFooterMaskActive = preservedMaskActive
        pinnedFooterMaskGroupEligible = preservedMaskEligible
        pinnedFooterCutoffFromBottom = preservedMaskCutoff
        scrollView = candidate
        applyScrollerInsets()
        syncScrollerVisibility()
        syncPinnedFooterMaskInScrollView()
        attachClipObserverIfNeeded(on: candidate)
        attachDocumentObserverIfNeeded(on: candidate)
        if initialPlacement != nil {
            applyInitialPlacement(in: candidate, allowHide: true)
        }
        liveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: candidate,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
                self?.clearInitialPlacement()
                self?.beginUserLiveScroll()
            }
        }
        endLiveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: candidate,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endUserLiveScroll()
            }
        }
        installScrollWheelMonitorIfNeeded()
        emitScrollMetricsIfPossible()
    }

    private func attachClipObserverIfNeeded(on scrollView: NSScrollView) {
        let clipView = scrollView.contentView
        guard clipView !== observedClipView else { return }
        if let obs = clipBoundsObserver {
            NotificationCenter.default.removeObserver(obs)
            clipBoundsObserver = nil
        }
        observedClipView = clipView
        clipView.postsBoundsChangedNotifications = true
        lastObservedOffsetYForGesture = Self.topOffsetY(of: scrollView) ?? 0
        lastObservedDocHeightForGesture = scrollView.documentView?.bounds.height ?? 0
        lastObservedDistFromBottomForGesture = scrollView.documentView.map {
            currentDistanceFromBottom(in: scrollView, documentView: $0)
        } ?? 0
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleClipBoundsChanged()
            }
        }
    }

    var distanceFromBottom: CGFloat? {
        guard let scrollView, let docView = scrollView.documentView else { return nil }
        return currentDistanceFromBottom(in: scrollView, documentView: docView)
    }

    private func currentDistanceFromBottom(in scrollView: NSScrollView, documentView docView: NSView) -> CGFloat {
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        let currentY = scrollView.contentView.bounds.origin.y
        return docView.isFlipped ? (targetY - currentY) : (currentY - targetY)
    }

    func currentDistanceFromBottom() -> CGFloat? {
        guard let scrollView, let docView = scrollView.documentView else { return nil }
        return currentDistanceFromBottom(in: scrollView, documentView: docView)
    }

    private func currentUserScrollDirection() -> TimelineUserScrollDirection {
        if lastUserWheelDirectionY > 0 { return .up }
        if lastUserWheelDirectionY < 0 { return .down }
        return .none
    }

    private func handleClipBoundsChanged() {
        guard !isPaused, let scrollView, let docView = scrollView.documentView else { return }
        let currentOffsetY = Self.topOffsetY(of: scrollView) ?? 0
        let distFromBottom = currentDistanceFromBottom(in: scrollView, documentView: docView)
        if isProgrammaticScrollAdjustment {
            lastObservedOffsetYForGesture = currentOffsetY
            lastObservedDocHeightForGesture = docView.bounds.height
            lastObservedDistFromBottomForGesture = distFromBottom
            return
        }
        let currentDocHeight = docView.bounds.height
        let docHeightShrank = lastObservedDocHeightForGesture > 1 && currentDocHeight < lastObservedDocHeightForGesture - 1.0

        // Guard against spurious non-user scroll jumps (e.g. SwiftUI HostingScrollView / LazyVStack layout pass
        // resetting clip origin upward while attached to the bottom). Never let a non-user layout update pull
        // the viewport up into earlier history.
        if !isApplyingProgrammaticScroll,
           !isUserDetachedFromBottom,
           !isDraggingScrollerKnob,
           !isUserLiveScrolling,
           !hasRecentUserScrollInput,
           !isProgrammaticTimelineJumpActive,
           initialPlacement == nil,
           currentOffsetY < lastObservedOffsetYForGesture - 2.0,
           distFromBottom > 4.0 {
            let clipView = scrollView.contentView
            let targetY: CGFloat? = {
                if isAnimationTimerActive, springTarget.isBottom, let expectedY = lastAppliedY {
                    let bottomY = bottomOriginY(for: scrollView, documentView: docView)
                    return docView.isFlipped ? min(expectedY, bottomY) : max(expectedY, bottomY)
                }
                if lastObservedDistFromBottomForGesture <= 4.0 {
                    return bottomOriginY(for: scrollView, documentView: docView)
                }
                return nil
            }()
            if let targetY, abs(clipView.bounds.origin.y - targetY) > 0.5 {
                performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
                let restoredOffsetY = Self.topOffsetY(of: scrollView) ?? currentOffsetY
                let restoredDist = currentDistanceFromBottom(in: scrollView, documentView: docView)
                lastObservedOffsetYForGesture = restoredOffsetY
                lastObservedDocHeightForGesture = currentDocHeight
                lastObservedDistFromBottomForGesture = restoredDist
                if pinnedFooterMaskGroupEligible, pinnedFooterMaskLayer?.frame.size != scrollView.bounds.size {
                    syncPinnedFooterMaskInScrollView()
                }
                emitScrollMetricsIfPossible()
                return
            }
        }

        let followAction = AgentTimelineScrollView.resolveClipBoundsFollowAction(
            isProgrammaticAdjustment: isProgrammaticScrollAdjustment,
            isApplyingProgrammaticScroll: isApplyingProgrammaticScroll,
            isUserDetachedFromBottom: isUserDetachedFromBottom,
            isDraggingScrollerKnob: isDraggingScrollerKnob,
            isUserLiveScrolling: isUserLiveScrolling,
            hasRecentUserScrollInput: hasRecentUserScrollInput,
            userWheelDirection: currentUserScrollDirection(),
            distanceFromBottom: distFromBottom,
            previousOffsetY: lastObservedOffsetYForGesture,
            currentOffsetY: currentOffsetY,
            docHeightShrank: docHeightShrank
        )
        switch followAction {
        case .unchanged:
            break
        case .detachFromBottom:
            stop()
            clearInitialPlacement()
            synchronousFollowDeadline = 0
            postJumpBottomSettleDeadline = 0
            setUserDetachedFromBottom(true, notify: true)
        case .reattachToBottom:
            reattachAtBottomFromUserScroll()
        }
        if isUserDetachedFromBottom && isAnimationTimerActive && springTarget.isBottom {
            stop()
        }
        lastObservedOffsetYForGesture = currentOffsetY
        lastObservedDocHeightForGesture = currentDocHeight
        lastObservedDistFromBottomForGesture = distFromBottom
        if pinnedFooterMaskGroupEligible, pinnedFooterMaskLayer?.frame.size != scrollView.bounds.size {
            syncPinnedFooterMaskInScrollView()
        }
        emitScrollMetricsIfPossible()
    }

    private func emitScrollMetricsIfPossible() {
        guard !isPaused, let scrollView, let docView = scrollView.documentView else { return }
        let clipBounds = scrollView.contentView.bounds
        let docBounds = docView.bounds
        guard clipBounds.height > 1 else { return }
        let offsetY = Self.topOffsetY(of: scrollView) ?? 0
        let dist = currentDistanceFromBottom(in: scrollView, documentView: docView)
        onScrollMetricsChanged?(ScrollMetrics(
            contentOffsetY: offsetY,
            contentHeight: docBounds.height,
            contentWidth: docBounds.width,
            viewportHeight: clipBounds.height,
            distanceFromBottom: dist
        ))
    }

    private func attachDocumentObserverIfNeeded(on scrollView: NSScrollView) {
        let docView = scrollView.documentView
        guard docView !== observedDocumentView else { return }
        if let obs = documentFrameObserver {
            NotificationCenter.default.removeObserver(obs)
            documentFrameObserver = nil
        }
        observedDocumentView = docView
        guard let docView else {
            lastObservedDocumentHeight = nil
            wasContentFullBeforeResize = false
            return
        }
        lastObservedDocumentHeight = docView.bounds.height
        lastObservedDocHeightForFrame = docView.bounds.height
        wasContentFullBeforeResize = AgentTimelineScrollView.hasContentFilledViewport(
            contentHeight: docView.bounds.height,
            viewportHeight: scrollView.contentView.bounds.height
        )
        docView.postsFrameChangedNotifications = true
        documentFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: docView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDocumentFrameChanged()
            }
        }
    }

    private func handleDocumentFrameChanged() {
        let now = CACurrentMediaTime()
        let currentDocHeight = scrollView?.documentView?.bounds.height
        let previousDocHeight = lastObservedDocumentHeight
        if let currentDocHeight {
            lastObservedDocumentHeight = currentDocHeight
            lastObservedDocHeightForFrame = currentDocHeight
        }
        if isSuppressingDocumentResizeScrollAction {
            if let scrollView, let docView = scrollView.documentView {
                wasContentFullBeforeResize = AgentTimelineScrollView.hasContentFilledViewport(
                    contentHeight: docView.bounds.height,
                    viewportHeight: scrollView.contentView.bounds.height
                )
            }
            return
        }
        let docHeightDelta: CGFloat = {
            guard let currentDocHeight, let previousDocHeight else { return 0 }
            return currentDocHeight - previousDocHeight
        }()
        if let baselineHeight = pendingTopExpansionBaselineHeight {
            if now <= pendingTopExpansionDeadline, let scrollView, let docView = scrollView.documentView {
                let newHeight = docView.bounds.height
                let delta = newHeight - baselineHeight
                if abs(delta) > 0.5 {
                    let clipView = scrollView.contentView
                    let origin = clipView.bounds.origin
                    isProgrammaticScrollAdjustment = true
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    performProgrammaticClipScroll {
                        if docView.isFlipped {
                            clipView.setBoundsOrigin(NSPoint(x: origin.x, y: max(0, origin.y + delta)))
                        }
                        scrollView.reflectScrolledClipView(clipView)
                    }
                    CATransaction.commit()
                    isProgrammaticScrollAdjustment = false
                    pendingTopExpansionBaselineHeight = newHeight
                    lastObservedOffsetYForGesture = Self.topOffsetY(of: scrollView) ?? 0
                    lastObservedDistFromBottomForGesture = currentDistanceFromBottom(in: scrollView, documentView: docView)
                }
            } else {
                pendingTopExpansionBaselineHeight = nil
                pendingTopExpansionDeadline = 0
            }
        }

        let isContentFull: Bool = {
            guard let scrollView, let docView = scrollView.documentView else { return false }
            return AgentTimelineScrollView.hasContentFilledViewport(
                contentHeight: docView.bounds.height,
                viewportHeight: scrollView.contentView.bounds.height
            )
        }()
        let previousContentFull = wasContentFullBeforeResize
        wasContentFullBeforeResize = isContentFull
        let crossedFullThreshold = (previousDocHeight != nil) && !previousContentFull && isContentFull

        if isUserDetachedFromBottom || isDraggingScrollerKnob {
            if initialPlacement != nil || isDocumentHiddenForInitialPlacement {
                clearInitialPlacement()
            }
            let detachedAction = AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: isUserDetachedFromBottom,
                isDraggingScrollerKnob: isDraggingScrollerKnob,
                isUserLiveScrolling: isUserLiveScrolling,
                isContentFull: isContentFull,
                crossedFullThreshold: false,
                docHeightDelta: docHeightDelta,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: isAnimationTimerActive
            )
            if detachedAction == .clampIfOvershot {
                clampToBoundsIfOvershot()
            }
            emitScrollMetricsIfPossible()
            return
        }
        if let placement = initialPlacement {
            if now < initialPlacementSettleDeadline, let scrollView, let docView = scrollView.documentView {
                isProgrammaticScrollAdjustment = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                switch placement {
                case .bottom:
                    snapToBottomWithoutLayoutSubtree(in: scrollView, documentView: docView)
                case .topOffset(let offsetY):
                    scrollToTopOffsetWithoutLayoutSubtree(offsetY, in: scrollView, documentView: docView)
                }
                CATransaction.commit()
                isProgrammaticScrollAdjustment = false
                if isDocumentHiddenForInitialPlacement, docView.bounds.height > 1 {
                    let readyToReveal: Bool = switch placement {
                    case .bottom:
                        isAtBottom
                    case .topOffset(let offsetY):
                        (Self.topOffsetY(of: scrollView).map { abs($0 - max(0, offsetY)) <= 2.0 } ?? false) || isAtBottom
                    }
                    if readyToReveal {
                        revealDocumentIfHidden()
                    }
                }
                emitScrollMetricsIfPossible()
                return
            } else {
                clearInitialPlacement()
            }
        }

        if previousContentFull != isContentFull {
            onContentFilledViewportChanged?(isContentFull)
        }

        // While a fixed-duration eased scroll-to-bottom or programmatic jump preparation is active,
        // avoid premature downward clamping/chase interrupts before the jump glide commits.
        if isEasedScrollActive || (isProgrammaticTimelineJumpActive && docHeightDelta < -0.25) {
            emitScrollMetricsIfPossible()
            return
        }

        let isSynchronousFollowActive = now < synchronousFollowDeadline
        let isPostJumpSettleActive = now < postJumpBottomSettleDeadline && !hasRecentUserScrollInput && springTarget.isBottom
        let isStreamingChase = isAutoChaseBottomOnResizeEnabled || isPostStreamGraceActive
        let pendingBottomGap: CGFloat = {
            guard let scrollView, let docView = scrollView.documentView else { return 0 }
            return max(0, currentDistanceFromBottom(in: scrollView, documentView: docView))
        }()
        let minLineThreshold: CGFloat = isStreamingChase ? 1.5 : 8.0
        let effectiveDocHeightDelta = (docHeightDelta > 0 && pendingBottomGap >= minLineThreshold)
            ? max(docHeightDelta, pendingBottomGap)
            : docHeightDelta
        let action = AgentTimelineScrollView.resolveDocumentResizeScrollAction(
            isUserDetachedFromBottom: isUserDetachedFromBottom,
            isDraggingScrollerKnob: isDraggingScrollerKnob,
            isUserLiveScrolling: isUserLiveScrolling,
            isContentFull: isContentFull,
            crossedFullThreshold: crossedFullThreshold,
            docHeightDelta: effectiveDocHeightDelta,
            isSynchronousFollowActive: isSynchronousFollowActive || (isPostJumpSettleActive && !isAnimationTimerActive),
            isContinuousBottomPinEnabled: isContinuousBottomPinEnabled,
            isAutoChaseBottomOnResizeEnabled: isStreamingChase,
            hasPinnedOverlayActive: hasPinnedOverlayActive,
            isChaseTimerActive: isAnimationTimerActive,
            minChaseLineDelta: minLineThreshold,
            allowSmoothSmallContractionChase: isStreamingChase
        )
        switch action {
        case .none:
            break
        case .clampIfOvershot:
            clampToBoundsIfOvershot()
        case .pinToBottomImmediately:
            pinToBottomImmediately()
        case .chaseBottomCriticallyDamped:
            _ = chaseBottom(omega: TimelineScrollPhysics.streamingFollowOmega)
        }
        emitScrollMetricsIfPossible()
    }

    /// Glues the viewport to the live bottom for `duration` so freshly appended content pushes older content up
    /// in the same layout pass instead of first appearing below the fold and then springing into view.
    /// Callers must only arm this when the viewport was already resting at (or within a hair of) the bottom.
    @discardableResult
    func beginSynchronousBottomFollow(duration: CFTimeInterval = 0.9) -> Bool {
        guard scrollView != nil, !isUserDetachedFromBottom, !isUserLiveScrolling, !isDraggingScrollerKnob, !hasRecentUserScrollInput else { return false }
        synchronousFollowDeadline = CACurrentMediaTime() + duration
        pinToBottomImmediately()
        return true
    }

    private func applyScrollerInsets() {
        guard let scrollView else { return }
        let inset = max(0, scrollerBottomInset)
        if abs(scrollView.scrollerInsets.bottom - inset) > 0.5 {
            var insets = scrollView.scrollerInsets
            insets.bottom = inset
            scrollView.scrollerInsets = insets
            if isManualScrollerVisible || scrollView.hasVerticalScroller {
                scrollView.tile()
            }
        }
    }

    /// A freshly enabled scroller has an empty frame and a zero knob proportion until the next layout/scroll pass,
    /// so flashing it shows nothing. Tile and sync the knob right away so the first manual scroll already reveals it.
    private func layoutScrollerIfNeeded(in scrollView: NSScrollView) {
        guard let vScroller = scrollView.verticalScroller else { return }
        if vScroller.frame.isEmpty {
            scrollView.tile()
        }
        if vScroller.knobProportion <= 0.0001 {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    func detach() {
        stop()
        scrollGate?.resetImmediately()
        cachedWheelYieldsToInnerScroll = false
        clearInitialPlacement()
        isContinuousBottomPinEnabled = false
        isAutoChaseBottomOnResizeEnabled = false
        lastAppliedMaskMode = 0
        lastAppliedMaskBounds = .zero
        lastAppliedMaskCutoff = -1
        lastAppliedMaskTopDown = nil
        synchronousFollowDeadline = 0
        postJumpBottomSettleDeadline = 0
        springTarget = .bottom
        pendingTopExpansionBaselineHeight = nil
        pendingTopExpansionDeadline = 0
        manualScrollerHideTimer?.invalidate()
        manualScrollerHideTimer = nil
        isUserLiveScrolling = false
        isDraggingScrollerKnob = false
        knobDragStartOffsetY = 0
        knobDragWasDetached = false
        isManualScrollerVisible = false
        isApplyingProgrammaticScroll = false
        isFastJumpToBottom = false
        lastObservedDocHeightForGesture = 0
        lastObservedDistFromBottomForGesture = 0
        lastObservedDocHeightForFrame = 0
        if let obs = liveScrollObserver {
            NotificationCenter.default.removeObserver(obs)
            liveScrollObserver = nil
        }
        if let obs = endLiveScrollObserver {
            NotificationCenter.default.removeObserver(obs)
            endLiveScrollObserver = nil
        }
        if let obs = clipBoundsObserver {
            NotificationCenter.default.removeObserver(obs)
            clipBoundsObserver = nil
        }
        observedClipView = nil
        if let obs = documentFrameObserver {
            NotificationCenter.default.removeObserver(obs)
            documentFrameObserver = nil
        }
        observedDocumentView = nil
        lastObservedDocumentHeight = nil
        wasContentFullBeforeResize = false
        hasPinnedOverlayActive = false
        isProgrammaticScrollAdjustment = false
        isSuppressingDocumentResizeScrollAction = false
        if let monitor = scrollWheelMonitor {
            NSEvent.removeMonitor(monitor)
            scrollWheelMonitor = nil
        }
        if scrollView?.layer?.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView?.layer?.mask = nil
            CATransaction.commit()
        }
        pinnedFooterMaskLayer = nil
        scrollView = nil
    }

    func detach(ifOwnedBy candidate: NSScrollView?) {
        guard let candidate, candidate === scrollView else { return }
        detach()
    }

    /// Ensures overlay scrollbar stays hidden unless the user is actively scrolling manually,
    /// keeping `hasVerticalScroller = true` permanently in `.overlay` mode so starting manual scroll
    /// never triggers a synchronous `scrollView.tile()` + `HostingScrollView` layout hitch on frame 1.
    func syncScrollerVisibility() {
        guard let scrollView else { return }
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        if !scrollView.hasVerticalScroller {
            scrollView.hasVerticalScroller = true
            layoutScrollerIfNeeded(in: scrollView)
        }
        applyScrollerInsets()
        if let vScroller = scrollView.verticalScroller {
            if isManualScrollerVisible {
                if vScroller.isHidden { vScroller.isHidden = false }
                if vScroller.alphaValue < 0.99 { vScroller.alphaValue = 1.0 }
            } else if isUserDetachedFromBottom {
                // Keep the overlay track hit-testable while detached so the user can grab the scrollbar anytime.
                if vScroller.isHidden { vScroller.isHidden = false }
                if vScroller.alphaValue > 0.001 { vScroller.alphaValue = 0.0 }
            } else {
                if vScroller.alphaValue > 0.001 { vScroller.alphaValue = 0.0 }
                if !vScroller.isHidden { vScroller.isHidden = true }
            }
        }
    }

    /// Returns `true` only when `hit` belongs to an overlay outside `outerScrollView`, or when an inner vertical
    /// scroll view inside `outerScrollView` actually has scrollable content and has not yet hit its boundary in
    /// `rawDeltaY`'s direction (so AppKit will not bubble the wheel event up to `outerScrollView`).
    private func shouldYieldWheelEventToHitView(
        _ hit: NSView?,
        rawDeltaY: CGFloat,
        scrollingDeltaX: CGFloat,
        in outerScrollView: NSScrollView
    ) -> Bool {
        if let hit, !hit.isDescendant(of: outerScrollView) {
            return hit.enclosingScrollView != nil
        }
        if abs(scrollingDeltaX) > abs(rawDeltaY) * 1.2 {
            return false
        }
        var cursor = hit?.enclosingScrollView
        while let inner = cursor, inner !== outerScrollView, inner.isDescendant(of: outerScrollView) {
            let isHorizontalOnly = inner.hasHorizontalScroller && !inner.hasVerticalScroller
            let innerDocHeight = inner.documentView?.bounds.height ?? 0
            let innerClipHeight = inner.contentView.bounds.height
            if !isHorizontalOnly, innerDocHeight > innerClipHeight + 4.0 {
                if rawDeltaY > 0.01 {
                    if (Self.topOffsetY(of: inner) ?? 0) > 1.0 {
                        return true
                    }
                } else if rawDeltaY < -0.01, let innerDoc = inner.documentView {
                    if currentDistanceFromBottom(in: inner, documentView: innerDoc) > 0.5 {
                        return true
                    }
                } else if (Self.topOffsetY(of: inner) ?? 0) > 1.0 {
                    return true
                }
            }
            cursor = inner.superview?.enclosingScrollView
        }
        return false
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        if event.type == .leftMouseUp, isDraggingScrollerKnob {
            isDraggingScrollerKnob = false
            scrollGate?.endContinuousScroll(token: "knobDrag")
            if let scrollView, let docView = scrollView.documentView {
                let dist = currentDistanceFromBottom(in: scrollView, documentView: docView)
                let endOffsetY = Self.topOffsetY(of: scrollView) ?? knobDragStartOffsetY
                switch AgentTimelineScrollView.resolveKnobReleaseAction(
                    distanceFromBottom: dist,
                    wasDetachedBeforeDrag: knobDragWasDetached,
                    startOffsetY: knobDragStartOffsetY,
                    endOffsetY: endOffsetY
                ) {
                case .reattachAtBottom:
                    reattachAtBottomFromUserScroll()
                case .detachFromBottom:
                    lastUserScrollInputAt = CACurrentMediaTime()
                    setUserDetachedFromBottom(true, notify: true)
                }
            } else {
                lastUserScrollInputAt = CACurrentMediaTime()
            }
            scheduleHideManualScroller(after: 0.85)
            return event
        }
        guard let scrollView, !scrollView.isHiddenOrHasHiddenAncestor, let window = scrollView.window, event.window === window else {
            return event
        }
        if event.type == .scrollWheel {
            let pt = scrollView.convert(event.locationInWindow, from: nil)
            let rawDeltaY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
            let rawDeltaX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
            let isTouchGestureStart = (event.phase == .mayBegin || event.phase == .began)
            if (scrollView.bounds.contains(pt) || isUserLiveScrolling), (isTouchGestureStart || abs(rawDeltaY) > 0.005) {
                let now = CACurrentMediaTime()
                let loc = event.locationInWindow
                let pointerMovedFar = hypot(loc.x - lastWheelHitTestLocation.x, loc.y - lastWheelHitTestLocation.y) > 6.0
                let shouldProbeHitTest = isTouchGestureStart
                    || (now - lastWheelHitTestAt) > 0.14
                    || pointerMovedFar
                if shouldProbeHitTest {
                    let hit = window.contentView?.hitTest(loc)
                    cachedWheelYieldsToInnerScroll = shouldYieldWheelEventToHitView(
                        hit,
                        rawDeltaY: rawDeltaY,
                        scrollingDeltaX: rawDeltaX,
                        in: scrollView
                    )
                    lastWheelHitTestLocation = loc
                    lastWheelHitTestAt = now
                }
                let isWheelGestureComplete = (event.momentumPhase == .ended || event.momentumPhase == .cancelled)
                    || ((event.phase == .ended || event.phase == .cancelled) && event.momentumPhase == [])
                if cachedWheelYieldsToInnerScroll {
                    if isWheelGestureComplete {
                        cachedWheelYieldsToInnerScroll = false
                    }
                    return event
                }
                if !isTouchGestureStart && abs(rawDeltaX) > abs(rawDeltaY) * 1.2 {
                    return event
                }
                let isDirectUserInput = (event.momentumPhase == [])
                if isProgrammaticTimelineJumpActive && (!isDirectUserInput || abs(rawDeltaY) <= 0.005) {
                    // Residual trackpad momentum or zero-delta touch rest must not abort a user-clicked timeline jump.
                    return event
                }
                if abs(rawDeltaY) > 0.005 || event.phase == .began {
                    scrollGate?.noteScrollImpulse()
                }
                if isWheelGestureComplete {
                    cachedWheelYieldsToInnerScroll = false
                }
                synchronousFollowDeadline = 0
                postJumpBottomSettleDeadline = 0
                clearInitialPlacement()
                stop()
                let isScrollingUp = event.hasPreciseScrollingDeltas ? (event.scrollingDeltaY > 0.005) : (event.deltaY > 0.005)
                let isScrollingDown = event.hasPreciseScrollingDeltas ? (event.scrollingDeltaY < -0.005) : (event.deltaY < -0.005)
                if isScrollingUp, (isDirectUserInput || !isUserDetachedFromBottom) {
                    // Ignore upward delta only if currently overscrolled past the bottom rubber-band wall (`dist < -0.5`).
                    let isPastBottomWall: Bool = {
                        guard let docView = scrollView.documentView else { return false }
                        return currentDistanceFromBottom(in: scrollView, documentView: docView) < -0.5
                    }()
                    if !isPastBottomWall {
                        lastUserScrollInputAt = CACurrentMediaTime()
                        lastUserWheelDirectionY = 1
                        setUserDetachedFromBottom(true, notify: true)
                    }
                } else if isScrollingDown {
                    lastUserWheelDirectionY = -1
                    if let docView = scrollView.documentView,
                       currentDistanceFromBottom(in: scrollView, documentView: docView) <= 10.0 {
                        // Already at (or arriving into) the bottom while scrolling down — immediately re-arm live follow!
                        reattachAtBottomFromUserScroll()
                    } else if isDirectUserInput {
                        lastUserScrollInputAt = CACurrentMediaTime()
                    }
                } else if isTouchGestureStart {
                    lastUserScrollInputAt = CACurrentMediaTime()
                }
                if abs(rawDeltaY) > 0.005 || event.phase == .began {
                    revealManualScrollerTemporarily(scheduleAutoHide: !isUserLiveScrolling)
                }
            }
        } else if event.type == .leftMouseDown {
            ggKeyState.reset()
            if scrollView.hasVerticalScroller, let vScroller = scrollView.verticalScroller, vScroller.frame.width > 0 {
                let pt = vScroller.convert(event.locationInWindow, from: nil)
                if vScroller.bounds.contains(pt) {
                    isDraggingScrollerKnob = true
                    scrollGate?.beginContinuousScroll(token: "knobDrag")
                    knobDragStartOffsetY = Self.topOffsetY(of: scrollView) ?? 0
                    knobDragWasDetached = isUserDetachedFromBottom
                    lastUserScrollInputAt = CACurrentMediaTime()
                    synchronousFollowDeadline = 0
                    postJumpBottomSettleDeadline = 0
                    clearInitialPlacement()
                    stop()
                    revealManualScrollerTemporarily(scheduleAutoHide: false)
                }
            }
        } else if event.type == .keyDown {
            if AlmaScrollKeyboardSupport.canHandleScrollShortcut(
                for: scrollView,
                in: window,
                event: event,
                allowWhenNeutral: true
            ) {
                switch ggKeyState.handleKey(
                    charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags,
                    now: CACurrentMediaTime()
                ) {
                case .action(let action):
                    if onInterceptKeyboardAction?(action) == true {
                        return nil
                    }
                    performKeyboardPageScroll(action, in: scrollView)
                    return nil
                case .pendingGPrefix:
                    return nil
                case .none:
                    break
                }
            } else {
                ggKeyState.reset()
            }
            if let responder = window.firstResponder as? NSView,
               responder.isDescendant(of: scrollView),
               !(responder is NSTextView) {
                let keyCode = event.keyCode
                let isScrollUpKey = (keyCode == 115 || keyCode == 116 || keyCode == 126) // Home, PageUp, Up
                let isScrollDownKey = (keyCode == 119 || keyCode == 121 || keyCode == 125) // End, PageDown, Down
                if isScrollUpKey || isScrollDownKey {
                    synchronousFollowDeadline = 0
                    postJumpBottomSettleDeadline = 0
                    clearInitialPlacement()
                    stop()
                    lastUserScrollInputAt = CACurrentMediaTime()
                    if isScrollUpKey {
                        lastUserWheelDirectionY = 1
                        setUserDetachedFromBottom(true, notify: true)
                    } else {
                        lastUserWheelDirectionY = -1
                    }
                }
            }
        }
        return event
    }

    private func performKeyboardPageScroll(_ action: AlmaScrollKeyAction, in scrollView: NSScrollView) {
        onWillPerformJump?()
        guard let docView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let viewportHeight = clipView.bounds.height
        let currentTopOffset = Self.topOffsetY(of: scrollView) ?? 0
        let maxTopOffset = max(
            0,
            docView.bounds.height + clipView.contentInsets.top + clipView.contentInsets.bottom - viewportHeight
        )

        synchronousFollowDeadline = 0
        postJumpBottomSettleDeadline = 0
        clearInitialPlacement()
        scrollGate?.noteScrollImpulse()
        lastUserScrollInputAt = CACurrentMediaTime()
        revealManualScrollerTemporarily(scheduleAutoHide: true)

        switch action {
        case .jumpToTop:
            lastUserWheelDirectionY = 1
            onWillPerformKeyboardJump?(.jumpToTop)
            setUserDetachedFromBottom(true, notify: true)
            keyboardPageTargetTopOffsetY = 0
            let resolvedTopOffset = Self.topOffsetY(of: scrollView) ?? currentTopOffset
            let jumpGen = beginProgrammaticTimelineJump()
            let leadSpan = min(CGFloat(1350), max(CGFloat(720), viewportHeight * 1.45))
            if resolvedTopOffset > leadSpan {
                _ = teleportTopOffsetForTimelineJump(leadSpan, generation: jumpGen)
            }
            let glideStartOffset = Self.topOffsetY(of: scrollView) ?? resolvedTopOffset
            let jumpDuration = TimelineScrollPhysics.timelineJumpDuration(forDistance: glideStartOffset)
            let started = scrollToTopOffsetEased(
                0,
                duration: jumpDuration,
                programmaticGeneration: jumpGen,
                onSettled: { [weak self] in
                    self?.keyboardPageTargetTopOffsetY = nil
                    self?.finishProgrammaticTimelineJump(generation: jumpGen)
                }
            )
            if started == nil {
                keyboardPageTargetTopOffsetY = nil
                finishProgrammaticTimelineJump(generation: jumpGen)
            }
        case .jumpToBottom:
            lastUserWheelDirectionY = -1
            onWillPerformKeyboardJump?(.jumpToBottom)
            keyboardPageTargetTopOffsetY = nil
            setUserDetachedFromBottom(false, notify: true)
            let jumpGen = beginProgrammaticTimelineJump()
            let resolvedTopOffset = Self.topOffsetY(of: scrollView) ?? currentTopOffset
            let resolvedMaxTopOffset = max(
                0,
                docView.bounds.height + clipView.contentInsets.top + clipView.contentInsets.bottom - viewportHeight
            )
            let jumpDistance = max(0, resolvedMaxTopOffset - resolvedTopOffset)
            let leadSpan = min(CGFloat(1350), max(CGFloat(720), viewportHeight * 1.45))
            if jumpDistance > leadSpan {
                let prepOffset = max(resolvedTopOffset, resolvedMaxTopOffset - leadSpan)
                _ = teleportTopOffsetForTimelineJump(prepOffset, generation: jumpGen)
            }
            let postPrepDistance = max(0, resolvedMaxTopOffset - (Self.topOffsetY(of: scrollView) ?? resolvedTopOffset))
            let jumpDuration = TimelineScrollPhysics.easedScrollDuration(forDistance: postPrepDistance)
            let started = scrollToBottomEased(
                duration: jumpDuration,
                programmaticGeneration: jumpGen,
                onSettled: { [weak self] in
                    self?.finishProgrammaticTimelineJump(generation: jumpGen)
                    self?.reattachAtBottomFromUserScroll()
                }
            )
            if started == nil {
                finishProgrammaticTimelineJump(generation: jumpGen)
            }
        case .lineDown, .lineUp, .pageDown, .pageUp, .halfPageDown, .halfPageUp:
            let baseTopOffset = isEasedScrollActive ? (keyboardPageTargetTopOffsetY ?? currentTopOffset) : currentTopOffset
            let delta = AlmaScrollKeyboardSupport.pageDelta(for: action, viewportHeight: viewportHeight)
            let targetTopOffset = min(max(0, baseTopOffset + delta), maxTopOffset)
            if delta < 0 {
                lastUserWheelDirectionY = 1
                setUserDetachedFromBottom(true, notify: true)
            } else {
                lastUserWheelDirectionY = -1
            }
            keyboardPageTargetTopOffsetY = targetTopOffset
            let duration: CFTimeInterval = (action == .lineDown || action == .lineUp) ? 0.12 : 0.18

            scrollToTopOffsetEased(targetTopOffset, duration: duration, onSettled: { [weak self] in
                guard let self else { return }
                self.keyboardPageTargetTopOffsetY = nil
                if delta > 0,
                   let sv = self.scrollView,
                   let dv = sv.documentView,
                   self.currentDistanceFromBottom(in: sv, documentView: dv) <= 10.0 {
                    self.reattachAtBottomFromUserScroll()
                }
            })
        case .scrollLeft, .scrollRight:
            let deltaX = AlmaScrollKeyboardSupport.horizontalDelta(for: action)
            let curX = clipView.bounds.origin.x
            let maxX = max(0, docView.bounds.width + clipView.contentInsets.left + clipView.contentInsets.right - clipView.bounds.width)
            let targetX = min(max(0, curX + deltaX), maxX)
            if abs(targetX - curX) > 0.5 {
                var origin = clipView.bounds.origin
                origin.x = targetX
                clipView.setBoundsOrigin(origin)
                scrollView.reflectScrolledClipView(clipView)
            }
        case .nextTimelineNode, .previousTimelineNode:
            break
        }
    }

    private func beginUserLiveScroll() {
        isUserLiveScrolling = true
        scrollGate?.beginContinuousScroll(token: "liveScroll")
        lastUserScrollInputAt = CACurrentMediaTime()
        synchronousFollowDeadline = 0
        postJumpBottomSettleDeadline = 0
        manualScrollerHideTimer?.invalidate()
        manualScrollerHideTimer = nil
        revealManualScrollerTemporarily(scheduleAutoHide: false)
    }

    private func endUserLiveScroll() {
        isUserLiveScrolling = false
        scrollGate?.endContinuousScroll(token: "liveScroll")
        cachedWheelYieldsToInnerScroll = false
        if let scrollView, let docView = scrollView.documentView {
            let dist = currentDistanceFromBottom(in: scrollView, documentView: docView)
            switch AgentTimelineScrollView.resolveEndLiveScrollAction(
                isUserDetachedFromBottom: isUserDetachedFromBottom,
                distanceFromBottom: dist,
                userWheelDirection: currentUserScrollDirection()
            ) {
            case .reattachAtBottom:
                reattachAtBottomFromUserScroll()
            case .detachFromBottom:
                lastUserScrollInputAt = CACurrentMediaTime()
                setUserDetachedFromBottom(true, notify: true)
            case .chaseBottom:
                lastUserScrollInputAt = 0
                _ = chaseBottom(omega: TimelineScrollPhysics.almaFollowOmega)
            case .keepDetached, .keepAttachedAtRest:
                lastUserScrollInputAt = CACurrentMediaTime()
            }
        } else {
            lastUserScrollInputAt = CACurrentMediaTime()
        }
        scheduleHideManualScroller(after: 0.85)
    }

    private func revealManualScrollerTemporarily(scheduleAutoHide: Bool) {
        guard let scrollView else { return }
        let now = CACurrentMediaTime()
        if !isManualScrollerVisible {
            isManualScrollerVisible = true
            syncScrollerVisibility()
        }
        if now - lastScrollerFlashAt > 0.35 {
            lastScrollerFlashAt = now
            scrollView.flashScrollers()
        }
        if scheduleAutoHide {
            scheduleHideManualScroller(after: 0.85)
        } else if manualScrollerHideTimer != nil {
            manualScrollerHideTimer?.invalidate()
            manualScrollerHideTimer = nil
        }
    }

    private func scheduleHideManualScroller(after delay: TimeInterval) {
        if let existing = manualScrollerHideTimer, existing.isValid {
            existing.fireDate = Date(timeIntervalSinceNow: delay)
            return
        }
        manualScrollerHideTimer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isUserLiveScrolling else { return }
                self.hideManualScroller()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        manualScrollerHideTimer = t
    }

    func hideManualScroller() {
        manualScrollerHideTimer?.invalidate()
        manualScrollerHideTimer = nil
        isManualScrollerVisible = false
        syncScrollerVisibility()
    }

    private func resetAnimationTimerState() {
        let hadActiveTimer = isAnimationTimerActive
        timer?.invalidate()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        if hadActiveTimer {
            scrollGate?.endContinuousScroll(token: "animation")
        }
        velocity = 0
        lastAppliedY = nil
        lastEasedStepDelta = 0
        isEasedScrollActive = false
        easedStartY = 0
        easedStartTime = 0
        easedElapsedTime = 0
        easedPrevProgress = 0
        easedLastTargetY = nil
        onSettled = nil
        isFastJumpToBottom = false
        springTarget = .bottom
    }

    @discardableResult
    func beginProgrammaticTimelineJump() -> UInt64 {
        resetAnimationTimerState()
        programmaticJumpGeneration &+= 1
        isProgrammaticTimelineJumpActive = true
        pendingTopExpansionBaselineHeight = nil
        pendingTopExpansionDeadline = 0
        lastUserScrollInputAt = 0
        lastUserWheelDirectionY = 0
        synchronousFollowDeadline = 0
        postJumpBottomSettleDeadline = 0
        return programmaticJumpGeneration
    }

    func isProgrammaticTimelineJumpValid(_ generation: UInt64) -> Bool {
        isProgrammaticTimelineJumpActive && programmaticJumpGeneration == generation
    }

    func finishProgrammaticTimelineJump(generation: UInt64) {
        guard programmaticJumpGeneration == generation else { return }
        isProgrammaticTimelineJumpActive = false
        onProgrammaticJumpCleared?()
    }

    func cancelProgrammaticTimelineJump() {
        let wasActive = isProgrammaticTimelineJumpActive
        programmaticJumpGeneration &+= 1
        isProgrammaticTimelineJumpActive = false
        if wasActive {
            onProgrammaticJumpCleared?()
        }
    }

    @discardableResult
    func teleportTopOffsetForTimelineJump(_ offsetY: CGFloat, generation: UInt64) -> Bool {
        guard isProgrammaticTimelineJumpValid(generation),
              !isPaused,
              !isDraggingScrollerKnob,
              let scrollView,
              let docView = scrollView.documentView else {
            return false
        }
        resetAnimationTimerState()
        let clipView = scrollView.contentView
        let clampedY = originY(forTopOffset: offsetY, in: scrollView, documentView: docView)
        if abs(clipView.bounds.origin.y - clampedY) > 0.25 {
            performImmediateClipScroll(toY: clampedY, in: scrollView, clipView: clipView)
        }
        lastAppliedY = clampedY
        lastObservedOffsetYForGesture = Self.topOffsetY(of: scrollView) ?? offsetY
        lastObservedDistFromBottomForGesture = currentDistanceFromBottom(in: scrollView, documentView: docView)
        syncScrollerVisibility()
        return true
    }

    func stop() {
        keyboardPageTargetTopOffsetY = nil
        resetAnimationTimerState()
        cancelProgrammaticTimelineJump()
    }

    /// Returns `true` when the attached clipView is already resting at the live bottom without forcing layout.
    var isAtBottom: Bool {
        guard let scrollView, let docView = scrollView.documentView else { return false }
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        return abs(scrollView.contentView.bounds.origin.y - targetY) <= 4.0
    }

    static func topOffsetY(of scrollView: NSScrollView) -> CGFloat? {
        guard let docView = scrollView.documentView else { return nil }
        let clipView = scrollView.contentView
        if docView.isFlipped {
            return max(0, clipView.bounds.origin.y - (docView.bounds.minY - clipView.contentInsets.top))
        } else {
            let topOriginY = docView.bounds.maxY + clipView.contentInsets.top - clipView.bounds.height
            return max(0, topOriginY - clipView.bounds.origin.y)
        }
    }

    func currentTopOffsetY() -> CGFloat? {
        guard let scrollView else { return nil }
        return Self.topOffsetY(of: scrollView)
    }

    static func isScrollViewAtBottom(_ scrollView: NSScrollView) -> Bool {
        guard let docView = scrollView.documentView else { return false }
        let docBounds = docView.bounds
        let clipView = scrollView.contentView
        let clipHeight = clipView.bounds.height
        let targetY = docView.isFlipped
            ? max(docBounds.minY - clipView.contentInsets.top, docBounds.maxY + clipView.contentInsets.bottom - clipHeight)
            : docBounds.minY - clipView.contentInsets.bottom
        return abs(clipView.bounds.origin.y - targetY) <= 4.0
    }

    private func performImmediateClipScroll(toY targetY: CGFloat, in scrollView: NSScrollView, clipView: NSClipView) {
        isProgrammaticScrollAdjustment = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
        CATransaction.commit()
        isProgrammaticScrollAdjustment = false
    }

    /// Snaps immediately without spring animation (used when switching threads or clamping blank voids).
    func snapToBottom() {
        stop()
        hideManualScroller()
        guard let scrollView, let docView = scrollView.documentView else { return }
        scrollView.layoutSubtreeIfNeeded()
        docView.layoutSubtreeIfNeeded()
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        let clipView = scrollView.contentView
        if abs(clipView.bounds.origin.y - targetY) > 0.5 {
            performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
        }
        syncScrollerVisibility()
    }

    /// Restores a previously recorded top-down scroll offset without animation.
    @discardableResult
    func scrollToTopOffsetY(_ offsetY: CGFloat) -> Bool {
        stop()
        hideManualScroller()
        guard let scrollView, let docView = scrollView.documentView else { return false }
        scrollView.layoutSubtreeIfNeeded()
        docView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let clampedY = originY(forTopOffset: offsetY, in: scrollView, documentView: docView)
        if abs(clipView.bounds.origin.y - clampedY) > 0.5 {
            performImmediateClipScroll(toY: clampedY, in: scrollView, clipView: clipView)
        }
        syncScrollerVisibility()
        return true
    }

    /// Synchronously keeps `contentView` locked to the live bottom while cards expand or collapse so content never leaks below the pinned status bar.
    func pinToBottomImmediately() {
        guard !isUserDetachedFromBottom, !isDraggingScrollerKnob,
              let scrollView, let docView = scrollView.documentView else { return }
        if isUserLiveScrolling, currentDistanceFromBottom(in: scrollView, documentView: docView) < -0.5 {
            return
        }
        stop()
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        let clipView = scrollView.contentView
        if abs(clipView.bounds.origin.y - targetY) > 0.25 {
            performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
            lastAppliedY = targetY
            syncScrollerVisibility()
        }
    }

    /// Atomically resizes the document view together with a coordinated viewport anchor or silent
    /// top-offset shift inside a single disabled-actions `CATransaction`, updating all internal
    /// gesture/animation ledgers without triggering spurious resize chases or anti-jump pullbacks.
    func syncDocumentResizeWithAnchor(
        targetOriginY: CGFloat? = nil,
        shiftDeltaY: CGFloat = 0,
        stopChaseIfNeeded: Bool = false,
        detachIfAwayFromBottom: Bool = false,
        resizeDocument: () -> Void
    ) {
        guard let scrollView, let docView = scrollView.documentView else {
            resizeDocument()
            return
        }
        let clipView = scrollView.contentView
        let wasSuppressing = isSuppressingDocumentResizeScrollAction
        isSuppressingDocumentResizeScrollAction = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let prevOriginY = clipView.bounds.origin.y
        resizeDocument()

        if stopChaseIfNeeded && isAnimationTimerActive && springTarget.isBottom {
            stop()
        }

        let resolvedOriginY: CGFloat? = {
            if let targetOriginY {
                return originY(forTopOffset: max(0, targetOriginY), in: scrollView, documentView: docView)
            }
            if abs(shiftDeltaY) > 0.25 {
                let minValidY = docView.isFlipped
                    ? (docView.bounds.minY - clipView.contentInsets.top)
                    : (docView.bounds.minY - clipView.contentInsets.bottom)
                let maxValidY = max(
                    minValidY,
                    docView.isFlipped
                        ? (docView.bounds.maxY + clipView.contentInsets.bottom - clipView.bounds.height)
                        : (docView.bounds.maxY + clipView.contentInsets.top - clipView.bounds.height)
                )
                let raw = docView.isFlipped ? (prevOriginY + shiftDeltaY) : (prevOriginY - shiftDeltaY)
                return min(max(raw, minValidY), maxValidY)
            }
            return nil
        }()

        if let nextOriginY = resolvedOriginY {
            let appliedDelta = nextOriginY - prevOriginY
            if abs(appliedDelta) > 0.25 {
                performImmediateClipScroll(toY: nextOriginY, in: scrollView, clipView: clipView)
            }
            if targetOriginY == nil, abs(appliedDelta) > 0.25, isAnimationTimerActive {
                if let prevApplied = lastAppliedY {
                    lastAppliedY = prevApplied + appliedDelta
                }
                if isEasedScrollActive {
                    easedStartY += appliedDelta
                    if let prevTarget = easedLastTargetY {
                        easedLastTargetY = prevTarget + appliedDelta
                    }
                }
            } else if targetOriginY != nil {
                lastAppliedY = nextOriginY
            }
        }

        let finalDocHeight = docView.bounds.height
        let finalOffsetY = Self.topOffsetY(of: scrollView) ?? 0
        let finalDist = currentDistanceFromBottom(in: scrollView, documentView: docView)
        lastObservedDocumentHeight = finalDocHeight
        lastObservedDocHeightForFrame = finalDocHeight
        lastObservedDocHeightForGesture = finalDocHeight
        lastObservedOffsetYForGesture = finalOffsetY
        lastObservedDistFromBottomForGesture = finalDist
        wasContentFullBeforeResize = AgentTimelineScrollView.hasContentFilledViewport(
            contentHeight: finalDocHeight,
            viewportHeight: clipView.bounds.height
        )

        CATransaction.commit()
        isSuppressingDocumentResizeScrollAction = wasSuppressing

        if detachIfAwayFromBottom && finalDist > 4.0 && !isUserDetachedFromBottom {
            setUserDetachedFromBottom(true, notify: true)
        }
        syncScrollerVisibility()
        emitScrollMetricsIfPossible()
    }

    /// Synchronously clamps `contentView` inside document bounds if content shrinkage stranded viewport past the bottom.
    func clampToBoundsIfOvershot() {
        guard !isUserLiveScrolling, !isDraggingScrollerKnob, let scrollView, let docView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let currentY = clipView.bounds.origin.y
        if let clampedY = AgentTimelineScrollView.clampedOriginYIfOvershot(
            currentOriginY: currentY,
            documentBounds: docView.bounds,
            viewportHeight: clipView.bounds.height,
            isFlipped: docView.isFlipped,
            topInset: clipView.contentInsets.top,
            bottomInset: clipView.contentInsets.bottom
        ) {
            performImmediateClipScroll(toY: clampedY, in: scrollView, clipView: clipView)
            syncScrollerVisibility()
            if isAnimationTimerActive {
                lastAppliedY = clampedY
            }
        }
    }

    /// Scrolls to the live document bottom over a fixed wall-clock duration with asymmetric ease-in / gentle ease-out,
    /// so middle travel speed scales naturally with content distance and never drags into a long linear crawl.
    @discardableResult
    func scrollToBottomEased(
        duration: CFTimeInterval? = nil,
        programmaticGeneration: UInt64? = nil,
        onSettled: (@MainActor () -> Void)? = nil
    ) -> CFTimeInterval? {
        guard !isPaused, !isUserDetachedFromBottom, !isDraggingScrollerKnob else { return nil }
        if let programmaticGeneration, !isProgrammaticTimelineJumpValid(programmaticGeneration) {
            return nil
        }
        if !hasRecentUserScrollInput && !isUserLiveScrolling {
            hideManualScroller()
        }
        guard let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil,
              let docView = scrollView.documentView else {
            return nil
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let wasProtected = isProgrammaticTimelineJumpActive
            if programmaticGeneration != nil {
                resetAnimationTimerState()
                let clipView = scrollView.contentView
                let targetY = bottomOriginY(for: scrollView, documentView: docView)
                if abs(clipView.bounds.origin.y - targetY) > 0.5 {
                    performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
                }
                syncScrollerVisibility()
                isProgrammaticTimelineJumpActive = wasProtected
            } else {
                snapToBottom()
            }
            onSettled?()
            return 0
        }
        let clipView = scrollView.contentView
        let startY = clipView.bounds.origin.y
        let targetY = bottomOriginY(for: scrollView, documentView: docView)
        let resolvedDuration = duration ?? TimelineScrollPhysics.easedScrollDuration(forDistance: abs(targetY - startY))
        if abs(targetY - startY) <= 0.5 {
            if programmaticGeneration != nil {
                resetAnimationTimerState()
            } else {
                stop()
            }
            onSettled?()
            return 0
        }
        if programmaticGeneration != nil {
            resetAnimationTimerState()
        } else {
            stop()
        }
        if !isUserLiveScrolling && !isDraggingScrollerKnob {
            lastUserScrollInputAt = 0
        }
        springTarget = .bottom
        isFastJumpToBottom = false
        isEasedScrollActive = true
        easedStartY = startY
        easedStartTime = CACurrentMediaTime()
        easedElapsedTime = 0
        easedPrevProgress = 0
        easedDuration = max(0.12, resolvedDuration)
        easedLastTargetY = targetY
        self.onSettled = onSettled
        lastTickTime = easedStartTime
        lastAppliedY = startY
        startDisplayTimer(for: scrollView)
        performImmediateInitialEasedStepIfNeeded(in: scrollView, documentView: docView)
        return easedDuration
    }

    /// Smoothly scrolls to a top-down offset with fixed-horizon easing across any distance (never teleporting mid-flight).
    /// Supports dynamic target refinement as `LazyVStack` materializes unmounted turns during flight.
    @discardableResult
    func scrollToTopOffsetEased(
        _ offsetY: CGFloat,
        duration: CFTimeInterval? = nil,
        programmaticGeneration: UInt64? = nil,
        liveOffsetProvider: (@MainActor () -> CGFloat?)? = nil,
        onSettled: (@MainActor () -> Void)? = nil
    ) -> CFTimeInterval? {
        guard !isPaused, !isDraggingScrollerKnob else { return nil }
        if let programmaticGeneration, !isProgrammaticTimelineJumpValid(programmaticGeneration) {
            return nil
        }
        if !hasRecentUserScrollInput && !isUserLiveScrolling {
            hideManualScroller()
        }
        guard let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil,
              let docView = scrollView.documentView else {
            return nil
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let resolvedOffset = liveOffsetProvider?() ?? offsetY
            let wasProtected = isProgrammaticTimelineJumpActive
            if programmaticGeneration != nil {
                resetAnimationTimerState()
                let clipView = scrollView.contentView
                let clampedY = originY(forTopOffset: resolvedOffset, in: scrollView, documentView: docView)
                if abs(clipView.bounds.origin.y - clampedY) > 0.5 {
                    performImmediateClipScroll(toY: clampedY, in: scrollView, clipView: clipView)
                }
                syncScrollerVisibility()
                isProgrammaticTimelineJumpActive = wasProtected
            } else {
                _ = scrollToTopOffsetY(resolvedOffset)
            }
            onSettled?()
            return 0
        }
        let clipView = scrollView.contentView
        let startY = clipView.bounds.origin.y
        let resolvedOffset = liveOffsetProvider?() ?? offsetY
        let targetY = originY(forTopOffset: resolvedOffset, in: scrollView, documentView: docView)
        let distance = abs(targetY - startY)
        if distance <= 0.5 && liveOffsetProvider == nil {
            if programmaticGeneration != nil {
                resetAnimationTimerState()
            } else {
                stop()
            }
            onSettled?()
            return 0
        }
        let resolvedDuration = duration ?? TimelineScrollPhysics.timelineJumpDuration(forDistance: distance)
        if programmaticGeneration != nil {
            resetAnimationTimerState()
        } else {
            stop()
        }
        if !isUserLiveScrolling && !isDraggingScrollerKnob {
            lastUserScrollInputAt = 0
        }
        springTarget = .topOffset(offsetY, liveOffsetProvider: liveOffsetProvider)
        isFastJumpToBottom = false
        isEasedScrollActive = true
        easedStartY = startY
        easedStartTime = CACurrentMediaTime()
        easedElapsedTime = 0
        easedPrevProgress = 0
        easedDuration = max(0.14, resolvedDuration)
        easedLastTargetY = targetY
        self.onSettled = onSettled
        lastTickTime = easedStartTime
        lastAppliedY = startY
        startDisplayTimer(for: scrollView)
        performImmediateInitialEasedStepIfNeeded(in: scrollView, documentView: docView)
        return easedDuration
    }

    private func startDisplayTimer(for scrollView: NSScrollView) {
        guard timer == nil && displayLink == nil else { return }
        scrollGate?.beginContinuousScroll(token: "animation")
        let screenFPS = scrollView.window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        let clampedFPS = min(max(screenFPS, 30), 120)
        // Drive live visible windows via VSync-locked CADisplayLink (ProMotion 120Hz) to avoid Timer beat jitter;
        // headless/offscreen test windows keep RunLoop.main Timer so non-visible test hosts still tick reliably.
        if let window = scrollView.window, window.isVisible, window.screen != nil {
            let proxy = displayLinkProxy ?? DisplayLinkProxy(owner: self)
            displayLinkProxy = proxy
            let link = scrollView.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleDisplayLink(_:)))
            let maxFPS = Float(clampedFPS)
            let minFPS: Float = clampedFPS >= 120 ? 80 : Float(min(60, clampedFPS))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
            link.add(to: .main, forMode: .common)
            displayLink = link
            return
        }
        let interval = 1.0 / Double(clampedFPS)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func startSpringTimerIfNeeded(in scrollView: NSScrollView) {
        if !isAnimationTimerActive {
            lastTickTime = CACurrentMediaTime()
            if lastAppliedY == nil {
                lastAppliedY = scrollView.contentView.bounds.origin.y
            }
            startDisplayTimer(for: scrollView)
        }
    }

    /// Starts or continuously updates a critically damped spring chasing the live document bottom.
    func chaseBottom(omega: CGFloat = TimelineScrollPhysics.almaFollowOmega, onSettled: (@MainActor () -> Void)? = nil) -> Bool {
        guard !isPaused, !isUserDetachedFromBottom, !isDraggingScrollerKnob else { return false }
        if isUserLiveScrolling,
           let scrollView, let docView = scrollView.documentView,
           currentDistanceFromBottom(in: scrollView, documentView: docView) < -0.5 {
            return false
        }
        // Don't yank the scroller away mid-gesture (e.g. elastic overscroll at the bottom) — that makes it flicker.
        if !hasRecentUserScrollInput && !isUserLiveScrolling {
            hideManualScroller()
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            snapToBottom()
            onSettled?()
            return scrollView != nil
        }
        guard let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil,
              scrollView.documentView != nil else {
            return false
        }
        isEasedScrollActive = false
        springTarget = .bottom
        activeOmega = omega
        if let onSettled {
            self.onSettled = onSettled
        }
        startSpringTimerIfNeeded(in: scrollView)
        return true
    }

    /// Snappily jumps to the bottom regardless of thread length: far jumps pre-position within one lead screen then finish with a brisk spring.
    func jumpToBottom(omega: CGFloat = 15.5, onSettled: (@MainActor () -> Void)? = nil) -> Bool {
        onWillPerformJump?()
        guard !isPaused, !isDraggingScrollerKnob else { return false }
        lastUserScrollInputAt = 0
        lastUserWheelDirectionY = 0
        setUserDetachedFromBottom(false)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            snapToBottom()
            onSettled?()
            return scrollView != nil
        }
        guard let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil else {
            return false
        }
        isFastJumpToBottom = true
        postJumpBottomSettleDeadline = CACurrentMediaTime() + 0.9
        return chaseBottom(omega: omega, onSettled: onSettled)
    }

    /// Smoothly jumps to a top-down offset directly from the current viewport at 120Hz without snapping/pre-positioning.
    @discardableResult
    func jumpToTopOffsetY(
        _ offsetY: CGFloat,
        omega: CGFloat = 15.5,
        programmaticGeneration: UInt64? = nil,
        liveOffsetProvider: (@MainActor () -> CGFloat?)? = nil,
        onSettled: (@MainActor () -> Void)? = nil
    ) -> Bool {
        guard !isPaused, !isDraggingScrollerKnob else { return false }
        if let programmaticGeneration, !isProgrammaticTimelineJumpValid(programmaticGeneration) {
            return false
        }
        if programmaticGeneration != nil {
            resetAnimationTimerState()
        } else {
            cancelProgrammaticTimelineJump()
        }
        lastUserScrollInputAt = 0
        lastUserWheelDirectionY = 0
        postJumpBottomSettleDeadline = 0
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let ok = scrollToTopOffsetY(offsetY)
            if ok { onSettled?() }
            return ok
        }
        guard let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil,
              scrollView.documentView != nil else {
            return false
        }
        lastAppliedY = scrollView.contentView.bounds.origin.y
        if !hasRecentUserScrollInput && !isUserLiveScrolling {
            hideManualScroller()
        }
        isFastJumpToBottom = false
        springTarget = .topOffset(offsetY, liveOffsetProvider: liveOffsetProvider)
        activeOmega = omega
        if let onSettled {
            self.onSettled = onSettled
        }
        startSpringTimerIfNeeded(in: scrollView)
        return true
    }

    private func performImmediateInitialEasedStepIfNeeded(in scrollView: NSScrollView, documentView docView: NSView) {
        guard isEasedScrollActive, !isPaused, !isDraggingScrollerKnob else { return }
        let initialDt = min(0.005, easedDuration * 0.025)
        guard initialDt > 0.0005 else { return }
        stepEasedScroll(
            tickDt: initialDt,
            now: easedStartTime,
            updateLastTickTime: false,
            in: scrollView,
            documentView: docView
        )
    }

    private func stepEasedScroll(
        tickDt: CFTimeInterval,
        now: CFTimeInterval,
        updateLastTickTime: Bool,
        in scrollView: NSScrollView,
        documentView docView: NSView
    ) {
        let clipView = scrollView.contentView
        let effectiveCurrentY = lastAppliedY ?? clipView.bounds.origin.y
        let targetY: CGFloat = switch springTarget {
        case .bottom:
            bottomOriginY(for: scrollView, documentView: docView)
        case .topOffset(let offsetY, let liveOffsetProvider):
            originY(forTopOffset: liveOffsetProvider?() ?? offsetY, in: scrollView, documentView: docView)
        }
        easedElapsedTime += tickDt
        let nextProgress = CGFloat(min(1.0, max(0.0, easedElapsedTime / max(0.08, easedDuration))))
        let prevEased = TimelineScrollPhysics.asymmetricEaseInOut(easedPrevProgress)
        let nextEased = TimelineScrollPhysics.asymmetricEaseInOut(nextProgress)
        let rawNextY: CGFloat
        if !springTarget.isBottom && !springTarget.hasLiveOffsetProvider {
            rawNextY = nextProgress >= 0.999 ? targetY : (easedStartY + (targetY - easedStartY) * nextEased)
        } else {
            let stepFraction: CGFloat = nextProgress >= 0.999
                ? 1.0
                : min(1.0, max(0.0, (nextEased - prevEased) / max(0.0001, 1.0 - prevEased)))
            let anchorY = lastAppliedY ?? effectiveCurrentY
            rawNextY = anchorY + (targetY - anchorY) * stepFraction
        }
        easedPrevProgress = nextProgress
        easedLastTargetY = targetY

        let minValidY = docView.isFlipped
            ? (docView.bounds.minY - clipView.contentInsets.top)
            : (docView.bounds.minY - clipView.contentInsets.bottom)
        let maxValidY = max(
            minValidY,
            docView.isFlipped
                ? (docView.bounds.maxY + clipView.contentInsets.bottom - clipView.bounds.height)
                : (docView.bounds.maxY + clipView.contentInsets.top - clipView.bounds.height)
        )
        let nextY = min(max(rawNextY, minValidY), maxValidY)
        lastEasedStepDelta = nextY - effectiveCurrentY
        performImmediateClipScroll(toY: nextY, in: scrollView, clipView: clipView)
        syncScrollerVisibility()
        lastAppliedY = nextY
        if updateLastTickTime {
            lastTickTime = now
        }
        if nextProgress >= 0.999 {
            let settledCallback = onSettled
            resetAnimationTimerState()
            emitScrollMetricsIfPossible()
            settledCallback?()
        } else if !isProgrammaticTimelineJumpActive {
            emitScrollMetricsIfPossible()
        }
    }
    private func bottomOriginY(for scrollView: NSScrollView, documentView: NSView) -> CGFloat {
        let docBounds = documentView.bounds
        let clipView = scrollView.contentView
        let clipHeight = clipView.bounds.height
        return documentView.isFlipped
            ? max(docBounds.minY - clipView.contentInsets.top, docBounds.maxY + clipView.contentInsets.bottom - clipHeight)
            : docBounds.minY - clipView.contentInsets.bottom
    }

    private func tick() {
        guard !isPaused,
              (!springTarget.isBottom || !isUserDetachedFromBottom),
              !isDraggingScrollerKnob,
              let scrollView,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window != nil,
              let docView = scrollView.documentView else {
            stop()
            return
        }
        if springTarget.isBottom, isUserLiveScrolling, currentDistanceFromBottom(in: scrollView, documentView: docView) < -0.5 {
            stop()
            return
        }
        let clipView = scrollView.contentView
        let currentY = clipView.bounds.origin.y

        // Yield immediately if user trackpad/wheel moved scroll position away from our programmatic chase.
        // Programmatic timeline click jumps are protected against stale scroll timestamps and lazy-layout shifts.
        if !isProgrammaticTimelineJumpActive,
           hasRecentUserScrollInput,
           let expectedY = lastAppliedY,
           abs(currentY - expectedY) > 0.75 {
            stop()
            return
        }
        if springTarget.isBottom,
           (hasRecentUserScrollInput || isUserLiveScrolling || isDraggingScrollerKnob),
           let expectedY = lastAppliedY {
            let distFromBottom = currentDistanceFromBottom(in: scrollView, documentView: docView)
            let movedUpAgainstSpring = docView.isFlipped
                ? (currentY < expectedY - 1.0)
                : (currentY > expectedY + 1.0)
            if movedUpAgainstSpring && distFromBottom > 2.0 {
                stop()
                setUserDetachedFromBottom(true, notify: true)
                return
            }
        }

        let targetY: CGFloat = switch springTarget {
        case .bottom:
            bottomOriginY(for: scrollView, documentView: docView)
        case .topOffset(let offsetY, let liveOffsetProvider):
            originY(forTopOffset: liveOffsetProvider?() ?? offsetY, in: scrollView, documentView: docView)
        }
        var effectiveCurrentY = currentY
        if isFastJumpToBottom, springTarget.isBottom {
            let gap = docView.isFlipped ? (targetY - effectiveCurrentY) : (effectiveCurrentY - targetY)
            if gap < -0.5 {
                performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
                effectiveCurrentY = targetY
                velocity = 0
                lastAppliedY = targetY
            }
        }
        let now = CACurrentMediaTime()

        if isEasedScrollActive {
            let tickDt = min(max(0.001, now - lastTickTime), 0.12)
            stepEasedScroll(
                tickDt: tickDt,
                now: now,
                updateLastTickTime: true,
                in: scrollView,
                documentView: docView
            )
            return
        }

        let dt = CGFloat(max(0.001, now - lastTickTime))
        lastTickTime = now

        // During a synchronous follow window (right after send) never spring: stay glued to the live bottom.
        if springTarget.isBottom, now < synchronousFollowDeadline, !hasRecentUserScrollInput {
            if abs(effectiveCurrentY - targetY) > 0.25 {
                performImmediateClipScroll(toY: targetY, in: scrollView, clipView: clipView)
                syncScrollerVisibility()
            }
            let settledCallback = onSettled
            stop()
            emitScrollMetricsIfPossible()
            settledCallback?()
            return
        }

        let step = TimelineScrollPhysics.step(
            position: effectiveCurrentY,
            velocity: velocity,
            target: targetY,
            dt: dt,
            omega: activeOmega,
            zeta: TimelineScrollPhysics.almaFollowZeta
        )
        velocity = step.velocity
        performImmediateClipScroll(toY: step.position, in: scrollView, clipView: clipView)
        syncScrollerVisibility()
        lastAppliedY = step.position

        if step.isSettled {
            if isFastJumpToBottom && springTarget.isBottom && !hasRecentUserScrollInput {
                postJumpBottomSettleDeadline = CACurrentMediaTime() + 0.35
            }
            let settledCallback = onSettled
            resetAnimationTimerState()
            emitScrollMetricsIfPossible()
            settledCallback?()
        } else {
            emitScrollMetricsIfPossible()
        }
    }
}

/// Passive probe view inside `ScrollView` that resolves the backing AppKit `NSScrollView` without intercepting events.
private struct TimelineNSScrollViewBridge: NSViewRepresentable {
    let scroller: TimelineDampedScroller
    let threadID: UUID
    var initialPlacement: TimelineInitialScrollPlacement = .bottom
    var isScrollMemoryEligible: Bool
    var scrollerBottomInset: CGFloat = 0
    var isVisible: Bool = true
    var onCaptureOnDismantle: ((UUID, NSScrollView) -> Void)? = nil

    final class Coordinator {
        weak var lastScrollView: NSScrollView?
        var lastScrollerID: ObjectIdentifier?
        var lastScrollerBottomInset: CGFloat?
        var lastIsVisible: Bool?
        var threadID: UUID?
        var isScrollMemoryEligible: Bool = false
        var onCaptureOnDismantle: ((UUID, NSScrollView) -> Void)?
    }

    final class ProbeNSView: NSView {
        weak var scroller: TimelineDampedScroller?
        private var pendingAttachRetry = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachToEnclosingScrollView()
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachToEnclosingScrollView()
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            attachToEnclosingScrollView()
        }
        override func layout() {
            super.layout()
            attachToEnclosingScrollView()
        }

        /// SwiftUI may insert the probe into the window before its hosting view is reparented under the `NSScrollView`,
        /// so `enclosingScrollView` can still be nil here. Retry on the next runloop turns instead of waiting for an
        /// unrelated SwiftUI update to call `updateNSView` (scrolling no longer invalidates the timeline body).
        func attachToEnclosingScrollView(retriesLeft: Int = 8) {
            guard let scroller else { return }
            if let enclosing = enclosingScrollView {
                scroller.attachIfNeeded(to: enclosing)
                return
            }
            guard window != nil, retriesLeft > 0, !pendingAttachRetry else { return }
            pendingAttachRetry = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingAttachRetry = false
                    self.attachToEnclosingScrollView(retriesLeft: retriesLeft - 1)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView(frame: .zero)
        view.scroller = scroller
        scroller.setPaused(!isVisible)
        scroller.scrollerBottomInset = scrollerBottomInset
        if scroller.initialPlacementThreadID != threadID,
           !scroller.isUserDetachedFromBottom,
           !scroller.hasRecentUserScrollInput {
            scroller.armInitialPlacement(initialPlacement, for: threadID)
        }
        context.coordinator.lastScrollerID = ObjectIdentifier(scroller)
        context.coordinator.lastScrollerBottomInset = scrollerBottomInset
        context.coordinator.lastIsVisible = isVisible
        context.coordinator.threadID = threadID
        context.coordinator.isScrollMemoryEligible = isScrollMemoryEligible
        context.coordinator.onCaptureOnDismantle = onCaptureOnDismantle
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        let coordinator = context.coordinator
        let threadChanged = coordinator.threadID != threadID
        coordinator.threadID = threadID
        coordinator.isScrollMemoryEligible = isScrollMemoryEligible
        coordinator.onCaptureOnDismantle = onCaptureOnDismantle
        let scrollerID = ObjectIdentifier(scroller)
        let scrollerChanged = coordinator.lastScrollerID != scrollerID
        let insetChanged = coordinator.lastScrollerBottomInset.map { abs($0 - scrollerBottomInset) > 0.25 } ?? true
        let visibilityChanged = coordinator.lastIsVisible != isVisible

        nsView.scroller = scroller
        if scrollerChanged || visibilityChanged {
            scroller.setPaused(!isVisible)
            coordinator.lastIsVisible = isVisible
        }
        if threadChanged, scroller.initialPlacementThreadID != threadID {
            scroller.armInitialPlacement(initialPlacement, for: threadID)
        }
        if scrollerChanged || insetChanged {
            scroller.scrollerBottomInset = scrollerBottomInset
            coordinator.lastScrollerBottomInset = scrollerBottomInset
        }
        coordinator.lastScrollerID = scrollerID

        if let enclosing = nsView.enclosingScrollView {
            if scrollerChanged || coordinator.lastScrollView !== enclosing {
                scroller.attachIfNeeded(to: enclosing)
                coordinator.lastScrollView = enclosing
            }
        } else {
            coordinator.lastScrollView = nil
            nsView.attachToEnclosingScrollView()
        }
    }

    static func dismantleNSView(_ nsView: ProbeNSView, coordinator: Coordinator) {
        let enclosing = nsView.enclosingScrollView
        if let threadID = coordinator.threadID,
           coordinator.isScrollMemoryEligible,
           let enclosing {
            coordinator.onCaptureOnDismantle?(threadID, enclosing)
        }
        nsView.scroller?.detach(ifOwnedBy: enclosing)
        nsView.scroller = nil
        coordinator.lastScrollView = nil
    }
}

/// Resolved bottom dock offsets for floating overlays vs. the timeline scroll area.
/// The floating attachment strip hovers over the timeline without pushing timeline content insets.
struct AgentComposerDockInsets: Equatable, Sendable {
    let taskStepsDockHeight: CGFloat
    let floatingQuestionDockHeight: CGFloat
    let timelineBottomOverlayInset: CGFloat
}

/// Smoothly auto-scrolling timeline shared by the main pane, standalone window, and side-chat drawer.
struct AgentTimelineScrollView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    var containerWidth: CGFloat? = nil
    var horizontalPadding: CGFloat? = nil
    var verticalPadding: CGFloat = 14
    var bottomOverlayInset: CGFloat = 0
    var emptyTitle: String = L("Ready to Assist", "准备就绪")
    var emptyDetail: String = L(
        "Ask about this diff, edit code in a worktree, or type @file / /skill to inject context.",
        "可针对当前 diff 提问、在 worktree 中协同修改代码，或输入 @file / /skill 快速注入上下文。"
    )
    var ignoreChatWidthMax: Bool = false
    var isSideChatTimeline: Bool = false
    var onAskSelectionOverride: ((String) -> Void)? = nil
    var onCiteSelectionOverride: ((UUID, String, String?, String?, String?) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentMessageFlightCoordinator) private var sendFlightCoordinator
    @State private var hostPool = AgentTimelineHostPool()

    static func formatSelectionQuote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let quoted = trimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
        return quoted + "\n\n"
    }

    /// Strips common Markdown syntax into a clean single-paragraph plain excerpt for hover preview cards and quotes.
    nonisolated static func plainMarkdownExcerpt(_ markdown: String, maxLength: Int = 240) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(12)

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("```") || line.hasPrefix("~~~") {
                continue
            }
            while line.hasPrefix(">") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("#") {
                let rest = line.drop(while: { $0 == "#" })
                if rest.first == " " || rest.isEmpty {
                    line = String(rest).trimmingCharacters(in: .whitespaces)
                }
            }
            for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "- ", "* ", "+ "] {
                if line.hasPrefix(prefix) {
                    line = String(line.dropFirst(prefix.count))
                    break
                }
            }
            if let dotRange = line.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                line.removeSubrange(dotRange)
            }
            let nonRule = line.filter { $0 != "-" && $0 != "=" && $0 != "|" && $0 != ":" && $0 != " " }
            if nonRule.isEmpty { continue }
            if line.hasPrefix("|") && line.hasSuffix("|") {
                line = line
                    .split(separator: "|", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " · ")
            }
            cleanedLines.append(line)
            if cleanedLines.count >= 12 { break }
        }

        var combined = cleanedLines.joined(separator: " ")
        combined = combined.replacingOccurrences(
            of: #"!?\[([^\]]+)\]\([^\)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        for token in ["**", "__", "~~", "`"] {
            combined = combined.replacingOccurrences(of: token, with: "")
        }
        combined = combined
            .replacingOccurrences(of: #"(?<!\S)\*+|\*+(?!\S)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard combined.count > maxLength else { return combined }
        let endIdx = combined.index(combined.startIndex, offsetBy: maxLength)
        return String(combined[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Returns a readable assistant excerpt or fallback status string for `turn`.
    nonisolated static func assistantExcerpt(for turn: AgentTurnRecord) -> String {
        let direct = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let structured = turn.items.compactMap { item -> String? in
            if case .markdown(let text) = item.kind {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.joined(separator: "\n\n")

        let source = (!direct.isEmpty && direct.count >= structured.count)
            ? direct
            : (!structured.isEmpty ? structured : direct)
        let plain = plainMarkdownExcerpt(source, maxLength: 260)
        if !plain.isEmpty {
            return plain
        }

        if let note = turn.items.reversed().compactMap({ item -> String? in
            switch item.kind {
            case .error(let msg): return msg
            case .statusNote(let msg, _): return msg
            default: return nil
            }
        }).first, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return plainMarkdownExcerpt(note, maxLength: 200)
        }

        switch turn.status {
        case .running:
            return L("Generating response…", "正在生成回复…")
        case .waitingApproval:
            return L("Waiting for approval…", "等待审批…")
        case .failed(let msg):
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L("Turn failed", "执行失败") : trimmed
        case .cancelled:
            return L("Cancelled", "已取消")
        case .completed:
            let toolCount = turn.items.reduce(0) { count, item in
                if case .toolCall = item.kind { return count + 1 }
                return count
            }
            if toolCount > 0 {
                return L("Completed \(toolCount) tool steps", "已完成 \(toolCount) 个工具步骤")
            }
            return L("Completed", "已完成")
        }
    }

    /// Builds a concise user + assistant excerpt suitable for quoting into the composer.
    static func formatTurnQuote(for turn: AgentTurnRecord) -> String {
        let user = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let assistant = assistantExcerpt(for: turn)
        let clampedUser = user.count > 180 ? String(user.prefix(180)) + "…" : user
        var parts: [String] = []
        if !clampedUser.isEmpty {
            parts.append(clampedUser)
        }
        if !assistant.isEmpty {
            parts.append(assistant)
        }
        return parts.joined(separator: "\n")
    }

    /// Determines which user message marker (main turn prompt or mid-turn `.userSteerMessage`) is currently active in the viewport.
    static func resolveActiveMarkerIndex(
        markers: [MinimapUserMarker],
        frames: [UUID: CGRect],
        viewportHeight: CGFloat,
        isNearBottom: Bool,
        pinnedTargetID: UUID? = nil
    ) -> Int? {
        guard !markers.isEmpty else { return nil }
        let safeHeight = max(1, viewportHeight)

        if isNearBottom {
            if let pinnedTargetID,
               let pinnedIdx = markers.firstIndex(where: { $0.scrollTargetID == pinnedTargetID }),
               let pinnedFrame = frames[pinnedTargetID],
               pinnedFrame.maxY > 0,
               pinnedFrame.minY < safeHeight {
                return pinnedIdx
            }
            return markers.count - 1
        }

        let targetY = min(115, safeHeight * 0.28)
        var activeCandidateIndex: Int?
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for (idx, marker) in markers.enumerated() {
            let markerFrame = frames[marker.scrollTargetID]
            let turnFrame = frames[marker.turnID]

            if marker.scrollTargetID == marker.turnID {
                if let frame = markerFrame,
                   frame.maxY > 0,
                   frame.minY < safeHeight,
                   frame.minY <= targetY,
                   frame.maxY >= targetY {
                    activeCandidateIndex = idx
                }
            } else if let steerFrame = markerFrame {
                let effectiveMaxY = turnFrame?.maxY ?? steerFrame.maxY
                let isTurnOrSteerVisible = (turnFrame.map { $0.maxY > 0 && $0.minY < safeHeight } ?? false)
                    || (steerFrame.maxY > 0 && steerFrame.minY < safeHeight)
                if isTurnOrSteerVisible && steerFrame.minY <= targetY && effectiveMaxY >= targetY {
                    activeCandidateIndex = idx
                }
            }

            if let frame = markerFrame, frame.maxY > 0, frame.minY < safeHeight {
                let dist: CGFloat
                if frame.minY <= targetY && frame.maxY >= targetY {
                    dist = 0
                } else if frame.minY > targetY {
                    dist = frame.minY - targetY
                } else {
                    dist = targetY - frame.maxY
                }
                if dist < bestDistance {
                    bestDistance = dist
                    bestIndex = idx
                }
            }
        }

        return activeCandidateIndex ?? bestIndex ?? (markers.count - 1)
    }

    /// Determines which turn is currently active/visible near the top-center of the timeline viewport.
    static func resolveActiveTurnIndex(
        turns: [AgentTurnRecord],
        frames: [UUID: CGRect],
        viewportHeight: CGFloat,
        isNearBottom: Bool,
        pinnedTurnID: UUID? = nil
    ) -> Int? {
        guard !turns.isEmpty else { return nil }
        let safeHeight = max(1, viewportHeight)

        if isNearBottom {
            if let pinnedTurnID,
               let pinnedIdx = turns.firstIndex(where: { $0.id == pinnedTurnID }),
               let pinnedFrame = frames[pinnedTurnID],
               pinnedFrame.maxY > 0,
               pinnedFrame.minY < safeHeight {
                return pinnedIdx
            }
            return turns.count - 1
        }

        let targetY = min(115, safeHeight * 0.28)
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for (idx, turn) in turns.enumerated() {
            guard let frame = frames[turn.id] else { continue }
            guard frame.maxY > 0, frame.minY < safeHeight else { continue }
            if frame.minY <= targetY && frame.maxY >= targetY {
                return idx
            }
            let dist: CGFloat
            if frame.minY > targetY {
                dist = frame.minY - targetY
            } else {
                dist = targetY - frame.maxY
            }
            if dist < bestDistance {
                bestDistance = dist
                bestIndex = idx
            }
        }

        return bestIndex ?? (turns.count - 1)
    }

    /// Decides whether auto-follow stays locked during streaming bursts vs yielding when the user scrolls upward.
    /// Manual user scrolling always takes strict priority over streaming auto-scroll: any upward user scroll
    /// detaches immediately, and manual scroll position is preserved until the user returns to the very bottom.
    nonisolated static func resolvedNearBottom(
        wasNearBottom: Bool,
        previousDistanceFromBottom: CGFloat,
        distanceFromBottom: CGFloat,
        previousContentOffsetY: CGFloat,
        contentOffsetY: CGFloat,
        hasPinnedAnchor: Bool,
        isUserScrolling: Bool = true,
        isUserDetached: Bool = false,
        threshold: CGFloat = 96,
        reattachThreshold: CGFloat = 8
    ) -> Bool {
        if hasPinnedAnchor {
            return false
        }
        // Bottom rubber-band overscroll & rebound (`distanceFromBottom < 0` bouncing back to `0`) is still at the bottom.
        if (previousDistanceFromBottom < -0.1 || distanceFromBottom < -0.1), distanceFromBottom <= 2.0 {
            return !isUserDetached
        }
        if isUserDetached {
            // Once manually detached, hold position strictly unless the user actively scrolled downward back to the bottom.
            return isUserScrolling && distanceFromBottom <= reattachThreshold && contentOffsetY > previousContentOffsetY + 0.1
        }
        // Yield auto-follow immediately on any upward manual scroll (even within 1pt of the bottom);
        // ignore non-user LazyVStack height re-estimation above viewport when `isUserScrolling == false`.
        if isUserScrolling && contentOffsetY < previousContentOffsetY - 0.5 {
            return false
        }
        if !wasNearBottom {
            return distanceFromBottom <= reattachThreshold
        }
        if distanceFromBottom <= threshold {
            return true
        }
        // Content grew downward while viewport stayed put — keep auto-follow locked so the next scroll tick catches up.
        if distanceFromBottom > previousDistanceFromBottom {
            return true
        }
        return true
    }

    /// Pure auto-follow state transition for non-programmatic `clipView.bounds` changes.
    nonisolated static func resolveClipBoundsFollowAction(
        isProgrammaticAdjustment: Bool,
        isApplyingProgrammaticScroll: Bool,
        isUserDetachedFromBottom: Bool,
        isDraggingScrollerKnob: Bool,
        isUserLiveScrolling: Bool,
        hasRecentUserScrollInput: Bool,
        userWheelDirection: TimelineUserScrollDirection,
        distanceFromBottom: CGFloat,
        previousOffsetY: CGFloat,
        currentOffsetY: CGFloat,
        docHeightShrank: Bool,
        reattachThreshold: CGFloat = 10.0,
        detachDistanceThreshold: CGFloat = 2.0
    ) -> TimelineClipBoundsFollowAction {
        if isProgrammaticAdjustment || isApplyingProgrammaticScroll {
            return .unchanged
        }
        if isDraggingScrollerKnob {
            if !isUserDetachedFromBottom && distanceFromBottom > detachDistanceThreshold {
                return .detachFromBottom
            }
            return .unchanged
        }
        if isUserDetachedFromBottom {
            let movedDownward = currentOffsetY > previousOffsetY + 0.1
            if !docHeightShrank,
               distanceFromBottom <= reattachThreshold,
               userWheelDirection != .up,
               movedDownward,
               (isUserLiveScrolling || hasRecentUserScrollInput) {
                return .reattachToBottom
            }
            return .unchanged
        }
        if (isUserLiveScrolling || hasRecentUserScrollInput),
           currentOffsetY < previousOffsetY - 0.5,
           distanceFromBottom > detachDistanceThreshold,
           (!docHeightShrank || userWheelDirection == .up) {
            return .detachFromBottom
        }
        return .unchanged
    }

    /// Pure auto-follow transition when AppKit finishes a live scroll gesture (`didEndLiveScrollNotification`).
    nonisolated static func resolveEndLiveScrollAction(
        isUserDetachedFromBottom: Bool,
        distanceFromBottom: CGFloat,
        userWheelDirection: TimelineUserScrollDirection,
        reattachThreshold: CGFloat = 10.0,
        nearBottomSettleThreshold: CGFloat = 32.0
    ) -> TimelineEndLiveScrollAction {
        if isUserDetachedFromBottom {
            if userWheelDirection == .down && distanceFromBottom <= reattachThreshold {
                return .reattachAtBottom
            }
            return .keepDetached
        }
        if userWheelDirection == .up && distanceFromBottom > 2.0 {
            return .detachFromBottom
        }
        if distanceFromBottom <= 4.0 && userWheelDirection != .up {
            return .reattachAtBottom
        }
        if distanceFromBottom > 0.25 && distanceFromBottom <= nearBottomSettleThreshold && userWheelDirection != .up {
            return .chaseBottom
        }
        if distanceFromBottom > nearBottomSettleThreshold {
            return .detachFromBottom
        }
        return .keepAttachedAtRest
    }

    /// Pure auto-follow decision when the user releases a vertical scrollbar knob drag.
    nonisolated static func resolveKnobReleaseAction(
        distanceFromBottom: CGFloat,
        wasDetachedBeforeDrag: Bool,
        startOffsetY: CGFloat,
        endOffsetY: CGFloat,
        reattachThreshold: CGFloat = 8.0
    ) -> TimelineKnobReleaseAction {
        if distanceFromBottom > reattachThreshold {
            return .detachFromBottom
        }
        if endOffsetY < startOffsetY - 0.5 && distanceFromBottom > 2.0 {
            return .detachFromBottom
        }
        if wasDetachedBeforeDrag && endOffsetY <= startOffsetY + 0.5 {
            return .detachFromBottom
        }
        return .reattachAtBottom
    }

    /// Splits a timeline into an optional older lazy prefix and an eagerly measured recent tail so bottom scroll never drifts.
    nonisolated static func splitPrefixAndTailCount(
        totalTurns: Int,
        eagerTailThreshold: Int? = nil,
        eagerTailCount: Int? = nil,
        isFlatAlmaMode: Bool = false
    ) -> (lazyPrefixCount: Int, eagerStartIndex: Int) {
        guard totalTurns > 0 else { return (0, 0) }
        let resolvedThreshold = eagerTailThreshold ?? (isFlatAlmaMode ? flatEagerTailThreshold : 28)
        let resolvedTailCount = eagerTailCount ?? (isFlatAlmaMode ? flatEagerTailCount : 8)
        if totalTurns <= resolvedThreshold {
            return (0, 0)
        }
        let prefix = max(0, totalTurns - resolvedTailCount)
        return (prefix, prefix)
    }

    nonisolated static let initialWindowTurnCount = 6
    nonisolated static let flatInitialWindowTurnCount = 36
    nonisolated static let flatAdaptiveMinTurns = 12
    nonisolated static let flatAdaptiveItemBudget = 480
    nonisolated static let flatAdaptiveCharBudget = 180_000
    nonisolated static let loadMoreBatchCount = 10
    nonisolated static let flatLoadMoreBatchCount = 24
    nonisolated static let flatEagerTailThreshold = 40
    nonisolated static let flatEagerTailCount = 12
    nonisolated static let flatEagerTailRowCount = 96
    nonisolated static let flatEagerMaxRowCount = 144
    nonisolated static let flatEagerItemBudget = 160
    nonisolated static let flatEagerCharBudget = 60_000

    nonisolated static func initialWindowTurnCount(isFlatAlmaMode: Bool = false) -> Int {
        isFlatAlmaMode ? flatInitialWindowTurnCount : initialWindowTurnCount
    }

    nonisolated static func loadMoreBatchCount(isFlatAlmaMode: Bool = false) -> Int {
        isFlatAlmaMode ? flatLoadMoreBatchCount : loadMoreBatchCount
    }

    nonisolated private static func itemRenderChars(
        _ item: AgentTurnItem,
        hasStructuredMarkdown: inout Bool,
        hasStructuredThinking: inout Bool
    ) -> Int {
        switch item.kind {
        case .markdown(let text):
            if !text.isEmpty {
                hasStructuredMarkdown = true
                return text.utf8.count
            }
            return 0
        case .statusNote(let text, _), .error(let text):
            return text.utf8.count
        case .thinking(let text, _, _):
            hasStructuredThinking = true
            return min(text.utf8.count, 160)
        case .userSteerMessage(let text, _, _, _):
            return text.utf8.count
        case .toolCall(_, let title, _, _, _, _, _, _):
            return min(title.utf8.count, 120) + 80
        case .runtimeRequest(_, let title, let detail, _, _):
            return title.utf8.count + min(detail?.utf8.count ?? 0, 400)
        case .subagent(_, let title, _, _, _, _, _, let resultText, let errorMessage, _, _, _, _):
            return title.utf8.count + min(resultText?.utf8.count ?? 0, 600) + min(errorMessage?.utf8.count ?? 0, 400)
        }
    }

    private enum CoarseSegment {
        case activityGroup(stepCount: Int, hasExecution: Bool)
        case subagentGroup(count: Int)
        case item(index: Int, isMarkdown: Bool, isSubstantive: Bool, hasExecution: Bool, blocksFold: Bool)

        var containsExecutionWork: Bool {
            switch self {
            case .subagentGroup:
                return true
            case .activityGroup(_, let hasExecution):
                return hasExecution
            case .item(_, _, _, let hasExecution, _):
                return hasExecution
            }
        }
    }

    private struct CoarseHistoricalFold {
        let trailingSegments: [CoarseSegment]
        let firstVisibleItemIndex: Int
    }

    /// Pure O(items) coarse fold estimation mirroring `AlmaThreadTurnView.deriveHistoricalProcessFold` without
    /// invoking `AlmaTimelineSegment.group` or decoding tool call JSON on the main thread.
    private nonisolated static func deriveCoarseHistoricalFold(for turn: AgentTurnRecord) -> CoarseHistoricalFold? {
        guard !turn.status.isActive, turn.items.count >= 8 else { return nil }
        let hasStructuredMarkdown = turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return AlmaThreadTurnView.hasNonWhitespaceContent(text)
            }
            return false
        }
        let hasFallbackMarkdown = !hasStructuredMarkdown
            && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)

        var segments: [CoarseSegment] = []
        segments.reserveCapacity(16)
        var pendingSteps = 0
        var pendingHasExecution = false
        var pendingLoneItemIdx: Int?
        var pendingHasTool = false
        var pendingSubagents = 0

        func flushSubagents() {
            guard pendingSubagents > 0 else { return }
            segments.append(.subagentGroup(count: pendingSubagents))
            pendingSubagents = 0
        }

        func flushSteps() {
            guard pendingSteps > 0 else { return }
            if pendingSteps == 1, !pendingHasTool, let idx = pendingLoneItemIdx {
                segments.append(.item(index: idx, isMarkdown: false, isSubstantive: false, hasExecution: pendingHasExecution, blocksFold: false))
            } else {
                segments.append(.activityGroup(stepCount: pendingSteps, hasExecution: pendingHasExecution))
            }
            pendingSteps = 0
            pendingHasExecution = false
            pendingLoneItemIdx = nil
            pendingHasTool = false
        }

        for (index, item) in turn.items.enumerated() {
            switch item.kind {
            case .subagent:
                flushSteps()
                pendingSubagents += 1
            case .thinking:
                flushSubagents()
                if pendingSteps == 0 { pendingLoneItemIdx = index }
                pendingSteps += 1
            case .toolCall:
                flushSubagents()
                pendingSteps += 1
                pendingHasTool = true
                pendingHasExecution = true
            case .runtimeRequest(_, _, _, _, let resolution):
                if resolution != nil {
                    flushSubagents()
                    if pendingSteps == 0 { pendingLoneItemIdx = index }
                    pendingSteps += 1
                    pendingHasExecution = true
                } else {
                    flushSteps()
                    flushSubagents()
                    segments.append(.item(index: index, isMarkdown: false, isSubstantive: false, hasExecution: true, blocksFold: true))
                }
            case .markdown(let text):
                guard AlmaThreadTurnView.hasNonWhitespaceContent(text) else { continue }
                flushSteps()
                flushSubagents()
                segments.append(.item(
                    index: index,
                    isMarkdown: true,
                    isSubstantive: AlmaThreadTurnView.isSubstantiveReplyMarkdown(text),
                    hasExecution: false,
                    blocksFold: false
                ))
            case .statusNote(let text, _):
                guard AlmaThreadTurnView.hasNonWhitespaceContent(text) else { continue }
                flushSteps()
                flushSubagents()
                segments.append(.item(index: index, isMarkdown: false, isSubstantive: false, hasExecution: false, blocksFold: false))
            case .error, .userSteerMessage:
                flushSteps()
                flushSubagents()
                segments.append(.item(index: index, isMarkdown: false, isSubstantive: false, hasExecution: false, blocksFold: true))
            }
        }
        flushSteps()
        flushSubagents()

        guard segments.count >= 3 else { return nil }

        let splitIndex: Int
        if hasFallbackMarkdown {
            splitIndex = segments.count
        } else {
            var hasExecutionAfter = Array(repeating: false, count: segments.count)
            var seenExecution = false
            for idx in segments.indices.reversed() {
                hasExecutionAfter[idx] = seenExecution
                if segments[idx].containsExecutionWork {
                    seenExecution = true
                }
            }
            guard let firstReplyIdx = segments.indices.first(where: { idx in
                if case .item(_, let isMarkdown, let isSubstantive, _, _) = segments[idx], isMarkdown {
                    return isSubstantive || !hasExecutionAfter[idx]
                }
                return false
            }) else {
                return nil
            }
            splitIndex = firstReplyIdx
        }

        guard splitIndex >= 2 else { return nil }
        var stepCount = 0
        var activityGroupCount = 0
        for idx in 0..<splitIndex {
            switch segments[idx] {
            case .activityGroup(let count, _):
                activityGroupCount += 1
                stepCount += count
            case .subagentGroup(let count):
                stepCount += count
            case .item(_, _, _, _, let blocksFold):
                if blocksFold { return nil }
                stepCount += 1
            }
        }
        guard splitIndex >= 3 || activityGroupCount >= 2 || stepCount >= 8 else {
            return nil
        }

        let trailing = Array(segments[splitIndex...])
        let firstVisibleItemIndex: Int = {
            for seg in trailing {
                if case .item(let idx, _, _, _, _) = seg {
                    return idx
                }
            }
            return turn.items.count
        }()
        return CoarseHistoricalFold(trailingSegments: trailing, firstVisibleItemIndex: firstVisibleItemIndex)
    }

    /// Estimates the visible rendering cost `(itemCount, charCount)` of a single turn for window budgeting.
    /// In legacy card mode, counts folded historical preambles as a single summary row; in flat Alma mode,
    /// historical preambles stay expanded so every markdown block and activity cluster contributes its true weight.
    nonisolated static func turnRenderWeight(_ turn: AgentTurnRecord, isFlatAlmaMode: Bool = false) -> (items: Int, chars: Int) {
        if !isFlatAlmaMode, let fold = deriveCoarseHistoricalFold(for: turn) {
            var chars = turn.userMessage.utf8.count + 120
            var mountedItems = 1
            var hasTrailingMarkdown = false
            var hasTrailingThinking = false
            for segment in fold.trailingSegments {
                switch segment {
                case .item(let idx, _, _, _, _):
                    mountedItems += 1
                    chars += itemRenderChars(
                        turn.items[idx],
                        hasStructuredMarkdown: &hasTrailingMarkdown,
                        hasStructuredThinking: &hasTrailingThinking
                    )
                case .activityGroup(let stepCount, _):
                    mountedItems += 1
                    chars += 120 + stepCount * 24
                case .subagentGroup(let count):
                    mountedItems += 1
                    chars += count * 80
                }
            }
            if !hasTrailingMarkdown {
                chars += turn.assistantMarkdown.utf8.count
            }
            return (mountedItems, chars)
        }

        var chars = turn.userMessage.utf8.count
        var hasStructuredMarkdown = false
        var hasStructuredThinking = false

        if isFlatAlmaMode {
            var flatBlocks = 1 // user bubble
            var pendingSteps = 0

            func flushCluster() {
                guard pendingSteps > 0 else { return }
                flatBlocks += 1 + pendingSteps / 6
                pendingSteps = 0
            }

            for item in turn.items {
                chars += itemRenderChars(
                    item,
                    hasStructuredMarkdown: &hasStructuredMarkdown,
                    hasStructuredThinking: &hasStructuredThinking
                )
                switch item.kind {
                case .thinking, .toolCall:
                    pendingSteps += 1
                case .runtimeRequest(_, _, _, _, let resolution):
                    if resolution != nil {
                        pendingSteps += 1
                    } else {
                        flushCluster()
                        flatBlocks += 1
                    }
                case .markdown(let text):
                    if AlmaThreadTurnView.hasNonWhitespaceContent(text) {
                        flushCluster()
                        flatBlocks += 1
                    }
                case .statusNote(let text, _):
                    if AlmaThreadTurnView.hasNonWhitespaceContent(text) {
                        flushCluster()
                        flatBlocks += 1
                    }
                case .subagent, .userSteerMessage, .error:
                    flushCluster()
                    flatBlocks += 1
                }
            }
            flushCluster()

            if !hasStructuredMarkdown && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown) {
                chars += turn.assistantMarkdown.utf8.count
                flatBlocks += 1
            }
            if !hasStructuredThinking && AlmaThreadTurnView.hasNonWhitespaceContent(turn.thinkingText) {
                chars += min(turn.thinkingText.utf8.count, 160)
                flatBlocks += 1
            }
            return (flatBlocks, chars)
        }

        for item in turn.items {
            chars += itemRenderChars(
                item,
                hasStructuredMarkdown: &hasStructuredMarkdown,
                hasStructuredThinking: &hasStructuredThinking
            )
        }

        if !hasStructuredMarkdown {
            chars += turn.assistantMarkdown.utf8.count
        }
        if !hasStructuredThinking && !turn.thinkingText.isEmpty {
            chars += min(turn.thinkingText.utf8.count, 160)
        }
        return (turn.items.count, chars)
    }

    /// Resolves the window count when switching to a thread, preserving any larger manual expansion
    /// remembered for that thread while still expanding if background turns grew past an earlier small count.
    nonisolated static func resolvedInitialWindowTurnCount(
        for turns: [AgentTurnRecord],
        rememberedWindowCount: Int?,
        isFlatAlmaMode: Bool = false
    ) -> Int {
        guard !turns.isEmpty else { return initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode) }
        let adaptive = adaptiveInitialWindowTurnCount(for: turns, isFlatAlmaMode: isFlatAlmaMode)
        guard let rememberedWindowCount else { return adaptive }
        return min(turns.count, max(adaptive, rememberedWindowCount))
    }

    /// Keeps existing visible turns in view when new turns append to the active thread.
    nonisolated static func adjustedWindowCountForTurnCountChange(
        currentWindowCount: Int,
        oldTurnCount: Int,
        newTurnCount: Int,
        isFlatAlmaMode: Bool = false
    ) -> Int {
        let baseline = initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode)
        guard newTurnCount > 0 else { return baseline }
        guard newTurnCount > oldTurnCount else {
            return min(currentWindowCount, newTurnCount)
        }
        let delta = newTurnCount - oldTurnCount
        return min(newTurnCount, max(currentWindowCount + delta, min(newTurnCount, baseline)))
    }

    /// Computes a volume-bounded initial turn window so opening a thread with mega-turns does not mount
    /// hundreds of tool cards and markdown blocks all at once.
    nonisolated static func adaptiveInitialWindowTurnCount(
        for turns: [AgentTurnRecord],
        maxTurns: Int? = nil,
        itemBudget: Int? = nil,
        charBudget: Int? = nil,
        minTurns: Int? = nil,
        isFlatAlmaMode: Bool = false
    ) -> Int {
        guard !turns.isEmpty else { return 0 }
        let resolvedMaxTurns = maxTurns ?? initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode)
        let resolvedItemBudget = itemBudget ?? (isFlatAlmaMode ? flatAdaptiveItemBudget : 60)
        let resolvedCharBudget = charBudget ?? (isFlatAlmaMode ? flatAdaptiveCharBudget : 24_000)
        let resolvedMinTurns = minTurns ?? (isFlatAlmaMode ? flatAdaptiveMinTurns : 2)
        let upperBound = min(turns.count, max(1, resolvedMaxTurns))
        let floorCount = min(upperBound, max(1, resolvedMinTurns))

        var accumulatedItems = 0
        var accumulatedChars = 0
        var count = 0

        for turn in turns.reversed() {
            let weight = turnRenderWeight(turn, isFlatAlmaMode: isFlatAlmaMode)
            let nextItems = accumulatedItems + weight.items
            let nextChars = accumulatedChars + weight.chars

            if count >= floorCount && (nextItems > resolvedItemBudget || nextChars > resolvedCharBudget) {
                break
            }
            if count >= 1 && (nextItems > resolvedItemBudget * 2 || nextChars > resolvedCharBudget * 2) {
                break
            }

            accumulatedItems = nextItems
            accumulatedChars = nextChars
            count += 1
            if count >= upperBound {
                break
            }
        }
        return max(1, count)
    }

    /// Splits a visible turn slice into an older `LazyVStack` prefix and a small eager tail based on both turn count and item/char budget.
    nonisolated static func splitWindowPrefixAndTailCount(
        for turns: ArraySlice<AgentTurnRecord>,
        eagerTailThreshold: Int? = nil,
        eagerTailCount: Int? = nil,
        eagerItemBudget: Int? = nil,
        eagerCharBudget: Int? = nil,
        isFlatAlmaMode: Bool = false
    ) -> (lazyPrefixCount: Int, eagerStartIndex: Int) {
        let total = turns.count
        guard total > 2 else { return (0, 0) }

        let resolvedThreshold = eagerTailThreshold ?? (isFlatAlmaMode ? flatEagerTailThreshold : 28)
        let resolvedTailCount = eagerTailCount ?? (isFlatAlmaMode ? flatEagerTailCount : 8)
        let resolvedItemBudget = eagerItemBudget ?? (isFlatAlmaMode ? flatEagerItemBudget : 24)
        let resolvedCharBudget = eagerCharBudget ?? (isFlatAlmaMode ? flatEagerCharBudget : 10_000)

        let candidateTailCount = total > resolvedThreshold ? min(resolvedTailCount, total) : total
        let candidateSlice = turns.suffix(candidateTailCount)
        var totalItems = 0
        var totalChars = 0
        for turn in candidateSlice {
            let w = turnRenderWeight(turn, isFlatAlmaMode: isFlatAlmaMode)
            totalItems += w.items
            totalChars += w.chars
            if totalItems > resolvedItemBudget || totalChars > resolvedCharBudget {
                // Keep only the latest 2 turns eager for bottom scroll stability; move older turns in the window to LazyVStack.
                let prefix = max(0, total - 2)
                return (prefix, prefix)
            }
        }
        if total > resolvedThreshold {
            let prefix = max(0, total - resolvedTailCount)
            return (prefix, prefix)
        }
        return (0, 0)
    }

    /// Keeps the lazy/eager boundary sticky: appends and streaming growth only extend the eager tail, so mounted rows
    /// are never re-parented (which would rebuild them and shake the layout). The boundary is only re-derived when the
    /// previous anchor left the window, and rebased in one batch when the eager tail grows past `maxEagerTailCount`.
    nonisolated static func resolvedStickyEagerStartIndex(
        previousEagerStartIndex: Int?,
        windowRange: Range<Int>,
        maxEagerTailCount: Int? = nil,
        rebasedEagerTailCount: Int? = nil,
        isFlatAlmaMode: Bool = false,
        naturalEagerStartIndex: () -> Int
    ) -> Int {
        guard !windowRange.isEmpty else { return windowRange.lowerBound }
        guard let previous = previousEagerStartIndex, windowRange.contains(previous) else {
            return naturalEagerStartIndex()
        }
        let resolvedMaxEagerTailCount = maxEagerTailCount ?? (isFlatAlmaMode ? 18 : 12)
        let resolvedRebasedTailCount = rebasedEagerTailCount ?? (isFlatAlmaMode ? 8 : 4)
        if windowRange.upperBound - previous <= resolvedMaxEagerTailCount {
            return previous
        }
        return max(windowRange.lowerBound, windowRange.upperBound - max(1, resolvedRebasedTailCount))
    }

    /// Returns true once timeline content height reaches or exceeds the viewport height.
    nonisolated static func hasContentFilledViewport(
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tolerance: CGFloat = 2
    ) -> Bool {
        guard viewportHeight > 1 else { return false }
        return contentHeight >= viewportHeight - tolerance
    }

    /// Pins the active running trace footer at the viewport bottom once content has filled the screen and auto-follow is active.
    nonisolated static func shouldPinActiveTraceFooter(
        lastTurn: AgentTurnRecord?,
        isNearBottom: Bool,
        hasContentReachedBottom: Bool
    ) -> Bool {
        guard let lastTurn,
              lastTurn.status.isActive,
              lastTurn.trace != nil,
              isNearBottom,
              hasContentReachedBottom else {
            return false
        }
        return true
    }

    /// Resolves both the pinned overlay footer ID and the scroller follow mode for the active timeline state.
    nonisolated static func resolveFooterPinningDecision(
        isSlotVisible: Bool,
        isThreadRunning: Bool,
        lastTurn: AgentTurnRecord?,
        isNearBottom: Bool,
        isUserDetachedFromBottom: Bool,
        hasContentReachedBottom: Bool
    ) -> TimelineFooterPinningDecision {
        let nearAndAttached = isNearBottom && !isUserDetachedFromBottom
        let isActiveTraceTurn = isSlotVisible && (lastTurn?.status.isActive == true && lastTurn?.trace != nil)
        let shouldPin = isActiveTraceTurn
            && shouldPinActiveTraceFooter(
                lastTurn: lastTurn,
                isNearBottom: nearAndAttached,
                hasContentReachedBottom: hasContentReachedBottom
            )
        let nextPinnedID: UUID? = shouldPin ? lastTurn?.id : nil
        let isStreamingTurn = isSlotVisible
            && (isThreadRunning || (lastTurn?.status.isActive == true))
        let hasPinnedOverlayActive = (nextPinnedID != nil)
        // Once content fills the screen during an active stream, continuously lock the bottom even before `trace` is populated
        // so the inline boundary never drops below the fold for a frame.
        let isContinuousBottomPinEnabled = (hasPinnedOverlayActive || (isStreamingTurn && hasContentReachedBottom)) && nearAndAttached
        let isAutoChaseBottomOnResizeEnabled = !hasPinnedOverlayActive && !hasContentReachedBottom && isStreamingTurn && nearAndAttached
        return TimelineFooterPinningDecision(
            pinnedTurnID: nextPinnedID,
            hasPinnedOverlayActive: hasPinnedOverlayActive,
            isContinuousBottomPinEnabled: isContinuousBottomPinEnabled,
            isAutoChaseBottomOnResizeEnabled: isAutoChaseBottomOnResizeEnabled
        )
    }

    /// Chooses the single synchronous scroll action on `documentView` resize so collapse stays flush,
    /// under-full content grows downward, and full-screen growth never pushes the status bar down for a frame.
    nonisolated static func resolveDocumentResizeScrollAction(
        isUserDetachedFromBottom: Bool,
        isDraggingScrollerKnob: Bool,
        isUserLiveScrolling: Bool,
        isContentFull: Bool,
        crossedFullThreshold: Bool,
        docHeightDelta: CGFloat,
        isSynchronousFollowActive: Bool,
        isContinuousBottomPinEnabled: Bool,
        isAutoChaseBottomOnResizeEnabled: Bool,
        hasPinnedOverlayActive: Bool,
        isChaseTimerActive: Bool,
        smoothGlideDeltaThreshold: CGFloat = 24.0,
        minChaseLineDelta: CGFloat = 8.0,
        allowSmoothSmallContractionChase: Bool = false
    ) -> TimelineDocumentResizeAction {
        if isDraggingScrollerKnob {
            return .none
        }
        if isUserDetachedFromBottom {
            if !isUserLiveScrolling, docHeightDelta < -0.5 {
                return .clampIfOvershot
            }
            return .none
        }
        if docHeightDelta < -0.5 {
            if !isUserLiveScrolling {
                if allowSmoothSmallContractionChase,
                   isContentFull,
                   !isSynchronousFollowActive,
                   docHeightDelta >= -12.0 {
                    return .chaseBottomCriticallyDamped
                }
                return .pinToBottomImmediately
            }
            return .clampIfOvershot
        }
        if !isContentFull {
            return .clampIfOvershot
        }
        if isSynchronousFollowActive {
            return .pinToBottomImmediately
        }
        if crossedFullThreshold && isContinuousBottomPinEnabled && !hasPinnedOverlayActive {
            // Snap once on the exact frame content crosses the viewport floor if the legacy pinned overlay isn't up yet,
            // immediately activating the pinned footer so all subsequent streaming lines glide smoothly upward.
            return .pinToBottomImmediately
        }
        if isContinuousBottomPinEnabled || isAutoChaseBottomOnResizeEnabled {
            if docHeightDelta >= minChaseLineDelta || (isChaseTimerActive && docHeightDelta >= -0.5) {
                return .chaseBottomCriticallyDamped
            }
            return .none
        }
        return .clampIfOvershot
    }

    /// Determines whether switching to `thread` should immediately show a lightweight loading screen
    /// and prewarm markdown blocks off the main thread before mounting the timeline.
    nonisolated static func needsDeferredHydration(for thread: AgentThreadRecord) -> Bool {
        guard !thread.turns.isEmpty else { return false }
        if thread.turns.count > 4 { return true }
        var weight = 0
        for turn in thread.turns {
            weight += turn.assistantMarkdown.utf8.count + turn.userMessage.utf8.count + turn.items.count * 220
            if weight > 6_000 { return true }
        }
        return false
    }

    /// Computes the tail-first visible turn slice so opening a long conversation only mounts the latest turns initially.
    nonisolated static func visibleWindowRange(totalTurns: Int, windowCount: Int) -> Range<Int> {
        guard totalTurns > 0 else { return 0..<0 }
        let clamped = max(1, min(totalTurns, windowCount))
        return (totalTurns - clamped)..<totalTurns
    }

    /// Heuristic height estimate inspired by Alma's `Whi`: accounts for CJK visual width, wrapped lines, code fences,
    /// tables, tool calls, thinking blocks, steers, subagents, and image attachments for accurate long-distance jumps.
    nonisolated static func estimatedMarkdownBlockHeight(_ text: String, maxWidth: CGFloat? = nil) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let safeW = max(240, maxWidth ?? 680)
        let colsPerLine = max(24.0, Double(safeW) / 7.6)
        var wrappedLines = 0
        var fenceDelimiters = 0
        var tableLines = 0
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenceDelimiters += 1
            } else if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                tableLines += 1
            }
            var cols = 0.0
            for scalar in line.unicodeScalars {
                let v = scalar.value
                let isWide = (v >= 0x2E80 && v <= 0x9FFF)
                    || (v >= 0xF900 && v <= 0xFAFF)
                    || (v >= 0xFF00 && v <= 0xFFEF)
                    || (v >= 0x3000 && v <= 0x303F)
                cols += isWide ? 1.85 : 1.0
            }
            wrappedLines += max(1, Int(ceil(cols / colsPerLine)))
        }
        let fencePairs = max(0, fenceDelimiters / 2)
        let extraTableHeight = CGFloat(tableLines) * 12
        return max(24, CGFloat(wrappedLines) * 21 + CGFloat(fencePairs) * 44 + extraTableHeight + 12)
    }

    nonisolated static func estimatedBubbleHeight(text: String, attachments: [ChatAttachment], basePadding: CGFloat) -> CGFloat {
        let lines = max(1, max(text.components(separatedBy: .newlines).count, Int(ceil(Double(text.count) / 72.0))))
        let imageCount = attachments.filter { $0.kind == .image }.count
        let fileCount = attachments.count - imageCount
        return basePadding + CGFloat(lines) * 20 + CGFloat(imageCount) * 220 + CGFloat(fileCount) * 32
    }

    nonisolated static func estimatedItemHeight(_ kind: AgentTurnItem.Kind) -> CGFloat {
        switch kind {
        case .markdown(let text):
            return estimatedMarkdownBlockHeight(text) + 10
        case .toolCall:
            return 40
        case .thinking(let text, _, _):
            let lines = min(12, max(1, text.count / 120))
            return 42 + CGFloat(lines) * 18
        case .userSteerMessage(let text, _, let attachments, _):
            return estimatedBubbleHeight(text: text, attachments: attachments, basePadding: 52)
        case .subagent:
            return 64
        case .runtimeRequest:
            return 84
        case .statusNote, .error:
            return 44
        }
    }

    nonisolated static func estimatedRenderHeight(for turn: AgentTurnRecord, isFlatAlmaMode: Bool = false) -> CGFloat {
        var total = estimatedBubbleHeight(text: turn.userMessage, attachments: turn.attachments, basePadding: 44)
        var hasStructuredMarkdown = false
        if isFlatAlmaMode {
            var pendingActivityCount = 0
            func flushActivityCluster(isTrailing: Bool) {
                guard pendingActivityCount > 0 else { return }
                if turn.status.isActive && isTrailing {
                    total += min(220, 44 + CGFloat(pendingActivityCount) * 26)
                } else {
                    total += 40
                }
                pendingActivityCount = 0
            }
            for (idx, item) in turn.items.enumerated() {
                let isLastItem = (idx == turn.items.count - 1)
                switch item.kind {
                case .thinking, .toolCall:
                    pendingActivityCount += 1
                    if isLastItem {
                        flushActivityCluster(isTrailing: true)
                    }
                case .runtimeRequest(_, _, _, _, let resolution):
                    if resolution != nil {
                        pendingActivityCount += 1
                        if isLastItem {
                            flushActivityCluster(isTrailing: true)
                        }
                    } else {
                        flushActivityCluster(isTrailing: false)
                        total += estimatedItemHeight(item.kind)
                    }
                case .markdown(let text):
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        hasStructuredMarkdown = true
                        flushActivityCluster(isTrailing: false)
                    }
                    total += estimatedItemHeight(item.kind)
                default:
                    flushActivityCluster(isTrailing: false)
                    total += estimatedItemHeight(item.kind)
                }
            }
            flushActivityCluster(isTrailing: true)
        } else {
            for item in turn.items {
                if case .markdown(let text) = item.kind, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasStructuredMarkdown = true
                }
                total += estimatedItemHeight(item.kind)
            }
        }
        if !hasStructuredMarkdown && !turn.assistantMarkdown.isEmpty {
            total += estimatedMarkdownBlockHeight(turn.assistantMarkdown) + 10
        }
        total += turn.changedFiles.isEmpty ? 36 : 76
        return min(30_000, max(48, total))
    }

    /// Resolves whether a timeline click jump should snap (`reduceMotion`), glide directly over a bounded
    /// short/medium span, or pre-position to `leadDistance` before gliding cleanly at manual-flick velocity.
    nonisolated static func resolveTimelineJumpPlan(
        currentOffsetY: CGFloat,
        estimatedTargetOffsetY: CGFloat,
        exactMountedTargetOffsetY: CGFloat?,
        viewportHeight: CGFloat,
        maxOffsetY: CGFloat,
        reduceMotion: Bool
    ) -> TimelineJumpPlan {
        let safeViewport = max(1, viewportHeight)
        let safeMaxOffset = max(0, maxOffsetY)
        let resolvedTarget = min(max(0, exactMountedTargetOffsetY ?? estimatedTargetOffsetY), safeMaxOffset)
        let farThreshold = max(CGFloat(1000), safeViewport * 1.45)
        let leadDistance = min(CGFloat(1350), max(CGFloat(720), safeViewport * 1.45))

        if reduceMotion {
            return TimelineJumpPlan(
                mode: .immediateSnap,
                prepositionOffsetY: nil,
                initialTargetOffsetY: resolvedTarget,
                leadDistance: leadDistance,
                farThreshold: farThreshold
            )
        }

        let distance = abs(resolvedTarget - currentOffsetY)
        if distance > farThreshold {
            let prepOffset: CGFloat = resolvedTarget < currentOffsetY
                ? min(currentOffsetY, resolvedTarget + leadDistance)
                : max(currentOffsetY, resolvedTarget - leadDistance)
            let clampedPrep = min(max(0, prepOffset), safeMaxOffset)
            if abs(clampedPrep - currentOffsetY) > 24.0 && abs(resolvedTarget - clampedPrep) > 24.0 {
                return TimelineJumpPlan(
                    mode: .prepositionThenGlide,
                    prepositionOffsetY: clampedPrep,
                    initialTargetOffsetY: resolvedTarget,
                    leadDistance: leadDistance,
                    farThreshold: farThreshold
                )
            }
        }

        return TimelineJumpPlan(
            mode: .directGlide,
            prepositionOffsetY: nil,
            initialTargetOffsetY: resolvedTarget,
            leadDistance: leadDistance,
            farThreshold: farThreshold
        )
    }

    /// Estimates a top-down Y offset for a turn whose `LazyVStack` anchor is not mounted yet,
    /// anchoring linearly by measured heights or heuristic render weights between known mounted neighbors.
    nonisolated static func estimatedTopOffsetY(
        forTurnIndex targetIndex: Int,
        windowRange: Range<Int>,
        turns: [AgentTurnRecord],
        mountedOffsetsByTurnID: [UUID: CGFloat],
        measuredHeightsByTurnID: [UUID: CGFloat] = [:],
        documentHeight: CGFloat,
        verticalPadding: CGFloat = 14,
        isFlatAlmaMode: Bool = false
    ) -> CGFloat {
        guard !windowRange.isEmpty, turns.indices.contains(targetIndex) else { return max(0, verticalPadding) }
        let clampedTarget = min(max(targetIndex, windowRange.lowerBound), windowRange.upperBound - 1)
        if clampedTarget == windowRange.lowerBound {
            return max(0, verticalPadding)
        }
        if let exact = mountedOffsetsByTurnID[turns[clampedTarget].id] {
            return max(0, exact)
        }

        let weights: [CGFloat] = turns.map { turn in
            measuredHeightsByTurnID[turn.id] ?? estimatedRenderHeight(for: turn, isFlatAlmaMode: isFlatAlmaMode)
        }

        func weightSum(_ range: Range<Int>) -> CGFloat {
            guard !range.isEmpty else { return 0 }
            var total: CGFloat = 0
            for idx in range {
                total += weights[idx]
            }
            return total
        }

        var prevMountedIndex: Int?
        var nextMountedIndex: Int?
        for idx in stride(from: clampedTarget - 1, through: windowRange.lowerBound, by: -1) {
            if mountedOffsetsByTurnID[turns[idx].id] != nil {
                prevMountedIndex = idx
                break
            }
        }
        for idx in (clampedTarget + 1)..<windowRange.upperBound {
            if mountedOffsetsByTurnID[turns[idx].id] != nil {
                nextMountedIndex = idx
                break
            }
        }

        if let prevIdx = prevMountedIndex, let nextIdx = nextMountedIndex,
           let prevY = mountedOffsetsByTurnID[turns[prevIdx].id],
           let nextY = mountedOffsetsByTurnID[turns[nextIdx].id] {
            let span = max(1, weightSum(prevIdx..<nextIdx))
            let ratio = min(1, max(0, weightSum(prevIdx..<clampedTarget) / span))
            return max(0, prevY + (nextY - prevY) * ratio)
        }

        if let nextIdx = nextMountedIndex,
           let nextY = mountedOffsetsByTurnID[turns[nextIdx].id] {
            let floorY = min(nextY, max(0, verticalPadding))
            let span = max(1, weightSum(windowRange.lowerBound..<nextIdx))
            let ratio = min(1, max(0, weightSum(windowRange.lowerBound..<clampedTarget) / span))
            return max(0, floorY + (nextY - floorY) * ratio)
        }

        if let prevIdx = prevMountedIndex,
           let prevY = mountedOffsetsByTurnID[turns[prevIdx].id] {
            let ceilY = max(prevY, documentHeight)
            let span = max(1, weightSum(prevIdx..<windowRange.upperBound))
            let ratio = min(1, max(0, weightSum(prevIdx..<clampedTarget) / span))
            return max(0, prevY + (ceilY - prevY) * ratio)
        }

        let floorY = max(0, verticalPadding)
        let ceilY = max(floorY, documentHeight)
        let span = max(1, weightSum(windowRange))
        let ratio = min(1, max(0, weightSum(windowRange.lowerBound..<clampedTarget) / span))
        return max(0, floorY + (ceilY - floorY) * ratio)
    }

    /// Estimates a top-down Y offset for a `MinimapUserMarker` (supporting both turn headers and mid-turn `.userSteerMessage` items).
    nonisolated static func estimatedTopOffsetY(
        forMarker marker: MinimapUserMarker,
        windowRange: Range<Int>,
        turns: [AgentTurnRecord],
        mountedOffsetsByTargetID: [UUID: CGFloat],
        measuredHeightsByTurnID: [UUID: CGFloat] = [:],
        documentHeight: CGFloat,
        verticalPadding: CGFloat = 14,
        isFlatAlmaMode: Bool = false
    ) -> CGFloat {
        if let exact = mountedOffsetsByTargetID[marker.scrollTargetID] {
            return max(0, exact)
        }
        guard turns.indices.contains(marker.turnIndex) else {
            return max(0, verticalPadding)
        }
        let turnStartY = estimatedTopOffsetY(
            forTurnIndex: marker.turnIndex,
            windowRange: windowRange,
            turns: turns,
            mountedOffsetsByTurnID: mountedOffsetsByTargetID,
            measuredHeightsByTurnID: measuredHeightsByTurnID,
            documentHeight: documentHeight,
            verticalPadding: verticalPadding,
            isFlatAlmaMode: isFlatAlmaMode
        )
        if marker.scrollTargetID == marker.turnID {
            return turnStartY
        }

        let turn = turns[marker.turnIndex]
        let headerHeight = estimatedBubbleHeight(text: turn.userMessage, attachments: turn.attachments, basePadding: 44)
        var cumulativeBeforeSteer = headerHeight
        var totalEstimate = headerHeight
        var foundSteer = false
        for item in turn.items {
            if item.id == marker.scrollTargetID {
                foundSteer = true
            }
            let h = estimatedItemHeight(item.kind)
            if !foundSteer {
                cumulativeBeforeSteer += h
            }
            totalEstimate += h
        }
        let fallbackTurnHeight = measuredHeightsByTurnID[turn.id] ?? estimatedRenderHeight(for: turn, isFlatAlmaMode: isFlatAlmaMode)
        let turnEndY: CGFloat
        if marker.turnIndex + 1 < windowRange.upperBound {
            turnEndY = mountedOffsetsByTargetID[turns[marker.turnIndex + 1].id]
                ?? estimatedTopOffsetY(
                    forTurnIndex: marker.turnIndex + 1,
                    windowRange: windowRange,
                    turns: turns,
                    mountedOffsetsByTurnID: mountedOffsetsByTargetID,
                    measuredHeightsByTurnID: measuredHeightsByTurnID,
                    documentHeight: documentHeight,
                    verticalPadding: verticalPadding,
                    isFlatAlmaMode: isFlatAlmaMode
                )
        } else {
            let capEnd = documentHeight > 1 ? min(documentHeight, turnStartY + fallbackTurnHeight) : (turnStartY + fallbackTurnHeight)
            turnEndY = max(turnStartY + 1, capEnd)
        }
        let turnSpan = max(fallbackTurnHeight, turnEndY - turnStartY)
        let fraction = min(0.95, max(0, cumulativeBeforeSteer / max(1, totalEstimate)))
        let trimmedEstimate = max(0, turnStartY + turnSpan * fraction)
        if foundSteer {
            return trimmedEstimate
        }
        if marker.scrollTargetID == AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turn.id) {
            let fallbackFraction: CGFloat = totalEstimate > headerHeight ? 0.65 : 0.45
            return max(0, turnStartY + turnSpan * fallbackFraction)
        }
        return turnStartY
    }

    /// Extracts visible markdown strings from `range` so `MarkdownBlockCache` can prewarm off-main-thread.
    /// Set `prioritizeNewestFirst` when opening at the bottom of a conversation so turns immediately above
    /// the viewport warm before older history.
    nonisolated static func collectMarkdowns(
        in range: Range<Int>,
        for thread: AgentThreadRecord,
        isFlatAlmaMode: Bool = false,
        prioritizeNewestFirst: Bool = false
    ) -> [String] {
        guard !range.isEmpty else { return [] }
        var texts: [String] = []
        texts.reserveCapacity(range.count * 2)
        func appendTurn(_ idx: Int) {
            guard thread.turns.indices.contains(idx) else { return }
            let turn = thread.turns[idx]
            let firstVisibleIdx = isFlatAlmaMode ? 0 : (deriveCoarseHistoricalFold(for: turn)?.firstVisibleItemIndex ?? 0)
            var hasStructuredMarkdown = false
            for (itemIdx, item) in turn.items.enumerated() {
                if case .markdown(let md) = item.kind, AlmaThreadTurnView.hasNonWhitespaceContent(md) {
                    hasStructuredMarkdown = true
                    if itemIdx >= firstVisibleIdx {
                        texts.append(md)
                    }
                }
            }
            if !hasStructuredMarkdown, AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown) {
                texts.append(turn.assistantMarkdown)
            }
        }
        if prioritizeNewestFirst {
            for idx in range.reversed() {
                appendTurn(idx)
            }
        } else {
            for idx in range {
                appendTurn(idx)
            }
        }
        return texts
    }

    /// Extracts visible markdown strings from the initial tail window so `MarkdownBlockCache` can prewarm off-main-thread.
    /// Avoids double-collecting `turn.assistantMarkdown` when structured `.markdown` items exist and skips folded preambles.
    nonisolated static func collectTailMarkdowns(
        for thread: AgentThreadRecord,
        windowCount: Int? = nil,
        isFlatAlmaMode: Bool = false
    ) -> [String] {
        let resolvedWindowCount = windowCount ?? initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode)
        let range = visibleWindowRange(totalTurns: thread.turns.count, windowCount: resolvedWindowCount)
        return collectMarkdowns(in: range, for: thread, isFlatAlmaMode: isFlatAlmaMode)
    }

    /// Returns `true` when all visible markdown payloads in the target tail window are already warm in `MarkdownBlockCache`,
    /// allowing instant synchronous mount without flashing a loading screen or sleeping a frame.
    nonisolated static func isTailWindowWarm(
        for thread: AgentThreadRecord,
        windowCount: Int,
        isFlatAlmaMode: Bool = false
    ) -> Bool {
        let markdowns = collectTailMarkdowns(for: thread, windowCount: windowCount, isFlatAlmaMode: isFlatAlmaMode)
        guard !markdowns.isEmpty else { return false }
        return markdowns.allSatisfy { MarkdownBlockCache.shared.isCached($0) }
    }

    /// Prewarms markdown blocks and segment grouping for an arbitrary turn range off the main thread.
    nonisolated static func prewarmTurns(
        in range: Range<Int>,
        thread: AgentThreadRecord,
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        mermaidTextStyle: MermaidTextStyle = .default,
        isFlatAlmaMode: Bool = false,
        prioritizeNewestFirst: Bool = false,
        typography: MarkdownTypographyStyle? = nil
    ) {
        guard !Task.isCancelled, !range.isEmpty else { return }
        let markdowns = collectMarkdowns(
            in: range,
            for: thread,
            isFlatAlmaMode: isFlatAlmaMode,
            prioritizeNewestFirst: prioritizeNewestFirst
        )
        if !markdowns.isEmpty, !Task.isCancelled {
            if isFlatAlmaMode {
                for md in markdowns {
                    if Task.isCancelled { return }
                    _ = AlmaWebMarkdownRenderer.renderMarkdownHTML(
                        md,
                        repoRootPath: repoRootPath,
                        isStreaming: false,
                        mermaidAvailableWidth: mermaidAvailableWidth,
                        mermaidTextStyle: mermaidTextStyle
                    )
                }
            } else {
                MarkdownBlockCache.shared.prewarm(
                    markdowns: markdowns,
                    repoRootPath: repoRootPath,
                    mermaidAvailableWidth: mermaidAvailableWidth,
                    mermaidTextStyle: mermaidTextStyle,
                    typography: typography
                )
            }
        }

        let orderedIndices: [Int] = prioritizeNewestFirst ? Array(range.reversed()) : Array(range)
        for idx in orderedIndices where thread.turns.indices.contains(idx) {
            if Task.isCancelled { return }
            let turn = thread.turns[idx]
            if !turn.status.isActive {
                let hasStructuredMarkdown = turn.items.contains {
                    if case .markdown(let text) = $0.kind {
                        return AlmaThreadTurnView.hasNonWhitespaceContent(text)
                    }
                    return false
                }
                let hasFallbackMarkdown = !hasStructuredMarkdown
                    && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
                _ = AlmaTimelineSegment.group(
                    turn.items,
                    isTurnActive: false,
                    hasAssistantMarkdownFallback: hasFallbackMarkdown,
                    toolDisclosureMode: toolDisclosureMode
                )
            }
        }
    }

    /// Prewarms markdown blocks, repo path link rewriting, inline rich parsing, syntax lexer spans, Mermaid layouts,
    /// table column widths, and segment grouping off the main thread (newest-first so upward scrolling hits warm caches).
    nonisolated static func prewarmTimelineWindow(
        for thread: AgentThreadRecord,
        windowCount: Int,
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        mermaidTextStyle: MermaidTextStyle = .default,
        isFlatAlmaMode: Bool = false,
        typography: MarkdownTypographyStyle? = nil
    ) {
        guard !Task.isCancelled else { return }
        let range = visibleWindowRange(totalTurns: thread.turns.count, windowCount: windowCount)
        prewarmTurns(
            in: range,
            thread: thread,
            repoRootPath: repoRootPath,
            mermaidAvailableWidth: mermaidAvailableWidth,
            toolDisclosureMode: toolDisclosureMode,
            mermaidTextStyle: mermaidTextStyle,
            isFlatAlmaMode: isFlatAlmaMode,
            prioritizeNewestFirst: true,
            typography: typography
        )
    }

    /// Computes bottom dock insets separately for floating overlays and the timeline scroll area.
    /// Pending attachment strips float above the composer without altering `timelineBottomOverlayInset`.
    nonisolated static func resolveDockInsets(
        composerDockHeight: CGFloat,
        queuedStripHeight: CGFloat = 0,
        hasQueuedStrip: Bool = false,
        queuedGap: CGFloat = 6,
        attachmentStripHeight: CGFloat,
        hasPendingAttachments: Bool,
        attachmentGap: CGFloat = 8,
        taskStepsOverlayHeight: CGFloat,
        taskStepsGap: CGFloat = 8
    ) -> AgentComposerDockInsets {
        let baseDock = composerDockHeight
            + (hasQueuedStrip && queuedStripHeight > 0 ? queuedStripHeight + queuedGap : 0)
        let plusAttachments = baseDock
            + (hasPendingAttachments && attachmentStripHeight > 0 ? attachmentStripHeight + attachmentGap : 0)
        let taskStepsReserve = taskStepsOverlayHeight > 0 ? taskStepsOverlayHeight + taskStepsGap : 0
        return AgentComposerDockInsets(
            taskStepsDockHeight: plusAttachments,
            floatingQuestionDockHeight: plusAttachments + taskStepsReserve,
            timelineBottomOverlayInset: baseDock + taskStepsReserve
        )
    }

    /// Only finished (non-running), active (non-settled, non-archived) threads keep a remembered scroll offset.
    nonisolated static func isScrollMemoryEligible(for thread: AgentThreadRecord) -> Bool {
        !thread.isRunning && !thread.isSettled && !thread.isArchived
    }

    nonisolated static func shouldRestoreSavedScroll(
        for thread: AgentThreadRecord,
        memory: AgentWorkspaceViewModel.TimelineScrollMemory?,
        hasTimelineJump: Bool
    ) -> Bool {
        guard !hasTimelineJump, isScrollMemoryEligible(for: thread), let memory else {
            return false
        }
        return !memory.wasAtBottom
    }

    /// Detects SwiftUI `ScrollView` / `LazyVStack` landing in blank space below content after an active block collapses.
    nonisolated static func isViewportStrandedBelowContent(
        contentFrame: CGRect,
        viewportHeight: CGFloat,
        tolerance: CGFloat = 8
    ) -> Bool {
        guard !contentFrame.isNull, viewportHeight > 1 else { return false }
        return contentFrame.minY < -tolerance && contentFrame.maxY < (viewportHeight - tolerance)
    }

    /// Returns a clamped clip origin Y when `currentOriginY` extends past document bounds (e.g. after completion collapse), or `nil` if already inside bounds.
    nonisolated static func clampedOriginYIfOvershot(
        currentOriginY: CGFloat,
        documentBounds: CGRect,
        viewportHeight: CGFloat,
        isFlipped: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        tolerance: CGFloat = 0.5
    ) -> CGFloat? {
        guard viewportHeight > 1 else { return nil }
        let minValidY = isFlipped ? (documentBounds.minY - topInset) : (documentBounds.minY - bottomInset)
        let maxValidY = max(
            minValidY,
            isFlipped
                ? (documentBounds.maxY + bottomInset - viewportHeight)
                : (documentBounds.maxY + topInset - viewportHeight)
        )
        if currentOriginY > maxValidY + tolerance {
            return maxValidY
        }
        if currentOriginY < minValidY - tolerance {
            return minValidY
        }
        return nil
    }

    /// Evaluates whether a key-down event (`Esc` or `i`) while session content is focused should move focus to the composer.
    nonisolated static func shouldToggleFocusToComposer(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        hasActiveSelection: Bool,
        hasActiveOverlay: Bool,
        hasAttachedSheet: Bool,
        isEditableTextResponder: Bool,
        isResponderInSessionContent: Bool,
        hasComposer: Bool
    ) -> Bool {
        let activeModifiers = modifierFlags.intersection([.command, .option, .control, .shift])
        let isEscape = keyCode == 53
        let isInsertKey = !isEscape && (charactersIgnoringModifiers?.lowercased() == "i")
        guard isEscape || isInsertKey else { return false }
        guard activeModifiers.isEmpty,
              hasComposer,
              !hasMarkedText,
              !hasActiveOverlay,
              !hasAttachedSheet,
              !isEditableTextResponder,
              isResponderInSessionContent else {
            return false
        }
        if isEscape && hasActiveSelection {
            return false
        }
        return true
    }

    /// Resolves the target marker index when stepping to the next (`J`) or previous (`K`) timeline node.
    nonisolated static func resolvedAdjacentTimelineMarkerIndex(
        currentActiveIndex: Int?,
        markerCount: Int,
        action: AlmaScrollKeyAction
    ) -> Int? {
        guard markerCount > 0 else { return nil }
        switch action {
        case .nextTimelineNode:
            if let current = currentActiveIndex {
                return min(markerCount - 1, max(0, current + 1))
            }
            return 0
        case .previousTimelineNode:
            if let current = currentActiveIndex {
                return max(0, min(markerCount - 1, current - 1))
            }
            return markerCount - 1
        default:
            return nil
        }
    }

    /// Resolves a marker index from an active timeline target UUID, preferring exact `scrollTargetID` (steer/header) before `turnID`.
    nonisolated static func resolvedMarkerIndex(
        forActiveID activeID: UUID?,
        in markers: [MinimapUserMarker]
    ) -> Int? {
        guard let activeID else { return nil }
        return markers.firstIndex(where: { $0.scrollTargetID == activeID })
            ?? markers.firstIndex(where: { $0.turnID == activeID })
    }

    /// Returns whether `responder` belongs to the session content area rather than an editable text view or foreign pane.
    @MainActor
    static func isResponderInSessionContent(
        _ responder: NSResponder?,
        focusAnchorView: NSView,
        webContainerView: NSView?,
        scrollView: NSScrollView?
    ) -> Bool {
        guard let responderView = responder as? NSView,
              !AlmaScrollKeyboardSupport.isForeignInteractiveResponder(responderView) else {
            return false
        }
        if responderView === focusAnchorView {
            return true
        }
        if let webContainerView, responderView.isDescendant(of: webContainerView) {
            return true
        }
        if let scrollView, responderView.isDescendant(of: scrollView) {
            return true
        }
        return false
    }

    /// Returns whether a viewport geometry change should keep an already bottom-anchored timeline pinned to bottom.
    nonisolated static func shouldKeepBottomOnViewportSizeChange(previous: CGSize, current: CGSize) -> Bool {
        let heightShrank = previous.height > 1 && current.height < previous.height - 1
        let widthChanged = previous.width > 1 && abs(current.width - previous.width) > 0.5
        return heightShrank || widthChanged
    }

    var body: some View {
        let allRecent = viewModel.recentSentTurnIDs
        let scopedRecentSentTurnIDs: Set<UUID> = {
            guard !allRecent.isEmpty, let thread else { return [] }
            var matched: Set<UUID> = []
            for turn in thread.turns.reversed().prefix(12) {
                if allRecent.contains(turn.id) {
                    matched.insert(turn.id)
                }
                for item in turn.items {
                    if case .userSteerMessage = item.kind, allRecent.contains(item.id) {
                        matched.insert(item.id)
                    }
                }
                if matched.count == allRecent.count { break }
            }
            return matched
        }()
        let scopedHighlightedTurnID: UUID? = {
            guard let id = viewModel.highlightedTurnID,
                  let thread,
                  thread.turns.contains(where: { turn in
                      turn.id == id
                          || turn.items.contains(where: { $0.id == id })
                          || AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turn.id) == id
                  }) else {
                return nil
            }
            return id
        }()
        let matchingTimelineJump: AgentWorkspaceViewModel.TimelineCitationJumpTarget? = {
            guard let jump = viewModel.pendingTimelineJump,
                  let thread,
                  jump.threadID == thread.id else {
                return nil
            }
            return jump
        }()

        let sendScrollToken = isSideChatTimeline
            ? viewModel.sideChatScrollToBottomOnSendToken
            : viewModel.scrollToBottomOnSendToken
        let contentLiquidGlassEnabled = Settings.shared.agentContentLiquidGlass
        let timelineDisplayStyle = Settings.shared.agentTimelineDisplayStyle
        let isClosedEmpty = thread == nil && viewModel.activeDraft == nil && viewModel.hasClosedActiveSession
        let isPendingNewWorktree = thread == nil && viewModel.activeDraft?.createNewWorktree == true
        let scratchWorkingPath: String? = (thread == nil && viewModel.activeDraft?.projectID == nil && viewModel.activeDraft?.repoRootPath == nil)
            ? viewModel.activeDraft?.worktreePath
            : nil

        if isSideChatTimeline {
            AgentTimelineScrollBody(
                viewModel: viewModel,
                thread: thread,
                containerWidth: containerWidth,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding,
                bottomOverlayInset: bottomOverlayInset,
                emptyTitle: emptyTitle,
                emptyDetail: emptyDetail,
                ignoreChatWidthMax: ignoreChatWidthMax,
                chatWidthMode: viewModel.effectiveChatWidthMode,
                defaultRepoRootPath: viewModel.activeRepoOrWorktreeRoot,
                toolDisclosureMode: Settings.shared.agentToolDisclosureMode,
                sendScrollToken: sendScrollToken,
                matchingTimelineJump: matchingTimelineJump,
                highlightedTurnID: scopedHighlightedTurnID,
                recentSentTurnIDs: scopedRecentSentTurnIDs,
                isClosedEmpty: isClosedEmpty,
                isPendingNewWorktree: isPendingNewWorktree,
                scratchWorkingPath: scratchWorkingPath,
                contentLiquidGlassEnabled: contentLiquidGlassEnabled,
                timelineDisplayStyle: timelineDisplayStyle,
                isSideChatTimeline: true,
                onAskSelectionOverride: onAskSelectionOverride,
                onCiteSelectionOverride: onCiteSelectionOverride
            )
            .equatable()
        } else {
            let isHydratingStub = (thread != nil && thread?.isBodyHydrated == false && thread?.hasPersistedTurns == true)
            let hasPopulatedThread = (thread?.turns.isEmpty == false)
            ZStack {
                CachedAgentTimelineHost(
                    pool: hostPool,
                    viewModel: viewModel,
                    thread: hasPopulatedThread ? thread : nil,
                    containerWidth: containerWidth,
                    horizontalPadding: horizontalPadding,
                    verticalPadding: verticalPadding,
                    bottomOverlayInset: bottomOverlayInset,
                    emptyTitle: emptyTitle,
                    emptyDetail: emptyDetail,
                    ignoreChatWidthMax: ignoreChatWidthMax,
                    chatWidthMode: viewModel.effectiveChatWidthMode,
                    defaultRepoRootPath: viewModel.activeRepoOrWorktreeRoot,
                    toolDisclosureMode: Settings.shared.agentToolDisclosureMode,
                    contentLiquidGlassEnabled: contentLiquidGlassEnabled,
                    timelineDisplayStyle: timelineDisplayStyle,
                    sendScrollToken: sendScrollToken,
                    matchingTimelineJump: matchingTimelineJump,
                    highlightedTurnID: scopedHighlightedTurnID,
                    recentSentTurnIDs: scopedRecentSentTurnIDs,
                    colorScheme: colorScheme,
                    sendFlightCoordinator: sendFlightCoordinator,
                    onAskSelectionOverride: onAskSelectionOverride,
                    onCiteSelectionOverride: onCiteSelectionOverride
                )
                .opacity(hasPopulatedThread ? 1 : 0)
                .allowsHitTesting(hasPopulatedThread)

                if isHydratingStub, let thread {
                    VStack(spacing: 12) {
                        AlmaWorkingDotGrid(phase: .circleOrbit, size: 22)
                        VStack(spacing: 4) {
                            AlmaShimmerText(
                                text: L("Loading conversation…", "正在加载会话…"),
                                isActive: true,
                                font: .ui(size: 12.5, weight: .medium)
                            )
                            Text(L("\(thread.persistedTurnCount) turns", "共 \(thread.persistedTurnCount) 轮对话"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, max(0, bottomOverlayInset))
                    .task(id: thread.id) {
                        viewModel.requestHydrationIfNeeded(for: thread.id, includeParent: true)
                    }
                } else if !hasPopulatedThread {
                    AgentTimelineScrollBody(
                        viewModel: viewModel,
                        thread: nil,
                        containerWidth: containerWidth,
                        horizontalPadding: horizontalPadding,
                        verticalPadding: verticalPadding,
                        bottomOverlayInset: bottomOverlayInset,
                        emptyTitle: emptyTitle,
                        emptyDetail: emptyDetail,
                        ignoreChatWidthMax: ignoreChatWidthMax,
                        chatWidthMode: viewModel.effectiveChatWidthMode,
                        defaultRepoRootPath: viewModel.activeRepoOrWorktreeRoot,
                        toolDisclosureMode: Settings.shared.agentToolDisclosureMode,
                        sendScrollToken: sendScrollToken,
                        matchingTimelineJump: nil,
                        highlightedTurnID: nil,
                        recentSentTurnIDs: [],
                        isClosedEmpty: isClosedEmpty,
                        isPendingNewWorktree: isPendingNewWorktree,
                        scratchWorkingPath: scratchWorkingPath,
                        contentLiquidGlassEnabled: contentLiquidGlassEnabled,
                        timelineDisplayStyle: timelineDisplayStyle,
                        onAskSelectionOverride: onAskSelectionOverride,
                        onCiteSelectionOverride: onCiteSelectionOverride
                    )
                    .equatable()
                }
            }
        }
    }
}

/// 3-slot LRU pool keeping recently visited Agent timeline `NSHostingView`s mounted inside the window and
/// switching via `isHidden` (~0.5ms) so returning to a long session never tears down or rebuilds hundreds of views.
@MainActor
final class AgentTimelineHostPool {
    static let maxCachedThreads = 3

    @Observable
    @MainActor
    final class SlotRelay {
        var thread: AgentThreadRecord
        var containerWidth: CGFloat?
        var horizontalPadding: CGFloat?
        var verticalPadding: CGFloat
        var bottomOverlayInset: CGFloat
        var emptyTitle: String
        var emptyDetail: String
        var ignoreChatWidthMax: Bool
        var chatWidthMode: AgentChatWidthMode
        var defaultRepoRootPath: String?
        var toolDisclosureMode: Settings.AgentToolDisclosureMode
        var contentLiquidGlassEnabled: Bool
        var timelineDisplayStyle: Settings.AgentTimelineDisplayStyle
        var sendScrollToken: Int
        var matchingTimelineJump: AgentWorkspaceViewModel.TimelineCitationJumpTarget?
        var highlightedTurnID: UUID?
        var recentSentTurnIDs: Set<UUID>
        var colorScheme: ColorScheme
        var isSlotVisible: Bool = true
        var hasAskSelectionOverride: Bool = false
        var hasCiteSelectionOverride: Bool = false
        var snapToBottomToken: Int = 0
        var clearSelectionToken: Int = 0

        init(
            thread: AgentThreadRecord,
            containerWidth: CGFloat?,
            horizontalPadding: CGFloat?,
            verticalPadding: CGFloat,
            bottomOverlayInset: CGFloat,
            emptyTitle: String,
            emptyDetail: String,
            ignoreChatWidthMax: Bool,
            chatWidthMode: AgentChatWidthMode,
            defaultRepoRootPath: String?,
            toolDisclosureMode: Settings.AgentToolDisclosureMode,
            contentLiquidGlassEnabled: Bool,
            timelineDisplayStyle: Settings.AgentTimelineDisplayStyle,
            sendScrollToken: Int,
            matchingTimelineJump: AgentWorkspaceViewModel.TimelineCitationJumpTarget?,
            highlightedTurnID: UUID?,
            recentSentTurnIDs: Set<UUID>,
            colorScheme: ColorScheme,
            hasAskSelectionOverride: Bool = false,
            hasCiteSelectionOverride: Bool = false
        ) {
            self.thread = thread
            self.containerWidth = containerWidth
            self.horizontalPadding = horizontalPadding
            self.verticalPadding = verticalPadding
            self.bottomOverlayInset = bottomOverlayInset
            self.emptyTitle = emptyTitle
            self.emptyDetail = emptyDetail
            self.ignoreChatWidthMax = ignoreChatWidthMax
            self.chatWidthMode = chatWidthMode
            self.defaultRepoRootPath = defaultRepoRootPath
            self.toolDisclosureMode = toolDisclosureMode
            self.contentLiquidGlassEnabled = contentLiquidGlassEnabled
            self.timelineDisplayStyle = timelineDisplayStyle
            self.sendScrollToken = sendScrollToken
            self.matchingTimelineJump = matchingTimelineJump
            self.highlightedTurnID = highlightedTurnID
            self.recentSentTurnIDs = recentSentTurnIDs
            self.colorScheme = colorScheme
            self.hasAskSelectionOverride = hasAskSelectionOverride
            self.hasCiteSelectionOverride = hasCiteSelectionOverride
        }
    }

    @MainActor
    final class CallbackBox {
        var onAskSelectionOverride: ((String) -> Void)?
        var onCiteSelectionOverride: ((UUID, String, String?, String?, String?) -> Void)?
    }

    /// Non-observed per-slot scroll status mirrored from `AgentTimelineScrollBody` so pool hide/show
    /// can preserve scroll position when returning to a running thread the user had scrolled up to read.
    @MainActor
    final class ScrollStatusBox {
        var isNearBottom: Bool = true
    }

    final class Entry {
        let threadID: UUID
        let relay: SlotRelay
        let callbackBox: CallbackBox
        let scrollStatusBox: ScrollStatusBox
        let hostingView: NSHostingView<AnyView>
        var wasRunningOnHide = false
        var wasNearBottomOnHide = true

        init(
            threadID: UUID,
            relay: SlotRelay,
            callbackBox: CallbackBox,
            scrollStatusBox: ScrollStatusBox,
            hostingView: NSHostingView<AnyView>
        ) {
            self.threadID = threadID
            self.relay = relay
            self.callbackBox = callbackBox
            self.scrollStatusBox = scrollStatusBox
            self.hostingView = hostingView
        }
    }

    private var entriesByThreadID: [UUID: Entry] = [:]
    private var lruOrder: [UUID] = []
    private var activeThreadID: UUID?
    nonisolated(unsafe) private var didHideObserver: NSObjectProtocol?
    nonisolated(unsafe) private var didResignActiveObserver: NSObjectProtocol?
    nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?

    init() {
        didHideObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.trimInactiveSlots()
            }
        }
        didResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, self.entriesByThreadID.count > 1 {
                    self.trimInactiveSlots()
                }
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.trimInactiveSlots()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private final class PoolDeinitBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        let memorySource: DispatchSourceMemoryPressure?
        init(observers: [NSObjectProtocol], memorySource: DispatchSourceMemoryPressure?) {
            self.observers = observers
            self.memorySource = memorySource
        }
        func cleanup() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            memorySource?.cancel()
        }
    }

    deinit {
        let box = PoolDeinitBox(
            observers: [didHideObserver, didResignActiveObserver].compactMap { $0 },
            memorySource: memoryPressureSource
        )
        if Thread.isMainThread {
            box.cleanup()
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    var cachedCount: Int { entriesByThreadID.count }

    func setActiveThreadID(_ threadID: UUID?) {
        activeThreadID = threadID
    }

    func entry(for threadID: UUID) -> Entry? {
        guard let existing = entriesByThreadID[threadID] else { return nil }
        touch(threadID)
        return existing
    }

    func store(_ entry: Entry) {
        if let replaced = entriesByThreadID[entry.threadID], replaced !== entry {
            replaced.relay.isSlotVisible = false
            replaced.hostingView.removeFromSuperviewWithoutNeedingDisplay()
        }
        entriesByThreadID[entry.threadID] = entry
        touch(entry.threadID)
        while lruOrder.count > Self.maxCachedThreads {
            let oldest = lruOrder.removeFirst()
            if oldest != entry.threadID, let evicted = entriesByThreadID.removeValue(forKey: oldest) {
                evicted.relay.isSlotVisible = false
                evicted.hostingView.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
    }

    func removeEntry(for threadID: UUID) {
        if let removed = entriesByThreadID.removeValue(forKey: threadID) {
            removed.relay.isSlotVisible = false
            removed.hostingView.removeFromSuperviewWithoutNeedingDisplay()
        }
        if let idx = lruOrder.firstIndex(of: threadID) {
            lruOrder.remove(at: idx)
        }
    }

    func pruneMissingThreads(validIDs: Set<UUID>, keeping activeID: UUID?) {
        let stale = entriesByThreadID.keys.filter { $0 != activeID && !validIDs.contains($0) }
        for id in stale {
            removeEntry(for: id)
        }
    }

    /// Evicts all hidden background slots while keeping the currently active slot mounted.
    func trimInactiveSlots(keeping explicitActiveID: UUID? = nil) {
        let keepID = explicitActiveID ?? activeThreadID
        let toEvict = entriesByThreadID.keys.filter { $0 != keepID }
        for id in toEvict {
            removeEntry(for: id)
        }
    }

    private func touch(_ id: UUID) {
        if let idx = lruOrder.firstIndex(of: id) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(id)
    }
}

private struct PooledAgentTimelineSlotView: View {
    let viewModel: AgentWorkspaceViewModel
    let relay: AgentTimelineHostPool.SlotRelay
    let callbackBox: AgentTimelineHostPool.CallbackBox
    let scrollStatusBox: AgentTimelineHostPool.ScrollStatusBox

    var body: some View {
        AgentTimelineScrollBody(
            viewModel: viewModel,
            thread: relay.thread,
            containerWidth: relay.containerWidth,
            horizontalPadding: relay.horizontalPadding,
            verticalPadding: relay.verticalPadding,
            bottomOverlayInset: relay.bottomOverlayInset,
            emptyTitle: relay.emptyTitle,
            emptyDetail: relay.emptyDetail,
            ignoreChatWidthMax: relay.ignoreChatWidthMax,
            chatWidthMode: relay.chatWidthMode,
            defaultRepoRootPath: relay.defaultRepoRootPath,
            toolDisclosureMode: relay.toolDisclosureMode,
            sendScrollToken: relay.sendScrollToken,
            matchingTimelineJump: relay.matchingTimelineJump,
            highlightedTurnID: relay.highlightedTurnID,
            recentSentTurnIDs: relay.recentSentTurnIDs,
            isClosedEmpty: false,
            isPendingNewWorktree: false,
            scratchWorkingPath: nil,
            isFlatAlmaMode: true,
            contentLiquidGlassEnabled: relay.contentLiquidGlassEnabled,
            timelineDisplayStyle: relay.timelineDisplayStyle,
            isSlotVisible: relay.isSlotVisible,
            scrollStatusBox: scrollStatusBox,
            hasAskSelectionOverride: relay.hasAskSelectionOverride,
            hasCiteSelectionOverride: relay.hasCiteSelectionOverride,
            externalSnapToBottomToken: relay.snapToBottomToken,
            externalClearSelectionToken: relay.clearSelectionToken,
            onAskSelectionOverride: relay.hasAskSelectionOverride ? { quote in
                callbackBox.onAskSelectionOverride?(quote)
            } : nil,
            onCiteSelectionOverride: relay.hasCiteSelectionOverride ? { turnID, snippet, prefix, suffix, comment in
                callbackBox.onCiteSelectionOverride?(turnID, snippet, prefix, suffix, comment)
            } : nil
        )
        .equatable()
        .environment(\.colorScheme, relay.colorScheme)
        .environment(\.almaAnimationsPaused, !relay.isSlotVisible)
    }
}

private struct CachedAgentTimelineHost: NSViewRepresentable {
    let pool: AgentTimelineHostPool
    let viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    let containerWidth: CGFloat?
    let horizontalPadding: CGFloat?
    let verticalPadding: CGFloat
    let bottomOverlayInset: CGFloat
    let emptyTitle: String
    let emptyDetail: String
    let ignoreChatWidthMax: Bool
    let chatWidthMode: AgentChatWidthMode
    let defaultRepoRootPath: String?
    let toolDisclosureMode: Settings.AgentToolDisclosureMode
    let contentLiquidGlassEnabled: Bool
    let timelineDisplayStyle: Settings.AgentTimelineDisplayStyle
    let sendScrollToken: Int
    let matchingTimelineJump: AgentWorkspaceViewModel.TimelineCitationJumpTarget?
    let highlightedTurnID: UUID?
    let recentSentTurnIDs: Set<UUID>
    let colorScheme: ColorScheme
    let sendFlightCoordinator: AgentMessageFlightCoordinator?
    let onAskSelectionOverride: ((String) -> Void)?
    let onCiteSelectionOverride: ((UUID, String, String?, String?, String?) -> Void)?

    @MainActor
    final class Coordinator {
        var activeEntry: AgentTimelineHostPool.Entry?
    }

    final class ContainerView: NSView {
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            for sub in subviews where !sub.isHidden && sub.frame != bounds {
                sub.frame = bounds
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView(frame: .zero)
        container.autoresizesSubviews = true
        syncSlot(in: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        syncSlot(in: nsView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: ContainerView, coordinator: Coordinator) {
        if let active = coordinator.activeEntry {
            active.wasNearBottomOnHide = active.scrollStatusBox.isNearBottom
            active.relay.isSlotVisible = false
            active.relay.clearSelectionToken &+= 1
            active.hostingView.isHidden = true
        }
        coordinator.activeEntry = nil
    }

    @MainActor
    private func syncSlot(in container: ContainerView, coordinator: Coordinator) {
        // Prune threads that have been deleted from the workspace so their pooled views release immediately.
        if pool.cachedCount > 0 {
            let validIDs = Set(viewModel.threads.map(\.id))
            pool.pruneMissingThreads(validIDs: validIDs, keeping: thread?.id)
        }

        guard let thread, !thread.turns.isEmpty else {
            if let outgoing = coordinator.activeEntry {
                outgoing.wasRunningOnHide = outgoing.relay.thread.isRunning
                outgoing.wasNearBottomOnHide = outgoing.scrollStatusBox.isNearBottom
                outgoing.relay.isSlotVisible = false
                outgoing.relay.clearSelectionToken &+= 1
                outgoing.hostingView.isHidden = true
                coordinator.activeEntry = nil
            }
            pool.setActiveThreadID(nil)
            return
        }

        pool.setActiveThreadID(thread.id)

        // Same active thread: push only changed inputs to its relay (zero work when unchanged).
        if let current = coordinator.activeEntry, current.threadID == thread.id {
            if !current.relay.isSlotVisible { current.relay.isSlotVisible = true }
            syncRelay(
                current.relay,
                callbackBox: current.callbackBox,
                thread: thread,
                syncSendScrollToken: true,
                forceSnapToBottom: false
            )
            reveal(current.hostingView, in: container)
            return
        }

        // Hide outgoing thread slot while keeping its NSHostingView mounted in the window.
        if let outgoing = coordinator.activeEntry {
            outgoing.wasRunningOnHide = outgoing.relay.thread.isRunning
            outgoing.wasNearBottomOnHide = outgoing.scrollStatusBox.isNearBottom
            outgoing.relay.isSlotVisible = false
            outgoing.relay.clearSelectionToken &+= 1
            outgoing.hostingView.isHidden = true
        }

        // Pool HIT: re-show already-mounted slot via `isHidden = false` (~0.5ms)!
        if let cached = pool.entry(for: thread.id) {
            let shouldResetToBottom = (matchingTimelineJump == nil)
                && (thread.isSettled
                    || thread.isArchived
                    || cached.wasNearBottomOnHide)
            cached.wasRunningOnHide = false
            cached.relay.isSlotVisible = true
            syncRelay(
                cached.relay,
                callbackBox: cached.callbackBox,
                thread: thread,
                syncSendScrollToken: false,
                forceSnapToBottom: shouldResetToBottom
            )
            reveal(cached.hostingView, in: container)
            coordinator.activeEntry = cached
            return
        }

        // Pool MISS: build fresh slot and add to 3-slot LRU pool.
        let relay = AgentTimelineHostPool.SlotRelay(
            thread: thread,
            containerWidth: containerWidth,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            bottomOverlayInset: bottomOverlayInset,
            emptyTitle: emptyTitle,
            emptyDetail: emptyDetail,
            ignoreChatWidthMax: ignoreChatWidthMax,
            chatWidthMode: chatWidthMode,
            defaultRepoRootPath: defaultRepoRootPath,
            toolDisclosureMode: toolDisclosureMode,
            contentLiquidGlassEnabled: contentLiquidGlassEnabled,
            timelineDisplayStyle: timelineDisplayStyle,
            sendScrollToken: sendScrollToken,
            matchingTimelineJump: matchingTimelineJump,
            highlightedTurnID: highlightedTurnID,
            recentSentTurnIDs: recentSentTurnIDs,
            colorScheme: colorScheme,
            hasAskSelectionOverride: onAskSelectionOverride != nil,
            hasCiteSelectionOverride: onCiteSelectionOverride != nil
        )
        let callbackBox = AgentTimelineHostPool.CallbackBox()
        callbackBox.onAskSelectionOverride = onAskSelectionOverride
        callbackBox.onCiteSelectionOverride = onCiteSelectionOverride
        let scrollStatusBox = AgentTimelineHostPool.ScrollStatusBox()

        let rootView = AnyView(
            PooledAgentTimelineSlotView(
                viewModel: viewModel,
                relay: relay,
                callbackBox: callbackBox,
                scrollStatusBox: scrollStatusBox
            )
            .environment(\.agentMessageFlightCoordinator, sendFlightCoordinator)
        )
        let hostingView = NSHostingView(rootView: rootView)
        let entry = AgentTimelineHostPool.Entry(
            threadID: thread.id,
            relay: relay,
            callbackBox: callbackBox,
            scrollStatusBox: scrollStatusBox,
            hostingView: hostingView
        )
        pool.store(entry)
        reveal(hostingView, in: container)
        coordinator.activeEntry = entry
    }

    @MainActor
    private func syncRelay(
        _ relay: AgentTimelineHostPool.SlotRelay,
        callbackBox: AgentTimelineHostPool.CallbackBox,
        thread: AgentThreadRecord,
        syncSendScrollToken: Bool,
        forceSnapToBottom: Bool
    ) {
        callbackBox.onAskSelectionOverride = onAskSelectionOverride
        callbackBox.onCiteSelectionOverride = onCiteSelectionOverride
        let hasAsk = onAskSelectionOverride != nil
        let hasCite = onCiteSelectionOverride != nil
        if relay.hasAskSelectionOverride != hasAsk { relay.hasAskSelectionOverride = hasAsk }
        if relay.hasCiteSelectionOverride != hasCite { relay.hasCiteSelectionOverride = hasCite }
        if !threadsEqualFast(relay.thread, thread) { relay.thread = thread }
        if relay.containerWidth != containerWidth { relay.containerWidth = containerWidth }
        if relay.horizontalPadding != horizontalPadding { relay.horizontalPadding = horizontalPadding }
        if relay.verticalPadding != verticalPadding { relay.verticalPadding = verticalPadding }
        if abs(relay.bottomOverlayInset - bottomOverlayInset) > 0.25 { relay.bottomOverlayInset = bottomOverlayInset }
        if relay.ignoreChatWidthMax != ignoreChatWidthMax { relay.ignoreChatWidthMax = ignoreChatWidthMax }
        if relay.chatWidthMode != chatWidthMode { relay.chatWidthMode = chatWidthMode }
        if relay.defaultRepoRootPath != defaultRepoRootPath { relay.defaultRepoRootPath = defaultRepoRootPath }
        if relay.toolDisclosureMode != toolDisclosureMode { relay.toolDisclosureMode = toolDisclosureMode }
        if relay.contentLiquidGlassEnabled != contentLiquidGlassEnabled { relay.contentLiquidGlassEnabled = contentLiquidGlassEnabled }
        if relay.timelineDisplayStyle != timelineDisplayStyle { relay.timelineDisplayStyle = timelineDisplayStyle }
        if syncSendScrollToken && relay.sendScrollToken != sendScrollToken {
            relay.sendScrollToken = sendScrollToken
        }
        if relay.matchingTimelineJump != matchingTimelineJump { relay.matchingTimelineJump = matchingTimelineJump }
        if relay.highlightedTurnID != highlightedTurnID { relay.highlightedTurnID = highlightedTurnID }
        if relay.recentSentTurnIDs != recentSentTurnIDs { relay.recentSentTurnIDs = recentSentTurnIDs }
        if relay.colorScheme != colorScheme { relay.colorScheme = colorScheme }
        if forceSnapToBottom {
            relay.snapToBottomToken &+= 1
        }
    }

    @MainActor
    private func reveal(_ hostingView: NSView, in container: NSView) {
        if hostingView.superview !== container {
            hostingView.removeFromSuperviewWithoutNeedingDisplay()
            hostingView.frame = container.bounds
            hostingView.autoresizingMask = [.width, .height]
            hostingView.isHidden = false
            container.addSubview(hostingView)
        } else {
            if hostingView.frame != container.bounds {
                hostingView.frame = container.bounds
            }
            if hostingView.isHidden {
                hostingView.isHidden = false
            }
        }
    }
}

/// Equatable render body isolated from parent workspace `@Observable` dependencies so
/// unrelated thread updates (e.g. Side Chat streaming) skip re-evaluating the main timeline.
/// Isolates high-frequency scroll indicators (`activeTurnIndex`, `isNearBottom`) from
/// `AgentTimelineScrollBody.body` so scrolling across turn boundaries never re-evaluates the timeline tree.
@Observable
@MainActor
private final class TimelineScrollChromeState {
    var isNearBottom = true
    var activeTurnIndex: Int?
}

private struct TimelineJumpToLatestButton: View {
    let chrome: TimelineScrollChromeState
    let bottomOverlayInset: CGFloat
    var isFlatAlmaMode: Bool = false
    let onTap: () -> Void

    var body: some View {
        let isVisible = !chrome.isNearBottom
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down")
                    .font(.ui(size: 10, weight: .bold))
                Text(L("Jump to latest", "回到底部"))
                    .font(.ui(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.difText)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .modifier(JumpToLatestSurfaceModifier(isFlatAlmaMode: isFlatAlmaMode))
        }
        .buttonStyle(.plain)
        .padding(.bottom, 10 + max(0, bottomOverlayInset))
        .difHelp(isVisible ? L("Jump to latest message and resume auto-follow", "回到底部并恢复自动跟随最新消息") : nil)
        .opacity(isVisible ? 1 : 0)
        .scaleEffect(isVisible ? 1 : 0.94)
        .offset(y: isVisible ? 0 : 8)
        .allowsHitTesting(isVisible)
        .accessibilityHidden(!isVisible)
        .animation(.almaEaseOut(duration: 0.2), value: isVisible)
        .zIndex(15)
    }
}

private struct JumpToLatestSurfaceModifier: ViewModifier {
    let isFlatAlmaMode: Bool

    func body(content: Content) -> some View {
        if isFlatAlmaMode {
            content
                .background(Capsule().fill(Color.difPanel))
                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
        } else {
            content.glassCapsule()
        }
    }
}

private struct TimelineMinimapChromeHost: View {
    let chrome: TimelineScrollChromeState
    let turns: [AgentTurnRecord]
    let markers: [MinimapUserMarker]
    let viewportSize: CGSize
    let onJumpToTurn: (Int) -> Void
    let onScrubToTurn: (Int) -> Void
    let onQuoteTurn: (AgentTurnRecord) -> Void

    var body: some View {
        AgentTimelineTurnMinimapOverlay(
            turns: turns,
            activeTurnIndex: chrome.activeTurnIndex,
            viewportSize: viewportSize,
            onJumpToTurn: onJumpToTurn,
            onScrubToTurn: onScrubToTurn,
            onQuoteTurn: onQuoteTurn,
            precomputedMarkers: markers
        )
    }
}

private struct ThreadScopedChangeValue<Value: Equatable>: Equatable {
    let threadID: UUID
    let value: Value
}

private struct InitialTimelineScrollAnchorModifier: ViewModifier {
    let preferBottom: Bool

    func body(content: Content) -> some View {
        // Always anchor to `.top` at the SwiftUI layer. On macOS 26, `.defaultScrollAnchor(.bottom, for: .initialOffset)`
        // also snaps `clipView.bounds.origin.y` synchronously to the bottom on subsequent streaming size growth,
        // teleporting past and wiping out `TimelineDampedScroller`'s critically damped smooth scroll animation.
        // Initial bottom placement when opening/switching threads is handled flash-free by `TimelineDampedScroller.armInitialPlacement(.bottom)`.
        content.defaultScrollAnchor(.top)
    }
}

private struct TimelinePinnedActiveFooterHost<Content: View>: View {
    let pinState: AlmaActiveFooterPinState
    let targetTurnID: UUID
    @ViewBuilder let content: () -> Content

    var body: some View {
        let isPinned = (pinState.pinnedTurnID == targetTurnID)
        content()
            .opacity(isPinned ? 1 : 0)
            .allowsHitTesting(isPinned)
            .accessibilityHidden(!isPinned)
            .environment(\.almaAnimationsPaused, !isPinned)
    }
}

private struct TimelineSelectionPillChromeHost: View {
    let host: AlmaSelectionPillHost
    let pinState: AlmaActiveFooterPinState
    let bottomOverlayInset: CGFloat
    let pinnedTraceFooterHeight: CGFloat

    var body: some View {
        let extra = pinState.pinnedTurnID != nil ? (10 + pinnedTraceFooterHeight) : 0
        AlmaSelectionPillHostOverlay(
            host: host,
            bottomExclusionInset: max(0, bottomOverlayInset) + extra
        )
    }
}

private struct AgentTimelineScrollBody: View, Equatable {
    let viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    let containerWidth: CGFloat?
    let horizontalPadding: CGFloat?
    let verticalPadding: CGFloat
    let bottomOverlayInset: CGFloat
    let emptyTitle: String
    let emptyDetail: String
    let ignoreChatWidthMax: Bool
    let chatWidthMode: AgentChatWidthMode
    let defaultRepoRootPath: String?
    let toolDisclosureMode: Settings.AgentToolDisclosureMode
    let sendScrollToken: Int
    let matchingTimelineJump: AgentWorkspaceViewModel.TimelineCitationJumpTarget?
    let highlightedTurnID: UUID?
    let recentSentTurnIDs: Set<UUID>
    let isClosedEmpty: Bool
    let isPendingNewWorktree: Bool
    let scratchWorkingPath: String?
    var isFlatAlmaMode: Bool = false
    var contentLiquidGlassEnabled: Bool = false
    var timelineDisplayStyle: Settings.AgentTimelineDisplayStyle = .panels
    var isSideChatTimeline: Bool = false
    var isSlotVisible: Bool = true
    var scrollStatusBox: AgentTimelineHostPool.ScrollStatusBox? = nil
    var hasAskSelectionOverride: Bool? = nil
    var hasCiteSelectionOverride: Bool? = nil
    var externalSnapToBottomToken: Int = 0
    var externalClearSelectionToken: Int = 0
    let onAskSelectionOverride: ((String) -> Void)?
    let onCiteSelectionOverride: ((UUID, String, String?, String?, String?) -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        threadsEqualFast(lhs.thread, rhs.thread)
            && lhs.containerWidth == rhs.containerWidth
            && lhs.horizontalPadding == rhs.horizontalPadding
            && lhs.verticalPadding == rhs.verticalPadding
            && lhs.bottomOverlayInset == rhs.bottomOverlayInset
            && lhs.emptyTitle == rhs.emptyTitle
            && lhs.emptyDetail == rhs.emptyDetail
            && lhs.ignoreChatWidthMax == rhs.ignoreChatWidthMax
            && lhs.chatWidthMode == rhs.chatWidthMode
            && lhs.defaultRepoRootPath == rhs.defaultRepoRootPath
            && lhs.toolDisclosureMode == rhs.toolDisclosureMode
            && lhs.sendScrollToken == rhs.sendScrollToken
            && lhs.matchingTimelineJump == rhs.matchingTimelineJump
            && lhs.highlightedTurnID == rhs.highlightedTurnID
            && lhs.recentSentTurnIDs == rhs.recentSentTurnIDs
            && lhs.isClosedEmpty == rhs.isClosedEmpty
            && lhs.isPendingNewWorktree == rhs.isPendingNewWorktree
            && lhs.scratchWorkingPath == rhs.scratchWorkingPath
            && lhs.isFlatAlmaMode == rhs.isFlatAlmaMode
            && lhs.contentLiquidGlassEnabled == rhs.contentLiquidGlassEnabled
            && lhs.timelineDisplayStyle == rhs.timelineDisplayStyle
            && lhs.isSideChatTimeline == rhs.isSideChatTimeline
            && lhs.isSlotVisible == rhs.isSlotVisible
            && lhs.hasAskSelectionOverride == rhs.hasAskSelectionOverride
            && lhs.hasCiteSelectionOverride == rhs.hasCiteSelectionOverride
            && lhs.externalSnapToBottomToken == rhs.externalSnapToBottomToken
            && lhs.externalClearSelectionToken == rhs.externalClearSelectionToken
    }

    @State private var scrollChrome = TimelineScrollChromeState()
    @State private var footerPinState = AlmaActiveFooterPinState()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @Environment(\.agentMessageFlightCoordinator) private var flightCoordinator
    @State private var scrollToBottomToken = 0
    @State private var clampToBottomToken = 0
    @State private var viewportSize: CGSize = .zero
    @State private var framesCache = TimelineTurnFramesCache()
    @State private var turnAnchorRegistry = TimelineTurnAnchorRegistry()
    @State private var dampedScroller = TimelineDampedScroller()
    @State private var virtualTimelineController = AlmaVirtualTimelineController()
    @State private var webTimelineController = AlmaWebTimelineController()
    @State private var scrollGate = AlmaScrollInteractionGate()
    @State private var rowStateStore = AlmaTimelineRowStateStore()
    @State private var hydratedThreadID: UUID?
    @State private var visibleWindowCount: Int = AgentTimelineScrollView.initialWindowTurnCount
    @State private var hasContentReachedBottom = false
    @State private var pinnedTraceFooterHeight: CGFloat = 30
    @State private var selectionPillHost = AlmaSelectionPillHost()
    @State private var expandedChangedFilesTurnIDs: Set<UUID> = []

    private func resolvedHorizontalInsets(for width: CGFloat?) -> (leading: CGFloat, trailing: CGFloat) {
        if let horizontalPadding {
            return (horizontalPadding, horizontalPadding)
        }
        let resolved = chatWidthMode.resolvedHorizontalInsets(for: Double(width ?? 1000))
        return (CGFloat(resolved.leading), CGFloat(resolved.trailing))
    }

    private var currentMarkdownMaxWidth: CGFloat? {
        let resolvedViewportWidth = (containerWidth.flatMap { $0 > 1 ? $0 : nil })
            ?? (viewportSize.width > 1 ? viewportSize.width : nil)
        let modeMaxWidth = ignoreChatWidthMax ? nil : chatWidthMode.maxContentWidthPoints.map { CGFloat($0) }
        let targetColumnWidth: CGFloat? = {
            if let resolvedViewportWidth {
                if let modeMaxWidth {
                    return min(resolvedViewportWidth, modeMaxWidth)
                }
                return resolvedViewportWidth
            }
            return modeMaxWidth
        }()
        let insets = resolvedHorizontalInsets(for: targetColumnWidth ?? resolvedViewportWidth)
        return targetColumnWidth.map {
            let w = max(120, $0 - insets.leading - insets.trailing)
            return (w * 2).rounded() / 2
        }
    }

    private var timelineFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(thread?.id)
        hasher.combine(thread?.turns.count ?? 0)
        if let last = thread?.turns.last {
            hasher.combine(last.id)
            hasher.combine(last.items.count)
            hasher.combine(last.assistantMarkdown.utf8.count)
            hasher.combine(last.thinkingText.utf8.count)
            hasher.combine(last.status.isActive)
            hasher.combine(last.trace != nil)
            if let lastItem = last.items.last {
                hasher.combine(lastItem.id)
                switch lastItem.kind {
                case .thinking(let t, let s, _):
                    hasher.combine(t.utf8.count)
                    hasher.combine(s)
                case .markdown(let t):
                    hasher.combine(t.utf8.count)
                case .userSteerMessage(let t, _, let atts, _):
                    hasher.combine(t.utf8.count)
                    hasher.combine(atts.count)
                case .toolCall(_, _, _, _, let out, let st, _, _):
                    hasher.combine(out?.utf8.count ?? 0)
                    hasher.combine(st)
                case .runtimeRequest(_, _, _, _, let res):
                    hasher.combine(res?.decision)
                case .statusNote(let t, _):
                    hasher.combine(t)
                case .subagent(let id, let title, _, _, _, let st, _, let res, let err, let childTID, _, _, _):
                    hasher.combine(id)
                    hasher.combine(title)
                    hasher.combine(st)
                    hasher.combine(res?.utf8.count ?? 0)
                    hasher.combine(err?.utf8.count ?? 0)
                    hasher.combine(childTID)
                case .error(let t):
                    hasher.combine(t)
                }
            }
            for item in last.items {
                if case .subagent(let id, let title, _, _, _, let st, _, let res, _, let childTID, _, _, _) = item.kind {
                    hasher.combine(id)
                    hasher.combine(title)
                    hasher.combine(st)
                    hasher.combine(res?.utf8.count ?? 0)
                    hasher.combine(childTID)
                }
            }
        }
        return hasher.finalize()
    }

    private func resolvedInitialPlacement(for thread: AgentThreadRecord) -> TimelineInitialScrollPlacement {
        let hasJump = matchingTimelineJump?.threadID == thread.id
        let memory = viewModel.timelineScrollMemoryByThreadID[thread.id]
        if AgentTimelineScrollView.shouldRestoreSavedScroll(for: thread, memory: memory, hasTimelineJump: hasJump),
           let savedOffset = memory?.offsetY {
            return .topOffset(savedOffset)
        }
        return .bottom
    }

    private func resolvedEffectiveWindowCount(
        for thread: AgentThreadRecord,
        initialPlacement: TimelineInitialScrollPlacement
    ) -> Int {
        if framesCache.activeWindowThreadID == thread.id {
            return visibleWindowCount
        }
        let hasJump = matchingTimelineJump?.threadID == thread.id
        let shouldUseRememberedWindow = (initialPlacement != .bottom) || hasJump
        let remembered = shouldUseRememberedWindow
            ? viewModel.timelineVisibleWindowByThreadID[thread.id]
            : nil
        return AgentTimelineScrollView.resolvedInitialWindowTurnCount(
            for: thread.turns,
            rememberedWindowCount: remembered,
            isFlatAlmaMode: isFlatAlmaMode
        )
    }

    private func isLiveScrollMemoryEligible(for threadID: UUID) -> Bool {
        guard let record = viewModel.threads.first(where: { $0.id == threadID }) else {
            return false
        }
        return AgentTimelineScrollView.isScrollMemoryEligible(for: record)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let thread, !thread.isBodyHydrated && thread.hasPersistedTurns {
                timelineLoadingView(for: thread)
                    .task(id: thread.id) {
                        viewModel.requestHydrationIfNeeded(for: thread.id, includeParent: true)
                    }
            } else if let thread, !thread.turns.isEmpty {
                let initialPlacement = resolvedInitialPlacement(for: thread)
                let effectiveWindowCount = resolvedEffectiveWindowCount(for: thread, initialPlacement: initialPlacement)
                let blockingWarmCount = initialPlacement == .bottom ? min(effectiveWindowCount, 2) : effectiveWindowCount
                let isTailWarm = AgentTimelineScrollView.isTailWindowWarm(
                    for: thread,
                    windowCount: blockingWarmCount,
                    isFlatAlmaMode: isFlatAlmaMode
                )
                let isHydrated = isFlatAlmaMode
                    || (hydratedThreadID == thread.id)
                    || framesCache.warmHydratedThreadIDs.contains(thread.id)
                    || isTailWarm
                    || !AgentTimelineScrollView.needsDeferredHydration(for: thread)
                if !isHydrated {
                    timelineLoadingView(for: thread)
                        .transition(.opacity)
                } else {
                let resolvedViewportWidth = (containerWidth.flatMap { $0 > 1 ? $0 : nil })
                    ?? (viewportSize.width > 1 ? viewportSize.width : nil)
                let modeMaxWidth = ignoreChatWidthMax ? nil : chatWidthMode.maxContentWidthPoints.map { CGFloat($0) }
                let targetColumnWidth: CGFloat? = {
                    if let resolvedViewportWidth {
                        if let modeMaxWidth {
                            return min(resolvedViewportWidth, modeMaxWidth)
                        }
                        return resolvedViewportWidth
                    }
                    return modeMaxWidth
                }()
                let insets = resolvedHorizontalInsets(for: targetColumnWidth ?? resolvedViewportWidth)
                let effectiveMarkdownMaxWidth = currentMarkdownMaxWidth
                let windowRange = AgentTimelineScrollView.visibleWindowRange(
                    totalTurns: thread.turns.count,
                    windowCount: effectiveWindowCount
                )
                let hiddenOlderCount = windowRange.lowerBound
                let activeLastTurn = thread.turns.last
                let _ = (framesCache.latestThread = thread)
                let cachedMarkers = framesCache.minimapMarkers(for: thread)
                let webRows: [AlmaWebTimelineRow] = isFlatAlmaMode
                    ? makeWebRowDescriptors(
                        for: thread,
                        windowRange: windowRange,
                        hiddenOlderCount: hiddenOlderCount
                    )
                    : []
                let legacyLazyEndIndex = isFlatAlmaMode
                    ? windowRange.lowerBound
                    : resolvedEagerStartIndex(thread: thread, windowRange: windowRange)
                let lazyEntries = isFlatAlmaMode ? [] : makeTurnEntries(in: windowRange.lowerBound..<legacyLazyEndIndex, thread: thread)
                let eagerEntries = isFlatAlmaMode ? [] : makeTurnEntries(in: legacyLazyEndIndex..<windowRange.upperBound, thread: thread)

                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        if isFlatAlmaMode {
                            let effectiveViewportW = resolvedViewportWidth ?? 800
                            let columnWidth = targetColumnWidth ?? effectiveViewportW
                            let columnOriginX = (modeMaxWidth != nil ? max(0, (effectiveViewportW - columnWidth) * 0.5) : 0) + insets.leading
                            let contentWidth = effectiveMarkdownMaxWidth ?? max(120, columnWidth - insets.leading - insets.trailing)
                            let bottomSpacerH = 16 + max(0, bottomOverlayInset) + 18 + verticalPadding
                            let webGeometry = AlmaWebTimelineGeometry(
                                viewportWidth: effectiveViewportW,
                                columnOriginX: columnOriginX,
                                contentWidth: contentWidth,
                                topPadding: verticalPadding,
                                bottomSpacerHeight: bottomSpacerH,
                                scrollerBottomInset: max(0, bottomOverlayInset)
                            )
                            let webTypography = MarkdownTypographyStyle.current(settings: Settings.shared)
                            let repoRoot = turnRepoRootPath(for: thread)
                            AlmaWebTimelineRepresentable(
                                controller: webTimelineController,
                                thread: thread,
                                rows: webRows,
                                geometry: webGeometry,
                                colorScheme: colorScheme,
                                typography: webTypography,
                                liquidGlassEnabled: contentLiquidGlassEnabled,
                                repoRootPath: repoRoot,
                                toolDisclosureMode: toolDisclosureMode,
                                displayStyle: timelineDisplayStyle,
                                initialPlacement: initialPlacement,
                                rowStateStore: rowStateStore,
                                selectionPillHost: selectionPillHost,
                                snapToBottomToken: scrollToBottomToken,
                                sendScrollToken: sendScrollToken,
                                clearSelectionToken: externalClearSelectionToken,
                                callbacks: makeWebTimelineCallbacks(for: thread)
                            )
                            .clipped()
                            .coordinateSpace(name: "agentTimelineScroll")
                        } else {
                            ScrollView(.vertical, showsIndicators: false) {
                                timelineScrollContent(
                                    thread: thread,
                                    initialPlacement: initialPlacement,
                                    hiddenOlderCount: hiddenOlderCount,
                                    lazyEntries: lazyEntries,
                                    eagerEntries: eagerEntries,
                                    lazyFlatRows: [],
                                    eagerFlatRows: [],
                                    insets: insets,
                                    targetColumnWidth: targetColumnWidth,
                                    modeMaxWidth: modeMaxWidth,
                                    effectiveMarkdownMaxWidth: effectiveMarkdownMaxWidth
                                )
                            }
                            .id(thread.id)
                            .modifier(InitialTimelineScrollAnchorModifier(preferBottom: initialPlacement == .bottom && thread.turns.count > 1))
                            // Native indicator margin: SwiftUI's HostingScrollView re-asserts `scrollerInsets` on layout,
                            // so declare the composer avoidance here instead of only poking AppKit (which gets reset to 0).
                            .contentMargins(.bottom, max(0, bottomOverlayInset), for: .scrollIndicators)
                            .clipped()
                            .coordinateSpace(name: "agentTimelineScroll")
                            .environment(\.almaSelectionPillHost, selectionPillHost)
                            .environment(\.almaActiveFooterPinState, footerPinState)
                            .background(
                                GeometryReader { viewportGeo in
                                    Color.clear.preference(
                                        key: TimelineViewportSizePreferenceKey.self,
                                        value: viewportGeo.size
                                    )
                                }
                            )
                            .onPreferenceChange(TimelineViewportSizePreferenceKey.self) { newSize in
                                handleViewportSizeChanged(newSize, for: thread, proxy: proxy)
                            }
                        }

                        if !isFlatAlmaMode, let activeTurn = activeLastTurn, activeTurn.status.isActive, activeTurn.trace != nil {
                            TimelinePinnedActiveFooterHost(pinState: footerPinState, targetTurnID: activeTurn.id) {
                                pinnedActiveTraceFooterView(
                                    for: activeTurn,
                                    insets: insets,
                                    targetColumnWidth: targetColumnWidth,
                                    modeMaxWidth: modeMaxWidth
                                )
                            }
                        }

                        TimelineJumpToLatestButton(
                            chrome: scrollChrome,
                            bottomOverlayInset: bottomOverlayInset,
                            isFlatAlmaMode: isFlatAlmaMode,
                            onTap: {
                                framesCache.pinnedTurnID = nil
                                dampedScroller.setUserDetachedFromBottom(false)
                                setNearBottom(true)
                                scrollToBottomToken += 1
                            }
                        )

                        let minimapViewportSize = CGSize(
                            width: viewportSize.width,
                            height: max(0, viewportSize.height - max(0, bottomOverlayInset))
                        )
                        if minimapViewportSize.height > 72 {
                            TimelineMinimapChromeHost(
                                chrome: scrollChrome,
                                turns: thread.turns,
                                markers: cachedMarkers,
                                viewportSize: minimapViewportSize,
                                onJumpToTurn: { markerIndex in
                                    let currentMarkers = framesCache.minimapMarkers(for: thread)
                                    guard currentMarkers.indices.contains(markerIndex) else { return }
                                    performSmoothTimelineJump(
                                        for: thread,
                                        targetMarker: currentMarkers[markerIndex],
                                        markerIndex: markerIndex,
                                        totalMarkerCount: currentMarkers.count,
                                        windowRange: windowRange,
                                        effectiveWindowCount: effectiveWindowCount,
                                        proxy: proxy
                                    )
                                },
                                onScrubToTurn: { markerIndex in
                                    handleScrubToTurn(
                                        markerIndex: markerIndex,
                                        for: thread,
                                        windowRange: windowRange,
                                        proxy: proxy
                                    )
                                },
                                onQuoteTurn: { turn in
                                    quoteTextIntoComposer(AgentTimelineScrollView.formatTurnQuote(for: turn))
                                }
                            )
                            .zIndex(20)
                        }

                        TimelineSelectionPillChromeHost(
                            host: selectionPillHost,
                            pinState: footerPinState,
                            bottomOverlayInset: bottomOverlayInset,
                            pinnedTraceFooterHeight: pinnedTraceFooterHeight
                        )
                        .zIndex(25)
                    }
                    .environment(\.almaScrollInteractionGate, scrollGate)
                    .environment(\.almaTimelineRowStateStore, rowStateStore)
                    .onAppear {
                        bindScrollerCallbacks(for: thread, proxy: proxy)
                        applyScrollPositionOnAppearOrSwitch(for: thread, proxy: proxy)
                        syncActiveFooterPinning(for: thread)
                        handlePendingTimelineJumpIfNeeded(
                            for: thread,
                            windowRange: windowRange,
                            effectiveWindowCount: effectiveWindowCount,
                            proxy: proxy
                        )
                    }
                    .onDisappear {
                        selectionPillHost.activeCoordinator?.clearSelection()
                        AlmaActiveSelectionRegistry.shared.clearActiveIfBound(to: selectionPillHost)
                        framesCache.scrollMemoryDebounceTimer?.invalidate()
                        framesCache.scrollMemoryDebounceTimer = nil
                        if isLiveScrollMemoryEligible(for: thread.id),
                           framesCache.restoringThreadID != thread.id,
                           framesCache.initialPlacementThreadID != thread.id {
                            let offsetY = dampedScroller.currentTopOffsetY() ?? framesCache.lastContentOffsetY
                            let atBottom = dampedScroller.isAttached ? (scrollChrome.isNearBottom && dampedScroller.isAtBottom) : scrollChrome.isNearBottom
                            viewModel.recordTimelineScrollMemory(
                                .init(offsetY: offsetY, wasAtBottom: atBottom),
                                for: thread.id
                            )
                        }
                        framesCache.restoringThreadID = nil
                        framesCache.initialPlacementThreadID = nil
                        framesCache.scrollThrottleTask?.cancel()
                        framesCache.scrollThrottleTask = nil
                        framesCache.postCompletionClampTask?.cancel()
                        framesCache.postCompletionClampTask = nil
                        framesCache.prewarmTask?.cancel()
                        framesCache.prewarmTask = nil
                        framesCache.minimapJumpPrewarmTask?.cancel()
                        framesCache.minimapJumpPrewarmTask = nil
                        dampedScroller.onScrollMetricsChanged = nil
                        dampedScroller.onUserDetachmentChanged = nil
                        dampedScroller.onContentFilledViewportChanged = nil
                        dampedScroller.onWillPerformKeyboardJump = nil
                        dampedScroller.onInterceptKeyboardAction = nil
                        dampedScroller.onProgrammaticJumpCleared = nil
                        dampedScroller.detach()
                        scrollGate.resetImmediately()
                        virtualTimelineController.clearForReuseOrDismantle()
                        webTimelineController.clearForReuseOrDismantle()
                    }
                    .onChange(of: isSlotVisible) { _, visible in
                        dampedScroller.setPaused(!visible)
                        if !visible {
                            scrollGate.resetImmediately()
                            framesCache.scrollMemoryDebounceTimer?.invalidate()
                            framesCache.scrollMemoryDebounceTimer = nil
                            framesCache.scrollThrottleTask?.cancel()
                            framesCache.scrollThrottleTask = nil
                            framesCache.postCompletionClampTask?.cancel()
                            framesCache.postCompletionClampTask = nil
                            framesCache.prewarmTask?.cancel()
                            framesCache.prewarmTask = nil
                            framesCache.minimapJumpPrewarmTask?.cancel()
                            framesCache.minimapJumpPrewarmTask = nil
                        } else {
                            bindScrollerCallbacks(for: thread, proxy: proxy)
                        }
                        syncActiveFooterPinning(for: thread)
                    }
                    .onChange(of: thread.id) { oldThreadID, _ in
                        selectionPillHost.activeCoordinator?.clearSelection()
                        AlmaActiveSelectionRegistry.shared.clearActiveIfBound(to: selectionPillHost)
                        scrollGate.resetImmediately()
                        rowStateStore.clearAll()
                        virtualTimelineController.clearTemporaryPinnedScrollUUIDs()
                        framesCache.clearMinimapCache()
                        framesCache.scrollMemoryDebounceTimer?.invalidate()
                        framesCache.scrollMemoryDebounceTimer = nil
                        framesCache.prewarmTask?.cancel()
                        framesCache.prewarmTask = nil
                        framesCache.minimapJumpPrewarmTask?.cancel()
                        framesCache.minimapJumpPrewarmTask = nil
                        if framesCache.lastObservedThreadID == oldThreadID,
                           isLiveScrollMemoryEligible(for: oldThreadID),
                           framesCache.restoringThreadID != oldThreadID,
                           framesCache.initialPlacementThreadID != oldThreadID {
                            viewModel.recordTimelineScrollMemory(
                                .init(offsetY: framesCache.lastContentOffsetY, wasAtBottom: framesCache.lastObservedNearBottom),
                                for: oldThreadID
                            )
                        }
                        bindScrollerCallbacks(for: thread, proxy: proxy)
                        applyScrollPositionOnAppearOrSwitch(for: thread, proxy: proxy)
                        syncActiveFooterPinning(for: thread)
                    }
                    .onChange(of: ThreadScopedChangeValue(threadID: thread.id, value: thread.turns.count)) { old, new in
                        guard old.threadID == new.threadID else { return }
                        let oldCount = old.value
                        let newCount = new.value
                        if scrollChrome.isNearBottom && !dampedScroller.isUserDetachedFromBottom {
                            framesCache.pinnedTurnID = nil
                            let markerCount = framesCache.minimapMarkers(for: thread).count
                            scrollChrome.activeTurnIndex = markerCount > 0 ? markerCount - 1 : nil
                        }
                        let adjusted = AgentTimelineScrollView.adjustedWindowCountForTurnCountChange(
                            currentWindowCount: visibleWindowCount,
                            oldTurnCount: oldCount,
                            newTurnCount: newCount,
                            isFlatAlmaMode: isFlatAlmaMode
                        )
                        if adjusted != visibleWindowCount {
                            setVisibleWindowCount(adjusted, for: thread.id)
                        }
                    }
                    .onChange(of: ThreadScopedChangeValue(threadID: thread.id, value: cachedMarkers.count)) { old, new in
                        guard old.threadID == new.threadID else { return }
                        if scrollChrome.isNearBottom && !dampedScroller.isUserDetachedFromBottom {
                            framesCache.pinnedTurnID = nil
                            scrollChrome.activeTurnIndex = new.value > 0 ? new.value - 1 : nil
                        }
                    }
                    .onChange(of: ThreadScopedChangeValue(threadID: thread.id, value: timelineFingerprint)) { old, new in
                        framesCache.latestThread = thread
                        syncActiveFooterPinning(for: thread)
                        guard isSlotVisible,
                              old.threadID == new.threadID,
                              scrollChrome.isNearBottom,
                              !dampedScroller.isUserDetachedFromBottom,
                              !dampedScroller.isDraggingKnob,
                              framesCache.initialPlacementThreadID != thread.id else { return }
                        if !dampedScroller.isAttached {
                            let streaming = thread.isRunning || (thread.turns.last?.status.isActive ?? false)
                            scheduleSmoothAutoScroll(proxy: proxy, isStreaming: streaming)
                        }
                    }
                    .onChange(of: ThreadScopedChangeValue(threadID: thread.id, value: thread.isRunning)) { old, new in
                        framesCache.latestThread = thread
                        let wasRunning = old.value
                        let nowRunning = new.value
                        if !wasRunning && nowRunning {
                            dampedScroller.cancelPostStreamGrace()
                            syncActiveFooterPinning(for: thread)
                            viewModel.clearTimelineScrollMemory(for: thread.id)
                            if framesCache.restoringThreadID == thread.id {
                                framesCache.restoringThreadID = nil
                            }
                        } else if old.threadID == new.threadID && wasRunning && !nowRunning {
                            framesCache.postCompletionClampTask?.cancel()
                            framesCache.postCompletionClampTask = nil
                            if scrollChrome.isNearBottom && !dampedScroller.isUserDetachedFromBottom && !dampedScroller.isDraggingKnob {
                                if dampedScroller.isAttached {
                                    dampedScroller.beginPostStreamGrace(duration: 0.35)
                                    syncActiveFooterPinning(for: thread)
                                    let distanceFromBottom = dampedScroller.distanceFromBottom ?? 0
                                    if distanceFromBottom > 0.5 {
                                        _ = dampedScroller.chaseBottom(omega: TimelineScrollPhysics.streamingFollowOmega)
                                    }
                                } else {
                                    syncActiveFooterPinning(for: thread)
                                    var tx = Transaction(animation: nil)
                                    tx.disablesAnimations = true
                                    withTransaction(tx) {
                                        if let lastTurnID = thread.turns.last?.id {
                                            proxy.scrollTo(lastTurnID, anchor: .bottom)
                                        }
                                        proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                                    }
                                }
                            } else {
                                dampedScroller.cancelPostStreamGrace()
                                syncActiveFooterPinning(for: thread)
                                dampedScroller.clampToBoundsIfOvershot()
                            }
                        } else {
                            syncActiveFooterPinning(for: thread)
                        }
                    }
                    .onChange(of: thread.isSettled) { _, isSettled in
                        if isSettled {
                            viewModel.clearTimelineScrollMemory(for: thread.id)
                            if framesCache.restoringThreadID == thread.id {
                                framesCache.restoringThreadID = nil
                            }
                        }
                    }
                    .onChange(of: clampToBottomToken) { _, _ in
                        framesCache.scrollThrottleTask?.cancel()
                        framesCache.scrollThrottleTask = nil
                        framesCache.pinnedTurnID = nil
                        dampedScroller.setUserDetachedFromBottom(false)
                        let markerCount = MinimapTickLayout.markers(for: thread.turns).count
                        scrollChrome.activeTurnIndex = markerCount > 0 ? markerCount - 1 : nil
                        framesCache.lastAutoScrollAt = Date()
                        if isFlatAlmaMode {
                            webTimelineController.scrollToBottom(animated: false)
                        } else if dampedScroller.isAttached {
                            dampedScroller.pinToBottomImmediately()
                        } else {
                            var tx = Transaction(animation: nil)
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                if let lastTurnID = thread.turns.last?.id {
                                    proxy.scrollTo(lastTurnID, anchor: .bottom)
                                }
                                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: scrollToBottomToken) { _, _ in
                        framesCache.scrollThrottleTask?.cancel()
                        framesCache.scrollThrottleTask = nil
                        framesCache.pinnedTurnID = nil
                        dampedScroller.setUserDetachedFromBottom(false)
                        let markerCount = MinimapTickLayout.markers(for: thread.turns).count
                        scrollChrome.activeTurnIndex = markerCount > 0 ? markerCount - 1 : nil
                        framesCache.lastAutoScrollAt = Date()
                        if isFlatAlmaMode {
                            setNearBottom(true)
                        } else if dampedScroller.isAttached {
                            virtualTimelineController.clearTransientBottomPadding()
                            prepositionAndEaseToBottom(
                                for: thread,
                                targetTurnID: thread.turns.last?.id,
                                settleImmediatelyIfUnderThreshold: false,
                                onSettled: {
                                    guard !dampedScroller.isUserDetachedFromBottom else { return }
                                    setNearBottom(true)
                                    syncActiveFooterPinning(for: framesCache.latestThread ?? thread)
                                }
                            )
                        } else {
                            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.36)) {
                                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: sendScrollToken) { _, _ in
                        handleSendScrollToken(for: thread, proxy: proxy)
                    }
                    .onChange(of: matchingTimelineJump?.token) { _, _ in
                        handlePendingTimelineJumpIfNeeded(
                            for: thread,
                            windowRange: windowRange,
                            effectiveWindowCount: effectiveWindowCount,
                            proxy: proxy
                        )
                    }
                    .onChange(of: externalClearSelectionToken) { _, _ in
                        selectionPillHost.activeCoordinator?.clearSelection()
                        AlmaActiveSelectionRegistry.shared.clearActiveIfBound(to: selectionPillHost)
                    }
                    .onChange(of: externalSnapToBottomToken) { _, _ in
                        framesCache.pinnedTurnID = nil
                        dampedScroller.setUserDetachedFromBottom(false)
                        setNearBottom(true)
                        let markerCount = MinimapTickLayout.markers(for: thread.turns).count
                        scrollChrome.activeTurnIndex = markerCount > 0 ? markerCount - 1 : nil
                        if isFlatAlmaMode {
                            webTimelineController.scrollToBottom(animated: false)
                        } else if dampedScroller.isAttached {
                            dampedScroller.snapToBottom()
                        } else {
                            var tx = Transaction(animation: nil)
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: bottomOverlayInset) { oldInset, newInset in
                        handleBottomOverlayInsetChange(
                            oldInset: oldInset,
                            newInset: newInset,
                            for: thread,
                            proxy: proxy
                        )
                    }
                }
                }
            } else {
                let emptySymbol: String = if isPendingNewWorktree {
                    "arrow.triangle.branch"
                } else if isClosedEmpty {
                    "bubble.left"
                } else {
                    "bubble.left.and.text.bubble.right"
                }
                let resolvedEmptyTitle: String = if isPendingNewWorktree {
                    L("New Worktree Thread", "新建 Worktree 会话")
                } else if let scratchWorkingPath, !scratchWorkingPath.isEmpty {
                    L("General Chat (No Project)", "无项目会话（自由对话）")
                } else if isClosedEmpty {
                    L("No Active Thread", "无打开会话")
                } else {
                    emptyTitle
                }
                let resolvedEmptyDetail: String = if isPendingNewWorktree {
                    L("Type a prompt below — a new worktree, branch, and thread will be created from the selected branch when you send.",
                      "在下方输入任务 — 发送时将基于选中分支自动新建 Worktree、分支与会话。")
                } else if let scratchWorkingPath, !scratchWorkingPath.isEmpty {
                    L("Ask questions unrelated to any project. Temporary working directory: \(scratchWorkingPath)",
                      "可询问与任何项目无关的问题，临时工作目录：\(scratchWorkingPath)")
                } else if isClosedEmpty {
                    L("Select a thread from the sidebar, press ⌘N, or type below to start a new conversation.",
                      "可在左侧选择会话、按 ⌘N，或在下方直接输入开始新会话。")
                } else {
                    emptyDetail
                }
                EmptyListState(
                    symbol: emptySymbol,
                    title: resolvedEmptyTitle,
                    detail: resolvedEmptyDetail
                )
                .padding(.bottom, max(0, bottomOverlayInset))
            }
        }
        .clipped()
        .background(
            TimelineFocusBridgeHost(
                viewModel: viewModel,
                isFlatAlmaMode: isFlatAlmaMode,
                isSideChatTimeline: isSideChatTimeline,
                isSlotVisible: isSlotVisible,
                hasComposer: thread?.origin != .subagent,
                webTimelineController: webTimelineController,
                dampedScroller: dampedScroller,
                selectionPillHost: selectionPillHost
            )
        )
        .task(id: thread?.id) {
            guard let activeThread = thread else {
                hydratedThreadID = nil
                framesCache.activeWindowThreadID = nil
                visibleWindowCount = AgentTimelineScrollView.initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode)
                resetScrollState(for: [])
                return
            }
            let targetID = activeThread.id
            let hasJump = matchingTimelineJump?.threadID == targetID
            let shouldRestore = AgentTimelineScrollView.shouldRestoreSavedScroll(
                for: activeThread,
                memory: viewModel.timelineScrollMemoryByThreadID[targetID],
                hasTimelineJump: hasJump
            )
            let rememberedWindowCount = (shouldRestore || hasJump)
                ? viewModel.timelineVisibleWindowByThreadID[targetID]
                : nil
            let targetWindowCount = AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: activeThread.turns,
                rememberedWindowCount: rememberedWindowCount,
                isFlatAlmaMode: isFlatAlmaMode
            )
            framesCache.activeWindowThreadID = targetID
            if activeThread.turns.isEmpty {
                visibleWindowCount = AgentTimelineScrollView.initialWindowTurnCount(isFlatAlmaMode: isFlatAlmaMode)
                resetScrollState(for: [])
                hydratedThreadID = targetID
                return
            }
            setVisibleWindowCount(targetWindowCount, for: targetID)

            let blockingWindowCount = shouldRestore ? targetWindowCount : min(targetWindowCount, 2)
            let isTailWarm = AgentTimelineScrollView.isTailWindowWarm(
                for: activeThread,
                windowCount: blockingWindowCount,
                isFlatAlmaMode: isFlatAlmaMode
            )
            let alreadyHydrated = (hydratedThreadID == targetID)
                || framesCache.warmHydratedThreadIDs.contains(targetID)
                || isTailWarm
                || !AgentTimelineScrollView.needsDeferredHydration(for: activeThread)

            let repoRoot = activeThread.worktreePath ?? activeThread.repoRootPath ?? defaultRepoRootPath
            let maxWidth = currentMarkdownMaxWidth
            let disclosureMode = toolDisclosureMode
            let mermaidStyle = MarkdownTypographyStyle.current().mermaidTextStyle
            let flatMode = isFlatAlmaMode

            if alreadyHydrated {
                // Record hydration in non-observed cache so warm switches don't trigger a 2nd SwiftUI body re-evaluation.
                framesCache.warmHydratedThreadIDs.insert(targetID)
                if activeThread.turns.count > targetWindowCount {
                    scheduleBackgroundPrewarm(for: activeThread, windowCount: activeThread.turns.count, autoExpandToFullThread: isFlatAlmaMode)
                }
                return
            }

            // Cold heavy thread: reset scroll state while loading screen is visible, yield once without a forced
            // 16ms sleep, prewarm only the immediately visible tail turns, then mount and warm older turns asynchronously.
            resetScrollState(for: activeThread.turns, initialNearBottom: !shouldRestore)
            framesCache.initialPlacementThreadID = targetID
            if shouldRestore {
                framesCache.restoringThreadID = targetID
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            let blockingPrewarmTask = Task.detached(priority: .userInitiated) {
                AgentTimelineScrollView.prewarmTimelineWindow(
                    for: activeThread,
                    windowCount: blockingWindowCount,
                    repoRootPath: repoRoot,
                    mermaidAvailableWidth: maxWidth,
                    toolDisclosureMode: disclosureMode,
                    mermaidTextStyle: mermaidStyle,
                    isFlatAlmaMode: flatMode
                )
            }
            await withTaskCancellationHandler {
                await blockingPrewarmTask.value
            } onCancel: {
                blockingPrewarmTask.cancel()
            }
            guard !Task.isCancelled else { return }
            framesCache.warmHydratedThreadIDs.insert(targetID)
            hydratedThreadID = targetID
            if activeThread.turns.count > targetWindowCount {
                scheduleBackgroundPrewarm(for: activeThread, windowCount: activeThread.turns.count, autoExpandToFullThread: isFlatAlmaMode)
            }
        }
    }

    @ViewBuilder
    private func timelineLoadingView(for thread: AgentThreadRecord) -> some View {
        VStack(spacing: 12) {
            if isFlatAlmaMode {
                AlmaParticleOrbView(kind: .followingThread, size: 28)
            } else {
                AlmaWorkingDotGrid(phase: .circleOrbit, size: 22)
            }
            VStack(spacing: 4) {
                AlmaShimmerText(
                    text: L("Loading conversation…", "正在加载会话…"),
                    isActive: true,
                    font: .ui(size: 12.5, weight: .medium)
                )
                Text(L("\(thread.persistedTurnCount) turns", "共 \(thread.persistedTurnCount) 轮对话"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, max(0, bottomOverlayInset))
    }

    @ViewBuilder
    private func earlierTurnsBanner(threadID: UUID, hiddenOlderCount: Int, totalTurns: Int) -> some View {
        let batchCount = AgentTimelineScrollView.loadMoreBatchCount(isFlatAlmaMode: isFlatAlmaMode)
        let nextBatch = min(batchCount, hiddenOlderCount)
        HStack(spacing: 8) {
            Button {
                dampedScroller.armTopExpansionAnchor()
                setVisibleWindowCount(min(totalTurns, visibleWindowCount + batchCount), for: threadID)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.ui(size: 10.5, weight: .medium))
                    Text(L(
                        "Load \(nextBatch) earlier turns (\(hiddenOlderCount) remaining)",
                        "加载更早的 \(nextBatch) 轮（还有 \(hiddenOlderCount) 轮）"
                    ))
                    .font(.ui(size: 11, weight: .medium))
                }
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .modifier(OptionalFlatChipSurfaceModifier(isFlatAlmaMode: isFlatAlmaMode))
            }
            .buttonStyle(.plain)

            if hiddenOlderCount > batchCount {
                Button {
                    dampedScroller.armTopExpansionAnchor()
                    setVisibleWindowCount(totalTurns, for: threadID)
                } label: {
                    Text(L("Load all", "全部展开"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .modifier(OptionalFlatChipSurfaceModifier(isFlatAlmaMode: isFlatAlmaMode))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 4)
    }

    private func setVisibleWindowCount(_ newCount: Int, for threadID: UUID) {
        if visibleWindowCount != newCount {
            visibleWindowCount = newCount
        }
        framesCache.activeWindowThreadID = threadID
        if viewModel.timelineVisibleWindowByThreadID[threadID] != newCount {
            viewModel.timelineVisibleWindowByThreadID[threadID] = newCount
        }
    }

    /// Resolves the sticky lazy/eager boundary for `windowRange`, remembering the anchor turn ID in the non-observed cache.
    private func resolvedEagerStartIndex(thread: AgentThreadRecord, windowRange: Range<Int>) -> Int {
        let cache = framesCache
        var previousIndex: Int?
        if cache.splitThreadID == thread.id, let anchorID = cache.eagerStartTurnID {
            previousIndex = thread.turns[windowRange].lastIndex(where: { $0.id == anchorID })
        }
        let resolved = AgentTimelineScrollView.resolvedStickyEagerStartIndex(
            previousEagerStartIndex: previousIndex,
            windowRange: windowRange,
            isFlatAlmaMode: isFlatAlmaMode
        ) {
            windowRange.lowerBound + AgentTimelineScrollView.splitWindowPrefixAndTailCount(
                for: thread.turns[windowRange],
                isFlatAlmaMode: isFlatAlmaMode
            ).lazyPrefixCount
        }
        cache.splitThreadID = thread.id
        cache.eagerStartTurnID = thread.turns.indices.contains(resolved) ? thread.turns[resolved].id : nil
        return resolved
    }

    private func quoteTextIntoComposer(_ quote: String) {
        if let onAskSelectionOverride {
            onAskSelectionOverride(quote)
            return
        }
        let formatted = AgentTimelineScrollView.formatSelectionQuote(quote)
        guard !formatted.isEmpty else { return }
        if viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.draftText = formatted
        } else {
            viewModel.draftText += "\n\n" + formatted
        }
        viewModel.composerFocusToken += 1
    }

    private func citeTextIntoComposer(
        thread: AgentThreadRecord,
        turnID: UUID,
        text: String,
        prefix: String?,
        suffix: String?,
        comment: String?
    ) {
        if let onCiteSelectionOverride {
            onCiteSelectionOverride(turnID, text, prefix, suffix, comment)
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedComment = (trimmedComment?.isEmpty == false) ? trimmedComment : nil
        let citation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: thread.id,
            turnID: turnID,
            messageID: "turn-\(turnID.uuidString)",
            text: String(trimmed.prefix(AssistantCitation.maxTextLength)),
            prefix: prefix,
            suffix: suffix,
            comment: normalizedComment,
            sourceOrigin: thread.origin
        )
        let token = citation.encodeMarkdownLink()
        if viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.draftText = token + " "
        } else {
            let separator = viewModel.draftText.hasSuffix("\n") || viewModel.draftText.hasSuffix(" ") ? "" : " "
            viewModel.draftText += separator + token + " "
        }
        viewModel.composerFocusToken += 1
    }

    private func handleViewportSizeChanged(_ newSize: CGSize, for thread: AgentThreadRecord, proxy: ScrollViewProxy) {
        guard abs(newSize.width - viewportSize.width) > 0.5 || abs(newSize.height - viewportSize.height) > 0.5 else { return }
        let previousSize = viewportSize
        let widthChanged = previousSize.width > 1 && abs(newSize.width - previousSize.width) > 0.5
        let shouldPinBottom = AgentTimelineScrollView.shouldKeepBottomOnViewportSizeChange(
            previous: previousSize,
            current: newSize
        )
        viewportSize = newSize
        syncActiveFooterPinning(for: thread)
        refreshActiveTurnIndex(turns: thread.turns)
        if isSlotVisible && shouldPinBottom && scrollChrome.isNearBottom && !dampedScroller.isUserDetachedFromBottom && !dampedScroller.hasRecentUserScrollInput {
            if framesCache.initialPlacementThreadID == thread.id || dampedScroller.initialPlacementThreadID == thread.id {
                dampedScroller.snapToBottom()
            } else if dampedScroller.isAttached {
                if widthChanged {
                    _ = dampedScroller.beginSynchronousBottomFollow(duration: 0.25)
                } else if footerPinState.pinnedTurnID != nil || dampedScroller.isContinuousBottomPinEnabled {
                    dampedScroller.pinToBottomImmediately()
                } else {
                    _ = dampedScroller.chaseBottom(omega: TimelineScrollPhysics.almaFollowOmega)
                }
            } else {
                withAnimation(.almaDisclosureSpring) {
                    proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                }
            }
        }
    }

    private func bindScrollerCallbacks(for activeThread: AgentThreadRecord, proxy: ScrollViewProxy) {
        framesCache.latestThread = activeThread
        dampedScroller.scrollGate = scrollGate
        scrollGate.onScrollBegan = { [weak framesCache, weak virtualTimelineController] in
            virtualTimelineController?.handleScrollBegan()
            guard let framesCache else { return }
            for relay in framesCache.hoverRelaysByTurnID.values {
                relay.clearAllHover()
            }
        }
        scrollGate.onScrollSettled = { [weak virtualTimelineController] in
            virtualTimelineController?.handleScrollSettled()
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            refreshActiveTurnIndex(turns: currentThread.turns, force: true)
        }
        dampedScroller.onProgrammaticJumpCleared = {
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            refreshActiveTurnIndex(turns: currentThread.turns, force: true)
        }
        dampedScroller.onUserDetachmentChanged = { detached in
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            if detached {
                framesCache.scrollThrottleTask?.cancel()
                framesCache.scrollThrottleTask = nil
                if framesCache.restoringThreadID == currentThread.id {
                    framesCache.restoringThreadID = nil
                }
                if framesCache.initialPlacementThreadID == currentThread.id {
                    framesCache.initialPlacementThreadID = nil
                }
                setNearBottom(false)
                if !scrollGate.isScrollActive && !dampedScroller.isProgrammaticJumpInFlight {
                    refreshActiveTurnIndex(turns: currentThread.turns, force: false)
                }
            } else {
                framesCache.pinnedTurnID = nil
                setNearBottom(true)
                if !scrollGate.isScrollActive && !dampedScroller.isProgrammaticJumpInFlight {
                    let count = framesCache.minimapMarkers(for: currentThread).count
                    scrollChrome.activeTurnIndex = count > 0 ? count - 1 : nil
                }
            }
        }
        dampedScroller.onContentFilledViewportChanged = { filled in
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            if hasContentReachedBottom != filled {
                hasContentReachedBottom = filled
                syncActiveFooterPinning(for: currentThread)
            }
        }
        dampedScroller.onScrollMetricsChanged = { metrics in
            handleNativeScrollMetrics(metrics)
        }
        dampedScroller.onInterceptKeyboardAction = { action in
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            return jumpToAdjacentTimelineNode(action, for: currentThread, proxy: proxy)
        }
        dampedScroller.onWillPerformKeyboardJump = { action in
            if isFlatAlmaMode {
                _ = virtualTimelineController.applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
            }
            let currentThread = framesCache.latestThread ?? self.thread ?? activeThread
            guard !currentThread.turns.isEmpty else { return }
            let totalTurns = currentThread.turns.count
            let activeWin = (framesCache.activeWindowThreadID == currentThread.id)
                ? visibleWindowCount
                : AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                    for: currentThread.turns,
                    rememberedWindowCount: viewModel.timelineVisibleWindowByThreadID[currentThread.id],
                    isFlatAlmaMode: isFlatAlmaMode
                )
            let winRange = AgentTimelineScrollView.visibleWindowRange(
                totalTurns: totalTurns,
                windowCount: activeWin
            )
            let prewarmRange: Range<Int> = switch action {
            case .jumpToTop:
                winRange.lowerBound..<min(winRange.upperBound, winRange.lowerBound + 6)
            case .jumpToBottom:
                max(winRange.lowerBound, winRange.upperBound - 4)..<winRange.upperBound
            default:
                0..<0
            }
            guard !prewarmRange.isEmpty else { return }
            let repoRoot = turnRepoRootPath(for: currentThread)
            let maxWidth = currentMarkdownMaxWidth
            let disclosureMode = toolDisclosureMode
            let mermaidStyle = MarkdownTypographyStyle.current().mermaidTextStyle
            let flatMode = isFlatAlmaMode
            framesCache.minimapJumpPrewarmTask?.cancel()
            framesCache.minimapJumpPrewarmTask = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return }
                AgentTimelineScrollView.prewarmTurns(
                    in: prewarmRange,
                    thread: currentThread,
                    repoRootPath: repoRoot,
                    mermaidAvailableWidth: maxWidth,
                    toolDisclosureMode: disclosureMode,
                    mermaidTextStyle: mermaidStyle,
                    isFlatAlmaMode: flatMode
                )
            }
        }
    }

    private struct CitationHighlightSpec: Sendable {
        let turnID: UUID
        let rowTargetID: UUID?
        let snippetText: String
        let prefix: String?
        let suffix: String?
    }

    private func handleScrubToTurn(
        markerIndex: Int,
        for thread: AgentThreadRecord,
        windowRange: Range<Int>,
        proxy: ScrollViewProxy
    ) {
        let currentMarkers = framesCache.minimapMarkers(for: thread)
        guard currentMarkers.indices.contains(markerIndex) else { return }
        let targetMarker = currentMarkers[markerIndex]
        let targetTurnIndex = targetMarker.turnIndex
        guard thread.turns.indices.contains(targetTurnIndex) else { return }
        let targetID = targetMarker.scrollTargetID

        dampedScroller.stop()
        dampedScroller.setUserDetachedFromBottom(true)
        framesCache.pinnedTurnID = targetID
        setNearBottom(false)
        scrollChrome.activeTurnIndex = markerIndex

        if isFlatAlmaMode {
            framesCache.lastWebScrollAt = Date()
            if targetTurnIndex < windowRange.lowerBound {
                let expandedCount = min(thread.turns.count, max(visibleWindowCount, thread.turns.count - targetTurnIndex + 2))
                setVisibleWindowCount(expandedCount, for: thread.id)
            }
            webTimelineController.scrollToTurn(targetID: targetID, animated: false, centerInViewport: false)
            return
        }

        let scrubToTarget: @MainActor (Range<Int>) -> Void = { activeWindow in
            if dampedScroller.isAttached,
               let sv = dampedScroller.attachedScrollView {
                if let targetOffsetY = turnAnchorRegistry.topOffsetY(forTurnID: targetID, in: sv) {
                    _ = dampedScroller.scrollToTopOffsetY(targetOffsetY)
                    return
                }
                let docH = sv.documentView?.bounds.height ?? 0
                let mounted = turnAnchorRegistry.mountedTopOffsetsY(in: sv)
                let estimatedY = AgentTimelineScrollView.estimatedTopOffsetY(
                    forMarker: targetMarker,
                    windowRange: activeWindow,
                    turns: thread.turns,
                    mountedOffsetsByTargetID: mounted,
                    measuredHeightsByTurnID: framesCache.measuredTurnHeightsByID,
                    documentHeight: docH,
                    verticalPadding: verticalPadding,
                    isFlatAlmaMode: isFlatAlmaMode
                )
                _ = dampedScroller.scrollToTopOffsetY(estimatedY)
            } else {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    proxy.scrollTo(targetID, anchor: .top)
                }
            }
        }

        if targetTurnIndex < windowRange.lowerBound {
            let expandedCount = min(thread.turns.count, max(visibleWindowCount, thread.turns.count - targetTurnIndex + 2))
            setVisibleWindowCount(expandedCount, for: thread.id)
            Task { @MainActor in
                await Task.yield()
                guard self.thread?.id == thread.id else { return }
                let activeWindow = AgentTimelineScrollView.visibleWindowRange(
                    totalTurns: thread.turns.count,
                    windowCount: expandedCount
                )
                scrubToTarget(activeWindow)
            }
        } else {
            scrubToTarget(windowRange)
        }
    }

    private func handleSendScrollToken(for thread: AgentThreadRecord, proxy: ScrollViewProxy) {
        framesCache.scrollThrottleTask?.cancel()
        framesCache.scrollThrottleTask = nil
        let targetTurnID = thread.turns.last?.id
        framesCache.pinnedTurnID = nil
        dampedScroller.setUserDetachedFromBottom(false)
        let sendGen = dampedScroller.isAttached ? dampedScroller.beginProgrammaticTimelineJump() : nil
        let markerCount = MinimapTickLayout.markers(for: thread.turns).count
        scrollChrome.activeTurnIndex = markerCount > 0 ? markerCount - 1 : nil
        framesCache.lastAutoScrollAt = Date()

        flightCoordinator?.beginWaitingForSpaceClearance(for: targetTurnID)
        let coordinator = flightCoordinator

        Task { @MainActor in
            await Task.yield()
            guard !dampedScroller.isUserDetachedFromBottom else {
                if let sendGen {
                    dampedScroller.finishProgrammaticTimelineJump(generation: sendGen)
                }
                coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                return
            }
            if isFlatAlmaMode {
                setNearBottom(true)
                coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                return
            }
            if dampedScroller.isAttached {
                if isFlatAlmaMode {
                    virtualTimelineController.clearTransientBottomPadding()
                    virtualTimelineController.ensureTailRowsMounted(forTurnID: targetTurnID)
                } else if let scrollView = dampedScroller.attachedScrollView {
                    scrollView.layoutSubtreeIfNeeded()
                    scrollView.documentView?.layoutSubtreeIfNeeded()
                }
                let neededDistance = dampedScroller.distanceFromBottom ?? 0
                if neededDistance <= 2.0 {
                    if let sendGen {
                        dampedScroller.finishProgrammaticTimelineJump(generation: sendGen)
                    }
                    setNearBottom(true)
                    syncActiveFooterPinning(for: framesCache.latestThread ?? thread)
                    coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                } else {
                    prepositionAndEaseToBottom(
                        for: thread,
                        targetTurnID: targetTurnID,
                        settleImmediatelyIfUnderThreshold: true,
                        existingGeneration: sendGen,
                        onSettled: {
                            guard !dampedScroller.isUserDetachedFromBottom else {
                                coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                                return
                            }
                            setNearBottom(true)
                            syncActiveFooterPinning(for: framesCache.latestThread ?? thread)
                            coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                        },
                        onFailedToStart: {
                            coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
                        }
                    )
                }
            } else {
                setNearBottom(true)
                withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.34)) {
                    proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                }
                try? await Task.sleep(for: .milliseconds(350))
                coordinator?.notifySpaceReadyAndLaunch(for: targetTurnID)
            }
        }
    }

    private func handleBottomOverlayInsetChange(
        oldInset: CGFloat,
        newInset: CGFloat,
        for thread: AgentThreadRecord,
        proxy: ScrollViewProxy
    ) {
        let isPendingSendShrink = dampedScroller.isProgrammaticJumpInFlight
            || (flightCoordinator?.activeFlight != nil && (CACurrentMediaTime() - viewModel.lastDispatchedSendAt) < 0.35)
        if isFlatAlmaMode {
            virtualTimelineController.updateBottomSpacerHeight(
                16 + max(0, newInset) + 18 + verticalPadding,
                preserveFloorOnShrink: isPendingSendShrink
            )
        }
        syncActiveFooterPinning(for: thread)
        guard isSlotVisible,
              abs(newInset - oldInset) > 0.5 else { return }
        if isPendingSendShrink {
            return
        }
        if isFlatAlmaMode && dampedScroller.isAttached {
            return
        }
        if dampedScroller.isUserDetachedFromBottom {
            if newInset < oldInset {
                dampedScroller.clampToBoundsIfOvershot()
            }
            return
        }
        guard scrollChrome.isNearBottom,
              !dampedScroller.hasRecentUserScrollInput else { return }
        if framesCache.initialPlacementThreadID == thread.id || dampedScroller.initialPlacementThreadID == thread.id {
            dampedScroller.snapToBottom()
            return
        }
        if dampedScroller.isAttached {
            _ = dampedScroller.beginSynchronousBottomFollow(duration: 0.25)
        } else {
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
            }
        }
    }

    private func handlePendingTimelineJumpIfNeeded(
        for thread: AgentThreadRecord,
        windowRange: Range<Int>,
        effectiveWindowCount: Int,
        proxy: ScrollViewProxy
    ) {
        guard let jump = matchingTimelineJump,
              jump.threadID == thread.id,
              framesCache.lastHandledTimelineJumpToken != jump.token else { return }
        framesCache.lastHandledTimelineJumpToken = jump.token

        let resolvedMatch = AssistantCitationCodec.resolveTimelineMatch(
            turnID: jump.turnID,
            messageID: jump.messageID,
            snippetText: jump.snippetText,
            prefix: jump.prefix,
            suffix: jump.suffix,
            in: thread.turns
        )
        let targetIdx: Int? = resolvedMatch?.turnIndex ?? {
            if let turnID = jump.turnID,
               let idx = thread.turns.firstIndex(where: { $0.id == turnID }) {
                return idx
            }
            return thread.turns.indices.last
        }()
        guard let index = targetIdx, thread.turns.indices.contains(index) else { return }
        let targetTurn = thread.turns[index]
        let preferredTargetID = resolvedMatch?.preferredScrollTargetID ?? targetTurn.id
        let rowTargetID: UUID? = (preferredTargetID != targetTurn.id) ? preferredTargetID : nil
        let citationSpec: CitationHighlightSpec? = jump.snippetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : CitationHighlightSpec(
                turnID: targetTurn.id,
                rowTargetID: rowTargetID,
                snippetText: jump.snippetText,
                prefix: jump.prefix,
                suffix: jump.suffix
            )
        let markers = MinimapTickLayout.markers(for: thread.turns)
        let markerIndex = markers.firstIndex(where: { $0.scrollTargetID == targetTurn.id })
            ?? markers.firstIndex(where: { $0.turnID == targetTurn.id })
            ?? index
        let jumpMarker: MinimapUserMarker = {
            if let rowTargetID {
                return MinimapUserMarker(
                    id: "cite-\(rowTargetID.uuidString)",
                    turnIndex: index,
                    turnID: targetTurn.id,
                    scrollTargetID: rowTargetID,
                    userMessage: targetTurn.userMessage,
                    assistantExcerpt: "",
                    timestamp: targetTurn.startedAt,
                    changedFiles: targetTurn.changedFiles,
                    contentLength: targetTurn.userMessage.count,
                    hasChanges: !targetTurn.changedFiles.isEmpty,
                    isActive: targetTurn.status.isActive
                )
            }
            if markers.indices.contains(markerIndex) {
                return markers[markerIndex]
            }
            return MinimapUserMarker(
                id: targetTurn.id.uuidString,
                turnIndex: index,
                turnID: targetTurn.id,
                scrollTargetID: targetTurn.id,
                userMessage: targetTurn.userMessage,
                assistantExcerpt: "",
                timestamp: targetTurn.startedAt,
                changedFiles: targetTurn.changedFiles,
                contentLength: targetTurn.userMessage.count,
                hasChanges: !targetTurn.changedFiles.isEmpty,
                isActive: targetTurn.status.isActive
            )
        }()
        performSmoothTimelineJump(
            for: thread,
            targetMarker: jumpMarker,
            markerIndex: markerIndex,
            totalMarkerCount: max(1, markers.count),
            windowRange: windowRange,
            effectiveWindowCount: effectiveWindowCount,
            proxy: proxy,
            centerInViewport: true,
            flashHighlightOnArrival: citationSpec == nil,
            citationHighlight: citationSpec
        )
    }

    private func jumpToAdjacentTimelineNode(
        _ action: AlmaScrollKeyAction,
        for thread: AgentThreadRecord,
        proxy: ScrollViewProxy? = nil
    ) -> Bool {
        let currentMarkers = framesCache.minimapMarkers(for: thread)
        guard let targetIndex = AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
            currentActiveIndex: scrollChrome.activeTurnIndex,
            markerCount: currentMarkers.count,
            action: action
        ),
        currentMarkers.indices.contains(targetIndex) else {
            return false
        }
        let currentWindowCount = (framesCache.activeWindowThreadID == thread.id)
            ? visibleWindowCount
            : AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: thread.turns,
                rememberedWindowCount: viewModel.timelineVisibleWindowByThreadID[thread.id],
                isFlatAlmaMode: isFlatAlmaMode
            )
        let windowRange = AgentTimelineScrollView.visibleWindowRange(
            totalTurns: thread.turns.count,
            windowCount: currentWindowCount
        )
        performSmoothTimelineJump(
            for: thread,
            targetMarker: currentMarkers[targetIndex],
            markerIndex: targetIndex,
            totalMarkerCount: currentMarkers.count,
            windowRange: windowRange,
            effectiveWindowCount: currentWindowCount,
            proxy: proxy,
            centerInViewport: false,
            flashHighlightOnArrival: true
        )
        return true
    }

    private func performSmoothTimelineJump(
        for thread: AgentThreadRecord,
        targetMarker: MinimapUserMarker,
        markerIndex: Int,
        totalMarkerCount: Int,
        windowRange: Range<Int>,
        effectiveWindowCount: Int,
        proxy: ScrollViewProxy?,
        centerInViewport: Bool = false,
        flashHighlightOnArrival: Bool = false,
        citationHighlight: CitationHighlightSpec? = nil
    ) {
        let targetTurnIndex = targetMarker.turnIndex
        guard thread.turns.indices.contains(targetTurnIndex) else { return }
        let targetID = targetMarker.scrollTargetID
        let isJumpingToLast = !centerInViewport && (markerIndex == totalMarkerCount - 1)
        let currentMarkers = framesCache.minimapMarkers(for: thread)
        let startTurnIndex = scrollChrome.activeTurnIndex.flatMap { idx in
            currentMarkers.indices.contains(idx) ? currentMarkers[idx].turnIndex : nil
        }

        // Keep bottom auto-pinning disabled while animating toward the target message
        // so jumping from top to the final question never snaps to the reply bottom first.
        dampedScroller.setUserDetachedFromBottom(true)
        let jumpGen = dampedScroller.beginProgrammaticTimelineJump()
        framesCache.pinnedTurnID = targetID
        setNearBottom(false)
        scrollChrome.activeTurnIndex = markerIndex

        let repoRoot = turnRepoRootPath(for: thread)
        let maxWidth = currentMarkdownMaxWidth
        let disclosureMode = toolDisclosureMode
        let mermaidStyle = MarkdownTypographyStyle.current().mermaidTextStyle
        let flatMode = isFlatAlmaMode
        let prewarmLower: Int
        let prewarmUpper: Int
        if let startTurnIndex, abs(startTurnIndex - targetTurnIndex) <= 6 {
            prewarmLower = max(0, min(startTurnIndex, targetTurnIndex) - 3)
            prewarmUpper = min(thread.turns.count, max(startTurnIndex, targetTurnIndex) + 4)
        } else {
            prewarmLower = max(0, targetTurnIndex - 3)
            prewarmUpper = min(thread.turns.count, targetTurnIndex + 4)
        }

        framesCache.minimapJumpPrewarmTask?.cancel()
        framesCache.minimapJumpPrewarmTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            AgentTimelineScrollView.prewarmTurns(
                in: prewarmLower..<prewarmUpper,
                thread: thread,
                repoRootPath: repoRoot,
                mermaidAvailableWidth: maxWidth,
                toolDisclosureMode: disclosureMode,
                mermaidTextStyle: mermaidStyle,
                isFlatAlmaMode: flatMode
            )
        }

        let needsWindowExpansion = targetTurnIndex < windowRange.lowerBound
        let expandedCount = needsWindowExpansion
            ? min(thread.turns.count, max(visibleWindowCount, thread.turns.count - targetTurnIndex + 2))
            : effectiveWindowCount
        if needsWindowExpansion {
            setVisibleWindowCount(expandedCount, for: thread.id)
        }

        let finishJump: @MainActor () -> Void = {
            guard self.thread?.id == thread.id,
                  dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
            dampedScroller.finishProgrammaticTimelineJump(generation: jumpGen)
            let liveThread = framesCache.latestThread ?? thread
            let distFromBottom = dampedScroller.distanceFromBottom ?? 0
            let settleAtBottom = isJumpingToLast && distFromBottom <= 96
            if settleAtBottom {
                framesCache.pinnedTurnID = nil
                dampedScroller.setUserDetachedFromBottom(false)
                setNearBottom(true)
            } else {
                framesCache.pinnedTurnID = targetID
                dampedScroller.setUserDetachedFromBottom(true)
                setNearBottom(false)
            }
            scrollChrome.activeTurnIndex = markerIndex
            refreshActiveTurnIndex(turns: liveThread.turns, force: true)
            if flashHighlightOnArrival && citationHighlight == nil {
                viewModel.flashHighlightedTurn(targetMarker.turnID)
            }
        }

        if isFlatAlmaMode {
            framesCache.lastWebScrollAt = Date()
            framesCache.lastWebJumpUntil = Date().addingTimeInterval(1.3)
            let webCitation = citationHighlight.map {
                AlmaWebTimelineController.WebCitationHighlight(
                    turnID: $0.turnID,
                    snippetText: $0.snippetText,
                    prefix: $0.prefix,
                    suffix: $0.suffix
                )
            }
            webTimelineController.scrollToTurn(
                targetID: targetID,
                animated: true,
                centerInViewport: centerInViewport,
                flashHighlight: false,
                citation: webCitation
            )
            dampedScroller.finishProgrammaticTimelineJump(generation: jumpGen)
            setNearBottom(false)
            scrollChrome.activeTurnIndex = markerIndex
            if flashHighlightOnArrival && citationHighlight == nil {
                viewModel.flashHighlightedTurn(targetMarker.scrollTargetID)
            }
            return
        }

        if !needsWindowExpansion,
           isFlatAlmaMode,
           dampedScroller.isAttached,
           let sv = dampedScroller.attachedScrollView {
            runVirtualSmoothTimelineJumpSync(
                thread: thread,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                citationHighlight: citationHighlight,
                in: sv,
                finishJump: finishJump
            )
            return
        }

        Task { @MainActor in
            await runSmoothTimelineJumpTask(
                thread: thread,
                targetMarker: targetMarker,
                targetID: targetID,
                jumpGen: jumpGen,
                needsWindowExpansion: needsWindowExpansion,
                expandedCount: expandedCount,
                centerInViewport: centerInViewport,
                citationHighlight: citationHighlight,
                proxy: proxy,
                finishJump: finishJump
            )
        }
    }

    @MainActor
    private func runSmoothTimelineJumpTask(
        thread: AgentThreadRecord,
        targetMarker: MinimapUserMarker,
        targetID: UUID,
        jumpGen: UInt64,
        needsWindowExpansion: Bool,
        expandedCount: Int,
        centerInViewport: Bool,
        citationHighlight: CitationHighlightSpec?,
        proxy: ScrollViewProxy?,
        finishJump: @escaping @MainActor () -> Void
    ) async {
        if needsWindowExpansion {
            await Task.yield()
            guard self.thread?.id == thread.id,
                  dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
        }
        let activeWindow = AgentTimelineScrollView.visibleWindowRange(
            totalTurns: thread.turns.count,
            windowCount: expandedCount
        )
        guard dampedScroller.isAttached, let sv = dampedScroller.attachedScrollView else {
            if let proxy {
                withAnimation(.almaEaseOut(duration: 0.28)) {
                    proxy.scrollTo(targetID, anchor: centerInViewport ? .center : .top)
                }
            }
            finalizeTimelineJumpWithOptionalCitation(
                citation: citationHighlight,
                threadID: thread.id,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                finishJump: finishJump
            )
            return
        }

        if isFlatAlmaMode {
            await runVirtualSmoothTimelineJumpTask(
                thread: thread,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                citationHighlight: citationHighlight,
                in: sv,
                proxy: proxy,
                finishJump: finishJump
            )
            return
        }

        sv.layoutSubtreeIfNeeded()
        sv.documentView?.layoutSubtreeIfNeeded()

        let currentY = dampedScroller.currentTopOffsetY() ?? 0
        let clipHeight = max(1, sv.contentView.bounds.height)
        let maxOffsetY = timelineJumpMaxOffset(in: sv)
        let initialExact = timelineJumpExactOffset(
            for: targetID,
            citation: citationHighlight,
            in: sv,
            centerInViewport: centerInViewport
        )
        let initialEstimate = initialExact ?? timelineJumpEstimatedOffset(
            for: targetMarker,
            windowRange: activeWindow,
            thread: thread,
            in: sv,
            centerInViewport: centerInViewport
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let plan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: currentY,
            estimatedTargetOffsetY: initialEstimate,
            exactMountedTargetOffsetY: initialExact,
            viewportHeight: clipHeight,
            maxOffsetY: maxOffsetY,
            reduceMotion: reduceMotion
        )

        switch plan.mode {
        case .immediateSnap:
            let snappedTarget: CGFloat
            if let initialExact {
                snappedTarget = initialExact
            } else {
                snappedTarget = await convergeTimelineJumpTargetOffset(
                    initialSnap: plan.initialTargetOffsetY,
                    currentStartY: currentY,
                    targetMarker: targetMarker,
                    targetID: targetID,
                    citation: citationHighlight,
                    activeWindow: activeWindow,
                    thread: thread,
                    jumpGen: jumpGen,
                    in: sv,
                    centerInViewport: centerInViewport,
                    reduceMotion: reduceMotion
                ) ?? plan.initialTargetOffsetY
            }
            guard self.thread?.id == thread.id,
                  dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
            _ = dampedScroller.teleportTopOffsetForTimelineJump(snappedTarget, generation: jumpGen)
            finalizeTimelineJumpWithOptionalCitation(
                citation: citationHighlight,
                threadID: thread.id,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                finishJump: finishJump
            )

        case .prepositionThenGlide:
            let glideStartY: CGFloat = {
                if let prepY = plan.prepositionOffsetY {
                    _ = dampedScroller.teleportTopOffsetForTimelineJump(prepY, generation: jumpGen)
                    return prepY
                }
                return currentY
            }()
            let glideTarget = initialExact ?? plan.initialTargetOffsetY
            startTimelineJumpGlide(
                targetOffset: glideTarget,
                distance: abs(glideTarget - glideStartY),
                hasExactAnchor: initialExact != nil,
                threadID: thread.id,
                targetID: targetID,
                citation: citationHighlight,
                jumpGen: jumpGen,
                in: sv,
                centerInViewport: centerInViewport,
                proxy: proxy,
                finishJump: finishJump
            )

        case .directGlide:
            let glideTarget = initialExact ?? plan.initialTargetOffsetY
            startTimelineJumpGlide(
                targetOffset: glideTarget,
                distance: abs(glideTarget - currentY),
                hasExactAnchor: initialExact != nil,
                threadID: thread.id,
                targetID: targetID,
                citation: citationHighlight,
                jumpGen: jumpGen,
                in: sv,
                centerInViewport: centerInViewport,
                proxy: proxy,
                finishJump: finishJump
            )
        }
    }

    @MainActor
    private func runVirtualSmoothTimelineJumpTask(
        thread: AgentThreadRecord,
        targetID: UUID,
        jumpGen: UInt64,
        centerInViewport: Bool,
        citationHighlight: CitationHighlightSpec?,
        in sv: NSScrollView,
        proxy: ScrollViewProxy?,
        finishJump: @escaping @MainActor () -> Void
    ) async {
        _ = proxy
        runVirtualSmoothTimelineJumpSync(
            thread: thread,
            targetID: targetID,
            jumpGen: jumpGen,
            centerInViewport: centerInViewport,
            citationHighlight: citationHighlight,
            in: sv,
            finishJump: finishJump
        )
    }

    @MainActor
    private func runVirtualSmoothTimelineJumpSync(
        thread: AgentThreadRecord,
        targetID: UUID,
        jumpGen: UInt64,
        centerInViewport: Bool,
        citationHighlight: CitationHighlightSpec?,
        in sv: NSScrollView,
        finishJump: @escaping @MainActor () -> Void
    ) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion && citationHighlight != nil {
            _ = virtualTimelineController.ensureTargetRowMounted(forTargetUUID: targetID)
        }
        guard let initialTarget = virtualTimelineController.resolveAndPrepareJumpOffset(
            forTargetUUID: targetID,
            centerInViewport: centerInViewport,
            measureTargetIfNeeded: reduceMotion
        ) else {
            finalizeTimelineJumpWithOptionalCitation(
                citation: citationHighlight,
                threadID: thread.id,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                finishJump: finishJump
            )
            return
        }

        let currentY = dampedScroller.currentTopOffsetY() ?? 0
        let clipHeight = max(1, sv.contentView.bounds.height)
        let maxOffsetY = timelineJumpMaxOffset(in: sv)
        let plan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: currentY,
            estimatedTargetOffsetY: initialTarget,
            exactMountedTargetOffsetY: initialTarget,
            viewportHeight: clipHeight,
            maxOffsetY: maxOffsetY,
            reduceMotion: reduceMotion
        )

        let liveVirtualOffsetProvider: @MainActor () -> CGFloat? = { [weak virtualTimelineController, weak sv] in
            guard let virtualTimelineController, let sv else { return nil }
            guard let rawTop = virtualTimelineController.layoutModel.topOffset(forTargetUUID: targetID) else {
                return nil
            }
            return timelineJumpAdjustedOffset(
                fromTopOffset: rawTop,
                in: sv,
                centerInViewport: centerInViewport
            )
        }

        switch plan.mode {
        case .immediateSnap:
            _ = dampedScroller.teleportTopOffsetForTimelineJump(initialTarget, generation: jumpGen)
            virtualTimelineController.syncVisibleCells(forceReconfigure: false)
            finalizeTimelineJumpWithOptionalCitation(
                citation: citationHighlight,
                threadID: thread.id,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                finishJump: finishJump
            )

        case .prepositionThenGlide:
            let glideStartY: CGFloat = {
                if let prepY = plan.prepositionOffsetY {
                    _ = dampedScroller.teleportTopOffsetForTimelineJump(prepY, generation: jumpGen)
                    virtualTimelineController.syncVisibleCells(forceReconfigure: false)
                    return prepY
                }
                return currentY
            }()
            let started = dampedScroller.scrollToTopOffsetEased(
                initialTarget,
                duration: TimelineScrollPhysics.timelineJumpDuration(forDistance: abs(initialTarget - glideStartY)),
                programmaticGeneration: jumpGen,
                liveOffsetProvider: liveVirtualOffsetProvider,
                onSettled: {
                    finalizeTimelineJumpWithOptionalCitation(
                        citation: citationHighlight,
                        threadID: thread.id,
                        targetID: targetID,
                        jumpGen: jumpGen,
                        centerInViewport: centerInViewport,
                        finishJump: finishJump
                    )
                }
            )
            if started == nil {
                finalizeTimelineJumpWithOptionalCitation(
                    citation: citationHighlight,
                    threadID: thread.id,
                    targetID: targetID,
                    jumpGen: jumpGen,
                    centerInViewport: centerInViewport,
                    finishJump: finishJump
                )
            }

        case .directGlide:
            let started = dampedScroller.scrollToTopOffsetEased(
                initialTarget,
                duration: TimelineScrollPhysics.timelineJumpDuration(forDistance: abs(initialTarget - currentY)),
                programmaticGeneration: jumpGen,
                liveOffsetProvider: liveVirtualOffsetProvider,
                onSettled: {
                    finalizeTimelineJumpWithOptionalCitation(
                        citation: citationHighlight,
                        threadID: thread.id,
                        targetID: targetID,
                        jumpGen: jumpGen,
                        centerInViewport: centerInViewport,
                        finishJump: finishJump
                    )
                }
            )
            if started == nil {
                finalizeTimelineJumpWithOptionalCitation(
                    citation: citationHighlight,
                    threadID: thread.id,
                    targetID: targetID,
                    jumpGen: jumpGen,
                    centerInViewport: centerInViewport,
                    finishJump: finishJump
                )
            }
        }
    }

    @MainActor
    private func startTimelineJumpGlide(
        targetOffset: CGFloat,
        distance: CGFloat,
        hasExactAnchor: Bool,
        threadID: UUID,
        targetID: UUID,
        citation: CitationHighlightSpec?,
        jumpGen: UInt64,
        in scrollView: NSScrollView,
        centerInViewport: Bool,
        proxy: ScrollViewProxy?,
        finishJump: @escaping @MainActor () -> Void
    ) {
        var liveAnchorOnlyProvider: (@MainActor () -> CGFloat?)? = nil
        if !hasExactAnchor {
            liveAnchorOnlyProvider = { [weak scrollView] in
                guard let scrollView else { return nil }
                return timelineJumpExactOffset(for: targetID, citation: citation, in: scrollView, centerInViewport: centerInViewport)
            }
        }
        let started = dampedScroller.scrollToTopOffsetEased(
            targetOffset,
            duration: TimelineScrollPhysics.timelineJumpDuration(forDistance: distance),
            programmaticGeneration: jumpGen,
            liveOffsetProvider: liveAnchorOnlyProvider,
            onSettled: {
                settleTimelineJumpAfterGlide(
                    hadExactBeforeGlide: hasExactAnchor,
                    threadID: threadID,
                    targetID: targetID,
                    citation: citation,
                    jumpGen: jumpGen,
                    centerInViewport: centerInViewport,
                    proxy: proxy,
                    finishJump: finishJump
                )
            }
        )
        if started == nil {
            finalizeTimelineJumpWithOptionalCitation(
                citation: citation,
                threadID: threadID,
                targetID: targetID,
                jumpGen: jumpGen,
                centerInViewport: centerInViewport,
                finishJump: finishJump
            )
        }
    }

    @MainActor
    private func timelineJumpMaxOffset(in scrollView: NSScrollView) -> CGFloat {
        let clipView = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        return max(0, docHeight + clipView.contentInsets.top + clipView.contentInsets.bottom - clipView.bounds.height)
    }

    @MainActor
    private func timelineJumpAdjustedOffset(
        fromTopOffset rawTopOffset: CGFloat,
        in scrollView: NSScrollView,
        centerInViewport: Bool
    ) -> CGFloat {
        let maxOffset = timelineJumpMaxOffset(in: scrollView)
        let adjusted = centerInViewport
            ? max(0, rawTopOffset - max(0, (scrollView.contentView.bounds.height - 96) * 0.36))
            : max(0, rawTopOffset)
        return min(adjusted, maxOffset)
    }

    @MainActor
    private func resolvedCitationSnippetMatch(
        for citation: CitationHighlightSpec,
        in scrollView: NSScrollView
    ) -> (textView: AlmaSelectableMarkdownText.SelectableTextView, range: NSRange, rectInDoc: CGRect)? {
        guard let docView = scrollView.documentView,
              !citation.snippetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        if isFlatAlmaMode {
            var directRoots: [NSView] = []
            if let rowID = citation.rowTargetID,
               let cell = virtualTimelineController.mountedCell(forTargetUUID: rowID) {
                directRoots.append(cell)
            } else if let cell = virtualTimelineController.mountedCell(forTargetUUID: citation.turnID) {
                directRoots.append(cell)
            }
            if !directRoots.isEmpty {
                var directCandidates: [AlmaSelectableMarkdownText.SelectableTextView] = []
                func collectDirect(from view: NSView) {
                    if view.isHiddenOrHasHiddenAncestor { return }
                    if let tv = view as? AlmaSelectableMarkdownText.SelectableTextView {
                        directCandidates.append(tv)
                        return
                    }
                    for sub in view.subviews {
                        collectDirect(from: sub)
                    }
                }
                for root in directRoots {
                    collectDirect(from: root)
                }
                for tv in directCandidates {
                    if let range = AssistantCitationCodec.findHighlightNSRange(
                        snippet: citation.snippetText,
                        prefix: citation.prefix,
                        suffix: citation.suffix,
                        in: tv.string
                    ),
                    let rectInTV = tv.boundingRectInView(forCharacterRange: range) {
                        let rectInDoc = docView.convert(rectInTV, from: tv)
                        return (tv, range, rectInDoc)
                    }
                }
            }
        }

        let scopeRect: CGRect? = {
            if let rowID = citation.rowTargetID,
               let rect = turnAnchorRegistry.citationTargetRectInDocument(for: rowID, in: scrollView) {
                return rect.insetBy(dx: -8, dy: -8)
            }
            if let rect = turnAnchorRegistry.turnUnionRectInDocument(for: citation.turnID, in: scrollView) {
                return rect.insetBy(dx: -8, dy: -8)
            }
            if isFlatAlmaMode,
               let yRange = virtualTimelineController.layoutModel.turnUnionYRange(forTurnID: citation.turnID) {
                return CGRect(
                    x: docView.bounds.minX,
                    y: max(0, yRange.minY - 8),
                    width: docView.bounds.width,
                    height: (yRange.maxY - yRange.minY) + 16
                )
            }
            return nil
        }()
        guard let scopeRect else { return nil }

        var candidates: [AlmaSelectableMarkdownText.SelectableTextView] = []
        func collect(from view: NSView) {
            if view.isHiddenOrHasHiddenAncestor { return }
            if view !== docView && !view.bounds.isEmpty {
                let viewRect = docView.convert(view.bounds, from: view)
                guard viewRect.intersects(scopeRect) else { return }
            }
            if let tv = view as? AlmaSelectableMarkdownText.SelectableTextView {
                candidates.append(tv)
                return
            }
            for sub in view.subviews {
                collect(from: sub)
            }
        }
        collect(from: docView)

        for tv in candidates {
            if let range = AssistantCitationCodec.findHighlightNSRange(
                snippet: citation.snippetText,
                prefix: citation.prefix,
                suffix: citation.suffix,
                in: tv.string
            ),
            let rectInTV = tv.boundingRectInView(forCharacterRange: range) {
                let rectInDoc = docView.convert(rectInTV, from: tv)
                return (tv, range, rectInDoc)
            }
        }
        return nil
    }

    @MainActor
    private func finalizeTimelineJumpWithOptionalCitation(
        citation: CitationHighlightSpec?,
        threadID: UUID,
        targetID: UUID,
        jumpGen: UInt64,
        centerInViewport: Bool,
        finishJump: @escaping @MainActor () -> Void
    ) {
        guard let citation else {
            if isFlatAlmaMode {
                virtualTimelineController.clearTemporaryPinnedScrollUUIDs()
            }
            finishJump()
            return
        }
        Task { @MainActor in
            defer {
                if isFlatAlmaMode {
                    virtualTimelineController.clearTemporaryPinnedScrollUUIDs()
                }
            }
            guard self.thread?.id == threadID,
                  dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
            var matched: (textView: AlmaSelectableMarkdownText.SelectableTextView, range: NSRange, rectInDoc: CGRect)?
            if let sv = dampedScroller.attachedScrollView {
                for pass in 0..<3 {
                    if isFlatAlmaMode {
                        _ = virtualTimelineController.ensureTargetRowMounted(forTargetUUID: citation.rowTargetID ?? targetID)
                    } else {
                        sv.layoutSubtreeIfNeeded()
                        sv.documentView?.layoutSubtreeIfNeeded()
                    }
                    matched = resolvedCitationSnippetMatch(for: citation, in: sv)
                    if matched != nil || pass == 2 { break }
                    await Task.yield()
                    guard self.thread?.id == threadID,
                          dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
                }
                if let matched, let docView = sv.documentView {
                    let rawTop: CGFloat = docView.isFlipped
                        ? max(0, matched.rectInDoc.minY - docView.bounds.minY)
                        : max(0, docView.bounds.maxY - matched.rectInDoc.maxY)
                    let desiredOffset = timelineJumpAdjustedOffset(
                        fromTopOffset: rawTop,
                        in: sv,
                        centerInViewport: centerInViewport
                    )
                    if let currentY = dampedScroller.currentTopOffsetY(),
                       abs(desiredOffset - currentY) > 12.0 {
                        _ = dampedScroller.teleportTopOffsetForTimelineJump(desiredOffset, generation: jumpGen)
                    }
                    matched.textView.flashCitationHighlight(range: matched.range)
                }
            }
            let didHighlightText = matched != nil
            finishJump()
            if !didHighlightText {
                viewModel.flashHighlightedTurn(citation.rowTargetID ?? citation.turnID)
            }
        }
    }

    @MainActor
    private func timelineJumpExactOffset(
        for targetID: UUID,
        citation: CitationHighlightSpec? = nil,
        in scrollView: NSScrollView,
        centerInViewport: Bool
    ) -> CGFloat? {
        if let citation,
           let matched = resolvedCitationSnippetMatch(for: citation, in: scrollView),
           let docView = scrollView.documentView {
            let rawTop: CGFloat = docView.isFlipped
                ? max(0, matched.rectInDoc.minY - docView.bounds.minY)
                : max(0, docView.bounds.maxY - matched.rectInDoc.maxY)
            return timelineJumpAdjustedOffset(
                fromTopOffset: rawTop,
                in: scrollView,
                centerInViewport: centerInViewport
            )
        }
        guard let rawExact = turnAnchorRegistry.topOffsetY(forTurnID: targetID, in: scrollView) else {
            return nil
        }
        return timelineJumpAdjustedOffset(
            fromTopOffset: rawExact,
            in: scrollView,
            centerInViewport: centerInViewport
        )
    }

    @MainActor
    private func timelineJumpEstimatedOffset(
        for targetMarker: MinimapUserMarker,
        windowRange: Range<Int>,
        thread: AgentThreadRecord,
        in scrollView: NSScrollView,
        centerInViewport: Bool
    ) -> CGFloat {
        let liveDocH = scrollView.documentView?.bounds.height ?? 0
        let mounted = turnAnchorRegistry.mountedTopOffsetsY(in: scrollView)
        let rawEstimated = AgentTimelineScrollView.estimatedTopOffsetY(
            forMarker: targetMarker,
            windowRange: windowRange,
            turns: thread.turns,
            mountedOffsetsByTargetID: mounted,
            measuredHeightsByTurnID: framesCache.measuredTurnHeightsByID,
            documentHeight: liveDocH,
            verticalPadding: verticalPadding,
            isFlatAlmaMode: isFlatAlmaMode
        )
        return timelineJumpAdjustedOffset(
            fromTopOffset: rawEstimated,
            in: scrollView,
            centerInViewport: centerInViewport
        )
    }

    /// Pre-positions and converges `targetID`'s mounted anchor before starting the eased glide so `LazyVStack`
    /// never materializes heavy intermediate rows mid-animation.
    @MainActor
    private func convergeTimelineJumpTargetOffset(
        initialSnap: CGFloat,
        currentStartY: CGFloat,
        targetMarker: MinimapUserMarker,
        targetID: UUID,
        citation: CitationHighlightSpec? = nil,
        activeWindow: Range<Int>,
        thread: AgentThreadRecord,
        jumpGen: UInt64,
        in scrollView: NSScrollView,
        centerInViewport: Bool,
        reduceMotion: Bool
    ) async -> CGFloat? {
        _ = dampedScroller.teleportTopOffsetForTimelineJump(initialSnap, generation: jumpGen)
        scrollView.layoutSubtreeIfNeeded()
        scrollView.documentView?.layoutSubtreeIfNeeded()
        if let exact = timelineJumpExactOffset(for: targetID, citation: citation, in: scrollView, centerInViewport: centerInViewport) {
            return exact
        }
        let clipHeight = max(1, scrollView.contentView.bounds.height)
        for pass in 0..<3 {
            if pass == 0 {
                await Task.yield()
                guard self.thread?.id == thread.id,
                      dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return nil }
                scrollView.layoutSubtreeIfNeeded()
                scrollView.documentView?.layoutSubtreeIfNeeded()
                if let exact = timelineJumpExactOffset(for: targetID, citation: citation, in: scrollView, centerInViewport: centerInViewport) {
                    return exact
                }
            }
            let refined = timelineJumpEstimatedOffset(
                for: targetMarker,
                windowRange: activeWindow,
                thread: thread,
                in: scrollView,
                centerInViewport: centerInViewport
            )
            let liveMax = timelineJumpMaxOffset(in: scrollView)
            let refinedPlan = AgentTimelineScrollView.resolveTimelineJumpPlan(
                currentOffsetY: currentStartY,
                estimatedTargetOffsetY: refined,
                exactMountedTargetOffsetY: nil,
                viewportHeight: clipHeight,
                maxOffsetY: liveMax,
                reduceMotion: reduceMotion
            )
            let nextSnap = refinedPlan.prepositionOffsetY ?? refined
            _ = dampedScroller.teleportTopOffsetForTimelineJump(nextSnap, generation: jumpGen)
            scrollView.layoutSubtreeIfNeeded()
            scrollView.documentView?.layoutSubtreeIfNeeded()
            if let exact = timelineJumpExactOffset(for: targetID, citation: citation, in: scrollView, centerInViewport: centerInViewport) {
                return exact
            }
        }
        return nil
    }

    @MainActor
    private func settleTimelineJumpAfterGlide(
        hadExactBeforeGlide: Bool,
        threadID: UUID,
        targetID: UUID,
        citation: CitationHighlightSpec?,
        jumpGen: UInt64,
        centerInViewport: Bool,
        proxy: ScrollViewProxy?,
        finishJump: @escaping @MainActor () -> Void
    ) {
        guard self.thread?.id == threadID,
              dampedScroller.isProgrammaticTimelineJumpValid(jumpGen) else { return }
        if !hadExactBeforeGlide, let settleSV = dampedScroller.attachedScrollView {
            settleSV.layoutSubtreeIfNeeded()
            settleSV.documentView?.layoutSubtreeIfNeeded()
            if let exact = timelineJumpExactOffset(for: targetID, citation: citation, in: settleSV, centerInViewport: centerInViewport),
               let settledCurrent = dampedScroller.currentTopOffsetY(),
               abs(exact - settledCurrent) > 2.0 {
                _ = dampedScroller.teleportTopOffsetForTimelineJump(exact, generation: jumpGen)
            } else if timelineJumpExactOffset(for: targetID, citation: citation, in: settleSV, centerInViewport: centerInViewport) == nil,
                      let proxy {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    proxy.scrollTo(targetID, anchor: centerInViewport ? .center : .top)
                }
            }
        }
        finalizeTimelineJumpWithOptionalCitation(
            citation: citation,
            threadID: threadID,
            targetID: targetID,
            jumpGen: jumpGen,
            centerInViewport: centerInViewport,
            finishJump: finishJump
        )
    }

    private func handleNativeScrollMetrics(_ metrics: TimelineDampedScroller.ScrollMetrics) {
        guard isSlotVisible, let currentThread = framesCache.latestThread ?? self.thread, metrics.viewportHeight > 1 else { return }
        let contentOffsetY = metrics.contentOffsetY
        let distanceFromBottom = metrics.distanceFromBottom
        let contentShrank = framesCache.lastContentHeight > 1 && metrics.contentHeight < framesCache.lastContentHeight - 1.0
        defer { framesCache.lastContentHeight = metrics.contentHeight }

        let filled = AgentTimelineScrollView.hasContentFilledViewport(
            contentHeight: metrics.contentHeight,
            viewportHeight: metrics.viewportHeight
        )
        if filled != hasContentReachedBottom {
            hasContentReachedBottom = filled
            syncActiveFooterPinning(for: currentThread)
        }

        if dampedScroller.isProgrammaticJumpInFlight {
            framesCache.lastContentOffsetY = contentOffsetY
            framesCache.lastDistanceFromBottom = distanceFromBottom
            return
        }

        let syntheticContentFrame = CGRect(
            x: 0,
            y: -contentOffsetY,
            width: metrics.contentWidth,
            height: metrics.contentHeight
        )
        if !dampedScroller.isUserDetachedFromBottom,
           !dampedScroller.hasRecentUserScrollInput,
           framesCache.initialPlacementThreadID != currentThread.id,
           AgentTimelineScrollView.isViewportStrandedBelowContent(
               contentFrame: syntheticContentFrame,
               viewportHeight: metrics.viewportHeight
           ) {
            framesCache.lastContentOffsetY = contentOffsetY
            framesCache.lastDistanceFromBottom = max(0, distanceFromBottom)
            framesCache.pinnedTurnID = nil
            setNearBottom(true)
            if dampedScroller.isAttached {
                dampedScroller.pinToBottomImmediately()
            } else {
                clampToBottomToken += 1
            }
            refreshActiveTurnIndex(turns: currentThread.turns, force: true)
            return
        }

        let treatAsUserScrolling = (contentShrank && !dampedScroller.isUserDetachedFromBottom && !dampedScroller.isScrollingUpwardByUser)
            ? false
            : (dampedScroller.hasRecentUserScrollInput || !dampedScroller.isAttached)
        let near: Bool = if dampedScroller.isAttached && dampedScroller.isUserDetachedFromBottom {
            false
        } else {
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: scrollChrome.isNearBottom,
                previousDistanceFromBottom: framesCache.lastDistanceFromBottom,
                distanceFromBottom: distanceFromBottom,
                previousContentOffsetY: framesCache.lastContentOffsetY,
                contentOffsetY: contentOffsetY,
                hasPinnedAnchor: framesCache.pinnedTurnID != nil,
                isUserScrolling: treatAsUserScrolling,
                isUserDetached: dampedScroller.isUserDetachedFromBottom
            )
        }

        let effectiveWindowCount = (framesCache.activeWindowThreadID == currentThread.id)
            ? visibleWindowCount
            : AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: currentThread.turns,
                rememberedWindowCount: viewModel.timelineVisibleWindowByThreadID[currentThread.id],
                isFlatAlmaMode: isFlatAlmaMode
            )
        let currentWindowRange = AgentTimelineScrollView.visibleWindowRange(
            totalTurns: currentThread.turns.count,
            windowCount: effectiveWindowCount
        )
        let currentHiddenOlderCount = currentWindowRange.lowerBound
        let scrollingUpNearTop = currentHiddenOlderCount > 0
            && !near
            && dampedScroller.hasRecentUserScrollInput
            && contentOffsetY < 220
            && contentOffsetY < framesCache.lastContentOffsetY

        if dampedScroller.hasRecentUserScrollInput {
            if framesCache.restoringThreadID == currentThread.id {
                framesCache.restoringThreadID = nil
            }
            if framesCache.initialPlacementThreadID == currentThread.id {
                framesCache.initialPlacementThreadID = nil
                dampedScroller.clearInitialPlacement(for: currentThread.id)
            }
        }
        framesCache.lastContentOffsetY = contentOffsetY
        framesCache.lastDistanceFromBottom = distanceFromBottom

        if near != scrollChrome.isNearBottom {
            setNearBottom(near)
            if near && !dampedScroller.isUserDetachedFromBottom {
                framesCache.pinnedTurnID = nil
            }
            if !scrollGate.isScrollActive && !dampedScroller.isProgrammaticJumpInFlight {
                refreshActiveTurnIndex(turns: currentThread.turns, force: true)
            }
        } else if !near && !scrollGate.isScrollActive && !dampedScroller.isProgrammaticJumpInFlight {
            refreshActiveTurnIndex(turns: currentThread.turns, force: false)
        }

        let eligible = AgentTimelineScrollView.isScrollMemoryEligible(for: currentThread)
        framesCache.lastObservedThreadID = currentThread.id
        framesCache.lastObservedScrollEligible = eligible
        framesCache.lastObservedNearBottom = scrollChrome.isNearBottom
        if eligible,
           framesCache.restoringThreadID != currentThread.id,
           framesCache.initialPlacementThreadID != currentThread.id {
            scheduleDebouncedScrollMemorySave(
                offsetY: contentOffsetY,
                wasAtBottom: scrollChrome.isNearBottom,
                threadID: currentThread.id
            )
        }

        if scrollingUpNearTop {
            let now = ProcessInfo.processInfo.systemUptime
            if now - framesCache.lastWindowExpandAt >= 0.22 {
                framesCache.lastWindowExpandAt = now
                dampedScroller.armTopExpansionAnchor()
                let batchCount = AgentTimelineScrollView.loadMoreBatchCount(isFlatAlmaMode: isFlatAlmaMode)
                let nextCount = min(currentThread.turns.count, effectiveWindowCount + batchCount)
                setVisibleWindowCount(nextCount, for: currentThread.id)
                let prewarmCount = min(currentThread.turns.count, nextCount + batchCount)
                if prewarmCount > nextCount {
                    scheduleBackgroundPrewarm(for: currentThread, windowCount: prewarmCount)
                }
            }
        }
    }

    private func scheduleDebouncedScrollMemorySave(offsetY: CGFloat, wasAtBottom: Bool, threadID: UUID) {
        let deadline = Date(timeIntervalSinceNow: 0.14)
        if let existing = framesCache.scrollMemoryDebounceTimer, existing.isValid {
            existing.fireDate = deadline
            return
        }
        framesCache.scrollMemoryDebounceTimer?.invalidate()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak viewModel, weak framesCache] _ in
            MainActor.assumeIsolated {
                guard let viewModel, let framesCache else { return }
                framesCache.scrollMemoryDebounceTimer = nil
                guard framesCache.lastObservedThreadID == threadID,
                      framesCache.lastObservedScrollEligible,
                      framesCache.restoringThreadID != threadID,
                      framesCache.initialPlacementThreadID != threadID else { return }
                viewModel.recordTimelineScrollMemory(
                    .init(offsetY: framesCache.lastContentOffsetY, wasAtBottom: framesCache.lastObservedNearBottom),
                    for: threadID
                )
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        framesCache.scrollMemoryDebounceTimer = timer
    }

    private func updateMeasuredTurnHeights(turns: [AgentTurnRecord], in scrollView: NSScrollView) {
        let mounted = turnAnchorRegistry.mountedTopOffsetsY(in: scrollView)
        if turns.count > 1 {
            for idx in 0..<(turns.count - 1) {
                let turnID = turns[idx].id
                let nextID = turns[idx + 1].id
                if let y0 = mounted[turnID], let y1 = mounted[nextID], y1 > y0 {
                    let measured = max(48, y1 - y0 - 18)
                    framesCache.measuredTurnHeightsByID[turnID] = measured
                }
            }
        }
        if let lastTurn = turns.last, let frame = framesCache.frames[lastTurn.id], frame.height > 48 {
            framesCache.measuredTurnHeightsByID[lastTurn.id] = frame.height
        }
    }

    private func refreshActiveTurnIndex(turns: [AgentTurnRecord], force: Bool = true) {
        let now = CACurrentMediaTime()
        let minInterval: CFTimeInterval = (dampedScroller.isProgrammaticJumpInFlight || scrollGate.isScrollActive) ? 0.085 : 0.045
        if !force && (now - framesCache.lastActiveTurnRefreshAt) < minInterval {
            return
        }
        framesCache.lastActiveTurnRefreshAt = now
        let markers: [MinimapUserMarker] = {
            if let currentThread = framesCache.latestThread ?? self.thread {
                return framesCache.minimapMarkers(for: currentThread)
            }
            return MinimapTickLayout.markers(for: turns)
        }()
        if isFlatAlmaMode && !virtualTimelineController.layoutModel.isEmpty {
            let viewportTopY = dampedScroller.currentTopOffsetY() ?? framesCache.lastContentOffsetY
            let resolved = virtualTimelineController.layoutModel.resolveActiveMarkerIndex(
                markers: markers,
                viewportTopY: viewportTopY,
                viewportHeight: viewportSize.height,
                isNearBottom: scrollChrome.isNearBottom,
                pinnedTargetID: framesCache.pinnedTurnID
            )
            if resolved != scrollChrome.activeTurnIndex {
                scrollChrome.activeTurnIndex = resolved
            }
            return
        }
        if let sv = dampedScroller_scrollViewIfAttached {
            framesCache.frames = turnAnchorRegistry.framesInViewport(of: sv)
            updateMeasuredTurnHeights(turns: turns, in: sv)
        }
        let resolved = AgentTimelineScrollView.resolveActiveMarkerIndex(
            markers: markers,
            frames: framesCache.frames,
            viewportHeight: viewportSize.height,
            isNearBottom: scrollChrome.isNearBottom,
            pinnedTargetID: framesCache.pinnedTurnID
        )
        if resolved != scrollChrome.activeTurnIndex {
            scrollChrome.activeTurnIndex = resolved
        }
    }

    private var dampedScroller_scrollViewIfAttached: NSScrollView? {
        dampedScroller.attachedScrollView
    }

    private func prepositionAndEaseToBottom(
        for targetThread: AgentThreadRecord,
        targetTurnID: UUID?,
        settleImmediatelyIfUnderThreshold: Bool,
        existingGeneration: UInt64? = nil,
        onSettled: @escaping @MainActor () -> Void,
        onFailedToStart: (@MainActor () -> Void)? = nil
    ) {
        let jumpGen = existingGeneration ?? dampedScroller.beginProgrammaticTimelineJump()
        let finishAndSettle: @MainActor () -> Void = { [dampedScroller, virtualTimelineController, isFlatAlmaMode] in
            if isFlatAlmaMode {
                virtualTimelineController.clearTransientBottomPadding()
                dampedScroller.clampToBoundsIfOvershot()
            }
            dampedScroller.finishProgrammaticTimelineJump(generation: jumpGen)
            onSettled()
        }

        if let scrollView = dampedScroller.attachedScrollView,
           let docView = scrollView.documentView {
            let clipView = scrollView.contentView
            let clipHeight = max(1, clipView.bounds.height)
            let currentOffsetY = dampedScroller.currentTopOffsetY() ?? max(0, clipView.bounds.origin.y)
            let initialMaxOffsetY = max(
                0,
                docView.bounds.height + clipView.contentInsets.top + clipView.contentInsets.bottom - clipHeight
            )
            let plan = AgentTimelineScrollView.resolveTimelineJumpPlan(
                currentOffsetY: currentOffsetY,
                estimatedTargetOffsetY: initialMaxOffsetY,
                exactMountedTargetOffsetY: initialMaxOffsetY,
                viewportHeight: clipHeight,
                maxOffsetY: initialMaxOffsetY,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )

            switch plan.mode {
            case .immediateSnap:
                if isFlatAlmaMode {
                    virtualTimelineController.clearTransientBottomPadding()
                    virtualTimelineController.ensureTailRowsMounted(forTurnID: targetTurnID)
                    virtualTimelineController.syncVisibleCells(forceReconfigure: false)
                } else {
                    scrollView.layoutSubtreeIfNeeded()
                    docView.layoutSubtreeIfNeeded()
                }
                let finalMaxOffsetY = max(
                    0,
                    docView.bounds.height + clipView.contentInsets.top + clipView.contentInsets.bottom - clipHeight
                )
                _ = dampedScroller.teleportTopOffsetForTimelineJump(finalMaxOffsetY, generation: jumpGen)
                finishAndSettle()
                return

            case .prepositionThenGlide, .directGlide:
                if isFlatAlmaMode {
                    virtualTimelineController.ensureTailRowsMounted(forTurnID: targetTurnID)
                    virtualTimelineController.syncVisibleCells(forceReconfigure: false)
                }
            }
        }

        let glideDistance = max(0, dampedScroller.distanceFromBottom ?? 0)
        if settleImmediatelyIfUnderThreshold && glideDistance <= 0.5 {
            finishAndSettle()
            return
        }
        let duration = TimelineScrollPhysics.easedScrollDuration(forDistance: glideDistance)
        if let started = dampedScroller.scrollToBottomEased(
            duration: duration,
            programmaticGeneration: jumpGen,
            onSettled: finishAndSettle
        ) {
            if started <= 0.01 {
                finishAndSettle()
            }
        } else {
            dampedScroller.finishProgrammaticTimelineJump(generation: jumpGen)
            if let onFailedToStart {
                onFailedToStart()
            } else {
                onSettled()
            }
        }
    }

    private func setNearBottom(_ near: Bool) {
        if scrollChrome.isNearBottom != near {
            scrollChrome.isNearBottom = near
        }
        scrollStatusBox?.isNearBottom = near
        syncActiveFooterPinning(for: framesCache.latestThread ?? self.thread)
    }

    private func syncActiveFooterPinning(for targetThread: AgentThreadRecord?) {
        if let targetThread {
            framesCache.latestThread = targetThread
        }
        let activeTurn = targetThread?.turns.last
        let contentFilled = dampedScroller.isAttached
            ? dampedScroller.hasContentFilledViewportNow
            : hasContentReachedBottom
        if contentFilled != hasContentReachedBottom {
            hasContentReachedBottom = contentFilled
        }
        let nearAndAttached = scrollChrome.isNearBottom && !dampedScroller.isUserDetachedFromBottom
        let isStreamingTurn = isSlotVisible
            && ((targetThread?.isRunning == true) || (activeTurn?.status.isActive == true))
        if isFlatAlmaMode {
            if footerPinState.pinnedTurnID != nil {
                footerPinState.pinnedTurnID = nil
            }
            dampedScroller.hasPinnedOverlayActive = false
            dampedScroller.isContinuousBottomPinEnabled = false
            dampedScroller.isAutoChaseBottomOnResizeEnabled = (isStreamingTurn || dampedScroller.isPostStreamGraceActive) && nearAndAttached
            dampedScroller.updatePinnedFooterMask(
                isActive: false,
                isMaskGroupEligible: false,
                cutoffFromBottom: 0
            )
            return
        }
        let decision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: isSlotVisible,
            isThreadRunning: targetThread?.isRunning == true,
            lastTurn: activeTurn,
            isNearBottom: scrollChrome.isNearBottom,
            isUserDetachedFromBottom: dampedScroller.isUserDetachedFromBottom,
            hasContentReachedBottom: contentFilled
        )
        if footerPinState.pinnedTurnID != decision.pinnedTurnID {
            footerPinState.pinnedTurnID = decision.pinnedTurnID
        }
        dampedScroller.hasPinnedOverlayActive = decision.hasPinnedOverlayActive
        dampedScroller.isContinuousBottomPinEnabled = decision.isContinuousBottomPinEnabled
        dampedScroller.isAutoChaseBottomOnResizeEnabled = decision.isAutoChaseBottomOnResizeEnabled
        let isActiveTraceTurn = isSlotVisible && (activeTurn?.status.isActive == true && activeTurn?.trace != nil)
        let maskCutoffFromBottom = verticalPadding + 16 + 18 + max(0, bottomOverlayInset) + pinnedTraceFooterHeight + 2
        let maskVisibleHeight = max(0, viewportSize.height - maskCutoffFromBottom)
        let shouldMask = (decision.pinnedTurnID != nil) && viewportSize.height > 1 && maskVisibleHeight > 0
        let maskEligible = isActiveTraceTurn && contentFilled && viewportSize.height > 1 && maskVisibleHeight > 0
        dampedScroller.updatePinnedFooterMask(
            isActive: shouldMask,
            isMaskGroupEligible: maskEligible,
            cutoffFromBottom: maskCutoffFromBottom
        )
    }

    private func scheduleBackgroundPrewarm(
        for targetThread: AgentThreadRecord,
        windowCount: Int,
        autoExpandToFullThread: Bool = false
    ) {
        framesCache.prewarmTask?.cancel()
        let repoRoot = targetThread.worktreePath ?? targetThread.repoRootPath ?? defaultRepoRootPath
        let maxWidth = currentMarkdownMaxWidth
        let disclosureMode = toolDisclosureMode
        let activeTypography = MarkdownTypographyStyle.current()
        let mermaidStyle = activeTypography.mermaidTextStyle
        let flatMode = isFlatAlmaMode
        let fullRange = AgentTimelineScrollView.visibleWindowRange(
            totalTurns: targetThread.turns.count,
            windowCount: windowCount
        )
        let nearCount = min(fullRange.count, 10)
        let nearLower = max(fullRange.lowerBound, fullRange.upperBound - nearCount)
        let nearRange = nearLower..<fullRange.upperBound
        let olderRange = fullRange.lowerBound..<nearLower

        // Warm the turns immediately above the bottom at `.userInitiated` first so rapid initial upward scrolling
        // hits warm Tier-1 caches immediately, then continue warming the full conversation history and optionally
        // pre-expand the full window when idle so opening matches the post-scroll warm state.
        framesCache.prewarmTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            if !nearRange.isEmpty {
                AgentTimelineScrollView.prewarmTurns(
                    in: nearRange,
                    thread: targetThread,
                    repoRootPath: repoRoot,
                    mermaidAvailableWidth: maxWidth,
                    toolDisclosureMode: disclosureMode,
                    mermaidTextStyle: mermaidStyle,
                    isFlatAlmaMode: flatMode,
                    prioritizeNewestFirst: true,
                    typography: activeTypography
                )
            }
            if autoExpandToFullThread, flatMode, !Task.isCancelled {
                // Pre-parse the hidden older turns' Markdown HTML off the main thread FIRST, then mount them
                // in small idle batches only when WebKit is not scrolling so the first scroll never stutters mid-flight.
                let unmountedOlder = 0..<fullRange.lowerBound
                if !unmountedOlder.isEmpty {
                    await Task.detached(priority: .utility) {
                        AgentTimelineScrollView.prewarmTurns(
                            in: unmountedOlder,
                            thread: targetThread,
                            repoRootPath: repoRoot,
                            mermaidAvailableWidth: maxWidth,
                            toolDisclosureMode: disclosureMode,
                            mermaidTextStyle: mermaidStyle,
                            isFlatAlmaMode: true,
                            prioritizeNewestFirst: true,
                            typography: activeTypography
                        )
                    }.value
                }
                guard !Task.isCancelled else { return }
                _ = await MainActor.run {
                    Task { @MainActor in
                        while !Task.isCancelled {
                            guard isSlotVisible,
                                  framesCache.activeWindowThreadID == targetThread.id else {
                                return
                            }
                            let now = Date()
                            let webScrollIdle = now.timeIntervalSince(framesCache.lastWebScrollAt ?? .distantPast) >= 0.85
                            let jumpCalm = !framesCache.isWebProgrammaticScrolling && now >= framesCache.lastWebJumpUntil
                            if !webScrollIdle || !jumpCalm || scrollGate.isScrollActive || dampedScroller.isProgrammaticJumpInFlight {
                                try? await Task.sleep(for: .milliseconds(160))
                                continue
                            }
                            let liveThread = framesCache.latestThread ?? self.thread ?? targetThread
                            guard liveThread.id == targetThread.id else { return }
                            let currentCount = (framesCache.activeWindowThreadID == liveThread.id) ? visibleWindowCount : 0
                            if currentCount >= liveThread.turns.count { return }
                            // Mount all remaining pre-rendered older turns in one atomic idle pass so
                            // future jumps never hit repeated mid-scroll DOM insertions.
                            setVisibleWindowCount(liveThread.turns.count, for: liveThread.id)
                            return
                        }
                    }
                }
            }
            if !Task.isCancelled, !olderRange.isEmpty {
                await Task.detached(priority: .utility) {
                    AgentTimelineScrollView.prewarmTurns(
                        in: olderRange,
                        thread: targetThread,
                        repoRootPath: repoRoot,
                        mermaidAvailableWidth: maxWidth,
                        toolDisclosureMode: disclosureMode,
                        mermaidTextStyle: mermaidStyle,
                        isFlatAlmaMode: flatMode,
                        prioritizeNewestFirst: true,
                        typography: activeTypography
                    )
                }.value
            }
        }
    }

    private func resetScrollState(for turns: [AgentTurnRecord], initialNearBottom: Bool = true) {
        framesCache.scrollThrottleTask?.cancel()
        framesCache.scrollThrottleTask = nil
        framesCache.postCompletionClampTask?.cancel()
        framesCache.postCompletionClampTask = nil
        framesCache.prewarmTask?.cancel()
        framesCache.prewarmTask = nil
        framesCache.minimapJumpPrewarmTask?.cancel()
        framesCache.minimapJumpPrewarmTask = nil
        framesCache.scrollMemoryDebounceTimer?.invalidate()
        framesCache.scrollMemoryDebounceTimer = nil
        dampedScroller.stop()
        dampedScroller.clearInitialPlacement()
        dampedScroller.setUserDetachedFromBottom(!initialNearBottom)
        turnAnchorRegistry.removeAll()
        framesCache.frames = [:]
        framesCache.measuredTurnHeightsByID.removeAll(keepingCapacity: true)
        framesCache.flatSplitThreadID = nil
        framesCache.eagerStartFlatRowID = nil
        framesCache.hoverRelaysByTurnID.removeAll(keepingCapacity: true)
        expandedChangedFilesTurnIDs.removeAll(keepingCapacity: true)
        framesCache.abortedRestoreThreadID = framesCache.restoringThreadID ?? framesCache.initialPlacementThreadID
        framesCache.restoringThreadID = nil
        framesCache.initialPlacementThreadID = nil
        framesCache.lastObservedThreadID = nil
        framesCache.lastObservedScrollEligible = false
        framesCache.lastObservedNearBottom = initialNearBottom
        framesCache.pinnedTurnID = nil
        setNearBottom(initialNearBottom)
        if hasContentReachedBottom {
            hasContentReachedBottom = false
        }
        footerPinState.pinnedTurnID = nil
        dampedScroller.hasPinnedOverlayActive = false
        dampedScroller.isContinuousBottomPinEnabled = false
        dampedScroller.isAutoChaseBottomOnResizeEnabled = false
        dampedScroller.updatePinnedFooterMask(isActive: false, cutoffFromBottom: 0)
        framesCache.lastContentOffsetY = 0
        framesCache.lastDistanceFromBottom = 0
        let markerCount = MinimapTickLayout.markers(for: turns).count
        let targetActiveIndex = markerCount > 0 ? markerCount - 1 : nil
        if scrollChrome.activeTurnIndex != targetActiveIndex {
            scrollChrome.activeTurnIndex = targetActiveIndex
        }
        framesCache.lastAutoScrollAt = Date()
    }

    private func applyScrollPositionOnAppearOrSwitch(for thread: AgentThreadRecord, proxy: ScrollViewProxy) {
        let placement = resolvedInitialPlacement(for: thread)
        resetScrollState(for: thread.turns, initialNearBottom: placement == .bottom)
        if isFlatAlmaMode {
            let targetID = thread.id
            framesCache.initialPlacementThreadID = targetID
            if case .topOffset(let savedOffset) = placement {
                framesCache.restoringThreadID = targetID
                framesCache.lastContentOffsetY = savedOffset
            } else {
                framesCache.restoringThreadID = nil
            }
            framesCache.postCompletionClampTask?.cancel()
            framesCache.postCompletionClampTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                if framesCache.initialPlacementThreadID == targetID {
                    framesCache.initialPlacementThreadID = nil
                }
                if framesCache.restoringThreadID == targetID {
                    framesCache.restoringThreadID = nil
                }
            }
            return
        }
        framesCache.initialPlacementThreadID = thread.id
        dampedScroller.armInitialPlacement(placement, for: thread.id, settleDuration: 0.48)

        switch placement {
        case .topOffset(let savedOffset):
            framesCache.restoringThreadID = thread.id
            framesCache.lastContentOffsetY = savedOffset
            scheduleSavedScrollRestore(for: thread.id, offsetY: savedOffset)
        case .bottom:
            scheduleBottomSettle(for: thread.id, proxy: proxy)
        }
    }

    private func scheduleSavedScrollRestore(for targetThreadID: UUID, offsetY: CGFloat) {
        framesCache.postCompletionClampTask?.cancel()
        framesCache.postCompletionClampTask = Task { @MainActor in
            if dampedScroller.isAttached {
                _ = dampedScroller.scrollToTopOffsetY(offsetY)
                refreshActiveTurnIndex(turns: thread?.turns ?? [])
            }
            await Task.yield()
            guard !Task.isCancelled, self.thread?.id == targetThreadID, !dampedScroller.hasRecentUserScrollInput else {
                if framesCache.restoringThreadID == targetThreadID {
                    framesCache.restoringThreadID = nil
                }
                if framesCache.initialPlacementThreadID == targetThreadID {
                    framesCache.initialPlacementThreadID = nil
                }
                dampedScroller.clearInitialPlacement(for: targetThreadID)
                return
            }
            if dampedScroller.isAttached {
                _ = dampedScroller.scrollToTopOffsetY(offsetY)
                refreshActiveTurnIndex(turns: thread?.turns ?? [])
            }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, self.thread?.id == targetThreadID, !dampedScroller.hasRecentUserScrollInput else {
                if framesCache.restoringThreadID == targetThreadID {
                    framesCache.restoringThreadID = nil
                }
                if framesCache.initialPlacementThreadID == targetThreadID {
                    framesCache.initialPlacementThreadID = nil
                }
                dampedScroller.clearInitialPlacement(for: targetThreadID)
                return
            }
            if dampedScroller.isAttached {
                _ = dampedScroller.scrollToTopOffsetY(offsetY)
                refreshActiveTurnIndex(turns: thread?.turns ?? [])
            }
            if framesCache.restoringThreadID == targetThreadID {
                framesCache.restoringThreadID = nil
            }
            if framesCache.initialPlacementThreadID == targetThreadID {
                framesCache.initialPlacementThreadID = nil
            }
            dampedScroller.clearInitialPlacement(for: targetThreadID)
        }
    }

    private func scheduleBottomSettle(for targetThreadID: UUID, proxy: ScrollViewProxy) {
        framesCache.postCompletionClampTask?.cancel()
        framesCache.postCompletionClampTask = Task { @MainActor in
            let snapNow: () -> Void = {
                if dampedScroller.isAttached {
                    if !dampedScroller.isAtBottom {
                        dampedScroller.snapToBottom()
                    }
                } else {
                    var tx = Transaction(animation: nil)
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                    }
                }
            }

            await Task.yield()
            guard !Task.isCancelled,
                  self.thread?.id == targetThreadID,
                  scrollChrome.isNearBottom,
                  !dampedScroller.isUserDetachedFromBottom,
                  !dampedScroller.hasRecentUserScrollInput else {
                if framesCache.initialPlacementThreadID == targetThreadID {
                    framesCache.initialPlacementThreadID = nil
                }
                dampedScroller.clearInitialPlacement(for: targetThreadID)
                return
            }
            snapNow()

            var lastHeight: CGFloat = dampedScroller.attachedScrollView?.documentView?.bounds.height ?? 0
            var stablePasses = 0
            for delayMs in [60, 120, 160] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled,
                      self.thread?.id == targetThreadID,
                      scrollChrome.isNearBottom,
                      !dampedScroller.isUserDetachedFromBottom,
                      !dampedScroller.hasRecentUserScrollInput else {
                    if framesCache.initialPlacementThreadID == targetThreadID {
                        framesCache.initialPlacementThreadID = nil
                    }
                    dampedScroller.clearInitialPlacement(for: targetThreadID)
                    return
                }
                snapNow()
                let currentHeight = dampedScroller.attachedScrollView?.documentView?.bounds.height ?? 0
                if dampedScroller.isAttached && currentHeight > 1 && abs(currentHeight - lastHeight) <= 1.0 && dampedScroller.isAtBottom {
                    stablePasses += 1
                    if stablePasses >= 2 {
                        break
                    }
                } else {
                    stablePasses = 0
                }
                lastHeight = currentHeight
            }

            if framesCache.initialPlacementThreadID == targetThreadID {
                framesCache.initialPlacementThreadID = nil
            }
            dampedScroller.clearInitialPlacement(for: targetThreadID)
        }
    }

    private func scheduleSmoothAutoScroll(proxy: ScrollViewProxy, isStreaming: Bool) {
        guard !dampedScroller.isUserDetachedFromBottom, !dampedScroller.isDraggingKnob else { return }
        if dampedScroller.isAttached {
            _ = dampedScroller.chaseBottom(omega: TimelineScrollPhysics.almaFollowOmega)
            return
        }
        guard !dampedScroller.isAttached else { return }

        let minInterval: TimeInterval = isStreaming ? 0.045 : 0.08
        let animDuration: Double = isStreaming ? 0.24 : 0.28
        let now = Date()
        let elapsed = now.timeIntervalSince(framesCache.lastAutoScrollAt)
        if elapsed >= minInterval {
            framesCache.scrollThrottleTask?.cancel()
            framesCache.scrollThrottleTask = nil
            framesCache.lastAutoScrollAt = now
            withAnimation(.almaEaseOut(duration: animDuration)) {
                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
            }
            return
        }

        framesCache.scrollThrottleTask?.cancel()
        framesCache.scrollThrottleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(minInterval * 1000)))
            guard !Task.isCancelled,
                  scrollChrome.isNearBottom,
                  !dampedScroller.isUserDetachedFromBottom,
                  !dampedScroller.isDraggingKnob else { return }
            framesCache.lastAutoScrollAt = Date()
            if dampedScroller.isAttached {
                _ = dampedScroller.chaseBottom(omega: TimelineScrollPhysics.almaFollowOmega)
            } else {
                withAnimation(.almaEaseOut(duration: animDuration)) {
                    proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                }
            }
        }
    }

    private struct TimelineTurnEntry: Identifiable, Equatable, Sendable {
        let offset: Int
        let turn: AgentTurnRecord
        var id: UUID { turn.id }
    }

    private func makeTurnEntries(in range: Range<Int>, thread: AgentThreadRecord) -> [TimelineTurnEntry] {
        range.map { TimelineTurnEntry(offset: $0, turn: thread.turns[$0]) }
    }

    private struct AlmaFlatTimelineRow: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case turnHeader(turn: AgentTurnRecord, turnNumber: Int, handover: TurnHandoverInfo?, isFirstInWindow: Bool)
            case fallbackThinking(turnID: UUID, text: String, durationSeconds: TimeInterval?, isTurnActive: Bool, isTrailingLive: Bool, hasFormalReplyAfter: Bool, attachAnchor: Bool)
            case block(turnID: UUID, block: AlmaFlatTurnBlock, isTurnActive: Bool, thinkingDurationSeconds: TimeInterval?, animatedSteers: Set<UUID>, questionDrafts: [String: RuntimeRequestDraft], subagentActivities: [String: AlmaSubagentLiveActivity], attachAnchor: Bool)
            case fallbackMarkdown(turnID: UUID, markdown: String, isTurnActive: Bool, attachAnchor: Bool)
            case emptyWaiting(turnID: UUID)
            case failedError(turnID: UUID, message: String)
            case assistantFooter(turn: AgentTurnRecord, turnNumber: Int, hasReplyContent: Bool, showInlineTrace: Bool)
        }

        let rowKey: String
        let turnID: UUID
        let scrollUUID: UUID?
        let topSpacing: CGFloat
        let estimatedHeight: CGFloat
        let kind: Kind

        var id: AnyHashable {
            if let scrollUUID {
                return AnyHashable(scrollUUID)
            }
            return AnyHashable(rowKey)
        }
    }

    /// Equatable LazyVStack wrapper so streaming updates on the active tail never invalidate or re-estimate older rows.
    private struct LazyFlatTimelineSection<RowContent: View>: View, Equatable {
        let rows: [AlmaFlatTimelineRow]
        let threadID: UUID
        let repoRootPath: String?
        let toolDisclosureMode: Settings.AgentToolDisclosureMode
        let markdownMaxWidth: CGFloat?
        let highlightedTurnIDInPrefix: UUID?
        let expandedChangedFilesInPrefix: Set<UUID>
        let recentSentTurnIDsInPrefix: Set<UUID>
        let rowContent: (AlmaFlatTimelineRow) -> RowContent

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.rows == rhs.rows
                && lhs.threadID == rhs.threadID
                && lhs.repoRootPath == rhs.repoRootPath
                && lhs.toolDisclosureMode == rhs.toolDisclosureMode
                && lhs.markdownMaxWidth == rhs.markdownMaxWidth
                && lhs.highlightedTurnIDInPrefix == rhs.highlightedTurnIDInPrefix
                && lhs.expandedChangedFilesInPrefix == rhs.expandedChangedFilesInPrefix
                && lhs.recentSentTurnIDsInPrefix == rhs.recentSentTurnIDsInPrefix
        }

        var body: some View {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    rowContent(row)
                }
            }
        }
    }

    /// Equatable LazyVStack wrapper for legacy turn-grouped timelines (`isFlatAlmaMode == false`).
    private struct LazyLegacyTimelineSection<RowContent: View>: View, Equatable {
        let entries: [TimelineTurnEntry]
        let threadID: UUID
        let repoRootPath: String?
        let toolDisclosureMode: Settings.AgentToolDisclosureMode
        let markdownMaxWidth: CGFloat?
        let highlightedTurnIDInPrefix: UUID?
        let recentSentTurnIDsInPrefix: Set<UUID>
        let rowContent: (TimelineTurnEntry) -> RowContent

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entries == rhs.entries
                && lhs.threadID == rhs.threadID
                && lhs.repoRootPath == rhs.repoRootPath
                && lhs.toolDisclosureMode == rhs.toolDisclosureMode
                && lhs.markdownMaxWidth == rhs.markdownMaxWidth
                && lhs.highlightedTurnIDInPrefix == rhs.highlightedTurnIDInPrefix
                && lhs.recentSentTurnIDsInPrefix == rhs.recentSentTurnIDsInPrefix
        }

        var body: some View {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(entries) { entry in
                    rowContent(entry)
                }
            }
        }
    }

    private func makeAllFlatRows(
        in windowRange: Range<Int>,
        thread: AgentThreadRecord,
        effectiveWindowLowerBound: Int? = nil
    ) -> [AlmaFlatTimelineRow] {
        guard !windowRange.isEmpty else { return [] }
        let resolvedLowerBound = effectiveWindowLowerBound ?? windowRange.lowerBound
        var allRows: [AlmaFlatTimelineRow] = []
        allRows.reserveCapacity(windowRange.count * 6)

        for idx in windowRange {
            let turn = thread.turns[idx]
            let turnNumber = idx + 1
            let isTurnActive = turn.status.isActive
            let previousTurn: AgentTurnRecord? = idx > 0 ? thread.turns[idx - 1] : nil
            let resolvedHandover = turn.handover ?? TurnHandoverInfo.inferHistoricalSwitch(previous: previousTurn, current: turn)
            let layout = AlmaFlatTurnLayoutBuilder.resolve(for: turn, toolDisclosureMode: toolDisclosureMode)

            let animatedSteers: Set<UUID> = {
                guard !recentSentTurnIDs.isEmpty else { return [] }
                return Set(turn.items.compactMap { item -> UUID? in
                    if case .userSteerMessage = item.kind, recentSentTurnIDs.contains(item.id) {
                        return item.id
                    }
                    return nil
                })
            }()
            let subagentActivities: [String: AlmaSubagentLiveActivity] = {
                guard isTurnActive else { return [:] }
                var map: [String: AlmaSubagentLiveActivity] = [:]
                for item in turn.items {
                    if case let .subagent(id, _, _, _, _, status, _, _, _, childThreadID, childSessionID, _, _) = item.kind,
                       status.isActive {
                        map[id] = viewModel.subagentLiveActivity(
                            parentThreadID: thread.id,
                            subagentID: id,
                            childThreadID: childThreadID,
                            childSessionID: childSessionID,
                            status: status
                        )
                    }
                }
                return map
            }()

            let headerKey = "hdr-\(turn.id.uuidString)"
            let headerEstHeight = AgentTimelineScrollView.estimatedBubbleHeight(
                text: turn.userMessage,
                attachments: turn.attachments,
                basePadding: resolvedHandover == nil ? 44 : 84
            )
            allRows.append(AlmaFlatTimelineRow(
                rowKey: headerKey,
                turnID: turn.id,
                scrollUUID: turn.id,
                topSpacing: idx == resolvedLowerBound ? 0 : 18,
                estimatedHeight: headerEstHeight,
                kind: .turnHeader(
                    turn: turn,
                    turnNumber: turnNumber,
                    handover: resolvedHandover,
                    isFirstInWindow: idx == resolvedLowerBound
                )
            ))

            var isFirstAssistantRow = true
            func nextAssistantSpacing() -> CGFloat {
                if isFirstAssistantRow {
                    isFirstAssistantRow = false
                    return 14
                }
                return 10
            }

            if layout.showsThinkingFallback {
                let key = "fthink-\(turn.id.uuidString)"
                let isLiveThinking = isTurnActive && !layout.fallbackMarkdownPresent
                let thinkLines = min(12, max(1, turn.thinkingText.count / 120))
                let estThinkH: CGFloat = (isLiveThinking || toolDisclosureMode == .expanded)
                    ? (42 + CGFloat(thinkLines) * 18)
                    : 38
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: estThinkH,
                    kind: .fallbackThinking(
                        turnID: turn.id,
                        text: turn.thinkingText,
                        durationSeconds: turn.thinkingDurationSeconds,
                        isTurnActive: isTurnActive,
                        isTrailingLive: isLiveThinking,
                        hasFormalReplyAfter: layout.fallbackMarkdownPresent,
                        attachAnchor: false
                    )
                ))
            }

            for (blockIndex, block) in layout.blocks.enumerated() {
                let key = "blk-\(turn.id.uuidString)-\(block.id)"
                let rowScrollUUID: UUID? = switch block {
                case .userSteer(let itemID, _, _, _, _):
                    itemID
                case .markdown(let itemID, _, _):
                    itemID
                default:
                    nil
                }
                let attachAnchor = (blockIndex > 0 && blockIndex % 8 == 0) || (blockIndex == layout.blocks.count - 1 && layout.blocks.count > 4)
                let blockEstHeight: CGFloat = {
                    switch block {
                    case .activityCluster(_, let steps, _, let isTrailingLive, let hasFormalReplyAfter):
                        let isExpanded = (isTurnActive && isTrailingLive && !hasFormalReplyAfter)
                            || toolDisclosureMode == .expanded
                        if isExpanded {
                            return min(460, 44 + CGFloat(steps.count) * 28)
                        }
                        return 38
                    case .markdown(_, let text, _):
                        return AgentTimelineScrollView.estimatedMarkdownBlockHeight(text, maxWidth: currentMarkdownMaxWidth) + 10
                    case .userSteer(_, let text, _, let atts, _):
                        return AgentTimelineScrollView.estimatedBubbleHeight(text: text, attachments: atts, basePadding: 52)
                    case .subagentGroup(_, let entries):
                        return CGFloat(max(1, entries.count)) * 64
                    case .runtimeRequest:
                        return 84
                    case .statusNote, .error:
                        return 44
                    }
                }()
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: rowScrollUUID,
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: blockEstHeight,
                    kind: .block(
                        turnID: turn.id,
                        block: block,
                        isTurnActive: isTurnActive,
                        thinkingDurationSeconds: turn.thinkingDurationSeconds,
                        animatedSteers: animatedSteers,
                        questionDrafts: thread.questionDraftsByRequestID,
                        subagentActivities: subagentActivities,
                        attachAnchor: attachAnchor
                    )
                ))
            }

            if layout.fallbackMarkdownPresent {
                let key = "fmd-\(turn.id.uuidString)"
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turn.id),
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: AgentTimelineScrollView.estimatedMarkdownBlockHeight(turn.assistantMarkdown, maxWidth: currentMarkdownMaxWidth) + 10,
                    kind: .fallbackMarkdown(
                        turnID: turn.id,
                        markdown: turn.assistantMarkdown,
                        isTurnActive: isTurnActive,
                        attachAnchor: layout.blocks.isEmpty
                    )
                ))
            }

            if layout.showsEmptyWaiting {
                let key = "wait-\(turn.id.uuidString)"
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: 32,
                    kind: .emptyWaiting(turnID: turn.id)
                ))
            }

            if case .failed(let errorMessage) = turn.status, !errorMessage.isEmpty {
                let key = "err-\(turn.id.uuidString)"
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: 48,
                    kind: .failedError(turnID: turn.id, message: errorMessage)
                ))
            }

            let showInlineTrace = AlmaFlatTurnView.workedDurationLabel(for: turn) != nil || turn.trace != nil
            if !isTurnActive && (!turn.changedFiles.isEmpty || layout.hasReplyContent || showInlineTrace) {
                let key = "ftr-\(turn.id.uuidString)"
                allRows.append(AlmaFlatTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    estimatedHeight: expandedChangedFilesTurnIDs.contains(turn.id) ? 76 : 34,
                    kind: .assistantFooter(
                        turn: turn,
                        turnNumber: turnNumber,
                        hasReplyContent: layout.hasReplyContent,
                        showInlineTrace: showInlineTrace
                    )
                ))
            }
        }

        return allRows
    }

    private static func markdownReuseBucket(for text: String) -> AlmaVirtualTimelineReuseBucket {
        if text.contains("```mermaid") || text.contains("~~~mermaid") || text.contains("\n|") || text.hasPrefix("|") {
            return .markdownRich
        }
        if text.contains("```") || text.contains("~~~") {
            return .markdownCode
        }
        return .markdown
    }

    private func virtualReuseBucket(for kind: AlmaFlatTimelineRow.Kind) -> AlmaVirtualTimelineReuseBucket {
        switch kind {
        case .turnHeader:
            return .turnHeader
        case .fallbackThinking, .emptyWaiting:
            return .activity
        case let .fallbackMarkdown(_, markdown, _, _):
            return Self.markdownReuseBucket(for: markdown)
        case .failedError:
            return .error
        case .assistantFooter:
            return .assistantFooter
        case .block(_, let block, _, _, _, _, _, _):
            switch block {
            case .activityCluster:
                return .activity
            case let .markdown(_, text, _):
                return Self.markdownReuseBucket(for: text)
            case .userSteer:
                return .userSteer
            case .subagentGroup:
                return .subagent
            case .runtimeRequest:
                return .runtimeRequest
            case .statusNote:
                return .statusNote
            case .error:
                return .error
            }
        }
    }

    private func virtualContentSignature(for row: AlmaFlatTimelineRow) -> Int {
        var hasher = Hasher()
        hasher.combine(row.rowKey)
        hasher.combine(toolDisclosureMode)
        switch row.kind {
        case let .turnHeader(turn, turnNumber, handover, _):
            hasher.combine(0)
            hasher.combine(turn.id)
            hasher.combine(turnNumber)
            hasher.combine(turn.userMessage)
            hasher.combine(turn.fullPrompt)
            hasher.combine(turn.attachments.count)
            for att in turn.attachments {
                hasher.combine(att.id)
            }
            hasher.combine(turn.changedFiles.count)
            hasher.combine(turn.checkpointID)
            hasher.combine(handover)
            hasher.combine(highlightedTurnID == turn.id)
            hasher.combine(recentSentTurnIDs.contains(turn.id))

        case let .fallbackThinking(turnID, text, duration, isTurnActive, isTrailingLive, hasFormalReplyAfter, _):
            hasher.combine(1)
            hasher.combine(turnID)
            hasher.combine(text.utf8.count)
            hasher.combine(text)
            hasher.combine(duration)
            hasher.combine(isTurnActive)
            hasher.combine(isTrailingLive)
            hasher.combine(hasFormalReplyAfter)

        case let .block(turnID, block, isTurnActive, thinkingDuration, animatedSteers, questionDrafts, subagentActivities, _):
            hasher.combine(2)
            hasher.combine(turnID)
            hasher.combine(isTurnActive)
            hasher.combine(thinkingDuration)
            switch block {
            case let .activityCluster(id, steps, activeThinkingIDs, isTrailingLive, hasFormalReplyAfter):
                hasher.combine(10)
                hasher.combine(id)
                hasher.combine(steps)
                hasher.combine(activeThinkingIDs)
                hasher.combine(isTrailingLive)
                hasher.combine(hasFormalReplyAfter)
            case let .markdown(itemID, text, isStreaming):
                hasher.combine(11)
                hasher.combine(itemID)
                hasher.combine(text.utf8.count)
                hasher.combine(text)
                hasher.combine(isStreaming)
                hasher.combine(highlightedTurnID == itemID)
            case let .userSteer(itemID, text, fullPrompt, attachments, _):
                hasher.combine(12)
                hasher.combine(itemID)
                hasher.combine(text)
                hasher.combine(fullPrompt)
                hasher.combine(highlightedTurnID == itemID)
                hasher.combine(attachments.count)
                for att in attachments {
                    hasher.combine(att.id)
                }
                hasher.combine(animatedSteers.contains(itemID))
            case let .subagentGroup(id, entries):
                hasher.combine(13)
                hasher.combine(id)
                hasher.combine(entries)
                for entry in entries {
                    hasher.combine(subagentActivities[entry.subagentID])
                }
            case let .runtimeRequest(id, itemID, requestID, title, detail, questions, resolution):
                hasher.combine(14)
                hasher.combine(id)
                hasher.combine(itemID)
                hasher.combine(requestID)
                hasher.combine(title)
                hasher.combine(detail)
                hasher.combine(questions.count)
                hasher.combine(resolution?.decision)
                hasher.combine(questionDrafts[requestID])
            case let .statusNote(itemID, text, isError):
                hasher.combine(15)
                hasher.combine(itemID)
                hasher.combine(text)
                hasher.combine(isError)
            case let .error(itemID, message):
                hasher.combine(16)
                hasher.combine(itemID)
                hasher.combine(message)
            }

        case let .fallbackMarkdown(turnID, markdown, isTurnActive, _):
            hasher.combine(3)
            hasher.combine(turnID)
            hasher.combine(markdown.utf8.count)
            hasher.combine(markdown)
            hasher.combine(isTurnActive)
            hasher.combine(highlightedTurnID == AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turnID))

        case let .emptyWaiting(turnID):
            hasher.combine(4)
            hasher.combine(turnID)

        case let .failedError(turnID, message):
            hasher.combine(5)
            hasher.combine(turnID)
            hasher.combine(message)

        case let .assistantFooter(turn, turnNumber, hasReplyContent, showInlineTrace):
            hasher.combine(6)
            hasher.combine(turn.id)
            hasher.combine(turnNumber)
            hasher.combine(hasReplyContent)
            hasher.combine(showInlineTrace)
            hasher.combine(turn.status)
            hasher.combine(turn.changedFiles.count)
            hasher.combine(expandedChangedFilesTurnIDs.contains(turn.id))
            hasher.combine(turn.trace)
            hasher.combine(turn.finishedAt)
            hasher.combine(currentMarkdownMaxWidth)
        }
        return hasher.finalize()
    }

    private func makeWebRowDescriptors(
        for thread: AgentThreadRecord,
        windowRange: Range<Int>,
        hiddenOlderCount: Int
    ) -> [AlmaWebTimelineRow] {
        guard !windowRange.isEmpty || hiddenOlderCount > 0 else { return [] }
        var result: [AlmaWebTimelineRow] = []
        result.reserveCapacity(max(8, windowRange.count * 6))

        if hiddenOlderCount > 0 {
            let bannerKey = "earlier-\(thread.id.uuidString)-\(hiddenOlderCount)-\(thread.turns.count)"
            var hasher = Hasher()
            hasher.combine(bannerKey)
            let batch = AgentTimelineScrollView.loadMoreBatchCount(isFlatAlmaMode: isFlatAlmaMode)
            result.append(AlmaWebTimelineRow(
                rowKey: bannerKey,
                turnID: thread.id,
                scrollUUID: nil,
                topSpacing: 0,
                contentSignature: hasher.finalize(),
                kind: .earlierBanner(
                    threadID: thread.id,
                    hiddenOlderCount: hiddenOlderCount,
                    totalTurns: thread.turns.count,
                    batchCount: batch
                )
            ))
        }

        if timelineDisplayStyle == .panels {
            return makePanelWebRowDescriptors(
                for: thread,
                windowRange: windowRange,
                hiddenOlderCount: hiddenOlderCount
            )
        }

        for idx in windowRange {
            let isFirstInWindow = (idx == windowRange.lowerBound)
            let singleTurnRows = makeAllFlatRows(
                in: idx..<(idx + 1),
                thread: thread,
                effectiveWindowLowerBound: windowRange.lowerBound
            )
            for (localIdx, row) in singleTurnRows.enumerated() {
                let isFirstRowOverall = isFirstInWindow && localIdx == 0
                let effectiveTopSpacing: CGFloat = (isFirstRowOverall && hiddenOlderCount > 0)
                    ? 18
                    : (isFirstRowOverall ? 0 : row.topSpacing)
                let sig = virtualContentSignature(for: row)
                let kind: AlmaWebTimelineRow.Kind
                switch row.kind {
                case let .turnHeader(t, num, handover, _):
                    kind = .turnHeader(turn: t, turnNumber: num, handover: handover, isHighlighted: highlightedTurnID == t.id)
                case let .fallbackThinking(tid, text, dur, active, live, formalAfter, _):
                    kind = .fallbackThinking(turnID: tid, text: text, durationSeconds: dur, isTurnActive: active, isTrailingLive: live, hasFormalReplyAfter: formalAfter)
                case let .block(tid, blk, active, dur, _, _, subActs, _):
                    let hl: Bool = switch blk {
                    case .markdown(let itemID, _, _):
                        highlightedTurnID == itemID
                    case .userSteer(let itemID, _, _, _, _):
                        highlightedTurnID == itemID
                    default:
                        false
                    }
                    kind = .block(turnID: tid, block: blk, isTurnActive: active, thinkingDurationSeconds: dur, subagentActivities: subActs, isHighlighted: hl)
                case let .fallbackMarkdown(tid, md, active, _):
                    let anchorID = AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: tid)
                    kind = .fallbackMarkdown(turnID: tid, markdown: md, isTurnActive: active, isHighlighted: highlightedTurnID == anchorID)
                case let .emptyWaiting(tid):
                    kind = .emptyWaiting(turnID: tid)
                case let .failedError(tid, msg):
                    kind = .failedError(turnID: tid, message: msg)
                case let .assistantFooter(t, num, hasReply, showTrace):
                    kind = .assistantFooter(
                        turn: t,
                        turnNumber: num,
                        hasReplyContent: hasReply,
                        showInlineTrace: showTrace,
                        isChangedFilesExpanded: expandedChangedFilesTurnIDs.contains(t.id)
                    )
                }
                result.append(AlmaWebTimelineRow(
                    rowKey: row.rowKey,
                    turnID: row.turnID,
                    scrollUUID: row.scrollUUID,
                    topSpacing: effectiveTopSpacing,
                    contentSignature: sig,
                    kind: kind
                ))
            }
        }
        return result
    }

    private func makePanelWebRowDescriptors(
        for thread: AgentThreadRecord,
        windowRange: Range<Int>,
        hiddenOlderCount: Int
    ) -> [AlmaWebTimelineRow] {
        guard !windowRange.isEmpty || hiddenOlderCount > 0 else { return [] }
        var result: [AlmaWebTimelineRow] = []
        result.reserveCapacity(max(8, windowRange.count * 6))

        if hiddenOlderCount > 0 {
            let bannerKey = "earlier-\(thread.id.uuidString)-\(hiddenOlderCount)-\(thread.turns.count)"
            var hasher = Hasher()
            hasher.combine(bannerKey)
            let batch = AgentTimelineScrollView.loadMoreBatchCount(isFlatAlmaMode: isFlatAlmaMode)
            result.append(AlmaWebTimelineRow(
                rowKey: bannerKey,
                turnID: thread.id,
                scrollUUID: nil,
                topSpacing: 0,
                contentSignature: hasher.finalize(),
                kind: .earlierBanner(
                    threadID: thread.id,
                    hiddenOlderCount: hiddenOlderCount,
                    totalTurns: thread.turns.count,
                    batchCount: batch
                )
            ))
        }

        for idx in windowRange {
            let isFirstInWindow = (idx == windowRange.lowerBound)
            let turn = thread.turns[idx]
            let turnNumber = idx + 1
            let isTurnActive = turn.status.isActive
            let previousTurn: AgentTurnRecord? = idx > 0 ? thread.turns[idx - 1] : nil
            let resolvedHandover = turn.handover ?? TurnHandoverInfo.inferHistoricalSwitch(previous: previousTurn, current: turn)

            let structuredMarkdownPresent = turn.items.contains {
                if case .markdown(let text) = $0.kind {
                    return AlmaThreadTurnView.hasNonWhitespaceContent(text)
                }
                return false
            }
            let hasStructuredThinking = turn.items.contains {
                if case .thinking = $0.kind { return true }
                return false
            }
            let fallbackMarkdownPresent = !structuredMarkdownPresent
                && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
            let resolvedSegments = AlmaTimelineSegment.group(
                turn.items,
                isTurnActive: isTurnActive,
                hasAssistantMarkdownFallback: fallbackMarkdownPresent,
                toolDisclosureMode: toolDisclosureMode
            )
            let visibleBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: resolvedSegments)
            let keepExpandedIDs = isTurnActive
                ? AlmaTimelineSegment.trailingPreReplyItemIDs(
                    in: turn.items,
                    isTurnActive: true,
                    hasAssistantMarkdownFallback: fallbackMarkdownPresent
                )
                : []
            let followedItemIDs: Set<UUID> = {
                guard isTurnActive else { return [] }
                var ids = Set<UUID>()
                var sawFollowing = fallbackMarkdownPresent
                for item in turn.items.reversed() {
                    if sawFollowing { ids.insert(item.id) }
                    switch item.kind {
                    case .thinking, .toolCall, .runtimeRequest, .subagent, .userSteerMessage, .error:
                        sawFollowing = true
                    case .markdown(let text), .statusNote(let text, _):
                        if AlmaThreadTurnView.hasNonWhitespaceContent(text) {
                            sawFollowing = true
                        }
                    }
                }
                return ids
            }()
            let subagentActivities: [String: AlmaSubagentLiveActivity] = {
                guard isTurnActive else { return [:] }
                var map: [String: AlmaSubagentLiveActivity] = [:]
                for item in turn.items {
                    if case let .subagent(id, _, _, _, _, status, _, _, _, childThreadID, childSessionID, _, _) = item.kind,
                       status.isActive {
                        map[id] = viewModel.subagentLiveActivity(
                            parentThreadID: thread.id,
                            subagentID: id,
                            childThreadID: childThreadID,
                            childSessionID: childSessionID,
                            status: status
                        )
                    }
                }
                return map
            }()

            let headerKey = "hdr-\(turn.id.uuidString)"
            var hdrHash = Hasher()
            hdrHash.combine("panels")
            hdrHash.combine(headerKey)
            hdrHash.combine(turn.id)
            hdrHash.combine(turnNumber)
            hdrHash.combine(turn.userMessage)
            hdrHash.combine(turn.fullPrompt)
            hdrHash.combine(turn.attachments.count)
            for att in turn.attachments { hdrHash.combine(att.id) }
            hdrHash.combine(turn.changedFiles.count)
            hdrHash.combine(turn.checkpointID)
            hdrHash.combine(resolvedHandover)
            hdrHash.combine(highlightedTurnID == turn.id)
            let hdrSpacing: CGFloat = isFirstInWindow ? (hiddenOlderCount > 0 ? 18 : 0) : 18
            result.append(AlmaWebTimelineRow(
                rowKey: headerKey,
                turnID: turn.id,
                scrollUUID: turn.id,
                topSpacing: hdrSpacing,
                contentSignature: hdrHash.finalize(),
                kind: .turnHeader(
                    turn: turn,
                    turnNumber: turnNumber,
                    handover: resolvedHandover,
                    isHighlighted: highlightedTurnID == turn.id
                )
            ))

            var isFirstAssistantRow = true
            func nextAssistantSpacing() -> CGFloat {
                if isFirstAssistantRow {
                    isFirstAssistantRow = false
                    return 14
                }
                return 10
            }

            let showsThinkingFallback = !hasStructuredThinking && AlmaThreadTurnView.hasNonWhitespaceContent(turn.thinkingText)
            let showsEmptyWaiting = isTurnActive && turn.items.isEmpty && !AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
            let hasReplyContent = structuredMarkdownPresent || fallbackMarkdownPresent

            if showsThinkingFallback {
                let key = "pfthink-\(turn.id.uuidString)"
                let hasSubseq = !turn.items.isEmpty || !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(toolDisclosureMode)
                h.combine(turn.thinkingText)
                h.combine(turn.thinkingDurationSeconds)
                h.combine(isTurnActive)
                h.combine(showsEmptyWaiting)
                h.combine(hasSubseq)
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    contentSignature: h.finalize(),
                    kind: .panelFallbackThinking(
                        turnID: turn.id,
                        text: turn.thinkingText,
                        durationSeconds: turn.thinkingDurationSeconds,
                        isTurnActive: isTurnActive,
                        isStreaming: showsEmptyWaiting,
                        hasSubsequentOperation: hasSubseq
                    )
                ))
            }

            for block in visibleBlocks {
                let key = "pblk-\(turn.id.uuidString)-\(block.stableTransitionID)"
                let rowScrollUUID: UUID? = {
                    if case .segment(.item(let item)) = block {
                        switch item.kind {
                        case .markdown, .userSteerMessage: return item.id
                        default: return nil
                        }
                    }
                    return nil
                }()
                let isHL = rowScrollUUID.map { highlightedTurnID == $0 } ?? false
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(toolDisclosureMode)
                h.combine(isTurnActive)
                h.combine(turn.thinkingDurationSeconds)
                h.combine(isHL)
                switch block {
                case let .activeToolPanel(id, entries):
                    h.combine(100)
                    h.combine(id)
                    h.combine(entries)
                    for e in entries { h.combine(keepExpandedIDs.contains(e.itemID)) }
                case .segment(let seg):
                    h.combine(200)
                    h.combine(seg.id)
                    switch seg {
                    case .activityGroup(_, let steps):
                        h.combine(201)
                        h.combine(steps)
                    case .toolGroup(_, let entries):
                        h.combine(202)
                        h.combine(entries)
                    case .subagentGroup(_, let entries):
                        h.combine(203)
                        h.combine(entries)
                        for e in entries { h.combine(subagentActivities[e.subagentID]) }
                    case .item(let item):
                        h.combine(204)
                        h.combine(AlmaTimelineSegment.ItemFingerprint(item))
                        h.combine(keepExpandedIDs.contains(item.id))
                        h.combine(followedItemIDs.contains(item.id))
                        if case let .subagent(sid, _, _, _, _, _, _, _, _, _, _, _, _) = item.kind {
                            h.combine(subagentActivities[sid])
                        }
                    }
                }
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: rowScrollUUID,
                    topSpacing: nextAssistantSpacing(),
                    contentSignature: h.finalize(),
                    kind: .panelBlock(
                        turnID: turn.id,
                        block: block,
                        isTurnActive: isTurnActive,
                        thinkingDurationSeconds: turn.thinkingDurationSeconds,
                        keepExpandedIDs: keepExpandedIDs,
                        followedItemIDs: followedItemIDs,
                        subagentActivities: subagentActivities,
                        isHighlighted: isHL
                    )
                ))
            }

            if fallbackMarkdownPresent {
                let key = "fmd-\(turn.id.uuidString)"
                let anchorID = AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turn.id)
                let isHL = highlightedTurnID == anchorID
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(turn.assistantMarkdown.utf8.count)
                h.combine(turn.assistantMarkdown)
                h.combine(isTurnActive)
                h.combine(isHL)
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: anchorID,
                    topSpacing: nextAssistantSpacing(),
                    contentSignature: h.finalize(),
                    kind: .fallbackMarkdown(
                        turnID: turn.id,
                        markdown: turn.assistantMarkdown,
                        isTurnActive: isTurnActive,
                        isHighlighted: isHL
                    )
                ))
            }

            if isTurnActive {
                let key = "prun-\(turn.id.uuidString)"
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(turn.id)
                h.combine(turn.startedAt)
                h.combine(turn.status)
                h.combine(hasReplyContent)
                h.combine(showsThinkingFallback)
                h.combine(turn.trace)
                h.combine(turn.items.count)
                for item in turn.items {
                    switch item.kind {
                    case let .thinking(_, isStreaming, _):
                        h.combine(1)
                        h.combine(isStreaming)
                    case let .toolCall(_, title, kind, _, _, status, _, _):
                        if !status.isTerminal {
                            h.combine(2)
                            h.combine(item.id)
                            h.combine(status)
                            h.combine(title)
                            h.combine(kind)
                        }
                    case let .subagent(_, _, _, _, _, status, _, _, _, _, _, _, _):
                        if status.isActive {
                            h.combine(3)
                            h.combine(item.id)
                            h.combine(status)
                        }
                    case let .runtimeRequest(_, _, _, _, resolution):
                        h.combine(4)
                        h.combine(item.id)
                        h.combine(resolution != nil)
                    default:
                        break
                    }
                }
                let runningSpacing: CGFloat = isFirstAssistantRow ? 8 : 6
                isFirstAssistantRow = false
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: runningSpacing,
                    contentSignature: h.finalize(),
                    kind: .panelRunningBar(
                        turn: turn,
                        hasReplyContent: hasReplyContent,
                        showsThinkingFallback: showsThinkingFallback
                    )
                ))
            }

            if case .failed(let errorMessage) = turn.status, !errorMessage.isEmpty {
                let key = "err-\(turn.id.uuidString)"
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(errorMessage)
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    contentSignature: h.finalize(),
                    kind: .failedError(turnID: turn.id, message: errorMessage)
                ))
            }

            let showInlineTrace = AlmaFlatTurnView.workedDurationLabel(for: turn) != nil || turn.trace != nil
            if !isTurnActive && (!turn.changedFiles.isEmpty || hasReplyContent || showInlineTrace) {
                let key = "ftr-\(turn.id.uuidString)"
                let expandedFiles = expandedChangedFilesTurnIDs.contains(turn.id)
                var h = Hasher()
                h.combine("panels")
                h.combine(key)
                h.combine(turn.id)
                h.combine(turnNumber)
                h.combine(hasReplyContent)
                h.combine(showInlineTrace)
                h.combine(turn.status)
                h.combine(turn.changedFiles.count)
                h.combine(expandedFiles)
                h.combine(turn.trace)
                h.combine(turn.finishedAt)
                h.combine(currentMarkdownMaxWidth)
                result.append(AlmaWebTimelineRow(
                    rowKey: key,
                    turnID: turn.id,
                    scrollUUID: nil,
                    topSpacing: nextAssistantSpacing(),
                    contentSignature: h.finalize(),
                    kind: .assistantFooter(
                        turn: turn,
                        turnNumber: turnNumber,
                        hasReplyContent: hasReplyContent,
                        showInlineTrace: showInlineTrace,
                        isChangedFilesExpanded: expandedFiles
                    )
                ))
            }
        }
        return result
    }

    private func makeWebTimelineCallbacks(for thread: AgentThreadRecord) -> AlmaWebTimelineController.Callbacks {
        var cb = AlmaWebTimelineController.Callbacks()
        let repoRoot = turnRepoRootPath(for: thread)
        cb.onLoadEarlierTurns = {
            let batchCount = AgentTimelineScrollView.loadMoreBatchCount(isFlatAlmaMode: isFlatAlmaMode)
            setVisibleWindowCount(min(thread.turns.count, visibleWindowCount + batchCount), for: thread.id)
        }
        cb.onLoadAllTurns = {
            setVisibleWindowCount(thread.turns.count, for: thread.id)
        }
        cb.onOpenURL = { url in
            viewModel.onOpenLink?(url) ?? .systemAction
        }
        cb.onPreviewImage = { turnID, attID in
            if let turn = thread.turns.first(where: { $0.id == turnID }) {
                let imgs = turn.attachments.filter { $0.kind == .image }
                if !imgs.isEmpty {
                    viewModel.presentImagePreview(imgs, selectedID: attID)
                    return
                }
                for item in turn.items where item.id == turnID {
                    if case let .userSteerMessage(_, _, atts, _) = item.kind {
                        let steerImgs = atts.filter { $0.kind == .image }
                        if !steerImgs.isEmpty {
                            viewModel.presentImagePreview(steerImgs, selectedID: attID)
                        }
                    }
                }
            }
        }
        cb.onRewindTurn = { turnID in
            viewModel.onRewindThread?(thread.id, turnID)
        }
        cb.onRollbackFiles = { turnID, rollbackConv in
            if let idx = thread.turns.firstIndex(where: { $0.id == turnID }) {
                let turn = thread.turns[idx]
                viewModel.pendingRollbackTurnTarget = RollbackFilesSheetTarget(
                    threadID: thread.id,
                    turnNumber: idx + 1,
                    turn: turn,
                    repoRootPath: repoRoot,
                    rollbackConversationToo: rollbackConv
                )
            }
        }
        cb.onOpenCitation = { turnID, index in
            if let extracted = extractUserContentForTurnOrSteer(turnID: turnID, in: thread),
               extracted.citations.indices.contains(index) {
                viewModel.navigateToCitation(extracted.citations[index])
            }
        }
        cb.onOpenThreadReference = { turnID, index in
            if let extracted = extractUserContentForTurnOrSteer(turnID: turnID, in: thread),
               extracted.threadReferences.indices.contains(index),
               let tid = extracted.threadReferences[index].threadID {
                viewModel.openReferencedSideChat(tid)
            }
        }
        cb.onOpenSessionReference = { sessionID in
            viewModel.openReferencedSession(SessionReference(id: sessionID, title: ""))
        }
        cb.onOpenQuotedCodeLocation = { turnID, index in
            if let extracted = extractUserContentForTurnOrSteer(turnID: turnID, in: thread) {
                if index < 1000, extracted.quotedCodeBlocks.indices.contains(index) {
                    viewModel.onOpenQuotedCodeLocation?(extracted.quotedCodeBlocks[index])
                } else if index >= 1000 {
                    let inlineBlocks = extracted.bodySegments.compactMap { seg -> AlmaUserQuotedCodeBlock? in
                        if case .codeBlock(let b) = seg { return b }
                        return nil
                    }
                    let localIdx = index - 1000
                    if inlineBlocks.indices.contains(localIdx) {
                        viewModel.onOpenQuotedCodeLocation?(inlineBlocks[localIdx])
                    }
                }
            }
        }
        cb.onPreviewSubagentSession = { subagentID in
            if let entry = findSubagentEntry(subagentID: subagentID, in: thread) {
                viewModel.presentSubagentSessionPreview(from: entry, parentThread: thread)
            }
        }
        cb.onPreviewSubagentResult = { subagentID in
            if let entry = findSubagentEntry(subagentID: subagentID, in: thread) {
                viewModel.presentSubagentResultPreview(from: entry, parentThread: thread)
            }
        }
        cb.onResolveRuntimeRequest = { _, requestID, decisionRaw in
            if let decision = RuntimeRequestDecision(rawValue: decisionRaw) {
                viewModel.onResolveRuntimeRequest?(thread.id, requestID, RuntimeRequestResolution(decision: decision))
            }
        }
        cb.onToggleChangedFiles = { turnID, explicitExpanded in
            let shouldExpand = explicitExpanded ?? !expandedChangedFilesTurnIDs.contains(turnID)
            if shouldExpand {
                expandedChangedFilesTurnIDs.insert(turnID)
            } else {
                expandedChangedFilesTurnIDs.remove(turnID)
            }
        }
        cb.onOpenChangedFileDiff = { turnID, path in
            if let turn = thread.turns.first(where: { $0.id == turnID }),
               let file = turn.changedFiles.first(where: { $0.path == path }) {
                viewModel.onOpenTurnChangedFileDiff?(file)
            }
        }
        cb.onQuoteTurnReply = { turnID in
            if let turn = thread.turns.first(where: { $0.id == turnID }) {
                let text = turn.items.compactMap { item -> String? in
                    if case .markdown(let md) = item.kind { return md }
                    return nil
                }.joined(separator: "\n\n")
                let excerpt = AgentTimelineScrollView.plainMarkdownExcerpt(text.isEmpty ? turn.assistantMarkdown : text, maxLength: 260)
                citeTextIntoComposer(thread: thread, turnID: turnID, text: excerpt, prefix: nil, suffix: nil, comment: nil)
            }
        }
        cb.onSideChatTurnReply = { turnID in
            if let turn = thread.turns.first(where: { $0.id == turnID }) {
                let text = turn.items.compactMap { item -> String? in
                    if case .markdown(let md) = item.kind { return md }
                    return nil
                }.joined(separator: "\n\n")
                let excerpt = AgentTimelineScrollView.plainMarkdownExcerpt(text.isEmpty ? turn.assistantMarkdown : text, maxLength: 260)
                let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                viewModel.onOpenSideChat?(targetThreadID, excerpt)
            }
        }
        cb.onAskSelection = { quote in
            quoteTextIntoComposer(quote)
        }
        cb.onCiteSelection = { citedTurnID, snippet, prefix, suffix, comment in
            let targetTurnID = citedTurnID ?? thread.turns.last?.id ?? thread.id
            citeTextIntoComposer(thread: thread, turnID: targetTurnID, text: snippet, prefix: prefix, suffix: suffix, comment: comment)
        }
        cb.onSideChatSelection = { quote in
            let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
            viewModel.onOpenSideChat?(targetThreadID, quote)
        }
        cb.onScrollMetricsChanged = { offsetY, contentHeight, viewportHeight, isNearBottom, userDetached, activeTurnID in
            if abs(offsetY - framesCache.lastContentOffsetY) > 0.5 {
                framesCache.lastWebScrollAt = Date()
            }
            framesCache.lastContentOffsetY = offsetY
            framesCache.lastObservedNearBottom = isNearBottom
            framesCache.lastObservedThreadID = thread.id
            let filled = AgentTimelineScrollView.hasContentFilledViewport(contentHeight: contentHeight, viewportHeight: viewportHeight)
            if hasContentReachedBottom != filled {
                hasContentReachedBottom = filled
            }
            if scrollChrome.isNearBottom != isNearBottom {
                setNearBottom(isNearBottom)
            }
            if !userDetached && isNearBottom {
                framesCache.pinnedTurnID = nil
            }
            let markers = framesCache.minimapMarkers(for: thread)
            let isWithinJumpSettle = framesCache.isWebProgrammaticScrolling || Date() < framesCache.lastWebJumpUntil
            if !isWithinJumpSettle {
                if isNearBottom && !userDetached {
                    let lastIdx = markers.isEmpty ? nil : markers.count - 1
                    if scrollChrome.activeTurnIndex != lastIdx {
                        scrollChrome.activeTurnIndex = lastIdx
                    }
                } else if let idx = AgentTimelineScrollView.resolvedMarkerIndex(forActiveID: activeTurnID, in: markers) {
                    if scrollChrome.activeTurnIndex != idx {
                        scrollChrome.activeTurnIndex = idx
                    }
                }
            }
            if isLiveScrollMemoryEligible(for: thread.id),
               framesCache.restoringThreadID != thread.id,
               framesCache.initialPlacementThreadID != thread.id {
                viewModel.recordTimelineScrollMemory(
                    .init(offsetY: offsetY, wasAtBottom: isNearBottom),
                    for: thread.id
                )
            }
        }
        cb.onViewportSizeChanged = { newSize in
            if abs(newSize.width - viewportSize.width) > 0.5 || abs(newSize.height - viewportSize.height) > 0.5 {
                viewportSize = newSize
            }
        }
        cb.onProgrammaticScrollStateChanged = { active in
            framesCache.isWebProgrammaticScrolling = active
            framesCache.lastWebScrollAt = Date()
            framesCache.lastWebJumpUntil = active ? Date().addingTimeInterval(1.3) : Date().addingTimeInterval(0.35)
        }
        cb.onKeyboardScrollAction = { action in
            framesCache.lastWebScrollAt = Date()
            let liveThread = framesCache.latestThread ?? thread
            if action == .nextTimelineNode || action == .previousTimelineNode {
                framesCache.lastWebJumpUntil = Date().addingTimeInterval(1.3)
                return jumpToAdjacentTimelineNode(action, for: liveThread)
            }
            framesCache.pinnedTurnID = nil
            framesCache.lastWebJumpUntil = .distantPast
            if action == .jumpToTop {
                framesCache.lastWebJumpUntil = Date().addingTimeInterval(1.3)
                let currentWindowCount = (framesCache.activeWindowThreadID == liveThread.id) ? visibleWindowCount : 0
                let windowRange = AgentTimelineScrollView.visibleWindowRange(
                    totalTurns: liveThread.turns.count,
                    windowCount: currentWindowCount
                )
                if windowRange.lowerBound > 0 {
                    dampedScroller.setUserDetachedFromBottom(true)
                    setNearBottom(false)
                    webTimelineController.scrollToTopAfterPatch(animated: true)
                    setVisibleWindowCount(liveThread.turns.count, for: liveThread.id)
                    return true
                }
            }
            return false
        }
        return cb
    }

    private func extractUserContentForTurnOrSteer(turnID: UUID, in thread: AgentThreadRecord) -> AlmaUserBubbleExtractedContent? {
        for turn in thread.turns {
            if turn.id == turnID {
                return AlmaUserBubbleBlock.extractBubbleContent(
                    from: turn.userMessage,
                    fullPrompt: turn.fullPrompt,
                    hasAttachments: !turn.attachments.isEmpty
                )
            }
            for item in turn.items where item.id == turnID {
                if case let .userSteerMessage(text, fullPrompt, atts, _) = item.kind {
                    return AlmaUserBubbleBlock.extractBubbleContent(
                        from: text,
                        fullPrompt: fullPrompt,
                        hasAttachments: !atts.isEmpty
                    )
                }
            }
        }
        return nil
    }

    private func findSubagentEntry(subagentID: String, in thread: AgentThreadRecord) -> AlmaTimelineSegment.SubagentEntry? {
        for turn in thread.turns {
            for item in turn.items {
                if case let .subagent(id, title, role, agentType, modelID, status, prompt, resultText, errorMessage, childThreadID, childSessionID, usage, durationMs) = item.kind,
                   id == subagentID {
                    return AlmaTimelineSegment.SubagentEntry(
                        itemID: item.id,
                        subagentID: id,
                        title: title,
                        role: role,
                        agentType: agentType,
                        modelID: modelID,
                        status: status,
                        prompt: prompt,
                        resultText: resultText,
                        errorMessage: errorMessage,
                        childThreadID: childThreadID,
                        childSessionID: childSessionID,
                        usage: usage,
                        durationMs: durationMs
                    )
                }
            }
        }
        return nil
    }

    private func makeVirtualRowDescriptors(
        for thread: AgentThreadRecord,
        windowRange: Range<Int>,
        hiddenOlderCount: Int
    ) -> [AlmaVirtualTimelineController.RowDescriptor] {
        guard !windowRange.isEmpty || hiddenOlderCount > 0 else { return [] }
        var descriptors: [AlmaVirtualTimelineController.RowDescriptor] = []
        descriptors.reserveCapacity(max(8, windowRange.count * 6))

        if hiddenOlderCount > 0 {
            let bannerKey = "earlier-\(thread.id.uuidString)-\(hiddenOlderCount)-\(thread.turns.count)"
            var hasher = Hasher()
            hasher.combine(bannerKey)
            let bannerSig = hasher.finalize()
            let totalTurns = thread.turns.count
            let threadID = thread.id
            descriptors.append(AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: bannerKey,
                    turnID: thread.id,
                    scrollUUID: nil,
                    bucket: .earlierBanner,
                    topSpacing: 0,
                    estimatedHeight: 34
                ),
                contentSignature: bannerSig,
                buildView: {
                    AnyView(
                        earlierTurnsBanner(
                            threadID: threadID,
                            hiddenOlderCount: hiddenOlderCount,
                            totalTurns: totalTurns
                        )
                    )
                }
            ))
        }

        let repoRoot = turnRepoRootPath(for: thread)
        let widthHalfPt = Int(((currentMarkdownMaxWidth ?? 0) * 2.0).rounded())
        let totalTurnCount = thread.turns.count

        for idx in windowRange {
            let turn = thread.turns[idx]
            let turnNumber = idx + 1
            let isTurnActive = turn.status.isActive
            let isFirstInWindow = (idx == windowRange.lowerBound)
            let hasBannerAbove = isFirstInWindow && hiddenOlderCount > 0
            let isWithinLast4Turns = idx >= max(0, totalTurnCount - 4)
            let previousTurn: AgentTurnRecord? = idx > 0 ? thread.turns[idx - 1] : nil
            let resolvedHandover = turn.handover ?? TurnHandoverInfo.inferHistoricalSwitch(previous: previousTurn, current: turn)

            let relevantHighlightID: UUID? = {
                guard let highlightedTurnID else { return nil }
                if highlightedTurnID == turn.id
                    || highlightedTurnID == AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turn.id)
                    || turn.items.contains(where: { $0.id == highlightedTurnID }) {
                    return highlightedTurnID
                }
                return nil
            }()

            let animatedSteers: Set<UUID> = {
                guard !recentSentTurnIDs.isEmpty else { return [] }
                return Set(turn.items.compactMap { item -> UUID? in
                    if case .userSteerMessage = item.kind, recentSentTurnIDs.contains(item.id) {
                        return item.id
                    }
                    return nil
                })
            }()

            let recentSentHash: Int = {
                guard !recentSentTurnIDs.isEmpty else { return 0 }
                var h = Hasher()
                h.combine(recentSentTurnIDs.contains(turn.id))
                for id in animatedSteers.sorted(by: { $0.uuidString < $1.uuidString }) {
                    h.combine(id)
                }
                return h.finalize()
            }()

            let cacheKey: TimelineTurnFramesCache.FinishedTurnDescriptorKey? = !isTurnActive
                ? TimelineTurnFramesCache.FinishedTurnDescriptorKey(
                    turnID: turn.id,
                    turnNumber: turnNumber,
                    isFirstInWindow: isFirstInWindow,
                    hasHiddenOlderBanner: hasBannerAbove,
                    isWithinLast4Turns: isWithinLast4Turns,
                    itemCount: turn.items.count,
                    changedFilesCount: turn.changedFiles.count,
                    checkpointID: turn.checkpointID,
                    status: turn.status,
                    handover: resolvedHandover,
                    toolDisclosureMode: toolDisclosureMode,
                    markdownMaxWidthHalfPt: widthHalfPt,
                    relevantHighlightID: relevantHighlightID,
                    isChangedFilesExpanded: expandedChangedFilesTurnIDs.contains(turn.id),
                    relevantRecentSentHash: recentSentHash,
                    repoRootPath: repoRoot,
                    threadID: thread.id,
                    parentThreadID: thread.parentThreadID
                )
                : nil

            if let cacheKey,
               let cachedTurnDescriptors = framesCache.cachedDescriptors(for: cacheKey, turn: turn) {
                descriptors.append(contentsOf: cachedTurnDescriptors)
                continue
            }

            let singleTurnRows = makeAllFlatRows(
                in: idx..<(idx + 1),
                thread: thread,
                effectiveWindowLowerBound: windowRange.lowerBound
            )
            var turnDescriptors: [AlmaVirtualTimelineController.RowDescriptor] = []
            turnDescriptors.reserveCapacity(singleTurnRows.count)

            for (localIdx, row) in singleTurnRows.enumerated() {
                let isFirstRowOverall = isFirstInWindow && localIdx == 0
                let effectiveTopSpacing: CGFloat = (isFirstRowOverall && hiddenOlderCount > 0)
                    ? 18
                    : (isFirstRowOverall ? 0 : row.topSpacing)
                let sig = virtualContentSignature(for: row)
                let prewarmMarkdown: String? = {
                    switch row.kind {
                    case let .block(_, .markdown(_, text, isStreaming), _, _, _, _, _, _):
                        return isStreaming ? nil : text
                    case let .fallbackMarkdown(_, markdown, isTurnActive, _):
                        return isTurnActive ? nil : markdown
                    default:
                        return nil
                    }
                }()
                turnDescriptors.append(AlmaVirtualTimelineController.RowDescriptor(
                    layoutInput: AlmaVirtualRowLayoutInput(
                        rowKey: row.rowKey,
                        turnID: row.turnID,
                        scrollUUID: row.scrollUUID,
                        bucket: virtualReuseBucket(for: row.kind),
                        topSpacing: effectiveTopSpacing,
                        estimatedHeight: row.estimatedHeight
                    ),
                    contentSignature: sig,
                    prewarmMarkdown: prewarmMarkdown,
                    buildView: {
                        AnyView(flatTimelineRowView(row, in: thread, includeTopSpacing: false))
                    }
                ))
            }

            if let cacheKey {
                framesCache.storeDescriptors(turnDescriptors, for: cacheKey, turn: turn)
            }
            descriptors.append(contentsOf: turnDescriptors)
        }

        return descriptors
    }

    @ViewBuilder
    private func flatTimelineRowView(_ row: AlmaFlatTimelineRow, in thread: AgentThreadRecord, includeTopSpacing: Bool = true) -> some View {
        let repoRoot = turnRepoRootPath(for: thread)
        let appliedTopSpacing: CGFloat = includeTopSpacing ? row.topSpacing : 0
        switch row.kind {
        case let .turnHeader(turn, turnNumber, handover, _):
            let rollbackAction: ((Bool) -> Void)? = (!turn.changedFiles.isEmpty && turn.checkpointID != nil)
                ? { rollbackConversationToo in
                    viewModel.pendingRollbackTurnTarget = RollbackFilesSheetTarget(
                        threadID: thread.id,
                        turnNumber: turnNumber,
                        turn: turn,
                        repoRootPath: repoRoot,
                        rollbackConversationToo: rollbackConversationToo
                    )
                } : nil
            let rewindAction: (() -> Void)? = viewModel.onRewindThread.map { cb in
                { cb(thread.id, turn.id) }
            }
            VStack(alignment: .leading, spacing: 14) {
                if let handover {
                    AlmaTimelineHandoverDivider(handover: handover)
                }
                AlmaFlatUserBubbleView(
                    turnID: turn.id,
                    persistenceKey: row.rowKey,
                    text: turn.userMessage,
                    fullPrompt: turn.fullPrompt,
                    attachments: turn.attachments,
                    timestamp: turn.startedAt,
                    turnNumber: turnNumber,
                    animateEntry: recentSentTurnIDs.contains(turn.id),
                    onPreviewImage: { images, selectedID in
                        viewModel.presentImagePreview(images, selectedID: selectedID)
                    },
                    onRewind: rewindAction,
                    onRollbackFiles: rollbackAction,
                    onNavigateToCitation: { citation in
                        viewModel.navigateToCitation(citation)
                    },
                    onOpenThreadReference: { ref in
                        if let tid = ref.threadID {
                            viewModel.openReferencedSideChat(tid)
                        }
                    },
                    onOpenSessionReference: { reference in
                        viewModel.openReferencedSession(reference)
                    },
                    onOpenQuotedCodeLocation: { block in
                        viewModel.onOpenQuotedCodeLocation?(block)
                    }
                )
                .equatable()
            }
            .padding(.top, appliedTopSpacing)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        Color.difAccent.opacity(highlightedTurnID == turn.id ? 0.72 : 0),
                        lineWidth: 1.5
                    )
                    .padding(-4)
                    .animation(.easeOut(duration: 0.25), value: highlightedTurnID)
                    .allowsHitTesting(false)
            )
            .background {
                if includeTopSpacing {
                    TimelineTurnAnchorMarker(turnID: turn.id, rowKey: row.rowKey, isHeader: true, registry: turnAnchorRegistry)
                        .allowsHitTesting(false)
                }
            }

        case let .fallbackThinking(turnID, text, durationSeconds, isTurnActive, isTrailingLive, hasFormalReplyAfter, attachAnchor):
            let fallbackStep = AlmaTimelineSegment.ActivityStep.thinking(
                itemID: turnID,
                text: text,
                durationSeconds: durationSeconds
            )
            let relay = framesCache.hoverRelay(for: turnID)
            AlmaFlatActivityView(
                clusterID: "fallback-think-\(turnID.uuidString)",
                steps: [fallbackStep],
                activeThinkingIDs: isTurnActive && !hasFormalReplyAfter ? [turnID] : [],
                isTurnActive: isTurnActive,
                isTrailingLive: isTrailingLive,
                hasFormalReplyAfter: hasFormalReplyAfter,
                repoRootPath: repoRoot,
                fallbackThinkingDuration: durationSeconds,
                toolDisclosureMode: toolDisclosureMode
            )
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, appliedTopSpacing)
            .almaScrollGatedHover { hovering in
                relay.setRowHovering(hovering, rowKey: row.rowKey)
            }
            .background {
                if includeTopSpacing && attachAnchor {
                    TimelineTurnAnchorMarker(turnID: turnID, rowKey: row.rowKey, isHeader: false, registry: turnAnchorRegistry)
                        .allowsHitTesting(false)
                }
            }

        case let .block(turnID, block, isTurnActive, thinkingDurationSeconds, animatedSteers, questionDrafts, subagentActivities, attachAnchor):
            let relay = framesCache.hoverRelay(for: turnID)
            let markdownCitationID: UUID? = if case .markdown(let itemID, _, _) = block { itemID } else { nil }
            flatBlockRowContent(
                turnID: turnID,
                rowKey: row.rowKey,
                block: block,
                isTurnActive: isTurnActive,
                thinkingDurationSeconds: thinkingDurationSeconds,
                animatedSteers: animatedSteers,
                questionDrafts: questionDrafts,
                subagentActivities: subagentActivities,
                repoRoot: repoRoot,
                in: thread
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, appliedTopSpacing)
            .almaScrollGatedHover { hovering in
                relay.setRowHovering(hovering, rowKey: row.rowKey)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color.difAccent.opacity((markdownCitationID != nil && highlightedTurnID == markdownCitationID) ? 0.72 : 0),
                        lineWidth: 1.5
                    )
                    .padding(-4)
                    .animation(.easeOut(duration: 0.25), value: highlightedTurnID)
                    .allowsHitTesting(false)
            )
            .background {
                if includeTopSpacing {
                    ZStack {
                        if case .userSteer(let itemID, _, _, _, _) = block {
                            TimelineTurnAnchorMarker(turnID: itemID, rowKey: row.rowKey, isHeader: true, registry: turnAnchorRegistry)
                                .allowsHitTesting(false)
                        } else if attachAnchor {
                            TimelineTurnAnchorMarker(turnID: turnID, rowKey: row.rowKey, isHeader: false, registry: turnAnchorRegistry)
                                .allowsHitTesting(false)
                        }
                        if let markdownCitationID {
                            TimelineTurnAnchorMarker(
                                turnID: markdownCitationID,
                                rowKey: "cite-\(markdownCitationID.uuidString)",
                                isHeader: true,
                                isCitationTargetOnly: true,
                                registry: turnAnchorRegistry
                            )
                            .allowsHitTesting(false)
                        }
                    }
                }
            }

        case let .fallbackMarkdown(turnID, markdown, isTurnActive, attachAnchor):
            let relay = framesCache.hoverRelay(for: turnID)
            let fallbackAnchorID = AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turnID)
            let isRecentTurnForStableLayout = thread.turns.suffix(4).contains(where: { $0.id == turnID })
            AlmaMarkdownView(
                markdown: markdown,
                repoRootPath: repoRoot,
                isStreaming: isTurnActive,
                useLazyLayout: AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                    markdownByteCount: markdown.utf8.count,
                    isTurnActive: isTurnActive,
                    isSegmentStreaming: isTurnActive,
                    isRecentTurnForStableLayout: isRecentTurnForStableLayout
                ),
                enableMultiBlockSelection: true,
                onOpenURL: { url in viewModel.onOpenLink?(url) ?? .systemAction },
                onAskSelection: { quote in quoteTextIntoComposer(quote) },
                onCiteSelection: { snippet, prefix, suffix, comment in
                    citeTextIntoComposer(thread: thread, turnID: turnID, text: snippet, prefix: prefix, suffix: suffix, comment: comment)
                },
                onSideChatSelection: { quote in
                    let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                    viewModel.onOpenSideChat?(targetThreadID, quote)
                }
            )
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, appliedTopSpacing)
            .almaScrollGatedHover { hovering in
                relay.setRowHovering(hovering, rowKey: row.rowKey)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color.difAccent.opacity(highlightedTurnID == fallbackAnchorID ? 0.72 : 0),
                        lineWidth: 1.5
                    )
                    .padding(-4)
                    .animation(.easeOut(duration: 0.25), value: highlightedTurnID)
                    .allowsHitTesting(false)
            )
            .background {
                if includeTopSpacing {
                    ZStack {
                        if attachAnchor {
                            TimelineTurnAnchorMarker(turnID: turnID, rowKey: row.rowKey, isHeader: false, registry: turnAnchorRegistry)
                                .allowsHitTesting(false)
                        }
                        TimelineTurnAnchorMarker(
                            turnID: fallbackAnchorID,
                            rowKey: "cite-fmd-\(turnID.uuidString)",
                            isHeader: true,
                            isCitationTargetOnly: true,
                            registry: turnAnchorRegistry
                        )
                        .allowsHitTesting(false)
                    }
                }
            }

        case let .emptyWaiting(turnID):
            let relay = framesCache.hoverRelay(for: turnID)
            AlmaActivityOrbRow(
                kind: .analyzing,
                label: L("Analyzing…", "正在分析…"),
                delayAppear: false
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, appliedTopSpacing)
            .almaScrollGatedHover { hovering in
                relay.setRowHovering(hovering, rowKey: row.rowKey)
            }

        case let .failedError(turnID, message):
            let relay = framesCache.hoverRelay(for: turnID)
            AlmaFlatErrorBannerView(message: message)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, appliedTopSpacing)
                .almaScrollGatedHover { hovering in
                    relay.setRowHovering(hovering, rowKey: row.rowKey)
                }

        case let .assistantFooter(turn, turnNumber, hasReplyContent, _):
            let relay = framesCache.hoverRelay(for: turn.id)
            let isExpanded = expandedChangedFilesTurnIDs.contains(turn.id)
            AlmaFlatAssistantFooterView(
                turn: turn,
                turnNumber: turnNumber,
                repoRootPath: repoRoot,
                availableContentWidth: currentMarkdownMaxWidth,
                suppressInlineTraceFooter: false,
                hasReplyContent: hasReplyContent,
                hoverRelay: relay,
                isChangedFilesExpanded: isExpanded,
                onToggleChangedFiles: {
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        if expandedChangedFilesTurnIDs.contains(turn.id) {
                            expandedChangedFilesTurnIDs.remove(turn.id)
                        } else {
                            expandedChangedFilesTurnIDs.insert(turn.id)
                        }
                    }
                },
                onOpenChangedFileDiff: { file in
                    viewModel.onOpenTurnChangedFileDiff?(file)
                },
                onAskSelectionInCurrentThread: { quote in
                    quoteTextIntoComposer(quote)
                },
                onCiteSelectionInCurrentThread: { selectedTurnID, snippet, prefix, suffix, comment in
                    citeTextIntoComposer(
                        thread: thread,
                        turnID: selectedTurnID,
                        text: snippet,
                        prefix: prefix,
                        suffix: suffix,
                        comment: comment
                    )
                },
                onOpenSelectionInSideChat: { quote in
                    let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                    viewModel.onOpenSideChat?(targetThreadID, quote)
                }
            )
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, appliedTopSpacing)
            .almaScrollGatedHover { hovering in
                relay.setRowHovering(hovering, rowKey: row.rowKey)
            }
            .background {
                if includeTopSpacing {
                    TimelineTurnAnchorMarker(turnID: turn.id, rowKey: row.rowKey, isHeader: false, registry: turnAnchorRegistry)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder
    private func flatBlockRowContent(
        turnID: UUID,
        rowKey: String,
        block: AlmaFlatTurnBlock,
        isTurnActive: Bool,
        thinkingDurationSeconds: TimeInterval?,
        animatedSteers: Set<UUID>,
        questionDrafts: [String: RuntimeRequestDraft],
        subagentActivities: [String: AlmaSubagentLiveActivity],
        repoRoot: String?,
        in thread: AgentThreadRecord
    ) -> some View {
        switch block {
        case let .activityCluster(id, steps, activeThinkingIDs, isTrailingLive, hasFormalReplyAfter):
            AlmaFlatActivityView(
                clusterID: id,
                steps: steps,
                activeThinkingIDs: activeThinkingIDs,
                isTurnActive: isTurnActive,
                isTrailingLive: isTrailingLive,
                hasFormalReplyAfter: hasFormalReplyAfter,
                repoRootPath: repoRoot,
                fallbackThinkingDuration: thinkingDurationSeconds,
                toolDisclosureMode: toolDisclosureMode
            )
            .equatable()

        case let .markdown(_, text, isStreaming):
            let isRecentTurnForStableLayout = thread.turns.suffix(4).contains(where: { $0.id == turnID })
            AlmaMarkdownView(
                markdown: text,
                repoRootPath: repoRoot,
                isStreaming: isStreaming,
                useLazyLayout: AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                    markdownByteCount: text.utf8.count,
                    isTurnActive: isTurnActive,
                    isSegmentStreaming: isStreaming,
                    isRecentTurnForStableLayout: isRecentTurnForStableLayout
                ),
                enableMultiBlockSelection: true,
                onOpenURL: { url in viewModel.onOpenLink?(url) ?? .systemAction },
                onAskSelection: { quote in quoteTextIntoComposer(quote) },
                onCiteSelection: { snippet, prefix, suffix, comment in
                    citeTextIntoComposer(thread: thread, turnID: turnID, text: snippet, prefix: prefix, suffix: suffix, comment: comment)
                },
                onSideChatSelection: { quote in
                    let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                    viewModel.onOpenSideChat?(targetThreadID, quote)
                }
            )
            .equatable()

        case let .userSteer(itemID, text, fullPrompt, attachments, timestamp):
            AlmaFlatUserBubbleView(
                persistenceKey: rowKey,
                text: text,
                fullPrompt: fullPrompt,
                attachments: attachments,
                timestamp: timestamp,
                turnNumber: nil,
                animateEntry: animatedSteers.contains(itemID),
                onPreviewImage: { images, selectedID in
                    viewModel.presentImagePreview(images, selectedID: selectedID)
                },
                onNavigateToCitation: { citation in
                    viewModel.navigateToCitation(citation)
                },
                onOpenThreadReference: { ref in
                    if let tid = ref.threadID {
                        viewModel.openReferencedSideChat(tid)
                    }
                },
                onOpenSessionReference: { reference in
                    viewModel.openReferencedSession(reference)
                },
                onOpenQuotedCodeLocation: { block in
                    viewModel.onOpenQuotedCodeLocation?(block)
                }
            )
            .equatable()

        case let .subagentGroup(_, entries):
            AlmaSubagentGroupView(
                entries: entries,
                liveActivitiesBySubagentID: subagentActivities,
                onOpenSubagent: { childThreadID, subagentID in
                    if let resolved = viewModel.resolveSubagentThreadID(
                        parentThreadID: thread.id,
                        subagentID: subagentID,
                        childThreadID: childThreadID
                    ) {
                        viewModel.onOpenSubagentThread?(resolved)
                    }
                },
                onPreviewSubagentSession: { entry in
                    viewModel.presentSubagentSessionPreview(from: entry, parentThread: thread)
                },
                onPreviewSubagentResult: { entry in
                    viewModel.presentSubagentResultPreview(from: entry, parentThread: thread)
                }
            )
            .equatable()

        case let .runtimeRequest(_, _, requestID, title, detail, questions, resolution):
            AlmaFlatRuntimeRequestBlockView(
                requestID: requestID,
                title: title,
                detail: detail,
                questions: questions,
                resolution: resolution,
                hidePendingInteractiveQuestions: true,
                repoRootPath: repoRoot,
                initialDraft: questionDrafts[requestID],
                onDraftChange: { draft in
                    viewModel.onUpdateQuestionDraft?(thread.id, requestID, draft)
                },
                onResolve: { res in
                    viewModel.onResolveRuntimeRequest?(thread.id, requestID, res)
                }
            )

        case let .statusNote(_, text, isError):
            AlmaFlatStatusNoteView(
                text: text,
                isError: isError,
                repoRootPath: repoRoot
            )
            .equatable()

        case let .error(_, message):
            AlmaFlatErrorBannerView(message: message)
                .equatable()
        }
    }

    private func timelineScrollContent(
        thread: AgentThreadRecord,
        initialPlacement: TimelineInitialScrollPlacement,
        hiddenOlderCount: Int,
        lazyEntries: [TimelineTurnEntry],
        eagerEntries: [TimelineTurnEntry],
        lazyFlatRows: [AlmaFlatTimelineRow],
        eagerFlatRows: [AlmaFlatTimelineRow],
        insets: (leading: CGFloat, trailing: CGFloat),
        targetColumnWidth: CGFloat?,
        modeMaxWidth: CGFloat?,
        effectiveMarkdownMaxWidth: CGFloat?
    ) -> some View {
        let frameAlignment: Alignment = modeMaxWidth != nil ? .center : .leading

        return VStack(alignment: .leading, spacing: isFlatAlmaMode ? 0 : 18) {
            if hiddenOlderCount > 0 {
                earlierTurnsBanner(
                    threadID: thread.id,
                    hiddenOlderCount: hiddenOlderCount,
                    totalTurns: thread.turns.count
                )
                .padding(.bottom, isFlatAlmaMode ? 18 : 0)
            }

            if isFlatAlmaMode {
                if !lazyFlatRows.isEmpty {
                    let prefixTurnIDs = Set(lazyFlatRows.map(\.turnID))
                    let prefixHighlightIDs = Set(lazyFlatRows.flatMap { [$0.turnID, $0.scrollUUID].compactMap { $0 } })
                    let highlightedInPrefix = highlightedTurnID.flatMap { prefixHighlightIDs.contains($0) ? $0 : nil }
                    let expandedInPrefix = expandedChangedFilesTurnIDs.intersection(prefixTurnIDs)
                    let recentInPrefix = recentSentTurnIDs.intersection(prefixTurnIDs)
                    LazyFlatTimelineSection(
                        rows: lazyFlatRows,
                        threadID: thread.id,
                        repoRootPath: turnRepoRootPath(for: thread),
                        toolDisclosureMode: toolDisclosureMode,
                        markdownMaxWidth: effectiveMarkdownMaxWidth,
                        highlightedTurnIDInPrefix: highlightedInPrefix,
                        expandedChangedFilesInPrefix: expandedInPrefix,
                        recentSentTurnIDsInPrefix: recentInPrefix
                    ) { row in
                        flatTimelineRowView(row, in: thread)
                    }
                    .equatable()
                }

                ForEach(eagerFlatRows) { row in
                    flatTimelineRowView(row, in: thread)
                }
            } else {
                if !lazyEntries.isEmpty {
                    let prefixTurnIDs = Set(lazyEntries.map(\.id))
                    let highlightedInPrefix = highlightedTurnID.flatMap { prefixTurnIDs.contains($0) ? $0 : nil }
                    let recentInPrefix = recentSentTurnIDs.intersection(prefixTurnIDs)
                    LazyLegacyTimelineSection(
                        entries: lazyEntries,
                        threadID: thread.id,
                        repoRootPath: turnRepoRootPath(for: thread),
                        toolDisclosureMode: toolDisclosureMode,
                        markdownMaxWidth: effectiveMarkdownMaxWidth,
                        highlightedTurnIDInPrefix: highlightedInPrefix,
                        recentSentTurnIDsInPrefix: recentInPrefix
                    ) { entry in
                        turnRow(
                            for: entry.turn,
                            turnNumber: entry.offset + 1,
                            in: thread,
                            suppressInlineTraceFooter: false
                        )
                    }
                    .equatable()
                }

                ForEach(eagerEntries) { entry in
                    turnRow(
                        for: entry.turn,
                        turnNumber: entry.offset + 1,
                        in: thread,
                        suppressInlineTraceFooter: false
                    )
                }
            }

            Color.clear
                .frame(height: 16 + max(0, bottomOverlayInset))
                .animation(.almaDisclosureSpring, value: bottomOverlayInset)
                .padding(.top, isFlatAlmaMode ? 18 : 0)
                .padding(.bottom, verticalPadding)
                .id("workspace-timeline-bottom")
        }
        .padding(.leading, insets.leading)
        .padding(.trailing, insets.trailing)
        .padding(.top, verticalPadding)
        .frame(
            width: targetColumnWidth,
            alignment: .leading
        )
        .frame(
            maxWidth: .infinity,
            alignment: frameAlignment
        )
        .environment(\.almaMarkdownMaxWidth, effectiveMarkdownMaxWidth)
        .environment(\.almaTimelineViewportHeight, viewportSize.height > 1 ? floor(viewportSize.height) : nil)
        .environment(\.almaUseFlatConversation, isFlatAlmaMode)
        .environment(\.almaUseFlatSurface, isFlatAlmaMode)
        .environment(\.almaLiquidGlassEnabled, contentLiquidGlassEnabled)
        .environment(\.almaCoalescedProse, isFlatAlmaMode)
        .environment(\.timelineTurnAnchorRegistry, turnAnchorRegistry)
        .background(
            TimelineNSScrollViewBridge(
                scroller: dampedScroller,
                threadID: thread.id,
                initialPlacement: initialPlacement,
                isScrollMemoryEligible: AgentTimelineScrollView.isScrollMemoryEligible(for: thread),
                scrollerBottomInset: max(0, bottomOverlayInset),
                isVisible: isSlotVisible,
                onCaptureOnDismantle: { capturedThreadID, scrollView in
                    guard framesCache.restoringThreadID != capturedThreadID,
                          framesCache.initialPlacementThreadID != capturedThreadID,
                          framesCache.abortedRestoreThreadID != capturedThreadID,
                          isLiveScrollMemoryEligible(for: capturedThreadID) else { return }
                    if let offsetY = TimelineDampedScroller.topOffsetY(of: scrollView) {
                        let atBottom = TimelineDampedScroller.isScrollViewAtBottom(scrollView)
                        viewModel.recordTimelineScrollMemory(
                            .init(offsetY: offsetY, wasAtBottom: atBottom),
                            for: capturedThreadID
                        )
                    }
                }
            )
        )
    }

    private func pinnedActiveTraceFooterView(
        for activeTurn: AgentTurnRecord,
        insets: (leading: CGFloat, trailing: CGFloat),
        targetColumnWidth: CGFloat?,
        modeMaxWidth: CGFloat?
    ) -> some View {
        let frameAlignment: Alignment = modeMaxWidth != nil ? .center : .leading
        let bottomPad = verticalPadding + 16 + 18 + max(0, bottomOverlayInset)

        return AlmaMessageTraceFooter(
            turnID: activeTurn.id,
            status: activeTurn.status,
            trace: activeTurn.trace,
            startedAt: activeTurn.startedAt,
            finishedAt: activeTurn.finishedAt,
            activeDotPhase: AlmaDotIndicatorPhase.resolve(for: activeTurn),
            isPinnedOverlay: true
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
            if newHeight > 1, abs(pinnedTraceFooterHeight - newHeight) > 0.5 {
                pinnedTraceFooterHeight = newHeight
                syncActiveFooterPinning(for: framesCache.latestThread ?? self.thread)
            }
        }
        .padding(.leading, insets.leading)
        .padding(.trailing, insets.trailing)
        .frame(
            width: targetColumnWidth,
            alignment: .leading
        )
        .frame(
            maxWidth: .infinity,
            alignment: frameAlignment
        )
        .padding(.bottom, bottomPad)
        .transition(.identity)
        .zIndex(12)
    }

    @ViewBuilder
    private func turnRow(
        for turn: AgentTurnRecord,
        turnNumber: Int,
        in thread: AgentThreadRecord,
        suppressInlineTraceFooter: Bool
    ) -> some View {
        let animatedSteers = Set(turn.items.compactMap { item -> UUID? in
            if case .userSteerMessage = item.kind, recentSentTurnIDs.contains(item.id) {
                return item.id
            }
            return nil
        })
        let previousTurn: AgentTurnRecord? = (turnNumber >= 2 && (turnNumber - 2) < thread.turns.count)
            ? thread.turns[turnNumber - 2]
            : nil
        let resolvedHandover = turn.handover ?? TurnHandoverInfo.inferHistoricalSwitch(previous: previousTurn, current: turn)
        let subagentActivities: [String: AlmaSubagentLiveActivity] = {
            var map: [String: AlmaSubagentLiveActivity] = [:]
            for item in turn.items {
                if case let .subagent(id, _, _, _, _, status, _, _, _, childThreadID, childSessionID, _, _) = item.kind,
                   status.isActive {
                    map[id] = viewModel.subagentLiveActivity(
                        parentThreadID: thread.id,
                        subagentID: id,
                        childThreadID: childThreadID,
                        childSessionID: childSessionID,
                        status: status
                    )
                }
            }
            return map
        }()
        AlmaThreadTurnView(
            turn: turn,
            turnNumber: turnNumber,
            handover: resolvedHandover,
            repoRootPath: turnRepoRootPath(for: thread),
            animateEntry: recentSentTurnIDs.contains(turn.id),
            animatedSteerItemIDs: animatedSteers,
            hidePendingInteractiveQuestions: true,
            questionDraftsByRequestID: thread.questionDraftsByRequestID,
            availableContentWidth: currentMarkdownMaxWidth,
            toolDisclosureMode: toolDisclosureMode,
            suppressInlineTraceFooter: suppressInlineTraceFooter,
            isRecentTurnForStableLayout: turnNumber > max(0, thread.turns.count - 2),
            subagentLiveActivitiesByID: subagentActivities,
            onOpenURL: { url in viewModel.onOpenLink?(url) ?? .systemAction },
            onResolveRuntimeRequest: { reqID, resolution in
                viewModel.onResolveRuntimeRequest?(thread.id, reqID, resolution)
            },
            onUpdateQuestionDraft: { reqID, draft in
                viewModel.onUpdateQuestionDraft?(thread.id, reqID, draft)
            },
            onRollback: { turnID, filesOnly in
                viewModel.onRollbackCheckpoint?(thread.id, turnID, filesOnly)
            },
            onOpenChangedFileDiff: { file in
                viewModel.onOpenTurnChangedFileDiff?(file)
            },
            onRewindConversation: { turnID in
                viewModel.onRewindThread?(thread.id, turnID)
            },
            onConfirmRollbackFiles: { turnID, _, rollbackConversationToo in
                let filesOnly = !rollbackConversationToo
                if let onRollbackTurnFiles = viewModel.onRollbackTurnFiles {
                    onRollbackTurnFiles(thread.id, turnID, filesOnly)
                } else {
                    viewModel.onRollbackCheckpoint?(thread.id, turnID, filesOnly)
                }
            },
            onRequestRollbackFiles: { requestedTurn, requestedTurnNumber, requestedRollbackConversationToo in
                viewModel.pendingRollbackTurnTarget = RollbackFilesSheetTarget(
                    threadID: thread.id,
                    turnNumber: requestedTurnNumber,
                    turn: requestedTurn,
                    repoRootPath: turnRepoRootPath(for: thread),
                    rollbackConversationToo: requestedRollbackConversationToo
                )
            },
            onAskSelectionInCurrentThread: { quote in
                quoteTextIntoComposer(quote)
            },
            onCiteSelectionInCurrentThread: { selectedTurnID, snippet, prefix, suffix, comment in
                citeTextIntoComposer(
                    thread: thread,
                    turnID: selectedTurnID,
                    text: snippet,
                    prefix: prefix,
                    suffix: suffix,
                    comment: comment
                )
            },
            onOpenSelectionInSideChat: { quote in
                let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                viewModel.onOpenSideChat?(targetThreadID, quote)
            },
            onNavigateToCitation: { citation in
                viewModel.navigateToCitation(citation)
            },
            onOpenReferencedThread: { ref in
                if let tid = ref.threadID {
                    viewModel.openReferencedSideChat(tid)
                }
            },
            onOpenSessionReference: { reference in
                viewModel.openReferencedSession(reference)
            },
            onOpenQuotedCodeLocation: { block in
                viewModel.onOpenQuotedCodeLocation?(block)
            },
            onPreviewImage: { images, selectedID in
                viewModel.presentImagePreview(images, selectedID: selectedID)
            },
            onOpenSubagent: { childThreadID, subagentID in
                if let resolved = viewModel.resolveSubagentThreadID(
                    parentThreadID: thread.id,
                    subagentID: subagentID,
                    childThreadID: childThreadID
                ) {
                    viewModel.onOpenSubagentThread?(resolved)
                }
            },
            onPreviewSubagentSession: { entry in
                viewModel.presentSubagentSessionPreview(from: entry, parentThread: thread)
            },
            onPreviewSubagentResult: { entry in
                viewModel.presentSubagentResultPreview(from: entry, parentThread: thread)
            }
        )
        .equatable()
        .id(turn.id)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.difAccent.opacity(highlightedTurnID == turn.id ? 0.72 : 0),
                    lineWidth: 1.5
                )
                .padding(-4)
                .animation(.easeOut(duration: 0.25), value: highlightedTurnID)
                .allowsHitTesting(false)
        )
        .background(
            TimelineTurnAnchorMarker(turnID: turn.id, registry: turnAnchorRegistry)
                .allowsHitTesting(false)
        )
    }

    private func turnRepoRootPath(for thread: AgentThreadRecord) -> String? {
        thread.worktreePath ?? thread.repoRootPath ?? defaultRepoRootPath
    }
}

private struct OptionalFlatChipSurfaceModifier: ViewModifier {
    let isFlatAlmaMode: Bool

    func body(content: Content) -> some View {
        if isFlatAlmaMode {
            content
                .background(Capsule().fill(Color.difPanel))
                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
        } else {
            content.almaGlassChip()
        }
    }
}

// MARK: - Alma Timeline Trackpad Haptics Engine

/// Velocity-adaptive Force Touch trackpad ratchet feedback engine matching Alma's timeline rail haptics.
enum AlmaTimelineHapticEngine {
    enum Step: Equatable, Sendable {
        case pulse(Settings.TimelineHapticStrength)
        case delayMs(Int)
    }

    static let fastCutoffMs: Double = 22
    static let mediumCutoffMs: Double = 45
    static let slowCutoffMs: Double = 150

    nonisolated static func stepDown(_ strength: Settings.TimelineHapticStrength) -> Settings.TimelineHapticStrength {
        switch strength {
        case .strong: return .medium
        case .medium: return .weak
        case .weak: return .weak
        }
    }

    nonisolated static func composePattern(
        style: Settings.TimelineHapticStyle,
        strength: Settings.TimelineHapticStrength
    ) -> [Step] {
        let softer = stepDown(strength)
        switch style {
        case .edc:
            return [.pulse(softer), .delayMs(25), .pulse(strength)]
        case .single:
            return [.pulse(strength)]
        case .double:
            return [.pulse(strength), .delayMs(45), .pulse(softer)]
        case .engage:
            return [.pulse(softer), .delayMs(30), .pulse(strength)]
        case .triple:
            return [.pulse(softer), .delayMs(35), .pulse(softer), .delayMs(35), .pulse(strength)]
        case .soft:
            return [.pulse(.weak)]
        }
    }

    nonisolated static func edcAdaptivePattern(
        strength: Settings.TimelineHapticStrength,
        dtMs: Double,
        isEndStop: Bool
    ) -> [Step]? {
        let softer = stepDown(strength)
        if isEndStop {
            return [.pulse(strength), .delayMs(40), .pulse(softer)]
        }
        if dtMs < fastCutoffMs {
            return nil
        }
        if dtMs < mediumCutoffMs {
            return [.pulse(softer)]
        }
        if dtMs < slowCutoffMs {
            return [.pulse(strength)]
        }
        return [.pulse(softer), .delayMs(25), .pulse(strength)]
    }

    nonisolated static func level(for strength: Settings.TimelineHapticStrength) -> TimelineHapticLevel {
        switch strength {
        case .weak: return .weak
        case .medium: return .medium
        case .strong: return .strong
        }
    }

    nonisolated static func resolvedLevel(
        for stepStrength: Settings.TimelineHapticStrength,
        style: Settings.TimelineHapticStyle
    ) -> TimelineHapticLevel {
        style == .soft ? .softAlignment : level(for: stepStrength)
    }

    @MainActor
    static func feedbackPattern(for level: TimelineHapticLevel) -> NSHapticFeedbackManager.FeedbackPattern {
        switch level {
        case .weak, .softAlignment: return .alignment
        case .medium: return .levelChange
        case .strong: return .generic
        }
    }

    @MainActor
    static func feedbackPattern(for strength: Settings.TimelineHapticStrength) -> NSHapticFeedbackManager.FeedbackPattern {
        feedbackPattern(for: level(for: strength))
    }

    @MainActor
    final class Player {
        static let shared = Player()

        private var playbackTask: Task<Void, Never>?
        private var lastTickAt: CFTimeInterval = 0
        private var lastTickIndex: Int?

        func reset() {
            lastTickIndex = nil
        }

        func playPreview(
            style: Settings.TimelineHapticStyle,
            strength: Settings.TimelineHapticStrength
        ) {
            play(
                steps: AlmaTimelineHapticEngine.composePattern(style: style, strength: strength),
                isSoftStyle: style == .soft
            )
        }

        func handleMarkerCrossing(
            index: Int,
            totalCount: Int,
            settings: Settings = .shared
        ) {
            guard settings.timelineHapticsEnabled, totalCount > 0 else { return }
            guard lastTickIndex != index else { return }
            let now = CACurrentMediaTime()
            let dtMs = lastTickAt > 0 ? (now - lastTickAt) * 1000.0 : .infinity
            lastTickIndex = index
            lastTickAt = now

            let steps: [Step]?
            if settings.timelineHapticStyle == .edc {
                steps = AlmaTimelineHapticEngine.edcAdaptivePattern(
                    strength: settings.timelineHapticStrength,
                    dtMs: dtMs,
                    isEndStop: index == 0 || index == totalCount - 1
                )
            } else {
                steps = AlmaTimelineHapticEngine.composePattern(
                    style: settings.timelineHapticStyle,
                    strength: settings.timelineHapticStrength
                )
            }
            if let steps, !steps.isEmpty {
                play(steps: steps, isSoftStyle: settings.timelineHapticStyle == .soft)
            }
        }

        private func performPulse(strength: Settings.TimelineHapticStrength, isSoftStyle: Bool) {
            let level = AlmaTimelineHapticEngine.resolvedLevel(
                for: strength,
                style: isSoftStyle ? .soft : .single
            )
            if let performer = AppEnvironment.hapticPerformer {
                performer.performHaptic(level)
            } else {
                NSHapticFeedbackManager.defaultPerformer.perform(
                    AlmaTimelineHapticEngine.feedbackPattern(for: level),
                    performanceTime: .now
                )
            }
        }

        private func play(steps: [Step], isSoftStyle: Bool = false) {
            playbackTask?.cancel()
            playbackTask = nil
            guard !steps.isEmpty else { return }

            var firstPulseCount = 0
            for step in steps {
                if case .pulse(let strength) = step {
                    performPulse(strength: strength, isSoftStyle: isSoftStyle)
                    firstPulseCount += 1
                } else {
                    break
                }
            }

            guard firstPulseCount < steps.count else { return }
            let remaining = Array(steps[firstPulseCount...])
            playbackTask = Task { @MainActor in
                for step in remaining {
                    if Task.isCancelled { return }
                    switch step {
                    case .delayMs(let ms):
                        try? await Task.sleep(for: .milliseconds(ms))
                    case .pulse(let strength):
                        performPulse(strength: strength, isSoftStyle: isSoftStyle)
                    }
                }
            }
        }
    }
}

// MARK: - Alma Turn Minimap & Hover Preview Card

/// Descriptor for one user-sent message segment on the minimap rail (main turn prompt or mid-turn `.userSteerMessage`).
struct MinimapUserMarker: Identifiable, Equatable, Sendable {
    let id: String
    let turnIndex: Int
    let turnID: UUID
    let scrollTargetID: UUID
    let userMessage: String
    let assistantExcerpt: String
    let timestamp: Date
    let changedFiles: [TurnChangedFile]
    let contentLength: Int
    let hasChanges: Bool
    let isActive: Bool
}

/// Descriptor for one horizontal capsule tick in `AgentTimelineTurnMinimap` (1 tick per user message / steer).
struct MinimapTickItem: Identifiable, Equatable, Sendable {
    let id: String
    let turnIndex: Int
    let markerIndex: Int
    let scrollTargetID: UUID
    let baseWidth: CGFloat
}

/// Deterministic vertical layout matching Alma's `zcs` right-side timeline rail.
struct MinimapTickLayout: Equatable, Sendable {
    static let minTickWidth: CGFloat = 10
    static let maxTickWidth: CGFloat = 22
    static let maxRailHeight: CGFloat = 320
    static let idealSpacing: CGFloat = 7
    static let minSpacing: CGFloat = 4
    static let railMargin: CGFloat = 8
    static let railVerticalPadding: CGFloat = 4
    static let maxFileBadges: Int = 6

    let ticks: [MinimapTickItem]
    let tickSpacing: CGFloat
    let totalMarkersHeight: CGFloat
    let contentHeight: CGFloat
    let railContainerTopY: CGFloat

    var maxScrollOffset: CGFloat {
        max(0, contentHeight - totalMarkersHeight)
    }

    var railContainerHeight: CGFloat {
        totalMarkersHeight + Self.railVerticalPadding * 2
    }

    func tickLocalY(at index: Int, scrollOffset: CGFloat = 0) -> CGFloat {
        CGFloat(index) * tickSpacing + Self.railVerticalPadding - scrollOffset
    }

    func primaryTickCenterY(forTurnIndex turnIndex: Int, scrollOffset: CGFloat = 0) -> CGFloat {
        let localY = max(
            Self.railVerticalPadding,
            min(railContainerHeight - Self.railVerticalPadding, tickLocalY(at: turnIndex, scrollOffset: scrollOffset))
        )
        return railContainerTopY + localY
    }

    func turnIndex(atLocalY localY: CGFloat, scrollOffset: CGFloat = 0) -> Int? {
        guard !ticks.isEmpty else { return nil }
        let adjustedY = localY - Self.railVerticalPadding + scrollOffset
        let pitch = max(1, tickSpacing)
        let rawIdx = Int((adjustedY / pitch).rounded())
        return min(max(0, rawIdx), ticks.count - 1)
    }

    private struct TurnMarkerCacheKey: Hashable {
        let turnID: UUID
        let turnIndex: Int
        let userMessageBytes: Int
        let itemCount: Int
        let lastItemID: UUID?
        let itemsByteWeight: Int
        let assistantMarkdownBytes: Int
        let statusTag: Int
        let changedFilesCount: Int
    }

    private final class TurnMarkerCache: @unchecked Sendable {
        static let shared = TurnMarkerCache()
        private let lock = NSLock()
        private var entries: [TurnMarkerCacheKey: [MinimapUserMarker]] = [:]
        private let maxEntries = 512

        private static func makeKey(for turn: AgentTurnRecord, turnIndex: Int) -> TurnMarkerCacheKey {
            var byteWeight = 0
            for item in turn.items {
                switch item.kind {
                case .markdown(let text), .statusNote(let text, _), .error(let text):
                    byteWeight &+= text.utf8.count
                case .thinking(let text, _, _):
                    byteWeight &+= text.utf8.count
                case .userSteerMessage(let text, _, let atts, _):
                    byteWeight &+= text.utf8.count &+ atts.count * 31
                case .toolCall(_, let title, _, let input, let output, let st, _, _):
                    byteWeight &+= title.utf8.count &+ (input?.utf8.count ?? 0) &+ (output?.utf8.count ?? 0) &+ st.rawValue.utf8.count
                case .runtimeRequest(_, let title, _, _, let res):
                    byteWeight &+= title.utf8.count &+ (res?.decision.rawValue.utf8.count ?? 0)
                case .subagent(_, let title, _, _, _, let st, _, let res, let err, _, _, _, _):
                    byteWeight &+= title.utf8.count &+ st.rawValue.utf8.count &+ (res?.utf8.count ?? 0) &+ (err?.utf8.count ?? 0)
                }
            }
            let statusTag: Int = switch turn.status {
            case .running: 1
            case .waitingApproval: 2
            case .completed: 3
            case .cancelled: 4
            case .failed(let msg): 5 &+ msg.hashValue
            }
            return TurnMarkerCacheKey(
                turnID: turn.id,
                turnIndex: turnIndex,
                userMessageBytes: turn.userMessage.utf8.count,
                itemCount: turn.items.count,
                lastItemID: turn.items.last?.id,
                itemsByteWeight: byteWeight,
                assistantMarkdownBytes: turn.assistantMarkdown.utf8.count,
                statusTag: statusTag,
                changedFilesCount: turn.changedFiles.count
            )
        }

        func get(for turn: AgentTurnRecord, turnIndex: Int) -> [MinimapUserMarker]? {
            let key = Self.makeKey(for: turn, turnIndex: turnIndex)
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ markers: [MinimapUserMarker], for turn: AgentTurnRecord, turnIndex: Int) {
            let key = Self.makeKey(for: turn, turnIndex: turnIndex)
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= maxEntries, entries[key] == nil {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = markers
        }
    }

    private struct LayoutCacheKey: Hashable {
        let markerCount: Int
        let firstMarkerID: String?
        let lastMarkerID: String?
        let markersHash: Int
        let totalContentChars: Int
        let lastIsActive: Bool
        let viewportHalfPt: Int
    }

    private final class LayoutCache: @unchecked Sendable {
        static let shared = LayoutCache()
        private let lock = NSLock()
        private var entries: [LayoutCacheKey: MinimapTickLayout] = [:]
        private let maxEntries = 64

        private static func makeKey(
            for markers: [MinimapUserMarker],
            totalContentChars: Int,
            viewportHeight: CGFloat
        ) -> LayoutCacheKey {
            var hasher = Hasher()
            for marker in markers {
                hasher.combine(marker.id)
                hasher.combine(marker.contentLength)
            }
            return LayoutCacheKey(
                markerCount: markers.count,
                firstMarkerID: markers.first?.id,
                lastMarkerID: markers.last?.id,
                markersHash: hasher.finalize(),
                totalContentChars: totalContentChars,
                lastIsActive: markers.last?.isActive ?? false,
                viewportHalfPt: Int((viewportHeight * 2).rounded())
            )
        }

        func get(for markers: [MinimapUserMarker], totalContentChars: Int, viewportHeight: CGFloat) -> MinimapTickLayout? {
            let key = Self.makeKey(for: markers, totalContentChars: totalContentChars, viewportHeight: viewportHeight)
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ layout: MinimapTickLayout, for markers: [MinimapUserMarker], totalContentChars: Int, viewportHeight: CGFloat) {
            let key = Self.makeKey(for: markers, totalContentChars: totalContentChars, viewportHeight: viewportHeight)
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= maxEntries, entries[key] == nil {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = layout
        }
    }

    private static func turnContentLength(for turn: AgentTurnRecord) -> Int {
        var assistantChars = 0
        for item in turn.items {
            if case .markdown(let text) = item.kind {
                assistantChars += text.count
            }
        }
        if assistantChars == 0 {
            assistantChars = turn.assistantMarkdown.count
        }
        return turn.userMessage.count + assistantChars
    }

    private static func markersForTurn(_ turn: AgentTurnRecord, turnIndex: Int) -> [MinimapUserMarker] {
        if !turn.status.isActive, let cached = TurnMarkerCache.shared.get(for: turn, turnIndex: turnIndex) {
            return cached
        }
        let hasSteer = turn.items.contains {
            if case .userSteerMessage = $0.kind { return true }
            return false
        }
        if !hasSteer {
            let marker = MinimapUserMarker(
                id: "turn-\(turn.id.uuidString)",
                turnIndex: turnIndex,
                turnID: turn.id,
                scrollTargetID: turn.id,
                userMessage: turn.userMessage,
                assistantExcerpt: AgentTimelineScrollView.assistantExcerpt(for: turn),
                timestamp: turn.startedAt,
                changedFiles: turn.changedFiles,
                contentLength: turnContentLength(for: turn),
                hasChanges: !turn.changedFiles.isEmpty,
                isActive: turn.status.isActive
            )
            let result = [marker]
            if !turn.status.isActive {
                TurnMarkerCache.shared.set(result, for: turn, turnIndex: turnIndex)
            }
            return result
        }

        let hasAnyStructuredMarkdown = turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
        let fallbackDirectTrimmed = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)

        var markers: [MinimapUserMarker] = []
        var currentID = "turn-\(turn.id.uuidString)"
        var currentScrollTargetID = turn.id
        var currentUserMessage = turn.userMessage
        var currentTimestamp = turn.startedAt
        var mdParts: [String] = []
        var noteParts: [String] = []
        var toolCount = 0
        var mdChars = 0

        func finalizeSegment(isFinalSegment: Bool) -> MinimapUserMarker {
            var segChars = currentUserMessage.count + mdChars
            let excerpt: String
            if !mdParts.isEmpty {
                excerpt = AgentTimelineScrollView.plainMarkdownExcerpt(mdParts.joined(separator: "\n\n"), maxLength: 260)
            } else if isFinalSegment && !hasAnyStructuredMarkdown && !fallbackDirectTrimmed.isEmpty {
                segChars += turn.assistantMarkdown.count
                excerpt = AgentTimelineScrollView.plainMarkdownExcerpt(fallbackDirectTrimmed, maxLength: 260)
            } else if let lastNote = noteParts.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                excerpt = AgentTimelineScrollView.plainMarkdownExcerpt(lastNote, maxLength: 200)
            } else if isFinalSegment {
                excerpt = AgentTimelineScrollView.assistantExcerpt(for: turn)
            } else if toolCount > 0 {
                excerpt = L("Completed \(toolCount) tool steps", "已完成 \(toolCount) 个工具步骤")
            } else {
                excerpt = ""
            }
            let files = isFinalSegment ? turn.changedFiles : []
            return MinimapUserMarker(
                id: currentID,
                turnIndex: turnIndex,
                turnID: turn.id,
                scrollTargetID: currentScrollTargetID,
                userMessage: currentUserMessage,
                assistantExcerpt: excerpt,
                timestamp: currentTimestamp,
                changedFiles: files,
                contentLength: segChars,
                hasChanges: !files.isEmpty,
                isActive: isFinalSegment && turn.status.isActive
            )
        }

        for item in turn.items {
            switch item.kind {
            case let .userSteerMessage(text, _, _, itemTimestamp):
                markers.append(finalizeSegment(isFinalSegment: false))
                currentID = "steer-\(item.id.uuidString)"
                currentScrollTargetID = item.id
                currentUserMessage = text
                currentTimestamp = itemTimestamp
                mdParts.removeAll(keepingCapacity: true)
                noteParts.removeAll(keepingCapacity: true)
                toolCount = 0
                mdChars = 0
            case let .markdown(text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    mdParts.append(text)
                }
                mdChars += text.count
            case let .error(msg):
                if !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    noteParts.append(msg)
                }
            case let .statusNote(msg, _):
                if !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    noteParts.append(msg)
                }
            case .toolCall:
                toolCount += 1
            default:
                break
            }
        }
        markers.append(finalizeSegment(isFinalSegment: true))
        if !turn.status.isActive {
            TurnMarkerCache.shared.set(markers, for: turn, turnIndex: turnIndex)
        }
        return markers
    }

    static func markers(for turns: [AgentTurnRecord]) -> [MinimapUserMarker] {
        guard !turns.isEmpty else { return [] }
        var result: [MinimapUserMarker] = []
        result.reserveCapacity(turns.count)
        for (idx, turn) in turns.enumerated() {
            result.append(contentsOf: markersForTurn(turn, turnIndex: idx))
        }
        return result
    }

    static func build(for turns: [AgentTurnRecord], viewportHeight: CGFloat) -> MinimapTickLayout {
        build(forMarkers: markers(for: turns), viewportHeight: viewportHeight)
    }

    static func build(forMarkers markers: [MinimapUserMarker], viewportHeight: CGFloat) -> MinimapTickLayout {
        guard !markers.isEmpty else {
            return MinimapTickLayout(
                ticks: [],
                tickSpacing: idealSpacing,
                totalMarkersHeight: 0,
                contentHeight: 0,
                railContainerTopY: railMargin
            )
        }

        var lengths: [Int] = []
        lengths.reserveCapacity(markers.count)
        var totalChars = 0
        var minLen = Int.max
        var maxLen = 1
        for marker in markers {
            let len = marker.contentLength
            lengths.append(len)
            totalChars &+= len
            if len < minLen { minLen = len }
            if len > maxLen { maxLen = len }
        }

        if let cached = LayoutCache.shared.get(for: markers, totalContentChars: totalChars, viewportHeight: viewportHeight) {
            return cached
        }

        var ticks: [MinimapTickItem] = []
        ticks.reserveCapacity(markers.count)
        let equalRange = (maxLen == minLen)
        let span = CGFloat(max(1, maxLen - minLen))
        let widthSpan = maxTickWidth - minTickWidth

        for (idx, marker) in markers.enumerated() {
            let baseWidth: CGFloat = if equalRange {
                (minTickWidth + maxTickWidth) / 2
            } else {
                ((minTickWidth + (CGFloat(lengths[idx] - minLen) / span) * widthSpan) * 4).rounded() / 4
            }
            ticks.append(
                MinimapTickItem(
                    id: marker.id,
                    turnIndex: marker.turnIndex,
                    markerIndex: idx,
                    scrollTargetID: marker.scrollTargetID,
                    baseWidth: baseWidth
                )
            )
        }

        let availableHeight = max(0, min(maxRailHeight, viewportHeight - 2 * railMargin - 8))
        let totalMarkersHeight: CGFloat
        let contentHeight: CGFloat
        let markerSpacing: CGFloat
        if markers.count <= 1 {
            totalMarkersHeight = 0
            contentHeight = 0
            markerSpacing = idealSpacing
        } else {
            let countMinusOne = CGFloat(markers.count - 1)
            let idealTotal = countMinusOne * idealSpacing
            if idealTotal <= availableHeight {
                totalMarkersHeight = idealTotal
                contentHeight = idealTotal
                markerSpacing = idealSpacing
            } else {
                let fitted = availableHeight / countMinusOne
                if fitted >= minSpacing {
                    totalMarkersHeight = availableHeight
                    contentHeight = availableHeight
                    markerSpacing = fitted
                } else {
                    totalMarkersHeight = availableHeight
                    contentHeight = countMinusOne * minSpacing
                    markerSpacing = minSpacing
                }
            }
        }

        let containerHeight = totalMarkersHeight + railVerticalPadding * 2
        let containerTopY = max(railMargin, (viewportHeight - containerHeight) / 2)

        let built = MinimapTickLayout(
            ticks: ticks,
            tickSpacing: markerSpacing,
            totalMarkersHeight: totalMarkersHeight,
            contentHeight: contentHeight,
            railContainerTopY: containerTopY
        )
        LayoutCache.shared.set(built, for: markers, totalContentChars: totalChars, viewportHeight: viewportHeight)
        return built
    }
}

private struct TimelineRailWheelMonitorBridge: NSViewRepresentable {
    let isActive: Bool
    let onWheelDelta: (CGFloat, CGPoint) -> Void

    @MainActor
    final class Coordinator {
        var isActive: Bool = false
        var onWheelDelta: ((CGFloat, CGPoint) -> Void)?
        nonisolated(unsafe) var monitor: Any?
        weak var hostView: NSView?

        func sync(isActive: Bool, hostView: NSView, onWheelDelta: @escaping (CGFloat, CGPoint) -> Void) {
            self.isActive = isActive
            self.hostView = hostView
            self.onWheelDelta = onWheelDelta
            if isActive {
                if monitor == nil {
                    monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                        guard let self, self.isActive, let view = self.hostView, let window = view.window else {
                            return event
                        }
                        guard event.window === window else { return event }
                        let ptInView = view.convert(event.locationInWindow, from: nil)
                        guard view.bounds.contains(ptInView) else { return event }
                        let rawDelta = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 12
                        let localPoint = CGPoint(
                            x: ptInView.x,
                            y: view.isFlipped ? ptInView.y : (view.bounds.height - ptInView.y)
                        )
                        self.onWheelDelta?(rawDelta, localPoint)
                        return nil
                    }
                }
            } else {
                removeMonitor()
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private final class MonitorCleanupBox: @unchecked Sendable {
            let monitor: Any
            init(_ monitor: Any) { self.monitor = monitor }
            func remove() { NSEvent.removeMonitor(monitor) }
        }

        deinit {
            if let mon = monitor {
                let box = MonitorCleanupBox(mon)
                if Thread.isMainThread {
                    box.remove()
                } else {
                    DispatchQueue.main.async {
                        box.remove()
                    }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.sync(isActive: isActive, hostView: view, onWheelDelta: onWheelDelta)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.sync(isActive: isActive, hostView: nsView, onWheelDelta: onWheelDelta)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }
}

private struct TimelineFocusBridgeHost: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let isFlatAlmaMode: Bool
    let isSideChatTimeline: Bool
    let isSlotVisible: Bool
    let hasComposer: Bool
    let webTimelineController: AlmaWebTimelineController
    let dampedScroller: TimelineDampedScroller
    let selectionPillHost: AlmaSelectionPillHost

    var body: some View {
        let focusToken = isSideChatTimeline
            ? viewModel.sideChatTimelineFocusToken
            : viewModel.timelineFocusToken
        TimelineFocusBridge(
            focusTimelineToken: focusToken,
            isFlatAlmaMode: isFlatAlmaMode,
            isSlotVisible: isSlotVisible,
            hasComposer: hasComposer,
            webTimelineController: webTimelineController,
            dampedScroller: dampedScroller,
            hasActiveOverlay: { [weak viewModel, weak webTimelineController, weak selectionPillHost] in
                if let viewModel,
                   viewModel.activeImagePreview != nil
                    || viewModel.activeSubagentPreview != nil
                    || viewModel.activeChangedFilesAIOverlay != nil {
                    return true
                }
                if selectionPillHost?.activeCoordinator?.isAnnotatingCitation == true
                    || webTimelineController?.selectionCoordinator.isAnnotatingCitation == true {
                    return true
                }
                return false
            },
            hasActiveSelection: { [weak webTimelineController, weak selectionPillHost] in
                if let coord = selectionPillHost?.activeCoordinator,
                   !coord.selectedText.isEmpty {
                    return true
                }
                if let webCoord = webTimelineController?.selectionCoordinator,
                   !webCoord.selectedText.isEmpty {
                    return true
                }
                return false
            },
            onFocusComposer: { [weak viewModel] in
                guard let viewModel else { return }
                if isSideChatTimeline {
                    viewModel.sideChatComposerFocusToken += 1
                } else {
                    viewModel.composerFocusToken += 1
                }
            }
        )
        .allowsHitTesting(false)
    }
}

private struct TimelineFocusBridge: NSViewRepresentable {
    let focusTimelineToken: Int
    let isFlatAlmaMode: Bool
    let isSlotVisible: Bool
    let hasComposer: Bool
    let webTimelineController: AlmaWebTimelineController
    let dampedScroller: TimelineDampedScroller
    let hasActiveOverlay: @MainActor () -> Bool
    let hasActiveSelection: @MainActor () -> Bool
    let onFocusComposer: @MainActor () -> Void

    @MainActor
    final class FocusTargetNSView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?
        var resolveScrollView: (() -> NSScrollView?)?

        override var acceptsFirstResponder: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }

        override func keyDown(with event: NSEvent) {
            if let sv = resolveScrollView?() {
                sv.keyDown(with: event)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var lastFocusToken: Int = Int.min
        var isFlatAlmaMode: Bool = false
        var isSlotVisible: Bool = true
        var hasComposer: Bool = true
        weak var webTimelineController: AlmaWebTimelineController?
        weak var dampedScroller: TimelineDampedScroller?
        weak var hostView: FocusTargetNSView?
        var hasActiveOverlay: (@MainActor () -> Bool)?
        var hasActiveSelection: (@MainActor () -> Bool)?
        var onFocusComposer: (@MainActor () -> Void)?
        nonisolated(unsafe) var monitor: Any?

        func sync(
            focusTimelineToken: Int,
            isFlatAlmaMode: Bool,
            isSlotVisible: Bool,
            hasComposer: Bool,
            webTimelineController: AlmaWebTimelineController,
            dampedScroller: TimelineDampedScroller,
            hostView: FocusTargetNSView,
            hasActiveOverlay: @escaping @MainActor () -> Bool,
            hasActiveSelection: @escaping @MainActor () -> Bool,
            onFocusComposer: @escaping @MainActor () -> Void
        ) {
            self.isFlatAlmaMode = isFlatAlmaMode
            self.isSlotVisible = isSlotVisible
            self.hasComposer = hasComposer
            self.webTimelineController = webTimelineController
            self.dampedScroller = dampedScroller
            self.hostView = hostView
            self.hasActiveOverlay = hasActiveOverlay
            self.hasActiveSelection = hasActiveSelection
            self.onFocusComposer = onFocusComposer

            hostView.resolveScrollView = { [weak dampedScroller] in
                isFlatAlmaMode ? nil : dampedScroller?.attachedScrollView
            }
            hostView.onWindowChanged = { [weak self] _ in
                self?.refreshMonitor()
            }

            refreshMonitor()

            if lastFocusToken == Int.min || !isSlotVisible {
                lastFocusToken = focusTimelineToken
            } else if lastFocusToken != focusTimelineToken {
                lastFocusToken = focusTimelineToken
                DispatchQueue.main.async { [weak self] in
                    self?.focusSessionContent()
                }
            }
        }

        private func focusSessionContent() {
            guard isSlotVisible,
                  let hostView,
                  let window = hostView.window,
                  window.isKeyWindow || NSApp.keyWindow === window,
                  window.attachedSheet == nil else {
                return
            }
            let targetView: NSView = {
                if isFlatAlmaMode, let webView = webTimelineController?.webView {
                    return webView
                }
                if let sv = dampedScroller?.attachedScrollView {
                    if let doc = sv.documentView, doc.acceptsFirstResponder {
                        return doc
                    }
                    if sv.acceptsFirstResponder {
                        return sv
                    }
                }
                return hostView
            }()
            window.makeFirstResponder(targetView)
        }

        func refreshMonitor() {
            if isSlotVisible, hasComposer, hostView?.window != nil {
                if monitor == nil {
                    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                        guard let self else { return event }
                        return self.handleKeyDown(event)
                    }
                }
            } else {
                removeMonitor()
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard isSlotVisible,
                  let hostView,
                  let window = hostView.window,
                  event.window === window,
                  window.isKeyWindow || NSApp.keyWindow === window else {
                return event
            }
            let firstResponder = window.firstResponder
            let hasMarked = (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            let isEditableText = (firstResponder as? NSTextView)?.isEditable == true
            let inSessionContent = AgentTimelineScrollView.isResponderInSessionContent(
                firstResponder,
                focusAnchorView: hostView,
                webContainerView: isFlatAlmaMode ? webTimelineController?.containerView : nil,
                scrollView: dampedScroller?.attachedScrollView
            )
            let shouldToggle = AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlags: event.modifierFlags,
                hasMarkedText: hasMarked,
                hasActiveSelection: hasActiveSelection?() ?? false,
                hasActiveOverlay: hasActiveOverlay?() ?? false,
                hasAttachedSheet: window.attachedSheet != nil,
                isEditableTextResponder: isEditableText,
                isResponderInSessionContent: inSessionContent,
                hasComposer: hasComposer
            )
            guard shouldToggle else { return event }
            onFocusComposer?()
            return nil
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private final class MonitorCleanupBox: @unchecked Sendable {
            let monitor: Any
            init(_ monitor: Any) { self.monitor = monitor }
            func remove() { NSEvent.removeMonitor(monitor) }
        }

        deinit {
            if let mon = monitor {
                let box = MonitorCleanupBox(mon)
                if Thread.isMainThread {
                    box.remove()
                } else {
                    DispatchQueue.main.async {
                        box.remove()
                    }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FocusTargetNSView {
        let view = FocusTargetNSView(frame: .zero)
        context.coordinator.sync(
            focusTimelineToken: focusTimelineToken,
            isFlatAlmaMode: isFlatAlmaMode,
            isSlotVisible: isSlotVisible,
            hasComposer: hasComposer,
            webTimelineController: webTimelineController,
            dampedScroller: dampedScroller,
            hostView: view,
            hasActiveOverlay: hasActiveOverlay,
            hasActiveSelection: hasActiveSelection,
            onFocusComposer: onFocusComposer
        )
        return view
    }

    func updateNSView(_ nsView: FocusTargetNSView, context: Context) {
        context.coordinator.sync(
            focusTimelineToken: focusTimelineToken,
            isFlatAlmaMode: isFlatAlmaMode,
            isSlotVisible: isSlotVisible,
            hasComposer: hasComposer,
            webTimelineController: webTimelineController,
            dampedScroller: dampedScroller,
            hostView: nsView,
            hasActiveOverlay: hasActiveOverlay,
            hasActiveSelection: hasActiveSelection,
            onFocusComposer: onFocusComposer
        )
    }

    static func dismantleNSView(_ nsView: FocusTargetNSView, coordinator: Coordinator) {
        nsView.onWindowChanged = nil
        nsView.resolveScrollView = nil
        coordinator.removeMonitor()
    }
}

/// Overlay container coordinating the Alma-style vertical tick rail, trackpad haptics, and lazy hover preview card.
struct AgentTimelineTurnMinimapOverlay: View {
    let turns: [AgentTurnRecord]
    let activeTurnIndex: Int?
    let viewportSize: CGSize
    let onJumpToTurn: (Int) -> Void
    let onScrubToTurn: (Int) -> Void
    var onQuoteTurn: ((AgentTurnRecord) -> Void)? = nil
    var precomputedMarkers: [MinimapUserMarker]? = nil

    @State private var hoveredTurnIndex: Int?
    @State private var activeHoverIndex: Int?
    @State private var isHoveringRail = false
    @State private var isHoveringCard = false
    @State private var isPopoverOpen = false
    @State private var railScrollOffset: CGFloat = 0
    @State private var previousPointerX: CGFloat?
    @State private var hoverSwitchTask: Task<Void, Never>?
    @State private var hoverDismissTask: Task<Void, Never>?
    @State private var measuredCardHeight: CGFloat = 0
    @State private var lastScrubbedTurnIndex: Int?

    var body: some View {
        let markers = precomputedMarkers ?? MinimapTickLayout.markers(for: turns)
        let layout = MinimapTickLayout.build(forMarkers: markers, viewportHeight: viewportSize.height)
        let cardWidth = min(320, max(200, viewportSize.width - 56))
        let displayIndex = hoveredTurnIndex ?? activeTurnIndex
        let hasSufficientHeight = layout.railContainerHeight + 2 * MinimapTickLayout.railMargin <= viewportSize.height

        Group {
            if !markers.isEmpty && hasSufficientHeight {
                ZStack(alignment: .topTrailing) {
                    if isPopoverOpen, let displayIndex, markers.indices.contains(displayIndex) {
                        let hoveredMarker = markers[displayIndex]
                        let rawAnchorY = layout.primaryTickCenterY(forTurnIndex: displayIndex, scrollOffset: railScrollOffset)
                        let effectiveHeight = measuredCardHeight > 12 ? measuredCardHeight : 96
                        let minTop: CGFloat = 10
                        let maxTop = max(minTop, viewportSize.height - effectiveHeight - 10)
                        let cardTopY = min(max(minTop, rawAnchorY - effectiveHeight / 2), maxTop)

                        AgentTimelineTurnPreviewCard(
                            marker: hoveredMarker,
                            markerIndex: displayIndex,
                            cardWidth: cardWidth,
                            onJump: {
                                onJumpToTurn(displayIndex)
                            }
                        )
                        .background(
                            GeometryReader { cardGeo in
                                Color.clear.preference(
                                    key: MinimapCardHeightPreferenceKey.self,
                                    value: cardGeo.size.height
                                )
                            }
                        )
                        // Invisible 6pt bridge meets the 32pt rail flush so moving left into the card never flickers.
                        .padding(.trailing, 6)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            isHoveringCard = hovering
                            if hovering {
                                hoverSwitchTask?.cancel()
                                hoverSwitchTask = nil
                                cancelHoverDismiss()
                                isPopoverOpen = true
                                activeHoverIndex = displayIndex
                            } else {
                                scheduleHoverDismissIfNeeded()
                            }
                        }
                        .padding(.trailing, 38)
                        .offset(y: cardTopY)
                        .animation(.easeOut(duration: 0.12), value: displayIndex)
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .trailing)))
                    }

                    AgentTimelineTurnMinimap(
                        layout: layout,
                        activeTurnIndex: activeTurnIndex,
                        displayTurnIndex: displayIndex,
                        hoveredTurnIndex: activeHoverIndex,
                        railScrollOffset: railScrollOffset,
                        isHoveringRail: isHoveringRail,
                        onWheelDelta: { deltaY, localPoint in
                            guard layout.maxScrollOffset > 0 else { return }
                            let nextOffset = max(0, min(layout.maxScrollOffset, railScrollOffset + deltaY * 0.5))
                            if abs(nextOffset - railScrollOffset) > 0.1 {
                                railScrollOffset = nextOffset
                            }
                            if let idx = layout.turnIndex(atLocalY: localPoint.y, scrollOffset: nextOffset) {
                                hoverSwitchTask?.cancel()
                                hoverSwitchTask = nil
                                activeHoverIndex = idx
                                hoveredTurnIndex = idx
                            }
                        },
                        onHoverPhaseChanged: { phase in
                            switch phase {
                            case .active(let location):
                                isHoveringRail = true
                                cancelHoverDismiss()
                                isPopoverOpen = true
                                guard let idx = layout.turnIndex(atLocalY: location.y, scrollOffset: railScrollOffset) else {
                                    previousPointerX = location.x
                                    return
                                }
                                let deltaX = previousPointerX.map { location.x - $0 } ?? 0
                                previousPointerX = location.x
                                let movingLeftBridge = isPopoverOpen && hoveredTurnIndex != nil && location.x < 14
                                if !movingLeftBridge {
                                    if activeHoverIndex != idx {
                                        activeHoverIndex = idx
                                    }
                                    AlmaTimelineHapticEngine.Player.shared.handleMarkerCrossing(
                                        index: idx,
                                        totalCount: markers.count
                                    )
                                }
                                if hoveredTurnIndex == nil {
                                    hoverSwitchTask?.cancel()
                                    hoverSwitchTask = nil
                                    hoveredTurnIndex = idx
                                } else if idx == hoveredTurnIndex || movingLeftBridge {
                                    hoverSwitchTask?.cancel()
                                    hoverSwitchTask = nil
                                } else if deltaX <= -2 {
                                    hoverSwitchTask?.cancel()
                                    hoverSwitchTask = Task { @MainActor in
                                        try? await Task.sleep(for: .milliseconds(90))
                                        guard !Task.isCancelled else { return }
                                        hoveredTurnIndex = idx
                                    }
                                } else {
                                    hoverSwitchTask?.cancel()
                                    hoverSwitchTask = nil
                                    hoveredTurnIndex = idx
                                }
                            case .ended:
                                isHoveringRail = false
                                previousPointerX = nil
                                scheduleHoverDismissIfNeeded()
                            }
                        },
                        onDragChanged: { location, translation in
                            isHoveringRail = true
                            cancelHoverDismiss()
                            isPopoverOpen = true
                            guard let idx = layout.turnIndex(atLocalY: location.y, scrollOffset: railScrollOffset) else { return }
                            hoverSwitchTask?.cancel()
                            hoverSwitchTask = nil
                            if activeHoverIndex != idx {
                                activeHoverIndex = idx
                            }
                            if hoveredTurnIndex != idx {
                                hoveredTurnIndex = idx
                            }
                            AlmaTimelineHapticEngine.Player.shared.handleMarkerCrossing(
                                index: idx,
                                totalCount: markers.count
                            )
                            if abs(translation.height) > 3 && lastScrubbedTurnIndex != idx {
                                lastScrubbedTurnIndex = idx
                                onScrubToTurn(idx)
                            }
                        },
                        onDragEnded: { location in
                            lastScrubbedTurnIndex = nil
                            if let idx = layout.turnIndex(atLocalY: location.y, scrollOffset: railScrollOffset) {
                                hoveredTurnIndex = idx
                                activeHoverIndex = idx
                                onJumpToTurn(idx)
                            }
                            isHoveringRail = false
                            scheduleHoverDismissIfNeeded()
                        }
                    )
                    .padding(.trailing, 6)
                    .offset(y: layout.railContainerTopY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onPreferenceChange(MinimapCardHeightPreferenceKey.self) { height in
            if abs(height - measuredCardHeight) > 0.5 {
                measuredCardHeight = height
            }
        }
        .onAppear {
            if !isPopoverOpen {
                syncRailScrollForActiveTurn(activeTurnIndex, layout: layout)
            }
        }
        .onChange(of: activeTurnIndex) { _, newActive in
            syncRailScrollForActiveTurn(newActive, layout: layout)
        }
        .onChange(of: layout.maxScrollOffset) { _, newMax in
            if newMax == 0 && railScrollOffset != 0 {
                railScrollOffset = 0
            } else if railScrollOffset > newMax {
                railScrollOffset = newMax
            }
            if !isPopoverOpen {
                syncRailScrollForActiveTurn(activeTurnIndex, layout: layout)
            }
        }
        .onChange(of: layout.ticks.count) { _, newCount in
            if newCount == 0 {
                hoveredTurnIndex = nil
                activeHoverIndex = nil
                isPopoverOpen = false
                isHoveringRail = false
                isHoveringCard = false
                lastScrubbedTurnIndex = nil
                railScrollOffset = 0
                AlmaTimelineHapticEngine.Player.shared.reset()
            } else {
                if let current = hoveredTurnIndex, current >= newCount {
                    hoveredTurnIndex = newCount - 1
                }
                if let currentActiveHover = activeHoverIndex, currentActiveHover >= newCount {
                    activeHoverIndex = newCount - 1
                }
                if !isPopoverOpen {
                    syncRailScrollForActiveTurn(activeTurnIndex, layout: layout)
                }
            }
        }
        .onDisappear {
            hoverSwitchTask?.cancel()
            hoverSwitchTask = nil
            hoverDismissTask?.cancel()
            hoverDismissTask = nil
            hoveredTurnIndex = nil
            activeHoverIndex = nil
            isPopoverOpen = false
            isHoveringRail = false
            isHoveringCard = false
            lastScrubbedTurnIndex = nil
            previousPointerX = nil
            AlmaTimelineHapticEngine.Player.shared.reset()
        }
    }

    private func syncRailScrollForActiveTurn(_ activeIdx: Int?, layout: MinimapTickLayout) {
        guard layout.maxScrollOffset > 0, !isPopoverOpen, let activeIdx else { return }
        let markerY = CGFloat(activeIdx) * layout.tickSpacing
        let margin = layout.tickSpacing * 3
        if markerY < railScrollOffset + margin || markerY > railScrollOffset + layout.totalMarkersHeight - margin {
            let centered = markerY - layout.totalMarkersHeight / 2
            railScrollOffset = max(0, min(layout.maxScrollOffset, centered))
        }
    }

    private func cancelHoverDismiss() {
        hoverDismissTask?.cancel()
        hoverDismissTask = nil
    }

    private func scheduleHoverDismissIfNeeded() {
        cancelHoverDismiss()
        guard !isHoveringRail && !isHoveringCard else { return }
        hoverDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, !isHoveringRail, !isHoveringCard else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                isPopoverOpen = false
                hoveredTurnIndex = nil
                activeHoverIndex = nil
            }
            AlmaTimelineHapticEngine.Player.shared.reset()
        }
    }
}

/// Alma-style right-aligned vertical turn tick rail with viewport culling, fade mask, wheel scroll, and haptics.
struct AgentTimelineTurnMinimap: View {
    let layout: MinimapTickLayout
    let activeTurnIndex: Int?
    let displayTurnIndex: Int?
    let hoveredTurnIndex: Int?
    let railScrollOffset: CGFloat
    let isHoveringRail: Bool
    let onWheelDelta: (CGFloat, CGPoint) -> Void
    let onHoverPhaseChanged: (HoverPhase) -> Void
    let onDragChanged: (CGPoint, CGSize) -> Void
    let onDragEnded: (CGPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let containerHeight = layout.railContainerHeight
        let visibleRange: Range<Int> = {
            guard !layout.ticks.isEmpty else { return 0..<0 }
            let pitch = max(1, layout.tickSpacing)
            let minIdx = max(0, Int(floor((railScrollOffset - 4 - MinimapTickLayout.railVerticalPadding) / pitch)))
            let maxIdx = min(
                layout.ticks.count - 1,
                Int(ceil((railScrollOffset + containerHeight + 4 - MinimapTickLayout.railVerticalPadding) / pitch))
            )
            guard minIdx <= maxIdx else { return 0..<0 }
            return minIdx..<(maxIdx + 1)
        }()

        let visibleTicks: [MinimapTickItem] = visibleRange.isEmpty ? [] : Array(layout.ticks[visibleRange])

        ZStack(alignment: .topTrailing) {
            ForEach(visibleTicks) { tick in
                let idx = tick.markerIndex
                let isDisplayed = (idx == displayTurnIndex)
                let isHovered = (idx == hoveredTurnIndex)
                let isActive = (idx == activeTurnIndex)
                let emphasized = isDisplayed || isHovered || isActive
                let width = emphasized ? tick.baseWidth : tick.baseWidth * 0.55
                let height: CGFloat = emphasized ? 2.0 : 1.5
                let localY = layout.tickLocalY(at: idx, scrollOffset: railScrollOffset)

                Capsule()
                    .fill(tickColor(isDisplayed: isDisplayed, isHovered: isHovered, isActive: isActive))
                    .frame(width: width, height: height)
                    .position(x: 32 - width / 2, y: localY)
            }
        }
        .frame(width: 32, height: containerHeight, alignment: .topTrailing)
        .clipped()
        .mask {
            if layout.maxScrollOffset > 0 {
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [railScrollOffset > 0.5 ? .clear : .black, .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 16)
                    Rectangle().fill(.black)
                    LinearGradient(
                        colors: [.black, railScrollOffset < layout.maxScrollOffset - 0.5 ? .clear : .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 16)
                }
            } else {
                Rectangle().fill(.black)
            }
        }
        .background(
            TimelineRailWheelMonitorBridge(
                isActive: isHoveringRail && layout.maxScrollOffset > 0,
                onWheelDelta: onWheelDelta
            )
            .allowsHitTesting(false)
        )
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.14), value: displayTurnIndex)
        .animation(.easeOut(duration: 0.12), value: hoveredTurnIndex)
        .animation(.easeOut(duration: 0.14), value: activeTurnIndex)
        .onContinuousHover(coordinateSpace: .local) { phase in
            onHoverPhaseChanged(phase)
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    onDragChanged(value.location, value.translation)
                }
                .onEnded { value in
                    onDragEnded(value.location)
                }
        )
    }

    private func tickColor(
        isDisplayed: Bool,
        isHovered: Bool,
        isActive: Bool
    ) -> Color {
        let primary = colorScheme == .dark ? Color.white : Color.difText
        if isDisplayed || isHovered {
            return primary
        }
        if isActive {
            return primary.opacity(0.70)
        }
        return Color.difText3.opacity(0.32)
    }
}

/// Lazy floating preview card anchored beside a hovered user message tick (Alma-style title + excerpt + changed files, click to jump).
struct AgentTimelineTurnPreviewCard: View {
    let marker: MinimapUserMarker
    let markerIndex: Int
    let cardWidth: CGFloat
    let onJump: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var previewCopy: (title: String, body: String) {
        let userTrimmed = marker.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let excerpt = marker.assistantExcerpt
        if !userTrimmed.isEmpty {
            return (userTrimmed, excerpt)
        }
        return (excerpt.isEmpty ? L("Turn \(marker.turnIndex + 1)", "第 \(marker.turnIndex + 1) 轮") : excerpt, "")
    }

    var body: some View {
        let copy = previewCopy
        let files = marker.changedFiles
        let visibleFiles = files.prefix(MinimapTickLayout.maxFileBadges)
        let overflowFileCount = max(0, files.count - MinimapTickLayout.maxFileBadges)

        Button(action: onJump) {
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.title)
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !copy.body.isEmpty {
                    Text(copy.body)
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !files.isEmpty {
                    AlmaWrapLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                        ForEach(Array(visibleFiles)) { file in
                            let fileName = URL(fileURLWithPath: file.path).lastPathComponent
                            HStack(spacing: 4) {
                                Image(systemName: "doc.text")
                                    .font(.ui(size: 9.5, weight: .medium))
                                    .foregroundStyle(Color.difText3)
                                Text(fileName)
                                    .font(.ui(size: 11, weight: .medium))
                                    .foregroundStyle(Color.difText2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045)))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.7))
                        }
                        if overflowFileCount > 0 {
                            Text("+\(overflowFileCount)")
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText3)
                                .padding(.horizontal, 2)
                                .padding(.vertical, 3)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(width: cardWidth, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.difElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 0.9)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.14),
            radius: 14,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Queued Messages Strip

struct AgentQueuedMessagesStrip: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord
    var containerWidth: CGFloat? = nil

    @State private var isCollapsed = false
    @State private var editingQueuedID: UUID?
    @State private var editingQueuedText = ""

    private var queued: [QueuedThreadMessage] {
        thread.queuedMessages
    }

    nonisolated static func singleLinePreview(for rawText: String) -> String {
        let userText = ImageReferenceCodec.plainDisplayString(
            from: SessionReferenceCodec.plainDisplayString(
                from: AgentPromptContextEnvelope.extract(from: rawText).userMessage
            )
        )
        let collapsed = userText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
    }

    nonisolated static func collapsedSummaryText(for queued: [QueuedThreadMessage]) -> String {
        guard !queued.isEmpty else { return "" }
        var parts: [String] = [
            L("\(queued.count) queued", "\(queued.count) 条排队中")
        ]
        let attachmentCount = queued.reduce(0) { $0 + $1.attachments.count }
        if attachmentCount > 0 {
            parts.append(L("\(attachmentCount) attached", "含 \(attachmentCount) 个附件"))
        }
        if let first = queued.first {
            let preview = singleLinePreview(for: first.text)
            if !preview.isEmpty {
                parts.append(preview)
            }
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func rawEnvelopeContext(in rawText: String) -> String? {
        guard rawText.hasPrefix(AgentPromptContextEnvelope.startTag) else { return nil }
        let afterStart = rawText.index(rawText.startIndex, offsetBy: AgentPromptContextEnvelope.startTag.count)
        guard let endRange = rawText.range(of: AgentPromptContextEnvelope.endTag, range: afterStart..<rawText.endIndex) else {
            return nil
        }
        let ctx = String(rawText[afterStart..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return ctx.isEmpty ? nil : ctx
    }

    private func saveEditedMessage(_ item: QueuedThreadMessage) {
        let trimmed = editingQueuedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            editingQueuedID = nil
            return
        }
        let finalPayload: String
        if let ctx = Self.rawEnvelopeContext(in: item.text) {
            finalPayload = AgentPromptContextEnvelope.wrap(context: ctx, userMessage: trimmed)
        } else {
            finalPayload = trimmed
        }
        viewModel.onEditQueuedMessage?(thread.id, item.id, finalPayload)
        editingQueuedID = nil
    }

    var body: some View {
        let modeMaxWidth = viewModel.effectiveChatWidthMode.maxContentWidthPoints.map { CGFloat($0) }
        let safeContainer = containerWidth.flatMap { $0 > 1 ? $0 : nil }
        let targetWidth: CGFloat? = {
            if let safeContainer {
                return modeMaxWidth.map { min(safeContainer, $0) } ?? safeContainer
            }
            return modeMaxWidth
        }()
        let insets = viewModel.effectiveChatWidthMode.resolvedHorizontalInsets(for: Double(targetWidth ?? safeContainer ?? 1000))

        VStack(alignment: .leading, spacing: 5) {
            if isCollapsed {
                collapsedSummaryBar
            } else {
                expandedQueueRows
            }
        }
        .padding(.leading, CGFloat(insets.leading))
        .padding(.trailing, CGFloat(insets.trailing))
        .padding(.vertical, 5)
        .frame(
            width: targetWidth,
            alignment: .leading
        )
        .frame(maxWidth: .infinity, alignment: modeMaxWidth != nil ? .center : .leading)
        .background(Color.clear)
        .animation(.almaDisclosureSpring, value: isCollapsed)
        .animation(.almaDisclosureSpring, value: queued.count)
        .onChange(of: thread.queuedMessages) { _, newValue in
            if newValue.isEmpty {
                isCollapsed = false
                editingQueuedID = nil
            } else if let editingID = editingQueuedID, !newValue.contains(where: { $0.id == editingID }) {
                editingQueuedID = nil
            }
        }
    }

    @ViewBuilder
    private var collapsedSummaryBar: some View {
        HStack(spacing: 7) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    isCollapsed = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                    Text(Self.collapsedSummaryText(for: queued))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(L("Expand queued messages", "展开排队消息列表"))

            if let first = queued.first {
                Button {
                    viewModel.onPromoteQueuedMessageToSteer?(thread.id, first.id)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.turn.up.right.diamond")
                            .font(.ui(size: 9.5, weight: .semibold))
                        Text(L("Steer", "插队"))
                            .font(.ui(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .almaGlassChip(tint: .difAccent)
                }
                .buttonStyle(.plain)
                .difHelp(L("Send next queued message now", "立即插队发送第一条消息"))
            }

            if queued.count == 1, let only = queued.first {
                Button {
                    isCollapsed = false
                    editingQueuedID = only.id
                    editingQueuedText = AgentPromptContextEnvelope.extract(from: only.text).userMessage
                } label: {
                    Image(systemName: "pencil")
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(L("Edit queued message", "编辑排队消息"))

                Button {
                    viewModel.onRemoveQueuedMessage?(thread.id, only.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(L("Delete queued message", "删除排队消息"))
            } else {
                Button {
                    withAnimation(.almaDisclosureSpring) {
                        isCollapsed = false
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(L("Expand queued messages", "展开排队消息列表"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .almaGlassPanel(.activitySummary, cornerRadius: 9)
    }

    @ViewBuilder
    private var expandedQueueRows: some View {
        if queued.count > 1 {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.almaDisclosureSpring) {
                        isCollapsed = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                        Image(systemName: "text.line.first.and.arrowtriangle.forward")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                        Text(L("Queued (\(queued.count))", "排队中 (\(queued.count))"))
                            .font(.ui(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                        let attachmentTotal = queued.reduce(0) { $0 + $1.attachments.count }
                        if attachmentTotal > 0 {
                            Text("· +\(attachmentTotal)")
                                .font(.code(9.5))
                                .foregroundStyle(Color.difText3)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .difHelp(L("Collapse to summary bar", "折叠为单行摘要统计"))

                Spacer(minLength: 4)

                Button {
                    withAnimation(.almaDisclosureSpring) {
                        isCollapsed = true
                    }
                } label: {
                    Text(L("Collapse", "折叠"))
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .almaGlassChip()
                }
                .buttonStyle(.plain)
                .difHelp(L("Collapse queue into a single summary line", "折叠为单行简略统计"))
            }
            .padding(.horizontal, 2)
        }

        Group {
            if queued.count > 4 {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(queued.enumerated()), id: \.element.id) { idx, item in
                            queuedSingleLineRow(item: item, idx: idx)
                        }
                    }
                }
                .frame(maxHeight: 136)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(queued.enumerated()), id: \.element.id) { idx, item in
                        queuedSingleLineRow(item: item, idx: idx)
                    }
                }
            }
        }
    }

    private func queuedSingleLineRow(item: QueuedThreadMessage, idx: Int) -> some View {
        HStack(spacing: 6) {
            if queued.count == 1 {
                Button {
                    withAnimation(.almaDisclosureSpring) {
                        isCollapsed = true
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)
                .difHelp(L("Collapse queue into a single summary line", "折叠为单行简略统计"))

                HStack(spacing: 4) {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.ui(size: 9.5, weight: .semibold))
                    Text(L("Queued", "排队"))
                        .font(.code(9.5, weight: .semibold))
                }
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .almaGlassChip(tint: .difAccent)
            } else {
                Text("#\(idx + 1)")
                    .font(.code(9.5, weight: .semibold))
                    .foregroundStyle(idx == 0 ? Color.difAccent : Color.difText3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill((idx == 0 ? Color.difAccent : Color.difText3).opacity(0.12)))
            }

            if editingQueuedID == item.id {
                TextField("", text: $editingQueuedText)
                    .textFieldStyle(.plain)
                    .font(.ui(size: 11))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .glassRecessed(cornerRadius: 5)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .onSubmit {
                        saveEditedMessage(item)
                    }
                Button {
                    saveEditedMessage(item)
                } label: {
                    Image(systemName: "checkmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difAdded)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(L("Save edited queued message", "保存修改后的排队消息"))

                Button {
                    editingQueuedID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 18, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(L("Cancel editing", "取消编辑"))
            } else {
                Text(Self.singleLinePreview(for: item.text))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .difHelp(AgentPromptContextEnvelope.extract(from: item.text).userMessage)

                if !item.attachments.isEmpty {
                    Text("+\(item.attachments.count)")
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difChip))
                }

                queuedItemActions(item: item, idx: idx)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .almaGlassPanel(.activitySummary, cornerRadius: 9)
    }

    @ViewBuilder
    private func queuedItemActions(item: QueuedThreadMessage, idx: Int) -> some View {
        HStack(spacing: 4) {
            if queued.count > 1 {
                if idx > 0 {
                    Button {
                        viewModel.onReorderQueuedMessage?(thread.id, item.id, idx - 1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.ui(size: 9, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Move earlier", "前移"))
                }

                if idx + 1 < queued.count {
                    Button {
                        viewModel.onReorderQueuedMessage?(thread.id, item.id, idx + 1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 9, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Move later", "后移"))
                }
            }

            Button {
                viewModel.onPromoteQueuedMessageToSteer?(thread.id, item.id)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.turn.up.right.diamond")
                        .font(.ui(size: 9.5, weight: .semibold))
                    Text(L("Steer", "插队"))
                        .font(.ui(size: 10, weight: .semibold))
                }
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .almaGlassChip(tint: .difAccent)
            }
            .buttonStyle(.plain)
            .difHelp(L("Send now as steering prompt", "立即插队发送"))

            Button {
                editingQueuedID = item.id
                editingQueuedText = AgentPromptContextEnvelope.extract(from: item.text).userMessage
            } label: {
                Image(systemName: "pencil")
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: 20, height: 20)
                    .almaGlassChip()
            }
            .buttonStyle(.plain)
            .difHelp(L("Edit queued message", "编辑排队消息"))

            Button {
                viewModel.onRemoveQueuedMessage?(thread.id, item.id)
            } label: {
                Image(systemName: "trash")
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: 20, height: 20)
                    .almaGlassChip()
            }
            .buttonStyle(.plain)
            .difHelp(L("Delete queued message", "删除排队消息"))
        }
    }
}

// MARK: - Composer Panel & Context Meter

/// Pure parser & merger for `/` slash command/skill and `@` workspace-file autocomplete triggers matching t3code.
enum AgentComposerTriggerParser {
    struct TriggerMatch: Equatable {
        let tokenStartIndex: String.Index
        let query: String
    }

    typealias SlashMatch = TriggerMatch

    private static func detectTrigger(in text: String, prefix: Character) -> TriggerMatch? {
        guard !text.isEmpty else { return nil }
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            let ch = text[prev]
            if ch == prefix {
                if prev == text.startIndex || text[text.index(before: prev)].isWhitespace {
                    let afterPrefix = text.index(after: prev)
                    let query = String(text[afterPrefix...])
                    if !query.contains(where: \.isWhitespace) {
                        return TriggerMatch(tokenStartIndex: prev, query: query)
                    }
                }
                return nil
            }
            if ch.isWhitespace {
                return nil
            }
            idx = prev
        }
        return nil
    }

    static func detectSlashTrigger(in text: String) -> SlashMatch? {
        detectTrigger(in: text, prefix: "/")
    }

    static func detectMentionTrigger(in text: String) -> TriggerMatch? {
        detectTrigger(in: text, prefix: "@")
    }

    static func builtInSideChatCommands() -> [ProviderSlashCommandDescriptor] {
        [
            ProviderSlashCommandDescriptor(
                name: "side",
                description: L("Start a focused side chat (optional question)", "发起旁聊（可直接输入问题或空开浮窗）"),
                inputHint: L("question", "问题（可选）"),
                source: .providerCommand
            ),
            ProviderSlashCommandDescriptor(
                name: "btw",
                description: L("Ask a side question without interrupting main chat", "旁路提问（/side 别名）"),
                inputHint: L("question", "问题（可选）"),
                source: .providerCommand
            ),
        ]
    }

    /// Parses leading `/side ...` or `/btw ...` commands aligned with `t3code`'s `parseSideChatCommand`.
    static func parseSideChatCommand(_ text: String) -> (matched: Bool, body: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "") }
        let lower = trimmed.lowercased()
        for cmd in ["/side", "/btw"] {
            if lower == cmd {
                return (true, "")
            }
            if lower.hasPrefix(cmd) {
                let after = trimmed.index(trimmed.startIndex, offsetBy: cmd.count)
                let nextChar = trimmed[after]
                if nextChar.isWhitespace {
                    let body = String(trimmed[after...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (true, body)
                }
            }
        }
        return (false, "")
    }

    static func mergedSlashCommands(
        query: String,
        providerCommands: [ProviderSlashCommandDescriptor],
        skills: [SkillDefinition],
        includeSideChatCommands: Bool = false
    ) -> [ProviderSlashCommandDescriptor] {
        var combined: [ProviderSlashCommandDescriptor] = []
        var seen: Set<String> = []
        if includeSideChatCommands {
            for cmd in builtInSideChatCommands() {
                if seen.insert(cmd.name.lowercased()).inserted {
                    combined.append(cmd)
                }
            }
        }
        for cmd in providerCommands {
            let normalized = cmd.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, seen.insert(normalized.lowercased()).inserted else { continue }
            combined.append(cmd)
        }
        for skill in skills where skill.isEnabled {
            let normalized = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, seen.insert(normalized.lowercased()).inserted else { continue }
            combined.append(ProviderSlashCommandDescriptor(
                name: normalized,
                description: skill.description,
                inputHint: nil,
                source: .skill
            ))
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return combined }

        let prefixMatches = combined.filter { $0.name.lowercased().hasPrefix(needle) }
        let substringMatches = combined.filter {
            !$0.name.lowercased().hasPrefix(needle)
                && ($0.name.lowercased().contains(needle) || $0.description.lowercased().contains(needle))
        }
        return prefixMatches + substringMatches
    }

    static func filterWorkspaceFiles(query: String, files: [String], limit: Int = 40) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Array(files.prefix(limit))
        }
        let needle = trimmed.lowercased()
        var basenamePrefix: [String] = []
        var pathPrefix: [String] = []
        var basenameContains: [String] = []
        var pathContains: [String] = []

        for file in files {
            let lowerPath = file.lowercased()
            let lowerBase = ((file as NSString).lastPathComponent).lowercased()
            if lowerBase.hasPrefix(needle) {
                basenamePrefix.append(file)
            } else if lowerPath.hasPrefix(needle) {
                pathPrefix.append(file)
            } else if lowerBase.contains(needle) {
                basenameContains.append(file)
            } else if lowerPath.contains(needle) {
                pathContains.append(file)
            }
        }
        return Array((basenamePrefix + pathPrefix + basenameContains + pathContains).prefix(limit))
    }

    private static func replacingTriggerToken(in text: String, prefix: Character, value: String) -> String {
        let insertion = "\(prefix)\(value) "
        guard let match = detectTrigger(in: text, prefix: prefix) else {
            if text.isEmpty || text.last?.isWhitespace == true {
                return text + insertion
            }
            return text + " " + insertion
        }
        return String(text[..<match.tokenStartIndex]) + insertion
    }

    static func replacingSlashToken(in text: String, with commandName: String) -> String {
        replacingTriggerToken(in: text, prefix: "/", value: commandName)
    }

    static func replacingMentionToken(in text: String, with filePath: String) -> String {
        replacingTriggerToken(in: text, prefix: "@", value: filePath)
    }
}

/// IME-safe composer with separated Model / Thinking Strength menus, Persona picker, and Context Used ring + popover.
struct AgentComposerPanel: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    var containerWidth: CGFloat? = nil
    var isFlatAlmaMode: Bool = false
    var onComposerDockHeightChange: ((CGFloat) -> Void)? = nil
    var onAttachmentStripHeightChange: ((CGFloat) -> Void)? = nil
    var onOpenPersonasManager: (() -> Void)? = nil

    private struct MentionFileItem: Identifiable {
        let path: String
        var id: String { path }
    }

    @Environment(\.agentMessageFlightCoordinator) private var sendFlightCoordinator
    @State private var showContextPopover = false
    @State private var composerFocused = false
    @State private var isDropTargeted = false
    @State private var slashPopupDismissed = false
    @State private var selectedSlashIndex = 0
    @State private var mentionPopupDismissed = false
    @State private var selectedMentionIndex = 0
    @State private var requestedSlashRefreshProviders: Set<T3ProviderKind> = []
    @State private var requestedWorkspaceFileRefresh = false
    @State private var editorHeight: CGFloat = UI.s(42)
    @State private var sendButtonPulse = false
    @State private var editingCitation: AssistantCitation? = nil
    @State private var pendingImageRefInsertion: AlmaComposerEditor.PendingImageReferenceInsertion? = nil

    private var effectiveModelSelection: ModelSelection {
        thread?.modelSelection ?? viewModel.selectedModelSelection
    }

    private var isLockedReadOnlyThread: Bool {
        thread?.origin == .grouping
    }

    private var isReviewContextThread: Bool {
        thread?.origin == .review
    }

    private func blocksActiveTurnSend(isRunning: Bool) -> Bool {
        guard isRunning else { return false }
        // Initial external-managed review turn has no active orchestration session/queue drain yet.
        return isLockedReadOnlyThread || (isReviewContextThread && (thread?.turns.count ?? 0) <= 1)
    }

    private var effectiveRuntimeMode: RuntimeMode {
        if isLockedReadOnlyThread { return .readOnly }
        return thread?.runtimeMode ?? viewModel.selectedRuntimeMode
    }

    private var effectiveInteractionMode: InteractionMode {
        thread?.interactionMode ?? viewModel.selectedInteractionMode
    }

    private var activeDescriptor: ProviderModelDescriptor? {
        let sel = effectiveModelSelection
        let scoped = viewModel.availableModels.filter { $0.provider == sel.provider }
        let base = AgentModelDisplayHelpers.baseModels(from: scoped, selectedModelID: nil)
        if let matched = AgentModelDisplayHelpers.matchingBaseDescriptor(
            selectedID: sel.modelID,
            provider: sel.provider,
            baseModels: base,
            rawAvailableModels: scoped
        ) {
            return matched
        }
        return base.first(where: \.isDefault) ?? base.first ?? scoped.first(where: \.isDefault) ?? scoped.first
    }

    var body: some View {
        let trimmed = viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRunning = thread?.isRunning ?? false
        let blocksActiveSend = blocksActiveTurnSend(isRunning: isRunning)
        let canSend = (!trimmed.isEmpty || !viewModel.pendingAttachments.isEmpty) && !blocksActiveSend
        let slashTrigger = AgentComposerTriggerParser.detectSlashTrigger(in: viewModel.draftText)
        let mentionTrigger = AgentComposerTriggerParser.detectMentionTrigger(in: viewModel.draftText)
        let activeProvider = effectiveModelSelection.provider
        let slashItems: [ProviderSlashCommandDescriptor] = {
            guard let trigger = slashTrigger, !slashPopupDismissed else { return [] }
            let canOfferSideCommands = thread != nil && !(thread?.origin.isChildThread ?? false)
            return AgentComposerTriggerParser.mergedSlashCommands(
                query: trigger.query,
                providerCommands: viewModel.providerSlashCommandsByProvider[activeProvider] ?? [],
                skills: viewModel.discoveredSkills,
                includeSideChatCommands: canOfferSideCommands
            )
        }()
        let displayedSlashItems = Array(slashItems.prefix(40))
        let displayedMentionItems: [MentionFileItem] = {
            guard let trigger = mentionTrigger, !mentionPopupDismissed else { return [] }
            return AgentComposerTriggerParser.filterWorkspaceFiles(
                query: trigger.query,
                files: viewModel.workspaceFiles,
                limit: 40
            ).map(MentionFileItem.init)
        }()

        let safeComposerContainer = containerWidth.flatMap { $0 > 1 ? $0 : nil }
        let composerModeMax = viewModel.effectiveChatWidthMode.maxContentWidthPoints.map { CGFloat($0) }
        let targetComposerWidth: CGFloat? = {
            if let safeComposerContainer {
                return composerModeMax.map { min(safeComposerContainer, $0) } ?? safeComposerContainer
            }
            return composerModeMax
        }()
        let composerInsets = viewModel.effectiveChatWidthMode.resolvedHorizontalInsets(
            for: Double(targetComposerWidth ?? safeComposerContainer ?? 1000)
        )
        let activeComposerSelection = thread?.modelSelection ?? viewModel.selectedModelSelection
        let activeComposerInstance = viewModel.activeInstance(for: activeComposerSelection)
        let hasActiveQuota = activeComposerInstance.map {
            !(viewModel.quotaByInstanceID[$0.id]?.items.isEmpty ?? true)
                || viewModel.refreshingQuotaInstanceIDs.contains($0.id)
        } ?? false
        let showWorkspaceControls = !viewModel.projectsSnapshot.isEmpty || thread != nil || viewModel.activeDraft != nil || hasActiveQuota

        return VStack(alignment: .leading, spacing: 8) {
                if !displayedSlashItems.isEmpty {
                    slashAutocompletePopup(
                        items: displayedSlashItems,
                        provider: activeProvider,
                        selectedIndex: min(selectedSlashIndex, max(0, displayedSlashItems.count - 1))
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !displayedMentionItems.isEmpty {
                    mentionAutocompletePopup(
                        items: displayedMentionItems,
                        selectedIndex: min(selectedMentionIndex, max(0, displayedMentionItems.count - 1))
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if !viewModel.pendingAttachments.isEmpty {
                    let showCodexSteerImageNotice = isRunning
                        && activeProvider == .codex
                        && viewModel.activeTurnSendPreference == .steer
                        && viewModel.pendingAttachments.contains(where: { $0.kind == .image })

                    VStack(alignment: .leading, spacing: 5) {
                        AgentComposerAttachmentStrip(
                            attachments: viewModel.pendingAttachments,
                            onPreviewImage: { images, selectedID in
                                viewModel.presentImagePreview(images, selectedID: selectedID)
                            },
                            onInsertReference: { attachment in
                                let nextToken = (pendingImageRefInsertion?.token ?? 0) + 1
                                pendingImageRefInsertion = AlmaComposerEditor.PendingImageReferenceInsertion(
                                    token: nextToken,
                                    attachment: attachment
                                )
                            },
                            onRemove: { id in
                                viewModel.pendingAttachments.removeAll { $0.id == id }
                                viewModel.draftText = ImageReferenceCodec.removingReferences(
                                    for: [id],
                                    from: viewModel.draftText
                                )
                            }
                        )

                        if showCodexSteerImageNotice {
                            codexSteerImageNoticeBanner
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        onAttachmentStripHeightChange?(newHeight)
                    }
                    .onDisappear {
                        onAttachmentStripHeightChange?(0)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                VStack(alignment: .leading, spacing: 7) {
                    if showWorkspaceControls {
                        AgentComposerWorkspaceControls(
                            viewModel: viewModel,
                            thread: thread,
                            isRunning: isRunning
                        )
                    }

                    AlmaComposerEditor(
                        text: $viewModel.draftText,
                        attachments: $viewModel.pendingAttachments,
                        placeholder: isRunning
                            ? (blocksActiveSend
                                ? L("Agent is running… wait or click Stop before continuing.", "Agent 正在执行… 完成后或点击“停止”可继续追问。")
                                : L("Type to steer or queue next message…", "输入以引导当前任务或排队下一条消息…"))
                            : ((isLockedReadOnlyThread || (isReviewContextThread && effectiveRuntimeMode == .readOnly))
                                ? L("Ask follow-up questions about these changes (read-only)…", "继续向 Agent 追问改动细节、风险或实现原理（只读上下文）…")
                                : L("Message agent… (/ for commands, @ for files, Enter to send)", "向 Agent 发送指令…（输入 / 选择命令与技能，@ 引用文件，Enter 发送）")),
                        focusToken: viewModel.composerFocusToken,
                        undoResetToken: viewModel.composerUndoResetToken,
                        pendingImageReferenceInsertion: pendingImageRefInsertion,
                        minHeight: UI.s(42),
                        maxHeight: UI.s(144),
                        onIdealHeightChange: { newHeight in
                            editorHeight = newHeight
                        },
                        onSubmit: {
                            guard canSend else { return }
                            let dispatchMode = isRunning ? viewModel.activeTurnSendPreference.dispatchMode : .startImmediately
                            dispatchComposerMessage(mode: dispatchMode)
                        },
                        onCancel: {
                            if !displayedSlashItems.isEmpty {
                                slashPopupDismissed = true
                            } else if !displayedMentionItems.isEmpty {
                                mentionPopupDismissed = true
                            } else if editingCitation == nil,
                                      !showContextPopover,
                                      viewModel.activeImagePreview == nil,
                                      viewModel.activeSubagentPreview == nil,
                                      viewModel.activeChangedFilesAIOverlay == nil {
                                viewModel.timelineFocusToken += 1
                            }
                        },
                        onFocusChange: { composerFocused = $0 },
                        onPasteAttachments: { [weak viewModel] outcome, textView in
                            guard let viewModel else { return false }
                            let beforeIDs = Set(viewModel.pendingAttachments.map(\.id))
                            let consumed = AlmaComposerAttachmentUndo.applyPasteOutcome(
                                outcome,
                                textView: textView,
                                attachments: Binding(
                                    get: { [weak viewModel] in viewModel?.pendingAttachments ?? [] },
                                    set: { [weak viewModel] in viewModel?.pendingAttachments = $0 }
                                )
                            )
                            let newlyAdded = viewModel.pendingAttachments.filter { !beforeIDs.contains($0.id) }
                            viewModel.warnIfCodexSteeringWithImages(newlyAdded)
                            return consumed
                        },
                        onClickCitation: { citation in
                            editingCitation = citation
                        },
                        onClickThreadReference: { ref in
                            if let tid = ref.threadID {
                                viewModel.openReferencedSideChat(tid)
                            }
                        },
                        onClickSessionReference: { reference in
                            viewModel.openReferencedSession(reference)
                        },
                        onClickImageReference: { [weak viewModel] ref in
                            guard let viewModel else { return }
                            let images = viewModel.pendingAttachments.filter { $0.kind == .image }
                            guard !images.isEmpty else { return }
                            viewModel.presentImagePreview(images, selectedID: ref.attachmentID)
                        },
                        onKeyCommand: { keyCode in
                            if !displayedSlashItems.isEmpty {
                                return handleAutocompleteKeyCommand(
                                    keyCode: keyCode,
                                    items: displayedSlashItems,
                                    selectedIndex: $selectedSlashIndex,
                                    onSelect: applySlashCommandSelection,
                                    onDismiss: { slashPopupDismissed = true }
                                )
                            }
                            if !displayedMentionItems.isEmpty {
                                return handleAutocompleteKeyCommand(
                                    keyCode: keyCode,
                                    items: displayedMentionItems,
                                    selectedIndex: $selectedMentionIndex,
                                    onSelect: { applyMentionSelection($0.path) },
                                    onDismiss: { mentionPopupDismissed = true }
                                )
                            }
                            return false
                        }
                    )
                    .frame(height: editorHeight)
                    .transaction { $0.animation = nil }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .glassRecessed(cornerRadius: 10)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                        sendFlightCoordinator?.updateComposerEditorGlobalRect(rect)
                    }
                    .popover(item: $editingCitation, arrowEdge: .top) { citation in
                        AlmaComposerCitationCommentSheet(
                            citation: citation,
                            onSaveComment: { newComment in
                                viewModel.draftText = AgentWorkspaceViewModel.updatingCitation(
                                    citation,
                                    newComment: newComment,
                                    in: viewModel.draftText
                                )
                                editingCitation = nil
                                viewModel.composerFocusToken += 1
                            },
                            onRemove: {
                                viewModel.draftText = AgentWorkspaceViewModel.removingCitation(
                                    citation,
                                    from: viewModel.draftText
                                )
                                editingCitation = nil
                                viewModel.composerFocusToken += 1
                            },
                            onJumpToSource: {
                                editingCitation = nil
                                viewModel.navigateToCitation(citation)
                            },
                            onDismiss: {
                                editingCitation = nil
                                viewModel.composerFocusToken += 1
                            }
                        )
                    }

                    HStack(spacing: 6) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                providerAndModelMenu
                                if !AgentModelDisplayHelpers.reasoningChoices(
                                    for: activeDescriptor,
                                    provider: effectiveModelSelection.provider
                                ).isEmpty {
                                    thinkingStrengthMenu
                                }
                                personaPickerMenu
                                runtimeModeMenu
                                if !isLockedReadOnlyThread {
                                    interactionModeToggle
                                }
                                attachmentButtons
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(-1)

                        Spacer(minLength: 4)

                        contextMeterIconButton

                        actionButtons(isRunning: isRunning, canSend: canSend)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .composerLiquidGlassPanel(role: .composer, cornerRadius: 16)
                .almaComposerFlowBorder(
                    state: AlmaComposerFlowState.resolve(
                        isRunning: isRunning,
                        pendingInputKind: thread?.pendingInputKind,
                        isFocused: composerFocused,
                        isDropTargeted: isDropTargeted
                    ),
                    cornerRadius: 16
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                    onComposerDockHeightChange?(newHeight + 10)
                }
            }
            .animation(.almaEaseOut(duration: 0.20), value: viewModel.pendingAttachments.isEmpty)
            .onChange(of: viewModel.pendingAttachments.isEmpty) { _, isEmpty in
                if isEmpty {
                    onAttachmentStripHeightChange?(0)
                }
            }
        .padding(.leading, CGFloat(composerInsets.leading))
        .padding(.trailing, CGFloat(composerInsets.trailing))
        .padding(.bottom, 10)
        .frame(
            width: targetComposerWidth,
            alignment: .leading
        )
        .frame(maxWidth: .infinity, alignment: composerModeMax != nil ? .center : .leading)
        .onChange(of: composerFocused) { _, focused in
            viewModel.isMainComposerFocused = focused
            if focused {
                viewModel.onUserInteraction?()
                if let thread, thread.hasUnread {
                    viewModel.onMarkThreadRead?(thread.id)
                }
            }
        }
        .onDrop(of: [.fileURL, .image, .png, .tiff], isTargeted: $isDropTargeted) { providers in
            AgentAttachmentImageStore.loadDroppedAttachments(from: providers) { dropped in
                viewModel.pendingAttachments.append(contentsOf: dropped)
                viewModel.warnIfCodexSteeringWithImages(dropped)
            }
        }
        .onChange(of: viewModel.activeRepoOrWorktreeRoot) { _, _ in
            requestedWorkspaceFileRefresh = false
            requestedSlashRefreshProviders.removeAll()
        }
        .onChange(of: viewModel.pendingAttachments) { _, _ in
            if let thread {
                viewModel.syncActiveRealThreadUnsentState(for: thread.id)
            } else {
                viewModel.syncActiveDraftContent()
            }
        }
        .onChange(of: viewModel.draftText) { _, newValue in
            if let thread {
                viewModel.syncActiveRealThreadUnsentState(for: thread.id)
            } else {
                viewModel.syncActiveDraftContent()
            }
            selectedSlashIndex = 0
            selectedMentionIndex = 0
            slashPopupDismissed = false
            mentionPopupDismissed = false
            if AgentComposerTriggerParser.detectSlashTrigger(in: newValue) != nil {
                let currentProvider = effectiveModelSelection.provider
                // Lazy-refresh provider slash commands/skills once per active provider if still empty.
                if !requestedSlashRefreshProviders.contains(currentProvider),
                   (viewModel.providerSlashCommandsByProvider[currentProvider] ?? []).isEmpty {
                    requestedSlashRefreshProviders.insert(currentProvider)
                    viewModel.onRefreshProviders?()
                }
            }
            if AgentComposerTriggerParser.detectMentionTrigger(in: newValue) != nil,
               viewModel.workspaceFiles.isEmpty,
               !requestedWorkspaceFileRefresh {
                requestedWorkspaceFileRefresh = true
                viewModel.onRefreshWorkspaceFiles?()
            }
        }
    }

    private func handleAutocompleteKeyCommand<Item>(
        keyCode: UInt16,
        items: [Item],
        selectedIndex: Binding<Int>,
        onSelect: (Item) -> Void,
        onDismiss: () -> Void
    ) -> Bool {
        guard !items.isEmpty else { return false }
        switch keyCode {
        case 125: // Down
            selectedIndex.wrappedValue = (selectedIndex.wrappedValue + 1) % items.count
            return true
        case 126: // Up
            selectedIndex.wrappedValue = (selectedIndex.wrappedValue - 1 + items.count) % items.count
            return true
        case 48, 36, 76: // Tab, Return, Keypad Enter
            let safeIndex = min(max(0, selectedIndex.wrappedValue), items.count - 1)
            onSelect(items[safeIndex])
            return true
        case 53: // Escape
            onDismiss()
            return true
        default:
            return false
        }
    }

    private func applySlashCommandSelection(_ cmd: ProviderSlashCommandDescriptor) {
        viewModel.draftText = AgentComposerTriggerParser.replacingSlashToken(in: viewModel.draftText, with: cmd.name)
        slashPopupDismissed = true
        selectedSlashIndex = 0
        viewModel.composerFocusToken += 1
    }

    private func applyMentionSelection(_ path: String) {
        viewModel.draftText = AgentComposerTriggerParser.replacingMentionToken(in: viewModel.draftText, with: path)
        mentionPopupDismissed = true
        selectedMentionIndex = 0
        if let root = viewModel.activeRepoOrWorktreeRoot {
            let full = (root as NSString).appendingPathComponent(path)
            if !viewModel.pendingAttachments.contains(where: { $0.kind == .repoPath && $0.path == full }) {
                viewModel.pendingAttachments.append(
                    ChatAttachment(kind: .repoPath, name: (path as NSString).lastPathComponent, path: full)
                )
            }
        }
        viewModel.composerFocusToken += 1
    }

    private static func compactProviderDisplayName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (ACP)", " API"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
            }
        }
        return s.isEmpty ? raw : s
    }

    private func slashAutocompletePopup(
        items: [ProviderSlashCommandDescriptor],
        provider: T3ProviderKind,
        selectedIndex: Int
    ) -> some View {
        let providerBadge = Self.compactProviderDisplayName(provider.displayName)
        return composerAutocompletePopup(
            icon: "command",
            title: L("Commands & Skills · \(providerBadge)", "命令与 Skills · \(providerBadge)"),
            items: items,
            selectedIndex: selectedIndex,
            onSelect: applySlashCommandSelection
        ) { item, isSelected in
            HStack(spacing: 8) {
                Text("/\(item.name)")
                    .font(.code(11, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText)
                    .lineLimit(1)

                if let hint = item.inputHint, !hint.isEmpty {
                    Text(hint)
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }

                if !item.description.isEmpty {
                    Text(item.description)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Text(item.source == .providerCommand ? providerBadge : "Skill")
                    .font(.code(8.5, weight: .semibold))
                    .foregroundStyle(item.source == .providerCommand ? Color.difAccent : Color.difText2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.difChip))
            }
        }
    }

    private func mentionAutocompletePopup(
        items: [MentionFileItem],
        selectedIndex: Int
    ) -> some View {
        composerAutocompletePopup(
            icon: "at",
            title: L("Workspace Files", "工作区文件"),
            items: items,
            selectedIndex: selectedIndex,
            onSelect: { applyMentionSelection($0.path) }
        ) { item, isSelected in
            let fileName = (item.path as NSString).lastPathComponent
            let directory = (item.path as NSString).deletingLastPathComponent
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText3)

                Text(fileName)
                    .font(.code(11, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText)
                    .lineLimit(1)

                if !directory.isEmpty {
                    Text(directory)
                        .font(.code(10))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 4)
            }
        }
    }

    private func composerAutocompletePopup<Item: Identifiable, RowContent: View>(
        icon: String,
        title: String,
        items: [Item],
        selectedIndex: Int,
        onSelect: @escaping (Item) -> Void,
        @ViewBuilder rowContent: @escaping (_ item: Item, _ isSelected: Bool) -> RowContent
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(title)
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                Spacer()
                Text("↑↓ · Tab/Enter")
                    .font(.code(9))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Rectangle().fill(Color.difHairline).frame(height: 0.75)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            let isSelected = idx == selectedIndex
                            Button {
                                onSelect(item)
                            } label: {
                                rowContent(item, isSelected)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? Color.difSelection.opacity(0.65) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Insert this suggestion", "点击插入该补全项"))
                            .id(item.id)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: UI.s(200))
                .onChange(of: selectedIndex) { _, newIdx in
                    if items.indices.contains(newIdx) {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(items[newIdx].id, anchor: .center)
                        }
                    }
                }
            }
        }
        .composerLiquidGlassPanel(role: .attachmentTray, cornerRadius: 12)
    }

    // MARK: Model & Thinking Menus (Item 1)

    private var providerAndModelMenu: some View {
        UnifiedProviderModelPicker(
            selection: effectiveModelSelection,
            instances: viewModel.providerInstances,
            availableModels: viewModel.availableModels,
            availableProviders: viewModel.availableProviders,
            style: .capsule,
            isRefreshing: false,
            showRefreshButton: false,
            showReasoningPicker: false,
            onSelect: { applyModelSelection($0) },
            onRefresh: { viewModel.onRefreshProviders?() },
            onManageProviders: viewModel.onOpenSettingsTab.map { fn in { fn("providers") } }
        )
    }

    private func isModelMatch(_ baseModel: ProviderModelDescriptor, selectedID: String?) -> Bool {
        AgentModelDisplayHelpers.isModelMatch(
            baseModel,
            selectedID: selectedID,
            availableModels: viewModel.availableModels
        )
    }

    private var thinkingStrengthMenu: some View {
        let sel = effectiveModelSelection
        let descriptor = activeDescriptor
        let thoughtOption = AgentModelDisplayHelpers.thinkingOption(in: descriptor)
        let choices = AgentModelDisplayHelpers.reasoningChoices(for: descriptor, provider: sel.provider)

        let rawResolved = AgentModelDisplayHelpers.resolvedReasoningEffort(
            for: sel,
            descriptor: descriptor
        )
        let currentValue: String = {
            if let rawResolved,
               let matching = choices.first(where: { $0.value.caseInsensitiveCompare(rawResolved) == .orderedSame }) {
                return matching.value
            }
            if let defaultEffort = descriptor?.defaultReasoningEffort,
               let matchingDefault = choices.first(where: { $0.value.caseInsensitiveCompare(defaultEffort) == .orderedSame }) {
                return matchingDefault.value
            }
            return choices.first?.value ?? rawResolved ?? "medium"
        }()

        return UnifiedReasoningEffortPicker(
            choices: choices,
            currentValue: currentValue,
            showIconsInMenu: true,
            style: .composerCapsule,
            tooltip: L("Thinking strength / reasoning effort", "思考深度 / 推理强度")
        ) { selectedEffort in
            guard let selectedEffort else { return }
            var updated = AgentModelDisplayHelpers.normalizedBaseSelection(
                sel,
                availableModels: viewModel.availableModels
            )
            updated.reasoningEffort = selectedEffort
            if let optionID = thoughtOption?.id {
                updated.options.removeAll { $0.optionID == optionID }
                updated.options.append(ProviderOptionSelection(optionID: optionID, value: selectedEffort))
            }
            applyModelSelection(updated)
        }
    }

    // MARK: Persona Picker Pill (Item 6)

    private var personaPickerMenu: some View {
        let activePersona = viewModel.activePersona
        let currentID = thread?.personaID ?? viewModel.selectedPersonaID ?? activePersona?.id
        let displayName = activePersona?.name ?? L("SOUL", "默认人设")
        let tooltipText: String = {
            if let activePersona {
                return activePersona.summary.isEmpty
                    ? activePersona.name
                    : "\(activePersona.name) — \(activePersona.summary)"
            }
            return L("Select agent persona (SOUL / Developer / Architect / Custom .md)", "选择 Agent 人设（SOUL / 开发者 / 架构师 / 自定义 .md）")
        }()

        return Menu {
            if viewModel.availablePersonas.isEmpty {
                Text(L("No persona files loaded yet", "暂未加载人设文件"))
            } else {
                ForEach(viewModel.availablePersonas) { persona in
                    AlignedMenuChoiceRow(
                        title: persona.isDefault ? "\(persona.name) (\(L("Default", "默认")))" : persona.name,
                        isSelected: currentID == persona.id
                    ) {
                        viewModel.selectedPersonaID = persona.id
                        viewModel.onSetThreadPersona?(thread?.id, persona.id)
                    } icon: {
                        Image(systemName: persona.isDefault ? "sparkles" : "person.crop.circle")
                    }
                }

                if thread?.personaID != nil || viewModel.selectedPersonaID != nil {
                    Divider()
                    Button {
                        viewModel.selectedPersonaID = nil
                        viewModel.onSetThreadPersona?(thread?.id, nil)
                    } label: {
                        Label(L("Reset to Default Persona", "恢复默认人设"), systemImage: "arrow.counterclockwise")
                    }
                }
            }

            Divider()

            Button {
                viewModel.onReloadSkills?()
            } label: {
                Label(L("Reload Personas & Skills", "重新加载人设与 Skills"), systemImage: "arrow.clockwise")
            }

            if let onOpenPersonasManager {
                Button {
                    onOpenPersonasManager()
                } label: {
                    Label(L("View & Preview Personas…", "查看与预览人设详情…"), systemImage: "person.text.rectangle")
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "person.crop.circle")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(Self.compactPersonaLabel(displayName))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6.5)
            .frame(height: UI.s(22))
            .frame(maxWidth: 82)
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .difHelp(tooltipText)
    }

    private static func compactPersonaLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.localizedCaseInsensitiveContains("SOUL") {
            return "SOUL"
        }
        if let parenRange = trimmed.range(of: "(") {
            let prefix = String(trimmed[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                return String(prefix.prefix(10))
            }
        }
        return String(trimmed.prefix(10))
    }

    // MARK: Mode, Quick Insert & Attachments

    @ViewBuilder
    private var runtimeModeMenu: some View {
        let mode = effectiveRuntimeMode
        if isLockedReadOnlyThread {
            HStack(spacing: 3) {
                Image(systemName: "lock.fill")
                    .font(.ui(size: 9, weight: .semibold))
                    .foregroundStyle(Color.difText3)
                Text(compactRuntimeModeLabel(.readOnly))
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(Color.difText2)
            }
            .padding(.horizontal, 6.5)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
            .difHelp(L("Grouping conversations stay read-only", "分组会话保持只读上下文，不可修改工作区文件"))
        } else {
            Menu {
                ForEach(RuntimeMode.allCases) { item in
                    AlignedMenuChoiceRow(
                        title: runtimeModeLabel(item),
                        isSelected: mode == item
                    ) {
                        viewModel.selectedRuntimeMode = item
                        viewModel.onUpdateRuntimeMode?(thread?.id, item)
                    } icon: {
                        Image(systemName: runtimeModeSymbol(item))
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: runtimeModeSymbol(mode))
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(mode == .fullAccess ? Color.orange : Color.difText2)
                    Text(compactRuntimeModeLabel(mode))
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difText2)
                }
                .padding(.horizontal, 6.5)
                .frame(height: UI.s(22))
                .liquidGlassControl(.neutral, in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .difHelp("\(runtimeModeLabel(mode)) — \(L("Execution permission policy", "工具与文件编辑权限策略"))")
        }
    }

    private var interactionModeToggle: some View {
        let isPlan = effectiveInteractionMode == .plan
        return Button {
            let next: InteractionMode = isPlan ? .default : .plan
            viewModel.selectedInteractionMode = next
            viewModel.onUpdateInteractionMode?(thread?.id, next)
        } label: {
            Image(systemName: isPlan ? "list.bullet.clipboard" : "bolt.fill")
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(isPlan ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(22), height: UI.s(22))
                .liquidGlassControl(isPlan ? .accent : .neutral, in: Circle())
        }
        .buttonStyle(.plain)
        .difHelp(isPlan ? L("Plan Mode (click to switch to Build)", "规划模式（点击切为直接执行）") : L("Build Mode (click to switch to Plan)", "直接执行模式（点击切为规划）"))
    }

    private var attachmentButtons: some View {
        HStack(spacing: 4) {
            Button {
                viewModel.onCaptureScreenshot?()
            } label: {
                Image(systemName: "camera")
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Capture screenshot", "截取屏幕区域"))

            Button {
                viewModel.onAttachFiles?()
            } label: {
                Image(systemName: "paperclip")
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Attach files", "添加附件"))
        }
    }

    @ViewBuilder
    private func actionButtons(isRunning: Bool, canSend: Bool) -> some View {
        let sendMode = viewModel.activeTurnSendPreference
        let activeDispatch: MessageDispatchMode = isRunning ? sendMode.dispatchMode : .startImmediately
        let sendTooltip: String = {
            if isRunning {
                return sendMode == .steer
                    ? L("Steer active turn (switchable next to button)", "插队引导当前回复（可在旁边切换排队）")
                    : L("Queue after current turn (switchable next to button)", "加入排队等待当前轮完成（可在旁边切换插队）")
            }
            return L("Send message", "发送")
        }()

        HStack(spacing: 5) {
            if isRunning {
                Button {
                    if let id = thread?.id {
                        viewModel.onInterruptRun?(id)
                    }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.destructive, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Stop active turn", "停止当前轮次"))
            }

            if !isLockedReadOnlyThread && !blocksActiveTurnSend(isRunning: isRunning) {
                GlassTextSegmentedPicker(
                    options: [
                        (ActiveTurnSendPreference.steer, L("Steer", "插队")),
                        (ActiveTurnSendPreference.queue, L("Queue", "排队")),
                    ],
                    selection: Binding(
                        get: { viewModel.activeTurnSendPreference },
                        set: { next in
                            if viewModel.activeTurnSendPreference != next {
                                viewModel.activeTurnSendPreference = next
                                viewModel.onChangeActiveTurnSendPreference?(next)
                            }
                        }
                    ),
                    equalWidth: false,
                    fontSize: 9.5,
                    horizontalPadding: 6,
                    verticalPadding: 3,
                    helps: [
                        .steer: L("Steer: inject directly into the active turn", "插队：将新消息直接注入当前运行中的轮次"),
                        .queue: L("Queue: wait above composer until active turn finishes", "排队：先叠放在输入框上方，等当前轮次结束后发送"),
                    ]
                )
            }

            Button {
                dispatchComposerMessage(mode: activeDispatch)
            } label: {
                Image(systemName: isRunning && sendMode == .queue ? "text.append" : "paperplane.fill")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(canSend ? Color.difAccent : Color.difText3)
                    .frame(width: UI.s(26), height: UI.s(24))
                    .liquidGlassControl(canSend ? .accent : .neutral, in: Capsule(), interactive: canSend)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.55)
            .scaleEffect(sendButtonPulse ? 0.90 : 1.0)
            .animation(.almaEaseOut(duration: 0.16), value: sendButtonPulse)
            .difHelp(sendTooltip)
        }
    }

    // MARK: Context Usage % Meter (Item 13)

    private var resolvedContextUsage: (used: Int, limit: Int, fraction: Double)? {
        if let exact = thread?.latestContextUsage {
            return exact
        }
        guard let turns = thread?.turns,
              let fallbackLimit = activeDescriptor?.contextWindow,
              fallbackLimit > 0 else {
            return nil
        }
        for turn in turns.reversed() {
            if let used = turn.trace?.effectiveUsedContextTokens {
                let fraction = min(1.0, max(0.0, Double(used) / Double(fallbackLimit)))
                return (used: used, limit: fallbackLimit, fraction: fraction)
            }
        }
        return nil
    }

    private var contextMeterIconButton: some View {
        let usage = resolvedContextUsage
        let usedFraction = usage.map { max(0.0, min(1.0, $0.fraction)) }
        let ringColor: Color = {
            guard let usedFraction else { return Color.difText3.opacity(0.35) }
            if usedFraction >= 0.85 { return .difRemoved }
            if usedFraction >= 0.65 { return .orange }
            return .difAdded
        }()
        let trackColor: Color = {
            guard let usedFraction else { return Color.difText3.opacity(0.32) }
            return usedFraction >= 1.0 ? Color.difRemoved.opacity(0.42) : Color.difHairline
        }()
        let compactPercentText: String = {
            guard let usedFraction else { return "--%" }
            let pct = usedFraction * 100
            if pct > 0 && pct < 1 {
                return "<1%"
            }
            return "\(Int(pct.rounded()))%"
        }()
        let helpText: String = {
            if let usage, let usedFraction {
                let usedPct = String(format: "%.1f%%", usedFraction * 100)
                let usedTokens = formatTokenCount(usage.used)
                let limitLabel = formatTokenCount(usage.limit)
                return L(
                    "Context used: \(usedPct) (\(usedTokens) of \(limitLabel))",
                    "已用上下文 \(usedPct)（\(usedTokens) / 共 \(limitLabel)）"
                )
            }
            return L(
                "Context usage (waiting for first turn usage)",
                "上下文用量（等待首轮用量数据）"
            )
        }()

        return Button {
            showContextPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(trackColor, lineWidth: 2)
                    if let usedFraction, usedFraction > 0 {
                        Circle()
                            .trim(from: 0, to: CGFloat(usedFraction))
                            .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                .frame(width: 11, height: 11)

                Text(compactPercentText)
                    .font(.code(9.5, weight: .semibold))
                    .foregroundStyle(usedFraction == nil ? Color.difText3 : Color.difText2)
            }
            .padding(.horizontal, 6.5)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .difHelp(helpText)
        .popover(isPresented: $showContextPopover, arrowEdge: .top) {
            contextUsagePopover(
                usage: usage,
                usedFraction: usedFraction,
                ringColor: usedFraction == nil ? Color.difText3 : ringColor
            )
        }
    }

    private func contextUsagePopover(
        usage: (used: Int, limit: Int, fraction: Double)?,
        usedFraction: Double?,
        ringColor: Color
    ) -> some View {
        let sel = effectiveModelSelection
        let modelLabel = viewModel.displayTitle(for: sel)
        let personaLabel = viewModel.activePersona?.name ?? L("Default (SOUL)", "默认人设")

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .stroke(Color.difHairline, lineWidth: 2.2)
                    if let usedFraction, usedFraction > 0 {
                        Circle()
                            .trim(from: 0, to: CGFloat(usedFraction))
                            .stroke(ringColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                .frame(width: 14, height: 14)

                Text(L("Context Window", "上下文窗口"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)

                Spacer()

                if let usedFraction {
                    Text(L("\(String(format: "%.1f%%", usedFraction * 100)) used",
                           "已用 \(String(format: "%.1f%%", usedFraction * 100))"))
                        .font(.code(10.5, weight: .semibold))
                        .foregroundStyle(ringColor)
                }
            }

            if let usage, let usedFraction {
                let remainingFraction = max(0.0, min(1.0, 1.0 - usedFraction))
                let remainingTokens = max(0, usage.limit - usage.used)

                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { barGeo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.difHairline)
                            Capsule()
                                .fill(ringColor)
                                .frame(width: max(0, barGeo.size.width * CGFloat(usedFraction)))
                        }
                    }
                    .frame(height: 6)

                    HStack {
                        Text(L("Used \(String(format: "%.1f%%", usedFraction * 100))",
                               "已用 \(String(format: "%.1f%%", usedFraction * 100))"))
                            .font(.code(10, weight: .medium))
                            .foregroundStyle(Color.difText2)
                        Spacer()
                        Text(L("Remaining \(String(format: "%.1f%%", remainingFraction * 100))",
                               "剩余 \(String(format: "%.1f%%", remainingFraction * 100))"))
                            .font(.code(10, weight: .medium))
                            .foregroundStyle(Color.difText3)
                    }
                }

                HStack(spacing: 8) {
                    contextMetricColumn(
                        title: L("Used", "已用"),
                        value: formatTokenCount(usage.used),
                        valueColor: ringColor
                    )
                    contextMetricColumn(
                        title: L("Remaining", "剩余"),
                        value: formatTokenCount(remainingTokens),
                        valueColor: Color.difText
                    )
                    contextMetricColumn(
                        title: L("Limit", "上限"),
                        value: formatTokenCount(usage.limit),
                        valueColor: Color.difText2
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Waiting for first turn usage", "等待首轮用量数据"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Text(L("Send a message to inspect live remaining tokens, used context, and window limit.",
                           "发送首条消息后，将在此显示实时剩余 Token、已用上下文与窗口上限。"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(L("Model", "模型"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                    Text(modelLabel)
                        .font(.code(10.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Text(L("Persona", "人设"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                    Text(personaLabel)
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(12)
        .frame(width: 270)
    }

    private func contextMetricColumn(title: String, value: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.ui(size: 9.5))
                .foregroundStyle(Color.difText3)
            Text(value)
                .font(.code(11.5, weight: .semibold))
                .foregroundStyle(valueColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 10_000 {
            return "\(Int((Double(count) / 1_000).rounded()))k"
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000)
        }
        return "\(count)"
    }

    // MARK: Actions

    private var resolvedMaxBubbleWidth: CGFloat {
        let safeContainer = containerWidth.flatMap { $0 > 1 ? $0 : nil }
        let modeMax = viewModel.effectiveChatWidthMode.maxContentWidthPoints.map { CGFloat($0) }
        let targetWidth: CGFloat? = {
            if let safeContainer {
                return modeMax.map { min(safeContainer, $0) } ?? safeContainer
            }
            return modeMax
        }()
        let insets = viewModel.effectiveChatWidthMode.resolvedHorizontalInsets(
            for: Double(targetWidth ?? safeContainer ?? 1000)
        )
        let rawMarkdownWidth = max(120, (targetWidth ?? 1000) - CGFloat(insets.leading) - CGFloat(insets.trailing))
        let markdownWidth = (rawMarkdownWidth * 2).rounded() / 2
        let scaledLimit = isFlatAlmaMode ? (markdownWidth * 0.80) : (markdownWidth - 36)
        return min(640, max(120, scaledLimit))
    }

    private func dispatchComposerMessage(mode: MessageDispatchMode) {
        let message = viewModel.draftText
        let attachments = viewModel.pendingAttachments
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            return
        }

        let sideParsed = AgentComposerTriggerParser.parseSideChatCommand(message)
        if sideParsed.matched {
            guard let parentThread = thread, !parentThread.origin.isChildThread else {
                viewModel.showStandaloneToast(L(
                    "Send a first message in the main thread before opening a side chat with /side",
                    "请先在主对话发送首条消息，再使用 /side 发起旁聊"
                ))
                return
            }
            withAnimation(.almaEaseOut(duration: 0.18)) {
                viewModel.draftText = ""
                viewModel.pendingAttachments = []
                viewModel.composerUndoResetToken += 1
            }
            viewModel.clearUnsentInput(for: parentThread.id)
            viewModel.flushDraftPersistence()
            viewModel.onSubmitSideChatCommand?(parentThread.id, sideParsed.body, attachments)
            return
        }

        var effectiveMode = mode
        if thread?.isRunning == true,
           mode == .steerActive,
           effectiveModelSelection.provider == .codex,
           attachments.contains(where: { $0.kind == .image }) {
            effectiveMode = .queueAfterActive
            viewModel.showStandaloneToast(
                L(
                    "Codex steering does not support images; queued this message for after the active turn.",
                    "Codex 插队不支持图片，已自动将本条消息加入排队队列。"
                ),
                duration: 3.5
            )
        }

        let isQueueing = (thread?.isRunning == true && effectiveMode == .queueAfterActive)
        if !isQueueing {
            sendFlightCoordinator?.beginOutgoingFlight(
                text: message,
                attachments: attachments,
                maxBubbleWidth: resolvedMaxBubbleWidth
            )
        }
        sendButtonPulse = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            sendButtonPulse = false
        }
        let targetThreadID = thread?.id ?? viewModel.activeDraftID ?? UUID()
        viewModel.isSendingCurrentComposer = true
        if !isQueueing {
            viewModel.lastDispatchedSendAt = CACurrentMediaTime()
        }
        if thread != nil {
            viewModel.clearUnsentInput(for: targetThreadID)
        }
        viewModel.onSendMessage?(targetThreadID, message, attachments, effectiveMode)
        if !isQueueing {
            sendFlightCoordinator?.bindOptimisticTurnID(viewModel.consumeLastOptimisticBubbleTurnID())
        }
        var resetTx = Transaction(animation: nil)
        resetTx.disablesAnimations = true
        withTransaction(resetTx) {
            viewModel.draftText = ""
            viewModel.pendingAttachments = []
            viewModel.composerUndoResetToken += 1
        }
        viewModel.isSendingCurrentComposer = false
        viewModel.flushDraftPersistence()
    }

    @ViewBuilder
    private var codexSteerImageNoticeBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.orange)
            Text(L(
                "Codex steering cannot include images. Switch to Queue to send them after this turn.",
                "Codex 插队模式暂不支持发送图片，请切换为「排队」并在本轮结束后发送。"
            ))
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText2)
            .lineLimit(2)

            Spacer(minLength: 4)

            Button {
                viewModel.activeTurnSendPreference = .queue
                viewModel.onChangeActiveTurnSendPreference?(.queue)
            } label: {
                Text(L("Switch to Queue", "切换为排队"))
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
    }

    private func applyModelSelection(_ selection: ModelSelection) {
        viewModel.selectedModelSelection = selection
        if thread == nil {
            viewModel.syncActiveDraftContent()
        }
        viewModel.onUpdateModelSelection?(thread?.id, selection)
    }

    private func mergedModels(
        for instance: ProviderInstanceConfig,
        baseModels: [ProviderModelDescriptor]
    ) -> [ProviderModelDescriptor] {
        let disabledSet = Set(instance.disabledModelIDs)
        var result = baseModels.filter { !disabledSet.contains($0.id) }
        var existingIDs = Set(result.map(\.id))
        for rawCustom in instance.customModelIDs {
            let trimmed = rawCustom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !disabledSet.contains(trimmed),
                  existingIDs.insert(trimmed).inserted else { continue }
            result.append(ProviderModelDescriptor(
                id: trimmed,
                name: trimmed,
                provider: instance.kind,
                supportedReasoningEfforts: []
            ))
        }
        return AgentModelDisplayHelpers.baseModels(from: result, selectedModelID: nil)
    }

    private func runtimeModeLabel(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled: return L("No Tools", "禁用工具")
        case .readOnly: return L("Read Only", "只读")
        case .approvalRequired: return L("Ask Approvals", "需审批")
        case .autoAcceptEdits: return L("Auto-Edit", "自动编辑")
        case .fullAccess: return L("Full Access", "完全访问")
        }
    }

    private func compactRuntimeModeLabel(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled: return L("Off", "禁用")
        case .readOnly: return L("Read", "只读")
        case .approvalRequired: return L("Ask", "审批")
        case .autoAcceptEdits: return L("Auto", "自动")
        case .fullAccess: return L("Full", "全权")
        }
    }

    private func runtimeModeSymbol(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled: return "nosign"
        case .readOnly: return "eye"
        case .approvalRequired: return "hand.raised"
        case .autoAcceptEdits: return "pencil.and.outline"
        case .fullAccess: return "shield.lefthalf.filled"
        }
    }
}

/// Floating translucent Liquid Glass question overlay hovered above the composer without pushing timeline layout.
struct AgentFloatingQuestionOverlay: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    let containerSize: CGSize
    let composerDockHeight: CGFloat

    @State private var intrinsicCardHeight: CGFloat = 0

    nonisolated static func latestPendingInteractiveQuestion(
        in thread: AgentThreadRecord?
    ) -> (requestID: String, title: String, detail: String?, questions: [UserInputQuestion])? {
        thread?.activePendingInteractiveQuestion
    }

    nonisolated static func resolvedLayout(
        containerHeight: CGFloat,
        composerDockHeight: CGFloat,
        intrinsicCardHeight: CGFloat
    ) -> (maxHeight: CGFloat, needsScroll: Bool, bottomPadding: CGFloat) {
        let safeContainer = max(200, containerHeight)
        let maxHeight = max(140, floor(safeContainer * 0.80))
        let needsScroll = intrinsicCardHeight > maxHeight + 0.5
        let effectiveCardHeight = intrinsicCardHeight > 0 ? min(intrinsicCardHeight, maxHeight) : maxHeight
        let preferredBottom = max(12, composerDockHeight + 10)
        let maxSafeBottom = max(8, safeContainer - effectiveCardHeight - 14)
        let bottomPadding = min(preferredBottom, maxSafeBottom)
        return (maxHeight: maxHeight, needsScroll: needsScroll, bottomPadding: bottomPadding)
    }

    var body: some View {
        if let thread,
           let pending = Self.latestPendingInteractiveQuestion(in: thread) {
            let layout = Self.resolvedLayout(
                containerHeight: containerSize.height,
                composerDockHeight: composerDockHeight,
                intrinsicCardHeight: intrinsicCardHeight
            )
            let maxCardWidth: CGFloat = {
                let modeMax = viewModel.effectiveChatWidthMode.maxContentWidthPoints.map { CGFloat($0) } ?? 740
                return min(modeMax, max(280, containerSize.width - 28))
            }()
            let cardBody = AlmaRuntimeRequestCard(
                requestID: pending.requestID,
                title: pending.title,
                detail: pending.detail,
                questions: pending.questions,
                resolution: nil,
                repoRootPath: thread.worktreePath ?? thread.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot,
                isFloatingOverlay: true,
                initialDraft: thread.questionDraftsByRequestID[pending.requestID],
                onDraftChange: { draft in
                    viewModel.onUpdateQuestionDraft?(thread.id, pending.requestID, draft)
                },
                onResolve: { resolution in
                    viewModel.onResolveRuntimeRequest?(thread.id, pending.requestID, resolution)
                }
            )
            .id("\(thread.id.uuidString)-\(pending.requestID)")
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                if abs(newHeight - intrinsicCardHeight) > 0.5 {
                    intrinsicCardHeight = newHeight
                }
            }

            Group {
                if layout.needsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        cardBody
                    }
                    .frame(height: layout.maxHeight)
                } else {
                    cardBody
                }
            }
            .frame(maxWidth: maxCardWidth)
            .padding(.horizontal, 14)
            .padding(.bottom, layout.bottomPadding)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.almaEaseOut(duration: 0.20), value: pending.requestID)
        }
    }
}

// MARK: - Floating Liquid Glass Side Chat & Corner Orb (Item 10)

/// Visual activity state displayed by the floating Side Chat orb and header indicator.
enum AgentSideChatOrbStatus: Equatable, Sendable {
    case working
    case waitingInput(AgentThreadPendingInputKind)
    case completed
    case failed
    case idle

    nonisolated static func resolve(for thread: AgentThreadRecord) -> AgentSideChatOrbStatus {
        if let pending = thread.pendingInputKind {
            return .waitingInput(pending)
        }
        if thread.isRunning || (thread.turns.last?.status.isActive ?? false) {
            return .working
        }
        guard let lastTurn = thread.turns.last else {
            return .idle
        }
        switch lastTurn.status {
        case .completed:
            return .completed
        case .failed:
            return .failed
        case .running, .waitingApproval:
            return .working
        case .cancelled:
            return .idle
        }
    }
}

/// Geometry helper keeping the draggable Side Chat floating window and corner orb inside viewport bounds.
enum AgentSideChatFloatingLayout {
    static let orbSize: CGSize = CGSize(width: 48, height: 48)
    static let edgeMargin: CGFloat = 14

    nonisolated static func floatingPanelSize(for containerSize: CGSize) -> CGSize {
        let safeW = max(240, containerSize.width - edgeMargin * 2)
        let safeH = max(260, containerSize.height - edgeMargin * 2)
        let width = min(400, max(280, min(safeW, containerSize.width * 0.42)))
        let height = min(540, max(300, min(safeH, containerSize.height * 0.66)))
        return CGSize(width: min(width, safeW), height: min(height, safeH))
    }

    nonisolated static func defaultPanelOrigin(for panelSize: CGSize, in containerSize: CGSize) -> CGPoint {
        let raw = CGPoint(
            x: containerSize.width - panelSize.width - 18,
            y: max(18, containerSize.height - panelSize.height - 92)
        )
        return clampedOrigin(raw, itemSize: panelSize, in: containerSize)
    }

    nonisolated static func defaultOrbOrigin(in containerSize: CGSize) -> CGPoint {
        let raw = CGPoint(
            x: containerSize.width - orbSize.width - 18,
            y: containerSize.height - orbSize.height - 96
        )
        return clampedOrigin(raw, itemSize: orbSize, in: containerSize)
    }

    nonisolated static func clampedOrigin(
        _ origin: CGPoint,
        itemSize: CGSize,
        in containerSize: CGSize,
        margin: CGFloat = edgeMargin
    ) -> CGPoint {
        let maxX = max(margin, containerSize.width - itemSize.width - margin)
        let maxY = max(margin, containerSize.height - itemSize.height - margin)
        return CGPoint(
            x: min(maxX, max(margin, origin.x)),
            y: min(maxY, max(margin, origin.y))
        )
    }
}

/// Isolates observation of `viewModel.activeSideChatThread` so side-chat streaming deltas
/// only re-evaluate the floating overlay host rather than the parent workspace window.
struct AgentSideChatOverlayHost: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let containerSize: CGSize

    var body: some View {
        if let sideThread = viewModel.activeSideChatThread {
            AgentFloatingSideChatOverlay(
                viewModel: viewModel,
                sideThread: sideThread,
                containerSize: containerSize
            )
        }
    }
}

/// Draggable Liquid Glass overlay hosting either the expanded Side Chat floating panel or a corner status orb.
struct AgentFloatingSideChatOverlay: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let sideThread: AgentThreadRecord
    let containerSize: CGSize

    @State private var hasUnseenCompletion = false
    @State private var customPanelOrigin: CGPoint?
    @State private var panelDragTranslation: CGSize = .zero
    @State private var customOrbOrigin: CGPoint?
    @State private var orbDragTranslation: CGSize = .zero

    private var orbStatus: AgentSideChatOrbStatus {
        AgentSideChatOrbStatus.resolve(for: sideThread)
    }

    var body: some View {
        let safeContainer = CGSize(
            width: max(320, containerSize.width),
            height: max(320, containerSize.height)
        )

        ZStack(alignment: .topLeading) {
            if viewModel.isSideChatMinimizedToOrb {
                let orbSize = AgentSideChatFloatingLayout.orbSize
                let baseOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                    customOrbOrigin ?? AgentSideChatFloatingLayout.defaultOrbOrigin(in: safeContainer),
                    itemSize: orbSize,
                    in: safeContainer
                )
                let liveOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                    CGPoint(
                        x: baseOrigin.x + orbDragTranslation.width,
                        y: baseOrigin.y + orbDragTranslation.height
                    ),
                    itemSize: orbSize,
                    in: safeContainer
                )

                AgentSideChatFloatingOrb(
                    sideThread: sideThread,
                    status: orbStatus,
                    hasUnseenCompletion: hasUnseenCompletion,
                    onExpand: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            hasUnseenCompletion = false
                            viewModel.isSideChatMinimizedToOrb = false
                        }
                        viewModel.onMarkThreadRead?(sideThread.id)
                    }
                )
                .frame(width: orbSize.width, height: orbSize.height)
                .position(
                    x: liveOrigin.x + orbSize.width / 2,
                    y: liveOrigin.y + orbSize.height / 2
                )
                .gesture(
                    DragGesture(minimumDistance: 3, coordinateSpace: .global)
                        .onChanged { value in
                            orbDragTranslation = value.translation
                        }
                        .onEnded { value in
                            let current = customOrbOrigin ?? AgentSideChatFloatingLayout.defaultOrbOrigin(in: safeContainer)
                            customOrbOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                                CGPoint(
                                    x: current.x + value.translation.width,
                                    y: current.y + value.translation.height
                                ),
                                itemSize: orbSize,
                                in: safeContainer
                            )
                            orbDragTranslation = .zero
                        }
                )
                .transition(.scale(scale: 0.65).combined(with: .opacity))
            } else {
                let panelSize = AgentSideChatFloatingLayout.floatingPanelSize(for: safeContainer)
                let baseOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                    customPanelOrigin ?? AgentSideChatFloatingLayout.defaultPanelOrigin(for: panelSize, in: safeContainer),
                    itemSize: panelSize,
                    in: safeContainer
                )
                let liveOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                    CGPoint(
                        x: baseOrigin.x + panelDragTranslation.width,
                        y: baseOrigin.y + panelDragTranslation.height
                    ),
                    itemSize: panelSize,
                    in: safeContainer
                )

                AgentSideChatDrawer(
                    viewModel: viewModel,
                    sideThread: sideThread,
                    status: orbStatus,
                    onMinimizeToOrb: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            viewModel.isSideChatMinimizedToOrb = true
                        }
                    },
                    onDragChanged: { translation in
                        panelDragTranslation = translation
                    },
                    onDragEnded: { translation in
                        let current = customPanelOrigin ?? AgentSideChatFloatingLayout.defaultPanelOrigin(for: panelSize, in: safeContainer)
                        customPanelOrigin = AgentSideChatFloatingLayout.clampedOrigin(
                            CGPoint(
                                x: current.x + translation.width,
                                y: current.y + translation.height
                            ),
                            itemSize: panelSize,
                            in: safeContainer
                        )
                        panelDragTranslation = .zero
                    }
                )
                .frame(width: panelSize.width, height: panelSize.height)
                .position(
                    x: liveOrigin.x + panelSize.width / 2,
                    y: liveOrigin.y + panelSize.height / 2
                )
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: sideThread.id) { _, _ in
            hasUnseenCompletion = false
            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                viewModel.isSideChatMinimizedToOrb = false
            }
        }
        .onChange(of: orbStatus) { oldStatus, newStatus in
            if oldStatus == .working && (newStatus == .completed || newStatus == .failed) && viewModel.isSideChatMinimizedToOrb {
                hasUnseenCompletion = true
            }
        }
    }
}

/// Translucent Liquid Glass corner orb displaying live Side Chat activity state (`working` / `completed` / `failed` / `idle`).
private struct AgentSideChatFloatingOrb: View {
    @Environment(\.colorScheme) private var colorScheme
    let sideThread: AgentThreadRecord
    let status: AgentSideChatOrbStatus
    let hasUnseenCompletion: Bool
    let onExpand: () -> Void

    @State private var isHovered = false
    private var dark: Bool { colorScheme == .dark }

    private var statusAccent: Color {
        switch status {
        case .working: return Color.difAccent
        case .waitingInput: return Color.orange
        case .completed: return Color.difAdded
        case .failed: return Color.difRemoved
        case .idle: return Color.difAccent.opacity(0.85)
        }
    }

    private var statusTint: Color {
        switch status {
        case .working:
            return Color.difAccent.opacity(dark ? 0.24 : 0.16)
        case .waitingInput:
            return Color.orange.opacity(dark ? 0.26 : 0.18)
        case .completed:
            return Color.difAdded.opacity(dark ? 0.22 : 0.15)
        case .failed:
            return Color.difRemoved.opacity(dark ? 0.22 : 0.16)
        case .idle:
            return dark ? Color.white.opacity(0.08) : Color.white.opacity(0.45)
        }
    }

    private var tooltipText: String {
        let excerpt = (sideThread.sideChatSourceQuote ?? sideThread.title)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stateLabel: String
        switch status {
        case .working: stateLabel = L("Working…", "处理中…")
        case .waitingInput(let kind):
            stateLabel = kind == .question ? L("Needs Answer", "等待回答") : L("Needs Approval", "等待确认")
        case .completed: stateLabel = L("Completed", "已完成")
        case .failed: stateLabel = L("Failed", "失败")
        case .idle: stateLabel = L("Ready", "待命")
        }
        return L(
            "Side Chat (\(stateLabel)) · \(excerpt) — Click to expand, drag to move",
            "旁聊（\(stateLabel)）· \(excerpt) — 点击展开，拖拽可移动到任意位置"
        )
    }

    var body: some View {
        Button {
            onExpand()
        } label: {
            ZStack {
                if status == .working {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let pulsePhase = 0.5 - 0.5 * cos(t * .pi / 1.15)
                        let spinRaw = t.truncatingRemainder(dividingBy: 1.25) / 1.25
                        let spinDeg = (spinRaw < 0 ? spinRaw + 1.0 : spinRaw) * 360.0
                        ZStack {
                            Circle()
                                .stroke(statusAccent.opacity(0.08 + 0.14 * pulsePhase), lineWidth: 5)
                                .scaleEffect(1.0 + 0.18 * pulsePhase)

                            glassSphereBase

                            Circle()
                                .trim(from: 0.04, to: 0.36)
                                .stroke(
                                    AngularGradient(
                                        colors: [statusAccent.opacity(0.15), statusAccent],
                                        center: .center
                                    ),
                                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                                )
                                .padding(3.5)
                                .rotationEffect(.degrees(spinDeg))
                        }
                    }
                } else {
                    glassSphereBase
                }

                Group {
                    switch status {
                    case .working:
                        AlmaWorkingDotGrid(phase: AlmaDotIndicatorPhase.resolve(for: sideThread), size: 16)
                    case .waitingInput(let kind):
                        AlmaPendingInputStatusIcon(kind: kind, size: 15)
                    case .completed:
                        Image(systemName: "checkmark")
                            .font(.ui(size: 15, weight: .bold))
                            .foregroundStyle(Color.difAdded)
                    case .failed:
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.ui(size: 14, weight: .bold))
                            .foregroundStyle(Color.difRemoved)
                    case .idle:
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.ui(size: 14, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                    }
                }

                if hasUnseenCompletion {
                    Circle()
                        .fill(status == .failed ? Color.difRemoved : Color.difAdded)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.85), lineWidth: 1.2)
                        )
                        .offset(x: 16, y: -16)
                }
            }
            .scaleEffect(isHovered ? 1.06 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .difHelp(tooltipText)
    }

    @ViewBuilder
    private var glassSphereBase: some View {
        let rim = LinearGradient(
            colors: [
                Color.white.opacity(dark ? 0.36 : 0.78),
                statusAccent.opacity(status == .idle ? 0.22 : 0.55),
                Color.white.opacity(dark ? 0.10 : 0.25)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        if #available(macOS 26.0, *) {
            Circle()
                .fill(Color.clear)
                .glassEffect(.regular.tint(statusTint).interactive(), in: Circle())
                .overlay(Circle().strokeBorder(rim, lineWidth: 1.1))
                .glassExteriorShadow(
                    in: Circle(),
                    color: statusAccent.opacity(status == .working ? 0.30 : 0.16),
                    radius: 10,
                    y: 4
                )
        } else {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().fill(statusTint))
                .overlay(Circle().strokeBorder(rim, lineWidth: 1.1))
                .shadow(color: Color.black.opacity(dark ? 0.34 : 0.14), radius: 10, y: 4)
        }
    }
}

/// Floating Liquid Glass Side Chat panel matching the main Agent UI with drag-anywhere header, orb minimize, and Bring Back.
struct AgentSideChatDrawer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: AgentWorkspaceViewModel
    let sideThread: AgentThreadRecord
    var status: AgentSideChatOrbStatus = .idle
    var onMinimizeToOrb: (() -> Void)? = nil
    var onDragChanged: ((CGSize) -> Void)? = nil
    var onDragEnded: ((CGSize) -> Void)? = nil

    @State private var sideDraftText = ""
    @State private var sidePendingAttachments: [ChatAttachment] = []
    @State private var sideFocusToken = 0
    @State private var sideUndoResetToken = 0
    @State private var sideComposerFocused = false
    @State private var isSideDropTargeted = false
    @State private var sideEditorHeight: CGFloat = UI.s(34)
    @State private var sideComposerDockHeight: CGFloat = 68
    @State private var sideAttachmentStripHeight: CGFloat = 0
    @State private var sideTaskStepsOverlayHeight: CGFloat = 0
    @State private var sideFlightCoordinator = AgentMessageFlightCoordinator()
    @State private var sideEditingCitation: AssistantCitation? = nil
    @State private var sidePendingImageRefInsertion: AlmaComposerEditor.PendingImageReferenceInsertion? = nil

    private var dark: Bool { colorScheme == .dark }

    private var sideDockInsets: AgentComposerDockInsets {
        AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: sideComposerDockHeight,
            attachmentStripHeight: sideAttachmentStripHeight,
            hasPendingAttachments: !sidePendingAttachments.isEmpty,
            attachmentGap: 6,
            taskStepsOverlayHeight: sideTaskStepsOverlayHeight,
            taskStepsGap: 6
        )
    }

    var body: some View {
        let excerpt = (sideThread.sideChatSourceQuote ?? sideThread.title)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            floatingHeader(excerpt: excerpt)

            Rectangle().fill(Color.difHairline.opacity(0.65)).frame(height: 1)

            ZStack(alignment: .bottom) {
                AgentTimelineScrollView(
                    viewModel: viewModel,
                    thread: sideThread,
                    horizontalPadding: 12,
                    verticalPadding: 10,
                    bottomOverlayInset: sideDockInsets.timelineBottomOverlayInset,
                    emptyTitle: L("Focused Side Chat", "专注旁聊"),
                    emptyDetail: L(
                        "Ask follow-up questions about the quoted excerpt without polluting the main thread context.",
                        "围绕引用片段展开独立追问，不污染主对话上下文，完成后可一键带回。"
                    ),
                    isSideChatTimeline: true,
                    onAskSelectionOverride: { quote in
                        let formatted = AgentTimelineScrollView.formatSelectionQuote(quote)
                        guard !formatted.isEmpty else { return }
                        if sideDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sideDraftText = formatted
                        } else {
                            sideDraftText += "\n\n" + formatted
                        }
                        sideFocusToken += 1
                    },
                    onCiteSelectionOverride: { turnID, snippet, prefix, suffix, comment in
                        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalizedComment = (trimmedComment?.isEmpty == false) ? trimmedComment : nil
                        let citation = AssistantCitation(
                            version: 1,
                            environmentID: "local",
                            threadID: sideThread.id,
                            turnID: turnID,
                            messageID: "turn-\(turnID.uuidString)",
                            text: String(trimmed.prefix(AssistantCitation.maxTextLength)),
                            prefix: prefix,
                            suffix: suffix,
                            comment: normalizedComment,
                            sourceOrigin: .sideChat
                        )
                        let token = citation.encodeMarkdownLink()
                        if sideDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sideDraftText = token + " "
                        } else {
                            let sep = sideDraftText.hasSuffix("\n") || sideDraftText.hasSuffix(" ") ? "" : " "
                            sideDraftText += sep + token + " "
                        }
                        sideFocusToken += 1
                    }
                )

                VStack(alignment: .leading, spacing: 6) {
                    if !sidePendingAttachments.isEmpty {
                        AgentComposerAttachmentStrip(
                            attachments: sidePendingAttachments,
                            compact: true,
                            onPreviewImage: { images, selectedID in
                                viewModel.presentImagePreview(images, selectedID: selectedID)
                            },
                            onInsertReference: { attachment in
                                let nextToken = (sidePendingImageRefInsertion?.token ?? 0) + 1
                                sidePendingImageRefInsertion = AlmaComposerEditor.PendingImageReferenceInsertion(
                                    token: nextToken,
                                    attachment: attachment
                                )
                            },
                            onRemove: { id in
                                sidePendingAttachments.removeAll { $0.id == id }
                                sideDraftText = ImageReferenceCodec.removingReferences(
                                    for: [id],
                                    from: sideDraftText
                                )
                            }
                        )
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            if abs(newHeight - sideAttachmentStripHeight) > 0.5 {
                                sideAttachmentStripHeight = newHeight
                            }
                        }
                        .onDisappear {
                            sideAttachmentStripHeight = 0
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    sideComposerBar
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            let dock = newHeight + 9
                            if abs(dock - sideComposerDockHeight) > 0.5 {
                                sideComposerDockHeight = dock
                            }
                        }
                }
                .animation(.almaEaseOut(duration: 0.20), value: sidePendingAttachments.isEmpty)
                .onChange(of: sidePendingAttachments.isEmpty) { _, isEmpty in
                    if isEmpty {
                        sideAttachmentStripHeight = 0
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .onDrop(of: [.fileURL, .image, .png, .tiff], isTargeted: $isSideDropTargeted) { providers in
                    AgentAttachmentImageStore.loadDroppedAttachments(from: providers) { dropped in
                        sidePendingAttachments.append(contentsOf: dropped)
                        viewModel.warnIfCodexSteeringWithImages(dropped, isSideChat: true, sideChatThread: sideThread)
                    }
                }

                AgentMessageFlightOverlay(coordinator: sideFlightCoordinator)
                    .zIndex(30)
            }
            .coordinateSpace(name: AgentMessageFlightSpace.name)
            .environment(\.agentMessageFlightCoordinator, sideFlightCoordinator)
        }
        .overlay(alignment: .bottom) {
            AgentTaskStepsOverlay(
                threadID: sideThread.id,
                turnID: sideThread.turns.last?.id,
                steps: sideThread.currentTurnTaskSteps,
                isTurnActive: sideThread.turns.last?.status.isActive ?? sideThread.isRunning,
                containerWidth: 0,
                containerHeight: 360,
                chatWidthMode: .narrow,
                composerDockHeight: sideDockInsets.taskStepsDockHeight,
                horizontalInsetsOverride: (11, 11),
                useMaxContentWidth: false,
                isCompact: true,
                onHeightChange: { newHeight in
                    if abs(newHeight - sideTaskStepsOverlayHeight) > 0.5 {
                        sideTaskStepsOverlayHeight = newHeight
                    }
                }
            )
        }
        .composerLiquidGlassPanel(role: .composer, cornerRadius: 18)
        .onChange(of: sideThread.id) { _, _ in
            sideDraftText = ""
            sidePendingAttachments = []
            sideUndoResetToken += 1
        }
    }

    private func floatingHeader(excerpt: String) -> some View {
        VStack(spacing: 4) {
            Capsule()
                .fill(Color.difText3.opacity(0.45))
                .frame(width: 30, height: 3)
                .padding(.top, 5)

            HStack(spacing: 6) {
                Group {
                    switch status {
                    case .working:
                        AlmaWorkingDotGrid(phase: AlmaDotIndicatorPhase.resolve(for: sideThread))
                    case .waitingInput(let kind):
                        AlmaPendingInputStatusIcon(kind: kind, size: 11)
                    case .completed:
                        Image(systemName: "checkmark.circle.fill")
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                    case .failed:
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difRemoved)
                    case .idle:
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                    }
                }
                .frame(width: 14, height: 14)

                Text(L("Side Chat · \(excerpt)", "旁聊 · \(excerpt)"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .difHelp(sideThread.sideChatSourceQuote ?? sideThread.title)

                Spacer(minLength: 4)

                Button {
                    viewModel.onBringBackSideChat?(sideThread.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.left.circle.fill")
                            .font(.ui(size: 10))
                        Text(L("Bring Back", "带回主对话"))
                            .font(.ui(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!sideThread.hasPersistedTurns || sideThread.isRunning)
                .opacity((!sideThread.hasPersistedTurns || sideThread.isRunning) ? 0.5 : 1)
                .difHelp(L("Add this side chat as a structured reference chip in the main thread", "将此旁聊作为结构化引用芯片带回主对话"))

                if let onMinimizeToOrb {
                    Button {
                        onMinimizeToOrb()
                    } label: {
                        Image(systemName: "minus")
                            .font(.ui(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.difText2)
                            .frame(width: UI.s(21), height: UI.s(21))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Minimize to floating glass orb", "缩小为角落透明玻璃小球"))
                }

                Button {
                    viewModel.closeSideChat()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(21), height: UI.s(21))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Close Side Chat", "关闭旁聊"))
            }
            .padding(.horizontal, 11)
            .padding(.bottom, 7)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { value in
                    onDragChanged?(value.translation)
                }
                .onEnded { value in
                    onDragEnded?(value.translation)
                }
        )
    }

    private var sideComposerBar: some View {
        let trimmed = sideDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRunning = sideThread.isRunning
        let canSend = !trimmed.isEmpty || !sidePendingAttachments.isEmpty

        return HStack(alignment: .bottom, spacing: 7) {
            AlmaComposerEditor(
                text: $sideDraftText,
                attachments: $sidePendingAttachments,
                placeholder: L("Ask in side chat…", "在旁聊中追问…"),
                focusToken: sideFocusToken + viewModel.sideChatComposerFocusToken,
                undoResetToken: sideUndoResetToken,
                pendingImageReferenceInsertion: sidePendingImageRefInsertion,
                minHeight: UI.s(34),
                maxHeight: UI.s(96),
                onIdealHeightChange: { newHeight in
                    sideEditorHeight = newHeight
                },
                onSubmit: {
                    guard canSend else { return }
                    sendSideMessage()
                },
                onCancel: {
                    if sideEditingCitation == nil,
                       viewModel.activeImagePreview == nil,
                       viewModel.activeSubagentPreview == nil,
                       viewModel.activeChangedFilesAIOverlay == nil {
                        viewModel.sideChatTimelineFocusToken += 1
                    }
                },
                onFocusChange: { focused in
                    sideComposerFocused = focused
                    viewModel.isSideChatComposerFocused = focused
                    if focused {
                        viewModel.onUserInteraction?()
                    }
                },
                onPasteAttachments: { outcome, textView in
                    let beforeIDs = Set(sidePendingAttachments.map(\.id))
                    let consumed = AlmaComposerAttachmentUndo.applyPasteOutcome(
                        outcome,
                        textView: textView,
                        attachments: $sidePendingAttachments
                    )
                    let newlyAdded = sidePendingAttachments.filter { !beforeIDs.contains($0.id) }
                    viewModel.warnIfCodexSteeringWithImages(newlyAdded, isSideChat: true, sideChatThread: sideThread)
                    return consumed
                },
                onClickCitation: { citation in
                    sideEditingCitation = citation
                },
                onClickThreadReference: { ref in
                    if let tid = ref.threadID {
                        viewModel.openReferencedSideChat(tid)
                    }
                },
                onClickSessionReference: { reference in
                    viewModel.openReferencedSession(reference)
                },
                onClickImageReference: { ref in
                    let images = sidePendingAttachments.filter { $0.kind == .image }
                    guard !images.isEmpty else { return }
                    viewModel.presentImagePreview(images, selectedID: ref.attachmentID)
                }
            )
            .popover(item: $sideEditingCitation, arrowEdge: .top) { citation in
                AlmaComposerCitationCommentSheet(
                    citation: citation,
                    onSaveComment: { newComment in
                        sideDraftText = AgentWorkspaceViewModel.updatingCitation(
                            citation,
                            newComment: newComment,
                            in: sideDraftText
                        )
                        sideEditingCitation = nil
                        sideFocusToken += 1
                    },
                    onRemove: {
                        sideDraftText = AgentWorkspaceViewModel.removingCitation(
                            citation,
                            from: sideDraftText
                        )
                        sideEditingCitation = nil
                        sideFocusToken += 1
                    },
                    onJumpToSource: {
                        sideEditingCitation = nil
                        viewModel.navigateToCitation(citation)
                    },
                    onDismiss: {
                        sideEditingCitation = nil
                        sideFocusToken += 1
                    }
                )
            }
            .frame(height: sideEditorHeight)
            .animation(.almaEaseOut(duration: 0.18), value: sideEditorHeight)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .glassRecessed(cornerRadius: 10)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                sideFlightCoordinator.updateComposerEditorGlobalRect(rect)
            }

            if isRunning {
                Button {
                    viewModel.onInterruptRun?(sideThread.id)
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.ui(size: 10))
                        .foregroundStyle(Color.difRemoved)
                        .frame(width: UI.s(28), height: UI.s(28))
                        .liquidGlassControl(.destructive, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Stop side chat turn", "停止旁聊当前输出"))
            } else {
                Button {
                    sendSideMessage()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.ui(size: 10))
                        .foregroundStyle(canSend ? Color.difAccent : Color.difText3)
                        .frame(width: UI.s(28), height: UI.s(28))
                        .liquidGlassControl(canSend ? .accent : .neutral, in: Capsule(), interactive: canSend)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.55)
                .difHelp(L("Send message in side chat", "发送旁聊消息"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .composerLiquidGlassPanel(role: .composer, cornerRadius: 14)
        .almaComposerFlowBorder(
            state: AlmaComposerFlowState.resolve(
                isRunning: isRunning,
                pendingInputKind: sideThread.pendingInputKind,
                isFocused: sideComposerFocused,
                isDropTargeted: isSideDropTargeted
            ),
            cornerRadius: 14
        )
    }

    private func sendSideMessage() {
        let text = sideDraftText
        let attachments = sidePendingAttachments
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        sideFlightCoordinator.beginOutgoingFlight(text: text, attachments: attachments)
        sideDraftText = ""
        sidePendingAttachments = []
        sideUndoResetToken += 1
        viewModel.onSendMessage?(
            sideThread.id,
            text,
            attachments,
            sideThread.isRunning ? .steerActive : .startImmediately
        )
        sideFlightCoordinator.bindOptimisticTurnID(viewModel.consumeLastOptimisticBubbleTurnID())
    }
}

// MARK: - IME-Safe NSTextView Composer

/// Coordinates Undo/Redo for composer image attachments so pasting mixed images + text
/// undoes and redoes as one atomic `⌘Z` / `⇧⌘Z` operation.
@MainActor
enum AlmaComposerAttachmentUndo {
    /// Applies a pasteboard outcome, registering symmetric Undo/Redo actions on `textView.undoManager`,
    /// and returns whether default text insertion should be suppressed.
    @discardableResult
    static func applyPasteOutcome(
        _ outcome: AgentAttachmentImageStore.ClipboardPasteOutcome,
        textView: NSTextView,
        attachments: Binding<[ChatAttachment]>,
        insertInlineReferencesWhenNonEmpty: Bool = true
    ) -> Bool {
        let items = outcome.attachments
        guard !items.isEmpty else { return false }
        let composerTV = textView as? AlmaComposerEditor.TextView
        let existingText = composerTV?.serializedSessionText() ?? textView.string
        let hadExistingText = !existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        appendWithUndo(items, target: textView, undoManager: textView.undoManager, attachments: attachments)
        let allowAutoInsert = insertInlineReferencesWhenNonEmpty && !(composerTV?.suppressAutoInlineImageInsertion ?? false)
        if outcome.shouldConsumePaste, allowAutoInsert, hadExistingText {
            let imageItems = items.filter { $0.kind == .image }
            if !imageItems.isEmpty {
                composerTV?.insertImageReferencesWithUndo(imageItems, allAttachments: attachments.wrappedValue)
            }
        }
        return outcome.shouldConsumePaste
    }

    static func appendWithUndo(
        _ items: [ChatAttachment],
        target: AnyObject,
        undoManager: UndoManager?,
        attachments: Binding<[ChatAttachment]>
    ) {
        guard !items.isEmpty else { return }
        var current = attachments.wrappedValue
        let existingIDs = Set(current.map(\.id))
        let fresh = items.filter { !existingIDs.contains($0.id) }
        guard !fresh.isEmpty else { return }
        current.append(contentsOf: fresh)
        attachments.wrappedValue = current
        registerRemoval(of: fresh, target: target, undoManager: undoManager, attachments: attachments)
    }

    private static func registerRemoval(
        of items: [ChatAttachment],
        target: AnyObject,
        undoManager: UndoManager?,
        attachments: Binding<[ChatAttachment]>
    ) {
        guard let undoManager else { return }
        let ids = Set(items.map(\.id))
        undoManager.registerUndo(withTarget: target) { nextTarget in
            MainActor.assumeIsolated {
                var current = attachments.wrappedValue
                current.removeAll { ids.contains($0.id) }
                attachments.wrappedValue = current
                registerRestore(of: items, target: nextTarget, undoManager: undoManager, attachments: attachments)
            }
        }
    }

    private static func registerRestore(
        of items: [ChatAttachment],
        target: AnyObject,
        undoManager: UndoManager?,
        attachments: Binding<[ChatAttachment]>
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: target) { nextTarget in
            MainActor.assumeIsolated {
                appendWithUndo(items, target: nextTarget, undoManager: undoManager, attachments: attachments)
            }
        }
    }

    static func clearAllWithUndo(
        target: AnyObject,
        undoManager: UndoManager?,
        attachments: Binding<[ChatAttachment]>
    ) {
        let snapshot = attachments.wrappedValue
        guard !snapshot.isEmpty else { return }
        attachments.wrappedValue = []
        registerSnapshotRestore(snapshot, target: target, undoManager: undoManager, attachments: attachments)
    }

    private static func registerSnapshotRestore(
        _ snapshot: [ChatAttachment],
        target: AnyObject,
        undoManager: UndoManager?,
        attachments: Binding<[ChatAttachment]>
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: target) { nextTarget in
            MainActor.assumeIsolated {
                attachments.wrappedValue = snapshot
                undoManager.registerUndo(withTarget: nextTarget) { redoTarget in
                    MainActor.assumeIsolated {
                        clearAllWithUndo(target: redoTarget, undoManager: undoManager, attachments: attachments)
                    }
                }
            }
        }
    }
}

/// Inline attachment cell rendering a pasted `SessionReference` as a special-colored capsule with its session name.
final class SessionReferenceAttachmentCell: NSTextAttachmentCell {
    nonisolated let reference: SessionReference
    nonisolated let fontScale: CGFloat

    init(reference: SessionReference, fontScale: CGFloat) {
        self.reference = reference
        self.fontScale = fontScale
        super.init(textCell: reference.title)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func cellSize() -> NSSize {
        SessionReferencePillRenderer.size(reference: reference, fontScale: fontScale)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: SessionReferencePillRenderer.baselineOffset(fontScale: fontScale))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = InlineComposerPillRenderer.isDarkAppearance(in: controlView)
        SessionReferencePillRenderer.draw(
            in: cellFrame,
            reference: reference,
            fontScale: fontScale,
            isDark: isDark
        )
    }
}

/// Inline `NSTextAttachment` carrying `SessionReference` metadata inside `AlmaComposerEditor`.
final class SessionReferenceTextAttachment: NSTextAttachment {
    let reference: SessionReference

    @MainActor
    init(reference: SessionReference, fontScale: CGFloat) {
        self.reference = reference
        super.init(data: nil, ofType: nil)
        self.attachmentCell = SessionReferenceAttachmentCell(reference: reference, fontScale: fontScale)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Inline attachment cell rendering an `ImageReference` as a blue pill with photo icon and image index (`#1`, `#2`).
final class ImageReferenceAttachmentCell: NSTextAttachmentCell {
    nonisolated let reference: ImageReference
    nonisolated let resolvedIndex: Int?
    nonisolated let fontScale: CGFloat

    init(reference: ImageReference, resolvedIndex: Int?, fontScale: CGFloat) {
        self.reference = reference
        self.resolvedIndex = resolvedIndex
        self.fontScale = fontScale
        super.init(textCell: resolvedIndex.map { "#\($0)" } ?? reference.name)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func cellSize() -> NSSize {
        ImageReferencePillRenderer.size(
            reference: reference,
            resolvedIndex: resolvedIndex,
            fontScale: fontScale
        )
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: ImageReferencePillRenderer.baselineOffset(fontScale: fontScale))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = controlView?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ImageReferencePillRenderer.draw(
            in: cellFrame,
            reference: reference,
            resolvedIndex: resolvedIndex,
            fontScale: fontScale,
            isDark: isDark
        )
    }
}

/// Inline `NSTextAttachment` carrying `ImageReference` metadata inside `AlmaComposerEditor`.
final class ImageReferenceTextAttachment: NSTextAttachment {
    let reference: ImageReference
    let resolvedIndex: Int?

    @MainActor
    init(reference: ImageReference, resolvedIndex: Int?, fontScale: CGFloat) {
        self.reference = reference
        self.resolvedIndex = resolvedIndex
        super.init(data: nil, ofType: nil)
        self.attachmentCell = ImageReferenceAttachmentCell(
            reference: reference,
            resolvedIndex: resolvedIndex,
            fontScale: fontScale
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Multi-line composer matching `AgentFollowUpEditor` so `AppDelegate` responder and `hasMarkedText()` guards work natively.
struct AlmaComposerEditor: NSViewRepresentable {
    struct PendingImageReferenceInsertion: Equatable {
        let token: Int
        let attachment: ChatAttachment
    }

    @Binding var text: String
    var attachments: Binding<[ChatAttachment]> = .constant([])
    var placeholder: String
    var focusToken: Int
    var undoResetToken: Int = 0
    var pendingImageReferenceInsertion: PendingImageReferenceInsertion? = nil
    var minHeight: CGFloat = UI.s(42)
    var maxHeight: CGFloat = UI.s(144)
    var onIdealHeightChange: ((CGFloat) -> Void)? = nil
    var onSubmit: () -> Void
    var onCancel: () -> Void
    var onFocusChange: (Bool) -> Void
    var onPasteAttachments: ((AgentAttachmentImageStore.ClipboardPasteOutcome, NSTextView) -> Bool)? = nil
    var onClickCitation: ((AssistantCitation) -> Void)? = nil
    var onClickThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil
    var onClickSessionReference: ((SessionReference) -> Void)? = nil
    var onClickImageReference: ((ImageReference) -> Void)? = nil
    var onKeyCommand: ((UInt16) -> Bool)? = nil

    final class TextView: UndoIsolatedTextView {
        var placeholder = "" { didSet { needsDisplay = true } }
        var editorFontScale: CGFloat = 1.0
        var minEditorHeight: CGFloat = UI.s(42)
        var maxEditorHeight: CGFloat = UI.s(144)
        var onIdealHeightChange: ((CGFloat) -> Void)?
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
        var onFocusChange: ((Bool) -> Void)?
        var onPasteAttachments: ((AgentAttachmentImageStore.ClipboardPasteOutcome, NSTextView) -> Bool)?
        var attachmentsProvider: (() -> [ChatAttachment])?
        var onClearAttachmentsWithUndo: ((NSTextView) -> Void)?
        var onClickCitation: ((AssistantCitation) -> Void)?
        var onClickThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)?
        var onClickSessionReference: ((SessionReference) -> Void)?
        var onClickImageReference: ((ImageReference) -> Void)?
        var onKeyCommand: ((UInt16) -> Bool)?

        var emptyTextAttachmentsSelected = false
        var suppressAutoInlineImageInsertion = false
        private var pendingPasteTasks: [Task<Void, Never>] = []
        private var lastMeasuredWidth: CGFloat = -1
        private var lastMeasuredText: String?
        private var lastReportedHeight: CGFloat = -1

        func cancelPendingPasteTasks() {
            for task in pendingPasteTasks {
                task.cancel()
            }
            pendingPasteTasks.removeAll()
        }

        func baseTypingAttributes() -> [NSAttributedString.Key: Any] {
            [
                .font: NSFont.ui(size: 12),
                .foregroundColor: Palette.textPrimary,
            ]
        }

        func serializedSessionText(in subrange: NSRange? = nil) -> String {
            guard let storage = textStorage else { return string }
            let targetRange = subrange ?? NSRange(location: 0, length: storage.length)
            guard targetRange.length > 0 else { return "" }
            var output = ""
            let rawNS = storage.string as NSString
            storage.enumerateAttribute(.attachment, in: targetRange, options: []) { value, range, _ in
                if let sessionAtt = value as? SessionReferenceTextAttachment {
                    output.append(SessionReferenceCodec.encodeToken(sessionAtt.reference))
                } else if let imageAtt = value as? ImageReferenceTextAttachment {
                    output.append(ImageReferenceCodec.encodeToken(imageAtt.reference))
                } else if let citationAtt = value as? CitationReferenceTextAttachment {
                    output.append(citationAtt.citation.encodeMarkdownLink())
                } else if let threadAtt = value as? ThreadContextReferenceTextAttachment {
                    let linkTitle = threadAtt.reference.title
                    if let tid = threadAtt.reference.threadID {
                        output.append(AssistantCitationCodec.encodeThreadReferenceLink(threadID: tid, title: linkTitle))
                    } else {
                        output.append("[\(linkTitle)](t3-context://v1/thread/\(threadAtt.reference.contextID))")
                    }
                } else {
                    let chunk = rawNS.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
                    output.append(chunk)
                }
            }
            return output
        }

        func attributedString(fromSerialized serialized: String) -> NSAttributedString {
            let currentAttachments = attachmentsProvider?() ?? []
            let segments = SessionReferenceCodec.parseSegments(from: serialized)
            let attr = NSMutableAttributedString()
            let baseAttrs = baseTypingAttributes()
            for segment in segments {
                switch segment {
                case .text(let chunk):
                    for imageSeg in ImageReferenceCodec.parseSegments(from: chunk) {
                        switch imageSeg {
                        case .text(let subChunk):
                            for inlineSeg in AssistantCitationCodec.parseSegments(from: subChunk) {
                                switch inlineSeg {
                                case .text(let plainChunk):
                                    attr.append(NSAttributedString(string: plainChunk, attributes: baseAttrs))
                                case .citation(let citation):
                                    let att = CitationReferenceTextAttachment(citation: citation, fontScale: editorFontScale)
                                    attr.append(NSAttributedString(attachment: att))
                                case .threadRef(let ref):
                                    let att = ThreadContextReferenceTextAttachment(reference: ref, fontScale: editorFontScale)
                                    attr.append(NSAttributedString(attachment: att))
                                }
                            }
                        case .image(let imgRef):
                            let resolvedIdx = ImageReferenceCodec.displayIndex(
                                for: imgRef.attachmentID,
                                fallbackIndex: imgRef.index,
                                in: currentAttachments
                            )
                            let att = ImageReferenceTextAttachment(
                                reference: imgRef,
                                resolvedIndex: resolvedIdx,
                                fontScale: editorFontScale
                            )
                            attr.append(NSAttributedString(attachment: att))
                        }
                    }
                case .session(let ref):
                    let attachment = SessionReferenceTextAttachment(reference: ref, fontScale: editorFontScale)
                    attr.append(NSAttributedString(attachment: attachment))
                }
            }
            return attr
        }

        func insertImageReferencesWithUndo(_ imageItems: [ChatAttachment], allAttachments: [ChatAttachment]) {
            guard !imageItems.isEmpty else { return }
            let range = selectedRange()
            let baseAttrs = baseTypingAttributes()
            let rawNS = (textStorage?.string ?? "") as NSString
            let insertion = NSMutableAttributedString()

            if range.location > 0, range.location <= rawNS.length {
                let prevScalar = rawNS.character(at: range.location - 1)
                if let scalar = UnicodeScalar(prevScalar), !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    insertion.append(NSAttributedString(string: " ", attributes: baseAttrs))
                }
            }

            for (offset, att) in imageItems.enumerated() {
                if offset > 0 {
                    insertion.append(NSAttributedString(string: " ", attributes: baseAttrs))
                }
                let resolvedIdx = ImageReferenceCodec.displayIndex(for: att.id, in: allAttachments)
                let ref = ImageReference(attachment: att, index: resolvedIdx)
                let textAtt = ImageReferenceTextAttachment(
                    reference: ref,
                    resolvedIndex: resolvedIdx,
                    fontScale: editorFontScale
                )
                insertion.append(NSAttributedString(attachment: textAtt))
            }

            let afterLoc = range.location + range.length
            let needsTrailingSpace: Bool = {
                if afterLoc >= rawNS.length {
                    return true
                }
                let nextScalar = rawNS.character(at: afterLoc)
                if let scalar = UnicodeScalar(nextScalar) {
                    return !CharacterSet.whitespacesAndNewlines.contains(scalar)
                }
                return true
            }()
            if needsTrailingSpace {
                insertion.append(NSAttributedString(string: " ", attributes: baseAttrs))
            }

            insertAttributedWithUndo(insertion)
        }

        @discardableResult
        func refreshImageReferenceIndices(for attachments: [ChatAttachment]) -> Bool {
            guard let storage = textStorage, storage.length > 0 else { return false }
            var updates: [(range: NSRange, newAttachment: ImageReferenceTextAttachment)] = []
            storage.enumerateAttribute(
                .attachment,
                in: NSRange(location: 0, length: storage.length),
                options: []
            ) { value, range, _ in
                guard let imageAtt = value as? ImageReferenceTextAttachment else { return }
                let nextIdx = ImageReferenceCodec.displayIndex(
                    for: imageAtt.reference.attachmentID,
                    fallbackIndex: imageAtt.reference.index,
                    in: attachments
                )
                if imageAtt.resolvedIndex != nextIdx {
                    var updatedRef = imageAtt.reference
                    updatedRef.index = nextIdx
                    let replacement = ImageReferenceTextAttachment(
                        reference: updatedRef,
                        resolvedIndex: nextIdx,
                        fontScale: editorFontScale
                    )
                    updates.append((range: range, newAttachment: replacement))
                }
            }
            guard !updates.isEmpty else { return false }
            storage.beginEditing()
            for item in updates {
                storage.addAttribute(.attachment, value: item.newAttachment, range: item.range)
            }
            storage.endEditing()
            layoutManager?.invalidateLayout(
                forCharacterRange: NSRange(location: 0, length: storage.length),
                actualCharacterRange: nil
            )
            recomputeIdealHeight(force: true)
            needsDisplay = true
            return true
        }

        func setProgrammaticSerializedText(_ newValue: String) {
            emptyTextAttachmentsSelected = false
            guard serializedSessionText() != newValue else { return }
            clearUndoHistory()
            textStorage?.setAttributedString(attributedString(fromSerialized: newValue))
            typingAttributes = baseTypingAttributes()
        }

        private func insertAttributedWithUndo(_ insertion: NSAttributedString) {
            let range = selectedRange()
            guard shouldChangeText(in: range, replacementString: insertion.string) else { return }
            textStorage?.replaceCharacters(in: range, with: insertion)
            let nextLocation = range.location + insertion.length
            setSelectedRange(NSRange(location: nextLocation, length: 0))
            didChangeText()
            typingAttributes = baseTypingAttributes()
        }

        override func layout() {
            super.layout()
            recomputeIdealHeight(force: false)
        }

        func measuredIdealHeight() -> CGFloat? {
            guard bounds.width > 8,
                  let layoutManager,
                  let textContainer else { return nil }
            textContainer.containerSize = NSSize(
                width: max(1, bounds.width - textContainerInset.width * 2),
                height: .greatestFiniteMagnitude
            )
            layoutManager.ensureLayout(for: textContainer)
            let usedHeight = layoutManager.usedRect(for: textContainer).height + textContainerInset.height * 2
            return min(maxEditorHeight, max(minEditorHeight, ceil(usedHeight)))
        }

        func recomputeIdealHeight(force: Bool = false) {
            guard bounds.width > 8 else { return }
            let width = bounds.width
            let currentSerialized = serializedSessionText()
            if !force, abs(width - lastMeasuredWidth) < 0.5, lastMeasuredText == currentSerialized {
                return
            }
            lastMeasuredWidth = width
            lastMeasuredText = currentSerialized
            guard let clamped = measuredIdealHeight() else { return }
            if abs(clamped - lastReportedHeight) > 0.5 {
                lastReportedHeight = clamped
                DispatchQueue.main.async { [weak self] in
                    self?.onIdealHeightChange?(clamped)
                }
            }
        }

        func canPaste(from pasteboard: NSPasteboard) -> Bool {
            guard isEditable else { return false }
            if pasteboard.availableType(from: [
                AgentSnapshotClipboard.sessionReferencePasteboardType,
                AgentSnapshotClipboard.composerTextPasteboardType,
            ]) != nil {
                return true
            }
            if AgentAttachmentImageStore.canExtractAttachments(from: pasteboard) {
                return true
            }
            return pasteboard.canReadObject(forClasses: [NSString.self], options: nil)
                || pasteboard.availableType(from: [.string]) != nil
        }

        func isEntireComposerSelectedForAttachments() -> Bool {
            let attachments = attachmentsProvider?() ?? []
            guard !attachments.isEmpty else { return false }
            let len = textStorage?.length ?? 0
            let sel = selectedRange()
            if len > 0 {
                return sel.location == 0 && sel.length == len
            }
            return emptyTextAttachmentsSelected
        }

        override func selectAll(_ sender: Any?) {
            super.selectAll(sender)
            let len = textStorage?.length ?? 0
            let hasAttachments = !(attachmentsProvider?().isEmpty ?? true)
            emptyTextAttachmentsSelected = (len == 0 && hasAttachments)
        }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(copy(_:)) {
                if isEntireComposerSelectedForAttachments() {
                    return true
                }
            }
            if item.action == #selector(cut(_:)) {
                if isEntireComposerSelectedForAttachments() {
                    return isEditable
                }
            }
            if item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)) {
                if canPaste(from: .general) {
                    return true
                }
            }
            return super.validateUserInterfaceItem(item)
        }

        @discardableResult
        func handleAttachmentOutcome(
            _ outcome: AgentAttachmentImageStore.ClipboardPasteOutcome,
            fallbackTextPaste: (() -> Void)? = nil
        ) -> Bool {
            guard !outcome.attachments.isEmpty else {
                fallbackTextPaste?()
                return false
            }
            breakUndoCoalescing()
            let manager = undoManager
            manager?.beginUndoGrouping()
            let consumed = onPasteAttachments?(outcome, self) ?? outcome.shouldConsumePaste
            if !consumed {
                fallbackTextPaste?()
            }
            manager?.endUndoGrouping()
            return true
        }

        private func tryPasteSessionReference(from pasteboard: NSPasteboard = .general) -> Bool {
            if let composerData = pasteboard.data(forType: AgentSnapshotClipboard.composerTextPasteboardType),
               let serialized = String(data: composerData, encoding: .utf8),
               !serialized.isEmpty {
                insertAttributedWithUndo(attributedString(fromSerialized: serialized))
                return true
            }
            if let sessionData = pasteboard.data(forType: AgentSnapshotClipboard.sessionReferencePasteboardType) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let ref = try? decoder.decode(SessionReference.self, from: sessionData) {
                    let attachment = SessionReferenceTextAttachment(reference: ref, fontScale: editorFontScale)
                    insertAttributedWithUndo(NSAttributedString(attachment: attachment))
                    return true
                }
            }
            if let rawString = pasteboard.string(forType: .string),
               let ref = SessionReferenceCodec.decodeClipboardPayload(rawString) {
                let attachment = SessionReferenceTextAttachment(reference: ref, fontScale: editorFontScale)
                insertAttributedWithUndo(NSAttributedString(attachment: attachment))
                return true
            }
            if let rawString = pasteboard.string(forType: .string),
               rawString.contains(SessionReferenceCodec.tokenPrefix)
                || rawString.contains(ImageReferenceCodec.tokenPrefix)
                || rawString.contains(AssistantCitation.schemePrefix)
                || rawString.contains("t3-context://v1/thread/") {
                insertAttributedWithUndo(attributedString(fromSerialized: rawString))
                return true
            }
            return false
        }

        @discardableResult
        private func writeSelectionSessionCopyIfNeeded(to pasteboard: NSPasteboard = .general) -> Bool {
            let sel = selectedRange()
            guard sel.length > 0 else { return false }
            let serialized = serializedSessionText(in: sel)
            let currentAttachments = attachmentsProvider?() ?? []
            let plain = ImageReferenceCodec.plainDisplayString(
                from: AssistantCitationCodec.plainDisplayString(
                    from: SessionReferenceCodec.plainDisplayString(from: serialized)
                ),
                attachments: currentAttachments
            )
            guard serialized != plain else { return false }

            let item = NSPasteboardItem()
            if let serializedData = serialized.data(using: .utf8) {
                item.setData(serializedData, forType: AgentSnapshotClipboard.composerTextPasteboardType)
            }
            if sel.length == 1,
               let storage = textStorage,
               let att = storage.attribute(.attachment, at: sel.location, effectiveRange: nil) as? SessionReferenceTextAttachment {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.sortedKeys]
                if let data = try? encoder.encode(att.reference) {
                    item.setData(data, forType: AgentSnapshotClipboard.sessionReferencePasteboardType)
                }
            }
            item.setString(plain, forType: .string)
            pasteboard.clearContents()
            return pasteboard.writeObjects([item])
        }

        @discardableResult
        func performCopy(to pasteboard: NSPasteboard = .general) -> Bool {
            if isEntireComposerSelectedForAttachments(),
               let attachments = attachmentsProvider?(),
               !attachments.isEmpty {
                let serialized = serializedSessionText()
                AgentSnapshotClipboard.copyUserMessage(
                    text: serialized,
                    attachments: attachments,
                    pasteboard: pasteboard
                )
                return true
            }
            return writeSelectionSessionCopyIfNeeded(to: pasteboard)
        }

        @discardableResult
        func performCut(to pasteboard: NSPasteboard = .general) -> Bool {
            guard isEditable else { return false }
            if isEntireComposerSelectedForAttachments(),
               let attachments = attachmentsProvider?(),
               !attachments.isEmpty {
                let serialized = serializedSessionText()
                AgentSnapshotClipboard.copyUserMessage(
                    text: serialized,
                    attachments: attachments,
                    pasteboard: pasteboard
                )
                breakUndoCoalescing()
                let manager = undoManager
                manager?.beginUndoGrouping()
                let fullRange = NSRange(location: 0, length: textStorage?.length ?? 0)
                if fullRange.length > 0, shouldChangeText(in: fullRange, replacementString: "") {
                    textStorage?.replaceCharacters(in: fullRange, with: "")
                    setSelectedRange(NSRange(location: 0, length: 0))
                    didChangeText()
                }
                onClearAttachmentsWithUndo?(self)
                emptyTextAttachmentsSelected = false
                manager?.endUndoGrouping()
                breakUndoCoalescing()
                return true
            }
            if writeSelectionSessionCopyIfNeeded(to: pasteboard) {
                let sel = selectedRange()
                if shouldChangeText(in: sel, replacementString: "") {
                    textStorage?.replaceCharacters(in: sel, with: "")
                    setSelectedRange(NSRange(location: sel.location, length: 0))
                    didChangeText()
                }
                return true
            }
            return false
        }

        override func copy(_ sender: Any?) {
            if performCopy(to: .general) {
                return
            }
            super.copy(sender)
        }

        override func cut(_ sender: Any?) {
            if performCut(to: .general) {
                return
            }
            super.cut(sender)
        }

        private func performSuperPasteAsPlainText(_ sender: Any?) {
            super.pasteAsPlainText(sender)
        }

        @discardableResult
        func performPaste(
            from pasteboard: NSPasteboard = .general,
            destinationDirectory: URL? = nil,
            fallbackPlainText: (() -> Void)? = nil
        ) -> Bool {
            emptyTextAttachmentsSelected = false
            let copiedPayload = AgentAttachmentImageStore.decodeUserMessagePayload(from: pasteboard)
            let outcome = AgentAttachmentImageStore.extractPasteboardAttachments(
                from: pasteboard,
                destinationDirectory: destinationDirectory
            )
            if !outcome.attachments.isEmpty {
                suppressAutoInlineImageInsertion = (copiedPayload != nil)
                defer { suppressAutoInlineImageInsertion = false }
                return handleAttachmentOutcome(outcome) {
                    if let copiedPayload, ImageReferenceCodec.containsImageReferences(in: copiedPayload.text) {
                        let remapped = ImageReferenceCodec.remappingAttachmentIDs(
                            in: copiedPayload.text,
                            from: copiedPayload.attachments,
                            to: outcome.attachments
                        )
                        self.insertAttributedWithUndo(self.attributedString(fromSerialized: remapped))
                    } else if !self.tryPasteSessionReference(from: pasteboard) {
                        if let fallbackPlainText {
                            fallbackPlainText()
                        } else if let plain = pasteboard.string(forType: .string), !plain.isEmpty {
                            self.insertAttributedWithUndo(self.attributedString(fromSerialized: plain))
                        }
                    }
                }
            }
            if tryPasteSessionReference(from: pasteboard) {
                return true
            }
            if let fallbackPlainText {
                fallbackPlainText()
                return true
            }
            if let plain = pasteboard.string(forType: .string), !plain.isEmpty {
                insertAttributedWithUndo(attributedString(fromSerialized: plain))
                return true
            }
            return false
        }

        private func performAsyncPaste(
            from pasteboard: NSPasteboard,
            fallbackPlainText: @escaping () -> Void
        ) {
            emptyTextAttachmentsSelected = false
            guard let snapshot = AgentAttachmentImageStore.capturePasteboardSnapshot(from: pasteboard) else {
                if tryPasteSessionReference(from: pasteboard) {
                    return
                }
                fallbackPlainText()
                return
            }

            let capturedComposerText: String? = pasteboard
                .data(forType: AgentSnapshotClipboard.composerTextPasteboardType)
                .flatMap { String(data: $0, encoding: .utf8) }
            let capturedSessionData = pasteboard.data(forType: AgentSnapshotClipboard.sessionReferencePasteboardType)
            let capturedPlainText = pasteboard.string(forType: .string)

            let task = Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    AgentAttachmentImageStore.processPasteboardSnapshot(snapshot)
                }.value
                guard !Task.isCancelled, let self else { return }

                let insertCapturedText: () -> Void = {
                    if let serialized = capturedComposerText, !serialized.isEmpty {
                        self.insertAttributedWithUndo(self.attributedString(fromSerialized: serialized))
                        return
                    }
                    if let sessionData = capturedSessionData {
                        let decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        if let ref = try? decoder.decode(SessionReference.self, from: sessionData) {
                            let attachment = SessionReferenceTextAttachment(reference: ref, fontScale: self.editorFontScale)
                            self.insertAttributedWithUndo(NSAttributedString(attachment: attachment))
                            return
                        }
                    }
                    if let plain = capturedPlainText,
                       let ref = SessionReferenceCodec.decodeClipboardPayload(plain) {
                        let attachment = SessionReferenceTextAttachment(reference: ref, fontScale: self.editorFontScale)
                        self.insertAttributedWithUndo(NSAttributedString(attachment: attachment))
                        return
                    }
                    if let plain = capturedPlainText, !plain.isEmpty {
                        self.insertAttributedWithUndo(self.attributedString(fromSerialized: plain))
                    }
                }

                if !outcome.attachments.isEmpty {
                    let copiedPayload = snapshot.userMessagePayload
                    self.suppressAutoInlineImageInsertion = (copiedPayload != nil)
                    defer { self.suppressAutoInlineImageInsertion = false }
                    _ = self.handleAttachmentOutcome(outcome) {
                        if let copiedPayload, ImageReferenceCodec.containsImageReferences(in: copiedPayload.text) {
                            let remapped = ImageReferenceCodec.remappingAttachmentIDs(
                                in: copiedPayload.text,
                                from: copiedPayload.attachments,
                                to: outcome.attachments
                            )
                            self.insertAttributedWithUndo(self.attributedString(fromSerialized: remapped))
                        } else {
                            insertCapturedText()
                        }
                    }
                } else {
                    insertCapturedText()
                }
            }
            pendingPasteTasks.append(task)
            if pendingPasteTasks.count > 16 {
                pendingPasteTasks.removeAll { $0.isCancelled }
            }
        }

        override func paste(_ sender: Any?) {
            performAsyncPaste(from: .general) { [weak self] in
                self?.performSuperPasteAsPlainText(sender)
            }
        }

        override func pasteAsPlainText(_ sender: Any?) {
            performAsyncPaste(from: .general) { [weak self] in
                self?.performSuperPasteAsPlainText(sender)
            }
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            if AgentAttachmentImageStore.canExtractAttachments(from: sender.draggingPasteboard) {
                return .copy
            }
            return super.draggingEntered(sender)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard onPasteAttachments != nil,
                  let snapshot = AgentAttachmentImageStore.capturePasteboardSnapshot(from: sender.draggingPasteboard) else {
                return super.performDragOperation(sender)
            }
            let task = Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    AgentAttachmentImageStore.processPasteboardSnapshot(snapshot)
                }.value
                guard !Task.isCancelled, let self, !outcome.attachments.isEmpty else { return }
                _ = self.handleAttachmentOutcome(outcome)
            }
            pendingPasteTasks.append(task)
            return true
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            guard onClickSessionReference != nil,
                  let storage = textStorage,
                  let layoutManager,
                  let textContainer else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
                guard value is SessionReferenceTextAttachment else { return }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                rect.origin.x += textContainerOrigin.x
                rect.origin.y += textContainerOrigin.y
                addCursorRect(rect, cursor: .pointingHand)
            }
        }

        override func mouseDown(with event: NSEvent) {
            emptyTextAttachmentsSelected = false
            if event.clickCount == 1,
               let storage = textStorage,
               let layoutManager,
               let textContainer {
                let pointInView = convert(event.locationInWindow, from: nil)
                let pointInContainer = NSPoint(
                    x: pointInView.x - textContainerOrigin.x,
                    y: pointInView.y - textContainerOrigin.y
                )
                var fraction: CGFloat = 0
                let glyphIdx = layoutManager.glyphIndex(
                    for: pointInContainer,
                    in: textContainer,
                    fractionOfDistanceThroughGlyph: &fraction
                )
                let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
                if charIdx < storage.length {
                    let glyphRect = layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: glyphIdx, length: 1),
                        in: textContainer
                    ).offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
                    if glyphRect.contains(pointInView) {
                        if let citationAtt = storage.attribute(.attachment, at: charIdx, effectiveRange: nil) as? CitationReferenceTextAttachment {
                            onClickCitation?(citationAtt.citation)
                            return
                        }
                        if let threadAtt = storage.attribute(.attachment, at: charIdx, effectiveRange: nil) as? ThreadContextReferenceTextAttachment {
                            onClickThreadReference?(threadAtt.reference)
                            return
                        }
                        if let sessionAtt = storage.attribute(.attachment, at: charIdx, effectiveRange: nil) as? SessionReferenceTextAttachment {
                            onClickSessionReference?(sessionAtt.reference)
                            return
                        }
                        if let imageAtt = storage.attribute(.attachment, at: charIdx, effectiveRange: nil) as? ImageReferenceTextAttachment {
                            onClickImageReference?(imageAtt.reference)
                            return
                        }
                    }
                }
            }
            super.mouseDown(with: event)
        }

        @discardableResult
        private func clearSelectedEmptyTextAttachmentsIfNeeded() -> Bool {
            guard emptyTextAttachmentsSelected,
                  isEditable,
                  !hasMarkedText(),
                  (textStorage?.length ?? 0) == 0 else {
                return false
            }
            emptyTextAttachmentsSelected = false
            guard let attachments = attachmentsProvider?(), !attachments.isEmpty else {
                return false
            }
            breakUndoCoalescing()
            let manager = undoManager
            manager?.beginUndoGrouping()
            onClearAttachmentsWithUndo?(self)
            manager?.endUndoGrouping()
            breakUndoCoalescing()
            return true
        }

        override func deleteBackward(_ sender: Any?) {
            if clearSelectedEmptyTextAttachmentsIfNeeded() {
                return
            }
            super.deleteBackward(sender)
        }

        override func deleteForward(_ sender: Any?) {
            if clearSelectedEmptyTextAttachmentsIfNeeded() {
                return
            }
            super.deleteForward(sender)
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let activeModifiers = flags.intersection([.command, .control, .option, .shift])
            if (event.keyCode == 51 || event.keyCode == 117),
               activeModifiers.isEmpty,
               clearSelectedEmptyTextAttachmentsIfNeeded() {
                return
            }
            if !flags.contains(.command) {
                emptyTextAttachmentsSelected = false
            }
            if !hasMarkedText(), activeModifiers.isEmpty, onKeyCommand?(event.keyCode) == true {
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76) && !hasMarkedText() {
                if flags.contains(.shift) {
                    super.keyDown(with: event)
                } else {
                    onSubmit?()
                }
                return
            }
            if event.keyCode == 53 && activeModifiers.isEmpty && !hasMarkedText() {
                onCancel?()
                return
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !hasMarkedText() else { return }
            let origin = NSPoint(
                x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 5),
                y: textContainerOrigin.y
            )
            (placeholder as NSString).draw(at: origin, withAttributes: [
                .font: font ?? NSFont.ui(size: 12),
                .foregroundColor: Palette.textTertiary,
            ])
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocusChange?(true) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted {
                emptyTextAttachmentsSelected = false
                onFocusChange?(false)
                needsDisplay = true
            }
            return accepted
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaComposerEditor
        var lastToken = Int.min
        var lastUndoResetToken = Int.min
        var lastImageInsertToken = Int.min
        var lastImageAttachmentIDs: [UUID] = []
        var pendingRenumberSyncedText: String?

        init(_ parent: AlmaComposerEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let tv = view as? TextView
            tv?.emptyTextAttachmentsSelected = false
            pendingRenumberSyncedText = nil
            let serialized = tv?.serializedSessionText() ?? view.string
            if !view.hasMarkedText(), parent.text != serialized {
                parent.text = serialized
            }
            if !view.hasMarkedText(), let tv {
                tv.typingAttributes = tv.baseTypingAttributes()
            }
            tv?.recomputeIdealHeight(force: true)
            view.scrollRangeToVisible(view.selectedRange())
            view.needsDisplay = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let view = TextView()
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = true
        view.importsGraphics = false
        view.allowsImageEditing = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 3)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.minSize = NSSize(width: 0, height: minHeight)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.registerForDraggedTypes([.fileURL, .png, .tiff])
        scroll.documentView = view
        configure(view, coordinator: context.coordinator)
        view.setProgrammaticSerializedText(text)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextView else { return }
        context.coordinator.parent = self
        if context.coordinator.lastUndoResetToken != undoResetToken {
            let shouldClear = context.coordinator.lastUndoResetToken != Int.min
            context.coordinator.lastUndoResetToken = undoResetToken
            if shouldClear {
                view.clearUndoHistory()
            }
        }
        if !view.hasMarkedText() {
            configure(view, coordinator: context.coordinator)
            let liveSerialized = view.serializedSessionText()
            if let pending = context.coordinator.pendingRenumberSyncedText {
                if text == pending {
                    context.coordinator.pendingRenumberSyncedText = nil
                } else if liveSerialized != pending {
                    context.coordinator.pendingRenumberSyncedText = nil
                    if liveSerialized != text {
                        view.setProgrammaticSerializedText(text)
                        view.recomputeIdealHeight(force: true)
                    }
                }
            } else if liveSerialized != text {
                view.setProgrammaticSerializedText(text)
                view.recomputeIdealHeight(force: true)
            }
            let currentImageIDs = attachments.wrappedValue.filter { $0.kind == .image }.map(\.id)
            if context.coordinator.lastImageAttachmentIDs != currentImageIDs {
                context.coordinator.lastImageAttachmentIDs = currentImageIDs
                if view.refreshImageReferenceIndices(for: attachments.wrappedValue) {
                    let updatedSerialized = view.serializedSessionText()
                    if updatedSerialized != text {
                        context.coordinator.pendingRenumberSyncedText = updatedSerialized
                        let coordinator = context.coordinator
                        DispatchQueue.main.async {
                            if coordinator.pendingRenumberSyncedText == updatedSerialized {
                                coordinator.parent.text = updatedSerialized
                            }
                        }
                    }
                }
            }
        }
        if let insertion = pendingImageReferenceInsertion,
           context.coordinator.lastImageInsertToken != insertion.token {
            context.coordinator.lastImageInsertToken = insertion.token
            let allAttachments = attachments.wrappedValue
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
                view.insertImageReferencesWithUndo([insertion.attachment], allAttachments: allAttachments)
            }
        }
        if context.coordinator.lastToken != focusToken {
            context.coordinator.lastToken = focusToken
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
            }
        }
    }

    private func configure(_ view: TextView, coordinator: Coordinator) {
        view.editorFontScale = UI.scale
        let font = NSFont.ui(size: 12)
        if view.font != font { view.font = font }
        view.textColor = Palette.textPrimary
        view.insertionPointColor = Palette.accent
        view.typingAttributes = view.baseTypingAttributes()
        view.placeholder = placeholder
        view.minEditorHeight = minHeight
        view.maxEditorHeight = maxHeight
        view.onIdealHeightChange = onIdealHeightChange
        view.onSubmit = onSubmit
        view.onCancel = onCancel
        view.onFocusChange = onFocusChange
        view.onPasteAttachments = onPasteAttachments
        view.attachmentsProvider = { [weak coordinator] in
            coordinator?.parent.attachments.wrappedValue ?? []
        }
        view.onClearAttachmentsWithUndo = { [weak coordinator] tv in
            guard let binding = coordinator?.parent.attachments else { return }
            AlmaComposerAttachmentUndo.clearAllWithUndo(
                target: tv,
                undoManager: tv.undoManager,
                attachments: binding
            )
        }
        view.onClickCitation = onClickCitation
        view.onClickThreadReference = onClickThreadReference
        view.onClickSessionReference = onClickSessionReference
        view.onClickImageReference = onClickImageReference
        view.onKeyCommand = onKeyCommand
        view.recomputeIdealHeight(force: false)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let view = scroll.documentView as? TextView {
            view.cancelPendingPasteTasks()
            view.delegate = nil
            view.onIdealHeightChange = nil
            view.onSubmit = nil
            view.onCancel = nil
            view.onFocusChange = nil
            view.onPasteAttachments = nil
            view.attachmentsProvider = nil
            view.onClearAttachmentsWithUndo = nil
            view.onClickCitation = nil
            view.onClickThreadReference = nil
            view.onClickSessionReference = nil
            view.onClickImageReference = nil
            view.onKeyCommand = nil
        }
        coordinator.pendingRenumberSyncedText = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? max(60, $0) : nil }
            ?? (nsView.bounds.width > 1 ? nsView.bounds.width : 240)
        let proposedHeight = proposal.height.flatMap { $0.isFinite ? max(minHeight, min(maxHeight, $0)) : nil }
            ?? minHeight
        return CGSize(width: proposedWidth, height: proposedHeight)
    }
}

// MARK: - Connect & Pairing Sheet

/// Modal sheet displaying T3 Connect QR pairing, endpoints, paired DPoP devices, Relay, and Direct Notify channels.
struct ConnectPairingSheet: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("T3 Connect & Mobile Notifications", "T3 Connect 与移动端通知"))
                    .font(.ui(size: 13.5, weight: .semibold))
                Spacer()
                Toggle(isOn: Binding(
                    get: { viewModel.isConnectRunning },
                    set: { viewModel.onToggleConnectServer?($0) }
                )) {
                    Text(viewModel.isConnectRunning ? L("Server Active", "服务运行中") : L("Server Off", "服务已关闭"))
                        .font(.ui(size: 11.5, weight: .medium))
                }
                .toggleStyle(.switch)

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Close", "关闭"))
            }
            .padding(14)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                AgentConnectSettingsContent(
                    viewModel: viewModel,
                    settings: Settings.shared,
                    showServerStatusCard: false
                )
                .padding(16)
            }
        }
        .frame(width: 620, height: 640)
        .background(Color.difWindow)
    }
}

// MARK: - Schedules, Skills, Personas & TCC Sheet

/// Modal sheet for creating/running scheduled tasks, browsing local & built-in skills, previewing personas, and inspecting macOS TCC permissions.
struct SchedulesAndSkillsSheet: View {
    enum Tab: String, CaseIterable, Hashable {
        case schedules
        case skills
        case personas
        case permissions
    }

    @Bindable var viewModel: AgentWorkspaceViewModel
    let initialTab: Tab
    @Environment(\.dismiss) private var dismiss

    @State private var activeTab: Tab

    init(viewModel: AgentWorkspaceViewModel, initialTab: Tab = .schedules) {
        self.viewModel = viewModel
        self.initialTab = initialTab
        _activeTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Automation, Skills, Personas & Permissions", "定时任务、Skills、人设与系统权限"))
                    .font(.ui(size: 13.5, weight: .semibold))
                    .lineLimit(1)

                Spacer()

                GlassTextSegmentedPicker(
                    options: [
                        (.schedules, L("Schedules", "定时任务")),
                        (.skills, L("Skills", "Skills")),
                        (.personas, L("Personas", "人设 (Personas)")),
                        (.permissions, L("Permissions", "权限")),
                    ],
                    selection: $activeTab,
                    equalWidth: false,
                    fontSize: 11,
                    horizontalPadding: 9,
                    verticalPadding: 4,
                    helps: [
                        .schedules: L("Manage scheduled tasks and heartbeats", "管理定时任务与 Heartbeat"),
                        .skills: L("Browse and enable local Agent Skills", "浏览并开关本地 Agent Skills"),
                        .personas: L("Browse and switch Agent personas", "浏览并切换 Agent 人设"),
                        .permissions: L("Inspect macOS TCC system permissions", "查看与配置 macOS 系统权限"),
                    ]
                )

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Close", "关闭"))
            }
            .padding(14)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                Group {
                    switch activeTab {
                    case .schedules:
                        AgentSchedulesSettingsContent(
                            viewModel: viewModel,
                            defaultModelSelection: viewModel.selectedModelSelection
                        )
                    case .skills:
                        AgentSkillsSettingsContent(viewModel: viewModel)
                    case .personas:
                        AgentPersonasSettingsContent(
                            viewModel: viewModel,
                            settings: Settings.shared,
                            showDefaultControls: false
                        )
                    case .permissions:
                        AgentPermissionsSettingsContent(viewModel: viewModel)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 700, height: 640)
        .background(Color.difWindow)
    }
}

// MARK: - Project / Worktree Picker (⌘⇧N / ⌘⇧P)

/// Pure hierarchical ordering, fuzzy matching, and ranking logic for `AgentNewThreadProjectPickerView`.
enum NewThreadProjectPickerLogic {
    struct Entry: Identifiable, Equatable {
        let item: WorkspaceProjectItem
        let parentName: String?
        let isIndented: Bool
        let matchedPositions: [Int]

        var id: UUID { item.id }
    }

    enum PickerRow: Identifiable, Equatable {
        case noProject(matchedPositions: [Int])
        case project(Entry)

        var id: String {
            switch self {
            case .noProject: return "no-project"
            case .project(let entry): return "project:\(entry.id.uuidString)"
            }
        }
    }

    static var noProjectTitle: String {
        L("No Project (General Chat)", "无项目创建（自由对话）")
    }

    private static let noProjectSearchAliases: [String] = [
        "no project",
        "noproject",
        "general",
        "scratch",
        "tmp",
        "/tmp",
        "chat",
        "free",
        "无项目",
        "无项目创建",
        "自由对话",
        "临时",
        "无关",
    ]

    static func rows(
        from projects: [WorkspaceProjectItem],
        query: String,
        includeNoProject: Bool
    ) -> [PickerRow] {
        let projectRows = entries(from: projects, query: query).map { PickerRow.project($0) }
        guard includeNoProject else { return projectRows }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return [.noProject(matchedPositions: [])] + projectRows
        }

        let lowerQuery = trimmedQuery.lowercased()
        let queryBytes = Array(lowerQuery.utf8)
        let title = noProjectTitle
        let titleMatch = Fuzzy.match(query: queryBytes, candidate: title, wantPositions: true)
        let aliasMatch = noProjectSearchAliases.contains { alias in
            alias.localizedCaseInsensitiveContains(trimmedQuery)
                || Fuzzy.match(query: queryBytes, candidate: alias, wantPositions: false) != nil
        }

        guard titleMatch != nil || aliasMatch else {
            return projectRows
        }
        return [.noProject(matchedPositions: titleMatch?.positions ?? [])] + projectRows
    }

    /// Returns projects and their nested worktrees ordered for display, or filtered/ranked by `query`.
    static func entries(from projects: [WorkspaceProjectItem], query: String) -> [Entry] {
        let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenByParent: [UUID: [WorkspaceProjectItem]] = [:]
        var roots: [WorkspaceProjectItem] = []

        for item in projects {
            if let parentID = item.parentID, byID[parentID] != nil {
                childrenByParent[parentID, default: []].append(item)
            } else {
                roots.append(item)
            }
        }

        var ordered: [(item: WorkspaceProjectItem, parentName: String?, isIndented: Bool)] = []
        var seen = Set<UUID>()

        func appendSubtree(_ item: WorkspaceProjectItem, parentName: String?, indented: Bool) {
            guard seen.insert(item.id).inserted else { return }
            ordered.append((item: item, parentName: parentName, isIndented: indented))
            for child in childrenByParent[item.id] ?? [] {
                appendSubtree(child, parentName: item.name, indented: true)
            }
        }

        for root in roots {
            let orphanParent = root.parentID.flatMap { byID[$0]?.name }
            appendSubtree(root, parentName: orphanParent, indented: false)
        }
        for item in projects where !seen.contains(item.id) {
            appendSubtree(item, parentName: item.parentID.flatMap { byID[$0]?.name }, indented: item.isWorktree)
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return ordered.map {
                Entry(item: $0.item, parentName: $0.parentName, isIndented: $0.isIndented, matchedPositions: [])
            }
        }

        let lowerQuery = trimmedQuery.lowercased()
        let queryBytes = Array(lowerQuery.utf8)

        var scored: [(score: Int, order: Int, entry: Entry)] = []
        for (idx, row) in ordered.enumerated() {
            let item = row.item
            let parentName = row.parentName
            let nameMatch = Fuzzy.match(query: queryBytes, candidate: item.name, wantPositions: true)
            let branchMatch = item.branch.isEmpty
                ? nil
                : Fuzzy.match(query: queryBytes, candidate: item.branch, wantPositions: false)
            let parentMatch = parentName.flatMap {
                Fuzzy.match(query: queryBytes, candidate: $0, wantPositions: false)
            }
            let pathMatch = Fuzzy.match(query: queryBytes, candidate: item.path, wantPositions: false)

            let substringMatched = item.name.localizedCaseInsensitiveContains(trimmedQuery)
                || item.branch.localizedCaseInsensitiveContains(trimmedQuery)
                || (parentName?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                || item.path.localizedCaseInsensitiveContains(trimmedQuery)

            var totalScore: Int?
            if let nameMatch {
                totalScore = 10_000 + nameMatch.score
            } else if let branchMatch {
                totalScore = 7_000 + branchMatch.score
            } else if let parentMatch {
                totalScore = 5_000 + parentMatch.score
            } else if let pathMatch {
                totalScore = 2_000 + pathMatch.score
            } else if substringMatched {
                totalScore = 1_000
            }

            guard var resolvedScore = totalScore else { continue }
            if item.name.lowercased().hasPrefix(lowerQuery) {
                resolvedScore += 2_000
            } else if item.name.localizedCaseInsensitiveContains(trimmedQuery) {
                resolvedScore += 1_000
            }

            let entry = Entry(
                item: item,
                parentName: parentName,
                isIndented: false,
                matchedPositions: nameMatch?.positions ?? []
            )
            scored.append((score: resolvedScore, order: idx, entry: entry))
        }

        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.order < $1.order
        }
        return scored.map(\.entry)
    }

    static func abbreviatedPath(_ path: String) -> String {
        let home = Sandbox.realHome
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

/// Spotlight-style searchable Project & Worktree picker for starting a new Agent thread (`⌘⇧N`),
/// switching active project focus (`⌘⇧P`), or rebinding a thread whose worktree/branch was deleted.
struct AgentNewThreadProjectPickerView: View {
    enum Mode: Equatable {
        case newThread
        case switchProject
        case rebindThread(threadTitle: String, missingPath: String?)
    }

    var mode: Mode = .newThread
    let projects: [WorkspaceProjectItem]
    let activeProjectID: UUID?
    let focusToken: Int
    let onSelectProject: (UUID) -> Void
    var onSelectProjectForRebind: ((UUID, Bool) -> Void)? = nil
    var onCreateWithoutProject: (() -> Void)? = nil
    var onAddProject: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var createNewWorktreeOnRebind: Bool = false

    private var isRebindMode: Bool {
        if case .rebindThread = mode { return true }
        return false
    }

    private var includeNoProject: Bool {
        (mode == .newThread || isRebindMode) && onCreateWithoutProject != nil
    }

    private var rows: [NewThreadProjectPickerLogic.PickerRow] {
        NewThreadProjectPickerLogic.rows(
            from: projects,
            query: query,
            includeNoProject: includeNoProject
        )
    }

    var body: some View {
        let items = rows
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: {
                    switch mode {
                    case .newThread: return "folder.badge.plus"
                    case .switchProject: return "folder"
                    case .rebindThread: return "arrow.triangle.branch"
                    }
                }())
                    .font(.ui(size: 15, weight: .medium))
                    .foregroundStyle(isRebindMode ? Color.orange : Color.difAccent)
                SearchField(
                    text: $query,
                    placeholder: {
                        switch mode {
                        case .newThread:
                            return L("New thread in project or worktree…", "搜索项目或 Worktree 以新建会话…")
                        case .switchProject:
                            return L("Switch to project or worktree…", "搜索并切换到项目或 Worktree…")
                        case .rebindThread:
                            return L("Pick a new project or worktree to mount…", "选择新的项目或 Worktree 挂载此会话…")
                        }
                    }(),
                    font: .ui(size: 16),
                    focusToken: focusToken,
                    onMove: { delta in
                        guard !items.isEmpty else { return }
                        selectedIndex = (selectedIndex + delta + items.count) % items.count
                    },
                    onSubmit: {
                        activateSelection(in: items)
                    },
                    onCancel: onDismiss
                )
                .frame(height: UI.s(24))

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ui(size: 12))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Clear filter", "清空筛选"))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(52))

            if case .rebindThread(let threadTitle, let missingPath) = mode {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.orange)
                    Text(L(
                        "Previous worktree or branch for “\(threadTitle)” no longer exists. Choose a new workspace before restoring.",
                        "会话「\(threadTitle)」原关联的 Worktree 或分支已不存在，恢复前请先选择一个新工作区挂载。"
                    ))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(2)

                    Spacer(minLength: 6)

                    if let missingPath, !missingPath.isEmpty {
                        Text((missingPath as NSString).lastPathComponent)
                            .font(.code(10.5))
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.12)))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if items.isEmpty {
                VStack(spacing: 10) {
                    Text(projects.isEmpty
                         ? L("No open projects or worktrees", "暂无已打开的项目或 Worktree")
                         : L("No matching project or worktree", "未找到匹配的项目或 Worktree"))
                        .font(.ui(size: 12.5))
                        .foregroundStyle(Color.difText3)
                    if projects.isEmpty, let onAddProject {
                        Button {
                            onAddProject()
                        } label: {
                            Label(L("Add Project…", "添加项目…"), systemImage: "plus.rectangle.on.folder")
                                .font(.ui(size: 12, weight: .medium))
                                .padding(.horizontal, 12)
                                .frame(height: UI.s(28))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Add a Git repository or workspace folder", "添加本地 Git 仓库或工作区目录"))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, row in
                                let isSelected = index == min(selectedIndex, items.count - 1)
                                switch row {
                                case .noProject(let matchedPositions):
                                    noProjectRow(matchedPositions: matchedPositions, isSelected: isSelected)
                                        .id(row.id)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            onCreateWithoutProject?()
                                        }
                                case .project(let entry):
                                    pickerRow(entry: entry, isSelected: isSelected)
                                        .id(row.id)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            confirmProjectSelection(entry.item.id)
                                        }
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if items.indices.contains(nextIdx) {
                            proxy.scrollTo(items[nextIdx].id)
                        }
                    }
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            HStack(spacing: 14) {
                HStack(spacing: 4) {
                    KeyCaps(shortcut: "↑↓", size: 10)
                    Text(L("Navigate", "选择")).font(.ui(size: 11)).foregroundStyle(Color.difText3)
                }
                HStack(spacing: 4) {
                    KeyCaps(shortcut: "↩", size: 10)
                    Text({
                        switch mode {
                        case .newThread: return L("New Thread", "新建会话")
                        case .switchProject: return L("Switch Project", "切换项目")
                        case .rebindThread: return L("Mount & Restore", "挂载并恢复")
                        }
                    }())
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                }
                HStack(spacing: 4) {
                    KeyCaps(shortcut: "Esc", size: 10)
                    Text(L("Close", "关闭")).font(.ui(size: 11)).foregroundStyle(Color.difText3)
                }
                if isRebindMode, onSelectProjectForRebind != nil {
                    Toggle(isOn: $createNewWorktreeOnRebind) {
                        Text(L("Create New Worktree", "同时新建 Worktree"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText2)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }
                Spacer()
                if projects.isEmpty, let onAddProject, includeNoProject {
                    Button {
                        onAddProject()
                    } label: {
                        Label(L("Add Project…", "添加项目…"), systemImage: "plus.rectangle.on.folder")
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(items.count == 1 ? L("1 target", "1 个目标") : L("\(items.count) targets", "\(items.count) 个目标"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: focusToken) { _, _ in
            query = ""
            selectedIndex = 0
            createNewWorktreeOnRebind = false
        }
    }

    private func confirmProjectSelection(_ projectID: UUID) {
        if let onSelectProjectForRebind, isRebindMode {
            onSelectProjectForRebind(projectID, createNewWorktreeOnRebind)
        } else {
            onSelectProject(projectID)
        }
    }

    private func activateSelection(in items: [NewThreadProjectPickerLogic.PickerRow]) {
        guard !items.isEmpty else {
            if projects.isEmpty { onAddProject?() }
            return
        }
        let clamped = min(max(0, selectedIndex), items.count - 1)
        switch items[clamped] {
        case .noProject:
            onCreateWithoutProject?()
        case .project(let entry):
            confirmProjectSelection(entry.item.id)
        }
    }

    private func noProjectRow(matchedPositions: [Int], isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(Color.difAccent)
                .frame(width: UI.s(18))

            Text(FuzzyHighlight.text(
                NewThreadProjectPickerLogic.noProjectTitle,
                positions: matchedPositions,
                offset: 0,
                base: Color.difText,
                size: 13,
                weight: .medium
            ))
            .lineLimit(1)
            .layoutPriority(1)

            Text(L("Scratch", "自由对话"))
                .font(.ui(size: 10, weight: .medium))
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.difAccent.opacity(0.12)))
                .lineLimit(1)

            Spacer(minLength: 6)

            Text("/tmp/")
                .font(.code(10.5))
                .foregroundStyle(Color.difText3)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: Settings.shared.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
        )
        .padding(.horizontal, 6)
    }

    private func pickerRow(entry: NewThreadProjectPickerLogic.Entry, isSelected: Bool) -> some View {
        let item = entry.item
        let isCurrent = item.id == activeProjectID
        return HStack(spacing: 8) {
            if entry.isIndented {
                Spacer().frame(width: 14)
            }

            Image(systemName: item.isWorktree ? "arrow.triangle.branch" : "folder.fill")
                .font(.ui(size: 12, weight: item.isWorktree ? .semibold : .medium))
                .foregroundStyle(item.isWorktree ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(18))

            Text(FuzzyHighlight.text(
                item.name,
                positions: entry.matchedPositions,
                offset: 0,
                base: Color.difText,
                size: 13,
                weight: item.isWorktree ? .semibold : .bold
            ))
            .lineLimit(1)
            .layoutPriority(1)

            if item.isWorktree, let parentName = entry.parentName {
                Text(parentName)
                    .font(.ui(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difChip))
                    .lineLimit(1)
            }

            if !item.branch.isEmpty {
                Text(item.branch)
                    .font(.code(10.5))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difText.opacity(0.06)))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if isCurrent {
                Text(L("Current", "当前"))
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difAccent.opacity(0.14)))
            }

            Text(NewThreadProjectPickerLogic.abbreviatedPath(item.path))
                .font(.code(10.5))
                .foregroundStyle(Color.difText3)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: UI.s(220), alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: Settings.shared.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
        )
        .padding(.horizontal, 6)
    }
}

// MARK: - Subagent Session Banner, Review/Grouping Banner, Parent Strip & Inspector Footer

/// Top Liquid Glass strip inside a `.review` or `.grouping` thread showing read-only context,
/// review metadata copy (`review_report`), and saved Markdown report shortcut.
struct AgentReadOnlyContextHeaderBanner: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord
    @State private var copiedMetadata = false

    private var reportURL: URL? {
        guard let raw = thread.reviewMetadata?.reportFilePath?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: raw)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    private var effectiveRuntimeMode: RuntimeMode {
        thread.origin == .grouping ? .readOnly : thread.runtimeMode
    }

    private var runtimeModeBadgeLabel: String {
        switch effectiveRuntimeMode {
        case .readOnly:
            return L("Read-only", "只读上下文")
        case .approvalRequired:
            return L("Approvals", "需审批")
        case .autoAcceptEdits:
            return L("Auto-Edit", "自动编辑")
        case .fullAccess:
            return L("Full Access", "完全权限")
        case .disabled:
            return L("No Tools", "禁用工具")
        }
    }

    private var runtimeModeBadgeForeground: Color {
        switch effectiveRuntimeMode {
        case .readOnly, .disabled:
            return Color.difText3
        case .approvalRequired:
            return Color.difAccent
        case .autoAcceptEdits:
            return Color.difAdded
        case .fullAccess:
            return Color.orange
        }
    }

    private var runtimeModeBadgeBackground: Color {
        switch effectiveRuntimeMode {
        case .readOnly, .disabled:
            return Color.difChip
        case .approvalRequired:
            return Color.difSelection
        case .autoAcceptEdits:
            return Color.difAdded.opacity(0.14)
        case .fullAccess:
            return Color.orange.opacity(0.14)
        }
    }

    var body: some View {
        let isReview = thread.origin == .review
        let meta = thread.reviewMetadata

        return HStack(spacing: 7) {
            Image(systemName: isReview ? "doc.text.magnifyingglass" : "rectangle.3.group")
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difAccent)

            if isReview {
                if let promptName = meta?.reviewPromptName, !promptName.isEmpty {
                    Text(promptName)
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.difSelection))
                        .lineLimit(1)
                }
                if let fileCount = meta?.reviewFileCount, fileCount > 0 {
                    Text(L("\(fileCount) file(s)", "\(fileCount) 个文件"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            } else {
                Text(L("AI Grouping Stream", "AI 分组对话"))
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
            }

            Text(runtimeModeBadgeLabel)
                .font(.ui(size: 10, weight: .medium))
                .foregroundStyle(runtimeModeBadgeForeground)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(runtimeModeBadgeBackground))
                .lineLimit(1)

            Spacer(minLength: 4)

            if isReview {
                Button {
                    AgentSnapshotClipboard.copySessionMetadata(thread)
                    copiedMetadata = true
                    viewModel.showStandaloneToast(
                        L("Review report metadata copied — paste into any session to continue chatting",
                          "已复制审查报告元数据，可粘贴到其他会话继续对话")
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copiedMetadata = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedMetadata ? "checkmark" : "doc.on.doc")
                            .font(.ui(size: 10, weight: .semibold))
                        Text(copiedMetadata ? L("Copied", "已复制") : L("Copy Metadata", "复制元数据"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copiedMetadata ? Color.difAdded : Color.difText2)
                    .padding(.horizontal, 7.5)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Copy review report metadata to paste into another Agent session for follow-up chat",
                           "复制审查报告元数据，粘贴到其他 Agent 会话中即可带上下文继续对话"))
            }

            if let reportURL {
                Button {
                    viewModel.onOpenReviewReportFile?(reportURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.richtext")
                            .font(.ui(size: 10.5, weight: .semibold))
                        Text(L("Open Report", "打开报告"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 7.5)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Open generated Markdown review report", "打开生成的完整 Markdown 审查报告"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.difPanel.opacity(0.65))
    }
}

/// Top Liquid Glass strip inside a `.subagent` detail view linking back to the parent thread and siblings.
struct AgentSubagentHeaderBanner: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let subagentThread: AgentThreadRecord

    private var parentThread: AgentThreadRecord? {
        guard let pid = subagentThread.parentThreadID else { return nil }
        return viewModel.threads.first(where: { $0.id == pid })
    }

    private var siblings: [AgentThreadRecord.SubagentEntry] {
        parentThread?.subagentEntries ?? []
    }

    var body: some View {
        let meta = subagentThread.subagentMetadata
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if let parentID = subagentThread.parentThreadID {
                    Button {
                        viewModel.onSelectThread?(parentID)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.left")
                                .font(.ui(size: 10, weight: .bold))
                            Text(parentThread?.title ?? L("Parent Thread", "主会话"))
                                .font(.ui(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 8)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Return to parent conversation (⌘W)", "返回父会话 (⌘W)"))
                }

                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.indigo)

                Text(subagentThread.title)
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let role = meta?.role, !role.isEmpty, role != subagentThread.title {
                    Text(role)
                        .font(.code(9.5))
                        .foregroundStyle(Color.indigo)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.indigo.opacity(0.14)))
                }

                if let model = meta?.modelID ?? subagentThread.modelSelection.modelID, !model.isEmpty {
                    Text(model)
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.difChip))
                }

                Spacer(minLength: 4)

                if let boardState = viewModel.effectiveSwarmBoardState(for: subagentThread) {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            viewModel.toggleSwarmBoardDrawer()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bubble.left.and.text.bubble.right.fill")
                                .font(.ui(size: 10, weight: .semibold))
                            Text(L("Swarm Board", "Swarm 论坛"))
                                .font(.ui(size: 10.5, weight: .semibold))
                            if !boardState.messages.isEmpty {
                                Text("\(boardState.messages.count)")
                                    .font(.code(9.5, weight: .bold))
                            }
                        }
                        .foregroundStyle(viewModel.isSwarmBoardDrawerPresented ? Color.difAccent : Color.difText2)
                        .padding(.horizontal, 8)
                        .frame(height: UI.s(21))
                        .liquidGlassControl(viewModel.isSwarmBoardDrawerPresented ? .accent : .neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Toggle Swarm Board forum drawer", "切换 Swarm Board 论坛抽屉"))
                }
            }

            if siblings.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(siblings) { sibling in
                            let isCurrent = sibling.childThreadID == subagentThread.id
                            let liveActivity = viewModel.subagentLiveActivity(
                                parentThreadID: parentThread?.id,
                                subagentID: sibling.id,
                                childThreadID: sibling.childThreadID,
                                childSessionID: sibling.childSessionID,
                                status: sibling.status
                            )
                            Button {
                                if let cid = sibling.childThreadID {
                                    viewModel.onOpenSubagentThread?(cid)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    AlmaSubagentStatusIcon(
                                        status: sibling.status,
                                        liveActivity: liveActivity,
                                        size: 10
                                    )
                                    Text(sibling.title)
                                        .font(.ui(size: 10.5, weight: isCurrent ? .semibold : .medium))
                                        .foregroundStyle(isCurrent ? Color.difText : Color.difText2)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(20))
                                .liquidGlassControl(isCurrent ? .accent : .neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(sibling.childThreadID == nil)
                            .difHelp({
                                let base = sibling.role.map { "\($0) · \(sibling.title)" } ?? sibling.title
                                return sibling.status.isActive ? "\(base) · \(liveActivity.detailDescription)" : base
                            }())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Compact Liquid Glass pill bar shown below header on parent threads that spawned native subagents.
struct AgentParentSubagentsStrip: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let entries: [AgentThreadRecord.SubagentEntry]
    var parentThread: AgentThreadRecord? = nil

    var body: some View {
        let resolvedParent = parentThread ?? viewModel.selectedThread
        let boardState = viewModel.effectiveSwarmBoardState(for: resolvedParent)
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if !entries.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(Color.indigo)
                            Text(L("Subagents (\(entries.count))", "Subagent (\(entries.count))"))
                                .font(.ui(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.difText2)
                        }

                        ForEach(entries) { entry in
                            let resolvedCID = viewModel.resolveSubagentThreadID(
                                parentThreadID: resolvedParent?.id,
                                subagentID: entry.id,
                                childThreadID: entry.childThreadID
                            )
                            let liveActivity = viewModel.subagentLiveActivity(
                                parentThreadID: resolvedParent?.id,
                                subagentID: entry.id,
                                childThreadID: entry.childThreadID,
                                childSessionID: entry.childSessionID,
                                status: entry.status
                            )
                            let canPreview = resolvedCID != nil
                                || !(entry.childSessionID ?? "").isEmpty
                                || !(entry.prompt ?? "").isEmpty
                                || !(entry.resultText ?? "").isEmpty
                                || !(entry.errorMessage ?? "").isEmpty
                            Button {
                                viewModel.presentSubagentSessionPreview(from: entry, parentThread: resolvedParent)
                            } label: {
                                HStack(spacing: 5) {
                                    AlmaSubagentStatusIcon(
                                        status: entry.status,
                                        liveActivity: liveActivity,
                                        size: 11
                                    )
                                    Text(entry.title)
                                        .font(.ui(size: 11, weight: .medium))
                                        .foregroundStyle(Color.difText)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(21))
                                .liquidGlassControl(entry.status.isActive ? .accent : .neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canPreview)
                            .difHelp({
                                let base = entry.role.map { "\($0) · \(entry.title)" } ?? entry.title
                                return entry.status.isActive ? "\(base) · \(liveActivity.detailDescription)" : base
                            }())
                        }
                    } else if let boardState {
                        HStack(spacing: 4) {
                            Image(systemName: "person.3.sequence.fill")
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(Color.indigo)
                            Text(boardState.title?.isEmpty == false ? boardState.title! : "Swarm")
                                .font(.ui(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.difText2)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if let boardState {
                let isSwarmActive = boardState.isRunning(in: resolvedParent)
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        viewModel.toggleSwarmBoardDrawer()
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isSwarmActive {
                            AlmaWorkingDotGrid(phase: .triangleMorph, tint: .indigo)
                        } else {
                            Image(systemName: "bubble.left.and.text.bubble.right.fill")
                                .font(.ui(size: 10, weight: .semibold))
                        }
                        Text(L("Swarm Board", "Swarm 论坛"))
                            .font(.ui(size: 10.5, weight: .semibold))
                        if !boardState.messages.isEmpty {
                            Text("\(boardState.messages.count)")
                                .font(.code(9.5, weight: .bold))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.difChip))
                        }
                    }
                    .foregroundStyle(viewModel.isSwarmBoardDrawerPresented ? Color.difAccent : Color.difText)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(21))
                    .liquidGlassControl(viewModel.isSwarmBoardDrawerPresented ? .accent : .neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .difHelp(L("Toggle Swarm Board forum drawer", "切换 Swarm Board 论坛抽屉"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

/// Read-only Liquid Glass footer replacing the composer when inspecting an autonomous `.subagent` thread.
struct AgentSubagentFooterBar: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let subagentThread: AgentThreadRecord

    var body: some View {
        let meta = subagentThread.subagentMetadata
        let status = meta?.status ?? (subagentThread.isRunning ? .running : .completed)
        let liveActivity = AlmaSubagentLiveActivity.resolve(status: status, childThread: subagentThread)
        let modelName = meta?.modelID
            ?? subagentThread.modelSelection.modelID
            ?? subagentThread.modelSelection.provider.displayName
        return HStack(spacing: 8) {
            AlmaSubagentStatusIcon(
                status: status,
                liveActivity: liveActivity,
                size: 13
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(subagentThread.title)
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                    if let role = meta?.role, !role.isEmpty, role != subagentThread.title {
                        Text(role)
                            .font(.code(10))
                            .foregroundStyle(Color.indigo)
                    }
                    Text(modelName)
                        .font(.code(10))
                        .foregroundStyle(Color.difText3)
                }
                Text(status.isActive
                    ? L("Subagent runs autonomously under the parent conversation", "Subagent 正在父会话调度下独立运行")
                    : L("Subagent session archive · Read-only inspector", "Subagent 会话详情（只读）"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
            }

            Spacer(minLength: 6)

            if let parentID = subagentThread.parentThreadID {
                Button {
                    viewModel.onSelectThread?(parentID)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left")
                            .font(.ui(size: 10.5, weight: .bold))
                        Text(L("Back to Parent", "返回主会话"))
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 10)
                    .frame(height: UI.s(26))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Return to parent conversation", "返回父会话"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .almaGlassPanel(status.isActive ? .subagentRunning : .subagent, cornerRadius: 12)
    }
}

/// Passive AppKit local click observer firing on any mouseDown inside the attached conversation surface bounds,
/// including clicks handled directly by AppKit `NSTextView`s or SwiftUI `Button`s.
struct AgentSurfaceClickMonitorBridge: NSViewRepresentable {
    var onMouseDown: @MainActor () -> Void

    func makeNSView(context: Context) -> AgentSurfaceClickMonitorNSView {
        let view = AgentSurfaceClickMonitorNSView()
        view.onMouseDown = onMouseDown
        return view
    }

    func updateNSView(_ nsView: AgentSurfaceClickMonitorNSView, context: Context) {
        nsView.onMouseDown = onMouseDown
    }
}

final class AgentSurfaceClickMonitorNSView: NSView {
    var onMouseDown: (@MainActor () -> Void)?
    nonisolated(unsafe) private var monitor: Any?

    static func shouldTrigger(
        locationInView: CGPoint,
        bounds: CGRect,
        sameWindow: Bool,
        isHidden: Bool
    ) -> Bool {
        guard sameWindow, !isHidden, !bounds.isEmpty else { return false }
        return bounds.contains(locationInView)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let win = self.window else { return event }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                if Self.shouldTrigger(
                    locationInView: localPoint,
                    bounds: self.bounds,
                    sameWindow: event.window === win,
                    isHidden: self.isHiddenOrHasHiddenAncestor
                ) {
                    Task { @MainActor [weak self] in
                        self?.onMouseDown?()
                    }
                }
                return event
            }
        } else if window == nil, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
