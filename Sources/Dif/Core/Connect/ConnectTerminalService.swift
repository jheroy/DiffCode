import Darwin
import Foundation

// MARK: - Terminal RPC Errors (matching t3code packages/contracts/src/terminal.ts)

enum ConnectTerminalError: Error, Sendable {
    case cwdNotFound(cwd: String)
    case cwdNotDirectory(cwd: String)
    case sessionLookup(threadId: String, terminalId: String)
    case notRunning(threadId: String, terminalId: String)
    case processChanged
    case spawnFailed(threadId: String, terminalId: String, message: String)

    func rpcErrorJSON() -> JSONValue {
        switch self {
        case let .cwdNotFound(cwd):
            return .object([
                "_tag": .string("TerminalCwdNotFoundError"),
                "cwd": .string(cwd),
                "message": .string("Terminal folder does not exist: \(cwd). Restore the folder at this path before retrying."),
            ])
        case let .cwdNotDirectory(cwd):
            return .object([
                "_tag": .string("TerminalCwdNotDirectoryError"),
                "cwd": .string(cwd),
                "message": .string("Terminal cwd is not a directory: \(cwd)"),
            ])
        case let .sessionLookup(threadId, terminalId):
            return .object([
                "_tag": .string("TerminalSessionLookupError"),
                "threadId": .string(threadId),
                "terminalId": .string(terminalId),
                "message": .string("Unknown terminal thread: \(threadId), terminal: \(terminalId)"),
            ])
        case let .notRunning(threadId, terminalId):
            return .object([
                "_tag": .string("TerminalNotRunningError"),
                "threadId": .string(threadId),
                "terminalId": .string(terminalId),
                "message": .string("Terminal is not running for thread: \(threadId), terminal: \(terminalId)"),
            ])
        case .processChanged:
            return .object([
                "_tag": .string("TerminalProcessChangedError"),
                "message": .string("Terminal process changed."),
            ])
        case let .spawnFailed(threadId, terminalId, message):
            return .object([
                "_tag": .string("TerminalWriteError"),
                "threadId": .string(threadId),
                "terminalId": .string(terminalId),
                "terminalPid": .int(0),
                "message": .string(message),
            ])
        }
    }
}

// MARK: - UTF-8 Stream Decoder & Bounded History Helpers

/// Incrementally decodes UTF-8 byte slices without splitting multi-byte scalars across chunks.
struct UTF8StreamDecoder: Sendable {
    private var pendingBytes: [UInt8] = []

    mutating func decode(_ slice: ArraySlice<UInt8>) -> String {
        guard !slice.isEmpty || !pendingBytes.isEmpty else { return "" }
        var combined: [UInt8]
        if pendingBytes.isEmpty {
            combined = Array(slice)
        } else {
            combined = pendingBytes
            combined.append(contentsOf: slice)
            pendingBytes.removeAll(keepingCapacity: true)
        }
        let trailingCount = incompleteTrailingUTF8Length(in: combined)
        if trailingCount > 0 {
            let splitIndex = combined.count - trailingCount
            pendingBytes = Array(combined[splitIndex...])
            combined.removeLast(trailingCount)
        }
        return combined.isEmpty ? "" : String(decoding: combined, as: UTF8.self)
    }

    mutating func flush() -> String {
        guard !pendingBytes.isEmpty else { return "" }
        let result = String(decoding: pendingBytes, as: UTF8.self)
        pendingBytes.removeAll(keepingCapacity: false)
        return result
    }

    private func incompleteTrailingUTF8Length(in bytes: [UInt8]) -> Int {
        ConnectUTF8Safety.incompleteTrailingUTF8Length(in: bytes)
    }
}

enum ConnectTerminalHistory {
    static let defaultMaxBufferBytes = 512 * 1024

    /// Trims `history` to at most `maxBytes` UTF-8 bytes from the tail without cutting mid-codepoint.
    static func retainedTail(_ history: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = Array(history.utf8)
        guard utf8.count > maxBytes else { return history }
        var start = utf8.count - maxBytes
        // Advance past UTF-8 continuation bytes (10xxxxxx) to land on a scalar boundary.
        while start < utf8.count, (utf8[start] & 0b1100_0000) == 0b1000_0000 {
            start += 1
        }
        return String(decoding: utf8[start...], as: UTF8.self)
    }
}

/// Amortized O(1) bounded terminal output chunk ring that avoids O(N) full-buffer string copies on the main thread.
struct ConnectTerminalHistoryBuffer: Sendable {
    let maxBytes: Int
    private var chunks: [(text: String, byteCount: Int)] = []
    private var headIndex: Int = 0
    private(set) var totalBytes: Int = 0

    init(maxBytes: Int = ConnectTerminalHistory.defaultMaxBufferBytes) {
        self.maxBytes = max(1, maxBytes)
    }

    mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        let chunkBytes = chunk.utf8.count
        if chunkBytes >= maxBytes {
            let trimmed = ConnectTerminalHistory.retainedTail(chunk, maxBytes: maxBytes)
            chunks = [(trimmed, trimmed.utf8.count)]
            headIndex = 0
            totalBytes = trimmed.utf8.count
            return
        }
        chunks.append((chunk, chunkBytes))
        totalBytes += chunkBytes
        while totalBytes > maxBytes, headIndex < chunks.count - 1 {
            totalBytes -= chunks[headIndex].byteCount
            headIndex += 1
        }
        if headIndex >= 64, headIndex * 2 >= chunks.count {
            chunks.removeFirst(headIndex)
            headIndex = 0
        }
    }

    mutating func clear() {
        chunks.removeAll(keepingCapacity: false)
        headIndex = 0
        totalBytes = 0
    }

    func snapshot(maxBytes requestedMaxBytes: Int? = nil) -> String {
        let activeCount = chunks.count - headIndex
        guard activeCount > 0 else { return "" }
        let limit = requestedMaxBytes.map { max(0, $0) } ?? maxBytes
        guard limit > 0 else { return "" }

        var startIndex = chunks.count
        var accumulated = 0
        while startIndex > headIndex {
            let candidate = startIndex - 1
            let nextTotal = accumulated + chunks[candidate].byteCount
            startIndex = candidate
            accumulated = nextTotal
            if accumulated >= limit {
                break
            }
        }

        var joined = ""
        joined.reserveCapacity(min(accumulated, limit + 4096))
        for idx in startIndex..<chunks.count {
            joined.append(chunks[idx].text)
        }
        if accumulated > limit {
            return ConnectTerminalHistory.retainedTail(joined, maxBytes: limit)
        }
        return joined
    }
}

// MARK: - Session & Manager

enum ConnectTerminalStatus: String, Sendable {
    case starting
    case running
    case exited
    case error
}

struct ConnectTerminalSessionKey: Hashable, Sendable {
    let threadId: String
    let terminalId: String
}

struct ConnectTerminalAttachResult: Sendable {
    let initialEvent: JSONValue
    let snapshotSequence: Int?
    let stream: AsyncStream<JSONValue>
    let cancel: @MainActor @Sendable () -> Void
}

struct ConnectTerminalMetadataSubscription: Sendable {
    let initialEvent: JSONValue
    let stream: AsyncStream<JSONValue>
    let cancel: @MainActor @Sendable () -> Void
}

/// Manages headless PTY terminal sessions exposed over Connect RPC (t3code terminal contract).
@MainActor
final class ConnectTerminalManager {
    static let defaultMaxActiveSessions = 16
    private static let defaultCols = 80
    private static let defaultRows = 24
    private static let maxCols = 1000
    private static let maxRows = 500
    private static let maxClosedSessionKeys = 256
    private static let pollIntervalSeconds: TimeInterval = 1.5

    final class Session {
        let key: ConnectTerminalSessionKey
        var cwd: String
        var worktreePath: String?
        var status: ConnectTerminalStatus = .starting
        var pid: Int?
        var cols: Int
        var rows: Int
        var exitCode: Int?
        var exitSignal: Int?
        var hasRunningSubprocess = false
        var label: String
        var errorMessage: String?
        var updatedAt: Date = Date()
        var sequence: Int = 0
        var historyBuffer = ConnectTerminalHistoryBuffer()
        var utf8Decoder = UTF8StreamDecoder()
        var pty: PTYProcess?
        var exitSource: DispatchSourceProcess?
        var viewerSizes: [String: (cols: Int, rows: Int)] = [:]
        var replyOwnerViewerID: String?

        init(
            key: ConnectTerminalSessionKey,
            cwd: String,
            worktreePath: String?,
            cols: Int,
            rows: Int
        ) {
            self.key = key
            self.cwd = cwd
            self.worktreePath = worktreePath
            self.cols = cols
            self.rows = rows
            self.label = Shell.name
        }

        func nextSequence() -> Int {
            sequence += 1
            updatedAt = Date()
            return sequence
        }

        func appendHistory(_ chunk: String) {
            historyBuffer.append(chunk)
        }

        func clearHistory() {
            historyBuffer.clear()
        }

