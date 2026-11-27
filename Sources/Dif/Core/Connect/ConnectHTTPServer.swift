import AppKit
import CoreImage
import CryptoKit
import Foundation
import Network

// MARK: - RFC 6455 WebSocket Frame Codec

enum WebSocketOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

struct WebSocketFrame: Equatable, Sendable {
    var fin: Bool
    var opcode: WebSocketOpcode
    var masked: Bool
    var maskingKey: [UInt8]?
    var payload: Data
}

enum WebSocketCodecError: Error, Equatable, Sendable {
    case invalidFrame
    case unsupportedOpcode(UInt8)
    case payloadTooLarge
}

enum WebSocketFrameCodec {
    private static let webSocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    static let maxPayloadBytes = 32 * 1024 * 1024

    /// Computes RFC 6455 `Sec-WebSocket-Accept` using SHA-1 (`CryptoKit.Insecure.SHA1`).
    static func computeAcceptKey(for clientKey: String) -> String {
        let combined = clientKey.trimmingCharacters(in: .whitespacesAndNewlines) + webSocketGUID
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Applies or removes the 4-byte XOR masking key per RFC 6455 Section 5.3.
    static func applyMask(_ payload: Data, key: [UInt8]) -> Data {
        guard key.count == 4, !payload.isEmpty else { return payload }
        var output = Data(count: payload.count)
        payload.withUnsafeBytes { srcRaw in
            output.withUnsafeMutableBytes { dstRaw in
                let src = srcRaw.bindMemory(to: UInt8.self)
                let dst = dstRaw.bindMemory(to: UInt8.self)
                for i in 0..<src.count {
                    dst[i] = src[i] ^ key[i & 3]
                }
            }
        }
        return output
    }

    /// Encodes a single RFC 6455 frame.
    static func encode(
        opcode: WebSocketOpcode,
        payload: Data,
        fin: Bool = true,
        maskingKey: [UInt8]? = nil
    ) -> Data {
        var frame = Data()
        let firstByte: UInt8 = (fin ? 0x80 : 0x00) | (opcode.rawValue & 0x0F)
        frame.append(firstByte)

        let maskBit: UInt8 = (maskingKey?.count == 4) ? 0x80 : 0x00
        let length = payload.count
        if length < 126 {
            frame.append(maskBit | UInt8(length))
        } else if length <= Int(UInt16.max) {
            frame.append(maskBit | 126)
            var len16 = UInt16(length).bigEndian
            frame.append(Data(bytes: &len16, count: 2))
        } else {
            frame.append(maskBit | 127)
            var len64 = UInt64(length).bigEndian
            frame.append(Data(bytes: &len64, count: 8))
        }

        if let key = maskingKey, key.count == 4 {
            frame.append(contentsOf: key)
            frame.append(applyMask(payload, key: key))
        } else {
            frame.append(payload)
        }
        return frame
    }

    /// Attempts to decode one frame from `buffer`, removing consumed bytes when complete. Returns `nil` if incomplete.
    static func decodeNextFrame(from buffer: inout Data) throws -> WebSocketFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]

        let fin = (b0 & 0x80) != 0
        let rawOpcode = b0 & 0x0F
        guard let opcode = WebSocketOpcode(rawValue: rawOpcode) else {
            throw WebSocketCodecError.unsupportedOpcode(rawOpcode)
        }

        let masked = (b1 & 0x80) != 0
        var offset = 2
        var payloadLength = Int(b1 & 0x7F)

        if payloadLength == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            let hi = UInt16(buffer[buffer.startIndex + offset])
            let lo = UInt16(buffer[buffer.startIndex + offset + 1])
            payloadLength = Int((hi << 8) | lo)
            offset += 2
        } else if payloadLength == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(buffer[buffer.startIndex + offset + i])
            }
            guard len64 <= UInt64(maxPayloadBytes) else {
                throw WebSocketCodecError.payloadTooLarge
            }
            payloadLength = Int(len64)
            offset += 8
        }

        guard payloadLength <= maxPayloadBytes else {
            throw WebSocketCodecError.payloadTooLarge
        }

        var maskingKey: [UInt8]?
        if masked {
            guard buffer.count >= offset + 4 else { return nil }
            maskingKey = [
                buffer[buffer.startIndex + offset],
                buffer[buffer.startIndex + offset + 1],
                buffer[buffer.startIndex + offset + 2],
                buffer[buffer.startIndex + offset + 3],
            ]
            offset += 4
        }

        guard buffer.count >= offset + payloadLength else { return nil }
        let payloadRange = (buffer.startIndex + offset)..<(buffer.startIndex + offset + payloadLength)
        var payload = Data(buffer[payloadRange])
        if let maskingKey {
            payload = applyMask(payload, key: maskingKey)
        }

        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset + payloadLength))
        return WebSocketFrame(
            fin: fin,
            opcode: opcode,
            masked: masked,
            maskingKey: maskingKey,
            payload: payload
        )
    }
}

