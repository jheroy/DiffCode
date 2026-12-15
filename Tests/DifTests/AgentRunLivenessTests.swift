import XCTest
@testable import DifKit

final class AgentRunLivenessTests: XCTestCase {
    func testMainTurnSilenceAndSuspectedStallThresholds() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 4_250,
            lastActivityAt: base,
            activeSubagentCount: 0,
            isWaitingApproval: false,
            cancelingSince: nil
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(59)).level, .healthy)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(60)).level, .silent)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(179)).level, .silent)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(180)).level, .suspectedStall)
    }

    func testActiveSubagentsShowWaitingUntilSilentStall() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 1_200,
            lastActivityAt: base,
            activeSubagentCount: 2,
            isWaitingApproval: false,
            cancelingSince: nil
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(59)).level, .healthy)
        let waitEval = snapshot.evaluate(at: base.addingTimeInterval(90))
        XCTAssertEqual(waitEval.level, .waitingForSubagent)
        XCTAssertFalse(waitEval.level.isWarning)
        XCTAssertEqual(waitEval.waitingSeconds, 90)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(179)).level, .waitingForSubagent)
        // If even subagents have had zero activity for >= 180s and no command is running, escalate to suspectedStall.
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(180)).level, .suspectedStall)
    }

    func testActiveSubagentWithProgressingActivityNeverTriggersStall() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 500,
            lastActivityAt: base,
            activeSubagentCount: 1
        )

        // Subagent streams updates at +100s and +200s while main turn stays waiting since `base`.
        snapshot.applyDelta(
            .subagentChildEvent(subagentID: "sub-1", childSessionID: nil, event: .messageDelta("working")),
            at: base.addingTimeInterval(100)
        )
        snapshot.applyDelta(
            .subagentChildEvent(subagentID: "sub-1", childSessionID: nil, event: .messageDelta("still working")),
            at: base.addingTimeInterval(200)
        )

        // Even at +260s (> 180s since main turn last acted), subagent was active 60s ago -> waitingForSubagent, NOT stalled.
        let eval = snapshot.evaluate(at: base.addingTimeInterval(260))
        XCTAssertEqual(eval.level, .waitingForSubagent)
        XCTAssertFalse(eval.level.isWarning)
        XCTAssertEqual(eval.waitingSeconds, 260)

        // If subagent later goes completely silent for >= 180s (200 + 180 = 380s), it escalates to suspectedStall.
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(380)).level, .suspectedStall)
    }

    func testSubagentWithActiveCommandRemainsWaitingForSubagent() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 300,
            lastActivityAt: base,
            activeSubagentCount: 1,
            subagentHasActiveCommand: true
        )

        let eval = snapshot.evaluate(at: base.addingTimeInterval(420))
        XCTAssertEqual(eval.level, .waitingForSubagent)
        XCTAssertFalse(eval.level.isWarning)
        XCTAssertEqual(eval.waitingSeconds, 420)
    }

    func testActiveLongCommandDisplaysWaitingForCommandInsteadOfStall() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 800,
            lastActivityAt: base,
            activeSubagentCount: 0,
            activeCommandToolCount: 1,
            earliestActiveCommandStartedAt: base
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(59)).level, .healthy)
        let eval90 = snapshot.evaluate(at: base.addingTimeInterval(90))
        XCTAssertEqual(eval90.level, .waitingForCommand)
        XCTAssertFalse(eval90.level.isWarning)
        XCTAssertEqual(eval90.waitingSeconds, 90)

        // Even after 600s, a long-running active command shows waitingForCommand instead of suspectedStall.
        let eval600 = snapshot.evaluate(at: base.addingTimeInterval(600))
        XCTAssertEqual(eval600.level, .waitingForCommand)
        XCTAssertFalse(eval600.level.isWarning)
        XCTAssertEqual(eval600.waitingSeconds, 600)

        // Command tool classification & activeCommandStats extraction
        XCTAssertTrue(AgentRunLivenessSnapshot.isCommandTool(kind: "execute", title: "Build project"))
        XCTAssertTrue(AgentRunLivenessSnapshot.isCommandTool(kind: nil, title: "run_command"))
        XCTAssertFalse(AgentRunLivenessSnapshot.isCommandTool(kind: "read", title: "Read file"))
        XCTAssertFalse(AgentRunLivenessSnapshot.isCommandTool(kind: "edit", title: "Edit file"))

        let turn = AgentTurnRecord(
            userMessage: "Run tests",
            items: [
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(5),
                    kind: .toolCall(id: "c1", title: "Build", kind: "execute", input: "swift build", output: nil, status: .inputAvailable, segmentKey: nil, durationMs: nil)
                ),
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(10),
                    kind: .toolCall(id: "c2", title: "Done cmd", kind: "bash", input: "echo hi", output: "hi", status: .outputAvailable, segmentKey: nil, durationMs: nil)
                ),
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(15),
                    kind: .toolCall(id: "c3", title: "Approval cmd", kind: "execute", input: "rm -rf", output: nil, status: .approvalRequested, segmentKey: nil, durationMs: nil)
                ),
                AgentTurnItem(
                    createdAt: base.addingTimeInterval(20),
                    kind: .toolCall(id: "r1", title: "Read", kind: "read", input: "foo.swift", output: nil, status: .inputAvailable, segmentKey: nil, durationMs: nil)
                ),
            ],
            status: .running,
            startedAt: base
        )
        let cmdStats = AgentRunLivenessSnapshot.activeCommandStats(for: turn)
        XCTAssertEqual(cmdStats.count, 1)
        XCTAssertEqual(cmdStats.earliestStartedAt, base.addingTimeInterval(5))
    }

    func testSecondSubagentBatchAfterMainTurnActivityNeverTriggersZeroSecondStall() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 200,
            lastActivityAt: base,
            activeSubagentCount: 1
        )
        // Batch 1 subagent activity at T0
        snapshot.applyDelta(
            .subagentChildEvent(subagentID: "sub-1", childSessionID: nil, event: .messageDelta("batch 1")),
            at: base
        )
        // Main turn actively continues at T0+200s and launches Batch 2 subagent
        snapshot.applyDelta(.messageDelta("analyzing batch 1 and starting batch 2"), at: base.addingTimeInterval(200))
        snapshot.activeSubagentCount = 1

        // Immediately after launching Batch 2 (T0+200s / T0+220s): must be healthy, NEVER "May be stalled · 0s"
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(200)).level, .healthy)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(220)).level, .healthy)
        // After 65s waiting on Batch 2 -> waitingForSubagent
        let waitEval = snapshot.evaluate(at: base.addingTimeInterval(265))
        XCTAssertEqual(waitEval.level, .waitingForSubagent)
        XCTAssertEqual(waitEval.waitingSeconds, 65)
        // Only after a full 180s of silence since T0+200s (T0+380s) does it escalate to suspectedStall.
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(380)).level, .suspectedStall)
    }

    func testStalledSubagentWithShortActiveCommandRespects60SecondThreshold() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Subagent has been silent for 200s, while main turn has an active command that started only 10s ago.
        let now = base.addingTimeInterval(200)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 400,
            lastActivityAt: base,
            lastMainActivityAt: base,
            lastSubagentActivityAt: base,
            activeSubagentCount: 1,
            subagentHasActiveCommand: false,
            activeCommandToolCount: 1,
            earliestActiveCommandStartedAt: now.addingTimeInterval(-10)
        )
        // Overall silentSeconds is 200 (>= 60), so waitingForCommand applies when silent >= 60.
        XCTAssertEqual(snapshot.evaluate(at: now).level, .waitingForCommand)

        // When a brand-new command starts and refreshes lastActivityAt to `now - 10s` (silentSeconds = 10 < 60),
        // even if an older subagent timestamp exists, it must stay `.healthy` until >= 60s.
        let freshCmdSnapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 400,
            lastActivityAt: now.addingTimeInterval(-10),
            lastMainActivityAt: now.addingTimeInterval(-10),
            lastSubagentActivityAt: base,
            activeSubagentCount: 1,
            subagentHasActiveCommand: false,
            activeCommandToolCount: 1,
            earliestActiveCommandStartedAt: now.addingTimeInterval(-10)
        )
        XCTAssertEqual(freshCmdSnapshot.evaluate(at: now).level, .healthy)
        XCTAssertEqual(freshCmdSnapshot.evaluate(at: now.addingTimeInterval(50)).level, .waitingForSubagent)
    }

    func testNoOpSubagentSnapshotPreservesUpdatedAtAndSkipsRedundantBroadcasts() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-noop-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(threadStore: store, driverLookup: { _ in nil })
        let parent = try await engine.beginExternalManagedTurn(
            title: "Parent",
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            userMessage: "Check"
        )

        let snap = SubagentChildSnapshot(
            items: [],
            assistantMarkdown: "Initial subagent analysis",
            thinkingText: "",
            statusOverride: .running
        )
        await engine.applyExternalStreamDelta(
            .subagentChildEvent(subagentID: "sub-snap", childSessionID: "sess-snap", event: .snapshot(snap)),
            threadID: parent.record.id,
            turnID: parent.turnID
        )

        let childrenBefore = await store.listThreads(includeArchived: false).filter { $0.origin == .subagent }
        let childBefore = try XCTUnwrap(childrenBefore.first)
        let originalUpdatedAt = childBefore.updatedAt

        try await Task.sleep(nanoseconds: 50_000_000)

        let stream = await engine.eventStream(for: nil)
        let collector = Task { () -> [OrchestrationEvent] in
            var captured: [OrchestrationEvent] = []
            for await event in stream {
                captured.append(event)
                if case .turnDelta(_, _, .statusNote(let note)) = event, note == "sentinel" {
                    break
                }
            }
            return captured
        }

        // Send identical no-op snapshot followed by a sentinel delta.
        await engine.applyExternalStreamDelta(
            .subagentChildEvent(subagentID: "sub-snap", childSessionID: "sess-snap", event: .snapshot(snap)),
            threadID: parent.record.id,
            turnID: parent.turnID
        )
        await engine.applyExternalStreamDelta(
            .statusNote("sentinel"),
            threadID: parent.record.id,
            turnID: parent.turnID
        )

        let capturedEvents = await collector.value
        let childAfter = try XCTUnwrap(await store.thread(id: childBefore.id))
        XCTAssertEqual(childAfter.updatedAt, originalUpdatedAt)
        XCTAssertFalse(capturedEvents.contains {
            if case .threadUpdated(let rec) = $0 { return rec.id == childBefore.id }
            return false
        })
        XCTAssertFalse(capturedEvents.contains {
            if case .turnDelta(_, _, .subagentChildEvent) = $0 { return true }
            return false
        })
    }

    func testWaitingApprovalNeverTriggersStallWarning() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 500,
            lastActivityAt: base,
            activeSubagentCount: 0,
            isWaitingApproval: true,
            cancelingSince: nil
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(600)).level, .healthy)
    }

    func testCancelTimeoutTakesPrecedenceAfter15Seconds() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 7_612,
            lastActivityAt: base,
            activeSubagentCount: 1,
            isWaitingApproval: true,
            cancelingSince: base.addingTimeInterval(10)
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(24)).level, .healthy)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(25)).level, .cancelTimeout)
    }

    func testToolCallUpdatedDeduplicatesFullPayloadsViaHighWaterMark() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var snapshot = AgentRunLivenessSnapshot(turnID: UUID(), lastActivityAt: base)

        snapshot.applyDelta(.toolCallStarted(id: "t1", title: "run", kind: "command", input: "echo 12345", segmentKey: nil), at: base.addingTimeInterval(1))
        XCTAssertEqual(snapshot.outputCharCount, 10)

        // Repeated full input + growing output should only add positive deltas.
        snapshot.applyDelta(.toolCallUpdated(id: "t1", title: "run", status: .running, input: "echo 12345", output: "out1"), at: base.addingTimeInterval(2))
        XCTAssertEqual(snapshot.outputCharCount, 14)

        snapshot.applyDelta(.toolCallUpdated(id: "t1", title: "run", status: .completed, input: "echo 12345", output: "out1\nout2"), at: base.addingTimeInterval(3))
        XCTAssertEqual(snapshot.outputCharCount, 19)

        // Identical replay adds 0.
        snapshot.applyDelta(.toolCallUpdated(id: "t1", title: "run", status: .completed, input: "echo 12345", output: "out1\nout2"), at: base.addingTimeInterval(4))
        XCTAssertEqual(snapshot.outputCharCount, 19)
    }

    func testFormattingRoundingBoundariesAndSidebarBuckets() {
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(0), "0")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(420), "420")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(4_250), "4.2k")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(99_950), "100k")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(125_400), "125k")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(999_950), "1.0M")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatOutputCharCount(1_250_000), "1.2M")

        XCTAssertNil(AgentRunLivenessSnapshot.formatSidebarBucketedOutputCharCount(0))
        XCTAssertNil(AgentRunLivenessSnapshot.formatSidebarBucketedOutputCharCount(99))
        XCTAssertEqual(AgentRunLivenessSnapshot.formatSidebarBucketedOutputCharCount(100), "100+")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatSidebarBucketedOutputCharCount(489), "400+")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatSidebarBucketedOutputCharCount(4_250), "4.2k")

        XCTAssertEqual(AgentRunLivenessSnapshot.formatCompactDuration(seconds: 45), "45s")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatCompactDuration(seconds: 80), "1m 20s")
        XCTAssertEqual(AgentRunLivenessSnapshot.formatCompactDuration(seconds: 3_720), "1h 02m")

        XCTAssertFalse(AgentRunLivenessSnapshot.refreshesActivity(for: .slashCommandsUpdated([])))
        XCTAssertFalse(AgentRunLivenessSnapshot.refreshesActivity(for: .messageDelta("")))
        XCTAssertFalse(AgentRunLivenessSnapshot.refreshesActivity(for: .subagentChildEvent(subagentID: "s1", childSessionID: nil, event: .messageDelta(""))))
        XCTAssertTrue(AgentRunLivenessSnapshot.refreshesActivity(for: .subagentChildEvent(subagentID: "s1", childSessionID: nil, event: .messageDelta("ok"))))
    }
}
