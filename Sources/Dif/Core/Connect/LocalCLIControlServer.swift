import CryptoKit
import Foundation
import Network
import Security

/// Runtime discovery payload written to `~/Library/Application Support/DiffCode/cli-control.json` (`0600`)
/// so the `dif` CLI can connect to the local DiffCode desktop app without requiring LAN Connect to be enabled.
struct LocalCLIControlDiscoveryFile: Codable, Equatable, Sendable {
    var version: Int = 1
    var pid: Int32
    var port: UInt16
    var url: String
    var token: String
    var startedAt: String
}

/// Decoupled Sendable bridge injecting orchestration, project, provider, diff, VCS, and UI focus operations
/// into `LocalCLIControlServer` so both the running desktop app and unit tests can host the control server.
struct LocalCLIControlBridge: Sendable {
    var orchestration: OrchestrationEngine
    var serverVersion: String
    var listProjects: @Sendable () async -> [ConnectProjectSummary]
    var listProviders: @Sendable () async -> [ProviderHealthStatus]
    var listProviderConfigs: @Sendable () async -> [ProviderInstanceConfig]
    var listModels: @Sendable (_ provider: T3ProviderKind?, _ instanceID: String?) async -> [ProviderModelDescriptor]
    var getTurnDiff: @Sendable (_ threadID: UUID, _ fromTurnCount: Int, _ toTurnCount: Int) async -> ConnectTurnDiffResult
    var getFullThreadDiff: @Sendable (_ threadID: UUID, _ toTurnCount: Int) async -> ConnectTurnDiffResult
    var focusThread: @Sendable (_ threadID: UUID) async -> Bool
    var vcsStatus: @Sendable (_ cwd: String) async throws -> JSONValue
    var vcsRefs: @Sendable (_ cwd: String) async throws -> JSONValue
    var defaultModelSelection: @Sendable () async -> ModelSelection
    var defaultRuntimeMode: @Sendable (_ provider: T3ProviderKind) async -> RuntimeMode
    var isCLISkillDisabled: @Sendable () async -> Bool
}

enum LocalCLIControlError: Error, LocalizedError, Sendable {
    case disabledInAppStore
    case listenerFailed(String)
    case httpError(status: Int, code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .disabledInAppStore:
            return "Local CLI control server is unavailable in the Mac App Store edition."
        case .listenerFailed(let detail):
            return "Local CLI control server failed to listen: \(detail)"
        case .httpError(_, _, let message):
            return message
        }
    }
}

