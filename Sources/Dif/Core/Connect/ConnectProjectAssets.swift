import AppKit
import CryptoKit
import Foundation

/// Resolved project favicon or custom icon payload ready to be served via `/api/assets/*`.
struct ResolvedProjectFavicon: Equatable, Sendable {
    var data: Data
    var mimeType: String
    var sourcePath: String
    var fileName: String
    var fileRevision: String
}

/// Signed claims embedded inside `/api/assets/<token>/<filename>` URLs.
struct ConnectAssetClaims: Codable, Equatable, Sendable {
    var v: Int
    var kind: String
    var cwd: String
    var path: String?
    var exp: Int64
}

/// Issues and verifies HMAC-SHA256 signed URL tokens for `/api/assets/*` requests.
struct ConnectAssetSigner: Sendable {
    private let keyData: Data

    init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.keyData = key.withUnsafeBytes { Data($0) }
    }

    func issueToken(for claims: ConnectAssetClaims) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(claims)
        let payloadB64 = ConnectBase64URL.encode(payloadData)
        let key = SymmetricKey(data: keyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payloadB64.utf8), using: key)
        let sigB64 = ConnectBase64URL.encode(Data(mac))
        return "\(payloadB64).\(sigB64)"
    }

    func verifyToken(
        _ token: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> ConnectAssetClaims? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let payloadB64 = String(parts[0])
        let sigB64 = String(parts[1])
        guard !payloadB64.isEmpty,
              !sigB64.isEmpty,
              let payloadData = ConnectBase64URL.decode(payloadB64),
              let sigData = ConnectBase64URL.decode(sigB64) else {
            return nil
        }
        let key = SymmetricKey(data: keyData)
        guard HMAC<SHA256>.isValidAuthenticationCode(
            sigData,
            authenticating: Data(payloadB64.utf8),
            using: key
        ) else {
            return nil
        }
        guard let claims = try? JSONDecoder().decode(ConnectAssetClaims.self, from: payloadData),
              claims.v == 1,
              claims.exp > nowMs else {
            return nil
        }
        return claims
    }
}

/// Resolves project favicons and custom icons following `t3code`'s `ProjectFaviconResolver` rules.
enum ConnectProjectFaviconResolver {
    static let fallbackMarker = "project-favicon-missing"
    static let tokenBucketMs: Int64 = 30 * 60 * 1000

    static let allowedExtensions: Set<String> = [
        "avif", "gif", "icns", "ico", "jpeg", "jpg", "png", "svg", "webp",
    ]

    private static let wellKnownCandidates: [String] = [
        "favicon.svg",
        "favicon.ico",
        "favicon.png",
        "public/favicon.svg",
        "public/favicon.ico",
        "public/favicon.png",
        "app/favicon.ico",
        "app/favicon.png",
        "app/icon.svg",
        "app/icon.png",
        "app/icon.ico",
        "src/favicon.ico",
        "src/favicon.svg",
        "src/app/favicon.ico",
        "src/app/icon.svg",
        "src/app/icon.png",
        "assets/icon.svg",
        "assets/icon.png",
        "assets/logo.svg",
        "assets/logo.png",
        ".idea/icon.svg",
        "Resources/AppIcon.icns",
        "AppIcon.icns",
        "web/favicon.png",
    ]

    private static let iconSourceFiles: [String] = [
        "index.html",
        "public/index.html",
        "app/routes/__root.tsx",
        "src/routes/__root.tsx",
        "app/root.tsx",
        "src/root.tsx",
        "src/index.html",
    ]

