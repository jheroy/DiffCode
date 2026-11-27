import Darwin
import Foundation

// MARK: - OpenCode v2 Driver (HTTP REST + SSE)

/// Pure-Swift driver targeting OpenCode v2 (`opencode serve --hostname=127.0.0.1 --port=<ephemeralPort>`
/// + `OPENCODE_SERVER_PASSWORD` HTTP Basic auth + `URLSession` REST & SSE stream).
final class OpenCodeDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .opencode
    let transportKind: ProviderTransportKind = .httpSse

    private let searchPathsOverride: [String]?

    init(searchPaths: [String]? = nil) {
        self.searchPathsOverride = searchPaths
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        return LocalAgentEnvironment.resolve(executable: "opencode", searchPaths: searchPathsOverride)
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        if let endpoint = config.endpointURL {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: true,
                isAuthenticated: true,
                executablePath: endpoint.absoluteString,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: "External OpenCode server configured."
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: "OpenCode CLI (opencode) was not found in PATH."
            )
        }
        return ProviderHealthStatus(
            provider: .opencode,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .httpSse,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let conn = try await connectOrSpawnServer(config: config, cwd: workDir)
        defer {
            Task { await conn.close() }
        }
        let data = try await conn.get(path: "/api/provider", queryItems: [URLQueryItem(name: "directory", value: workDir.path)])
        let json = try JSONValue.decode(from: data)
        return Self.parseProviderModels(from: json)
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
        let conn = try await connectOrSpawnServer(config: config, cwd: cwd)
        let session = OpenCodeSession(
            connection: conn,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        try await session.initializeSession(resumeSessionID: resumeSessionID)
        return session
    }

    private func connectOrSpawnServer(config: ProviderInstanceConfig, cwd: URL) async throws -> OpenCodeServerConnection {
        if let endpoint = config.endpointURL {
            let password = Self.resolvedServerPassword(config: config, generateIfMissing: false) ?? ""
            let conn = OpenCodeServerConnection(baseURL: endpoint, password: password, ownedProcess: nil)
            try await conn.verifyServer()
            return conn
        }

        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.opencode, detail: "opencode not found")
        }
        let port = try Self.allocateEphemeralPort()
        let password = Self.resolvedServerPassword(config: config, generateIfMissing: true) ?? Self.generateServerPassword()
        let env = Self.buildEnvironment(config: config, serverPassword: password)

        var args = Self.makeServeArguments(port: port)
        args.append(contentsOf: config.customArguments)
        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: cwd
        )

        let baseURL = try await Self.waitForListeningURL(process: proc, fallbackPort: port)
        let conn = OpenCodeServerConnection(baseURL: baseURL, password: password, ownedProcess: proc)
        try await conn.verifyServer()
        return conn
    }

    static func resolvedServerPassword(config: ProviderInstanceConfig, generateIfMissing: Bool = false) -> String? {
        if let envPass = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["OPENCODE_SERVER_PASSWORD"])
            ?? ProviderInstanceConfig.nonEmpty(config.environmentOverrides["OPENCODE_PASSWORD"]) {
            return envPass
        }
        if let configured = ProviderInstanceConfig.nonEmpty(config.serverPassword) {
            return configured
        }
        return generateIfMissing ? generateServerPassword() : nil
    }

    static func buildEnvironment(config: ProviderInstanceConfig, serverPassword: String? = nil) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        if let password = ProviderInstanceConfig.nonEmpty(serverPassword)
            ?? ProviderInstanceConfig.nonEmpty(config.serverPassword) {
            env["OPENCODE_SERVER_PASSWORD"] = password
            env["OPENCODE_PASSWORD"] = password
        }
        for (k, v) in config.environmentOverrides {
            env[k] = v
        }
        return env
    }

    private static func waitForListeningURL(process: InteractiveLineProcess, fallbackPort: UInt16) async throws -> URL {
        let fallbackURL = URL(string: "http://127.0.0.1:\(fallbackPort)")!
        return try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                for await lineData in process.lines {
                    let line = String(decoding: lineData, as: UTF8.self)
                    if let parsed = parseListeningURL(from: line) {
                        return parsed
                    }
                }
                let tail = process.stderrTail
                throw ProviderDriverError.transportClosed(.opencode, tail.isEmpty ? "opencode serve exited before listening" : tail)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return fallbackURL
            }
            let winner = try await group.next()!
            group.cancelAll()
            return winner
        }
    }

    // MARK: Pure OpenCode v2 Helpers (Unit-Testable)

    static func makeServeArguments(port: UInt16) -> [String] {
        ["serve", "--hostname=127.0.0.1", "--port=\(port)"]
    }

    static func makeBasicAuthHeader(password: String) -> String {
        let raw = Data("opencode:\(password)".utf8)
        return "Basic \(raw.base64EncodedString())"
    }

    static func generateServerPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func allocateEphemeralPort() throws -> UInt16 {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to allocate socket for ephemeral port")
        }
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to bind ephemeral port")
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(sock, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to read bound ephemeral port")
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    static func parseListeningURL(from line: String) -> URL? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"https?://[^\s]+"#, options: .regularExpression) else {
            return nil
        }
        return URL(string: String(trimmed[range]))
    }

    static func makePromptRequestBody(
        prompt: String,
        attachments: [ChatAttachment] = [],
        modelSelection: ModelSelection?,
        interactionMode: InteractionMode
    ) -> JSONValue {
        var parts: [JSONValue] = [
            .object(["type": .string("text"), "text": .string(prompt)]),
        ]
        for att in attachments {
            if let path = att.path {
                parts.append(.object([
                    "type": .string("file"),
                    "mime": .string(att.mimeType ?? "text/plain"),
                    "filename": .string(att.name),
                    "url": .string(URL(fileURLWithPath: path).absoluteString),
                ]))
            } else if let inline = att.inlineText, !inline.isEmpty {
                parts.append(.object(["type": .string("text"), "text": .string("[\(att.name)]\n\(inline)")]))
            }
        }

        var body: [String: JSONValue] = ["parts": .array(parts)]
        if let modelID = modelSelection?.modelID, !modelID.isEmpty {
            let split = modelID.split(separator: "/", maxSplits: 1).map(String.init)
            if split.count == 2 {
                body["model"] = .object([
                    "providerID": .string(split[0]),
                    "modelID": .string(split[1]),
                ])
            } else {
                body["model"] = .object(["modelID": .string(modelID)])
            }
        }
        if interactionMode == .plan {
            body["agent"] = .string("plan")
        }
        return .object(body)
    }

    static func parseProviderModels(from json: JSONValue) -> [ProviderModelDescriptor] {
        let providersArray: [JSONValue]
        if let dataArr = json["data"]?.arrayValue {
            providersArray = dataArr
        } else if let allArr = json["all"]?.arrayValue {
            providersArray = allArr
        } else if let directArr = json.arrayValue {
            providersArray = directArr
        } else {
            providersArray = []
        }

        var descriptors: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        for providerEntry in providersArray {
            let providerID = providerEntry["id"]?.stringValue ?? "opencode"
            if let modelsDict = providerEntry["models"]?.objectValue {
                for (key, modelObj) in modelsDict {
                    let modelID = modelObj["id"]?.stringValue ?? key
                    let fullID = modelID.contains("/") ? modelID : "\(providerID)/\(modelID)"
                    guard seen.insert(fullID).inserted else { continue }
                    let name = modelObj["name"]?.stringValue ?? fullID
                    let ctx = modelObj["limit"]?["context"]?.intValue
                    descriptors.append(ProviderModelDescriptor(
                        id: fullID,
                        name: name,
                        provider: .opencode,
                        isDefault: descriptors.isEmpty,
                        contextWindow: ctx
                    ))
                }
            }
        }
        return descriptors
    }

    /// Parses one OpenCode v2 SSE JSON payload into `(sessionID, deltas)`.
    static func parseSSEEventPayload(_ json: JSONValue) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        let type = json["type"]?.stringValue ?? ""
        let data = json["data"] ?? json["properties"] ?? json
        let sid = data["sessionID"]?.stringValue ?? data["part"]?["sessionID"]?.stringValue

        switch type {
        case "message.part.delta":
            let deltaText = data["delta"]?.stringValue ?? ""
            let partType = data["partType"]?.stringValue ?? data["field"]?.stringValue ?? "text"
            if partType == "reasoning" {
                return (sid, deltaText.isEmpty ? [] : [.thinkingDelta(deltaText)])
            }
            return (sid, deltaText.isEmpty ? [] : [.messageDelta(deltaText)])

        case "message.part.updated":
            let part = data["part"] ?? data
            let pType = part["type"]?.stringValue ?? ""
            if pType == "tool" {
                let id = part["callID"]?.stringValue ?? part["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
                let name = part["tool"]?.stringValue ?? "tool"
                let state = part["state"]
                let rawStatus = state?["status"]?.stringValue ?? "running"
                let input = state?["input"]?.compactText()
                let output = (state?["output"] ?? state?["error"])?.compactText()
                let status: ToolCallStatus
                switch rawStatus {
                case "completed": status = .outputAvailable
                case "error": status = .outputError
                case "pending": status = .inputStreaming
                default: status = .inputAvailable
                }
                if rawStatus == "pending" || rawStatus == "running" {
                    return (sid, [.toolCallStarted(id: id, title: name, kind: nil, input: input, segmentKey: nil)])
                }
                return (sid, [.toolCallUpdated(id: id, title: name, status: status, input: input, output: output)])
            }
            return (sid, [])

        case "permission.asked", "permission.requested":
            let reqID = data["id"]?.stringValue ?? "oc-perm-\(UUID().uuidString)"
            let title = data["permission"]?.stringValue ?? data["title"]?.stringValue ?? "Permission"
            let patterns = (data["patterns"]?.arrayValue ?? []).compactMap(\.stringValue)
            return (sid, [.permissionRequested(
                id: reqID,
                title: title,
                kind: title,
                detail: patterns.isEmpty ? nil : patterns.joined(separator: ", "),
                rawCommand: nil,
                targetPaths: patterns
            )])

        case "session.step.ended":
            if let tokens = data["tokens"] {
                let usage = MessageTraceUsage(
                    inputTokens: tokens["input"]?.intValue ?? tokens["inputTokens"]?.intValue,
                    outputTokens: tokens["output"]?.intValue ?? tokens["outputTokens"]?.intValue,
                    cachedInputTokens: tokens["cache"]?["read"]?.intValue ?? tokens["cachedReadTokens"]?.intValue,
                    cacheWriteInputTokens: tokens["cache"]?["write"]?.intValue ?? tokens["cachedWriteTokens"]?.intValue,
                    reasoningTokens: tokens["reasoning"]?.intValue ?? tokens["thoughtTokens"]?.intValue,
                    totalTokens: tokens["total"]?.intValue ?? tokens["totalTokens"]?.intValue,
                    contextWindowTokens: data["size"]?.intValue ?? data["contextWindow"]?.intValue ?? tokens["size"]?.intValue ?? tokens["contextWindow"]?.intValue,
                    usedContextTokens: data["used"]?.intValue ?? tokens["used"]?.intValue
                )
                return (sid, [.usageUpdated(usage)])
            }
            return (sid, [])

        case "session.execution.succeeded", "session.idle":
            return (sid, [.turnCompleted(stopReason: "end_turn")])

        case "session.execution.interrupted":
            return (sid, [.turnCompleted(stopReason: "cancelled")])

        case "session.execution.failed":
            let msg = data["error"]?["message"]?.stringValue ?? data["message"]?.stringValue ?? "OpenCode execution failed"
            return (sid, [.turnFailed(msg)])

        default:
            return (sid, [])
        }
    }
}

