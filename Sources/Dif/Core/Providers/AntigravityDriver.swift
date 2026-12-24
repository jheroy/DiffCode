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
            return L(
                "Local AI provider drivers are unavailable in the Mac App Store edition.",
                "Mac App Store 版本不支持本地 AI 模型驱动。"
            )
        case .notInstalled(let kind, let detail):
            return L(
                "\(kind.displayName) is not installed: \(detail)",
                "未安装 \(kind.displayName)：\(detail)"
            )
        case .unsupportedVersion(let kind, let version, let minimum):
            let found = version ?? L("unknown", "未知")
            return L(
                "\(kind.displayName) version \(found) is unsupported; requires >= \(minimum).",
                "\(kind.displayName) 版本 \(found) 不受支持，要求版本 >= \(minimum)。"
            )
        case .configurationInvalid(let kind, let detail):
            return L(
                "\(kind.displayName) configuration error: \(detail)",
                "\(kind.displayName) 配置错误：\(detail)"
            )
        case .authenticationRequired(let kind, let detail):
            return L(
                "\(kind.displayName) requires authentication: \(detail)",
                "\(kind.displayName) 需要身份验证：\(detail)"
            )
        case .transportClosed(let kind, let detail):
            return L(
                "\(kind.displayName) connection closed: \(detail)",
                "\(kind.displayName) 连接已关闭：\(detail)"
            )
        case .protocolError(let kind, let detail):
            return L(
                "\(kind.displayName) protocol error: \(detail)",
                "\(kind.displayName) 协议错误：\(detail)"
            )
        case .timedOut(let kind, let operation):
            return L(
                "\(kind.displayName) timed out during \(operation).",
                "\(kind.displayName) 执行 \(operation) 超时。"
            )
        case .sessionNotStarted(let kind):
            return L(
                "\(kind.displayName) session is not active.",
                "\(kind.displayName) 会话尚未启动。"
            )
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

    private static let versionRegex = try! NSRegularExpression(
        pattern: #"(?:v|agy_acp_server_)?(\d+)\.(\d+)\.(\d+)"#,
        options: [.caseInsensitive]
    )

    static func parse(_ raw: String?) -> SemVer? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let match = versionRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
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
    private let cancelReadFD: Int32
    private let cancelWriteFD: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stdinClosed = false
    private var wantCloseStdin = false
    private var isTerminated = false
    private var cancelSignaled = false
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
        killGracePeriod: TimeInterval = AgentProcessBox.defaultKillGracePeriod,
        onStderrLine: (@Sendable (String) -> Void)? = nil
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

        let inWriteFD = inP.fileHandleForWriting.fileDescriptor
        _ = fcntl(inWriteFD, F_SETNOSIGPIPE, 1)
        let inFlags = fcntl(inWriteFD, F_GETFL)
        if inFlags >= 0 {
            _ = fcntl(inWriteFD, F_SETFL, inFlags | O_NONBLOCK)
        }

        var wakeFDs: [Int32] = [-1, -1]
        if Darwin.pipe(&wakeFDs) == 0 {
            for fd in wakeFDs {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                let flags = fcntl(fd, F_GETFL)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
            }
        }
        self.cancelReadFD = wakeFDs[0]
        self.cancelWriteFD = wakeFDs[1]

        var continuationRef: AsyncStream<Data>.Continuation?
        self.lines = AsyncStream<Data> { cont in
            continuationRef = cont
        }

        self.process = proc
        self.box = AgentProcessBox(killGracePeriod: killGracePeriod)
        self.inPipe = inP
        self.outPipe = outP
        self.errPipe = errP

        do {
            try proc.run()
        } catch {
            continuationRef?.finish()
            if wakeFDs[0] >= 0 { Darwin.close(wakeFDs[0]) }
            if wakeFDs[1] >= 0 { Darwin.close(wakeFDs[1]) }
            throw error
        }
        box.attach(proc)

        let cont = continuationRef!
        let errGroup = DispatchGroup()
        let errHandle = errP.fileHandleForReading
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { errGroup.leave() }
            let fd = errHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)
            var lineBuf = Data()
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    let slice = Data(buf[0..<n])
                    self?.appendStderr(slice)
                    if let onStderrLine {
                        lineBuf.append(slice)
                        while let nl = lineBuf.firstIndex(of: 0x0A) {
                            var rawLine = lineBuf[lineBuf.startIndex..<nl]
                            lineBuf.removeSubrange(lineBuf.startIndex...nl)
                            if rawLine.last == 0x0D { rawLine = rawLine.dropLast() }
                            if !rawLine.isEmpty {
                                onStderrLine(String(decoding: rawLine, as: UTF8.self))
                            }
                        }
                    }
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if let onStderrLine, !lineBuf.isEmpty {
                var tail = lineBuf
                if tail.last == 0x0D { tail = tail.dropLast() }
                if !tail.isEmpty {
                    onStderrLine(String(decoding: tail, as: UTF8.self))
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
                    var scanStart = buffer.startIndex
                    while let nlIndex = buffer[scanStart...].firstIndex(of: 0x0A) {
                        var line = buffer[scanStart..<nlIndex]
                        scanStart = buffer.index(after: nlIndex)
                        if line.last == 0x0D {
                            line = line.dropLast()
                        }
                        if !line.isEmpty {
                            cont.yield(Data(line))
                        }
                    }
                    if scanStart > buffer.startIndex {
                        if scanStart == buffer.endIndex {
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.removeSubrange(buffer.startIndex..<scanStart)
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

    deinit {
        terminateForDeinit()
        if cancelReadFD >= 0 {
            Darwin.close(cancelReadFD)
        }
        if cancelWriteFD >= 0 {
            Darwin.close(cancelWriteFD)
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

    private func isStdinUnavailable() -> Bool {
        stateLock.lock()
        let unavailable = isTerminated || wantCloseStdin || stdinClosed
        stateLock.unlock()
        return unavailable
    }

    private func signalCancelPipe() {
        stateLock.lock()
        let shouldWrite = !cancelSignaled && cancelWriteFD >= 0
        if shouldWrite {
            cancelSignaled = true
        }
        let fd = cancelWriteFD
        stateLock.unlock()
        if shouldWrite {
            var byte: UInt8 = 1
            _ = Darwin.write(fd, &byte, 1)
        }
    }

    private func closeStdinUnderWriteLock() {
        stateLock.lock()
        let shouldClose = !stdinClosed
        if shouldClose {
            stdinClosed = true
            wantCloseStdin = true
        }
        stateLock.unlock()
        if shouldClose {
            try? inPipe.fileHandleForWriting.close()
        }
    }

    private func drainDeferredStdinClose() {
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        let shouldClose = wantCloseStdin && !stdinClosed
        stateLock.unlock()
        if shouldClose {
            closeStdinUnderWriteLock()
        }
    }

    private func terminateForDeinit() {
        stateLock.lock()
        isTerminated = true
        wantCloseStdin = true
        stateLock.unlock()
        signalCancelPipe()
        box.cancel()
        writeLock.lock()
        closeStdinUnderWriteLock()
        writeLock.unlock()
    }

    func sendLine(_ data: Data) throws {
        writeLock.lock()
        defer {
            stateLock.lock()
            let shouldClose = wantCloseStdin && !stdinClosed
            stateLock.unlock()
            if shouldClose {
                closeStdinUnderWriteLock()
            }
            writeLock.unlock()
        }
        guard !isStdinUnavailable() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }
        var payload = data
        payload.append(0x0A)
        let fd = inPipe.fileHandleForWriting.fileDescriptor
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }
        var writeErrno: Int32 = 0
        let ok = payload.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                if isStdinUnavailable() {
                    writeErrno = EPIPE
                    return false
                }
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if written == -1 && errno == EINTR {
                    continue
                } else if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if isStdinUnavailable() {
                        writeErrno = EPIPE
                        return false
                    }
                    var fds: [pollfd] = [pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)]
                    if cancelReadFD >= 0 {
                        fds.append(pollfd(fd: cancelReadFD, events: Int16(POLLIN), revents: 0))
                    }
                    let ready = fds.withUnsafeMutableBufferPointer { buf in
                        Darwin.poll(buf.baseAddress, nfds_t(buf.count), 200)
                    }
                    if ready < 0 {
                        if errno == EINTR { continue }
                        writeErrno = errno
                        return false
                    }
                    if fds.count > 1 && fds[1].revents != 0 {
                        writeErrno = EPIPE
                        return false
                    }
                    if (fds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        writeErrno = EPIPE
                        return false
                    }
                } else {
                    writeErrno = errno == 0 ? EPIPE : errno
                    return false
                }
            }
            return true
        }
        if !ok {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeErrno == 0 ? EPIPE : writeErrno))
        }
    }

    func sendJSON(_ value: JSONValue) throws {
        let data = try value.encodedData()
        try sendLine(data)
    }

    func closeStdin() {
        stateLock.lock()
        wantCloseStdin = true
        stateLock.unlock()
        signalCancelPipe()
        if writeLock.try() {
            closeStdinUnderWriteLock()
            writeLock.unlock()
        } else {
            DispatchQueue.global(qos: .utility).async { [self] in
                self.drainDeferredStdinClose()
            }
        }
    }

    func signalInterrupt() {
        let pid = process.processIdentifier
        if pid > 0, process.isRunning {
            Darwin.kill(pid, SIGINT)
        }
    }

    func terminate() {
        stateLock.lock()
        isTerminated = true
        wantCloseStdin = true
        stateLock.unlock()
        signalCancelPipe()
        box.cancel()
        if writeLock.try() {
            closeStdinUnderWriteLock()
            writeLock.unlock()
        } else {
            DispatchQueue.global(qos: .utility).async { [self] in
                self.drainDeferredStdinClose()
            }
        }
    }

    func waitForExit(timeout: TimeInterval = 1.5) async {
        guard process.isRunning else { return }
        let deadline = ContinuousClock.now + .milliseconds(Int(max(0, timeout) * 1000))
        while process.isRunning, ContinuousClock.now < deadline {
            if Task.isCancelled { break }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                break
            }
        }
    }
}

/// One-shot continuation wrapper allowing ACP `steer` to resume as soon as `session/prompt` hits stdin
/// without waiting for the full response turn to complete.
final class ACPDispatchOnceSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var earlyResult: Result<Void, Error>?
    private var completed = false

    init() {}

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func attach(_ cont: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let early = earlyResult {
            earlyResult = nil
            completed = true
            lock.unlock()
            cont.resume(with: early)
            return
        }
        if completed {
            lock.unlock()
            cont.resume(throwing: CancellationError())
            return
        }
        continuation = cont
        lock.unlock()
    }

    func succeed() {
        complete(with: .success(()))
    }

    func fail(_ error: Error) {
        complete(with: .failure(error))
    }

    private func complete(with result: Result<Void, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        if let cont = continuation {
            continuation = nil
            completed = true
            lock.unlock()
            cont.resume(with: result)
        } else {
            earlyResult = result
            completed = true
            lock.unlock()
        }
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
    private var timeoutTasks: [String: Task<Void, Never>] = [:]
    private var cancelledKeys: Set<String> = []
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
        try Task.checkCancellation()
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
                if isClosed {
                    cancelledKeys.remove(key)
                    cont.resume(throwing: ProviderDriverError.transportClosed(provider, "Connection is closed"))
                    return
                }
                if Task.isCancelled || cancelledKeys.remove(key) != nil {
                    cont.resume(throwing: CancellationError())
                    return
                }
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
                    let providerKind = provider
                    timeoutTasks[key] = Task { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        } catch {
                            return
                        }
                        await self?.failPending(key: key, error: ProviderDriverError.timedOut(providerKind, operation: method))
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPending(key: key)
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

    var isOpen: Bool {
        !isClosed
    }

    func failAllPending(with error: Error) {
        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()
        let remaining = pending
        pending.removeAll()
        for (_, cont) in remaining {
            cont.resume(throwing: error)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()
        cancelledKeys.removeAll()
        process.terminate()
        let err = ProviderDriverError.transportClosed(provider, "Session closed")
        let remaining = pending
        pending.removeAll()
        for (_, cont) in remaining {
            cont.resume(throwing: err)
        }
    }

    func closeAndWaitForExit(timeout: TimeInterval = 1.5) async {
        close()
        await process.waitForExit(timeout: timeout)
    }

    private func cancelPending(key: String) {
        timeoutTasks.removeValue(forKey: key)?.cancel()
        if let cont = pending.removeValue(forKey: key) {
            cont.resume(throwing: CancellationError())
        } else if !isClosed {
            cancelledKeys.insert(key)
        }
    }

    private func failPending(key: String, error: Error) {
        timeoutTasks.removeValue(forKey: key)?.cancel()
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
            for (_, task) in timeoutTasks {
                task.cancel()
            }
            timeoutTasks.removeAll()
            cancelledKeys.removeAll()
            let tail = process.stderrTail
            let detail = tail.isEmpty ? "Process exited" : tail
            let err: Error = AntigravityDriver.detectsAuthRequired(in: detail)
                ? ProviderDriverError.authenticationRequired(provider, detail: detail)
                : ProviderDriverError.transportClosed(provider, detail)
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
            if let key {
                timeoutTasks.removeValue(forKey: key)?.cancel()
                cancelledKeys.remove(key)
                if let cont = pending.removeValue(forKey: key) {
                    if let errObj = dict["error"] {
                        let msg = errObj["message"]?.stringValue ?? "JSON-RPC error"
                        let code = errObj["code"]?.intValue ?? -1
                        let dataText = errObj["data"]?.stringValue ?? ""
                        let combined = dataText.isEmpty ? "[\(code)] \(msg)" : "[\(code)] \(msg) (\(dataText))"
                        if AntigravityDriver.detectsAuthRequired(in: combined) {
                            cont.resume(throwing: ProviderDriverError.authenticationRequired(provider, detail: combined))
                        } else {
                            cont.resume(throwing: ProviderDriverError.protocolError(provider, detail: "[\(code)] \(msg)"))
                        }
                    } else {
                        cont.resume(returning: dict["result"] ?? .null)
                    }
                }
            }
            return
        }

        if let method = dict["method"]?.stringValue {
            await onNotification?(method, dict["params"])
        }
    }
}

// MARK: - Shared Thread-Safe Primitives, Attachment Encoding & ACP Helpers

/// Thread-safe string box allowing `@unchecked Sendable` session facades to expose `sessionID` without data races.
final class LockedSessionIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ initial: String = "") {
        self.value = initial
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// Thread-safe weak box holding a `JSONRPCConnection` so stderr callbacks created before the RPC actor can abort pending calls.
private final class LockedWeakRPCBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var rpc: JSONRPCConnection?

    func get() -> JSONRPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        return rpc
    }

    func set(_ connection: JSONRPCConnection) {
        lock.lock()
        rpc = connection
        lock.unlock()
    }
}

/// Shared lock-protected date formatters eliminating per-call `ISO8601DateFormatter` / `DateFormatter` allocations.
enum ProviderDateParsing {
    private static let lock = NSLock()

    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let swarmPlain: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let swarmFractional: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return isoFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed)
    }

    static func parseSwarmTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let iso = isoFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed) {
            return iso
        }
        let tz = TimeZone.current
        if swarmPlain.timeZone != tz {
            swarmPlain.timeZone = tz
            swarmFractional.timeZone = tz
        }
        return swarmPlain.date(from: trimmed) ?? swarmFractional.date(from: trimmed)
    }
}

/// Shared thinking-duration tracker for streaming provider sessions.
struct ProviderThinkingTimer: Sendable {
    private(set) var isThinking = false
    private var startDate: Date?

    mutating func reset() {
        isThinking = false
        startDate = nil
    }

    mutating func noteThinkingDelta() {
        if !isThinking {
            isThinking = true
            startDate = Date()
        }
    }

    mutating func finishIfNeeded(onDelta: @Sendable (ProviderStreamDelta) -> Void) {
        guard isThinking else { return }
        isThinking = false
        let duration = startDate.map { Date().timeIntervalSince($0) } ?? 0
        startDate = nil
        onDelta(.thinkingFinished(durationSeconds: max(0, duration)))
    }

    mutating func finishIfNeeded(onDelta: (@Sendable (ProviderStreamDelta) -> Void)?) {
        guard let onDelta else {
            if isThinking {
                isThinking = false
                startDate = nil
            }
            return
        }
        finishIfNeeded(onDelta: onDelta)
    }
}

/// Actor-isolated continuation registry for permission and user-input replies.
/// Prevents duplicate-ID continuation leaks, early-reply loss, and cancellation races.
struct ProviderPendingReplyStore {
    private enum Pending {
        case permission(CheckedContinuation<RuntimeRequestDecision, Never>)
        case userInput(CheckedContinuation<[String: [String]], Never>)
    }

    private enum EarlyReply {
        case permission(RuntimeRequestDecision)
        case userInput([String: [String]])
    }

    private var pendingByID: [String: Pending] = [:]
    private var earlyRepliesByID: [String: EarlyReply] = [:]
    private var cancelledIDs: Set<String> = []

    var pendingIDs: Set<String> {
        Set(pendingByID.keys)
    }

    mutating func registerPermission(
        id: String,
        continuation: CheckedContinuation<RuntimeRequestDecision, Never>
    ) {
        if Task.isCancelled || cancelledIDs.remove(id) != nil {
            earlyRepliesByID.removeValue(forKey: id)
            continuation.resume(returning: .cancel)
            return
        }
        if case .permission(let decision) = earlyRepliesByID.removeValue(forKey: id) {
            continuation.resume(returning: decision)
            return
        }
        if let previous = pendingByID.updateValue(.permission(continuation), forKey: id) {
            resumeCancelled(previous)
        }
    }