    private static let htmlLinkRegex = try! NSRegularExpression(pattern: #"<link\b[^<>]*>"#, options: [.caseInsensitive])
    private static let htmlAttrRegex = try! NSRegularExpression(
        pattern: #"([^\t\n\f\r "'<>/=]+)(?:[\t\n\f\r ]*=[\t\n\f\r ]*(?:"([^"]*)"|'([^']*)'|([^\t\n\f\r >]+)))?"#
    )

    static func canonicalPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    static func resolve(
        workspaceRoot: String,
        customIconData: Data? = nil,
        preferredFaviconPath: String? = nil
    ) -> ResolvedProjectFavicon? {
        if let customIconData, !customIconData.isEmpty {
            let revision = sha256Hex(customIconData)
            let sourcePath = ".diffcode-custom-icon-\(revision.prefix(12)).png"
            let fileName = "v1-\(revision)-project-icon.png"
            return ResolvedProjectFavicon(
                data: customIconData,
                mimeType: "image/png",
                sourcePath: sourcePath,
                fileName: fileName,
                fileRevision: revision
            )
        }

        let trimmedRoot = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoot.isEmpty else { return nil }
        let rootURL = URL(fileURLWithPath: trimmedRoot, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }

        if let preferred = preferredFaviconPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           !preferred.hasPrefix(".diffcode-custom-icon-"),
           let match = existingFavicon(in: rootURL, relativePath: preferred) {
            return makeResolvedFavicon(fileURL: match.url, relativePath: match.relativePath)
        }

        if let t3IconPath = loadT3ProjectIconPath(in: rootURL),
           let match = existingFavicon(in: rootURL, relativePath: t3IconPath) {
            return makeResolvedFavicon(fileURL: match.url, relativePath: match.relativePath)
        }

        for candidate in wellKnownCandidates {
            if let match = existingFavicon(in: rootURL, relativePath: candidate) {
                return makeResolvedFavicon(fileURL: match.url, relativePath: match.relativePath)
            }
        }

        for sourceFile in iconSourceFiles {
            if let match = findIconFromSource(in: rootURL, sourceRelativePath: sourceFile) {
                return makeResolvedFavicon(fileURL: match.url, relativePath: match.relativePath)
            }
        }

        return nil
    }

    /// Computes bucketed expiration timestamp in milliseconds so URLs stay stable across short bursts.
    static func bucketedExpiryMs(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int64 {
        ((nowMs / tokenBucketMs) + 2) * tokenBucketMs
    }

    private static func existingFavicon(
        in rootURL: URL,
        relativePath: String
    ) -> (url: URL, relativePath: String)? {
        let cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty, !cleaned.contains("\0") else { return nil }

        let candidateURL = rootURL.appendingPathComponent(cleaned).standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard candidateURL.path.hasPrefix(rootPath) else { return nil }

        let ext = candidateURL.pathExtension.lowercased()
        guard allowedExtensions.contains(ext) else { return nil }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        let rel = String(candidateURL.path.dropFirst(rootPath.count))
        return (candidateURL, rel)
    }

    private static func loadT3ProjectIconPath(in rootURL: URL) -> String? {
        let projectFile = rootURL.appendingPathComponent(".t3/project.json")
        guard let data = try? Data(contentsOf: projectFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let iconPath = obj["iconPath"] as? String else {
            return nil
        }
        let trimmed = iconPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func findIconFromSource(
        in rootURL: URL,
        sourceRelativePath: String
    ) -> (url: URL, relativePath: String)? {
        let sourceURL = rootURL.appendingPathComponent(sourceRelativePath).standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard sourceURL.path.hasPrefix(rootPath) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              let handle = try? FileHandle(forReadingFrom: sourceURL) else {
            return nil
        }
        defer { try? handle.close() }
        let chunk = handle.readData(ofLength: 128 * 1024)
        guard let text = String(data: chunk, encoding: .utf8), !text.isEmpty else { return nil }

        let nsText = text as NSString
        let matches = htmlLinkRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches {
            let tag = nsText.substring(with: match.range)
            let attrs = parseHTMLAttributes(tag: String(tag.dropFirst("<link".count)))
            let relTokens = (attrs["rel"] ?? "")
                .lowercased()
                .components(separatedBy: CharacterSet.whitespacesAndNewlines)
                .filter { !$0.isEmpty }
            guard relTokens.contains("icon"), let rawHref = attrs["href"] else { continue }
            let href = rawHref.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
            let trimmedHref = href.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHref.isEmpty,
                  !trimmedHref.contains("://"),
                  !trimmedHref.hasPrefix("//"),
                  !trimmedHref.hasPrefix("data:"),
                  !trimmedHref.hasPrefix("{") else {
                continue
            }
            let decoded = (trimmedHref.removingPercentEncoding ?? trimmedHref)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            for candidate in ["public/\(decoded)", decoded] {
                if let found = existingFavicon(in: rootURL, relativePath: candidate) {
                    return found
                }
            }
        }
        return nil
    }

    private static func parseHTMLAttributes(tag: String) -> [String: String] {
        var result: [String: String] = [:]
        let nsTag = tag as NSString
        for match in htmlAttrRegex.matches(in: tag, range: NSRange(location: 0, length: nsTag.length)) {
            let name = nsTag.substring(with: match.range(at: 1)).lowercased()
            if result[name] != nil { continue }
            for group in 2...4 {
                let range = match.range(at: group)
                if range.location != NSNotFound {
                    result[name] = nsTag.substring(with: range)
                    break
                }
            }
        }
        return result
    }

    private static func makeResolvedFavicon(fileURL: URL, relativePath: String) -> ResolvedProjectFavicon? {
        guard let rawData = try? Data(contentsOf: fileURL), !rawData.isEmpty else { return nil }
        let ext = fileURL.pathExtension.lowercased()

        let servedData: Data
        let mimeType: String
        let servedBaseName: String

        if ext == "icns", let pngData = convertICNSToPNG(rawData) {
            servedData = pngData
            mimeType = "image/png"
            let stem = fileURL.deletingPathExtension().lastPathComponent
            servedBaseName = sanitizeFileName("\(stem).png")
        } else {
            servedData = rawData
            mimeType = Self.mimeType(forExtension: ext)
            servedBaseName = sanitizeFileName(fileURL.lastPathComponent)
        }

        let revision = sha256Hex(servedData)
        return ResolvedProjectFavicon(
            data: servedData,
            mimeType: mimeType,
            sourcePath: relativePath,
            fileName: "v1-\(revision)-\(servedBaseName)",
            fileRevision: revision
        )
    }

    private static func convertICNSToPNG(_ data: Data) -> Data? {
        guard let image = NSImage(data: data),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(using: .png, properties: [:])
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext {
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "avif": return "image/avif"
        case "icns": return "image/icns"
        default: return "application/octet-stream"
        }
    }

    private static func sanitizeFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? "icon.png" : cleaned
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
