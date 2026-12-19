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
            shouldAutoFetch: { _ in true },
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

    func testSSHRemoteTargetParsing() {
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "git@github.com:org/repo.git"),
            GitSSHRemoteTarget(user: "git", host: "github.com", port: nil)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "ssh://git@gitlab.internal:2222/team/repo.git"),
            GitSSHRemoteTarget(user: "git", host: "gitlab.internal", port: 2222)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "git+ssh://dev@code.example.com/repo.git"),
            GitSSHRemoteTarget(user: "dev", host: "code.example.com", port: nil)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "[git@code.example.com:2200]:team/repo.git"),
            GitSSHRemoteTarget(user: "git", host: "code.example.com", port: 2200)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "[::1]:repo.git"),
            GitSSHRemoteTarget(user: nil, host: "::1", port: nil)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "[git@::1]:repo.git"),
            GitSSHRemoteTarget(user: "git", host: "::1", port: nil)
        )
        XCTAssertEqual(
            GitSSHRemoteTarget.parse(from: "ssh://[::1]:2222/org/repo.git"),
            GitSSHRemoteTarget(user: nil, host: "::1", port: 2222)
        )
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "ssh://[::1]garbage/repo.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "[::1]garbage:repo.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "https://github.com/org/repo.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "http://gitlab.internal/org/repo.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "git://github.com/org/repo.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "file:///tmp/remote.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "/tmp/remote.git"))
        XCTAssertNil(GitSSHRemoteTarget.parse(from: "-oProxyCommand=evil:repo.git"))
    }

    func testSSHResolvedConfigOnePasswordAndControlMasterDetection() {
        let onePasswordNoMux = """
        controlmaster false
        identityagent /Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock
        controlpersist no
        """
        let parsed1 = GitSSHResolvedConfig.parse(sshGOutput: onePasswordNoMux)
        XCTAssertTrue(parsed1.usesOnePasswordAgent(environment: [:]))
        XCTAssertFalse(parsed1.hasPersistentControlMaster)

        let onePasswordWithMux = """
        controlmaster auto
        controlpath /tmp/ssh-%C
        controlpersist 10m
        identityagent /Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock
        """
        let parsed2 = GitSSHResolvedConfig.parse(sshGOutput: onePasswordWithMux)
        XCTAssertTrue(parsed2.usesOnePasswordAgent(environment: [:]))
        XCTAssertTrue(parsed2.hasPersistentControlMaster)

        let envSockConfig = """
        controlmaster false
        controlpersist no
        """
        let parsed3 = GitSSHResolvedConfig.parse(sshGOutput: envSockConfig)
        XCTAssertFalse(parsed3.usesOnePasswordAgent(environment: [:]))
        XCTAssertTrue(parsed3.usesOnePasswordAgent(environment: [
            "SSH_AUTH_SOCK": "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
        ]))

        // Explicit `IdentityAgent none` must NOT fall back to checking `SSH_AUTH_SOCK`.
        let explicitNoneConfig = """
        controlmaster false
        identityagent none
        controlpersist no
        """
        let parsed4 = GitSSHResolvedConfig.parse(sshGOutput: explicitNoneConfig)
        XCTAssertFalse(parsed4.usesOnePasswordAgent(environment: [
            "SSH_AUTH_SOCK": "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
        ]))
    }

    func testSSHMultiplexerRespectsOnePasswordAndUserOverrides() async {
        let dummyDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let mux = GitSSHMultiplexer(
            configResolver: { _, _, _ in
                GitSSHResolvedConfig(
                    identityAgent: "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
                    controlMaster: "false",
                    controlPath: nil,
                    controlPersist: "no"
                )
            },
            repoSSHCommandLookup: { _ in nil },
            controlDirectoryProvider: { "/tmp/dif-ssh-test" },
            baseEnvironmentProvider: { [:] }
        )

        let sshEnv = await mux.extraGitEnvironment(
            forRemoteURL: "git@github.com:org/repo.git",
            in: dummyDir
        )
        let cmd = sshEnv["GIT_SSH_COMMAND"] ?? ""
        XCTAssertTrue(cmd.contains("ControlMaster=auto"))
        XCTAssertTrue(cmd.contains("ControlPath='/tmp/dif-ssh-test/%C'"))
        XCTAssertTrue(cmd.contains("ControlPersist=30m"))
        XCTAssertTrue(cmd.contains("ServerAliveInterval=60"))

        // HTTPS remotes should not receive SSH multiplexing env.
        let httpsEnv = await mux.extraGitEnvironment(
            forRemoteURL: "https://github.com/org/repo.git",
            in: dummyDir
        )
        XCTAssertTrue(httpsEnv.isEmpty)

        // Plain OpenSSH GIT_SSH_COMMAND is preserved as prefix while appending multiplexing options.
        let customSSHFlagEnv = await mux.extraGitEnvironment(
            forRemoteURL: "git@github.com:org/repo.git",
            in: dummyDir,
            existingEnvironment: ["GIT_SSH_COMMAND": "ssh -i ~/.ssh/custom -oUserKnownHostsFile=/tmp/MY_FILE"]
        )
        XCTAssertTrue((customSSHFlagEnv["GIT_SSH_COMMAND"] ?? "").hasPrefix("ssh -i ~/.ssh/custom -oUserKnownHostsFile=/tmp/MY_FILE -o ControlMaster=auto"))

        // Explicit ControlMaster, control short flags (-M/-S), custom config (-F), `--`, and unterminated quotes must not be augmented.
        for rejected in [
            "ssh -o ControlMaster=no",
            "ssh -S none",
            "ssh -S/tmp/custom.sock",
            "ssh -M",
            "ssh -MN",
            "ssh -F /custom/ssh_config",
            "ssh --",
            "ssh -i '/unterminated/path",
            "/usr/local/bin/custom-ssh-wrapper.sh",
        ] {
            let env = await mux.extraGitEnvironment(
                forRemoteURL: "git@github.com:org/repo.git",
                in: dummyDir,
                existingEnvironment: ["GIT_SSH_COMMAND": rejected]
            )
            XCTAssertTrue(env.isEmpty, "Should not augment custom SSH command: \(rejected)")
        }

        // Plain Homebrew OpenSSH core.sshCommand (e.g. /opt/homebrew/bin/ssh) is augmented while preserved.
        let homebrewMux = GitSSHMultiplexer(
            configResolver: { _, _, _ in
                GitSSHResolvedConfig(
                    identityAgent: "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
                    controlMaster: "false",
                    controlPath: nil,
                    controlPersist: "no"
                )
            },
            repoSSHCommandLookup: { _ in "/opt/homebrew/bin/ssh" },
            controlDirectoryProvider: { "/tmp/dif-ssh-test" },
            baseEnvironmentProvider: { [:] }
        )
        let homebrewEnv = await homebrewMux.extraGitEnvironment(
            forRemoteURL: "git@github.com:org/repo.git",
            in: dummyDir
        )
        XCTAssertTrue((homebrewEnv["GIT_SSH_COMMAND"] ?? "").hasPrefix("'/opt/homebrew/bin/ssh' -o ControlMaster=auto"))

        // Custom wrapper in core.sshCommand must be respected.
        let repoOverrideMux = GitSSHMultiplexer(
            configResolver: { _, _, _ in
                GitSSHResolvedConfig(
                    identityAgent: "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
                    controlMaster: "false",
                    controlPath: nil,
                    controlPersist: "no"
                )
            },
            repoSSHCommandLookup: { _ in "/usr/local/bin/my-ssh-wrapper" },
            controlDirectoryProvider: { "/tmp/dif-ssh-test" },
            baseEnvironmentProvider: { [:] }
        )
        let repoOverrideEnv = await repoOverrideMux.extraGitEnvironment(
            forRemoteURL: "git@github.com:org/repo.git",
            in: dummyDir
        )
        XCTAssertTrue(repoOverrideEnv.isEmpty)

        // Host with user-configured persistent ControlMaster must not be overridden.
        let userMuxed = GitSSHMultiplexer(
            configResolver: { _, _, _ in
                GitSSHResolvedConfig(
                    identityAgent: "/Users/dev/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
                    controlMaster: "auto",
                    controlPath: "/tmp/my-ssh-%C",
                    controlPersist: "600"
                )
            },
            repoSSHCommandLookup: { _ in nil },
            controlDirectoryProvider: { "/tmp/dif-ssh-test" },
            baseEnvironmentProvider: { [:] }
        )
        let userMuxEnv = await userMuxed.extraGitEnvironment(
            forRemoteURL: "git@github.com:org/repo.git",
            in: dummyDir
        )
        XCTAssertTrue(userMuxEnv.isEmpty)

        // Control path length guard rejects directories that would exceed macOS sun_path limit.
        XCTAssertNil(GitSSHMultiplexer.buildMultiplexedSSHCommand(
            controlDirectory: "/tmp/" + String(repeating: "a", count: 70)
        ))
        XCTAssertTrue(GitSSHMultiplexer.isControlSocketFailureMessage("mux_client_request_session: read from master failed"))
        XCTAssertFalse(GitSSHMultiplexer.isControlSocketFailureMessage("Permission denied (publickey)."))
    }

    @MainActor
    func testPerProjectAutoFetchDisablePersistsAndSharesAcrossWorktreesAndSubdirs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dif-per-project-autofetch-\(UUID().uuidString)")
        let repoURL = root.appendingPathComponent("main-repo")
        let subDirURL = repoURL.appendingPathComponent("nested/subdir")
        let worktreeURL = root.appendingPathComponent("linked-wt")
        try fm.createDirectory(at: subDirURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func runGit(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Git.executable)
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardError = Pipe()
            p.standardOutput = Pipe()
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try runGit(["init", "-q", "-b", "main", repoURL.path], in: root)
        try runGit(["config", "user.name", "Dev"], in: repoURL)
        try runGit(["config", "user.email", "dev@example.invalid"], in: repoURL)
        try Data("hello\n".utf8).write(to: repoURL.appendingPathComponent("a.txt"))
        try runGit(["add", "-A"], in: repoURL)
        try runGit(["commit", "-q", "-m", "Init"], in: repoURL)
        try runGit(["worktree", "add", "-q", "-b", "feat", worktreeURL.path], in: repoURL)

        let suiteName = "dif-per-project-autofetch-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated UserDefaults suite")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s1 = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertTrue(s1.isAutoFetchEffective(for: repoURL))
        XCTAssertTrue(s1.isAutoFetchEffective(for: subDirURL))
        XCTAssertTrue(s1.isAutoFetchEffective(for: worktreeURL))

        // Disabling on the main repo also disables nested subdirectories and linked worktrees.
        s1.setAutoFetchDisabled(true, for: repoURL)
        XCTAssertTrue(s1.isAutoFetchDisabled(for: repoURL))
        XCTAssertTrue(s1.isAutoFetchDisabled(for: subDirURL))
        XCTAssertTrue(s1.isAutoFetchDisabled(for: worktreeURL))
        XCTAssertFalse(s1.isAutoFetchEffective(for: subDirURL))
        XCTAssertFalse(s1.isAutoFetchEffective(for: worktreeURL))
        XCTAssertEqual(Set(s1.lastSaveWrittenKeys), ["autoFetchDisabledRepoKeys"])

        let s2 = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertTrue(s2.isAutoFetchDisabled(for: repoURL))
        XCTAssertTrue(s2.isAutoFetchDisabled(for: subDirURL))
        XCTAssertTrue(s2.isAutoFetchDisabled(for: worktreeURL))

        // Re-enabling from the linked worktree clears the shared exclusion.
        s2.setAutoFetchDisabled(false, for: worktreeURL)
        XCTAssertFalse(s2.isAutoFetchDisabled(for: repoURL))
        XCTAssertFalse(s2.isAutoFetchDisabled(for: subDirURL))
        XCTAssertTrue(s2.isAutoFetchEffective(for: repoURL))
    }
}