/// Pure LF-delimited SSE frame accumulator (`event:` + `data:` blocks separated by blank lines).
struct SSEFrameParser: Sendable {
    struct Frame: Equatable, Sendable {
        var event: String?
        var data: String
    }

    private var lineBuffer = Data()
    private var currentEvent: String?
    private var currentDataLines: [String] = []

    mutating func append(_ chunk: Data) -> [Frame] {
        var frames: [Frame] = []
        lineBuffer.append(chunk)
        while let nlIndex = lineBuffer.firstIndex(of: 0x0A) {
            var rawLine = lineBuffer[lineBuffer.startIndex..<nlIndex]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nlIndex)
            if rawLine.last == 0x0D { rawLine = rawLine.dropLast() }
            let line = String(decoding: rawLine, as: UTF8.self)
            if let emitted = processLine(line) {
                frames.append(emitted)
            }
        }
        return frames
    }

    mutating func finish() -> [Frame] {
        var frames: [Frame] = []
        if !lineBuffer.isEmpty {
            let line = String(decoding: lineBuffer, as: UTF8.self)
            lineBuffer.removeAll()
            if let emitted = processLine(line) {
                frames.append(emitted)
            }
        }
        if let emitted = processLine("") {
            frames.append(emitted)
        }
        return frames
    }

    private mutating func processLine(_ line: String) -> Frame? {
        if line.isEmpty {
            guard !currentDataLines.isEmpty else {
                currentEvent = nil
                return nil
            }
            let frame = Frame(event: currentEvent, data: currentDataLines.joined(separator: "\n"))
            currentEvent = nil
            currentDataLines.removeAll(keepingCapacity: true)
            return frame
        }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            var val = String(line.dropFirst(5))
            if val.hasPrefix(" ") { val.removeFirst() }
            currentDataLines.append(val)
        }
        return nil
    }
}

