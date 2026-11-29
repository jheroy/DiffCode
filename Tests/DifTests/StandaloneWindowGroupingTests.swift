import XCTest
@testable import DifKit

@MainActor
final class StandaloneWindowGroupingTests: XCTestCase {
    private func makeProject(
        id: UUID = UUID(),
        name: String,
        branch: String = "main",
        path: String,
        isWorktree: Bool = false,
        parentID: UUID? = nil,
        customIconData: Data? = nil
    ) -> WorkspaceProjectItem {
        WorkspaceProjectItem(
            id: id,
            name: name,
            branch: branch,
            path: path,
            isWorktree: isWorktree,
            parentID: parentID,
            customIconData: customIconData
        )
    }

    private func makeThread(
        id: UUID = UUID(),
        title: String,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        worktreePath: String? = nil
    ) -> AgentThreadRecord {
        AgentThreadRecord(
            id: id,
            title: title,
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath
        )
    }

    func testHidesProjectsWithZeroUnsettledThreads() {
        let iconData = Data([0x89, 0x50, 0x4E, 0x47])
        let idleA = makeProject(name: "IdleA", path: "/repos/idle-a")
        let idleB = makeProject(name: "IdleB", path: "/repos/idle-b")
        let activeC = makeProject(name: "ActiveC", path: "/repos/active-c", customIconData: iconData)

        let threadC = makeThread(title: "Fix sidebar", projectID: activeC.id)

        let groups = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [idleA, activeC, idleB],
            unsettledThreads: [threadC],
            filter: ""
        )

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.project?.id, activeC.id)
        XCTAssertEqual(groups.first?.project?.customIconData, iconData)
        XCTAssertEqual(groups.first?.title, "ActiveC")
        XCTAssertEqual(groups.first?.threads.map(\.id), [threadC.id])
    }

    func testNestsDirectWorktreeIDAndCanonicalPathMatchesUnderRootProject() {
        let rootA = makeProject(name: "RepoA", branch: "main", path: "/workspace/repo-a")
        let wtA = makeProject(
            name: "repo-a-feat",
            branch: "feat/glass",
            path: "/workspace/repo-a/.worktrees/feat-glass",
            isWorktree: true,
            parentID: rootA.id
        )
        let rootB = makeProject(name: "RepoB", branch: "main", path: "/workspace/repo-b")

        let directThread = makeThread(title: "Direct thread", projectID: rootA.id)
        let childWorktreeIDThread = makeThread(
            title: "Child worktree via ID",
            projectID: wtA.id,
            worktreePath: wtA.path
        )
        let canonicalWorktreePathThread = makeThread(
            title: "Child worktree via canonical path",
            projectID: nil,
            worktreePath: "/workspace/repo-a/.worktrees/./feat-glass/"
        )
        let repoRootFallbackThread = makeThread(
            title: "Unlisted worktree via repoRoot fallback",
            projectID: UUID(), // stale/missing ID should fall back to path matching
            repoRootPath: "/workspace/repo-a/",
            worktreePath: "/workspace/repo-a/.worktrees/unlisted"
        )
        let threadB = makeThread(title: "Repo B task", projectID: rootB.id)

        let groups = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [rootA, wtA, rootB],
            unsettledThreads: [
                directThread,
                childWorktreeIDThread,
                canonicalWorktreePathThread,
                repoRootFallbackThread,
                threadB,
            ],
            filter: ""
        )

        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].project?.id, rootA.id)
        XCTAssertEqual(
            groups[0].threads.map(\.id),
            [directThread.id, childWorktreeIDThread.id, canonicalWorktreePathThread.id, repoRootFallbackThread.id]
        )
        XCTAssertEqual(groups[1].project?.id, rootB.id)
        XCTAssertEqual(groups[1].threads.map(\.id), [threadB.id])
    }

    func testDetachedFallbackAppearsOnlyWhenUnmatchedThreadsExist() {
        let root = makeProject(name: "Repo", path: "/workspace/repo")
        let matched = makeThread(title: "Matched", projectID: root.id)
        let orphaned = makeThread(
            title: "Orphaned task",
            projectID: nil,
            repoRootPath: "/unknown/repo",
            worktreePath: ""
        )

        let withoutOrphan = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [root],
            unsettledThreads: [matched],
            filter: ""
        )
        XCTAssertEqual(withoutOrphan.count, 1)
        XCTAssertFalse(withoutOrphan[0].isDetached)

        let withOrphan = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [root],
            unsettledThreads: [matched, orphaned],
            filter: ""
        )
        XCTAssertEqual(withOrphan.count, 2)
        XCTAssertEqual(withOrphan[0].project?.id, root.id)
        XCTAssertTrue(withOrphan[1].isDetached)
        XCTAssertNil(withOrphan[1].project)
        XCTAssertEqual(withOrphan[1].threads.map(\.id), [orphaned.id])
    }

    func testFilterMatchesByThreadTitleProjectNameAndWorktreeBranch() {
        let rootA = makeProject(name: "DiffCode", branch: "main", path: "/workspace/diffcode")
        let wtA = makeProject(
            name: "wt-oauth",
            branch: "feat/oauth",
            path: "/workspace/diffcode-oauth",
            isWorktree: true,
            parentID: rootA.id
        )
        let rootB = makeProject(name: "NotesApp", branch: "main", path: "/workspace/notes")

        let tA1 = makeThread(title: "Polish glass cards", projectID: rootA.id)
        let tA2 = makeThread(title: "Token refresh", projectID: wtA.id, worktreePath: wtA.path)
        let tB1 = makeThread(title: "Polish markdown parser", projectID: rootB.id)
        let tDetached = makeThread(title: "Detached polish check")

        // Thread title filter keeps only matching threads per group.
        let byThread = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [rootA, wtA, rootB],
            unsettledThreads: [tA1, tA2, tB1, tDetached],
            filter: "polish"
        )
        XCTAssertEqual(byThread.count, 3)
        XCTAssertEqual(byThread[0].threads.map(\.id), [tA1.id])
        XCTAssertEqual(byThread[1].threads.map(\.id), [tB1.id])
        XCTAssertEqual(byThread[2].threads.map(\.id), [tDetached.id])

        // Project name filter keeps all unsettled threads belonging to that project.
        let byProject = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [rootA, wtA, rootB],
            unsettledThreads: [tA1, tA2, tB1, tDetached],
            filter: "diffcode"
        )
        XCTAssertEqual(byProject.count, 1)
        XCTAssertEqual(byProject[0].project?.id, rootA.id)
        XCTAssertEqual(byProject[0].threads.map(\.id), [tA1.id, tA2.id])

        // Child worktree branch filter matches only threads under that worktree.
        let byWorktreeBranch = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [rootA, wtA, rootB],
            unsettledThreads: [tA1, tA2, tB1, tDetached],
            filter: "feat/oauth"
        )
        XCTAssertEqual(byWorktreeBranch.count, 1)
        XCTAssertEqual(byWorktreeBranch[0].project?.id, rootA.id)
        XCTAssertEqual(byWorktreeBranch[0].threads.map(\.id), [tA2.id])

        // Unmatched query returns empty.
        let none = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [rootA, wtA, rootB],
            unsettledThreads: [tA1, tA2, tB1, tDetached],
            filter: "nonexistent-query"
        )
        XCTAssertTrue(none.isEmpty)
    }

    func testParentCycleDoesNotInfiniteLoop() {
        let id1 = UUID()
        let id2 = UUID()
        let p1 = makeProject(id: id1, name: "Cycle1", path: "/cycle/1", isWorktree: true, parentID: id2)
        let p2 = makeProject(id: id2, name: "Cycle2", path: "/cycle/2", isWorktree: true, parentID: id1)
        let thread = makeThread(title: "Loop safe", projectID: id1)

        let groups = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: [p1, p2],
            unsettledThreads: [thread],
            filter: ""
        )

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].threads.map(\.id), [thread.id])
    }
}
