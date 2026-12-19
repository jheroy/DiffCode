import Foundation
import Darwin

/// Parsed SSH target extracted from a Git remote URL.
struct GitSSHRemoteTarget: Equatable, Hashable, Sendable {
    let user: String?
    let host: String
    let port: Int?

    /// Extracts an SSH remote target from `ssh://`, `git+ssh://`, or SCP-like (`[user@]host:path`) URLs.
    /// Returns `nil` for HTTPS, HTTP, `git://`, `file://`, local paths, or malformed/unsafe targets.
    static func parse(from rawURL: String) -> GitSSHRemoteTarget? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLocalPath(trimmed) else { return nil }

        if let schemeRange = trimmed.range(of: "://") {
            let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
            guard scheme == "ssh" || scheme == "git+ssh" else { return nil }
            guard let components = URLComponents(string: trimmed),
                  let rawHost = components.host else {
                return nil
            }
            let host = stripBrackets(rawHost)
            guard isSafeSSHToken(host) else { return nil }
            let user = components.user.flatMap { isSafeSSHToken($0) ? $0 : nil }
            if let rawUser = components.user, !rawUser.isEmpty, user == nil {
                return nil
            }
            if let port = components.port, !(1...65535).contains(port) {
                return nil
            }
            return GitSSHRemoteTarget(user: user, host: host, port: components.port)
        }

        return parseSCP(trimmed)
    }

    private static func parseSCP(_ trimmed: String) -> GitSSHRemoteTarget? {
        // Bracketed SCP syntax: `[::1]:path`, `[user@::1]:path`, `[user@host:port]:path`.
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let afterClose = trimmed.index(after: closeIdx)
            guard afterClose < trimmed.endIndex, trimmed[afterClose] == ":" else { return nil }
            let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            return parseBracketedSCPAuthority(inside)
        }

        // Standard SCP syntax: `[user@]host:path`.
        guard let colonIdx = trimmed.firstIndex(of: ":") else { return nil }
        let beforeColon = String(trimmed[..<colonIdx])
        guard !beforeColon.isEmpty, !beforeColon.contains("/") else { return nil }

        let (user, host) = splitUserAndHost(beforeColon)
        guard isSafeSSHToken(host) else { return nil }
        return GitSSHRemoteTarget(user: user, host: host, port: nil)
    }

    private static func parseBracketedSCPAuthority(_ raw: String) -> GitSSHRemoteTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let (user, hostPart) = splitUserAndHost(trimmed)

        // Bare IPv6 address contains multiple colons (e.g. `::1`, `2001:db8::1`).
        let colonCount = hostPart.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount >= 2 {
            let host = stripBrackets(hostPart)
            guard isSafeSSHToken(host) else { return nil }
            return GitSSHRemoteTarget(user: user, host: host, port: nil)
        }
        if colonCount == 1, let colonIdx = hostPart.firstIndex(of: ":") {
            let host = String(hostPart[..<colonIdx])
            let portText = String(hostPart[hostPart.index(after: colonIdx)...])
            guard isSafeSSHToken(host),
                  let port = Int(portText),
                  (1...65535).contains(port) else {
                return nil
            }
            return GitSSHRemoteTarget(user: user, host: host, port: port)
        }
        guard isSafeSSHToken(hostPart) else { return nil }
        return GitSSHRemoteTarget(user: user, host: hostPart, port: nil)
    }

    private static func splitUserAndHost(_ authority: String) -> (user: String?, host: String) {
        guard let atIdx = authority.lastIndex(of: "@") else {
            return (nil, authority)
        }
        let rawUser = String(authority[..<atIdx])
        let host = String(authority[authority.index(after: atIdx)...])
        let user = isSafeSSHToken(rawUser) ? rawUser : nil
        return (user, host)
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func isLocalPath(_ value: String) -> Bool {
        if value.hasPrefix("/")
            || value.hasPrefix("./")
            || value.hasPrefix("../")
            || value.hasPrefix("~/")
            || value.lowercased().hasPrefix("file://") {
            return true
        }
        if value.count >= 3 {
            let chars = Array(value.prefix(3))
            if chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\") {
                return true
            }
        }
        return false
    }

    private static func isSafeSSHToken(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-") else { return false }
        return !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7F
        }
    }
}

/// Subset of `ssh -G <host>` effective options needed to detect 1Password SSH agent usage and multiplexing.
struct GitSSHResolvedConfig: Equatable, Sendable {
    var identityAgent: String?
    var controlMaster: String?
    var controlPath: String?
    var controlPersist: String?

