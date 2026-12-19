import Foundation

/// Host classification for a Git remote URL, separating rate-limited public GitHub
/// remotes from self-hosted / intranet Git servers (e.g. self-hosted GitLab).
enum GitRemoteHostKind: Equatable, Hashable, Sendable {
    case github(host: String)
    case nonGitHub(host: String?)

    var isGitHub: Bool {
        if case .github = self { return true }
        return false
    }

    var host: String? {
        switch self {
        case .github(let host): return host
        case .nonGitHub(let host): return host
        }
    }
}

/// Parses and classifies Git remote URLs across HTTPS, SSH, SCP-like SSH, `git://`, and local paths.
enum GitRemoteHostClassifier {
    /// Extracts the normalized lowercase hostname (without port or userinfo) from a Git remote URL,
    /// or `nil` for local filesystem / `file://` remotes.
    static func parseHost(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Local paths and `file://` URLs are always non-network local remotes.
        if trimmed.hasPrefix("/")
            || trimmed.hasPrefix("./")
            || trimmed.hasPrefix("../")
            || trimmed.hasPrefix("~/")
            || trimmed.lowercased().hasPrefix("file://") {
            return nil
        }

        // Windows drive paths like `C:\repo` or `C:/repo` are local paths.
        if trimmed.count >= 3 {
            let chars = Array(trimmed)
            if chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\") {
                return nil
            }
        }

        if trimmed.contains("://") {
            if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
                return normalizeHost(host)
            }
            // Fallback for URLs with characters `URL(string:)` rejects.
            if let schemeRange = trimmed.range(of: "://") {
                let afterScheme = trimmed[schemeRange.upperBound...]
                let authority = afterScheme.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first ?? ""
                return extractHostFromAuthority(String(authority))
            }
            return nil
        }

        // SCP-like SSH syntax: `[user@]host[:port]:path/to/repo.git`
        if let colonIdx = trimmed.firstIndex(of: ":") {
            let beforeColon = String(trimmed[..<colonIdx])
            if !beforeColon.contains("/") && !beforeColon.isEmpty {
                // Handle bracketed SCP authority like `[git@host:2222]:path` or `[::1]:path`.
                if beforeColon.hasPrefix("[") {
                    if let closeBracket = trimmed.firstIndex(of: "]") {
                        let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
                        return extractHostFromAuthority(inside)
                    }
                }
                return extractHostFromAuthority(beforeColon)
            }
        }

        return nil
    }

    static func classify(url rawURL: String) -> GitRemoteHostKind {
        guard let host = parseHost(from: rawURL) else {
            return .nonGitHub(host: nil)
        }
        return isGitHubHost(host) ? .github(host: host) : .nonGitHub(host: host)
    }

    static func isGitHubHost(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        return normalized == "github.com" || normalized.hasSuffix(".github.com")
    }

    private static func extractHostFromAuthority(_ authority: String) -> String? {
        var working = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }
        if let atIdx = working.lastIndex(of: "@") {
            working = String(working[working.index(after: atIdx)...])
        }
        if working.hasPrefix("[") {
            if let close = working.firstIndex(of: "]") {
                let ipv6 = String(working[working.index(after: working.startIndex)..<close])
                return normalizeHost(ipv6)
            }
        }
        if let portColon = working.firstIndex(of: ":") {
            working = String(working[..<portColon])
        }
        let normalized = normalizeHost(working)
        return normalized.isEmpty ? nil : normalized
    }

    private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }
}

/// Configured Git remote endpoint resolved for a repository.
struct GitRemoteEndpoint: Equatable, Sendable {
    let name: String
    let url: String
    let hostKind: GitRemoteHostKind

    var isGitHub: Bool { hostKind.isGitHub }
}

/// Read-only helpers for resolving remotes, fetch URLs, and remote-tracking ref snapshots.
enum GitRemoteInspector {
    static let nonInteractiveGitEnv: [String: String] = [
        "GCM_INTERACTIVE": "never",
        "GIT_ASKPASS": "",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_PAGER": "cat",
        "GIT_TERMINAL_PROMPT": "0",
        "SSH_ASKPASS": "",
        "SSH_ASKPASS_REQUIRE": "never",
    ]

