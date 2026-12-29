import XCTest
@testable import DifKit

final class WorktreeTests: XCTestCase {
    private var base: URL!
    private var repo: URL!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-worktree-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        repo = base.appendingPathComponent("titan")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, "init", "-q", "-b", "main")
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try git(repo, "add", "README.md")
        try git(repo, "commit", "-q", "-m", "Initial commit")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func git(_ directory: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-c", "user.name=Dif Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func testAddWorktreeCreatesNewBranchAndDirectory() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "tree1")
        try await Git.addWorktree(in: repo, at: destination, branch: "tree1", createBranch: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        let worktrees = await Git.worktrees(in: repo)
        XCTAssertEqual(worktrees.count, 2)
        XCTAssertEqual(canonical(worktrees[1].path), canonical(destination.path))
        XCTAssertEqual(worktrees[1].branch, "refs/heads/tree1")

        let status = try await Git.status(in: destination)
        XCTAssertEqual(status.branch, "tree1")
    }

    func testAddWorktreeCreatesNewBranchFromBaseRef() async throws {
        try git(repo, "checkout", "-q", "-b", "base-branch")
        try Data("base\n".utf8).write(to: repo.appendingPathComponent("base.txt"))
        try git(repo, "add", "base.txt")
        try git(repo, "commit", "-q", "-m", "Base commit")
        let baseOID = try await Git.runString(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(repo, "checkout", "-q", "main")

        let destination = Git.defaultWorktreeURL(for: repo, branch: "feature/from-base")
        try await Git.addWorktree(in: repo, at: destination, branch: "feature/from-base", createBranch: true, baseRef: "base-branch")

        let wtOID = try await Git.runString(["rev-parse", "HEAD"], in: destination).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(wtOID, baseOID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("base.txt").path))
    }

    func testAddWorktreeChecksOutExistingBranch() async throws {
        try git(repo, "branch", "existing-feature")
        let destination = Git.defaultWorktreeURL(for: repo, branch: "existing-feature")

        try await Git.addWorktree(in: repo, at: destination, branch: "existing-feature", createBranch: false)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        let worktrees = await Git.worktrees(in: repo)
        XCTAssertTrue(worktrees.contains { canonical($0.path) == canonical(destination.path) && $0.branch == "refs/heads/existing-feature" })
        let status = try await Git.status(in: destination)
        XCTAssertEqual(status.branch, "existing-feature")
    }

    func testRemoveCleanWorktree() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "clean-wt")
        try await Git.addWorktree(in: repo, at: destination, branch: "clean-wt", createBranch: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        try await Git.removeWorktree(in: repo, at: destination, force: false)

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let worktrees = await Git.worktrees(in: repo)
        XCTAssertEqual(worktrees.count, 1)
        XCTAssertEqual(canonical(worktrees[0].path), canonical(repo.path))
    }

    func testRemoveDirtyWorktreeRejectsWithoutForceAndSucceedsWithForce() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "dirty-wt")
        try await Git.addWorktree(in: repo, at: destination, branch: "dirty-wt", createBranch: true)
        try Data("modified\n".utf8).write(to: destination.appendingPathComponent("README.md"))
        try Data("untracked\n".utf8).write(to: destination.appendingPathComponent("notes.txt"))

        do {
            try await Git.removeWorktree(in: repo, at: destination, force: false)
            XCTFail("Expected git worktree remove without --force to fail for dirty worktree")
        } catch let failure as Git.Failure {
            XCTAssertTrue(Git.worktreeRemoveNeedsForce(failure.message), "Unexpected git error: \(failure.message)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        try await Git.removeWorktree(in: repo, at: destination, force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let worktrees = await Git.worktrees(in: repo)
        XCTAssertEqual(worktrees.count, 1)
    }

    func testPruneWorktreesAndMainWorktreeRoot() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "prune-me")
        try await Git.addWorktree(in: repo, at: destination, branch: "prune-me", createBranch: true)

        let resolvedMain = await Git.mainWorktreeRoot(for: destination)
        XCTAssertEqual(resolvedMain.map { canonical($0.path) }, canonical(repo.path))

        try FileManager.default.removeItem(at: destination)
        let beforePrune = await Git.worktrees(in: repo)
        XCTAssertTrue(beforePrune.contains { $0.isPrunable })

        try await Git.pruneWorktrees(in: repo)
        let afterPrune = await Git.worktrees(in: repo)
        XCTAssertEqual(afterPrune.count, 1)
    }

    func testDefaultWorktreePathAndSlugGeneration() {
        XCTAssertEqual(Git.worktreeSlug(for: "tree1"), "tree1")
        XCTAssertEqual(Git.worktreeSlug(for: "alienwar"), "alienwar")
        XCTAssertEqual(Git.worktreeSlug(for: "feature/foo-bar"), "feature-foo-bar")
        XCTAssertEqual(Git.worktreeSlug(for: "fix/issue:123  test"), "fix-issue-123-test")
        XCTAssertEqual(Git.worktreeSlug(for: "  /release//v1.0/  "), "release-v1.0")
        XCTAssertEqual(Git.worktreeSlug(for: "   "), "")

        XCTAssertEqual(Git.localBranchName(forRemote: "origin/feature/x"), "feature/x")
        XCTAssertEqual(Git.localBranchName(forRemote: "main"), "main")

        XCTAssertEqual(
            Git.defaultWorktreeURL(for: URL(fileURLWithPath: "/code/titan"), branch: "tree1").path,
            "/code/titan-tree1"
        )
        XCTAssertEqual(
            Git.defaultWorktreeURL(for: URL(fileURLWithPath: "/code/war"), branch: "alienwar").path,
            "/code/war-alienwar"
        )
        XCTAssertEqual(
            Git.defaultWorktreeURL(for: URL(fileURLWithPath: "/code/app"), branch: "feature/foo-bar").path,
            "/code/app-feature-foo-bar"
        )
        XCTAssertEqual(
            Git.defaultWorktreeURL(for: URL(fileURLWithPath: "/code/app"), branch: "tree1",
                                   parentDir: URL(fileURLWithPath: "/worktrees")).path,
            "/worktrees/app-tree1"
        )
        XCTAssertEqual(
            Git.defaultWorktreeURL(for: URL(fileURLWithPath: "/code/app"), branch: "").path,
            "/code/app-worktree"
        )
    }

    @MainActor
    func testWorktreeDialogFormAutoPathAndValidation() {
        let form = WorktreeDialogForm(
            repoURL: repo,
            currentBranch: "main",
            baseRefChoices: ["main", "develop"],
            existingLocalNames: ["main", "develop"],
            existingBranchChoices: [
                .init(refName: "develop", localName: "develop", isRemote: false),
                .init(refName: "origin/release/v2", localName: "release/v2", isRemote: true),
            ]
        )

        // Initially empty new branch name is invalid.
        XCTAssertNotNil(form.branchProblem)
        XCTAssertNotNil(form.problem)

        // Typing a valid branch updates path automatically.
        form.setNewBranchName("feature/foo-bar")
        XCTAssertNil(form.branchProblem)
        XCTAssertNil(form.pathProblem)
        XCTAssertNil(form.problem)
        XCTAssertEqual(canonical(form.pathText), canonical(base.appendingPathComponent("titan-feature-foo-bar").path))

        // Duplicate local branch is rejected.
        form.setNewBranchName("main")
        XCTAssertNotNil(form.branchProblem)

        // Switching to existing branch uses its local name for default folder path.
        form.setMode(.existingBranch)
        XCTAssertNil(form.problem)
        XCTAssertEqual(canonical(form.pathText), canonical(base.appendingPathComponent("titan-develop").path))

        form.setSelectedExistingID("origin/release/v2")
        XCTAssertEqual(canonical(form.pathText), canonical(base.appendingPathComponent("titan-release-v2").path))

        // Manual edit pointing to an existing directory triggers pathProblem and stops auto-overwriting.
        form.setPathText(repo.path)
        XCTAssertNotNil(form.pathProblem)
        form.setSelectedExistingID("develop")
        XCTAssertEqual(form.pathText, repo.path)

        // Choosing a parent folder re-enables automatic folder naming inside that parent.
        let customParent = base.appendingPathComponent("custom")
        form.chooseParentFolder(customParent)
        XCTAssertEqual(canonical(form.pathText), canonical(customParent.appendingPathComponent("titan-develop").path))
        XCTAssertNil(form.pathProblem)
    }

    private func branchExists(_ name: String, in directory: URL) async -> Bool {
        (try? await Git.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], in: directory)) != nil
    }

    func testInspectAndRemoveCleanWorktreeWithMergedBranch() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "merged-feat")
        try await Git.addWorktree(in: repo, at: destination, branch: "merged-feat", createBranch: true)
        try Data("feature work\n".utf8).write(to: destination.appendingPathComponent("feature.txt"))
        try git(destination, "add", "feature.txt")
        try git(destination, "commit", "-q", "-m", "Feature commit")
        try git(repo, "merge", "-q", "merged-feat")

        // Dirty the main repository to verify inspection stays scoped to the linked work tree.
        try Data("main dirty\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("main untracked\n".utf8).write(to: repo.appendingPathComponent("main-temp.txt"))

        let inspection = await Worktree.inspectRemoval(
            worktreeURL: destination,
            repoRoot: repo,
            branchName: "merged-feat"
        )
        XCTAssertEqual(inspection.uncommittedChangeCount, 0)
        XCTAssertEqual(inspection.branchName, "merged-feat")
        XCTAssertEqual(inspection.unmergedCommitCount, 0)
        XCTAssertFalse(inspection.hasUncommittedChanges)
        XCTAssertFalse(inspection.hasUnmergedCommits)
        XCTAssertFalse(inspection.requiresForceConfirmation(deleteBranch: false))
        XCTAssertFalse(inspection.requiresForceConfirmation(deleteBranch: true))

        try await Worktree.remove(
            worktreeURL: destination,
            repoRoot: repo,
            forceWorktree: false,
            deleteBranch: "merged-feat",
            forceBranch: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let stillExists = await branchExists("merged-feat", in: repo)
        XCTAssertFalse(stillExists)
    }

    func testInspectAndForceRemoveDirtyWorktree() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "dirty-inspect")
        try await Git.addWorktree(in: repo, at: destination, branch: "dirty-inspect", createBranch: true)

        // Modified tracked file, staged new file, and untracked file -> 3 uncommitted changes.
        try Data("changed\n".utf8).write(to: destination.appendingPathComponent("README.md"))
        try Data("staged\n".utf8).write(to: destination.appendingPathComponent("staged.txt"))
        try git(destination, "add", "staged.txt")
        try Data("untracked\n".utf8).write(to: destination.appendingPathComponent("notes.txt"))

        let inspection = await Worktree.inspectRemoval(
            worktreeURL: destination,
            repoRoot: repo,
            branchName: "dirty-inspect"
        )
        XCTAssertEqual(inspection.uncommittedChangeCount, 3)
        XCTAssertTrue(inspection.hasUncommittedChanges)
        XCTAssertEqual(inspection.branchName, "dirty-inspect")
        XCTAssertEqual(inspection.unmergedCommitCount, 0)
        XCTAssertTrue(inspection.requiresForceConfirmation(deleteBranch: false))
        XCTAssertTrue(inspection.requiresForceConfirmation(deleteBranch: true))

        try await Worktree.remove(
            worktreeURL: destination,
            repoRoot: repo,
            forceWorktree: true,
            deleteBranch: "dirty-inspect",
            forceBranch: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let stillExists = await branchExists("dirty-inspect", in: repo)
        XCTAssertFalse(stillExists)
    }

    func testInspectAndForceRemoveUnmergedBranchWorktree() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "unmerged-feat")
        try await Git.addWorktree(in: repo, at: destination, branch: "unmerged-feat", createBranch: true)

        try Data("commit 1\n".utf8).write(to: destination.appendingPathComponent("one.txt"))
        try git(destination, "add", "one.txt")
        try git(destination, "commit", "-q", "-m", "Unmerged commit 1")

        try Data("commit 2\n".utf8).write(to: destination.appendingPathComponent("two.txt"))
        try git(destination, "add", "two.txt")
        try git(destination, "commit", "-q", "-m", "Unmerged commit 2")

        // Also verifies branch auto-detection when branchName is omitted.
        let inspection = await Worktree.inspectRemoval(
            worktreeURL: destination,
            repoRoot: repo,
            branchName: nil
        )
        XCTAssertEqual(inspection.uncommittedChangeCount, 0)
        XCTAssertEqual(inspection.branchName, "unmerged-feat")
        XCTAssertEqual(inspection.unmergedCommitCount, 2)
        XCTAssertFalse(inspection.hasUncommittedChanges)
        XCTAssertTrue(inspection.hasUnmergedCommits)
        XCTAssertFalse(inspection.requiresForceConfirmation(deleteBranch: false))
        XCTAssertTrue(inspection.requiresForceConfirmation(deleteBranch: true))

        // Safe delete without forceBranch removes the work tree first, then fails at `.branch` stage.
        let partialDest = Git.defaultWorktreeURL(for: repo, branch: "unmerged-partial")
        try await Git.addWorktree(in: repo, at: partialDest, branch: "unmerged-partial", createBranch: true)
        try Data("partial\n".utf8).write(to: partialDest.appendingPathComponent("p.txt"))
        try git(partialDest, "add", "p.txt")
        try git(partialDest, "commit", "-q", "-m", "Partial unmerged commit")

        do {
            try await Worktree.remove(
                worktreeURL: partialDest,
                repoRoot: repo,
                forceWorktree: false,
                deleteBranch: "unmerged-partial",
                forceBranch: false
            )
            XCTFail("Expected safe branch delete to fail for unmerged branch")
        } catch let error as Worktree.RemovalError {
            XCTAssertEqual(error.stage, .branch("unmerged-partial"))
            XCTAssertTrue(error.worktreeRemoved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: partialDest.path))
            let branchStillThere = await branchExists("unmerged-partial", in: repo)
            XCTAssertTrue(branchStillThere)
        }

        // Force delete (`git branch -D`) succeeds for worktree + unmerged branch.
        try await Worktree.remove(
            worktreeURL: destination,
            repoRoot: repo,
            forceWorktree: false,
            deleteBranch: "unmerged-feat",
            forceBranch: true
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let stillExists = await branchExists("unmerged-feat", in: repo)
        XCTAssertFalse(stillExists)
    }

    func testInspectDetachedHeadWorktree() async throws {
        let destination = base.appendingPathComponent("titan-detached")
        try git(repo, "worktree", "add", "--detach", destination.path, "HEAD")

        let inspection = await Worktree.inspectRemoval(
            worktreeURL: destination,
            repoRoot: repo,
            branchName: nil
        )
        XCTAssertNil(inspection.branchName)
        XCTAssertEqual(inspection.uncommittedChangeCount, 0)
        XCTAssertEqual(inspection.unmergedCommitCount, 0)
        XCTAssertFalse(inspection.hasUncommittedChanges)
        XCTAssertFalse(inspection.hasUnmergedCommits)
        XCTAssertFalse(inspection.requiresForceConfirmation(deleteBranch: true))
    }

    func testInspectUnmergedCommitsWithUpstreamOtherBranchAndDetachedMain() async throws {
        // 1. Upstream contains the branch's commit -> 0 unmerged; extra local commit -> 1 unmerged.
        let bareRemote = base.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: bareRemote, withIntermediateDirectories: true)
        try git(bareRemote, "init", "-q", "--bare", "-b", "main")
        try git(repo, "remote", "add", "origin", bareRemote.path)
        try git(repo, "push", "-q", "-u", "origin", "main")

        let upstreamWT = Git.defaultWorktreeURL(for: repo, branch: "pushed-feat")
        try await Git.addWorktree(in: repo, at: upstreamWT, branch: "pushed-feat", createBranch: true)
        try Data("pushed\n".utf8).write(to: upstreamWT.appendingPathComponent("pushed.txt"))
        try git(upstreamWT, "add", "pushed.txt")
        try git(upstreamWT, "commit", "-q", "-m", "Pushed commit")
        try git(upstreamWT, "push", "-q", "-u", "origin", "pushed-feat")

        let pushedInspection = await Worktree.inspectRemoval(
            worktreeURL: upstreamWT,
            repoRoot: repo,
            branchName: "pushed-feat"
        )
        XCTAssertEqual(pushedInspection.unmergedCommitCount, 0)

        try Data("local only\n".utf8).write(to: upstreamWT.appendingPathComponent("local.txt"))
        try git(upstreamWT, "add", "local.txt")
        try git(upstreamWT, "commit", "-q", "-m", "Local unpushed commit")

        let unpushedInspection = await Worktree.inspectRemoval(
            worktreeURL: upstreamWT,
            repoRoot: repo,
            branchName: "pushed-feat"
        )
        XCTAssertEqual(unpushedInspection.unmergedCommitCount, 1)

        // 2. Merged into another local branch `develop` (not `main`) -> 0 unmerged.
        try git(repo, "branch", "develop", "pushed-feat")
        let mergedIntoOther = await Worktree.inspectRemoval(
            worktreeURL: upstreamWT,
            repoRoot: repo,
            branchName: "pushed-feat"
        )
        XCTAssertEqual(mergedIntoOther.unmergedCommitCount, 0)

        // 3. Only one local branch left while main repo is on detached HEAD -> compares against main HEAD.
        try await Git.removeWorktree(in: repo, at: upstreamWT, force: false)
        try git(repo, "branch", "-D", "pushed-feat")
        try git(repo, "branch", "-D", "develop")

        let soloWT = Git.defaultWorktreeURL(for: repo, branch: "solo-feat")
        try await Git.addWorktree(in: repo, at: soloWT, branch: "solo-feat", createBranch: true)
        try Data("solo\n".utf8).write(to: soloWT.appendingPathComponent("solo.txt"))
        try git(soloWT, "add", "solo.txt")
        try git(soloWT, "commit", "-q", "-m", "Solo commit")
        try git(repo, "checkout", "-q", "--detach", "main")
        try git(repo, "branch", "-D", "main")

        let soloInspection = await Worktree.inspectRemoval(
            worktreeURL: soloWT,
            repoRoot: repo,
            branchName: "solo-feat"
        )
        XCTAssertEqual(soloInspection.unmergedCommitCount, 1)
    }

    func testCountPorcelainV1ZChangesHandlesRenamesAndSpaces() {
        let payload = Data(" M README.md\0?? new file.txt\0R  new name.txt\0old name.txt\0A  staged.swift\0".utf8)
        XCTAssertEqual(Worktree.countPorcelainV1ZChanges(payload), 4)
        XCTAssertEqual(Worktree.countPorcelainV1ZChanges(Data()), 0)
    }

    func testResolveLocalGitDirectoriesForMainRepoAndLinkedWorktree() async throws {
        let mainDirs = try XCTUnwrap(Git.resolveLocalGitDirectories(in: repo))
        XCTAssertEqual(canonical(mainDirs.gitDir.path), canonical(repo.appendingPathComponent(".git").path))
        XCTAssertEqual(canonical(mainDirs.commonDir.path), canonical(repo.appendingPathComponent(".git").path))

        let destination = Git.defaultWorktreeURL(for: repo, branch: "dirs-wt")
        try await Git.addWorktree(in: repo, at: destination, branch: "dirs-wt", createBranch: true)

        let wtDirs = try XCTUnwrap(Git.resolveLocalGitDirectories(in: destination))
        XCTAssertNotEqual(canonical(wtDirs.gitDir.path), canonical(wtDirs.commonDir.path))
        XCTAssertEqual(canonical(wtDirs.commonDir.path), canonical(repo.appendingPathComponent(".git").path))
        XCTAssertTrue(wtDirs.gitDir.path.contains("/worktrees/"))
    }

    func testFileWatcherDetectsCommitInsideLinkedWorktree() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "watch-commit-wt")
        try await Git.addWorktree(in: repo, at: destination, branch: "watch-commit-wt", createBranch: true)
        try Data("staged change\n".utf8).write(to: destination.appendingPathComponent("staged.txt"))
        try git(destination, "add", "staged.txt")

        let wtDirs = try XCTUnwrap(Git.resolveLocalGitDirectories(in: destination))
        let expectation = expectation(description: "FileWatcher reports git state change on external worktree commit")
        let lock = NSLock()
        var fulfilled = false

        let watcher = FileWatcher(
            root: destination,
            extraGitRoots: [wtDirs.gitDir, wtDirs.commonDir.appendingPathComponent("refs")]
        ) { _, gitStateChanged in
            guard gitStateChanged else { return }
            lock.lock()
            defer { lock.unlock() }
            if !fulfilled {
                fulfilled = true
                expectation.fulfill()
            }
        }
        defer { watcher.stop() }

        try await Task.sleep(for: .milliseconds(350))
        try git(destination, "commit", "-q", "-m", "Commit from external terminal")

        await fulfillment(of: [expectation], timeout: 5.0)
    }

    func testAddWorktreeRecordsBaseBranchAndPreservesAcrossRename() async throws {
        try git(repo, "checkout", "-q", "-b", "release/v1")
        try Data("v1\n".utf8).write(to: repo.appendingPathComponent("v1.txt"))
        try git(repo, "add", "v1.txt")
        try git(repo, "commit", "-q", "-m", "v1 base")
        try git(repo, "checkout", "-q", "main")

        // Explicit baseRef records `release/v1` even though main repo is on `main`.
        let wtFromRelease = Git.defaultWorktreeURL(for: repo, branch: "feat/from-release")
        try await Git.addWorktree(
            in: repo,
            at: wtFromRelease,
            branch: "feat/from-release",
            createBranch: true,
            baseRef: "release/v1"
        )
        let recorded = await Worktree.recordedBaseBranch(for: "feat/from-release", in: repo)
        XCTAssertEqual(recorded, "release/v1")
        let resolved = await Worktree.resolveBaseBranch(for: "feat/from-release", in: repo)
        XCTAssertEqual(resolved?.branch, "release/v1")
        XCTAssertEqual(resolved?.source, .recorded)

        // Renaming the branch preserves `branch.<name>.difBaseBranch` automatically via Git.
        try await Git.renameBranch("feat/from-release", to: "feat/renamed", in: repo)
        let afterRename = await Worktree.resolveBaseBranch(for: "feat/renamed", in: repo)
        XCTAssertEqual(afterRename?.branch, "release/v1")
        XCTAssertEqual(afterRename?.source, .recorded)

        // Worktree created outside DiffCode (no recorded config) falls back to the main repo's current branch.
        let externalWT = Git.defaultWorktreeURL(for: repo, branch: "external-wt")
        try git(repo, "worktree", "add", "-q", "-b", "external-wt", externalWT.path, "main")
        let fallback = await Worktree.resolveBaseBranch(for: "external-wt", in: repo)
        XCTAssertEqual(fallback?.branch, "main")
        XCTAssertEqual(fallback?.source, .mainWorktree)
    }

    func testMergeWorktreeFastForwardCleanAndDelete() async throws {
        let wt = Git.defaultWorktreeURL(for: repo, branch: "feat/clean-merge")
        try await Git.addWorktree(in: repo, at: wt, branch: "feat/clean-merge", createBranch: true)

        try Data("new feature\n".utf8).write(to: wt.appendingPathComponent("feature.txt"))
        try git(wt, "add", "feature.txt")
        try git(wt, "commit", "-q", "-m", "Add feature")

        let inspection = try await Worktree.inspectMerge(worktreeURL: wt, repoRoot: repo)
        XCTAssertEqual(inspection.sourceBranch, "feat/clean-merge")
        XCTAssertEqual(inspection.targetBranch, "main")
        XCTAssertEqual(inspection.targetSource, .recorded)
        XCTAssertEqual(inspection.commitsToMerge, 1)
        XCTAssertEqual(inspection.commits.map(\.subject), ["Add feature"])
        XCTAssertFalse(inspection.hasUncommittedChanges)
        XCTAssertEqual(inspection.targetWorktreeURL.map { canonical($0.path) }, canonical(repo.path))

        let result = try await Worktree.mergeIntoBaseBranch(
            worktreeURL: wt,
            repoRoot: repo,
            sourceBranch: "feat/clean-merge",
            targetBranch: "main"
        )
        XCTAssertEqual(result.outcome, .fastForward)
        XCTAssertTrue(result.isWorktreeClean)
        XCTAssertEqual(result.remainingUncommittedChanges, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("feature.txt").path))

        let isMerged = await Worktree.isBranchMerged("feat/clean-merge", into: "main", in: repo)
        XCTAssertTrue(isMerged)

        try await Worktree.remove(
            worktreeURL: wt,
            repoRoot: repo,
            forceWorktree: false,
            deleteBranch: "feat/clean-merge",
            forceBranch: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt.path))
    }

    func testMergeWorktreeKeepsUncommittedChangesAndReportsDirty() async throws {
        let wt = Git.defaultWorktreeURL(for: repo, branch: "feat/dirty-merge")
        try await Git.addWorktree(in: repo, at: wt, branch: "feat/dirty-merge", createBranch: true)

        try Data("committed\n".utf8).write(to: wt.appendingPathComponent("committed.txt"))
        try git(wt, "add", "committed.txt")
        try git(wt, "commit", "-q", "-m", "Committed change")
        // Leave an uncommitted untracked file in the work tree.
        try Data("wip\n".utf8).write(to: wt.appendingPathComponent("wip.txt"))

        let result = try await Worktree.mergeIntoBaseBranch(
            worktreeURL: wt,
            repoRoot: repo,
            sourceBranch: "feat/dirty-merge",
            targetBranch: "main"
        )
        XCTAssertEqual(result.outcome, .fastForward)
        XCTAssertFalse(result.isWorktreeClean)
        XCTAssertEqual(result.remainingUncommittedChanges, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("committed.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("wip.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt.appendingPathComponent("wip.txt").path))
    }

    func testMergeWorktreeIntoUncheckedOutBaseBranchFastForwardThreeWayAndConflict() async throws {
        try git(repo, "checkout", "-q", "-b", "dev")
        try Data("dev base\n".utf8).write(to: repo.appendingPathComponent("dev.txt"))
        try git(repo, "add", "dev.txt")
        try git(repo, "commit", "-q", "-m", "Dev base")

        // Create worktree off `dev`, then move main repo to `main` so `dev` is not checked out anywhere.
        let wt = Git.defaultWorktreeURL(for: repo, branch: "feat/on-dev")
        try await Git.addWorktree(in: repo, at: wt, branch: "feat/on-dev", createBranch: true, baseRef: "dev")
        try git(repo, "checkout", "-q", "main")

        // 1. Fast-forward into unchecked-out `dev`.
        try Data("ff\n".utf8).write(to: wt.appendingPathComponent("ff.txt"))
        try git(wt, "add", "ff.txt")
        try git(wt, "commit", "-q", "-m", "FF commit on dev")

        let ffInspect = try await Worktree.inspectMerge(worktreeURL: wt, repoRoot: repo)
        XCTAssertEqual(ffInspect.targetBranch, "dev")
        XCTAssertNil(ffInspect.targetWorktreeURL)
        XCTAssertEqual(ffInspect.commits.map(\.subject), ["FF commit on dev"])

        let ffResult = try await Worktree.mergeIntoBaseBranch(
            worktreeURL: wt,
            repoRoot: repo,
            sourceBranch: "feat/on-dev",
            targetBranch: "dev"
        )
        XCTAssertEqual(ffResult.outcome, .fastForward)
        XCTAssertTrue(ffResult.isWorktreeClean)
        let mainBranchAfterFF = await Worktree.currentBranch(in: repo)
        XCTAssertEqual(mainBranchAfterFF, "main")

        // 2. Diverge `dev` and `feat/on-dev` on different files -> clean 3-way merge without checkout.
        try git(repo, "checkout", "-q", "dev")
        try Data("from dev\n".utf8).write(to: repo.appendingPathComponent("dev-side.txt"))
        try git(repo, "add", "dev-side.txt")
        try git(repo, "commit", "-q", "-m", "Dev side commit")
        try git(repo, "checkout", "-q", "main")

        try Data("from feat\n".utf8).write(to: wt.appendingPathComponent("feat-side.txt"))
        try git(wt, "add", "feat-side.txt")
        try git(wt, "commit", "-q", "-m", "Feat side commit")

        let threeWayResult = try await Worktree.mergeIntoBaseBranch(
            worktreeURL: wt,
            repoRoot: repo,
            sourceBranch: "feat/on-dev",
            targetBranch: "dev"
        )
        XCTAssertEqual(threeWayResult.outcome, .merged)
        XCTAssertTrue(threeWayResult.isWorktreeClean)
        let mergedIntoDev = await Worktree.isBranchMerged("feat/on-dev", into: "dev", in: repo)
        XCTAssertTrue(mergedIntoDev)
        let mainBranchAfter3Way = await Worktree.currentBranch(in: repo)
        XCTAssertEqual(mainBranchAfter3Way, "main")

        // 3. Conflicting edit on unchecked-out `dev` surfaces structured conflict error with clean paths (no tree OID).
        try git(repo, "checkout", "-q", "dev")
        try Data("dev conflict line\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try git(repo, "add", "README.md")
        try git(repo, "commit", "-q", "-m", "Dev edits README")
        try git(repo, "checkout", "-q", "main")

        try Data("feat conflict line\n".utf8).write(to: wt.appendingPathComponent("README.md"))
        try git(wt, "add", "README.md")
        try git(wt, "commit", "-q", "-m", "Feat edits README")

        do {
            _ = try await Worktree.mergeIntoBaseBranch(
                worktreeURL: wt,
                repoRoot: repo,
                sourceBranch: "feat/on-dev",
                targetBranch: "dev"
            )
            XCTFail("Expected conflict error when merging into unchecked-out diverged branch")
        } catch let error as Worktree.MergeError {
            if case .targetNotCheckedOutWithConflicts(let branch, let paths) = error {
                XCTAssertEqual(branch, "dev")
                XCTAssertEqual(paths, ["README.md"])
            } else {
                XCTFail("Unexpected MergeError: \(error)")
            }
        }
    }

    func testMergeWorktreeHandlesTargetBranchSwitchBetweenInspectAndExecute() async throws {
        try git(repo, "checkout", "-q", "-b", "dev")
        try Data("dev\n".utf8).write(to: repo.appendingPathComponent("dev.txt"))
        try git(repo, "add", "dev.txt")
        try git(repo, "commit", "-q", "-m", "Dev commit")

        let wt = Git.defaultWorktreeURL(for: repo, branch: "feat/toctou")
        try await Git.addWorktree(in: repo, at: wt, branch: "feat/toctou", createBranch: true, baseRef: "dev")

        try Data("work\n".utf8).write(to: wt.appendingPathComponent("work.txt"))
        try git(wt, "add", "work.txt")
        try git(wt, "commit", "-q", "-m", "Worktree commit")

        // Inspect while main repo is on `dev`.
        let inspect = try await Worktree.inspectMerge(worktreeURL: wt, repoRoot: repo)
        XCTAssertEqual(inspect.targetBranch, "dev")
        XCTAssertEqual(inspect.targetWorktreeURL.map { canonical($0.path) }, canonical(repo.path))

        // Before the user confirms, main repo switches away from `dev` to `main`.
        try git(repo, "checkout", "-q", "main")

        // Merging must NOT merge into `main`; it must re-resolve live work trees and update `dev` cleanly.
        let result = try await Worktree.mergeIntoBaseBranch(
            worktreeURL: wt,
            repoRoot: repo,
            sourceBranch: "feat/toctou",
            targetBranch: "dev"
        )
        XCTAssertEqual(result.outcome, .fastForward)
        XCTAssertNil(result.targetWorktreeURL)
        XCTAssertEqual(await Worktree.currentBranch(in: repo), "main")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("work.txt").path))
        let mergedIntoDev = await Worktree.isBranchMerged("feat/toctou", into: "dev", in: repo)
        let mergedIntoMain = await Worktree.isBranchMerged("feat/toctou", into: "main", in: repo)
        XCTAssertTrue(mergedIntoDev)
        XCTAssertFalse(mergedIntoMain)
    }

    func testResolveLocalBaseBranchForRecordingHandlesHeadRemoteAndSlashTags() async throws {
        // Explicit "HEAD" records current branch.
        let headResolved = await Worktree.resolveLocalBaseBranchForRecording(baseRef: "HEAD", in: repo)
        XCTAssertEqual(headResolved, "main")

        // Slash-containing tag `releases/main` must NOT be mistaken for a remote-tracking branch.
        try git(repo, "tag", "releases/main")
        let tagResolved = await Worktree.resolveLocalBaseBranchForRecording(baseRef: "releases/main", in: repo)
        XCTAssertNil(tagResolved)

        // Real remote-tracking branch `origin/main` resolves to local `main`.
        let bare = base.appendingPathComponent("remote.git")
        try git(base, "init", "--bare", "-q", bare.path)
        try git(repo, "remote", "add", "origin", bare.path)
        try git(repo, "push", "-q", "-u", "origin", "main")
        let remoteResolved = await Worktree.resolveLocalBaseBranchForRecording(baseRef: "origin/main", in: repo)
        XCTAssertEqual(remoteResolved, "main")
    }

    func testMergeTreeNonConflictFailureDoesNotMasqueradeAsConflictAndParsesTreeOID() async throws {
        XCTAssertEqual(
            Worktree.parseMergeTreeConflictPaths(
                """
                0123456789abcdef0123456789abcdef01234567
                README.md
                src/app.swift

                Auto-merging README.md
                CONFLICT (content): Merge conflict in README.md
                warning: inexact rename detection was skipped
                """
            ),
            ["README.md", "src/app.swift"]
        )

        // Create an orphan branch with unrelated history so `git merge-tree --write-tree` exits 128, not 1.
        let orphanWT = Git.defaultWorktreeURL(for: repo, branch: "orphan-feat")
        try git(repo, "worktree", "add", "-q", "--orphan", "-b", "orphan-feat", orphanWT.path)
        try Data("orphan\n".utf8).write(to: orphanWT.appendingPathComponent("orphan.txt"))
        try git(orphanWT, "add", "orphan.txt")
        try git(orphanWT, "commit", "-q", "-m", "Orphan root")

        // Move main repo off `main` so `main` is unchecked-out and hits the `merge-tree` path.
        try git(repo, "checkout", "-q", "-b", "other")

        do {
            _ = try await Worktree.mergeIntoBaseBranch(
                worktreeURL: orphanWT,
                repoRoot: repo,
                sourceBranch: "orphan-feat",
                targetBranch: "main"
            )
            XCTFail("Expected unrelated histories failure")
        } catch let failure as Git.Failure {
            XCTAssertNotEqual(failure.status, 1)
        } catch {
            XCTFail("Expected raw Git.Failure for unrelated histories, got \(error)")
        }
    }

    func testInspectMergeThrowsWhenWorktreeDirectoryMissingAndValidatesExplicitTarget() async throws {
        let missingURL = base.appendingPathComponent("does-not-exist")
        do {
            _ = try await Worktree.inspectMerge(worktreeURL: missingURL, repoRoot: repo)
            XCTFail("Expected inspectMerge to throw when work tree directory is missing")
        } catch {
            // Expected: must never silently report 0 uncommitted changes / 0 commits.
        }

        let wt = Git.defaultWorktreeURL(for: repo, branch: "feat/explicit-check")
        try await Git.addWorktree(in: repo, at: wt, branch: "feat/explicit-check", createBranch: true)
        let badTarget = try await Worktree.inspectMerge(
            worktreeURL: wt,
            repoRoot: repo,
            explicitTargetBranch: "non-existent-branch"
        )
        XCTAssertNil(badTarget.targetBranch)
    }

    func testResolveBaseBranchInfersClosestBranchFromHistoryWhenUnrecorded() async throws {
        // Main stays at Initial commit; `perf-fix` advances 3 commits ahead of `main`.
        try git(repo, "checkout", "-q", "-b", "perf-fix")
        for idx in 1...3 {
            try Data("perf \(idx)\n".utf8).write(to: repo.appendingPathComponent("perf-\(idx).txt"))
            try git(repo, "add", "perf-\(idx).txt")
            try git(repo, "commit", "-q", "-m", "Perf commit \(idx)")
        }
        try git(repo, "checkout", "-q", "main")

        // Create an external worktree off `perf-fix` without recording `difBaseBranch`, simulating CLI/older creation.
        let cleanupWT = Git.defaultWorktreeURL(for: repo, branch: "feat/cleanup")
        try git(repo, "worktree", "add", "-q", "-b", "feat/cleanup", cleanupWT.path, "perf-fix")
        for idx in 1...2 {
            try Data("cleanup \(idx)\n".utf8).write(to: cleanupWT.appendingPathComponent("cleanup-\(idx).txt"))
            try git(cleanupWT, "add", "cleanup-\(idx).txt")
            try git(cleanupWT, "commit", "-q", "-m", "Cleanup commit \(idx)")
        }

        // Also create a child branch off `feat/cleanup` so we verify child branches are never chosen as the merge target.
        let childWT = Git.defaultWorktreeURL(for: repo, branch: "feat/cleanup-child")
        try await Git.addWorktree(in: repo, at: childWT, branch: "feat/cleanup-child", createBranch: true, baseRef: "feat/cleanup")
        try Data("child\n".utf8).write(to: childWT.appendingPathComponent("child.txt"))
        try git(childWT, "add", "child.txt")
        try git(childWT, "commit", "-q", "-m", "Child commit")

        let resolved = await Worktree.resolveBaseBranch(for: "feat/cleanup", in: repo)
        XCTAssertEqual(resolved?.branch, "perf-fix")
        XCTAssertEqual(resolved?.source, .inferredFromHistory)

        let inspection = try await Worktree.inspectMerge(worktreeURL: cleanupWT, repoRoot: repo)
        XCTAssertEqual(inspection.sourceBranch, "feat/cleanup")
        XCTAssertEqual(inspection.targetBranch, "perf-fix")
        XCTAssertEqual(inspection.targetSource, .inferredFromHistory)
        XCTAssertEqual(inspection.commitsToMerge, 2)
        XCTAssertTrue(inspection.availableTargetBranches.contains("perf-fix"))
        XCTAssertTrue(inspection.availableTargetBranches.contains("main"))
    }

    @MainActor
    func testNewWorktreeInitialBaseRefPreselectsLinkedWorktreeBranch() {
        let choices = ["main", "perf-fix-and-optimize"]
        XCTAssertEqual(
            AppStore.resolvedNewWorktreeInitialBaseRef(
                sourceWorktreeBranch: "perf-fix-and-optimize",
                mainHeadBranch: "main",
                baseRefChoices: choices,
                isLinkedWorktree: true
            ),
            "perf-fix-and-optimize"
        )
        XCTAssertEqual(
            AppStore.resolvedNewWorktreeInitialBaseRef(
                sourceWorktreeBranch: "main",
                mainHeadBranch: "main",
                baseRefChoices: choices,
                isLinkedWorktree: true
            ),
            ""
        )
        XCTAssertEqual(
            AppStore.resolvedNewWorktreeInitialBaseRef(
                sourceWorktreeBranch: "perf-fix-and-optimize",
                mainHeadBranch: "main",
                baseRefChoices: choices,
                isLinkedWorktree: false
            ),
            ""
        )

        let form = WorktreeDialogForm(
            repoURL: repo,
            currentBranch: "main",
            baseRefChoices: choices,
            existingLocalNames: Set(choices),
            existingBranchChoices: [],
            initialBaseRef: "perf-fix-and-optimize"
        )
        XCTAssertEqual(form.baseRef, "perf-fix-and-optimize")
    }

    func testCreateWorktreeMovingUncommittedChangesPreservesStagedUnstagedAndUntracked() async throws {
        try Data("ignored.log\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        try Data("tracked\n".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
        try git(repo, "add", ".gitignore", "tracked.txt")
        try git(repo, "commit", "-q", "-m", "Add tracked and gitignore")

        // Mix of staged, unstaged, partially-staged, untracked, and ignored files.
        try Data("staged change\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try git(repo, "add", "README.md")
        try Data("staged + unstaged\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("unstaged tracked\n".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
        try Data("brand new file\n".utf8).write(to: repo.appendingPathComponent("notes.txt"))
        try Data("keep ignored here\n".utf8).write(to: repo.appendingPathComponent("ignored.log"))

        let destination = Git.defaultWorktreeURL(for: repo, branch: "feat/move-changes")
        let outcome = try await Worktree.createMovingUncommittedChanges(
            from: repo,
            in: repo,
            at: destination,
            branch: "feat/move-changes",
            createBranch: true
        )

        guard case .moved(let preservedIndex) = outcome else {
            return XCTFail("Expected clean .moved outcome, got \(outcome)")
        }
        XCTAssertTrue(preservedIndex)

        // Source working tree is clean (ignored file remains untouched).
        let sourceStatus = try await Git.status(in: repo)
        XCTAssertTrue(sourceStatus.changes.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("ignored.log").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("notes.txt").path))

        // Destination worktree received all changes with staged/unstaged separation intact.
        let destStatus = try await Git.status(in: destination)
        XCTAssertEqual(destStatus.branch, "feat/move-changes")
        XCTAssertEqual(destStatus.changes.first { $0.path == "README.md" }?.kind, .modified)
        XCTAssertEqual(destStatus.changes.first { $0.path == "tracked.txt" }?.kind, .modified)
        XCTAssertEqual(destStatus.changes.first { $0.path == "notes.txt" }?.kind, .untracked)
        let destPorcelain = try await Git.runString(["status", "--porcelain=v1"], in: destination)
        XCTAssertTrue(destPorcelain.contains("MM README.md"))
        XCTAssertTrue(destPorcelain.contains(" M tracked.txt"))
        XCTAssertTrue(destPorcelain.contains("?? notes.txt"))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("notes.txt"), encoding: .utf8), "brand new file\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("ignored.log").path))

        // Temporary stash is dropped after clean apply.
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.isEmpty)
    }

    func testCreateWorktreeMovingChangesFromLinkedWorktreeToAnotherWorktree() async throws {
        let wtA = Git.defaultWorktreeURL(for: repo, branch: "feat/source-wt")
        try await Git.addWorktree(in: repo, at: wtA, branch: "feat/source-wt", createBranch: true)
        try Data("from source worktree\n".utf8).write(to: wtA.appendingPathComponent("README.md"))
        try Data("untracked in wtA\n".utf8).write(to: wtA.appendingPathComponent("draft.txt"))

        let wtB = Git.defaultWorktreeURL(for: repo, branch: "feat/target-wt")
        let outcome = try await Worktree.createMovingUncommittedChanges(
            from: wtA,
            in: repo,
            at: wtB,
            branch: "feat/target-wt",
            createBranch: true,
            baseRef: "feat/source-wt"
        )

        guard case .moved(let preservedIndex) = outcome else {
            return XCTFail("Expected clean .moved outcome, got \(outcome)")
        }
        XCTAssertTrue(preservedIndex)

        let sourceStatus = try await Git.status(in: wtA)
        XCTAssertTrue(sourceStatus.changes.isEmpty)
        let destStatus = try await Git.status(in: wtB)
        XCTAssertEqual(destStatus.branch, "feat/target-wt")
        XCTAssertEqual(Set(destStatus.changes.map(\.path)), Set(["README.md", "draft.txt"]))
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.isEmpty)
    }

    func testCreateWorktreeMovingChangesRollsBackSourceWhenWorktreeAddFails() async throws {
        try Data("staged rollback\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try git(repo, "add", "README.md")
        try Data("untracked rollback\n".utf8).write(to: repo.appendingPathComponent("keep-me.txt"))

        // Using an already-existing branch with `createBranch: true` forces `git worktree add` to fail.
        let destination = Git.defaultWorktreeURL(for: repo, branch: "main-duplicate")
        do {
            _ = try await Worktree.createMovingUncommittedChanges(
                from: repo,
                in: repo,
                at: destination,
                branch: "main",
                createBranch: true
            )
            XCTFail("Expected worktree creation failure")
        } catch let error as Worktree.MoveChangesError {
            guard case .worktreeCreationFailed(_, let restoredSource, let stash) = error else {
                return XCTFail("Unexpected MoveChangesError: \(error)")
            }
            XCTAssertTrue(restoredSource)
            XCTAssertNil(stash)
        }

        // Source working tree changes were restored completely, including staged state and untracked file.
        let porcelain = try await Git.runString(["status", "--porcelain=v1"], in: repo)
        XCTAssertTrue(porcelain.contains("M  README.md"))
        XCTAssertTrue(porcelain.contains("?? keep-me.txt"))
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("keep-me.txt"), encoding: .utf8), "untracked rollback\n")
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.isEmpty)
    }

    func testCreateWorktreeMovingChangesKeepsStashOnApplyConflictWithNonASCIIPath() async throws {
        let nonASCIIFile = "中文文件.txt"
        try Data("base\n".utf8).write(to: repo.appendingPathComponent(nonASCIIFile))
        try git(repo, "add", nonASCIIFile)
        try git(repo, "commit", "-q", "-m", "Add Chinese file")

        try git(repo, "checkout", "-q", "-b", "other")
        try Data("other branch content\n".utf8).write(to: repo.appendingPathComponent(nonASCIIFile))
        try git(repo, "add", nonASCIIFile)
        try git(repo, "commit", "-q", "-m", "Other branch edit")
        try git(repo, "checkout", "-q", "main")

        // Uncommitted edit on `main` conflicts with `other`.
        try Data("conflicting local edit\n".utf8).write(to: repo.appendingPathComponent(nonASCIIFile))

        let destination = Git.defaultWorktreeURL(for: repo, branch: "feat/from-other")
        let outcome = try await Worktree.createMovingUncommittedChanges(
            from: repo,
            in: repo,
            at: destination,
            branch: "feat/from-other",
            createBranch: true,
            baseRef: "other"
        )

        guard case .movedWithConflicts(let stash, let conflictedPaths) = outcome else {
            return XCTFail("Expected .movedWithConflicts, got \(outcome)")
        }
        XCTAssertEqual(conflictedPaths, [nonASCIIFile])

        let sourceStatus = try await Git.status(in: repo)
        XCTAssertTrue(sourceStatus.changes.isEmpty)

        // Stash must be retained so no changes are lost.
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.contains { $0.hash == stash.hash })
    }

    func testCreateWorktreeMovingChangesCleansPartialApplyOnUntrackedCollision() async throws {
        try git(repo, "checkout", "-q", "-b", "other")
        try Data("committed on other\n".utf8).write(to: repo.appendingPathComponent("collide.txt"))
        try git(repo, "add", "collide.txt")
        try git(repo, "commit", "-q", "-m", "Add collide.txt on other")
        try git(repo, "checkout", "-q", "main")

        // Tracked edit + untracked file colliding with a tracked file on `other`.
        try Data("tracked edit\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("untracked local\n".utf8).write(to: repo.appendingPathComponent("collide.txt"))

        let destination = Git.defaultWorktreeURL(for: repo, branch: "feat/untracked-collision")
        let outcome = try await Worktree.createMovingUncommittedChanges(
            from: repo,
            in: repo,
            at: destination,
            branch: "feat/untracked-collision",
            createBranch: true,
            baseRef: "other"
        )

        guard case .createdButApplyFailed(let stash, _) = outcome else {
            return XCTFail("Expected .createdButApplyFailed, got \(outcome)")
        }

        // Newly created work tree must be cleaned back to HEAD so manual stash apply is not blocked.
        let destStatus = try await Git.status(in: destination)
        XCTAssertTrue(destStatus.changes.isEmpty)
        let sourceStatus = try await Git.status(in: repo)
        XCTAssertTrue(sourceStatus.changes.isEmpty)
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.contains { $0.hash == stash.hash })
    }

    func testCreateWorktreeMovingChangesFallsBackWhenIndexApplyRejected() async throws {
        let initial = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
        try Data(initial.utf8).write(to: repo.appendingPathComponent("file.txt"))
        try git(repo, "add", "file.txt")
        try git(repo, "commit", "-q", "-m", "Add multi-line file")

        // On `other`, change line 1.
        try git(repo, "checkout", "-q", "-b", "other")
        let otherContent = "line1-other\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
        try Data(otherContent.utf8).write(to: repo.appendingPathComponent("file.txt"))
        try git(repo, "add", "file.txt")
        try git(repo, "commit", "-q", "-m", "Modify line1 on other")
        try git(repo, "checkout", "-q", "main")

        // On `main`, stage a change to line 3 (within patch context of line 1, so `--index` rejects cleanly,
        // while plain 3-way `git stash pop` without `--index` merges line1-other and line3-staged cleanly).
        let mainStaged = "line1\nline2\nline3-staged\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
        try Data(mainStaged.utf8).write(to: repo.appendingPathComponent("file.txt"))
        try git(repo, "add", "file.txt")

        let destination = Git.defaultWorktreeURL(for: repo, branch: "feat/index-fallback")
        let outcome = try await Worktree.createMovingUncommittedChanges(
            from: repo,
            in: repo,
            at: destination,
            branch: "feat/index-fallback",
            createBranch: true,
            baseRef: "other"
        )

        guard case .moved(let preservedIndex) = outcome else {
            return XCTFail("Expected .moved(preservedIndex: false), got \(outcome)")
        }
        XCTAssertFalse(preservedIndex)

        let merged = try String(contentsOf: destination.appendingPathComponent("file.txt"), encoding: .utf8)
        XCTAssertTrue(merged.contains("line1-other\n"))
        XCTAssertTrue(merged.contains("line3-staged\n"))
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.isEmpty)
    }

    func testCreateWorktreeMovingChangesRejectsInvalidInputsAndCleanTreeBeforeStashing() async throws {
        let destination = Git.defaultWorktreeURL(for: repo, branch: "feat/empty")
        do {
            _ = try await Worktree.createMovingUncommittedChanges(
                from: repo,
                in: repo,
                at: destination,
                branch: "feat/empty",
                createBranch: true
            )
            XCTFail("Expected noUncommittedChanges error")
        } catch let error as Worktree.MoveChangesError {
            guard case .noUncommittedChanges = error else {
                return XCTFail("Unexpected MoveChangesError: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        // Add local change, then test blank branch and existing destination path (must reject without stashing).
        try Data("dirty\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        do {
            _ = try await Worktree.createMovingUncommittedChanges(
                from: repo,
                in: repo,
                at: destination,
                branch: "   ",
                createBranch: true
            )
            XCTFail("Expected invalidBranchName error")
        } catch let error as Worktree.MoveChangesError {
            guard case .invalidBranchName = error else {
                return XCTFail("Unexpected MoveChangesError: \(error)")
            }
        }

        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        do {
            _ = try await Worktree.createMovingUncommittedChanges(
                from: repo,
                in: repo,
                at: destination,
                branch: "feat/valid",
                createBranch: true
            )
            XCTFail("Expected destinationAlreadyExists error")
        } catch let error as Worktree.MoveChangesError {
            guard case .destinationAlreadyExists = error else {
                return XCTFail("Unexpected MoveChangesError: \(error)")
            }
        }

        // Source repo must still have its dirty change untouched and zero stashes created.
        let status = try await Git.status(in: repo)
        XCTAssertEqual(status.changes.count, 1)
        let stashes = await Git.stashes(in: repo)
        XCTAssertTrue(stashes.isEmpty)
    }
}