        func snapshotJSON(maxHistoryBytes: Int? = nil) -> JSONValue {
            let effectiveHistory = historyBuffer.snapshot(maxBytes: maxHistoryBytes)
            var obj: [String: JSONValue] = [
                "threadId": .string(key.threadId),
                "terminalId": .string(key.terminalId),
                "cwd": .string(cwd),
                "worktreePath": worktreePath.map(JSONValue.string) ?? .null,
                "status": .string(status.rawValue),
                "pid": pid.map(JSONValue.int) ?? .null,
                "supportsConditionalWrites": .bool(true),
                "history": .string(effectiveHistory),
                "exitCode": exitCode.map(JSONValue.int) ?? .null,
                "exitSignal": exitSignal.map(JSONValue.int) ?? .null,
                "label": .string(String(label.prefix(128))),
                "updatedAt": .string(ConnectAuthService.isoString(updatedAt)),
                "sequence": .int(sequence),
                "cols": .int(cols),
                "rows": .int(rows),
            ]
            if status == .error, let errorMessage, !errorMessage.isEmpty {
                obj["error"] = .string(errorMessage)
            }
            return .object(obj)
        }

        func summaryJSON() -> JSONValue {
            .object([
                "threadId": .string(key.threadId),
                "terminalId": .string(key.terminalId),
                "cwd": .string(cwd),
                "worktreePath": worktreePath.map(JSONValue.string) ?? .null,
                "status": .string(status.rawValue),
                "pid": pid.map(JSONValue.int) ?? .null,
                "exitCode": exitCode.map(JSONValue.int) ?? .null,
                "exitSignal": exitSignal.map(JSONValue.int) ?? .null,
                "hasRunningSubprocess": .bool(hasRunningSubprocess),
                "label": .string(String(label.prefix(128))),
                "updatedAt": .string(ConnectAuthService.isoString(updatedAt)),
            ])
        }
    }

    private struct SessionSubscriber {
        let streamID: UUID
        let continuation: AsyncStream<JSONValue>.Continuation
    }

    private let managerId = UUID().uuidString.lowercased()
    private let maxSessions: Int
    private var sessions: [ConnectTerminalSessionKey: Session] = [:]
    private var closedSessionKeys: Set<ConnectTerminalSessionKey> = []
    private var closedSessionKeyOrder: [ConnectTerminalSessionKey] = []
    private var metadataSubscribers: [UUID: AsyncStream<JSONValue>.Continuation] = [:]
    private var sessionSubscribers: [ConnectTerminalSessionKey: [SessionSubscriber]] = [:]
    private var pollTimer: Timer?

    init(maxSessions: Int = ConnectTerminalManager.defaultMaxActiveSessions) {
        self.maxSessions = max(1, maxSessions)
    }

    // MARK: - Public RPC API

    func open(
        threadId: String,
        terminalId: String,
        cwd: String,
        worktreePath: String? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        env: [String: String]? = nil
    ) throws -> JSONValue {
        let session = try openOrReuseSession(
            threadId: threadId,
            terminalId: terminalId,
            cwd: cwd,
            worktreePath: worktreePath,
            cols: cols,
            rows: rows,
            env: env,
            restartIfNotRunning: true
        )
        return session.snapshotJSON()
    }

    func subscribeMetadata() -> ConnectTerminalMetadataSubscription {
        let id = UUID()
        let (stream, continuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(256))
        metadataSubscribers[id] = continuation
        updatePollTimer()

        let summaries = sessions.values
            .sorted {
                if $0.updatedAt != $1.updatedAt {
                    return $0.updatedAt < $1.updatedAt
                }
                return $0.key.terminalId < $1.key.terminalId
            }
            .map { $0.summaryJSON() }

        let initial = JSONValue.object([
            "type": .string("snapshot"),
            "terminals": .array(summaries),
            "managerId": .string(managerId),
        ])

        return ConnectTerminalMetadataSubscription(
            initialEvent: initial,
            stream: stream,
            cancel: { [weak self] in
                self?.removeMetadataSubscriber(id: id)
            }
        )
    }