    mutating func registerUserInput(
        id: String,
        continuation: CheckedContinuation<[String: [String]], Never>
    ) {
        if Task.isCancelled || cancelledIDs.remove(id) != nil {
            earlyRepliesByID.removeValue(forKey: id)
            continuation.resume(returning: [:])
            return
        }
        if case .userInput(let answers) = earlyRepliesByID.removeValue(forKey: id) {
            continuation.resume(returning: answers)
            return
        }
        if let previous = pendingByID.updateValue(.userInput(continuation), forKey: id) {
            resumeCancelled(previous)
        }
    }

    mutating func resolvePermission(id: String, decision: RuntimeRequestDecision) {
        cancelledIDs.remove(id)
        if case .permission(let cont) = pendingByID.removeValue(forKey: id) {
            cont.resume(returning: decision)
        } else {
            if earlyRepliesByID.count >= 64 {
                earlyRepliesByID.removeAll(keepingCapacity: true)
            }
            earlyRepliesByID[id] = .permission(decision)
        }
    }

    mutating func resolveUserInput(id: String, answers: [String: [String]]) {
        cancelledIDs.remove(id)
        if case .userInput(let cont) = pendingByID.removeValue(forKey: id) {
            cont.resume(returning: answers)
        } else {
            if earlyRepliesByID.count >= 64 {
                earlyRepliesByID.removeAll(keepingCapacity: true)
            }
            earlyRepliesByID[id] = .userInput(answers)
        }
    }

    mutating func cancel(id: String) {
        earlyRepliesByID.removeValue(forKey: id)
        if let pending = pendingByID.removeValue(forKey: id) {
            resumeCancelled(pending)
        } else {
            if cancelledIDs.count >= 128 {
                cancelledIDs.removeAll(keepingCapacity: true)
            }
            cancelledIDs.insert(id)
        }
    }

    mutating func drainAll() {
        let replies = pendingByID
        pendingByID.removeAll()
        earlyRepliesByID.removeAll()
        cancelledIDs.removeAll()
        for (_, reply) in replies {
            resumeCancelled(reply)
        }
    }

    private func resumeCancelled(_ pending: Pending) {
        switch pending {
        case .permission(let cont): cont.resume(returning: .cancel)
        case .userInput(let cont): cont.resume(returning: [:])
        }
    }
}

/// Actor-isolated one-shot turn completion gate that buffers early completion/failure events arriving
/// before `withCheckedThrowingContinuation` installs the waiter.
struct ProviderTurnCompletionGate<Output: Sendable> {
    private var isTurnActive = false
    private var continuation: CheckedContinuation<Output, Error>?
    private var bufferedResult: Result<Output, Error>?

    mutating func beginTurn() {
        if let existing = continuation {
            continuation = nil
            existing.resume(throwing: CancellationError())
        }
        bufferedResult = nil
        isTurnActive = true
    }

    mutating func register(_ cont: CheckedContinuation<Output, Error>) {
        if let buffered = bufferedResult {
            bufferedResult = nil
            isTurnActive = false
            cont.resume(with: buffered)
            return
        }
        if Task.isCancelled || !isTurnActive {
            isTurnActive = false
            cont.resume(throwing: CancellationError())
            return
        }
        if let previous = continuation {
            previous.resume(throwing: CancellationError())
        }
        continuation = cont
    }

    mutating func complete(_ result: Result<Output, Error>) {
        guard isTurnActive else { return }
        if let cont = continuation {
            continuation = nil
            isTurnActive = false
            bufferedResult = nil
            cont.resume(with: result)
        } else if bufferedResult == nil {
            bufferedResult = result
        }
    }

    mutating func cancel() {
        complete(.failure(CancellationError()))
    }

    mutating func reset() {
        isTurnActive = false
        bufferedResult = nil
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: CancellationError())
        }
    }
}

/// Encoded image payload shared across multimodal drivers so base64 strings and data URIs are allocated once.
struct ProviderEncodedImage: Sendable, Equatable {
    let mimeType: String
    let base64: String
    let dataURI: String
}

/// Thread-safe bounded cache of base64-encoded image attachments keyed by `(path, size, mtime)`.
final class ProviderEncodedImageCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let path: String
        let size: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [Key: ProviderEncodedImage] = [:]
    private var insertionOrder: [Key] = []
    private var hits = 0
    private var misses = 0

    init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
    }

    var stats: (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses)
    }

    func lookup(_ key: Key) -> ProviderEncodedImage? {
        lock.lock()
        defer { lock.unlock() }
        if let found = entries[key] {
            hits += 1
            return found
        }
        misses += 1
        return nil
    }

    func store(_ value: ProviderEncodedImage, for key: Key) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] == nil {
            insertionOrder.append(key)
        }
        entries[key] = value
        while insertionOrder.count > maxEntries {
            let oldest = insertionOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

/// Shared multimodal attachment validator & encoder enforcing pre-read file size checks (`attributesOfItem` / `stat`)
/// and bounded `FileHandle.read(upToCount:)` text reads.
enum ProviderAttachmentEncoder {
    static let defaultMaxImageBytes = 10 * 1024 * 1024
    static let defaultMaxTextAttachmentBytes = 64_000

    enum ImageError: Error, LocalizedError, Equatable, Sendable {
        case missingPath(name: String)
        case unreadable(name: String, path: String, reason: String)
        case empty(name: String, path: String)
        case tooLarge(name: String, path: String, sizeBytes: UInt64, maxBytes: Int)

        var errorDescription: String? {
            switch self {
            case .missingPath(let name):
                return L("Missing file path for image attachment '\(name)'.", "图片附件“\(name)”缺少文件路径。")
            case .unreadable(let name, let path, let reason):
                return L("Failed to read image attachment '\(name)' at '\(path)': \(reason)", "无法读取图片附件“\(name)”（\(path)）：\(reason)")
            case .empty(let name, let path):
                return L("Image attachment '\(name)' at '\(path)' is empty.", "图片附件“\(name)”（\(path)）内容为空。")
            case .tooLarge(let name, _, let sizeBytes, let maxBytes):
                let mb = String(format: "%.1f", Double(sizeBytes) / (1024 * 1024))
                let maxMB = String(format: "%.0f", Double(maxBytes) / (1024 * 1024))
                return L(
                    "Image attachment '\(name)' (\(mb) MB) exceeds the \(maxMB) MB limit.",
                    "图片附件“\(name)”（\(mb) MB）超过 \(maxMB) MB 大小上限。"
                )
            }
        }
    }

    static func encodeImage(
        for attachment: ChatAttachment,
        maxBytes: Int = defaultMaxImageBytes,
        cache: ProviderEncodedImageCache? = nil
    ) throws -> ProviderEncodedImage {
        guard attachment.kind == .image,
              let path = ProviderInstanceConfig.nonEmpty(attachment.path) else {
            throw ImageError.missingPath(name: attachment.name)
        }
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            throw ImageError.unreadable(name: attachment.name, path: path, reason: error.localizedDescription)
        }
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else {
            throw ImageError.empty(name: attachment.name, path: path)
        }
        guard fileSize <= UInt64(max(1, maxBytes)) else {
            throw ImageError.tooLarge(name: attachment.name, path: path, sizeBytes: fileSize, maxBytes: maxBytes)
        }

        let mime = ProviderInstanceConfig.nonEmpty(attachment.mimeType)
            ?? AgentAttachmentImageStore.mimeType(forExtension: (path as NSString).pathExtension)

        let cacheKey: ProviderEncodedImageCache.Key? = {
            guard cache != nil else { return nil }
            var st = stat()
            if Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 {
                return ProviderEncodedImageCache.Key(
                    path: "\(path)|\(mime)",
                    size: UInt64(max(0, st.st_size)),
                    mtimeSec: Int(st.st_mtimespec.tv_sec),
                    mtimeNsec: Int(st.st_mtimespec.tv_nsec)
                )
            }
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let sec = Int(mtime)
            let nsec = Int((mtime - Double(sec)) * 1_000_000_000)
            return ProviderEncodedImageCache.Key(path: "\(path)|\(mime)", size: fileSize, mtimeSec: sec, mtimeNsec: nsec)
        }()

        if let cache, let cacheKey, let cached = cache.lookup(cacheKey) {
            return cached
        }

        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ImageError.unreadable(name: attachment.name, path: path, reason: error.localizedDescription)
        }
        guard !data.isEmpty else {
            throw ImageError.empty(name: attachment.name, path: path)
        }
        guard data.count <= maxBytes else {
            throw ImageError.tooLarge(name: attachment.name, path: path, sizeBytes: UInt64(data.count), maxBytes: maxBytes)
        }

        let base64 = data.base64EncodedString()
        let encoded = ProviderEncodedImage(
            mimeType: mime,
            base64: base64,
            dataURI: "data:\(mime);base64,\(base64)"
        )
        if let cache, let cacheKey {
            cache.store(encoded, for: cacheKey)
        }
        return encoded
    }

    /// Reads a UTF-8 text attachment up to `maxBytes` using `FileHandle.read(upToCount:)` without loading huge files into RAM.
    static func readBoundedTextFile(at path: String, maxBytes: Int = defaultMaxTextAttachmentBytes) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize <= UInt64(maxBytes) else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              data.count <= maxBytes,
              let text = String(data: data, encoding: .utf8),
              text.count <= maxBytes else {
            return nil
        }
        return text
    }

    static func buildACPPromptBlocks(
        prompt: String,
        attachments: [ChatAttachment],
        supportsImages: Bool,
        strictImageErrors: Bool,
        provider: T3ProviderKind,
        cache: ProviderEncodedImageCache? = nil
    ) throws -> [JSONValue] {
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
                    if let path = att.path, !path.isEmpty {
                        let range = (att.startLine != nil && att.endLine != nil) ? ":\(att.startLine!)-\(att.endLine!)" : ""
                        blocks.append(.object(["type": .string("text"), "text": .string("@\(path)\(range)")]))
                    }
                case .image:
                    if supportsImages {
                        do {
                            let img = try encodeImage(for: att, cache: cache)
                            blocks.append(.object([
                                "type": .string("image"),
                                "mimeType": .string(img.mimeType),
                                "data": .string(img.base64),
                            ]))
                        } catch {
                            if strictImageErrors {
                                throw ProviderDriverError.protocolError(
                                    provider,
                                    detail: error.localizedDescription
                                )
                            }
                            if let path = att.path, !path.isEmpty {
                                blocks.append(.object(["type": .string("text"), "text": .string("@\(path)")]))
                            }
                        }
                    } else if let path = att.path, !path.isEmpty {
                        blocks.append(.object(["type": .string("text"), "text": .string("@\(path)")]))
                    }
                }
            }
        }
        return blocks
    }
}

/// Shared usage token extraction helper reused across ACP, Claude, OpenCode, and HTTP drivers.
enum ProviderUsageParser {
    static func firstInt(in primary: JSONValue?, fallback secondary: JSONValue? = nil, keys: [String]) -> Int? {
        for key in keys {
            if let val = primary?[key]?.intValue { return val }
            if let val = secondary?[key]?.intValue { return val }
        }
        return nil
    }

    /// Like `firstInt`, but treats zero as "absent" so a placeholder field such as
    /// `cache_read_input_tokens: 0` cannot mask a real hit reported later in the key list
    /// (CodeBuddy emits both Anthropic- and OpenAI-style cache fields in one usage object).
    static func firstPositiveInt(in primary: JSONValue?, fallback secondary: JSONValue? = nil, keys: [String]) -> Int? {
        for key in keys {
            if let val = primary?[key]?.intValue, val > 0 { return val }
            if let val = secondary?[key]?.intValue, val > 0 { return val }
        }
        return nil
    }

    static func firstDouble(in primary: JSONValue?, fallback secondary: JSONValue? = nil, keys: [String]) -> Double? {
        for key in keys {
            if let val = primary?[key]?.doubleValue, val.isFinite { return val }
            if let val = secondary?[key]?.doubleValue, val.isFinite { return val }
        }
        return nil
    }

    /// Formats consumed credits without trailing zeros (e.g. `1.91`, `0.5`, `0`).
    static func formatCredits(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (value * 10_000).rounded() / 10_000
        if abs(rounded) < 0.00005 { return "0" }
        let s = String(format: "%.4f", rounded)
        var trimmed = s
        while trimmed.contains(".") && (trimmed.hasSuffix("0") || trimmed.hasSuffix(".")) {
            trimmed.removeLast()
        }
        return trimmed
    }
}

/// Extracted CodeBuddy model quota window carried inside `_meta.usage.quota`.
struct CodeBuddyModelQuotaReading: Equatable, Sendable {
    let modelID: String
    let usedPercent: Double
    let resetAt: Date?
    let sharedModels: [String]
}

/// Deduplicates and accumulates multi-step ACP/CodeBuddy token & credit metrics across a single prompt turn.
struct ACPTurnUsageAccumulator: Sendable {
    private struct StepTokens: Sendable {
        var input: Int?
        var output: Int?
        var cached: Int?
        var cacheWrite: Int?
        var reasoning: Int?
        var total: Int?
        var inputIncludesCached: Bool?
    }

    private var requestCreditsByID: [String: Double] = [:]
    private var stepCreditsByMessageID: [String: Double] = [:]
    private var unkeyedCreditsTotal: Double = 0
    private var originalCreditsByMessageID: [String: Double] = [:]
    private var unkeyedOriginalCreditsTotal: Double = 0
    private var latestCreditsSample: Double?
    private var latestOriginalSample: Double?
    private var stepTokensByMessageID: [String: StepTokens] = [:]
    private var messageOrder: [String] = []
    private var lastContextUsed: Int?
    private var lastContextWindow: Int?
    private var lastInputIncludesCached: Bool?

    mutating func reset() {
        requestCreditsByID.removeAll(keepingCapacity: true)
        stepCreditsByMessageID.removeAll(keepingCapacity: true)
        unkeyedCreditsTotal = 0
        originalCreditsByMessageID.removeAll(keepingCapacity: true)
        unkeyedOriginalCreditsTotal = 0
        latestCreditsSample = nil
        latestOriginalSample = nil
        stepTokensByMessageID.removeAll(keepingCapacity: true)
        messageOrder.removeAll(keepingCapacity: true)
        lastContextUsed = nil
        lastContextWindow = nil
        lastInputIncludesCached = nil
    }

