import XCTest
@testable import DifKit

final class AutoFetchTests: XCTestCase {
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Date

        init(_ now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.now = now
        }

        func current() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return now
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            now = now.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private actor InvocationCounter {
        var countsByRemote: [String: Int] = [:]
        func record(_ remote: String) {
            countsByRemote[remote, default: 0] += 1
        }
        func count(for remote: String) -> Int {
            countsByRemote[remote, default: 0]
        }
    }

    private actor ErrorBox {
        var message: String?
        func set(_ value: String?) { message = value }
        func get() -> String? { message }
    }

    func testRemoteHostClassifierDistinguishesGitHubAndSelfHostedRemotes() {
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "https://github.com/org/repo.git"),
            .github(host: "github.com")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "git@github.com:org/repo.git"),
            .github(host: "github.com")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "ssh://git@ssh.github.com:443/org/repo.git"),
            .github(host: "ssh.github.com")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "https://gist.github.com/user/12345.git"),
            .github(host: "gist.github.com")
        )

        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "https://gitlab.internal.company.com/team/app.git"),
            .nonGitHub(host: "gitlab.internal.company.com")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "git@10.0.0.15:group/service.git"),
            .nonGitHub(host: "10.0.0.15")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "http://192.168.1.50:8080/team/repo.git"),
            .nonGitHub(host: "192.168.1.50")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "ssh://git@git.company.local:2222/team/repo.git"),
            .nonGitHub(host: "git.company.local")
        )
        // Path containing "github.com" on an intranet GitLab host must NOT be classified as GitHub.
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "https://gitlab.internal/mirrors/github.com-mirror.git"),
            .nonGitHub(host: "gitlab.internal")
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "/tmp/bare-remote.git"),
            .nonGitHub(host: nil)
        )
        XCTAssertEqual(
            GitRemoteHostClassifier.classify(url: "file:///Users/dev/repos/origin.git"),
            .nonGitHub(host: nil)
        )
    }

    func testParseRemoteVerboseOutputHandlesPartialClonesAndPushLines() {
        let output = """
        origin\tgit@gitlab.internal:team/app.git (fetch)
        origin\tgit@gitlab.internal:team/app.git (push)
        github\thttps://github.com/org/app.git (fetch) [blob:none]
        github\thttps://github.com/org/app.git (push)
        """
        let endpoints = GitRemoteInspector.parseRemoteVerboseOutput(output)
        XCTAssertEqual(endpoints.count, 2)
        XCTAssertEqual(endpoints[0], GitRemoteEndpoint(
            name: "origin",
            url: "git@gitlab.internal:team/app.git",
            hostKind: .nonGitHub(host: "gitlab.internal")
        ))
        XCTAssertEqual(endpoints[1], GitRemoteEndpoint(
            name: "github",
            url: "https://github.com/org/app.git",
            hostKind: .github(host: "github.com")
        ))
    }

    func testNonGitHubRemoteIsNeverThrottledWhileGitHubEnforcesCooldownAndBackoff() async {
        let clock = TestClock()
        let counter = InvocationCounter()
        let errBox = ErrorBox()

        let gitlabRepo = URL(fileURLWithPath: "/tmp/repo-gitlab")
        let githubRepoA = URL(fileURLWithPath: "/tmp/repo-github-a")
        let githubRepoB = URL(fileURLWithPath: "/tmp/repo-github-b")

        let coordinator = GitAutoFetchCoordinator(
            config: .init(
                githubMinimumCooldown: 180,
                githubFailureBaseCooldown: 60,
                githubRateLimitBaseCooldown: 300,
                githubMaxBackoff: 900,
                fetchTimeoutSeconds: 10
            ),
            nowProvider: { clock.current() },
            remotesProvider: { dir in
                if dir == gitlabRepo {
                    return [GitRemoteEndpoint(name: "origin", url: "git@gitlab.internal:team/app.git", hostKind: .nonGitHub(host: "gitlab.internal"))]
                } else {
                    return [GitRemoteEndpoint(name: "origin", url: "https://github.com/org/\(dir.lastPathComponent).git", hostKind: .github(host: "github.com"))]
                }
            },
            refsSnapshotProvider: { _ in "refs/remotes/origin/main\tabc" },
            fetchExecutor: { dir, remote, _, _ in
                await counter.record("\(dir.lastPathComponent):\(remote)")
                if dir != gitlabRepo, let err = await errBox.get() {
                    return .failure(GitAutoFetchError(message: err, timedOut: false))
                }
                return .success(())
            }
        )

        // Non-GitHub intranet GitLab: 5 consecutive fetches with 0 elapsed seconds all execute immediately.
        for _ in 0..<5 {
            let res = await coordinator.fetch(in: gitlabRepo)
            XCTAssertEqual(res.reports.first?.outcome, GitAutoFetchCoordinator.RemoteFetchOutcome.fetched(updatedRefs: false))
        }
        let gitlabCount = await counter.count(for: "repo-gitlab:origin")
        XCTAssertEqual(gitlabCount, 5)

        // GitHub repo A: first succeeds, second within 180s cooldown is skipped.
        let firstGH = await coordinator.fetch(in: githubRepoA)
        XCTAssertEqual(firstGH.reports.first?.outcome, GitAutoFetchCoordinator.RemoteFetchOutcome.fetched(updatedRefs: false))
        clock.advance(by: 30)
        let secondGH = await coordinator.fetch(in: githubRepoA)
        guard case .skipped(.githubCooldown) = secondGH.reports.first?.outcome else {
            return XCTFail("Expected .githubCooldown, got \(String(describing: secondGH.reports.first?.outcome))")
        }

        // Bypassing rate limit (manual fetch) still executes immediately.
        let manualGH = await coordinator.fetch(in: githubRepoA, bypassRateLimit: true)
        XCTAssertEqual(manualGH.reports.first?.outcome, GitAutoFetchCoordinator.RemoteFetchOutcome.fetched(updatedRefs: false))

        // After cooldown expires and GitHub returns 429 rate-limit, host-wide backoff protects repo B as well.
        clock.advance(by: 200)
        await errBox.set("error: HTTP 429 too many requests (Retry-After: 420)")
        let rateLimited = await coordinator.fetch(in: githubRepoA)
        XCTAssertEqual(
            rateLimited.reports.first?.outcome,
            GitAutoFetchCoordinator.RemoteFetchOutcome.failed(message: "error: HTTP 429 too many requests (Retry-After: 420)", rateLimited: true)
        )

        let repoB = await coordinator.fetch(in: githubRepoB)
        guard case .skipped(.githubRateLimitBackoff) = repoB.reports.first?.outcome else {
            return XCTFail("Expected .githubRateLimitBackoff for second GitHub repo, got \(String(describing: repoB.reports.first?.outcome))")
        }

        // Meanwhile, intranet GitLab remains completely unaffected during GitHub rate-limit backoff.
        let gitlabDuringGHBackoff = await coordinator.fetch(in: gitlabRepo)
        XCTAssertEqual(gitlabDuringGHBackoff.reports.first?.outcome, GitAutoFetchCoordinator.RemoteFetchOutcome.fetched(updatedRefs: false))
    }

    func testRealRepositoryAutoFetchUpdatesBehindCountWithoutWritingFetchHead() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dif-autofetch-test-\(UUID().uuidString)")
        let remoteURL = root.appendingPathComponent("remote.git")
        let localURL = root.appendingPathComponent("local")
        let teammateURL = root.appendingPathComponent("teammate")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func runGit(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Git.executable)
            p.arguments = args
            p.currentDirectoryURL = dir
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                XCTFail("git \(args.joined(separator: " ")) failed: \(msg)")
            }
        }

        try runGit(["init", "--bare", "-q", "-b", "main", remoteURL.path], in: root)
        try runGit(["clone", "-q", remoteURL.path, localURL.path], in: root)
        try runGit(["config", "user.name", "Dev"], in: localURL)
        try runGit(["config", "user.email", "dev@example.invalid"], in: localURL)
        try Data("v1\n".utf8).write(to: localURL.appendingPathComponent("file.txt"))
        try runGit(["add", "-A"], in: localURL)
        try runGit(["commit", "-q", "-m", "Initial"], in: localURL)
        try runGit(["push", "-q", "-u", "origin", "main"], in: localURL)

        try runGit(["clone", "-q", remoteURL.path, teammateURL.path], in: root)
        try runGit(["config", "user.name", "Teammate"], in: teammateURL)
        try runGit(["config", "user.email", "teammate@example.invalid"], in: teammateURL)
        try Data("v2\n".utf8).write(to: teammateURL.appendingPathComponent("file.txt"))
        try runGit(["add", "file.txt"], in: teammateURL)
        try runGit(["commit", "-q", "-m", "Remote commit"], in: teammateURL)
        try runGit(["push", "-q", "origin", "main"], in: teammateURL)

        let beforeStatus = try await Git.status(in: localURL)
        XCTAssertEqual(beforeStatus.behind, 0)

        let fetchHeadPath = localURL.appendingPathComponent(".git/FETCH_HEAD").path
        try? fm.removeItem(atPath: fetchHeadPath)

        let coordinator = GitAutoFetchCoordinator()
        let result = await coordinator.fetch(in: localURL)
        XCTAssertTrue(result.didUpdateRefs)
        XCTAssertFalse(fm.fileExists(atPath: fetchHeadPath), "Background auto-fetch must use --no-write-fetch-head")

        let afterStatus = try await Git.status(in: localURL)
        XCTAssertEqual(afterStatus.behind, 1)

        // Repeating auto-fetch on the non-GitHub local remote is not rate-limited and reports updatedRefs = false.
        let second = await coordinator.fetch(in: localURL)
        XCTAssertFalse(second.didUpdateRefs)
        XCTAssertEqual(second.reports.first?.outcome, GitAutoFetchCoordinator.RemoteFetchOutcome.fetched(updatedRefs: false))
    }

    func testConnectVCSServicePeriodicAutoFetchEmitsRemoteUpdateForNonGitHubRepo() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dif-connect-autofetch-\(UUID().uuidString)")
        let remoteURL = root.appendingPathComponent("remote.git")
        let localURL = root.appendingPathComponent("local")
        let teammateURL = root.appendingPathComponent("teammate")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func runGit(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Git.executable)
            p.arguments = args
            p.currentDirectoryURL = dir
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try runGit(["init", "--bare", "-q", "-b", "main", remoteURL.path], in: root)
        try runGit(["clone", "-q", remoteURL.path, localURL.path], in: root)
        try runGit(["config", "user.name", "Dev"], in: localURL)
        try runGit(["config", "user.email", "dev@example.invalid"], in: localURL)
        try Data("v1\n".utf8).write(to: localURL.appendingPathComponent("a.txt"))
        try runGit(["add", "-A"], in: localURL)
        try runGit(["commit", "-q", "-m", "Init"], in: localURL)
        try runGit(["push", "-q", "-u", "origin", "main"], in: localURL)

        let vcs = ConnectVCSService(
            autoFetchCoordinator: GitAutoFetchCoordinator(),
            shouldAutoFetch: { true },
            pollIntervalNs: 120_000_000
        )
        let sub = await vcs.subscribeStatus(cwd: localURL.path, includeRemote: true)
        XCTAssertEqual(sub.initialSnapshot["remote"]?["behindCount"]?.intValue, 0)

        let collectTask = Task<[JSONValue], Never> {
            var events: [JSONValue] = []
            for await event in sub.stream {
                events.append(event)
                if event["_tag"]?.stringValue == "remoteUpdated",
                   event["remote"]?["behindCount"]?.intValue == 1 {
                    break
                }
            }
            return events
        }

        // Push a new commit from teammate while subscription is active.
        try runGit(["clone", "-q", remoteURL.path, teammateURL.path], in: root)
        try runGit(["config", "user.name", "Teammate"], in: teammateURL)
        try runGit(["config", "user.email", "teammate@example.invalid"], in: teammateURL)
        try Data("v2\n".utf8).write(to: teammateURL.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: teammateURL)
        try runGit(["commit", "-q", "-m", "Upstream update"], in: teammateURL)
        try runGit(["push", "-q", "origin", "main"], in: teammateURL)

        let received = await withTaskGroup(of: [JSONValue].self) { group in
            group.addTask { await collectTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        await sub.cancel()
        await vcs.stopAllWatchers()

        XCTAssertTrue(received.contains {
            $0["_tag"]?.stringValue == "remoteUpdated" && $0["remote"]?["behindCount"]?.intValue == 1
        })
    }

    @MainActor
    func testAutoFetchSettingsPersistIncrementally() {
        let suiteName = "dif-autofetch-settings-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated UserDefaults suite")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertTrue(s1.autoFetchEnabled)
        XCTAssertEqual(s1.autoFetchInterval, .seconds30)

        s1.autoFetchEnabled = false
        s1.autoFetchInterval = .minutes5
        s1.save()
        XCTAssertEqual(Set(s1.lastSaveWrittenKeys), ["autoFetchEnabled", "autoFetchIntervalSeconds"])

        let s2 = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertFalse(s2.autoFetchEnabled)
        XCTAssertEqual(s2.autoFetchInterval, .minutes5)
    }
}
