import AppKit
import CoreImage
import CryptoKit
import Foundation
import Network
import OSLog

private let connectLogger = Logger(subsystem: "com.nanshanbei.DiffCode", category: "Connect")

enum ConnectDiagLog {
    private static let queue = DispatchQueue(label: "app.dif.connect.diag-log")
    private static let maxBytes: UInt64 = 512 * 1024

    static var logFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("DiffCode/Connect", isDirectory: true)
            .appendingPathComponent("connect.log")
    }

    static func info(_ message: String) {
        connectLogger.info("\(message, privacy: .public)")
        appendLine("INFO", message)
    }

    static func error(_ message: String) {
        connectLogger.error("\(message, privacy: .public)")
        appendLine("ERROR", message)
    }

    private static func appendLine(_ level: String, _ message: String) {
        let line = "[\(ConnectAuthService.isoString(Date()))] [\(level)] \(message)\n"
        queue.async {
            let url = logFileURL
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size > maxBytes {
                try? FileManager.default.removeItem(at: url)
            }
            let data = Data(line.utf8)
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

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
    static let defaultFramePartBytes = 48 * 1024
    static let framePartPrefix = "\u{001E}"

    /// Splits a large UTF-8 WebSocket text frame at Unicode scalar boundaries into parts
    /// bounded by `maxPartBytes`, prefixing every part except the final one with `\u{001E}`.
    static func splitSocketFrame(
        _ frame: String,
        maxPartBytes: Int = defaultFramePartBytes
    ) -> [String] {
        let limit = max(8, maxPartBytes)
        if frame.utf8.count <= limit {
            return [frame]
        }
        let prefixByteCount = framePartPrefix.utf8.count
        var parts: [String] = []
        var current = ""
        var currentBytes = prefixByteCount
        for scalar in frame.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if !current.isEmpty && currentBytes + scalarBytes > limit {
                parts.append(framePartPrefix + current)
                current = ""
                currentBytes = prefixByteCount
            }
            current.unicodeScalars.append(scalar)
            currentBytes += scalarBytes
        }
        parts.append(current)
        return parts
    }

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
        if buffer.isEmpty {
            buffer = Data()
        }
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
    var httpVersion: String = "HTTP/1.1"
    var queryItems: [String: String]
    var headers: [String: String]
    var body: Data
}

