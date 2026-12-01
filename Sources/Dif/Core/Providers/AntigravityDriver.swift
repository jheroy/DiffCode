import CryptoKit
import Darwin
import Foundation

// MARK: - Shared Provider Errors & Primitives

/// Errors raised by `T3ProviderDriver` and `T3ProviderSession` implementations.
enum ProviderDriverError: Error, LocalizedError, Equatable, Sendable {
    case unavailableInAppStore
    case notInstalled(T3ProviderKind, detail: String)
    case unsupportedVersion(T3ProviderKind, version: String?, minimum: String)
    case configurationInvalid(T3ProviderKind, detail: String)
    case authenticationRequired(T3ProviderKind, detail: String)
    case transportClosed(T3ProviderKind, String)
    case protocolError(T3ProviderKind, detail: String)
    case timedOut(T3ProviderKind, operation: String)
    case sessionNotStarted(T3ProviderKind)

    var errorDescription: String? {
        switch self {
        case .unavailableInAppStore:
            return "Local AI provider drivers are unavailable in the Mac App Store edition."
        case .notInstalled(let kind, let detail):
            return "\(kind.displayName) is not installed: \(detail)"
        case .unsupportedVersion(let kind, let version, let minimum):
            let found = version ?? "unknown"
            return "\(kind.displayName) version \(found) is unsupported; requires >= \(minimum)."
        case .configurationInvalid(let kind, let detail):
            return "\(kind.displayName) configuration error: \(detail)"
        case .authenticationRequired(let kind, let detail):
            return "\(kind.displayName) requires authentication: \(detail)"
        case .transportClosed(let kind, let detail):
            return "\(kind.displayName) connection closed: \(detail)"
        case .protocolError(let kind, let detail):
            return "\(kind.displayName) protocol error: \(detail)"
        case .timedOut(let kind, let operation):
            return "\(kind.displayName) timed out during \(operation)."
        case .sessionNotStarted(let kind):
            return "\(kind.displayName) session is not active."
        }
    }
}

/// Convenience helpers extending `JSONValue` (defined in `LSPModels.swift`) for provider wire protocols.
extension JSONValue {
    static func decode(from data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func encodedData() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func fromAny(_ raw: Any) -> JSONValue? {
        if raw is NSNull { return .null }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if floor(num.doubleValue) == num.doubleValue,
               num.doubleValue >= Double(Int.min),
               num.doubleValue <= Double(Int.max),
               let exact = Int(exactly: num.int64Value) {
                return .int(exact)
            }
            return .double(num.doubleValue)
        }
        if let b = raw as? Bool { return .bool(b) }
        if let i = raw as? Int { return .int(i) }
        if let d = raw as? Double { return .double(d) }
        if let s = raw as? String { return .string(s) }
        if let arr = raw as? [Any] {
            return .array(arr.compactMap { fromAny($0) })
        }
        if let dict = raw as? [String: Any] {
            var obj: [String: JSONValue] = [:]
            obj.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let val = fromAny(v) {
                    obj[k] = val
                }
            }
            return .object(obj)
        }
        return nil
    }

    var foundationValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map(\.foundationValue)
        case .object(let o): return o.mapValues(\.foundationValue)
        }
    }

    var foundationObject: [String: Any]? {
        guard case .object(let o) = self else { return nil }
        return o.mapValues(\.foundationValue)
    }

    func compactText(maxChars: Int = 4000) -> String? {
        guard !isNull else { return nil }
        if case .string(let s) = self {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.count > maxChars ? String(trimmed.prefix(maxChars)) + "…" : trimmed
        }
        return ACPTransport.formatCompactToolPayload(foundationValue, maxChars: maxChars)
    }
}

/// Semantic version tuple parser and comparator (`major.minor.patch`).
struct SemVer: Comparable, Sendable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    static func parse(_ raw: String?) -> SemVer? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"(?:v|agy_acp_server_)?(\d+)\.(\d+)\.(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              match.numberOfRanges >= 4,
              let r1 = Range(match.range(at: 1), in: trimmed),
              let r2 = Range(match.range(at: 2), in: trimmed),
              let r3 = Range(match.range(at: 3), in: trimmed),
              let maj = Int(trimmed[r1]),
              let min = Int(trimmed[r2]),
              let pat = Int(trimmed[r3]) else {
            return nil
        }
        return SemVer(maj, min, pat)
    }

    var description: String { "\(major).\(minor).\(patch)" }
}

/// Long-lived LF-delimited subprocess session for JSON-RPC / JSONL / stream-json transports.
/// Strips trailing `\r` without splitting on Unicode U+2028/U+2029 line separators.
final class InteractiveLineProcess: @unchecked Sendable {
    private let process: Process
    private let box: AgentProcessBox
    private let inPipe: Pipe
    private let outPipe: Pipe
    private let errPipe: Pipe
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stdinClosed = false
    private var stderrTailData = Data()
    private let maxStderrBytes = 64 * 1024

    let lines: AsyncStream<Data>

    var processIdentifier: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    var stderrTail: String {
        stateLock.lock()
        let data = stderrTailData
        stateLock.unlock()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var terminationStatus: Int32? {
        process.isRunning ? nil : process.terminationStatus
    }

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        killGracePeriod: TimeInterval = AgentProcessBox.defaultKillGracePeriod
    ) throws {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = workingDirectory
        proc.environment = environment

        let inP = Pipe()
        let outP = Pipe()
        let errP = Pipe()
        proc.standardInput = inP
        proc.standardOutput = outP
        proc.standardError = errP
        _ = fcntl(inP.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        var continuationRef: AsyncStream<Data>.Continuation?
        self.lines = AsyncStream<Data> { cont in
            continuationRef = cont
        }

        self.process = proc
        self.box = AgentProcessBox(killGracePeriod: killGracePeriod)
        self.inPipe = inP
        self.outPipe = outP
        self.errPipe = errP

        try proc.run()
        box.attach(proc)

        let cont = continuationRef!
        let errGroup = DispatchGroup()
        let errHandle = errP.fileHandleForReading
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { errGroup.leave() }
            let fd = errHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    self?.appendStderr(Data(buf[0..<n]))
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        let outHandle = outP.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fd = outHandle.fileDescriptor
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    while let nlIndex = buffer.firstIndex(of: 0x0A) {
                        var line = buffer[buffer.startIndex..<nlIndex]
                        buffer.removeSubrange(buffer.startIndex...nlIndex)
                        if line.last == 0x0D {
                            line = line.dropLast()
                        }
                        if !line.isEmpty {
                            cont.yield(Data(line))
                        }
                    }
                } else if n == 0 {
                    if !buffer.isEmpty {
                        var tail = buffer
                        if tail.last == 0x0D { tail = tail.dropLast() }
                        if !tail.isEmpty {
                            cont.yield(Data(tail))
                        }
                    }
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            self?.process.waitUntilExit()
            self?.box.detach()
            errGroup.wait()
            cont.finish()
        }
    }

    private func appendStderr(_ chunk: Data) {
        stateLock.lock()
        stderrTailData.append(chunk)
        if stderrTailData.count > maxStderrBytes {
            stderrTailData.removeFirst(stderrTailData.count - maxStderrBytes)
        }
        stateLock.unlock()
    }

    func sendLine(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !stdinClosed else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }
        var payload = data
        payload.append(0x0A)
        let fd = inPipe.fileHandleForWriting.fileDescriptor
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }
        let ok = payload.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if written == -1 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        if !ok {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func sendJSON(_ value: JSONValue) throws {
        let data = try value.encodedData()
        try sendLine(data)
    }

    func closeStdin() {
        writeLock.lock()
        if !stdinClosed {
            stdinClosed = true
            try? inPipe.fileHandleForWriting.close()
        }
        writeLock.unlock()
    }

    func signalInterrupt() {
        let pid = process.processIdentifier
        if pid > 0, process.isRunning {
            Darwin.kill(pid, SIGINT)
        }
    }

    func terminate() {
        closeStdin()
        box.cancel()
    }
}

/// One-shot continuation wrapper allowing ACP `steer` to resume as soon as `session/prompt` hits stdin
/// without waiting for the full response turn to complete.
final class ACPDispatchOnceSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func succeed() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    func fail(_ error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

/// Multiplexed JSON-RPC 2.0 actor over `InteractiveLineProcess` supporting concurrent requests,
/// incoming notifications, and incoming server-initiated requests.
actor JSONRPCConnection {
    typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue?) async -> Void
    typealias ServerRequestHandler = @Sendable (_ id: JSONValue, _ method: String, _ params: JSONValue?) async -> JSONValue?

    private let provider: T3ProviderKind
    private let process: InteractiveLineProcess
    private var nextID: Int = 1
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var isClosed = false
    private var onNotification: NotificationHandler?
    private var onServerRequest: ServerRequestHandler?
    private var onDisconnect: (@Sendable (String) -> Void)?

    init(
        provider: T3ProviderKind,
        process: InteractiveLineProcess,
        onNotification: NotificationHandler? = nil,
        onServerRequest: ServerRequestHandler? = nil,
        onDisconnect: (@Sendable (String) -> Void)? = nil
    ) {
        self.provider = provider
        self.process = process
        self.onNotification = onNotification
        self.onServerRequest = onServerRequest
        self.onDisconnect = onDisconnect
    }

    private func ensureReaderStarted() {
        guard readerTask == nil, !isClosed else { return }
        let lines = process.lines
        readerTask = Task { [weak self] in
            await self?.readLoop(stream: lines)
        }
    }

    func setHandlers(
        onNotification: NotificationHandler?,
        onServerRequest: ServerRequestHandler?,
        onDisconnect: (@Sendable (String) -> Void)? = nil
    ) {
        self.onNotification = onNotification
        self.onServerRequest = onServerRequest
        self.onDisconnect = onDisconnect
        ensureReaderStarted()
    }

    func request(
        method: String,
        params: JSONValue?,
        timeout: TimeInterval? = nil,
        onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> JSONValue {
        guard !isClosed else {
            throw ProviderDriverError.transportClosed(provider, "Connection is closed")
        }
        ensureReaderStarted()
        let id = nextID
        nextID += 1
        let key = String(id)

        var frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .int(id),
            "method": .string(method),
        ]
        if let params {
            frame["params"] = params
        }

        let payload = JSONValue.object(frame)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                pending[key] = cont
                do {
                    try process.sendJSON(payload)
                    onDispatched?()
                } catch {
                    pending.removeValue(forKey: key)
                    cont.resume(throwing: ProviderDriverError.transportClosed(provider, error.localizedDescription))
                    return
                }
                if let timeout, timeout > 0 {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        await self?.failPending(key: key, error: ProviderDriverError.timedOut(self?.provider ?? .agy, operation: method))
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(key: key, error: CancellationError())
            }
        }
    }

    func notify(method: String, params: JSONValue? = nil) throws {
        guard !isClosed else {
            throw ProviderDriverError.transportClosed(provider, "Connection is closed")
        }
        ensureReaderStarted()
        var frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "method": .string(method),
        ]
        if let params {
            frame["params"] = params
        }
        try process.sendJSON(.object(frame))
    }

    func sendRaw(_ value: JSONValue) throws {
        try process.sendJSON(value)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        process.terminate()
        let err = ProviderDriverError.transportClosed(provider, "Session closed")
        let remaining = pending
        pending.removeAll()
        for (_, cont) in remaining {
            cont.resume(throwing: err)
        }
    }

    private func failPending(key: String, error: Error) {
        if let cont = pending.removeValue(forKey: key) {
            cont.resume(throwing: error)
        }
    }

    private func readLoop(stream: AsyncStream<Data>) async {
        for await lineData in stream {
            if Task.isCancelled || isClosed { break }
            guard let frame = try? JSONValue.decode(from: lineData),
                  case .object(let dict) = frame else {
                continue
            }
            await handleIncomingFrame(dict)
        }
        if !isClosed {
            isClosed = true
            let tail = process.stderrTail
            let detail = tail.isEmpty ? "Process exited" : tail
            let err = ProviderDriverError.transportClosed(provider, detail)
            let remaining = pending
            pending.removeAll()
            for (_, cont) in remaining {
                cont.resume(throwing: err)
            }
            onDisconnect?(detail)
        }
    }

    private func handleIncomingFrame(_ dict: [String: JSONValue]) async {
        let hasMethod = dict["method"]?.stringValue != nil
        let idVal = dict["id"]

        if let idVal, !idVal.isNull, let method = dict["method"]?.stringValue {
            // Server-initiated request: handle asynchronously so readLoop stays unblocked!
            let params = dict["params"]
            let handler = onServerRequest
            Task { [weak self] in
                guard let self else { return }
                let replyResult = await handler?(idVal, method, params)
                let response: JSONValue
                if let replyResult {
                    if replyResult["jsonrpc"] != nil || replyResult["result"] != nil || replyResult["error"] != nil {
                        response = replyResult
                    } else {
                        response = .object([
                            "jsonrpc": .string("2.0"),
                            "id": idVal,
                            "result": replyResult,
                        ])
                    }
                } else {
                    response = .object([
                        "jsonrpc": .string("2.0"),
                        "id": idVal,
                        "error": .object([
                            "code": .int(-32601),
                            "message": .string("Unsupported server request: \(method)"),
                        ]),
                    ])
                }
                try? await self.sendRaw(response)
            }
            return
        }

        if let idVal, !idVal.isNull, !hasMethod {
            let key: String?
            switch idVal {
            case .int(let i): key = String(i)
            case .string(let s): key = s
            case .double(let d): key = String(Int(d))
            default: key = nil
            }
            if let key, let cont = pending.removeValue(forKey: key) {
                if let errObj = dict["error"] {
                    let msg = errObj["message"]?.stringValue ?? "JSON-RPC error"
                    let code = errObj["code"]?.intValue ?? -1
                    cont.resume(throwing: ProviderDriverError.protocolError(provider, detail: "[\(code)] \(msg)"))
                } else {
                    cont.resume(returning: dict["result"] ?? .null)
                }
            }
            return
        }

        if let method = dict["method"]?.stringValue {
            await onNotification?(method, dict["params"])
        }
    }
}

// MARK: - Antigravity Driver

/// Pure-Swift driver for Google Antigravity (`agy acp`), enforcing `>= 1.5.1`,
/// non-spawning cached version probes, isolated `GEMINI_HOME` profiles, ambient env stripping,
/// and interactive `BROWSER` suppression / `--login` helpers.
final class AntigravityDriver: T3ProviderDriver, @unchecked Sendable {
    static let minimumSupportedVersion = SemVer(1, 5, 1)
    static let promptSteeringVersion = SemVer(1, 5, 0)
    static let defaultModelSentinel = "antigravity-default"
    static let authBrowserMarker = "__DIF_ANTIGRAVITY_AUTH_URL__"

    static let strippedEnvironmentKeys: Set<String> = [
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GOOGLE_CLOUD_PROJECT",
        "GOOGLE_CLOUD_LOCATION",
        "GOOGLE_CLOUD_QUOTA_PROJECT",
        "GOOGLE_GENAI_USE_VERTEXAI",
        "GCLOUD_PROJECT",
        "CLOUDSDK_CORE_PROJECT",
        "AGY_ACP_CCPA_PROJECT",
        "AGY_ACP_ENABLE_OAUTH",
        "GEMINI_HOME",
        "AGY_ACP_FORCE_FILE_STORAGE",
        "AGY_CLI_DISABLE_AUTO_UPDATE",
        "BROWSER",
        "PYTHONUNBUFFERED",
        "ELECTRON_RUN_AS_NODE",
        "CHROME_CRASHPAD_PIPE_NAME",
    ]

    struct CachedVersionEntry: Codable, Equatable, Sendable {
        var executablePath: String
        var fileSize: UInt64
        var modifiedAtEpoch: TimeInterval
        var version: String
        var checkedAt: Date
    }

    static let codeRedirectURI = "https://antigravity.google/oauth-callback"

    struct ParsedAuthorizationURL: Sendable, Equatable {
        var url: URL
        var redirectURI: String
        var state: String
    }