fileprivate actor OpenCodeServerConnection {
    let baseURL: URL
    let password: String
    private let ownedProcess: InteractiveLineProcess?
    private let urlSession: URLSession

    init(baseURL: URL, password: String, ownedProcess: InteractiveLineProcess?) {
        self.baseURL = baseURL
        self.password = password
        self.ownedProcess = ownedProcess
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.urlSession = URLSession(configuration: config)
    }

    func verifyServer() async throws {
        var lastError: Error?
        for _ in 0..<25 {
            do {
                let data = try await get(path: "/api/server/info")
                let text = String(decoding: data, as: UTF8.self)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                    throw ProviderDriverError.protocolError(.opencode, detail: "Server returned HTML instead of OpenCode v2 JSON")
                }
                return
            } catch {
                lastError = error
                // Fallback to /api/provider if /api/server/info differs on minor 2.x build.
                if let _ = try? await get(path: "/api/provider") {
                    return
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        throw lastError ?? ProviderDriverError.timedOut(.opencode, operation: "server readiness")
    }

    func makeRequest(method: String, path: String, queryItems: [URLQueryItem] = [], body: Data? = nil, accept: String = "application/json") -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        var req = URLRequest(url: components.url!)
        req.httpMethod = method
        if !password.isEmpty {
            req.setValue(OpenCodeDriver.makeBasicAuthHeader(password: password), forHTTPHeaderField: "Authorization")
        }
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func get(path: String, queryItems: [URLQueryItem] = []) async throws -> Data {
        let req = makeRequest(method: "GET", path: path, queryItems: queryItems)
        let (data, resp) = try await urlSession.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func post(path: String, queryItems: [URLQueryItem] = [], json: JSONValue? = nil) async throws -> Data {
        let body = try json?.encodedData()
        let req = makeRequest(method: "POST", path: path, queryItems: queryItems, body: body)
        let (data, resp) = try await urlSession.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func streamSSE(path: String) async throws -> URLSession.AsyncBytes {
        var req = makeRequest(method: "GET", path: path, accept: "text/event-stream")
        req.timeoutInterval = 3600
        let (bytes, resp) = try await urlSession.bytes(for: req)
        try validateHTTP(resp, data: Data())
        return bytes
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(decoding: data.prefix(512), as: UTF8.self)
            throw ProviderDriverError.protocolError(.opencode, detail: "HTTP \(http.statusCode): \(msg)")
        }
    }

    func close() {
        urlSession.invalidateAndCancel()
        ownedProcess?.terminate()
    }
}

final class OpenCodeSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .opencode
    private(set) var sessionID: String = ""

    private let connection: OpenCodeServerConnection
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private let lock = NSLock()

    fileprivate init(
        connection: OpenCodeServerConnection,
        cwd: URL,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?
    ) {
        self.connection = connection
        self.cwd = cwd
        self.runtimeMode = initialRuntimeMode
        self.modelSelection = initialModelSelection
    }

    private func beginPromptState(runtimeMode: RuntimeMode, modelSelection: ModelSelection?) -> ModelSelection? {
        lock.lock()
        defer { lock.unlock() }
        self.runtimeMode = runtimeMode
        if let modelSelection { self.modelSelection = modelSelection }
        return self.modelSelection
    }

    private func setModelSelection(_ selection: ModelSelection) {
        lock.lock()
        self.modelSelection = selection
        lock.unlock()
    }

    private func currentModelSelection() -> ModelSelection? {
        lock.lock()
        defer { lock.unlock() }
        return modelSelection
    }

    func initializeSession(resumeSessionID: String?) async throws {
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            sessionID = resume
            return
        }
        let body: JSONValue = .object(["directory": .string(cwd.path)])
        let data = try await connection.post(path: "/api/session", json: body)
        let json = try JSONValue.decode(from: data)
        let sid = json["data"]?["id"]?.stringValue ?? json["id"]?.stringValue ?? ""
        guard !sid.isEmpty else {
            throw ProviderDriverError.protocolError(.opencode, detail: "POST /api/session returned no id")
        }
        sessionID = sid
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let activeSelection = beginPromptState(runtimeMode: runtimeMode, modelSelection: modelSelection)

        let sid = sessionID
        onDelta(.sessionStarted(sessionID: sid, metadata: [:]))

        let sseBytes = try await connection.streamSSE(path: "/api/event")
        let body = OpenCodeDriver.makePromptRequestBody(
            prompt: prompt,
            attachments: attachments,
            modelSelection: activeSelection,
            interactionMode: interactionMode
        )
        _ = try await connection.post(path: "/api/session/\(sid)/prompt_async", json: body)

        var parser = SSEFrameParser()
        var byteChunk = Data()
        byteChunk.reserveCapacity(1024)

        for try await byte in sseBytes {
            byteChunk.append(byte)
            if byte == 0x0A || byteChunk.count >= 512 {
                let frames = parser.append(byteChunk)
                byteChunk.removeAll(keepingCapacity: true)
                for frame in frames {
                    if let done = try processSSEFrame(frame, sessionID: sid, onDelta: onDelta), done {
                        return
                    }
                }
            }
        }
        if !byteChunk.isEmpty {
            for frame in parser.append(byteChunk) {
                if let done = try processSSEFrame(frame, sessionID: sid, onDelta: onDelta), done {
                    return
                }
            }
        }
        for frame in parser.finish() {
            if let done = try processSSEFrame(frame, sessionID: sid, onDelta: onDelta), done {
                return
            }
        }
        try Task.checkCancellation()
        throw ProviderDriverError.transportClosed(.opencode, "OpenCode SSE stream closed before turn completed")
    }

    private func processSSEFrame(
        _ frame: SSEFrameParser.Frame,
        sessionID: String,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) throws -> Bool? {
        guard let json = try? JSONValue.decode(from: Data(frame.data.utf8)) else { return nil }
        let parsed = OpenCodeDriver.parseSSEEventPayload(json)
        if let eventSID = parsed.sessionID, eventSID != sessionID {
            return false
        }
        for delta in parsed.deltas {
            onDelta(delta)
            if case .turnCompleted = delta { return true }
            if case .turnFailed(let detail) = delta {
                throw ProviderDriverError.protocolError(.opencode, detail: detail)
            }
        }
        return false
    }

    func steer(_ prompt: String) async throws {
        let body = OpenCodeDriver.makePromptRequestBody(
            prompt: prompt,
            modelSelection: currentModelSelection(),
            interactionMode: .default
        )
        _ = try await connection.post(path: "/api/session/\(sessionID)/prompt_async", json: body)
    }

    func interrupt() async throws {
        _ = try? await connection.post(path: "/api/session/\(sessionID)/abort")
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        let reply: String
        switch decision {
        case .allowOnce, .submitAnswers: reply = "once"
        case .allowAlways: reply = "always"
        case .denyOnce, .denyAlways, .cancel: reply = "reject"
        }
        _ = try await connection.post(
            path: "/api/permission/\(requestID)/reply",
            json: .object(["reply": .string(reply)])
        )
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        let payload = JSONValue.object(answers.mapValues { .array($0.map { .string($0) }) })
        _ = try await connection.post(
            path: "/api/session/\(sessionID)/form/\(requestID)/reply",
            json: .object(["answers": payload])
        )
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        setModelSelection(selection)
    }

    func close() async {
        await connection.close()
    }
}

// MARK: - Pi RPC Driver (LF-Delimited JSONL)

/// Pure-Swift driver for Pi (`pi --mode rpc`) using LF-delimited JSONL over stdio.
final class PiRPCDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .pi
    let transportKind: ProviderTransportKind = .jsonlRpc

    private let searchPathsOverride: [String]?

    init(searchPaths: [String]? = nil) {
        self.searchPathsOverride = searchPaths
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        return LocalAgentEnvironment.resolve(executable: "pi", searchPaths: searchPathsOverride)
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .pi,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonlRpc,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            return ProviderHealthStatus(
                provider: .pi,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonlRpc,
                activeAuthMethod: config.authMethod,
                detail: "Pi CLI (pi) was not found in PATH."
            )
        }
        return ProviderHealthStatus(
            provider: .pi,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .jsonlRpc,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.pi, detail: "pi not found")
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides { env[k] = v }

        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: ["--mode", "rpc"] + config.customArguments,
            environment: env,
            workingDirectory: workDir
        )
        defer { proc.terminate() }

        let reqID = "pi-models-1"
        try proc.sendJSON(Self.makeCommandFrame(id: reqID, type: "get_available_models"))

        for await lineData in proc.lines {
            guard let json = try? JSONValue.decode(from: lineData) else { continue }
            if json["type"]?.stringValue == "response", json["id"]?.stringValue == reqID {
                if json["success"]?.boolValue == true {
                    return Self.parseAvailableModels(from: json["data"])
                } else {
                    let err = json["error"]?.stringValue ?? "get_available_models failed"
                    throw ProviderDriverError.protocolError(.pi, detail: err)
                }
            }
        }
        throw ProviderDriverError.transportClosed(.pi, "pi closed before returning models")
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
            throw ProviderDriverError.notInstalled(.pi, detail: "pi not found")
        }
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides { env[k] = v }

        var args = ["--mode", "rpc"]
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            args += ["--session", resume]
        }
        args.append(contentsOf: config.customArguments)

        let session = PiRPCSession(
            executable: exe,
            arguments: args,
            environment: env,
            cwd: cwd,
            initialModelSelection: modelSelection
        )
        try await session.connect()
        return session
    }

    // MARK: Pure Pi RPC Frame Helpers (Unit-Testable)

    static func makeCommandFrame(id: String, type: String, payload: [String: JSONValue] = [:]) -> JSONValue {
        var obj = payload
        obj["id"] = .string(id)
        obj["type"] = .string(type)
        return .object(obj)
    }

    static func resolveModelSlug(_ slug: String) -> (provider: String, modelID: String)? {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slashIdx = trimmed.firstIndex(of: "/"),
              slashIdx > trimmed.startIndex,
              trimmed.index(after: slashIdx) < trimmed.endIndex else {
            return nil
        }
        return (String(trimmed[..<slashIdx]), String(trimmed[trimmed.index(after: slashIdx)...]))
    }

    static func parseAvailableModels(from data: JSONValue?) -> [ProviderModelDescriptor] {
        let list = data?["models"]?.arrayValue ?? data?.arrayValue ?? []
        var result: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        for item in list {
            guard let providerName = item["provider"]?.stringValue,
                  let modelID = item["id"]?.stringValue,
                  !modelID.isEmpty else { continue }
            let slug = "\(providerName)/\(modelID)"
            guard seen.insert(slug).inserted else { continue }
            let name = item["name"]?.stringValue ?? slug
            result.append(ProviderModelDescriptor(
                id: slug,
                name: name,
                provider: .pi,
                isDefault: result.isEmpty,
                supportedReasoningEfforts: ["low", "medium", "high"],
                contextWindow: item["contextWindow"]?.intValue
            ))
        }
        return result
    }

    static func parseEventDeltas(_ frame: JSONValue) -> [ProviderStreamDelta] {
        guard let type = frame["type"]?.stringValue else { return [] }
        switch type {
        case "message_update":
            guard let ev = frame["assistantMessageEvent"],
                  let evType = ev["type"]?.stringValue else { return [] }
            if evType == "text_delta", let delta = ev["delta"]?.stringValue {
                return [.messageDelta(delta)]
            }
            if evType == "thinking_delta", let delta = ev["delta"]?.stringValue {
                return [.thinkingDelta(delta)]
            }
            return []
        case "tool_execution_start":
            let id = frame["toolCallId"]?.stringValue ?? "pi-tool-\(UUID().uuidString)"
            let name = frame["toolName"]?.stringValue ?? "tool"
            return [.toolCallStarted(id: id, title: name, kind: nil, input: frame["args"]?.compactText(), segmentKey: nil)]
        case "tool_execution_update":
            let id = frame["toolCallId"]?.stringValue ?? ""
            guard !id.isEmpty else { return [] }
            return [.toolCallUpdated(id: id, title: frame["toolName"]?.stringValue, status: .inputAvailable, input: nil, output: frame["partialResult"]?.compactText())]
        case "tool_execution_end":
            let id = frame["toolCallId"]?.stringValue ?? ""
            guard !id.isEmpty else { return [] }
            let isErr = frame["isError"]?.boolValue ?? false
            return [.toolCallUpdated(id: id, title: frame["toolName"]?.stringValue, status: isErr ? .outputError : .outputAvailable, input: nil, output: frame["result"]?.compactText())]
        case "turn_end", "message_end":
            if let usage = AntigravityDriver.parseUsage(from: frame["usage"] ?? frame["message"]?["usage"]) {
                return [.usageUpdated(usage)]
            }
            return []
        case "agent_end":
            var deltas: [ProviderStreamDelta] = []
            if let usage = AntigravityDriver.parseUsage(from: frame["usage"]) {
                deltas.append(.usageUpdated(usage))
            }
            deltas.append(.turnCompleted(stopReason: "end_turn"))
            return deltas
        default:
            return []
        }
    }
}

