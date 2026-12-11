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
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("Connect", isDirectory: true)
                .appendingPathComponent("connect.log")
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("DiffCode/Connect", isDirectory: true)
            .appendingPathComponent("connect.log")
    }

    static func clearLog() {
        queue.async {
            try? FileManager.default.removeItem(at: logFileURL)
        }
    }

    static func clearLogAndReportRemoved() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let url = logFileURL
                let fm = FileManager.default
                guard fm.fileExists(atPath: url.path) else {
                    continuation.resume(returning: false)
                    return
                }
                do {
                    try fm.removeItem(at: url)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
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
        let utf8 = frame.utf8
        let totalBytes = utf8.count
        if totalBytes <= limit {
            return [frame]
        }
        let prefixByteCount = framePartPrefix.utf8.count
        let maxChunkBytes = max(4, limit - prefixByteCount)
        var parts: [String] = []
        parts.reserveCapacity((totalBytes / maxChunkBytes) + 1)

        var start = utf8.startIndex
        var remainingBytes = totalBytes
        while remainingBytes > limit {
            var end = utf8.index(start, offsetBy: maxChunkBytes, limitedBy: utf8.endIndex) ?? utf8.endIndex
            while end < utf8.endIndex && end > start && (utf8[end] & 0xC0) == 0x80 {
                end = utf8.index(before: end)
            }
            if end == start {
                end = frame.unicodeScalars.index(after: start)
            }
            if end >= utf8.endIndex {
                break
            }
            let chunk = String(decoding: utf8[start..<end], as: UTF8.self)
            parts.append(framePartPrefix + chunk)
            remainingBytes -= utf8.distance(from: start, to: end)
            start = end
        }
        parts.append(String(decoding: utf8[start..<utf8.endIndex], as: UTF8.self))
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
    static func decodeNextFrame(from buffer: inout Data, requireMasked: Bool = false) throws -> WebSocketFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]

        // RFC 6455: RSV1/RSV2/RSV3 must be 0 when no extension is negotiated.
        guard (b0 & 0x70) == 0 else {
            throw WebSocketCodecError.invalidFrame
        }

        let fin = (b0 & 0x80) != 0
        let rawOpcode = b0 & 0x0F
        guard let opcode = WebSocketOpcode(rawValue: rawOpcode) else {
            throw WebSocketCodecError.unsupportedOpcode(rawOpcode)
        }

        let isControlFrame = (rawOpcode & 0x08) != 0
        let masked = (b1 & 0x80) != 0
        if requireMasked && !masked {
            throw WebSocketCodecError.invalidFrame
        }

        var offset = 2
        var payloadLength = Int(b1 & 0x7F)

        // RFC 6455 Section 5.5: Control frames MUST NOT be fragmented and MUST have payload <= 125 bytes.
        if isControlFrame && (!fin || payloadLength > 125) {
            throw WebSocketCodecError.invalidFrame
        }

        if payloadLength == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            let hi = UInt16(buffer[buffer.startIndex + offset])
            let lo = UInt16(buffer[buffer.startIndex + offset + 1])
            payloadLength = Int((hi << 8) | lo)
            offset += 2
        } else if payloadLength == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            // RFC 6455: Most significant bit of 64-bit length MUST be 0.
            guard (buffer[buffer.startIndex + offset] & 0x80) == 0 else {
                throw WebSocketCodecError.invalidFrame
            }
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

enum HTTPParseResult: Sendable {
    case incomplete
    case parsed(request: ParsedHTTPRequest, consumedBytes: Int)
    case invalid(status: Int, reason: String)
}

enum HTTPRequestParser {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 64 * 1024 * 1024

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

    private static func sanitizedHostHeader(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= 255 else {
            return nil
        }
        let forbidden: Set<Character> = ["/", "\\", "@", " ", "\t", "\r", "\n", "?", "#"]
        guard !trimmed.contains(where: { forbidden.contains($0) }),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        return trimmed
    }

    static func reconstructRequestURL(
        _ req: ParsedHTTPRequest,
        fallbackPort: UInt16?,
        trustForwardedHeaders: Bool = false
    ) -> String {
        if req.target.hasPrefix("http://") || req.target.hasPrefix("https://") {
            return req.target
        }
        let forwardedProto: String? = trustForwardedHeaders
            ? req.headers["x-forwarded-proto"]?
                .split(separator: ",")
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            : nil
        let proto = forwardedProto == "https" ? "https" : "http"
        let forwardedHost: String? = trustForwardedHeaders
            ? sanitizedHostHeader(
                req.headers["x-forwarded-host"]?
                    .split(separator: ",")
                    .first
                    .map(String.init)
            )
            : nil
        let hostHeader = sanitizedHostHeader(req.headers["host"])
        let host = forwardedHost
            ?? hostHeader
            ?? "127.0.0.1:\(fallbackPort ?? 0)"
        let normalizedTarget = req.target.hasPrefix("/") ? req.target : "/\(req.target)"
        return "\(proto)://\(host)\(normalizedTarget)"
    }