    /// Parses `git remote -v` output, keeping the first `(fetch)` URL per remote (matching Git's precedence).
    static func parseRemoteVerboseOutput(_ output: String) -> [GitRemoteEndpoint] {
        var result: [GitRemoteEndpoint] = []
        var seenNames = Set<String>()

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let tabIndex = line.firstIndex(of: "\t") else { continue }
            let name = String(line[..<tabIndex]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !seenNames.contains(name) else { continue }

            let rest = String(line[line.index(after: tabIndex)...]).trimmingCharacters(in: .whitespaces)
            // Lines look like `<url> (fetch)` or `<url> (fetch) [blob:none]`.
            guard let markerRange = rest.range(of: " (fetch)") else { continue }
            let suffix = rest[markerRange.upperBound...].trimmingCharacters(in: .whitespaces)
            guard suffix.isEmpty || suffix.hasPrefix("[") else { continue }

            let url = String(rest[..<markerRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !url.isEmpty else { continue }
            seenNames.insert(name)
            result.append(GitRemoteEndpoint(
                name: name,
                url: url,
                hostKind: GitRemoteHostClassifier.classify(url: url)
            ))
        }
        return result
    }

    /// Lists all configured fetch remotes and their classified host kinds.
    static func fetchRemotes(in dir: URL) async -> [GitRemoteEndpoint] {
        if let out = try? await Git.runString(
            ["remote", "-v"],
            in: dir,
            okStatuses: [0, 128],
            environment: nonInteractiveGitEnv
        ) {
            let parsed = parseRemoteVerboseOutput(out)
            if !parsed.isEmpty {
                return parsed
            }
        }
        let names = await Git.remotes(in: dir)
        guard !names.isEmpty else { return [] }
        var endpoints: [GitRemoteEndpoint] = []
        endpoints.reserveCapacity(names.count)
        for name in names {
            let url = (try? await Git.runString(
                ["remote", "get-url", "--", name],
                in: dir,
                okStatuses: [0, 128],
                environment: nonInteractiveGitEnv
            ))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            endpoints.append(GitRemoteEndpoint(
                name: name,
                url: url,
                hostKind: GitRemoteHostClassifier.classify(url: url)
            ))
        }
        return endpoints
    }

    /// Resolves the remote that tracks the current branch, falling back to `origin` or the first remote.
    static func preferredRemoteName(in dir: URL, remotes: [GitRemoteEndpoint]) async -> String? {
        guard !remotes.isEmpty else { return nil }
        let names = Set(remotes.map(\.name))
        if let headRef = try? await Git.runString(
            ["symbolic-ref", "--quiet", "HEAD"],
            in: dir,
            okStatuses: [0, 1],
            environment: nonInteractiveGitEnv
        ).trimmingCharacters(in: .whitespacesAndNewlines),
           !headRef.isEmpty,
           let upstreamRemote = try? await Git.runString(
            ["for-each-ref", "--format=%(upstream:remotename)", headRef],
            in: dir,
            okStatuses: [0, 128],
            environment: nonInteractiveGitEnv
           ).trimmingCharacters(in: .whitespacesAndNewlines),
           !upstreamRemote.isEmpty,
           upstreamRemote != ".",
           names.contains(upstreamRemote) {
            return upstreamRemote
        }
        if names.contains("origin") { return "origin" }
        return remotes.first?.name
    }

    /// Returns a canonical digest string representing all `refs/remotes` entries in `dir`.
    static func remoteRefsSnapshot(in dir: URL) async -> String? {
        try? await Git.runString(
            ["for-each-ref", "--format=%(refname)%09%(objectname)", "refs/remotes"],
            in: dir,
            okStatuses: [0, 128],
            environment: nonInteractiveGitEnv
        )
    }

    /// Returns true if any configured remote in `dir` points to GitHub (`github.com` / `*.github.com`).
    static func hasGitHubRemote(in dir: URL) async -> Bool {
        let remotes = await fetchRemotes(in: dir)
        return remotes.contains(where: \.isGitHub)
    }
}

/// Error returned by a background `git fetch` attempt.
struct GitAutoFetchError: Error, Equatable, Sendable {
    let message: String
    let timedOut: Bool
}

private struct GitAutoFetchTimeoutMarker: Error {}

/// Coordinates background `git fetch` execution across repositories and worktrees.
///
/// Policy:
/// - **GitHub remotes** (`github.com` / `*.github.com`): protected with a minimum cooldown between
///   background fetches and exponential backoff on failures / explicit rate-limit responses (plus
///   host-wide backoff on 429 / secondary rate limits).
/// - **Non-GitHub remotes** (intranet GitLab, self-hosted Git servers, local bare repos, etc.):
///   never subjected to GitHub cooldowns or rate-limit backoff; only concurrent in-flight calls for the
///   exact same `(gitCommonDir, remote)` coalesce so duplicate subprocesses are avoided.
actor GitAutoFetchCoordinator {
    static let shared = GitAutoFetchCoordinator()

    struct Config: Equatable, Sendable {
        var githubMinimumCooldown: TimeInterval = 180
        var githubFailureBaseCooldown: TimeInterval = 60
        var githubRateLimitBaseCooldown: TimeInterval = 300
        var githubMaxBackoff: TimeInterval = 900
        var fetchTimeoutSeconds: TimeInterval = 30

        static let `default` = Config()
    }

    enum SkipReason: Equatable, Sendable {
        case noRemotes
        case githubCooldown(retryAt: Date)
        case githubRateLimitBackoff(retryAt: Date)
        case githubFailureBackoff(retryAt: Date)
    }

    enum RemoteFetchOutcome: Equatable, Sendable {
        case fetched(updatedRefs: Bool)
        case skipped(SkipReason)
        case failed(message: String, rateLimited: Bool)
    }

    struct RemoteFetchReport: Equatable, Sendable {
        let remote: String
        let hostKind: GitRemoteHostKind
        let outcome: RemoteFetchOutcome
        let coalesced: Bool
    }

    struct RepoAutoFetchResult: Equatable, Sendable {
        let gitCommonDir: String
        let reports: [RemoteFetchReport]

        var didUpdateRefs: Bool {
            reports.contains {
                if case .fetched(true) = $0.outcome { return true }
                return false
            }
        }
    }

    typealias RemotesProvider = @Sendable (_ dir: URL) async -> [GitRemoteEndpoint]
    typealias RefsSnapshotProvider = @Sendable (_ dir: URL) async -> String?
    typealias FetchExecutor = @Sendable (
        _ dir: URL,
        _ remote: String,
        _ prune: Bool,
        _ timeoutSeconds: TimeInterval
    ) async -> Result<Void, GitAutoFetchError>

    private struct GitHubRemoteState: Sendable {
        var lastAttemptAt: Date?
        var lastSuccessAt: Date?
        var consecutiveFailures: Int = 0
        var backoffUntil: Date?
        var backoffIsRateLimit: Bool = false
    }

    private struct FetchTargetKey: Hashable, Sendable {
        let commonDir: String
        let remote: String
    }

    private let config: Config
    private let nowProvider: @Sendable () -> Date
    private let remotesProvider: RemotesProvider
    private let refsSnapshotProvider: RefsSnapshotProvider
    private let customFetchExecutor: FetchExecutor?

    private var githubStateByTarget: [FetchTargetKey: GitHubRemoteState] = [:]
    private var githubHostBackoffUntil: [String: Date] = [:]
    private var inFlightByTarget: [FetchTargetKey: Task<RemoteFetchReport, Never>] = [:]

    init(
        config: Config = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        remotesProvider: @escaping RemotesProvider = { dir in await GitRemoteInspector.fetchRemotes(in: dir) },
        refsSnapshotProvider: @escaping RefsSnapshotProvider = { dir in await GitRemoteInspector.remoteRefsSnapshot(in: dir) },
        fetchExecutor: FetchExecutor? = nil
    ) {
        self.config = config
        self.nowProvider = nowProvider
        self.remotesProvider = remotesProvider
        self.refsSnapshotProvider = refsSnapshotProvider
        self.customFetchExecutor = fetchExecutor
    }

    /// Runs a background (or forced) fetch for either `targetRemote` or all configured remotes in `dir`.
    func fetch(
        in dir: URL,
        targetRemote: String? = nil,
        prune: Bool = true,
        bypassRateLimit: Bool = false
    ) async -> RepoAutoFetchResult {
        let commonDirKey = Self.canonicalCommonDirKey(for: dir)
        let remotes = await remotesProvider(dir)
        let selectedRemotes: [GitRemoteEndpoint]
        if let targetRemote {
            if let matched = remotes.first(where: { $0.name == targetRemote }) {
                selectedRemotes = [matched]
            } else {
                return RepoAutoFetchResult(gitCommonDir: commonDirKey, reports: [])
            }
        } else {
            selectedRemotes = remotes
        }

        guard !selectedRemotes.isEmpty else {
            return RepoAutoFetchResult(gitCommonDir: commonDirKey, reports: [])
        }

        var reports: [RemoteFetchReport] = []
        reports.reserveCapacity(selectedRemotes.count)
        for endpoint in selectedRemotes {
            let report = await fetchSingleRemote(
                in: dir,
                commonDirKey: commonDirKey,
                endpoint: endpoint,
                prune: prune,
                bypassRateLimit: bypassRateLimit
            )
            reports.append(report)
        }
        return RepoAutoFetchResult(gitCommonDir: commonDirKey, reports: reports)
    }

    /// Records a GitHub rate-limit failure from an external GitHub tool (e.g. `gh pr view`) so
    /// background GitHub operations back off cleanly without affecting non-GitHub remotes.
    func recordExternalGitHubRateLimit(host: String = "github.com", message: String) {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard GitRemoteHostClassifier.isGitHubHost(normalizedHost) else { return }
        let now = nowProvider()
        let retryAt = Self.rateLimitRetryDate(from: message, now: now, fallbackCooldown: config.githubRateLimitBaseCooldown)
        let existing = githubHostBackoffUntil[normalizedHost]
        if existing == nil || retryAt > existing! {
            githubHostBackoffUntil[normalizedHost] = retryAt
        }
    }

    /// Returns whether a GitHub host is currently inside an explicit rate-limit backoff window.
    func isGitHubHostRateLimited(_ host: String = "github.com") -> Bool {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let retryAt = githubHostBackoffUntil[normalizedHost] else { return false }
        if nowProvider() < retryAt {
            return true
        }
        githubHostBackoffUntil.removeValue(forKey: normalizedHost)
        return false
    }

    /// Clears any recorded GitHub failure/rate-limit backoff for `dir` (for example after a successful manual fetch).
    func clearBackoff(in dir: URL) async {
        let commonDirKey = Self.canonicalCommonDirKey(for: dir)
        let remotes = await remotesProvider(dir)
        let now = nowProvider()
        for endpoint in remotes {
            guard case .github(let host) = endpoint.hostKind else { continue }
            let key = FetchTargetKey(commonDir: commonDirKey, remote: endpoint.name)
            var state = githubStateByTarget[key] ?? GitHubRemoteState()
            state.lastAttemptAt = now
            state.lastSuccessAt = now
            state.consecutiveFailures = 0
            state.backoffUntil = nil
            state.backoffIsRateLimit = false
            githubStateByTarget[key] = state
            githubHostBackoffUntil.removeValue(forKey: host)
        }
    }

    /// Resets any recorded cooldown/backoff state (primarily for tests or after manual recovery).
    func resetState() {
        githubStateByTarget.removeAll()
        githubHostBackoffUntil.removeAll()
    }

    private func fetchSingleRemote(
        in dir: URL,
        commonDirKey: String,
        endpoint: GitRemoteEndpoint,
        prune: Bool,
        bypassRateLimit: Bool
    ) async -> RemoteFetchReport {
        let key = FetchTargetKey(commonDir: commonDirKey, remote: endpoint.name)

        if let existingTask = inFlightByTarget[key] {
            let joined = await existingTask.value
            return RemoteFetchReport(
                remote: joined.remote,
                hostKind: joined.hostKind,
                outcome: joined.outcome,
                coalesced: true
            )
        }

        if !bypassRateLimit, case .github(let host) = endpoint.hostKind {
            if let skip = activeGitHubSkipReason(for: key, host: host, now: nowProvider()) {
                return RemoteFetchReport(
                    remote: endpoint.name,
                    hostKind: endpoint.hostKind,
                    outcome: .skipped(skip),
                    coalesced: false
                )
            }
        }

        let refsProvider = refsSnapshotProvider
        let customExecutor = customFetchExecutor
        let timeoutSeconds = config.fetchTimeoutSeconds
        let task = Task<RemoteFetchReport, Never> {
            let beforeRefs = await refsProvider(dir)
            let result: Result<Void, GitAutoFetchError>
            if let customExecutor {
                result = await customExecutor(dir, endpoint.name, prune, timeoutSeconds)
            } else {
                result = await GitAutoFetchCoordinator.liveFetch(
                    dir: dir,
                    remote: endpoint.name,
                    remoteURL: endpoint.url,
                    prune: prune,
                    timeoutSeconds: timeoutSeconds
                )
            }
            switch result {
            case .success:
                let afterRefs = await refsProvider(dir)
                let updated = beforeRefs != nil && afterRefs != nil && beforeRefs != afterRefs
                return RemoteFetchReport(
                    remote: endpoint.name,
                    hostKind: endpoint.hostKind,
                    outcome: .fetched(updatedRefs: updated),
                    coalesced: false
                )
            case .failure(let error):
                let isRateLimited = endpoint.isGitHub && Self.isRateLimitErrorMessage(error.message)
                return RemoteFetchReport(
                    remote: endpoint.name,
                    hostKind: endpoint.hostKind,
                    outcome: .failed(message: error.message, rateLimited: isRateLimited),
                    coalesced: false
                )
            }
        }

        inFlightByTarget[key] = task
        let report = await task.value
        if inFlightByTarget[key] == task {
            inFlightByTarget.removeValue(forKey: key)
        }

        if case .github(let host) = endpoint.hostKind {
            updateGitHubState(for: key, host: host, outcome: report.outcome, completedAt: nowProvider())
        }
        return report
    }

    private func activeGitHubSkipReason(for key: FetchTargetKey, host: String, now: Date) -> SkipReason? {
        if let hostBackoff = githubHostBackoffUntil[host] {
            if now < hostBackoff {
                return .githubRateLimitBackoff(retryAt: hostBackoff)
            }
            githubHostBackoffUntil.removeValue(forKey: host)
        }

        guard let state = githubStateByTarget[key] else { return nil }
        if let backoffUntil = state.backoffUntil, now < backoffUntil {
            return state.backoffIsRateLimit
                ? .githubRateLimitBackoff(retryAt: backoffUntil)
                : .githubFailureBackoff(retryAt: backoffUntil)
        }
        if let lastAttemptAt = state.lastAttemptAt {
            let nextAllowed = lastAttemptAt.addingTimeInterval(config.githubMinimumCooldown)
            if now < nextAllowed {
                return .githubCooldown(retryAt: nextAllowed)
            }
        }
        return nil
    }

    private func updateGitHubState(
        for key: FetchTargetKey,
        host: String,
        outcome: RemoteFetchOutcome,
        completedAt: Date
    ) {
        var state = githubStateByTarget[key] ?? GitHubRemoteState()
        switch outcome {
        case .fetched:
            state.lastAttemptAt = completedAt
            state.lastSuccessAt = completedAt
            state.consecutiveFailures = 0
            state.backoffUntil = nil
            state.backoffIsRateLimit = false
            if let hostBackoff = githubHostBackoffUntil[host], completedAt >= hostBackoff {
                githubHostBackoffUntil.removeValue(forKey: host)
            }
        case .failed(let message, let rateLimited):
            state.lastAttemptAt = completedAt
            state.consecutiveFailures += 1
            let base = rateLimited ? config.githubRateLimitBaseCooldown : config.githubFailureBaseCooldown
            let multiplier = pow(2.0, Double(max(0, state.consecutiveFailures - 1)))
            let computedInterval = min(config.githubMaxBackoff, base * multiplier)
            let retryAt = rateLimited
                ? Self.rateLimitRetryDate(from: message, now: completedAt, fallbackCooldown: computedInterval)
                : completedAt.addingTimeInterval(computedInterval)
            state.backoffUntil = retryAt
            state.backoffIsRateLimit = rateLimited
            if rateLimited {
                let existingHostBackoff = githubHostBackoffUntil[host]
                if existingHostBackoff == nil || retryAt > existingHostBackoff! {
                    githubHostBackoffUntil[host] = retryAt
                }
            }
        case .skipped:
            break
        }
        githubStateByTarget[key] = state
    }

    private static func canonicalCommonDirKey(for dir: URL) -> String {
        Git.canonicalCommonDirKey(for: dir)
    }

    static func isRateLimitErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("rate limit")
            || lower.contains("too many requests")
            || lower.contains("http 429")
            || lower.contains("status 429")
            || lower.contains("429 ")
            || lower.contains("abuse detection")
            || lower.contains("secondary rate limit")
            || lower.contains("retry-after")
    }

    static func rateLimitRetryDate(from message: String, now: Date, fallbackCooldown: TimeInterval) -> Date {
        if let seconds = parseRetryAfterSeconds(from: message), seconds > 0 {
            return now.addingTimeInterval(min(3600, max(1, seconds)))
        }
        return now.addingTimeInterval(fallbackCooldown)
    }

    private static func parseRetryAfterSeconds(from message: String) -> TimeInterval? {
        let lower = message.lowercased()
        guard let range = lower.range(of: "retry-after") else { return nil }
        let tail = lower[range.upperBound...]
        var digits = ""
        for ch in tail {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            } else if ch != ":" && ch != "=" && !ch.isWhitespace {
                break
            }
        }
        guard !digits.isEmpty, let parsed = TimeInterval(digits) else { return nil }
        return parsed
    }