// MARK: - HTTP Request Parser

struct ParsedHTTPRequest: Sendable {
    var method: String
    var target: String
    var path: String
    var queryItems: [String: String]
    var headers: [String: String]
    var body: Data
}

enum HTTPRequestParser {
    static func parse(from buffer: Data) -> (request: ParsedHTTPRequest, consumedBytes: Int)? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = buffer.range(of: separator) else {
            return nil
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                headers[name] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEndRange.upperBound
        let bodyEnd = bodyStart + max(0, contentLength)
        guard buffer.count >= bodyEnd else {
            return nil
        }
        let body = buffer.subdata(in: bodyStart..<bodyEnd)

        let urlComponents = URLComponents(string: "http://localhost\(target)")
        let path = urlComponents?.path ?? target
        var queryItems: [String: String] = [:]
        for item in urlComponents?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        return (
            ParsedHTTPRequest(
                method: method,
                target: target,
                path: path,
                queryItems: queryItems,
                headers: headers,
                body: body
            ),
            bodyEnd - buffer.startIndex
        )
    }

    static func serializeResponse(_ payload: ConnectHTTPResponsePayload) -> Data {
        let reasonPhrase: String
        switch payload.status {
        case 101: reasonPhrase = "Switching Protocols"
        case 200: reasonPhrase = "OK"
        case 204: reasonPhrase = "No Content"
        case 400: reasonPhrase = "Bad Request"
        case 401: reasonPhrase = "Unauthorized"
        case 403: reasonPhrase = "Forbidden"
        case 404: reasonPhrase = "Not Found"
        case 426: reasonPhrase = "Upgrade Required"
        default: reasonPhrase = "Internal Server Error"
        }

        var headers = payload.headers
        headers["Content-Length"] = "\(payload.body.count)"
        headers["Connection"] = payload.status == 101 ? "Upgrade" : "close"
        headers["Access-Control-Allow-Origin"] = headers["Access-Control-Allow-Origin"] ?? "*"
        headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
        headers["Access-Control-Allow-Headers"] = "Authorization, Content-Type, DPoP, X-T3-Orchestration-Protocol"

        var head = "HTTP/1.1 \(payload.status) \(reasonPhrase)\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(payload.body)
        return data
    }
}

// MARK: - QR Code Generation (CoreImage + AppKit)

enum ConnectQRCodeGenerator {
    /// Generates a crisp QR code `NSImage` for `t3code://pair?pairingUrl=...`. Gated behind `!AppEnvironment.isAppStore`.
    static func makeQRCodeImage(for string: String, dimension: CGFloat = 240) -> NSImage? {
        guard !AppEnvironment.isAppStore else { return nil }
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(1, floor(dimension / max(extent.width, extent.height)))
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let context = CIContext()
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: scaledImage.extent.width, height: scaledImage.extent.height)
        )
    }
}

// MARK: - ConnectHTTPServer (Network.framework HTTP/1.1 + WebSocket)

enum ConnectHTTPServerError: Error, Sendable {
    case disabledInAppStore
    case invalidPort
    case listenerFailed(String)
}