    func attach(
        threadId: String,
        terminalId: String,
        cwd: String? = nil,
        worktreePath: String? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        env: [String: String]? = nil,
        restartIfNotRunning: Bool = false,
        resume: Bool = false,
        maxHistoryBytes: Int? = nil,
        viewerId: String
    ) throws -> ConnectTerminalAttachResult {
        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        if resume, sessions[key] == nil, closedSessionKeys.contains(key) {
            let (stream, continuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(256))
            continuation.finish()
            let closedEvent = JSONValue.object([
                "type": .string("closed"),
                "threadId": .string(threadId),
                "terminalId": .string(terminalId),
            ])
            return ConnectTerminalAttachResult(
                initialEvent: closedEvent,
                snapshotSequence: nil,
                stream: stream,
                cancel: {}
            )
        }

        let streamID = UUID()
        let (stream, continuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(256))
        sessionSubscribers[key, default: []].append(SessionSubscriber(streamID: streamID, continuation: continuation))

        do {
            let session: Session
            if let existing = sessions[key] {
                if !resume, existing.status != .running, restartIfNotRunning, let cwd, !cwd.isEmpty {
                    session = try openOrReuseSession(
                        threadId: threadId,
                        terminalId: terminalId,
                        cwd: cwd,
                        worktreePath: worktreePath ?? existing.worktreePath,
                        cols: cols ?? existing.cols,
                        rows: rows ?? existing.rows,
                        env: env,
                        restartIfNotRunning: true
                    )
                } else {
                    session = existing
                }
            } else {
                guard let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ConnectTerminalError.sessionLookup(threadId: threadId, terminalId: terminalId)
                }
                session = try openOrReuseSession(
                    threadId: threadId,
                    terminalId: terminalId,
                    cwd: cwd,
                    worktreePath: worktreePath,
                    cols: cols,
                    rows: rows,
                    env: env,
                    restartIfNotRunning: true
                )
            }

            if session.replyOwnerViewerID == nil {
                session.replyOwnerViewerID = viewerId
            }
            if let cols, let rows {
                updateViewerSize(session: session, viewerId: viewerId, cols: cols, rows: rows)
            }
            updatePollTimer()

            let snapshot = session.snapshotJSON(maxHistoryBytes: maxHistoryBytes)
            let initialEvent = JSONValue.object([
                "type": .string("snapshot"),
                "snapshot": snapshot,
            ])
            return ConnectTerminalAttachResult(
                initialEvent: initialEvent,
                snapshotSequence: session.sequence,
                stream: stream,
                cancel: { [weak self] in
                    self?.detachAttachSubscriber(key: key, streamID: streamID, viewerId: viewerId)
                }
            )
        } catch {
            removeSessionSubscriber(key: key, streamID: streamID)
            continuation.finish()
            throw error
        }
    }

    func observe(
        threadId: String,
        terminalId: String,
        maxHistoryBytes: Int? = nil
    ) throws -> ConnectTerminalAttachResult {
        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        guard let session = sessions[key] else {
            throw ConnectTerminalError.sessionLookup(threadId: threadId, terminalId: terminalId)
        }

        let streamID = UUID()
        let (stream, continuation) = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(256))
        sessionSubscribers[key, default: []].append(SessionSubscriber(streamID: streamID, continuation: continuation))
        updatePollTimer()

        let snapshot = session.snapshotJSON(maxHistoryBytes: maxHistoryBytes)
        let initialEvent = JSONValue.object([
            "type": .string("snapshot"),
            "snapshot": snapshot,
        ])
        return ConnectTerminalAttachResult(
            initialEvent: initialEvent,
            snapshotSequence: session.sequence,
            stream: stream,
            cancel: { [weak self] in
                self?.removeSessionSubscriber(key: key, streamID: streamID)
            }
        )
    }

    func write(
        threadId: String,
        terminalId: String,
        data: String,
        binary: Bool = false,
        reply: Bool = false,
        expectedPid: Int? = nil,
        viewerId: String? = nil
    ) throws {
        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        guard let session = sessions[key] else {
            if expectedPid != nil {
                throw ConnectTerminalError.processChanged
            }
            throw ConnectTerminalError.sessionLookup(threadId: threadId, terminalId: terminalId)
        }
        if let expectedPid, (session.pid != expectedPid || session.status != .running) {
            throw ConnectTerminalError.processChanged
        }
        if session.status == .exited {
            return
        }
        guard session.status == .running, let pty = session.pty else {
            throw ConnectTerminalError.notRunning(threadId: threadId, terminalId: terminalId)
        }
        if reply {
            if let viewerId, let owner = session.replyOwnerViewerID, owner != viewerId {
                return
            }
            if session.replyOwnerViewerID == nil, let viewerId {
                session.replyOwnerViewerID = viewerId
            }
        }
        let bytes: [UInt8]
        if binary {
            bytes = data.utf16.map { UInt8(truncatingIfNeeded: $0) }
        } else {
            bytes = Array(data.utf8)
        }
        guard !bytes.isEmpty else { return }
        pty.write(bytes[...])
    }

    func resize(
        threadId: String,
        terminalId: String,
        cols: Int,
        rows: Int,
        viewerId: String? = nil
    ) throws {
        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        guard let session = sessions[key] else {
            throw ConnectTerminalError.sessionLookup(threadId: threadId, terminalId: terminalId)
        }
        let clampedCols = Self.clampCols(cols)
        let clampedRows = Self.clampRows(rows)
        if let viewerId {
            updateViewerSize(session: session, viewerId: viewerId, cols: clampedCols, rows: clampedRows)
        } else {
            applyResize(session: session, cols: clampedCols, rows: clampedRows)
        }
    }

    func clear(threadId: String, terminalId: String) throws {
        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        guard let session = sessions[key] else {
            throw ConnectTerminalError.sessionLookup(threadId: threadId, terminalId: terminalId)
        }
        session.clearHistory()
        _ = session.utf8Decoder.flush()
        let seq = session.nextSequence()
        let event = JSONValue.object([
            "type": .string("cleared"),
            "threadId": .string(threadId),
            "terminalId": .string(terminalId),
            "sequence": .int(seq),
        ])
        broadcastSessionEvent(key: key, event: event)
        broadcastMetadataUpsert(session: session)
    }

    func close(threadId: String, terminalId: String? = nil) throws {
        if let terminalId {
            let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
            guard let session = sessions[key] else {
                // Closing an already absent terminal is idempotent if requested with explicit ID?
                // Keep consistent with t3code: silent no-op if already closed/missing.
                return
            }
            closeSession(session)
            return
        }
        let matching = sessions.values.filter { $0.key.threadId == threadId }
        for session in matching {
            closeSession(session)
        }
    }

    func terminateAll() {
        let allSessions = Array(sessions.values)
        for session in allSessions {
            closeSession(session)
        }
        for continuation in metadataSubscribers.values {
            continuation.finish()
        }
        metadataSubscribers.removeAll()
        for subscribers in sessionSubscribers.values {
            for subscriber in subscribers {
                subscriber.continuation.finish()
            }
        }
        sessionSubscribers.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Internal Session Lifecycle

    private func openOrReuseSession(
        threadId: String,
        terminalId: String,
        cwd rawCwd: String,
        worktreePath: String?,
        cols: Int?,
        rows: Int?,
        env: [String: String]?,
        restartIfNotRunning: Bool
    ) throws -> Session {
        let cwd = (rawCwd as NSString).expandingTildeInPath
        try validateDirectory(cwd)

        let key = ConnectTerminalSessionKey(threadId: threadId, terminalId: terminalId)
        closedSessionKeys.remove(key)

        let targetCols = Self.clampCols(cols ?? Self.defaultCols)
        let targetRows = Self.clampRows(rows ?? Self.defaultRows)

        if let existing = sessions[key] {
            if existing.status == .running, existing.pty != nil {
                if cols != nil || rows != nil {
                    applyResize(session: existing, cols: targetCols, rows: targetRows)
                }
                return existing
            }
            if !restartIfNotRunning {
                return existing
            }
            // Restart exited/error session in place.
            cleanupProcess(existing)
            existing.cwd = cwd
            existing.worktreePath = worktreePath ?? existing.worktreePath
            existing.cols = targetCols
            existing.rows = targetRows
            existing.clearHistory()
            _ = existing.utf8Decoder.flush()
            existing.exitCode = nil
            existing.exitSignal = nil
            existing.errorMessage = nil
            existing.hasRunningSubprocess = false
            existing.label = Shell.name
            try spawnPTY(for: existing, env: env)
            let seq = existing.nextSequence()
            let restartedEvent = JSONValue.object([
                "type": .string("restarted"),
                "threadId": .string(threadId),
                "terminalId": .string(terminalId),
                "sequence": .int(seq),
                "snapshot": existing.snapshotJSON(),
            ])
            broadcastSessionEvent(key: key, event: restartedEvent)
            broadcastMetadataUpsert(session: existing)
            updatePollTimer()
            return existing
        }

        if sessions.count >= maxSessions {
            evictIdleExitedSessionIfPossible()
            if sessions.count >= maxSessions {
                throw ConnectTerminalError.spawnFailed(
                    threadId: threadId,
                    terminalId: terminalId,
                    message: "Maximum active terminal sessions (\(maxSessions)) reached."
                )
            }
        }

        let session = Session(
            key: key,
            cwd: cwd,
            worktreePath: worktreePath,
            cols: targetCols,
            rows: targetRows
        )
        sessions[key] = session
        do {
            try spawnPTY(for: session, env: env)
        } catch {
            sessions.removeValue(forKey: key)
            throw error
        }
        _ = session.nextSequence()
        broadcastMetadataUpsert(session: session)
        updatePollTimer()
        return session
    }

    private func validateDirectory(_ path: String) throws {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        guard exists else {
            throw ConnectTerminalError.cwdNotFound(cwd: path)
        }
        guard isDirectory.boolValue else {
            throw ConnectTerminalError.cwdNotDirectory(cwd: path)
        }
    }

    private func spawnPTY(for session: Session, env customEnv: [String: String]?) throws {
        var mergedEnv: [String: String] = [:]
        for entry in Shell.environment(directory: session.cwd) {
            if let eq = entry.firstIndex(of: "=") {
                let k = String(entry[..<eq])
                let v = String(entry[entry.index(after: eq)...])
                mergedEnv[k] = v
            }
        }
        if let customEnv {
            for (k, v) in customEnv where Self.isAllowedCustomEnvKey(k) && v.count <= 8192 && !v.utf8.contains(0) {
                mergedEnv[k] = v
            }
        }
        let envStrings = mergedEnv.map { "\($0.key)=\($0.value)" }
        let size = winsize(
            ws_row: UInt16(session.rows),
            ws_col: UInt16(session.cols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        guard let pty = PTYProcess.spawn(
            executable: Shell.path,
            arguments: ["-" + Shell.name],
            environment: envStrings,
            directory: session.cwd,
            size: size
        ) else {
            session.status = .error
            session.errorMessage = "Could not start \(Shell.path)."
            throw ConnectTerminalError.spawnFailed(
                threadId: session.key.threadId,
                terminalId: session.key.terminalId,
                message: "Could not start \(Shell.path)."
            )
        }

        let pid = pty.pid
        session.pty = pty
        session.pid = Int(pid)
        session.status = .running
        session.hasRunningSubprocess = false
        session.label = Shell.name

        pty.onData = { [weak self, key = session.key] bytes in
            MainActor.assumeIsolated {
                self?.handlePTYOutput(key: key, pid: pid, bytes: bytes)
            }
        }

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self, key = session.key] in
            MainActor.assumeIsolated {
                self?.handlePTYExit(key: key, pid: pid)
            }
        }
        source.activate()
        session.exitSource = source
    }

    private func handlePTYOutput(key: ConnectTerminalSessionKey, pid: pid_t, bytes: ArraySlice<UInt8>) {
        guard let session = sessions[key], session.pid == Int(pid), session.status == .running else { return }
        let text = session.utf8Decoder.decode(bytes)
        guard !text.isEmpty else { return }
        session.appendHistory(text)
        let seq = session.nextSequence()
        let event = JSONValue.object([
            "type": .string("output"),
            "threadId": .string(key.threadId),
            "terminalId": .string(key.terminalId),
            "sequence": .int(seq),
            "data": .string(text),
        ])
        broadcastSessionEvent(key: key, event: event)
    }

    private func handlePTYExit(key: ConnectTerminalSessionKey, pid: pid_t) {
        guard let session = sessions[key], session.pid == Int(pid) else { return }
        session.exitSource?.cancel()
        session.exitSource = nil
        var status: Int32 = 0
        let waitResult = waitpid(pid, &status, WNOHANG)
        let reaped = (waitResult == pid)
        if waitResult == 0 {
            Self.reapProcessAsync(pid: pid, sendKillOnTimeout: false)
        }
        session.pty?.close()
        session.pty = nil

        let trailing = session.utf8Decoder.flush()
        if !trailing.isEmpty {
            session.appendHistory(trailing)
            let outSeq = session.nextSequence()
            broadcastSessionEvent(
                key: key,
                event: .object([
                    "type": .string("output"),
                    "threadId": .string(key.threadId),
                    "terminalId": .string(key.terminalId),
                    "sequence": .int(outSeq),
                    "data": .string(trailing),
                ])
            )
        }

        if reaped {
            if (status & 0x7F) == 0 {
                session.exitCode = Int((status >> 8) & 0xFF)
                session.exitSignal = nil
            } else {
                session.exitCode = nil
                session.exitSignal = Int(status & 0x7F)
            }
        } else {
            session.exitCode = nil
            session.exitSignal = nil
        }

        session.pid = nil
        session.hasRunningSubprocess = false
        session.status = .exited
        let seq = session.nextSequence()
        let exitedEvent = JSONValue.object([
            "type": .string("exited"),
            "threadId": .string(key.threadId),
            "terminalId": .string(key.terminalId),
            "sequence": .int(seq),
            "exitCode": session.exitCode.map(JSONValue.int) ?? .null,
            "exitSignal": session.exitSignal.map(JSONValue.int) ?? .null,
        ])
        broadcastSessionEvent(key: key, event: exitedEvent)
        broadcastMetadataUpsert(session: session)
        updatePollTimer()
    }

    private func cleanupProcess(_ session: Session) {
        session.exitSource?.cancel()
        session.exitSource = nil
        guard let pty = session.pty else { return }
        session.pty = nil
        let pid = pty.pid
        if pid > 0 {
            // Kill the entire PTY process group first (forkpty sets the child as session/pgrp leader), then the pid itself.
            _ = kill(-pid, SIGHUP)
            _ = kill(pid, SIGHUP)
        }
        pty.close()
        if pid > 0 {
            Self.reapProcessAsync(pid: pid, sendKillOnTimeout: true)
        }
    }

    /// Reaps `pid` on a background utility thread without ever blocking forever:
    /// polls `waitpid(..., WNOHANG)`, escalating `SIGTERM` -> `SIGKILL` to the whole process group when requested.
    private nonisolated static func reapProcessAsync(pid: pid_t, sendKillOnTimeout: Bool) {
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            let deadlineTerm = Date().addingTimeInterval(0.6)
            let deadlineKill = Date().addingTimeInterval(1.3)
            let deadlineGiveUp = Date().addingTimeInterval(2.5)
            var sentTerm = false
            var sentKill = false

            while true {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid {
                    return
                }
                if result < 0 {
                    if errno == EINTR { continue }
                    // ECHILD or already reaped.
                    return
                }
                let now = Date()
                if sendKillOnTimeout {
                    if !sentTerm && now >= deadlineTerm {
                        sentTerm = true
                        _ = kill(-pid, SIGTERM)
                        _ = kill(pid, SIGTERM)
                    } else if !sentKill && now >= deadlineKill {
                        sentKill = true
                        _ = kill(-pid, SIGKILL)
                        _ = kill(pid, SIGKILL)
                    }
                }
                if now >= deadlineGiveUp {
                    return
                }
                usleep(40_000) // 40ms bounded poll
            }
        }
    }

    private func evictIdleExitedSessionIfPossible() {
        let candidate = sessions.values
            .filter { $0.status != .running && (sessionSubscribers[$0.key]?.isEmpty ?? true) }
            .min { $0.updatedAt < $1.updatedAt }
        if let candidate {
            closeSession(candidate)
        }
    }

    private func recordClosedSessionKey(_ key: ConnectTerminalSessionKey) {
        if closedSessionKeys.insert(key).inserted {
            closedSessionKeyOrder.append(key)
            if closedSessionKeyOrder.count > Self.maxClosedSessionKeys {
                let overflow = closedSessionKeyOrder.count - Self.maxClosedSessionKeys
                for oldKey in closedSessionKeyOrder.prefix(overflow) {
                    closedSessionKeys.remove(oldKey)
                }
                closedSessionKeyOrder.removeFirst(overflow)
            }
        }
    }

    private func closeSession(_ session: Session) {
        let key = session.key
        cleanupProcess(session)
        session.pid = nil
        session.hasRunningSubprocess = false
        session.status = .exited
        let seq = session.nextSequence()
        sessions.removeValue(forKey: key)
        recordClosedSessionKey(key)

        let closedEvent = JSONValue.object([
            "type": .string("closed"),
            "threadId": .string(key.threadId),
            "terminalId": .string(key.terminalId),
            "sequence": .int(seq),
        ])
        broadcastSessionEvent(key: key, event: closedEvent)
        if let subscribers = sessionSubscribers.removeValue(forKey: key) {
            for subscriber in subscribers {
                subscriber.continuation.finish()
            }
        }

        let removeEvent = JSONValue.object([
            "type": .string("remove"),
            "threadId": .string(key.threadId),
            "terminalId": .string(key.terminalId),
        ])
        broadcastMetadataEvent(removeEvent)
        updatePollTimer()
    }

    private func updateViewerSize(session: Session, viewerId: String, cols: Int, rows: Int) {
        session.viewerSizes[viewerId] = (cols, rows)
        recomputeSharedGridSize(session: session)
    }

    private func detachAttachSubscriber(key: ConnectTerminalSessionKey, streamID: UUID, viewerId: String) {
        removeSessionSubscriber(key: key, streamID: streamID)
        guard let session = sessions[key] else { return }
        session.viewerSizes.removeValue(forKey: viewerId)
        if session.replyOwnerViewerID == viewerId {
            session.replyOwnerViewerID = session.viewerSizes.keys.sorted().first
        }
        recomputeSharedGridSize(session: session)
    }

    private func recomputeSharedGridSize(session: Session) {
        guard !session.viewerSizes.isEmpty else { return }
        let minCols = session.viewerSizes.values.map(\.cols).min() ?? session.cols
        let minRows = session.viewerSizes.values.map(\.rows).min() ?? session.rows
        applyResize(session: session, cols: minCols, rows: minRows)
    }

    private func applyResize(session: Session, cols: Int, rows: Int) {
        guard session.cols != cols || session.rows != rows else { return }
        session.cols = cols
        session.rows = rows
        if session.status == .running, let pty = session.pty {
            pty.resize(winsize(
                ws_row: UInt16(rows),
                ws_col: UInt16(cols),
                ws_xpixel: 0,
                ws_ypixel: 0
            ))
        }
        let seq = session.nextSequence()
        let activityEvent = JSONValue.object([
            "type": .string("activity"),
            "threadId": .string(session.key.threadId),
            "terminalId": .string(session.key.terminalId),
            "sequence": .int(seq),
            "hasRunningSubprocess": .bool(session.hasRunningSubprocess),
            "label": .string(String(session.label.prefix(128))),
            "cols": .int(cols),
            "rows": .int(rows),
        ])
        broadcastSessionEvent(key: session.key, event: activityEvent)
    }

    // MARK: - Foreground Subprocess Polling

    private func updatePollTimer() {
        let hasActiveSessions = sessions.values.contains { $0.status == .running }
        let hasSubscribers = !metadataSubscribers.isEmpty || sessionSubscribers.values.contains { !$0.isEmpty }
        let needed = hasActiveSessions && hasSubscribers

        if needed, pollTimer == nil {
            let timer = Timer(timeInterval: Self.pollIntervalSeconds, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pollForegroundProcesses()
                }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        } else if !needed, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    private func pollForegroundProcesses() {
        for session in sessions.values where session.status == .running {
            guard let pty = session.pty, let foreground = pty.foregroundGroup else { continue }
            let busy = foreground != pty.pid
            var buffer = [CChar](repeating: 0, count: 256)
            let length = proc_name(foreground, &buffer, UInt32(buffer.count))
            var name = length > 0 ? String(cString: buffer) : Shell.name
            if name.hasPrefix("-") { name.removeFirst() }
            if name.isEmpty { name = Shell.name }

            guard busy != session.hasRunningSubprocess || name != session.label else { continue }
            session.hasRunningSubprocess = busy
            session.label = name
            let seq = session.nextSequence()
            let activityEvent = JSONValue.object([
                "type": .string("activity"),
                "threadId": .string(session.key.threadId),
                "terminalId": .string(session.key.terminalId),
                "sequence": .int(seq),
                "hasRunningSubprocess": .bool(busy),
                "label": .string(String(name.prefix(128))),
                "cols": .int(session.cols),
                "rows": .int(session.rows),
            ])
            broadcastSessionEvent(key: session.key, event: activityEvent)
            broadcastMetadataUpsert(session: session)
        }
    }

    // MARK: - Fanout

    private func removeMetadataSubscriber(id: UUID) {
        let removed = metadataSubscribers.removeValue(forKey: id)
        removed?.finish()
        updatePollTimer()
    }

    private func removeSessionSubscriber(key: ConnectTerminalSessionKey, streamID: UUID) {
        guard var list = sessionSubscribers[key] else { return }
        if let index = list.firstIndex(where: { $0.streamID == streamID }) {
            let removed = list.remove(at: index)
            removed.continuation.finish()
        }
        if list.isEmpty {
            sessionSubscribers.removeValue(forKey: key)
        } else {
            sessionSubscribers[key] = list
        }
        updatePollTimer()
    }

    private func broadcastMetadataUpsert(session: Session) {
        let event = JSONValue.object([
            "type": .string("upsert"),
            "terminal": session.summaryJSON(),
        ])
        broadcastMetadataEvent(event)
    }

    private func broadcastMetadataEvent(_ event: JSONValue) {
        for continuation in metadataSubscribers.values {
            continuation.yield(event)
        }
    }

    private func broadcastSessionEvent(key: ConnectTerminalSessionKey, event: JSONValue) {
        guard let subscribers = sessionSubscribers[key] else { return }
        for subscriber in subscribers {
            subscriber.continuation.yield(event)
        }
    }

    // MARK: - Validation Helpers

    private static func clampCols(_ value: Int) -> Int {
        max(1, min(maxCols, value))
    }

    private static func clampRows(_ value: Int) -> Int {
        max(1, min(maxRows, value))
    }

    private nonisolated static let blockedEnvPrefixes: [String] = [
        "DYLD_",
        "LD_",
        "BASH_FUNC_",
    ]

    private nonisolated static let blockedEnvKeys: Set<String> = [
        "ZDOTDIR",
        "BASH_ENV",
        "ENV",
        "PROMPT_COMMAND",
        "SHELL",
        "SHELLOPTS",
        "BASHOPTS",
        "IFS",
        "PS4",
        "CDPATH",
        "GLOBIGNORE",
        "PATH",
        "HOME",
        "USER",
        "LOGNAME",
        "NODE_OPTIONS",
        "PYTHONSTARTUP",
        "PYTHONPATH",
        "PYTHONHOME",
        "RUBYOPT",
        "RUBYLIB",
        "PERL5OPT",
        "PERL5LIB",
        "PERL5DB",
        "GIT_SSH_COMMAND",
        "GIT_SSH",
        "GIT_EXEC_PATH",
        "GIT_EDITOR",
        "GIT_ASKPASS",
        "SSH_ASKPASS",
        "VISUAL",
        "EDITOR",
        "FPATH",
        "MANPATH",
        "TMPDIR",
    ]

    nonisolated static func isAllowedCustomEnvKey(_ key: String) -> Bool {
        guard isValidEnvKey(key) else { return false }
        let upper = key.uppercased()
        if blockedEnvKeys.contains(upper) { return false }
        if blockedEnvPrefixes.contains(where: { upper.hasPrefix($0) }) { return false }
        return true
    }

    private nonisolated static func isValidEnvKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 128 else { return false }
        let scalars = key.unicodeScalars
        guard let first = scalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") || first == "_" else {
            return false
        }
        return scalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "_"
        }
    }
}