    private static func liveFetch(
        dir: URL,
        remote: String,
        remoteURL: String?,
        prune: Bool,
        timeoutSeconds: TimeInterval
    ) async -> Result<Void, GitAutoFetchError> {
        guard !remote.isEmpty, !remote.hasPrefix("-") else {
            return .failure(GitAutoFetchError(message: "Invalid remote name.", timedOut: false))
        }
        var args = ["fetch", "--no-tags", "--no-write-fetch-head", "--quiet"]
        if prune {
            args.append("--prune")
        }
        args += ["--", remote]

        let sshEnv = await GitSSHMultiplexer.shared.extraGitEnvironment(
            forRemoteURL: remoteURL,
            in: dir,
            existingEnvironment: GitRemoteInspector.nonInteractiveGitEnv
        )
        let primaryEnv = sshEnv.isEmpty
            ? GitRemoteInspector.nonInteractiveGitEnv
            : GitRemoteInspector.nonInteractiveGitEnv.merging(sshEnv) { _, extra in extra }
        let usedMultiplexing = !sshEnv.isEmpty

        let firstAttempt = await executeFetchAttempt(
            args: args,
            in: dir,
            environment: primaryEnv,
            timeoutSeconds: timeoutSeconds
        )
        if case .failure(let error) = firstAttempt,
           usedMultiplexing,
           !error.timedOut,
           GitSSHMultiplexer.isControlSocketFailureMessage(error.message) {
            await GitSSHMultiplexer.pruneStaleControlSockets()
            return await executeFetchAttempt(
                args: args,
                in: dir,
                environment: GitRemoteInspector.nonInteractiveGitEnv,
                timeoutSeconds: timeoutSeconds
            )
        }
        return firstAttempt
    }

