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

    func request(method: String, params: JSONValue?, timeout: TimeInterval? = nil) async throws -> JSONValue {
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

    struct InteractiveLoginResult: Sendable, Equatable {
        var authorizationURL: String?
        var succeeded: Bool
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

    private func checkAuthTokenOrKeyPresent(config: ProviderInstanceConfig) -> Bool {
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
            let globalCreds = URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/oauth_creds.json")
            return FileManager.default.fileExists(atPath: globalCreds.path)
        case .oauthPersonal, .cliLogin, .none:
            let profile = profileDirectory(for: config)
            let tokenFile = profile.appendingPathComponent("antigravity-acp/acp_token.json")
            if FileManager.default.fileExists(atPath: tokenFile.path) {
                return true
            }
            let globalCreds = URL(fileURLWithPath: userHome).appendingPathComponent(".gemini/oauth_creds.json")
            return FileManager.default.fileExists(atPath: globalCreds.path)
        }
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

        var capturedURL: String?
        var codeTask: Task<Void, Never>?
        for await lineData in proc.lines {
            let text = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("https://accounts.google.com/"), capturedURL == nil {
                capturedURL = text
                onAuthorizationURL(text)
                codeTask = Task {
                    if let code = await provideAuthCode(), !code.isEmpty {
                        try? proc.sendLine(Data(code.utf8))
                    }
                    proc.closeStdin()
                }
            }
        }
        _ = await codeTask?.value

        if capturedURL == nil,
           let fileText = try? String(contentsOf: captureFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fileText.isEmpty {
            capturedURL = fileText
            onAuthorizationURL(fileText)
        }

        let succeeded = (proc.terminationStatus ?? 1) == 0
        return InteractiveLoginResult(authorizationURL: capturedURL, succeeded: succeeded)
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
                   let update = params?["update"],
                   update["sessionUpdate"]?.stringValue == "config_option_update",
                   let opts = update["configOptions"] {
                    await collector.record(configOptions: opts)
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

        setCachedModels(models, for: config.id)
        return models
    }

    private func setCachedModels(_ models: [ProviderModelDescriptor], for instanceID: String) {
        cacheLock.lock()
        cachedModelsByInstance[instanceID] = models
        cacheLock.unlock()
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

        let session = AntigravitySession(
            executable: exe,
            arguments: Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments),
            environment: env,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        try await session.connect(resumeSessionID: resumeSessionID)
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
            ]),
            "clientInfo": .object([
                "name": .string(ACPTransport.clientName),
                "title": .string("DiffCode"),
                "version": .string(ACPTransport.clientVersion),
            ]),
        ])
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

    private static func flattenConfigChoices(_ rawOptions: JSONValue?, currentValue: String?) -> [ProviderOptionChoice] {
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

    /// Converts an ACP `ask_question` / `elicitation/create` form schema into `UserInputQuestion`s.
    static func extractAskQuestionElicitation(from params: JSONValue?) -> (title: String?, questions: [UserInputQuestion])? {
        if let mode = params?["mode"]?.stringValue, mode != "form" {
            return nil
        }
        guard let schema = params?["requestedSchema"],
              let properties = schema["properties"]?.objectValue,
              !properties.isEmpty else {
            return nil
        }
        let message = params?["message"]?.stringValue
        var questions: [UserInputQuestion] = []
        for (index, key) in properties.keys.sorted().enumerated() {
            guard let field = properties[key] else { continue }
            let fieldTitle = field["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fieldDesc = field["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptText = (fieldTitle?.isEmpty == false ? fieldTitle! : nil)
                ?? (fieldDesc?.isEmpty == false ? fieldDesc! : nil)
                ?? key
            let enumValues = field["enum"]?.arrayValue?.compactMap(\.stringValue)
                ?? field["items"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
                ?? []
            let enumNames = field["enumNames"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let options = enumValues.enumerated().map { idx, val in
                let label = idx < enumNames.count && !enumNames[idx].isEmpty ? enumNames[idx] : val
                return UserInputQuestion.Option(id: val, label: label, description: nil)
            }
            let isMulti = field["type"]?.stringValue == "array"
            let isSecret = field["format"]?.stringValue == "password"
            questions.append(UserInputQuestion(
                id: key,
                header: "Question \(index + 1)",
                question: promptText,
                isMultiSelect: isMulti,
                isSecret: isSecret,
                options: options
            ))
        }
        guard !questions.isEmpty else { return nil }
        return (message, questions)
    }

    static func parseSessionUpdate(_ params: JSONValue?) -> [ProviderStreamDelta] {
        guard let update = params?["update"],
              let kind = update["sessionUpdate"]?.stringValue else {
            return []
        }
        switch kind {
        case "agent_thought_chunk":
            if let text = update["content"]?["text"]?.stringValue {
                return [.thinkingDelta(text)]
            }
            return []
        case "agent_message_chunk":
            if let text = update["content"]?["text"]?.stringValue {
                return [.messageDelta(text)]
            }
            return []
        case "tool_call", "tool_call_update":
            let rawID = (update["toolCallId"]?.stringValue ?? update["id"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = rawID.isEmpty ? "agy-tool-\(UUID().uuidString)" : rawID
            let title = (update["title"]?.stringValue ?? update["name"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let toolKind = update["kind"]?.stringValue
            let rawStatus = update["status"]?.stringValue?.lowercased()
            let input = update["rawInput"]?.compactText()
            let output = (update["rawOutput"] ?? update["content"])?.compactText()
            if kind == "tool_call" {
                return [.toolCallStarted(id: id, title: title.isEmpty ? "tool" : title, kind: toolKind, input: input, segmentKey: toolKind)]
            } else {
                let status = mapACPToolStatus(rawStatus)
                return [.toolCallUpdated(id: id, title: title.isEmpty ? nil : title, status: status, input: input, output: output)]
            }
        case "usage_update":
            if let usage = parseUsage(from: update) {
                return [.usageUpdated(usage)]
            }
            return []
        default:
            return []
        }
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
            usedContextTokens: usedContextTokens
        )
    }

    private static func mapACPToolStatus(_ raw: String?) -> ToolCallStatus {
        switch raw {
        case "completed", "success", "succeeded": return .outputAvailable
        case "failed", "error": return .outputError
        case "denied", "rejected": return .outputDenied
        case "cancelled", "canceled": return .cancelled
        case "pending": return .inputStreaming
        default: return .inputAvailable
        }
    }
}

private actor ConfigOptionCollector {
    var latestConfigOptions: JSONValue?
    func record(configOptions: JSONValue) {
        latestConfigOptions = configOptions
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
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?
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
            runtimeMode: initialRuntimeMode,
            modelSelection: initialModelSelection
        )
    }

    func connect(resumeSessionID: String?) async throws {
        let sid = try await stateActor.connect(resumeSessionID: resumeSessionID)
        self.sessionID = sid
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
        try await stateActor.steer(prompt)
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
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var agentVersion: SemVer?
    private var steersWithPrompt = true
    private var sessionID: String?
    private var rpc: JSONRPCConnection?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var pendingReplies: [String: PendingReply] = [:]
    private var isThinking = false
    private var thinkingStart: Date?

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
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
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            if let resumed = try? await conn.request(
                method: "session/resume",
                params: .object([
                    "sessionId": .string(resume),
                    "cwd": .string(cwd.path),
                    "mcpServers": .array([]),
                ])
            ) {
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
            resolvedSessionID = sid
        }
        self.sessionID = resolvedSessionID

        if let modelSelection {
            try await applyModelSelection(modelSelection, on: conn, sessionID: resolvedSessionID)
        }
        return resolvedSessionID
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
        onDelta(.sessionStarted(sessionID: sessionID, metadata: ["version": agentVersion?.description ?? "unknown"]))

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

        let promptBlocks = Self.buildPromptBlocks(prompt: prompt, attachments: attachments)
        let response = try await withTaskCancellationHandler {
            defer { drainPendingReplies() }
            return try await rpc.request(
                method: "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": .array(promptBlocks),
                ])
            )
        } onCancel: {
            Task { [weak self] in
                try? await self?.interrupt()
                await self?.drainPendingReplies()
            }
        }
        finishThinkingIfNeeded(onDelta: onDelta)
        if let usage = AntigravityDriver.parseUsage(from: response["usage"]) {
            onDelta(.usageUpdated(usage))
        }
        let stopReason = response["stopReason"]?.stringValue
        onDelta(.turnCompleted(stopReason: stopReason))
    }

    func steer(_ prompt: String) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(.agy)
        }
        if steersWithPrompt {
            _ = try await rpc.request(
                method: "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": .array([.object(["type": .string("text"), "text": .string(prompt)])]),
                ])
            )
        } else {
            try await interrupt()
            _ = try await rpc.request(
                method: "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": .array([.object(["type": .string("text"), "text": .string(prompt)])]),
                ])
            )
        }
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
        let effort = selection.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let modelID = AntigravityDriver.normalizedACPModelID(selection.modelID) {
            do {
                _ = try await rpc.request(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string("model"),
                        "value": .string(modelID),
                    ])
                )
            } catch {
                do {
                    _ = try await rpc.request(
                        method: "session/set_model",
                        params: .object(["sessionId": .string(sessionID), "modelId": .string(modelID)])
                    )
                } catch {
                    if let effort, !effort.isEmpty {
                        _ = try? await rpc.request(
                            method: "session/set_model",
                            params: .object([
                                "sessionId": .string(sessionID),
                                "modelId": .string("\(modelID)-\(effort.lowercased())"),
                            ])
                        )
                    }
                }
            }
        }
        if let effort, !effort.isEmpty {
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
            if opt.optionID == "model", AntigravityDriver.normalizedACPModelID(selection.modelID) != nil {
                continue
            }
            if opt.optionID == "thought_level", let effort, !effort.isEmpty {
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
        guard method == "session/update", let onDelta = activeDeltaHandler else { return }
        let deltas = AntigravityDriver.parseSessionUpdate(params)
        for delta in deltas {
            switch delta {
            case .thinkingDelta:
                if !isThinking {
                    isThinking = true
                    thinkingStart = Date()
                }
                onDelta(delta)
            case .messageDelta, .toolCallStarted:
                finishThinkingIfNeeded(onDelta: onDelta)
                onDelta(delta)
            default:
                onDelta(delta)
            }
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
            guard let form = AntigravityDriver.extractAskQuestionElicitation(from: params) else {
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
            var content: [String: JSONValue] = [:]
            for q in form.questions {
                let vals = answers[q.id] ?? []
                if q.isMultiSelect {
                    content[q.id] = .array(vals.map { .string($0) })
                } else if let first = vals.first {
                    content[q.id] = .string(first)
                }
            }
            return .object(["action": .string("accept"), "content": .object(content)])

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

    private static func buildPromptBlocks(prompt: String, attachments: [ChatAttachment]) -> [JSONValue] {
        var blocks: [JSONValue] = [.object(["type": .string("text"), "text": .string(prompt)])]
        for att in attachments {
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
                if let path = att.path,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                    let mime = att.mimeType ?? "image/png"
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
