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

    func testActiveSubagentsSuppressSilentWarningUntilSuspectedStall() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentRunLivenessSnapshot(
            turnID: UUID(),
            outputCharCount: 1_200,
            lastActivityAt: base,
            activeSubagentCount: 2,
            isWaitingApproval: false,
            cancelingSince: nil
        )

        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(90)).level, .healthy)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(179)).level, .healthy)
        XCTAssertEqual(snapshot.evaluate(at: base.addingTimeInterval(180)).level, .suspectedStall)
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
