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

    private static let maxFaviconFileBytes = 2 * 1024 * 1024
    private static let maxDiskCacheEntries = 128
    private static let maxCustomIconCacheEntries = 32
    private static let negativeCacheTTL: TimeInterval = 10.0

    private struct DiskCacheKey: Hashable, Sendable {
        var canonicalRoot: String
        var preferredPath: String
    }

    private struct DiskCacheEntry: Sendable {
        var resolved: ResolvedProjectFavicon?
        var sourceFilePath: String?
        var sourceMtime: Date?
        var sourceSize: UInt64?
        var rootDirMtime: Date?
        var t3ProjectFileMtime: Date?
        var checkedAt: Date
        var lastAccessAt: Date
    }

    private struct CustomIconCacheEntry: Sendable {
        var data: Data
        var resolved: ResolvedProjectFavicon
        var lastAccessAt: Date
    }

    private struct FaviconCacheState: Sendable {
        var diskEntries: [DiskCacheKey: DiskCacheEntry] = [:]
        var customEntries: [CustomIconCacheEntry] = []
        var hits: Int = 0
        var misses: Int = 0
    }

    private static let cacheState = OSAllocatedUnfairLock<FaviconCacheState>(initialState: FaviconCacheState())

    static func cacheStats() -> (hits: Int, misses: Int) {
        cacheState.withLock { ($0.hits, $0.misses) }
    }

    static func clearCache() {
        cacheState.withLock {
            $0.diskEntries.removeAll()
            $0.customEntries.removeAll()
            $0.hits = 0
            $0.misses = 0
        }
    }

    static func canonicalPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private static func fileStamp(atPath path: String) -> (mtime: Date?, size: UInt64?)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let mtime = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        return (mtime, size)
    }

    static func resolve(
        workspaceRoot: String,
        customIconData: Data? = nil,
        preferredFaviconPath: String? = nil
    ) -> ResolvedProjectFavicon? {
        let now = Date()
        if let customIconData, !customIconData.isEmpty {
            if let cached = cacheState.withLock({ state -> ResolvedProjectFavicon? in
                if let idx = state.customEntries.firstIndex(where: { $0.data.count == customIconData.count && $0.data == customIconData }) {
                    state.customEntries[idx].lastAccessAt = now
                    state.hits += 1
                    return state.customEntries[idx].resolved
                }
                return nil
            }) {
                return cached
            }
            let revision = ConnectAttachmentStore.sha256Hex(for: customIconData)
            let sourcePath = ".diffcode-custom-icon-\(revision.prefix(12)).png"
            let fileName = "v1-\(revision)-project-icon.png"
            let resolved = ResolvedProjectFavicon(
                data: customIconData,
                mimeType: "image/png",
                sourcePath: sourcePath,
                fileName: fileName,
                fileRevision: revision
            )
            cacheState.withLock { state in
                state.misses += 1
                state.customEntries.append(CustomIconCacheEntry(data: customIconData, resolved: resolved, lastAccessAt: now))
                if state.customEntries.count > maxCustomIconCacheEntries {
                    state.customEntries.sort { $0.lastAccessAt > $1.lastAccessAt }
                    state.customEntries.removeLast(state.customEntries.count - maxCustomIconCacheEntries)
                }
            }
            return resolved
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

        let normalizedPreferred = preferredFaviconPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cacheKey = DiskCacheKey(canonicalRoot: rootURL.path, preferredPath: normalizedPreferred)
        let t3ProjectPath = rootURL.appendingPathComponent(".t3/project.json").path
        let currentT3Mtime = fileStamp(atPath: t3ProjectPath)?.mtime

        let cachedEntry = cacheState.withLock { $0.diskEntries[cacheKey] }
        if let entry = cachedEntry {
            var isValid = false
            if let sourceFilePath = entry.sourceFilePath, entry.resolved != nil {
                if entry.t3ProjectFileMtime == currentT3Mtime,
                   let stamp = fileStamp(atPath: sourceFilePath),
                   stamp.mtime == entry.sourceMtime,
                   stamp.size == entry.sourceSize {
                    isValid = true
                }
            } else {
                let currentRootMtime = fileStamp(atPath: rootURL.path)?.mtime
                if entry.t3ProjectFileMtime == currentT3Mtime,
                   entry.rootDirMtime == currentRootMtime,
                   now.timeIntervalSince(entry.checkedAt) < negativeCacheTTL {
                    isValid = true
                }
            }
            if isValid {
                cacheState.withLock { state in
                    state.hits += 1
                    state.diskEntries[cacheKey]?.lastAccessAt = now
                }
                return entry.resolved
            }
        }

        var matchedMatch: (url: URL, relativePath: String)?
        if !normalizedPreferred.isEmpty,
           !normalizedPreferred.hasPrefix(".diffcode-custom-icon-"),
           let match = existingFavicon(in: rootURL, relativePath: normalizedPreferred) {
            matchedMatch = match
        } else if let t3IconPath = loadT3ProjectIconPath(in: rootURL),
                  let match = existingFavicon(in: rootURL, relativePath: t3IconPath) {
            matchedMatch = match
        } else {
            for candidate in wellKnownCandidates {
                if let match = existingFavicon(in: rootURL, relativePath: candidate) {
                    matchedMatch = match
                    break
                }
            }
            if matchedMatch == nil {
                for sourceFile in iconSourceFiles {
                    if let match = findIconFromSource(in: rootURL, sourceRelativePath: sourceFile) {
                        matchedMatch = match
                        break
                    }
                }
            }
        }

        let resolved: ResolvedProjectFavicon?
        let sourceFilePath: String?
        let sourceStamp: (mtime: Date?, size: UInt64?)?
        if let match = matchedMatch {
            resolved = makeResolvedFavicon(fileURL: match.url, relativePath: match.relativePath)
            sourceFilePath = match.url.path
            sourceStamp = fileStamp(atPath: match.url.path)
        } else {
            resolved = nil
            sourceFilePath = nil
            sourceStamp = nil
        }

        let rootStamp = fileStamp(atPath: rootURL.path)
        let newEntry = DiskCacheEntry(
            resolved: resolved,
            sourceFilePath: sourceFilePath,
            sourceMtime: sourceStamp?.mtime,
            sourceSize: sourceStamp?.size,
            rootDirMtime: rootStamp?.mtime,
            t3ProjectFileMtime: currentT3Mtime,
            checkedAt: now,
            lastAccessAt: now
        )
        cacheState.withLock { state in
            state.misses += 1
            state.diskEntries[cacheKey] = newEntry
            if state.diskEntries.count > maxDiskCacheEntries {
                let overflow = state.diskEntries.count - maxDiskCacheEntries
                let oldest = state.diskEntries
                    .sorted { $0.value.lastAccessAt < $1.value.lastAccessAt }
                    .prefix(overflow)
                    .map(\.key)
                for key in oldest {
                    state.diskEntries.removeValue(forKey: key)
                }
            }
        }
        return resolved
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
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size <= 0 || size > Int64(maxFaviconFileBytes) {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let rawData = try? handle.read(upToCount: maxFaviconFileBytes + 1),
              !rawData.isEmpty,
              rawData.count <= maxFaviconFileBytes else {
            return nil
        }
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

        let revision = ConnectAttachmentStore.sha256Hex(for: servedData)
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
}

// MARK: - Connect Chat Attachment Storage & Resolution

enum ConnectAttachmentStoreError: Error, Equatable, Sendable {
    case invalidAttachmentID
    case sizeMismatch(actual: Int, expected: Int)
    case payloadTooLarge(maxBytes: Int)
    case unsupportedMimeType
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
    static let orphanPendingMaxAgeSeconds: TimeInterval = 3600
    static let supportedImageMimeTypes: Set<String> = [
        "image/gif",
        "image/jpeg",
        "image/png",
        "image/webp",
    ]
    private static let maxRegisteredPaths = 1024
    private static let maxClaimedIDs = 2048
    private static let maxSHA256CacheEntries = 512
    private static let pendingCleanupInterval: TimeInterval = 15 * 60

    private struct CachedFileDigest: Sendable {
        var sha256: String
        var size: UInt64
        var mtime: Date?
        var lastAccessAt: Date
    }

    private struct StoreState: Sendable {
        var registeredPaths: [String: URL] = [:]
        var registeredOrder: [String] = []
        var claimedIDs: Set<String> = []
        var claimedOrder: [String] = []
        var sha256ByPath: [String: CachedFileDigest] = [:]
        var lastPendingCleanupAt: Date = .distantPast
    }

    private static let storeState = OSAllocatedUnfairLock<StoreState>(initialState: StoreState())

    static func isPendingAttachmentID(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(pendingPrefix)
    }

    static func markClaimed(attachmentID: String) {
        let normalized = attachmentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidAttachmentID(normalized) else { return }
        storeState.withLock { state in
            if state.claimedIDs.insert(normalized).inserted {
                state.claimedOrder.append(normalized)
                if state.claimedOrder.count > maxClaimedIDs {
                    let drop = state.claimedOrder.count - maxClaimedIDs
                    for old in state.claimedOrder.prefix(drop) {
                        state.claimedIDs.remove(old)
                    }
                    state.claimedOrder.removeFirst(drop)
                }
            }
        }
    }

    static func registerPath(_ path: String?, forAttachmentID attachmentId: String) {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              isValidAttachmentID(attachmentId),
              FileManager.default.fileExists(atPath: path) else {
            return
        }
        let url = URL(fileURLWithPath: path)
        let key = attachmentId.lowercased()
        storeState.withLock { state in
            let isNew = state.registeredPaths[key] == nil
            state.registeredPaths[key] = url
            if isNew {
                state.registeredOrder.append(key)
                if state.registeredOrder.count > maxRegisteredPaths {
                    let drop = state.registeredOrder.count - maxRegisteredPaths
                    for old in state.registeredOrder.prefix(drop) {
                        state.registeredPaths.removeValue(forKey: old)
                    }
                    state.registeredOrder.removeFirst(drop)
                }
            }
        }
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
        let maxAllowed = (attachmentType == "image") ? maxImageBytes : maxFileBytes
        guard data.count <= maxAllowed else {
            throw ConnectAttachmentStoreError.payloadTooLarge(maxBytes: maxAllowed)
        }
        let effectiveMime: String
        if attachmentType == "image" {
            guard let normalized = normalizedImageMimeType(mimeType) else {
                throw ConnectAttachmentStoreError.unsupportedMimeType
            }
            effectiveMime = normalized
        } else {
            effectiveMime = mimeType
        }
        if let expectedSizeBytes, data.count != expectedSizeBytes {
            throw ConnectAttachmentStoreError.sizeMismatch(actual: data.count, expected: expectedSizeBytes)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        schedulePeriodicPendingCleanupIfNeeded(in: directory)

        let incomingDigest = sha256Hex(for: data)
        if let existing = resolveExistingAttachmentURL(attachmentId: attachmentId, directory: directory) {
            if let existingAttrs = try? fm.attributesOfItem(atPath: existing.path),
               let existingSize = (existingAttrs[.size] as? NSNumber)?.intValue,
               existingSize == data.count,
               cachedSHA256Hex(for: existing) == incomingDigest {
                return existing
            }
            throw ConnectAttachmentStoreError.conflict
        }

        let ext = fileExtension(forMimeType: effectiveMime, fileName: fileName, type: attachmentType)
        let targetURL = directory.appendingPathComponent("\(attachmentId).\(ext)")
        do {
            try data.write(to: targetURL, options: .atomic)
        } catch {
            throw ConnectAttachmentStoreError.writeFailed
        }
        cacheSHA256(incomingDigest, for: targetURL)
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
        let payloadStart = dataUrl.index(after: commaIdx)
        let payloadByteCount = dataUrl.utf8.distance(from: payloadStart, to: dataUrl.endIndex)
        let maxEncodedBytes = ((maxImageBytes * 4) / 3) + 4096
        guard payloadByteCount > 0, payloadByteCount <= maxEncodedBytes else {
            throw ConnectAttachmentStoreError.payloadTooLarge(maxBytes: maxImageBytes)
        }
        let headerSegments = header.split(separator: ";").map(String.init)
        guard headerSegments.contains(where: { $0.lowercased() == "base64" }) else {
            throw ConnectAttachmentStoreError.invalidDataURL
        }

        let headerMime = headerSegments.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawMime: String = {
            if let declared = declaredMimeType?.trimmingCharacters(in: .whitespacesAndNewlines), !declared.isEmpty {
                return declared
            }
            if let headerMime, !headerMime.isEmpty {
                return headerMime
            }
            return "image/png"
        }()
        // Enforce strict safe raster image MIME allowlist (blocks text/html, image/svg+xml, etc. same-origin XSS).
        guard let safeImageMime = normalizedImageMimeType(rawMime) else {
            throw ConnectAttachmentStoreError.unsupportedMimeType
        }

        let payloadPart = String(dataUrl[payloadStart...])
        guard let decoded = Data(base64Encoded: payloadPart, options: [.ignoreUnknownCharacters]),
              !decoded.isEmpty else {
            throw ConnectAttachmentStoreError.invalidDataURL
        }
        guard decoded.count <= maxImageBytes else {
            throw ConnectAttachmentStoreError.payloadTooLarge(maxBytes: maxImageBytes)
        }

        let url = try persistUploadedBytes(
            decoded,
            attachmentId: attachmentId,
            attachmentType: "image",
            fileName: fileName,
            mimeType: safeImageMime,
            expectedSizeBytes: nil,
            directory: directory
        )
        return (url, decoded.count, safeImageMime)
    }

    static func resolveExistingAttachmentURL(
        attachmentId: String,
        directory: URL = storageDirectory()
    ) -> URL? {
        guard isValidAttachmentID(attachmentId) else { return nil }
        let fm = FileManager.default
        if let registered = storeState.withLock({ $0.registeredPaths[attachmentId.lowercased()] }),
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

    /// Claims a pending or existing uploaded attachment into a durable, thread-owned UUID file using a zero-copy
    /// hard link (falling back to copy only across filesystems) so subsequent `attachments.delete` cleanup for the
    /// pending upload never removes committed data or duplicates disk blocks.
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
                do {
                    try fm.linkItem(at: sourceURL, to: claimedURL)
                } catch {
                    try fm.copyItem(at: sourceURL, to: claimedURL)
                }
                propagateCachedSHA256(from: sourceURL, to: claimedURL)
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

    /// Removes a temporary `pending-*` source file and its in-memory index entries after the
    /// owning command commits the claimed UUID attachment.
    static func removeClaimedPendingSource(rawID: String, directory: URL = storageDirectory()) {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPendingAttachmentID(trimmed) else { return }
        let normalized = trimmed.lowercased()
        guard !storeState.withLock({ $0.claimedIDs.contains(normalized) }) else {
            return
        }
        let sourceURL = resolveExistingAttachmentURL(attachmentId: trimmed, directory: directory)
        storeState.withLock { state in
            state.registeredPaths.removeValue(forKey: normalized)
            if let sourceURL {
                state.sha256ByPath.removeValue(forKey: sourceURL.path)
            }
        }
        if let sourceURL {
            try? FileManager.default.removeItem(at: sourceURL)
        }
    }

    /// Deletes an unclaimed pending upload while ignoring claimed or non-pending attachment IDs.
    static func deletePendingAttachment(attachmentId: String, directory: URL = storageDirectory()) {
        let normalized = attachmentId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isPendingAttachmentID(normalized),
              !storeState.withLock({ $0.claimedIDs.contains(normalized) }) else {
            return
        }
        deleteAttachment(attachmentId: normalized, directory: directory)
    }

    static func deleteAttachment(attachmentId: String, directory: URL = storageDirectory()) {
        let normalized = attachmentId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let url = resolveExistingAttachmentURL(attachmentId: attachmentId, directory: directory)
        storeState.withLock { state in
            state.registeredPaths.removeValue(forKey: normalized)
            if let url {
                state.sha256ByPath.removeValue(forKey: url.path)
            }
        }
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes orphaned unclaimed `pending-*` files older than `maxAge` seconds.
    @discardableResult
    static func cleanupExpiredPendingAttachments(
        in directory: URL = storageDirectory(),
        maxAge: TimeInterval = orphanPendingMaxAgeSeconds,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let claimedSnapshot = storeState.withLock { $0.claimedIDs }
        var removedCount = 0
        for url in entries {
            let name = url.lastPathComponent
            let lowerName = name.lowercased()
            guard lowerName.hasPrefix(pendingPrefix) else { continue }
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if claimedSnapshot.contains(stem) || claimedSnapshot.contains(lowerName) {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let mtime = values.contentModificationDate,
                  now.timeIntervalSince(mtime) >= maxAge else {
                continue
            }
            if (try? fm.removeItem(at: url)) != nil {
                removedCount += 1
                storeState.withLock { state in
                    state.registeredPaths.removeValue(forKey: stem)
                    state.sha256ByPath.removeValue(forKey: url.path)
                }
            }
        }
        return removedCount
    }

    static func schedulePeriodicPendingCleanupIfNeeded(in directory: URL = storageDirectory()) {
        let now = Date()
        let shouldRun = storeState.withLock { state -> Bool in
            guard now.timeIntervalSince(state.lastPendingCleanupAt) >= pendingCleanupInterval else {
                return false
            }
            state.lastPendingCleanupAt = now
            return true
        }
        guard shouldRun else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = cleanupExpiredPendingAttachments(in: directory, now: now)
        }
    }

    /// Returns cached SHA-256 hex digest for `url` validated by `(size, mtime)`, computing via 64KB streaming on miss.
    static func cachedSHA256Hex(for url: URL) -> String? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return nil
        }
        let mtime = attrs[.modificationDate] as? Date
        let now = Date()
        if let hit = storeState.withLock({ state -> String? in
            guard var cached = state.sha256ByPath[url.path],
                  cached.size == size,
                  cached.mtime == mtime else {
                return nil
            }
            cached.lastAccessAt = now
            state.sha256ByPath[url.path] = cached
            return cached.sha256
        }) {
            return hit
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        storeCachedDigest(digestHex, path: url.path, size: size, mtime: mtime, now: now)
        return digestHex
    }

    private static func cacheSHA256(_ digest: String, for url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return
        }
        storeCachedDigest(digest, path: url.path, size: size, mtime: attrs[.modificationDate] as? Date, now: Date())
    }

    private static func propagateCachedSHA256(from sourceURL: URL, to destURL: URL) {
        let existing = storeState.withLock { $0.sha256ByPath[sourceURL.path]?.sha256 }
        if let existing {
            cacheSHA256(existing, for: destURL)
        }
    }

    private static func storeCachedDigest(_ digest: String, path: String, size: UInt64, mtime: Date?, now: Date) {
        storeState.withLock { state in
            state.sha256ByPath[path] = CachedFileDigest(sha256: digest, size: size, mtime: mtime, lastAccessAt: now)
            if state.sha256ByPath.count > maxSHA256CacheEntries {
                let overflow = state.sha256ByPath.count - maxSHA256CacheEntries
                let oldest = state.sha256ByPath
                    .sorted { $0.value.lastAccessAt < $1.value.lastAccessAt }
                    .prefix(overflow)
                    .map(\.key)
                for key in oldest {
                    state.sha256ByPath.removeValue(forKey: key)
                }
            }
        }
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
