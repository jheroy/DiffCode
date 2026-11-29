import AppKit
import CryptoKit
import Foundation
import ImageIO
import os

/// Resolved project favicon or custom icon payload ready to be served via `/api/assets/*`.
struct ResolvedProjectFavicon: Equatable, Sendable {
    var data: Data
    var mimeType: String
    var sourcePath: String
    var fileName: String
    var fileRevision: String
}

/// Signed claims embedded inside `/api/assets/<token>/<filename>` and `/api/attachments/upload/<token>` URLs.
struct ConnectAssetClaims: Codable, Equatable, Sendable {
    var v: Int
    var kind: String
    var cwd: String
    var path: String?
    var exp: Int64
    var attachmentId: String?
    var fileName: String?
    var mimeType: String?
    var sizeBytes: Int?
    var attachmentType: String?
    var download: Bool?

    init(
        v: Int,
        kind: String,
        cwd: String = "",
        path: String? = nil,
        exp: Int64,
        attachmentId: String? = nil,
        fileName: String? = nil,
        mimeType: String? = nil,
        sizeBytes: Int? = nil,
        attachmentType: String? = nil,
        download: Bool? = nil
    ) {
        self.v = v
        self.kind = kind
        self.cwd = cwd
        self.path = path
        self.exp = exp
        self.attachmentId = attachmentId
        self.fileName = fileName
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.attachmentType = attachmentType
        self.download = download
    }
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

// MARK: - Connect Chat Attachment Storage & Resolution

enum ConnectAttachmentStoreError: Error, Equatable, Sendable {
    case invalidAttachmentID
    case sizeMismatch(actual: Int, expected: Int)
    case conflict
    case invalidDataURL
    case writeFailed
}

/// Persists and resolves uploaded `t3code` mobile/web chat attachments in DiffCode's attachment directory.
enum ConnectAttachmentStore {
    static let pendingPrefix = "pending-"
    static let maxImageBytes = 10 * 1024 * 1024
    static let maxFileBytes = 50 * 1024 * 1024
    static let uploadTTLMs: Int64 = 10 * 60 * 1000
    static let supportedImageMimeTypes: Set<String> = [
        "image/gif",
        "image/jpeg",
        "image/png",
        "image/webp",
    ]
    private static let registeredPaths = OSAllocatedUnfairLock<[String: URL]>(initialState: [:])
    private static let claimedAttachmentIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static func isPendingAttachmentID(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(pendingPrefix)
    }

    static func markClaimed(attachmentID: String) {
        let normalized = attachmentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidAttachmentID(normalized) else { return }
        claimedAttachmentIDs.withLock { _ = $0.insert(normalized) }
    }

    static func registerPath(_ path: String?, forAttachmentID attachmentId: String) {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              isValidAttachmentID(attachmentId),
              FileManager.default.fileExists(atPath: path) else {
            return
        }
        let url = URL(fileURLWithPath: path)
        registeredPaths.withLock { $0[attachmentId.lowercased()] = url }
    }

    static func storageDirectory() -> URL {
        AgentAttachmentImageStore.defaultStorageDirectory()
    }