    private static func executeFetchAttempt(
        args: [String],
        in dir: URL,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async -> Result<Void, GitAutoFetchError> {
        do {
            _ = try await runGitFetch(args: args, in: dir, environment: environment, timeoutSeconds: timeoutSeconds)
            return .success(())
        } catch is GitAutoFetchTimeoutMarker {
            return .failure(GitAutoFetchError(message: "Git fetch timed out after \(Int(timeoutSeconds))s.", timedOut: true))
        } catch let failure as Git.Failure {
            // Compatibility fallback for Git older than 2.29 where `--no-write-fetch-head` is unsupported.
            if failure.message.lowercased().contains("unknown option") && failure.message.contains("no-write-fetch-head") {
                let fallbackArgs = args.filter { $0 != "--no-write-fetch-head" }
                do {
                    _ = try await runGitFetch(args: fallbackArgs, in: dir, environment: environment, timeoutSeconds: timeoutSeconds)
                    return .success(())
                } catch is GitAutoFetchTimeoutMarker {
                    return .failure(GitAutoFetchError(message: "Git fetch timed out after \(Int(timeoutSeconds))s.", timedOut: true))
                } catch {
                    return .failure(GitAutoFetchError(message: error.localizedDescription, timedOut: false))
                }
            }
            return .failure(GitAutoFetchError(message: failure.message, timedOut: false))
        } catch is CancellationError {
            return .failure(GitAutoFetchError(message: "Cancelled", timedOut: false))
        } catch {
            return .failure(GitAutoFetchError(message: error.localizedDescription, timedOut: false))
        }
    }

    private static func runGitFetch(
        args: [String],
        in dir: URL,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await Git.run(args, in: dir, okStatuses: [0], environment: environment)
            }
            group.addTask {
                let ns = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
                try await Task.sleep(nanoseconds: ns)
                throw GitAutoFetchTimeoutMarker()
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }
}