    struct InteractiveLoginResult: Sendable, Equatable {
        var authorizationURL: String?
        var succeeded: Bool
        var errorMessage: String? = nil
    }

    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp

    private let baseSupportDirectoryOverride: URL?
    private let userHomeOverride: String?
    private let searchPathsOverride: [String]?
    private let versionCacheURLOverride: URL?
    private let versionQueryOverride: (@Sendable (String) async -> String?)?
    private let cacheLock = NSLock()
    private var memoryVersionCache: [String: CachedVersionEntry] = [:]
    private var cachedModelsByInstance: [String: [ProviderModelDescriptor]] = [:]
    private var cachedSlashCommandsByScope: [String: [ProviderSlashCommandDescriptor]] = [:]
    private var cachedRuntimeSlashCommandsByScope: [String: [ProviderSlashCommandDescriptor]] = [:]

    init(
        baseSupportDirectory: URL? = nil,
        userHome: String? = nil,
        searchPaths: [String]? = nil,
        versionCacheURL: URL? = nil,
        versionQuery: (@Sendable (String) async -> String?)? = nil
    ) {
        self.baseSupportDirectoryOverride = baseSupportDirectory
        self.userHomeOverride = userHome
        self.searchPathsOverride = searchPaths
        self.versionCacheURLOverride = versionCacheURL
        self.versionQueryOverride = versionQuery
    }

    // MARK: Storage & Isolated GEMINI_HOME Layout