final class PiRPCSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .pi
    let sessionID: String = UUID().uuidString

    private let stateActor: PiRPCSessionActor

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        initialModelSelection: ModelSelection?
    ) {
        self.stateActor = PiRPCSessionActor(
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            modelSelection: initialModelSelection
        )
    }

    func connect() async throws {
        try await stateActor.connect(sessionID: sessionID)
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await stateActor.sendPrompt(prompt, attachments: attachments, modelSelection: modelSelection, onDelta: onDelta)
    }

    func steer(_ prompt: String) async throws {
        try await stateActor.steer(prompt)
    }

    func interrupt() async throws {
        try await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}

    func updateModelSelection(_ selection: ModelSelection) async throws {
        try await stateActor.applyModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }
}

private actor PiRPCSessionActor {
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var modelSelection: ModelSelection?
    private var process: InteractiveLineProcess?
    private var nextID: Int = 1
    private var pendingRequests: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var cancelledRequests: Set<String> = []
    private var readerTask: Task<Void, Never>?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var turnCompletionCont: CheckedContinuation<Void, Error>?
    private var turnCancelled = false

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        modelSelection: ModelSelection?
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.modelSelection = modelSelection
    }

    func connect(sessionID: String) async throws {
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        self.process = proc
        self.readerTask = Task { [weak self] in
            await self?.readLoop(stream: proc.lines)
        }
        if let modelSelection {
            try await applyModelSelection(modelSelection)
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        self.activeDeltaHandler = onDelta
        if let modelSelection, modelSelection != self.modelSelection {
            try await applyModelSelection(modelSelection)
        }
        var fullPrompt = prompt
        for att in attachments {
            if let path = att.path {
                fullPrompt += "\n@\(path)"
            } else if let inline = att.inlineText, !inline.isEmpty {
                fullPrompt += "\n[\(att.name)]\n\(inline)"
            }
        }
        _ = try await request(type: "prompt", payload: ["message": .string(fullPrompt)])
        try Task.checkCancellation()
        self.turnCancelled = false
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if self.turnCancelled || Task.isCancelled {
                    self.turnCancelled = false
                    cont.resume(throwing: CancellationError())
                } else {
                    self.turnCompletionCont = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelActiveTurn()
            }
        }
    }

    private func cancelActiveTurn() async {
        turnCancelled = true
        if let cont = turnCompletionCont {
            turnCompletionCont = nil
            cont.resume(throwing: CancellationError())
        }
        try? await interrupt()
    }

    func steer(_ prompt: String) async throws {
        _ = try await request(type: "steer", payload: ["message": .string(prompt)])
    }

    func interrupt() async throws {
        _ = try? await request(type: "abort", payload: [:])
    }

    func applyModelSelection(_ selection: ModelSelection) async throws {
        self.modelSelection = selection
        if let slug = selection.modelID, let resolved = PiRPCDriver.resolveModelSlug(slug) {
            _ = try? await request(type: "set_model", payload: [
                "provider": .string(resolved.provider),
                "modelId": .string(resolved.modelID),
            ])
        }
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            _ = try? await request(type: "set_thinking_level", payload: ["level": .string(effort)])
        }
    }

    func close() {
        readerTask?.cancel()
        readerTask = nil
        process?.terminate()
        process = nil
        if let cont = turnCompletionCont {
            turnCompletionCont = nil
            cont.resume(throwing: CancellationError())
        }
        for (_, cont) in pendingRequests {
            cont.resume(throwing: CancellationError())
        }
        pendingRequests.removeAll()
    }

    private func request(type: String, payload: [String: JSONValue]) async throws -> JSONValue {
        guard let process else {
            throw ProviderDriverError.sessionNotStarted(.pi)
        }
        try Task.checkCancellation()
        let id = "dif-pi-\(nextID)"
        nextID += 1
        let frame = PiRPCDriver.makeCommandFrame(id: id, type: type, payload: payload)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if cancelledRequests.remove(id) != nil || Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                pendingRequests[id] = cont
                do {
                    try process.sendJSON(frame)
                } catch {
                    pendingRequests.removeValue(forKey: id)
                    cont.resume(throwing: ProviderDriverError.transportClosed(.pi, error.localizedDescription))
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingRequest(id: id)
            }
        }
    }

    private func cancelPendingRequest(id: String) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        } else {
            cancelledRequests.insert(id)
        }
    }

    private func readLoop(stream: AsyncStream<Data>) async {
        for await lineData in stream {
            guard let json = try? JSONValue.decode(from: lineData) else { continue }
            if json["type"]?.stringValue == "response", let id = json["id"]?.stringValue {
                if let cont = pendingRequests.removeValue(forKey: id) {
                    if json["success"]?.boolValue == true {
                        cont.resume(returning: json["data"] ?? .null)
                    } else {
                        let detail = json["error"]?.stringValue ?? "Pi RPC request failed"
                        cont.resume(throwing: ProviderDriverError.protocolError(.pi, detail: detail))
                    }
                }
                continue
            }
            for delta in PiRPCDriver.parseEventDeltas(json) {
                activeDeltaHandler?(delta)
                if case .turnCompleted = delta, let cont = turnCompletionCont {
                    turnCompletionCont = nil
                    cont.resume()
                }
            }
        }
        let err = ProviderDriverError.transportClosed(.pi, "pi process exited")
        for (_, cont) in pendingRequests { cont.resume(throwing: err) }
        pendingRequests.removeAll()
        if let cont = turnCompletionCont {
            turnCompletionCont = nil
            cont.resume(throwing: err)
        }
    }
}