actor ConnectHTTPServer {
    private let authService: ConnectAuthService
    private let rpcRouter: EffectRPCRouter
    private let queue = DispatchQueue(label: "app.dif.connect.http-server", qos: .userInitiated)

    private var listener: NWListener?
    private(set) var boundPort: UInt16?
    private var activeConnections: [UUID: NWConnection] = [:]

    init(authService: ConnectAuthService, rpcRouter: EffectRPCRouter) {
        self.authService = authService
        self.rpcRouter = rpcRouter
    }

    func start(port: UInt16 = 0) async throws -> UInt16 {
        guard !AppEnvironment.isAppStore else {
            throw ConnectHTTPServerError.disabledInAppStore
        }
        if let boundPort {
            return boundPort
        }

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: port) {
            nwPort = explicit
        } else {
            throw ConnectHTTPServerError.invalidPort
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: params, on: nwPort)

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class ResumeBox: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if resumed { return false }
                    resumed = true
                    return true
                }
            }
            let box = ResumeBox()

            newListener.stateUpdateHandler = { [weak newListener] state in
                switch state {
                case .ready:
                    if box.claim() {
                        let resolved = newListener?.port?.rawValue ?? port
                        continuation.resume(returning: resolved)
                    }
                case let .failed(error):
                    if box.claim() {
                        continuation.resume(throwing: ConnectHTTPServerError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    if box.claim() {
                        continuation.resume(throwing: ConnectHTTPServerError.listenerFailed("Cancelled"))
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                Task {
                    await self?.accept(connection)
                }
            }

            newListener.start(queue: queue)
        }

        self.listener = newListener
        self.boundPort = readyPort
        return readyPort
    }

    func stop() {
        listener?.cancel()
        listener = nil
        boundPort = nil
        for (_, connection) in activeConnections {
            connection.cancel()
        }
        activeConnections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let connectionID = UUID()
        activeConnections[connectionID] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task {
                    await self?.removeConnection(id: connectionID)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        Task {
            await self.serveConnection(id: connectionID, connection: connection)
        }
    }

    private func removeConnection(id: UUID) {
        activeConnections.removeValue(forKey: id)
    }

    private func serveConnection(id: UUID, connection: NWConnection) async {
        defer {
            connection.cancel()
            activeConnections.removeValue(forKey: id)
        }

        var buffer = Data()
        while true {
            guard let chunk = await receiveData(from: connection), !chunk.isEmpty else {
                return
            }
            buffer.append(chunk)
            if let parsed = HTTPRequestParser.parse(from: buffer) {
                buffer.removeFirst(parsed.consumedBytes)
                let req = parsed.request
                if req.method == "GET",
                   req.path == "/ws",
                   req.headers["upgrade"]?.lowercased() == "websocket" {
                    await handleWebSocketUpgrade(req: req, initialBuffer: buffer, connection: connection)
                    return
                }
                let response = await routeHTTPRequest(req)
                await sendData(HTTPRequestParser.serializeResponse(response), on: connection)
                return
            }
            if buffer.count > 4 * 1024 * 1024 {
                let payload = ConnectHTTPResponsePayload(status: 400, headers: [:], body: Data())
                await sendData(HTTPRequestParser.serializeResponse(payload), on: connection)
                return
            }
        }
    }

    // MARK: - HTTP Routing

    func routeHTTPRequest(_ req: ParsedHTTPRequest) async -> ConnectHTTPResponsePayload {
        if req.method == "OPTIONS" {
            return ConnectHTTPResponsePayload(status: 204, headers: [:], body: Data())
        }

        let requestURL = reconstructRequestURL(req)
        do {
            switch (req.method, req.path) {
            case ("GET", "/.well-known/t3/environment"):
                return try await rpcRouter.handleWellKnownEnvironment()

            case ("GET", "/api/auth/session"):
                let state = await authService.handleSessionState(headers: req.headers, method: req.method, url: requestURL)
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: try JSONEncoder().encode(state)
                )

            case ("POST", "/api/auth/browser-session"):
                let isHTTPS = req.headers["x-forwarded-proto"]?.lowercased() == "https"
                return try await authService.handleBrowserSession(body: req.body, isHTTPS: isHTTPS)

            case ("POST", "/oauth/token"):
                return try await authService.handleOAuthToken(body: req.body, headers: req.headers, requestURL: requestURL)

            case ("POST", "/api/auth/websocket-ticket"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                let ticket = await authService.issueWebSocketTicket(for: principal, use: nil)
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Cache-Control": "no-store",
                        "Pragma": "no-cache",
                    ],
                    body: try JSONEncoder().encode(ticket)
                )

            case let ("POST", path) where path.hasPrefix("/api/auth/websocket-ticket/"):
                let useRaw = String(path.dropFirst("/api/auth/websocket-ticket/".count))
                guard let use = ConnectWebSocketTicketUse(rawValue: useRaw) else {
                    throw ConnectAuthError.invalidRequest(reason: "invalid_websocket_ticket_use")
                }
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                let ticket = await authService.issueWebSocketTicket(for: principal, use: use)
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Cache-Control": "no-store",
                        "Pragma": "no-cache",
                    ],
                    body: try JSONEncoder().encode(ticket)
                )

            case ("POST", "/api/auth/connect-devices/approve"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                guard principal.scopes.contains("access:write") else {
                    throw ConnectAuthError.insufficientScope(requiredScope: "access:write")
                }
                let body = try JSONDecoder().decode(ConnectApproveDeviceRequest.self, from: req.body)
                let approved = await authService.approveConnectDevice(pairingLinkId: body.pairingLinkId)
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: try JSONEncoder().encode(ConnectApproveDeviceResult(approved: approved))
                )

            case ("POST", "/api/auth/connect-devices/revoke"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                guard principal.scopes.contains("access:write") else {
                    throw ConnectAuthError.insufficientScope(requiredScope: "access:write")
                }
                let body = try JSONDecoder().decode(ConnectRevokeDeviceRequest.self, from: req.body)
                let revoked = await authService.revokeConnectDevice(proofKeyThumbprint: body.proofKeyThumbprint)
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: try JSONEncoder().encode(ConnectRevokeDeviceResult(revoked: revoked))
                )

            case ("GET", "/api/projects"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleProjectsSnapshot(principal: principal)

            case ("GET", "/api/orchestration/shell"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleOrchestrationShell(headers: req.headers, principal: principal)

            case let ("GET", path) where path.hasPrefix("/api/orchestration/threads/") && path.hasSuffix("/bounded"):
                let stripped = path.dropFirst("/api/orchestration/threads/".count).dropLast("/bounded".count)
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleThreadBoundedSnapshot(
                    threadIDRaw: String(stripped),
                    headers: req.headers,
                    principal: principal
                )

            default:
                return ConnectHTTPResponsePayload(
                    status: 404,
                    headers: ["Content-Type": "application/json"],
                    body: Data("{\"code\":\"not_found\"}".utf8)
                )
            }
        } catch let authError as ConnectAuthError {
            var headers = ["Content-Type": "application/json"]
            if authError.httpStatus == 401 {
                headers["WWW-Authenticate"] = "DPoP"
            }
            let body = (try? JSONEncoder().encode(authError.errorPayload)) ?? Data()
            return ConnectHTTPResponsePayload(status: authError.httpStatus, headers: headers, body: body)
        } catch {
            let payload = ConnectAuthError.internalError(reason: "internal_error").errorPayload
            let body = (try? JSONEncoder().encode(payload)) ?? Data()
            return ConnectHTTPResponsePayload(status: 500, headers: ["Content-Type": "application/json"], body: body)
        }
    }

    // MARK: - WebSocket Upgrade & Framing Loop

    private func handleWebSocketUpgrade(
        req: ParsedHTTPRequest,
        initialBuffer: Data,
        connection: NWConnection
    ) async {
        // 1. Check orchestrationProtocol == "2"
        if req.queryItems["orchestrationProtocol"] != "\(EffectRPCRouter.orchestrationProtocolVersion)" {
            let err = JSONValue.object([
                "code": .string("orchestration_protocol_incompatible"),
                "message": .string("Update this client to one that supports orchestration protocol 2."),
                "orchestrationProtocolVersion": .int(EffectRPCRouter.orchestrationProtocolVersion),
            ])
            let body = (try? JSONEncoder().encode(err)) ?? Data()
            let resp = ConnectHTTPResponsePayload(status: 426, headers: ["Content-Type": "application/json"], body: body)
            await sendData(HTTPRequestParser.serializeResponse(resp), on: connection)
            return
        }

        // 2. Authenticate wsTicket + DPoP (`ath` vs `wsTicket`)
        let requestURL = reconstructRequestURL(req)
        let principal: ConnectAuthenticatedPrincipal
        do {
            principal = try await authService.authenticateWebSocketUpgrade(
                wsTicket: req.queryItems["wsTicket"],
                dpopProof: req.queryItems["dpop"],
                headers: req.headers,
                method: "GET",
                url: requestURL,
                use: .rpc
            )
        } catch let authError as ConnectAuthError {
            var headers = ["Content-Type": "application/json"]
            if authError.httpStatus == 401 {
                headers["WWW-Authenticate"] = "DPoP"
            }
            let body = (try? JSONEncoder().encode(authError.errorPayload)) ?? Data()
            let resp = ConnectHTTPResponsePayload(status: authError.httpStatus, headers: headers, body: body)
            await sendData(HTTPRequestParser.serializeResponse(resp), on: connection)
            return
        } catch {
            let resp = ConnectHTTPResponsePayload(status: 500, headers: [:], body: Data())
            await sendData(HTTPRequestParser.serializeResponse(resp), on: connection)
            return
        }

        // 3. Complete RFC 6455 Handshake
        guard let clientKey = req.headers["sec-websocket-key"] else {
            let resp = ConnectHTTPResponsePayload(status: 400, headers: [:], body: Data())
            await sendData(HTTPRequestParser.serializeResponse(resp), on: connection)
            return
        }
        let acceptKey = WebSocketFrameCodec.computeAcceptKey(for: clientKey)
        let handshake = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
        await sendData(Data(handshake.utf8), on: connection)

        // 4. WebSocket Frame Loop
        actor StreamRegistry {
            var tasks: [EffectRPCRequestID: Task<Void, Never>] = [:]
            func register(_ id: EffectRPCRequestID, _ task: Task<Void, Never>) {
                tasks[id]?.cancel()
                tasks[id] = task
            }
            func cancel(_ id: EffectRPCRequestID) {
                tasks.removeValue(forKey: id)?.cancel()
            }
            func cancelAll() {
                for task in tasks.values { task.cancel() }
                tasks.removeAll()
            }
        }
        let registry = StreamRegistry()
        defer { Task { await registry.cancelAll() } }

        var frameBuffer = initialBuffer
        var fragmentOpcode: WebSocketOpcode?
        var fragmentData = Data()

        let sendRPC: @Sendable (EffectRPCMessage) async -> Void = { [weak self] message in
            guard let self, let jsonData = try? EffectRPCCodec.encodeMessage(message) else { return }
            let encodedFrame = WebSocketFrameCodec.encode(opcode: .text, payload: jsonData)
            await self.sendData(encodedFrame, on: connection)
        }

        while true {
            while let frame = try? WebSocketFrameCodec.decodeNextFrame(from: &frameBuffer) {
                switch frame.opcode {
                case .ping:
                    let pong = WebSocketFrameCodec.encode(opcode: .pong, payload: frame.payload)
                    await sendData(pong, on: connection)
                case .pong:
                    break
                case .close:
                    let closeFrame = WebSocketFrameCodec.encode(opcode: .close, payload: frame.payload)
                    await sendData(closeFrame, on: connection)
                    await registry.cancelAll()
                    return
                case .text, .binary:
                    if frame.fin {
                        await processRPCFramePayload(
                            frame.payload,
                            principal: principal,
                            send: sendRPC,
                            register: { id, task in await registry.register(id, task) },
                            cancel: { id in await registry.cancel(id) }
                        )
                    } else {
                        fragmentOpcode = frame.opcode
                        fragmentData = frame.payload
                    }
                case .continuation:
                    guard fragmentOpcode != nil else { continue }
                    fragmentData.append(frame.payload)
                    if frame.fin {
                        let complete = fragmentData
                        fragmentOpcode = nil
                        fragmentData = Data()
                        await processRPCFramePayload(
                            complete,
                            principal: principal,
                            send: sendRPC,
                            register: { id, task in await registry.register(id, task) },
                            cancel: { id in await registry.cancel(id) }
                        )
                    }
                }
            }

            guard let chunk = await receiveData(from: connection), !chunk.isEmpty else {
                await registry.cancelAll()
                return
            }
            frameBuffer.append(chunk)
        }
    }

    private func processRPCFramePayload(
        _ payload: Data,
        principal: ConnectAuthenticatedPrincipal,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        register: @escaping @Sendable (EffectRPCRequestID, Task<Void, Never>) async -> Void,
        cancel: @escaping @Sendable (EffectRPCRequestID) async -> Void
    ) async {
        guard let messages = try? EffectRPCCodec.decodeMessages(from: payload) else {
            await send(.defect(defect: .object(["message": .string("Invalid Effect RPC frame JSON")])))
            return
        }
        for message in messages {
            await rpcRouter.handleRPCMessage(
                message,
                principal: principal,
                send: send,
                registerStreamTask: register,
                cancelStreamTask: cancel
            )
        }
    }

    private func reconstructRequestURL(_ req: ParsedHTTPRequest) -> String {
        let proto = req.headers["x-forwarded-proto"]?.lowercased() == "https" ? "https" : "http"
        let host = req.headers["x-forwarded-host"] ?? req.headers["host"] ?? "127.0.0.1:\(boundPort ?? 0)"
        return "\(proto)://\(host)\(req.target)"
    }

    // MARK: - NWConnection Async Helpers

    private func receiveData(from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if error != nil {
                    continuation.resume(returning: nil)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func sendData(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }
}