    mutating func ingest(update raw: JSONValue?, parsed: MessageTraceUsage) -> MessageTraceUsage {
        guard let raw else { return parsed }
        var result = parsed
        let meta = raw["_meta"]
        let nested = raw["usage"] ?? meta?["usage"]

        if let v = parsed.usedContextTokens { lastContextUsed = v }
        if let v = parsed.contextWindowTokens { lastContextWindow = v }
        if let v = parsed.inputIncludesCachedTokens { lastInputIncludesCached = v }
        if result.usedContextTokens == nil { result.usedContextTokens = lastContextUsed }
        if result.contextWindowTokens == nil { result.contextWindowTokens = lastContextWindow }

        let msgID = meta?["codebuddy.ai/messageId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Accumulate multi-step token totals when distinct `messageId`s appear within one turn.
        if let msgID, !msgID.isEmpty,
           (parsed.inputTokens != nil || parsed.outputTokens != nil || parsed.totalTokens != nil || parsed.cachedInputTokens != nil || parsed.reasoningTokens != nil) {
            if stepTokensByMessageID[msgID] == nil {
                messageOrder.append(msgID)
            }
            var step = stepTokensByMessageID[msgID] ?? StepTokens()
            if let v = parsed.inputTokens { step.input = max(step.input ?? 0, v) }
            if let v = parsed.outputTokens { step.output = max(step.output ?? 0, v) }
            if let v = parsed.cachedInputTokens { step.cached = max(step.cached ?? 0, v) }
            if let v = parsed.cacheWriteInputTokens { step.cacheWrite = max(step.cacheWrite ?? 0, v) }
            if let v = parsed.reasoningTokens { step.reasoning = max(step.reasoning ?? 0, v) }
            if let v = parsed.totalTokens { step.total = max(step.total ?? 0, v) }
            if let v = parsed.inputIncludesCachedTokens { step.inputIncludesCached = v }
            stepTokensByMessageID[msgID] = step
        }

        if !messageOrder.isEmpty {
            func sumOptional(_ selector: (StepTokens) -> Int?) -> Int? {
                var hasValue = false
                var sum = 0
                for id in messageOrder {
                    if let s = stepTokensByMessageID[id], let v = selector(s) {
                        hasValue = true
                        sum += v
                    }
                }
                return hasValue ? sum : nil
            }
            if let totalIn = sumOptional(\.input) { result.inputTokens = totalIn }
            if let totalOut = sumOptional(\.output) { result.outputTokens = totalOut }
            if let totalCached = sumOptional(\.cached) { result.cachedInputTokens = totalCached }
            if let totalCacheWrite = sumOptional(\.cacheWrite) { result.cacheWriteInputTokens = totalCacheWrite }
            if let totalReasoning = sumOptional(\.reasoning) { result.reasoningTokens = totalReasoning }
            if let totalTok = sumOptional(\.total) { result.totalTokens = totalTok }
            if result.inputIncludesCachedTokens == nil {
                result.inputIncludesCachedTokens = lastInputIncludesCached
            }
        }

        // Authoritative per-request cumulative credits from `_meta["codebuddy.ai/requestCredits"]`.
        if let reqCreditsObj = meta?["codebuddy.ai/requestCredits"]?.objectValue {
            for (reqID, val) in reqCreditsObj {
                let cleanID = reqID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanID.isEmpty, let num = val.doubleValue, num.isFinite, num >= 0 {
                    requestCreditsByID[cleanID] = max(requestCreditsByID[cleanID] ?? 0, num)
                }
            }
        }

        // Step-level credit (`_meta.usage.credit` or ACP `cost.amount`) as fallback / free-tier tracking.
        let stepCredit: Double? = {
            if let v = ProviderUsageParser.firstDouble(in: nested, fallback: raw, keys: ["credit"]),
               v.isFinite, v >= 0 {
                return v
            }
            if let amt = raw["cost"]?["amount"]?.doubleValue, amt.isFinite, amt >= 0 {
                let curr = (raw["cost"]?["currency"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if curr.isEmpty || curr == "credit" || curr == "credits" {
                    return amt
                }
            }
            return nil
        }()

        if let stepCredit {
            latestCreditsSample = stepCredit
            if let msgID, !msgID.isEmpty {
                stepCreditsByMessageID[msgID] = max(stepCreditsByMessageID[msgID] ?? 0, stepCredit)
            } else if stepCredit > 0, requestCreditsByID.isEmpty {
                unkeyedCreditsTotal += stepCredit
            }
        }

        if let orig = ProviderUsageParser.firstDouble(in: nested, fallback: raw, keys: ["original_credit", "originalCredit"]),
           orig.isFinite, orig >= 0 {
            latestOriginalSample = orig
            if let msgID, !msgID.isEmpty {
                originalCreditsByMessageID[msgID] = max(originalCreditsByMessageID[msgID] ?? 0, orig)
            } else if orig > 0 {
                unkeyedOriginalCreditsTotal += orig
            }
        }

        if !requestCreditsByID.isEmpty {
            result.creditsUsed = requestCreditsByID.values.reduce(0, +)
        } else if !stepCreditsByMessageID.isEmpty {
            result.creditsUsed = stepCreditsByMessageID.values.reduce(0, +) + unkeyedCreditsTotal
        } else if unkeyedCreditsTotal > 0 {
            result.creditsUsed = unkeyedCreditsTotal
        } else if let latestCreditsSample {
            result.creditsUsed = latestCreditsSample
        }

        if !originalCreditsByMessageID.isEmpty {
            let origSum = originalCreditsByMessageID.values.reduce(0, +) + unkeyedOriginalCreditsTotal
            if origSum > 0 {
                result.originalCredits = origSum
            }
        } else if unkeyedOriginalCreditsTotal > 0 {
            result.originalCredits = unkeyedOriginalCreditsTotal
        } else if let latestOriginalSample, latestOriginalSample > 0 {
            result.originalCredits = latestOriginalSample
        }

        return result
    }
}

/// Tracks read-only permission denials and subsequent assistant text within a single ACP prompt attempt
/// so `AntigravitySessionActor` and `GenericACPSessionActor` can recover when a read-only block aborts the turn.
struct ACPReadOnlyAttemptTracker: Sendable {
    static let maxPermissionDeniedRecoveries = 3

    private(set) var denials: [(summary: String, reason: String)] = []
    private(set) var hasTextAfterLatestDenial = false

    mutating func reset() {
        denials.removeAll(keepingCapacity: true)
        hasTextAfterLatestDenial = false
    }

    mutating func recordDenial(summary: String, reason: String) {
        denials.append((summary: summary, reason: reason))
        hasTextAfterLatestDenial = false
    }

    mutating func noteMessageDelta(_ chunk: String) {
        if !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasTextAfterLatestDenial = true
        }
    }

    func shouldRecover(
        runtimeMode: RuntimeMode,
        stopReason: String?,
        recoveryCount: Int,
        maxRecoveries: Int = Self.maxPermissionDeniedRecoveries
    ) -> Bool {
        guard runtimeMode == .readOnly,
              recoveryCount < max(0, maxRecoveries),
              !denials.isEmpty else {
            return false
        }
        return stopReason?.lowercased() == "cancelled" || !hasTextAfterLatestDenial
    }

    static func recoveryStatusNote(
        reason: String,
        attempt: Int,
        maxAttempts: Int = Self.maxPermissionDeniedRecoveries
    ) -> String {
        "Tool call blocked (\(reason)); instructing agent to continue without it (\(attempt)/\(maxAttempts))…"
    }
}

/// Shared ACP permission outcome & interaction helpers reused by `AntigravitySessionActor` and `GenericACPSessionActor`.
enum ACPSharedHelpers {
    static func selectPermissionOutcome(
        options: [JSONValue],
        preferredKinds: [String],
        allow: Bool
    ) -> JSONValue {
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

    static func resolveInteractionSelectionOutcome(
        requestID: String,
        answers: [String: [String]],
        params: JSONValue?
    ) -> JSONValue {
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

    static func executePromptWithBusyRetry(
        rpc: JSONRPCConnection,
        sessionID: String,
        promptBlocks: [JSONValue],
        signal: ACPDispatchOnceSignal?,
        isStillActive: @Sendable () async -> Bool
    ) async -> Result<JSONValue, Error> {
        defer {
            signal?.fail(CancellationError())
        }
        let maxAttempts = 8
        for attempt in 0..<maxAttempts {
            if Task.isCancelled {
                return .failure(CancellationError())
            }
            if !(await isStillActive()) {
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
                   !Task.isCancelled,
                   await isStillActive(),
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
    static let controlRPCTimeout: TimeInterval = 30
    static let configRPCTimeout: TimeInterval = 20
    static let steerDispatchTimeout: TimeInterval = 15

    /// Detects Antigravity / ACP authentication-required errors from RPC errors or stderr output.
    static func detectsAuthRequired(in text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains(authBrowserMarker) {
            return true
        }
        let lower = trimmed.lowercased()
        let markers = [
            "auth_required",
            "authentication required",
            "authentication_required",
            "silent sign-in failed",
            "keyringauth: failed to get oauth params",
            "unauthenticated",
            "not signed in",
            "please sign in",
            "sign in to antigravity",
        ]
        return markers.contains(where: { lower.contains($0) })
    }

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

    /// Removes DiffCode's own default managed isolated Antigravity profile directory when an instance is deleted.
    /// Never removes custom user-supplied `isolatedHomePath` directories.
    @discardableResult
    static func removeManagedProfileDirectory(
        for config: ProviderInstanceConfig,
        baseSupportDirectory: URL? = nil
    ) -> Bool {
        guard config.kind == .agy,
              ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) == nil else {
            return false
        }
        let root = (baseSupportDirectory ?? defaultSupportDirectory())
            .appendingPathComponent("providers", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .standardizedFileURL
        let key = instanceDirectoryKey(for: config.id)
        guard key.count == 64 else { return false }
        let target = root.appendingPathComponent(key, isDirectory: true).standardizedFileURL
        guard target.deletingLastPathComponent().path == root.path else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else { return false }
        do {
            try fm.removeItem(at: target)
            return true
        } catch {
            return false
        }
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

    func cleanupIntermediateFiles(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {
        let appDataDir = profileDirectory(for: config).appendingPathComponent("antigravity-acp", isDirectory: true)
        var allIDs = [sessionID]
        allIDs.append(contentsOf: childSessionIDs)
        _ = await Task.detached(priority: .utility) {
            Self.cleanupIntermediateFiles(in: appDataDir, sessionIDs: allIDs)
        }.value
    }

    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {
        let appDataDir = profileDirectory(for: config).appendingPathComponent("antigravity-acp", isDirectory: true)
        var allIDs = [sessionID]
        allIDs.append(contentsOf: childSessionIDs)
        await Task.detached(priority: .utility) {
            Self.deleteSessionFiles(in: appDataDir, sessionIDs: allIDs)
        }.value
    }

    @discardableResult
    func archiveSettledConversations(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String],
        excludingSessionIDs: Set<String> = []
    ) async -> Int {
        let appDataDir = profileDirectory(for: config).appendingPathComponent("antigravity-acp", isDirectory: true)
        var allIDs = [sessionID]
        allIDs.append(contentsOf: childSessionIDs)
        return await Task.detached(priority: .utility) {
            Self.archiveSettledConversations(
                in: appDataDir,
                sessionIDs: allIDs,
                excludingSessionIDs: excludingSessionIDs
            )
        }.value
    }

    @discardableResult
    func restoreArchivedConversationsIfNeeded(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String] = []
    ) async -> Int {
        let appDataDir = profileDirectory(for: config).appendingPathComponent("antigravity-acp", isDirectory: true)
        var allIDs = [sessionID]
        allIDs.append(contentsOf: childSessionIDs)
        return await Task.detached(priority: .userInitiated) {
            Self.restoreArchivedConversationsIfNeeded(in: appDataDir, sessionIDs: allIDs)
        }.value
    }

    static func sanitizeSessionFileID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              trimmed != "." else {
            return nil
        }
        return trimmed
    }

    private static let persistedDescendantsFileSuffix = ".dif-descendants.json"

    /// Walks `brain/<id>/.system_generated/{subagents/*.json,swarm/members.json}` and any persisted
    /// `annotations/<id>.dif-descendants.json` index (saved before `settle` removes `brain/`) to collect
    /// all descendant conversation IDs.
    static func collectDescendantConversationIDs(in appDataDirectory: URL, rootIDs: [String]) -> [String] {
        let fm = FileManager.default
        let brainRoot = appDataDirectory.appendingPathComponent("brain", isDirectory: true)
        let annotationsRoot = appDataDirectory.appendingPathComponent("annotations", isDirectory: true)
        var visited = Set<String>()
        var ordered: [String] = []
        var queue: [String] = []

        for raw in rootIDs {
            if let clean = sanitizeSessionFileID(raw), visited.insert(clean).inserted {
                ordered.append(clean)
                queue.append(clean)
            }
        }

        while !queue.isEmpty {
            let current = queue.removeFirst()

            let persistedFile = annotationsRoot
                .appendingPathComponent("\(current)\(persistedDescendantsFileSuffix)", isDirectory: false)
            if let data = try? Data(contentsOf: persistedFile),
               let savedIDs = try? JSONDecoder().decode([String].self, from: data) {
                for raw in savedIDs {
                    if let clean = sanitizeSessionFileID(raw), visited.insert(clean).inserted {
                        ordered.append(clean)
                        queue.append(clean)
                    }
                }
            }

            let sysDir = brainRoot
                .appendingPathComponent(current, isDirectory: true)
                .appendingPathComponent(".system_generated", isDirectory: true)

            let subagentsDir = sysDir.appendingPathComponent("subagents", isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: subagentsDir, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension.lowercased() == "json" {
                    let baseName = file.deletingPathExtension().lastPathComponent
                    if let clean = sanitizeSessionFileID(baseName), visited.insert(clean).inserted {
                        ordered.append(clean)
                        queue.append(clean)
                    }
                    if let data = try? Data(contentsOf: file),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        for key in ["conversationId", "conversation_id", "sessionId", "session_id", "id"] {
                            if let val = obj[key] as? String,
                               let clean = sanitizeSessionFileID(val),
                               visited.insert(clean).inserted {
                                ordered.append(clean)
                                queue.append(clean)
                            }
                        }
                    }
                }
            }

            let membersFile = sysDir
                .appendingPathComponent("swarm", isDirectory: true)
                .appendingPathComponent("members.json", isDirectory: false)
            if let data = try? Data(contentsOf: membersFile),
               let json = try? JSONSerialization.jsonObject(with: data) {
                var memberDicts: [[String: Any]] = []
                if let arr = json as? [[String: Any]] {
                    memberDicts = arr
                } else if let dict = json as? [String: Any],
                          let members = dict["members"] as? [[String: Any]] {
                    memberDicts = members
                } else if let dict = json as? [String: Any],
                          let membersMap = dict["members"] as? [String: [String: Any]] {
                    memberDicts = Array(membersMap.values)
                }
                for member in memberDicts {
                    for key in ["conversationId", "conversation_id", "sessionId", "session_id", "cascadeId", "cascade_id"] {
                        if let val = member[key] as? String,
                           let clean = sanitizeSessionFileID(val),
                           visited.insert(clean).inserted {
                            ordered.append(clean)
                            queue.append(clean)
                        }
                    }
                }
            }
        }
        return ordered
    }

    /// Removes only intermediate working files (`brain/<id>/` and stale `tmp/` helpers) for settled sessions.
    /// Persists discovered descendant subagent/swarm IDs under `annotations/<rootID>.dif-descendants.json`
    /// before removing `brain/` so a subsequent permanent delete still removes nested child conversations/annotations.
    @discardableResult
    static func cleanupIntermediateFiles(in appDataDirectory: URL, sessionIDs: [String]) -> Int {
        let fm = FileManager.default
        var seenRoots = Set<String>()
        let cleanRoots = sessionIDs.compactMap { raw -> String? in
            guard let clean = sanitizeSessionFileID(raw), seenRoots.insert(clean).inserted else { return nil }
            return clean
        }

        let annotationsDir = appDataDirectory.appendingPathComponent("annotations", isDirectory: true)
        var allIDSet = Set<String>()
        var allIDs: [String] = []
        for rootID in cleanRoots {
            let lineage = collectDescendantConversationIDs(in: appDataDirectory, rootIDs: [rootID])
            for id in lineage where allIDSet.insert(id).inserted {
                allIDs.append(id)
            }
            let descendants = lineage.filter { $0 != rootID }
            guard !descendants.isEmpty else { continue }

            let manifestURL = annotationsDir.appendingPathComponent(
                "\(rootID)\(persistedDescendantsFileSuffix)",
                isDirectory: false
            )
            var merged: [String] = []
            var seenMerged = Set<String>()
            if let existingData = try? Data(contentsOf: manifestURL),
               let existingIDs = try? JSONDecoder().decode([String].self, from: existingData) {
                for raw in existingIDs {
                    if let clean = sanitizeSessionFileID(raw),
                       clean != rootID,
                       seenMerged.insert(clean).inserted {
                        merged.append(clean)
                    }
                }
            }
            for id in descendants where seenMerged.insert(id).inserted {
                merged.append(id)
            }
            if !merged.isEmpty {
                try? fm.createDirectory(at: annotationsDir, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(merged) {
                    try? data.write(to: manifestURL, options: .atomic)
                }
            }
        }

        var removedCount = 0
        let brainRoot = appDataDirectory.appendingPathComponent("brain", isDirectory: true)
        for id in allIDs {
            let brainDir = brainRoot.appendingPathComponent(id, isDirectory: true)
            if fm.fileExists(atPath: brainDir.path),
               (try? fm.removeItem(at: brainDir)) != nil {
                removedCount += 1
            }
        }
        let tmpDir = appDataDirectory.appendingPathComponent("tmp", isDirectory: true)
        if fm.fileExists(atPath: tmpDir.path) {
            pruneStaleBrowserTempFiles(in: tmpDir)
        }
        return removedCount
    }

    static let archivedConversationSuffix = ".dif-archive.zlib"
    private static let archiveMagic = Data("DIFAGY01".utf8)

    private struct ArchivedConversationManifestEntry: Codable {
        var name: String
        var size: Int
    }

    /// Encodes a set of sibling conversation files (e.g. `<id>.db`, `<id>.db-wal`, `<id>.db-shm`) into a single
    /// binary frame and compresses it with zlib.
    private static func encodeConversationArchive(files: [(name: String, data: Data)]) throws -> Data {
        let manifest = files.map { ArchivedConversationManifestEntry(name: $0.name, size: $0.data.count) }
        let manifestData = try JSONEncoder().encode(manifest)
        var manifestLen = UInt32(manifestData.count).bigEndian
        let totalRawSize = archiveMagic.count + 4 + manifestData.count + files.reduce(0) { $0 + $1.data.count }
        var raw = Data()
        raw.reserveCapacity(totalRawSize)
        raw.append(archiveMagic)
        withUnsafeBytes(of: &manifestLen) { raw.append(contentsOf: $0) }
        raw.append(manifestData)
        for file in files {
            raw.append(file.data)
        }
        return try ThreadCompression.compress(raw)
    }

    /// Decompresses and decodes a conversation archive created by `encodeConversationArchive(files:)`.
    private static func decodeConversationArchive(_ compressed: Data) throws -> [(name: String, data: Data)] {
        let raw = try ThreadCompression.decompress(compressed)
        let headerSize = archiveMagic.count + 4
        guard raw.count >= headerSize, raw.prefix(archiveMagic.count) == archiveMagic else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var manifestLenBE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &manifestLenBE) { dest in
            raw.copyBytes(to: dest, from: archiveMagic.count..<headerSize)
        }
        let manifestLen = Int(UInt32(bigEndian: manifestLenBE))
        guard manifestLen >= 0, headerSize + manifestLen <= raw.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let manifestStart = headerSize
        let manifestEnd = manifestStart + manifestLen
        let manifest = try JSONDecoder().decode(
            [ArchivedConversationManifestEntry].self,
            from: raw.subdata(in: manifestStart..<manifestEnd)
        )
        var cursor = manifestEnd
        var output: [(name: String, data: Data)] = []
        output.reserveCapacity(manifest.count)
        for entry in manifest {
            guard entry.size >= 0, cursor + entry.size <= raw.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let fileData = raw.subdata(in: cursor..<(cursor + entry.size))
            output.append((entry.name, fileData))
            cursor += entry.size
        }
        guard cursor == raw.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return output
    }

    /// Compresses native `conversations/<id>.*` SQLite files for settled Antigravity sessions (and their descendants)
    /// into a single `<id>.dif-archive.zlib` bundle per session ID, verifying lossless decode before deleting originals.
    /// Sessions present in `excludingSessionIDs` are never touched.
    @discardableResult
    static func archiveSettledConversations(
        in appDataDirectory: URL,
        sessionIDs: [String],
        excludingSessionIDs: Set<String> = []
    ) -> Int {
        let fm = FileManager.default
        let conversationsDir = appDataDirectory.appendingPathComponent("conversations", isDirectory: true)
        guard fm.fileExists(atPath: conversationsDir.path),
              let dirItems = try? fm.contentsOfDirectory(
                at: conversationsDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ),
              !dirItems.isEmpty else {
            return 0
        }

        let protected = Set(excludingSessionIDs.compactMap(sanitizeSessionFileID))
        let allIDs = collectDescendantConversationIDs(in: appDataDirectory, rootIDs: sessionIDs)
            .filter { !protected.contains($0) }
        guard !allIDs.isEmpty else { return 0 }

        let targetIDSet = Set(allIDs)
        var filesBySessionID: [String: [URL]] = [:]
        for item in dirItems {
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                continue
            }
            let name = item.lastPathComponent
            if name.hasSuffix(archivedConversationSuffix) { continue }
            if targetIDSet.contains(name) {
                filesBySessionID[name, default: []].append(item)
                continue
            }
            if let dotIdx = name.firstIndex(of: ".") {
                let prefix = String(name[..<dotIdx])
                if targetIDSet.contains(prefix) {
                    filesBySessionID[prefix, default: []].append(item)
                }
            }
        }

        var archivedCount = 0
        for id in allIDs {
            guard let sourceURLs = filesBySessionID[id], !sourceURLs.isEmpty else { continue }
            autoreleasepool {
                let sortedURLs = sourceURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
                var payload: [(name: String, data: Data)] = []
                payload.reserveCapacity(sortedURLs.count)
                for url in sortedURLs {
                    guard let data = try? Data(contentsOf: url) else { return }
                    payload.append((url.lastPathComponent, data))
                }
                guard let compressed = try? encodeConversationArchive(files: payload) else { return }

                let archiveURL = conversationsDir.appendingPathComponent("\(id)\(archivedConversationSuffix)", isDirectory: false)
                do {
                    try compressed.write(to: archiveURL, options: .atomic)
                    // Verify the archive can be decoded cleanly before deleting original SQLite files.
                    let writtenData = try Data(contentsOf: archiveURL)
                    let verified = try decodeConversationArchive(writtenData)
                    guard verified.count == payload.count,
                          zip(verified, payload).allSatisfy({ $0.name == $1.name && $0.data.count == $1.data.count }) else {
                        try? fm.removeItem(at: archiveURL)
                        return
                    }
                    for url in sortedURLs {
                        try? fm.removeItem(at: url)
                    }
                    archivedCount += 1
                } catch {
                    try? fm.removeItem(at: archiveURL)
                }
            }
        }
        return archivedCount
    }

    /// Restores any archived `conversations/<id>.dif-archive.zlib` bundles back into their original native files
    /// before resuming or forking a previously settled Antigravity session, removing the archive once verified so
    /// re-settling later never leaves duplicate archive files.
    @discardableResult
    static func restoreArchivedConversationsIfNeeded(
        in appDataDirectory: URL,
        sessionIDs: [String]
    ) -> Int {
        let fm = FileManager.default
        let conversationsDir = appDataDirectory.appendingPathComponent("conversations", isDirectory: true)
        guard fm.fileExists(atPath: conversationsDir.path) else { return 0 }

        let allIDs = collectDescendantConversationIDs(in: appDataDirectory, rootIDs: sessionIDs)
        guard !allIDs.isEmpty else { return 0 }

        var restoredCount = 0
        for id in allIDs {
            let archiveURL = conversationsDir.appendingPathComponent("\(id)\(archivedConversationSuffix)", isDirectory: false)
            guard fm.fileExists(atPath: archiveURL.path) else { continue }
            autoreleasepool {
                guard let compressed = try? Data(contentsOf: archiveURL),
                      let entries = try? decodeConversationArchive(compressed),
                      !entries.isEmpty else {
                    return
                }
                for entry in entries {
                    guard !entry.name.isEmpty,
                          !entry.name.contains("/"),
                          !entry.name.contains("\\"),
                          !entry.name.contains(".."),
                          entry.name == id || entry.name.hasPrefix(id + ".") else {
                        return
                    }
                }
                do {
                    for entry in entries {
                        let destURL = conversationsDir.appendingPathComponent(entry.name, isDirectory: false)
                        try entry.data.write(to: destURL, options: .atomic)
                    }
                    try? fm.removeItem(at: archiveURL)
                    restoredCount += 1
                } catch {
                    return
                }
            }
        }
        return restoredCount
    }

    /// Permanently deletes all Antigravity disk artifacts (`conversations/<id>.*`, `annotations/<id>.*`, `brain/<id>/`)
    /// for the session and any child subagent/swarm conversations.
    static func deleteSessionFiles(in appDataDirectory: URL, sessionIDs: [String]) {
        let fm = FileManager.default
        let allIDs = collectDescendantConversationIDs(in: appDataDirectory, rootIDs: sessionIDs)
        guard !allIDs.isEmpty else { return }

        let idSet = Set(allIDs)
        let brainRoot = appDataDirectory.appendingPathComponent("brain", isDirectory: true)
        for id in allIDs {
            let brainDir = brainRoot.appendingPathComponent(id, isDirectory: true)
            if fm.fileExists(atPath: brainDir.path) {
                try? fm.removeItem(at: brainDir)
            }
        }

        for dirName in ["conversations", "annotations"] {
            let dir = appDataDirectory.appendingPathComponent(dirName, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                continue
            }
            for item in items {
                let name = item.lastPathComponent
                let matched = idSet.contains(name) || idSet.contains { id in
                    name.hasPrefix(id + ".")
                }
                if matched {
                    try? fm.removeItem(at: item)
                }
            }
        }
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
            if let creds = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_APPLICATION_CREDENTIALS"]) {
                env["GOOGLE_APPLICATION_CREDENTIALS"] = ProviderInstanceConfig.expandTildePath(creds) ?? creds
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
            if let creds = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["GOOGLE_APPLICATION_CREDENTIALS"]) {
                env["GOOGLE_APPLICATION_CREDENTIALS"] = ProviderInstanceConfig.expandTildePath(creds) ?? creds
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

    /// Formats a shell- and Python `shlex.split`-safe `BROWSER` command value that preserves paths containing spaces
    /// such as `~/Library/Application Support/...`.
    static func makeBrowserCommand(scriptURL: URL) -> String {
        let escaped = scriptURL.path.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'\(escaped)' %s"
    }

    /// Creates a `/bin/sh` `BROWSER` wrapper script at a colon-free path capturing auth URLs
    /// instead of launching Safari.
    func makeBrowserWrapperScript(
        in directory: URL,
        captureFile: URL,
        scriptName: String = "dif-agy-browser.sh"
    ) throws -> URL {
        let scriptURL = directory.appendingPathComponent(scriptName, isDirectory: false)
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

    private static func pruneStaleBrowserTempFiles(in tmpDir: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in entries {
            let name = url.lastPathComponent
            let isBrowserTmp = (name.hasPrefix("browser-") && name.hasSuffix(".txt"))
                || (name.hasPrefix("dif-agy-browser-") && name.hasSuffix(".sh"))
            guard isBrowserTmp else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func makeScopedBrowserHelper(in tmpDir: URL) -> (command: String?, cleanupPaths: [URL]) {
        Self.pruneStaleBrowserTempFiles(in: tmpDir)
        let token = UUID().uuidString
        let captureFile = tmpDir.appendingPathComponent("browser-\(token).txt")
        let scriptName = "dif-agy-browser-\(token).sh"
        guard let scriptURL = try? makeBrowserWrapperScript(in: tmpDir, captureFile: captureFile, scriptName: scriptName) else {
            return (nil, [captureFile])
        }
        return (Self.makeBrowserCommand(scriptURL: scriptURL), [captureFile, scriptURL])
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

    private func loadVersionCacheLocked() -> [String: CachedVersionEntry] {
        if !memoryVersionCache.isEmpty {
            return memoryVersionCache
        }
        guard let data = try? Data(contentsOf: versionCacheFileURL),
              let decoded = try? JSONDecoder().decode([String: CachedVersionEntry].self, from: data) else {
            return [:]
        }
        memoryVersionCache = decoded
        return decoded
    }

    private func loadVersionCache() -> [String: CachedVersionEntry] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return loadVersionCacheLocked()
    }

    private func saveVersionCacheEntry(_ entry: CachedVersionEntry) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        var current = loadVersionCacheLocked()
        current[entry.executablePath] = entry
        memoryVersionCache = current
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
            browserCommand: Self.makeBrowserCommand(scriptURL: browserScript),
            includeSSHConnectionForPersonalOAuth: true
        )
        env.removeValue(forKey: "DISPLAY")
        env.removeValue(forKey: "WAYLAND_DISPLAY")

        final class LoginCaptureCoordinator: @unchecked Sendable {
            private let lock = NSLock()
            private var capturedURL: String?
            private var codeTask: Task<Void, Never>?
            private var proc: InteractiveLineProcess?
            private var cancelled = false

            func attach(_ process: InteractiveLineProcess) {
                lock.lock()
                proc = process
                lock.unlock()
            }

            var url: String? {
                lock.lock()
                defer { lock.unlock() }
                return capturedURL
            }

            func recordIfNeeded(
                _ candidateURL: String,
                onAuthorizationURL: @escaping @Sendable (String) -> Void,
                provideAuthCode: @escaping @Sendable () async -> String?
            ) {
                lock.lock()
                guard capturedURL == nil, !cancelled else {
                    lock.unlock()
                    return
                }
                capturedURL = candidateURL
                let processRef = proc
                let pending = AntigravityDriver.parseAuthorizationURL(candidateURL)
                let task = Task {
                    if let rawCode = await provideAuthCode(),
                       let code = try? AntigravityDriver.extractAuthorizationCode(from: rawCode, pending: pending),
                       !code.isEmpty {
                        try? processRef?.sendLine(Data(code.utf8))
                        processRef?.closeStdin()
                    } else {
                        processRef?.terminate()
                    }
                }
                codeTask = task
                lock.unlock()
                onAuthorizationURL(candidateURL)
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let current = codeTask
                let processRef = proc
                lock.unlock()
                current?.cancel()
                processRef?.terminate()
            }

            func waitForCodeTask() async {
                let current = lock.withLock { codeTask }
                await current?.value
            }
        }

        let coordinator = LoginCaptureCoordinator()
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
            workingDirectory: tmpWork,
            onStderrLine: { line in
                if let markerRange = line.range(of: Self.authBrowserMarker) {
                    let candidate = String(line[markerRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty {
                        coordinator.recordIfNeeded(
                            candidate,
                            onAuthorizationURL: onAuthorizationURL,
                            provideAuthCode: provideAuthCode
                        )
                        return
                    }
                }
                if let urlText = Self.extractGoogleAuthURL(fromLine: line) {
                    coordinator.recordIfNeeded(
                        urlText,
                        onAuthorizationURL: onAuthorizationURL,
                        provideAuthCode: provideAuthCode
                    )
                }
            }
        )
        coordinator.attach(proc)
        defer { proc.terminate() }

        let captureWatcher = Task {
            while !Task.isCancelled && coordinator.url == nil {
                if let fileText = try? String(contentsOf: captureFile, encoding: .utf8) {
                    for rawLine in fileText.split(separator: "\n", omittingEmptySubsequences: true) {
                        let candidate = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidate.isEmpty {
                            coordinator.recordIfNeeded(
                                candidate,
                                onAuthorizationURL: onAuthorizationURL,
                                provideAuthCode: provideAuthCode
                            )
                            return
                        }
                    }
                }
                if let urlFromStderr = Self.extractGoogleAuthURL(fromLine: proc.stderrTail) {
                    coordinator.recordIfNeeded(
                        urlFromStderr,
                        onAuthorizationURL: onAuthorizationURL,
                        provideAuthCode: provideAuthCode
                    )
                    return
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        defer { captureWatcher.cancel() }

        var stdoutErrors: [String] = []
        await withTaskCancellationHandler {
            for await lineData in proc.lines {
                let text = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if let urlText = Self.extractGoogleAuthURL(fromLine: text) {
                    coordinator.recordIfNeeded(
                        urlText,
                        onAuthorizationURL: onAuthorizationURL,
                        provideAuthCode: provideAuthCode
                    )
                } else if !text.isEmpty,
                          !text.hasPrefix("Open this link"),
                          !text.hasPrefix("Please enter") {
                    stdoutErrors.append(text)
                    if stdoutErrors.count > 8 {
                        stdoutErrors.removeFirst()
                    }
                }
            }
            captureWatcher.cancel()
            await coordinator.waitForCodeTask()
        } onCancel: {
            captureWatcher.cancel()
            coordinator.cancel()
        }

        if coordinator.url == nil,
           let fileText = try? String(contentsOf: captureFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fileText.isEmpty {
            let firstURL = fileText.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? fileText
            onAuthorizationURL(firstURL)
            return InteractiveLoginResult(
                authorizationURL: firstURL,
                succeeded: (proc.terminationStatus ?? 1) == 0,
                errorMessage: nil
            )
        }

        let capturedURL = coordinator.url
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
        let browserHelper = makeScopedBrowserHelper(in: tmpDir)
        defer {
            for path in browserHelper.cleanupPaths {
                try? FileManager.default.removeItem(at: path)
            }
        }
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserHelper.command
        )

        let args = Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments)
        let rpcBox = LockedWeakRPCBox()
        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: workDir,
            onStderrLine: { line in
                if Self.detectsAuthRequired(in: line) {
                    let authErr = ProviderDriverError.authenticationRequired(.agy, detail: line)
                    Task {
                        if let activeRPC = rpcBox.get() {
                            await activeRPC.failAllPending(with: authErr)
                            await activeRPC.close()
                        }
                    }
                }
            }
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
        rpcBox.set(rpc)
        let acpDir = profile.appendingPathComponent("antigravity-acp", isDirectory: true)
        var createdSessionID = ""
        defer {
            let sid = createdSessionID
            Task.detached(priority: .utility) {
                await rpc.closeAndWaitForExit()
                if !sid.isEmpty {
                    Self.deleteSessionFiles(in: acpDir, sessionIDs: [sid])
                }
            }
        }

        let initResult = try await rpc.request(
            method: "initialize",
            params: Self.makeInitializeParams(),
            timeout: Self.controlRPCTimeout
        )
        let reportedVersion = initResult["agentInfo"]?["version"]?.stringValue
        try Self.validateVersion(reportedVersion)

        let sessionResult = try await rpc.request(
            method: "session/new",
            params: .object([
                "cwd": .string(workDir.path),
                "mcpServers": .array([]),
            ]),
            timeout: Self.controlRPCTimeout
        )
        let sessionID = sessionResult["sessionId"]?.stringValue ?? ""
        createdSessionID = sessionID
        if let opts = sessionResult["configOptions"] {
            await collector.record(configOptions: opts)
        }

        // Antigravity reports thought_level choices only for the active model, so cycle models once when probing.
        var models = Self.parseModelDescriptors(from: sessionResult)
        if !sessionID.isEmpty, models.contains(where: { !$0.supportedReasoningEfforts.isEmpty }) || sessionResult["configOptions"] != nil {
            var enriched: [ProviderModelDescriptor] = []
            for model in models where model.id != Self.defaultModelSentinel {
                await collector.resetConfigOptions()
                var setResp: JSONValue?
                if let resp = try? await rpc.request(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string("model"),
                        "value": .string(model.id),
                    ]),
                    timeout: Self.configRPCTimeout
                ) {
                    setResp = resp
                } else if let resp = try? await rpc.request(
                    method: "session/set_model",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "modelId": .string(model.id),
                    ]),
                    timeout: Self.configRPCTimeout
                ) {
                    setResp = resp
                }
                var copy = model
                if let setResp {
                    if let updatedOpts = setResp["configOptions"] {
                        await collector.record(configOptions: updatedOpts)
                    }
                    if let latestOpts = await collector.latestConfigOptions {
                        if let thinking = Self.parseThinkingOption(from: latestOpts) {
                            copy.supportedReasoningEfforts = thinking.choices.map(\.value)
                            copy.defaultReasoningEffort = thinking.currentValue ?? thinking.choices.first(where: \.isDefault)?.value
                            copy.options = [thinking]
                        } else {
                            copy.supportedReasoningEfforts = []
                            copy.defaultReasoningEffort = nil
                            copy.options = []
                        }
                    } else if !model.isDefault {
                        copy.supportedReasoningEfforts = []
                        copy.defaultReasoningEffort = nil
                        copy.options = []
                    }
                } else if !model.isDefault {
                    // Model switch failed: do not inherit another model's stale thinking configuration.
                    copy.supportedReasoningEfforts = []
                    copy.defaultReasoningEffort = nil
                    copy.options = []
                }
                enriched.append(copy)
            }
            if !enriched.isEmpty {
                models = ProviderRegistry.normalizeBaseModels(enriched)
            }
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 2.0)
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
        let browserHelper = makeScopedBrowserHelper(in: tmpDir)
        defer {
            for path in browserHelper.cleanupPaths {
                try? FileManager.default.removeItem(at: path)
            }
        }
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserHelper.command
        )
        let args = Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments)
        let rpcBox = LockedWeakRPCBox()
        guard let proc = try? InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: workDir,
            onStderrLine: { line in
                if Self.detectsAuthRequired(in: line) {
                    let authErr = ProviderDriverError.authenticationRequired(.agy, detail: line)
                    Task {
                        if let activeRPC = rpcBox.get() {
                            await activeRPC.failAllPending(with: authErr)
                            await activeRPC.close()
                        }
                    }
                }
            }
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
        rpcBox.set(rpc)
        let acpDir = profile.appendingPathComponent("antigravity-acp", isDirectory: true)
        var createdSessionID = ""
        defer {
            let sid = createdSessionID
            Task.detached(priority: .utility) {
                await rpc.closeAndWaitForExit()
                if !sid.isEmpty {
                    Self.deleteSessionFiles(in: acpDir, sessionIDs: [sid])
                }
            }
        }
        do {
            let initResult = try await rpc.request(
                method: "initialize",
                params: Self.makeInitializeParams(),
                timeout: Self.controlRPCTimeout
            )
            try Self.validateVersion(initResult["agentInfo"]?["version"]?.stringValue)
            let sessionResult = try await rpc.request(
                method: "session/new",
                params: .object([
                    "cwd": .string(workDir.path),
                    "mcpServers": .array([]),
                ]),
                timeout: Self.controlRPCTimeout
            )
            let sessionID = sessionResult["sessionId"]?.stringValue ?? ""
            createdSessionID = sessionID
            for _ in 0..<12 {
                if !(await collector.latestAvailableCommands.isEmpty) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !sessionID.isEmpty {
                _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 2.0)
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

    func clearCachedModels(forInstanceID instanceID: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedModelsByInstance.removeValue(forKey: instanceID)
        let prefix = "\(instanceID)|"
        cachedSlashCommandsByScope = cachedSlashCommandsByScope.filter { !$0.key.hasPrefix(prefix) }
        cachedRuntimeSlashCommandsByScope = cachedRuntimeSlashCommandsByScope.filter { !$0.key.hasPrefix(prefix) }
    }

    func clearAllCachedModels() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedModelsByInstance.removeAll()
        cachedSlashCommandsByScope.removeAll()
        cachedRuntimeSlashCommandsByScope.removeAll()
    }

    func clearCachedSlashCommands(forProjectPath projectPath: String) {
        let trimmed = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let rawNormalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let resolvedNormalized = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        var suffixes: Set<String> = ["|\(rawNormalized)", "|\(resolvedNormalized)"]
        if trimmed != rawNormalized {
            suffixes.insert("|\(trimmed)")
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedSlashCommandsByScope = cachedSlashCommandsByScope.filter { key, _ in
            !suffixes.contains(where: { key.hasSuffix($0) })
        }
        cachedRuntimeSlashCommandsByScope = cachedRuntimeSlashCommandsByScope.filter { key, _ in
            !suffixes.contains(where: { key.hasSuffix($0) })
        }
    }

    private func makePreparedSession(
        executable: String,
        config: ProviderInstanceConfig,
        profile: URL,
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) -> AntigravitySession {
        let tmpDir = profile.appendingPathComponent("antigravity-acp/tmp", isDirectory: true)
        let browserHelper = makeScopedBrowserHelper(in: tmpDir)
        let env = Self.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile,
            browserCommand: browserHelper.command
        )

        let instanceID = config.id
        return AntigravitySession(
            executable: executable,
            arguments: Self.buildACPArguments(profileDirectory: profile, customArguments: config.customArguments),
            environment: env,
            cwd: cwd,
            profileDirectory: profile,
            temporaryFilesToClean: browserHelper.cleanupPaths,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection,
            onSlashCommandsUpdated: { [weak self] cmds in
                self?.recordRuntimeSlashCommands(cmds, for: instanceID, cwd: cwd)
            }
        )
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
        if let trimmedResume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedResume.isEmpty {
            let appDataDir = profile.appendingPathComponent("antigravity-acp", isDirectory: true)
            _ = await Task.detached(priority: .userInitiated) {
                Self.restoreArchivedConversationsIfNeeded(in: appDataDir, sessionIDs: [trimmedResume])
            }.value
        }
        let session = makePreparedSession(
            executable: exe,
            config: config,
            profile: profile,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
        do {
            try await session.connect(resumeSessionID: resumeSessionID)
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: false,
            supportsNativeRollback: false,
            supportsForkWhileRunning: false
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
        let trimmedSource = sourceSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSource.isEmpty {
            let appDataDir = profile.appendingPathComponent("antigravity-acp", isDirectory: true)
            _ = await Task.detached(priority: .userInitiated) {
                Self.restoreArchivedConversationsIfNeeded(in: appDataDir, sessionIDs: [trimmedSource])
            }.value
        }
        let session = makePreparedSession(
            executable: exe,
            config: config,
            profile: profile,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
        do {
            let forked = try await session.connectFork(sourceSessionID: sourceSessionID)
            if !forked {
                await session.close()
                return nil
            }
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    // MARK: Pure ACP Frame Helpers (Unit-Testable)

    private static func isPluginDisabled(at pluginDirectory: URL) -> Bool {
        let manifestURL = pluginDirectory.appendingPathComponent("plugin.json", isDirectory: false)
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONValue.decode(from: data),
              case .object(let manifest) = decoded else {
            return false
        }
        return manifest["disabled"]?.boolValue == true || manifest["enabled"]?.boolValue == false
    }

    /// Returns workspace MCP config sources ordered from lowest to highest precedence:
    /// workspace plugin configs first (`.agent/plugins/*`, `.agents/plugins/*`), then top-level configs (`.agent`, `.agents`).
    private static func workspaceMCPConfigSources(
        cwd: URL,
        fileManager: FileManager = .default
    ) -> [(url: URL, pluginRoot: URL?)] {
        var sources: [(url: URL, pluginRoot: URL?)] = []
        for agentDirName in [".agent", ".agents"] {
            let pluginsDir = cwd
                .appendingPathComponent(agentDirName, isDirectory: true)
                .appendingPathComponent("plugins", isDirectory: true)
            if let pluginEntries = try? fileManager.contentsOfDirectory(
                at: pluginsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for entry in pluginEntries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    guard !isPluginDisabled(at: entry) else { continue }
                    sources.append((
                        url: entry.appendingPathComponent("mcp_config.json", isDirectory: false),
                        pluginRoot: entry.standardizedFileURL
                    ))
                }
            }
        }
        for agentDirName in [".agent", ".agents"] {
            let topConfig = cwd
                .appendingPathComponent(agentDirName, isDirectory: true)
                .appendingPathComponent("mcp_config.json", isDirectory: false)
            sources.append((url: topConfig, pluginRoot: nil))
        }
        return sources
    }

    private static func expandPluginRoot(_ value: String, pluginRoot: URL?) -> String {
        guard let pluginRoot else { return value }
        return value.replacingOccurrences(of: "${PLUGIN_ROOT}", with: pluginRoot.path)
    }

    private static func acpScalarString(_ value: JSONValue) -> String? {
        switch value {
        case .string(let s):
            return s
        case .int(let n):
            return String(n)
        case .double(let d):
            return String(d)
        case .bool(let b):
            return b ? "true" : "false"
        case .array, .object, .null:
            return nil
        }
    }

    private static func acpKeyValuePairs(from raw: JSONValue?, pluginRoot: URL? = nil) -> [JSONValue] {
        guard let raw else { return [] }
        switch raw {
        case .object(let dict):
            return dict.keys.sorted().compactMap { key in
                let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty,
                      let rawVal = dict[key],
                      let scalar = acpScalarString(rawVal) else {
                    return nil
                }
                return .object([
                    "name": .string(trimmedKey),
                    "value": .string(expandPluginRoot(scalar, pluginRoot: pluginRoot)),
                ])
            }
        case .array(let items):
            return items.compactMap { item in
                guard case .object(let obj) = item,
                      let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty,
                      let rawVal = obj["value"],
                      let scalar = acpScalarString(rawVal) else {
                    return nil
                }
                return .object([
                    "name": .string(name),
                    "value": .string(expandPluginRoot(scalar, pluginRoot: pluginRoot)),
                ])
            }
        default:
            return []
        }
    }

    private static func acpMCPServerEntry(
        name: String,
        config: [String: JSONValue],
        pluginRoot: URL?,
        fileManager: FileManager = .default
    ) -> JSONValue? {
        if let rawCommand = config["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCommand.isEmpty {
            let expandedCommand = expandPluginRoot(rawCommand, pluginRoot: pluginRoot)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expandedCommand.isEmpty else { return nil }
            if expandedCommand.hasPrefix("/"), !fileManager.isExecutableFile(atPath: expandedCommand) {
                return nil
            }
            let args = (config["args"]?.arrayValue ?? [])
                .compactMap(\.stringValue)
                .map { JSONValue.string(expandPluginRoot($0, pluginRoot: pluginRoot)) }
            let envPairs = acpKeyValuePairs(from: config["env"], pluginRoot: pluginRoot)
            return .object([
                "name": .string(name),
                "command": .string(expandedCommand),
                "args": .array(args),
                "env": .array(envPairs),
            ])
        }

        let rawURL = (config["url"]?.stringValue
            ?? config["serverUrl"]?.stringValue
            ?? config["httpUrl"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = rawURL, !url.isEmpty {
            let rawType = (config["type"]?.stringValue ?? config["transport"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let transportType = (rawType == "sse") ? "sse" : "http"
            let headerPairs = acpKeyValuePairs(from: config["headers"])
            return .object([
                "name": .string(name),
                "type": .string(transportType),
                "url": .string(url),
                "headers": .array(headerPairs),
            ])
        }

        return nil
    }

    private static func discoverACPMCPServers(
        cwd: URL,
        profileDirectory: URL?
    ) -> [String: JSONValue] {
        let fm = FileManager.default
        var sources: [(url: URL, pluginRoot: URL?)] = []
        if let profileDirectory {
            sources.append((
                url: profileDirectory
                    .appendingPathComponent("config", isDirectory: true)
                    .appendingPathComponent("mcp_config.json", isDirectory: false),
                pluginRoot: nil
            ))
        }
        sources.append(contentsOf: workspaceMCPConfigSources(cwd: cwd, fileManager: fm))

        var serversByName: [String: JSONValue] = [:]
        for source in sources {
            guard let data = try? Data(contentsOf: source.url),
                  let decoded = try? JSONValue.decode(from: data),
                  case .object(let root) = decoded,
                  case .object(let servers) = root["mcpServers"] else {
                continue
            }
            for (rawName, rawConfig) in servers {
                guard let name = sanitizeSessionFileID(rawName),
                      case .object(let cfg) = rawConfig else { continue }
                if cfg["disabled"]?.boolValue == true || cfg["enabled"]?.boolValue == false {
                    serversByName.removeValue(forKey: name)
                    continue
                }
                if let entry = acpMCPServerEntry(
                    name: name,
                    config: cfg,
                    pluginRoot: source.pluginRoot,
                    fileManager: fm
                ) {
                    serversByName[name] = entry
                }
            }
        }
        return serversByName
    }

    /// Discovers enabled, runnable workspace MCP servers formatted as ACP `mcpServers` entries so `agy acp`
    /// preloads workspace servers during `session/new`, `session/resume`, `session/load`, and `session/fork`
    /// instead of lazily deferring workspace MCP startup until after the first `session/prompt`.
    static func discoverWorkspaceACPMCPServers(cwd: URL) -> [JSONValue] {
        let serversByName = discoverACPMCPServers(cwd: cwd, profileDirectory: nil)
        return serversByName.keys.sorted().compactMap { serversByName[$0] }
    }

    /// Discovers enabled, runnable MCP server names configured in Antigravity workspace and profile config files.
    static func discoverConfiguredMCPServerNames(
        cwd: URL,
        profileDirectory: URL?
    ) -> Set<String> {
        Set(discoverACPMCPServers(cwd: cwd, profileDirectory: profileDirectory).keys)
    }

    struct MCPSchemaSnapshot: Equatable, Sendable {
        let fileCount: Int
        let latestModificationDate: Date
    }

    /// Reads the current `.json` tool schema snapshot for a single MCP server under `antigravity-acp/mcp/<server>`.
    static func mcpServerSchemaSnapshot(
        serverName: String,
        profileDirectory: URL,
        modifiedSince: Date? = nil
    ) -> MCPSchemaSnapshot? {
        guard let safeName = sanitizeSessionFileID(serverName) else { return nil }
        let fm = FileManager.default
        let serverDir = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("mcp", isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: serverDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var count = 0
        var latestMtime: Date?
        for entry in entries where entry.pathExtension.lowercased() == "json" {
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile != false else { continue }
            count += 1
            if let mtime = values?.contentModificationDate {
                latestMtime = latestMtime.map { max($0, mtime) } ?? mtime
            }
        }
        guard count > 0, let latestMtime else { return nil }
        if let modifiedSince, latestMtime < modifiedSince {
            return nil
        }
        return MCPSchemaSnapshot(fileCount: count, latestModificationDate: latestMtime)
    }

    /// Waits briefly after `session/new` / `session/resume` / `session/fork` until workspace MCP tool schema files
    /// have been written and stabilized, preventing the first prompt from racing ahead of `call_mcp_tool` registration.
    static func waitForConfiguredMCPServers(
        cwd: URL,
        profileDirectory: URL,
        since: Date,
        timeout: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(50),
        settleInterval: Duration = .milliseconds(150),
        shouldAbort: (@Sendable () async -> Bool)? = nil
    ) async {
        let expectedServers = discoverConfiguredMCPServerNames(cwd: cwd, profileDirectory: profileDirectory)
        guard !expectedServers.isEmpty, timeout > .zero else { return }

        // Allow small filesystem timestamp granularity slop when matching freshly written schemas.
        let thresholdDate = since.addingTimeInterval(-0.05)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var lastStableSnapshot: [String: MCPSchemaSnapshot]?
        var stableSince: ContinuousClock.Instant?

        while !Task.isCancelled {
            if let shouldAbort, await shouldAbort() {
                return
            }

            var currentSnapshots: [String: MCPSchemaSnapshot] = [:]
            currentSnapshots.reserveCapacity(expectedServers.count)
            for name in expectedServers {
                if let snap = mcpServerSchemaSnapshot(
                    serverName: name,
                    profileDirectory: profileDirectory,
                    modifiedSince: thresholdDate
                ) {
                    currentSnapshots[name] = snap
                }
            }

            let now = clock.now
            if currentSnapshots.count == expectedServers.count {
                if let previous = lastStableSnapshot, previous == currentSnapshots {
                    if let stableStart = stableSince, stableStart.duration(to: now) >= settleInterval {
                        return
                    }
                } else {
                    lastStableSnapshot = currentSnapshots
                    stableSince = now
                }
            } else {
                lastStableSnapshot = nil
                stableSince = nil
            }

            let remaining = now.duration(to: deadline)
            guard remaining > .zero else { return }
            let sleepDuration = min(pollInterval, remaining)
            do {
                try await clock.sleep(for: sleepDuration)
            } catch {
                return
            }
        }
    }

    static func extractCurrentConfigValues(from sessionResult: JSONValue) -> [String: String] {
        var values: [String: String] = [:]
        if let configOptions = sessionResult["configOptions"]?.arrayValue {
            for option in configOptions {
                guard let rawID = option["id"]?.stringValue ?? option["category"]?.stringValue else { continue }
                let optID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !optID.isEmpty,
                      let current = option["currentValue"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !current.isEmpty,
                      current != defaultModelSentinel else {
                    continue
                }
                values[optID] = current
            }
        }
        return values
    }

    static func shouldSkipConfigOptionUpdate(currentValue: String?, targetValue: String?) -> Bool {
        guard let current = currentValue?.trimmingCharacters(in: .whitespacesAndNewlines), !current.isEmpty,
              let target = targetValue?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
            return false
        }
        return current.caseInsensitiveCompare(target) == .orderedSame
    }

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
        var effortChoicesByBaseID: [String: [ProviderOptionChoice]] = [:]
        var creditMultiplierByBaseID: [String: Double] = [:]
        for item in available {
            guard let rawID = item["modelId"]?.stringValue ?? item["id"]?.stringValue, !rawID.isEmpty else { continue }
            let baseID = ProviderRegistry.stripEffortSuffix(id: rawID, name: rawID).baseID
            if let ctx = extractContextWindow(from: item) {
                contextWindowByBaseID[rawID] = ctx
                contextWindowByBaseID[baseID] = contextWindowByBaseID[baseID] ?? ctx
            }
            if let multiplier = parseCreditMultiplier(from: item["_meta"]?["credits"])
                ?? parseCreditMultiplier(from: item["description"]) {
                creditMultiplierByBaseID[rawID] = multiplier
                creditMultiplierByBaseID[baseID] = creditMultiplierByBaseID[baseID] ?? multiplier
            }
            if let metaEfforts = item["_meta"]?["effortOptions"]?.arrayValue {
                let parsedChoices = flattenConfigChoices(.array(metaEfforts), currentValue: nil)
                if !parsedChoices.isEmpty {
                    effortChoicesByBaseID[rawID] = parsedChoices
                    effortChoicesByBaseID[baseID] = effortChoicesByBaseID[baseID] ?? parsedChoices
                }
            }
        }

        func resolvedEffortMetadata(for id: String, baseID: String) -> (choices: [String], defaultEffort: String?, options: [ProviderOptionDescriptor]) {
            if let modelChoices = effortChoicesByBaseID[id] ?? effortChoicesByBaseID[baseID], !modelChoices.isEmpty {
                let values = modelChoices.map(\.value)
                let preferredDefault = (defaultThinking.flatMap { values.contains($0) ? $0 : nil })
                    ?? (values.contains("high") ? "high" : values.first)
                let opt = ProviderOptionDescriptor(
                    id: thinkingOption?.id ?? "thought_level",
                    category: thinkingOption?.category ?? "thought_level",
                    label: thinkingOption?.label ?? "Deep Thinking",
                    choices: modelChoices,
                    currentValue: preferredDefault
                )
                return (values, preferredDefault, [opt])
            }
            return (thinkingChoices, defaultThinking, thinkingOption.map { [$0] } ?? [])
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
                    let effortMeta = resolvedEffortMetadata(for: choice.value, baseID: stripped.baseID)
                    descriptors.append(ProviderModelDescriptor(
                        id: choice.value,
                        name: choice.label,
                        provider: .agy,
                        isDefault: choice.isDefault,
                        supportedReasoningEfforts: effortMeta.choices,
                        defaultReasoningEffort: effortMeta.defaultEffort,
                        options: effortMeta.options,
                        contextWindow: contextWindowByBaseID[choice.value] ?? contextWindowByBaseID[stripped.baseID],
                        creditMultiplier: creditMultiplierByBaseID[choice.value] ?? creditMultiplierByBaseID[stripped.baseID]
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
                let stripped = ProviderRegistry.stripEffortSuffix(id: id, name: name)
                let effortMeta = resolvedEffortMetadata(for: id, baseID: stripped.baseID)
                descriptors.append(ProviderModelDescriptor(
                    id: id,
                    name: name.isEmpty ? id : name,
                    provider: .agy,
                    isDefault: id == currentID,
                    supportedReasoningEfforts: effortMeta.choices,
                    defaultReasoningEffort: effortMeta.defaultEffort,
                    options: effortMeta.options,
                    contextWindow: extractContextWindow(from: item),
                    creditMultiplier: creditMultiplierByBaseID[id] ?? creditMultiplierByBaseID[stripped.baseID]
                ))
            }
        }

        return ProviderRegistry.normalizeBaseModels(descriptors)
    }

    static func parseCreditMultiplier(from value: JSONValue?) -> Double? {
        if let num = value?.doubleValue, num.isFinite, num >= 0 {
            return num
        }
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let pattern = #"(?:^|x)\s*([0-9]*\.?[0-9]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: raw),
              let parsed = Double(raw[range]),
              parsed.isFinite,
              parsed >= 0 else {
            return nil
        }
        return parsed
    }

    private static func extractContextWindow(from obj: JSONValue) -> Int? {
        obj["contextWindow"]?.intValue
            ?? obj["contextWindowTokens"]?.intValue
            ?? obj["maxContextTokens"]?.intValue
            ?? obj["contextLength"]?.intValue
            ?? obj["limit"]?["context"]?.intValue
            ?? obj["_meta"]?["maxInputTokens"]?.intValue
            ?? obj["_meta"]?["contextWindow"]?.intValue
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
            let locationPaths = (update["locations"]?.arrayValue ?? [])
                .compactMap { $0["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let formatted = CommandToolFormatter.format(
                rawTitle: title,
                rawKind: toolKind,
                rawInput: update["rawInput"],
                fallbackMeta: update["_meta"],
                fallbackLocationPaths: locationPaths
            )
            let resolvedKind = formatted.kind
            var input = formatted.input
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
            let rawOutputValue = update["rawOutput"] ?? update["content"]
            let output = rawOutputValue?.compactText()
            let baseUpdateStatus: ToolCallStatus = {
                if hasExplicitStatus {
                    return mappedStatus
                }
                if let output, !output.isEmpty {
                    return .outputAvailable
                }
                return .inputAvailable
            }()
            let effectiveUpdateStatus = CommandToolFormatter.resolvedToolStatus(
                baseUpdateStatus,
                output: output,
                rawOutput: rawOutputValue,
                isCommandTool: formatted.isCommandTool,
                isReadFileTool: formatted.isReadFileTool
            )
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
                        status: effectiveUpdateStatus,
                        input: input,
                        output: output
                    ))
                }
                return events
            } else {
                return [.toolCallUpdated(
                    id: id,
                    title: formatted.title.isEmpty ? nil : formatted.title,
                    status: effectiveUpdateStatus,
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
        let meta = raw["_meta"]
        let nested = raw["usage"] ?? meta?["usage"]

        let inputTokens = ProviderUsageParser.firstInt(
            in: raw,
            fallback: nested,
            keys: ["inputTokens", "input_tokens", "prompt_tokens", "promptTokens", "input"]
        )
        let outputTokens = ProviderUsageParser.firstInt(
            in: raw,
            fallback: nested,
            keys: ["outputTokens", "output_tokens", "completion_tokens", "completionTokens", "output"]
        )
        let cachedInputTokens = ProviderUsageParser.firstPositiveInt(
            in: raw,
            fallback: nested,
            keys: ["cachedReadTokens", "cachedInputTokens", "cached_read_tokens", "cache_read_input_tokens", "cached_input_tokens", "prompt_cache_hit_tokens", "cacheRead"]
        ) ?? (nested?["prompt_tokens_details"]?["cached_tokens"]?.intValue).flatMap { $0 > 0 ? $0 : nil }
        let cacheWriteInputTokens = ProviderUsageParser.firstPositiveInt(
            in: raw,
            fallback: nested,
            keys: ["cachedWriteTokens", "cacheWriteInputTokens", "cached_write_tokens", "cache_creation_input_tokens", "cache_write_input_tokens", "cacheWrite"]
        )
        let reasoningTokens = ProviderUsageParser.firstInt(
            in: raw,
            fallback: nested,
            keys: ["thoughtTokens", "reasoningTokens", "thought_tokens", "reasoning_tokens", "reasoningOutputTokens", "completion_thinking_tokens", "reasoning"]
        ) ?? nested?["completion_tokens_details"]?["reasoning_tokens"]?.intValue
        let totalTokens = ProviderUsageParser.firstInt(in: raw, fallback: nested, keys: ["totalTokens", "total_tokens"])

        let rawContextWindow = ProviderUsageParser.firstInt(
            in: raw,
            fallback: nested,
            keys: ["size", "contextWindow", "contextWindowTokens", "context_window", "context_window_tokens", "modelContextWindow"]
        )
        // Treat `size: 0` (e.g. CodeBuddy tool-credit events) as absent so we don't clobber context limits.
        let contextWindowTokens = (rawContextWindow ?? 0) > 0 ? rawContextWindow : nil
        let rawUsedContext = ProviderUsageParser.firstInt(
            in: raw,
            fallback: nested,
            keys: ["used", "usedContextTokens", "used_context_tokens"]
        )
        let usedContextTokens: Int? = {
            guard let rawUsedContext, rawUsedContext >= 0 else { return nil }
            if rawUsedContext == 0, (rawContextWindow ?? 0) == 0 {
                return nil
            }
            return rawUsedContext
        }()

        let requestCreditsTotal: Double? = {
            guard let reqObj = meta?["codebuddy.ai/requestCredits"]?.objectValue, !reqObj.isEmpty else {
                return nil
            }
            let values = reqObj.values.compactMap(\.doubleValue).filter { $0.isFinite && $0 >= 0 }
            guard !values.isEmpty else { return nil }
            return values.reduce(0, +)
        }()
        let directCredit = ProviderUsageParser.firstDouble(in: nested, fallback: raw, keys: ["credit"])
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let costCredit: Double? = {
            guard let amt = raw["cost"]?["amount"]?.doubleValue, amt.isFinite, amt >= 0 else { return nil }
            let currency = (raw["cost"]?["currency"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard currency.isEmpty || currency == "credit" || currency == "credits" else { return nil }
            return amt
        }()
        let creditsUsed = requestCreditsTotal ?? directCredit ?? costCredit
        let originalCredits = ProviderUsageParser.firstDouble(in: nested, fallback: raw, keys: ["original_credit", "originalCredit"])
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        let usesOpenAIPromptStyle = nested?["prompt_tokens"] != nil
            || nested?["prompt_cache_hit_tokens"] != nil
            || nested?["prompt_tokens_details"]?["cached_tokens"] != nil
            || raw["prompt_tokens"] != nil

        guard inputTokens != nil
            || outputTokens != nil
            || cachedInputTokens != nil
            || cacheWriteInputTokens != nil
            || reasoningTokens != nil
            || totalTokens != nil
            || contextWindowTokens != nil
            || usedContextTokens != nil
            || creditsUsed != nil
            || originalCredits != nil else {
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
            inputIncludesCachedTokens: usesOpenAIPromptStyle,
            creditsUsed: creditsUsed,
            originalCredits: originalCredits
        )
    }

    static func parseCodeBuddyQuota(from raw: JSONValue?) -> CodeBuddyModelQuotaReading? {
        guard let raw, !raw.isNull else { return nil }
        let quota = raw["_meta"]?["usage"]?["quota"] ?? raw["usage"]?["quota"] ?? raw["quota"]
        guard let quota, !quota.isNull else { return nil }
        let model = (quota["model"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty,
              let usedPct = quota["percent"]?.doubleValue,
              usedPct.isFinite else {
            return nil
        }
        let resetAt: Date? = {
            if let num = quota["reset_at"]?.doubleValue ?? quota["resetAt"]?.doubleValue, num > 0 {
                return Date(timeIntervalSince1970: num > 1_000_000_000_000 ? num / 1000 : num)
            }
            if let rawStr = quota["reset_at"]?.stringValue ?? quota["resetAt"]?.stringValue {
                let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if let epoch = Double(trimmed), epoch > 0 {
                    return Date(timeIntervalSince1970: epoch > 1_000_000_000_000 ? epoch / 1000 : epoch)
                }
                return ProviderDateParsing.parseISO8601(trimmed)
            }
            return nil
        }()
        let shared = (quota["shared_models"]?.arrayValue ?? [])
            .compactMap(\.stringValue)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return CodeBuddyModelQuotaReading(
            modelID: model,
            usedPercent: max(0, min(100, usedPct)),
            resetAt: resetAt,
            sharedModels: shared
        )
    }

    private static func mapACPToolStatus(_ raw: String?) -> ToolCallStatus {
        switch raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_") {
        case "completed", "success", "succeeded", "done", "finished", "ok": return .outputAvailable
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

    private static let reconcilableKinds: Set<String> = [
        "read", "view", "search", "grep", "glob", "find", "list", "fetch",
        "edit", "write", "patch", "delete", "move"
    ]
    private var openByID: [String: OpenTool] = [:]
    private var orderedIDs: [String] = []

    mutating func reset() {
        openByID.removeAll(keepingCapacity: true)
        orderedIDs.removeAll(keepingCapacity: true)
    }

    private static func isReconcilableTool(kind: String?, title: String?, input: String?) -> Bool {
        if let kindLower = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !kindLower.isEmpty {
            if Self.reconcilableKinds.contains(kindLower) {
                return true
            }
            if kindLower == "execute" || kindLower == "bash" || kindLower == "shell" || kindLower == "command" || kindLower == "run" {
                return false
            }
        }
        if let title, !title.isEmpty {
            let formatted = CommandToolFormatter.format(rawTitle: title, rawKind: kind, inputText: input)
            if formatted.isReadFileTool {
                return true
            }
            if let inferred = formatted.kind?.lowercased(), Self.reconcilableKinds.contains(inferred) {
                return true
            }
        }
        return false
    }

    mutating func process(
        _ delta: ProviderStreamDelta,
        pendingReplyIDs: Set<String> = []
    ) -> [ProviderStreamDelta] {
        switch delta {
        case .toolCallStarted(let id, let title, let kind, let input, _):
            if Self.isReconcilableTool(kind: kind, title: title, input: input) {
                if openByID[id] == nil {
                    orderedIDs.append(id)
                }
                openByID[id] = OpenTool(title: title.isEmpty ? nil : title, input: input)
            }
            return [delta]

        case .toolCallUpdated(let id, let title, let status, let input, _):
            if status.isTerminal {
                removeOpenTool(id: id)
            } else if openByID[id] == nil, Self.isReconcilableTool(kind: nil, title: title, input: input) {
                orderedIDs.append(id)
                openByID[id] = OpenTool(title: (title?.isEmpty == false) ? title : nil, input: input)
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

    mutating func markClosed(id: String) {
        removeOpenTool(id: id)
    }

    private mutating func removeOpenTool(id: String) {
        guard openByID.removeValue(forKey: id) != nil else { return }
        orderedIDs.removeAll { $0 == id }
    }
}

private actor ConfigOptionCollector {
    var latestConfigOptions: JSONValue?
    var latestAvailableCommands: [ProviderSlashCommandDescriptor] = []

    func resetConfigOptions() {
        latestConfigOptions = nil
    }

    func record(configOptions: JSONValue) {
        latestConfigOptions = configOptions
    }

    func record(availableCommands: [ProviderSlashCommandDescriptor]) {
        latestAvailableCommands = availableCommands
    }
}

/// Dedicated background actor for incremental `(mtime, size)` disk scanning so 350ms subagent/swarm
/// polling never blocks `AntigravitySessionActor`'s live ACP stream.
private actor AntigravitySubagentBackgroundScanner {
    private var cache = AntigravitySubagentSupport.IncrementalScanCache()

    func scan(
        profileDirectory: URL,
        rootSessionID: String,
        knownLaunchesBySubagentID: [String: AntigravitySubagentSupport.LaunchDescriptor],
        finalize: Bool,
        parentTurnWasCancelled: Bool = false,
        parentTurnDidFail: Bool = false,
        preExistingChildTranscriptSizes: [String: Int64],
        includeSubagents: Bool = true,
        rootTranscriptStartOffset: UInt64? = nil
    ) -> (snapshots: [AntigravitySubagentSupport.ScannedSubagentSnapshot], boardState: SwarmBoardState?, rootUsage: MessageTraceUsage?) {
        let snapshots: [AntigravitySubagentSupport.ScannedSubagentSnapshot] = includeSubagents
            ? AntigravitySubagentSupport.scanSubagentSnapshots(
                profileDirectory: profileDirectory,
                rootSessionID: rootSessionID,
                knownLaunchesBySubagentID: knownLaunchesBySubagentID,
                finalize: finalize,
                parentTurnWasCancelled: parentTurnWasCancelled,
                parentTurnDidFail: parentTurnDidFail,
                preExistingChildTranscriptSizes: preExistingChildTranscriptSizes,
                cache: &cache
            )
            : []
        let boardState: SwarmBoardState? = includeSubagents
            ? AntigravitySubagentSupport.scanSwarmBoardState(
                profileDirectory: profileDirectory,
                rootSessionID: rootSessionID,
                finalize: finalize,
                cache: &cache
            )
            : nil
        let rootUsage: MessageTraceUsage? = rootTranscriptStartOffset.flatMap { offset in
            AntigravitySubagentSupport.scanRootTurnUsage(
                profileDirectory: profileDirectory,
                rootSessionID: rootSessionID,
                startByteOffset: offset,
                cache: &cache
            )
        }
        return (snapshots, boardState, rootUsage)
    }

    func reset() {
        cache = AntigravitySubagentSupport.IncrementalScanCache()
    }
}

// MARK: - Antigravity Session

final class AntigravitySession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    var sessionID: String { sessionIDBox.get() }

    private let sessionIDBox = LockedSessionIDBox()
    private let temporaryFilesToClean: [URL]
    private let stateActor: AntigravitySessionActor

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        profileDirectory: URL? = nil,
        temporaryFilesToClean: [URL] = [],
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?,
        onSlashCommandsUpdated: (@Sendable ([ProviderSlashCommandDescriptor]) -> Void)? = nil
    ) {
        self.temporaryFilesToClean = temporaryFilesToClean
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

    deinit {
        for url in temporaryFilesToClean {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func connect(resumeSessionID: String?) async throws {
        let sid = try await stateActor.connect(resumeSessionID: resumeSessionID)
        sessionIDBox.set(sid)
    }

    func connectFork(sourceSessionID: String) async throws -> Bool {
        if let sid = try await stateActor.connectFork(sourceSessionID: sourceSessionID) {
            sessionIDBox.set(sid)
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

    var isAlive: Bool {
        get async {
            await stateActor.isAlive
        }
    }

    var handlesReadOnlyDenialRecoveryInternally: Bool { true }

    func close() async {
        await stateActor.close()
        for url in temporaryFilesToClean {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func buildPromptBlocks(prompt: String, attachments: [ChatAttachment]) throws -> [JSONValue] {
        try AntigravitySessionActor.buildPromptBlocks(prompt: prompt, attachments: attachments)
    }
}

private actor AntigravitySessionActor {
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private let profileDirectory: URL?
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var appliedInteractionMode: InteractionMode = .default
    private var defaultModeID: String = "default"
    private var agentVersion: SemVer?
    private var steersWithPrompt = true
    private var sessionID: String?
    private var rpc: JSONRPCConnection?
    private var isDisconnected = false
    private var authRequiredError: ProviderDriverError?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var pendingSlashCommands: [ProviderSlashCommandDescriptor] = []
    private let onSlashCommandsUpdated: (@Sendable ([ProviderSlashCommandDescriptor]) -> Void)?
    private var pendingReplies = ProviderPendingReplyStore()
    private var thinkingTimer = ProviderThinkingTimer()
    private var sessionConfigModelIDs: [String] = []
    private var sessionCatalogModelIDs: [String] = []
    private var sessionHasThoughtLevelOption: Bool = true
    private var sessionCurrentConfigValues: [String: String] = [:]
    private var sessionCurrentModelID: String?
    private var promptGeneration: UInt64 = 0
    private var activePromptSlot: (generation: UInt64, task: Task<Result<JSONValue, Error>, Never>)?
    private var turnCancelled = false
    private var trackedSubagentLaunches: [String: AntigravitySubagentSupport.LaunchDescriptor] = [:]
    private var emittedSubagentSnapshots: [String: AntigravitySubagentSupport.ScannedSubagentSnapshot] = [:]
    private var emittedSubagentStatuses: [String: AgentSubagentStatus] = [:]
    private var emittedSwarmBoardState: SwarmBoardState?
    private var pendingSwarmBoardState: SwarmBoardState?
    private var preExistingChildTranscriptSizes: [String: Int64] = [:]
    private var rootTranscriptStartOffset: UInt64 = 0
    private var emittedRootTranscriptUsage: MessageTraceUsage?
    private var hasObservedSubagentOrSwarmActivity = false
    private var subagentPollTask: Task<Void, Never>?
    private let backgroundScanner = AntigravitySubagentBackgroundScanner()
    private var suppressedTaskStepToolCallIDs: Set<String> = []
    private var toolCallTracker = AntigravityToolCallTracker()
    private var readOnlyAttemptTracker = ACPReadOnlyAttemptTracker()
    private var messageSanitizer = AntigravityStreamingMessageSanitizer()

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

    var isAlive: Bool {
        get async {
            guard !isDisconnected, authRequiredError == nil, let rpc else {
                return false
            }
            return await rpc.isOpen
        }
    }

    private func waitForConfiguredMCPServersIfNeeded(conn: JSONRPCConnection, since baseline: Date) async throws {
        if let profileDirectory {
            await AntigravityDriver.waitForConfiguredMCPServers(
                cwd: cwd,
                profileDirectory: profileDirectory,
                since: baseline,
                shouldAbort: { !(await conn.isOpen) }
            )
        }
        if let authRequiredError {
            throw authRequiredError
        }
        if isDisconnected || rpc == nil {
            throw ProviderDriverError.transportClosed(.agy, "Session disconnected while waiting for MCP servers")
        }
    }

    private func attachConnectionHandlers(on conn: JSONRPCConnection) async {
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] reason in
                Task { await self?.handleTransportDisconnect(connection: conn, reason: reason) }
            }
        )
        self.rpc = conn
    }

    private func recordValidatedAgentVersion(from initResult: JSONValue) throws {
        let versionStr = initResult["agentInfo"]?["version"]?.stringValue
        try AntigravityDriver.validateVersion(versionStr)
        let parsedVer = SemVer.parse(versionStr)
        self.agentVersion = parsedVer
        if let parsedVer {
            self.steersWithPrompt = parsedVer >= AntigravityDriver.promptSteeringVersion
        }
    }

    private func establishConnection() async throws -> (
        conn: JSONRPCConnection,
        initResult: JSONValue,
        mcpWaitBaseline: Date
    ) {
        let mcpWaitBaseline = Date()
        let process = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd,
            onStderrLine: { [weak self] line in
                if AntigravityDriver.detectsAuthRequired(in: line) {
                    Task { await self?.handleAuthRequiredDetected(detail: line) }
                }
            }
        )
        let conn = JSONRPCConnection(provider: .agy, process: process)
        await attachConnectionHandlers(on: conn)
        let initResult = try await conn.request(
            method: "initialize",
            params: AntigravityDriver.makeInitializeParams(),
            timeout: AntigravityDriver.controlRPCTimeout
        )
        try recordValidatedAgentVersion(from: initResult)
        return (conn, initResult, mcpWaitBaseline)
    }

    func connect(resumeSessionID: String?) async throws -> String {
        self.isDisconnected = false
        self.authRequiredError = nil
        self.sessionCurrentConfigValues = [:]
        self.sessionCurrentModelID = nil

        do {
            let (conn, _, mcpWaitBaseline) = try await establishConnection()

            let workspaceMCPServers = AntigravityDriver.discoverWorkspaceACPMCPServers(cwd: cwd)
            let resolvedSessionID: String
            let sessionResult: JSONValue
            if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
                do {
                    let resumed = try await conn.request(
                        method: "session/resume",
                        params: .object([
                            "sessionId": .string(resume),
                            "cwd": .string(cwd.path),
                            "mcpServers": .array(workspaceMCPServers),
                        ]),
                        timeout: AntigravityDriver.controlRPCTimeout
                    )
                    sessionResult = resumed
                    resolvedSessionID = resumed["sessionId"]?.stringValue ?? resume
                } catch {
                    if Self.isFatalSessionConnectionError(error) {
                        throw error
                    }
                    let loaded = try await conn.request(
                        method: "session/load",
                        params: .object([
                            "sessionId": .string(resume),
                            "cwd": .string(cwd.path),
                            "mcpServers": .array(workspaceMCPServers),
                        ]),
                        timeout: AntigravityDriver.controlRPCTimeout
                    )
                    sessionResult = loaded
                    resolvedSessionID = loaded["sessionId"]?.stringValue ?? resume
                }
            } else {
                let created = try await conn.request(
                    method: "session/new",
                    params: .object([
                        "cwd": .string(cwd.path),
                        "mcpServers": .array(workspaceMCPServers),
                    ]),
                    timeout: AntigravityDriver.controlRPCTimeout
                )
                guard let sid = created["sessionId"]?.stringValue, !sid.isEmpty else {
                    throw ProviderDriverError.protocolError(.agy, detail: "session/new returned no sessionId")
                }
                sessionResult = created
                resolvedSessionID = sid
            }
            self.sessionID = resolvedSessionID
            if let currentMode = ProviderInstanceConfig.nonEmpty(sessionResult["modes"]?["currentModeId"]?.stringValue),
               currentMode.lowercased() != "plan" {
                self.defaultModeID = currentMode
            }
            self.appliedInteractionMode = .default
            await backgroundScanner.reset()
            if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !resume.isEmpty,
               let profileDirectory {
                self.preExistingChildTranscriptSizes = AntigravitySubagentSupport.captureExistingChildTranscriptSizes(
                    profileDirectory: profileDirectory,
                    rootSessionID: resolvedSessionID
                )
                let initialScan = await backgroundScanner.scan(
                    profileDirectory: profileDirectory,
                    rootSessionID: resolvedSessionID,
                    knownLaunchesBySubagentID: [:],
                    finalize: true,
                    preExistingChildTranscriptSizes: preExistingChildTranscriptSizes
                )
                if let boardState = initialScan.boardState, boardState != emittedSwarmBoardState {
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
            try await waitForConfiguredMCPServersIfNeeded(conn: conn, since: mcpWaitBaseline)
            return resolvedSessionID
        } catch {
            let resolvedError = authRequiredError ?? error
            await close()
            throw resolvedError
        }
    }

    func connectFork(sourceSessionID: String) async throws -> String? {
        self.isDisconnected = false
        self.authRequiredError = nil
        self.sessionCurrentConfigValues = [:]
        self.sessionCurrentModelID = nil

        do {
            let (conn, initResult, mcpWaitBaseline) = try await establishConnection()

            let forkCap = initResult["agentCapabilities"]?["sessionCapabilities"]?["fork"]
            guard let forkCap, !forkCap.isNull else {
                await close()
                return nil
            }
            let workspaceMCPServers = AntigravityDriver.discoverWorkspaceACPMCPServers(cwd: cwd)
            let forked: JSONValue
            do {
                forked = try await conn.request(
                    method: "session/fork",
                    params: .object([
                        "sessionId": .string(sourceSessionID),
                        "cwd": .string(cwd.path),
                        "mcpServers": .array(workspaceMCPServers),
                    ]),
                    timeout: AntigravityDriver.controlRPCTimeout
                )
            } catch {
                if Self.isFatalSessionConnectionError(error) {
                    throw error
                }
                await close()
                return nil
            }
            guard let rawSID = forked["sessionId"]?.stringValue,
                  let sid = ProviderInstanceConfig.nonEmpty(rawSID),
                  sid != sourceSessionID else {
                await close()
                return nil
            }
            self.sessionID = sid
            if let currentMode = ProviderInstanceConfig.nonEmpty(forked["modes"]?["currentModeId"]?.stringValue),
               currentMode.lowercased() != "plan" {
                self.defaultModeID = currentMode
            }
            self.appliedInteractionMode = .default
            self.preExistingChildTranscriptSizes = [:]
            self.emittedSwarmBoardState = nil
            self.pendingSwarmBoardState = nil
            await backgroundScanner.reset()
            recordSessionCatalogMetadata(from: forked)
            if let modelSelection {
                try await applyModelSelection(modelSelection, on: conn, sessionID: sid)
            }
            try await waitForConfiguredMCPServersIfNeeded(conn: conn, since: mcpWaitBaseline)
            return sid
        } catch {
            let resolvedError = authRequiredError ?? error
            await close()
            throw resolvedError
        }
    }

    private static func isFatalSessionConnectionError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let driverError = error as? ProviderDriverError else { return false }
        switch driverError {
        case .authenticationRequired, .transportClosed, .timedOut, .unsupportedVersion, .notInstalled, .unavailableInAppStore:
            return true
        case .configurationInvalid, .protocolError, .sessionNotStarted:
            return false
        }
    }

    private func handleAuthRequiredDetected(detail: String) async {
        let error = ProviderDriverError.authenticationRequired(
            .agy,
            detail: L(
                "Antigravity sign-in expired or failed. Please re-sign in via Settings.",
                "Antigravity 登录状态已失效或需要重新认证，请在设置中重新登录。"
            ) + " (\(detail))"
        )
        self.authRequiredError = error
        self.isDisconnected = true
        if let activeRPC = self.rpc {
            await activeRPC.failAllPending(with: error)
            await activeRPC.close()
        }
        self.rpc = nil
        subagentPollTask?.cancel()
        subagentPollTask = nil
        let slot = activePromptSlot
        activePromptSlot = nil
        slot?.task.cancel()
        messageSanitizer.reset()
        drainPendingReplies()
    }

    private func handleTransportDisconnect(connection: JSONRPCConnection, reason: String) async {
        guard self.rpc == nil || self.rpc === connection else { return }
        self.isDisconnected = true
        if self.authRequiredError == nil && AntigravityDriver.detectsAuthRequired(in: reason) {
            self.authRequiredError = ProviderDriverError.authenticationRequired(.agy, detail: reason)
        }
        self.rpc = nil
        subagentPollTask?.cancel()
        subagentPollTask = nil
        let slot = activePromptSlot
        activePromptSlot = nil
        slot?.task.cancel()
        messageSanitizer.reset()
        drainPendingReplies()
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
        for (key, value) in AntigravityDriver.extractCurrentConfigValues(from: sessionResult) {
            sessionCurrentConfigValues[key] = value
        }
        if let currentModelID = ProviderInstanceConfig.nonEmpty(sessionResult["models"]?["currentModelId"]?.stringValue),
           currentModelID != AntigravityDriver.defaultModelSentinel {
            sessionCurrentModelID = currentModelID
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
        self.thinkingTimer.reset()
        self.toolCallTracker.reset()
        self.messageSanitizer.reset()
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

        if interactionMode != appliedInteractionMode {
            let targetModeID = interactionMode == .plan ? "plan" : defaultModeID
            _ = try? await rpc.request(
                method: "session/set_mode",
                params: .object(["sessionId": .string(sessionID), "modeId": .string(targetModeID)]),
                timeout: AntigravityDriver.configRPCTimeout
            )
            appliedInteractionMode = interactionMode
        }

        let promptBlocks = try Self.buildPromptBlocks(prompt: prompt, attachments: attachments)
        turnCancelled = false
        readOnlyAttemptTracker.reset()
        emittedRootTranscriptUsage = nil
        hasObservedSubagentOrSwarmActivity = !trackedSubagentLaunches.isEmpty
        if let profileDirectory {
            rootTranscriptStartOffset = AntigravitySubagentSupport.captureRootTranscriptByteOffset(
                profileDirectory: profileDirectory,
                rootSessionID: sessionID
            )
            startSubagentPollingIfNeeded()
        } else {
            rootTranscriptStartOffset = 0
        }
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
                var recoveryCount = 0
                while let current = activePromptSlot {
                    let result = await current.task.value
                    if turnCancelled || Task.isCancelled {
                        activePromptSlot = nil
                        throw CancellationError()
                    }
                    if promptGeneration != current.generation {
                        // Superseded by an in-flight steer prompt; keep this turn alive for the replacement prompt.
                        recoveryCount = 0
                        continue
                    }
                    activePromptSlot = nil
                    switch result {
                    case .success(let value):
                        let stopReason = value["stopReason"]?.stringValue
                        if !isDisconnected,
                           let activeRPC = self.rpc,
                           readOnlyAttemptTracker.shouldRecover(
                               runtimeMode: self.runtimeMode,
                               stopReason: stopReason,
                               recoveryCount: recoveryCount
                           ),
                           let latestDenial = readOnlyAttemptTracker.denials.last {
                            let blocked = readOnlyAttemptTracker.denials
                            recoveryCount += 1
                            readOnlyAttemptTracker.reset()
                            onDelta(.statusNote(ACPReadOnlyAttemptTracker.recoveryStatusNote(
                                reason: latestDenial.reason,
                                attempt: recoveryCount
                            )))
                            let recoveryPrompt = ACPTransport.makePermissionDeniedRecoveryPrompt(blocked: blocked)
                            let recoveryBlocks = try Self.buildPromptBlocks(prompt: recoveryPrompt, attachments: [])
                            if turnCancelled || Task.isCancelled {
                                throw CancellationError()
                            }
                            flushMessageSanitizer(onDelta: onDelta, pendingIDs: pendingReplies.pendingIDs)
                            promptGeneration &+= 1
                            let recoveryGeneration = promptGeneration
                            let recoveryTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
                                guard let self else { return .failure(CancellationError()) }
                                return await self.executeSessionPromptTask(
                                    rpc: activeRPC,
                                    sessionID: sessionID,
                                    promptBlocks: recoveryBlocks,
                                    generation: recoveryGeneration,
                                    signal: nil
                                )
                            }
                            activePromptSlot = (recoveryGeneration, recoveryTask)
                            continue
                        }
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
            let wasCancelled = turnCancelled || Task.isCancelled || (error is CancellationError)
            flushMessageSanitizer(onDelta: onDelta, pendingIDs: pendingReplies.pendingIDs)
            await stopSubagentPollingAndFlush(onDelta: onDelta, wasCancelled: wasCancelled, didFail: !wasCancelled)
            throw error
        }
        flushMessageSanitizer(onDelta: onDelta, pendingIDs: pendingReplies.pendingIDs)
        thinkingTimer.finishIfNeeded(onDelta: onDelta)
        let stopReason = response["stopReason"]?.stringValue
        let wasCancelled = turnCancelled || stopReason?.lowercased() == "cancelled"
        await stopSubagentPollingAndFlush(onDelta: onDelta, wasCancelled: wasCancelled, didFail: false)
        if !wasCancelled {
            let pendingIDs = pendingReplies.pendingIDs
            for reconciled in toolCallTracker.drainReconcilableCompletions(excluding: pendingIDs) {
                onDelta(reconciled)
            }
        }
        if let usage = AntigravityDriver.parseUsage(from: response["usage"]) {
            onDelta(.usageUpdated(reconciledACPUsage(usage)))
        }
        onDelta(.turnCompleted(stopReason: stopReason))
    }

    func steer(_ prompt: String, attachments: [ChatAttachment] = []) async throws {
        if let authError = authRequiredError {
            throw authError
        }
        guard !isDisconnected, let rpc, let sessionID, await rpc.isOpen else {
            throw ProviderDriverError.transportClosed(.agy, "Session is disconnected")
        }
        guard let previousSlot = activePromptSlot, !turnCancelled else {
            throw ProviderDriverError.protocolError(.agy, detail: "Turn already completed before steer could be delivered.")
        }
        promptGeneration &+= 1
        let steerGen = promptGeneration
        let needsInterruptFirst = !steersWithPrompt
        let promptBlocks = try Self.buildPromptBlocks(prompt: prompt, attachments: attachments)

        let signal = ACPDispatchOnceSignal()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(AntigravityDriver.steerDispatchTimeout * 1_000_000_000))
            if !Task.isCancelled {
                signal.fail(ProviderDriverError.timedOut(.agy, operation: "session/prompt(steer)"))
            }
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                signal.attach(cont)
                if Task.isCancelled {
                    signal.fail(CancellationError())
                    return
                }
                self.readOnlyAttemptTracker.reset()
                if let onDelta = self.activeDeltaHandler {
                    self.flushMessageSanitizer(onDelta: onDelta, pendingIDs: self.pendingReplies.pendingIDs)
                } else {
                    self.messageSanitizer.reset()
                }
                previousSlot.task.cancel()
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
        } onCancel: {
            timeoutTask.cancel()
            signal.fail(CancellationError())
        }
    }

    private func isPromptGenerationActive(_ generation: UInt64) -> Bool {
        !turnCancelled && promptGeneration == generation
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
        await ACPSharedHelpers.executePromptWithBusyRetry(
            rpc: rpc,
            sessionID: sessionID,
            promptBlocks: promptBlocks,
            signal: signal,
            isStillActive: { [weak self] in
                guard let self else { return false }
                return await self.isPromptGenerationActive(generation)
            }
        )
    }

    func interrupt() async throws {
        guard let rpc, let sessionID else { return }
        _ = try? await rpc.notify(
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionID)])
        )
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) {
        pendingReplies.resolvePermission(id: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        pendingReplies.resolveUserInput(id: requestID, answers: answers)
    }

    private func cancelPendingReply(id: String) {
        pendingReplies.cancel(id: id)
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        self.modelSelection = selection
        guard let rpc, let sessionID else { return }
        try await applyModelSelection(selection, on: rpc, sessionID: sessionID)
    }

    func close() async {
        isDisconnected = true
        subagentPollTask?.cancel()
        subagentPollTask = nil
        let slot = activePromptSlot
        activePromptSlot = nil
        slot?.task.cancel()
        messageSanitizer.reset()
        drainPendingReplies()
        if let rpc, let sessionID, await rpc.isOpen {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 1.0)
        }
        await rpc?.closeAndWaitForExit()
        self.rpc = nil
    }

    private func drainPendingReplies() {
        pendingReplies.drainAll()
    }

    private func applyModelSelection(_ selection: ModelSelection, on rpc: JSONRPCConnection, sessionID: String) async throws {
        let target = AntigravityDriver.resolveACPInvocationTarget(
            for: selection,
            configModelIDs: sessionConfigModelIDs,
            catalogModelIDs: sessionCatalogModelIDs,
            hasThoughtLevelOption: sessionHasThoughtLevelOption
        )
        if let primaryModel = target.configModelValue {
            let alreadyMatchedModel = AntigravityDriver.shouldSkipConfigOptionUpdate(
                currentValue: sessionCurrentConfigValues["model"],
                targetValue: primaryModel
            ) || (
                sessionCurrentConfigValues["model"] == nil &&
                AntigravityDriver.shouldSkipConfigOptionUpdate(
                    currentValue: sessionCurrentModelID,
                    targetValue: primaryModel
                )
            )
            if !alreadyMatchedModel {
                var applied = false
                for candidate in (target.fallbackModelIDs.isEmpty ? [primaryModel] : target.fallbackModelIDs) {
                    if let resp = try? await rpc.request(
                        method: "session/set_config_option",
                        params: .object([
                            "sessionId": .string(sessionID),
                            "configId": .string("model"),
                            "value": .string(candidate),
                        ]),
                        timeout: AntigravityDriver.configRPCTimeout
                    ) {
                        sessionCurrentConfigValues.removeValue(forKey: "thought_level")
                        sessionCurrentConfigValues["model"] = candidate
                        recordSessionCatalogMetadata(from: resp)
                        applied = true
                        break
                    }
                }
                if !applied {
                    for candidate in (target.fallbackModelIDs.isEmpty ? [primaryModel] : target.fallbackModelIDs) {
                        if let resp = try? await rpc.request(
                            method: "session/set_model",
                            params: .object(["sessionId": .string(sessionID), "modelId": .string(candidate)]),
                            timeout: AntigravityDriver.configRPCTimeout
                        ) {
                            sessionCurrentConfigValues.removeValue(forKey: "model")
                            sessionCurrentConfigValues.removeValue(forKey: "thought_level")
                            sessionCurrentModelID = candidate
                            recordSessionCatalogMetadata(from: resp)
                            applied = true
                            break
                        }
                    }
                }
            }
        }
        if let effort = target.thoughtLevel, !effort.isEmpty {
            let alreadyMatchedEffort = AntigravityDriver.shouldSkipConfigOptionUpdate(
                currentValue: sessionCurrentConfigValues["thought_level"],
                targetValue: effort
            )
            if !alreadyMatchedEffort {
                if let resp = try? await rpc.request(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string("thought_level"),
                        "value": .string(effort),
                    ]),
                    timeout: AntigravityDriver.configRPCTimeout
                ) {
                    sessionCurrentConfigValues["thought_level"] = effort
                    recordSessionCatalogMetadata(from: resp)
                }
            }
        }
        for opt in selection.options {
            if opt.optionID == "model", target.configModelValue != nil {
                continue
            }
            if opt.optionID == "thought_level", target.thoughtLevel != nil {
                continue
            }
            let normalizedOptID = opt.optionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if AntigravityDriver.shouldSkipConfigOptionUpdate(
                currentValue: sessionCurrentConfigValues[normalizedOptID],
                targetValue: opt.value
            ) {
                continue
            }
            if let resp = try? await rpc.request(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string(opt.optionID),
                    "value": .string(opt.value),
                ]),
                timeout: AntigravityDriver.configRPCTimeout
            ) {
                sessionCurrentConfigValues[normalizedOptID] = opt.value
                recordSessionCatalogMetadata(from: resp)
            }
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
            let pendingIDs = pendingReplies.pendingIDs
            if case .messageDelta(let rawChunk) = parsedDelta {
                let sanitized = messageSanitizer.push(rawChunk)
                if !sanitized.isEmpty {
                    emitSanitizedMessageDelta(sanitized, onDelta: onDelta, pendingIDs: pendingIDs)
                }
                continue
            }
            switch parsedDelta {
            case .thinkingDelta, .taskStepsUpdated, .toolCallStarted, .toolCallUpdated, .subagentUpdated:
                flushMessageSanitizer(onDelta: onDelta, pendingIDs: pendingIDs)
            default:
                break
            }
            for delta in toolCallTracker.process(parsedDelta, pendingReplyIDs: pendingIDs) {
                switch delta {
                case .thinkingDelta:
                    thinkingTimer.noteThinkingDelta()
                    onDelta(delta)
                case .messageDelta(let chunk):
                    readOnlyAttemptTracker.noteMessageDelta(chunk)
                    thinkingTimer.finishIfNeeded(onDelta: onDelta)
                    onDelta(delta)
                case .taskStepsUpdated:
                    thinkingTimer.finishIfNeeded(onDelta: onDelta)
                    onDelta(delta)
                case .toolCallStarted:
                    thinkingTimer.finishIfNeeded(onDelta: onDelta)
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
                    thinkingTimer.finishIfNeeded(onDelta: onDelta)
                    recordTrackedSubagentLaunch(payload)
                    emittedSubagentStatuses[payload.subagentID] = payload.status
                    hasObservedSubagentOrSwarmActivity = true
                    onDelta(delta)
                    startSubagentPollingIfNeeded()
                case .usageUpdated(let acpUsage):
                    onDelta(.usageUpdated(reconciledACPUsage(acpUsage)))
                default:
                    onDelta(delta)
                }
            }
        }
        if sawSwarmActivity || sawDelegatedChildActivity {
            hasObservedSubagentOrSwarmActivity = true
        }
        if (sawSwarmActivity || sawDelegatedChildActivity), activeDeltaHandler != nil {
            startSubagentPollingIfNeeded()
        }
    }

    private func emitSanitizedMessageDelta(
        _ chunk: String,
        onDelta: @Sendable (ProviderStreamDelta) -> Void,
        pendingIDs: Set<String>
    ) {
        guard !chunk.isEmpty else { return }
        for delta in toolCallTracker.process(.messageDelta(chunk), pendingReplyIDs: pendingIDs) {
            switch delta {
            case .messageDelta(let text):
                readOnlyAttemptTracker.noteMessageDelta(text)
                thinkingTimer.finishIfNeeded(onDelta: onDelta)
                onDelta(.messageDelta(text))
            default:
                onDelta(delta)
            }
        }
    }

    private func flushMessageSanitizer(
        onDelta: @Sendable (ProviderStreamDelta) -> Void,
        pendingIDs: Set<String>
    ) {
        let trailing = messageSanitizer.flush()
        if !trailing.isEmpty {
            emitSanitizedMessageDelta(trailing, onDelta: onDelta, pendingIDs: pendingIDs)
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

    private struct PollScanInputs: Sendable {
        let profileDirectory: URL
        let rootSessionID: String
        let launches: [String: AntigravitySubagentSupport.LaunchDescriptor]
        let preExistingSizes: [String: Int64]
        let includeSubagents: Bool
        let rootTranscriptStartOffset: UInt64
    }

    private func capturePollScanInputs() -> PollScanInputs? {
        guard activeDeltaHandler != nil, let profileDirectory, let rootSessionID = sessionID else {
            return nil
        }
        return PollScanInputs(
            profileDirectory: profileDirectory,
            rootSessionID: rootSessionID,
            launches: trackedSubagentLaunches,
            preExistingSizes: preExistingChildTranscriptSizes,
            includeSubagents: hasObservedSubagentOrSwarmActivity || !trackedSubagentLaunches.isEmpty,
            rootTranscriptStartOffset: rootTranscriptStartOffset
        )
    }

    private func reconciledACPUsage(_ acpUsage: MessageTraceUsage) -> MessageTraceUsage {
        guard let rootUsage = emittedRootTranscriptUsage,
              (rootUsage.totalTokens ?? 0) > 0 || (rootUsage.cachedInputTokens ?? 0) > 0 else {
            return acpUsage
        }
        // Keep ACP context window / credit fields while preserving multi-step transcript token & cache totals.
        var merged = acpUsage.merging(rootUsage)
        if acpUsage.usedContextTokens != nil { merged.usedContextTokens = acpUsage.usedContextTokens }
        if acpUsage.contextWindowTokens != nil { merged.contextWindowTokens = acpUsage.contextWindowTokens }
        if acpUsage.creditsUsed != nil { merged.creditsUsed = acpUsage.creditsUsed }
        if acpUsage.originalCredits != nil { merged.originalCredits = acpUsage.originalCredits }
        return merged
    }

    private func startSubagentPollingIfNeeded() {
        guard subagentPollTask == nil, profileDirectory != nil, sessionID != nil else { return }
        let scanner = backgroundScanner
        subagentPollTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { break }
                guard let self, let inputs = await self.capturePollScanInputs() else { continue }
                let scanned = await scanner.scan(
                    profileDirectory: inputs.profileDirectory,
                    rootSessionID: inputs.rootSessionID,
                    knownLaunchesBySubagentID: inputs.launches,
                    finalize: false,
                    preExistingChildTranscriptSizes: inputs.preExistingSizes,
                    includeSubagents: inputs.includeSubagents,
                    rootTranscriptStartOffset: inputs.rootTranscriptStartOffset
                )
                if Task.isCancelled { break }
                await self.applyScannedSubagentResults(
                    snapshots: scanned.snapshots,
                    boardState: scanned.boardState,
                    rootUsage: scanned.rootUsage
                )
            }
        }
    }

    private func stopSubagentPollingAndFlush(
        onDelta: @Sendable (ProviderStreamDelta) -> Void,
        wasCancelled: Bool,
        didFail: Bool
    ) async {
        subagentPollTask?.cancel()
        subagentPollTask = nil
        if let profileDirectory, let rootSessionID = sessionID {
            let launches = trackedSubagentLaunches
            let preExisting = preExistingChildTranscriptSizes
            let includeSubagents = hasObservedSubagentOrSwarmActivity || !launches.isEmpty
            let scanned = await backgroundScanner.scan(
                profileDirectory: profileDirectory,
                rootSessionID: rootSessionID,
                knownLaunchesBySubagentID: launches,
                finalize: true,
                parentTurnWasCancelled: wasCancelled,
                parentTurnDidFail: didFail,
                preExistingChildTranscriptSizes: preExisting,
                includeSubagents: includeSubagents,
                rootTranscriptStartOffset: rootTranscriptStartOffset
            )
            applyScannedSubagentResults(
                snapshots: scanned.snapshots,
                boardState: scanned.boardState,
                rootUsage: scanned.rootUsage,
                onDelta: onDelta
            )
        }
        // Converge any tracked subagent launches that never flushed a transcript or subagents/*.json to disk.
        let terminalFallbackStatus: AgentSubagentStatus = wasCancelled ? .cancelled : (didFail ? .failed : .completed)
        for subID in trackedSubagentLaunches.keys.sorted() {
            if emittedSubagentStatuses[subID]?.isTerminal == true {
                continue
            }
            guard let launch = trackedSubagentLaunches[subID] else { continue }
            emittedSubagentStatuses[subID] = terminalFallbackStatus
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: launch.subagentID,
                parentToolCallID: launch.parentToolCallID,
                childSessionID: launch.childSessionID,
                title: launch.title,
                role: launch.role,
                agentType: launch.agentType,
                modelID: launch.modelID,
                status: terminalFallbackStatus,
                prompt: launch.prompt,
                resultText: launch.resultText,
                errorMessage: terminalFallbackStatus == .failed ? L("Subagent interrupted before completion.", "子代理在完成前中断。") : nil
            )))
        }
    }

    private func applyScannedSubagentResults(
        snapshots: [AntigravitySubagentSupport.ScannedSubagentSnapshot],
        boardState: SwarmBoardState?,
        rootUsage: MessageTraceUsage?
    ) {
        guard let handler = activeDeltaHandler else { return }
        applyScannedSubagentResults(snapshots: snapshots, boardState: boardState, rootUsage: rootUsage, onDelta: handler)
    }

    private func applyScannedSubagentResults(
        snapshots: [AntigravitySubagentSupport.ScannedSubagentSnapshot],
        boardState: SwarmBoardState?,
        rootUsage: MessageTraceUsage?,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) {
        if let rootUsage, rootUsage != emittedRootTranscriptUsage {
            emittedRootTranscriptUsage = rootUsage
            onDelta(.usageUpdated(rootUsage))
        }
        for snap in snapshots {
            let subID = snap.update.subagentID
            emittedSubagentStatuses[subID] = snap.update.status
            if emittedSubagentSnapshots[subID] == snap { continue }
            emittedSubagentSnapshots[subID] = snap
            onDelta(.subagentUpdated(snap.update))
            onDelta(.subagentChildEvent(
                subagentID: subID,
                childSessionID: snap.update.childSessionID,
                event: .snapshot(snap.transcript)
            ))
        }
        if let boardState, boardState != emittedSwarmBoardState {
            pendingSwarmBoardState = nil
            emittedSwarmBoardState = boardState
            onDelta(.swarmBoardUpdated(boardState))
        }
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
                let answers: [String: [String]] = await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        pendingReplies.registerUserInput(id: requestID, continuation: cont)
                    }
                } onCancel: {
                    Task { [weak self] in
                        await self?.cancelPendingReply(id: requestID)
                    }
                }
                return ACPSharedHelpers.resolveInteractionSelectionOutcome(
                    requestID: requestID,
                    answers: answers,
                    params: params
                )
            }

            return await handlePermissionRequest(params: params)

        case "elicitation/create":
            guard let form = AntigravityDriver.parseAskQuestionElicitationForm(from: params) else {
                return .object(["action": .string("cancel")])
            }
            let requestID = "elicit-\(UUID().uuidString)"
            activeDeltaHandler?(.userInputRequested(id: requestID, title: form.title, questions: form.questions))
            let answers: [String: [String]] = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerUserInput(id: requestID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: requestID)
                }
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
            if let reqID = toolCall?["toolCallId"]?.stringValue, !reqID.isEmpty {
                toolCallTracker.markClosed(id: reqID)
            }
            return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["reject_once", "reject_always"], allow: false)
        case .readOnly:
            let decision = ACPTransport.evaluateReadOnlyPermission(params: paramsObj, repoRoot: cwd)
            if case .deny(let summary, let reason) = decision {
                readOnlyAttemptTracker.recordDenial(summary: summary, reason: reason)
                let reqID = toolCall?["toolCallId"]?.stringValue ?? "ro-denied-\(UUID().uuidString)"
                toolCallTracker.markClosed(id: reqID)
                let title = toolCall?["title"]?.stringValue ?? summary
                let detail = toolCall?["rawInput"]?.compactText(maxChars: 800)
                activeDeltaHandler?(.toolCallUpdated(
                    id: reqID,
                    title: title,
                    status: .permissionDenied,
                    input: detail,
                    output: "Read-only policy rejected (\(summary)): \(reason)"
                ))
                activeDeltaHandler?(.statusNote("Read-only policy rejected (\(summary)): \(reason)"))
            }
            return ACPSharedHelpers.selectPermissionOutcome(
                options: options,
                preferredKinds: decision.isAllowed ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"],
                allow: decision.isAllowed
            )
        case .fullAccess:
            return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["allow_always", "allow_once"], allow: true)
        case .autoAcceptEdits:
            let kind = toolCall?["kind"]?.stringValue?.lowercased() ?? ""
            if kind == "edit" || kind == "write" || kind == "read" || kind == "search" {
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["allow_once", "allow_always"], allow: true)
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
            let decision: RuntimeRequestDecision = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerPermission(id: reqID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: reqID)
                }
            }
            switch decision {
            case .allowOnce, .submitAnswers:
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["allow_once", "allow_always"], allow: true)
            case .allowAlways:
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["allow_always", "allow_once"], allow: true)
            case .denyOnce:
                toolCallTracker.markClosed(id: reqID)
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["reject_once", "reject_always"], allow: false)
            case .denyAlways:
                toolCallTracker.markClosed(id: reqID)
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["reject_always", "reject_once"], allow: false)
            case .cancel:
                toolCallTracker.markClosed(id: reqID)
                return .object(["outcome": .object(["outcome": .string("cancelled")])])
            }
        }
    }

    static func buildPromptBlocks(prompt: String, attachments: [ChatAttachment]) throws -> [JSONValue] {
        try ProviderAttachmentEncoder.buildACPPromptBlocks(
            prompt: prompt,
            attachments: attachments,
            supportsImages: true,
            strictImageErrors: true,
            provider: .agy
        )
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