    static func parse(from buffer: Data) -> (request: ParsedHTTPRequest, consumedBytes: Int)? {
        switch parseIncremental(from: buffer) {
        case let .parsed(request, consumedBytes):
            return (request, consumedBytes)
        case .incomplete, .invalid:
            return nil
        }
    }

    static func parseIncremental(
        from buffer: Data,
        maxHeaderBytes: Int = HTTPRequestParser.maxHeaderBytes,
        maxBodyBytes: Int = HTTPRequestParser.maxBodyBytes
    ) -> HTTPParseResult {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = buffer.range(of: separator) else {
            if buffer.count > maxHeaderBytes {
                return .invalid(status: 431, reason: "headers_too_large")
            }
            return .incomplete
        }
        let headerByteCount = headerEndRange.lowerBound - buffer.startIndex
        guard headerByteCount <= maxHeaderBytes else {
            return .invalid(status: 431, reason: "headers_too_large")
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid(status: 400, reason: "invalid_header_encoding")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .invalid(status: 400, reason: "malformed_request_line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !parts[2].isEmpty else {
            return .invalid(status: 400, reason: "malformed_request_line")
        }

        let method = String(parts[0]).uppercased()
        guard method.count <= 16,
              method.unicodeScalars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "-" }) else {
            return .invalid(status: 400, reason: "invalid_method")
        }
        let target = String(parts[1])
        guard !target.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .invalid(status: 400, reason: "invalid_target")
        }
        let httpVersion = String(parts[2]).uppercased()
        guard httpVersion == "HTTP/1.1" || httpVersion == "HTTP/1.0" else {
            return .invalid(status: 400, reason: "invalid_http_version")
        }

        var headers: [String: String] = [:]
        var parsedContentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(status: 400, reason: "malformed_header")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty,
                  !name.contains(where: { $0.isWhitespace }) else {
                return .invalid(status: 400, reason: "malformed_header_name")
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)

            if name == "content-length" {
                // Reject duplicate Content-Length headers to prevent HTTP request smuggling.
                if parsedContentLength != nil {
                    return .invalid(status: 400, reason: "duplicate_content_length")
                }
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                      let length = Int(value),
                      length >= 0 else {
                    return .invalid(status: 400, reason: "invalid_content_length")
                }
                guard length <= maxBodyBytes else {
                    return .invalid(status: 413, reason: "payload_too_large")
                }
                parsedContentLength = length
                headers[name] = value
                continue
            }

            if name == "transfer-encoding" {
                return .invalid(status: 400, reason: "unsupported_transfer_encoding")
            }

            if let existing = headers[name], !existing.isEmpty {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        let contentLength = parsedContentLength ?? 0
        let bodyStart = headerEndRange.upperBound
        // Compare against `endIndex` (or remaining distance from `bodyStart`) instead of `buffer.count`,
        // because `Data` slices retained across HTTP keep-alive requests can have a non-zero `startIndex`.
        guard buffer.endIndex - bodyStart >= contentLength else {
            return .incomplete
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

        return .parsed(
            request: ParsedHTTPRequest(
                method: method,
                target: target,
                path: path,
                httpVersion: httpVersion,
                queryItems: queryItems,
                headers: headers,
                body: body
            ),
            consumedBytes: bodyEnd - buffer.startIndex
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
        case 431: reasonPhrase = "Request Header Fields Too Large"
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
    static let maxConcurrentConnections = 128
    static let maxWSFrameBufferBytes = WebSocketFrameCodec.maxPayloadBytes + 64 * 1024
    static let maxConcurrentUnaryRPCsPerConnection = 8
    static let maxQueuedUnaryRPCsPerConnection = 64
    private static let idleHTTPTimeoutNs: UInt64 = 30_000_000_000
    private static let activeHTTPChunkTimeoutNs: UInt64 = 15_000_000_000
    private static let maxHTTPHeaderReadDuration: TimeInterval = 15.0

    private struct ActiveWebSocketSession {
        let connection: NWConnection
        let sessionId: String
        let proofKeyThumbprint: String?
        let cancelAllTasks: @Sendable () async -> Void
    }

    private let authService: ConnectAuthService
    private let rpcRouter: EffectRPCRouter
    private let sessionShareService: SessionShareService?
    private let queue = DispatchQueue(label: "app.dif.connect.http-server", qos: .userInitiated)

    private var listener: NWListener?
    private(set) var boundPort: UInt16?
    private var activeConnections: [UUID: NWConnection] = [:]
    private var activeWebSockets: [UUID: ActiveWebSocketSession] = [:]
    private var revocationObserverID: UUID?

    init(
        authService: ConnectAuthService,
        rpcRouter: EffectRPCRouter,
        sessionShareService: SessionShareService? = nil
    ) {
        self.authService = authService
        self.rpcRouter = rpcRouter
        self.sessionShareService = sessionShareService
    }

    func activeWebSocketCount() -> Int {
        activeWebSockets.count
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
            let box = ConnectResumeBox()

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
        if revocationObserverID == nil {
            revocationObserverID = await authService.addRevocationObserver { [weak self] event in
                await self?.disconnectRevokedWebSockets(event)
            }
        }
        await rpcRouter.setListenPort(readyPort)
        ConnectDiagLog.info("ConnectHTTPServer started on port \(readyPort)")
        return readyPort
    }

    func stop() async {
        if let port = boundPort {
            ConnectDiagLog.info("ConnectHTTPServer stopping on port \(port)")
        }
        if let observerID = revocationObserverID {
            revocationObserverID = nil
            await authService.removeRevocationObserver(id: observerID)
        }
        listener?.cancel()
        listener = nil
        boundPort = nil
        await rpcRouter.setListenPort(nil)
        let webSockets = Array(activeWebSockets.values)
        activeWebSockets.removeAll()
        for ws in webSockets {
            await ws.cancelAllTasks()
            ws.connection.cancel()
        }
        for (_, connection) in activeConnections {
            connection.cancel()
        }
        activeConnections.removeAll()
        await rpcRouter.stopBackgroundWatchers()
    }

    private func disconnectRevokedWebSockets(_ event: ConnectRevocationEvent) async {
        let matchingIDs = activeWebSockets.compactMap { id, ws -> UUID? in
            if ws.proofKeyThumbprint == event.proofKeyThumbprint || event.revokedSessionIDs.contains(ws.sessionId) {
                return id
            }
            return nil
        }
        guard !matchingIDs.isEmpty else { return }
        ConnectDiagLog.info("Disconnecting \(matchingIDs.count) revoked WebSocket connection(s) for device \(event.proofKeyThumbprint.prefix(12))")
        var closeCodeBE = UInt16(1008).bigEndian
        let closeFrame = WebSocketFrameCodec.encode(opcode: .close, payload: Data(bytes: &closeCodeBE, count: 2))
        for id in matchingIDs {
            guard let ws = activeWebSockets.removeValue(forKey: id) else { continue }
            await ws.cancelAllTasks()
            _ = await Self.sendRawData(closeFrame, isComplete: true, on: ws.connection, timeoutSeconds: 1.0)
            ws.connection.cancel()
            activeConnections.removeValue(forKey: id)
        }
    }

    private func accept(_ connection: NWConnection) {
        if activeConnections.count >= Self.maxConcurrentConnections {
            ConnectDiagLog.error("Rejecting incoming connection: reached maxConcurrentConnections (\(Self.maxConcurrentConnections))")
            connection.cancel()
            return
        }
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
        if let ws = activeWebSockets.removeValue(forKey: id) {
            Task { await ws.cancelAllTasks() }
        }
    }

    nonisolated static func isLoopbackEndpoint(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case let .hostPort(host, _):
            switch host {
            case let .ipv4(addr):
                let raw = addr.rawValue
                return raw.count == 4 && raw[raw.startIndex] == 127
            case let .ipv6(addr):
                let raw = Array(addr.rawValue)
                if raw.count == 16 {
                    // ::1
                    if raw[0..<15].allSatisfy({ $0 == 0 }) && raw[15] == 1 {
                        return true
                    }
                    // IPv4-mapped ::ffff:127.0.0.0/104
                    if raw[0..<10].allSatisfy({ $0 == 0 }) && raw[10] == 0xFF && raw[11] == 0xFF && raw[12] == 127 {
                        return true
                    }
                }
                return false
            case let .name(name, _):
                let lower = name.lowercased()
                return lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
            @unknown default:
                return false
            }
        default:
            return false
        }
    }

    private func serveConnection(id: UUID, connection: NWConnection) async {
        defer {
            connection.cancel()
            activeConnections.removeValue(forKey: id)
            activeWebSockets.removeValue(forKey: id)
        }

        let trustForwardedHeaders = Self.isLoopbackEndpoint(connection.endpoint)
        var buffer = Data()
        var currentRequestStartedAt: Date?

        while true {
            var shouldBreakToReceive = false
            while !shouldBreakToReceive {
                switch HTTPRequestParser.parseIncremental(from: buffer) {
                case let .parsed(req, consumedBytes):
                    buffer = Data(buffer.dropFirst(consumedBytes))
                    currentRequestStartedAt = buffer.isEmpty ? nil : Date()
                    if HTTPRequestParser.isWebSocketUpgradeRequest(req) {
                        let framePartsDiag = req.queryItems["socketFrameParts"] ?? req.queryItems["frameParts"] ?? "-"
                        ConnectDiagLog.info("WS upgrade request: \(req.path) frameParts=\(framePartsDiag) proto=\(req.queryItems["orchestrationProtocol"] ?? "-")")
                        await handleWebSocketUpgrade(
                            id: id,
                            req: req,
                            initialBuffer: buffer,
                            trustForwardedHeaders: trustForwardedHeaders,
                            connection: connection
                        )
                        return
                    }
                    if req.method == "GET" && req.path == "/api/share/stream" {
                        await handleGuestShareSSE(req: req, connection: connection)
                        return
                    }
                    let keepAlive = HTTPRequestParser.shouldKeepAlive(req)
                    let response = await routeHTTPRequest(req, trustForwardedHeaders: trustForwardedHeaders)
                    ConnectDiagLog.info("HTTP \(req.method) \(req.path) -> \(response.status) (keepAlive=\(keepAlive))")
                    let bytes = HTTPRequestParser.serializeResponse(response, keepAlive: keepAlive)
                    let sent = await sendData(bytes, isComplete: !keepAlive, on: connection)
                    if !keepAlive || !sent {
                        return
                    }

                case let .invalid(status, reason):
                    ConnectDiagLog.error("Rejecting malformed HTTP request (\(status) \(reason))")
                    let errPayload = ConnectHTTPResponsePayload(
                        status: status,
                        headers: ["Content-Type": "application/json"],
                        body: Data("{\"code\":\"invalid_request\",\"reason\":\"\(reason)\"}".utf8)
                    )
                    _ = await sendData(HTTPRequestParser.serializeResponse(errPayload, keepAlive: false), isComplete: true, on: connection)
                    return

                case .incomplete:
                    shouldBreakToReceive = true
                }
            }

            if buffer.count > HTTPRequestParser.maxBodyBytes + HTTPRequestParser.maxHeaderBytes {
                let payload = ConnectHTTPResponsePayload(status: 413, headers: [:], body: Data())
                _ = await sendData(HTTPRequestParser.serializeResponse(payload, keepAlive: false), isComplete: true, on: connection)
                return
            }

            if let startedAt = currentRequestStartedAt {
                // Prevent Slowloris 1-byte-per-second header stalls.
                let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
                if buffer.range(of: separator) == nil,
                   Date().timeIntervalSince(startedAt) > Self.maxHTTPHeaderReadDuration {
                    ConnectDiagLog.error("Closing slow HTTP header connection after \(Self.maxHTTPHeaderReadDuration)s")
                    return
                }
            }

            let timeoutNs: UInt64 = buffer.isEmpty ? Self.idleHTTPTimeoutNs : Self.activeHTTPChunkTimeoutNs
            guard let chunk = await receiveData(from: connection, timeoutNanoseconds: timeoutNs), !chunk.isEmpty else {
                return
            }
            if currentRequestStartedAt == nil {
                currentRequestStartedAt = Date()
            }
            buffer.append(chunk)
        }
    }

    // MARK: - HTTP Routing

    func routeHTTPRequest(
        _ req: ParsedHTTPRequest,
        trustForwardedHeaders: Bool = false
    ) async -> ConnectHTTPResponsePayload {
        if req.method == "OPTIONS" {
            return ConnectHTTPResponsePayload(status: 204, headers: [:], body: Data())
        }

        let requestURL = reconstructRequestURL(req, trustForwardedHeaders: trustForwardedHeaders)
        do {
            switch (req.method, req.path) {
            case ("GET", "/share"), ("GET", "/share/"):
                return ConnectHTTPResponsePayload(
                    status: 200,
                    headers: [
                        "Content-Type": "text/html; charset=utf-8",
                        "Cache-Control": "no-store",
                        "X-Content-Type-Options": "nosniff",
                    ],
                    body: SessionShareWebPage.htmlData
                )

            case ("GET", "/api/share/session"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleSessionCheck(queryItems: req.queryItems, headers: req.headers)

            case ("POST", "/api/share/join"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleJoin(body: req.body)

            case ("GET", "/api/share/snapshot"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleSnapshot(queryItems: req.queryItems, headers: req.headers)

            case ("GET", "/api/share/history"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleHistory(queryItems: req.queryItems, headers: req.headers)

            case ("POST", "/api/share/messages"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleSubmitMessage(queryItems: req.queryItems, headers: req.headers, body: req.body)

            case ("POST", "/api/share/messages/delete"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleDeleteMessage(queryItems: req.queryItems, headers: req.headers, body: req.body)

            case ("POST", "/api/share/question-answers"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleSubmitQuestionAnswer(queryItems: req.queryItems, headers: req.headers, body: req.body)

            case ("GET", "/api/share/attachment"):
                guard let shareService = sessionShareService else {
                    return ConnectHTTPResponsePayload(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"share_unavailable\"}".utf8))
                }
                return await shareService.handleAttachment(queryItems: req.queryItems, headers: req.headers)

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
                let isHTTPS = trustForwardedHeaders && (
                    req.headers["x-forwarded-proto"]?
                        .split(separator: ",")
                        .first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased() == "https"
                )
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
                return try await rpcRouter.handleOrchestrationShell(
                    queryItems: req.queryItems,
                    headers: req.headers,
                    principal: principal
                )

            case let ("GET", path) where path.hasPrefix("/api/orchestration/threads/") && path.hasSuffix("/bounded"):
                let stripped = path.dropFirst("/api/orchestration/threads/".count).dropLast("/bounded".count)
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleThreadBoundedSnapshot(
                    threadIDRaw: String(stripped),
                    queryItems: req.queryItems,
                    headers: req.headers,
                    principal: principal
                )

            case let ("GET", path) where path.hasPrefix("/api/orchestration/threads/") && path.hasSuffix("/history"):
                let stripped = path.dropFirst("/api/orchestration/threads/".count).dropLast("/history".count)
                let principal = try await authService.authenticateHTTPRequest(headers: req.headers, method: req.method, url: requestURL)
                return try await rpcRouter.handleThreadHistory(
                    threadIDRaw: String(stripped),
                    queryItems: req.queryItems,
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

    // MARK: - Guest Share SSE Stream

    private func handleGuestShareSSE(
        req: ParsedHTTPRequest,
        connection: NWConnection
    ) async {
        guard let shareService = sessionShareService,
              let stream = await shareService.openGuestSSEStream(queryItems: req.queryItems, headers: req.headers) else {
            let err = ConnectHTTPResponsePayload(
                status: 401,
                headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
                body: Data("{\"error\":\"unauthorized\"}".utf8)
            )
            _ = await sendData(HTTPRequestParser.serializeResponse(err, keepAlive: false), isComplete: true, on: connection)
            return
        }

        let headersText =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-store, no-transform\r\n" +
            "Connection: keep-alive\r\n" +
            "X-Accel-Buffering: no\r\n\r\n"
        guard await sendData(Data(headersText.utf8), isComplete: false, on: connection) else {
            return
        }

        // Keepalive ping task + stream consumer task racing so disconnect or ping failure tears down promptly.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await frame in stream {
                    if Task.isCancelled { break }
                    let encoded = "event: \(frame.event)\ndata: \(frame.data)\n\n"
                    let ok = await Self.sendRawData(Data(encoded.utf8), isComplete: false, on: connection, timeoutSeconds: 10.0)
                    if !ok { break }
                }
            }
            group.addTask {
                let pingBytes = Data(": ping\n\n".utf8)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if Task.isCancelled { break }
                    let ok = await Self.sendRawData(pingBytes, isComplete: false, on: connection, timeoutSeconds: 5.0)
                    if !ok { break }
                }
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    // MARK: - WebSocket Upgrade & Framing Loop

    private func handleWebSocketUpgrade(
        id: UUID,
        req: ParsedHTTPRequest,
        initialBuffer: Data,
        trustForwardedHeaders: Bool,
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
            _ = await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        }

        // 2. Authenticate wsTicket + DPoP (`ath` vs `wsTicket`)
        let requestURL = reconstructRequestURL(req, trustForwardedHeaders: trustForwardedHeaders)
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
            _ = await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        } catch {
            ConnectDiagLog.error("WS upgrade error: \(error.localizedDescription)")
            let resp = ConnectHTTPResponsePayload(status: 500, headers: [:], body: Data())
            _ = await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        }

        // 3. Complete RFC 6455 Handshake
        guard let clientKey = req.headers["sec-websocket-key"], !clientKey.isEmpty else {
            let resp = ConnectHTTPResponsePayload(status: 400, headers: [:], body: Data())
            _ = await sendData(HTTPRequestParser.serializeResponse(resp, keepAlive: false), isComplete: true, on: connection)
            return
        }
        let acceptKey = WebSocketFrameCodec.computeAcceptKey(for: clientKey)
        let handshake = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
        guard await sendData(Data(handshake.utf8), isComplete: false, on: connection) else {
            return
        }

        // 4. WebSocket Frame Loop
        actor StreamRegistry {
            var tasks: [EffectRPCRequestID: Task<Void, Never>] = [:]
            func register(_ id: EffectRPCRequestID, _ task: Task<Void, Never>) {
                tasks[id]?.cancel()
                tasks[id] = task
            }
            func remove(_ id: EffectRPCRequestID) {
                tasks.removeValue(forKey: id)
            }
            func cancel(_ id: EffectRPCRequestID) {
                tasks.removeValue(forKey: id)?.cancel()
            }
            func cancelAll() {
                for task in tasks.values { task.cancel() }
                tasks.removeAll()
            }
        }

        actor UnaryDispatchLimiter {
            private let maxConcurrent: Int
            private let maxQueued: Int
            private var running = 0
            private var waiters: [CheckedContinuation<Bool, Never>] = []

            init(maxConcurrent: Int, maxQueued: Int) {
                self.maxConcurrent = max(1, maxConcurrent)
                self.maxQueued = max(1, maxQueued)
            }

            func acquire() async -> Bool {
                if Task.isCancelled { return false }
                if running < maxConcurrent {
                    running += 1
                    return true
                }
                if waiters.count >= maxQueued {
                    return false
                }
                return await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }

            func release() {
                while !waiters.isEmpty {
                    let next = waiters.removeFirst()
                    next.resume(returning: true)
                    return
                }
                running = max(0, running - 1)
            }

            func cancelAllWaiters() {
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume(returning: false)
                }
            }
        }

        actor WebSocketWriter {
            private let connection: NWConnection
            private let framePartsEnabled: Bool
            private let onSendFailure: @Sendable () -> Void
            private var tailTask: Task<Bool, Never>?
            private var hasFailed = false

            init(
                connection: NWConnection,
                framePartsEnabled: Bool,
                onSendFailure: @escaping @Sendable () -> Void
            ) {
                self.connection = connection
                self.framePartsEnabled = framePartsEnabled
                self.onSendFailure = onSendFailure
            }

            func failed() -> Bool {
                hasFailed
            }

            @discardableResult
            func sendFrame(opcode: WebSocketOpcode, payload: Data, isComplete: Bool = false) async -> Bool {
                if hasFailed { return false }
                let encoded = WebSocketFrameCodec.encode(opcode: opcode, payload: payload)
                // Control `.pong` frames are valid between data frames and must not starve behind multi-part snapshots.
                if opcode == .pong && !isComplete {
                    let ok = await ConnectHTTPServer.sendRawData(encoded, isComplete: false, on: connection)
                    if !ok {
                        hasFailed = true
                        connection.cancel()
                        onSendFailure()
                    }
                    return ok
                }
                let previous = tailTask
                let task = Task<Bool, Never> {
                    if let previous, await previous.value == false {
                        return false
                    }
                    let ok = await ConnectHTTPServer.sendRawData(encoded, isComplete: isComplete, on: connection)
                    if !ok {
                        connection.cancel()
                        onSendFailure()
                    }
                    return ok
                }
                tailTask = task
                let ok = await task.value
                if !ok { hasFailed = true }
                return ok
            }

            @discardableResult
            func sendText(_ text: String) async -> Bool {
                if hasFailed { return false }
                let parts = framePartsEnabled
                    ? WebSocketFrameCodec.splitSocketFrame(text)
                    : [text]
                let previous = tailTask
                let task = Task<Bool, Never> {
                    if let previous, await previous.value == false {
                        return false
                    }
                    for part in parts {
                        let encoded = WebSocketFrameCodec.encode(opcode: .text, payload: Data(part.utf8))
                        let ok = await ConnectHTTPServer.sendRawData(encoded, isComplete: false, on: connection)
                        if !ok {
                            connection.cancel()
                            onSendFailure()
                            return false
                        }
                    }
                    return true
                }
                tailTask = task
                let ok = await task.value
                if !ok { hasFailed = true }
                return ok
            }
        }

        let framePartsParam = req.queryItems["socketFrameParts"] ?? req.queryItems["frameParts"]
        let framePartsLower = framePartsParam?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let framePartsEnabled = framePartsLower != nil
            && framePartsLower != "0"
            && framePartsLower != "false"
            && framePartsLower != "no"
        let connectionID = id.uuidString.lowercased()
        let registry = StreamRegistry()
        let unaryLimiter = UnaryDispatchLimiter(
            maxConcurrent: Self.maxConcurrentUnaryRPCsPerConnection,
            maxQueued: Self.maxQueuedUnaryRPCsPerConnection
        )
        let cancelAll: @Sendable () async -> Void = {
            await unaryLimiter.cancelAllWaiters()
            await registry.cancelAll()
        }
        let writer = WebSocketWriter(connection: connection, framePartsEnabled: framePartsEnabled) {
            Task { await cancelAll() }
        }

        activeWebSockets[id] = ActiveWebSocketSession(
            connection: connection,
            sessionId: principal.sessionId,
            proofKeyThumbprint: principal.proofKeyThumbprint,
            cancelAllTasks: cancelAll
        )

        let heartbeatTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                let sent = await writer.sendText("{\"_tag\":\"Pong\"}")
                if !sent { break }
            }
        }
        defer {
            heartbeatTask.cancel()
            activeWebSockets.removeValue(forKey: id)
            Task { await cancelAll() }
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
            _ = await writer.sendText(jsonText)
        }

        func closeWithProtocolError(code: UInt16) async {
            var codeBE = code.bigEndian
            _ = await writer.sendFrame(opcode: .close, payload: Data(bytes: &codeBE, count: 2), isComplete: true)
            await cancelAll()
        }

        while true {
            if frameBuffer.count > Self.maxWSFrameBufferBytes {
                ConnectDiagLog.error("WS frame buffer exceeded hard limit (\(Self.maxWSFrameBufferBytes) bytes); closing connection.")
                await closeWithProtocolError(code: 1009)
                return
            }

            var decodedFrames: [WebSocketFrame] = []
            do {
                while let frame = try WebSocketFrameCodec.decodeNextFrame(from: &frameBuffer, requireMasked: true) {
                    decodedFrames.append(frame)
                }
            } catch let codecError as WebSocketCodecError {
                ConnectDiagLog.error("WS illegal frame (\(codecError)); closing connection.")
                let code: UInt16 = (codecError == .payloadTooLarge) ? 1009 : 1002
                await closeWithProtocolError(code: code)
                return
            } catch {
                await closeWithProtocolError(code: 1002)
                return
            }

            for frame in decodedFrames {
                switch frame.opcode {
                case .ping:
                    if !(await writer.sendFrame(opcode: .pong, payload: frame.payload)) {
                        await cancelAll()
                        return
                    }
                case .pong:
                    break
                case .close:
                    _ = await writer.sendFrame(opcode: .close, payload: frame.payload, isComplete: true)
                    await cancelAll()
                    return
                case .text, .binary:
                    if fragmentOpcode != nil {
                        ConnectDiagLog.error("WS interleaved data frame while fragmented message is in progress.")
                        await closeWithProtocolError(code: 1002)
                        return
                    }
                    if frame.fin {
                        let ok = await handleCompletedWebSocketPayload(
                            frame.payload,
                            opcode: frame.opcode,
                            pendingFrameParts: &pendingFrameParts,
                            principal: principal,
                            viewerId: connectionID,
                            send: sendRPC,
                            register: { reqID, task in await registry.register(reqID, task) },
                            remove: { reqID in await registry.remove(reqID) },
                            cancel: { reqID in await registry.cancel(reqID) },
                            acquireUnarySlot: { await unaryLimiter.acquire() },
                            releaseUnarySlot: { await unaryLimiter.release() }
                        )
                        if !ok {
                            await closeWithProtocolError(code: 1009)
                            return
                        }
                    } else {
                        fragmentOpcode = frame.opcode
                        fragmentData = frame.payload
                    }
                case .continuation:
                    guard let activeOpcode = fragmentOpcode else {
                        ConnectDiagLog.error("WS unexpected continuation frame without initiating frame.")
                        await closeWithProtocolError(code: 1002)
                        return
                    }
                    guard fragmentData.count + frame.payload.count <= WebSocketFrameCodec.maxPayloadBytes else {
                        fragmentOpcode = nil
                        fragmentData = Data()
                        await closeWithProtocolError(code: 1009)
                        return
                    }
                    fragmentData.append(frame.payload)
                    if frame.fin {
                        let complete = fragmentData
                        fragmentOpcode = nil
                        fragmentData = Data()
                        let ok = await handleCompletedWebSocketPayload(
                            complete,
                            opcode: activeOpcode,
                            pendingFrameParts: &pendingFrameParts,
                            principal: principal,
                            viewerId: connectionID,
                            send: sendRPC,
                            register: { reqID, task in await registry.register(reqID, task) },
                            remove: { reqID in await registry.remove(reqID) },
                            cancel: { reqID in await registry.cancel(reqID) },
                            acquireUnarySlot: { await unaryLimiter.acquire() },
                            releaseUnarySlot: { await unaryLimiter.release() }
                        )
                        if !ok {
                            await closeWithProtocolError(code: 1009)
                            return
                        }
                    }
                }
            }

            if await writer.failed() {
                await cancelAll()
                return
            }

            guard let chunk = await receiveData(from: connection), !chunk.isEmpty else {
                await cancelAll()
                return
            }
            if frameBuffer.count + chunk.count > Self.maxWSFrameBufferBytes {
                ConnectDiagLog.error("WS incoming chunk would exceed frameBuffer limit; closing connection.")
                await closeWithProtocolError(code: 1009)
                return
            }
            frameBuffer.append(chunk)
        }
    }

    /// Returns `false` when the connection must be closed due to frame-part size overflow.
    private func handleCompletedWebSocketPayload(
        _ payload: Data,
        opcode: WebSocketOpcode,
        pendingFrameParts: inout String,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        register: @escaping @Sendable (EffectRPCRequestID, Task<Void, Never>) async -> Void,
        remove: @escaping @Sendable (EffectRPCRequestID) async -> Void,
        cancel: @escaping @Sendable (EffectRPCRequestID) async -> Void,
        acquireUnarySlot: @escaping @Sendable () async -> Bool,
        releaseUnarySlot: @escaping @Sendable () async -> Void
    ) async -> Bool {
        if opcode == .text, let text = String(data: payload, encoding: .utf8) {
            if text.hasPrefix(WebSocketFrameCodec.framePartPrefix) {
                let piece = String(text.dropFirst(WebSocketFrameCodec.framePartPrefix.count))
                if pendingFrameParts.utf8.count + piece.utf8.count > WebSocketFrameCodec.maxPayloadBytes {
                    pendingFrameParts = ""
                    await send(.defect(defect: .object(["message": .string("WebSocket frame parts exceeded max payload size")])))
                    return false
                }
                pendingFrameParts.append(piece)
                return true
            }
            if !pendingFrameParts.isEmpty {
                if pendingFrameParts.utf8.count + text.utf8.count > WebSocketFrameCodec.maxPayloadBytes {
                    pendingFrameParts = ""
                    await send(.defect(defect: .object(["message": .string("WebSocket frame parts exceeded max payload size")])))
                    return false
                }
                let completeText = pendingFrameParts + text
                pendingFrameParts = ""
                await processRPCFramePayload(
                    Data(completeText.utf8),
                    principal: principal,
                    viewerId: viewerId,
                    send: send,
                    register: register,
                    remove: remove,
                    cancel: cancel,
                    acquireUnarySlot: acquireUnarySlot,
                    releaseUnarySlot: releaseUnarySlot
                )
                return true
            }
        }
        await processRPCFramePayload(
            payload,
            principal: principal,
            viewerId: viewerId,
            send: send,
            register: register,
            remove: remove,
            cancel: cancel,
            acquireUnarySlot: acquireUnarySlot,
            releaseUnarySlot: releaseUnarySlot
        )
        return true
    }

    private func processRPCFramePayload(
        _ payload: Data,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        register: @escaping @Sendable (EffectRPCRequestID, Task<Void, Never>) async -> Void,
        remove: @escaping @Sendable (EffectRPCRequestID) async -> Void,
        cancel: @escaping @Sendable (EffectRPCRequestID) async -> Void,
        acquireUnarySlot: @escaping @Sendable () async -> Bool,
        releaseUnarySlot: @escaping @Sendable () async -> Void
    ) async {
        guard let messages = try? EffectRPCCodec.decodeMessages(from: payload) else {
            let preview = String(data: payload.prefix(300), encoding: .utf8) ?? "<binary:\(payload.count)B>"
            ConnectDiagLog.error("Invalid Effect RPC frame JSON: \(preview)")
            await send(.defect(defect: .object(["message": .string("Invalid Effect RPC frame JSON")])))
            return
        }
        for message in messages {
            switch message {
            case .ping:
                // Reply directly without queuing on `rpcRouter` actor so heartbeat stays responsive under snapshot load.
                await send(.pong)
            case .interrupt, .ack, .eof, .pong, .chunk, .exit, .defect:
                await rpcRouter.handleRPCMessage(
                    message,
                    principal: principal,
                    send: send,
                    registerStreamTask: register,
                    cancelStreamTask: cancel,
                    viewerId: viewerId
                )
            case let .request(id, tag, reqPayload, _, _, _, _, _, _):
                let keys = reqPayload.objectValue.map { $0.keys.sorted().joined(separator: ",") } ?? "-"
                ConnectDiagLog.info("WS RPC Request id=\(id) tag=\(tag) payloadKeys=[\(keys)]")
                if EffectRPCRouter.isStreamingRPCTag(tag) {
                    await rpcRouter.handleRPCMessage(
                        message,
                        principal: principal,
                        send: send,
                        registerStreamTask: register,
                        cancelStreamTask: cancel,
                        viewerId: viewerId
                    )
                } else {
                    // Dispatch unary RPCs with bounded concurrency so slow git/filesystem calls never block `.ping` or `.interrupt`.
                    let router = self.rpcRouter
                    let task = Task {
                        let acquired = await acquireUnarySlot()
                        guard acquired else {
                            if !Task.isCancelled {
                                let errJSON = ConnectAuthError.internalError(reason: "too_many_concurrent_requests").rpcErrorJSON()
                                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                            }
                            await remove(id)
                            return
                        }
                        defer {
                            Task {
                                await releaseUnarySlot()
                                await remove(id)
                            }
                        }
                        guard !Task.isCancelled else { return }
                        await router.handleRPCMessage(
                            message,
                            principal: principal,
                            send: send,
                            registerStreamTask: register,
                            cancelStreamTask: cancel,
                            viewerId: viewerId
                        )
                    }
                    await register(id, task)
                }
            }
        }
    }

    private func reconstructRequestURL(_ req: ParsedHTTPRequest, trustForwardedHeaders: Bool) -> String {
        HTTPRequestParser.reconstructRequestURL(req, fallbackPort: boundPort, trustForwardedHeaders: trustForwardedHeaders)
    }

    // MARK: - NWConnection Async Helpers

    private func receiveData(from connection: NWConnection, timeoutNanoseconds: UInt64? = nil) async -> Data? {
        await withCheckedContinuation { continuation in
            let box = ConnectResumeBox()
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

    @discardableResult
    private func sendData(_ data: Data, isComplete closeAfterSend: Bool = false, on connection: NWConnection) async -> Bool {
        await Self.sendRawData(data, isComplete: closeAfterSend, on: connection)
    }

    @discardableResult
    private nonisolated static func sendRawData(
        _ data: Data,
        isComplete closeAfterSend: Bool,
        on connection: NWConnection,
        timeoutSeconds: TimeInterval = 5.0
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = ConnectResumeBox()
            if timeoutSeconds > 0 {
                let ns = Int(min(timeoutSeconds * 1_000_000_000, Double(Int.max)))
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(ns)) {
                    guard box.claim() else { return }
                    connection.cancel()
                    continuation.resume(returning: false)
                }
            }
            // Always pass `isComplete: true` so each TCP write closes its own NWConnection message boundary;
            // passing `isComplete: false` on `.defaultMessage` followed by `.finalMessage` stalls NWConnection forever.
            connection.send(
                content: data,
                contentContext: closeAfterSend ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    guard box.claim() else { return }
                    if error != nil {
                        connection.cancel()
                        continuation.resume(returning: false)
                    } else {
                        continuation.resume(returning: true)
                    }
                }
            )
        }
    }
}