// MARK: - ACP Registry Manifests & Generic ACP Driver

/// Manifest models decoded from `https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`.
struct ACPRegistryIndex: Codable, Equatable, Sendable {
    var version: String
    var agents: [ACPRegistryAgent]
}

struct ACPRegistryAgent: Identifiable, Codable, Equatable, Sendable {
    struct BinaryTarget: Codable, Equatable, Sendable {
        var archive: String
        var cmd: String
        var sha256: String?
        var args: [String]?
        var env: [String: String]?
    }

    struct PackageDistribution: Codable, Equatable, Sendable {
        var package: String
        var args: [String]?
        var env: [String: String]?
    }

    struct Distribution: Codable, Equatable, Sendable {
        var binary: [String: BinaryTarget]?
        var npx: PackageDistribution?
        var uvx: PackageDistribution?
    }

    var id: String
    var name: String
    var version: String
    var description: String
    var website: String?
    var repository: String?
    var icon: String?
    var distribution: Distribution
}

/// Fetches and validates ACP Registry manifests from `cdn.agentclientprotocol.com`.
enum ACPRegistryClient {
    static let registryURL = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    static var currentPlatformKey: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }

    static func decodeIndex(from data: Data) throws -> ACPRegistryIndex {
        let index = try JSONDecoder().decode(ACPRegistryIndex.self, from: data)
        return ACPRegistryIndex(
            version: index.version,
            agents: index.agents.filter { isSafeHTTPS($0.icon) && isSafeHTTPS($0.website) }
        )
    }

    private static func isSafeHTTPS(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return true }
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil else {
            return false
        }
        return true
    }

    static func fetchRegistry(using session: URLSession = .shared) async throws -> ACPRegistryIndex {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let (data, response) = try await session.data(from: registryURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ProviderDriverError.protocolError(.acpCustom, detail: "ACP registry returned HTTP \(http.statusCode)")
        }
        return try decodeIndex(from: data)
    }
}

