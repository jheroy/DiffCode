import XCTest
@testable import DifKit

final class StorageCleanupLifecycleTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "DiffCodeCleanupTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. Antigravity Managed Profile Removal Safety

    func testAntigravityManagedProfileRemovalOnlyDeletesDefaultManagedDir() throws {
        let supportRoot = try makeTempDir(prefix: "AgySupport")
        let customDir = try makeTempDir(prefix: "UserCustomAgy")
        let marker = customDir.appendingPathComponent("user-important.txt")
        try Data("keep".utf8).write(to: marker)

        let defaultConfig = ProviderInstanceConfig(
            id: "agy-managed-\(UUID().uuidString)",
            kind: .agy,
            label: "Managed Agy"
        )
        let managedDir = supportRoot
            .appendingPathComponent("providers/antigravity", isDirectory: true)
            .appendingPathComponent(AntigravityDriver.instanceDirectoryKey(for: defaultConfig.id), isDirectory: true)
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try Data("session".utf8).write(to: managedDir.appendingPathComponent("dummy.txt"))

        let removedDefault = AntigravityDriver.removeManagedProfileDirectory(
            for: defaultConfig,
            baseSupportDirectory: supportRoot
        )
        XCTAssertTrue(removedDefault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managedDir.path))

        var customConfig = ProviderInstanceConfig(
            id: "agy-custom-\(UUID().uuidString)",
            kind: .agy,
            label: "Custom Agy"
        )
        customConfig.isolatedHomePath = customDir.path
        let removedCustom = AntigravityDriver.removeManagedProfileDirectory(
            for: customConfig,
            baseSupportDirectory: supportRoot
        )
        XCTAssertFalse(removedCustom)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - 2. Antigravity Settle -> Delete Preserves Nested Descendants Without Cross-Thread Contamination

    func testAntigravitySettleThenDeleteStillCleansNestedDescendants() throws {
        let acpDir = try makeTempDir(prefix: "AgyACP")
        let fm = FileManager.default

        let rootID = "root-conv-1"
        let childID = "child-conv-2"
        let grandChildID = "grandchild-conv-3"
        let rootBID = "root-conv-B"
        let childBID = "child-conv-B1"
        let unrelatedID = "other-conv-9"

        // Set up brain subagent links: root -> child -> grandchild, and independent rootB -> childB
        for (parent, child) in [(rootID, childID), (childID, grandChildID), (rootBID, childBID)] {
            let subDir = acpDir
                .appendingPathComponent("brain/\(parent)/.system_generated/subagents", isDirectory: true)
            try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
            try Data("{\"conversationId\":\"\(child)\"}".utf8)
                .write(to: subDir.appendingPathComponent("\(child).json"))
        }
        try fm.createDirectory(at: acpDir.appendingPathComponent("brain/\(grandChildID)"), withIntermediateDirectories: true)
        try fm.createDirectory(at: acpDir.appendingPathComponent("brain/\(childBID)"), withIntermediateDirectories: true)
        try fm.createDirectory(at: acpDir.appendingPathComponent("brain/\(unrelatedID)"), withIntermediateDirectories: true)

        for folder in ["conversations", "annotations"] {
            let dir = acpDir.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for id in [rootID, childID, grandChildID, rootBID, childBID, unrelatedID] {
                try Data("payload".utf8).write(to: dir.appendingPathComponent("\(id).pb"))
            }
        }

        // Step 1: Batch settle with two independent roots isolates each root's descendant manifest
        let removedBrains = AntigravityDriver.cleanupIntermediateFiles(in: acpDir, sessionIDs: [rootID, rootBID])
        XCTAssertEqual(removedBrains, 5)
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("brain/\(rootID)").path))
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("brain/\(grandChildID)").path))
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("brain/\(rootBID)").path))
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("brain/\(childBID)").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("brain/\(unrelatedID)").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(grandChildID).pb").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(childBID).pb").path))

        // Step 2: Deleting rootA must clean rootA/child/grandchild and NEVER touch rootB/childB
        AntigravityDriver.deleteSessionFiles(in: acpDir, sessionIDs: [rootID])
        for id in [rootID, childID, grandChildID] {
            XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(id).pb").path))
            XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("annotations/\(id).pb").path))
        }
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("annotations/\(rootID).dif-descendants.json").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(rootBID).pb").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(childBID).pb").path))

        // Step 3: Deleting rootB later still cleans rootB and childB via its own persisted manifest
        AntigravityDriver.deleteSessionFiles(in: acpDir, sessionIDs: [rootBID])
        for id in [rootBID, childBID] {
            XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(id).pb").path))
            XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("annotations/\(id).pb").path))
        }
        XCTAssertFalse(fm.fileExists(atPath: acpDir.appendingPathComponent("annotations/\(rootBID).dif-descendants.json").path))

        // Unrelated session stays completely untouched
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("conversations/\(unrelatedID).pb").path))
        XCTAssertTrue(fm.fileExists(atPath: acpDir.appendingPathComponent("annotations/\(unrelatedID).pb").path))
    }

    // MARK: - 3. AI Code Review Reports Isolation, Symlink Stability & Safe Cleanup

    func testAIReviewReportsIsolateSameNameReposAndDeleteSafely() throws {
        let root = try makeTempDir(prefix: "ReviewsRoot")
        let repoA = try makeTempDir(prefix: "WorkA").appendingPathComponent("app", isDirectory: true)
        let repoB = try makeTempDir(prefix: "WorkB").appendingPathComponent("app", isDirectory: true)
        let symlinkParent = try makeTempDir(prefix: "LinkParent")
        let repoALink = symlinkParent.appendingPathComponent("alias-app", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: repoALink, withDestinationURL: repoA)

        let dirA = AICodeReviewer.defaultReportsDirectory(for: repoA, baseRootDirectory: root)
        let dirALink = AICodeReviewer.defaultReportsDirectory(for: repoALink, baseRootDirectory: root)
        let dirB = AICodeReviewer.defaultReportsDirectory(for: repoB, baseRootDirectory: root)
        XCTAssertEqual(dirA.path, dirALink.path)
        XCTAssertNotEqual(dirA.lastPathComponent, dirB.lastPathComponent)

        let reportA = try AICodeReviewer.writeReport("# Report A", repoRoot: repoA, scopeSlug: "a", baseDirectory: dirA)
        let reportB = try AICodeReviewer.writeReport("# Report B", repoRoot: repoB, scopeSlug: "b", baseDirectory: dirB)
        XCTAssertEqual(AICodeReviewer.reportCount(for: repoA, baseRootDirectory: root), 1)
        XCTAssertEqual(AICodeReviewer.reportCount(for: repoALink, baseRootDirectory: root), 1)
        XCTAssertEqual(AICodeReviewer.reportCount(for: repoB, baseRootDirectory: root), 1)

        // Deleting repoA's reports must never touch repoB's reports
        XCTAssertTrue(AICodeReviewer.deleteReportsDirectory(for: repoA, baseRootDirectory: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: reportA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportB.path))

        // Clearing all reports removes remaining folders
        XCTAssertGreaterThan(AICodeReviewer.clearAllReports(in: root), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reportB.path))
    }

    // MARK: - 4. Connect Attachment Claim Preserves Pending Until Commit & Cleans Up After

    func testConnectClaimAttachmentKeepsPendingForRetryThenRemovesOnCommit() throws {
        let dir = try makeTempDir(prefix: "ConnectAttachments")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let pendingID = "pending-\(UUID().uuidString.lowercased())"
        let pendingURL = try ConnectAttachmentStore.persistUploadedBytes(
            bytes,
            attachmentId: pendingID,
            attachmentType: "image",
            fileName: "sample.png",
            mimeType: "image/png",
            expectedSizeBytes: bytes.count,
            directory: dir
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path))

        // Claiming creates durable bytes while preserving pending-* source in case downstream RPC retries
        let claimed = ConnectAttachmentStore.claimAttachment(rawID: pendingID, directory: dir)
        XCTAssertNotNil(claimed)
        if let claimed {
            XCTAssertTrue(FileManager.default.fileExists(atPath: claimed.fileURL.path))
            XCTAssertEqual(try Data(contentsOf: claimed.fileURL), bytes)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path))

        // After command persistence succeeds, removing the claimed pending source deletes disk + memory mapping
        ConnectAttachmentStore.removeClaimedPendingSource(rawID: pendingID, directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL.path))
        XCTAssertNil(ConnectAttachmentStore.resolveExistingAttachmentURL(attachmentId: pendingID, directory: dir))
        if let claimed {
            XCTAssertTrue(FileManager.default.fileExists(atPath: claimed.fileURL.path))
            XCTAssertEqual(try Data(contentsOf: claimed.fileURL), bytes)
        }
    }

    // MARK: - 5. Connect Corrupt Backup Pruning Keeps Newest 3

    func testConnectCorruptBackupsPrunedToCap() throws {
        let dir = try makeTempDir(prefix: "ConnectAuth")
        let normalFile = dir.appendingPathComponent("connect-auth-state.json")
        try Data("{}".utf8).write(to: normalFile)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<6 {
            let file = dir.appendingPathComponent("connect-auth-state.corrupt-\(1000 + i).json")
            try Data("corrupt-\(i)".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(Double(i * 10))],
                ofItemAtPath: file.path
            )
        }

        ConnectAuthService.pruneCorruptStateBackups(in: dir, keeping: 3)

        XCTAssertTrue(FileManager.default.fileExists(atPath: normalFile.path))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("connect-auth-state.corrupt-") }
            .sorted()
        XCTAssertEqual(remaining.count, 3)
        XCTAssertEqual(remaining, [
            "connect-auth-state.corrupt-1003.json",
            "connect-auth-state.corrupt-1004.json",
            "connect-auth-state.corrupt-1005.json",
        ])
    }

    // MARK: - 6. Crash-Orphan Temp Cleanup Safety

    func testDiffLoaderCleanupOrphanedTempItemsPreservesLiveAndUnrelatedItems() throws {
        let tempRoot = try makeTempDir(prefix: "TempSweep")
        let fm = FileManager.default
        let now = Date()

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let liveDir = tempRoot.appendingPathComponent("dif-\(currentPID)", isDirectory: true)
        let deadDir = tempRoot.appendingPathComponent("dif-999999", isDirectory: true)
        let oldGofmt = tempRoot.appendingPathComponent("dif-gofmt-\(UUID().uuidString)", isDirectory: true)
        let freshGofmt = tempRoot.appendingPathComponent("dif-gofmt-\(UUID().uuidString)", isDirectory: true)
        let unrelated = tempRoot.appendingPathComponent("user-notes.txt")

        for dir in [liveDir, deadDir, oldGofmt, freshGofmt] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("hello".utf8).write(to: unrelated)
        let oldTime = now.addingTimeInterval(-10 * 3600)
        try fm.setAttributes([.modificationDate: oldTime, .creationDate: oldTime], ofItemAtPath: oldGofmt.path)

        let removed = DiffLoader.cleanupOrphanedTempItems(
            in: tempRoot,
            minAgeForUUIDItems: 6 * 3600,
            now: now
        )
        XCTAssertEqual(removed, 2)
        XCTAssertTrue(fm.fileExists(atPath: liveDir.path))
        XCTAssertFalse(fm.fileExists(atPath: deadDir.path))
        XCTAssertFalse(fm.fileExists(atPath: oldGofmt.path))
        XCTAssertTrue(fm.fileExists(atPath: freshGofmt.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
    }

    // MARK: - 7. Scheduled Task Retention, Settled Cleanup Count & Scratch Workspace Safety

    func testOrchestrationPrunesScheduledThreadsAndOrphanScratchSafely() async throws {
        let root = try makeTempDir(prefix: "OrchCleanup")
        let store = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let ckpt = CheckpointService(storageRootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: ckpt)

        let taskID = UUID()
        let baseModel = ModelSelection(provider: .agy, modelID: "test-model")
        var createdIDs: [UUID] = []
        for idx in 0..<5 {
            let created = try await engine.execute(.createThread(
                id: nil,
                title: "Run \(idx)",
                origin: .scheduledTask,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: baseModel,
                runtimeMode: .readOnly,
                interactionMode: .default
            ))
            let record = try XCTUnwrap(created)
            await engine.setScheduledTaskID(taskID, forThreadID: record.id)
            if idx == 0 {
                _ = try await engine.execute(.pinThread(threadID: record.id, pinned: true))
            }
            createdIDs.append(record.id)
            try await Task.sleep(for: .milliseconds(15))
        }

        // Keep newest 2 unpinned runs (excluding createdIDs[4] leaves 1 extra reserve => keeps #3 and #4 plus pinned #0)
        let pruned = await engine.pruneScheduledTaskThreads(taskID: taskID, keepingNewest: 2, excludingThreadID: createdIDs[4])
        XCTAssertEqual(pruned, 2)
        let remaining = await store.indexEntries(includeArchived: true).map(\.id)
        XCTAssertTrue(remaining.contains(createdIDs[0])) // pinned
        XCTAssertTrue(remaining.contains(createdIDs[3])) // newest #2
        XCTAssertTrue(remaining.contains(createdIDs[4])) // excluded newest #1
        XCTAssertFalse(remaining.contains(createdIDs[1]))
        XCTAssertFalse(remaining.contains(createdIDs[2]))

        // Settling a thread without intermediate files must report 0 on subsequent maintenance passes
        _ = try await engine.execute(.settleThread(threadID: createdIDs[3]))
        let secondPass = await engine.cleanupIntermediateFilesForAllSettledThreads()
        XCTAssertEqual(secondPass, 0)

        // Scratch dir cleanup respects active drafts, age cutoff, and non-empty suffix after `dif-scratch-`
        let scratchParent = try makeTempDir(prefix: "ScratchParent")
        let oldUnused = scratchParent.appendingPathComponent("dif-scratch-11111111", isDirectory: true)
        let oldDraftUsed = scratchParent.appendingPathComponent("dif-scratch-22222222", isDirectory: true)
        let freshUnused = scratchParent.appendingPathComponent("dif-scratch-33333333", isDirectory: true)
        let barePrefix = scratchParent.appendingPathComponent("dif-scratch-", isDirectory: true)
        for dir in [oldUnused, oldDraftUsed, freshUnused, barePrefix] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let oldDate = Date().addingTimeInterval(-7200)
        for dir in [oldUnused, oldDraftUsed, barePrefix] {
            try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: dir.path)
        }

        let removedScratch = await engine.cleanupUnreferencedScratchWorkspaces(
            activeDraftPaths: [oldDraftUsed.path],
            minAgeSeconds: 3600,
            scratchParentDirectory: scratchParent
        )
        XCTAssertEqual(removedScratch, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldUnused.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldDraftUsed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshUnused.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: barePrefix.path))
    }

    // MARK: - 8. Checkpoint Size-Bounded Git Objects, Literal Pathspecs & On-Demand Expiry

    func testCheckpointSkipsOversizedUntrackedFilesAndPrunesExpiredOnDemand() async throws {
        let repoDir = try makeTempDir(prefix: "CkptGitRepo")
        _ = try await Git.run(["init", "-q"], in: repoDir)
        _ = try await Git.run(["config", "user.email", "t@example.com"], in: repoDir)
        _ = try await Git.run(["config", "user.name", "Test"], in: repoDir)
        try Data("hello\n".utf8).write(to: repoDir.appendingPathComponent("tracked.txt"))
        _ = try await Git.run(["add", "tracked.txt"], in: repoDir)
        _ = try await Git.run(["commit", "-q", "-m", "init"], in: repoDir)

        // Literal pathspecs with brackets + oversized file + nested git repo directory
        let bracketDir = repoDir.appendingPathComponent("app/[id]", isDirectory: true)
        try FileManager.default.createDirectory(at: bracketDir, withIntermediateDirectories: true)
        try Data("small\n".utf8).write(to: repoDir.appendingPathComponent("small.txt"))
        try Data("page\n".utf8).write(to: bracketDir.appendingPathComponent("page.tsx"))
        try Data(repeating: 0x41, count: 2000).write(to: repoDir.appendingPathComponent("huge.bin"))
        let nestedRepo = repoDir.appendingPathComponent("nested-empty-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedRepo, withIntermediateDirectories: true)
        _ = try await Git.run(["init", "-q"], in: nestedRepo)

        // Also test total-bytes quota across multiple medium untracked files (400 + 400 + 400 > 1024)
        try Data(repeating: 0x42, count: 400).write(to: repoDir.appendingPathComponent("m1.txt"))
        try Data(repeating: 0x43, count: 400).write(to: repoDir.appendingPathComponent("m2.txt"))
        try Data(repeating: 0x44, count: 400).write(to: repoDir.appendingPathComponent("m3.txt"))

        let ckptRoot = try makeTempDir(prefix: "CkptStore")
        let svc = CheckpointService(
            storageRootURL: ckptRoot,
            maxUntrackedFileBytes: 512,
            maxUntrackedTurnTotalBytes: 1024,
            maxCheckpointAgeSeconds: 60
        )
        let activeThreadID = UUID()
        let snap = try await svc.capture(threadID: activeThreadID, turnID: UUID(), repoRoot: repoDir)
        let listing = try await Git.runString(["ls-tree", "-r", "--name-only", snap.fullTreeOID ?? ""], in: repoDir)
        XCTAssertTrue(listing.contains("small.txt"))
        XCTAssertTrue(listing.contains("app/[id]/page.tsx"))
        XCTAssertFalse(listing.contains("huge.bin"))

        // Grow small.txt beyond limit and add a new oversized untracked file; post-turn diff must show M and A (never D)
        try Data(repeating: 0x45, count: 2000).write(to: repoDir.appendingPathComponent("small.txt"))
        try Data(repeating: 0x46, count: 2000).write(to: repoDir.appendingPathComponent("new-huge.bin"))
        let postOutcome = await svc.capturePostTurnSnapshotIfChanged(since: snap)
        guard case .snapshot(let postSnap) = postOutcome else {
            XCTFail("Expected post-turn snapshot after untracked file changes")
            return
        }
        let changedFiles = await svc.changedFiles(from: snap, toPostTurn: postSnap)
        let changedByPath = Dictionary(uniqueKeysWithValues: changedFiles.map { ($0.path, $0) })
        XCTAssertEqual(changedByPath["small.txt"]?.statusCode, "M")
        XCTAssertEqual(changedByPath["new-huge.bin"]?.statusCode, "A")

        let expiredThreadID = UUID()
        let protectedExpiredThreadID = UUID()
        let expiredDir = ckptRoot.appendingPathComponent(expiredThreadID.uuidString, isDirectory: true)
        let protectedDir = ckptRoot.appendingPathComponent(protectedExpiredThreadID.uuidString, isDirectory: true)
        for dir in [expiredDir, protectedDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-300)],
                ofItemAtPath: dir.path
            )
        }
        let removed = await svc.pruneExpiredCheckpointsOnDemand(excludingThreadIDs: [protectedExpiredThreadID])
        XCTAssertEqual(removed, [expiredThreadID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ckptRoot.appendingPathComponent(activeThreadID.uuidString).path))
    }

    // MARK: - 9. External Run Lifecycle Guards & Managed Report Symlink Cleanup

    func testExternalRunLifecycleGuardsAndManagedReportSymlinkCleanup() async throws {
        let root = try makeTempDir(prefix: "ExtRunGuards")
        let store = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let ckptRoot = root.appendingPathComponent("checkpoints", isDirectory: true)
        let ckpt = CheckpointService(storageRootURL: ckptRoot, maxCheckpointAgeSeconds: 60)
        let engine = OrchestrationEngine(threadStore: store, checkpointService: ckpt)

        let cancelBox = FlagBox()
        let first = try await engine.beginExternalManagedTurn(
            title: "External Review",
            origin: .review,
            projectID: UUID(),
            repoRootPath: root.path,
            worktreePath: root.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .readOnly,
            userMessage: "Review 1",
            onCancel: { cancelBox.set() }
        )

        let activeWhileRunning = await engine.activeRunThreadIDs()
        XCTAssertEqual(activeWhileRunning?.contains(first.record.id), true)

        let threadCkptDir = ckptRoot.appendingPathComponent(first.record.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: threadCkptDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-300)],
            ofItemAtPath: threadCkptDir.path
        )
        let prunedWhileExternalActive = await engine.pruneExpiredCheckpointsOnDemand()
        XCTAssertEqual(prunedWhileExternalActive, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: threadCkptDir.path))

        await engine.finishExternalManagedTurn(
            threadID: first.record.id,
            turnID: first.turnID,
            status: .completed,
            finalMarkdown: "Done 1"
        )

        let second = try await engine.beginExternalManagedTurn(
            threadID: first.record.id,
            title: "External Review",
            origin: .review,
            projectID: UUID(),
            repoRootPath: root.path,
            worktreePath: root.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .approvalRequired,
            userMessage: "Review 2",
            onCancel: { cancelBox.set() }
        )

        await engine.applyExternalStreamDelta(
            .permissionRequested(
                id: "req-live-2",
                title: "Approve",
                kind: "execute",
                detail: nil,
                rawCommand: nil,
                targetPaths: []
            ),
            threadID: second.record.id,
            turnID: second.turnID
        )

        // A late finish call for turn 1 must NOT cancel turn 2's active run or pending request.
        await engine.finishExternalManagedTurn(
            threadID: first.record.id,
            turnID: first.turnID,
            status: .cancelled
        )
        let activeAfterStale = await engine.activeRunThreadIDs()
        XCTAssertEqual(activeAfterStale?.contains(second.record.id), true)
        let threadAfterStale = await engine.thread(id: second.record.id)
        XCTAssertEqual(threadAfterStale?.isRunning, true)
        let pendingReqID = threadAfterStale?.turns.last?.items.compactMap { item -> String? in
            if case let .runtimeRequest(requestID, _, _, _, resolution) = item.kind, resolution == nil {
                return requestID
            }
            return nil
        }.first
        XCTAssertEqual(pendingReqID, "req-live-2")

        // Stopping sessions by provider instance ID must cover activeExternalRuns.
        let codexInstanceID = try XCTUnwrap(ProviderRegistry.defaultInstanceID(for: .codex))
        await engine.stopAndCloseSessions(forProviderInstanceID: codexInstanceID)
        XCTAssertTrue(cancelBox.value)
        let finalThread = await engine.thread(id: second.record.id)
        XCTAssertEqual(finalThread?.isRunning, false)

        // Managed report deletion handles symlinked review root paths cleanly while protecting outside files.
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let managed = try AICodeReviewer.writeReport("# Managed", repoRoot: repoDir, scopeSlug: "sym")
        let outside = root.appendingPathComponent("outside.md")
        try Data("# Keep".utf8).write(to: outside)
        AICodeReviewer.deleteManagedReports(atPaths: [managed.path, outside.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}