enum HTTPRequestParser {
    static func headerTokens(_ value: String?) -> [String] {
        guard let value else { return [] }
        return value
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    static func isWebSocketUpgradeRequest(_ req: ParsedHTTPRequest) -> Bool {
        guard req.method == "GET",
              req.path == "/ws",
              headerTokens(req.headers["upgrade"]).contains("websocket") else {
            return false
        }
        if let connectionHeader = req.headers["connection"] {
            return headerTokens(connectionHeader).contains("upgrade")
        }
        return true
    }

    static func shouldKeepAlive(_ req: ParsedHTTPRequest) -> Bool {
        let tokens = headerTokens(req.headers["connection"])
        if tokens.contains("close") {
            return false
        }
        if req.httpVersion == "HTTP/1.0" {
            return tokens.contains("keep-alive")
        }
        return true
    }

    static func reconstructRequestURL(_ req: ParsedHTTPRequest, fallbackPort: UInt16?) -> String {
        if req.target.hasPrefix("http://") || req.target.hasPrefix("https://") {
            return req.target
        }
        let forwardedProto = req.headers["x-forwarded-proto"]?
            .split(separator: ",")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let proto = forwardedProto == "https" ? "https" : "http"
        let forwardedHost = req.headers["x-forwarded-host"]?
            .split(separator: ",")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hostHeader = req.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = (forwardedHost?.isEmpty == false ? forwardedHost : nil)
            ?? (hostHeader?.isEmpty == false ? hostHeader : nil)
            ?? "127.0.0.1:\(fallbackPort ?? 0)"
        let normalizedTarget = req.target.hasPrefix("/") ? req.target : "/\(req.target)"
        return "\(proto)://\(host)\(normalizedTarget)"
    }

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
        let httpVersion = parts.count >= 3
            ? String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            : "HTTP/1.1"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let existing = headers[name], !existing.isEmpty {
                    headers[name] = "\(existing), \(value)"
                } else {
                    headers[name] = value
                }
            }
        }

        let contentLength = max(0, Int(headers["content-length"] ?? "0") ?? 0)
        let bodyStart = headerEndRange.upperBound
        // Compare against `endIndex` (or remaining distance from `bodyStart`) instead of `buffer.count`,
        // because `Data` slices retained across HTTP keep-alive requests can have a non-zero `startIndex`.
        guard buffer.endIndex - bodyStart >= contentLength else {
            return nil
        }
        let bodyEnd = bodyStart + contentLength
        let body = buffer.subdata(in: bodyStart..<bodyEnd)

        let urlCandidate = target.hasPrefix("http://") || target.hasPrefix("https://")
            ? target
            : "http://localhost\(target.hasPrefix("/") ? target : "/\(target)")"
        let urlComponents = URLComponents(string: urlCandidate)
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
                httpVersion: httpVersion,
                queryItems: queryItems,
                headers: headers,
                body: body
            ),
            bodyEnd - buffer.startIndex
        )
    }

    static func serializeResponse(_ payload: ConnectHTTPResponsePayload, keepAlive: Bool = false) -> Data {
        let reasonPhrase: String
        switch payload.status {
        case 101: reasonPhrase = "Switching Protocols"
        case 200: reasonPhrase = "OK"
        case 204: reasonPhrase = "No Content"
        case 400: reasonPhrase = "Bad Request"
        case 401: reasonPhrase = "Unauthorized"
        case 403: reasonPhrase = "Forbidden"
        case 404: reasonPhrase = "Not Found"
        case 409: reasonPhrase = "Conflict"
        case 413: reasonPhrase = "Payload Too Large"
        case 426: reasonPhrase = "Upgrade Required"
        default: reasonPhrase = "Internal Server Error"
        }

        var headers = payload.headers
        headers["Content-Length"] = "\(payload.body.count)"
        if payload.status == 101 {
            headers["Connection"] = "Upgrade"
        } else if keepAlive {
            headers["Connection"] = "keep-alive"
            headers["Keep-Alive"] = headers["Keep-Alive"] ?? "timeout=30"
        } else {
            headers["Connection"] = "close"
        }
        headers["Access-Control-Allow-Origin"] = headers["Access-Control-Allow-Origin"] ?? "*"
        headers["Access-Control-Allow-Methods"] = "GET, POST, PUT, OPTIONS"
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
        await rpcRouter.setListenPort(readyPort)
        ConnectDiagLog.info("ConnectHTTPServer started on port \(readyPort)")
        return readyPort
    }

    func stop() async {
        if let port = boundPort {
            ConnectDiagLog.info("ConnectHTTPServer stopping on port \(port)")
        }
        listener?.cancel()
        listener = nil
        boundPort = nil
        await rpcRouter.setListenPort(nil)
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
            while let parsed = HTTPRequestParser.parse(from: buffer) {
                buffer = Data(buffer.dropFirst(parsed.consumedBytes))
                let req = parsed.request
                if HTTPRequestParser.isWebSocketUpgradeRequest(req) {
                    ConnectDiagLog.info("WS upgrade request: \(req.path) frameParts=\(req.queryItems["frameParts"] ?? "-") proto=\(req.queryItems["orchestrationProtocol"] ?? "-")")
                    await handleWebSocketUpgrade(req: req, initialBuffer: buffer, connection: connection)
                    return
                }
                let keepAlive = HTTPRequestParser.shouldKeepAlive(req)
                let response = await routeHTTPRequest(req)
                ConnectDiagLog.info("HTTP \(req.method) \(req.path) -> \(response.status) (keepAlive=\(keepAlive))")
                let bytes = HTTPRequestParser.serializeResponse(response, keepAlive: keepAlive)
                await sendData(bytes, isComplete: !keepAlive, on: connection)
                if !keepAlive {
                    return
                }
            }

            if buffer.count > 64 * 1024 * 1024 {
                let payload = ConnectHTTPResponsePayload(status: 413, headers: [:], body: Data())
                await sendData(HTTPRequestParser.serializeResponse(payload, keepAlive: false), isComplete: true, on: connection)
                return
            }

            let timeoutNs: UInt64? = buffer.isEmpty ? 30_000_000_000 : nil
            guard let chunk = await receiveData(from: connection, timeoutNanoseconds: timeoutNs), !chunk.isEmpty else {
                return
            }
            buffer.append(chunk)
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

            case let ("GET", path) where path.hasPrefix("/api/assets/"):
                return await rpcRouter.resolveSignedAssetResponse(path: path)

            case let ("POST", path) where path.hasPrefix("/api/attachments/upload/"):
                return await rpcRouter.handleAttachmentUploadHTTP(path: path, headers: req.headers, body: req.body)

            case let ("PUT", path) where path.hasPrefix("/api/attachments/upload/"):
                return await rpcRouter.handleAttachmentUploadHTTP(path: path, headers: req.headers, body: req.body)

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

            case ("GET", "/api/connect/link-state"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectLinkState(principal: principal)

            case ("POST", "/api/connect/preferences"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectPreferences(body: req.body, principal: principal)

            case ("POST", "/api/connect/live-activity-preference"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectLiveActivityPreference(body: req.body, principal: principal)

            case ("POST", "/api/connect/link-proof"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectLinkProof(body: req.body, principal: principal)

            case ("POST", "/api/connect/relay-config"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectRelayConfig(body: req.body, principal: principal)

            case ("POST", "/api/connect/unlink"):
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleConnectUnlink(principal: principal)

            default:
                return ConnectHTTPResponsePayload(
                    status: 404,
                    headers: ["Content-Type": "application/json"],
                    body: Data("{\"code\":\"not_found\"}".utf8)
                )
            }
        } catch let authError as ConnectAuthError {
            let payload = authError.errorPayload
            ConnectDiagLog.error("HTTP auth error on \(req.method) \(req.path): status=\(authError.httpStatus) code=\(payload.code) reason=\(payload.reason ?? "-") dpop=\(payload.dpopFailureReason ?? "-")")
            var headers = ["Content-Type": "application/json"]
            if authError.httpStatus == 401 {
                headers["WWW-Authenticate"] = "DPoP"
            }
            let body = (try? JSONEncoder().encode(payload)) ?? Data()
            return ConnectHTTPResponsePayload(status: authError.httpStatus, headers: headers, body: body)
        } catch {
            ConnectDiagLog.error("HTTP internal error on \(req.method) \(req.path): \(error.localizedDescription)")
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
            await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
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
            let payload = authError.errorPayload
            ConnectDiagLog.error("WS upgrade auth error: status=\(authError.httpStatus) code=\(payload.code) reason=\(payload.reason ?? "-") dpop=\(payload.dpopFailureReason ?? "-")")
            var headers = ["Content-Type": "application/json"]
            if authError.httpStatus == 401 {
                headers["WWW-Authenticate"] = "DPoP"
            }
            let body = (try? JSONEncoder().encode(payload)) ?? Data()
            let resp = ConnectHTTPResponsePayload(status: authError.httpStatus, headers: headers, body: body)
            await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        } catch {
            ConnectDiagLog.error("WS upgrade error: \(error.localizedDescription)")
            let resp = ConnectHTTPResponsePayload(status: 500, headers: [:], body: Data())
            await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        }

        // 3. Complete RFC 6455 Handshake
        guard let clientKey = req.headers["sec-websocket-key"] else {
            let resp = ConnectHTTPResponsePayload(status: 400, headers: [:], body: Data())
            await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        }
        let acceptKey = WebSocketFrameCodec.computeAcceptKey(for: clientKey)
        let handshake = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
        await sendData(Data(handshake.utf8), isComplete: false, on: connection)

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

        actor WebSocketWriter {
            private let connection: NWConnection
            private let framePartsEnabled: Bool
            private var tailTask: Task<Void, Never>?

            init(connection: NWConnection, framePartsEnabled: Bool) {
                self.connection = connection
                self.framePartsEnabled = framePartsEnabled
            }

            func sendFrame(opcode: WebSocketOpcode, payload: Data, isComplete: Bool = false) async {
                let encoded = WebSocketFrameCodec.encode(opcode: opcode, payload: payload)
                let previous = tailTask
                let task = Task {
                    await previous?.value
                    await ConnectHTTPServer.sendRawData(encoded, isComplete: isComplete, on: connection)
                }
                tailTask = task
                await task.value
            }

            func sendText(_ text: String) async {
                let parts = framePartsEnabled
                    ? WebSocketFrameCodec.splitSocketFrame(text)
                    : [text]
                let previous = tailTask
                let task = Task {
                    await previous?.value
                    for part in parts {
                        let encoded = WebSocketFrameCodec.encode(opcode: .text, payload: Data(part.utf8))
                        await ConnectHTTPServer.sendRawData(encoded, isComplete: false, on: connection)
                    }
                }
                tailTask = task
                await task.value
            }
        }

        let framePartsParam = req.queryItems["frameParts"]
        let framePartsEnabled = framePartsParam == "1" || (framePartsParam != nil && framePartsParam != "0")
        let connectionID = UUID().uuidString.lowercased()
        let writer = WebSocketWriter(connection: connection, framePartsEnabled: framePartsEnabled)
        let registry = StreamRegistry()
        let heartbeatTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await writer.sendText("{\"_tag\":\"Pong\"}")
            }
        }
        defer {
            heartbeatTask.cancel()
            Task { await registry.cancelAll() }
        }

        var frameBuffer = initialBuffer
        var fragmentOpcode: WebSocketOpcode?
        var fragmentData = Data()
        var pendingFrameParts = ""

        let sendRPC: @Sendable (EffectRPCMessage) async -> Void = { message in
            guard let jsonData = try? EffectRPCCodec.encodeMessage(message),
                  let jsonText = String(data: jsonData, encoding: .utf8) else {
                return
            }
            await writer.sendText(jsonText)
        }

        while true {
            while let frame = try? WebSocketFrameCodec.decodeNextFrame(from: &frameBuffer) {
                switch frame.opcode {
                case .ping:
                    await writer.sendFrame(opcode: .pong, payload: frame.payload)
                case .pong:
                    break
                case .close:
                    await writer.sendFrame(opcode: .close, payload: frame.payload, isComplete: true)
                    await registry.cancelAll()
                    return
                case .text, .binary:
                    if frame.fin {
                        fragmentOpcode = nil
                        fragmentData = Data()
                        await handleCompletedWebSocketPayload(
                            frame.payload,
                            opcode: frame.opcode,
                            pendingFrameParts: &pendingFrameParts,
                            principal: principal,
                            viewerId: connectionID,
                            send: sendRPC,
                            register: { id, task in await registry.register(id, task) },
                            cancel: { id in await registry.cancel(id) }
                        )
                    } else {
                        fragmentOpcode = frame.opcode
                        fragmentData = frame.payload
                    }
                case .continuation:
                    guard let activeOpcode = fragmentOpcode else { continue }
                    guard fragmentData.count + frame.payload.count <= WebSocketFrameCodec.maxPayloadBytes else {
                        fragmentOpcode = nil
                        fragmentData = Data()
                        await writer.sendFrame(opcode: .close, payload: Data(), isComplete: true)
                        await registry.cancelAll()
                        return
                    }
                    fragmentData.append(frame.payload)
                    if frame.fin {
                        let complete = fragmentData
                        fragmentOpcode = nil
                        fragmentData = Data()
                        await handleCompletedWebSocketPayload(
                            complete,
                            opcode: activeOpcode,
                            pendingFrameParts: &pendingFrameParts,
                            principal: principal,
                            viewerId: connectionID,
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

    private func handleCompletedWebSocketPayload(
        _ payload: Data,
        opcode: WebSocketOpcode,
        pendingFrameParts: inout String,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        register: @escaping @Sendable (EffectRPCRequestID, Task<Void, Never>) async -> Void,
        cancel: @escaping @Sendable (EffectRPCRequestID) async -> Void
    ) async {
        if opcode == .text, let text = String(data: payload, encoding: .utf8) {
            if text.hasPrefix(WebSocketFrameCodec.framePartPrefix) {
                pendingFrameParts.append(String(text.dropFirst(WebSocketFrameCodec.framePartPrefix.count)))
                if pendingFrameParts.utf8.count > WebSocketFrameCodec.maxPayloadBytes {
                    pendingFrameParts = ""
                    await send(.defect(defect: .object(["message": .string("WebSocket frame parts exceeded max payload size")])))
                }
                return
            }
            if !pendingFrameParts.isEmpty {
                let completeText = pendingFrameParts + text
                pendingFrameParts = ""
                await processRPCFramePayload(
                    Data(completeText.utf8),
                    principal: principal,
                    viewerId: viewerId,
                    send: send,
                    register: register,
                    cancel: cancel
                )
                return
            }
        }
        await processRPCFramePayload(
            payload,
            principal: principal,
            viewerId: viewerId,
            send: send,
            register: register,
            cancel: cancel
        )
    }

    private func processRPCFramePayload(
        _ payload: Data,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        register: @escaping @Sendable (EffectRPCRequestID, Task<Void, Never>) async -> Void,
        cancel: @escaping @Sendable (EffectRPCRequestID) async -> Void
    ) async {
        guard let messages = try? EffectRPCCodec.decodeMessages(from: payload) else {
            let preview = String(data: payload.prefix(300), encoding: .utf8) ?? "<binary:\(payload.count)B>"
            ConnectDiagLog.error("Invalid Effect RPC frame JSON: \(preview)")
            await send(.defect(defect: .object(["message": .string("Invalid Effect RPC frame JSON")])))
            return
        }
        for message in messages {
            if case let .request(id, tag, reqPayload, _, _, _, _, _, _) = message {
                let keys = reqPayload.objectValue.map { $0.keys.sorted().joined(separator: ",") } ?? "-"
                ConnectDiagLog.info("WS RPC Request id=\(id) tag=\(tag) payloadKeys=[\(keys)]")
            }
            await rpcRouter.handleRPCMessage(
                message,
                principal: principal,
                send: send,
                registerStreamTask: register,
                cancelStreamTask: cancel,
                viewerId: viewerId
            )
        }
    }

    private func reconstructRequestURL(_ req: ParsedHTTPRequest) -> String {
        HTTPRequestParser.reconstructRequestURL(req, fallbackPort: boundPort)
    }

    // MARK: - NWConnection Async Helpers

    private func receiveData(from connection: NWConnection, timeoutNanoseconds: UInt64? = nil) async -> Data? {
        await withCheckedContinuation { continuation in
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
            if let timeoutNanoseconds {
                let delay = DispatchTimeInterval.nanoseconds(Int(min(timeoutNanoseconds, UInt64(Int.max))))
                queue.asyncAfter(deadline: .now() + delay) {
                    if box.claim() {
                        continuation.resume(returning: nil)
                    }
                }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                guard box.claim() else { return }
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

    private func sendData(_ data: Data, isComplete: Bool = false, on connection: NWConnection) async {
        await Self.sendRawData(data, isComplete: isComplete, on: connection)
    }

    private nonisolated static func sendRawData(_ data: Data, isComplete: Bool, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(
                content: data,
                contentContext: isComplete ? .finalMessage : .defaultMessage,
                isComplete: isComplete,
                completion: .contentProcessed { _ in
                    continuation.resume()
                }
            )
        }
    }
}