/// Pure-Swift generic ACP driver supporting `.grok`, `.kiro`, `.fx`, and `.acpCustom`
/// (plus `cdn.agentclientprotocol.com` registry resolution).
final class GenericACPDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp

    private let searchPathsOverride: [String]?

    init(kind: T3ProviderKind, searchPaths: [String]? = nil) {
        self.kind = kind
        self.searchPathsOverride = searchPaths
    }

    static func defaultExecutableName(for kind: T3ProviderKind) -> String? {
        switch kind {
        case .grok: return "grok"
        case .kiro: return "kiro-cli"
        case .fx: return "fx"
        case .acpCustom: return nil
        case .agy: return "agy"
        case .codex: return "codex-acp"
        case .claude: return "claude-agent-acp"
        case .opencode: return "opencode"
        case .pi: return "pi"
        }
    }

    static func defaultArguments(for kind: T3ProviderKind, runtimeMode: RuntimeMode = .approvalRequired) -> [String] {
        switch kind {
        case .grok:
            switch runtimeMode {
            case .fullAccess:
                return ["agent", "--always-approve", "stdio"]
            case .autoAcceptEdits:
                return ["--permission-mode", "auto", "agent", "stdio"]
            case .disabled, .readOnly, .approvalRequired:
                return ["--permission-mode", "default", "agent", "stdio"]
            }
        case .kiro:
            return ["acp", "--agent-engine=v3", "--auth-method=cli"]
        case .fx:
            return ["acp"]
        case .acpCustom:
            return []
        case .agy:
            return ["acp", "--stdio"]
        default:
            return []
        }
    }

    static func isRegistrySource(_ config: ProviderInstanceConfig) -> Bool {
        if let source = ProviderInstanceConfig.nonEmpty(config.acpSource)?.lowercased() {
            return source == "registry"
        }
        return ProviderInstanceConfig.nonEmpty(config.acpRegistryAgentID) != nil
    }

    static func resolvedRegistryAgentID(for config: ProviderInstanceConfig) -> String? {
        guard isRegistrySource(config) else { return nil }
        return ProviderInstanceConfig.nonEmpty(config.acpRegistryAgentID)
    }

    static func resolvedAuthMethodID(configured: String?, initializeResult: JSONValue? = nil) -> String? {
        if let explicit = ProviderInstanceConfig.nonEmpty(configured) {
            return explicit
        }
        if let methods = initializeResult?["authMethods"]?.arrayValue {
            for method in methods {
                if let id = ProviderInstanceConfig.nonEmpty(method["id"]?.stringValue) {
                    return id
                }
            }
        }
        return nil
    }

    static func buildEnvironment(
        config: ProviderInstanceConfig,
        registryEnvironment: [String: String] = [:]
    ) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        for (k, v) in registryEnvironment {
            env[k] = v
        }
        for (k, v) in config.environmentOverrides {
            env[k] = v
        }
        return env
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            if explicit.contains("/") {
                return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
            }
            return LocalAgentEnvironment.resolve(executable: explicit, searchPaths: searchPathsOverride)
        }
        if let agentID = Self.resolvedRegistryAgentID(for: config),
           let agentExe = LocalAgentEnvironment.resolve(executable: agentID, searchPaths: searchPathsOverride) {
            return agentExe
        }
        guard let defaultName = Self.defaultExecutableName(for: kind) else { return nil }
        return LocalAgentEnvironment.resolve(executable: defaultName, searchPaths: searchPathsOverride)
    }

    func resolveLaunchSpec(
        config: ProviderInstanceConfig,
        runtimeMode: RuntimeMode = .approvalRequired,
        registryIndex: ACPRegistryIndex? = nil
    ) -> (executable: String, arguments: [String], environment: [String: String])? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let exe = resolveExecutablePath(config: config) {
            let args = config.customArguments.isEmpty
                ? Self.defaultArguments(for: kind, runtimeMode: runtimeMode)
                : config.customArguments
            return (exe, args, Self.buildEnvironment(config: config))
        }

        if let agentID = Self.resolvedRegistryAgentID(for: config),
           let agent = registryIndex?.agents.first(where: { $0.id == agentID }) {
            if let binary = agent.distribution.binary?[ACPRegistryClient.currentPlatformKey],
               let cmd = ProviderInstanceConfig.expandTildePath(binary.cmd) {
                let resolvedCmd = cmd.contains("/")
                    ? (FileManager.default.isExecutableFile(atPath: cmd) ? cmd : nil)
                    : LocalAgentEnvironment.resolve(executable: cmd, searchPaths: searchPathsOverride)
                if let resolvedCmd {
                    let args = config.customArguments.isEmpty ? (binary.args ?? []) : config.customArguments
                    return (resolvedCmd, args, Self.buildEnvironment(config: config, registryEnvironment: binary.env ?? [:]))
                }
            }
            if let npx = agent.distribution.npx,
               let npxPath = LocalAgentEnvironment.resolve(executable: "npx", searchPaths: searchPathsOverride) {
                let args = ["-y", npx.package] + (npx.args ?? []) + config.customArguments
                return (npxPath, args, Self.buildEnvironment(config: config, registryEnvironment: npx.env ?? [:]))
            }
            if let uvx = agent.distribution.uvx,
               let uvxPath = LocalAgentEnvironment.resolve(executable: "uvx", searchPaths: searchPathsOverride) {
                let args = [uvx.package] + (uvx.args ?? []) + config.customArguments
                return (uvxPath, args, Self.buildEnvironment(config: config, registryEnvironment: uvx.env ?? [:]))
            }
        }
        return nil
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        if Self.isRegistrySource(config), Self.resolvedRegistryAgentID(for: config) == nil {
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "ACP Registry agent ID is required."
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            let expected = Self.resolvedRegistryAgentID(for: config)
                ?? Self.defaultExecutableName(for: kind)
                ?? "custom ACP executable"
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "\(expected) was not found."
            )
        }
        return ProviderHealthStatus(
            provider: kind,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .acp,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let spec: (executable: String, arguments: [String], environment: [String: String])
        if let localSpec = resolveLaunchSpec(config: config) {
            spec = localSpec
        } else if Self.resolvedRegistryAgentID(for: config) != nil,
                  let fetched = try? await ACPRegistryClient.fetchRegistry(),
                  let registrySpec = resolveLaunchSpec(config: config, registryIndex: fetched) {
            spec = registrySpec
        } else {
            throw ProviderDriverError.notInstalled(kind, detail: "Executable not found")
        }

        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let proc = try InteractiveLineProcess(
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            workingDirectory: workDir
        )
        let rpc = JSONRPCConnection(provider: kind, process: proc)
        defer { Task { await rpc.close() } }

        let initResult = try await rpc.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
        if let explicitAuth = ProviderInstanceConfig.nonEmpty(config.acpAuthMethodID) {
            _ = try? await rpc.request(method: "authenticate", params: .object(["methodId": .string(explicitAuth)]))
        }
        let sessionResult: JSONValue
        do {
            sessionResult = try await rpc.request(
                method: "session/new",
                params: .object(["cwd": .string(workDir.path), "mcpServers": .array([])])
            )
        } catch {
            if let fallbackAuth = Self.resolvedAuthMethodID(configured: config.acpAuthMethodID, initializeResult: initResult) {
                _ = try? await rpc.request(method: "authenticate", params: .object(["methodId": .string(fallbackAuth)]))
                sessionResult = try await rpc.request(
                    method: "session/new",
                    params: .object(["cwd": .string(workDir.path), "mcpServers": .array([])])
                )
            } else {
                throw error
            }
        }
        if let sid = sessionResult["sessionId"]?.stringValue {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sid)]))
        }
        return AntigravityDriver.parseModelDescriptors(from: sessionResult).map {
            var item = $0
            item.provider = kind
            return item
        }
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
        let spec: (executable: String, arguments: [String], environment: [String: String])
        if let localSpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode) {
            spec = localSpec
        } else if Self.resolvedRegistryAgentID(for: config) != nil,
                  let fetched = try? await ACPRegistryClient.fetchRegistry(),
                  let registrySpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode, registryIndex: fetched) {
            spec = registrySpec
        } else {
            throw ProviderDriverError.notInstalled(kind, detail: "Executable not found")
        }

        let session = GenericACPSession(
            provider: kind,
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            authMethodID: ProviderInstanceConfig.nonEmpty(config.acpAuthMethodID)
        )
        try await session.connect(resumeSessionID: resumeSessionID)
        return session
    }
}

