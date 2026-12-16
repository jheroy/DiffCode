import XCTest
@testable import DifKit

final class SidebarSubagentTreeTests: XCTestCase {
    private func makeThread(
        id: UUID = UUID(),
        title: String,
        origin: AgentThreadOrigin = .chat,
        parentThreadID: UUID? = nil,
        spawnedByThreadID: UUID? = nil,
        isRunning: Bool = false,
        isArchived: Bool = false,
        settled: Bool = false,
        latestTurnStatus: AgentTurnStatus? = nil,
        subagentStatus: AgentSubagentStatus? = nil,
        providerSubagentID: String? = nil,
        childSessionID: String? = nil,
        turns: [AgentTurnRecord] = [],
        createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> AgentThreadRecord {
        let meta: AgentSubagentMetadata? = origin == .subagent
            ? AgentSubagentMetadata(
                providerSubagentID: providerSubagentID ?? "sub-\(id.uuidString.prefix(6))",
                childSessionID: childSessionID,
                role: "worker",
                status: subagentStatus ?? (isRunning ? .running : .completed)
            )
            : nil
        return AgentThreadRecord(
            id: id,
            title: title,
            origin: origin,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            turns: turns,
            isArchived: isArchived,
            isRunning: isRunning,
            latestTurnStatus: latestTurnStatus ?? turns.last?.status,
            createdAt: createdAt,
            updatedAt: updatedAt,
            settledOverride: settled ? .settled : nil,
            settledAt: settled ? updatedAt : nil,
            parentThreadID: parentThreadID,
            spawnedByThreadID: spawnedByThreadID,
            subagentMetadata: meta
        )
    }

    @MainActor
    func testChildOrderingPlacesRunningWaitingPendingBeforeCompletedSettledFailedCancelled() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = makeThread(title: "Main Session", isRunning: true, createdAt: base, updatedAt: base)

        let completedSub = makeThread(
            title: "Completed Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(1)
        )
        let settledSub = makeThread(
            title: "Settled Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            settled: true,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(2)
        )
        let failedSub = makeThread(
            title: "Failed Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            latestTurnStatus: .failed("boom"),
            subagentStatus: .failed,
            createdAt: base.addingTimeInterval(3)
        )
        let cancelledSub = makeThread(
            title: "Cancelled Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            latestTurnStatus: .cancelled,
            subagentStatus: .cancelled,
            createdAt: base.addingTimeInterval(4)
        )
        let completedCLI = makeThread(
            title: "Completed CLI Child",
            origin: .chat,
            spawnedByThreadID: parent.id,
            isRunning: false,
            turns: [AgentTurnRecord(userMessage: "go", status: .completed, startedAt: base, finishedAt: base)],
            createdAt: base.addingTimeInterval(5)
        )
        let runningSub = makeThread(
            title: "Running Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(10)
        )
        let waitingSub = makeThread(
            title: "Waiting Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            latestTurnStatus: .waitingApproval,
            subagentStatus: .waiting,
            createdAt: base.addingTimeInterval(11)
        )
        let pendingCLI = makeThread(
            title: "Pending CLI Child",
            origin: .chat,
            spawnedByThreadID: parent.id,
            isRunning: false,
            turns: [],
            createdAt: base.addingTimeInterval(12)
        )
        let runningCLI = makeThread(
            title: "Running CLI Child",
            origin: .chat,
            spawnedByThreadID: parent.id,
            isRunning: true,
            latestTurnStatus: .running,
            createdAt: base.addingTimeInterval(13)
        )

        // Exclusions: empty idle sideChat and archived children must never appear in the child tree,
        // while active/non-empty sideChats appear nested under their parent thread.
        let emptySideChat = makeThread(
            title: "Side Chat",
            origin: .sideChat,
            parentThreadID: parent.id,
            isRunning: false,
            turns: [],
            createdAt: base.addingTimeInterval(14)
        )
        let activeSideChat = makeThread(
            title: "Side Chat: Auth review",
            origin: .sideChat,
            parentThreadID: parent.id,
            isRunning: true,
            latestTurnStatus: .running,
            createdAt: base.addingTimeInterval(14.5)
        )
        let archivedSub = makeThread(
            title: "Archived Subagent",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            isArchived: true,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(15)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [
            parent,
            completedSub, settledSub, failedSub, cancelledSub, completedCLI,
            runningSub, waitingSub, pendingCLI, runningCLI,
            emptySideChat, activeSideChat, archivedSub
        ]

        let children = vm.sidebarChildThreads(for: parent.id)
        XCTAssertEqual(children.count, 10)
        XCTAssertFalse(children.contains(where: { $0.threadID == emptySideChat.id }))
        XCTAssertFalse(children.contains(where: { $0.threadID == archivedSub.id }))
        let sideItem = children.first(where: { $0.threadID == activeSideChat.id })
        XCTAssertEqual(sideItem?.isSideChat, true)
        XCTAssertEqual(sideItem?.title, "Auth review")

        let firstTerminalIndex = children.firstIndex(where: { !$0.isActive })
        let lastActiveIndex = children.lastIndex(where: { $0.isActive })
        XCTAssertNotNil(firstTerminalIndex)
        XCTAssertNotNil(lastActiveIndex)
        XCTAssertLessThan(lastActiveIndex!, firstTerminalIndex!)

        let activeIDs = children.filter(\.isActive).compactMap(\.threadID)
        XCTAssertEqual(activeIDs, [runningSub.id, waitingSub.id, pendingCLI.id, runningCLI.id, activeSideChat.id])

        let terminalIDs = children.filter { !$0.isActive }.compactMap(\.threadID)
        XCTAssertEqual(terminalIDs, [completedSub.id, settledSub.id, failedSub.id, cancelledSub.id, completedCLI.id])

        let summary = try? XCTUnwrap(vm.sidebarActiveThreads.first(where: { $0.id == parent.id }))
        XCTAssertEqual(summary?.subagentCount, 10)
        XCTAssertEqual(summary?.activeSubagentCount, 5)
    }

    @MainActor
    func testDeduplicatesThreadBackedAndLegacySubagentEntries() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let parentID = UUID()
        let matchedChild = makeThread(
            title: "Matched Child",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            providerSubagentID: "sub-matched",
            createdAt: now.addingTimeInterval(1)
        )
        let turn = AgentTurnRecord(
            userMessage: "Run subagents",
            items: [
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "sub-matched",
                        title: "Matched Child",
                        role: "worker",
                        agentType: "explore",
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: matchedChild.id,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                ),
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "sub-legacy-running",
                        title: "Legacy Running",
                        role: "verifier",
                        agentType: "verify",
                        modelID: nil,
                        status: .running,
                        prompt: "verify",
                        resultText: nil,
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                )
            ],
            status: .running,
            startedAt: now
        )
        let parent = makeThread(
            id: parentID,
            title: "Parent",
            isRunning: true,
            turns: [turn],
            createdAt: now,
            updatedAt: now
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, matchedChild]

        let children = vm.sidebarChildThreads(for: parent.id)
        XCTAssertEqual(children.count, 2)
        // Legacy running entry must sort ahead of matched completed child
        XCTAssertEqual(children.map(\.title), ["Legacy Running", "Matched Child"])
        XCTAssertTrue(children[0].isActive)
        XCTAssertFalse(children[1].isActive)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.subagentCount, 2)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.activeSubagentCount, 1)
    }

    @MainActor
    func testExpansionToggleAndProjectsHeightAccounting() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = makeThread(title: "Parent", isRunning: true, createdAt: base)
        let child = makeThread(
            title: "Child",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(1)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, child]
        // Active child auto-expands its parent by default
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // Manual toggle collapses it and overrides automatic expansion
        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // Selecting a child thread auto-expands its parent, and manual toggle can collapse it again
        vm.selectedThreadID = child.id
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))
        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        let collapsedHeight = SidebarView.projectsHeight(
            count: 1,
            available: 900,
            chosen: nil,
            room: 800,
            dividerHeight: 6,
            activeThreadCount: 1,
            expandedSubagentRowCount: 0
        )
        let expandedHeight = SidebarView.projectsHeight(
            count: 1,
            available: 900,
            chosen: nil,
            room: 800,
            dividerHeight: 6,
            activeThreadCount: 1,
            expandedSubagentRowCount: 2
        )
        let expectedDelta = 2 * (SidebarView.childThreadRowHeight + SidebarView.rowSpacing)
        XCTAssertEqual(expandedHeight - collapsedHeight, expectedDelta, accuracy: 0.5)

        XCTAssertGreaterThan(
            SidebarTreeGeometry.subagentChildIndent(ownerDepth: 0, isWorktreeOwner: false),
            SidebarTreeGeometry.subagentTrunkX(ownerDepth: 0, isWorktreeOwner: false)
        )
        XCTAssertGreaterThan(
            SidebarTreeGeometry.subagentTrunkX(ownerDepth: 0, isWorktreeOwner: true),
            SidebarTreeGeometry.sessionIndent(ownerDepth: 0, isWorktreeOwner: true)
        )
    }

    @MainActor
    func testUnhydratedStubCopyAndArchivedChildSubagentCountConsistency() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let parentID = UUID()
        let archivedSubID = UUID()
        let activeCLIID = UUID()

        let archivedSub = makeThread(
            id: archivedSubID,
            title: "Archived Subagent",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            isArchived: true,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            providerSubagentID: "sub-archived",
            createdAt: now.addingTimeInterval(1)
        )
        let activeCLI = makeThread(
            id: activeCLIID,
            title: "Active CLI Child",
            origin: .chat,
            spawnedByThreadID: parentID,
            isRunning: true,
            latestTurnStatus: .running,
            createdAt: now.addingTimeInterval(2)
        )
        let hydratedParent = makeThread(
            id: parentID,
            title: "Parent",
            isRunning: true,
            turns: [
                AgentTurnRecord(
                    userMessage: "Turn 1",
                    items: [
                        AgentTurnItem(
                            createdAt: now,
                            kind: .subagent(
                                id: "sub-archived",
                                title: "Archived Subagent",
                                role: "worker",
                                agentType: "explore",
                                modelID: nil,
                                status: .completed,
                                prompt: "p",
                                resultText: "r",
                                errorMessage: nil,
                                childThreadID: archivedSubID,
                                childSessionID: nil,
                                usage: nil,
                                durationMs: nil
                            )
                        ),
                        AgentTurnItem(
                            createdAt: now,
                            kind: .subagent(
                                id: "sub-legacy-live",
                                title: "Legacy Live",
                                role: "worker",
                                agentType: "explore",
                                modelID: nil,
                                status: .running,
                                prompt: "p2",
                                resultText: nil,
                                errorMessage: nil,
                                childThreadID: nil,
                                childSessionID: nil,
                                usage: nil,
                                durationMs: nil
                            )
                        )
                    ],
                    assistantMarkdown: "Ok",
                    status: .running,
                    startedAt: now
                )
            ],
            createdAt: now,
            updatedAt: now
        )

        // Hydrated parent: archivedSub is excluded from both tree and summary count (1 legacy + 1 CLI = 2)
        let vm = AgentWorkspaceViewModel()
        vm.threads = [hydratedParent, archivedSub, activeCLI]
        XCTAssertEqual(vm.sidebarChildThreads(for: parentID).count, 2)
        XCTAssertEqual(vm.sidebarActiveThreads.first(where: { $0.id == parentID })?.subagentCount, 2)
        XCTAssertEqual(vm.sidebarActiveThreads.first(where: { $0.id == parentID })?.activeSubagentCount, 2)

        // Unhydrated parent stub: indexedSubagentCount=2, minus 1 archivedSub, plus 1 activeCLI = 2
        let parentStub = AgentThreadRecord(indexEntry: ThreadIndexEntry(record: hydratedParent))
        XCTAssertFalse(parentStub.isBodyHydrated)
        XCTAssertEqual(SessionReference(thread: parentStub).turnCount, 1)

        vm.threads = [parentStub, archivedSub, activeCLI]
        let stubSummary = vm.sidebarActiveThreads.first(where: { $0.id == parentID })
        XCTAssertEqual(stubSummary?.subagentCount, 2)
        XCTAssertEqual(stubSummary?.activeSubagentCount, 2)
    }

    @MainActor
    func testForkTreeNestingCollapsePersistenceAndCycleProtection() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var root = makeThread(title: "Root", createdAt: base, updatedAt: base)
        var fork1 = makeThread(title: "Fork 1", createdAt: base.addingTimeInterval(10), updatedAt: base.addingTimeInterval(50))
        fork1.forkedFromThreadID = root.id
        fork1.usedNativeFork = true
        var fork2 = makeThread(title: "Fork 2", createdAt: base.addingTimeInterval(20), updatedAt: base.addingTimeInterval(30))
        fork2.forkedFromThreadID = root.id
        var nestedFork = makeThread(title: "Nested Fork", createdAt: base.addingTimeInterval(25), updatedAt: base.addingTimeInterval(60))
        nestedFork.forkedFromThreadID = fork1.id
        var detachedFork = makeThread(title: "Detached Fork", createdAt: base.addingTimeInterval(5), updatedAt: base.addingTimeInterval(5))
        detachedFork.forkedFromThreadID = UUID()

        // ThreadIndexEntry preserves fork lineage across unhydrated stubs
        let fork1Stub = AgentThreadRecord(indexEntry: ThreadIndexEntry(record: fork1))
        XCTAssertEqual(fork1Stub.forkedFromThreadID, root.id)
        XCTAssertEqual(fork1Stub.usedNativeFork, true)

        let vm = AgentWorkspaceViewModel()
        vm.threads = [root, fork1Stub, fork2, nestedFork, detachedFork]
        let nodes = SidebarForkTree.buildNodes(from: vm.sidebarActiveThreads)
        XCTAssertEqual(nodes.map(\.thread.id), [root.id, fork1.id, nestedFork.id, fork2.id, detachedFork.id])
        XCTAssertEqual(nodes[0].forkDepth, 0)
        XCTAssertEqual(nodes[0].forkDescendantCount, 3)
        XCTAssertTrue(nodes[0].hasVisibleForkChildren)
        XCTAssertEqual(nodes[1].forkDepth, 1)
        XCTAssertTrue(nodes[1].hasFollowingSiblingFork)
        XCTAssertEqual(nodes[2].forkDepth, 2)
        XCTAssertEqual(nodes[2].continuingForkTrunkDepths, [0])
        XCTAssertEqual(nodes[3].forkDepth, 1)
        XCTAssertFalse(nodes[3].hasFollowingSiblingFork)
        XCTAssertTrue(nodes[4].isDetachedFork)

        // Collapse root forks -> hides descendants; selecting nestedFork auto-expands ancestors
        vm.toggleSidebarForkExpansion(for: root.id)
        let collapsedNodes = SidebarForkTree.buildNodes(
            from: vm.sidebarActiveThreads,
            collapsedParentIDs: vm.collapsedSidebarForkParentIDs
        )
        XCTAssertEqual(collapsedNodes.map(\.thread.id), [root.id, detachedFork.id])
        XCTAssertTrue(collapsedNodes[0].isForkCollapsed)
        vm.selectedThreadID = nestedFork.id
        XCTAssertFalse(vm.collapsedSidebarForkParentIDs.contains(root.id))

        // Cycle protection: A -> B -> A must not infinite loop
        var cycA = makeThread(title: "CycA", createdAt: base)
        var cycB = makeThread(title: "CycB", createdAt: base.addingTimeInterval(1))
        cycA.forkedFromThreadID = cycB.id
        cycB.forkedFromThreadID = cycA.id
        root.updatedAt = base
        let cycleNodes = SidebarForkTree.buildNodes(from: [SidebarThreadSummary(from: cycA), SidebarThreadSummary(from: cycB)])
        XCTAssertEqual(cycleNodes.count, 2)
    }

    @MainActor
    func testSidebarSummaryPopulatesForkSourceTitleAndForkOriginGating() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let root = makeThread(title: "Root Architecture", createdAt: base, updatedAt: base)
        var activeFork = makeThread(title: "Fork A", createdAt: base.addingTimeInterval(10), updatedAt: base.addingTimeInterval(10))
        activeFork.forkedFromThreadID = root.id
        var detachedFork = makeThread(title: "Orphan Fork", createdAt: base.addingTimeInterval(20), updatedAt: base.addingTimeInterval(20))
        detachedFork.forkedFromThreadID = UUID()
        var settledFork = makeThread(
            title: "Settled Fork",
            settled: true,
            createdAt: base.addingTimeInterval(30),
            updatedAt: base.addingTimeInterval(30)
        )
        settledFork.forkedFromThreadID = root.id

        let vm = AgentWorkspaceViewModel()
        vm.threads = [root, activeFork, detachedFork, settledFork]

        XCTAssertNil(vm.sidebarActiveThreads.first(where: { $0.id == root.id })?.forkSourceTitle)
        XCTAssertEqual(vm.sidebarActiveThreads.first(where: { $0.id == activeFork.id })?.forkSourceTitle, "Root Architecture")
        XCTAssertNil(vm.sidebarActiveThreads.first(where: { $0.id == detachedFork.id })?.forkSourceTitle)
        XCTAssertEqual(vm.sidebarSettledThreads.first(where: { $0.id == settledFork.id })?.forkSourceTitle, "Root Architecture")

        XCTAssertTrue(AgentWorkspaceViewModel.supportsForking(origin: .chat))
        XCTAssertTrue(AgentWorkspaceViewModel.supportsForking(origin: .review))
        XCTAssertTrue(AgentWorkspaceViewModel.supportsForking(origin: .grouping))
        XCTAssertFalse(AgentWorkspaceViewModel.supportsForking(origin: .subagent))
        XCTAssertFalse(AgentWorkspaceViewModel.supportsForking(origin: .sideChat))
    }

    @MainActor
    func testDeletedAndArchivedSubagentsNeverReviveAsLegacyItems() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let parentID = UUID()
        let deletedChildID = UUID()

        let archivedByProvider = makeThread(
            title: "Archived By Provider ID",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            isArchived: true,
            subagentStatus: .completed,
            providerSubagentID: "provider-archived-1",
            createdAt: now.addingTimeInterval(1)
        )
        let archivedBySession = makeThread(
            title: "Archived By Session ID",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            isArchived: true,
            subagentStatus: .completed,
            providerSubagentID: "different-provider-id",
            childSessionID: "session-archived-1",
            createdAt: now.addingTimeInterval(2)
        )

        let turn = AgentTurnRecord(
            userMessage: "Spawn subagents",
            items: [
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "sub-deleted",
                        title: "Deleted Thread Backed",
                        role: "worker",
                        agentType: "explore",
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: deletedChildID,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                ),
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "provider-archived-1",
                        title: "Archived Provider Match",
                        role: "worker",
                        agentType: "explore",
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                ),
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "legacy-session-match",
                        title: "Archived Session Match",
                        role: "worker",
                        agentType: "explore",
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: "session-archived-1",
                        usage: nil,
                        durationMs: nil
                    )
                ),
                AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "true-legacy-1",
                        title: "True Legacy Entry",
                        role: "verifier",
                        agentType: "verify",
                        modelID: nil,
                        status: .completed,
                        prompt: "check",
                        resultText: "ok",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                )
            ],
            status: .completed,
            startedAt: now,
            finishedAt: now
        )
        let parent = makeThread(
            id: parentID,
            title: "Parent",
            turns: [turn],
            createdAt: now,
            updatedAt: now
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, archivedByProvider, archivedBySession]

        let children = vm.sidebarChildThreads(for: parentID)
        XCTAssertEqual(children.map(\.title), ["True Legacy Entry"])
        XCTAssertNil(children.first?.threadID)
        XCTAssertEqual(vm.sidebarActiveThreads.first(where: { $0.id == parentID })?.subagentCount, 1)

        // Direct guard: legacy items must never retain a dead childThreadID.
        let syntheticEntry = AgentThreadRecord.SubagentEntry(
            id: "legacy-dead-ref",
            title: "Dead Ref",
            role: "worker",
            agentType: nil,
            modelID: nil,
            status: .completed,
            prompt: nil,
            resultText: nil,
            errorMessage: nil,
            childThreadID: UUID(),
            childSessionID: nil,
            usage: nil,
            durationMs: nil,
            turnID: turn.id
        )
        let legacyItem = SidebarChildThreadItem(legacyEntry: syntheticEntry, parentThread: parent)
        XCTAssertNil(legacyItem.threadID)
    }

    @MainActor
    func testUnhydratedStubActiveSubagentDeductionAndLiveNativePreference() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let parentID = UUID()
        let archivedActiveSubID = UUID()

        let archivedActiveSub = makeThread(
            id: archivedActiveSubID,
            title: "Archived Active Subagent",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: true,
            isArchived: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            providerSubagentID: "sub-arch-active",
            createdAt: now.addingTimeInterval(1)
        )
        let hydratedWithArchivedActive = makeThread(
            id: parentID,
            title: "Parent A",
            turns: [
                AgentTurnRecord(
                    userMessage: "go",
                    items: [
                        AgentTurnItem(
                            createdAt: now,
                            kind: .subagent(
                                id: "sub-arch-active",
                                title: "Archived Active Subagent",
                                role: "worker",
                                agentType: nil,
                                modelID: nil,
                                status: .running,
                                prompt: nil,
                                resultText: nil,
                                errorMessage: nil,
                                childThreadID: archivedActiveSubID,
                                childSessionID: nil,
                                usage: nil,
                                durationMs: nil
                            )
                        ),
                        AgentTurnItem(
                            createdAt: now,
                            kind: .subagent(
                                id: "sub-legacy-done",
                                title: "Legacy Done",
                                role: "worker",
                                agentType: nil,
                                modelID: nil,
                                status: .completed,
                                prompt: nil,
                                resultText: "done",
                                errorMessage: nil,
                                childThreadID: nil,
                                childSessionID: nil,
                                usage: nil,
                                durationMs: nil
                            )
                        )
                    ],
                    status: .running,
                    startedAt: now
                )
            ],
            createdAt: now,
            updatedAt: now
        )
        let stubA = AgentThreadRecord(indexEntry: ThreadIndexEntry(record: hydratedWithArchivedActive))

        let vm = AgentWorkspaceViewModel()
        vm.threads = [stubA, archivedActiveSub]
        let summaryA = vm.sidebarActiveThreads.first(where: { $0.id == parentID })
        XCTAssertEqual(summaryA?.subagentCount, 1)
        XCTAssertEqual(summaryA?.activeSubagentCount, 0)

        // When all live native subagents exist in memory and are completed, prefer live count (0) over stale stub active count (1).
        let parent2ID = UUID()
        let liveSubID = UUID()
        let hydratedParent2 = makeThread(
            id: parent2ID,
            title: "Parent B",
            turns: [
                AgentTurnRecord(
                    userMessage: "go",
                    items: [
                        AgentTurnItem(
                            createdAt: now,
                            kind: .subagent(
                                id: "sub-live",
                                title: "Live Sub",
                                role: "worker",
                                agentType: nil,
                                modelID: nil,
                                status: .running,
                                prompt: nil,
                                resultText: nil,
                                errorMessage: nil,
                                childThreadID: liveSubID,
                                childSessionID: nil,
                                usage: nil,
                                durationMs: nil
                            )
                        )
                    ],
                    status: .running,
                    startedAt: now
                )
            ],
            createdAt: now,
            updatedAt: now
        )
        let stubB = AgentThreadRecord(indexEntry: ThreadIndexEntry(record: hydratedParent2))
        let completedLiveSub = makeThread(
            id: liveSubID,
            title: "Live Sub",
            origin: .subagent,
            parentThreadID: parent2ID,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            providerSubagentID: "sub-live",
            createdAt: now.addingTimeInterval(1)
        )
        vm.threads = [stubB, completedLiveSub]
        let summaryB = vm.sidebarActiveThreads.first(where: { $0.id == parent2ID })
        XCTAssertEqual(summaryB?.subagentCount, 1)
        XCTAssertEqual(summaryB?.activeSubagentCount, 0)
    }

    @MainActor
    func testDeepForkTrunkContinuityAndCycleDetectionPreservesDescendants() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let root = makeThread(title: "Root", createdAt: base, updatedAt: base)
        var f1 = makeThread(title: "F1", createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1))
        f1.forkedFromThreadID = root.id
        var f2a = makeThread(title: "F2a", createdAt: base.addingTimeInterval(2), updatedAt: base.addingTimeInterval(2))
        f2a.forkedFromThreadID = f1.id
        var f2b = makeThread(title: "F2b", createdAt: base.addingTimeInterval(3), updatedAt: base.addingTimeInterval(3))
        f2b.forkedFromThreadID = f1.id
        var f3 = makeThread(title: "F3", createdAt: base.addingTimeInterval(4), updatedAt: base.addingTimeInterval(4))
        f3.forkedFromThreadID = f2a.id

        let vm = AgentWorkspaceViewModel()
        vm.threads = [root, f1, f2a, f2b, f3]
        let deepNodes = SidebarForkTree.buildNodes(from: vm.sidebarActiveThreads)
        XCTAssertEqual(deepNodes.map(\.thread.id), [root.id, f1.id, f2a.id, f3.id, f2b.id])
        XCTAssertEqual(deepNodes[2].forkDepth, 2)
        XCTAssertTrue(deepNodes[2].hasFollowingSiblingFork)
        XCTAssertTrue(deepNodes[2].hasVisibleForkChildren)
        XCTAssertEqual(deepNodes[3].forkDepth, 3)
        XCTAssertEqual(deepNodes[3].continuingForkTrunkDepths, [1])

        // Cycle A <-> B with valid descendant C -> B must only break the cycle back-edge and never detach C.
        var cycA = makeThread(title: "CycA", createdAt: base, updatedAt: base)
        var cycB = makeThread(title: "CycB", createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1))
        var validChild = makeThread(title: "ValidChild", createdAt: base.addingTimeInterval(2), updatedAt: base.addingTimeInterval(2))
        cycA.forkedFromThreadID = cycB.id
        cycB.forkedFromThreadID = cycA.id
        validChild.forkedFromThreadID = cycB.id

        let orderings: [[SidebarThreadSummary]] = [
            [SidebarThreadSummary(from: cycA), SidebarThreadSummary(from: cycB), SidebarThreadSummary(from: validChild)],
            [SidebarThreadSummary(from: validChild), SidebarThreadSummary(from: cycA), SidebarThreadSummary(from: cycB)],
            [SidebarThreadSummary(from: cycB), SidebarThreadSummary(from: validChild), SidebarThreadSummary(from: cycA)]
        ]
        for input in orderings {
            let nodes = SidebarForkTree.buildNodes(from: input)
            XCTAssertEqual(nodes.count, 3)
            let childNode = try? XCTUnwrap(nodes.first(where: { $0.thread.id == validChild.id }))
            let parentNode = try? XCTUnwrap(nodes.first(where: { $0.thread.id == cycB.id }))
            XCTAssertEqual(childNode?.isDetachedFork, false)
            XCTAssertEqual(childNode?.forkDepth, (parentNode?.forkDepth ?? -99) + 1)
            XCTAssertEqual(childNode?.forkFamilyRootID, parentNode?.forkFamilyRootID)
        }
    }

    @MainActor
    func testSelectingSubagentUnderCollapsedForkAncestorExpandsForkAncestors() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let root = makeThread(title: "Root", createdAt: base, updatedAt: base)
        var fork1 = makeThread(title: "Fork 1", createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1))
        fork1.forkedFromThreadID = root.id
        var fork2 = makeThread(title: "Fork 2", createdAt: base.addingTimeInterval(2), updatedAt: base.addingTimeInterval(2))
        fork2.forkedFromThreadID = fork1.id
        let sub = makeThread(
            title: "Nested Subagent",
            origin: .subagent,
            parentThreadID: fork2.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(3),
            updatedAt: base.addingTimeInterval(3)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [root, fork1, fork2, sub]
        vm.toggleSidebarForkExpansion(for: root.id)
        vm.toggleSidebarForkExpansion(for: fork1.id)
        vm.toggleSidebarSubagentExpansion(for: fork2.id)
        XCTAssertTrue(vm.collapsedSidebarForkParentIDs.contains(root.id))
        XCTAssertTrue(vm.collapsedSidebarForkParentIDs.contains(fork1.id))
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(fork2.id))

        vm.selectedThreadID = sub.id
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(fork2.id))
        XCTAssertFalse(vm.collapsedSidebarForkParentIDs.contains(fork1.id))
        XCTAssertFalse(vm.collapsedSidebarForkParentIDs.contains(root.id))
    }

    @MainActor
    func testActiveChildOfSettledOrArchivedParentRemainsVisibleInSidebarActiveThreads() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let activeParent = makeThread(title: "Active Parent", isRunning: true, createdAt: base, updatedAt: base)
        let normalRunningChild = makeThread(
            title: "Normal Running Sub",
            origin: .subagent,
            parentThreadID: activeParent.id,
            isRunning: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(1)
        )

        let settledParent = makeThread(
            title: "Settled Parent",
            settled: true,
            createdAt: base.addingTimeInterval(2),
            updatedAt: base.addingTimeInterval(2)
        )
        let runningSubOfSettled = makeThread(
            title: "Running Sub Of Settled",
            origin: .subagent,
            parentThreadID: settledParent.id,
            isRunning: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(3)
        )
        let completedSubOfSettled = makeThread(
            title: "Completed Sub Of Settled",
            origin: .subagent,
            parentThreadID: settledParent.id,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(4)
        )

        let archivedParent = makeThread(
            title: "Archived Parent",
            isArchived: true,
            createdAt: base.addingTimeInterval(5),
            updatedAt: base.addingTimeInterval(5)
        )
        let waitingCLIChildOfArchived = makeThread(
            title: "Waiting CLI Child",
            origin: .chat,
            spawnedByThreadID: archivedParent.id,
            isRunning: false,
            latestTurnStatus: .waitingApproval,
            createdAt: base.addingTimeInterval(6)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [
            activeParent, normalRunningChild,
            settledParent, runningSubOfSettled, completedSubOfSettled,
            archivedParent, waitingCLIChildOfArchived
        ]

        // Normal child under active parent stays nested under parent, not promoted.
        XCTAssertFalse(vm.sidebarActiveThreads.contains(where: { $0.id == normalRunningChild.id }))
        XCTAssertEqual(vm.sidebarChildThreads(for: activeParent.id).map(\.threadID), [normalRunningChild.id])

        // Active children of settled/archived parents surface in sidebarActiveThreads and pass SidebarView grouping.
        let promotedSub = vm.sidebarActiveThreads.first(where: { $0.id == runningSubOfSettled.id })
        let promotedCLI = vm.sidebarActiveThreads.first(where: { $0.id == waitingCLIChildOfArchived.id })
        XCTAssertEqual(promotedSub?.isPromotedOrphanChild, true)
        XCTAssertEqual(promotedCLI?.isPromotedOrphanChild, true)
        XCTAssertFalse(vm.sidebarActiveThreads.contains(where: { $0.id == completedSubOfSettled.id }))

        let unlinkedVisible = SidebarView.unlinkedActiveThreadSummaries(projects: [], threads: vm.sidebarActiveThreads)
        XCTAssertTrue(unlinkedVisible.contains(where: { $0.id == runningSubOfSettled.id }))
        XCTAssertTrue(unlinkedVisible.contains(where: { $0.id == waitingCLIChildOfArchived.id }))

        // Once the child completes, it leaves sidebarActiveThreads.
        var finishedSub = runningSubOfSettled
        finishedSub.isRunning = false
        finishedSub.latestTurnStatus = .completed
        finishedSub.subagentMetadata?.status = .completed
        vm.threads = [
            activeParent, normalRunningChild,
            settledParent, finishedSub, completedSubOfSettled,
            archivedParent, waitingCLIChildOfArchived
        ]
        XCTAssertFalse(vm.sidebarActiveThreads.contains(where: { $0.id == finishedSub.id }))
    }

    @MainActor
    func testTwoLevelOrphanActiveChildrenDoNotDuplicateTopLevelPromotion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let settledParent = makeThread(title: "Settled P", settled: true, createdAt: base)
        let activeC1 = makeThread(
            title: "Active C1",
            origin: .subagent,
            parentThreadID: settledParent.id,
            isRunning: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(2)
        )
        let activeC2 = makeThread(
            title: "Active C2",
            origin: .subagent,
            parentThreadID: activeC1.id,
            isRunning: true,
            latestTurnStatus: .running,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(4)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [settledParent, activeC1, activeC2]

        // C1 is promoted to top-level active list; C2 nests under C1 and must NOT also be promoted.
        XCTAssertTrue(vm.sidebarActiveThreads.contains(where: { $0.id == activeC1.id }))
        XCTAssertFalse(vm.sidebarActiveThreads.contains(where: { $0.id == activeC2.id }))
        XCTAssertEqual(vm.sidebarChildThreads(for: activeC1.id).map(\.threadID), [activeC2.id])
    }

    @MainActor
    func testRelativeTimeLabelUsesJustNowUnderOneMinuteAndUpdatesAcrossMinutes() {
        let now = Date(timeIntervalSince1970: 1_700_000_600)
        let justNowExpected = L("Just now", "刚刚")

        XCTAssertEqual(SidebarView.relativeTimeLabel(for: now, now: now), justNowExpected)
        XCTAssertEqual(SidebarView.relativeTimeLabel(for: now.addingTimeInterval(2), now: now), justNowExpected)
        XCTAssertEqual(SidebarView.relativeTimeLabel(for: now.addingTimeInterval(-59), now: now), justNowExpected)

        let oneMinuteAgo = SidebarView.relativeTimeLabel(for: now.addingTimeInterval(-60), now: now)
        XCTAssertNotEqual(oneMinuteAgo, justNowExpected)
        XCTAssertFalse(oneMinuteAgo.contains("0秒钟后"))
        XCTAssertFalse(oneMinuteAgo.contains("in 0 seconds"))

        let tenMinutesAgo = SidebarView.relativeTimeLabel(for: now.addingTimeInterval(-600), now: now)
        XCTAssertNotEqual(tenMinutesAgo, oneMinuteAgo)
        XCTAssertNotEqual(tenMinutesAgo, justNowExpected)
    }

    @MainActor
    func testLegacySubagentEntryPreservesOwnFinishedTimestampInsteadOfParentUpdatedAt() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parentID = UUID()
        let subStart = base.addingTimeInterval(10)
        let turn = AgentTurnRecord(
            userMessage: "run subagents",
            items: [
                AgentTurnItem(
                    createdAt: subStart,
                    kind: .subagent(
                        id: "sub-with-duration",
                        title: "Sub With Duration",
                        role: "worker",
                        agentType: nil,
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "ok",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: 30_000
                    )
                ),
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(20),
                    kind: .subagent(
                        id: "sub-without-duration",
                        title: "Sub Without Duration",
                        role: "worker",
                        agentType: nil,
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "ok",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                )
            ],
            status: .completed,
            startedAt: base,
            finishedAt: base.addingTimeInterval(90)
        )
        let parent = makeThread(
            id: parentID,
            title: "Parent",
            turns: [turn],
            createdAt: base,
            updatedAt: base.addingTimeInterval(600)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent]
        let children = vm.sidebarChildThreads(for: parentID)
        XCTAssertEqual(children.count, 2)
        XCTAssertEqual(children[0].updatedAt, subStart.addingTimeInterval(30))
        XCTAssertEqual(children[1].updatedAt, base.addingTimeInterval(90))
        XCTAssertNotEqual(children[0].updatedAt, parent.updatedAt)
        XCTAssertNotEqual(children[1].updatedAt, parent.updatedAt)
    }

    @MainActor
    func testCompletedChildThreadPrefersFinishedAtOverLaterUpdatedAt() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let finishedAt = base.addingTimeInterval(45)
        let laterTouch = base.addingTimeInterval(600)
        let parentID = UUID()

        var child = makeThread(
            title: "Completed Child",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            createdAt: base,
            updatedAt: laterTouch
        )
        child.subagentMetadata?.finishedAt = finishedAt

        let item = SidebarChildThreadItem(from: child, parentThreadID: parentID)
        XCTAssertEqual(item.updatedAt, finishedAt)
    }

    @MainActor
    func testMultiTurnCompletedChildThreadUsesLatestTurnFinishedAtOverStaleMetadata() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let turn1Finished = base.addingTimeInterval(30)
        let turn2Finished = base.addingTimeInterval(300)
        let parentID = UUID()

        var child = makeThread(
            title: "Multi-turn Child",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            turns: [
                AgentTurnRecord(userMessage: "t1", status: .completed, startedAt: base, finishedAt: turn1Finished),
                AgentTurnRecord(userMessage: "t2", status: .completed, startedAt: base.addingTimeInterval(240), finishedAt: turn2Finished)
            ],
            createdAt: base,
            updatedAt: turn2Finished
        )
        child.subagentMetadata?.finishedAt = turn1Finished

        let item = SidebarChildThreadItem(from: child, parentThreadID: parentID)
        XCTAssertEqual(item.updatedAt, turn2Finished)
    }

    @MainActor
    func testUnhydratedSubagentStubRestoresLatestTurnFinishedAtFromIndexEntry() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let finishedAt = base.addingTimeInterval(75)
        let laterUpdatedAt = base.addingTimeInterval(900)
        let parentID = UUID()

        var fullChild = makeThread(
            title: "Indexed Subagent",
            origin: .subagent,
            parentThreadID: parentID,
            isRunning: false,
            latestTurnStatus: .completed,
            subagentStatus: .completed,
            providerSubagentID: "sub-indexed",
            turns: [
                AgentTurnRecord(userMessage: "work", status: .completed, startedAt: base, finishedAt: finishedAt)
            ],
            createdAt: base,
            updatedAt: laterUpdatedAt
        )
        fullChild.subagentMetadata?.finishedAt = finishedAt

        let indexEntry = ThreadIndexEntry(record: fullChild)
        let stub = AgentThreadRecord(indexEntry: indexEntry)
        XCTAssertFalse(stub.isBodyHydrated)
        XCTAssertEqual(stub.subagentMetadata?.finishedAt, finishedAt)

        let item = SidebarChildThreadItem(from: stub, parentThreadID: parentID)
        XCTAssertEqual(item.updatedAt, finishedAt)
    }

    @MainActor
    func testSubagentEntryDefaultEqualityAndMultiItemDurationDoesNotOvershoot() {
        let turnID = UUID()
        let entryA = AgentThreadRecord.SubagentEntry(
            id: "s1",
            title: "Worker",
            role: nil,
            agentType: nil,
            modelID: nil,
            status: .completed,
            prompt: nil,
            resultText: nil,
            errorMessage: nil,
            childThreadID: nil,
            childSessionID: nil,
            usage: nil,
            durationMs: 10_000,
            turnID: turnID
        )
        let entryB = AgentThreadRecord.SubagentEntry(
            id: "s1",
            title: "Worker",
            role: nil,
            agentType: nil,
            modelID: nil,
            status: .completed,
            prompt: nil,
            resultText: nil,
            errorMessage: nil,
            childThreadID: nil,
            childSessionID: nil,
            usage: nil,
            durationMs: 10_000,
            turnID: turnID
        )
        XCTAssertEqual(entryA, entryB)
        XCTAssertEqual(entryA.hashValue, entryB.hashValue)
        XCTAssertNil(entryA.createdAt)
        XCTAssertNil(entryA.updatedAt)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let turn = AgentTurnRecord(
            userMessage: "go",
            items: [
                AgentTurnItem(
                    createdAt: base,
                    kind: .subagent(
                        id: "dup-sub",
                        title: "Worker",
                        role: nil,
                        agentType: nil,
                        modelID: nil,
                        status: .running,
                        prompt: nil,
                        resultText: nil,
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: nil
                    )
                ),
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(30),
                    kind: .subagent(
                        id: "dup-sub",
                        title: "Worker",
                        role: nil,
                        agentType: nil,
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: 30_000
                    )
                )
            ],
            status: .completed,
            startedAt: base,
            finishedAt: base.addingTimeInterval(60)
        )
        let parent = makeThread(title: "Parent", turns: [turn], createdAt: base, updatedAt: base.addingTimeInterval(600))
        let resolved = parent.subagentEntries.first(where: { $0.id == "dup-sub" })
        XCTAssertEqual(resolved?.createdAt, base)
        XCTAssertEqual(resolved?.updatedAt, base.addingTimeInterval(30))
    }

    @MainActor
    func testRelativeTimeLabelIsCalendarIndependentAndClampsExtremeIntervals() {
        let febDate = Date(timeIntervalSince1970: 1_709_251_200) // 2024-03-01 00:00:00 UTC
        let augDate = Date(timeIntervalSince1970: 1_725_148_800) // 2024-09-01 00:00:00 UTC
        let thirtyDays: TimeInterval = 30 * 24 * 60 * 60

        let labelA = SidebarView.relativeTimeLabel(for: febDate.addingTimeInterval(-thirtyDays), now: febDate)
        let labelB = SidebarView.relativeTimeLabel(for: augDate.addingTimeInterval(-thirtyDays), now: augDate)
        XCTAssertEqual(labelA, labelB)

        let extremeLabel = SidebarView.relativeTimeLabel(for: Date.distantPast, now: Date.distantFuture)
        XCTAssertFalse(extremeLabel.isEmpty)
        XCTAssertNotEqual(extremeLabel, L("Just now", "刚刚"))
    }

    @MainActor
    func testSideChatRememberedAcrossThreadDraftAndWorktreeSwitchesUntilExplicitClose() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parentA = makeThread(title: "Parent A", createdAt: base)
        let parentB = makeThread(title: "Parent B", createdAt: base.addingTimeInterval(1))
        let sideA = makeThread(
            title: "Side Chat: 2FA check",
            origin: .sideChat,
            parentThreadID: parentA.id,
            turns: [
                AgentTurnRecord(
                    userMessage: "Check 2FA",
                    status: .completed,
                    startedAt: base.addingTimeInterval(2),
                    finishedAt: base.addingTimeInterval(3)
                )
            ],
            createdAt: base.addingTimeInterval(2)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parentA, parentB, sideA]

        // 1. Open parentA and its side chat (minimized to orb)
        vm.selectRealThread(parentA.id)
        vm.activeSideChatThreadID = sideA.id
        vm.isSideChatMinimizedToOrb = true

        // 2. Switch to parentB -> sideA hides, remembered for parentA
        vm.selectRealThread(parentB.id)
        XCTAssertNil(vm.activeSideChatThreadID)
        XCTAssertFalse(vm.isSideChatMinimizedToOrb)

        // 3. Switch back to parentA -> sideA and orb state restore automatically
        vm.selectRealThread(parentA.id)
        XCTAssertEqual(vm.activeSideChatThreadID, sideA.id)
        XCTAssertTrue(vm.isSideChatMinimizedToOrb)

        // 4. Switch to a draft -> sideA hides; return to parentA -> restores
        let draft = AgentDraftThread(
            id: UUID(),
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            createNewWorktree: false,
            baseBranch: nil,
            draftText: "hello",
            pendingAttachments: [],
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default,
            personaID: nil,
            createdAt: base,
            updatedAt: base
        )
        vm.draftThreads = [draft]
        vm.selectDraft(draft.id)
        XCTAssertNil(vm.activeSideChatThreadID)
        vm.selectRealThread(parentA.id)
        XCTAssertEqual(vm.activeSideChatThreadID, sideA.id)

        // 5. Worktree switch clears active selection -> sideA hides; return to parentA -> restores
        vm.clearActiveSelectionForWorktreeSwitch()
        XCTAssertNil(vm.activeSideChatThreadID)
        vm.selectRealThread(parentA.id)
        XCTAssertEqual(vm.activeSideChatThreadID, sideA.id)

        // 6. Explicit close clears remembered state so returning later does NOT reopen it
        vm.closeSideChat()
        XCTAssertNil(vm.activeSideChatThreadID)
        vm.selectRealThread(parentB.id)
        vm.selectRealThread(parentA.id)
        XCTAssertNil(vm.activeSideChatThreadID)

        // 7. Pending side chat draft is also remembered across switches
        let pendingDraft = PendingSideChatDraft(
            id: UUID(),
            parentThreadID: parentA.id,
            quote: "selected quote",
            personaID: nil
        )
        vm.pendingSideChatDraft = pendingDraft
        vm.selectRealThread(parentB.id)
        XCTAssertNil(vm.pendingSideChatDraft)
        vm.selectRealThread(parentA.id)
        XCTAssertEqual(vm.pendingSideChatDraft?.id, pendingDraft.id)

        // 8. beginNewDraft suspends side chat and returning to parentA restores it
        vm.beginNewDraft(
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default,
            personaID: nil
        )
        XCTAssertNil(vm.pendingSideChatDraft)
        XCTAssertNil(vm.activeSideChatThreadID)
        vm.selectRealThread(parentA.id)
        XCTAssertEqual(vm.pendingSideChatDraft?.id, pendingDraft.id)

        // 9. Deleting parent clears remembered entry keyed by parentID
        vm.selectRealThread(parentB.id)
        vm.forgetRememberedSideChat(threadID: parentA.id)
        vm.selectRealThread(parentA.id)
        XCTAssertNil(vm.pendingSideChatDraft)
    }

    @MainActor
    func testSideChatLivenessExclusionTitleFallbackAndOrphanPromotion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let runningParent = makeThread(
            title: "Running Parent",
            isRunning: true,
            latestTurnStatus: .running,
            turns: [
                AgentTurnRecord(
                    userMessage: "main task",
                    status: .running,
                    startedAt: base
                )
            ],
            createdAt: base,
            updatedAt: base
        )
        let runningSide = makeThread(
            title: "旁聊：  ",
            origin: .sideChat,
            parentThreadID: runningParent.id,
            isRunning: true,
            latestTurnStatus: .running,
            turns: [
                AgentTurnRecord(
                    userMessage: "先帮我解释这个状态机",
                    status: .running,
                    startedAt: base.addingTimeInterval(5)
                )
            ],
            createdAt: base.addingTimeInterval(5),
            updatedAt: base.addingTimeInterval(10)
        )
        let settledParent = makeThread(
            title: "Settled Parent",
            isSettled: true,
            createdAt: base.addingTimeInterval(1)
        )
        let orphanRunningSide = makeThread(
            title: "Side Chat: Orphan Run",
            origin: .sideChat,
            parentThreadID: settledParent.id,
            isRunning: true,
            latestTurnStatus: .running,
            createdAt: base.addingTimeInterval(6)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [runningParent, runningSide, settledParent, orphanRunningSide]

        // 1. Running side chat falls back to first userMessage when title & quote are empty/placeholder
        let children = vm.sidebarChildThreads(for: runningParent.id)
        XCTAssertEqual(children.first?.title, "先帮我解释这个状态机")

        // 2. Running side chat must NOT inflate parent's liveness activeSubagentCount
        let liveness = vm.resolvedRunLiveness(for: runningParent)
        XCTAssertEqual(liveness?.activeSubagentCount, 0)

        // 3. Activating side chat auto-expands its parent in sidebar
        vm.activeSideChatThreadID = runningSide.id
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(runningParent.id))

        // 4. Running side chat under a settled parent is promoted to active list so it stays visible
        XCTAssertTrue(vm.sidebarActiveThreads.contains(where: { $0.id == orphanRunningSide.id && $0.isPromotedOrphanChild }))

        // 5. Archived side chat is hidden from activeSideChatThread
        var archivedSide = runningSide
        archivedSide.isArchived = true
        vm.threads = [runningParent, archivedSide]
        XCTAssertNil(vm.activeSideChatThread)
    }

    @MainActor
    func testAutoExpandCollapseByActiveChildAndManualOverridePrecedence() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = makeThread(title: "Parent", isRunning: false, createdAt: base)
        var child = makeThread(
            title: "Child",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(1)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, child]
        // 1. No active child -> auto-collapsed
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // 2. Child becomes active -> auto-expanded
        child.isRunning = true
        child.subagentMetadata?.status = .running
        vm.threads = [parent, child]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // 3. Child finishes -> auto-collapsed
        child.isRunning = false
        child.subagentMetadata?.status = .completed
        vm.threads = [parent, child]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // 4. Manual expand takes precedence even with no active children and after active child completes
        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))
        child.isRunning = true
        child.subagentMetadata?.status = .running
        vm.threads = [parent, child]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))
        child.isRunning = false
        child.subagentMetadata?.status = .completed
        vm.threads = [parent, child]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // 5. Manual collapse takes precedence even when a new active child starts
        vm.toggleSidebarSubagentExpansion(for: parent.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))
        let secondChild = makeThread(
            title: "Second Active Child",
            origin: .subagent,
            parentThreadID: parent.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(2)
        )
        vm.threads = [parent, child, secondChild]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent.id))

        // 6. Nested grandchild active state drives both nested parent and top-level parent when not manually overridden
        let parent2 = makeThread(title: "Parent 2", isRunning: false, createdAt: base.addingTimeInterval(3))
        let midChild = makeThread(
            title: "Mid Child",
            origin: .subagent,
            parentThreadID: parent2.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(4)
        )
        var grandChild = makeThread(
            title: "Grand Child",
            origin: .subagent,
            parentThreadID: midChild.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(5)
        )
        vm.threads = [parent2, midChild, grandChild]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent2.id))
        XCTAssertFalse(vm.collapsedNestedChildParentIDs.contains(midChild.id))

        grandChild.isRunning = false
        grandChild.subagentMetadata?.status = .completed
        vm.threads = [parent2, midChild, grandChild]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent2.id))
        XCTAssertTrue(vm.collapsedNestedChildParentIDs.contains(midChild.id))

        // Manual nested expand stays expanded even when grandchild is inactive
        vm.toggleNestedChildExpansion(for: midChild.id)
        XCTAssertFalse(vm.collapsedNestedChildParentIDs.contains(midChild.id))
        vm.threads = [parent2, midChild, grandChild]
        XCTAssertFalse(vm.collapsedNestedChildParentIDs.contains(midChild.id))
    }

    @MainActor
    func testReviewRegressionCasesForSubagentAutoExpansion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Minimizing a finished side chat to orb lets parent auto-collapse,
        //    and switching away/back via selectRealThread does not clobber manual collapse override.
        let parent1 = makeThread(title: "Parent 1", isRunning: false, createdAt: base)
        let otherParent = makeThread(title: "Other Parent", isRunning: false, createdAt: base.addingTimeInterval(1))
        var sideChat = AgentThreadRecord(
            title: "Side Chat: Inspect",
            origin: .sideChat,
            turns: [AgentTurnRecord(userMessage: "Check this", status: .completed)],
            isRunning: false,
            latestTurnStatus: .completed,
            createdAt: base.addingTimeInterval(2),
            updatedAt: base.addingTimeInterval(2),
            parentThreadID: parent1.id
        )
        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent1, otherParent, sideChat]
        vm.selectedThreadID = parent1.id
        vm.activeSideChatThreadID = sideChat.id
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent1.id))

        // Minimize to orb -> parent auto-collapses because side chat is inactive and no longer selected in sidebar
        vm.isSideChatMinimizedToOrb = true
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent1.id))

        // Manually expand then collapse while side chat is active so manual override = false is recorded
        sideChat.isRunning = true
        sideChat.latestTurnStatus = .running
        vm.threads = [parent1, otherParent, sideChat]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent1.id))
        vm.toggleSidebarSubagentExpansion(for: parent1.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent1.id))

        // Switch away to otherParent and back to parent1 via selectRealThread (restores minimized side chat)
        vm.selectRealThread(otherParent.id)
        vm.selectRealThread(parent1.id)
        XCTAssertTrue(vm.isSideChatMinimizedToOrb)
        XCTAssertEqual(vm.activeSideChatThreadID, sideChat.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent1.id))

        // 2. Archived side chat / archived child does not lock parent expanded
        let parent2 = makeThread(title: "Parent 2", isRunning: false, createdAt: base.addingTimeInterval(3))
        var archivedChild = makeThread(
            title: "Archived Child",
            origin: .subagent,
            parentThreadID: parent2.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(4)
        )
        let visibleInactiveChild = makeThread(
            title: "Visible Done Child",
            origin: .subagent,
            parentThreadID: parent2.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(5)
        )
        let archivedSide = AgentThreadRecord(
            title: "Side Chat: Archived",
            origin: .sideChat,
            turns: [AgentTurnRecord(userMessage: "Old", status: .completed)],
            isArchived: true,
            isRunning: false,
            latestTurnStatus: .completed,
            createdAt: base.addingTimeInterval(6),
            updatedAt: base.addingTimeInterval(6),
            parentThreadID: parent2.id
        )
        archivedChild.isArchived = true
        vm.threads = [parent2, archivedChild, visibleInactiveChild, archivedSide]
        vm.selectedThreadID = archivedChild.id
        vm.isSideChatMinimizedToOrb = false
        vm.activeSideChatThreadID = archivedSide.id
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent2.id))

        // 3. Unhydrated top-level parent with subagentCount > 0 keeps manual expansion across refreshes/selection changes
        let unhydratedParent = AgentThreadRecord(
            title: "Unhydrated Parent",
            origin: .chat,
            isRunning: false,
            createdAt: base.addingTimeInterval(7),
            updatedAt: base.addingTimeInterval(7),
            isBodyHydrated: false,
            indexedSubagentCount: 2,
            indexedActiveSubagentCount: 0
        )
        let unrelated = makeThread(title: "Unrelated", isRunning: false, createdAt: base.addingTimeInterval(8))
        vm.threads = [unhydratedParent, unrelated]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(unhydratedParent.id))
        vm.toggleSidebarSubagentExpansion(for: unhydratedParent.id)
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(unhydratedParent.id))
        vm.selectedThreadID = unrelated.id
        vm.threads = [unhydratedParent, unrelated]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(unhydratedParent.id))

        // 4. Clearing/archiving all children prunes stale manual collapse override so future active child auto-expands
        let parent4 = makeThread(title: "Parent 4", isRunning: false, createdAt: base.addingTimeInterval(9))
        let oldActiveChild = makeThread(
            title: "Old Active Child",
            origin: .subagent,
            parentThreadID: parent4.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(10)
        )
        vm.threads = [parent4, oldActiveChild]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent4.id))
        vm.toggleSidebarSubagentExpansion(for: parent4.id)
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent4.id))
        // Remove all children
        vm.threads = [parent4]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(parent4.id))
        // Spawn a fresh active child -> should auto-expand again
        let freshActiveChild = makeThread(
            title: "Fresh Active Child",
            origin: .subagent,
            parentThreadID: parent4.id,
            isRunning: true,
            subagentStatus: .running,
            createdAt: base.addingTimeInterval(11)
        )
        vm.threads = [parent4, freshActiveChild]
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(parent4.id))

        // 5. Selecting a deeply nested grandchild only puts top-level parent in expandedSidebarSubagentParentIDs
        //    and leaves intermediate nested parent out of collapsedNestedChildParentIDs
        let topParent = makeThread(title: "Top Parent", isRunning: false, createdAt: base.addingTimeInterval(12))
        let midParent = makeThread(
            title: "Mid Parent",
            origin: .subagent,
            parentThreadID: topParent.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(13)
        )
        let grandChild = makeThread(
            title: "Grand Child",
            origin: .subagent,
            parentThreadID: midParent.id,
            isRunning: false,
            subagentStatus: .completed,
            createdAt: base.addingTimeInterval(14)
        )
        vm.threads = [topParent, midParent, grandChild]
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(topParent.id))
        XCTAssertTrue(vm.collapsedNestedChildParentIDs.contains(midParent.id))

        vm.selectedThreadID = grandChild.id
        XCTAssertTrue(vm.expandedSidebarSubagentParentIDs.contains(topParent.id))
        XCTAssertFalse(vm.expandedSidebarSubagentParentIDs.contains(midParent.id))
        XCTAssertFalse(vm.collapsedNestedChildParentIDs.contains(midParent.id))
    }
}