    static func isValidAttachmentID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128 else { return false }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isValid = (v >= 48 && v <= 57) // 0-9
                || (v >= 65 && v <= 90) // A-Z
                || (v >= 97 && v <= 122) // a-z
                || v == 95 // _
                || v == 45 // -
            if !isValid {
                return false
            }
        }
        return true
    }

    static func normalizedImageMimeType(_ raw: String) -> String? {
        let base = raw.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if base == "image/jpg" { return "image/jpeg" }
        return supportedImageMimeTypes.contains(base) ? base : nil
    }

    static func fileExtension(forMimeType mimeType: String?, fileName: String, type: String) -> String {
        let lowerMime = mimeType?
            .split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch lowerMime {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/svg+xml": return "svg"
        case "application/pdf": return "pdf"
        case "text/plain": return "txt"
        case "text/markdown": return "md"
        case "application/json": return "json"
        default:
            let rawExt = (fileName as NSString).pathExtension.lowercased()
            let cleanExt = String(rawExt.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
            if !cleanExt.isEmpty && cleanExt.count <= 12 {
                return cleanExt
            }
            return type == "image" ? "png" : "bin"
        }
    }

    static func mimeType(forFileExtension ext: String) -> String {
        switch ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "pdf": return "application/pdf"
        case "txt", "log": return "text/plain; charset=utf-8"
        case "md": return "text/markdown; charset=utf-8"
        case "json": return "application/json"
        case "csv": return "text/csv; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    static func persistUploadedBytes(
        _ data: Data,
        attachmentId: String,
        attachmentType: String,
        fileName: String,
        mimeType: String,
        expectedSizeBytes: Int?,
        directory: URL = storageDirectory()
    ) throws -> URL {
        guard isValidAttachmentID(attachmentId) else {
            throw ConnectAttachmentStoreError.invalidAttachmentID
        }
        if let expectedSizeBytes, data.count != expectedSizeBytes {
            throw ConnectAttachmentStoreError.sizeMismatch(actual: data.count, expected: expectedSizeBytes)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        if let existing = resolveExistingAttachmentURL(attachmentId: attachmentId, directory: directory),
           let existingData = try? Data(contentsOf: existing) {
            if existingData == data {
                return existing
            }
            throw ConnectAttachmentStoreError.conflict
        }

        let ext = fileExtension(forMimeType: mimeType, fileName: fileName, type: attachmentType)
        let targetURL = directory.appendingPathComponent("\(attachmentId).\(ext)")
        do {
            try data.write(to: targetURL, options: .atomic)
        } catch {
            throw ConnectAttachmentStoreError.writeFailed
        }
        return targetURL
    }

    static func persistInlineDataURL(
        _ dataUrl: String,
        attachmentId: String,
        fileName: String,
        declaredMimeType: String?,
        directory: URL = storageDirectory()
    ) throws -> (url: URL, byteSize: Int, mimeType: String) {
        guard dataUrl.hasPrefix("data:"),
              let commaIdx = dataUrl.firstIndex(of: ",") else {
            throw ConnectAttachmentStoreError.invalidDataURL
        }
        let header = String(dataUrl[dataUrl.index(dataUrl.startIndex, offsetBy: 5)..<commaIdx])
        let payloadPart = String(dataUrl[dataUrl.index(after: commaIdx)...])
        let headerSegments = header.split(separator: ";").map(String.init)
        guard headerSegments.contains(where: { $0.lowercased() == "base64" }),
              let decoded = Data(base64Encoded: payloadPart, options: [.ignoreUnknownCharacters]),
              !decoded.isEmpty else {
            throw ConnectAttachmentStoreError.invalidDataURL
        }
        let headerMime = headerSegments.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMime: String = {
            if let declared = declaredMimeType?.trimmingCharacters(in: .whitespacesAndNewlines), !declared.isEmpty {
                return declared
            }
            if let headerMime, !headerMime.isEmpty {
                return headerMime
            }
            return "image/png"
        }()
        let url = try persistUploadedBytes(
            decoded,
            attachmentId: attachmentId,
            attachmentType: "image",
            fileName: fileName,
            mimeType: resolvedMime,
            expectedSizeBytes: nil,
            directory: directory
        )
        return (url, decoded.count, resolvedMime)
    }

    static func resolveExistingAttachmentURL(
        attachmentId: String,
        directory: URL = storageDirectory()
    ) -> URL? {
        guard isValidAttachmentID(attachmentId) else { return nil }
        let fm = FileManager.default
        if let registered = registeredPaths.withLock({ $0[attachmentId.lowercased()] }),
           fm.fileExists(atPath: registered.path) {
            return registered
        }
        let direct = directory.appendingPathComponent(attachmentId)
        if fm.fileExists(atPath: direct.path) {
            return direct
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let prefix = "\(attachmentId)."
        return entries.first { url in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix) else { return false }
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return vals?.isRegularFile == true
        }
    }

    /// Claims a pending or existing uploaded attachment into a durable, thread-owned UUID file so
    /// subsequent `attachments.delete` cleanup for the pending upload never removes committed data.
    static func claimAttachment(
        rawID: String,
        directory: URL = storageDirectory()
    ) -> (attachmentUUID: UUID, fileURL: URL)? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let sourceURL = resolveExistingAttachmentURL(attachmentId: trimmed, directory: directory) else {
            return nil
        }

        if isPendingAttachmentID(trimmed) {
            let claimedUUID = UUID()
            let claimedID = claimedUUID.uuidString.lowercased()
            let ext = sourceURL.pathExtension
            let claimedFileName = ext.isEmpty ? claimedID : "\(claimedID).\(ext)"
            let claimedURL = directory.appendingPathComponent(claimedFileName)
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                if fm.fileExists(atPath: claimedURL.path) {
                    try fm.removeItem(at: claimedURL)
                }
                try fm.copyItem(at: sourceURL, to: claimedURL)
                registerPath(claimedURL.path, forAttachmentID: claimedID)
                markClaimed(attachmentID: claimedID)
                return (claimedUUID, claimedURL)
            } catch {
                // Fall back to protecting the source ID so the turn still retains its bytes.
                let fallbackUUID = UUID()
                let fallbackID = fallbackUUID.uuidString.lowercased()
                registerPath(sourceURL.path, forAttachmentID: fallbackID)
                markClaimed(attachmentID: trimmed)
                markClaimed(attachmentID: fallbackID)
                return (fallbackUUID, sourceURL)
            }
        }

        let attachmentUUID = UUID(uuidString: trimmed) ?? UUID()
        let claimedID = attachmentUUID.uuidString.lowercased()
        registerPath(sourceURL.path, forAttachmentID: claimedID)
        markClaimed(attachmentID: trimmed)
        markClaimed(attachmentID: claimedID)
        return (attachmentUUID, sourceURL)
    }

    /// Deletes an unclaimed pending upload while ignoring claimed or non-pending attachment IDs.
    static func deletePendingAttachment(attachmentId: String, directory: URL = storageDirectory()) {
        let normalized = attachmentId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isPendingAttachmentID(normalized),
              !claimedAttachmentIDs.withLock({ $0.contains(normalized) }) else {
            return
        }
        deleteAttachment(attachmentId: normalized, directory: directory)
    }

    static func deleteAttachment(attachmentId: String, directory: URL = storageDirectory()) {
        let normalized = attachmentId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        registeredPaths.withLock { _ = $0.removeValue(forKey: normalized) }
        guard let url = resolveExistingAttachmentURL(attachmentId: attachmentId, directory: directory) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func imageDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sanitizeDownloadFileName(_ raw: String, fallbackExtension: String = "bin") -> String {
        let base = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "attachment.\(fallbackExtension)"
        }
        return cleaned
    }
}
