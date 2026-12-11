import Foundation
import XCTest
@testable import DifKit

final class SessionHunkCommitPlannerTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempRepo() async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-hunk-planner-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await Git.run(["init", "-q"], in: dir)
        _ = try await Git.run(["config", "user.name", "Test User"], in: dir)
        _ = try await Git.run(["config", "user.email", "test@example.com"], in: dir)
        return dir
    }

    private func writeFile(_ relPath: String, content: String, in root: URL) throws {
        let url = root.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func readFile(_ relPath: String, in root: URL) throws -> String {
        let url = root.appendingPathComponent(relPath)
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private func captureTreeOID(in root: URL) async throws -> String {
        let tempIdx = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-test-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempIdx) }
        let env = ["GIT_INDEX_FILE": tempIdx.path]
        _ = try await Git.run(["add", "-A"], in: root, environment: env)
        return try await Git.runString(["write-tree"], in: root, environment: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commitAll(_ message: String, in root: URL) async throws {
        _ = try await Git.run(["add", "-A"], in: root)
        _ = try await Git.run(["commit", "-q", "-m", message], in: root)
    }

    private func makeThread(
        title: String,
        repoRoot: URL,
        turns: [AgentTurnRecord]
    ) -> AgentThreadRecord {
        AgentThreadRecord(
            title: title,
            repoRootPath: repoRoot.path,
            turns: turns
        )
    }

    private func makeTurn(
        startedAt: Date,
        finishedAt: Date,
        changedFiles: [TurnChangedFile],
        items: [AgentTurnItem] = [],
        rawSnapshotChangedPaths: [String]? = nil
    ) -> AgentTurnRecord {
        var turn = AgentTurnRecord(
            userMessage: "test prompt",
            status: .completed,
            startedAt: startedAt,
            finishedAt: finishedAt
        )
        turn.changedFiles = changedFiles
        turn.items = items
        turn.rawSnapshotChangedPaths = rawSnapshotChangedPaths
        return turn
    }

    private func editToolItem(path: String, oldText: String, newText: String) -> AgentTurnItem {
        let payload: [String: Any] = [
            "path": path,
            "oldText": oldText,
            "newText": newText,
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let jsonStr = String(decoding: jsonData, as: UTF8.self)
        return AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "edit \(path)",
            kind: "edit",
            input: jsonStr,
            output: "ok",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 10
        ))
    }

    private func shellToolItem(command: String) -> AgentTurnItem {
        AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "bash",
            kind: "execute",
            input: "{\"command\":\"\(command)\"}",
            output: "",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 10
        ))
    }

    // MARK: - 1. Sequential Non-Overlapping Sessions (A then B)

    func testSequentialSessionsAThenBCommitsOnlySessionAHunk() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let baseLines = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("App.swift", content: baseLines, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        // Session A edits line 2.
        var linesA = (1...20).map { "line \($0)" }
        linesA[1] = "line 2 edited by A"
        try writeFile("App.swift", content: linesA.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Session B later edits line 18.
        var linesAB = linesA
        linesAB[17] = "line 18 edited by B"
        try writeFile("App.swift", content: linesAB.joined(separator: "\n") + "\n", in: repo)
        let t2 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "App.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let fileB = TurnChangedFile(path: "App.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t1, toTreeOID: t2)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(5), changedFiles: [fileA])
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(startedAt: now.addingTimeInterval(10), finishedAt: now.addingTimeInterval(15), changedFiles: [fileB])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertTrue(plan.whole.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        XCTAssertEqual(plan.filePlans.first?.mode, .partial(includedHunks: 1, totalHunks: 2))

        // Verify AI commit diff only includes A's hunk and excludes B's hunk.
        let diffPayload = try await AICommitGenerator.collectCheckedDiff(
            changes: plan.commitChanges,
            excludedLines: plan.excludedLinesByPath,
            in: repo,
            isInitial: plan.isInitial
        )
        XCTAssertTrue(diffPayload.diff.contains("line 2 edited by A"))
        XCTAssertFalse(diffPayload.diff.contains("line 18 edited by B"))

        // Execute partial commit and inspect HEAD vs working tree.
        _ = try await WorkingTree.commit(message: "feat: session A", whole: plan.whole, partial: plan.partial, in: repo)
        let headContent = String(decoding: (await Git.blob(rev: "HEAD", path: "App.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headContent.contains("line 2 edited by A"))
        XCTAssertFalse(headContent.contains("line 18 edited by B"))
        XCTAssertTrue(headContent.contains("line 18\n"))

        // Working tree still keeps both edits so B's hunk remains uncommitted.
        let wtContent = try readFile("App.swift", in: repo)
        XCTAssertTrue(wtContent.contains("line 2 edited by A"))
        XCTAssertTrue(wtContent.contains("line 18 edited by B"))

        // Now session B commits cleanly as whole (since only B's hunk remains).
        let statusAfterA = try await Git.status(in: repo)
        let planB = try await SessionHunkCommitPlanner.plan(
            thread: threadB,
            peerThreads: [threadA],
            files: [fileB],
            workingTreeChanges: statusAfterA.changes,
            isInitial: statusAfterA.isInitial,
            in: repo
        )
        XCTAssertTrue(planB.conflicts.isEmpty)
        XCTAssertEqual(planB.whole.count, 1)
        XCTAssertTrue(planB.partial.isEmpty)
    }

    // MARK: - 2. Reverse Order (B Edited Earlier Uncommitted, Then A Edits)

    func testPreExistingPeerEditsBeforeSessionAAreExcluded() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "row \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Core.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        // Session B (or user) edits row 19 BEFORE session A starts.
        var afterB = (1...20).map { "row \($0)" }
        afterB[18] = "row 19 by B"
        try writeFile("Core.swift", content: afterB.joined(separator: "\n") + "\n", in: repo)
        let tBeforeA = try await captureTreeOID(in: repo)

        // Session A edits row 3.
        var afterA = afterB
        afterA[2] = "row 3 by A"
        try writeFile("Core.swift", content: afterA.joined(separator: "\n") + "\n", in: repo)
        let tAfterA = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Core.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: tBeforeA, toTreeOID: tAfterA)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(5), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        _ = try await WorkingTree.commit(message: "feat: A only", whole: plan.whole, partial: plan.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Core.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("row 3 by A"))
        XCTAssertFalse(headText.contains("row 19 by B"))
    }

    // MARK: - 3. Multi-Turn Interleaved (A Turn 1 -> B -> A Turn 2)

    func testMultiTurnInterleavedReplaysOnlySessionADeltas() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Service.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var v1 = (1...30).map { "line \($0)" }
        v1[1] = "line 2 by A1"
        try writeFile("Service.swift", content: v1.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Peer B edits line 28 between A's turns.
        var v2 = v1
        v2[27] = "line 28 by B"
        try writeFile("Service.swift", content: v2.joined(separator: "\n") + "\n", in: repo)
        let t2 = try await captureTreeOID(in: repo)

        // Session A turn 2 refines line 2 and also edits line 15.
        var v3 = v2
        v3[1] = "line 2 by A2"
        v3[14] = "line 15 by A2"
        try writeFile("Service.swift", content: v3.joined(separator: "\n") + "\n", in: repo)
        let t3 = try await captureTreeOID(in: repo)

        let now = Date()
        let f1 = TurnChangedFile(path: "Service.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let f2 = TurnChangedFile(path: "Service.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t2, toTreeOID: t3)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(3), changedFiles: [f1]),
            makeTurn(startedAt: now.addingTimeInterval(10), finishedAt: now.addingTimeInterval(13), changedFiles: [f2]),
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: TurnChangedFile.mergeOrdered([f1, f2]),
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        XCTAssertEqual(plan.filePlans.first?.mode, .partial(includedHunks: 2, totalHunks: 3))

        _ = try await WorkingTree.commit(message: "feat: A multi-turn", whole: plan.whole, partial: plan.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Service.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("line 2 by A2"))
        XCTAssertTrue(headText.contains("line 15 by A2"))
        XCTAssertFalse(headText.contains("line 28 by B"))
    }

    // MARK: - 4. Adjacent Insertions Split Cleanly

    func testAdjacentInsertionsInSameHunkSplitCleanly() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("List.swift", content: "header\nend\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("List.swift", content: "header\naddedByA\nend\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        try writeFile("List.swift", content: "header\naddedByA\naddedByB\nend\n", in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "List.swift", statusCode: "M", additions: 1, deletions: 0, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        _ = try await WorkingTree.commit(message: "feat: adjacent A", whole: plan.whole, partial: plan.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "List.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertEqual(headText, "header\naddedByA\nend\n")
    }

    // MARK: - 5. New Untracked File With Peer Append

    func testNewUntrackedFileWithLaterPeerAppendCommitsOnlySessionLines() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("README.md", content: "root\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("NewFeature.swift", content: "func a1() {}\nfunc a2() {}\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        try writeFile("NewFeature.swift", content: "func a1() {}\nfunc a2() {}\nfunc b1() {}\n", in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "NewFeature.swift", statusCode: "A", additions: 2, deletions: 0, fromTreeOID: t0, toTreeOID: t1, isUntracked: true)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        _ = try await WorkingTree.commit(message: "feat: new file A", whole: plan.whole, partial: plan.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "NewFeature.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertEqual(headText, "func a1() {}\nfunc a2() {}\n")
    }

    // MARK: - 6. Concurrent Overlapping Sessions (Plan B Secondary Attribution)

    func testConcurrentOverlappingSessionsSeparatedByToolEditFingerprints() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...24).map { "let v\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Shared.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        // Both A and B run concurrently within [now, now + 10], so A's snapshot [t0 -> t1] captures BOTH hunks!
        let t0 = try await captureTreeOID(in: repo)
        var combined = (1...24).map { "let v\($0) = \($0)" }
        combined[2] = "let v3 = 300 // session A"
        combined[20] = "let v21 = 2100 // session B"
        try writeFile("Shared.swift", content: combined.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Shared.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let fileB = TurnChangedFile(path: "Shared.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)

        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [editToolItem(path: "Shared.swift", oldText: "let v3 = 3", newText: "let v3 = 300 // session A")]
            )
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(8),
                changedFiles: [fileB],
                items: [editToolItem(path: "Shared.swift", oldText: "let v21 = 21", newText: "let v21 = 2100 // session B")]
            )
        ])

        let status = try await Git.status(in: repo)
        let planA = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(planA.conflicts.isEmpty)
        XCTAssertEqual(planA.partial.count, 1)
        XCTAssertEqual(planA.filePlans.first?.mode, .partial(includedHunks: 1, totalHunks: 2))

        _ = try await WorkingTree.commit(message: "feat: concurrent A", whole: planA.whole, partial: planA.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Shared.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("let v3 = 300 // session A"))
        XCTAssertFalse(headText.contains("let v21 = 2100 // session B"))
        XCTAssertTrue(headText.contains("let v21 = 21\n"))
    }

    // MARK: - 7. Overlapping Same-Line Conflict Detection

    func testSameLineOverwriteByAnotherSessionIsFlaggedAsConflict() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = "a\nb\ntarget = 1\nc\nd\n"
        try writeFile("Conflict.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Conflict.swift", content: "a\nb\ntarget = 2\nc\nd\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        try writeFile("Conflict.swift", content: "a\nb\ntarget = 3\nc\nd\n", in: repo)
        let t2 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Conflict.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let fileB = TurnChangedFile(path: "Conflict.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t1, toTreeOID: t2)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(startedAt: now.addingTimeInterval(5), finishedAt: now.addingTimeInterval(7), changedFiles: [fileB])
        ])

        let status = try await Git.status(in: repo)
        let planA = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(planA.conflicts, [.init(path: "Conflict.swift", reason: .overlappingEdit)])
        XCTAssertTrue(planA.commitChanges.isEmpty)

        let planB = try await SessionHunkCommitPlanner.plan(
            thread: threadB,
            peerThreads: [threadA],
            files: [fileB],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(planB.conflicts, [.init(path: "Conflict.swift", reason: .overlappingEdit)])
        XCTAssertTrue(planB.commitChanges.isEmpty)
    }

    // MARK: - 8. Concurrent Opaque Shell Commands Flag Ambiguous Conflict

    func testConcurrentOpaqueShellCommandsAreFlaggedAsAmbiguous() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "x\($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Shell.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var edited = (1...20).map { "x\($0)" }
        edited[1] = "x2_mod"
        edited[18] = "x19_mod"
        try writeFile("Shell.swift", content: edited.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let file = TurnChangedFile(path: "Shell.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(5), changedFiles: [file], items: [shellToolItem(command: "sed -i '' ...")])
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(startedAt: now.addingTimeInterval(1), finishedAt: now.addingTimeInterval(4), changedFiles: [file], items: [shellToolItem(command: "python3 fix.py")])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [file],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertEqual(plan.conflicts, [.init(path: "Shell.swift", reason: .ambiguousConcurrentEdit)])
    }

    // MARK: - 9. Reverted Session Edit Skips File Without Committing Peer Edit

    func testRevertedSessionEditSkipsFileAndLeavesPeerEditUntouched() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "k\($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Reverted.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var afterA = (1...20).map { "k\($0)" }
        afterA[1] = "k2_by_A"
        try writeFile("Reverted.swift", content: afterA.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // User reverts k2 back to HEAD, while peer B edits k18.
        var afterRevertAndB = (1...20).map { "k\($0)" }
        afterRevertAndB[17] = "k18_by_B"
        try writeFile("Reverted.swift", content: afterRevertAndB.joined(separator: "\n") + "\n", in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Reverted.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertTrue(plan.commitChanges.isEmpty)
        XCTAssertEqual(plan.skippedPaths, ["Reverted.swift"])
    }

    // MARK: - 10. Subagent & Grandchild Subagent Attribution (P0-3 & P1-5)

    func testReadOnlySubagentAndNestedGrandchildEditSubagentWorkCleanly() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...24).map { "let item\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("SubagentTarget.swift", content: base, in: repo)
        try writeFile("Unrelated.swift", content: "let u = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var combined = (1...24).map { "let item\($0) = \($0)" }
        combined[2] = "let item3 = 300 // edited by A grandchild"
        combined[20] = "let item21 = 2100 // edited by B"
        try writeFile("SubagentTarget.swift", content: combined.joined(separator: "\n") + "\n", in: repo)
        try writeFile("Unrelated.swift", content: "let u = 2 // by B\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let readOnlySubagentID = UUID()
        let childSubagentID = UUID()
        let grandChildSubagentID = UUID()

        // Peer B ran a read-only code-search subagent alongside its own edit on line 21.
        let readTool = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "read_file Unrelated.swift",
            kind: "read",
            input: "{\"path\":\"Unrelated.swift\"}",
            output: "let u = 1",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 5
        ))
        var peerReadChild = makeThread(title: "PeerReadChild", repoRoot: repo, turns: [
            makeTurn(startedAt: now.addingTimeInterval(1), finishedAt: now.addingTimeInterval(2), changedFiles: [], items: [readTool])
        ])
        peerReadChild.id = readOnlySubagentID
        peerReadChild.origin = .subagent

        let peerSubagentItem = AgentTurnItem(kind: .subagent(
            id: "sub-peer-1",
            title: "Code Search",
            role: nil,
            agentType: nil,
            modelID: nil,
            status: .completed,
            prompt: nil,
            resultText: nil,
            errorMessage: nil,
            childThreadID: readOnlySubagentID,
            childSessionID: nil,
            usage: nil,
            durationMs: 10
        ))
        let fileB = TurnChangedFile(path: "SubagentTarget.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(8),
                changedFiles: [fileB],
                items: [
                    peerSubagentItem,
                    editToolItem(path: "SubagentTarget.swift", oldText: "let item21 = 21", newText: "let item21 = 2100 // edited by B"),
                ]
            )
        ])
        peerReadChild.parentThreadID = threadB.id

        // Session A spawned child -> grandchild, and the grandchild performed the actual edit on line 3.
        var grandChildA = makeThread(title: "GrandChildA", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(3),
                finishedAt: now.addingTimeInterval(5),
                changedFiles: [],
                items: [editToolItem(path: "SubagentTarget.swift", oldText: "let item3 = 3", newText: "let item3 = 300 // edited by A grandchild")]
            )
        ])
        grandChildA.id = grandChildSubagentID
        grandChildA.origin = .subagent
        grandChildA.parentThreadID = childSubagentID

        var childA = makeThread(title: "ChildA", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(6),
                changedFiles: [],
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-grand-1",
                    title: "Grandchild Editor",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: grandChildSubagentID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 10
                ))]
            )
        ])
        childA.id = childSubagentID
        childA.origin = .subagent

        let fileA = TurnChangedFile(path: "SubagentTarget.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-child-1",
                    title: "Child Coordinator",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: childSubagentID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 10
                ))]
            )
        ])
        childA.parentThreadID = threadA.id

        let status = try await Git.status(in: repo)
        let planA = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            childThreads: [childA, grandChildA],
            peerThreads: [threadB],
            peerChildThreadsByPeerID: [threadB.id: [peerReadChild]],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(planA.conflicts.isEmpty)
        XCTAssertEqual(planA.partial.count, 1)
        XCTAssertEqual(planA.filePlans.first?.mode, .partial(includedHunks: 1, totalHunks: 2))
        _ = try await WorkingTree.commit(message: "feat: grandchild A", whole: planA.whole, partial: planA.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "SubagentTarget.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("let item3 = 300 // edited by A grandchild"))
        XCTAssertFalse(headText.contains("let item21 = 2100 // edited by B"))
    }

    // MARK: - 11. Shell `git diff` Output & Failed/Denied Tool Calls Must Be Ignored (P1-4)

    func testShellGitDiffOutputAndFailedToolCallsAreIgnoredInSecondaryAttribution() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "let m\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Noise.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var combined = (1...20).map { "let m\($0) = \($0)" }
        combined[1] = "let m2 = 200 // A"
        combined[17] = "let m18 = 1800 // B"
        try writeFile("Noise.swift", content: combined.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let file = TurnChangedFile(path: "Noise.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)

        // Session A ran `git diff` in bash whose stdout contained B's diff, PLUS a failed edit tool call for B's line!
        let fakeGitDiffOutput = """
        diff --git a/Noise.swift b/Noise.swift
        --- a/Noise.swift
        +++ b/Noise.swift
        @@ -17,3 +17,3 @@
         let m17 = 17
        -let m18 = 18
        +let m18 = 1800 // B
         let m19 = 19
        """
        let bashInspectingDiff = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "bash",
            kind: "execute",
            input: "{\"command\":\"git diff\"}",
            output: fakeGitDiffOutput,
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 10
        ))
        let deniedEdit = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "edit Noise.swift",
            kind: "edit",
            input: "{\"path\":\"Noise.swift\",\"oldText\":\"let m18 = 18\",\"newText\":\"let m18 = 1800 // B\"}",
            output: "denied",
            status: .outputDenied,
            segmentKey: nil,
            durationMs: 10
        ))

        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [file],
                items: [
                    editToolItem(path: "Noise.swift", oldText: "let m2 = 2", newText: "let m2 = 200 // A"),
                    bashInspectingDiff,
                    deniedEdit,
                ]
            )
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(8),
                changedFiles: [file],
                items: [editToolItem(path: "Noise.swift", oldText: "let m18 = 18", newText: "let m18 = 1800 // B")]
            )
        ])

        let status = try await Git.status(in: repo)
        let planA = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [file],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(planA.conflicts.isEmpty)
        XCTAssertEqual(planA.partial.count, 1)
        _ = try await WorkingTree.commit(message: "feat: A clean despite git diff stdout", whole: planA.whole, partial: planA.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Noise.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("let m2 = 200 // A"))
        XCTAssertFalse(headText.contains("let m18 = 1800 // B"))
    }

    // MARK: - 12. Rename & Empty-File Deletion Ownership Checks (P1-3)

    func testPeerRenameAndPeerEmptyFileDeletionAreFlaggedAsConflicts() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("OldName.swift", content: "line1\nline2\nline3\nline4\n", in: repo)
        try writeFile("Empty.txt", content: "", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("OldName.swift", content: "line1 edited by A\nline2\nline3\nline4\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Peer B renames OldName.swift -> NewName.swift and stages it so git detects rename; peer B also deletes Empty.txt.
        _ = try await Git.run(["mv", "OldName.swift", "NewName.swift"], in: repo)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("Empty.txt"))

        let now = Date()
        let fileA1 = TurnChangedFile(path: "OldName.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let fileA2 = TurnChangedFile(path: "Empty.txt", statusCode: "M", additions: 0, deletions: 0, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA1, fileA2])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA1, fileA2],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        let conflictPaths = Set(plan.conflicts.map(\.path))
        XCTAssertTrue(conflictPaths.contains("NewName.swift"))
        XCTAssertTrue(conflictPaths.contains("Empty.txt"))
        XCTAssertTrue(plan.commitChanges.isEmpty)
    }

    // MARK: - 13. Incomplete Snapshot Chain Does Not Drop Session's Own Later-Turn Edits (P1-1 & P1-2)

    func testMissingSnapshotInLaterTurnPreservesAllSingleSessionEdits() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("PartialSnap.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var v1 = (1...20).map { "line \($0)" }
        v1[1] = "line 2 turn1"
        try writeFile("PartialSnap.swift", content: v1.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Turn 2 edits line 18, but its snapshot OID is missing / expired.
        var v2 = v1
        v2[17] = "line 18 turn2"
        try writeFile("PartialSnap.swift", content: v2.joined(separator: "\n") + "\n", in: repo)

        let now = Date()
        let f1 = TurnChangedFile(path: "PartialSnap.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let f2 = TurnChangedFile(path: "PartialSnap.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: nil, toTreeOID: nil)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [f1]),
            makeTurn(startedAt: now.addingTimeInterval(5), finishedAt: now.addingTimeInterval(7), changedFiles: [f2]),
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: TurnChangedFile.mergeOrdered([f1, f2]),
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.count, 1)
        XCTAssertTrue(plan.partial.isEmpty)
    }

    // MARK: - 14. Multi-File Patch With Deleted Unrelated File & `*** Move to:` (P1-4)

    func testUnifiedPatchWithDeletedUnrelatedFileDoesNotBleedIntoTargetSnippets() {
        let repoRoot = URL(fileURLWithPath: "/tmp/fake-repo", isDirectory: true)
        let patch = """
        diff --git a/Target.swift b/Target.swift
        --- a/Target.swift\t2026-01-01 00:00:00
        +++ b/Target.swift\t2026-01-01 00:00:01
        @@ -1,2 +1,2 @@
        -let a = 1
        +let a = 2
        diff --git a/Unrelated.swift b/Unrelated.swift
        --- a/Unrelated.swift
        +++ /dev/null
        @@ -1,2 +0,0 @@
        -let secretDeleted = 999
        """
        let snippets = SessionHunkCommitPlanner.extractPatchSnippets(
            from: patch,
            fallbackPaths: [],
            targetPaths: ["Target.swift"],
            repoRoot: repoRoot
        )
        XCTAssertEqual(snippets.count, 1)
        XCTAssertEqual(snippets.first?.oldLines, ["let a = 1"])
        XCTAssertEqual(snippets.first?.newLines, ["let a = 2"])
    }

    // MARK: - 15. Binary & UTF-16 Non-Text File Handling

    func testBinaryAndUTF16FilesHandleCleanVsMixedExternalEdits() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let binInitial = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02])
        try binInitial.write(to: repo.appendingPathComponent("Icon.bin"))
        let utf16Initial = Data([0xFF, 0xFE, 0x41, 0x00, 0x0A, 0x00])
        try utf16Initial.write(to: repo.appendingPathComponent("Strings.utf16"))
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        let binA = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x09, 0x09])
        try binA.write(to: repo.appendingPathComponent("Icon.bin"))
        let utf16A = Data([0xFF, 0xFE, 0x42, 0x00, 0x0A, 0x00])
        try utf16A.write(to: repo.appendingPathComponent("Strings.utf16"))
        let t1 = try await captureTreeOID(in: repo)

        // External edit overwrites Strings.utf16 after session A finishes, while Icon.bin stays pure session A.
        let utf16External = Data([0xFF, 0xFE, 0x43, 0x00, 0x0A, 0x00])
        try utf16External.write(to: repo.appendingPathComponent("Strings.utf16"))

        let now = Date()
        let fBin = TurnChangedFile(path: "Icon.bin", statusCode: "M", fromTreeOID: t0, toTreeOID: t1)
        let fUTF16 = TurnChangedFile(path: "Strings.utf16", statusCode: "M", fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fBin, fUTF16])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fBin, fUTF16],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertEqual(plan.whole.map(\.path), ["Icon.bin"])
        XCTAssertEqual(plan.conflicts, [.init(path: "Strings.utf16", reason: .nonTextPartialUnsupported)])
    }

    // MARK: - 16. CRLF & Missing Final Newline Preservation

    func testCRLFAndNoTrailingNewlinePartialSplitPreservesLineEndings() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Win.txt", content: "h1\r\nh2\r\nh3\r\n", in: repo)
        try writeFile("NoEOF.txt", content: "top\nmid\nbot", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Win.txt", content: "h1\r\naddedA\r\nh2\r\nh3\r\n", in: repo)
        try writeFile("NoEOF.txt", content: "topA\nmid\nbot", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        try writeFile("Win.txt", content: "h1\r\naddedA\r\naddedB\r\nh2\r\nh3\r\n", in: repo)
        try writeFile("NoEOF.txt", content: "topA\nmid\nbotB", in: repo)

        let now = Date()
        let fWin = TurnChangedFile(path: "Win.txt", statusCode: "M", additions: 1, deletions: 0, fromTreeOID: t0, toTreeOID: t1)
        let fNoEOF = TurnChangedFile(path: "NoEOF.txt", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fWin, fNoEOF])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fWin, fNoEOF],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 2)
        _ = try await WorkingTree.commit(message: "feat: crlf and no-eof", whole: plan.whole, partial: plan.partial, in: repo)
        let headWin = String(decoding: (await Git.blob(rev: "HEAD", path: "Win.txt", in: repo)) ?? Data(), as: UTF8.self)
        let headNoEOF = String(decoding: (await Git.blob(rev: "HEAD", path: "NoEOF.txt", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertEqual(headWin, "h1\r\naddedA\r\nh2\r\nh3\r\n")
        XCTAssertEqual(headNoEOF, "topA\nmid\nbot")
    }

    // MARK: - 17. Retracted Pure-Insert Boundary Adjacent To Peer Edit Must Not False-Conflict (P2-5)

    func testRetractedPureInsertAdjacentToPeerEditDoesNotFalseConflict() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = "L1\nL2\nL3\nL4\nL5\nL6\n"
        try writeFile("Boundary.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        // Session A inserts a pure line before L5 (index 4).
        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Boundary.swift", content: "L1\nL2\nL3\nL4\ninsertedByA\nL5\nL6\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // User reverts `insertedByA`, while peer B edits L4 (right before index 4!).
        try writeFile("Boundary.swift", content: "L1\nL2\nL3\nL4_by_B\nL5\nL6\n", in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Boundary.swift", statusCode: "M", additions: 1, deletions: 0, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.skippedPaths, ["Boundary.swift"])
        XCTAssertTrue(plan.commitChanges.isEmpty)
    }

    // MARK: - 18. TOCTOU Working-Tree Fingerprint & Staged Payload Digests (P0-1)

    func testWorkingTreeFingerprintDetectsConcurrentEditsAndVerifiesUnchangedSessionPayload() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...20).map { "v\($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Race.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var afterA = (1...20).map { "v\($0)" }
        afterA[1] = "v2_A"
        try writeFile("Race.swift", content: afterA.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Race.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let statusBefore = try await Git.status(in: repo)
        let initialPlan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: statusBefore.changes,
            isInitial: statusBefore.isInitial,
            in: repo
        )
        XCTAssertEqual(initialPlan.whole.count, 1)
        let fpBefore = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(for: ["Race.swift"], in: repo)
        let digestsBefore = await SessionHunkCommitPlanner.computeStagedPayloadDigests(for: initialPlan)

        // While waiting for AI model, peer B edits line 19!
        var afterB = afterA
        afterB[18] = "v19_B_during_AI_wait"
        try writeFile("Race.swift", content: afterB.joined(separator: "\n") + "\n", in: repo)

        let fpAfter = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(for: ["Race.swift"], in: repo)
        XCTAssertNotEqual(fpBefore, fpAfter)

        // Re-planning excludes peer B's new hunk while keeping session A's exact staged bytes identical!
        let statusAfter = try await Git.status(in: repo)
        let freshPlan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: statusAfter.changes,
            isInitial: statusAfter.isInitial,
            in: repo
        )
        let digestsAfter = await SessionHunkCommitPlanner.computeStagedPayloadDigests(for: freshPlan)
        XCTAssertEqual(freshPlan.partial.count, 1)
        XCTAssertEqual(digestsBefore, digestsAfter)
    }

    // MARK: - 19. Deleted vs 0-Byte File Digest Distinction & Missing-File Key Retention

    func testFingerprintRetainsMissingFileKeyAndDistinguishesDeletedFromEmptyFile() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("WillDelete.txt", content: "hello\n", in: repo)
        try writeFile("EmptyZero.txt", content: "non-empty\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("WillDelete.txt"))
        try writeFile("EmptyZero.txt", content: "", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Missing file must stay present in `fileDigestsByPath` as `.missing` (never stripped by Optional nil assignment).
        let fpBefore = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
            for: ["WillDelete.txt", "EmptyZero.txt"],
            in: repo
        )
        XCTAssertEqual(fpBefore.fileDigestsByPath["WillDelete.txt"], .missing)
        XCTAssertNotEqual(fpBefore.fileDigestsByPath["EmptyZero.txt"], .missing)

        // Recreating the deleted file as 0 bytes must change the fingerprint.
        try writeFile("WillDelete.txt", content: "", in: repo)
        let fpAfterRecreate = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
            for: ["WillDelete.txt", "EmptyZero.txt"],
            in: repo
        )
        XCTAssertNotEqual(fpBefore, fpAfterRecreate)

        // Restore deletion and verify `computeStagedPayloadDigests` distinguishes `.deleted` from 0-byte `.content`.
        try FileManager.default.removeItem(at: repo.appendingPathComponent("WillDelete.txt"))
        let now = Date()
        let fDel = TurnChangedFile(path: "WillDelete.txt", statusCode: "D", fromTreeOID: t0, toTreeOID: t1)
        let fZero = TurnChangedFile(path: "EmptyZero.txt", statusCode: "M", fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fDel, fZero])
        ])
        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fDel, fZero],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        let digests = await SessionHunkCommitPlanner.computeStagedPayloadDigests(for: plan)
        XCTAssertEqual(digests?["WillDelete.txt"], .deleted)
        XCTAssertNotEqual(digests?["EmptyZero.txt"], .deleted)
        XCTAssertNotEqual(digests?["WillDelete.txt"], digests?["EmptyZero.txt"])
    }

    // MARK: - 20. Pure-Coordinator Middle Subagent Remains Fully Observable Against Concurrent Shell Peer

    func testPureCoordinatorSubagentWithGrandchildIsFullyObservableAgainstShellPeer() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...24).map { "let k\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Tiered.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var combined = (1...24).map { "let k\($0) = \($0)" }
        combined[2] = "let k3 = 300 // grandchild edit"
        combined[20] = "let k21 = 2100 // peer shell edit"
        try writeFile("Tiered.swift", content: combined.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let midChildID = UUID()
        let grandChildID = UUID()

        var grandChild = makeThread(title: "GrandChild", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(4),
                changedFiles: [],
                items: [editToolItem(path: "Tiered.swift", oldText: "let k3 = 3", newText: "let k3 = 300 // grandchild edit")]
            )
        ])
        grandChild.id = grandChildID
        grandChild.origin = .subagent
        grandChild.parentThreadID = midChildID

        // Middle child has ZERO direct `.toolCall` items — it only dispatches the grandchild subagent.
        var midChild = makeThread(title: "PureCoordinatorChild", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(5),
                changedFiles: [],
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-grand",
                    title: "GrandChild",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: grandChildID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 5
                ))]
            )
        ])
        midChild.id = midChildID
        midChild.origin = .subagent

        let fileA = TurnChangedFile(path: "Tiered.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-mid",
                    title: "MidCoordinator",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: midChildID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 5
                ))]
            )
        ])
        midChild.parentThreadID = threadA.id

        // Verify `SessionFileAttribution.analyze` sees the 3-level chain as fully observable!
        let attr = SessionFileAttribution.analyze(
            items: threadA.turns[0].items,
            childThreads: [midChild, grandChild],
            repoRoot: repo
        )
        XCTAssertFalse(attr.hasUnresolvedEditTools)
        XCTAssertTrue(attr.editedPaths.contains("Tiered.swift"))

        // Concurrent peer B modified line 21 via an opaque shell command.
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(7),
                changedFiles: [fileA],
                items: [shellToolItem(command: "sed -i '' s/21/2100/ Tiered.swift")]
            )
        ])

        let status = try await Git.status(in: repo)
        let planA = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            childThreads: [midChild, grandChild],
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        // Because A (including its pure-coordinator middle child + grandchild) is fully observable while B ran shell,
        // A's hunk is kept and B's shell hunk is cleanly stripped!
        XCTAssertTrue(planA.conflicts.isEmpty)
        XCTAssertEqual(planA.partial.count, 1)
        _ = try await WorkingTree.commit(message: "feat: 3-tier subagent A", whole: planA.whole, partial: planA.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Tiered.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("let k3 = 300 // grandchild edit"))
        XCTAssertFalse(headText.contains("let k21 = 2100 // peer shell edit"))
    }

    // MARK: - 21. Rename Status Code With Similarity Score (`R100`)

    func testSessionOwnedRenameWithSimilarityStatusCodeCommitsCleanly() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Before.swift", content: "let x = 1\nlet y = 2\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        _ = try await Git.run(["mv", "Before.swift", "After.swift"], in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "After.swift", oldPath: "Before.swift", statusCode: "R100", additions: 0, deletions: 0, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(2), changedFiles: [fileA])
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.map(\.path), ["After.swift"])
    }

    // MARK: - 22. Settled Read-Only / Unrelated Peer Shell Sessions Do Not Cause False Conflicts

    func testSettledReadOnlyPeerShellSessionWithEmptyRawSnapshotDoesNotConflict() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Main.swift", content: "let a = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Main.swift", content: "let a = 2\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Main.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let pathOnlyEdit = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "File Main.swift",
            kind: "edit",
            input: "{\"Path\":\"\(repo.appendingPathComponent("Main.swift").path)\"}",
            output: "",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 10
        ))
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [pathOnlyEdit, shellToolItem(command: "swift build")]
            )
        ])

        // Concurrent settled peer B ran read-only shell commands and touched zero repo files.
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(4),
                changedFiles: [],
                items: [shellToolItem(command: "git --version && man git-merge")],
                rawSnapshotChangedPaths: []
            )
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.map(\.path), ["Main.swift"])
    }

    func testSettledPeerShellSessionTouchingUnrelatedFileDoesNotConflict() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Alpha.swift", content: "let alpha = 1\n", in: repo)
        try writeFile("Beta.swift", content: "let beta = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Alpha.swift", content: "let alpha = 2\n", in: repo)
        try writeFile("Beta.swift", content: "let beta = 2\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileAlpha = TurnChangedFile(path: "Alpha.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let fileBeta = TurnChangedFile(path: "Beta.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileAlpha],
                items: [shellToolItem(command: "swift test")]
            )
        ])
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(5),
                changedFiles: [fileBeta],
                items: [shellToolItem(command: "python3 update_beta.py")],
                rawSnapshotChangedPaths: ["Beta.swift"]
            )
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileAlpha],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.map(\.path), ["Alpha.swift"])
    }

    func testAntigravityEditsTargetReplacementAndRawSnapshotPeerDetection() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let base = (1...24).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Schema.swift", content: base, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        var combined = (1...24).map { "let line\($0) = \($0)" }
        combined[2] = "let line3 = 300 // edited via Target/Replacement"
        combined[20] = "let line21 = 2100 // edited by peer shell"
        try writeFile("Schema.swift", content: combined.joined(separator: "\n") + "\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Schema.swift", statusCode: "M", additions: 2, deletions: 2, fromTreeOID: t0, toTreeOID: t1)
        let editsPayload: [String: Any] = [
            "Path": repo.appendingPathComponent("Schema.swift").path,
            "Edits": [
                [
                    "Target": "let line3 = 3",
                    "Replacement": "let line3 = 300 // edited via Target/Replacement",
                ]
            ],
        ]
        let editsJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: editsPayload)) ?? Data(), as: UTF8.self)
        let antigravityEditItem = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "File Schema.swift",
            kind: "edit",
            input: editsJSON,
            output: "",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 12
        ))

        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [antigravityEditItem]
            )
        ])

        // Even when B's `changedFiles` excluded `Schema.swift`, `rawSnapshotChangedPaths` still flags the overlap!
        let threadB = makeThread(title: "B", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(5),
                changedFiles: [],
                items: [shellToolItem(command: "sed -i '' s/21/2100/ Schema.swift")],
                rawSnapshotChangedPaths: ["Schema.swift"]
            )
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )

        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.partial.count, 1)
        XCTAssertEqual(plan.filePlans.first?.mode, .partial(includedHunks: 1, totalHunks: 2))

        _ = try await WorkingTree.commit(message: "feat: target replacement split", whole: plan.whole, partial: plan.partial, in: repo)
        let headText = String(decoding: (await Git.blob(rev: "HEAD", path: "Schema.swift", in: repo)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(headText.contains("let line3 = 300 // edited via Target/Replacement"))
        XCTAssertFalse(headText.contains("let line21 = 2100 // edited by peer shell"))

        // Re-read status after commit; if A also ran a shell command alongside its edit while B's
        // `rawSnapshotChangedPaths` touched `Schema.swift`, the unmatched hunk cannot be attributed safely.
        let statusAfterCommit = try await Git.status(in: repo)
        let mixedThreadA = makeThread(title: "MixedA", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(10),
                changedFiles: [fileA],
                items: [antigravityEditItem, shellToolItem(command: "swift build")]
            )
        ])
        let mixedPlan = try await SessionHunkCommitPlanner.plan(
            thread: mixedThreadA,
            peerThreads: [threadB],
            files: [fileA],
            workingTreeChanges: statusAfterCommit.changes,
            isInitial: statusAfterCommit.isInitial,
            in: repo
        )
        XCTAssertEqual(mixedPlan.conflicts, [.init(path: "Schema.swift", reason: .ambiguousConcurrentEdit)])
    }

    func testLegacyNilRawSnapshotPeerWithShellCommandStillConflicts() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Legacy.swift", content: "let x = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Legacy.swift", content: "let x = 2\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Legacy.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(10), changedFiles: [fileA], items: [shellToolItem(command: "swift build")])
        ])
        let legacyPeer = makeThread(title: "LegacyB", repoRoot: repo, turns: [
            makeTurn(startedAt: now.addingTimeInterval(1), finishedAt: now.addingTimeInterval(3), changedFiles: [], items: [shellToolItem(command: "git status")], rawSnapshotChangedPaths: nil)
        ])

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [legacyPeer],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(plan.conflicts, [.init(path: "Legacy.swift", reason: .ambiguousConcurrentEdit)])
    }

    func testActiveRunningPeerWithEmptyRawSnapshotCannotBeExempted() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("Active.swift", content: "let x = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("Active.swift", content: "let x = 2\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "Active.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(10), changedFiles: [fileA], items: [shellToolItem(command: "swift build")])
        ])
        var activeTurn = AgentTurnRecord(userMessage: "running", status: .running, startedAt: now.addingTimeInterval(1), finishedAt: nil)
        activeTurn.items = [shellToolItem(command: "python3 work.py")]
        activeTurn.rawSnapshotChangedPaths = []
        var activePeer = makeThread(title: "RunningB", repoRoot: repo, turns: [activeTurn])
        activePeer.isRunning = true

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [activePeer],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(plan.conflicts, [.init(path: "Active.swift", reason: .ambiguousConcurrentEdit)])
    }

    func testToolOutputJSONAndStandaloneTargetNegativeCase() {
        let repo = URL(fileURLWithPath: "/tmp/dummy-tool-ev")
        let standaloneTargetItem = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "edit Schema.swift",
            kind: "edit",
            input: "{\"Path\":\"Schema.swift\",\"Target\":\"Schema.swift:10-20\"}",
            output: "{\"status\":\"ok\",\"target\":\"applied\"}",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 1
        ))
        let standaloneEvidence = SessionHunkCommitPlanner.extractToolEditEvidence(
            items: [standaloneTargetItem],
            targetPaths: ["Schema.swift"],
            repoRoot: repo
        )
        XCTAssertTrue(standaloneEvidence.snippets.isEmpty)

        let outputDiffItem = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "edit Schema.swift",
            kind: "edit",
            input: "{\"Path\":\"Schema.swift\"}",
            output: "{\"unified_diff\":\"--- a/Schema.swift\\n+++ b/Schema.swift\\n@@ -1,1 +1,1 @@\\n-let a = 1\\n+let a = 2\\n\"}",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 1
        ))
        let outputEvidence = SessionHunkCommitPlanner.extractToolEditEvidence(
            items: [outputDiffItem],
            targetPaths: ["Schema.swift"],
            repoRoot: repo
        )
        XCTAssertEqual(outputEvidence.snippets.count, 1)
        XCTAssertEqual(outputEvidence.snippets.first?.oldLines, ["let a = 1"])
        XCTAssertEqual(outputEvidence.snippets.first?.newLines, ["let a = 2"])

        let priorityItem = AgentTurnItem(kind: .toolCall(
            id: UUID().uuidString,
            title: "edit Schema.swift",
            kind: "edit",
            input: "{\"Path\":\"Schema.swift\",\"Target\":\"old\",\"replace\":\"all\",\"Replacement\":\"new code\"}",
            output: "",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 1
        ))
        let priorityEvidence = SessionHunkCommitPlanner.extractToolEditEvidence(
            items: [priorityItem],
            targetPaths: ["Schema.swift"],
            repoRoot: repo
        )
        XCTAssertEqual(priorityEvidence.snippets.first?.newLines, ["new code"])
    }

    func testRawSnapshotChangedPathsCodableRoundTripAndLegacyNil() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let sharedID = UUID()
        var tEmpty = AgentTurnRecord(id: sharedID, userMessage: "same", startedAt: fixedDate)
        tEmpty.rawSnapshotChangedPaths = []
        var tList = AgentTurnRecord(id: sharedID, userMessage: "same", startedAt: fixedDate)
        tList.rawSnapshotChangedPaths = ["Sources/A.swift"]

        let encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true)
        let decoder = SharedJSONCodecs.makeDecoder(iso8601Dates: true)
        let decodedEmpty = try decoder.decode(AgentTurnRecord.self, from: encoder.encode(tEmpty))
        let decodedList = try decoder.decode(AgentTurnRecord.self, from: encoder.encode(tList))
        XCTAssertEqual(decodedEmpty.rawSnapshotChangedPaths, [])
        XCTAssertEqual(decodedList.rawSnapshotChangedPaths, ["Sources/A.swift"])
        XCTAssertTrue(turnsEqualFast(tEmpty, decodedEmpty))
        XCTAssertFalse(turnsEqualFast(tEmpty, tList))

        let legacyJSON = """
        {"id":"\(sharedID.uuidString)","userMessage":"legacy","status":{"completed":{}},"startedAt":"2026-12-11T00:00:00Z"}
        """
        let decodedLegacy = try decoder.decode(AgentTurnRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.rawSnapshotChangedPaths)
    }

    func testConcurrentPeerSubagentShellAndFallbackRawSnapshotProtection() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try writeFile("SubTarget.swift", content: "let s = 1\n", in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        try writeFile("SubTarget.swift", content: "let s = 2\n", in: repo)
        let t1 = try await captureTreeOID(in: repo)

        let now = Date()
        let fileA = TurnChangedFile(path: "SubTarget.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: t0, toTreeOID: t1)
        let threadA = makeThread(title: "A", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(10), changedFiles: [fileA], items: [shellToolItem(command: "swift build")])
        ])

        // Parent peer B has empty `rawSnapshotChangedPaths: []`, while its child subagent ran a shell command touching `SubTarget.swift`.
        let childID = UUID()
        var childThread = makeThread(title: "PeerChild", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(12),
                changedFiles: [],
                items: [shellToolItem(command: "sed -i '' s/1/2/ SubTarget.swift")],
                rawSnapshotChangedPaths: ["SubTarget.swift"]
            )
        ])
        childThread.id = childID
        childThread.origin = .subagent

        let parentPeer = makeThread(title: "ParentB", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(1),
                finishedAt: now.addingTimeInterval(4),
                changedFiles: [],
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-b",
                    title: "PeerChild",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: childID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 10
                ))],
                rawSnapshotChangedPaths: []
            )
        ])
        childThread.parentThreadID = parentPeer.id

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: threadA,
            peerThreads: [parentPeer],
            peerChildThreadsByPeerID: [parentPeer.id: [childThread]],
            files: [fileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(plan.conflicts, [.init(path: "SubTarget.swift", reason: .ambiguousConcurrentEdit)])

        // Also verify missing-snapshot fallback respects peer `rawSnapshotChangedPaths` via `anyPeerTouched`.
        let missingSnapFileA = TurnChangedFile(path: "SubTarget.swift", statusCode: "M", additions: 1, deletions: 1, fromTreeOID: nil, toTreeOID: nil)
        let fallbackThreadA = makeThread(title: "FallbackA", repoRoot: repo, turns: [
            makeTurn(startedAt: now, finishedAt: now.addingTimeInterval(10), changedFiles: [missingSnapFileA], items: [shellToolItem(command: "swift build")])
        ])
        let fallbackPlan = try await SessionHunkCommitPlanner.plan(
            thread: fallbackThreadA,
            peerThreads: [parentPeer],
            peerChildThreadsByPeerID: [parentPeer.id: [childThread]],
            files: [missingSnapFileA],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertEqual(fallbackPlan.conflicts, [.init(path: "SubTarget.swift", reason: .ambiguousConcurrentEdit)])
    }

    func testSourceLinkedReadOnlyReviewWithHeredocAndBuildCheckDoesNotConflictWithSourceSession() async throws {
        let repo = try await makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let initialLines = (1...20).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Viewer.swift", content: initialLines, in: repo)
        try await commitAll("init", in: repo)

        let t0 = try await captureTreeOID(in: repo)
        let longPad = String(repeating: " // padding_to_exceed_4000_chars_boundary", count: 95)
        let edits: [[String: Any]] = [
            ["Target": "let line2 = 2", "Replacement": "let line2 = 200\(longPad)"],
            ["Target": "let line5 = 5", "Replacement": "let line5 = 500"],
            ["Target": "let line9 = 9", "Replacement": "let line9 = 900"],
            ["Target": "let line13 = 13", "Replacement": "let line13 = 1300"],
            ["Target": "let line17 = 17", "Replacement": "let line17 = 1700"],
            ["Target": "let line19 = 19", "Replacement": "let line19 = 1900"],
        ]
        let updatedLines = initialLines
            .replacingOccurrences(of: "let line2 = 2", with: "let line2 = 200\(longPad)")
            .replacingOccurrences(of: "let line5 = 5", with: "let line5 = 500")
            .replacingOccurrences(of: "let line9 = 9", with: "let line9 = 900")
            .replacingOccurrences(of: "let line13 = 13", with: "let line13 = 1300")
            .replacingOccurrences(of: "let line17 = 17", with: "let line17 = 1700")
            .replacingOccurrences(of: "let line19 = 19", with: "let line19 = 1900")
        try writeFile("Viewer.swift", content: updatedLines, in: repo)
        let t1 = try await captureTreeOID(in: repo)

        // Ensure multi-edit payloads (>4000 chars) formatted via CommandToolFormatter retain all 6 edit snippets.
        let formattedEdit = CommandToolFormatter.format(
            rawTitle: "File Sources/Dif/App/Viewer.swift",
            rawKind: nil,
            rawInput: .object([
                "Path": .string(repo.appendingPathComponent("Viewer.swift").path),
                "Edits": .array(edits.map { dict in
                    .object([
                        "Target": .string(dict["Target"] as! String),
                        "Replacement": .string(dict["Replacement"] as! String),
                    ])
                }),
            ])
        )
        let editInput = try XCTUnwrap(formattedEdit.input)
        XCTAssertGreaterThan(editInput.count, 4000)
        XCTAssertFalse(editInput.contains("more items]"))
        XCTAssertFalse(editInput.contains("truncated"))

        let now = Date()
        let fileViewer = TurnChangedFile(path: "Viewer.swift", statusCode: "M", additions: 6, deletions: 6, fromTreeOID: t0, toTreeOID: t1)
        let sourceID = UUID()
        var sourceThread = makeThread(title: "Source", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(8),
                changedFiles: [fileViewer],
                items: [
                    AgentTurnItem(kind: .toolCall(
                        id: "src-edit",
                        title: formattedEdit.title,
                        kind: formattedEdit.kind,
                        input: editInput,
                        output: "ok",
                        status: .outputAvailable,
                        segmentKey: "edit",
                        durationMs: 10
                    )),
                    shellToolItem(command: "swift build --build-system native"),
                ]
            ),
        ])
        sourceThread.id = sourceID

        var reviewThread = makeThread(title: "Auto Review", repoRoot: repo, turns: [
            makeTurn(
                startedAt: now,
                finishedAt: now.addingTimeInterval(12),
                changedFiles: [],
                items: [
                    shellToolItem(command: "ls -la ."),
                    shellToolItem(command: """
                    dif session send \(sourceID.uuidString) --wait --timeout 600 --stdin <<'EOF'
                    请修复 4 个问题
                    EOF
                    """),
                    shellToolItem(command: "SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift build --build-system native 2>&1 | tail -n 20"),
                ],
                rawSnapshotChangedPaths: nil
            ),
        ])
        reviewThread.origin = .review
        reviewThread.reviewMetadata = AgentReviewThreadMetadata(
            targetKind: "workingTree",
            sourceThreadID: sourceID,
            autoFixInSourceSession: true
        )

        let status = try await Git.status(in: repo)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: sourceThread,
            peerThreads: [reviewThread],
            files: [fileViewer],
            workingTreeChanges: status.changes,
            isInitial: status.isInitial,
            in: repo
        )
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.map(\.path), ["Viewer.swift"])

        // Negative case: a review linked to a different thread or containing an edit tool must NOT be exempted.
        var unrelatedReview = reviewThread
        unrelatedReview.reviewMetadata?.sourceThreadID = UUID()
        XCTAssertFalse(SessionFileAttribution.isSourceLinkedReadOnlyReview(
            unrelatedReview,
            forSourceThreadID: sourceID,
            repoRoot: repo
        ))

        var editingReview = reviewThread
        editingReview.turns[0].items.append(editToolItem(path: "Viewer.swift", oldText: "let line1 = 1", newText: "let line1 = 10"))
        XCTAssertFalse(SessionFileAttribution.isSourceLinkedReadOnlyReview(
            editingReview,
            forSourceThreadID: sourceID,
            repoRoot: repo
        ))
    }
}
