import Foundation
import XCTest
@testable import DifKit

@MainActor
final class ThreadWorktreeRebindTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-wt-rebind-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func runGit(_ arguments: [String], in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = [
            "-c", "user.name=Dif Tests",
            "-c", "user.email=tests@example.invalid",
            "-c", "commit.gpgsign=false",
        ] + arguments
        process.currentDirectoryURL = dir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }

    private func makeGitRepo(named name: String = "MyDiffCode") throws -> URL {
        let repoDir = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try Data("hello\n".utf8).write(to: repoDir.appendingPathComponent("README.md"))
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "Initial commit"], in: repoDir)
        return repoDir
    }

    func testDeletedWorktreeThreadResolvesRepoRootInsteadOfFirstProjectAndFallbackBranch() throws {
        let titan = WorkspaceProjectItem(
            id: UUID(),
            name: "titan",
            branch: "main",
            path: tempRoot.appendingPathComponent("titan").path,
            isWorktree: false,
            parentID: nil
        )
        let repoDir = try makeGitRepo(named: "MyDiffCode")
        let myDiffCode = WorkspaceProjectItem(
            id: UUID(),
            name: "MyDiffCode",
            branch: "main",
            path: repoDir.path,
            isWorktree: false,
            parentID: nil
        )
        let deletedWorktreePath = tempRoot
            .appendingPathComponent("worktrees/MyDiffCode/storage_cleanup_lifecycle")
            .path

        let restoredThread = AgentThreadRecord(
            id: UUID(),
            title: "Go文件打开时自动加载LSP",
            projectID: UUID(), // Deleted worktree's former project ID
            repoRootPath: myDiffCode.path,
            worktreePath: deletedWorktreePath
        )

        let projects = [titan, myDiffCode]
        let resolvedItem = AgentWorkspaceViewModel.resolvedWorkspaceProjectItem(
            forThread: restoredThread,
            draft: nil,
            projects: projects,
            activeProjectID: titan.id,
            activeWorktreePath: titan.path,
            activeRepoRootPath: titan.path
        )
        XCTAssertEqual(resolvedItem?.id, myDiffCode.id, "Must resolve via repoRootPath instead of falling back to titan (projects.first)")

        let effectivePath = AgentWorkspaceViewModel.effectiveExistingWorkspacePath(
            worktreePath: restoredThread.worktreePath,
            repoRootPath: restoredThread.repoRootPath,
            resolvedProjectPath: resolvedItem?.path,
            isNoProject: false
        )
        XCTAssertEqual(effectivePath, myDiffCode.path, "Must fall back to existing repo path so branch refresh works")

        XCTAssertTrue(
            AgentWorkspaceViewModel.isBoundWorktreeMissingOnDisk(
                worktreePath: restoredThread.worktreePath,
                isNoProject: false
            )
        )

        let vm = AgentWorkspaceViewModel()
        vm.projectsSnapshot = projects
        vm.activeProjectID = titan.id
        vm.activeWorktreePath = titan.path
        vm.activeRepoRootPath = titan.path
        vm.threads = [restoredThread]
        vm.selectedThreadID = restoredThread.id

        XCTAssertEqual(vm.branchLabel(forThread: restoredThread), "main")
        XCTAssertEqual(vm.activeRepoOrWorktreeRoot, myDiffCode.path)
    }

    func testValidateThreadWorkspaceForRestoreDetectsDeletedWorktreeAndDeletedBranch() async throws {
        let repoDir = try makeGitRepo(named: "RepoMain")
        let wtDir = tempRoot.appendingPathComponent("wt-feature", isDirectory: true)
        try runGit(["worktree", "add", "-b", "feature/cleanup", wtDir.path], in: repoDir)

        // 1. Live linked worktree -> valid
        let liveThread = AgentThreadRecord(
            title: "Live worktree",
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: wtDir.path,
            branch: "feature/cleanup"
        )
        let liveResult = await AppStore.validateThreadWorkspaceForRestore(liveThread)
        XCTAssertEqual(liveResult, .valid)

        // 2. Deleted worktree directory -> missing
        try runGit(["worktree", "remove", "--force", wtDir.path], in: repoDir)
        let missingWTResult = await AppStore.validateThreadWorkspaceForRestore(liveThread)
        XCTAssertEqual(missingWTResult, .missing(missingPath: wtDir.path))

        // 3. Recorded branch deleted while bound to main repo -> missing
        try runGit(["branch", "-D", "feature/cleanup"], in: repoDir)
        let deletedBranchThread = AgentThreadRecord(
            title: "Deleted branch",
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            branch: "feature/cleanup"
        )
        let missingBranchResult = await AppStore.validateThreadWorkspaceForRestore(deletedBranchThread)
        XCTAssertEqual(missingBranchResult, .missing(missingPath: "feature/cleanup"))

        // 4. No-project scratch thread -> valid
        let scratchThread = AgentThreadRecord(
            title: "Scratch",
            projectID: nil,
            repoRootPath: nil,
            worktreePath: "/tmp/dif-scratch-\(UUID().uuidString.prefix(6))"
        )
        let scratchResult = await AppStore.validateThreadWorkspaceForRestore(scratchThread)
        XCTAssertEqual(scratchResult, .valid)
    }

    func testSetThreadWorktreeClearsStaleBranchAndReopensSettledThread() async throws {
        let repoDir = try makeGitRepo(named: "RepoMain")
        let targetWT = tempRoot.appendingPathComponent("wt-target", isDirectory: true)
        try runGit(["worktree", "add", "-b", "wt/target", targetWT.path], in: repoDir)

        let threadsDir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("checkpoints", isDirectory: true)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { _ in nil }
        )

        let targetProjectID = UUID()
        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Old settled thread",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: tempRoot.appendingPathComponent("deleted-wt").path,
            modelSelection: ModelSelection(),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        _ = try await engine.execute(.updateThreadMetadata(
            threadID: created.id,
            title: nil,
            updateBranch: true,
            branch: "deleted-branch",
            updateWorktreePath: false,
            worktreePath: nil
        ))
        _ = try await engine.execute(.setThreadSettled(threadID: created.id, settled: true))

        let rebound = try await engine.execute(.setThreadWorktree(
            threadID: created.id,
            projectID: targetProjectID,
            repoRootPath: repoDir.path,
            worktreePath: targetWT.path
        ))
        XCTAssertEqual(rebound.projectID, targetProjectID)
        XCTAssertEqual(rebound.worktreePath, targetWT.path)
        XCTAssertNil(rebound.branch, "Rebinding worktree must clear stale branch metadata from deleted worktree")

        let reopened = try await engine.execute(.setThreadSettled(threadID: created.id, settled: false))
        XCTAssertFalse(reopened.isSettled)

        let validation = await AppStore.validateThreadWorkspaceForRestore(reopened)
        XCTAssertEqual(validation, .valid)
    }

    func testSidebarThreadDragPayloadRoundTripAndInvalidRejection() {
        let id1 = UUID()
        let id2 = UUID()
        let encoded = SidebarThreadDragPayload.encode([id1, id2])
        XCTAssertEqual(SidebarThreadDragPayload.decode(encoded), [id1, id2])
        XCTAssertNil(SidebarThreadDragPayload.decode("arbitrary plain text"))
        XCTAssertNil(SidebarThreadDragPayload.decode(SidebarThreadDragPayload.prefix + "not-a-uuid"))
    }
}
