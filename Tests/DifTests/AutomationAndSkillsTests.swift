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

        XCTAssertTrue(Set(["soul-engineer", "developer", "architect", "researcher"]).isSubset(of: ids))
        XCTAssertTrue(ids.contains("alma-soul"))
        XCTAssertTrue(ids.contains("security-reviewer"))
        XCTAssertTrue(ids.contains("swift-expert"))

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
}
