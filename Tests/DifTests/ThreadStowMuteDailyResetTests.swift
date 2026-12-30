import XCTest
@testable import DifKit

final class ThreadStowMuteDailyResetTests: XCTestCase {
    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, timeZone: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testDailyResetPolicyEvaluatesMidnightDeferralSettledAndCatchUp() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let day1Evening = makeDate(year: 2026, month: 12, day: 29, hour: 18, minute: 30, timeZone: tz)
        let day2Midnight = makeDate(year: 2026, month: 12, day: 30, hour: 0, minute: 0, timeZone: tz)
        let day4Morning = makeDate(year: 2027, month: 1, day: 1, hour: 9, minute: 15, timeZone: tz)

        let baselineKey = ThreadDailyResetPolicy.localDateKey(for: day1Evening, timeZone: tz)
        XCTAssertEqual(baselineKey, "2026-12-29")

        // Enabling on day 1 with day 1 baseline does not immediately reset on day 1.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: false,
                isBusy: false,
                turnCount: 4,
                now: day1Evening,
                timeZone: tz
            ),
            .notDue
        )

        // At 00:00 next day while busy -> defer without interrupting.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: false,
                isBusy: true,
                turnCount: 4,
                now: day2Midnight,
                timeZone: tz
            ),
            .deferredWhileBusy
        )

        // Once idle after 00:00 with > 1 turn -> reset to first turn.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: false,
                isBusy: false,
                turnCount: 4,
                now: day2Midnight,
                timeZone: tz
            ),
            .resetToFirstTurn(todayKey: "2026-12-30")
        )

        // Multi-day sleep catch-up on a later morning triggers once.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: "2026-12-30",
                isArchived: false,
                isBusy: false,
                turnCount: 2,
                now: day4Morning,
                timeZone: tz
            ),
            .resetToFirstTurn(todayKey: "2027-01-01")
        )

        // Thread with only 1 turn marks clean without rewriting turns.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: false,
                isBusy: false,
                turnCount: 1,
                now: day2Midnight,
                timeZone: tz
            ),
            .markAlreadyClean(todayKey: "2026-12-30")
        )

        // Archived, settled, or disabled threads never trigger.
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: true,
                isBusy: false,
                turnCount: 5,
                now: day2Midnight,
                timeZone: tz
            ),
            .notDue
        )
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: baselineKey,
                isArchived: false,
                isSettled: true,
                isBusy: false,
                turnCount: 5,
                now: day2Midnight,
                timeZone: tz
            ),
            .notDue
        )
        XCTAssertEqual(
            ThreadDailyResetPolicy.evaluate(
                enabled: false,
                lastResetDateKey: nil,
                isArchived: false,
                isBusy: false,
                turnCount: 5,
                now: day2Midnight,
                timeZone: tz
            ),
            .notDue
        )
    }

    func testMutedThreadAndChildSuppressNormalUnreadButKeepErrorAndInteractionBadges() {
        func summary(
            isMuted: Bool,
            isRunning: Bool = false,
            hasUnread: Bool = false,
            latestTurnStatus: AgentTurnStatus? = nil,
            pendingInputKind: AgentThreadPendingInputKind? = nil
        ) -> SidebarThreadSummary {
            var record = AgentThreadRecord(
                title: "Worker",
                modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
                isMuted: isMuted,
                hasUnread: hasUnread,
                isRunning: isRunning,
                latestTurnStatus: latestTurnStatus
            )
            if let pendingInputKind {
                record.isBodyHydrated = false
                record.indexedPendingInputKind = pendingInputKind
            }
            return SidebarThreadSummary(from: record)
        }

        // Muted + completed unread -> idle (no blue dot).
        let mutedCompleted = summary(isMuted: true, hasUnread: true, latestTurnStatus: .completed)
        XCTAssertFalse(mutedCompleted.showsUnreadIndicator)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [mutedCompleted], childThreadsByParent: [:]),
            .idle
        )

        // Muted child thread with completed unread does not trigger parent collapsed badge unread dot.
        let parent = summary(isMuted: false, hasUnread: false, latestTurnStatus: .completed)
        let mutedChildRecord = AgentThreadRecord(
            title: "Muted Review",
            origin: .subagent,
            isMuted: true,
            hasUnread: true,
            latestTurnStatus: .completed,
            parentThreadID: parent.id
        )
        let mutedChild = SidebarChildThreadItem(from: mutedChildRecord, parentThreadID: parent.id)
        XCTAssertFalse(mutedChild.showsUnreadIndicator)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parent.id: [mutedChild]]
            ),
            .idle
        )

        // Muted + failed unread -> still alerts `.failed`.
        let mutedFailed = summary(isMuted: true, hasUnread: true, latestTurnStatus: .failed("boom"))
        XCTAssertTrue(mutedFailed.showsUnreadIndicator)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [mutedFailed], childThreadsByParent: [:]),
            .failed
        )

        // Muted + pending approval / question -> still alerts.
        let mutedApproval = summary(isMuted: true, pendingInputKind: .approval)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [mutedApproval], childThreadsByParent: [:]),
            .pendingApproval
        )
        let mutedQuestion = summary(isMuted: true, pendingInputKind: .question)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [mutedQuestion], childThreadsByParent: [:]),
            .pendingQuestion
        )

        // Muted + running -> still shows running indicator.
        let mutedRunning = summary(isMuted: true, isRunning: true)
        if case .running = SidebarCollapsedSessionBadgeState.resolve(threads: [mutedRunning], childThreadsByParent: [:]) {
            // expected
        } else {
            XCTFail("Expected running state for muted active thread")
        }
    }

    func testCodableBackwardsCompatibilityAndIndexRoundTrip() throws {
        var record = AgentThreadRecord(
            title: "Long-lived Helper",
            isStowed: true,
            isMuted: true,
            dailyResetKeepFirstTurnEnabled: true,
            lastDailyResetDateKey: "2026-12-29"
        )
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(AgentThreadRecord.self, from: encoded)
        XCTAssertTrue(decoded.isStowed)
        XCTAssertTrue(decoded.isMuted)
        XCTAssertTrue(decoded.dailyResetKeepFirstTurnEnabled)
        XCTAssertEqual(decoded.lastDailyResetDateKey, "2026-12-29")
        XCTAssertTrue(threadsEqualFast(record, decoded))

        var modified = decoded
        modified.isStowed = false
        XCTAssertFalse(threadsEqualFast(record, modified))

        let entry = ThreadIndexEntry(record: record)
        let stub = AgentThreadRecord(indexEntry: entry)
        XCTAssertTrue(stub.isStowed)
        XCTAssertTrue(stub.isMuted)
        XCTAssertTrue(stub.dailyResetKeepFirstTurnEnabled)
        XCTAssertEqual(stub.lastDailyResetDateKey, "2026-12-29")

        record.isMuted = false
        let entry2 = ThreadIndexEntry(record: record)
        XCTAssertTrue(entry.differsInSummary(from: entry2))
    }

    func testThreadStoreAndOrchestrationEngineStowPinMutexUnarchiveAndDailyReset() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-stow-mute-reset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ThreadStore(directoryURL: tempDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: CheckpointService(storageRootURL: tempDir.appendingPathComponent("checkpoints", isDirectory: true))
        )

        let keptReq = AgentTurnItem(kind: .runtimeRequest(requestID: "req-keep", title: "Keep", detail: "", questions: [], resolution: nil))
        let dropReq = AgentTurnItem(kind: .runtimeRequest(requestID: "req-drop", title: "Drop", detail: "", questions: [], resolution: nil))
        let turn1 = AgentTurnRecord(userMessage: "System bootstrap prompt", items: [keptReq], assistantMarkdown: "Ready.", status: .completed)
        let turn2 = AgentTurnRecord(userMessage: "Daytime question 1", items: [dropReq], assistantMarkdown: "Answer 1", status: .completed)
        let turn3 = AgentTurnRecord(userMessage: "Daytime question 2", assistantMarkdown: "Answer 2", status: .completed)
        var initial = AgentThreadRecord(
            title: "Shared Permanent Room",
            turns: [turn1, turn2, turn3],
            hasUnread: true,
            latestTurnStatus: .completed
        )
        initial.providerSessionID = "remote-123"
        initial.questionDraftsByRequestID = [
            "req-keep": RuntimeRequestDraft(selectedOptions: ["q1": ["A"]]),
            "req-drop": RuntimeRequestDraft(selectedOptions: ["q2": ["B"]]),
        ]
        try await store.save(initial)

        // Pin & Stow are mutually exclusive.
        let pinned = try await engine.execute(.pinThread(threadID: initial.id, pinned: true))
        XCTAssertEqual(pinned?.isPinned, true)
        XCTAssertEqual(pinned?.isStowed, false)

        let stowed = try await engine.execute(.stowThread(threadID: initial.id, stowed: true))
        XCTAssertEqual(stowed?.isStowed, true)
        XCTAssertEqual(stowed?.isPinned, false)

        let repinned = try await engine.execute(.pinThread(threadID: initial.id, pinned: true))
        XCTAssertEqual(repinned?.isPinned, true)
        XCTAssertEqual(repinned?.isStowed, false)

        // Mute clears non-failure unread while preserving legacy failed unread (latestTurnStatus == nil).
        let muted = try await engine.execute(.muteThread(threadID: initial.id, muted: true))
        XCTAssertEqual(muted?.isMuted, true)
        XCTAssertEqual(muted?.hasUnread, false)

        let legacyFailed = AgentThreadRecord(
            title: "Legacy Failed",
            turns: [AgentTurnRecord(userMessage: "Run", assistantMarkdown: "", status: .failed("err"))],
            hasUnread: true,
            latestTurnStatus: nil
        )
        try await store.save(legacyFailed)
        let mutedLegacyFailed = try await engine.execute(.muteThread(threadID: legacyFailed.id, muted: true))
        XCTAssertEqual(mutedLegacyFailed?.isMuted, true)
        XCTAssertEqual(mutedLegacyFailed?.hasUnread, true)

        // Unarchiving a thread opted into daily reset refreshes baseline date to today so it isn't wiped immediately.
        _ = try await store.setDailyResetKeepFirstTurn(id: initial.id, enabled: true, baselineDateKey: "2020-01-01")
        _ = try await engine.execute(.archiveThread(threadID: initial.id, archived: true))
        let unarchived = try await engine.execute(.archiveThread(threadID: initial.id, archived: false))
        XCTAssertEqual(unarchived?.lastDailyResetDateKey, ThreadDailyResetPolicy.localDateKey(for: Date()))

        // Waiting approval defers scheduled daily reset.
        _ = try await store.setDailyResetKeepFirstTurn(id: initial.id, enabled: true, baselineDateKey: "2026-12-29")
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let nextMidnight = makeDate(year: 2026, month: 12, day: 30, hour: 0, minute: 0, timeZone: tz)
        _ = try await store.mutate(id: initial.id) { rec in
            rec.latestTurnStatus = .waitingApproval
        }
        let deferredWhileWaiting = await engine.performScheduledDailyResetIfDue(threadID: initial.id, now: nextMidnight, timeZone: tz)
        XCTAssertNil(deferredWhileWaiting)
        _ = try await store.mutate(id: initial.id) { rec in
            rec.latestTurnStatus = .completed
        }

        // Next day 00:00 -> keeps only turn 1, prunes dropped question draft, preserves thread ID, updates date key, clears unread.
        let resetResult = await engine.performScheduledDailyResetIfDue(
            threadID: initial.id,
            now: nextMidnight,
            timeZone: tz
        )
        XCTAssertNotNil(resetResult)
        XCTAssertEqual(resetResult?.id, initial.id)
        XCTAssertEqual(resetResult?.turns.map { $0.id }, [turn1.id])
        XCTAssertEqual(resetResult?.lastDailyResetDateKey, "2026-12-30")
        XCTAssertEqual(resetResult?.hasUnread, false)
        XCTAssertEqual(Set(resetResult?.questionDraftsByRequestID.keys.map { $0 } ?? []), ["req-keep"])

        // Manual reset without dailyReset also clears unread dot.
        let manualThread = AgentThreadRecord(
            title: "Manual Reset Target",
            turns: [
                AgentTurnRecord(userMessage: "First", assistantMarkdown: "A", status: .completed),
                AgentTurnRecord(userMessage: "Second", assistantMarkdown: "B", status: .completed),
            ],
            hasUnread: true,
            latestTurnStatus: .completed
        )
        try await store.save(manualThread)
        let manuallyReset = try await engine.execute(.resetThreadToFirstTurn(threadID: manualThread.id, recordDailyResetDateKey: nil))
        XCTAssertEqual(manuallyReset?.turns.count, 1)
        XCTAssertEqual(manuallyReset?.hasUnread, false)
    }

    func testSessionShareReconcileKeepsDismissedOnNormalUpdateAndPurgesOnReset() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-share-reconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ThreadStore(directoryURL: tempDir.appendingPathComponent("threads", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: CheckpointService(storageRootURL: tempDir.appendingPathComponent("checkpoints", isDirectory: true))
        )
        let shareService = SessionShareService(
            orchestration: engine,
            storageDirectory: tempDir.appendingPathComponent("connect", isDirectory: true)
        )
        await shareService.startWatchingOrchestration()
        defer { Task { await shareService.stopWatchingOrchestration() } }

        let turn1 = AgentTurnRecord(userMessage: "Welcome", assistantMarkdown: "Hi", status: .completed)
        let thread = AgentThreadRecord(title: "Room", turns: [turn1], latestTurnStatus: .completed)
        try await store.save(thread)

        let share = try await shareService.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            regenerateLink: false
        )
        let dismissedMsg = try await shareService.submitGuestMessage(
            share: share,
            thread: thread,
            visitorID: "visitor-1",
            guestName: "Alice",
            text: "Please check this",
            attachmentInputs: []
        )
        try await shareService.dismissGuestMessage(messageID: dismissedMsg.id)

        // Normal metadata update (pin/mute) on a 1-turn thread must NOT purge the dismissed message.
        _ = try await engine.execute(.muteThread(threadID: thread.id, muted: true))
        try? await Task.sleep(nanoseconds: 120_000_000)
        let snapAfterMute = await shareService.currentWorkspaceSnapshot()
        XCTAssertTrue(
            snapAfterMute.allMessagesByThreadID[thread.id]?.contains(where: { $0.id == dismissedMsg.id }) == true,
            "Normal thread update must not delete dismissed guest message on a 1-turn thread"
        )

        // Add a second turn and a pending guest message, then reset to first turn -> stale messages purged, share stays active.
        let turn2 = AgentTurnRecord(userMessage: "Follow-up", assistantMarkdown: "Done", status: .completed)
        let updatedRoom = try await store.mutate(id: thread.id) { rec in
            rec.turns.append(turn2)
        }!
        let pendingMsg = try await shareService.submitGuestMessage(
            share: share,
            thread: updatedRoom,
            visitorID: "visitor-1",
            guestName: "Alice",
            text: "Pending before reset",
            attachmentInputs: []
        )
        _ = try await engine.execute(.resetThreadToFirstTurn(threadID: thread.id, recordDailyResetDateKey: nil))
        try? await Task.sleep(nanoseconds: 150_000_000)

        let snapAfterReset = await shareService.currentWorkspaceSnapshot()
        XCTAssertEqual(snapAfterReset.sharesByThreadID[thread.id]?.isActive, true)
        XCTAssertFalse(snapAfterReset.allMessagesByThreadID[thread.id]?.contains(where: { $0.id == dismissedMsg.id }) == true)
        XCTAssertFalse(snapAfterReset.allMessagesByThreadID[thread.id]?.contains(where: { $0.id == pendingMsg.id }) == true)
        XCTAssertTrue(snapAfterReset.pendingMessagesByThreadID[thread.id]?.isEmpty ?? true)
    }
}