/// Loopback-only (`127.0.0.1`) HTTP control server powering the `dif` CLI.
///
/// Threat model & security invariants enforced on the server:
/// - Trust boundary: `cli-control.json` (`0600`) enables local human/external terminal CLI access under the
///   same macOS user account; because macOS does not isolate same-UID processes from reading user-owned files
///   without an OS sandbox, DiffCode-managed agent processes receive per-thread scoped tokens (`dif_th_*`)
///   and `dif-cli` refuses token/URL/thread overrides when running with a scoped agent token.
/// 1. Every request requires a valid Bearer token (admin token or per-thread scoped token).
/// 2. Per-thread tokens lock `callerThreadID` immutably to the spawning agent's thread.
/// 3. Recursive child-session creation is forbidden: a child session cannot spawn another child session.
/// 4. Permission ceiling: a child session's `runtimeMode` can never exceed its parent's `runtimeMode`,
///    and an agent cannot dispatch messages into a target session whose `runtimeMode` exceeds its own.
/// 5. Creator-only cancellation & control: an agent can only cancel/stop/delete, interrupt (`restart`/`steer`),
///    or override model/provider on child sessions that it itself created.
actor LocalCLIControlServer {
    static let defaultDiscoveryURL: URL = DiffCodeStoragePaths.appSupportDirectoryURL
        .appendingPathComponent("cli-control.json")

    private static let maxConnections = 64
    private static let maxRequestHeaderBytes = 64 * 1024
    private static let maxRequestBodyBytes = 4 * 1024 * 1024
    private static let requestReadTimeoutSeconds: Double = 15
    private static let responseWriteTimeoutSeconds: Double = 5

    private struct CallerIdentity: Sendable {
        var threadID: UUID?
        var isPerThreadToken: Bool
    }

    private let bridge: LocalCLIControlBridge
    private let discoveryFileURL: URL?
    private let adminToken: String
    private var threadTokensByID: [UUID: String] = [:]
    private var threadIDsByToken: [String: UUID] = [:]
    private let queue = DispatchQueue(label: "com.nanshanbei.DiffCode.LocalCLIControlServer", qos: .userInitiated)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var activeConnections: [UUID: NWConnection] = [:]
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]

    init(
        bridge: LocalCLIControlBridge,
        discoveryFileURL: URL? = LocalCLIControlServer.defaultDiscoveryURL,
        adminToken: String? = nil
    ) {
        self.bridge = bridge
        self.discoveryFileURL = discoveryFileURL
        self.adminToken = adminToken ?? Self.generateRandomToken()
    }

    var listeningPort: UInt16 { boundPort }
    var baseURLString: String? { boundPort > 0 ? "http://127.0.0.1:\(boundPort)" : nil }
    var currentAdminToken: String { adminToken }

    /// Starts the strictly loopback (`127.0.0.1`) HTTP listener and writes the `0600` discovery file.
    @discardableResult
    func start(port: UInt16 = 0) async throws -> UInt16 {
        guard !AppEnvironment.isAppStore else {
            throw LocalCLIControlError.disabledInAppStore
        }
        if boundPort > 0, listener != nil {
            return boundPort
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        )

        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class ResumeGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
            }
            let guardBox = ResumeGuard()
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if guardBox.claim() {
                        continuation.resume(returning: nwListener.port?.rawValue ?? port)
                    }
                case .failed(let error):
                    if guardBox.claim() {
                        continuation.resume(throwing: LocalCLIControlError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    if guardBox.claim() {
                        continuation.resume(throwing: LocalCLIControlError.listenerFailed("Cancelled"))
                    }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task {
                    await self.accept(connection)
                }
            }
            nwListener.start(queue: queue)
        }

        self.boundPort = readyPort
        writeDiscoveryFileIfConfigured(port: readyPort)
        return readyPort
    }

    /// Stops the listener, cancels all in-flight connection tasks, closes sockets, and removes our discovery file.
    func stop() {
        listener?.cancel()
        listener = nil
        for (_, task) in connectionTasks {
            task.cancel()
        }
        connectionTasks.removeAll()
        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
        boundPort = 0
        removeDiscoveryFileIfOwned()
    }

    /// Revokes and releases any per-thread scoped token associated with a deleted thread.
    func revokeToken(forThreadID threadID: UUID) {
        if let token = threadTokensByID.removeValue(forKey: threadID) {
            threadIDsByToken.removeValue(forKey: token)
        }
    }

    /// Returns a stable per-thread environment dictionary to inject into every spawned provider process.
    func environmentForThread(threadID: UUID, projectID: UUID?) -> [String: String] {
        guard boundPort > 0 else { return [:] }
        let token = scopedToken(forThreadID: threadID)
        var env: [String: String] = [
            "DIF_CONTROL_URL": "http://127.0.0.1:\(boundPort)",
            "DIF_CONTROL_TOKEN": token,
            "DIF_THREAD_ID": threadID.uuidString,
        ]
        if let projectID {
            env["DIF_PROJECT_ID"] = projectID.uuidString
        }
        if let resourcePath = Bundle.main.resourcePath {
            let bundledDif = (resourcePath as NSString).appendingPathComponent("dif")
            if FileManager.default.isExecutableFile(atPath: bundledDif) {
                env["DIF_BIN"] = bundledDif
            }
        }
        return env
    }

    /// Returns or issues a deterministic per-thread bearer token for `threadID`.
    func scopedToken(forThreadID threadID: UUID) -> String {
        if let existing = threadTokensByID[threadID] {
            return existing
        }
        let token = "dif_th_" + Self.generateRandomToken()
        threadTokensByID[threadID] = token
        threadIDsByToken[token] = threadID
        return token
    }

    // MARK: - Discovery File

    private func writeDiscoveryFileIfConfigured(port: UInt16) {
        guard let url = discoveryFileURL else { return }
        let payload = LocalCLIControlDiscoveryFile(
            version: 1,
            pid: ProcessInfo.processInfo.processIdentifier,
            port: port,
            url: "http://127.0.0.1:\(port)",
            token: adminToken,
            startedAt: ConnectAuthService.isoString(Date())
        )
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload) else { return }

        // Atomically create a 0600 temp file and rename over the target so the token is never world-readable.
        let tmpPath = dir.appendingPathComponent(".cli-control.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).tmp").path
        let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 {
                    writeOK = false
                    break
                }
                offset += n
                remaining -= n
            }
        }
        _ = Darwin.fchmod(fd, 0o600)
        _ = Darwin.close(fd)
        if writeOK {
            if Darwin.rename(tmpPath, url.path) != 0 {
                _ = Darwin.unlink(tmpPath)
            }
        } else {
            _ = Darwin.unlink(tmpPath)
        }
    }

    private func removeDiscoveryFileIfOwned() {
        guard let url = discoveryFileURL,
              let data = try? Data(contentsOf: url),
              let existing = try? JSONDecoder().decode(LocalCLIControlDiscoveryFile.self, from: data),
              existing.pid == ProcessInfo.processInfo.processIdentifier else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func generateRandomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    // MARK: - Connection Loop

    private func accept(_ connection: NWConnection) {
        guard activeConnections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let connID = UUID()
        activeConnections[connID] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task {
                    await self?.removeConnection(connID)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.serveConnection(connID: connID, connection: connection)
        }
        connectionTasks[connID] = task
    }

    private func removeConnection(_ id: UUID) {
        activeConnections.removeValue(forKey: id)
        if let task = connectionTasks.removeValue(forKey: id) {
            task.cancel()
        }
    }

    private enum ReceiveChunkResult: Sendable {
        case data(Data)
        case eof
        case timeout
    }

    /// Reads one chunk with a non-deadlocking timer fallback (does not block waiting for an uncancelled `NWConnection.receive`).
    private func receiveChunk(from connection: NWConnection, timeoutSeconds: Double) async -> ReceiveChunkResult {
        final class ResumeOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private var timer: DispatchWorkItem?
            func setTimer(_ item: DispatchWorkItem) {
                lock.lock()
                if resumed {
                    item.cancel()
                } else {
                    timer = item
                }
                lock.unlock()
            }
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return false }
                resumed = true
                timer?.cancel()
                timer = nil
                return true
            }
        }
        let guardBox = ResumeOnce()
        return await withCheckedContinuation { continuation in
            let timer = DispatchWorkItem {
                if guardBox.claim() {
                    continuation.resume(returning: .timeout)
                }
            }
            guardBox.setTimer(timer)
            queue.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timer)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                guard guardBox.claim() else { return }
                if error != nil {
                    continuation.resume(returning: .eof)
                    return
                }
                if let data, !data.isEmpty {
                    continuation.resume(returning: .data(data))
                    return
                }
                if isComplete {
                    continuation.resume(returning: .eof)
                    return
                }
                continuation.resume(returning: .data(Data()))
            }
        }
    }

    private static func isWaitableRequest(_ request: ParsedHTTPRequest) -> Bool {
        guard request.method.uppercased() == "POST" else { return false }
        let segments = rawPathSegments(from: request.target)
        guard segments.count >= 4, segments[0] == "api", segments[1] == "cli", segments[2] == "sessions" else {
            return false
        }
        let last = segments.last ?? ""
        return last == "wait" || last == "send" || last == "spawn" || last == "create"
    }

    /// Runs `handleHTTPRequest` with structured cancellation propagation and, for waitable endpoints,
    /// watches `connection` for peer disconnect so `Ctrl-C` on `dif session wait` aborts `waitUntilIdle` promptly.
    private func handleRequestWithDisconnectWatcher(
        _ request: ParsedHTTPRequest,
        on connection: NWConnection
    ) async -> ConnectHTTPResponsePayload? {
        let requestTask = Task<ConnectHTTPResponsePayload, Never> {
            await self.handleHTTPRequest(request)
        }
        let watchEOF = Self.isWaitableRequest(request)
        if watchEOF {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    requestTask.cancel()
                }
            }
        }
        return await withTaskCancellationHandler {
            let response = await requestTask.value
            return requestTask.isCancelled ? nil : response
        } onCancel: {
            requestTask.cancel()
        }
    }

    private func serveConnection(connID: UUID, connection: NWConnection) async {
        defer {
            connection.cancel()
            activeConnections.removeValue(forKey: connID)
            connectionTasks.removeValue(forKey: connID)
        }
        var buffer = Data()
        let readDeadline = Date().addingTimeInterval(Self.requestReadTimeoutSeconds)
        while !Task.isCancelled {
            let remaining = readDeadline.timeIntervalSinceNow
            guard remaining > 0 else {
                let payload = jsonErrorResponse(status: 408, code: "request_timeout", message: "Timed out waiting for request.")
                _ = await sendHTTPResponse(payload, on: connection)
                return
            }
            switch await receiveChunk(from: connection, timeoutSeconds: remaining) {
            case .eof:
                return
            case .timeout:
                let payload = jsonErrorResponse(status: 408, code: "request_timeout", message: "Timed out waiting for request.")
                _ = await sendHTTPResponse(payload, on: connection)
                return
            case .data(let chunk):
                if !chunk.isEmpty {
                    buffer.append(chunk)
                }
            }
            if buffer.count > Self.maxRequestHeaderBytes + Self.maxRequestBodyBytes {
                let payload = jsonErrorResponse(status: 413, code: "payload_too_large", message: "Request exceeds maximum allowed size.")
                _ = await sendHTTPResponse(payload, on: connection)
                return
            }
            switch HTTPRequestParser.parseIncremental(
                from: buffer,
                maxHeaderBytes: Self.maxRequestHeaderBytes,
                maxBodyBytes: Self.maxRequestBodyBytes
            ) {
            case .incomplete:
                continue
            case .invalid(let status, let reason):
                let payload = jsonErrorResponse(status: status, code: "bad_request", message: reason)
                _ = await sendHTTPResponse(payload, on: connection)
                return
            case .parsed(let request, let consumedBytes):
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumedBytes))
                guard let response = await handleRequestWithDisconnectWatcher(request, on: connection),
                      !Task.isCancelled else {
                    return
                }
                _ = await sendHTTPResponse(response, on: connection)
                return
            }
        }
    }

    private func sendHTTPResponse(_ payload: ConnectHTTPResponsePayload, on connection: NWConnection) async -> Bool {
        var headers = payload.headers
        headers["Content-Length"] = "\(payload.body.count)"
        headers["Connection"] = "close"
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json; charset=utf-8"
        }
        var raw = "HTTP/1.1 \(payload.status) \(Self.reasonPhrase(for: payload.status))\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) {
            raw += "\(k): \(v)\r\n"
        }
        raw += "\r\n"
        var data = Data(raw.utf8)
        data.append(payload.body)
        let sendData = data
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    connection.send(content: sendData, completion: .contentProcessed { error in
                        continuation.resume(returning: error == nil)
                    })
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: UInt64(Self.responseWriteTimeoutSeconds * 1_000_000_000))
                } catch {
                    return false
                }
                connection.cancel()
                return false
            }
            let ok = await group.next() ?? false
            group.cancelAll()
            return ok
        }
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "Error"
        }
    }

    // MARK: - Auth & Routing

    private func authenticate(_ req: ParsedHTTPRequest) throws -> CallerIdentity {
        guard let authHeader = req.headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              authHeader.lowercased().hasPrefix("bearer ") else {
            throw LocalCLIControlError.httpError(
                status: 401,
                code: "unauthorized",
                message: "Missing Authorization Bearer token."
            )
        }
        let provided = String(authHeader.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provided.isEmpty else {
            throw LocalCLIControlError.httpError(
                status: 401,
                code: "unauthorized",
                message: "Empty Authorization Bearer token."
            )
        }

        // Per-thread scoped token binds callerThreadID immutably.
        if let boundThreadID = threadIDsByToken[provided] {
            return CallerIdentity(threadID: boundThreadID, isPerThreadToken: true)
        }

        if Self.constantTimeEquals(provided, adminToken) {
            let headerThreadRaw = req.headers["x-dif-caller-thread-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let headerThreadRaw, !headerThreadRaw.isEmpty {
                guard let parsed = UUID(uuidString: headerThreadRaw) else {
                    throw LocalCLIControlError.httpError(
                        status: 400,
                        code: "invalid_caller_thread",
                        message: "Invalid X-Dif-Caller-Thread-ID UUID: \(headerThreadRaw)"
                    )
                }
                return CallerIdentity(threadID: parsed, isPerThreadToken: false)
            }
            return CallerIdentity(threadID: nil, isPerThreadToken: false)
        }

        throw LocalCLIControlError.httpError(
            status: 401,
            code: "unauthorized",
            message: "Invalid CLI control token."
        )
    }

    /// Splits raw percent-encoded path components from `req.target` BEFORE percent-decoding each segment once,
    /// preventing encoded `/` (`%2F`) from injecting extra path segments and preventing double percent-decoding.
    private static func rawPathSegments(from target: String) -> [String] {
        let rawPath: String
        if let qIdx = target.firstIndex(of: "?") {
            rawPath = String(target[..<qIdx])
        } else {
            rawPath = target
        }
        return rawPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { seg in
                let raw = String(seg)
                return raw.removingPercentEncoding ?? raw
            }
    }

    /// Public entry point also callable directly in unit tests without opening TCP sockets.
    func handleHTTPRequest(_ req: ParsedHTTPRequest) async -> ConnectHTTPResponsePayload {
        do {
            let caller = try authenticate(req)
            // If called from an agent thread and the built-in CLI skill is explicitly disabled, block calls.
            if caller.threadID != nil, await bridge.isCLISkillDisabled() {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "cli_control_disabled",
                    message: "DiffCode CLI control is currently disabled in Skills settings (`diffcode-cli`)."
                )
            }

            let segments = Self.rawPathSegments(from: req.target)
            let method = req.method.uppercased()

            // Uniformly enforce per-thread `cliControlMode == .off` and `runtimeMode == .disabled` for agent callers.
            if let callerThread = try await resolveCallerThread(caller) {
                if callerThread.cliControlMode == .off {
                    throw LocalCLIControlError.httpError(
                        status: 403,
                        code: "cli_control_disabled",
                        message: "DiffCode CLI control (`dif`) is turned off for this session. Enable the `dif` switch in the composer input panel to allow it."
                    )
                }
                if callerThread.runtimeMode == .disabled,
                   !(method == "GET" && segments == ["api", "cli", "status"]) {
                    throw LocalCLIControlError.httpError(
                        status: 403,
                        code: "permission_denied",
                        message: "DiffCode CLI operations are blocked while this session's runtimeMode is disabled."
                    )
                }
            }

            guard segments.count >= 3, segments[0] == "api", segments[1] == "cli" else {
                throw LocalCLIControlError.httpError(
                    status: 404,
                    code: "not_found",
                    message: "Unknown CLI control endpoint: \(method) \(req.path)"
                )
            }

            let resource = segments[2]
            let tail = Array(segments.dropFirst(3))

            switch (method, resource, tail.count) {
            case ("GET", "status", 0):
                return try await handleStatus(caller: caller)

            case ("GET", "capabilities", 0):
                return try await handleCapabilities(query: req.queryItems, caller: caller)

            case ("GET", "providers", 0):
                return try await handleProviders()

            case ("GET", "models", 0):
                return try await handleModels(query: req.queryItems)

            case ("GET", "projects", 0):
                return try await handleProjectsList(caller: caller)

            case ("GET", "projects", 1):
                if tail[0] == "show", let ref = req.queryItems["ref"] {
                    return try await handleProjectShow(projectRef: ref, caller: caller)
                }
                return try await handleProjectShow(projectRef: tail[0], caller: caller)

            case ("GET", "sessions", 0):
                return try await handleSessionsList(query: req.queryItems, caller: caller)

            case ("POST", "sessions", 1) where tail[0] == "spawn" || tail[0] == "create":
                return try await handleSessionSpawn(body: req.body, caller: caller)

            case ("POST", "sessions", 1) where tail[0] == "wait":
                return try await handleSessionsWait(body: req.body, caller: caller)

            case ("GET", "sessions", 1):
                return try await handleSessionShow(sessionRef: tail[0], caller: caller)

            case ("DELETE", "sessions", 1):
                return try await handleSessionDelete(sessionRef: tail[0], caller: caller)

            case ("GET", "sessions", 2):
                let ref = tail[0]
                switch tail[1] {
                case "messages":
                    return try await handleSessionMessages(sessionRef: ref, query: req.queryItems, caller: caller)
                case "output":
                    return try await handleSessionOutput(sessionRef: ref, query: req.queryItems, caller: caller)
                case "diff":
                    return try await handleSessionDiff(sessionRef: ref, query: req.queryItems, caller: caller)
                case "children":
                    return try await handleSessionChildren(sessionRef: ref, caller: caller)
                default:
                    break
                }

            case ("POST", "sessions", 2):
                let ref = tail[0]
                switch tail[1] {
                case "send":
                    return try await handleSessionSend(sessionRef: ref, body: req.body, caller: caller)
                case "wait":
                    return try await handleSingleSessionWait(sessionRef: ref, body: req.body, caller: caller)
                case "cancel", "stop", "interrupt":
                    return try await handleSessionCancel(sessionRef: ref, body: req.body, caller: caller)
                case "rename":
                    return try await handleSessionRename(sessionRef: ref, body: req.body, caller: caller)
                case "runtime-mode":
                    return try await handleSessionSetRuntimeMode(sessionRef: ref, body: req.body, caller: caller)
                case "focus":
                    return try await handleSessionFocus(sessionRef: ref, caller: caller)
                default:
                    break
                }

            case ("GET", "vcs", 1) where tail[0] == "status":
                return try await handleVCSStatus(query: req.queryItems, caller: caller)

            case ("GET", "vcs", 1) where tail[0] == "refs":
                return try await handleVCSRefs(query: req.queryItems, caller: caller)

            default:
                break
            }

            throw LocalCLIControlError.httpError(
                status: 404,
                code: "not_found",
                message: "Unknown CLI control endpoint: \(method) \(req.path)"
            )
        } catch let cliError as LocalCLIControlError {
            if case let .httpError(status, code, message) = cliError {
                return jsonErrorResponse(status: status, code: code, message: message)
            }
            return jsonErrorResponse(status: 500, code: "internal_error", message: cliError.localizedDescription)
        } catch {
            return jsonErrorResponse(status: 500, code: "internal_error", message: error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func jsonResponse(status: Int = 200, _ value: JSONValue) -> ConnectHTTPResponsePayload {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return ConnectHTTPResponsePayload(
            status: status,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: body
        )
    }

    private func jsonErrorResponse(status: Int, code: String, message: String) -> ConnectHTTPResponsePayload {
        jsonResponse(status: status, .object([
            "error": .object([
                "code": .string(code),
                "message": .string(message),
            ]),
        ]))
    }

    private func decodeBodyObject(_ body: Data) throws -> [String: JSONValue] {
        guard !body.isEmpty else { return [:] }
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: body),
              case .object(let obj) = decoded else {
            throw LocalCLIControlError.httpError(
                status: 400,
                code: "invalid_json",
                message: "Request body must be a valid JSON object."
            )
        }
        return obj
    }

    private func resolveCallerThread(_ caller: CallerIdentity) async throws -> AgentThreadRecord? {
        guard let callerID = caller.threadID else { return nil }
        guard let thread = await bridge.orchestration.thread(id: callerID) else {
            throw LocalCLIControlError.httpError(
                status: 404,
                code: "caller_session_not_found",
                message: "Caller session \(callerID.uuidString) no longer exists."
            )
        }
        return thread
    }

    /// Resolves a session reference (`current`, full UUID, or unique UUID prefix) to a hydrated `AgentThreadRecord`.
    private func resolveThread(
        ref rawRef: String,
        caller: CallerIdentity
    ) async throws -> AgentThreadRecord {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalCLIControlError.httpError(status: 400, code: "missing_session_id", message: "Session ID is required.")
        }

        if trimmed.caseInsensitiveCompare("current") == .orderedSame
            || trimmed.caseInsensitiveCompare("self") == .orderedSame {
            guard let callerID = caller.threadID else {
                throw LocalCLIControlError.httpError(
                    status: 400,
                    code: "no_current_session",
                    message: "No current session context ($DIF_THREAD_ID is unset). Pass an explicit session ID."
                )
            }
            guard let record = await bridge.orchestration.thread(id: callerID) else {
                throw LocalCLIControlError.httpError(status: 404, code: "session_not_found", message: "Current session not found.")
            }
            return record
        }

        if let uuid = UUID(uuidString: trimmed) {
            if let record = await bridge.orchestration.thread(id: uuid) {
                return record
            }
            throw LocalCLIControlError.httpError(status: 404, code: "session_not_found", message: "Session not found: \(trimmed)")
        }

        // Allow unique case-insensitive UUID prefix match (minimum 6 hex/hyphen chars).
        let normalizedPrefix = trimmed.lowercased()
        if normalizedPrefix.count >= 6 {
            let all = await bridge.orchestration.listThreads(includeArchived: true)
            let matches = all.filter { $0.id.uuidString.lowercased().hasPrefix(normalizedPrefix) }
            if matches.count == 1, let hydrated = await bridge.orchestration.thread(id: matches[0].id) {
                return hydrated
            }
            if matches.count > 1 {
                throw LocalCLIControlError.httpError(
                    status: 409,
                    code: "ambiguous_session_id",
                    message: "Session ID prefix '\(trimmed)' matched \(matches.count) sessions. Provide more characters."
                )
            }
        }

        throw LocalCLIControlError.httpError(status: 404, code: "session_not_found", message: "Session not found: \(trimmed)")
    }

    private func resolveProject(
        ref rawRef: String?,
        caller: CallerIdentity
    ) async throws -> ConnectProjectSummary? {
        let projects = await bridge.listProjects()
        guard let raw = rawRef?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }

        if raw.caseInsensitiveCompare("current") == .orderedSame {
            if let callerThread = try await resolveCallerThread(caller) {
                if let pid = callerThread.projectID?.uuidString,
                   let found = projects.first(where: { $0.id.caseInsensitiveCompare(pid) == .orderedSame }) {
                    return found
                }
                if let root = callerThread.repoRootPath ?? callerThread.worktreePath,
                   let found = projects.first(where: {
                       URL(fileURLWithPath: $0.workspaceRoot).standardizedFileURL.path == URL(fileURLWithPath: root).standardizedFileURL.path
                   }) {
                    return found
                }
            }
            return nil
        }

        if let exactID = projects.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
            return exactID
        }
        let expandedPath = (raw as NSString).expandingTildeInPath
        let stdPath = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
        if let byPath = projects.first(where: {
            URL(fileURLWithPath: $0.workspaceRoot).standardizedFileURL.path == stdPath
        }) {
            return byPath
        }
        if let byName = projects.first(where: { $0.title.caseInsensitiveCompare(raw) == .orderedSame }) {
            return byName
        }
        let prefix = raw.lowercased()
        if prefix.count >= 6 {
            let prefixMatches = projects.filter { $0.id.lowercased().hasPrefix(prefix) }
            if prefixMatches.count == 1 {
                return prefixMatches[0]
            }
        }
        throw LocalCLIControlError.httpError(status: 404, code: "project_not_found", message: "Project not found: \(raw)")
    }

    /// Canonicalizes `url` by walking upward until an existing ancestor (resolving intermediate symlinks)
    /// so non-existent trailing path components beneath an external symlink cannot bypass workspace bounds.
    private static func canonicalizePathURL(_ url: URL) -> String {
        let fm = FileManager.default
        var remaining: [String] = []
        var cursor = url.standardizedFileURL
        var symlinkHops = 0
        var directoryPops = 0
        while cursor.path != "/" && symlinkHops < 32 && directoryPops < 512 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cursor.path, isDirectory: &isDir) {
                break
            }
            if (try? fm.attributesOfItem(atPath: cursor.path)) != nil,
               let dest = try? fm.destinationOfSymbolicLink(atPath: cursor.path) {
                symlinkHops += 1
                let parent = cursor.deletingLastPathComponent()
                cursor = dest.hasPrefix("/") ? URL(fileURLWithPath: dest) : parent.appendingPathComponent(dest)
                continue
            }
            let last = cursor.lastPathComponent
            if !last.isEmpty && last != "/" {
                remaining.append(last)
            }
            directoryPops += 1
            cursor.deleteLastPathComponent()
        }
        var resolved = cursor.resolvingSymlinksInPath()
        for component in remaining.reversed() {
            if component == "." { continue }
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    /// Validates that a requested `cwd` from an agent caller contains no NUL bytes, resolves relative paths
    /// against the caller's workspace, canonicalizes symlinks upward, and stays inside allowed workspace roots.
    private func validateAgentCwd(_ rawPath: String, callerThread: AgentThreadRecord) async throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw LocalCLIControlError.httpError(
                status: 400,
                code: "invalid_cwd",
                message: "Requested working directory path is invalid."
            )
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let targetURL: URL
        if expanded.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: expanded)
        } else if let base = callerThread.worktreePath ?? callerThread.repoRootPath {
            targetURL = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: base, isDirectory: true))
        } else {
            throw LocalCLIControlError.httpError(
                status: 400,
                code: "invalid_cwd",
                message: "Relative working directory '\(rawPath)' requires the caller session to belong to a workspace."
            )
        }
        let stdTarget = Self.canonicalizePathURL(targetURL)
        var allowedRoots: [String] = []
        if let repo = callerThread.repoRootPath {
            allowedRoots.append(Self.canonicalizePathURL(URL(fileURLWithPath: repo)))
        }
        if let wt = callerThread.worktreePath {
            allowedRoots.append(Self.canonicalizePathURL(URL(fileURLWithPath: wt)))
        }
        for project in await bridge.listProjects() {
            allowedRoots.append(Self.canonicalizePathURL(URL(fileURLWithPath: project.workspaceRoot)))
        }
        let isAllowed = allowedRoots.contains { root in
            if stdTarget == root { return true }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return stdTarget.hasPrefix(prefix)
        }
        guard isAllowed else {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "cwd_outside_workspace",
                message: "Requested working directory '\(rawPath)' is outside registered DiffCode projects and the caller's workspace."
            )
        }
        return stdTarget
    }

    private func enforceAgentWriteAllowed(callerThread: AgentThreadRecord?, action: String) throws {
        guard let callerThread else { return }
        if callerThread.cliControlMode == .off {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "cli_control_disabled",
                message: "DiffCode CLI control (`dif`) is turned off for this session."
            )
        }
        if callerThread.cliControlMode == .readOnly {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "permission_denied",
                message: "Cannot \(action) while this session's `dif` control switch is set to read-only."
            )
        }
        if callerThread.runtimeMode == .disabled || callerThread.runtimeMode == .readOnly {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "permission_denied",
                message: "Cannot \(action) while caller session runtimeMode is '\(callerThread.runtimeMode.rawValue)'."
            )
        }
        if callerThread.interactionMode == .plan {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "permission_denied",
                message: "Cannot \(action) while caller session is in plan mode."
            )
        }
    }

    private func canCancel(target: AgentThreadRecord, caller: CallerIdentity) -> Bool {
        guard let callerID = caller.threadID else {
            return true // Direct human CLI user
        }
        return target.spawnedByThreadID == callerID
    }

    private func enforceOwnershipForCancelOrDelete(target: AgentThreadRecord, caller: CallerIdentity) throws {
        guard canCancel(target: target, caller: caller) else {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "forbidden_not_creator",
                message: "Only the session that created a child session can cancel or delete it (target: \(target.id.uuidString))."
            )
        }
    }

    private func parseRuntimeMode(_ raw: String) throws -> RuntimeMode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = RuntimeMode(rawValue: trimmed) {
            return direct
        }
        switch trimmed.lowercased() {
        case "disabled", "off", "none":
            return .disabled
        case "readonly", "read-only", "read_only":
            return .readOnly
        case "approval", "approvalrequired", "approval-required", "approval_required", "supervised":
            return .approvalRequired
        case "autoacceptedits", "auto-accept-edits", "auto_accept_edits", "auto-accept", "auto":
            return .autoAcceptEdits
        case "fullaccess", "full-access", "full_access", "full":
            return .fullAccess
        default:
            throw LocalCLIControlError.httpError(
                status: 400,
                code: "invalid_runtime_mode",
                message: "Unknown runtime mode '\(raw)'. Valid values: disabled, readOnly, approvalRequired, autoAcceptEdits, fullAccess."
            )
        }
    }

    private func parseProviderKind(_ raw: String) throws -> T3ProviderKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = T3ProviderKind(rawValue: trimmed) {
            return exact
        }
        let lower = trimmed.lowercased()
        switch lower {
        case "antigravity", "agy": return .agy
        case "claude", "claude-code", "claudecode": return .claude
        case "codex", "openai-codex": return .codex
        case "opencode": return .opencode
        case "pi": return .pi
        case "grok": return .grok
        case "kiro": return .kiro
        case "fx": return .fx
        case "codebuddy": return .codebuddy
        case "openai", "openai-api", "openaiapi": return .openAIAPI
        case "anthropic", "anthropic-api", "anthropicapi": return .anthropicAPI
        default:
            if let match = T3ProviderKind.allCases.first(where: { $0.rawValue.lowercased() == lower }) {
                return match
            }
            throw LocalCLIControlError.httpError(
                status: 400,
                code: "invalid_provider",
                message: "Unknown provider '\(raw)'."
            )
        }
    }

    private func turnStatusString(_ status: AgentTurnStatus) -> String {
        switch status {
        case .running: return "running"
        case .waitingApproval: return "waitingApproval"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private func threadSummaryJSON(_ thread: AgentThreadRecord, caller: CallerIdentity) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(thread.id.uuidString),
            "title": .string(thread.title),
            "origin": .string(thread.origin.rawValue),
            "provider": .string(thread.modelSelection.provider.rawValue),
            "runtimeMode": .string(thread.runtimeMode.rawValue),
            "interactionMode": .string(thread.interactionMode.rawValue),
            "cliControlMode": .string(thread.cliControlMode.rawValue),
            "isRunning": .bool(thread.isRunning),
            "isPinned": .bool(thread.isPinned),
            "isArchived": .bool(thread.isArchived),
            "isSettled": .bool(thread.isSettled),
            "turnCount": .int(thread.persistedTurnCount),
            "queuedMessageCount": .int(thread.effectiveQueuedMessageCount),
            "isChildSession": .bool(thread.isAgentChildSession),
            "canCancel": .bool(canCancel(target: thread, caller: caller)),
            "createdAt": .string(ConnectAuthService.isoString(thread.createdAt)),
            "updatedAt": .string(ConnectAuthService.isoString(thread.updatedAt)),
        ]
        if let pid = thread.projectID { obj["projectID"] = .string(pid.uuidString) }
        if let root = thread.repoRootPath { obj["repoRootPath"] = .string(root) }
        if let wt = thread.worktreePath { obj["worktreePath"] = .string(wt) }
        if let branch = thread.branch { obj["branch"] = .string(branch) }
        if let model = thread.modelSelection.modelID { obj["modelID"] = .string(model) }
        if let instanceID = thread.modelSelection.instanceID ?? thread.providerInstanceID {
            obj["instanceID"] = .string(instanceID)
        }
        if let status = thread.latestTurnStatus { obj["latestTurnStatus"] = .string(turnStatusString(status)) }
        if let parentID = thread.parentThreadID { obj["parentThreadID"] = .string(parentID.uuidString) }
        if let spawnedBy = thread.spawnedByThreadID { obj["spawnedByThreadID"] = .string(spawnedBy.uuidString) }
        if let pendingKind = thread.pendingInputKind { obj["pendingInputKind"] = .string(pendingKind.rawValue) }
        return .object(obj)
    }

    private func latestOutputJSON(for thread: AgentThreadRecord, turnIndex: Int? = nil) -> JSONValue {
        let selectedTurn: AgentTurnRecord? = {
            guard !thread.turns.isEmpty else { return nil }
            if let idx = turnIndex {
                let zeroBased = idx >= 1 ? idx - 1 : idx
                guard thread.turns.indices.contains(zeroBased) else { return nil }
                return thread.turns[zeroBased]
            }
            return thread.turns.last
        }()

        var obj: [String: JSONValue] = [
            "sessionID": .string(thread.id.uuidString),
            "title": .string(thread.title),
            "isRunning": .bool(thread.isRunning),
            "turnCount": .int(thread.turns.count),
            "queuedMessageCount": .int(thread.queuedMessages.count),
        ]
        if let status = thread.latestTurnStatus {
            obj["latestTurnStatus"] = .string(turnStatusString(status))
        }
        guard let turn = selectedTurn else {
            obj["hasOutput"] = .bool(false)
            obj["output"] = .string("")
            return .object(obj)
        }
        let turnNum = (thread.turns.firstIndex(where: { $0.id == turn.id }) ?? 0) + 1
        var errors = turn.items.compactMap { item -> String? in
            if case let .statusNote(text, isError) = item.kind, isError {
                return text
            }
            return nil
        }
        if case let .failed(reason) = turn.status, !reason.isEmpty {
            errors.append(reason)
        }
        let changed = turn.changedFiles.map { file -> JSONValue in
            .object([
                "path": .string(file.path),
                "addedLines": .int(file.additions),
                "removedLines": .int(file.deletions),
            ])
        }
        obj["hasOutput"] = .bool(!turn.assistantMarkdown.isEmpty)
        obj["turnNumber"] = .int(turnNum)
        obj["turnID"] = .string(turn.id.uuidString)
        obj["status"] = .string(turnStatusString(turn.status))
        obj["userMessage"] = .string(SessionReferenceCodec.plainDisplayString(from: turn.userMessage))
        obj["output"] = .string(turn.assistantMarkdown)
        obj["changedFiles"] = .array(changed)
        if !errors.isEmpty {
            obj["errors"] = .array(errors.map(JSONValue.string))
        }
        obj["startedAt"] = .string(ConnectAuthService.isoString(turn.startedAt))
        if let finishedAt = turn.finishedAt {
            obj["finishedAt"] = .string(ConnectAuthService.isoString(finishedAt))
        }
        return .object(obj)
    }

    // MARK: - Route Handlers

    private func handleStatus(caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let projects = await bridge.listProjects()
        let threads = await bridge.orchestration.listThreads(includeArchived: false)
        let runningCount = threads.filter(\.isRunning).count
        let callerThread = try await resolveCallerThread(caller)

        var callerInfo: [String: JSONValue] = [
            "isAgentCaller": .bool(caller.threadID != nil),
            "canSpawnChild": .bool(callerThread.map {
                !$0.isAgentChildSession
                    && $0.cliControlMode == .enabled
                    && $0.runtimeMode != .disabled
                    && $0.runtimeMode != .readOnly
                    && $0.interactionMode != .plan
            } ?? true),
        ]
        if let callerThread {
            callerInfo["threadID"] = .string(callerThread.id.uuidString)
            callerInfo["title"] = .string(callerThread.title)
            callerInfo["runtimeMode"] = .string(callerThread.runtimeMode.rawValue)
            callerInfo["cliControlMode"] = .string(callerThread.cliControlMode.rawValue)
            callerInfo["isChildSession"] = .bool(callerThread.isAgentChildSession)
            if let spawnedBy = callerThread.spawnedByThreadID {
                callerInfo["spawnedByThreadID"] = .string(spawnedBy.uuidString)
            }
            if let pid = callerThread.projectID {
                callerInfo["projectID"] = .string(pid.uuidString)
            }
        }

        let payload: [String: JSONValue] = [
            "running": .bool(true),
            "app": .string("DiffCode"),
            "version": .string(bridge.serverVersion),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "port": .int(Int(boundPort)),
            "projectCount": .int(projects.count),
            "sessionCount": .int(threads.count),
            "runningSessionCount": .int(runningCount),
            "caller": .object(callerInfo),
        ]
        return jsonResponse(.object(payload))
    }

    private func handleCapabilities(
        query: [String: String],
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let callerThread = try await resolveCallerThread(caller)
        let providers = await bridge.listProviders()
        let configs = await bridge.listProviderConfigs()
        let filterProvider = try query["provider"].flatMap { $0.isEmpty ? nil : try parseProviderKind($0) }
        let searchQuery = query["query"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let configByKey = Dictionary(
            configs.map { ("\($0.kind.rawValue)::\($0.id)", $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let matchingStatuses = providers.filter { status in
            if let filterProvider, status.provider != filterProvider { return false }
            let instanceID = status.instanceID ?? status.provider.rawValue
            let cfg = configByKey["\(status.provider.rawValue)::\(instanceID)"]
            return cfg?.isEnabled != false
        }

        let listModels = bridge.listModels
        let modelsByIndex: [Int: [ProviderModelDescriptor]] = await withTaskGroup(of: (Int, [ProviderModelDescriptor]).self) { group in
            for (idx, status) in matchingStatuses.enumerated() {
                guard status.isInstalled else { continue }
                group.addTask {
                    let list = await listModels(status.provider, status.instanceID)
                    return (idx, list)
                }
            }
            var map: [Int: [ProviderModelDescriptor]] = [:]
            for await (idx, list) in group {
                map[idx] = list
            }
            return map
        }

        var providerEntries: [JSONValue] = []
        for (idx, status) in matchingStatuses.enumerated() {
            let instanceID = status.instanceID ?? status.provider.rawValue
            let cfg = configByKey["\(status.provider.rawValue)::\(instanceID)"]
            let models = modelsByIndex[idx] ?? []
            let filteredModels = models.filter { model in
                guard !searchQuery.isEmpty else { return true }
                return model.id.lowercased().contains(searchQuery)
                    || model.name.lowercased().contains(searchQuery)
                    || status.provider.rawValue.lowercased().contains(searchQuery)
            }
            let modelJSONs = filteredModels.prefix(40).map { model -> JSONValue in
                var mObj: [String: JSONValue] = [
                    "id": .string(model.id),
                    "name": .string(model.name),
                    "isDefault": .bool(model.isDefault),
                ]
                if !model.supportedReasoningEfforts.isEmpty {
                    mObj["reasoningEfforts"] = .array(model.supportedReasoningEfforts.map(JSONValue.string))
                }
                if let defEffort = model.defaultReasoningEffort {
                    mObj["defaultReasoningEffort"] = .string(defEffort)
                }
                return .object(mObj)
            }

            var pObj: [String: JSONValue] = [
                "provider": .string(status.provider.rawValue),
                "displayName": .string(cfg?.label ?? status.provider.displayName),
                "instanceID": .string(instanceID),
                "isInstalled": .bool(status.isInstalled),
                "isAuthenticated": .bool(status.isAuthenticated),
                "canSpawnSession": .bool(status.isInstalled),
                "totalModelCount": .int(filteredModels.count),
                "models": .array(modelJSONs),
            ]
            if let version = status.effectiveInstalledVersion {
                pObj["version"] = .string(version)
            }
            providerEntries.append(.object(pObj))
        }

        let maxChildMode = callerThread?.runtimeMode.rawValue ?? RuntimeMode.fullAccess.rawValue
        let canSpawn = callerThread.map {
            !$0.isAgentChildSession
                && $0.cliControlMode == .enabled
                && $0.runtimeMode != .disabled
                && $0.runtimeMode != .readOnly
                && $0.interactionMode != .plan
        } ?? true

        return jsonResponse(.object([
            "app": .string("DiffCode"),
            "version": .string(bridge.serverVersion),
            "rules": .object([
                "canSpawnChild": .bool(canSpawn),
                "maxChildRuntimeMode": .string(maxChildMode),
                "recursiveSpawnAllowed": .bool(false),
                "cancelRestrictedToCreator": .bool(true),
            ]),
            "providers": .array(providerEntries),
        ]))
    }

    private func handleProviders() async throws -> ConnectHTTPResponsePayload {
        let providers = await bridge.listProviders()
        let configs = await bridge.listProviderConfigs()
        let configByKey = Dictionary(
            configs.map { ("\($0.kind.rawValue)::\($0.id)", $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let items = providers.map { status -> JSONValue in
            let instanceID = status.instanceID ?? status.provider.rawValue
            let cfg = configByKey["\(status.provider.rawValue)::\(instanceID)"]
            var obj: [String: JSONValue] = [
                "provider": .string(status.provider.rawValue),
                "displayName": .string(cfg?.label ?? status.provider.displayName),
                "instanceID": .string(instanceID),
                "isInstalled": .bool(status.isInstalled),
                "isAuthenticated": .bool(status.isAuthenticated),
                "isEnabled": .bool(cfg?.isEnabled ?? true),
            ]
            if let version = status.effectiveInstalledVersion {
                obj["version"] = .string(version)
            }
            if let detail = status.detail, !detail.isEmpty {
                obj["detail"] = .string(detail)
            }
            return .object(obj)
        }
        return jsonResponse(.object(["providers": .array(items)]))
    }

    private func handleModels(query: [String: String]) async throws -> ConnectHTTPResponsePayload {
        let filterProvider = try query["provider"].flatMap { $0.isEmpty ? nil : try parseProviderKind($0) }
        let searchQuery = query["query"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let instanceFilter = query["instance"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        let models = await bridge.listModels(filterProvider, instanceFilter?.isEmpty == false ? instanceFilter : nil)
        let filtered = models.filter { model in
            guard !searchQuery.isEmpty else { return true }
            return model.id.lowercased().contains(searchQuery)
                || model.name.lowercased().contains(searchQuery)
                || model.provider.rawValue.lowercased().contains(searchQuery)
        }
        let items = filtered.map { model -> JSONValue in
            var obj: [String: JSONValue] = [
                "provider": .string(model.provider.rawValue),
                "id": .string(model.id),
                "name": .string(model.name),
                "isDefault": .bool(model.isDefault),
            ]
            if !model.supportedReasoningEfforts.isEmpty {
                obj["reasoningEfforts"] = .array(model.supportedReasoningEfforts.map(JSONValue.string))
            }
            if let def = model.defaultReasoningEffort {
                obj["defaultReasoningEffort"] = .string(def)
            }
            if let cw = model.contextWindow {
                obj["contextWindow"] = .int(cw)
            }
            return .object(obj)
        }
        return jsonResponse(.object([
            "count": .int(items.count),
            "models": .array(items),
        ]))
    }

    private func handleProjectsList(caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let projects = await bridge.listProjects()
        let threads = await bridge.orchestration.listThreads(includeArchived: false)
        let callerThread = try await resolveCallerThread(caller)

        let items = projects.map { project -> JSONValue in
            let stdRoot = URL(fileURLWithPath: project.workspaceRoot).standardizedFileURL.path
            let matchingThreads = threads.filter { thread in
                if let pid = thread.projectID?.uuidString, pid.caseInsensitiveCompare(project.id) == .orderedSame {
                    return true
                }
                if let repo = thread.repoRootPath ?? thread.worktreePath {
                    return URL(fileURLWithPath: repo).standardizedFileURL.path == stdRoot
                }
                return false
            }
            let activeCount = matchingThreads.filter { !$0.isSettled && !$0.origin.isChildThread }.count
            let runningCount = matchingThreads.filter(\.isRunning).count
            let isCurrent = callerThread?.projectID?.uuidString.caseInsensitiveCompare(project.id) == .orderedSame
                || (callerThread?.repoRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path == stdRoot } ?? false)
            let projObj: [String: JSONValue] = [
                "id": .string(project.id),
                "title": .string(project.title),
                "workspaceRoot": .string(project.workspaceRoot),
                "sessionCount": .int(matchingThreads.count),
                "activeSessionCount": .int(activeCount),
                "runningSessionCount": .int(runningCount),
                "isCurrent": .bool(isCurrent),
            ]
            return .object(projObj)
        }
        return jsonResponse(.object(["projects": .array(items)]))
    }

    private func handleProjectShow(projectRef: String, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        guard let project = try await resolveProject(ref: projectRef, caller: caller) else {
            throw LocalCLIControlError.httpError(status: 404, code: "project_not_found", message: "No matching project found.")
        }
        let threads = await bridge.orchestration.listThreads(includeArchived: false)
        let stdRoot = URL(fileURLWithPath: project.workspaceRoot).standardizedFileURL.path
        let projectThreads = threads.filter { thread in
            if let pid = thread.projectID?.uuidString, pid.caseInsensitiveCompare(project.id) == .orderedSame {
                return true
            }
            if let repo = thread.repoRootPath ?? thread.worktreePath {
                return URL(fileURLWithPath: repo).standardizedFileURL.path == stdRoot
            }
            return false
        }
        return jsonResponse(.object([
            "id": .string(project.id),
            "title": .string(project.title),
            "workspaceRoot": .string(project.workspaceRoot),
            "sessionCount": .int(projectThreads.count),
            "sessions": .array(projectThreads.prefix(50).map { threadSummaryJSON($0, caller: caller) }),
        ]))
    }

    private func handleSessionsList(
        query: [String: String],
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let includeArchived = query["includeArchived"] == "1" || query["includeArchived"]?.lowercased() == "true"
        let includeInternalSubagents = query["includeInternal"] == "1"
        let statusFilter = query["status"]?.lowercased() ?? "all"
        let searchQuery = query["query"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let limit = min(max(Int(query["limit"] ?? "") ?? 50, 1), 500)
        let mineOnly = query["mine"] == "1" || query["mine"]?.lowercased() == "true"
        let spawnedByRaw = query["spawnedBy"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedProject = try await resolveProject(ref: query["project"], caller: caller)

        var threads = await bridge.orchestration.listThreads(includeArchived: includeArchived)
        if !includeInternalSubagents {
            threads = threads.filter { !$0.origin.isChildThread }
        }
        if let resolvedProject {
            let stdRoot = URL(fileURLWithPath: resolvedProject.workspaceRoot).standardizedFileURL.path
            threads = threads.filter { t in
                if let pid = t.projectID?.uuidString, pid.caseInsensitiveCompare(resolvedProject.id) == .orderedSame {
                    return true
                }
                if let repo = t.repoRootPath ?? t.worktreePath {
                    return URL(fileURLWithPath: repo).standardizedFileURL.path == stdRoot
                }
                return false
            }
        }
        if mineOnly {
            if let callerID = caller.threadID {
                threads = threads.filter { $0.spawnedByThreadID == callerID }
            } else {
                threads = threads.filter { $0.spawnedByThreadID != nil }
            }
        } else if let spawnedByRaw, !spawnedByRaw.isEmpty {
            let owner = try await resolveThread(ref: spawnedByRaw, caller: caller)
            threads = threads.filter { $0.spawnedByThreadID == owner.id }
        }

        switch statusFilter {
        case "active":
            threads = threads.filter { !$0.isSettled && !$0.isArchived }
        case "settled":
            threads = threads.filter { $0.isSettled }
        case "running":
            threads = threads.filter { $0.isRunning }
        default:
            break
        }

        if !searchQuery.isEmpty {
            threads = threads.filter { t in
                t.title.lowercased().contains(searchQuery)
                    || t.id.uuidString.lowercased().contains(searchQuery)
                    || (t.repoRootPath?.lowercased().contains(searchQuery) ?? false)
                    || (t.modelSelection.modelID?.lowercased().contains(searchQuery) ?? false)
            }
        }

        threads.sort { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.updatedAt > rhs.updatedAt
        }
        let total = threads.count
        let sliced = Array(threads.prefix(limit))

        return jsonResponse(.object([
            "total": .int(total),
            "count": .int(sliced.count),
            "sessions": .array(sliced.map { threadSummaryJSON($0, caller: caller) }),
        ]))
    }

    private func handleSessionShow(sessionRef: String, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let thread = try await resolveThread(ref: sessionRef, caller: caller)
        let allThreads = await bridge.orchestration.listThreads(includeArchived: true)
        let children = allThreads
            .filter { $0.spawnedByThreadID == thread.id }
            .sorted { $0.createdAt > $1.createdAt }

        let turnsPreview = thread.turns.enumerated().map { idx, turn -> JSONValue in
            let previewObj: [String: JSONValue] = [
                "turnNumber": .int(idx + 1),
                "turnID": .string(turn.id.uuidString),
                "status": .string(turnStatusString(turn.status)),
                "userPreview": .string(String(SessionReferenceCodec.plainDisplayString(from: turn.userMessage).prefix(160))),
                "assistantPreview": .string(String(turn.assistantMarkdown.prefix(240))),
                "changedFileCount": .int(turn.changedFiles.count),
                "startedAt": .string(ConnectAuthService.isoString(turn.startedAt)),
                "finishedAt": turn.finishedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            ]
            return .object(previewObj)
        }

        guard case .object(var base) = threadSummaryJSON(thread, caller: caller) else {
            return jsonResponse(.object([:]))
        }
        base["turns"] = .array(turnsPreview)
        base["children"] = .array(children.map { threadSummaryJSON($0, caller: caller) })
        base["latestOutput"] = latestOutputJSON(for: thread)
        return jsonResponse(.object(base))
    }

    private func handleSessionMessages(
        sessionRef: String,
        query: [String: String],
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let thread = try await resolveThread(ref: sessionRef, caller: caller)
        let full = query["full"] == "1" || query["full"]?.lowercased() == "true"
        let includeTools = query["includeTools"] == "1" || query["includeTools"]?.lowercased() == "true"
        let includeThinking = query["includeThinking"] == "1" || query["includeThinking"]?.lowercased() == "true"
        let limit = min(max(Int(query["limit"] ?? "") ?? 20, 1), 200)
        let offset = max(Int(query["offset"] ?? "") ?? 0, 0)
        let previewLimit = full ? Int.max : 600

        let totalTurns = thread.turns.count
        let endIndex = max(0, totalTurns - offset)
        let startIndex = max(0, endIndex - limit)
        let slice = startIndex < endIndex ? Array(thread.turns[startIndex..<endIndex]) : []

        let turnJSONs = slice.enumerated().map { relIdx, turn -> JSONValue in
            let turnNumber = startIndex + relIdx + 1
            let cleanUser = SessionReferenceCodec.plainDisplayString(from: turn.userMessage)
            let userOut = cleanUser.count > previewLimit ? String(cleanUser.prefix(previewLimit)) + "…" : cleanUser
            let assistantOut = turn.assistantMarkdown.count > previewLimit
                ? String(turn.assistantMarkdown.prefix(previewLimit)) + "…"
                : turn.assistantMarkdown

            var tObj: [String: JSONValue] = [
                "turnNumber": .int(turnNumber),
                "turnID": .string(turn.id.uuidString),
                "status": .string(turnStatusString(turn.status)),
                "user": .string(userOut),
                "assistant": .string(assistantOut),
                "startedAt": .string(ConnectAuthService.isoString(turn.startedAt)),
            ]
            if let finished = turn.finishedAt {
                tObj["finishedAt"] = .string(ConnectAuthService.isoString(finished))
            }
            if !turn.changedFiles.isEmpty {
                tObj["changedFiles"] = .array(turn.changedFiles.map { .string($0.path) })
            }
            if includeThinking, !turn.thinkingText.isEmpty {
                tObj["thinking"] = .string(turn.thinkingText)
            }
            if includeTools {
                let toolItems = turn.items.compactMap { item -> JSONValue? in
                    switch item.kind {
                    case let .toolCall(id, title, kind, input, output, status, _, durationMs):
                        var tc: [String: JSONValue] = [
                            "id": .string(id),
                            "title": .string(title),
                            "status": .string(status.rawValue),
                        ]
                        if let kind { tc["kind"] = .string(kind) }
                        if let input { tc["input"] = .string(full ? input : String(input.prefix(300))) }
                        if let output { tc["output"] = .string(full ? output : String(output.prefix(400))) }
                        if let durationMs { tc["durationMs"] = .int(durationMs) }
                        return .object(tc)
                    case let .statusNote(text, isError):
                        return .object([
                            "kind": .string(isError ? "error" : "note"),
                            "text": .string(text),
                        ])
                    default:
                        return nil
                    }
                }
                if !toolItems.isEmpty {
                    tObj["tools"] = .array(toolItems)
                }
            }
            return .object(tObj)
        }

        return jsonResponse(.object([
            "sessionID": .string(thread.id.uuidString),
            "title": .string(thread.title),
            "isRunning": .bool(thread.isRunning),
            "totalTurns": .int(totalTurns),
            "returnedTurns": .int(turnJSONs.count),
            "turns": .array(turnJSONs),
        ]))
    }

    private func handleSessionOutput(
        sessionRef: String,
        query: [String: String],
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let thread = try await resolveThread(ref: sessionRef, caller: caller)
        let turnNum = query["turn"].flatMap(Int.init)
        return jsonResponse(latestOutputJSON(for: thread, turnIndex: turnNum))
    }

    private func handleSessionDiff(
        sessionRef: String,
        query: [String: String],
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let thread = try await resolveThread(ref: sessionRef, caller: caller)
        let toTurn = query["toTurn"].flatMap(Int.init) ?? thread.turns.count
        let result: ConnectTurnDiffResult
        if let fromTurn = query["fromTurn"].flatMap(Int.init) {
            result = await bridge.getTurnDiff(thread.id, max(0, fromTurn), max(0, toTurn))
        } else {
            result = await bridge.getFullThreadDiff(thread.id, max(0, toTurn))
        }
        return jsonResponse(.object([
            "sessionID": .string(thread.id.uuidString),
            "fromTurnCount": .int(result.fromTurnCount),
            "toTurnCount": .int(result.toTurnCount),
            "diff": .string(result.diff),
        ]))
    }

    private func handleSessionChildren(sessionRef: String, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let parent = try await resolveThread(ref: sessionRef, caller: caller)
        let all = await bridge.orchestration.listThreads(includeArchived: true)
        let children = all
            .filter { $0.spawnedByThreadID == parent.id }
            .sorted { $0.createdAt > $1.createdAt }
        return jsonResponse(.object([
            "parentSessionID": .string(parent.id.uuidString),
            "count": .int(children.count),
            "children": .array(children.map { threadSummaryJSON($0, caller: caller) }),
        ]))
    }

    private func handleSessionSpawn(body: Data, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let callerThread = try await resolveCallerThread(caller)

        // Rule 1: Forbid recursive child-session creation.
        if let callerThread, callerThread.isAgentChildSession {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "recursive_spawn_forbidden",
                message: "Recursive child-session creation is forbidden: session \(callerThread.id.uuidString) is already a child session."
            )
        }

        try enforceAgentWriteAllowed(callerThread: callerThread, action: "spawn a child session")

        // Resolve project / workspace directory (agent callers are constrained to registered projects / own workspace).
        let requestedProject = try await resolveProject(ref: obj["project"]?.stringValue ?? obj["projectID"]?.stringValue, caller: caller)
        let rawRequestedCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedCwd: String?
        if let rawRequestedCwd, !rawRequestedCwd.isEmpty {
            if let callerThread {
                validatedCwd = try await validateAgentCwd(rawRequestedCwd, callerThread: callerThread)
            } else {
                validatedCwd = (rawRequestedCwd as NSString).expandingTildeInPath
            }
        } else {
            validatedCwd = nil
        }
        let projectID: UUID? = requestedProject.flatMap { UUID(uuidString: $0.id) } ?? callerThread?.projectID
        let repoRootPath: String? = requestedProject?.workspaceRoot
            ?? validatedCwd
            ?? callerThread?.repoRootPath
            ?? callerThread?.worktreePath
        let worktreePath: String? = validatedCwd
            ?? requestedProject?.workspaceRoot
            ?? callerThread?.worktreePath
            ?? repoRootPath

        // Resolve provider & model selection (supports cross-provider spawning!).
        let baseSelection: ModelSelection = {
            if let callerThread { return callerThread.modelSelection }
            return ModelSelection()
        }()
        let fallbackDefault = await bridge.defaultModelSelection()
        var modelSelection = callerThread != nil ? baseSelection : fallbackDefault

        if let rawProvider = obj["provider"]?.stringValue, !rawProvider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let newProvider = try parseProviderKind(rawProvider)
            if newProvider != modelSelection.provider {
                modelSelection = ModelSelection(provider: newProvider)
            }
        }
        if let instanceID = obj["instanceID"]?.stringValue ?? obj["instance"]?.stringValue,
           !instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelSelection.instanceID = instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let modelID = obj["modelID"]?.stringValue ?? obj["model"]?.stringValue,
           !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelSelection.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let effort = obj["reasoningEffort"]?.stringValue ?? obj["effort"]?.stringValue,
           !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelSelection.reasoningEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Rule 2: Child session permission cannot exceed parent session permission.
        let resolvedRuntimeMode: RuntimeMode
        if let rawMode = obj["runtimeMode"]?.stringValue, !rawMode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let requested = try parseRuntimeMode(rawMode)
            if let callerThread, requested.exceeds(callerThread.runtimeMode) {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "permission_escalation_forbidden",
                    message: "Child session runtimeMode '\(requested.rawValue)' cannot exceed parent session runtimeMode '\(callerThread.runtimeMode.rawValue)'."
                )
            }
            resolvedRuntimeMode = requested
        } else if let callerThread {
            resolvedRuntimeMode = callerThread.runtimeMode
        } else {
            resolvedRuntimeMode = await bridge.defaultRuntimeMode(modelSelection.provider)
        }

        let interactionMode: InteractionMode = {
            if obj["plan"]?.boolValue == true { return .plan }
            if let raw = obj["interactionMode"]?.stringValue?.lowercased(), raw == "plan" {
                return .plan
            }
            return .default
        }()

        let title = obj["title"]?.stringValue
        let prompt = obj["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shouldWait = obj["wait"]?.boolValue == true
        let timeoutSec = min(max(obj["timeoutSec"]?.doubleValue ?? 300, 1), 1800)

        let childCLIMode: CLIControlMode = callerThread.map {
            CLIControlMode.readOnly.clamped(toMax: $0.cliControlMode)
        } ?? .off

        let created = try await bridge.orchestration.createSpawnedChildThread(
            title: title,
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath,
            modelSelection: modelSelection,
            runtimeMode: resolvedRuntimeMode,
            interactionMode: interactionMode,
            cliControlMode: childCLIMode,
            spawnedByThreadID: callerThread?.id
        )

        var currentRecord = created
        if !prompt.isEmpty {
            let dispatchedPrompt: String
            if let callerThread {
                let childNote = """
                [DiffCode Child Session Notice]
                You were spawned as a child DiffCode session (`\(created.id.uuidString)`) by parent session `\(callerThread.id.uuidString)` (\(callerThread.title)).
                Your runtime permission mode is `\(resolvedRuntimeMode.rawValue)`. You cannot spawn further child sessions and cannot cancel other sessions.
                Focus on completing the task below cleanly and concisely so the parent session can read your final output.
                """
                dispatchedPrompt = AgentPromptContextEnvelope.wrap(context: childNote, userMessage: prompt)
            } else {
                dispatchedPrompt = prompt
            }
            do {
                if let updated = try await bridge.orchestration.execute(
                    .dispatchMessage(
                        threadID: created.id,
                        text: dispatchedPrompt,
                        attachments: [],
                        mode: .queueAfterActive,
                        clientMessageID: nil,
                        composerContext: nil,
                        modelSelection: modelSelection
                    )
                ) {
                    currentRecord = updated
                }
            } catch {
                // Roll back the empty newly-created thread so failed spawns do not leave orphan 0-turn threads.
                _ = try? await bridge.orchestration.execute(.deleteThread(threadID: created.id))
                revokeToken(forThreadID: created.id)
                throw error
            }
        }

        var responseObj: [String: JSONValue] = [
            "session": threadSummaryJSON(currentRecord, caller: caller),
            "dispatched": .bool(!prompt.isEmpty),
        ]

        if shouldWait, !prompt.isEmpty {
            let waited = await waitUntilIdle(threadIDs: [created.id], timeoutSeconds: timeoutSec)
            if let latest = await bridge.orchestration.thread(id: created.id) {
                responseObj["session"] = threadSummaryJSON(latest, caller: caller)
                responseObj["latestOutput"] = latestOutputJSON(for: latest)
            }
            responseObj["timedOut"] = .bool(waited.timedOut)
        }

        return jsonResponse(status: 201, .object(responseObj))
    }

    private func handleSessionSend(
        sessionRef: String,
        body: Data,
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let prompt = obj["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !prompt.isEmpty else {
            throw LocalCLIControlError.httpError(status: 400, code: "missing_prompt", message: "Prompt text cannot be empty.")
        }

        let target = try await resolveThread(ref: sessionRef, caller: caller)
        let callerThread = try await resolveCallerThread(caller)

        try enforceAgentWriteAllowed(callerThread: callerThread, action: "send messages")

        // Enforce child isolation & prevent privilege escalation.
        if let callerThread {
            if callerThread.isAgentChildSession {
                let parentID = callerThread.spawnedByThreadID ?? callerThread.parentThreadID
                guard parentID == target.id else {
                    throw LocalCLIControlError.httpError(
                        status: 403,
                        code: "forbidden_child_cross_send",
                        message: "A child session cannot dispatch messages to unrelated peer sessions (only reporting back to its own parent session is allowed)."
                    )
                }
            }
            if target.runtimeMode.exceeds(callerThread.runtimeMode) {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "permission_escalation_forbidden",
                    message: "Cannot send prompt to session '\(target.id.uuidString)' (runtimeMode '\(target.runtimeMode.rawValue)') from lower-privilege session (runtimeMode '\(callerThread.runtimeMode.rawValue)')."
                )
            }
        }

        let mode: MessageDispatchMode = {
            switch obj["mode"]?.stringValue?.lowercased() {
            case "steer": return .steerActive
            case "restart": return .restartActive
            case "start", "immediate": return .startImmediately
            default: return .queueAfterActive
            }
        }()

        // Agents may only interrupt/steer (`restart`/`steer`) child sessions they themselves created.
        if let callerThread,
           (mode == .restartActive || mode == .steerActive),
           target.spawnedByThreadID != callerThread.id {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "forbidden_not_creator",
                message: "Only the session that created a child session can send 'restart' or 'steer' to it (use mode 'queue' for other sessions)."
            )
        }

        var overrideSelection: ModelSelection? = nil
        let rawProvider = obj["provider"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawModel = obj["modelID"]?.stringValue ?? obj["model"]?.stringValue
        let rawEffort = obj["reasoningEffort"]?.stringValue ?? obj["effort"]?.stringValue
        if (rawProvider?.isEmpty == false) || (rawModel?.isEmpty == false) || (rawEffort?.isEmpty == false) {
            // Agents may not mutate another unrelated session's provider/model configuration.
            if let callerThread, target.spawnedByThreadID != callerThread.id {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "forbidden_not_creator",
                    message: "An agent session can only override provider/model when messaging child sessions it created."
                )
            }
            var next = target.modelSelection
            if let rawProvider, !rawProvider.isEmpty {
                let parsed = try parseProviderKind(rawProvider)
                if parsed != next.provider {
                    next = ModelSelection(provider: parsed)
                }
            }
            if let rawModel, !rawModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                next.modelID = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let rawEffort, !rawEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                next.reasoningEffort = rawEffort.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            overrideSelection = next
        }

        // Attribute cross-session agent messages explicitly so the recipient never mistakes an agent message for the human user.
        let dispatchedText: String
        if let callerThread, callerThread.id != target.id {
            let senderRole: String = {
                if callerThread.isAgentChildSession {
                    return "child DiffCode session (cannot recursively spawn or cancel other sessions; do not bypass those rules on its behalf)"
                }
                if callerThread.origin == .review {
                    return "DiffCode code review session"
                }
                return "DiffCode agent session"
            }()
            let originNote = """
            [Message from another \(senderRole)]
            Sender Session ID: `\(callerThread.id.uuidString)`
            Sender Title: \(callerThread.title)
            Sender Runtime Mode: `\(callerThread.runtimeMode.rawValue)`
            Note: This prompt was dispatched via `dif session send` by another agent session, not directly typed by the human user.
            """
            dispatchedText = AgentPromptContextEnvelope.wrap(context: originNote, userMessage: prompt)
        } else {
            dispatchedText = prompt
        }

        let updated = try await bridge.orchestration.dispatchAgentMessage(
            threadID: target.id,
            text: dispatchedText,
            mode: mode,
            modelSelection: overrideSelection,
            maxAllowedRuntimeMode: callerThread?.runtimeMode
        )

        let shouldWait = obj["wait"]?.boolValue == true
        let timeoutSec = min(max(obj["timeoutSec"]?.doubleValue ?? 300, 1), 1800)

        var responseObj: [String: JSONValue] = [
            "accepted": .bool(true),
            "session": threadSummaryJSON(updated, caller: caller),
        ]

        if shouldWait {
            let waited = await waitUntilIdle(threadIDs: [target.id], timeoutSeconds: timeoutSec)
            if let latest = await bridge.orchestration.thread(id: target.id) {
                responseObj["session"] = threadSummaryJSON(latest, caller: caller)
                responseObj["latestOutput"] = latestOutputJSON(for: latest)
            }
            responseObj["timedOut"] = .bool(waited.timedOut)
        }

        return jsonResponse(.object(responseObj))
    }

    private func handleSingleSessionWait(
        sessionRef: String,
        body: Data,
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let target = try await resolveThread(ref: sessionRef, caller: caller)
        let timeoutSec = min(max(obj["timeoutSec"]?.doubleValue ?? 300, 1), 1800)
        let waited = await waitUntilIdle(threadIDs: [target.id], timeoutSeconds: timeoutSec)
        let latest = await bridge.orchestration.thread(id: target.id) ?? target
        return jsonResponse(.object([
            "timedOut": .bool(waited.timedOut),
            "session": threadSummaryJSON(latest, caller: caller),
            "latestOutput": latestOutputJSON(for: latest),
        ]))
    }

    private func handleSessionsWait(body: Data, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let rawIDs = obj["sessionIDs"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !rawIDs.isEmpty else {
            throw LocalCLIControlError.httpError(status: 400, code: "missing_session_ids", message: "Provide at least one session ID to wait for.")
        }
        var resolved: [AgentThreadRecord] = []
        for raw in rawIDs {
            resolved.append(try await resolveThread(ref: raw, caller: caller))
        }
        let timeoutSec = min(max(obj["timeoutSec"]?.doubleValue ?? 300, 1), 1800)
        let ids = resolved.map(\.id)
        let waited = await waitUntilIdle(threadIDs: ids, timeoutSeconds: timeoutSec)
        var results: [JSONValue] = []
        for id in ids {
            if let latest = await bridge.orchestration.thread(id: id) {
                results.append(.object([
                    "session": threadSummaryJSON(latest, caller: caller),
                    "latestOutput": latestOutputJSON(for: latest),
                ]))
            }
        }
        return jsonResponse(.object([
            "timedOut": .bool(waited.timedOut),
            "results": .array(results),
        ]))
    }

    private func waitUntilIdle(threadIDs: [UUID], timeoutSeconds: Double) async -> (timedOut: Bool, elapsedSeconds: Double) {
        let start = Date()
        let deadline = start.addingTimeInterval(timeoutSeconds)
        while !Task.isCancelled {
            var allIdle = true
            for id in threadIDs {
                if Task.isCancelled {
                    return (true, Date().timeIntervalSince(start))
                }
                if let t = await bridge.orchestration.thread(id: id) {
                    if t.isRunning || !t.queuedMessages.isEmpty {
                        allIdle = false
                        break
                    }
                }
            }
            if allIdle {
                return (false, Date().timeIntervalSince(start))
            }
            if Date() >= deadline {
                return (true, Date().timeIntervalSince(start))
            }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return (true, Date().timeIntervalSince(start))
            }
        }
        return (true, Date().timeIntervalSince(start))
    }

    private func handleSessionCancel(
        sessionRef: String,
        body: Data,
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let target = try await resolveThread(ref: sessionRef, caller: caller)
        try enforceOwnershipForCancelOrDelete(target: target, caller: caller)
        let callerThread = try await resolveCallerThread(caller)
        try enforceAgentWriteAllowed(callerThread: callerThread, action: "cancel sessions")

        let deleteAfter = obj["delete"]?.boolValue == true
        let clearQueue = obj["clearQueue"]?.boolValue ?? true
        _ = try await bridge.orchestration.execute(.interruptRun(threadID: target.id, clearQueue: clearQueue))
        _ = try? await bridge.orchestration.execute(.stopThread(threadID: target.id))

        if deleteAfter {
            _ = try await bridge.orchestration.execute(.deleteThread(threadID: target.id))
            revokeToken(forThreadID: target.id)
            return jsonResponse(.object([
                "cancelled": .bool(true),
                "deleted": .bool(true),
                "sessionID": .string(target.id.uuidString),
            ]))
        }

        let updated = await bridge.orchestration.thread(id: target.id) ?? target
        return jsonResponse(.object([
            "cancelled": .bool(true),
            "deleted": .bool(false),
            "session": threadSummaryJSON(updated, caller: caller),
        ]))
    }

    private func handleSessionDelete(sessionRef: String, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let target = try await resolveThread(ref: sessionRef, caller: caller)
        try enforceOwnershipForCancelOrDelete(target: target, caller: caller)
        let callerThread = try await resolveCallerThread(caller)
        try enforceAgentWriteAllowed(callerThread: callerThread, action: "delete sessions")
        _ = try await bridge.orchestration.execute(.deleteThread(threadID: target.id))
        revokeToken(forThreadID: target.id)
        return jsonResponse(.object([
            "deleted": .bool(true),
            "sessionID": .string(target.id.uuidString),
        ]))
    }

    private func handleSessionRename(
        sessionRef: String,
        body: Data,
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        let title = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            throw LocalCLIControlError.httpError(status: 400, code: "missing_title", message: "Title cannot be empty.")
        }
        let target = try await resolveThread(ref: sessionRef, caller: caller)
        if let callerThread = try await resolveCallerThread(caller) {
            try enforceAgentWriteAllowed(callerThread: callerThread, action: "rename sessions")
            if target.id != callerThread.id && target.spawnedByThreadID != callerThread.id {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "forbidden_rename",
                    message: "An agent session can only rename itself or child sessions it created."
                )
            }
        }
        let updated = try await bridge.orchestration.execute(.renameThread(threadID: target.id, title: title, isManual: true)) ?? target
        return jsonResponse(.object([
            "session": threadSummaryJSON(updated, caller: caller),
        ]))
    }

    private func handleSessionSetRuntimeMode(
        sessionRef: String,
        body: Data,
        caller: CallerIdentity
    ) async throws -> ConnectHTTPResponsePayload {
        let obj = try decodeBodyObject(body)
        guard let rawMode = obj["runtimeMode"]?.stringValue else {
            throw LocalCLIControlError.httpError(status: 400, code: "missing_runtime_mode", message: "Missing runtimeMode.")
        }
        let nextMode = try parseRuntimeMode(rawMode)
        let target = try await resolveThread(ref: sessionRef, caller: caller)

        if let callerThread = try await resolveCallerThread(caller) {
            try enforceAgentWriteAllowed(callerThread: callerThread, action: "change runtimeMode")
            guard target.spawnedByThreadID == callerThread.id else {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "forbidden_runtime_mode_change",
                    message: "An agent session can only change runtimeMode on child sessions it created."
                )
            }
            if nextMode.exceeds(callerThread.runtimeMode) {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "permission_escalation_forbidden",
                    message: "Child session runtimeMode '\(nextMode.rawValue)' cannot exceed parent session runtimeMode '\(callerThread.runtimeMode.rawValue)'."
                )
            }
        } else if let parentID = target.spawnedByThreadID,
                  let parent = await bridge.orchestration.thread(id: parentID),
                  nextMode.exceeds(parent.runtimeMode) {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "permission_escalation_forbidden",
                message: "Child session runtimeMode '\(nextMode.rawValue)' cannot exceed parent session runtimeMode '\(parent.runtimeMode.rawValue)'."
            )
        }

        let updated = try await bridge.orchestration.execute(.setRuntimeMode(threadID: target.id, runtimeMode: nextMode)) ?? target
        return jsonResponse(.object([
            "session": threadSummaryJSON(updated, caller: caller),
        ]))
    }

    private func handleSessionFocus(sessionRef: String, caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        if caller.threadID != nil {
            throw LocalCLIControlError.httpError(
                status: 403,
                code: "forbidden_focus",
                message: "Agent sessions cannot steal desktop window focus via `dif session focus`."
            )
        }
        let target = try await resolveThread(ref: sessionRef, caller: caller)
        let focused = await bridge.focusThread(target.id)
        return jsonResponse(.object([
            "focused": .bool(focused),
            "sessionID": .string(target.id.uuidString),
        ]))
    }

    private func resolveVCSCwd(query: [String: String], caller: CallerIdentity) async throws -> String {
        if let rawCwd = query["cwd"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty {
            if let callerThread = try await resolveCallerThread(caller) {
                return try await validateAgentCwd(rawCwd, callerThread: callerThread)
            }
            return (rawCwd as NSString).expandingTildeInPath
        }
        if let project = try await resolveProject(ref: query["project"] ?? "current", caller: caller) {
            return project.workspaceRoot
        }
        if let callerThread = try await resolveCallerThread(caller),
           let path = callerThread.worktreePath ?? callerThread.repoRootPath {
            return path
        }
        throw LocalCLIControlError.httpError(
            status: 400,
            code: "missing_project",
            message: "Unable to infer repository path. Pass --project <id|path> or --cwd <path>."
        )
    }

    private func handleVCSStatus(query: [String: String], caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let cwd = try await resolveVCSCwd(query: query, caller: caller)
        let result = try await bridge.vcsStatus(cwd)
        return jsonResponse(result)
    }

    private func handleVCSRefs(query: [String: String], caller: CallerIdentity) async throws -> ConnectHTTPResponsePayload {
        let cwd = try await resolveVCSCwd(query: query, caller: caller)
        let result = try await bridge.vcsRefs(cwd)
        return jsonResponse(result)
    }
}