    static func defaultSupportDirectory() -> URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport.appendingPathComponent("DiffCode", isDirectory: true)
    }

    private var supportDirectory: URL {
        baseSupportDirectoryOverride ?? Self.defaultSupportDirectory()
    }

    private var userHome: String {
        userHomeOverride ?? Sandbox.realHome
    }

    private var versionCacheFileURL: URL {
        versionCacheURLOverride ?? supportDirectory
            .appendingPathComponent("providers", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("version-cache.json", isDirectory: false)
    }

    /// Computes SHA-256 hex key of `instanceID` so case-only IDs stay isolated on APFS.
    static func instanceDirectoryKey(for instanceID: String) -> String {
        let digest = SHA256.hash(data: Data(instanceID.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the isolated `GEMINI_HOME` directory for `config`.
    func profileDirectory(for config: ProviderInstanceConfig) -> URL {
        if let custom = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath, homeDirectory: userHome) {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return supportDirectory
            .appendingPathComponent("providers", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent(Self.instanceDirectoryKey(for: config.id), isDirectory: true)
    }

    /// Prepares the isolated `GEMINI_HOME`, writes `antigravity-acp/settings.json`,
    /// and symlinks global `~/.gemini` rules and skill directories when present.
    @discardableResult
    func prepareProfile(for config: ProviderInstanceConfig) throws -> URL {
        let fm = FileManager.default
        let profileDir = profileDirectory(for: config)
        let acpDir = profileDir.appendingPathComponent("antigravity-acp", isDirectory: true)
        let tmpDir = acpDir.appendingPathComponent("tmp", isDirectory: true)

        for dir in [profileDir, acpDir, tmpDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        try writeProfileSettings(config: config, acpDir: acpDir)
        linkUserGeminiResources(profileDir: profileDir, realHome: userHome)
        return profileDir
    }

    private func writeProfileSettings(config: ProviderInstanceConfig, acpDir: URL) throws {
        let authType: String
        switch config.authMethod {
        case .oauthPersonal, .cliLogin, .none:
            authType = "oauth-personal"
        case .oauthBusiness:
            authType = "oauth-business"
        case .geminiApiKey, .apiKey:
            authType = "gemini-api-key"
        case .agentPlatform:
            authType = "agent-platform"
        }

        var settingsObj: [String: Any] = [
            "auth": ["type": authType],
        ]
        let gcpProject = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
            ?? ProviderInstanceConfig.nonEmpty(config.gcpProject)
            ?? ""
        let gcpLocation = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
            ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation)
            ?? ""
        if !gcpProject.isEmpty || !gcpLocation.isEmpty {
            var gcp: [String: String] = [:]
            if !gcpProject.isEmpty { gcp["project"] = gcpProject }
            if !gcpLocation.isEmpty { gcp["location"] = gcpLocation }
            settingsObj["gcp"] = gcp
        }

        var data = try JSONSerialization.data(withJSONObject: settingsObj, options: [.sortedKeys])
        data.append(0x0A)
        try data.write(to: acpDir.appendingPathComponent("settings.json"), options: .atomic)
    }

    private func linkUserGeminiResources(profileDir: URL, realHome: String) {
        let fm = FileManager.default
        let userGemini = URL(fileURLWithPath: realHome, isDirectory: true).appendingPathComponent(".gemini", isDirectory: true)

        let items: [(relativePath: [String], isDirectory: Bool)] = [
            (["AGENTS.md"], false),
            (["GEMINI.md"], false),
            (["config", "skills.json"], false),
            (["config", "skills"], true),
            (["antigravity", "global_workflows"], true),
            (["antigravity", "skills"], true),
            (["antigravity-cli", "skills"], true),
            (["skills"], true),
        ]

        for item in items {
            let linkURL = item.relativePath.reduce(profileDir) { $0.appendingPathComponent($1) }
            let targetURL = item.relativePath.reduce(userGemini) { $0.appendingPathComponent($1) }

            var targetIsDir: ObjCBool = false
            let targetExists = fm.fileExists(atPath: targetURL.path, isDirectory: &targetIsDir)
            if !targetExists {
                if let _ = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
                    try? fm.removeItem(at: linkURL)
                }
                continue
            }

            if let existingDest = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
                let resolvedExisting = existingDest.hasPrefix("/")
                    ? URL(fileURLWithPath: existingDest).standardizedFileURL.path
                    : linkURL.deletingLastPathComponent().appendingPathComponent(existingDest).standardizedFileURL.path
                if resolvedExisting == targetURL.standardizedFileURL.path {
                    continue
                }
                try? fm.removeItem(at: linkURL)
            } else if fm.fileExists(atPath: linkURL.path) {
                // Remove empty placeholder directory created by agy; preserve non-empty dirs.
                if let contents = try? fm.contentsOfDirectory(atPath: linkURL.path), contents.isEmpty {
                    try? fm.removeItem(at: linkURL)
                } else {
                    continue
                }
            }

            try? fm.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: targetURL.path)
        }
    }

    // MARK: Environment Sanitization & Auth Overrides

    /// Strips ambient Google/Gemini/Antigravity variables and applies instance auth overrides.
    static func sanitizedEnvironment(
        baseEnvironment: [String: String],
        config: ProviderInstanceConfig,
        profileDirectory: URL,
        browserCommand: String? = nil,
        includeSSHConnectionForPersonalOAuth: Bool = true
    ) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in baseEnvironment {
            if !strippedEnvironmentKeys.contains(key.uppercased()) {
                env[key] = value
            }
        }

        // Apply explicit non-secret overrides first (excluding keys we strictly manage or credential keys below).
        for (key, value) in config.environmentOverrides {
            if !strippedEnvironmentKeys.contains(key.uppercased()) {
                env[key] = value
            }
        }

        switch config.authMethod {
        case .oauthPersonal, .cliLogin:
            if includeSSHConnectionForPersonalOAuth {
                env["SSH_CONNECTION"] = baseEnvironment["SSH_CONNECTION"] ?? "127.0.0.1 0 127.0.0.1 0"
            }
        case .oauthBusiness:
            if let project = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject) {
                env["GOOGLE_CLOUD_PROJECT"] = project
                env["VERTEXAI_PROJECT"] = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["VERTEXAI_PROJECT"]) ?? project
            }
            if let location = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation) {
                env["GOOGLE_CLOUD_LOCATION"] = location
                env["VERTEXAI_LOCATION"] = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["VERTEXAI_LOCATION"]) ?? location
            }
        case .geminiApiKey, .apiKey:
            if let apiKey = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey) {
                env["GEMINI_API_KEY"] = apiKey
            }
        case .agentPlatform:
            if let apiKey = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_API_KEY"]) {
                env["GOOGLE_API_KEY"] = apiKey
            }
            if let geminiKey = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey) {
                env["GEMINI_API_KEY"] = geminiKey
            }
            if let project = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject) {
                env["GOOGLE_CLOUD_PROJECT"] = project
                env["VERTEXAI_PROJECT"] = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["VERTEXAI_PROJECT"]) ?? project
            }
            if let location = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation) {
                env["GOOGLE_CLOUD_LOCATION"] = location
                env["VERTEXAI_LOCATION"] = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["VERTEXAI_LOCATION"]) ?? location
            }
        case .none:
            break
        }

        env["GEMINI_HOME"] = profileDirectory.path
        env["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["PYTHONUNBUFFERED"] = "1"
        if let browserCommand, !browserCommand.isEmpty {
            env["BROWSER"] = browserCommand
        }
        return env
    }

    /// Creates a `/bin/sh` `BROWSER` wrapper script at a colon-free path capturing auth URLs
    /// instead of launching Safari.
    func makeBrowserWrapperScript(in directory: URL, captureFile: URL) throws -> URL {
        let scriptURL = directory.appendingPathComponent("dif-agy-browser.sh", isDirectory: false)
        guard !scriptURL.path.contains(":"), !captureFile.path.contains(":") else {
            throw ProviderDriverError.configurationInvalid(
                .agy,
                detail: "Browser wrapper path cannot contain ':' because Python splits BROWSER on ':'."
            )
        }
        let escapedCapture = captureFile.path.replacingOccurrences(of: "'", with: "'\"'\"'")
        let script = """
        #!/bin/sh
        if [ -n "$1" ]; then
          printf '%s\\n' "$1" >> '\(escapedCapture)'
          printf '%s%s\\n' '\(Self.authBrowserMarker)' "$1" >&2
        fi
        exit 0
        """
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    // MARK: Binary & Non-Spawning Version Probe

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath, homeDirectory: userHome) {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        if let resolved = LocalAgentEnvironment.resolve(executable: "agy", searchPaths: searchPathsOverride) {
            return resolved
        }
        return LocalAgentEnvironment.resolve(executable: "antigravity", searchPaths: searchPathsOverride)
    }

    private func fileIdentity(at path: String) -> (size: UInt64, modifiedAt: TimeInterval)? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    private func loadVersionCache() -> [String: CachedVersionEntry] {
        cacheLock.lock()
        let mem = memoryVersionCache
        cacheLock.unlock()
        if !mem.isEmpty { return mem }
        guard let data = try? Data(contentsOf: versionCacheFileURL),
              let decoded = try? JSONDecoder().decode([String: CachedVersionEntry].self, from: data) else {
            return [:]
        }
        cacheLock.lock()
        memoryVersionCache = decoded
        cacheLock.unlock()
        return decoded
    }

    private func saveVersionCacheEntry(_ entry: CachedVersionEntry) {
        var current = loadVersionCache()
        current[entry.executablePath] = entry
        cacheLock.lock()
        memoryVersionCache = current
        cacheLock.unlock()
        try? FileManager.default.createDirectory(at: versionCacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(current) {
            try? data.write(to: versionCacheFileURL, options: .atomic)
        }
    }

    /// Reads managed `.install-complete.json` / `active.json` metadata beside a managed binary without spawning.
    private func readManagedVersionMetadata(for executablePath: String) -> String? {
        let fm = FileManager.default
        let exeURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let installComplete = exeURL.deletingLastPathComponent().appendingPathComponent(".install-complete.json")
        if let data = try? Data(contentsOf: installComplete),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = obj["version"] as? String,
           !version.isEmpty {
            return version
        }
        // Also check `../../active.json` + `versions/<releaseId>/.install-complete.json`
        let parent2 = exeURL.deletingLastPathComponent().deletingLastPathComponent()
        let activeFile = parent2.appendingPathComponent("active.json")
        if let activeData = try? Data(contentsOf: activeFile),
           let activeObj = try? JSONSerialization.jsonObject(with: activeData) as? [String: Any],
           let releaseID = activeObj["releaseId"] as? String {
            let record = parent2.appendingPathComponent("versions/\(releaseID)/.install-complete.json")
            if let data = try? Data(contentsOf: record),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let version = obj["version"] as? String,
               !version.isEmpty {
                return version
            }
        }
        _ = fm
        return nil
    }

    /// Probes version using cached binary metadata (`mtime` + `size`) or managed version file first,
    /// spawning `--version` at most once per unique binary metadata tuple.
    func resolveVersion(executablePath: String, allowSpawnIfUncached: Bool = true) async -> String? {
        if let managed = readManagedVersionMetadata(for: executablePath) {
            return managed
        }
        let identity = fileIdentity(at: executablePath)
        let cache = loadVersionCache()
        if let cached = cache[executablePath],
           let identity,
           cached.fileSize == identity.size,
           abs(cached.modifiedAtEpoch - identity.modifiedAt) < 0.001 {
            return cached.version
        }
        guard allowSpawnIfUncached else { return nil }

        let queried: String?
        if let versionQueryOverride {
            queried = await versionQueryOverride(executablePath)
        } else {
            queried = await queryBinaryVersionOnce(executablePath: executablePath)
        }
        if let queried, let semver = SemVer.parse(queried), let identity {
            saveVersionCacheEntry(CachedVersionEntry(
                executablePath: executablePath,
                fileSize: identity.size,
                modifiedAtEpoch: identity.modifiedAt,
                version: semver.description,
                checkedAt: Date()
            ))
            return semver.description
        }
        return queried
    }

    private func queryBinaryVersionOnce(executablePath: String) async -> String? {
        let env = LocalAgentEnvironment.environment()
        guard let output = try? await AgentSubprocess.runOneShot(
            provider: .agy,
            executable: executablePath,
            arguments: ["--version"],
            environment: env,
            workingDirectory: FileManager.default.temporaryDirectory,
            timeout: 15
        ) else {
            return nil
        }
        let text = String(decoding: output.stdout + output.stderr, as: UTF8.self)
        return SemVer.parse(text)?.description
    }

    static func validateVersion(_ rawVersion: String?) throws {
        guard let rawVersion, let parsed = SemVer.parse(rawVersion) else {
            return
        }
        guard parsed >= minimumSupportedVersion else {
            throw ProviderDriverError.unsupportedVersion(
                .agy,
                version: parsed.description,
                minimum: minimumSupportedVersion.description
            )
        }
    }

    // MARK: T3ProviderDriver

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .agy,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }

        guard let exe = resolveExecutablePath(config: config) else {
            return ProviderHealthStatus(
                provider: .agy,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "Antigravity CLI (agy) was not found in PATH."
            )
        }

        // Health probe checks cached/managed version metadata first and only runs `--version` if uncached.
        let version = await resolveVersion(executablePath: exe, allowSpawnIfUncached: true)
        if let version, let parsed = SemVer.parse(version), parsed < Self.minimumSupportedVersion {
            return ProviderHealthStatus(
                provider: .agy,
                instanceID: config.id,
                isInstalled: true,
                isAuthenticated: false,
                version: version,
                executablePath: exe,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "Antigravity \(version) is older than required \(Self.minimumSupportedVersion.description)."
            )
        }

        let authIssue = validateAuthConfig(config)
        let isAuthReady: Bool
        if let authIssue {
            isAuthReady = false
            return ProviderHealthStatus(
                provider: .agy,
                instanceID: config.id,
                isInstalled: true,
                isAuthenticated: isAuthReady,
                version: version,
                executablePath: exe,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: authIssue
            )
        } else {
            isAuthReady = checkAuthTokenOrKeyPresent(config: config)
        }

        return ProviderHealthStatus(
            provider: .agy,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: isAuthReady,
            version: version,
            executablePath: exe,
            transportKind: .acp,
            activeAuthMethod: config.authMethod,
            detail: isAuthReady ? nil : "Sign in to Antigravity in Provider Settings."
        )
    }

    private func validateAuthConfig(_ config: ProviderInstanceConfig) -> String? {
        switch config.authMethod {
        case .oauthPersonal, .cliLogin, .none:
            return nil
        case .oauthBusiness:
            let proj = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject)
                ?? ""
            let loc = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation)
                ?? ""
            return (!proj.isEmpty && !loc.isEmpty) ? nil : "Gemini Enterprise requires GOOGLE_CLOUD_PROJECT and GOOGLE_CLOUD_LOCATION."
        case .geminiApiKey, .apiKey:
            let key = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey)
                ?? ""
            return !key.isEmpty ? nil : "Enter a GEMINI_API_KEY in provider settings."
        case .agentPlatform:
            let key = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey)
                ?? ""
            let proj = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject)
                ?? ""
            let loc = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation)
                ?? ""
            return (!key.isEmpty || (!proj.isEmpty && !loc.isEmpty))
                ? nil
                : "Agent Platform requires GOOGLE_API_KEY / GEMINI_API_KEY or GOOGLE_CLOUD_PROJECT + GOOGLE_CLOUD_LOCATION."
        }
    }

    func checkAuthTokenOrKeyPresent(config: ProviderInstanceConfig) -> Bool {
        switch config.authMethod {
        case .geminiApiKey, .apiKey:
            return (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey)) != nil
        case .agentPlatform:
            let hasKey = (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GEMINI_API_KEY"])
                ?? ProviderInstanceConfig.nonEmpty(config.apiKey)) != nil
            let hasProj = (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject)) != nil
            let hasLoc = (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation)) != nil
            return hasKey || (hasProj && hasLoc)
        case .oauthBusiness:
            let hasProj = (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_PROJECT"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpProject)) != nil
            let hasLoc = (ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_CLOUD_LOCATION"])
                ?? ProviderInstanceConfig.nonEmpty(config.gcpLocation)) != nil
            guard hasProj && hasLoc else { return false }
            if ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_APPLICATION_CREDENTIALS"]) != nil {
                return true
            }
            let profile = profileDirectory(for: config)
            let tokenFile = profile.appendingPathComponent("antigravity-acp/acp_token.json")
            if FileManager.default.fileExists(atPath: tokenFile.path) {
                return true
            }
            let jetskiFile = profile.appendingPathComponent("antigravity-acp/jetski_state.pbtxt")
            if FileManager.default.fileExists(atPath: jetskiFile.path) {
                return true
            }
            if ProviderInstanceConfig.nonEmpty(config.isolatedHomePath) == nil {
                let globalCreds = URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/oauth_creds.json")
                return FileManager.default.fileExists(atPath: globalCreds.path)
            }
            return false
        case .oauthPersonal, .cliLogin, .none:
            let fm = FileManager.default
            let profile = profileDirectory(for: config)
            let profileMarkers = [
                "antigravity-acp/antigravity-oauth-token",
                "antigravity-acp/acp_token.json",
                "antigravity-acp/jetski_state.pbtxt",
                "antigravity-acp/installation_id",
                "antigravity/antigravity_state.pbtxt",
                "google_accounts.json",
                "oauth_creds.json",
            ]
            if profileMarkers.contains(where: { fm.fileExists(atPath: profile.appendingPathComponent($0).path) }) {
                return true
            }
            let conversationDirs = [
                profile.appendingPathComponent("antigravity-acp/conversations"),
                profile.appendingPathComponent("antigravity/conversations"),
            ]
            for dir in conversationDirs {
                if let entries = try? fm.contentsOfDirectory(atPath: dir.path), !entries.isEmpty {
                    return true
                }
            }
            // Fall back to user-level Antigravity / Gemini sign-in files when no isolated profile home is set.
            if ProviderInstanceConfig.nonEmpty(config.isolatedHomePath) == nil {
                let homeMarkers = [
                    URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/oauth_creds.json"),
                    URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/google_accounts.json"),
                    URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/antigravity/antigravity_state.pbtxt"),
                    URL(fileURLWithPath: userHome).appendingPathComponent("Library/Application Support/Antigravity/app_storage.json"),
                ]
                if homeMarkers.contains(where: { fm.fileExists(atPath: $0.path) }) {
                    return true
                }
            }
            return false
        }
    }

    /// Parses and validates the Google OAuth URL emitted by `agy acp --login`.
    static func parseAuthorizationURL(_ raw: String) -> ParsedAuthorizationURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "accounts.google.com",
              components.port == nil,
              components.path == "/o/oauth2/auth",
              let url = components.url else {
            return nil
        }
        let items = components.queryItems ?? []
        let responseTypes = items.filter { $0.name == "response_type" }.compactMap(\.value)
        let states = items.filter { $0.name == "state" }.compactMap(\.value)
        let redirects = items.filter { $0.name == "redirect_uri" }.compactMap(\.value)
        guard responseTypes == ["code"],
              redirects == [Self.codeRedirectURI],
              states.count == 1,
              let state = states.first,
              !state.isEmpty,
              state.count <= 512,
              state.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        return ParsedAuthorizationURL(url: url, redirectURI: Self.codeRedirectURI, state: state)
    }

    /// Extracts an OAuth authorization code from either a raw code string or the full Antigravity callback URL.
    static func extractAuthorizationCode(
        from input: String,
        pending: ParsedAuthorizationURL? = nil
    ) throws -> String {
        let invalidMessage = L(
            "Paste the code from the Antigravity page, or that page's full URL.",
            "请粘贴 Antigravity 页面上的授权码，或该页面的完整 URL。"
        )
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
        }

        if trimmed.contains("://") {
            guard trimmed.count <= 16_384,
                  trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  (scheme == "https" || scheme == "http"),
                  let host = components.host?.lowercased(),
                  !host.isEmpty else {
                throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
            }
            let portPart = components.port.map { ":\($0)" } ?? ""
            let callbackBase = "\(scheme)://\(host)\(portPart)\(components.path)"
            let expectedBase = pending?.redirectURI ?? Self.codeRedirectURI
            guard callbackBase == expectedBase else {
                throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
            }

            let items = components.queryItems ?? []
            if let errorVal = items.first(where: { $0.name == "error" })?.value,
               !errorVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ProviderDriverError.configurationInvalid(.agy, detail: errorVal)
            }
            if let pending {
                let states = items.filter { $0.name == "state" }.compactMap(\.value)
                guard states == [pending.state] else {
                    throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
                }
            }
            let codes = items.filter { $0.name == "code" }.compactMap(\.value)
            guard codes.count == 1,
                  let code = codes.first,
                  Self.isValidRawAuthorizationCode(code) else {
                throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
            }
            return code
        }

        guard Self.isValidRawAuthorizationCode(trimmed) else {
            throw ProviderDriverError.configurationInvalid(.agy, detail: invalidMessage)
        }
        return trimmed
    }

    private static func isValidRawAuthorizationCode(_ code: String) -> Bool {
        guard !code.isEmpty, code.count <= 2048 else { return false }
        return code.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x5F,        // _
                 0x2E,        // .
                 0x2F,        // /
                 0x7E,        // ~
                 0x2D,        // -
                 0x3D:        // =
                return true
            default:
                return false
            }
        }
    }

    private static func extractGoogleAuthURL(fromLine line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "https://accounts.google.com/") else { return nil }
        let suffix = trimmed[range.lowerBound...]
        let token = suffix.prefix(while: { !$0.isWhitespace })
        return token.isEmpty ? nil : String(token)
    }

    /// Runs `agy acp --login` for `oauthPersonal` with `SSH_CONNECTION`, `AGY_ACP_FORCE_FILE_STORAGE=1`,
    /// and a colon-free `/bin/sh` `BROWSER` script capturing the authorization URL.
    func runInteractiveLogin(
        config: ProviderInstanceConfig,
        onAuthorizationURL: @escaping @Sendable (String) -> Void,
        provideAuthCode: @escaping @Sendable () async -> String?
    ) async throws -> InteractiveLoginResult {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.agy, detail: "agy not found")
        }
        let profile = try prepareProfile(for: config)
        let tmpWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-agy-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpWork) }

        let captureFile = tmpWork.appendingPathComponent("auth-url.txt")
        let browserScript = try makeBrowserWrapperScript(in: tmpWork, captureFile: captureFile)
        var env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: "\(browserScript.path) %s",
            includeSSHConnectionForPersonalOAuth: true
        )
        env.removeValue(forKey: "DISPLAY")
        env.removeValue(forKey: "WAYLAND_DISPLAY")

        let args = [
            "acp",
            "--gemini-dir", profile.path,
            "--app-data-dir", "antigravity-acp",
            "--login",
        ]
        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: tmpWork
        )

        final class LoginCodeTaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<Void, Never>?
            func set(_ newTask: Task<Void, Never>) {
                lock.lock()
                task = newTask
                lock.unlock()
            }
            func cancel() {
                lock.lock()
                let current = task
                lock.unlock()
                current?.cancel()
            }
            func wait() async {
                lock.lock()
                let current = task
                lock.unlock()
                await current?.value
            }
        }

        let codeTaskBox = LoginCodeTaskBox()
        var capturedURL: String?
        var stdoutErrors: [String] = []
        await withTaskCancellationHandler {
            for await lineData in proc.lines {
                let text = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if capturedURL == nil, let urlText = Self.extractGoogleAuthURL(fromLine: text) {
                    capturedURL = urlText
                    onAuthorizationURL(urlText)
                    let pending = Self.parseAuthorizationURL(urlText)
                    let task = Task {
                        if let rawCode = await provideAuthCode(),
                           let code = try? Self.extractAuthorizationCode(from: rawCode, pending: pending),
                           !code.isEmpty {
                            try? proc.sendLine(Data(code.utf8))
                            proc.closeStdin()
                        } else {
                            proc.terminate()
                        }
                    }
                    codeTaskBox.set(task)
                } else if !text.isEmpty,
                          !text.hasPrefix("Open this link"),
                          !text.hasPrefix("Please enter") {
                    stdoutErrors.append(text)
                    if stdoutErrors.count > 8 {
                        stdoutErrors.removeFirst()
                    }
                }
            }
            await codeTaskBox.wait()
        } onCancel: {
            codeTaskBox.cancel()
            proc.terminate()
        }

        if capturedURL == nil,
           let fileText = try? String(contentsOf: captureFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fileText.isEmpty {
            capturedURL = fileText
            onAuthorizationURL(fileText)
        }

        let succeeded = (proc.terminationStatus ?? 1) == 0
        var errorMessage: String?
        if !succeeded && !Task.isCancelled {
            let stderrText = proc.stderrTail
            if !stderrText.isEmpty {
                errorMessage = stderrText
            } else if !stdoutErrors.isEmpty {
                errorMessage = stdoutErrors.joined(separator: "\n")
            }
        }
        return InteractiveLoginResult(
            authorizationURL: capturedURL,
            succeeded: succeeded,
            errorMessage: errorMessage
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.agy, detail: "agy not found")
        }
        if let cachedVersion = await resolveVersion(executablePath: exe, allowSpawnIfUncached: false) {
            try Self.validateVersion(cachedVersion)
        }
        let profile = try prepareProfile(for: config)
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let tmpDir = profile.appendingPathComponent("antigravity-acp/tmp", isDirectory: true)
        let captureFile = tmpDir.appendingPathComponent("browser-\(UUID().uuidString).txt")
        let browserScript = try? makeBrowserWrapperScript(in: tmpDir, captureFile: captureFile)
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserScript.map { "\($0.path) %s" }
        )

        let args = Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments)
        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: workDir
        )
        let collector = ConfigOptionCollector()
        let rpc = JSONRPCConnection(
            provider: .agy,
            process: proc,
            onNotification: { method, params in
                if method == "session/update",
                   let update = params?["update"] {
                    let kind = update["sessionUpdate"]?.stringValue
                    if kind == "config_option_update", let opts = update["configOptions"] {
                        await collector.record(configOptions: opts)
                    } else if kind == "available_commands_update" {
                        let cmds = Self.parseAvailableCommands(from: params)
                        if !cmds.isEmpty {
                            await collector.record(availableCommands: cmds)
                        }
                    }
                }
            },
            onServerRequest: { id, method, params in
                let rawReply = ACPTransport.handleServerRequest(
                    id: id.foundationValue,
                    method: method,
                    params: params?.foundationObject,
                    repoRoot: workDir,
                    toolAccess: .readOnly
                )
                return JSONValue.fromAny(rawReply)
            }
        )
        defer {
            Task { await rpc.close() }
        }

        let initResult = try await rpc.request(
            method: "initialize",
            params: Self.makeInitializeParams()
        )
        let reportedVersion = initResult["agentInfo"]?["version"]?.stringValue
        try Self.validateVersion(reportedVersion)

        let sessionResult = try await rpc.request(
            method: "session/new",
            params: .object([
                "cwd": .string(workDir.path),
                "mcpServers": .array([]),
            ])
        )
        let sessionID = sessionResult["sessionId"]?.stringValue ?? ""
        if let opts = sessionResult["configOptions"] {
            await collector.record(configOptions: opts)
        }

        // Antigravity reports thought_level choices only for the active model, so cycle models once when probing.
        var models = Self.parseModelDescriptors(from: sessionResult)
        if !sessionID.isEmpty, models.contains(where: { !$0.supportedReasoningEfforts.isEmpty }) || sessionResult["configOptions"] != nil {
            var enriched: [ProviderModelDescriptor] = []
            for model in models where model.id != Self.defaultModelSentinel {
                var setResp: JSONValue?
                if let resp = try? await rpc.request(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string("model"),
                        "value": .string(model.id),
                    ])
                ) {
                    setResp = resp
                } else if let resp = try? await rpc.request(
                    method: "session/set_model",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "modelId": .string(model.id),
                    ])
                ) {
                    setResp = resp
                }
                if let updatedOpts = setResp?["configOptions"] {
                    await collector.record(configOptions: updatedOpts)
                }
                let latestOpts = await collector.latestConfigOptions
                var copy = model
                if let thinking = Self.parseThinkingOption(from: latestOpts) {
                    copy.supportedReasoningEfforts = thinking.choices.map(\.value)
                    copy.defaultReasoningEffort = thinking.currentValue ?? thinking.choices.first(where: \.isDefault)?.value
                    copy.options = [thinking]
                }
                enriched.append(copy)
            }
            if !enriched.isEmpty {
                models = ProviderRegistry.normalizeBaseModels(enriched)
            }
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]))
        }

        // Wait briefly for ACP `available_commands_update` notification emitted right after `session/new`.
        for _ in 0..<10 {
            if !(await collector.latestAvailableCommands.isEmpty) {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let runtimeCommands = await collector.latestAvailableCommands
        let scopeKey = Self.slashCommandScopeKey(instanceID: config.id, cwd: workDir)
        if !runtimeCommands.isEmpty {
            setCachedRuntimeSlashCommands(runtimeCommands, forScopeKey: scopeKey)
        }
        let localCommands = localAntigravityCommandsAndSkills(cwd: workDir)
        let collectedCommands = ProviderRegistry.ProviderCommandDiscovery.merge([runtimeCommands, localCommands])
        if !collectedCommands.isEmpty {
            setCachedSlashCommands(collectedCommands, forScopeKey: scopeKey)
        }
        setCachedModels(models, for: config.id)
        return models
    }

    nonisolated static func slashCommandScopeKey(instanceID: String, cwd: URL?) -> String {
        let normalized = cwd.map { $0.standardizedFileURL.resolvingSymlinksInPath().path } ?? ""
        return "\(instanceID)|\(normalized)"
    }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        let resolvedCwd = cwd?.standardizedFileURL.resolvingSymlinksInPath()
        let scopeKey = Self.slashCommandScopeKey(instanceID: config.id, cwd: resolvedCwd)
        let local = localAntigravityCommandsAndSkills(cwd: resolvedCwd)
        var runtime = cachedRuntimeSlashCommands(forScopeKey: scopeKey) ?? []
        if runtime.isEmpty, let probeDir = resolvedCwd ?? cwd {
            let probed = await probeRuntimeSlashCommands(config: config, cwd: probeDir)
            if !probed.isEmpty {
                setCachedRuntimeSlashCommands(probed, forScopeKey: scopeKey)
                runtime = probed
            }
        }
        let merged = ProviderRegistry.ProviderCommandDiscovery.merge([runtime, local])
        if !merged.isEmpty {
            setCachedSlashCommands(merged, forScopeKey: scopeKey)
        }
        return merged
    }

    /// Lightweight ACP `session/new` probe used when switching workspaces to fetch `available_commands_update`
    /// without cycling every model's thinking options or sending any chat prompt.
    private func probeRuntimeSlashCommands(config: ProviderInstanceConfig, cwd: URL) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore,
              let exe = resolveExecutablePath(config: config),
              validateAuthConfig(config) == nil,
              let profile = try? prepareProfile(for: config) else {
            return []
        }
        if let cachedVersion = await resolveVersion(executablePath: exe, allowSpawnIfUncached: false),
           (try? Self.validateVersion(cachedVersion)) == nil {
            return []
        }
        let workDir = cwd.standardizedFileURL.resolvingSymlinksInPath()
        let tmpDir = profile.appendingPathComponent("antigravity-acp/tmp", isDirectory: true)
        let captureFile = tmpDir.appendingPathComponent("browser-\(UUID().uuidString).txt")
        let browserScript = try? makeBrowserWrapperScript(in: tmpDir, captureFile: captureFile)
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserScript.map { "\($0.path) %s" }
        )
        let args = Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments)
        guard let proc = try? InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: workDir
        ) else {
            return []
        }
        let collector = ConfigOptionCollector()
        let rpc = JSONRPCConnection(
            provider: .agy,
            process: proc,
            onNotification: { method, params in
                if method == "session/update",
                   let update = params?["update"],
                   update["sessionUpdate"]?.stringValue == "available_commands_update" {
                    let cmds = Self.parseAvailableCommands(from: params)
                    if !cmds.isEmpty {
                        await collector.record(availableCommands: cmds)
                    }
                }
            },
            onServerRequest: { id, method, params in
                let rawReply = ACPTransport.handleServerRequest(
                    id: id.foundationValue,
                    method: method,
                    params: params?.foundationObject,
                    repoRoot: workDir,
                    toolAccess: .readOnly
                )
                return JSONValue.fromAny(rawReply)
            }
        )
        defer {
            Task { await rpc.close() }
        }
        do {
            let initResult = try await rpc.request(
                method: "initialize",
                params: Self.makeInitializeParams()
            )
            try Self.validateVersion(initResult["agentInfo"]?["version"]?.stringValue)
            let sessionResult = try await rpc.request(
                method: "session/new",
                params: .object([
                    "cwd": .string(workDir.path),
                    "mcpServers": .array([]),
                ])
            )
            let sessionID = sessionResult["sessionId"]?.stringValue ?? ""
            for _ in 0..<12 {
                if !(await collector.latestAvailableCommands.isEmpty) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !sessionID.isEmpty {
                _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]))
            }
            return await collector.latestAvailableCommands
        } catch {
            return []
        }
    }

    private func localAntigravityCommandsAndSkills(cwd: URL?) -> [ProviderSlashCommandDescriptor] {
        let geminiRoot = URL(fileURLWithPath: userHome, isDirectory: true).appendingPathComponent(".gemini", isDirectory: true)
        var skillRoots: [URL] = []
        var workflowRoots: [URL] = []
        if let cwd {
            let resolvedCwd = cwd.standardizedFileURL.resolvingSymlinksInPath()
            let agentDir = resolvedCwd.appendingPathComponent(".agent", isDirectory: true)
            let agentsDir = resolvedCwd.appendingPathComponent(".agents", isDirectory: true)
            let geminiDir = resolvedCwd.appendingPathComponent(".gemini", isDirectory: true)
            skillRoots.append(agentDir.appendingPathComponent("skills", isDirectory: true))
            skillRoots.append(agentsDir.appendingPathComponent("skills", isDirectory: true))
            skillRoots.append(geminiDir.appendingPathComponent("skills", isDirectory: true))
            workflowRoots.append(agentDir.appendingPathComponent("workflows", isDirectory: true))
            workflowRoots.append(agentsDir.appendingPathComponent("workflows", isDirectory: true))
        }
        skillRoots.append(contentsOf: [
            geminiRoot.appendingPathComponent("antigravity/builtin/skills", isDirectory: true),
            geminiRoot.appendingPathComponent("config/skills", isDirectory: true),
            geminiRoot.appendingPathComponent("antigravity/skills", isDirectory: true),
            geminiRoot.appendingPathComponent("skills", isDirectory: true),
            URL(fileURLWithPath: userHome, isDirectory: true).appendingPathComponent(".agents/skills", isDirectory: true),
        ])
        workflowRoots.append(geminiRoot.appendingPathComponent("antigravity/global_workflows", isDirectory: true))
        let skills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories(skillRoots)
        let workflows = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(in: workflowRoots)
        return ProviderRegistry.ProviderCommandDiscovery.merge([workflows, skills])
    }

    private func setCachedModels(_ models: [ProviderModelDescriptor], for instanceID: String) {
        cacheLock.lock()
        cachedModelsByInstance[instanceID] = models
        cacheLock.unlock()
    }

    private func setCachedSlashCommands(_ commands: [ProviderSlashCommandDescriptor], forScopeKey scopeKey: String) {
        cacheLock.lock()
        cachedSlashCommandsByScope[scopeKey] = commands
        cacheLock.unlock()
    }

    private func setCachedRuntimeSlashCommands(_ commands: [ProviderSlashCommandDescriptor], forScopeKey scopeKey: String) {
        cacheLock.lock()
        cachedRuntimeSlashCommandsByScope[scopeKey] = commands
        cacheLock.unlock()
    }

    private func cachedRuntimeSlashCommands(forScopeKey scopeKey: String) -> [ProviderSlashCommandDescriptor]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedRuntimeSlashCommandsByScope[scopeKey]
    }

    func recordRuntimeSlashCommands(
        _ commands: [ProviderSlashCommandDescriptor],
        for instanceID: String,
        cwd: URL?
    ) {
        guard !commands.isEmpty else { return }
        let resolvedCwd = cwd?.standardizedFileURL.resolvingSymlinksInPath()
        let scopeKey = Self.slashCommandScopeKey(instanceID: instanceID, cwd: resolvedCwd)
        setCachedRuntimeSlashCommands(commands, forScopeKey: scopeKey)
        let merged = ProviderRegistry.ProviderCommandDiscovery.merge([
            commands,
            localAntigravityCommandsAndSkills(cwd: resolvedCwd),
        ])
        if !merged.isEmpty {
            setCachedSlashCommands(merged, forScopeKey: scopeKey)
        }
    }

    func cachedSlashCommands(for instanceID: String, cwd: URL? = nil) -> [ProviderSlashCommandDescriptor]? {
        let resolvedCwd = cwd?.standardizedFileURL.resolvingSymlinksInPath()
        let scopeKey = Self.slashCommandScopeKey(instanceID: instanceID, cwd: resolvedCwd)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedSlashCommandsByScope[scopeKey]
    }

    func cachedModels(for instanceID: String) -> [ProviderModelDescriptor]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedModelsByInstance[instanceID]
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.agy, detail: "agy not found")
        }
        if let authIssue = validateAuthConfig(config) {
            throw ProviderDriverError.configurationInvalid(.agy, detail: authIssue)
        }
        let profile = try prepareProfile(for: config)
        let tmpDir = profile.appendingPathComponent("antigravity-acp/tmp", isDirectory: true)
        let captureFile = tmpDir.appendingPathComponent("browser-\(UUID().uuidString).txt")
        let browserScript = try? makeBrowserWrapperScript(in: tmpDir, captureFile: captureFile)
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserScript.map { "\($0.path) %s" }
        )

        let instanceID = config.id
        let session = AntigravitySession(
            executable: exe,
            arguments: Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments),
            environment: env,
            cwd: cwd,
            profileDirectory: profile,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection,
            onSlashCommandsUpdated: { [weak self] cmds in
                self?.recordRuntimeSlashCommands(cmds, for: instanceID, cwd: cwd)
            }
        )
        try await session.connect(resumeSessionID: resumeSessionID)
        return session
    }

    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: false,
            supportsNativeRollback: false,
            supportsForkWhileRunning: true
        )
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        guard !AppEnvironment.isAppStore,
              let exe = resolveExecutablePath(config: config),
              validateAuthConfig(config) == nil else {
            return nil
        }
        let profile = try prepareProfile(for: config)
        let tmpDir = profile.appendingPathComponent("antigravity-acp/tmp", isDirectory: true)
        let captureFile = tmpDir.appendingPathComponent("browser-\(UUID().uuidString).txt")
        let browserScript = try? makeBrowserWrapperScript(in: tmpDir, captureFile: captureFile)
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserScript.map { "\($0.path) %s" }
        )

        let instanceID = config.id
        let session = AntigravitySession(
            executable: exe,
            arguments: Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments),
            environment: env,
            cwd: cwd,
            profileDirectory: profile,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection,
            onSlashCommandsUpdated: { [weak self] cmds in
                self?.recordRuntimeSlashCommands(cmds, for: instanceID, cwd: cwd)
            }
        )
        let forked = try await session.connectFork(sourceSessionID: sourceSessionID)
        if !forked {
            await session.close()
            return nil
        }
        return session
    }

    // MARK: Pure ACP Frame Helpers (Unit-Testable)

    static func buildACPArguments(profileDirectory: URL, customArguments: [String] = []) -> [String] {
        var args = [
            "acp",
            "--gemini-dir", profileDirectory.path,
            "--app-data-dir", "antigravity-acp",
        ]
        args.append(contentsOf: customArguments)
        return args
    }

    static func makeInitializeParams() -> JSONValue {
        .object([
            "protocolVersion": .int(ACPTransport.protocolVersion),
            "clientCapabilities": .object([
                "fs": .object([
                    "readTextFile": .bool(true),
                    // Never advertise writeTextFile: true so Antigravity emits diff edits rather than whole-file overwrites.
                    "writeTextFile": .bool(false),
                ]),
                "terminal": .bool(false),
                "elicitation": .object([
                    "form": .object([:]),
                ]),
            ]),
            "clientInfo": .object([
                "name": .string(ACPTransport.clientName),
                "title": .string("DiffCode"),
                "version": .string(ACPTransport.clientVersion),
            ]),
        ])
    }

    /// Resolved ACP invocation parameters combining clean/custom base model selection with separate reasoning effort
    /// into the exact `model` / `modelId` + `thought_level` pair recognized by `agy acp`.
    struct ACPModelInvocationTarget: Equatable, Sendable {
        let configModelValue: String?
        let fallbackModelIDs: [String]
        let thoughtLevel: String?
    }

    static func resolveACPInvocationTarget(
        for selection: ModelSelection,
        configModelIDs: [String] = [],
        catalogModelIDs: [String] = [],
        hasThoughtLevelOption: Bool = true
    ) -> ACPModelInvocationTarget {
        let rawModel = normalizedACPModelID(selection.modelID)
        let explicitEffort = ProviderInstanceConfig.nonEmpty(selection.reasoningEffort)
        let optEffort = ProviderInstanceConfig.nonEmpty(selection.options.first {
            let key = $0.optionID.lowercased()
            return key == "thought_level" || key.contains("thought") || key.contains("reason")
        }?.value)

        let stripped = rawModel.map { ProviderRegistry.stripEffortSuffix(id: $0, name: $0) }
        let baseModel = stripped.flatMap { ProviderInstanceConfig.nonEmpty($0.baseID) }
        let effectiveEffort = explicitEffort ?? optEffort ?? stripped?.extractedEffort

        func matchVariant(in pool: [String], base: String, effort: String?) -> String? {
            if let effort, !effort.isEmpty {
                let candidate = "\(base)-\(effort)"
                if let exact = pool.first(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                    return exact
                }
                if let parsedMatch = pool.first(where: { id in
                    let p = ProviderRegistry.stripEffortSuffix(id: id, name: id)
                    return p.baseID.caseInsensitiveCompare(base) == .orderedSame
                        && (p.extractedEffort?.caseInsensitiveCompare(effort) == .orderedSame)
                }) {
                    return parsedMatch
                }
            }
            if let exactBase = pool.first(where: { $0.caseInsensitiveCompare(base) == .orderedSame }) {
                return exactBase
            }
            return nil
        }

        guard let base = baseModel, let raw = rawModel else {
            return ACPModelInvocationTarget(
                configModelValue: rawModel,
                fallbackModelIDs: rawModel.map { [$0] } ?? [],
                thoughtLevel: effectiveEffort
            )
        }

        // Case 1: Live `agy` ACP exposes clean base models in `configOptions` alongside `thought_level`.
        if let exactConfigBase = configModelIDs.first(where: { $0.caseInsensitiveCompare(base) == .orderedSame }),
           hasThoughtLevelOption || effectiveEffort == nil {
            var fallbacks = [exactConfigBase]
            if let effort = effectiveEffort {
                let assembled = "\(exactConfigBase)-\(effort.lowercased())"
                if assembled != exactConfigBase { fallbacks.append(assembled) }
            }
            return ACPModelInvocationTarget(
                configModelValue: exactConfigBase,
                fallbackModelIDs: fallbacks,
                thoughtLevel: effectiveEffort
            )
        }

        // Case 2: Live `agy` ACP expects an assembled `<base>-<effort>` variant ID in `configOptions` or `availableModels`.
        if let catalogVariant = matchVariant(in: configModelIDs, base: base, effort: effectiveEffort)
            ?? matchVariant(in: catalogModelIDs, base: base, effort: effectiveEffort) {
            var fallbacks = [catalogVariant]
            if base != catalogVariant { fallbacks.append(base) }
            return ACPModelInvocationTarget(
                configModelValue: catalogVariant,
                fallbackModelIDs: fallbacks,
                thoughtLevel: effectiveEffort
            )
        }

        // Case 3: Unprobed / fallback path: try clean base + thought_level first, then `<base>-<effort>`.
        var fallbacks: [String] = []
        if hasThoughtLevelOption {
            fallbacks.append(base)
            if raw != base { fallbacks.append(raw) }
            if let effort = effectiveEffort {
                let assembled = "\(base)-\(effort.lowercased())"
                if !fallbacks.contains(assembled) { fallbacks.append(assembled) }
            }
        } else {
            if let effort = effectiveEffort {
                fallbacks.append("\(base)-\(effort.lowercased())")
            }
            if raw != base, !fallbacks.contains(raw) { fallbacks.append(raw) }
            if !fallbacks.contains(base) { fallbacks.append(base) }
        }
        return ACPModelInvocationTarget(
            configModelValue: fallbacks.first ?? raw,
            fallbackModelIDs: fallbacks,
            thoughtLevel: effectiveEffort
        )
    }

    /// Returns `nil` when `modelID` is nil, empty, or the `"antigravity-default"` sentinel.
    static func normalizedACPModelID(_ modelID: String?) -> String? {
        guard let trimmed = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != defaultModelSentinel else {
            return nil
        }
        return trimmed
    }

    static func parseThinkingOption(from configOptions: JSONValue?) -> ProviderOptionDescriptor? {
        guard let optionsArray = configOptions?.arrayValue else { return nil }
        for option in optionsArray {
            let category = option["category"]?.stringValue
            let id = option["id"]?.stringValue ?? ""
            guard category == "thought_level" || id == "thought_level" else { continue }
            let label = option["name"]?.stringValue ?? option["label"]?.stringValue ?? "Thinking"
            let currentValue = option["currentValue"]?.stringValue
            let choices = flattenConfigChoices(option["options"], currentValue: currentValue)
            return ProviderOptionDescriptor(
                id: id.isEmpty ? "thought_level" : id,
                category: category ?? "thought_level",
                label: label,
                choices: choices,
                currentValue: currentValue
            )
        }
        return nil
    }

    static func parseModelDescriptors(from sessionResult: JSONValue) -> [ProviderModelDescriptor] {
        let thinkingOption = parseThinkingOption(from: sessionResult["configOptions"])
        let thinkingChoices = thinkingOption?.choices.map(\.value) ?? []
        let defaultThinking = thinkingOption?.currentValue ?? thinkingOption?.choices.first(where: \.isDefault)?.value

        let available = sessionResult["models"]?["availableModels"]?.arrayValue ?? []
        var contextWindowByBaseID: [String: Int] = [:]
        for item in available {
            guard let rawID = item["modelId"]?.stringValue ?? item["id"]?.stringValue, !rawID.isEmpty else { continue }
            if let ctx = extractContextWindow(from: item) {
                let baseID = ProviderRegistry.stripEffortSuffix(id: rawID, name: rawID).baseID
                contextWindowByBaseID[rawID] = ctx
                contextWindowByBaseID[baseID] = contextWindowByBaseID[baseID] ?? ctx
            }
        }

        // Prefer `configOptions` (`id == "model"`) FIRST since `agy acp` returns clean base models there,
        // whereas `models.availableModels` may return cartesian `<model>-<effort>` variants.
        var descriptors: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        if let configOptions = sessionResult["configOptions"]?.arrayValue {
            for option in configOptions {
                let optID = option["id"]?.stringValue ?? option["category"]?.stringValue
                guard optID == "model" else { continue }
                let currentValue = option["currentValue"]?.stringValue
                for choice in flattenConfigChoices(option["options"], currentValue: currentValue) {
                    guard choice.value != defaultModelSentinel, seen.insert(choice.value).inserted else { continue }
                    let stripped = ProviderRegistry.stripEffortSuffix(id: choice.value, name: choice.label)
                    descriptors.append(ProviderModelDescriptor(
                        id: choice.value,
                        name: choice.label,
                        provider: .agy,
                        isDefault: choice.isDefault,
                        supportedReasoningEfforts: thinkingChoices,
                        defaultReasoningEffort: defaultThinking,
                        options: thinkingOption.map { [$0] } ?? [],
                        contextWindow: contextWindowByBaseID[choice.value] ?? contextWindowByBaseID[stripped.baseID]
                    ))
                }
            }
        }

        if descriptors.isEmpty {
            let currentID = sessionResult["models"]?["currentModelId"]?.stringValue
            for item in available {
                guard let id = item["modelId"]?.stringValue ?? item["id"]?.stringValue,
                      !id.isEmpty,
                      id != defaultModelSentinel,
                      seen.insert(id).inserted else { continue }
                let name = item["name"]?.stringValue ?? item["displayName"]?.stringValue ?? id
                descriptors.append(ProviderModelDescriptor(
                    id: id,
                    name: name.isEmpty ? id : name,
                    provider: .agy,
                    isDefault: id == currentID,
                    supportedReasoningEfforts: thinkingChoices,
                    defaultReasoningEffort: defaultThinking,
                    options: thinkingOption.map { [$0] } ?? [],
                    contextWindow: extractContextWindow(from: item)
                ))
            }
        }

        return ProviderRegistry.normalizeBaseModels(descriptors)
    }

    private static func extractContextWindow(from obj: JSONValue) -> Int? {
        obj["contextWindow"]?.intValue
            ?? obj["contextWindowTokens"]?.intValue
            ?? obj["maxContextTokens"]?.intValue
            ?? obj["contextLength"]?.intValue
            ?? obj["limit"]?["context"]?.intValue
    }

    fileprivate static func flattenConfigChoices(_ rawOptions: JSONValue?, currentValue: String?) -> [ProviderOptionChoice] {
        guard let arr = rawOptions?.arrayValue else { return [] }
        var choices: [ProviderOptionChoice] = []
        for entry in arr {
            if let nested = entry["options"]?.arrayValue {
                for sub in nested {
                    if let choice = decodeChoice(sub, currentValue: currentValue) {
                        choices.append(choice)
                    }
                }
            } else if let choice = decodeChoice(entry, currentValue: currentValue) {
                choices.append(choice)
            }
        }
        return choices
    }

    private static func decodeChoice(_ item: JSONValue, currentValue: String?) -> ProviderOptionChoice? {
        guard let value = item["value"]?.stringValue ?? item["modelId"]?.stringValue ?? item["id"]?.stringValue,
              !value.isEmpty else {
            return nil
        }
        let label = item["name"]?.stringValue ?? item["label"]?.stringValue ?? value
        let description = item["description"]?.stringValue
        return ProviderOptionChoice(
            id: value,
            value: value,
            label: label.isEmpty ? value : label,
            description: description,
            isDefault: value == currentValue
        )
    }

    /// Converts an ACP `session/request_permission` request whose `toolCallId` starts with `interaction_`
    /// into a `UserInputQuestion` (`ProviderStreamDelta.userInputRequested`).
    static func extractInteractionUserInput(from params: JSONValue?) -> (requestID: String, title: String?, questions: [UserInputQuestion])? {
        let toolCall = params?["toolCall"]
        guard let toolCallID = toolCall?["toolCallId"]?.stringValue ?? toolCall?["id"]?.stringValue,
              toolCallID.hasPrefix("interaction_") else {
            return nil
        }
        let rawOptions = params?["options"]?.arrayValue ?? []
        guard !rawOptions.isEmpty else { return nil }
        var options: [UserInputQuestion.Option] = []
        var seen: Set<String> = []
        for opt in rawOptions {
            guard let oid = opt["optionId"]?.stringValue ?? opt["id"]?.stringValue,
                  !oid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(oid).inserted else {
                continue
            }
            let name = opt["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (name?.isEmpty == false ? name! : oid)
            options.append(UserInputQuestion.Option(id: oid, label: label, description: opt["description"]?.stringValue))
        }
        guard !options.isEmpty else { return nil }
        let title = toolCall?["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = UserInputQuestion(
            id: toolCallID,
            header: "Question",
            question: (title?.isEmpty == false ? title! : "Choose an option."),
            isMultiSelect: false,
            isSecret: false,
            options: options
        )
        return (toolCallID, title, [question])
    }

    enum ACPElicitationFieldKind: Sendable, Equatable {
        case text
        case boolean
        case number(isInteger: Bool)
        case singleChoice(values: [String])
        case multiChoice(values: [String])
    }

    struct ACPElicitationFormSpec: Sendable, Equatable {
        var title: String?
        var questions: [UserInputQuestion]
        var fieldKindsByID: [String: ACPElicitationFieldKind]
    }

    /// Parses an ACP `elicitation/create` (`ask_question`) form schema, supporting `enum`/`enumNames`,
    /// titled `oneOf`/`items.anyOf`, boolean/number/text fields, and `<id>_other`/`<id>__other` companions.
    static func parseAskQuestionElicitationForm(from params: JSONValue?) -> ACPElicitationFormSpec? {
        if let mode = params?["mode"]?.stringValue, mode != "form" {
            return nil
        }
        guard let schema = params?["requestedSchema"],
              let properties = schema["properties"]?.objectValue,
              !properties.isEmpty else {
            return nil
        }
        let message = params?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requiredKeys = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])

        let orderedKeys = properties.keys.sorted { lhs, rhs in
            naturalSchemaKeyOrder(lhs, rhs)
        }

        struct ParsedRawField {
            let id: String
            let field: JSONValue
            let kind: ACPElicitationFieldKind
            let options: [UserInputQuestion.Option]
        }

        var parsedByID: [String: ParsedRawField] = [:]
        var orderedFields: [ParsedRawField] = []
        for key in orderedKeys {
            guard let field = properties[key],
                  let parsed = parseElicitationSchemaField(field) else { continue }
            let raw = ParsedRawField(id: key, field: field, kind: parsed.kind, options: parsed.options)
            parsedByID[key] = raw
            orderedFields.append(raw)
        }
        guard !orderedFields.isEmpty else { return nil }

        // Pair `<id>__other` or `<id>_other` companion free-text fields with their choice parent so the UI
        // presents a single cohesive question with preset choices plus a custom "Other" input box.
        var companionByParentID: [String: String] = [:]
        var foldedCompanionIDs: Set<String> = []
        for raw in orderedFields {
            switch raw.kind {
            case .singleChoice, .multiChoice:
                for suffix in ["__other", "_other"] {
                    let candidate = raw.id + suffix
                    if let comp = parsedByID[candidate], comp.kind == .text {
                        companionByParentID[raw.id] = candidate
                        foldedCompanionIDs.insert(candidate)
                        break
                    }
                }
            default:
                break
            }
        }

        var questions: [UserInputQuestion] = []
        var fieldKinds: [String: ACPElicitationFieldKind] = [:]
        for raw in orderedFields where !foldedCompanionIDs.contains(raw.id) {
            let fieldTitle = ProviderInstanceConfig.nonEmpty(raw.field["title"]?.stringValue)
            let fieldDesc = ProviderInstanceConfig.nonEmpty(raw.field["description"]?.stringValue)
            let promptText: String
            let headerText: String
            if let fieldDesc, let fieldTitle, fieldDesc != fieldTitle {
                headerText = fieldTitle
                promptText = fieldDesc
            } else {
                headerText = "Question \(questions.count + 1)"
                promptText = fieldTitle ?? fieldDesc ?? (message?.isEmpty == false ? message! : raw.id)
            }
            let isMulti: Bool
            if case .multiChoice = raw.kind {
                isMulti = true
            } else {
                isMulti = false
            }
            let isSecret = raw.field["format"]?.stringValue == "password"
            let companionID = companionByParentID[raw.id]
            let isReq: Bool = {
                if requiredKeys.contains(raw.id) && companionID == nil {
                    return true
                }
                if case .multiChoice = raw.kind,
                   (raw.field["minItems"]?.intValue ?? 0) > 0,
                   requiredKeys.contains(raw.id),
                   companionID == nil {
                    return true
                }
                if requiredKeys.contains(raw.id), companionID != nil {
                    return true
                }
                return requiredKeys.isEmpty ? true : requiredKeys.contains(raw.id)
            }()
            questions.append(UserInputQuestion(
                id: raw.id,
                header: headerText,
                question: promptText,
                isMultiSelect: isMulti,
                isSecret: isSecret,
                options: raw.options,
                allowCustomAnswer: true,
                isRequired: isReq,
                companionOtherFieldID: companionID
            ))
            fieldKinds[raw.id] = raw.kind
        }
        guard !questions.isEmpty else { return nil }
        return ACPElicitationFormSpec(title: message, questions: questions, fieldKindsByID: fieldKinds)
    }

    static func extractAskQuestionElicitation(from params: JSONValue?) -> (title: String?, questions: [UserInputQuestion])? {
        guard let spec = parseAskQuestionElicitationForm(from: params) else { return nil }
        return (spec.title, spec.questions)
    }

    static func buildAskQuestionElicitationResponse(
        form: ACPElicitationFormSpec,
        answers: [String: [String]]
    ) -> JSONValue {
        if answers.isEmpty && form.questions.contains(where: \.isRequired) {
            return .object(["action": .string("cancel")])
        }
        var content: [String: JSONValue] = [:]
        for q in form.questions {
            let rawValues = (answers[q.id] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let kind = form.fieldKindsByID[q.id] ?? (q.isMultiSelect ? .multiChoice(values: q.options.map(\.id)) : (q.options.isEmpty ? .text : .singleChoice(values: q.options.map(\.id))))

            // Partition answers into known preset IDs vs custom free-text entries.
            var presetIDs: [String] = []
            var customEntries: [String] = []
            for entry in rawValues {
                if let matched = q.options.first(where: { $0.id == entry || $0.label == entry }) {
                    if !presetIDs.contains(matched.id) {
                        presetIDs.append(matched.id)
                    }
                } else {
                    customEntries.append(entry)
                }
            }
            let customJoined = customEntries.joined(separator: ", ")

            switch kind {
            case .multiChoice:
                if let companion = q.companionOtherFieldID {
                    if !presetIDs.isEmpty || (q.isRequired && customJoined.isEmpty) {
                        content[q.id] = .array(presetIDs.map { .string($0) })
                    }
                    if !customJoined.isEmpty {
                        content[companion] = .string(customJoined)
                    }
                } else {
                    var merged = presetIDs
                    if !customJoined.isEmpty {
                        merged.append(customJoined)
                    }
                    content[q.id] = .array(merged.map { .string($0) })
                }

            case .singleChoice:
                if !customJoined.isEmpty {
                    if let companion = q.companionOtherFieldID {
                        content[companion] = .string(customJoined)
                    } else {
                        content[q.id] = .string(customJoined)
                    }
                } else if let chosen = presetIDs.first {
                    content[q.id] = .string(chosen)
                }

            case .boolean:
                if let first = rawValues.first?.lowercased() {
                    if first == "true" || first == "yes" {
                        content[q.id] = .bool(true)
                    } else if first == "false" || first == "no" {
                        content[q.id] = .bool(false)
                    } else {
                        content[q.id] = .string(rawValues.first ?? "")
                    }
                }

            case .number(let isInteger):
                if let first = rawValues.first {
                    if isInteger, let intVal = Int(first) {
                        content[q.id] = .int(intVal)
                    } else if let dblVal = Double(first), dblVal.isFinite {
                        content[q.id] = .double(dblVal)
                    } else {
                        content[q.id] = .string(first)
                    }
                }

            case .text:
                if !rawValues.isEmpty {
                    content[q.id] = .string(rawValues.joined(separator: ", "))
                }
            }
        }
        return .object(["action": .string("accept"), "content": .object(content)])
    }

    private static func parseElicitationSchemaField(_ field: JSONValue) -> (kind: ACPElicitationFieldKind, options: [UserInputQuestion.Option])? {
        let schemaType = (field["type"]?.stringValue ?? "string").lowercased()
        switch schemaType {
        case "array":
            let items = field["items"]
            let options = parseChoiceOptions(from: items)
            guard !options.isEmpty else { return nil }
            return (.multiChoice(values: options.map(\.id)), options)

        case "boolean":
            let opts = [
                UserInputQuestion.Option(id: "true", label: "Yes", description: nil),
                UserInputQuestion.Option(id: "false", label: "No", description: nil),
            ]
            return (.boolean, opts)

        case "integer":
            return (.number(isInteger: true), [])

        case "number":
            return (.number(isInteger: false), [])

        default:
            let options = parseChoiceOptions(from: field)
            if !options.isEmpty {
                return (.singleChoice(values: options.map(\.id)), options)
            }
            return (.text, [])
        }
    }

    private static func parseChoiceOptions(from schemaNode: JSONValue?) -> [UserInputQuestion.Option] {
        guard let schemaNode else { return [] }
        let titledEntries = schemaNode["oneOf"]?.arrayValue ?? schemaNode["anyOf"]?.arrayValue
        if let titledEntries, !titledEntries.isEmpty {
            var parsed: [UserInputQuestion.Option] = []
            var seen: Set<String> = []
            for entry in titledEntries {
                guard let constVal = entry["const"]?.stringValue ?? entry["value"]?.stringValue else { continue }
                let label = ProviderInstanceConfig.nonEmpty(entry["title"]?.stringValue)
                    ?? ProviderInstanceConfig.nonEmpty(entry["label"]?.stringValue)
                    ?? constVal
                let desc = ProviderInstanceConfig.nonEmpty(entry["description"]?.stringValue)
                guard seen.insert(constVal).inserted else { continue }
                parsed.append(UserInputQuestion.Option(id: constVal, label: label, description: desc))
            }
            if !parsed.isEmpty { return parsed }
        }

        let enumValues = schemaNode["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let enumNames = schemaNode["enumNames"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return enumValues.enumerated().map { idx, val in
            let label = idx < enumNames.count && !enumNames[idx].isEmpty ? enumNames[idx] : val
            return UserInputQuestion.Option(id: val, label: label, description: nil)
        }
    }

    private static func naturalSchemaKeyOrder(_ lhs: String, _ rhs: String) -> Bool {
        func splitPrefixIndex(_ key: String) -> (prefix: String, number: Int, suffix: String)? {
            let scalars = Array(key.unicodeScalars)
            guard let firstDigit = scalars.firstIndex(where: { CharacterSet.decimalDigits.contains($0) }) else {
                return nil
            }
            var endDigit = firstDigit
            while endDigit < scalars.count && CharacterSet.decimalDigits.contains(scalars[endDigit]) {
                endDigit += 1
            }
            let prefix = String(String.UnicodeScalarView(scalars[..<firstDigit]))
            let numStr = String(String.UnicodeScalarView(scalars[firstDigit..<endDigit]))
            let suffix = String(String.UnicodeScalarView(scalars[endDigit...]))
            guard let num = Int(numStr) else { return nil }
            return (prefix, num, suffix)
        }
        if let a = splitPrefixIndex(lhs), let b = splitPrefixIndex(rhs), a.prefix == b.prefix {
            if a.number != b.number {
                return a.number < b.number
            }
            if a.suffix != b.suffix {
                return a.suffix.count < b.suffix.count
            }
        }
        return lhs < rhs
    }

    static func parseSessionUpdate(_ params: JSONValue?) -> [ProviderStreamDelta] {
        var ignoredKnownIDs: Set<String> = []
        return parseSessionUpdate(params, knownTaskStepToolCallIDs: &ignoredKnownIDs)
    }

    static func parseSessionUpdate(
        _ params: JSONValue?,
        knownTaskStepToolCallIDs: inout Set<String>
    ) -> [ProviderStreamDelta] {
        var ignoredSwarmActivity = false
        return parseSessionUpdate(
            params,
            knownTaskStepToolCallIDs: &knownTaskStepToolCallIDs,
            sawSwarmActivity: &ignoredSwarmActivity
        )
    }

    static func parseSessionUpdate(
        _ params: JSONValue?,
        knownTaskStepToolCallIDs: inout Set<String>,
        sawSwarmActivity: inout Bool
    ) -> [ProviderStreamDelta] {
        var ignoredChildActivity = false
        return parseSessionUpdate(
            params,
            rootSessionID: nil,
            knownTaskStepToolCallIDs: &knownTaskStepToolCallIDs,
            sawSwarmActivity: &sawSwarmActivity,
            sawDelegatedChildActivity: &ignoredChildActivity
        )
    }

    static func parseSessionUpdate(
        _ params: JSONValue?,
        rootSessionID: String?,
        knownTaskStepToolCallIDs: inout Set<String>,
        sawSwarmActivity: inout Bool,
        sawDelegatedChildActivity: inout Bool
    ) -> [ProviderStreamDelta] {
        if let rootID = rootSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rootID.isEmpty,
           let eventSessionID = params?["sessionId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !eventSessionID.isEmpty,
           eventSessionID.caseInsensitiveCompare(rootID) != .orderedSame {
            sawDelegatedChildActivity = true
            return []
        }
        guard let update = params?["update"],
              let kind = update["sessionUpdate"]?.stringValue else {
            return []
        }
        switch kind {
        case "agent_thought_chunk":
            let text = update["content"]?["text"]?.stringValue
                ?? update["content"]?.compactText()
                ?? update["text"]?.stringValue
                ?? update["delta"]?.stringValue
            if let text, !text.isEmpty {
                return [.thinkingDelta(text)]
            }
            return []
        case "agent_message_chunk":
            if let text = update["content"]?["text"]?.stringValue {
                return [.messageDelta(text)]
            }
            return []
        case "plan":
            if let steps = parsePlanSteps(from: update) {
                return [.taskStepsUpdated(steps)]
            }
            return []
        case "tool_call", "tool_call_update":
            let rawID = (update["toolCallId"]?.stringValue ?? update["id"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if delegatedChildSessionID(fromToolCallID: rawID, rootSessionID: rootSessionID) != nil {
                // Subagent / Swarm workers' `transcript.jsonl` snapshots already populate their own child threads;
                // drop `<childSessionID>:<callID>` updates from the parent timeline to avoid duplicate noise.
                sawDelegatedChildActivity = true
                return []
            }
            let id = rawID.isEmpty ? "agy-tool-\(UUID().uuidString)" : rawID
            let rawTitle = (update["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName = (update["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? rawName : rawTitle
            let toolKind = update["kind"]?.stringValue
            let rawStatus = update["status"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let hasExplicitStatus = rawStatus.map { !$0.isEmpty } ?? false
            let mappedStatus: ToolCallStatus = (kind == "tool_call" && !hasExplicitStatus)
                ? .inputAvailable
                : mapACPToolStatus(rawStatus)

            if isUpdateStepsToolCall(
                title: rawTitle,
                name: rawName,
                meta: update["_meta"]
            ) || (!rawID.isEmpty && knownTaskStepToolCallIDs.contains(rawID)) {
                if !rawID.isEmpty {
                    knownTaskStepToolCallIDs.insert(rawID)
                }
                if let steps = parseUpdateSteps(from: update) {
                    return [.taskStepsUpdated(steps)]
                }
                return []
            }

            if isSwarmToolCall(title: rawTitle, name: rawName, meta: update["_meta"]) {
                sawSwarmActivity = true
            }

            if let launches = AntigravitySubagentSupport.classifyToolCall(
                toolCallID: id,
                title: title,
                kind: toolKind,
                rawInput: update["rawInput"],
                rawOutput: update["rawOutput"] ?? update["content"],
                meta: update["_meta"],
                status: mappedStatus
            ) {
                if launches.contains(where: { $0.isSwarm }) {
                    sawSwarmActivity = true
                }
                return launches.map { launch in
                    let resolvedStatus: AgentSubagentStatus = {
                        switch mappedStatus {
                        case .outputError:
                            return .failed
                        case .outputDenied, .permissionDenied, .cancelled:
                            return .cancelled
                        case .outputAvailable:
                            // `agy 1.5` returns a creation ACK while single, batch, or swarm subagents continue asynchronously.
                            if launch.isSwarm || launches.count > 1 || launch.childSessionID != nil || launch.resultText == nil {
                                return .running
                            }
                            return .completed
                        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested, .approvalResponded:
                            return .running
                        }
                    }()
                    let outputErr = (mappedStatus == .outputError)
                        ? (update["rawOutput"] ?? update["content"])?.compactText()
                        : nil
                    return .subagentUpdated(SubagentUpdatePayload(
                        subagentID: launch.subagentID,
                        parentToolCallID: launch.parentToolCallID,
                        childSessionID: launch.childSessionID,
                        title: launch.title,
                        role: launch.role,
                        agentType: launch.agentType,
                        modelID: launch.modelID,
                        status: resolvedStatus,
                        prompt: launch.prompt,
                        resultText: launch.resultText,
                        errorMessage: outputErr
                    ))
                }
            }
            let formatted = CommandToolFormatter.format(
                rawTitle: title,
                rawKind: toolKind,
                rawInput: update["rawInput"],
                fallbackMeta: update["_meta"]
            )
            let resolvedKind = formatted.kind
            var input = formatted.input
            let locationPaths = (update["locations"]?.arrayValue ?? [])
                .compactMap { $0["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let kindLower = resolvedKind?.lowercased()
            let shouldAttachLocations: Bool = {
                guard !locationPaths.isEmpty else { return false }
                if let kindLower {
                    return ["edit", "write", "delete", "move", "patch"].contains(kindLower)
                }
                // `tool_call_update` frequently omits `kind`; attach locations unless this is clearly a read-only/command tool.
                return kind == "tool_call_update" && !formatted.isReadFileTool && !formatted.isCommandTool
            }()
            if shouldAttachLocations {
                let normalizedInputForCheck = input?.replacingOccurrences(of: "\\/", with: "/")
                let missing = locationPaths.filter { path in
                    guard let normalizedInputForCheck else { return true }
                    return !normalizedInputForCheck.contains(path)
                }
                if !missing.isEmpty {
                    let joined = missing.joined(separator: "\n")
                    input = (input?.isEmpty == false) ? "\(input!)\n\(joined)" : joined
                }
            }
            let output = (update["rawOutput"] ?? update["content"])?.compactText()
            if kind == "tool_call" {
                let resolvedTitle = formatted.title.isEmpty ? "tool" : formatted.title
                var events: [ProviderStreamDelta] = [
                    .toolCallStarted(
                        id: id,
                        title: resolvedTitle,
                        kind: resolvedKind,
                        input: input,
                        segmentKey: resolvedKind
                    ),
                ]
                // Respect explicit status/output on initial `tool_call` frames (e.g. `in_progress`,
                // already-`completed` fast reads queued behind slower edits, or `session/load` replays).
                if (hasExplicitStatus && mappedStatus != .inputStreaming) || output != nil {
                    events.append(.toolCallUpdated(
                        id: id,
                        title: formatted.title.isEmpty ? nil : formatted.title,
                        status: hasExplicitStatus ? mappedStatus : .inputAvailable,
                        input: input,
                        output: output
                    ))
                }
                return events
            } else {
                return [.toolCallUpdated(
                    id: id,
                    title: formatted.title.isEmpty ? nil : formatted.title,
                    status: mappedStatus,
                    input: input,
                    output: output
                )]
            }
        case "usage_update":
            if let usage = parseUsage(from: update) {
                return [.usageUpdated(usage)]
            }
            return []
        case "available_commands_update":
            let cmds = parseAvailableCommands(from: params)
            return cmds.isEmpty ? [] : [.slashCommandsUpdated(cmds)]
        default:
            return []
        }
    }

    static func delegatedChildSessionID(fromToolCallID toolCallID: String, rootSessionID: String?) -> String? {
        guard let colonIdx = toolCallID.firstIndex(of: ":"),
              colonIdx > toolCallID.startIndex else {
            return nil
        }
        let prefix = String(toolCallID[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: prefix) != nil else {
            return nil
        }
        if let rootID = rootSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rootID.isEmpty,
           prefix.caseInsensitiveCompare(rootID) == .orderedSame {
            return nil
        }
        return prefix
    }

    private static func isUpdateStepsToolCall(title: String, name: String?, meta: JSONValue?) -> Bool {
        if meta?["is_mcp_tool_call"]?.boolValue == true {
            return false
        }
        if meta?["antigravity"]?["tool"]?.stringValue?.lowercased() == "update_steps" {
            return true
        }
        if title.lowercased().contains("update_steps") {
            return true
        }
        if let name, name.lowercased().contains("update_steps") {
            return true
        }
        return false
    }

    static func isSwarmToolCall(title: String, name: String?, meta: JSONValue?) -> Bool {
        if meta?["is_mcp_tool_call"]?.boolValue == true {
            return false
        }
        if let swarmMetaTool = meta?["antigravity"]?["swarm"]?["tool"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !swarmMetaTool.isEmpty {
            return true
        }
        if let antigravityTool = meta?["antigravity"]?["tool"]?.stringValue,
           isSwarmToolIdentifier(antigravityTool) {
            return true
        }
        if isSwarmToolIdentifier(title) {
            return true
        }
        if let name, isSwarmToolIdentifier(name) {
            return true
        }
        return false
    }

    private static func isSwarmToolIdentifier(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return lower.contains("post_message")
            || lower.contains("read_board")
            || lower.contains("swarm_wait")
            || lower.contains("swarm")
    }

    static func parseUpdateSteps(from update: JSONValue) -> [AgentTaskStep]? {
        let resolvedInput: JSONValue? = {
            guard let raw = update["rawInput"] else { return nil }
            if case .string(let str) = raw,
               let data = str.data(using: .utf8),
               let decoded = try? JSONValue.decode(from: data) {
                return decoded
            }
            return raw
        }()
        guard let rawSteps = resolvedInput?["steps"]?.arrayValue ?? update["steps"]?.arrayValue else {
            return nil
        }
        return parseStepEntries(rawSteps, primaryTitleKeys: ["title", "content", "name"])
    }

    static func parsePlanSteps(from update: JSONValue) -> [AgentTaskStep]? {
        guard let rawEntries = update["entries"]?.arrayValue ?? update["plan"]?["entries"]?.arrayValue else {
            return nil
        }
        return parseStepEntries(rawEntries, primaryTitleKeys: ["content", "title", "text"])
    }

    private static func parseStepEntries(_ rawEntries: [JSONValue], primaryTitleKeys: [String]) -> [AgentTaskStep] {
        var steps: [AgentTaskStep] = []
        steps.reserveCapacity(rawEntries.count)
        for (idx, entry) in rawEntries.enumerated() {
            var resolvedTitle = ""
            for key in primaryTitleKeys {
                if let val = entry[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !val.isEmpty {
                    resolvedTitle = val
                    break
                }
            }
            guard !resolvedTitle.isEmpty else { continue }
            let status = AgentTaskStepStatus(rawACPStatus: entry["status"]?.stringValue) ?? .pending
            let priority = AgentTaskStepPriority(rawValueInsensitive: entry["priority"]?.stringValue)
            let explicitID = entry["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (explicitID?.isEmpty == false) ? explicitID! : "\(idx):\(resolvedTitle)"
            steps.append(AgentTaskStep(id: id, title: resolvedTitle, status: status, priority: priority))
        }
        return steps
    }

    /// Parses ACP `session/update` (`sessionUpdate == "available_commands_update"`) into normalized slash commands & skills.
    static func parseAvailableCommands(from params: JSONValue?) -> [ProviderSlashCommandDescriptor] {
        guard let update = params?["update"],
              update["sessionUpdate"]?.stringValue == "available_commands_update",
              let rawList = update["availableCommands"]?.arrayValue else {
            return []
        }
        var results: [ProviderSlashCommandDescriptor] = []
        var seen: Set<String> = []
        for entry in rawList {
            let rawName = (entry["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let desc = (entry["description"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hint = entry["input"]?["hint"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(ProviderSlashCommandDescriptor(
                name: name,
                description: desc,
                inputHint: (hint?.isEmpty == false) ? hint : nil,
                source: .providerCommand
            ))
        }
        return results
    }

    static func parseUsage(from raw: JSONValue?) -> MessageTraceUsage? {
        guard let raw, !raw.isNull else { return nil }
        let nested = raw["usage"]

        func intField(_ keys: [String]) -> Int? {
            for key in keys {
                if let val = raw[key]?.intValue { return val }
                if let val = nested?[key]?.intValue { return val }
            }
            return nil
        }

        let inputTokens = intField(["inputTokens", "input_tokens"])
        let outputTokens = intField(["outputTokens", "output_tokens"])
        let cachedInputTokens = intField(["cachedReadTokens", "cachedInputTokens", "cached_read_tokens", "cache_read_input_tokens", "cached_input_tokens"])
        let cacheWriteInputTokens = intField(["cachedWriteTokens", "cacheWriteInputTokens", "cached_write_tokens", "cache_creation_input_tokens", "cache_write_input_tokens"])
        let reasoningTokens = intField(["thoughtTokens", "reasoningTokens", "thought_tokens", "reasoning_tokens", "reasoningOutputTokens"])
        let totalTokens = intField(["totalTokens", "total_tokens"])
        let contextWindowTokens = intField(["size", "contextWindow", "contextWindowTokens", "context_window", "context_window_tokens", "modelContextWindow"])
        let usedContextTokens = intField(["used", "usedContextTokens", "used_context_tokens"])

        guard inputTokens != nil
            || outputTokens != nil
            || cachedInputTokens != nil
            || cacheWriteInputTokens != nil
            || reasoningTokens != nil
            || totalTokens != nil
            || contextWindowTokens != nil
            || usedContextTokens != nil else {
            return nil
        }

        return MessageTraceUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedInputTokens: cachedInputTokens,
            cacheWriteInputTokens: cacheWriteInputTokens,
            reasoningTokens: reasoningTokens,
            totalTokens: totalTokens,
            contextWindowTokens: contextWindowTokens,
            usedContextTokens: usedContextTokens,
            inputIncludesCachedTokens: false
        )
    }

    private static func mapACPToolStatus(_ raw: String?) -> ToolCallStatus {
        switch raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_") {
        case "completed", "success", "succeeded", "done": return .outputAvailable
        case "failed", "error": return .outputError
        case "denied", "rejected": return .outputDenied
        case "cancelled", "canceled": return .cancelled
        case "pending": return .inputStreaming
        default: return .inputAvailable
        }
    }
}

/// Tracks open synchronous read-only tool calls (`read`, `search`, `fetch`) in an ACP stream and
/// reconciles any missing `tool_call_update` completion if the model already advances to the next
/// reasoning or reply chunk without an explicit terminal update.
struct AntigravityToolCallTracker: Sendable {
    private struct OpenTool: Sendable {
        let title: String?
        let input: String?
    }

    private static let reconcilableKinds: Set<String> = ["read", "search", "fetch"]
    private var openByID: [String: OpenTool] = [:]
    private var orderedIDs: [String] = []

    mutating func reset() {
        openByID.removeAll(keepingCapacity: true)
        orderedIDs.removeAll(keepingCapacity: true)
    }

    mutating func process(
        _ delta: ProviderStreamDelta,
        pendingReplyIDs: Set<String> = []
    ) -> [ProviderStreamDelta] {
        switch delta {
        case .toolCallStarted(let id, let title, let kind, let input, _):
            if let kindLower = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               Self.reconcilableKinds.contains(kindLower) {
                if openByID[id] == nil {
                    orderedIDs.append(id)
                }
                openByID[id] = OpenTool(title: title.isEmpty ? nil : title, input: input)
            }
            return [delta]

        case .toolCallUpdated(let id, _, let status, _, _):
            if status.isTerminal {
                removeOpenTool(id: id)
            }
            return [delta]

        case .thinkingDelta, .messageDelta:
            var reconciled = drainReconcilableCompletions(excluding: pendingReplyIDs)
            reconciled.append(delta)
            return reconciled

        default:
            return [delta]
        }
    }

    mutating func drainReconcilableCompletions(excluding pendingReplyIDs: Set<String> = []) -> [ProviderStreamDelta] {
        guard !orderedIDs.isEmpty else { return [] }
        var completions: [ProviderStreamDelta] = []
        var remainingIDs: [String] = []
        remainingIDs.reserveCapacity(orderedIDs.count)

        for id in orderedIDs {
            guard let info = openByID[id] else { continue }
            if pendingReplyIDs.contains(id) {
                remainingIDs.append(id)
                continue
            }
            openByID.removeValue(forKey: id)
            completions.append(.toolCallUpdated(
                id: id,
                title: info.title,
                status: .outputAvailable,
                input: info.input,
                output: nil
            ))
        }
        orderedIDs = remainingIDs
        return completions
    }

    private mutating func removeOpenTool(id: String) {
        guard openByID.removeValue(forKey: id) != nil else { return }
        orderedIDs.removeAll { $0 == id }
    }
}

private actor ConfigOptionCollector {
    var latestConfigOptions: JSONValue?
    var latestAvailableCommands: [ProviderSlashCommandDescriptor] = []

    func record(configOptions: JSONValue) {
        latestConfigOptions = configOptions
    }

    func record(availableCommands: [ProviderSlashCommandDescriptor]) {
        latestAvailableCommands = availableCommands
    }
}

// MARK: - Antigravity Session

final class AntigravitySession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    private(set) var sessionID: String = ""

    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private let stateActor: AntigravitySessionActor

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        profileDirectory: URL? = nil,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?,
        onSlashCommandsUpdated: (@Sendable ([ProviderSlashCommandDescriptor]) -> Void)? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.stateActor = AntigravitySessionActor(
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            profileDirectory: profileDirectory,
            runtimeMode: initialRuntimeMode,
            modelSelection: initialModelSelection,
            onSlashCommandsUpdated: onSlashCommandsUpdated
        )
    }

    func connect(resumeSessionID: String?) async throws {
        let sid = try await stateActor.connect(resumeSessionID: resumeSessionID)
        self.sessionID = sid
    }

    func connectFork(sourceSessionID: String) async throws -> Bool {
        if let sid = try await stateActor.connectFork(sourceSessionID: sourceSessionID) {
            self.sessionID = sid
            return true
        }
        return false
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await stateActor.sendPrompt(
            prompt,
            attachments: attachments,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            onDelta: onDelta
        )
    }

    func steer(_ prompt: String) async throws {
        try await stateActor.steer(prompt, attachments: [])
    }

    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {
        try await stateActor.steer(prompt, attachments: attachments)
    }

    func interrupt() async throws {
        try await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        await stateActor.respondToPermission(requestID: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        await stateActor.respondToUserInput(requestID: requestID, answers: answers)
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        try await stateActor.updateModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }

    static func buildPromptBlocks(prompt: String, attachments: [ChatAttachment]) throws -> [JSONValue] {
        try AntigravitySessionActor.buildPromptBlocks(prompt: prompt, attachments: attachments)
    }
}

private actor AntigravitySessionActor {
    private enum PendingReply {
        case permission(CheckedContinuation<RuntimeRequestDecision, Never>)
        case userInput(CheckedContinuation<[String: [String]], Never>)
    }

    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private let profileDirectory: URL?
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var agentVersion: SemVer?
    private var steersWithPrompt = true
    private var sessionID: String?
    private var rpc: JSONRPCConnection?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var pendingSlashCommands: [ProviderSlashCommandDescriptor] = []
    private let onSlashCommandsUpdated: (@Sendable ([ProviderSlashCommandDescriptor]) -> Void)?
    private var pendingReplies: [String: PendingReply] = [:]
    private var isThinking = false
    private var thinkingStart: Date?
    private var sessionConfigModelIDs: [String] = []
    private var sessionCatalogModelIDs: [String] = []
    private var sessionHasThoughtLevelOption: Bool = true
    private var promptGeneration: UInt64 = 0
    private var activePromptSlot: (generation: UInt64, task: Task<Result<JSONValue, Error>, Never>)?
    private var turnCancelled = false
    private var trackedSubagentLaunches: [String: AntigravitySubagentSupport.LaunchDescriptor] = [:]
    private var emittedSubagentSnapshots: [String: AntigravitySubagentSupport.ScannedSubagentSnapshot] = [:]
    private var emittedSwarmBoardState: SwarmBoardState?
    private var pendingSwarmBoardState: SwarmBoardState?
    private var preExistingChildTranscriptSizes: [String: Int64] = [:]
    private var subagentPollTask: Task<Void, Never>?
    private var suppressedTaskStepToolCallIDs: Set<String> = []
    private var toolCallTracker = AntigravityToolCallTracker()

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        profileDirectory: URL? = nil,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onSlashCommandsUpdated: (@Sendable ([ProviderSlashCommandDescriptor]) -> Void)? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.profileDirectory = profileDirectory
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
        self.onSlashCommandsUpdated = onSlashCommandsUpdated
    }

    func connect(resumeSessionID: String?) async throws -> String {
        let process = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: .agy, process: process)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] _ in
                Task { await self?.drainPendingReplies() }
            }
        )
        self.rpc = conn

        let initResult = try await conn.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
        let versionStr = initResult["agentInfo"]?["version"]?.stringValue
        try AntigravityDriver.validateVersion(versionStr)
        let parsedVer = SemVer.parse(versionStr)
        self.agentVersion = parsedVer
        if let parsedVer {
            self.steersWithPrompt = parsedVer >= AntigravityDriver.promptSteeringVersion
        }

        let resolvedSessionID: String
        let sessionResult: JSONValue
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            if let resumed = try? await conn.request(
                method: "session/resume",
                params: .object([
                    "sessionId": .string(resume),
                    "cwd": .string(cwd.path),
                    "mcpServers": .array([]),
                ])
            ) {
                sessionResult = resumed
                resolvedSessionID = resumed["sessionId"]?.stringValue ?? resume
            } else {
                let loaded = try await conn.request(
                    method: "session/load",
                    params: .object([
                        "sessionId": .string(resume),
                        "cwd": .string(cwd.path),
                        "mcpServers": .array([]),
                    ])
                )
                sessionResult = loaded
                resolvedSessionID = loaded["sessionId"]?.stringValue ?? resume
            }
        } else {
            let created = try await conn.request(
                method: "session/new",
                params: .object([
                    "cwd": .string(cwd.path),
                    "mcpServers": .array([]),
                ])
            )
            guard let sid = created["sessionId"]?.stringValue, !sid.isEmpty else {
                throw ProviderDriverError.protocolError(.agy, detail: "session/new returned no sessionId")
            }
            sessionResult = created
            resolvedSessionID = sid
        }
        self.sessionID = resolvedSessionID
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resume.isEmpty,
           let profileDirectory {
            self.preExistingChildTranscriptSizes = AntigravitySubagentSupport.captureExistingChildTranscriptSizes(
                profileDirectory: profileDirectory,
                rootSessionID: resolvedSessionID
            )
            if let boardState = AntigravitySubagentSupport.scanSwarmBoardState(
                profileDirectory: profileDirectory,
                rootSessionID: resolvedSessionID,
                finalize: true
            ), boardState != emittedSwarmBoardState {
                if let onDelta = activeDeltaHandler {
                    pendingSwarmBoardState = nil
                    emittedSwarmBoardState = boardState
                    onDelta(.swarmBoardUpdated(boardState))
                } else {
                    pendingSwarmBoardState = boardState
                }
            }
        } else {
            self.preExistingChildTranscriptSizes = [:]
            self.emittedSwarmBoardState = nil
            self.pendingSwarmBoardState = nil
        }
        recordSessionCatalogMetadata(from: sessionResult)

        if let modelSelection {
            try await applyModelSelection(modelSelection, on: conn, sessionID: resolvedSessionID)
        }
        return resolvedSessionID
    }

    func connectFork(sourceSessionID: String) async throws -> String? {
        let process = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: .agy, process: process)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] _ in
                Task { await self?.drainPendingReplies() }
            }
        )
        self.rpc = conn

        let initResult = try await conn.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
        let versionStr = initResult["agentInfo"]?["version"]?.stringValue
        try AntigravityDriver.validateVersion(versionStr)
        let parsedVer = SemVer.parse(versionStr)
        self.agentVersion = parsedVer
        if let parsedVer {
            self.steersWithPrompt = parsedVer >= AntigravityDriver.promptSteeringVersion
        }

        let forkCap = initResult["agentCapabilities"]?["sessionCapabilities"]?["fork"]
        guard let forkCap, !forkCap.isNull else {
            return nil
        }
        guard let forked = try? await conn.request(
            method: "session/fork",
            params: .object([
                "sessionId": .string(sourceSessionID),
                "cwd": .string(cwd.path),
                "mcpServers": .array([]),
            ])
        ),
        let sid = forked["sessionId"]?.stringValue,
        !sid.isEmpty else {
            return nil
        }
        self.sessionID = sid
        self.preExistingChildTranscriptSizes = [:]
        self.emittedSwarmBoardState = nil
        self.pendingSwarmBoardState = nil
        recordSessionCatalogMetadata(from: forked)
        if let modelSelection {
            try await applyModelSelection(modelSelection, on: conn, sessionID: sid)
        }
        return sid
    }

    private func recordSessionCatalogMetadata(from sessionResult: JSONValue) {
        if let configOptions = sessionResult["configOptions"]?.arrayValue {
            var configModels: [String] = []
            var sawThought = false
            for option in configOptions {
                let optID = (option["id"]?.stringValue ?? option["category"]?.stringValue ?? "").lowercased()
                if optID == "model" {
                    let currentValue = option["currentValue"]?.stringValue
                    for choice in AntigravityDriver.flattenConfigChoices(option["options"], currentValue: currentValue)
                        where choice.value != AntigravityDriver.defaultModelSentinel {
                        configModels.append(choice.value)
                    }
                } else if optID == "thought_level" {
                    sawThought = true
                }
            }
            if !configModels.isEmpty {
                sessionConfigModelIDs = configModels
            }
            if !configOptions.isEmpty {
                sessionHasThoughtLevelOption = sawThought
            }
        }
        let available = sessionResult["models"]?["availableModels"]?.arrayValue ?? []
        if !available.isEmpty {
            sessionCatalogModelIDs = available.compactMap { item in
                let id = item["modelId"]?.stringValue ?? item["id"]?.stringValue
                guard let id, !id.isEmpty, id != AntigravityDriver.defaultModelSentinel else { return nil }
                return id
            }
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(.agy)
        }
        self.runtimeMode = runtimeMode
        self.activeDeltaHandler = onDelta
        self.isThinking = false
        self.thinkingStart = nil
        self.toolCallTracker.reset()
        onDelta(.sessionStarted(sessionID: sessionID, metadata: ["version": agentVersion?.description ?? "unknown"]))
        if !pendingSlashCommands.isEmpty {
            let buffered = pendingSlashCommands
            pendingSlashCommands = []
            onDelta(.slashCommandsUpdated(buffered))
        }
        if let pendingBoard = pendingSwarmBoardState {
            pendingSwarmBoardState = nil
            if pendingBoard != emittedSwarmBoardState {
                emittedSwarmBoardState = pendingBoard
                onDelta(.swarmBoardUpdated(pendingBoard))
            }
        }

        if let modelSelection, modelSelection != self.modelSelection {
            self.modelSelection = modelSelection
            try await applyModelSelection(modelSelection, on: rpc, sessionID: sessionID)
        }

        if interactionMode == .plan {
            _ = try? await rpc.request(
                method: "session/set_mode",
                params: .object(["sessionId": .string(sessionID), "modeId": .string("plan")])
            )
        }

        let promptBlocks = try Self.buildPromptBlocks(prompt: prompt, attachments: attachments)
        turnCancelled = false
        promptGeneration &+= 1
        let initialGeneration = promptGeneration
        let initialTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
            guard let self else { return .failure(CancellationError()) }
            return await self.executeSessionPromptTask(
                rpc: rpc,
                sessionID: sessionID,
                promptBlocks: promptBlocks,
                generation: initialGeneration,
                signal: nil
            )
        }
        activePromptSlot = (initialGeneration, initialTask)

        let response: JSONValue
        do {
            response = try await withTaskCancellationHandler {
                defer { drainPendingReplies() }
                while let current = activePromptSlot {
                    let result = await current.task.value
                    if turnCancelled || Task.isCancelled {
                        activePromptSlot = nil
                        throw CancellationError()
                    }
                    if promptGeneration != current.generation {
                        // Superseded by an in-flight steer prompt; keep this turn alive for the replacement prompt.
                        continue
                    }
                    activePromptSlot = nil
                    switch result {
                    case .success(let value):
                        return value
                    case .failure(let error):
                        throw error
                    }
                }
                throw CancellationError()
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelActiveTurn()
                }
            }
        } catch {
            stopSubagentPollingAndFlush(onDelta: onDelta)
            throw error
        }
        finishThinkingIfNeeded(onDelta: onDelta)
        stopSubagentPollingAndFlush(onDelta: onDelta)
        let stopReason = response["stopReason"]?.stringValue
        if !turnCancelled && stopReason?.lowercased() != "cancelled" {
            let pendingIDs = Set(pendingReplies.keys)
            for reconciled in toolCallTracker.drainReconcilableCompletions(excluding: pendingIDs) {
                onDelta(reconciled)
            }
        }
        if let usage = AntigravityDriver.parseUsage(from: response["usage"]) {
            onDelta(.usageUpdated(usage))
        }
        onDelta(.turnCompleted(stopReason: stopReason))
    }

    func steer(_ prompt: String, attachments: [ChatAttachment] = []) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(.agy)
        }
        guard activePromptSlot != nil, !turnCancelled else {
            throw ProviderDriverError.protocolError(.agy, detail: "Turn already completed before steer could be delivered.")
        }
        promptGeneration &+= 1
        let steerGen = promptGeneration
        let needsInterruptFirst = !steersWithPrompt
        let promptBlocks = try Self.buildPromptBlocks(prompt: prompt, attachments: attachments)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let signal = ACPDispatchOnceSignal(cont)
            let steerTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
                guard let self else {
                    signal.fail(CancellationError())
                    return .failure(CancellationError())
                }
                if needsInterruptFirst {
                    try? await self.interrupt()
                }
                return await self.executeSessionPromptTask(
                    rpc: rpc,
                    sessionID: sessionID,
                    promptBlocks: promptBlocks,
                    generation: steerGen,
                    signal: signal
                )
            }
            self.activePromptSlot = (steerGen, steerTask)
        }
    }

    private func cancelActiveTurn() async {
        turnCancelled = true
        let slotTask = activePromptSlot?.task
        activePromptSlot = nil
        slotTask?.cancel()
        try? await interrupt()
        drainPendingReplies()
    }

    private func executeSessionPromptTask(
        rpc: JSONRPCConnection,
        sessionID: String,
        promptBlocks: [JSONValue],
        generation: UInt64,
        signal: ACPDispatchOnceSignal?
    ) async -> Result<JSONValue, Error> {
        defer {
            signal?.fail(CancellationError())
        }
        let maxAttempts = 8
        for attempt in 0..<maxAttempts {
            if turnCancelled || Task.isCancelled || promptGeneration != generation {
                return .failure(CancellationError())
            }
            do {
                let response = try await rpc.request(
                    method: "session/prompt",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "prompt": .array(promptBlocks),
                    ]),
                    onDispatched: {
                        signal?.succeed()
                    }
                )
                return .success(response)
            } catch {
                if attempt + 1 < maxAttempts,
                   !turnCancelled,
                   !Task.isCancelled,
                   promptGeneration == generation,
                   AntigravityDriver.isBusyPromptRPCError(error) {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    continue
                }
                signal?.fail(error)
                return .failure(error)
            }
        }
        return .failure(CancellationError())
    }

    func interrupt() async throws {
        guard let rpc, let sessionID else { return }
        _ = try? await rpc.notify(
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionID)])
        )
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) {
        if case .permission(let cont) = pendingReplies.removeValue(forKey: requestID) {
            cont.resume(returning: decision)
        }
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        if case .userInput(let cont) = pendingReplies.removeValue(forKey: requestID) {
            cont.resume(returning: answers)
        }
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        self.modelSelection = selection
        guard let rpc, let sessionID else { return }
        try await applyModelSelection(selection, on: rpc, sessionID: sessionID)
    }

    func close() async {
        subagentPollTask?.cancel()
        subagentPollTask = nil
        drainPendingReplies()
        if let rpc, let sessionID {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 1.0)
        }
        await rpc?.close()
        self.rpc = nil
    }

    private func drainPendingReplies() {
        let replies = pendingReplies
        pendingReplies.removeAll()
        for (_, reply) in replies {
            switch reply {
            case .permission(let c): c.resume(returning: .cancel)
            case .userInput(let c): c.resume(returning: [:])
            }
        }
    }

    private func applyModelSelection(_ selection: ModelSelection, on rpc: JSONRPCConnection, sessionID: String) async throws {
        let target = AntigravityDriver.resolveACPInvocationTarget(
            for: selection,
            configModelIDs: sessionConfigModelIDs,
            catalogModelIDs: sessionCatalogModelIDs,
            hasThoughtLevelOption: sessionHasThoughtLevelOption
        )
        if let primaryModel = target.configModelValue {
            var applied = false
            for candidate in (target.fallbackModelIDs.isEmpty ? [primaryModel] : target.fallbackModelIDs) {
                if let resp = try? await rpc.request(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string("model"),
                        "value": .string(candidate),
                    ])
                ) {
                    recordSessionCatalogMetadata(from: resp)
                    applied = true
                    break
                }
            }
            if !applied {
                for candidate in (target.fallbackModelIDs.isEmpty ? [primaryModel] : target.fallbackModelIDs) {
                    if let resp = try? await rpc.request(
                        method: "session/set_model",
                        params: .object(["sessionId": .string(sessionID), "modelId": .string(candidate)])
                    ) {
                        recordSessionCatalogMetadata(from: resp)
                        applied = true
                        break
                    }
                }
            }
        }
        if let effort = target.thoughtLevel, !effort.isEmpty {
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string("thought_level"),
                    "value": .string(effort),
                ])
            )
        }
        for opt in selection.options {
            if opt.optionID == "model", target.configModelValue != nil {
                continue
            }
            if opt.optionID == "thought_level", target.thoughtLevel != nil {
                continue
            }
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string(opt.optionID),
                    "value": .string(opt.value),
                ])
            )
        }
    }

    private func handleNotification(method: String, params: JSONValue?) async {
        guard method == "session/update" else { return }
        var sawSwarmActivity = false
        var sawDelegatedChildActivity = false
        let deltas = AntigravityDriver.parseSessionUpdate(
            params,
            rootSessionID: sessionID,
            knownTaskStepToolCallIDs: &suppressedTaskStepToolCallIDs,
            sawSwarmActivity: &sawSwarmActivity,
            sawDelegatedChildActivity: &sawDelegatedChildActivity
        )
        for parsedDelta in deltas {
            if case .slashCommandsUpdated(let cmds) = parsedDelta {
                onSlashCommandsUpdated?(cmds)
                if activeDeltaHandler == nil {
                    pendingSlashCommands = cmds
                }
            }
            guard let onDelta = activeDeltaHandler else { continue }
            let pendingIDs = Set(pendingReplies.keys)
            for delta in toolCallTracker.process(parsedDelta, pendingReplyIDs: pendingIDs) {
                switch delta {
                case .thinkingDelta:
                    if !isThinking {
                        isThinking = true
                        thinkingStart = Date()
                    }
                    onDelta(delta)
                case .messageDelta, .taskStepsUpdated:
                    finishThinkingIfNeeded(onDelta: onDelta)
                    onDelta(delta)
                case .toolCallStarted:
                    finishThinkingIfNeeded(onDelta: onDelta)
                    onDelta(delta)
                    if sawSwarmActivity {
                        startSubagentPollingIfNeeded()
                    }
                case .toolCallUpdated:
                    onDelta(delta)
                    if sawSwarmActivity {
                        startSubagentPollingIfNeeded()
                    }
                case .subagentUpdated(let payload):
                    finishThinkingIfNeeded(onDelta: onDelta)
                    recordTrackedSubagentLaunch(payload)
                    onDelta(delta)
                    startSubagentPollingIfNeeded()
                default:
                    onDelta(delta)
                }
            }
        }
        if (sawSwarmActivity || sawDelegatedChildActivity), activeDeltaHandler != nil {
            startSubagentPollingIfNeeded()
        }
    }

    private func recordTrackedSubagentLaunch(_ payload: SubagentUpdatePayload) {
        let existing = trackedSubagentLaunches[payload.subagentID]
        trackedSubagentLaunches[payload.subagentID] = AntigravitySubagentSupport.LaunchDescriptor(
            subagentID: payload.subagentID,
            parentToolCallID: payload.parentToolCallID ?? existing?.parentToolCallID ?? payload.subagentID,
            role: payload.role ?? existing?.role,
            agentType: payload.agentType ?? existing?.agentType,
            modelID: payload.modelID ?? existing?.modelID,
            prompt: payload.prompt ?? existing?.prompt,
            title: payload.title ?? existing?.title,
            childSessionID: payload.childSessionID ?? existing?.childSessionID,
            resultText: payload.resultText ?? existing?.resultText,
            isSwarm: payload.agentType == "swarm" || (existing?.isSwarm ?? false)
        )
    }

    private func startSubagentPollingIfNeeded() {
        guard subagentPollTask == nil, profileDirectory != nil, sessionID != nil else { return }
        subagentPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { break }
                await self?.pollSubagentTranscriptsOnce(finalize: false)
            }
        }
    }

    private func stopSubagentPollingAndFlush(onDelta: @Sendable (ProviderStreamDelta) -> Void) {
        subagentPollTask?.cancel()
        subagentPollTask = nil
        emitScannedSubagentSnapshots(finalize: true, onDelta: onDelta)
    }

    private func pollSubagentTranscriptsOnce(finalize: Bool) {
        guard let onDelta = activeDeltaHandler else { return }
        emitScannedSubagentSnapshots(finalize: finalize, onDelta: onDelta)
    }

    private func emitScannedSubagentSnapshots(finalize: Bool, onDelta: @Sendable (ProviderStreamDelta) -> Void) {
        guard let profileDirectory, let rootSessionID = sessionID else { return }
        let snapshots = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDirectory,
            rootSessionID: rootSessionID,
            knownLaunchesBySubagentID: trackedSubagentLaunches,
            finalize: finalize,
            preExistingChildTranscriptSizes: preExistingChildTranscriptSizes
        )
        for snap in snapshots {
            let subID = snap.update.subagentID
            if emittedSubagentSnapshots[subID] == snap { continue }
            emittedSubagentSnapshots[subID] = snap
            onDelta(.subagentUpdated(snap.update))
            onDelta(.subagentChildEvent(
                subagentID: subID,
                childSessionID: snap.update.childSessionID,
                event: .snapshot(snap.transcript)
            ))
        }
        if let boardState = AntigravitySubagentSupport.scanSwarmBoardState(
            profileDirectory: profileDirectory,
            rootSessionID: rootSessionID,
            finalize: finalize
        ), boardState != emittedSwarmBoardState {
            pendingSwarmBoardState = nil
            emittedSwarmBoardState = boardState
            onDelta(.swarmBoardUpdated(boardState))
        }
    }

    private func finishThinkingIfNeeded(onDelta: @Sendable (ProviderStreamDelta) -> Void) {
        guard isThinking else { return }
        isThinking = false
        let duration = thinkingStart.map { Date().timeIntervalSince($0) } ?? 0
        thinkingStart = nil
        onDelta(.thinkingFinished(durationSeconds: max(0, duration)))
    }

    private func handleServerRequest(id: JSONValue, method: String, params: JSONValue?) async -> JSONValue? {
        switch method {
        case "fs/read_text_file":
            let raw = ACPTransport.makeReadTextFileReply(
                id: id.foundationValue,
                params: params?.foundationObject,
                repoRoot: cwd
            )
            return JSONValue.fromAny(raw)

        case "session/request_permission":
            // Handle `interaction_*` questions as structured user input rather than permission prompts.
            if let interaction = AntigravityDriver.extractInteractionUserInput(from: params) {
                let requestID = interaction.requestID
                activeDeltaHandler?(.userInputRequested(id: requestID, title: interaction.title, questions: interaction.questions))
                let answers: [String: [String]] = await withCheckedContinuation { cont in
                    pendingReplies[requestID] = .userInput(cont)
                }
                if let chosen = answers[requestID]?.first, !chosen.isEmpty {
                    let options = params?["options"]?.arrayValue ?? []
                    let match = options.first {
                        ($0["optionId"]?.stringValue ?? $0["id"]?.stringValue) == chosen
                            || $0["name"]?.stringValue == chosen
                    }
                    if let optionID = match?["optionId"]?.stringValue ?? match?["id"]?.stringValue {
                        return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(optionID)])])
                    }
                }
                return .object(["outcome": .object(["outcome": .string("cancelled")])])
            }

            return await handlePermissionRequest(params: params)

        case "elicitation/create":
            guard let form = AntigravityDriver.parseAskQuestionElicitationForm(from: params) else {
                return .object(["action": .string("cancel")])
            }
            let requestID = "elicit-\(UUID().uuidString)"
            activeDeltaHandler?(.userInputRequested(id: requestID, title: form.title, questions: form.questions))
            let answers: [String: [String]] = await withCheckedContinuation { cont in
                pendingReplies[requestID] = .userInput(cont)
            }
            if answers.isEmpty {
                return .object(["action": .string("cancel")])
            }
            return AntigravityDriver.buildAskQuestionElicitationResponse(form: form, answers: answers)

        default:
            return nil
        }
    }

    private func handlePermissionRequest(params: JSONValue?) async -> JSONValue {
        let toolCall = params?["toolCall"]
        let options = params?["options"]?.arrayValue ?? []
        let paramsObj = params?.foundationObject

        switch runtimeMode {
        case .disabled:
            return selectOutcome(options: options, preferredKinds: ["reject_once", "reject_always"], allow: false)
        case .readOnly:
            let decision = ACPTransport.evaluateReadOnlyPermission(params: paramsObj, repoRoot: cwd)
            return selectOutcome(
                options: options,
                preferredKinds: decision.isAllowed ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"],
                allow: decision.isAllowed
            )
        case .fullAccess:
            return selectOutcome(options: options, preferredKinds: ["allow_always", "allow_once"], allow: true)
        case .autoAcceptEdits:
            let kind = toolCall?["kind"]?.stringValue?.lowercased() ?? ""
            if kind == "edit" || kind == "write" || kind == "read" || kind == "search" {
                return selectOutcome(options: options, preferredKinds: ["allow_once", "allow_always"], allow: true)
            }
            fallthrough
        case .approvalRequired:
            let reqID = toolCall?["toolCallId"]?.stringValue ?? "perm-\(UUID().uuidString)"
            let title = toolCall?["title"]?.stringValue ?? "Permission Required"
            let kind = toolCall?["kind"]?.stringValue
            let rawInput = toolCall?["rawInput"]
            let rawCmd = rawInput?["CommandLine"]?.stringValue ?? rawInput?["command"]?.stringValue
            let detail = rawInput?.compactText(maxChars: 800)
            let locations = (toolCall?["locations"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }
            activeDeltaHandler?(.permissionRequested(
                id: reqID,
                title: title,
                kind: kind,
                detail: detail,
                rawCommand: rawCmd,
                targetPaths: locations
            ))
            let decision: RuntimeRequestDecision = await withCheckedContinuation { cont in
                pendingReplies[reqID] = .permission(cont)
            }
            switch decision {
            case .allowOnce, .submitAnswers:
                return selectOutcome(options: options, preferredKinds: ["allow_once", "allow_always"], allow: true)
            case .allowAlways:
                return selectOutcome(options: options, preferredKinds: ["allow_always", "allow_once"], allow: true)
            case .denyOnce:
                return selectOutcome(options: options, preferredKinds: ["reject_once", "reject_always"], allow: false)
            case .denyAlways:
                return selectOutcome(options: options, preferredKinds: ["reject_always", "reject_once"], allow: false)
            case .cancel:
                return .object(["outcome": .object(["outcome": .string("cancelled")])])
            }
        }
    }

    private func selectOutcome(options: [JSONValue], preferredKinds: [String], allow: Bool) -> JSONValue {
        for kind in preferredKinds {
            for option in options {
                if option["kind"]?.stringValue == kind,
                   let oid = option["optionId"]?.stringValue ?? option["id"]?.stringValue,
                   !oid.isEmpty {
                    return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(oid)])])
                }
            }
        }
        let keyword = allow ? "allow" : "reject"
        for option in options {
            if let oid = option["optionId"]?.stringValue ?? option["id"]?.stringValue,
               oid.lowercased().contains(keyword) {
                return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(oid)])])
            }
        }
        return .object(["outcome": .object(["outcome": .string("cancelled")])])
    }

    static func buildPromptBlocks(prompt: String, attachments: [ChatAttachment]) throws -> [JSONValue] {
        let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: prompt, attachments: attachments)
        var blocks: [JSONValue] = []
        blocks.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .text(let chunk):
                blocks.append(.object(["type": .string("text"), "text": .string(chunk)]))
            case .attachment(let att):
                switch att.kind {
                case .pastedText:
                    if let inline = att.inlineText, !inline.isEmpty {
                        blocks.append(.object(["type": .string("text"), "text": .string("[\(att.name)]\n\(inline)")]))
                    }
                case .file, .repoPath:
                    if let path = att.path {
                        let range = (att.startLine != nil && att.endLine != nil) ? ":\(att.startLine!)-\(att.endLine!)" : ""
                        blocks.append(.object(["type": .string("text"), "text": .string("@\(path)\(range)")]))
                    }
                case .image:
                    guard let path = att.path, !path.isEmpty else {
                        throw ProviderDriverError.protocolError(.agy, detail: "Missing file path for image attachment '\(att.name)'.")
                    }
                    let data: Data
                    do {
                        data = try Data(contentsOf: URL(fileURLWithPath: path))
                    } catch {
                        throw ProviderDriverError.protocolError(
                            .agy,
                            detail: "Failed to read image attachment '\(att.name)' at '\(path)': \(error.localizedDescription)"
                        )
                    }
                    let mime = att.mimeType ?? AgentAttachmentImageStore.mimeType(
                        forExtension: (path as NSString).pathExtension
                    )
                    blocks.append(.object([
                        "type": .string("image"),
                        "mimeType": .string(mime),
                        "data": .string(data.base64EncodedString()),
                    ]))
                }
            }
        }
        return blocks
    }
}

extension AntigravityDriver {
    static func isBusyPromptRPCError(_ error: Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        return lower.contains("busy")
            || lower.contains("already active")
            || lower.contains("already running")
            || lower.contains("turn in progress")
            || lower.contains("prompt in progress")
            || lower.contains("[-32000]")
    }
}