/// Reusable interactive ACP JSON-RPC session shared by `.grok`, `.kiro`, `.fx`, `.acpCustom`, and ACP fallbacks.
final class GenericACPSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind
    private(set) var sessionID: String = ""

    private let stateActor: GenericACPSessionActor

    init(
        provider: T3ProviderKind,
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        authMethodID: String? = nil
    ) {
        self.provider = provider
        self.stateActor = GenericACPSessionActor(
            provider: provider,
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            authMethodID: authMethodID
        )
    }

    func connect(resumeSessionID: String?) async throws {
        self.sessionID = try await stateActor.connect(resumeSessionID: resumeSessionID)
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
        await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        await stateActor.respondToPermission(requestID: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}

    func updateModelSelection(_ selection: ModelSelection) async throws {
        await stateActor.updateModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }
}

private actor GenericACPSessionActor {
    private let provider: T3ProviderKind
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private let authMethodID: String?
    private var sessionID: String?
    private var rpc: JSONRPCConnection?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var pendingPermissions: [String: CheckedContinuation<RuntimeRequestDecision, Never>] = [:]

    init(
        provider: T3ProviderKind,
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        authMethodID: String?
    ) {
        self.provider = provider
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
        self.authMethodID = authMethodID
    }

    func connect(resumeSessionID: String?) async throws -> String {
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: provider, process: proc)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] _ in
                Task { await self?.drainPendingPermissions() }
            }
        )
        self.rpc = conn

        let initResult = try await conn.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
        if let explicitAuth = ProviderInstanceConfig.nonEmpty(authMethodID) {
            _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(explicitAuth)]))
        }

        func openSession() async throws -> String {
            if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
                if let resumed = try? await conn.request(
                    method: "session/resume",
                    params: .object(["sessionId": .string(resume), "cwd": .string(cwd.path), "mcpServers": .array([])])
                ) {
                    return resumed["sessionId"]?.stringValue ?? resume
                }
                let loaded = try await conn.request(
                    method: "session/load",
                    params: .object(["sessionId": .string(resume), "cwd": .string(cwd.path), "mcpServers": .array([])])
                )
                return loaded["sessionId"]?.stringValue ?? resume
            }
            let created = try await conn.request(
                method: "session/new",
                params: .object(["cwd": .string(cwd.path), "mcpServers": .array([])])
            )
            guard let newID = created["sessionId"]?.stringValue, !newID.isEmpty else {
                throw ProviderDriverError.protocolError(provider, detail: "session/new returned no sessionId")
            }
            return newID
        }

        let sid: String
        do {
            sid = try await openSession()
        } catch {
            if let fallbackAuth = GenericACPDriver.resolvedAuthMethodID(configured: authMethodID, initializeResult: initResult) {
                _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(fallbackAuth)]))
                sid = try await openSession()
            } else {
                throw error
            }
        }
        self.sessionID = sid

        if let modelID = modelSelection?.modelID, !modelID.isEmpty {
            _ = try? await conn.request(
                method: "session/set_model",
                params: .object(["sessionId": .string(sid), "modelId": .string(modelID)])
            )
        }
        return sid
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
            throw ProviderDriverError.sessionNotStarted(provider)
        }
        self.runtimeMode = runtimeMode
        self.activeDeltaHandler = onDelta
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))

        if let modelSelection, modelSelection != self.modelSelection {
            self.modelSelection = modelSelection
            if let modelID = modelSelection.modelID, !modelID.isEmpty {
                _ = try? await rpc.request(
                    method: "session/set_model",
                    params: .object(["sessionId": .string(sessionID), "modelId": .string(modelID)])
                )
            }
        }
        if provider == .kiro {
            let autopilot = runtimeMode == .fullAccess ? "on" : "off"
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object(["sessionId": .string(sessionID), "configId": .string("autopilot"), "value": .string(autopilot)])
            )
        }

        var promptBlocks: [JSONValue] = [.object(["type": .string("text"), "text": .string(prompt)])]
        for att in attachments {
            if let path = att.path {
                promptBlocks.append(.object(["type": .string("text"), "text": .string("@\(path)")]))
            } else if let inline = att.inlineText, !inline.isEmpty {
                promptBlocks.append(.object(["type": .string("text"), "text": .string(inline)]))
            }
        }
        let resp = try await withTaskCancellationHandler {
            defer { drainPendingPermissions() }
            return try await rpc.request(
                method: "session/prompt",
                params: .object(["sessionId": .string(sessionID), "prompt": .array(promptBlocks)])
            )
        } onCancel: {
            Task { [weak self] in
                await self?.interrupt()
                await self?.drainPendingPermissions()
            }
        }
        if let usage = AntigravityDriver.parseUsage(from: resp["usage"]) {
            onDelta(.usageUpdated(usage))
        }
        onDelta(.turnCompleted(stopReason: resp["stopReason"]?.stringValue))
    }

    func steer(_ prompt: String) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(provider)
        }
        await interrupt()
        _ = try await rpc.request(
            method: "session/prompt",
            params: .object([
                "sessionId": .string(sessionID),
                "prompt": .array([.object(["type": .string("text"), "text": .string(prompt)])]),
            ])
        )
    }

    func interrupt() async {
        guard let rpc, let sessionID else { return }
        _ = try? await rpc.notify(method: "session/cancel", params: .object(["sessionId": .string(sessionID)]))
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) {
        if let cont = pendingPermissions.removeValue(forKey: requestID) {
            cont.resume(returning: decision)
        }
    }

    func updateModelSelection(_ selection: ModelSelection) {
        self.modelSelection = selection
    }

    func close() async {
        drainPendingPermissions()
        if let rpc, let sessionID {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 1.0)
        }
        await rpc?.close()
        self.rpc = nil
    }

    private func drainPendingPermissions() {
        let perms = pendingPermissions
        pendingPermissions.removeAll()
        for (_, cont) in perms { cont.resume(returning: .cancel) }
    }

    private func handleNotification(method: String, params: JSONValue?) {
        guard method == "session/update", let onDelta = activeDeltaHandler else { return }
        for delta in AntigravityDriver.parseSessionUpdate(params) {
            onDelta(delta)
        }
    }

    private func handleServerRequest(id: JSONValue, method: String, params: JSONValue?) async -> JSONValue? {
        switch method {
        case "fs/read_text_file":
            let raw = ACPTransport.makeReadTextFileReply(id: id.foundationValue, params: params?.foundationObject, repoRoot: cwd)
            return JSONValue.fromAny(raw)
        case "session/request_permission":
            let options = params?["options"]?.arrayValue ?? []
            if runtimeMode == .fullAccess {
                return selectOption(options: options, allow: true)
            }
            if runtimeMode == .readOnly {
                let allowed = ACPTransport.isReadOnlyPermissionAllowed(params: params?.foundationObject, repoRoot: cwd)
                return selectOption(options: options, allow: allowed)
            }
            if runtimeMode == .disabled {
                return selectOption(options: options, allow: false)
            }
            let toolCall = params?["toolCall"]
            let reqID = toolCall?["toolCallId"]?.stringValue ?? "acp-perm-\(UUID().uuidString)"
            let title = toolCall?["title"]?.stringValue ?? "Permission Required"
            activeDeltaHandler?(.permissionRequested(
                id: reqID,
                title: title,
                kind: toolCall?["kind"]?.stringValue,
                detail: toolCall?["rawInput"]?.compactText(),
                rawCommand: toolCall?["rawInput"]?["command"]?.stringValue,
                targetPaths: []
            ))
            let decision: RuntimeRequestDecision = await withCheckedContinuation { cont in
                pendingPermissions[reqID] = cont
            }
            let allow = decision == .allowOnce || decision == .allowAlways || decision == .submitAnswers
            return selectOption(options: options, allow: allow)
        default:
            return nil
        }
    }

    private func selectOption(options: [JSONValue], allow: Bool) -> JSONValue {
        let preferred = allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"]
        for kind in preferred {
            for option in options where option["kind"]?.stringValue == kind {
                if let oid = option["optionId"]?.stringValue ?? option["id"]?.stringValue {
                    return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(oid)])])
                }
            }
        }
        return .object(["outcome": .object(["outcome": .string("cancelled")])])
    }
}
