import XCTest
@testable import DifKit

final class AutomationAndSkillsTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiffCodeAutomationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - CronExpression

    func testCronMatchingAndNextFireWithTimeZone() throws {
        let expr = try XCTUnwrap(CronExpression("15,45 9-11/2 * * 1-5"))
        let nyTZ = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = nyTZ

        // Monday, 2026-11-23 09:15 America/New_York
        let monday915 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 23, hour: 9, minute: 15, second: 0
        )))
        XCTAssertTrue(expr.matches(monday915, timeZone: nyTZ))

        // 09:45 should be the next fire after 09:15
        let next = try XCTUnwrap(expr.nextFireDate(after: monday915, timeZone: nyTZ))
        let nextComps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: next)
        XCTAssertEqual(nextComps.hour, 9)
        XCTAssertEqual(nextComps.minute, 45)

        // After 11:45 on Friday 2026-11-27, next fire must skip Sat/Sun to Monday 2026-11-30 09:15
        let friday1145 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 11, minute: 45, second: 0
        )))
        let mondayNext = try XCTUnwrap(expr.nextFireDate(after: friday1145, timeZone: nyTZ))
        let mondayComps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: mondayNext)
        XCTAssertEqual(mondayComps.day, 30)
        XCTAssertEqual(mondayComps.hour, 9)
        XCTAssertEqual(mondayComps.minute, 15)
    }

    func testCronRejectsInvalidExpressions() {
        XCTAssertNil(CronExpression("* * *"))
        XCTAssertNil(CronExpression("60 * * * *"))
        XCTAssertNil(CronExpression("* 24 * * *"))
        XCTAssertNil(CronExpression("*/0 * * * *"))
    }

    // MARK: - FixedTime 10-Minute Grace Window

    func testFixedTimeGraceWindow() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        // Scheduled at 08:30 UTC every day
        var task = ScheduledTaskRecord(
            name: "Daily Standup",
            kind: .fixedTime,
            fixedTimeHHMM: "08:30",
            timeZoneIdentifier: "UTC",
            prompt: "Summarize changes"
        )

        let withinGrace = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 8, minute: 35, second: 0
        )))
        XCTAssertTrue(ScheduleEvaluator.isDue(task, at: withinGrace))

        let outsideGrace = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 8, minute: 41, second: 0
        )))
        XCTAssertFalse(ScheduleEvaluator.isDue(task, at: outsideGrace))

        // Already ran today at 08:31 -> should not re-fire at 08:35
        task.lastRunAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 8, minute: 31, second: 0
        )))
        XCTAssertFalse(ScheduleEvaluator.isDue(task, at: withinGrace))
    }

    // MARK: - Interval 60s Minimum Clamp & HEARTBEAT_OK

    func testIntervalMinimumClampAndHeartbeatSuppression() async throws {
        let dir = try makeTempDir()
        let fileURL = dir.appendingPathComponent("schedules.json")
        let scheduler = SchedulerService(fileURL: fileURL, respectsEdition: false)

        let rawTask = ScheduledTaskRecord(
            name: "Fast Heartbeat",
            kind: .interval,
            intervalSeconds: 10,
            prompt: "Check repo health",
            isHeartbeat: true
        )
        let saved = await scheduler.upsert(rawTask)
        XCTAssertEqual(saved.intervalSeconds, 60)
        XCTAssertEqual(ScheduleEvaluator.clampedIntervalSeconds(5), 60)

        XCTAssertTrue(SchedulerService.isHeartbeatOK("HEARTBEAT_OK"))
        XCTAssertTrue(SchedulerService.isHeartbeatOK("  \nHEARTBEAT_OK\n"))
        XCTAssertFalse(SchedulerService.isHeartbeatOK("Build failed on macOS"))

        await scheduler.setExecutionHandler { _ in
            ScheduledTaskRunOutcome(succeeded: true, outputText: "HEARTBEAT_OK")
        }
        let outcome = await scheduler.runNow(id: saved.id)
        XCTAssertEqual(outcome?.suppressedNotification, true)
        XCTAssertEqual(outcome?.statusLabel, "heartbeat-ok")
    }

    // MARK: - SkillRegistry

    func testSkillRegistryFrontmatterAndBuiltIns() async {
        let sample = """
        ---
        name: "custom-review"
        description: 'Review Swift concurrency patches'
        ---

        # Custom Review
        Check Sendable conformance.
        """
        let parsed = SkillRegistry.parseFrontmatter(from: sample)
        XCTAssertEqual(parsed.name, "custom-review")
        XCTAssertEqual(parsed.description, "Review Swift concurrency patches")
        XCTAssertTrue(parsed.body.contains("# Custom Review"))

        let registry = SkillRegistry()
        let skills = await registry.listSkills()
        let builtInNames = Set(skills.filter { $0.source == .builtIn }.map(\.name))
        let expected: Set<String> = [
            "plan-mode",
            "plan-weave",
            "board",
            "thread-management",
            "scheduler",
            "screenshot",
        ]
        XCTAssertTrue(expected.isSubset(of: builtInNames))
        XCTAssertFalse(builtInNames.contains("macos-glass-ui"))
        XCTAssertFalse(builtInNames.contains("global-output-style"))

        let matches = await registry.matchingSkills(forInput: "/plan")
        XCTAssertTrue(matches.contains(where: { $0.name == "plan-mode" }))
        XCTAssertTrue(matches.contains(where: { $0.name == "plan-weave" }))

        let preamble = await registry.buildContextPreamble(for: .codex, activeSkillNames: ["plan-mode"])
        XCTAssertTrue(preamble.contains("interactionMode == .plan"))
    }

    func testAlmaPersonasBuiltInAndLocalDiscovery() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)

        let almaConfigDir = fakeHome.appendingPathComponent(".config/alma", isDirectory: true)
        try FileManager.default.createDirectory(at: almaConfigDir, withIntermediateDirectories: true)
        try Data("# Alma Soul\nStay sharp and concise.\n".utf8).write(to: almaConfigDir.appendingPathComponent("SOUL.md"))

        let userPersonasDir = fakeHome.appendingPathComponent(".diffcode/personas", isDirectory: true)
        try FileManager.default.createDirectory(at: userPersonasDir, withIntermediateDirectories: true)
        let securityPersona = """
        ---
        name: "Security Reviewer"
        summary: "Audit auth boundaries and command injection risks."
        ---

        Check every trust boundary.
        """
        try Data(securityPersona.utf8).write(to: userPersonasDir.appendingPathComponent("security-reviewer.md"))

        let repoPersonasDir = fakeRepo.appendingPathComponent(".diffcode/personas", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPersonasDir, withIntermediateDirectories: true)
        try Data("# Swift Expert\nEnforce StrictConcurrency.\n".utf8).write(to: repoPersonasDir.appendingPathComponent("swift-expert.md"))

        let registry = SkillRegistry(userHome: fakeHome.path)
        let personas = await registry.listPersonas(repoRootPath: fakeRepo.path)
        let ids = Set(personas.map(\.id))

        XCTAssertTrue(Set(["soul-engineer", "developer", "architect", "researcher", "eli5"]).isSubset(of: ids))
        XCTAssertTrue(ids.contains("alma-soul"))
        XCTAssertTrue(ids.contains("security-reviewer"))
        XCTAssertTrue(ids.contains("swift-expert"))

        let eli5Persona = await registry.persona(id: "eli5", repoRootPath: fakeRepo.path)
        XCTAssertEqual(eli5Persona?.id, "eli5")
        XCTAssertEqual(eli5Persona?.source, .builtIn)
        XCTAssertEqual(eli5Persona?.isDefault, false)
        let eli5Preamble = await registry.buildPersonaPromptPreamble(personaID: "eli5", repoRootPath: fakeRepo.path)
        XCTAssertTrue(eli5Preamble.contains("ELI5"))
        XCTAssertTrue(eli5Preamble.contains("Big Picture & Analogies"))
        XCTAssertTrue(eli5Preamble.contains("No Code Implementation Details"))
        let eli5Reminder = await registry.buildPersonaTurnReminder(personaID: "eli5", repoRootPath: fakeRepo.path)
        XCTAssertTrue(eli5Reminder.contains("Active ELI5 Persona"))
        XCTAssertTrue(eli5Reminder.contains("avoid code snippets"))

        let defaultPersona = await registry.persona(id: nil, repoRootPath: fakeRepo.path)
        XCTAssertEqual(defaultPersona?.id, "soul-engineer")
        XCTAssertEqual(defaultPersona?.isDefault, true)

        let customSec = personas.first(where: { $0.id == "security-reviewer" })
        XCTAssertEqual(customSec?.name, "Security Reviewer")
        XCTAssertEqual(customSec?.summary, "Audit auth boundaries and command injection risks.")

        let combinedPrompt = await registry.personaPrompt(
            personaID: "soul-engineer",
            activeSkillNames: ["plan-mode"],
            provider: .codex,
            repoRootPath: fakeRepo.path
        )
        XCTAssertTrue(combinedPrompt.contains("Alma Coding Partner"))
        XCTAssertTrue(combinedPrompt.contains("file://<absPath>#L<line>"))
        XCTAssertTrue(combinedPrompt.contains("Speak Before Acting"))
        XCTAssertTrue(combinedPrompt.contains("interactionMode == .plan"))

        let reminder = await registry.buildPersonaTurnReminder(personaID: "soul-engineer", repoRootPath: fakeRepo.path)
        XCTAssertTrue(reminder.contains("Active SOUL Persona"))
        XCTAssertTrue(reminder.contains("first-person sentence"))

        // Explicit noneID ("__none__") disables persona resolution and injects no prompt/reminder.
        let nonePersona = await registry.persona(id: AgentPersonaDefinition.noneID, repoRootPath: fakeRepo.path)
        XCTAssertNil(nonePersona)
        let nonePreamble = await registry.buildPersonaPromptPreamble(personaID: AgentPersonaDefinition.noneID, repoRootPath: fakeRepo.path)
        XCTAssertEqual(nonePreamble, "")
        let noneReminder = await registry.buildPersonaTurnReminder(personaID: AgentPersonaDefinition.noneID, repoRootPath: fakeRepo.path)
        XCTAssertEqual(noneReminder, "")
        let nonePromptNoSkills = await registry.personaPrompt(
            personaID: AgentPersonaDefinition.noneID,
            activeSkillNames: [],
            provider: .codex,
            repoRootPath: fakeRepo.path
        )
        XCTAssertFalse(nonePromptNoSkills.contains("# Persona:"))
        XCTAssertFalse(nonePromptNoSkills.contains("Alma Coding Partner"))
        let nonePromptWithSkill = await registry.personaPrompt(
            personaID: AgentPersonaDefinition.noneID,
            activeSkillNames: ["plan-mode"],
            provider: .codex,
            repoRootPath: fakeRepo.path
        )
        XCTAssertFalse(nonePromptWithSkill.contains("# Persona:"))
        XCTAssertTrue(nonePromptWithSkill.contains("interactionMode == .plan"))

        // Even when exported into ~/.diffcode/personas/eli5.md (source == .almaDir), ELI5 keeps its dedicated reminder.
        _ = try await registry.installDefaultPersonaTemplatesIfMissing(overwrite: false)
        let eli5LocalPersona = await registry.persona(id: "eli5", repoRootPath: fakeRepo.path)
        XCTAssertEqual(eli5LocalPersona?.source, .almaDir)
        let eli5LocalReminder = await registry.buildPersonaTurnReminder(personaID: "eli5", repoRootPath: fakeRepo.path)
        XCTAssertTrue(eli5LocalReminder.contains("Active ELI5 Persona"))
        XCTAssertFalse(eli5LocalReminder.contains("Active SOUL Persona"))
    }

    // MARK: - PlanWeaveStore DAG & 3-Cycle Review Limit

    func testPlanWeaveDAGUnlockingAndMaxReviewCycles() async throws {
        let dir = try makeTempDir()
        let store = PlanWeaveStore()

        let nodeA = PlanWeaveNode(id: "node-a", title: "Build core", dependsOn: [])
        let nodeB = PlanWeaveNode(id: "node-b", title: "Write UI", dependsOn: ["node-a"])
        let graph = PlanWeaveGraph(title: "Feature DAG", repoRootPath: dir.path, nodes: [nodeA, nodeB])
        _ = try await store.savePlan(graph)

        // Only node-a is ready initially
        let firstClaim = try await store.claimNextReadyNode(repoRootPath: dir.path)
        XCTAssertEqual(firstClaim?.id, "node-a")
        let secondClaimBeforePass = try await store.claimNextReadyNode(repoRootPath: dir.path)
        XCTAssertNil(secondClaimBeforePass)

        // Submit result for node-a and pass review -> unlocks node-b
        _ = try await store.submitResult(repoRootPath: dir.path, nodeID: "node-a", summary: "Done", markdownBody: "# Result A")
        let loadedMD = await store.loadResultMarkdown(repoRootPath: dir.path, nodeID: "node-a")
        XCTAssertEqual(loadedMD, "# Result A")

        let passedA = try await store.submitReview(repoRootPath: dir.path, nodeID: "node-a", passed: true)
        XCTAssertEqual(passedA.status, .passed)

        let claimedB = try await store.claimNextReadyNode(repoRootPath: dir.path)
        XCTAssertEqual(claimedB?.id, "node-b")

        // Enforce maxReviewCycles = 3 on node-b
        let r1 = try await store.submitReview(repoRootPath: dir.path, nodeID: "node-b", passed: false, feedback: "Fix 1")
        XCTAssertEqual(r1.status, .needsChanges)
        XCTAssertEqual(r1.reviewCycle, 1)

        let r2 = try await store.submitReview(repoRootPath: dir.path, nodeID: "node-b", passed: false, feedback: "Fix 2")
        XCTAssertEqual(r2.status, .needsChanges)
        XCTAssertEqual(r2.reviewCycle, 2)

        let r3 = try await store.submitReview(repoRootPath: dir.path, nodeID: "node-b", passed: false, feedback: "Fix 3")
        XCTAssertEqual(r3.status, .failed)
        XCTAssertEqual(r3.reviewCycle, 3)
    }

    // MARK: - MacDeviceService Safe TCC Probe under XCTest

    @MainActor
    func testMacTCCPermissionProbeSafeUnderXCTest() async {
        XCTAssertFalse(MacDeviceService.canUseUserNotificationCenter)
        let status = await MacDeviceService.shared.probeTCCPermissions()
        XCTAssertEqual(status.notifications, .unavailable)
    }

    // MARK: - DST Fall-Back, Midnight Grace, Concurrent Tick, PlanWeave & SkillRegistry Fixes

    func testCronDSTFallBackDoesNotLoopInfinitely() throws {
        let nyTZ = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = nyTZ

        // 2026-11-01 01:30 EDT (05:30 UTC) and second 01:30 EST (06:30 UTC) on DST fall-back day
        let firstOneThirtyUTC = Date(timeIntervalSince1970: 1_793_511_000) // 2026-11-01 05:30:00 UTC
        let secondOneThirtyUTC = firstOneThirtyUTC.addingTimeInterval(3600) // 2026-11-01 06:30:00 UTC
        let expr = try XCTUnwrap(CronExpression("0 3 * * *"))

        for anchor in [firstOneThirtyUTC, secondOneThirtyUTC] {
            let next = try XCTUnwrap(expr.nextFireDate(after: anchor, timeZone: nyTZ))
            XCTAssertGreaterThan(next, anchor)
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: next)
            XCTAssertEqual(comps.year, 2026)
            XCTAssertEqual(comps.month, 11)
            XCTAssertEqual(comps.day, 1)
            XCTAssertEqual(comps.hour, 3)
            XCTAssertEqual(comps.minute, 0)
        }
    }

    func testFixedTimeMidnightCrossingGraceWindow() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        // Friday 2026-11-27 is weekday 6 (bit 5 = 1 << 5 = 32)
        let fridayMask = 1 << (6 - 1)
        var task = ScheduledTaskRecord(
            name: "Late Friday Backup",
            kind: .fixedTime,
            fixedTimeHHMM: "23:55",
            weekdayMask: fridayMask,
            timeZoneIdentifier: "UTC",
            prompt: "Backup"
        )

        // Saturday 00:02 UTC is 7 minutes after Friday 23:55 -> within 10-minute grace window
        let saturday0002 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 28, hour: 0, minute: 2, second: 0
        )))
        XCTAssertTrue(ScheduleEvaluator.isDue(task, at: saturday0002))

        // Saturday 00:06 UTC is 11 minutes after Friday 23:55 -> outside grace window
        let saturday0006 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 28, hour: 0, minute: 6, second: 0
        )))
        XCTAssertFalse(ScheduleEvaluator.isDue(task, at: saturday0006))

        // Once executed on Friday 23:56, should not re-trigger on Saturday 00:02
        task.lastRunAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 23, minute: 56, second: 0
        )))
        XCTAssertFalse(ScheduleEvaluator.isDue(task, at: saturday0002))
    }

    func testSchedulerConcurrentTickRunNowExclusionUpsertRecalcAndTimeoutCancel() async throws {
        let dir = try makeTempDir()
        let scheduler = SchedulerService(fileURL: dir.appendingPathComponent("schedules.json"), respectsEdition: false)

        // 1. Upsert recomputes nextRunAt when schedule rule changes & clears when disabled
        let cronTask = ScheduledTaskRecord(
            name: "Cron Recalc",
            kind: .cron,
            cronExpression: "0 9 * * *",
            timeZoneIdentifier: "UTC",
            prompt: "Check"
        )
        let saved1 = await scheduler.upsert(cronTask)
        var modified = saved1
        modified.cronExpression = "30 14 * * *"
        let saved2 = await scheduler.upsert(modified)
        XCTAssertNotEqual(saved1.nextRunAt, saved2.nextRunAt)

        var disabled = saved2
        disabled.isEnabled = false
        let saved3 = await scheduler.upsert(disabled)
        XCTAssertNil(saved3.nextRunAt)
        _ = await scheduler.delete(id: saved3.id)

        // 2. Concurrent tick execution & runNow mutual exclusion
        let now = Date()
        let t1 = await scheduler.upsert(ScheduledTaskRecord(
            name: "Task 1",
            kind: .once,
            onceAt: now.addingTimeInterval(-10),
            prompt: "P1"
        ))
        let t2 = await scheduler.upsert(ScheduledTaskRecord(
            name: "Task 2",
            kind: .once,
            onceAt: now.addingTimeInterval(-10),
            prompt: "P2"
        ))

        actor ConcurrencyRecorder {
            var active = 0
            var maxActive = 0
            var cancelledIDs: [UUID] = []
            func enter() {
                active += 1
                maxActive = max(maxActive, active)
            }
            func leave() { active -= 1 }
            func recordCancel(_ id: UUID) { cancelledIDs.append(id) }
        }
        let recorder = ConcurrencyRecorder()

        await scheduler.setExecutionHandler { _ in
            await recorder.enter()
            try? await Task.sleep(nanoseconds: 150_000_000)
            await recorder.leave()
            return ScheduledTaskRunOutcome(succeeded: true, outputText: "ok")
        }

        await scheduler.tick(now: now)
        try? await Task.sleep(nanoseconds: 30_000_000)
        // Overlapping runNow while task is active must return nil
        let overlapping = await scheduler.runNow(id: t1.id)
        XCTAssertNil(overlapping)
        await scheduler.waitForActiveTasks()

        let peak = await recorder.maxActive
        XCTAssertGreaterThanOrEqual(peak, 2)
        let t1After = await scheduler.task(id: t1.id)
        let t2After = await scheduler.task(id: t2.id)
        XCTAssertEqual(t1After?.lastStatus, "succeeded")
        XCTAssertEqual(t2After?.lastStatus, "succeeded")

        // 3. Timeout triggers cancellation handler even if execution ignores cancellation
        let timeoutTask = await scheduler.upsert(ScheduledTaskRecord(
            name: "Timeout Task",
            kind: .interval,
            intervalSeconds: 120,
            prompt: "Hang",
            timeoutSeconds: 1
        ))
        await scheduler.setCancellationHandler { task in
            await recorder.recordCancel(task.id)
        }
        await scheduler.setExecutionHandler { _ in
            // Deliberately ignore Task cancellation to verify timeout returns promptly
            for _ in 0..<200 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return ScheduledTaskRunOutcome(succeeded: true, outputText: "too-late")
        }
        let timedOut = await scheduler.runNow(id: timeoutTask.id)
        XCTAssertEqual(timedOut?.statusLabel, "timed-out")
        let cancelled = await recorder.cancelledIDs
        XCTAssertTrue(cancelled.contains(timeoutTask.id))
    }

    func testPlanWeaveDuplicateNodeIDsDoNotCrash() async throws {
        let dir = try makeTempDir()
        let store = PlanWeaveStore()

        let dup1 = PlanWeaveNode(id: "dup-node", title: "First", status: .pending, reviewCycle: 0)
        let dup2 = PlanWeaveNode(id: "dup-node", title: "Second", status: .passed, reviewCycle: 2)
        let graph = PlanWeaveGraph(title: "Dup DAG", repoRootPath: dir.path, nodes: [dup1, dup2])

        _ = try await store.savePlan(graph)
        let state = try XCTUnwrap(await store.loadState(repoRootPath: dir.path))
        XCTAssertEqual(state.nodeStatuses["dup-node"], .passed)
        XCTAssertEqual(state.reviewCycles["dup-node"], 2)
    }

    func testSkillRegistryFrontmatterEscapesAndMtimeCacheInvalidation() async throws {
        // 1. Frontmatter ignores `----` horizontal rules inside header comments and unescapes double-quoted YAML
        let tricky = """
        ---
        name: "quoted-\\"skill\\""
        description: "Line1\\nLine2 \\\\ path"
        # ---- not a closing fence
        summary: 'It''s valid'
        ---

        Body content after fence.
        """
        let parsed = SkillRegistry.parseFrontmatter(from: tricky)
        XCTAssertEqual(parsed.name, "quoted-\"skill\"")
        XCTAssertEqual(parsed.description, "Line1\nLine2 \\ path")
        XCTAssertEqual(parsed.summary, "It's valid")
        XCTAssertEqual(parsed.body, "Body content after fence.")

        // 2. Directory/file mtime cache avoids redundant reads and invalidates when modified
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let skillDir = fakeHome.appendingPathComponent(".agents/skills/my-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let skillFile = skillDir.appendingPathComponent("SKILL.md")
        try Data("---\nname: my-skill\ndescription: v1\n---\nBody V1\n".utf8).write(to: skillFile)

        let registry = SkillRegistry(userHome: fakeHome.path)
        let list1 = await registry.listSkills()
        let readCount1 = await registry.skillDiskReadCount
        let list2 = await registry.listSkills()
        let readCount2 = await registry.skillDiskReadCount
        XCTAssertEqual(readCount1, readCount2)
        let skill1 = try XCTUnwrap(list1.first(where: { $0.name == "my-skill" }))
        XCTAssertEqual(skill1.description, "v1")
        XCTAssertEqual(list2.first(where: { $0.name == "my-skill" })?.description, "v1")
        let body1 = await registry.loadBody(for: skill1)
        XCTAssertEqual(body1, "Body V1")

        // Mutate file content & bump mtime -> cache must invalidate
        try Data("---\nname: my-skill\ndescription: v2-updated\n---\nBody V2 Updated\n".utf8).write(to: skillFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: skillFile.path
        )
        let list3 = await registry.listSkills()
        let readCount3 = await registry.skillDiskReadCount
        XCTAssertGreaterThan(readCount3, readCount2)
        let skill3 = try XCTUnwrap(list3.first(where: { $0.name == "my-skill" }))
        XCTAssertEqual(skill3.description, "v2-updated")
        let body3 = await registry.loadBody(for: skill3)
        XCTAssertEqual(body3, "Body V2 Updated")
    }

    // MARK: - ScheduledTaskDraft & Execution Target Resolution

    func testScheduledTaskDraftCreationEditingAndTargetResolution() async throws {
        let dir = try makeTempDir()
        let repoA = dir.appendingPathComponent("RepoA", isDirectory: true)
        let repoB = dir.appendingPathComponent("RepoB", isDirectory: true)
        let wtB = dir.appendingPathComponent("RepoB-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtB, withIntermediateDirectories: true)

        // 1. Draft validation & No-Project creation (including explicit provider/model/reasoningEffort)
        var noProjectDraft = ScheduledTaskDraft(
            defaultRepoRootPath: "   ",
            defaultModelSelection: ModelSelection(
                provider: .codex,
                instanceID: "codex-work",
                modelID: "gpt-5.3-codex",
                reasoningEffort: "high"
            )
        )
        noProjectDraft.name = "Morning Notes"
        noProjectDraft.prompt = "Summarize today's reminders"
        noProjectDraft.kind = .fixedTime
        noProjectDraft.fixedTimeHHMM = "99:99"
        XCTAssertNotNil(noProjectDraft.scheduleValidationMessage)
        XCTAssertNil(noProjectDraft.buildRecord())

        noProjectDraft.fixedTimeHHMM = "08:30"
        XCTAssertNil(noProjectDraft.scheduleValidationMessage)
        let noProjectRecord = try XCTUnwrap(noProjectDraft.buildRecord())
        XCTAssertNil(noProjectRecord.repoRootPath)
        XCTAssertEqual(noProjectRecord.fixedTimeHHMM, "08:30")
        XCTAssertEqual(noProjectRecord.modelSelection?.provider, .codex)
        XCTAssertEqual(noProjectRecord.modelSelection?.instanceID, "codex-work")
        XCTAssertEqual(noProjectRecord.modelSelection?.modelID, "gpt-5.3-codex")
        XCTAssertEqual(noProjectRecord.modelSelection?.reasoningEffort, "high")

        // 2. Editing an existing task preserves identity/history, updates model/reasoning, & resets targetThreadID only when project changes
        let existingThreadID = UUID()
        let existingTask = ScheduledTaskRecord(
            id: UUID(),
            name: "Watch RepoA",
            isEnabled: true,
            kind: .interval,
            intervalSeconds: 900,
            threadMode: .continueThread,
            targetThreadID: existingThreadID,
            repoRootPath: repoA.path,
            prompt: "Check git status",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5", reasoningEffort: "medium"),
            runtimeMode: .readOnly,
            isHeartbeat: true,
            timeoutSeconds: 450,
            lastStatus: "heartbeat-ok"
        )

        var editSameProject = ScheduledTaskDraft(task: existingTask)
        editSameProject.prompt = "Check git status and tests"
        editSameProject.repoRootPath = repoA.path + "/"
        editSameProject.modelSelection = ModelSelection(
            provider: .claude,
            instanceID: "claude-default",
            modelID: "claude-sonnet-4-5",
            reasoningEffort: "xhigh"
        )
        let updatedSame = try XCTUnwrap(editSameProject.buildRecord(updating: existingTask))
        XCTAssertEqual(updatedSame.id, existingTask.id)
        XCTAssertEqual(updatedSame.targetThreadID, existingThreadID)
        XCTAssertEqual(updatedSame.modelSelection?.provider, .claude)
        XCTAssertEqual(updatedSame.modelSelection?.modelID, "claude-sonnet-4-5")
        XCTAssertEqual(updatedSame.modelSelection?.reasoningEffort, "xhigh")
        XCTAssertEqual(updatedSame.timeoutSeconds, 450)
        XCTAssertEqual(updatedSame.lastStatus, "heartbeat-ok")

        var editSwitchToNoProject = ScheduledTaskDraft(task: existingTask)
        editSwitchToNoProject.repoRootPath = nil
        editSwitchToNoProject.modelSelection = nil
        editSwitchToNoProject.isHeartbeat = false
        let updatedNoProj = try XCTUnwrap(editSwitchToNoProject.buildRecord(updating: existingTask))
        XCTAssertEqual(updatedNoProj.id, existingTask.id)
        XCTAssertNil(updatedNoProj.targetThreadID)
        XCTAssertNil(updatedNoProj.repoRootPath)
        XCTAssertNil(updatedNoProj.modelSelection)
        XCTAssertFalse(updatedNoProj.isHeartbeat)

        // 3. Execution target resolution (No Project vs Root vs Worktree vs Unlisted)
        let idA = UUID()
        let idB = UUID()
        let idWtB = UUID()
        let openProjects = [
            ScheduledTaskProjectCandidate(id: idA, path: repoA.path, repoRootPath: repoA.path),
            ScheduledTaskProjectCandidate(id: idB, path: repoB.path, repoRootPath: repoB.path),
            ScheduledTaskProjectCandidate(id: idWtB, path: wtB.path, repoRootPath: repoB.path),
        ]

        let scratchTarget = ScheduledTaskExecutionResolver.resolveTarget(
            taskRepoRootPath: nil,
            openProjects: openProjects,
            createScratchDirectory: { "/tmp/dif-scratch-test" }
        )
        XCTAssertNil(scratchTarget.projectID)
        XCTAssertNil(scratchTarget.repoRootPath)
        XCTAssertEqual(scratchTarget.worktreePath, "/tmp/dif-scratch-test")

        let wtTarget = ScheduledTaskExecutionResolver.resolveTarget(
            taskRepoRootPath: wtB.path,
            openProjects: openProjects
        )
        XCTAssertEqual(wtTarget.projectID, idWtB)
        XCTAssertEqual(wtTarget.repoRootPath, repoB.path)
        XCTAssertEqual(wtTarget.worktreePath, wtB.path)

        let closedPath = dir.appendingPathComponent("ClosedRepo", isDirectory: true).path
        let unlistedTarget = ScheduledTaskExecutionResolver.resolveTarget(
            taskRepoRootPath: closedPath,
            openProjects: openProjects
        )
        XCTAssertNil(unlistedTarget.projectID)
        XCTAssertEqual(unlistedTarget.repoRootPath, closedPath)
        XCTAssertEqual(unlistedTarget.worktreePath, closedPath)

        // 4. Thread matching guard for .continueThread
        let projAThread = AgentThreadRecord(
            title: "T-A",
            projectID: idA,
            repoRootPath: repoA.path,
            worktreePath: repoA.path
        )
        let noProjThread = AgentThreadRecord(
            title: "T-NoProj",
            projectID: nil,
            repoRootPath: nil,
            worktreePath: "/tmp/dif-scratch-12345678"
        )
        XCTAssertFalse(ScheduledTaskExecutionResolver.threadMatchesTarget(projAThread, target: scratchTarget))
        XCTAssertTrue(ScheduledTaskExecutionResolver.threadMatchesTarget(noProjThread, target: scratchTarget))
        XCTAssertTrue(ScheduledTaskExecutionResolver.threadMatchesTarget(projAThread, target: ScheduledTaskExecutionTarget(projectID: idA, repoRootPath: repoA.path, worktreePath: repoA.path)))
        XCTAssertFalse(ScheduledTaskExecutionResolver.threadMatchesTarget(projAThread, target: wtTarget))

        // 5. SchedulerService.upsert persists edits including clearing repoRootPath to nil
        let scheduler = SchedulerService(fileURL: dir.appendingPathComponent("schedules.json"), respectsEdition: false)
        _ = await scheduler.upsert(existingTask)
        _ = await scheduler.upsert(updatedNoProj)
        let fetched = await scheduler.task(id: existingTask.id)
        XCTAssertNil(fetched?.repoRootPath)
        XCTAssertFalse(fetched?.isHeartbeat ?? true)
        XCTAssertNil(fetched?.targetThreadID)
    }
}
