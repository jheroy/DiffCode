import Foundation

// MARK: - VCS & Git RPC Errors (matching t3code packages/contracts/src/git.ts & review.ts)

enum ConnectVCSError: Error, Sendable {
    case gitCommand(operation: String, command: String, cwd: String, detail: String, reason: String? = nil)
    case gitManager(operation: String, cwd: String, detail: String)
    case reviewDetection(operation: String, cwd: String, detail: String)

    func rpcErrorJSON() -> JSONValue {
        switch self {
        case let .gitCommand(operation, command, cwd, detail, reason):
            var obj: [String: JSONValue] = [
                "_tag": .string("GitCommandError"),
                "operation": .string(operation),
                "command": .string(command),
                "cwd": .string(cwd),
                "detail": .string(detail),
            ]
            if let reason, !reason.isEmpty {
                obj["reason"] = .string(reason)
            }
            return .object(obj)

        case let .gitManager(operation, cwd, detail):
            return .object([
                "_tag": .string("GitManagerError"),
                "operation": .string(operation),
                "cwd": .string(cwd),
                "detail": .string(detail),
            ])

        case let .reviewDetection(operation, cwd, detail):
            return .object([
                "_tag": .string("VcsRepositoryDetectionError"),
                "operation": .string(operation),
                "cwd": .string(cwd),
                "detail": .string(detail),
            ])
        }
    }
}

// MARK: - ConnectVCSService