    static func parse(sshGOutput output: String) -> GitSSHResolvedConfig {
        var config = GitSSHResolvedConfig()
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let splitIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let key = line[..<splitIndex].lowercased()
            let value = line[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }

            switch key {
            case "identityagent":
                if config.identityAgent == nil {
                    config.identityAgent = value
                }
            case "controlmaster":
                if config.controlMaster == nil {
                    config.controlMaster = value.lowercased()
                }
            case "controlpath":
                if config.controlPath == nil {
                    config.controlPath = value.lowercased() == "none" ? nil : value
                }
            case "controlpersist":
                if config.controlPersist == nil {
                    config.controlPersist = value.lowercased()
                }
            default:
                break
            }
        }
        return config
    }

    /// Returns `true` when the resolved SSH configuration routes signing requests through the 1Password SSH agent.
    func usesOnePasswordAgent(environment: [String: String]) -> Bool {
        if let agent = identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
            let lower = agent.lowercased()
            if lower == "none" { return false }
            if lower.contains("1password") { return true }
            if lower == "ssh_auth_sock" || lower == "$ssh_auth_sock" {
                return (environment["SSH_AUTH_SOCK"] ?? "").lowercased().contains("1password")
            }
            return false
        }
        return (environment["SSH_AUTH_SOCK"] ?? "").lowercased().contains("1password")
    }

    /// Returns `true` when the user already has a persistent ControlMaster configuration for this host.
    var hasPersistentControlMaster: Bool {
        guard let master = controlMaster?.lowercased(),
              ["yes", "true", "auto", "ask", "autoask"].contains(master),
              let path = controlPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              path.lowercased() != "none",
              let persist = controlPersist?.lowercased(),
              !persist.isEmpty,
              persist != "no",
              persist != "false",
              persist != "0" else {
            return false
        }
        return true
    }
}

