import Foundation

/// Shared Application Support directory resolver with automatic XCTest temp isolation.
enum DiffCodeStoragePaths {
    static var appSupportDirectoryURL: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport.appendingPathComponent("DiffCode", isDirectory: true)
    }

    static func item(_ component: String, isDirectory: Bool) -> URL {
        appSupportDirectoryURL.appendingPathComponent(component, isDirectory: isDirectory)
    }
}

/// Thread-safe reusable JSON encoder/decoder wrappers avoiding per-call allocation across services.
final class LockedJSONEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private let encoder: JSONEncoder

    init(
        iso8601Dates: Bool = false,
        outputFormatting: JSONEncoder.OutputFormatting = []
    ) {
        let enc = JSONEncoder()
        if iso8601Dates {
            enc.dateEncodingStrategy = .iso8601
        }
        enc.outputFormatting = outputFormatting
        self.encoder = enc
    }

    func encode<T: Encodable>(_ value: T) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        return try encoder.encode(value)
    }
}

final class LockedJSONDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private let decoder: JSONDecoder

    init(iso8601Dates: Bool = false) {
        let dec = JSONDecoder()
        if iso8601Dates {
            dec.dateDecodingStrategy = .iso8601
        }
        self.decoder = dec
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try decoder.decode(type, from: data)
    }
}

enum SharedJSONCodecs {
    static let sortedEncoder = LockedJSONEncoder(iso8601Dates: false, outputFormatting: [.sortedKeys])
    static let iso8601SortedEncoder = LockedJSONEncoder(iso8601Dates: true, outputFormatting: [.sortedKeys])
    static let iso8601PrettySortedEncoder = LockedJSONEncoder(iso8601Dates: true, outputFormatting: [.prettyPrinted, .sortedKeys])
    static let iso8601PrettyNoSlashEncoder = LockedJSONEncoder(
        iso8601Dates: true,
        outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )

    static let defaultDecoder = LockedJSONDecoder(iso8601Dates: false)
    static let iso8601Decoder = LockedJSONDecoder(iso8601Dates: true)

    static func makeEncoder(
        iso8601Dates: Bool = true,
        outputFormatting: JSONEncoder.OutputFormatting = [.sortedKeys]
    ) -> JSONEncoder {
        let encoder = JSONEncoder()
        if iso8601Dates {
            encoder.dateEncodingStrategy = .iso8601
        }
        encoder.outputFormatting = outputFormatting
        return encoder
    }

    static func makeDecoder(iso8601Dates: Bool = true) -> JSONDecoder {
        let decoder = JSONDecoder()
        if iso8601Dates {
            decoder.dateDecodingStrategy = .iso8601
        }
        return decoder
    }
}

/// Shared URL-safe Base64 inline token codec used by `ImageReferenceCodec` and `SessionReferenceCodec`.
enum InlineTokenCodec {
    static func encode<T: Encodable>(
        _ value: T,
        prefix: String,
        suffix: String,
        iso8601Dates: Bool
    ) -> String? {
        let encoder = iso8601Dates ? SharedJSONCodecs.iso8601SortedEncoder : SharedJSONCodecs.sortedEncoder
        guard let data = try? encoder.encode(value) else { return nil }
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(prefix)\(b64)\(suffix)"
    }

    static func decodeToken<T: Decodable>(
        _ token: String,
        as type: T.Type,
        prefix: String,
        suffix: String,
        iso8601Dates: Bool
    ) -> T? {
        guard token.hasPrefix(prefix), token.hasSuffix(suffix) else { return nil }
        let payloadStart = token.index(token.startIndex, offsetBy: prefix.count)
        let payloadEnd = token.index(token.endIndex, offsetBy: -suffix.count)
        guard payloadStart < payloadEnd else { return nil }
        return decodePayload(String(token[payloadStart..<payloadEnd]), as: type, iso8601Dates: iso8601Dates)
    }

    static func decodePayload<T: Decodable>(
        _ payload: String,
        as type: T.Type,
        iso8601Dates: Bool
    ) -> T? {
        var b64 = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder != 0 {
            b64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        let decoder = iso8601Dates ? SharedJSONCodecs.iso8601Decoder : SharedJSONCodecs.defaultDecoder
        return try? decoder.decode(type, from: data)
    }

    static func parseSegments<Value: Decodable, Segment>(
        from text: String,
        as type: Value.Type,
        prefix: String,
        suffix: String,
        iso8601Dates: Bool,
        makeText: (String) -> Segment,
        makeValue: (Value) -> Segment
    ) -> [Segment] {
        guard text.contains(prefix) else {
            return text.isEmpty ? [] : [makeText(text)]
        }
        var segments: [Segment] = []
        var cursor = text.startIndex

        while cursor < text.endIndex {
            guard let startRange = text.range(of: prefix, range: cursor..<text.endIndex) else {
                let tail = String(text[cursor...])
                if !tail.isEmpty { segments.append(makeText(tail)) }
                break
            }
            if startRange.lowerBound > cursor {
                segments.append(makeText(String(text[cursor..<startRange.lowerBound])))
            }
            guard let endRange = text.range(of: suffix, range: startRange.upperBound..<text.endIndex) else {
                segments.append(makeText(String(text[startRange.lowerBound...])))
                break
            }
            let payload = String(text[startRange.upperBound..<endRange.lowerBound])
            if let value = decodePayload(payload, as: type, iso8601Dates: iso8601Dates) {
                segments.append(makeValue(value))
            } else {
                segments.append(makeText(String(text[startRange.lowerBound..<endRange.upperBound])))
            }
            cursor = endRange.upperBound
        }
        return segments
    }
}