/// Implements `vcs.*`, `subscribeVcsStatus`, `subscribeVcsBranch`, `git.*`, and `review.*` RPCs for `t3code` mobile/web clients.
actor ConnectVCSService {
    static let nonInteractiveGitEnv: [String: String] = [
        "GCM_INTERACTIVE": "never",
        "GIT_ASKPASS": "",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_PAGER": "cat",
        "GIT_TERMINAL_PROMPT": "0",
        "SSH_ASKPASS": "",
        "SSH_ASKPASS_REQUIRE": "never",
    ]
    static let prCacheTTL: TimeInterval = 120.0
    private static let maxPRCacheEntries = 64
    private static let fallbackPollIntervalNs: UInt64 = 30_000_000_000
    private static let watcherDebounceNs: UInt64 = 350_000_000

    struct StatusSubscription: Sendable {
        let initialSnapshot: JSONValue
        let stream: AsyncStream<JSONValue>
        let cancel: @Sendable () async -> Void
    }

    struct BranchSubscription: Sendable {
        let initialStatus: JSONValue
        let stream: AsyncStream<JSONValue>
        let cancel: @Sendable () async -> Void
    }

    private struct StatusObserver {
        let includeRemote: Bool
        let continuation: AsyncStream<JSONValue>.Continuation
        var lastLocalJSON: JSONValue?
        var lastRemoteJSON: JSONValue?
    }

    private struct BranchObserver {
        let continuation: AsyncStream<JSONValue>.Continuation
        var lastStatusJSON: JSONValue?
    }

    private struct CachedPRLookup: Sendable {
        var value: JSONValue
        var fetchedAt: Date
    }

    private var statusObserversByCwd: [String: [UUID: StatusObserver]] = [:]
    private var branchObserversByCwd: [String: [UUID: BranchObserver]] = [:]
    private var pollTasksByCwd: [String: Task<Void, Never>] = [:]
    private var watchersByCwd: [String: FileWatcher] = [:]
    private var watcherDebounceTasksByCwd: [String: Task<Void, Never>] = [:]
    private var initialRemoteRefreshTasksByCwd: [String: Task<Void, Never>] = [:]
    private var lastInitialRemoteRefreshAtByCwd: [String: Date] = [:]
    private var inFlightRemoteRefreshCwds: Set<String> = []
    private static let maxInitialRemoteRefreshCooldownSeconds: TimeInterval = 5.0
    private var prCacheByKey: [String: CachedPRLookup] = [:]
    private var prCacheHits: Int = 0
    private var prCacheMisses: Int = 0
    private let generateCommitMessageHook: (@Sendable (_ cwd: URL, _ diff: String, _ summary: String) async -> String?)?
    private let onRepoMutated: (@Sendable (_ cwd: String) async -> Void)?
    private let autoFetchCoordinator: GitAutoFetchCoordinator
    private let shouldAutoFetch: @Sendable (_ cwd: String) async -> Bool
    private let pollIntervalNs: UInt64

    init(
        generateCommitMessageHook: (@Sendable (_ cwd: URL, _ diff: String, _ summary: String) async -> String?)? = nil,
        onRepoMutated: (@Sendable (_ cwd: String) async -> Void)? = nil,
        autoFetchCoordinator: GitAutoFetchCoordinator = .shared,
        shouldAutoFetch: @escaping @Sendable (_ cwd: String) async -> Bool = { _ in true },
        pollIntervalNs: UInt64 = ConnectVCSService.fallbackPollIntervalNs
    ) {
        self.generateCommitMessageHook = generateCommitMessageHook
        self.onRepoMutated = onRepoMutated
        self.autoFetchCoordinator = autoFetchCoordinator
        self.shouldAutoFetch = shouldAutoFetch
        self.pollIntervalNs = max(10_000_000, pollIntervalNs)
    }

    func prCacheStats() -> (hits: Int, misses: Int) {
        (prCacheHits, prCacheMisses)
    }

    func stopAllWatchers() {
        for task in pollTasksByCwd.values { task.cancel() }
        pollTasksByCwd.removeAll()
        for task in watcherDebounceTasksByCwd.values { task.cancel() }
        watcherDebounceTasksByCwd.removeAll()
        for task in initialRemoteRefreshTasksByCwd.values { task.cancel() }
        initialRemoteRefreshTasksByCwd.removeAll()
        inFlightRemoteRefreshCwds.removeAll()
        for watcher in watchersByCwd.values { watcher.stop() }
        watchersByCwd.removeAll()
    }

    // MARK: - Path & Repo Helpers

    nonisolated static func isSafeGitRef(_ ref: String, allowRevOperators: Bool = false) -> Bool {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 256,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(".."),
              !trimmed.contains("@{"),
              !trimmed.contains(":") else {
            return false
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F { return false }
            if scalar == "\\" || scalar == "*" || scalar == "?" || scalar == "[" { return false }
            if !allowRevOperators && (scalar == "~" || scalar == "^") { return false }
        }
        return true
    }

    nonisolated static func isSafeRelativeRepoPath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.utf8.contains(0) else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        for seg in segments {
            if seg == ".." || seg.lowercased() == ".git" {
                return false
            }
        }
        return true
    }

    nonisolated static func canonicalCwd(_ rawCwd: String) -> String {
        let trimmed = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawCwd }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        if FileManager.default.fileExists(atPath: url.path) {
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        return url.standardizedFileURL.path
    }

    private static func isExistingDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    nonisolated static func currentBranchName(in dir: URL) async -> String? {
        guard isExistingDirectory(dir.path) else { return nil }
        return await Git.currentBranch(in: dir)
    }

    private static func resolveRepoInfo(in dir: URL) async -> (repoRoot: URL, gitCommonDir: URL, worktreeRoot: URL)? {
        guard isExistingDirectory(dir.path) else { return nil }
        guard let topOut = try? await Git.runString(
            ["rev-parse", "--show-toplevel", "--git-common-dir"],
            in: dir,
            environment: nonInteractiveGitEnv
        ) else {
            return nil
        }
        let lines = topOut.split(separator: "\n", omittingEmptySubsequences: true).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let topRaw = lines.first, !topRaw.isEmpty else { return nil }
        let worktreeRoot = URL(fileURLWithPath: topRaw, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let commonURL: URL
        if lines.count > 1, !lines[1].isEmpty {
            let rawCommon = lines[1]
            let resolved = rawCommon.hasPrefix("/")
                ? URL(fileURLWithPath: rawCommon, isDirectory: true)
                : dir.appendingPathComponent(rawCommon, isDirectory: true)
            commonURL = resolved.standardizedFileURL.resolvingSymlinksInPath()
        } else {
            commonURL = worktreeRoot.appendingPathComponent(".git", isDirectory: true)
        }
        let mainRoot = await Git.mainWorktreeRoot(for: dir) ?? worktreeRoot
        return (mainRoot, commonURL, worktreeRoot)
    }

    private static func listRemotes(in dir: URL) async -> [String] {
        await Git.remotes(in: dir)
    }

    private static func resolveDefaultBranch(in dir: URL, remotes: [String]) async -> String? {
        let primaryRemote = remotes.contains("origin") ? "origin" : remotes.first
        if let primaryRemote,
           let out = try? await Git.runString(
            ["rev-parse", "--verify", "--quiet", "--symbolic-full-name", "refs/remotes/\(primaryRemote)/HEAD"],
            in: dir,
            okStatuses: [0, 1],
            environment: nonInteractiveGitEnv
           ) {
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "refs/remotes/\(primaryRemote)/"
            if trimmed.hasPrefix(prefix) {
                let candidate = String(trimmed.dropFirst(prefix.count))
                if !candidate.isEmpty { return candidate }
            }
        }
        for candidate in ["main", "master"] {
            if (try? await Git.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(candidate)"], in: dir, environment: nonInteractiveGitEnv)) != nil {
                return candidate
            }
        }
        return nil
    }

    private static func parseGitCommandReason(from message: String) -> String? {
        let lower = message.lowercased()
        if lower.contains("already exists") { return "branch_already_exists" }
        if lower.contains("already checked out at") || lower.contains("used by worktree") {
            return "branch_checked_out_in_worktree"
        }
        if lower.contains("not a git repository") { return "not_a_repository" }
        if lower.contains("index.lock") || lower.contains("config.lock") { return "config_locked" }
        if lower.contains("authentication failed") || lower.contains("permission denied") {
            return "authentication_failed"
        }
        if lower.contains("non-fast-forward") { return "push_rejected_non_fast_forward" }
        if lower.contains("could not resolve host") || lower.contains("connection refused") {
            return "remote_unreachable"
        }
        if lower.contains("pathspec") && lower.contains("did not match") { return "ref_not_found" }
        return nil
    }

    private static func mapGitError(
        _ error: Error,
        operation: String,
        command: String,
        cwd: String
    ) -> ConnectVCSError {
        if let vcsErr = error as? ConnectVCSError { return vcsErr }
        let detail: String
        if let gitFail = error as? Git.Failure {
            detail = gitFail.message.isEmpty ? "Git exited with code \(gitFail.status)." : gitFail.message
        } else {
            detail = error.localizedDescription
        }
        return .gitCommand(
            operation: operation,
            command: command,
            cwd: cwd,
            detail: detail,
            reason: parseGitCommandReason(from: detail)
        )
    }

    // MARK: - vcs.listRefs

    func listRefs(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.gitCommand(operation: "vcs.listRefs", command: "git for-each-ref", cwd: "", detail: "Missing cwd.")
        }
        let dir = URL(fileURLWithPath: Self.canonicalCwd(rawCwd), isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return .object([
                "refs": .array([]),
                "isRepo": .bool(false),
                "hasPrimaryRemote": .bool(false),
                "nextCursor": .null,
                "totalCount": .int(0),
            ])
        }

        let query = obj["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cursor = max(0, obj["cursor"]?.intValue ?? 0)
        let limit = min(200, max(1, obj["limit"]?.intValue ?? 100))
        let includeMatchingRemoteRefs = obj["includeMatchingRemoteRefs"]?.boolValue ?? false
        let refKind = obj["refKind"]?.stringValue ?? "all"

        let currentBranch = await Self.currentBranchName(in: dir)
        let remotes = await Self.listRemotes(in: repoInfo.worktreeRoot)
        let defaultBranch = await Self.resolveDefaultBranch(in: repoInfo.worktreeRoot, remotes: remotes)
        let hasPrimaryRemote = !remotes.isEmpty
        let primaryRemote = remotes.contains("origin") ? "origin" : (remotes.first ?? "origin")

        // Map branch -> worktree path
        let worktrees = await Git.worktrees(in: repoInfo.worktreeRoot)
        var worktreePathByBranch: [String: String] = [:]
        for wt in worktrees {
            if let b = wt.branch, !b.isEmpty {
                worktreePathByBranch[b] = wt.path
            }
        }

        let refsOutput = (try? await Git.runString(
            [
                "for-each-ref",
                "--format=%(refname)%09%(committerdate:unix)%09%(symref)%09%(upstream)",
                "refs/heads",
                "refs/remotes",
            ],
            in: repoInfo.worktreeRoot,
            environment: Self.nonInteractiveGitEnv
        )) ?? ""

        struct ParsedRef {
            var name: String
            var isRemote: Bool
            var remoteName: String?
            var upstreamRef: String?
            var current: Bool
            var isDefault: Bool
            var worktreePath: String?
            var lastCommit: Int
        }

        var localRefs: [ParsedRef] = []
        var remoteRefs: [ParsedRef] = []
        let sortedRemotes = remotes.sorted { $0.count > $1.count }

        for line in refsOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard let fullRef = parts.first, !fullRef.isEmpty else { continue }
            let lastCommit = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            let symref = parts.count > 2 ? parts[2] : ""
            if !symref.isEmpty { continue }
            let upstream = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil

            if fullRef.hasPrefix("refs/heads/") {
                let name = String(fullRef.dropFirst("refs/heads/".count))
                let isCurrent = (name == currentBranch)
                var wtPath = worktreePathByBranch[name]
                if isCurrent {
                    wtPath = repoInfo.worktreeRoot.path
                } else if wtPath == repoInfo.worktreeRoot.path {
                    wtPath = nil
                }
                localRefs.append(ParsedRef(
                    name: name,
                    isRemote: false,
                    remoteName: nil,
                    upstreamRef: upstream,
                    current: isCurrent,
                    isDefault: name == defaultBranch,
                    worktreePath: wtPath,
                    lastCommit: lastCommit
                ))
            } else if fullRef.hasPrefix("refs/remotes/") {
                let name = String(fullRef.dropFirst("refs/remotes/".count))
                var matchedRemote: String?
                var remoteBranchName = name
                for r in sortedRemotes where name.hasPrefix("\(r)/") {
                    matchedRemote = r
                    remoteBranchName = String(name.dropFirst(r.count + 1))
                    break
                }
                let isDef = defaultBranch != nil && matchedRemote == primaryRemote && remoteBranchName == defaultBranch
                remoteRefs.append(ParsedRef(
                    name: name,
                    isRemote: true,
                    remoteName: matchedRemote,
                    upstreamRef: nil,
                    current: false,
                    isDefault: isDef,
                    worktreePath: nil,
                    lastCommit: lastCommit
                ))
            }
        }

        // Handle unborn HEAD edge case if current branch exists as a ref not yet in list
        if let currentBranch, !localRefs.contains(where: { $0.name == currentBranch }) {
            if (try? await Git.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(currentBranch)"], in: dir, environment: Self.nonInteractiveGitEnv)) != nil {
                localRefs.insert(ParsedRef(
                    name: currentBranch,
                    isRemote: false,
                    remoteName: nil,
                    upstreamRef: nil,
                    current: true,
                    isDefault: currentBranch == defaultBranch,
                    worktreePath: repoInfo.worktreeRoot.path,
                    lastCommit: Int(Date().timeIntervalSince1970)
                ), at: 0)
            }
        }

        func sortRefs(_ items: [ParsedRef]) -> [ParsedRef] {
            items.sorted { lhs, rhs in
                if lhs.lastCommit != rhs.lastCommit {
                    return lhs.lastCommit > rhs.lastCommit
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }

        let sortedLocal = sortRefs(localRefs)
        let sortedRemote = sortRefs(remoteRefs)

        var combined: [ParsedRef] = sortedLocal
        if includeMatchingRemoteRefs {
            combined.append(contentsOf: sortedRemote)
        } else {
            let localNames = Set(sortedLocal.map(\.name))
            let upstreamRefs = Set(sortedLocal.compactMap(\.upstreamRef))
            for remote in sortedRemote {
                if upstreamRefs.contains("refs/remotes/\(remote.name)") { continue }
                if let rn = remote.remoteName, remote.name.hasPrefix("\(rn)/") {
                    let short = String(remote.name.dropFirst(rn.count + 1))
                    if localNames.contains(short) { continue }
                }
                combined.append(remote)
            }
        }

        let prioritized = combined.sorted { lhs, rhs in
            let lp = lhs.current ? 0 : (lhs.isDefault ? 1 : 2)
            let rp = rhs.current ? 0 : (rhs.isDefault ? 1 : 2)
            if lp != rp { return lp < rp }
            if lhs.lastCommit != rhs.lastCommit { return lhs.lastCommit > rhs.lastCommit }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let kindFiltered: [ParsedRef]
        switch refKind {
        case "local": kindFiltered = prioritized.filter { !$0.isRemote }
        case "remote": kindFiltered = prioritized.filter { $0.isRemote }
        default: kindFiltered = prioritized
        }

        let queryFiltered: [ParsedRef]
        if let query {
            let lowerQ = query.lowercased()
            queryFiltered = kindFiltered.filter { $0.name.lowercased().contains(lowerQ) }
        } else {
            queryFiltered = kindFiltered
        }

        let totalCount = queryFiltered.count
        let clampedStart = min(cursor, totalCount)
        let end = min(totalCount, clampedStart + limit)
        let page = Array(queryFiltered[clampedStart..<end])
        let nextCursor: JSONValue = end < totalCount ? .int(end) : .null

        let wiredRefs: [JSONValue] = page.map { ref in
            var obj: [String: JSONValue] = [
                "name": .string(ref.name),
                "isRemote": .bool(ref.isRemote),
                "current": .bool(ref.current),
                "isDefault": .bool(ref.isDefault),
                "worktreePath": ref.worktreePath.map { .string($0) } ?? .null,
            ]
            if let rn = ref.remoteName {
                obj["remoteName"] = .string(rn)
            }
            if let up = ref.upstreamRef {
                obj["upstreamRef"] = .string(up)
            }
            return .object(obj)
        }

        let isAtRepoRoot = Self.canonicalCwd(rawCwd) == repoInfo.worktreeRoot.path
        return .object([
            "isAtRepositoryRoot": .bool(isAtRepoRoot),
            "refs": .array(wiredRefs),
            "isRepo": .bool(true),
            "hasPrimaryRemote": .bool(hasPrimaryRemote),
            "nextCursor": nextCursor,
            "totalCount": .int(totalCount),
        ])
    }

    // MARK: - Status Computation

    static func nonRepositoryLocalStatusJSON() -> JSONValue {
        .object([
            "isRepo": .bool(false),
            "hasPrimaryRemote": .bool(false),
            "isDefaultRef": .bool(false),
            "refName": .null,
            "hasWorkingTreeChanges": .bool(false),
            "workingTree": .object([
                "files": .array([]),
                "insertions": .int(0),
                "deletions": .int(0),
            ]),
        ])
    }

    static func nonRepositoryRemoteStatusJSON() -> JSONValue {
        .object([
            "hasUpstream": .bool(false),
            "aheadCount": .int(0),
            "behindCount": .int(0),
            "aheadOfDefaultCount": .int(0),
            "pr": .null,
        ])
    }

    private static func fetchWorkingTreeChanges(
        in worktreeRoot: URL,
        countUntrackedLines: Bool
    ) async -> [FileChange] {
        guard let statusData = try? await Git.run(
            ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"],
            in: worktreeRoot,
            environment: nonInteractiveGitEnv
        ) else {
            return []
        }
        var status = Git.parseStatus(statusData)
        guard !status.changes.isEmpty else { return [] }
        let base = status.isInitial ? Git.emptyTree : "HEAD"
        var stats: [String: (Int, Int)] = [:]
        if let numstatData = try? await Git.run(
            ["diff", "--numstat", "-z", "-M", base],
            in: worktreeRoot,
            okStatuses: [0, 128],
            environment: nonInteractiveGitEnv
        ) {
            stats = Git.parseNumstat(numstatData)
        }
        for idx in status.changes.indices {
            let path = status.changes[idx].path
            if let s = stats[path] {
                status.changes[idx].additions = s.0
                status.changes[idx].deletions = s.1
            } else if countUntrackedLines,
                      status.changes[idx].kind == .untracked,
                      let lines = Git.lineCount(worktreeRoot.appendingPathComponent(path)) {
                status.changes[idx].additions = lines
                status.changes[idx].deletions = 0
            }
        }
        return status.changes
    }

    func computeLocalStatus(
        cwd: String,
        includeBranchChanges: Bool = true,
        countUntrackedLines: Bool = false
    ) async -> JSONValue {
        let canonical = Self.canonicalCwd(cwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return Self.nonRepositoryLocalStatusJSON()
        }
        let worktreeRoot = repoInfo.worktreeRoot
        let remotes = await Self.listRemotes(in: worktreeRoot)
        let hasPrimaryRemote = !remotes.isEmpty
        let defaultBranch = await Self.resolveDefaultBranch(in: worktreeRoot, remotes: remotes)
        let currentBranch = await Self.currentBranchName(in: worktreeRoot)
        let isDefaultRef = (currentBranch != nil && currentBranch == defaultBranch)

        // Read working tree changes with insertions/deletions without per-file untracked disk reads by default.
        let changes = await Self.fetchWorkingTreeChanges(in: worktreeRoot, countUntrackedLines: countUntrackedLines)

        var statsByPath: [String: (insertions: Int, deletions: Int)] = [:]
        var orderedPaths: [String] = []
        var seenPaths: Set<String> = []
        for change in changes {
            if seenPaths.insert(change.path).inserted {
                orderedPaths.append(change.path)
            }
            let current = statsByPath[change.path] ?? (0, 0)
            statsByPath[change.path] = (
                insertions: current.insertions + (change.additions ?? 0),
                deletions: current.deletions + (change.deletions ?? 0)
            )
        }

        if countUntrackedLines {
            for change in changes where change.kind == .untracked {
                let cur = statsByPath[change.path] ?? (0, 0)
                if cur.insertions == 0 && cur.deletions == 0 {
                    let fileURL = worktreeRoot.appendingPathComponent(change.path)
                    if let lines = Git.lineCount(fileURL) {
                        statsByPath[change.path] = (lines, 0)
                    }
                }
            }
        }

        var totalInsertions = 0
        var totalDeletions = 0
        let fileEntries: [JSONValue] = orderedPaths.map { filePath in
            let stat = statsByPath[filePath] ?? (0, 0)
            totalInsertions += stat.insertions
            totalDeletions += stat.deletions
            return .object([
                "path": .string(filePath),
                "insertions": .int(stat.insertions),
                "deletions": .int(stat.deletions),
            ])
        }

        var localObj: [String: JSONValue] = [
            "isRepo": .bool(true),
            "hasPrimaryRemote": .bool(hasPrimaryRemote),
            "isDefaultRef": .bool(isDefaultRef),
            "refName": currentBranch.map { .string($0) } ?? .null,
            "hasWorkingTreeChanges": .bool(!orderedPaths.isEmpty),
            "workingTree": .object([
                "rootPath": .string(worktreeRoot.path),
                "files": .array(fileEntries),
                "insertions": .int(totalInsertions),
                "deletions": .int(totalDeletions),
            ]),
        ]

        if let provider = Self.detectSourceControlProvider(gitCommonDir: repoInfo.gitCommonDir) {
            localObj["sourceControlProvider"] = provider
        }

        if includeBranchChanges, let currentBranch, let baseRef = defaultBranch, currentBranch != baseRef,
           Self.isSafeGitRef(baseRef) {
            if let numstat = try? await Git.runString(
                ["diff", "--numstat", "\(baseRef)...HEAD", "--"],
                in: worktreeRoot,
                okStatuses: [0, 128],
                environment: Self.nonInteractiveGitEnv
            ) {
                var bIns = 0
                var bDel = 0
                for line in numstat.split(separator: "\n", omittingEmptySubsequences: true) {
                    let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
                    if cols.count >= 2 {
                        bIns += Int(cols[0]) ?? 0
                        bDel += Int(cols[1]) ?? 0
                    }
                }
                localObj["branchChanges"] = .object([
                    "baseRef": .string(baseRef),
                    "insertions": .int(bIns),
                    "deletions": .int(bDel),
                ])
            }
        }

        return .object(localObj)
    }

    func computeRemoteStatus(
        cwd: String,
        refreshUpstream: Bool = false,
        forceRefreshPR: Bool = false,
        bypassAutoFetchRateLimit: Bool = false
    ) async -> JSONValue {
        let canonical = Self.canonicalCwd(cwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return Self.nonRepositoryRemoteStatusJSON()
        }
        let worktreeRoot = repoInfo.worktreeRoot
        let currentBranch = await Self.currentBranchName(in: worktreeRoot)
        let remoteEndpoints = await GitRemoteInspector.fetchRemotes(in: worktreeRoot)
        let remotes = remoteEndpoints.map(\.name)
        let defaultBranch = await Self.resolveDefaultBranch(in: worktreeRoot, remotes: remotes)

        if refreshUpstream,
           !remoteEndpoints.isEmpty,
           let targetRemote = await GitRemoteInspector.preferredRemoteName(in: worktreeRoot, remotes: remoteEndpoints) {
            let allowFetch: Bool
            if bypassAutoFetchRateLimit {
                allowFetch = true
            } else {
                allowFetch = await shouldAutoFetch(worktreeRoot.path)
            }
            if allowFetch {
                _ = await autoFetchCoordinator.fetch(
                    in: worktreeRoot,
                    targetRemote: targetRemote,
                    prune: false,
                    bypassRateLimit: bypassAutoFetchRateLimit
                )
            }
        }

        var hasUpstream = false
        var aheadCount = 0
        var behindCount = 0
        var aheadOfDefaultCount = 0

        if let upstreamOut = try? await Git.runString(
            ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            in: worktreeRoot,
            okStatuses: [0, 128],
            environment: Self.nonInteractiveGitEnv
        ) {
            let upstream = upstreamOut.trimmingCharacters(in: .whitespacesAndNewlines)
            if !upstream.isEmpty && !upstream.hasPrefix("fatal:") && Self.isSafeGitRef(upstream) {
                hasUpstream = true
                if let abOut = try? await Git.runString(
                    ["rev-list", "--left-right", "--count", "HEAD...\(upstream)", "--"],
                    in: worktreeRoot,
                    okStatuses: [0, 128],
                    environment: Self.nonInteractiveGitEnv
                ) {
                    let cols = abOut.split(whereSeparator: \.isWhitespace)
                    if cols.count >= 2 {
                        aheadCount = max(0, Int(cols[0]) ?? 0)
                        behindCount = max(0, Int(cols[1]) ?? 0)
                    }
                }
            }
        }

        if let currentBranch, let defaultBranch, currentBranch != defaultBranch, Self.isSafeGitRef(defaultBranch) {
            if let defOut = try? await Git.runString(
                ["rev-list", "--count", "\(defaultBranch)..HEAD", "--"],
                in: worktreeRoot,
                okStatuses: [0, 128],
                environment: Self.nonInteractiveGitEnv
            ) {
                aheadOfDefaultCount = max(0, Int(defOut.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
            }
        }

        let hasGitHubRemote = remoteEndpoints.contains(where: \.isGitHub)
        let prJSON = await lookupCachedOpenPR(
            in: worktreeRoot,
            branch: currentBranch,
            forceRefresh: forceRefreshPR,
            hasGitHubRemote: hasGitHubRemote
        )

        return .object([
            "hasUpstream": .bool(hasUpstream),
            "aheadCount": .int(aheadCount),
            "behindCount": .int(behindCount),
            "aheadOfDefaultCount": .int(aheadOfDefaultCount),
            "pr": prJSON,
        ])
    }

    private func lookupCachedOpenPR(
        in worktreeRoot: URL,
        branch: String?,
        forceRefresh: Bool,
        hasGitHubRemote: Bool = true
    ) async -> JSONValue {
        guard let branch, !branch.isEmpty, Self.isSafeGitRef(branch) else {
            return .null
        }
        let cacheKey = "\(worktreeRoot.path)|\(branch)"
        let now = Date()
        if !forceRefresh,
           let cached = prCacheByKey[cacheKey],
           now.timeIntervalSince(cached.fetchedAt) < Self.prCacheTTL {
            prCacheHits += 1
            return cached.value
        }
        prCacheMisses += 1

        // Skip `gh pr view` completely on non-GitHub remotes (e.g. self-hosted GitLab).
        guard hasGitHubRemote else {
            prCacheByKey[cacheKey] = CachedPRLookup(value: .null, fetchedAt: now)
            trimPRCacheIfNeeded()
            return .null
        }

        if !forceRefresh, await autoFetchCoordinator.isGitHubHostRateLimited("github.com") {
            return prCacheByKey[cacheKey]?.value ?? .null
        }

        let lookup = await Self.lookupOpenPRForCurrentBranchWithDiagnostics(in: worktreeRoot, branch: branch)
        if let errMsg = lookup.rateLimitError {
            await autoFetchCoordinator.recordExternalGitHubRateLimit(host: "github.com", message: errMsg)
            return prCacheByKey[cacheKey]?.value ?? .null
        }
        let fetched = lookup.value
        prCacheByKey[cacheKey] = CachedPRLookup(value: fetched, fetchedAt: Date())
        trimPRCacheIfNeeded()
        return fetched
    }

    private func trimPRCacheIfNeeded() {
        if prCacheByKey.count > Self.maxPRCacheEntries {
            let overflow = prCacheByKey.count - Self.maxPRCacheEntries
            let oldest = prCacheByKey
                .sorted { $0.value.fetchedAt < $1.value.fetchedAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldest {
                prCacheByKey.removeValue(forKey: key)
            }
        }
    }

    static func detectSourceControlProvider(gitCommonDir: URL) -> JSONValue? {
        guard let urlOut = try? String(
            contentsOf: gitCommonDir.appendingPathComponent("config"),
            encoding: .utf8
        ) else {
            return nil
        }
        var currentRemote: String?
        var originGitHubHost: String?
        var firstGitHubHost: String?
        for rawLine in urlOut.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if inner.lowercased().hasPrefix("remote "),
                   let firstQuote = inner.firstIndex(of: "\""),
                   let lastQuote = inner.lastIndex(of: "\""),
                   firstQuote < lastQuote {
                    currentRemote = String(inner[inner.index(after: firstQuote)..<lastQuote])
                } else {
                    currentRemote = nil
                }
                continue
            }
            guard currentRemote != nil else { continue }
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" else { continue }
            let rawURL = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if case let .github(host) = GitRemoteHostClassifier.classify(url: rawURL) {
                if currentRemote == "origin" {
                    originGitHubHost = host
                    break
                }
                if firstGitHubHost == nil {
                    firstGitHubHost = host
                }
            }
        }
        guard let host = originGitHubHost ?? firstGitHubHost else { return nil }
        let isPublicGitHub = (host == "github.com" || host == "ssh.github.com")
        let name = isPublicGitHub ? "GitHub" : "GitHub Self-Hosted"
        let baseURL = isPublicGitHub ? "https://github.com" : "https://\(host)"
        return .object([
            "kind": .string("github"),
            "name": .string(name),
            "baseUrl": .string(baseURL),
        ])
    }

    private static func lookupOpenPRForCurrentBranch(in worktreeRoot: URL, branch: String?) async -> JSONValue {
        await lookupOpenPRForCurrentBranchWithDiagnostics(in: worktreeRoot, branch: branch).value
    }

    private static func lookupOpenPRForCurrentBranchWithDiagnostics(
        in worktreeRoot: URL,
        branch: String?
    ) async -> (value: JSONValue, rateLimitError: String?) {
        guard let branch, !branch.isEmpty, isSafeGitRef(branch), let ghPath = resolveExecutable("gh") else {
            return (.null, nil)
        }
        let out: String
        do {
            out = try await runProcessString(
                executable: ghPath,
                args: ["pr", "view", branch, "--json", "number,title,url,baseRefName,headRefName,state,isDraft,updatedAt"],
                cwd: worktreeRoot
            )
        } catch {
            let msg = error.localizedDescription
            if GitAutoFetchCoordinator.isRateLimitErrorMessage(msg) {
                return (.null, msg)
            }
            return (.null, nil)
        }
        guard let data = out.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = json.objectValue,
              let number = obj["number"]?.intValue, number > 0,
              let title = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let url = obj["url"]?.stringValue,
              let baseRef = obj["baseRefName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let headRef = obj["headRefName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return (.null, nil)
        }
        let rawState = (obj["state"]?.stringValue ?? "OPEN").lowercased()
        let state: String
        switch rawState {
        case "merged": state = "merged"
        case "closed": state = "closed"
        default: state = "open"
        }
        var prObj: [String: JSONValue] = [
            "number": .int(number),
            "title": .string(title),
            "url": .string(url),
            "baseRef": .string(baseRef),
            "headRef": .string(headRef),
            "state": .string(state),
        ]
        if let isDraft = obj["isDraft"]?.boolValue {
            prObj["isDraft"] = .bool(isDraft)
        }
        if let updatedAt = obj["updatedAt"]?.stringValue {
            prObj["updatedAt"] = .string(updatedAt)
        }
        return (.object(prObj), nil)
    }

    private static func mergeLocalAndRemoteStatus(local: JSONValue, remote: JSONValue) -> JSONValue {
        var merged = local.objectValue ?? [:]
        for (k, v) in remote.objectValue ?? [:] {
            merged[k] = v
        }
        return .object(merged)
    }

    private static func refsDigest(in dir: URL) async -> String? {
        guard let out = try? await Git.runString(
            ["for-each-ref", "--format=%(refname)%09%(objectname)", "refs/heads", "refs/remotes"],
            in: dir,
            okStatuses: [0, 128],
            environment: nonInteractiveGitEnv
        ) else {
            return nil
        }
        return ConnectAttachmentStore.sha256Hex(for: Data(out.utf8))
    }

    // MARK: - Streaming Subscriptions (subscribeVcsStatus & subscribeVcsBranch)

    func subscribeStatus(cwd rawCwd: String, includeRemote: Bool) async -> StatusSubscription {
        let canonical = Self.canonicalCwd(rawCwd)
        let local = await computeLocalStatus(cwd: canonical, includeBranchChanges: true, countUntrackedLines: false)
        let remote: JSONValue = includeRemote
            ? await computeRemoteStatus(cwd: canonical, refreshUpstream: false, forceRefreshPR: false)
            : .null
        let initialSnapshot: JSONValue = .object([
            "_tag": .string("snapshot"),
            "local": local,
            "remote": remote,
        ])

        let observerID = UUID()
        let (stream, capturedContinuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(64))
        statusObserversByCwd[canonical, default: [:]][observerID] = StatusObserver(
            includeRemote: includeRemote,
            continuation: capturedContinuation,
            lastLocalJSON: local,
            lastRemoteJSON: includeRemote ? remote : nil
        )
        await ensureWatcherAndPollTask(for: canonical)
        if includeRemote {
            scheduleInitialRemoteRefresh(for: canonical)
        }

        return StatusSubscription(
            initialSnapshot: initialSnapshot,
            stream: stream,
            cancel: { [weak self] in
                await self?.removeStatusObserver(id: observerID, cwd: canonical)
            }
        )
    }

    private func scheduleInitialRemoteRefresh(for cwd: String) {
        if initialRemoteRefreshTasksByCwd[cwd] != nil || inFlightRemoteRefreshCwds.contains(cwd) {
            return
        }
        let cooldown = min(
            Self.maxInitialRemoteRefreshCooldownSeconds,
            Double(pollIntervalNs) / 1_000_000_000.0
        )
        if let last = lastInitialRemoteRefreshAtByCwd[cwd],
           Date().timeIntervalSince(last) < cooldown {
            return
        }
        initialRemoteRefreshTasksByCwd[cwd] = Task { [weak self] in
            await self?.runInitialRemoteRefresh(for: cwd)
        }
    }

    private func runInitialRemoteRefresh(for cwd: String) async {
        defer {
            initialRemoteRefreshTasksByCwd.removeValue(forKey: cwd)
            inFlightRemoteRefreshCwds.remove(cwd)
        }
        guard !Task.isCancelled else { return }
        let wantsRemote = statusObserversByCwd[cwd]?.values.contains(where: \.includeRemote) ?? false
        guard wantsRemote else { return }
        lastInitialRemoteRefreshAtByCwd[cwd] = Date()
        inFlightRemoteRefreshCwds.insert(cwd)
        let remote = await computeRemoteStatus(
            cwd: cwd,
            refreshUpstream: true,
            forceRefreshPR: false,
            bypassAutoFetchRateLimit: false
        )
        guard !Task.isCancelled else { return }
        deliverComputedUpdate(for: cwd, local: nil, remote: remote, branchStatus: nil)
    }

    func subscribeBranch(cwd rawCwd: String) async -> BranchSubscription {
        let canonical = Self.canonicalCwd(rawCwd)
        let initial = await computeBranchStatus(cwd: canonical)

        let observerID = UUID()
        let (stream, capturedContinuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(64))
        branchObserversByCwd[canonical, default: [:]][observerID] = BranchObserver(
            continuation: capturedContinuation,
            lastStatusJSON: initial
        )
        await ensureWatcherAndPollTask(for: canonical)

        return BranchSubscription(
            initialStatus: initial,
            stream: stream,
            cancel: { [weak self] in
                await self?.removeBranchObserver(id: observerID, cwd: canonical)
            }
        )
    }

    private func computeBranchStatus(cwd: String) async -> JSONValue {
        let dir = URL(fileURLWithPath: cwd, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return .object(["refName": .null, "isRepo": .bool(false)])
        }
        let branch = await Self.currentBranchName(in: repoInfo.worktreeRoot)
        return .object([
            "refName": branch.map { .string($0) } ?? .null,
            "isRepo": .bool(true),
        ])
    }

    private func removeStatusObserver(id: UUID, cwd: String) {
        if let observer = statusObserversByCwd[cwd]?.removeValue(forKey: id) {
            observer.continuation.finish()
        }
        if statusObserversByCwd[cwd]?.isEmpty == true {
            statusObserversByCwd.removeValue(forKey: cwd)
        }
        stopPollTaskIfIdle(for: cwd)
    }

    private func removeBranchObserver(id: UUID, cwd: String) {
        if let observer = branchObserversByCwd[cwd]?.removeValue(forKey: id) {
            observer.continuation.finish()
        }
        if branchObserversByCwd[cwd]?.isEmpty == true {
            branchObserversByCwd.removeValue(forKey: cwd)
        }
        stopPollTaskIfIdle(for: cwd)
    }

    private func ensureWatcherAndPollTask(for cwd: String) async {
        if watchersByCwd[cwd] == nil {
            let dir = URL(fileURLWithPath: cwd, isDirectory: true)
            if let repoInfo = await Self.resolveRepoInfo(in: dir) {
                let watcher = FileWatcher(
                    root: repoInfo.worktreeRoot,
                    extraGitRoots: [repoInfo.gitCommonDir]
                ) { [weak self] _, _ in
                    Task {
                        await self?.scheduleDebouncedWatcherUpdate(for: cwd)
                    }
                }
                // Re-check observers still exist after async `resolveRepoInfo`.
                let stillObserved = !(statusObserversByCwd[cwd]?.isEmpty ?? true)
                    || !(branchObserversByCwd[cwd]?.isEmpty ?? true)
                if stillObserved {
                    watchersByCwd[cwd] = watcher
                } else {
                    watcher.stop()
                }
            }
        }

        if pollTasksByCwd[cwd] == nil {
            // Low-frequency periodic timer checks remote updates for `includeRemote` subscribers;
            // GitHub remotes remain guarded by cooldown/backoff while non-GitHub remotes fetch freely.
            let sleepNs = pollIntervalNs
            pollTasksByCwd[cwd] = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: sleepNs)
                    if Task.isCancelled { break }
                    await self?.handlePeriodicPoll(for: cwd)
                }
            }
        }
    }

    private func handlePeriodicPoll(for cwd: String) async {
        let wantsRemote = statusObserversByCwd[cwd]?.values.contains(where: \.includeRemote) ?? false
        let allowAutoFetch: Bool
        if wantsRemote,
           initialRemoteRefreshTasksByCwd[cwd] == nil,
           !inFlightRemoteRefreshCwds.contains(cwd) {
            allowAutoFetch = await shouldAutoFetch(cwd)
        } else {
            allowAutoFetch = false
        }
        await broadcastUpdate(
            for: cwd,
            refreshRemote: allowAutoFetch,
            forceRefreshPR: false,
            bypassAutoFetchRateLimit: false
        )
    }

    private func scheduleDebouncedWatcherUpdate(for cwd: String) {
        let hasObservers = !(statusObserversByCwd[cwd]?.isEmpty ?? true)
            || !(branchObserversByCwd[cwd]?.isEmpty ?? true)
        guard hasObservers else { return }
        watcherDebounceTasksByCwd[cwd]?.cancel()
        watcherDebounceTasksByCwd[cwd] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.watcherDebounceNs)
            guard !Task.isCancelled, let self else { return }
            await self.broadcastUpdate(for: cwd, refreshRemote: false)
        }
    }

    private func stopPollTaskIfIdle(for cwd: String) {
        let hasStatus = !(statusObserversByCwd[cwd]?.isEmpty ?? true)
        let hasBranch = !(branchObserversByCwd[cwd]?.isEmpty ?? true)
        if !hasStatus && !hasBranch {
            pollTasksByCwd.removeValue(forKey: cwd)?.cancel()
            watcherDebounceTasksByCwd.removeValue(forKey: cwd)?.cancel()
            initialRemoteRefreshTasksByCwd.removeValue(forKey: cwd)?.cancel()
            inFlightRemoteRefreshCwds.remove(cwd)
            watchersByCwd.removeValue(forKey: cwd)?.stop()
        }
    }

    private func deliverComputedUpdate(
        for cwd: String,
        local: JSONValue?,
        remote: JSONValue?,
        branchStatus: JSONValue?
    ) {
        if let branchStatus, var observers = branchObserversByCwd[cwd] {
            for (id, var obs) in observers where obs.lastStatusJSON != branchStatus {
                obs.lastStatusJSON = branchStatus
                obs.continuation.yield(branchStatus)
                observers[id] = obs
            }
            branchObserversByCwd[cwd] = observers
        }

        if (local != nil || remote != nil), var observers = statusObserversByCwd[cwd] {
            for (id, var obs) in observers {
                if let local, obs.lastLocalJSON != local {
                    obs.lastLocalJSON = local
                    obs.continuation.yield(.object([
                        "_tag": .string("localUpdated"),
                        "local": local,
                    ]))
                }
                if obs.includeRemote, let remoteVal = remote, obs.lastRemoteJSON != remoteVal {
                    obs.lastRemoteJSON = remoteVal
                    obs.continuation.yield(.object([
                        "_tag": .string("remoteUpdated"),
                        "remote": remoteVal,
                    ]))
                }
                observers[id] = obs
            }
            statusObserversByCwd[cwd] = observers
        }
    }

    private func broadcastUpdate(
        for rawCwd: String,
        refreshRemote: Bool,
        forceRefreshPR: Bool? = nil,
        bypassAutoFetchRateLimit: Bool = false,
        notifyHost: Bool = false
    ) async {
        let cwd = Self.canonicalCwd(rawCwd)
        if notifyHost {
            await onRepoMutated?(cwd)
        }
        let hasStatus = !(statusObserversByCwd[cwd]?.isEmpty ?? true)
        let hasBranch = !(branchObserversByCwd[cwd]?.isEmpty ?? true)
        guard hasStatus || hasBranch else { return }

        var branchStatus: JSONValue?
        var local: JSONValue?
        var remote: JSONValue?

        if hasStatus {
            let computedLocal = await computeLocalStatus(cwd: cwd, includeBranchChanges: true, countUntrackedLines: false)
            local = computedLocal
            if hasBranch {
                branchStatus = .object([
                    "refName": computedLocal["refName"] ?? .null,
                    "isRepo": computedLocal["isRepo"] ?? .bool(false),
                ])
            }
            let wantsRemote = statusObserversByCwd[cwd]?.values.contains(where: \.includeRemote) ?? false
            if wantsRemote {
                let effectiveRefreshRemote = refreshRemote && !inFlightRemoteRefreshCwds.contains(cwd)
                if effectiveRefreshRemote {
                    inFlightRemoteRefreshCwds.insert(cwd)
                }
                defer {
                    if effectiveRefreshRemote {
                        inFlightRemoteRefreshCwds.remove(cwd)
                    }
                }
                remote = await computeRemoteStatus(
                    cwd: cwd,
                    refreshUpstream: effectiveRefreshRemote,
                    forceRefreshPR: forceRefreshPR ?? effectiveRefreshRemote,
                    bypassAutoFetchRateLimit: bypassAutoFetchRateLimit
                )
            }
        } else if hasBranch {
            branchStatus = await computeBranchStatus(cwd: cwd)
        }

        deliverComputedUpdate(for: cwd, local: local, remote: remote, branchStatus: branchStatus)
    }

    // MARK: - vcs.refreshStatus & vcs.refreshBranch

    func refreshStatus(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.gitCommand(operation: "vcs.refreshStatus", command: "git status", cwd: "", detail: "Missing cwd.")
        }
        let localOnly = obj["localOnly"]?.boolValue ?? false
        let forceRefresh = obj["forceRefresh"]?.boolValue ?? false
        let canonical = Self.canonicalCwd(rawCwd)
        let local = await computeLocalStatus(cwd: canonical, includeBranchChanges: true)
        let remote = await computeRemoteStatus(
            cwd: canonical,
            refreshUpstream: !localOnly,
            forceRefreshPR: forceRefresh,
            bypassAutoFetchRateLimit: forceRefresh
        )
        let branchStatus: JSONValue = .object([
            "refName": local["refName"] ?? .null,
            "isRepo": local["isRepo"] ?? .bool(false),
        ])
        // Deliver the already-computed snapshot directly without running local/remote git+gh commands a second time.
        deliverComputedUpdate(for: canonical, local: local, remote: remote, branchStatus: branchStatus)

        var result = Self.mergeLocalAndRemoteStatus(local: local, remote: remote).objectValue ?? [:]
        if let digest = await Self.refsDigest(in: URL(fileURLWithPath: canonical, isDirectory: true)) {
            result["refsDigest"] = .string(digest)
        }
        return .object(result)
    }

    func refreshBranch(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.gitCommand(operation: "vcs.refreshBranch", command: "git symbolic-ref", cwd: "", detail: "Missing cwd.")
        }
        await broadcastUpdate(for: Self.canonicalCwd(rawCwd), refreshRemote: false)
        return .null
    }

    // MARK: - vcs.pull / vcs.switchRef / vcs.createRef / vcs.createWorktree / vcs.removeWorktree / vcs.init

    func pull(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.gitCommand(operation: "vcs.pull", command: "git pull", cwd: "", detail: "Missing cwd.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let currentBranch = await Self.currentBranchName(in: dir) else {
            throw ConnectVCSError.gitCommand(
                operation: "vcs.pull",
                command: "git pull",
                cwd: canonical,
                detail: "Cannot pull from detached HEAD."
            )
        }
        let beforeSHA = (try? await Git.runString(["rev-parse", "HEAD"], in: dir, environment: Self.nonInteractiveGitEnv))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await Git.runRemoteCommand(["pull", "--ff-only"], in: dir, environment: Self.nonInteractiveGitEnv)
        } catch {
            throw Self.mapGitError(error, operation: "vcs.pull", command: "git pull --ff-only", cwd: canonical)
        }
        let afterSHA = (try? await Git.runString(["rev-parse", "HEAD"], in: dir, environment: Self.nonInteractiveGitEnv))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let upstream = (try? await Git.runString(
            ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            in: dir,
            okStatuses: [0, 128],
            environment: Self.nonInteractiveGitEnv
        ))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)

        let status = (beforeSHA != nil && beforeSHA == afterSHA) ? "skipped_up_to_date" : "pulled"
        return .object([
            "status": .string(status),
            "refName": .string(currentBranch),
            "upstreamRef": upstream.map { .string($0) } ?? .null,
        ])
    }

    func switchRef(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let refName = obj["refName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isSafeGitRef(refName) else {
            throw ConnectVCSError.gitCommand(operation: "vcs.switchRef", command: "git checkout", cwd: "", detail: "Invalid cwd or refName.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        do {
            let localExists = (try? await Git.run(
                ["show-ref", "--verify", "--quiet", "--", "refs/heads/\(refName)"],
                in: dir,
                environment: Self.nonInteractiveGitEnv
            )) != nil
            if localExists {
                _ = try await Git.run(["checkout", refName], in: dir, environment: Self.nonInteractiveGitEnv)
            } else {
                // Check if it's a remote branch like origin/foo
                let remotes = await Self.listRemotes(in: dir)
                if let matchedRemote = remotes.sorted(by: { $0.count > $1.count }).first(where: { refName.hasPrefix("\($0)/") }) {
                    let localName = String(refName.dropFirst(matchedRemote.count + 1))
                    guard Self.isSafeGitRef(localName) else {
                        throw ConnectVCSError.gitCommand(operation: "vcs.switchRef", command: "git checkout", cwd: canonical, detail: "Invalid derived local branch name.")
                    }
                    let targetExists = (try? await Git.run(
                        ["show-ref", "--verify", "--quiet", "--", "refs/heads/\(localName)"],
                        in: dir,
                        environment: Self.nonInteractiveGitEnv
                    )) != nil
                    if targetExists {
                        _ = try await Git.run(["checkout", localName], in: dir, environment: Self.nonInteractiveGitEnv)
                    } else {
                        _ = try await Git.run(["checkout", "-b", localName, "--track", refName], in: dir, environment: Self.nonInteractiveGitEnv)
                    }
                } else {
                    _ = try await Git.run(["checkout", refName], in: dir, environment: Self.nonInteractiveGitEnv)
                }
            }
        } catch {
            throw Self.mapGitError(error, operation: "vcs.switchRef", command: "git checkout \(refName)", cwd: canonical)
        }
        let newBranch = await Self.currentBranchName(in: dir)
        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
        return .object([
            "refName": newBranch.map { .string($0) } ?? .null,
        ])
    }

    func createRef(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let refName = obj["refName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isSafeGitRef(refName) else {
            throw ConnectVCSError.gitCommand(operation: "vcs.createRef", command: "git branch", cwd: "", detail: "Invalid cwd or refName.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        let shouldSwitch = obj["switchRef"]?.boolValue ?? false
        do {
            _ = try await Git.run(["branch", "--", refName], in: dir, environment: Self.nonInteractiveGitEnv)
            if shouldSwitch {
                _ = try await Git.run(["checkout", refName], in: dir, environment: Self.nonInteractiveGitEnv)
            }
        } catch {
            throw Self.mapGitError(error, operation: "vcs.createRef", command: "git branch \(refName)", cwd: canonical)
        }
        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
        return .object(["refName": .string(refName)])
    }

    func createWorktree(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let refName = obj["refName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isSafeGitRef(refName, allowRevOperators: true) else {
            throw ConnectVCSError.gitCommand(operation: "vcs.createWorktree", command: "git worktree add", cwd: "", detail: "Invalid cwd or refName.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        let repoRoot = await Git.mainWorktreeRoot(for: dir) ?? dir

        let newRefName = obj["newRefName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let baseRefName = obj["baseRefName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let newRefName, !Self.isSafeGitRef(newRefName) {
            throw ConnectVCSError.gitCommand(operation: "vcs.createWorktree", command: "git worktree add", cwd: canonical, detail: "Invalid newRefName.")
        }
        if let baseRefName, !Self.isSafeGitRef(baseRefName, allowRevOperators: true) {
            throw ConnectVCSError.gitCommand(operation: "vcs.createWorktree", command: "git worktree add", cwd: canonical, detail: "Invalid baseRefName.")
        }
        let targetBranch = newRefName ?? refName
        let createBranch = (newRefName != nil)
        let targetBase = baseRefName ?? refName

        let desiredURL = Git.defaultWorktreeURL(for: repoRoot, branch: targetBranch)
        let parentDir = desiredURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let targetURL = Self.uniqueWorktreeDestination(preferred: desiredURL)

        do {
            try await Git.addWorktree(
                in: repoRoot,
                at: targetURL,
                branch: targetBranch,
                createBranch: createBranch,
                baseRef: createBranch ? targetBase : nil
            )
        } catch {
            throw Self.mapGitError(error, operation: "vcs.createWorktree", command: "git worktree add", cwd: canonical)
        }
        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
        return .object([
            "worktree": .object([
                "path": .string(targetURL.path),
                "refName": .string(targetBranch),
            ]),
        ])
    }

    private static func uniqueWorktreeDestination(preferred: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: preferred.path) {
            return preferred
        }
        let parent = preferred.deletingLastPathComponent()
        let baseName = preferred.lastPathComponent
        var suffix = 2
        while true {
            let candidate = parent.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            suffix += 1
        }
    }

    func removeWorktree(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let path = obj["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              !path.hasPrefix("-") else {
            throw ConnectVCSError.gitCommand(operation: "vcs.removeWorktree", command: "git worktree remove", cwd: "", detail: "Invalid cwd or path.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        let repoRoot = await Git.mainWorktreeRoot(for: dir) ?? dir
        let canonicalMain = Self.canonicalCwd(repoRoot.path)
        let canonicalTarget = Self.canonicalCwd(path)
        let registeredWorktrees = await Git.worktrees(in: repoRoot)
        let isLinkedWorktreeOfRepo = registeredWorktrees.contains { wt in
            let wtCanon = Self.canonicalCwd(wt.path)
            return wtCanon == canonicalTarget && wtCanon != canonicalMain
        }
        guard isLinkedWorktreeOfRepo else {
            throw ConnectVCSError.gitCommand(
                operation: "vcs.removeWorktree",
                command: "git worktree remove",
                cwd: canonical,
                detail: "Target path is not a linked worktree of this repository."
            )
        }
        let force = obj["force"]?.boolValue ?? false
        do {
            try await Git.removeWorktree(in: repoRoot, at: URL(fileURLWithPath: canonicalTarget), force: force)
        } catch {
            throw Self.mapGitError(error, operation: "vcs.removeWorktree", command: "git worktree remove", cwd: canonical)
        }
        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
        return .null
    }

    func initRepo(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.gitCommand(operation: "vcs.init", command: "git init", cwd: "", detail: "Missing cwd.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        do {
            _ = try await Git.run(["init"], in: dir, environment: Self.nonInteractiveGitEnv)
        } catch {
            throw Self.mapGitError(error, operation: "vcs.init", command: "git init", cwd: canonical)
        }
        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
        return .null
    }

    // MARK: - git.runStackedAction (Streaming)

    func runStackedAction(
        payload: JSONValue,
        emit: @escaping @Sendable (JSONValue) async -> Void
    ) async throws {
        let obj = payload.objectValue ?? [:]
        guard let actionId = obj["actionId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            throw ConnectVCSError.gitManager(operation: "git.runStackedAction", cwd: "", detail: "Missing actionId, cwd, or action.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            throw ConnectVCSError.gitManager(operation: "git.runStackedAction", cwd: canonical, detail: "Not a git repository.")
        }
        let worktreeRoot = repoInfo.worktreeRoot

        let commitMessage = obj["commitMessage"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let featureBranch = obj["featureBranch"]?.boolValue ?? false
        let filePaths = obj["filePaths"]?.arrayValue?.compactMap(\.stringValue).filter { !$0.isEmpty }

        let wantsCommit = (action == "commit" || action == "commit_push" || action == "commit_push_pr")
        let wantsPush = (action == "push" || action == "commit_push" || action == "commit_push_pr" || action == "create_pr")
        let wantsPR = (action == "create_pr" || action == "commit_push_pr")

        if featureBranch && !wantsCommit {
            throw ConnectVCSError.gitManager(operation: "runStackedAction", cwd: canonical, detail: "Feature-branch checkout is only supported for commit actions.")
        }

        var phases: [JSONValue] = []
        if featureBranch { phases.append(.string("branch")) }
        if wantsCommit { phases.append(.string("commit")) }
        if wantsPush { phases.append(.string("push")) }
        if wantsPR { phases.append(.string("pr")) }

        func progressEvent(_ fields: [String: JSONValue]) -> JSONValue {
            var base: [String: JSONValue] = [
                "actionId": .string(actionId),
                "cwd": .string(canonical),
                "action": .string(action),
            ]
            for (k, v) in fields { base[k] = v }
            return .object(base)
        }

        await emit(progressEvent([
            "kind": .string("action_started"),
            "phases": .array(phases),
        ]))

        var currentBranch = await Self.currentBranchName(in: worktreeRoot)
        if !featureBranch && (wantsPush || wantsPR) && currentBranch == nil {
            let err = ConnectVCSError.gitManager(operation: "runStackedAction", cwd: canonical, detail: "Cannot push or create a PR from detached HEAD.")
            await emit(progressEvent(["kind": .string("action_failed"), "phase": .null, "message": .string("Cannot push or create a PR from detached HEAD.")]))
            throw err
        }

        // Phase 1: Feature branch
        var branchResult: [String: JSONValue] = ["status": .string("skipped_not_requested")]
        if featureBranch {
            await emit(progressEvent(["kind": .string("phase_started"), "phase": .string("branch"), "label": .string("Preparing feature branch...")]))
            let baseSlug = Self.sanitizeBranchSlug(from: commitMessage ?? "changes")
            var candidate = "feat/\(baseSlug)"
            var suffix = 2
            while (try? await Git.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(candidate)"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)) != nil {
                candidate = "feat/\(baseSlug)-\(suffix)"
                suffix += 1
            }
            do {
                _ = try await Git.run(["checkout", "-b", candidate], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)
                currentBranch = candidate
                branchResult = [
                    "status": .string("created"),
                    "name": .string(candidate),
                ]
            } catch {
                let mapped = Self.mapGitError(error, operation: "runStackedAction", command: "git checkout -b \(candidate)", cwd: canonical)
                await emit(progressEvent(["kind": .string("action_failed"), "phase": .string("branch"), "message": .string(error.localizedDescription)]))
                throw mapped
            }
        }

        // Phase 2: Commit
        var commitResult: [String: JSONValue] = ["status": .string("skipped_not_requested")]
        if wantsCommit {
            await emit(progressEvent(["kind": .string("phase_started"), "phase": .string("commit"), "label": .string("Staging & committing...")]))
            do {
                if let filePaths, !filePaths.isEmpty {
                    let stageable = try await WorkingTree.stageablePaths(
                        filePaths,
                        in: worktreeRoot,
                        environment: Self.nonInteractiveGitEnv
                    )
                    let invalid = try await WorkingTree.invalidPathsNotInStagedDiff(
                        from: filePaths,
                        stageable: stageable,
                        in: worktreeRoot,
                        environment: Self.nonInteractiveGitEnv
                    )
                    // Pass invalid pathspecs through so git reports the pathspec failure instead of
                    // silently succeeding or committing unrelated staged files.
                    try await WorkingTree.git(
                        ["add", "-A"],
                        paths: invalid.isEmpty ? stageable : invalid,
                        in: worktreeRoot,
                        environment: Self.nonInteractiveGitEnv
                    )
                } else {
                    _ = try await Git.run(["add", "-A"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)
                }

                // Check if anything is staged
                let stagedCheck = try await Git.runString(
                    ["diff", "--cached", "--name-only"],
                    in: worktreeRoot,
                    environment: Self.nonInteractiveGitEnv
                ).trimmingCharacters(in: .whitespacesAndNewlines)

                if stagedCheck.isEmpty {
                    commitResult = ["status": .string("skipped_no_changes")]
                } else {
                    let messageToUse: String
                    if let commitMessage {
                        messageToUse = commitMessage
                    } else {
                        await emit(progressEvent(["kind": .string("phase_started"), "phase": .string("commit"), "label": .string("Generating commit message...")]))
                        messageToUse = await resolveGeneratedCommitMessage(in: worktreeRoot, stagedNames: stagedCheck)
                    }
                    let split = Self.splitSubjectAndBody(messageToUse)
                    var commitArgs = ["commit", "-m", split.subject]
                    if let body = split.body, !body.isEmpty {
                        commitArgs += ["-m", body]
                    }
                    _ = try await Git.run(commitArgs, in: worktreeRoot, environment: Self.nonInteractiveGitEnv)
                    let sha = (try? await Git.runString(["rev-parse", "--short", "HEAD"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    var cObj: [String: JSONValue] = [
                        "status": .string("created"),
                        "subject": .string(split.subject),
                    ]
                    if !sha.isEmpty {
                        cObj["commitSha"] = .string(sha)
                    }
                    commitResult = cObj
                }
            } catch {
                await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
                let mapped = Self.mapGitError(error, operation: "runStackedAction", command: "git commit", cwd: canonical)
                await emit(progressEvent(["kind": .string("action_failed"), "phase": .string("commit"), "message": .string(error.localizedDescription)]))
                throw mapped
            }
        }

        // Phase 3: Push
        var pushResult: [String: JSONValue] = ["status": .string("skipped_not_requested")]
        if wantsPush, let branch = currentBranch {
            await emit(progressEvent(["kind": .string("phase_started"), "phase": .string("push"), "label": .string("Pushing...")]))
            do {
                let upstream = (try? await Git.runString(
                    ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
                    in: worktreeRoot,
                    okStatuses: [0, 128],
                    environment: Self.nonInteractiveGitEnv
                ))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                let hasUpstream = upstream != nil && !(upstream?.hasPrefix("fatal:") ?? false)
                if hasUpstream {
                    let aheadOut = (try? await Git.runString(
                        ["rev-list", "--count", "\(upstream!)..HEAD"],
                        in: worktreeRoot,
                        okStatuses: [0, 128],
                        environment: Self.nonInteractiveGitEnv
                    ))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
                    let ahead = Int(aheadOut) ?? 1
                    if ahead == 0 {
                        pushResult = [
                            "status": .string("skipped_up_to_date"),
                            "branch": .string(branch),
                            "upstreamBranch": .string(upstream!),
                            "setUpstream": .bool(false),
                        ]
                    } else {
                        try await Git.runRemoteCommand(["push"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)
                        pushResult = [
                            "status": .string("pushed"),
                            "branch": .string(branch),
                            "upstreamBranch": .string(upstream!),
                            "setUpstream": .bool(false),
                        ]
                    }
                } else {
                    let remotes = await Self.listRemotes(in: worktreeRoot)
                    let primaryRemote = remotes.contains("origin") ? "origin" : (remotes.first ?? "origin")
                    try await Git.runRemoteCommand(
                        ["push", "-u", primaryRemote, branch],
                        in: worktreeRoot,
                        preferredRemote: primaryRemote,
                        environment: Self.nonInteractiveGitEnv
                    )
                    pushResult = [
                        "status": .string("pushed"),
                        "branch": .string(branch),
                        "upstreamBranch": .string("\(primaryRemote)/\(branch)"),
                        "setUpstream": .bool(true),
                    ]
                }
            } catch {
                await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
                let mapped = Self.mapGitError(error, operation: "runStackedAction", command: "git push", cwd: canonical)
                await emit(progressEvent(["kind": .string("action_failed"), "phase": .string("push"), "message": .string(error.localizedDescription)]))
                throw mapped
            }
        }

        // Phase 4: Create PR (if requested and `gh` CLI available)
        var prResult: [String: JSONValue] = ["status": .string("skipped_not_requested")]
        if wantsPR, let branch = currentBranch {
            await emit(progressEvent(["kind": .string("phase_started"), "phase": .string("pr"), "label": .string("Preparing PR...")]))
            guard let ghPath = Self.resolveExecutable("gh") else {
                await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
                let msg = "GitHub CLI (gh) is required to create a pull request."
                await emit(progressEvent(["kind": .string("action_failed"), "phase": .string("pr"), "message": .string(msg)]))
                throw ConnectVCSError.gitManager(operation: "runStackedAction", cwd: canonical, detail: msg)
            }
            if let existing = await lookupCachedOpenPR(in: worktreeRoot, branch: branch, forceRefresh: true).objectValue,
               let url = existing["url"]?.stringValue {
                var pObj: [String: JSONValue] = [
                    "status": .string("opened_existing"),
                    "url": .string(url),
                ]
                if let num = existing["number"]?.intValue { pObj["number"] = .int(num) }
                if let base = existing["baseRef"]?.stringValue { pObj["baseBranch"] = .string(base) }
                if let head = existing["headRef"]?.stringValue { pObj["headBranch"] = .string(head) }
                if let title = existing["title"]?.stringValue { pObj["title"] = .string(title) }
                prResult = pObj
            } else {
                do {
                    _ = try await Self.runProcessString(
                        executable: ghPath,
                        args: ["pr", "create", "--fill"],
                        cwd: worktreeRoot
                    )
                    if let created = await lookupCachedOpenPR(in: worktreeRoot, branch: branch, forceRefresh: true).objectValue,
                       let url = created["url"]?.stringValue {
                        var pObj: [String: JSONValue] = [
                            "status": .string("created"),
                            "url": .string(url),
                        ]
                        if let num = created["number"]?.intValue { pObj["number"] = .int(num) }
                        if let base = created["baseRef"]?.stringValue { pObj["baseBranch"] = .string(base) }
                        if let head = created["headRef"]?.stringValue { pObj["headBranch"] = .string(head) }
                        if let title = created["title"]?.stringValue { pObj["title"] = .string(title) }
                        prResult = pObj
                    } else {
                        prResult = ["status": .string("created")]
                    }
                } catch {
                    await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)
                    let msg = error.localizedDescription
                    await emit(progressEvent(["kind": .string("action_failed"), "phase": .string("pr"), "message": .string(msg)]))
                    throw ConnectVCSError.gitManager(operation: "runStackedAction", cwd: canonical, detail: msg)
                }
            }
        }

        await broadcastUpdate(for: canonical, refreshRemote: false, notifyHost: true)

        let toastTitle: String = {
            if prResult["status"]?.stringValue == "created" { return "Created PR" }
            if prResult["status"]?.stringValue == "opened_existing" { return "PR already open" }
            if pushResult["status"]?.stringValue == "pushed" { return "Pushed changes" }
            if commitResult["status"]?.stringValue == "created" { return "Committed changes" }
            if pushResult["status"]?.stringValue == "skipped_up_to_date" { return "Already up to date" }
            if commitResult["status"]?.stringValue == "skipped_no_changes" { return "Nothing to commit" }
            return "Git action complete"
        }()

        let cta: JSONValue = {
            if let prURL = prResult["url"]?.stringValue {
                return .object([
                    "kind": .string("open_pr"),
                    "label": .string("View PR"),
                    "url": .string(prURL),
                ])
            }
            if action == "commit", commitResult["status"]?.stringValue == "created" {
                return .object([
                    "kind": .string("run_action"),
                    "label": .string("Push"),
                    "action": .object(["kind": .string("push")]),
                ])
            }
            return .object(["kind": .string("none")])
        }()

        var toastObj: [String: JSONValue] = [
            "title": .string(toastTitle),
            "cta": cta,
        ]
        if let subject = commitResult["subject"]?.stringValue {
            toastObj["description"] = .string(String(subject.prefix(72)))
        }

        let resultJSON: JSONValue = .object([
            "action": .string(action),
            "branch": .object(branchResult),
            "commit": .object(commitResult),
            "push": .object(pushResult),
            "pr": .object(prResult),
            "toast": .object(toastObj),
        ])

        await emit(progressEvent([
            "kind": .string("action_finished"),
            "result": resultJSON,
        ]))
    }

    private func resolveGeneratedCommitMessage(in worktreeRoot: URL, stagedNames: String) async -> String {
        let diff = (try? await Git.runString(["diff", "--cached"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)) ?? ""
        if let hook = generateCommitMessageHook,
           let generated = await hook(worktreeRoot, diff, stagedNames)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !generated.isEmpty {
            return generated
        }
        let files = stagedNames.split(separator: "\n", omittingEmptySubsequences: true).map {
            URL(fileURLWithPath: String($0)).lastPathComponent
        }
        if files.count == 1 {
            return "Update \(files[0])"
        }
        if files.count == 2 {
            return "Update \(files[0]) and \(files[1])"
        }
        return "Update \(files.count) files"
    }

    // MARK: - Review RPCs (review.getBranchCommits, review.getDiffPreview, review.getDiffFileContents)

    func getBranchCommits(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.reviewDetection(operation: "review.getBranchCommits", cwd: "", detail: "Missing cwd.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return .object(["commits": .array([]), "truncated": .bool(false)])
        }
        let worktreeRoot = repoInfo.worktreeRoot
        let remotes = await Self.listRemotes(in: worktreeRoot)
        let explicitBase = obj["baseRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let explicitBase, !Self.isSafeGitRef(explicitBase, allowRevOperators: true) {
            throw ConnectVCSError.reviewDetection(operation: "review.getBranchCommits", cwd: canonical, detail: "Invalid baseRef.")
        }
        let baseRef: String?
        if let explicitBase {
            baseRef = explicitBase
        } else {
            baseRef = await Self.resolveDefaultBranch(in: worktreeRoot, remotes: remotes)
        }
        guard let baseRef, Self.isSafeGitRef(baseRef, allowRevOperators: true) else {
            return .object(["commits": .array([]), "truncated": .bool(false)])
        }
        let logOut = (try? await Git.runString(
            ["log", "--format=%H%x09%s%x09%cI", "-n", "101", "\(baseRef)..HEAD", "--"],
            in: worktreeRoot,
            okStatuses: [0, 128],
            environment: Self.nonInteractiveGitEnv
        )) ?? ""
        let lines = logOut.split(separator: "\n", omittingEmptySubsequences: true)
        let truncated = lines.count > 100
        let commits: [JSONValue] = lines.prefix(100).compactMap { line in
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 3, !cols[0].isEmpty else { return nil }
            return .object([
                "sha": .string(cols[0]),
                "subject": .string(String(cols[1].prefix(300))),
                "committedAt": .string(cols[2]),
            ])
        }
        return .object([
            "commits": .array(commits),
            "truncated": .bool(truncated),
        ])
    }

    func getDiffPreview(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffPreview", cwd: "", detail: "Missing cwd.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        let nowISO = ConnectAuthService.isoString(Date())
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return .object([
                "cwd": .string(rawCwd),
                "generatedAt": .string(nowISO),
                "sources": .array([]),
            ])
        }
        let worktreeRoot = repoInfo.worktreeRoot
        let currentBranch = await Self.currentBranchName(in: worktreeRoot)
        let remotes = await Self.listRemotes(in: worktreeRoot)
        let explicitBase = obj["baseRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let explicitBase, !Self.isSafeGitRef(explicitBase, allowRevOperators: true) {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffPreview", cwd: canonical, detail: "Invalid baseRef.")
        }
        let baseRef: String?
        if let explicitBase {
            baseRef = explicitBase
        } else {
            baseRef = await Self.resolveDefaultBranch(in: worktreeRoot, remotes: remotes)
        }
        let requestedKind = obj["sourceKind"]?.stringValue
        let commitSha = obj["commitSha"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let commitSha, !Self.isSafeGitRef(commitSha, allowRevOperators: false) {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffPreview", cwd: canonical, detail: "Invalid commitSha.")
        }
        let ignoreWhitespace = obj["ignoreWhitespace"]?.boolValue ?? false
        let metadataOnly = obj["metadataOnly"]?.boolValue ?? false
        let singleFilePath = obj["file"]?["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let singleFilePath, !Self.isSafeRelativeRepoPath(singleFilePath) {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffPreview", cwd: canonical, detail: "Invalid file path.")
        }

        var sources: [JSONValue] = []
        let diffFlags = ["-c", "diff.suppressBlankEmpty=false", "diff", "--find-renames", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/"]
            + (ignoreWhitespace ? ["--ignore-all-space"] : [])

        func buildSource(
            id: String,
            kind: String,
            title: String,
            commitSubject: String? = nil,
            baseRefVal: String?,
            headRefVal: String?,
            mergeBase: String?,
            diffArgs: [String]
        ) async -> JSONValue {
            var numstatArgs = ["diff", "--numstat", "-z", "--find-renames"] + diffArgs + ["--"]
            if let singleFilePath { numstatArgs.append(singleFilePath) }
            let numstatOut = (try? await Git.runString(numstatArgs, in: worktreeRoot, okStatuses: [0, 128], environment: Self.nonInteractiveGitEnv)) ?? ""
            let files = Self.parseNumstatZ(numstatOut)

            var rawDiff = ""
            if !metadataOnly {
                var patchArgs = diffFlags + diffArgs + ["--"]
                if let singleFilePath { patchArgs.append(singleFilePath) }
                rawDiff = (try? await Git.runString(patchArgs, in: worktreeRoot, okStatuses: [0, 128], environment: Self.nonInteractiveGitEnv)) ?? ""
            }
            let maxBytes = 120_000
            let (prefixText, truncated) = ConnectUTF8Safety.prefix(rawDiff, maxBytes: maxBytes)
            let boundedDiff = truncated ? prefixText + "\n\n[truncated]" : rawDiff
            let hashInput = boundedDiff.isEmpty ? numstatOut : boundedDiff
            let diffHash = ConnectAttachmentStore.sha256Hex(for: Data(hashInput.utf8))

            var sObj: [String: JSONValue] = [
                "id": .string(id),
                "kind": .string(kind),
                "title": .string(title),
                "baseRef": baseRefVal.map { .string($0) } ?? .null,
                "headRef": headRefVal.map { .string($0) } ?? .null,
                "diff": .string(boundedDiff),
                "diffHash": .string(diffHash.isEmpty ? "empty" : diffHash),
                "truncated": .bool(truncated),
                "patchesDeferred": .bool(metadataOnly),
                "files": .array(files),
            ]
            if let commitSubject { sObj["commitSubject"] = .string(commitSubject) }
            if let mergeBase { sObj["mergeBase"] = .string(mergeBase) }
            return .object(sObj)
        }

        if let commitSha {
            let subject = (try? await Git.runString(["show", "-s", "--format=%s", commitSha, "--"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv))?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            sources.append(await buildSource(
                id: "commit:\(commitSha)",
                kind: "commit",
                title: "Commit \(String(commitSha.prefix(7)))",
                commitSubject: subject,
                baseRefVal: "\(commitSha)^",
                headRefVal: commitSha,
                mergeBase: nil,
                diffArgs: ["\(commitSha)^", commitSha]
            ))
        } else {
            if requestedKind == nil || requestedKind == "working-tree" {
                let hasHead = (try? await Git.run(["rev-parse", "--verify", "--quiet", "HEAD"], in: worktreeRoot, environment: Self.nonInteractiveGitEnv)) != nil
                if hasHead {
                    sources.append(await buildSource(
                        id: "working-tree",
                        kind: "working-tree",
                        title: "Working tree changes",
                        baseRefVal: "HEAD",
                        headRefVal: currentBranch,
                        mergeBase: nil,
                        diffArgs: ["HEAD"]
                    ))
                }
            }
            if (requestedKind == nil || requestedKind == "branch-range"), let baseRef, currentBranch != baseRef, Self.isSafeGitRef(baseRef, allowRevOperators: true) {
                if let mergeBase = await Git.mergeBase(baseRef, "HEAD", in: worktreeRoot),
                   Self.isSafeGitRef(mergeBase) {
                    sources.append(await buildSource(
                        id: "branch-range:\(baseRef)",
                        kind: "branch-range",
                        title: "Branch changes vs \(baseRef)",
                        baseRefVal: baseRef,
                        headRefVal: currentBranch,
                        mergeBase: mergeBase,
                        diffArgs: [mergeBase, "HEAD"]
                    ))
                }
            }
        }

        return .object([
            "cwd": .string(rawCwd),
            "generatedAt": .string(nowISO),
            "sources": .array(sources),
        ])
    }

    func getDiffFileContents(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let oldPath = obj["oldPath"]?.stringValue,
              let newPath = obj["newPath"]?.stringValue else {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffFileContents", cwd: "", detail: "Missing required fields.")
        }
        let canonical = Self.canonicalCwd(rawCwd)
        let dir = URL(fileURLWithPath: canonical, isDirectory: true)
        guard let repoInfo = await Self.resolveRepoInfo(in: dir) else {
            return .object(["oldContents": .string(""), "newContents": .string("")])
        }
        let worktreeRoot = repoInfo.worktreeRoot.standardizedFileURL.resolvingSymlinksInPath()
        let sourceKind = obj["sourceKind"]?.stringValue ?? "working-tree"
        let changeType = obj["changeType"]?.stringValue ?? "change"
        let baseRef = obj["baseRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "HEAD"
        let headRef = obj["headRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "HEAD"
        guard Self.isSafeGitRef(baseRef, allowRevOperators: true),
              Self.isSafeGitRef(headRef, allowRevOperators: true) else {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffFileContents", cwd: canonical, detail: "Invalid baseRef or headRef.")
        }
        if changeType != "new", !oldPath.isEmpty, !Self.isSafeRelativeRepoPath(oldPath) {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffFileContents", cwd: canonical, detail: "Invalid oldPath.")
        }
        if changeType != "deleted", !newPath.isEmpty, !Self.isSafeRelativeRepoPath(newPath) {
            throw ConnectVCSError.reviewDetection(operation: "review.getDiffFileContents", cwd: canonical, detail: "Invalid newPath.")
        }

        let maxFileBytes = 1024 * 1024
        let oldContents: String
        if changeType == "new" || oldPath.isEmpty {
            oldContents = ""
        } else if let blobData = await Git.blob(rev: baseRef, path: oldPath, in: worktreeRoot) {
            oldContents = blobData.count > maxFileBytes
                ? ConnectUTF8Safety.decodePrefixSafely(Data(blobData.prefix(maxFileBytes)))
                : String(decoding: blobData, as: UTF8.self)
        } else {
            oldContents = ""
        }

        let newContents: String
        if changeType == "deleted" || newPath.isEmpty {
            newContents = ""
        } else if sourceKind == "working-tree" {
            let rootPrefix = worktreeRoot.path.hasSuffix("/") ? worktreeRoot.path : worktreeRoot.path + "/"
            let targetURL = worktreeRoot.appendingPathComponent(newPath).standardizedFileURL.resolvingSymlinksInPath()
            if targetURL.path.hasPrefix(rootPrefix) {
                let relResolved = String(targetURL.path.dropFirst(rootPrefix.count))
                if Self.isSafeRelativeRepoPath(relResolved),
                   let handle = try? FileHandle(forReadingFrom: targetURL) {
                    defer { try? handle.close() }
                    if let chunk = try? handle.read(upToCount: maxFileBytes + 1) {
                        newContents = chunk.count > maxFileBytes
                            ? ConnectUTF8Safety.decodePrefixSafely(Data(chunk.prefix(maxFileBytes)))
                            : String(decoding: chunk, as: UTF8.self)
                    } else {
                        newContents = ""
                    }
                } else {
                    newContents = ""
                }
            } else {
                newContents = ""
            }
        } else if let blobData = await Git.blob(rev: headRef, path: newPath, in: worktreeRoot) {
            newContents = blobData.count > maxFileBytes
                ? ConnectUTF8Safety.decodePrefixSafely(Data(blobData.prefix(maxFileBytes)))
                : String(decoding: blobData, as: UTF8.self)
        } else {
            newContents = ""
        }

        return .object([
            "oldContents": .string(oldContents),
            "newContents": .string(newContents),
        ])
    }

    // MARK: - Small Pure Helpers

    private static func parseNumstatZ(_ raw: String) -> [JSONValue] {
        let records = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var out: [JSONValue] = []
        var idx = 0
        while idx < records.count {
            let rec = records[idx]
            idx += 1
            guard !rec.isEmpty else { continue }
            let cols = rec.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 3 else { continue }
            let additions = Int(cols[0]) ?? 0
            let deletions = Int(cols[1]) ?? 0
            let path: String
            let previousPath: String?
            if cols[2].isEmpty, idx + 1 < records.count {
                previousPath = records[idx]
                path = records[idx + 1]
                idx += 2
            } else {
                previousPath = nil
                path = cols[2]
            }
            guard !path.isEmpty else { continue }
            out.append(.object([
                "path": .string(path),
                "previousPath": previousPath.map { .string($0) } ?? .null,
                "changeType": .string(previousPath != nil ? "rename-changed" : "change"),
                "additions": .int(additions),
                "deletions": .int(deletions),
            ]))
        }
        return out
    }

    private static func sanitizeBranchSlug(from text: String) -> String {
        let lower = text.lowercased()
        var out = ""
        var prevDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                out.append(Character(scalar))
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= 36 { break }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "changes" : trimmed
    }

    private static func splitSubjectAndBody(_ message: String) -> (subject: String, body: String?) {
        let normalized = message.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let subject = String(lines.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = lines.count > 1
            ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        return (subject.isEmpty ? "Update changes" : subject, body)
    }

    private static func resolveExecutable(_ name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func runProcessString(executable: String, args: [String], cwd: URL) async throws -> String {
        let result = try await ConnectSubprocessRunner.run(
            executable: executable,
            arguments: args,
            cwd: cwd,
            timeoutSeconds: 15.0
        )
        if result.timedOut {
            throw NSError(
                domain: "ConnectVCSService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Command timed out"]
            )
        }
        if result.exitCode == 0 {
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let errStr = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw NSError(
            domain: "ConnectVCSService",
            code: Int(result.exitCode),
            userInfo: [NSLocalizedDescriptionKey: errStr.isEmpty ? "Command failed (\(result.exitCode))" : errStr]
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