/// Coordinates OpenSSH ControlMaster connection multiplexing for Git operations routed through the 1Password SSH agent.
actor GitSSHMultiplexer {
    static let shared = GitSSHMultiplexer()

    typealias SSHConfigResolver = @Sendable (
        _ target: GitSSHRemoteTarget,
        _ sshExecutable: String,
        _ environment: [String: String]
    ) async -> GitSSHResolvedConfig?
    typealias RepoSSHCommandLookup = @Sendable (_ dir: URL) async -> String?

    static let defaultPersistDuration = "30m"
    static let sshExecutablePath = "/usr/bin/ssh"
    /// OpenSSH `%C` expands to a fixed 40-character SHA1 hash; keep full socket path safely under macOS's 104-byte `sun_path` limit.
    static let maxControlSocketPathUTF8Bytes = 96
    private static let expandedHashLength = 40
    private static let cacheTTL: TimeInterval = 60

    struct AugmentableSSHBase: Equatable, Sendable {
        let commandPrefix: String
        let probeExecutable: String
    }

    private struct CacheKey: Hashable, Sendable {
        let target: GitSSHRemoteTarget
        let sshExecutable: String
        let sshAuthSock: String
        let sshConfigMTime: TimeInterval
    }

    private struct CacheEntry: Sendable {
        let config: GitSSHResolvedConfig?
        let cachedAt: Date
    }

    private let configResolver: SSHConfigResolver
    private let repoSSHCommandLookup: RepoSSHCommandLookup
    private let controlDirectoryProvider: @Sendable () -> String?
    private let baseEnvironmentProvider: @Sendable () -> [String: String]

    private var configCache: [CacheKey: CacheEntry] = [:]

    init(
        configResolver: @escaping SSHConfigResolver = { target, sshExecutable, env in
            await GitSSHMultiplexer.runSSHConfigQuery(for: target, sshExecutable: sshExecutable, environment: env)
        },
        repoSSHCommandLookup: @escaping RepoSSHCommandLookup = { dir in
            await GitSSHMultiplexer.lookupCoreSSHCommand(in: dir)
        },
        controlDirectoryProvider: @escaping @Sendable () -> String? = {
            GitSSHMultiplexer.ensureControlDirectory()
        },
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = {
            AppEnvironment.childEnvironment
        }
    ) {
        self.configResolver = configResolver
        self.repoSSHCommandLookup = repoSSHCommandLookup
        self.controlDirectoryProvider = controlDirectoryProvider
        self.baseEnvironmentProvider = baseEnvironmentProvider
    }

    /// Returns `GIT_SSH_COMMAND` when OpenSSH connection multiplexing should be enabled for `remoteURL` in `dir`.
    func extraGitEnvironment(
        forRemoteURL remoteURL: String?,
        in dir: URL,
        existingEnvironment: [String: String] = [:]
    ) async -> [String: String] {
        guard let remoteURL, let target = GitSSHRemoteTarget.parse(from: remoteURL) else {
            return [:]
        }
        return await extraGitEnvironment(
            forTargets: [target],
            in: dir,
            existingEnvironment: existingEnvironment
        )
    }

    /// Resolves SSH remote targets for `dir` (the specified remote when `preferredRemote` is provided,
    /// or all configured SSH remotes for multi-remote operations such as `git fetch --all`) and returns
    /// `GIT_SSH_COMMAND` when 1Password SSH agent multiplexing should be enabled without overriding user ControlMaster settings.
    func extraGitEnvironment(
        forRepository dir: URL,
        preferredRemote: String? = nil,
        existingEnvironment: [String: String] = [:]
    ) async -> [String: String] {
        let remotes = await GitRemoteInspector.fetchRemotes(in: dir)
        guard !remotes.isEmpty else { return [:] }

        let candidateEndpoints: [GitRemoteEndpoint]
        if let preferredRemote {
            candidateEndpoints = remotes.filter { $0.name == preferredRemote }
        } else {
            candidateEndpoints = remotes
        }
        let targets = candidateEndpoints.compactMap { GitSSHRemoteTarget.parse(from: $0.url) }
        guard !targets.isEmpty else { return [:] }

        return await extraGitEnvironment(
            forTargets: targets,
            in: dir,
            existingEnvironment: existingEnvironment
        )
    }

    private func extraGitEnvironment(
        forTargets targets: [GitSSHRemoteTarget],
        in dir: URL,
        existingEnvironment: [String: String]
    ) async -> [String: String] {
        guard let controlDir = controlDirectoryProvider() else { return [:] }
        let effectiveEnv = baseEnvironmentProvider().merging(existingEnvironment) { _, extra in extra }
        let repoSSH = await repoSSHCommandLookup(dir)
        guard let baseSSH = Self.resolveAugmentableSSHBase(
            environment: effectiveEnv,
            repoSSHCommand: repoSSH
        ) else {
            return [:]
        }

        var anyUsesOnePassword = false
        for target in targets {
            guard let resolved = await resolveSSHConfig(
                for: target,
                sshExecutable: baseSSH.probeExecutable,
                environment: effectiveEnv
            ) else {
                continue
            }
            // Never override if any target remote in this Git command already has user-configured persistent ControlMaster.
            if resolved.hasPersistentControlMaster {
                return [:]
            }
            if resolved.usesOnePasswordAgent(environment: effectiveEnv) {
                anyUsesOnePassword = true
            }
        }

        guard anyUsesOnePassword,
              let command = Self.buildMultiplexedSSHCommand(
                  controlDirectory: controlDir,
                  baseCommandPrefix: baseSSH.commandPrefix
              ) else {
            return [:]
        }
        return ["GIT_SSH_COMMAND": command]
    }

    /// Returns `true` if a Git error message suggests a stale/broken OpenSSH ControlMaster socket
    /// where falling back to a plain non-multiplexed SSH attempt is appropriate.
    static func isControlSocketFailureMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("controlpath")
            || lower.contains("controlmaster")
            || lower.contains("controlsocket")
            || lower.contains("unix_listener")
            || lower.contains("mux_client_")
            || lower.contains("muxserver")
            || lower.contains("control socket")
            || lower.contains("too long for unix domain socket")
    }

    /// Resolves whether the effective SSH command can safely have OpenSSH ControlMaster options appended.
    static func resolveAugmentableSSHBase(
        environment: [String: String],
        repoSSHCommand: String?
    ) -> AugmentableSSHBase? {
        if let envCmd = environment["GIT_SSH_COMMAND"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envCmd.isEmpty {
            return parseAugmentableSSHCommand(envCmd)
        }
        if let repoCmd = repoSSHCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !repoCmd.isEmpty {
            return parseAugmentableSSHCommand(repoCmd)
        }
        if let envBin = environment["GIT_SSH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envBin.isEmpty {
            guard URL(fileURLWithPath: envBin).lastPathComponent == "ssh" else { return nil }
            let probe = FileManager.default.isExecutableFile(atPath: envBin) ? envBin : sshExecutablePath
            return AugmentableSSHBase(commandPrefix: shellSingleQuote(envBin), probeExecutable: probe)
        }
        return AugmentableSSHBase(
            commandPrefix: shellSingleQuote(sshExecutablePath),
            probeExecutable: sshExecutablePath
        )
    }

    private static func parseAugmentableSSHCommand(_ rawCommand: String) -> AugmentableSSHBase? {
        let forbiddenMeta = CharacterSet(charactersIn: ";|&<>`$\n\r")
        guard !rawCommand.unicodeScalars.contains(where: { forbiddenMeta.contains($0) }),
              let tokens = tokenizeShellCommand(rawCommand),
              let firstToken = tokens.first,
              URL(fileURLWithPath: firstToken).lastPathComponent == "ssh" else {
            return nil
        }

        // Reject commands that specify custom config (`-F`), control flags (`-M`/`-S`/Control*), or `--`.
        for token in tokens.dropFirst() {
            let lower = token.lowercased()
            if token == "--"
                || lower.contains("controlmaster")
                || lower.contains("controlpath")
                || lower.contains("controlpersist") {
                return nil
            }
            if token.hasPrefix("-"), !token.hasPrefix("--"), token.count >= 2 {
                // Scan short option cluster up to the first option that takes an argument.
                let booleanFlags: Set<Character> = Set("46AaCfGgKkMNnqsTtVvXxYy")
                for flag in token.dropFirst() {
                    if flag == "M" || flag == "S" || flag == "F" {
                        return nil
                    }
                    if !booleanFlags.contains(flag) {
                        break
                    }
                }
            }
        }

        let probeExec = (firstToken.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: firstToken))
            ? firstToken
            : sshExecutablePath
        let prefix = (tokens.count == 1 && rawCommand == firstToken) ? shellSingleQuote(firstToken) : rawCommand
        return AugmentableSSHBase(commandPrefix: prefix, probeExecutable: probeExec)
    }

    /// Simple POSIX-like shell tokenizer that returns `nil` on unterminated quotes or trailing escapes.
    private static func tokenizeShellCommand(_ command: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var quote: Character?
        var escaping = false

        for ch in command {
            if escaping {
                current.append(ch)
                inToken = true
                escaping = false
                continue
            }
            if let q = quote {
                if ch == "\\" && q == "\"" {
                    escaping = true
                } else if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaping = true
                inToken = true
            } else if ch == "'" || ch == "\"" {
                quote = ch
                inToken = true
            } else if ch.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
            } else {
                current.append(ch)
                inToken = true
            }
        }
        guard quote == nil, !escaping else { return nil }
        if inToken {
            tokens.append(current)
        }
        return tokens.isEmpty ? nil : tokens
    }

    /// Builds a POSIX-shell-safe `GIT_SSH_COMMAND` string using OpenSSH ControlMaster multiplexing.
    static func buildMultiplexedSSHCommand(
        controlDirectory: String,
        persistDuration: String = defaultPersistDuration,
        baseCommandPrefix: String? = nil
    ) -> String? {
        let cleanDir = controlDirectory.hasSuffix("/")
            ? String(controlDirectory.dropLast())
            : controlDirectory
        guard !cleanDir.isEmpty else { return nil }
        let expandedLength = cleanDir.utf8.count + 1 + expandedHashLength
        guard expandedLength <= maxControlSocketPathUTF8Bytes else { return nil }

        let quotedPath = shellSingleQuote("\(cleanDir)/%C")
        let prefix = baseCommandPrefix ?? shellSingleQuote(sshExecutablePath)
        return "\(prefix) -o ControlMaster=auto -o ControlPath=\(quotedPath) -o ControlPersist=\(persistDuration) -o ServerAliveInterval=60 -o ServerAliveCountMax=3"
    }

    /// Closes any DiffCode-owned persistent SSH control masters and removes sockets on app termination.
    static func cleanupControlSocketsOnTermination() {
        guard !Sandbox.isActive else { return }
        let dirPath = defaultControlDirectoryPath()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath),
              !entries.isEmpty else { return }

        final class ProcessList: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [Process] = []
            func append(_ p: Process) { lock.lock(); items.append(p); lock.unlock() }
            func terminateRunning() {
                lock.lock()
                let snapshot = items
                lock.unlock()
                for p in snapshot where p.isRunning { p.terminate() }
            }
        }

        let processes = ProcessList()
        let group = DispatchGroup()
        for entry in entries {
            let sockPath = (dirPath as NSString).appendingPathComponent(entry)
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: sshExecutablePath)
                proc.arguments = ["-S", sockPath, "-O", "exit", "dummy"]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                processes.append(proc)
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                }
                try? FileManager.default.removeItem(atPath: sockPath)
            }
        }
        if group.wait(timeout: .now() + .milliseconds(450)) == .timedOut {
            processes.terminateRunning()
        }
    }

    /// Asynchronously removes stale or unresponsive control sockets without blocking the Swift Concurrency thread pool.
    static func pruneStaleControlSockets(in directory: String? = nil) async {
        guard !Sandbox.isActive else { return }
        let dirPath = directory ?? defaultControlDirectoryPath()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                defer { continuation.resume() }
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else { return }
                for entry in entries {
                    let sockPath = (dirPath as NSString).appendingPathComponent(entry)
                    let result = runProcessSyncWithTimeout(
                        executable: sshExecutablePath,
                        arguments: ["-S", sockPath, "-O", "check", "dummy"],
                        environment: nil,
                        timeoutSeconds: 1.5,
                        captureStdout: false
                    )
                    if result == nil || result?.status != 0 {
                        try? FileManager.default.removeItem(atPath: sockPath)
                    }
                }
            }
        }
    }

    private func resolveSSHConfig(
        for target: GitSSHRemoteTarget,
        sshExecutable: String,
        environment: [String: String]
    ) async -> GitSSHResolvedConfig? {
        let now = Date()
        let key = CacheKey(
            target: target,
            sshExecutable: sshExecutable,
            sshAuthSock: environment["SSH_AUTH_SOCK"] ?? "",
            sshConfigMTime: Self.sshConfigModificationTime(environment: environment)
        )
        if let cached = configCache[key], now.timeIntervalSince(cached.cachedAt) < Self.cacheTTL {
            return cached.config
        }
        let resolved = await configResolver(target, sshExecutable, environment)
        configCache[key] = CacheEntry(config: resolved, cachedAt: now)
        if configCache.count > 64 {
            let cutoff = now.addingTimeInterval(-Self.cacheTTL)
            configCache = configCache.filter { $0.value.cachedAt > cutoff }
        }
        return resolved
    }

    private static func sshConfigModificationTime(environment: [String: String]) -> TimeInterval {
        let home = (environment["HOME"]?.isEmpty == false ? environment["HOME"]! : NSHomeDirectory())
        let configPath = (home as NSString).appendingPathComponent(".ssh/config")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: configPath),
              let date = attrs[.modificationDate] as? Date else {
            return 0
        }
        return date.timeIntervalSinceReferenceDate
    }

    private static func lookupCoreSSHCommand(in dir: URL) async -> String? {
        guard let out = try? await Git.runString(
            ["config", "--get", "core.sshCommand"],
            in: dir,
            okStatuses: [0, 1],
            environment: GitRemoteInspector.nonInteractiveGitEnv
        ) else {
            return nil
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func runSSHConfigQuery(
        for target: GitSSHRemoteTarget,
        sshExecutable: String,
        environment: [String: String]
    ) async -> GitSSHResolvedConfig? {
        let executable = FileManager.default.isExecutableFile(atPath: sshExecutable)
            ? sshExecutable
            : sshExecutablePath
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }

        var args = ["-G"]
        if let port = target.port { args += ["-p", String(port)] }
        if let user = target.user { args += ["-l", user] }
        args += ["--", target.host]

        let finalArgs = args
        let finalEnv = environment
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let result = runProcessSyncWithTimeout(
                    executable: executable,
                    arguments: finalArgs,
                    environment: finalEnv,
                    timeoutSeconds: 3.0,
                    captureStdout: true
                ), result.status == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let text = String(decoding: result.stdout, as: UTF8.self)
                continuation.resume(returning: GitSSHResolvedConfig.parse(sshGOutput: text))
            }
        }
    }

    private static func runProcessSyncWithTimeout(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: TimeInterval,
        captureStdout: Bool
    ) -> (status: Int32, stdout: Data)? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        proc.standardInput = FileHandle.nullDevice
        let stdoutPipe = captureStdout ? Pipe() : nil
        proc.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var didTimeout: Bool { lock.lock(); defer { lock.unlock() }; return value }
            func markTimedOut() { lock.lock(); value = true; lock.unlock() }
        }
        let flag = TimeoutFlag()
        let timeoutItem = DispatchWorkItem {
            if proc.isRunning {
                flag.markTimedOut()
                proc.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeoutSeconds,
            execute: timeoutItem
        )

        let data = stdoutPipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        proc.waitUntilExit()
        timeoutItem.cancel()
        if flag.didTimeout { return nil }
        return (proc.terminationStatus, data)
    }

    static func defaultControlDirectoryPath() -> String {
        "/tmp/dif-ssh-\(getuid())"
    }

    /// Atomically creates and validates a private `0700` directory owned by the current user for OpenSSH control sockets.
    static func ensureControlDirectory() -> String? {
        guard !Sandbox.isActive else { return nil }
        let path = defaultControlDirectoryPath()
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            return nil
        }
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid() else {
            return nil
        }
        if (st.st_mode & 0o777) != 0o700, chmod(path, 0o700) != 0 {
            return nil
        }
        return path
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
