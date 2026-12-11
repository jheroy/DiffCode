import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Lightbox Target

/// Active image gallery target displayed inside the full-window lightbox overlay.
struct AgentImageLightboxTarget: Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var attachments: [ChatAttachment]
    var initialIndex: Int

    var clampedInitialIndex: Int {
        guard !attachments.isEmpty else { return 0 }
        return min(max(0, initialIndex), attachments.count - 1)
    }
}

// MARK: - Clipboard & Durable Attachment Image Store

/// Handles macOS pasteboard / drag-and-drop image extraction, lossless normalization,
/// and durable local persistence so pasted images display inline and survive restarts.
enum AgentAttachmentImageStore {
    static let userMessagePayloadPasteboardType = NSPasteboard.PasteboardType(
        "com.nanshanbei.DiffCode.user-message-payload.v1"
    )

    struct CopiedUserMessagePayload: Codable, Equatable, Sendable {
        var version: Int = 1
        var text: String
        var attachments: [ChatAttachment]
    }

    static func decodeUserMessagePayload(from pasteboard: NSPasteboard) -> CopiedUserMessagePayload? {
        guard let data = pasteboard.data(forType: userMessagePayloadPasteboardType), !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(CopiedUserMessagePayload.self, from: data)
    }

    enum ClipboardPasteOutcome: Sendable, Equatable {
        /// Clipboard was purely image(s)/media; attach and suppress default text paste.
        case attachOnly([ChatAttachment])
        /// Clipboard contained both HTML image(s) and prose text; attach images and still paste text.
        case attachAlongWithText([ChatAttachment])
        /// Normal text paste (no image attachment should be created).
        case none

        var attachments: [ChatAttachment] {
            switch self {
            case .attachOnly(let items), .attachAlongWithText(let items):
                return items
            case .none:
                return []
            }
        }

        var shouldConsumePaste: Bool {
            if case .attachOnly = self { return true }
            return false
        }
    }

    enum RawImageDisposition: Sendable, Equatable {
        case attachOnly
        case attachWithText
        case skip
    }

    static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif",
    ]

    /// Keep normalized clipboard images comfortably below provider base64/upload caps (~4.5 MB).
    static let maxNormalizedByteCount = 4_500_000
    static let maxNormalizedPixelDimension = 2560

    static func isImageFileExtension(_ ext: String) -> Bool {
        supportedImageExtensions.contains(ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased())
    }

    static func isImageAttachmentURL(_ url: URL) -> Bool {
        url.isFileURL && isImageFileExtension(url.pathExtension)
    }

    static func mimeType(forExtension ext: String) -> String {
        switch ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        default: return "image/png"
        }
    }

    static func defaultStorageDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        let isTestEnv = env["XCTestConfigurationFilePath"] != nil || env["DIF_TEST_MODE"] != nil
        let base: URL
        if isTestEnv {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            base = appSupport.appendingPathComponent("DiffCode", isDirectory: true)
        }
        let dir = base.appendingPathComponent("agent-attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Determines whether raw image data on a pasteboard is an intentional image copy vs.
    /// incidental preview bytes attached by Finder/Keynote/spreadsheet apps.
    static func shouldAttachRawPasteboardImage(
        plainText: String?,
        html: String?,
        hasRichText: Bool,
        hasTabularText: Bool,
        hasURL: Bool
    ) -> RawImageDisposition {
        let trimmedText = (plainText ?? "")
            .replacingOccurrences(of: "\u{fffc}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if hasTabularText && !trimmedText.isEmpty {
            return .skip
        }

        let htmlTrimmed = html?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedText.isEmpty {
            return .attachOnly
        }
        if isHTMLImageOnly(htmlTrimmed) {
            return .attachOnly
        }
        if hasURL && isSingleWebOrFileURL(trimmedText) {
            return .attachOnly
        }
        if !hasRichText, htmlContainsImage(htmlTrimmed) {
            return .attachWithText
        }
        return .skip
    }

    private static func isHTMLImageOnly(_ html: String) -> Bool {
        guard htmlContainsImage(html) else { return false }
        let withoutComments = html.replacingOccurrences(of: "<!--.*?-->", with: "", options: .regularExpression)
        let withoutTags = withoutComments.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let decoded = withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty
    }

    private static func htmlContainsImage(_ html: String) -> Bool {
        html.range(of: "<img\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isSingleWebOrFileURL(_ text: String) -> Bool {
        guard !text.contains("\n"), !text.contains("\r"), !text.contains(" ") else { return false }
        let lower = text.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("data:image/")
    }

    /// Non-mutating check used during drag-hover so we never write files to disk before an actual drop.
    static func canExtractAttachments(from pasteboard: NSPasteboard) -> Bool {
        if let payload = decodeUserMessagePayload(from: pasteboard), !payload.attachments.isEmpty {
            return true
        }
        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !fileURLs.isEmpty {
            let fm = FileManager.default
            return fileURLs.contains { url in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
            }
        }

        let types = Set(pasteboard.types ?? [])
        let hasImageData = types.contains(.png)
            || types.contains(.tiff)
            || types.contains(NSPasteboard.PasteboardType("public.jpeg"))
            || types.contains(NSPasteboard.PasteboardType("public.webp"))
            || types.contains(NSPasteboard.PasteboardType("com.compuserve.gif"))
            || types.contains(NSPasteboard.PasteboardType("public.heic"))
            || pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
        guard hasImageData else { return false }

        return shouldAttachRawPasteboardImage(
            plainText: pasteboard.string(forType: .string),
            html: pasteboard.string(forType: .html),
            hasRichText: types.contains(.rtf) || types.contains(.rtfd),
            hasTabularText: types.contains(.tabularText)
                || types.contains(NSPasteboard.PasteboardType("public.utf8-tab-separated-values-text")),
            hasURL: pasteboard.data(forType: .URL) != nil
                || pasteboard.data(forType: NSPasteboard.PasteboardType("public.url")) != nil
        ) != .skip
    }

    /// Lightweight Sendable snapshot captured synchronously on the main thread from an `NSPasteboard`
    /// so heavy image scaling, re-encoding, SHA-256 hashing, and disk I/O can run off the main thread.
    struct PasteboardExtractionSnapshot: Sendable {
        enum RawPayloadKind: Sendable {
            case gif
            case webp
            case png
            case jpeg
            case heic
            case tiff
        }

        let userMessagePayload: CopiedUserMessagePayload?
        let pasteboardString: String?
        let fileURLs: [URL]
        let rawImageDisposition: RawImageDisposition
        let rawImageData: Data?
        let rawImageKind: RawPayloadKind?
    }

    /// Reads only lightweight bytes/metadata from `NSPasteboard` without performing image decoding, scaling, or disk I/O.
    static func capturePasteboardSnapshot(from pasteboard: NSPasteboard) -> PasteboardExtractionSnapshot? {
        if let payload = decodeUserMessagePayload(from: pasteboard) {
            return PasteboardExtractionSnapshot(
                userMessagePayload: payload,
                pasteboardString: pasteboard.string(forType: .string),
                fileURLs: [],
                rawImageDisposition: .skip,
                rawImageData: nil,
                rawImageKind: nil
            )
        }

        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !fileURLs.isEmpty {
            return PasteboardExtractionSnapshot(
                userMessagePayload: nil,
                pasteboardString: nil,
                fileURLs: fileURLs,
                rawImageDisposition: .skip,
                rawImageData: nil,
                rawImageKind: nil
            )
        }

        let types = Set(pasteboard.types ?? [])
        let pngType = NSPasteboard.PasteboardType.png
        let tiffType = NSPasteboard.PasteboardType.tiff
        let jpegType = NSPasteboard.PasteboardType("public.jpeg")
        let webpType = NSPasteboard.PasteboardType("public.webp")
        let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")
        let heicType = NSPasteboard.PasteboardType("public.heic")

        let hasImageData = types.contains(pngType)
            || types.contains(tiffType)
            || types.contains(jpegType)
            || types.contains(webpType)
            || types.contains(gifType)
            || types.contains(heicType)
            || pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
        guard hasImageData else { return nil }

        let disposition = shouldAttachRawPasteboardImage(
            plainText: pasteboard.string(forType: .string),
            html: pasteboard.string(forType: .html),
            hasRichText: types.contains(.rtf) || types.contains(.rtfd),
            hasTabularText: types.contains(.tabularText)
                || types.contains(NSPasteboard.PasteboardType("public.utf8-tab-separated-values-text")),
            hasURL: pasteboard.data(forType: .URL) != nil
                || pasteboard.data(forType: NSPasteboard.PasteboardType("public.url")) != nil
        )
        guard disposition != .skip else { return nil }

        let rawPair: (Data, PasteboardExtractionSnapshot.RawPayloadKind)? = {
            if let data = pasteboard.data(forType: gifType), !data.isEmpty, data.count <= 8_000_000 {
                return (data, .gif)
            }
            if let data = pasteboard.data(forType: webpType), !data.isEmpty, data.count <= maxNormalizedByteCount {
                return (data, .webp)
            }
            if let data = pasteboard.data(forType: pngType), !data.isEmpty {
                return (data, .png)
            }
            if let data = pasteboard.data(forType: jpegType), !data.isEmpty {
                return (data, .jpeg)
            }
            if let data = pasteboard.data(forType: heicType), !data.isEmpty {
                return (data, .heic)
            }
            if let data = pasteboard.data(forType: tiffType), !data.isEmpty {
                return (data, .tiff)
            }
            if let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation {
                return (tiff, .tiff)
            }
            return nil
        }()

        guard let (rawData, rawKind) = rawPair else { return nil }
        return PasteboardExtractionSnapshot(
            userMessagePayload: nil,
            pasteboardString: nil,
            fileURLs: [],
            rawImageDisposition: disposition,
            rawImageData: rawData,
            rawImageKind: rawKind
        )
    }

    /// Processes a previously captured pasteboard snapshot (safe to call on a background task).
    static func processPasteboardSnapshot(
        _ snapshot: PasteboardExtractionSnapshot,
        destinationDirectory: URL? = nil
    ) -> ClipboardPasteOutcome {
        let storageDir = destinationDirectory ?? defaultStorageDirectory()

        if let payload = snapshot.userMessagePayload {
            let restored = restoreCopiedAttachments(payload.attachments, storageDirectory: storageDir)
            if !restored.isEmpty {
                let hasText = !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !(snapshot.pasteboardString?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return hasText ? .attachAlongWithText(restored) : .attachOnly(restored)
            }
            if !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .none
            }
        }

        if !snapshot.fileURLs.isEmpty {
            let attachments = persistFileURLAttachments(snapshot.fileURLs, storageDirectory: storageDir)
            if !attachments.isEmpty {
                return .attachOnly(attachments)
            }
            let fm = FileManager.default
            if snapshot.fileURLs.contains(where: { fm.fileExists(atPath: $0.path) }) {
                return .none
            }
        }

        guard snapshot.rawImageDisposition != .skip,
              let data = snapshot.rawImageData,
              let kind = snapshot.rawImageKind else {
            return .none
        }

        let extractedAttachment: ChatAttachment? = {
            switch kind {
            case .gif:
                return persistRawImageBytes(data, ext: "gif", displayName: generatedImageName(ext: "gif"), storageDirectory: storageDir)
            case .webp:
                return persistRawImageBytes(data, ext: "webp", displayName: generatedImageName(ext: "webp"), storageDirectory: storageDir)
            case .png:
                return persistNormalizedImageData(data, preferredExt: "png", displayName: generatedImageName(ext: "png"), storageDirectory: storageDir)
            case .jpeg, .heic:
                return persistNormalizedImageData(data, preferredExt: "jpg", displayName: generatedImageName(ext: "jpg"), storageDirectory: storageDir)
            case .tiff:
                return persistNormalizedImageData(data, preferredExt: "png", displayName: generatedImageName(ext: "png"), storageDirectory: storageDir)
            }
        }()

        guard let extractedAttachment else { return .none }
        return snapshot.rawImageDisposition == .attachWithText
            ? .attachAlongWithText([extractedAttachment])
            : .attachOnly([extractedAttachment])
    }

    /// Reads copied DiffCode user messages, file URLs, or raw bitmap image data from an `NSPasteboard`, persisting a durable copy.
    static func extractPasteboardAttachments(
        from pasteboard: NSPasteboard,
        destinationDirectory: URL? = nil
    ) -> ClipboardPasteOutcome {
        guard let snapshot = capturePasteboardSnapshot(from: pasteboard) else {
            return .none
        }
        return processPasteboardSnapshot(snapshot, destinationDirectory: destinationDirectory)
    }

    private static func restoreCopiedAttachments(
        _ attachments: [ChatAttachment],
        storageDirectory: URL
    ) -> [ChatAttachment] {
        let fm = FileManager.default
        var restored: [ChatAttachment] = []
        for attachment in attachments {
            switch attachment.kind {
            case .image:
                guard let path = attachment.path, fm.fileExists(atPath: path) else { continue }
                let sourceURL = URL(fileURLWithPath: path)
                let rawExt = sourceURL.pathExtension.lowercased()
                let ext = rawExt.isEmpty ? "png" : rawExt
                if let data = try? Data(contentsOf: sourceURL), !data.isEmpty,
                   let persisted = persistRawImageBytes(
                       data,
                       ext: ext,
                       displayName: attachment.name,
                       storageDirectory: storageDirectory
                   ) {
                    restored.append(persisted)
                }
            case .file:
                guard let path = attachment.path, fm.fileExists(atPath: path) else { continue }
                var copy = attachment
                copy.id = UUID()
                restored.append(copy)
            case .pastedText, .repoPath:
                var copy = attachment
                copy.id = UUID()
                restored.append(copy)
            }
        }
        return restored
    }

    static func persistFileURLAttachments(
        _ urls: [URL],
        storageDirectory: URL? = nil
    ) -> [ChatAttachment] {
        let storageDir = storageDirectory ?? defaultStorageDirectory()
        let fm = FileManager.default
        var results: [ChatAttachment] = []

        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }
            if isImageAttachmentURL(url) {
                if let copied = persistExistingImageFile(at: url, storageDirectory: storageDir) {
                    results.append(copied)
                }
            } else {
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                results.append(
                    ChatAttachment(
                        kind: .file,
                        name: url.lastPathComponent,
                        path: url.path,
                        mimeType: nil,
                        byteSize: size
                    )
                )
            }
        }
        return results
    }

    static func persistExistingImageFile(
        at sourceURL: URL,
        storageDirectory: URL? = nil
    ) -> ChatAttachment? {
        let storageDir = storageDirectory ?? defaultStorageDirectory()
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDir, withIntermediateDirectories: true)

        let rawExt = sourceURL.pathExtension.lowercased()
        let ext = rawExt.isEmpty ? "png" : rawExt
        let displayName = sourceURL.lastPathComponent.isEmpty ? generatedImageName(ext: ext) : sourceURL.lastPathComponent

        if let data = try? Data(contentsOf: sourceURL), !data.isEmpty {
            if ext == "gif" && data.count <= 8_000_000 {
                return persistRawImageBytes(data, ext: "gif", displayName: displayName, storageDirectory: storageDir)
            }
            if ext == "tiff" || ext == "tif" || ext == "bmp" || data.count > maxNormalizedByteCount {
                return persistNormalizedImageData(data, preferredExt: ext == "jpg" || ext == "jpeg" ? "jpg" : "png", displayName: displayName, storageDirectory: storageDir)
            }
            return persistRawImageBytes(data, ext: ext, displayName: displayName, storageDirectory: storageDir)
        }

        let attrs = try? fm.attributesOfItem(atPath: sourceURL.path)
        let byteSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard byteSize > 0 else { return nil }
        return ChatAttachment(
            kind: .image,
            name: displayName,
            path: sourceURL.path,
            mimeType: mimeType(forExtension: ext),
            byteSize: byteSize
        )
    }

    static func persistNormalizedImageData(
        _ data: Data,
        preferredExt: String,
        displayName: String,
        storageDirectory: URL? = nil
    ) -> ChatAttachment? {
        let storageDir = storageDirectory ?? defaultStorageDirectory()
        try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)

        if preferredExt == "png" || preferredExt == "jpg" || preferredExt == "jpeg",
           data.count <= maxNormalizedByteCount,
           isValidDecodedImage(data) {
            // Preserve exact source format when already web-ready and within size budget,
            // EXCEPT raw uncompressed TIFF/HEIC callers pass `preferredExt: "png"` where data is TIFF.
            if preferredExt == "png", data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
                return persistRawImageBytes(data, ext: "png", displayName: displayName, storageDirectory: storageDir)
            }
            if (preferredExt == "jpg" || preferredExt == "jpeg"), data.starts(with: [0xFF, 0xD8, 0xFF]) {
                return persistRawImageBytes(data, ext: "jpg", displayName: displayName, storageDirectory: storageDir)
            }
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = makeScaledCGImage(from: source, maxPixelDimension: maxNormalizedPixelDimension) else {
            return nil
        }

        if preferredExt != "jpg" && preferredExt != "jpeg",
           let pngData = encodeCGImage(cgImage, utType: UTType.png, properties: nil),
           pngData.count <= maxNormalizedByteCount {
            return persistRawImageBytes(pngData, ext: "png", displayName: displayName, storageDirectory: storageDir)
        }

        if let jpegData = encodeCGImage(cgImage, utType: UTType.jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.86]) {
            let finalName = replaceExtension(of: displayName, with: "jpg")
            return persistRawImageBytes(jpegData, ext: "jpg", displayName: finalName, storageDirectory: storageDir)
        }
        return nil
    }

    private static func persistRawImageBytes(
        _ data: Data,
        ext: String,
        displayName: String,
        storageDirectory: URL
    ) -> ChatAttachment? {
        let fm = FileManager.default
        try? fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let fullDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let normalizedExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let safeExt = normalizedExt.isEmpty ? "png" : normalizedExt
        let fileName = "sha256-\(fullDigest).\(safeExt)"
        let targetURL = storageDirectory.appendingPathComponent(fileName, isDirectory: false)
        let id = UUID()

        // Content-addressed deduplication: reuse existing file on disk without rewriting duplicate bytes.
        if let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
           let existingSize = (attrs[.size] as? NSNumber)?.intValue,
           existingSize == data.count {
            return ChatAttachment(
                id: id,
                kind: .image,
                name: displayName,
                path: targetURL.path,
                mimeType: mimeType(forExtension: safeExt),
                byteSize: existingSize
            )
        }

        do {
            try data.write(to: targetURL, options: .atomic)
            return ChatAttachment(
                id: id,
                kind: .image,
                name: displayName,
                path: targetURL.path,
                mimeType: mimeType(forExtension: safeExt),
                byteSize: data.count
            )
        } catch {
            return nil
        }
    }

    /// Background-safe garbage collector removing unreferenced files older than `graceInterval`
    /// from the attachment directory while strictly preserving active thread/draft paths and recent files.
    @discardableResult
    static func cleanupOrphanedAttachments(
        in storageDirectory: URL? = nil,
        referencedPaths: Set<String>,
        graceInterval: TimeInterval = 24 * 60 * 60,
        now: Date = Date()
    ) async -> Int {
        let storageDir = storageDirectory ?? defaultStorageDirectory()
        let normalizedReferenced = Set(
            referencedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        )
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: storageDir,
                includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return 0
            }
            var removedCount = 0
            for url in urls {
                if Task.isCancelled { break }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]),
                      values.isRegularFile == true else {
                    continue
                }
                let canonicalPath = url.standardizedFileURL.path
                if normalizedReferenced.contains(canonicalPath) {
                    continue
                }
                let newestDate = max(
                    values.contentModificationDate ?? .distantPast,
                    values.creationDate ?? .distantPast
                )
                if graceInterval > 0, now.timeIntervalSince(newestDate) < graceInterval {
                    continue
                }
                if (try? fm.removeItem(at: url)) != nil {
                    removedCount += 1
                }
            }
            return removedCount
        }.value
    }

    private static func generatedImageName(ext: String) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        return String(format: "image-%02d%02d%02d.%@", h, m, s, ext)
    }

    private static func replaceExtension(of filename: String, with ext: String) -> String {
        let ns = filename as NSString
        let base = ns.deletingPathExtension
        return base.isEmpty ? "image.\(ext)" : "\(base).\(ext)"
    }

    private static func isValidDecodedImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    private static func makeScaledCGImage(from source: CGImageSource, maxPixelDimension: Int) -> CGImage? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        let maxSide = max(w, h)
        if maxSide > maxPixelDimension {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxSide),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func encodeCGImage(
        _ cgImage: CGImage,
        utType: UTType,
        properties: [CFString: Any]?
    ) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, utType.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Extracts dropped file URLs or raw image payloads from SwiftUI `.onDrop` item providers.
    @MainActor
    static func loadDroppedAttachments(
        from providers: [NSItemProvider],
        destinationDirectory: URL? = nil,
        completion: @escaping @MainActor ([ChatAttachment]) -> Void
    ) -> Bool {
        let storageDir = destinationDirectory ?? defaultStorageDirectory()
        let accepted = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !accepted.isEmpty else { return false }

        Task { @MainActor in
            enum DroppedPayload: Sendable {
                case fileURL(URL)
                case imageData(Data)
            }
            var payloads: [DroppedPayload] = []
            for provider in accepted {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await loadFileURL(from: provider) {
                    payloads.append(.fileURL(url))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier),
                          let data = await loadData(from: provider, typeIdentifier: UTType.png.identifier) {
                    payloads.append(.imageData(data))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.tiff.identifier),
                          let data = await loadData(from: provider, typeIdentifier: UTType.tiff.identifier) {
                    payloads.append(.imageData(data))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                          let data = await loadData(from: provider, typeIdentifier: UTType.image.identifier) {
                    payloads.append(.imageData(data))
                }
            }
            guard !payloads.isEmpty else { return }
            let resolved: [ChatAttachment] = await Task.detached(priority: .userInitiated) {
                var builtAll: [ChatAttachment] = []
                for payload in payloads {
                    switch payload {
                    case .fileURL(let url):
                        builtAll.append(contentsOf: persistFileURLAttachments([url], storageDirectory: storageDir))
                    case .imageData(let data):
                        if let att = persistNormalizedImageData(
                            data,
                            preferredExt: "png",
                            displayName: generatedImageName(ext: "png"),
                            storageDirectory: storageDir
                        ) {
                            builtAll.append(att)
                        }
                    }
                }
                return builtAll
            }.value
            if !resolved.isEmpty {
                completion(resolved)
            }
        }
        return true
    }

    @MainActor
    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let path = item as? String {
                    continuation.resume(returning: URL(fileURLWithPath: path))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @MainActor
    private static func loadData(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

// MARK: - Asynchronous Image Cache & Thumbnail Renderer

@MainActor
final class AgentImageThumbnailCache {
    static let shared = AgentImageThumbnailCache()
    nonisolated static let thumbCostLimitBytes = 64 * 1024 * 1024
    nonisolated static let fullCostLimitBytes = 128 * 1024 * 1024
    nonisolated static let fullMaxPixelDimension = 3840

    private let thumbCache = NSCache<NSString, NSImage>()
    private let fullCache = NSCache<NSString, NSImage>()
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    var thumbTotalCostLimit: Int { thumbCache.totalCostLimit }
    var fullTotalCostLimit: Int { fullCache.totalCostLimit }

    private init() {
        thumbCache.countLimit = 240
        thumbCache.totalCostLimit = Self.thumbCostLimitBytes
        fullCache.countLimit = 32
        fullCache.totalCostLimit = Self.fullCostLimitBytes

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = source.data
                self.fullCache.removeAllObjects()
                if flags.contains(.critical) {
                    self.thumbCache.removeAllObjects()
                }
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func cachedThumbnail(for path: String, maxPixel: Int) -> NSImage? {
        thumbCache.object(forKey: "t:\(maxPixel):\(path)" as NSString)
    }

    func cachedFullImage(for path: String) -> NSImage? {
        fullCache.object(forKey: "f:\(path)" as NSString)
    }

    func cachedOrSynchronouslyDecodedThumbnail(for path: String, maxPixel: Int) -> NSImage? {
        let key = "t:\(maxPixel):\(path)" as NSString
        if let existing = thumbCache.object(forKey: key) {
            return existing
        }
        guard let decoded = Self.decodeImageOffMainThread(atPath: path, maxPixel: maxPixel) else {
            return nil
        }
        thumbCache.setObject(decoded, forKey: key, cost: Self.estimatedBitmapBytes(for: decoded))
        return decoded
    }

    func loadThumbnail(for path: String, maxPixel: Int) async -> NSImage? {
        let key = "t:\(maxPixel):\(path)" as NSString
        if let existing = thumbCache.object(forKey: key) {
            return existing
        }
        let image: NSImage? = await Task.detached(priority: .userInitiated) {
            Self.decodeImageOffMainThread(atPath: path, maxPixel: maxPixel)
        }.value
        if let image {
            thumbCache.setObject(image, forKey: key, cost: Self.estimatedBitmapBytes(for: image))
        }
        return image
    }

    func loadFullImage(for path: String) async -> NSImage? {
        let key = "f:\(path)" as NSString
        if let existing = fullCache.object(forKey: key) {
            return existing
        }
        let image: NSImage? = await Task.detached(priority: .userInitiated) {
            Self.decodeFullImageOffMainThread(atPath: path)
        }.value
        if let image {
            fullCache.setObject(image, forKey: key, cost: Self.estimatedBitmapBytes(for: image))
        }
        return image
    }

    func clearAll() {
        thumbCache.removeAllObjects()
        fullCache.removeAllObjects()
    }

    nonisolated static func estimatedBitmapBytes(for image: NSImage) -> Int {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        let w = max(1, Int(ceil(image.size.width)))
        let h = max(1, Int(ceil(image.size.height)))
        return max(1, w * h * 4)
    }

    nonisolated static func decodeImageOffMainThread(atPath path: String, maxPixel: Int) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let targetMaxPixel: Int = {
            let requested = max(64, maxPixel)
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int,
               max(w, h) > 0 {
                return min(requested, max(w, h))
            }
            return requested
        }()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, targetMaxPixel),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        return nil
    }

    private nonisolated static func decodeFullImageOffMainThread(atPath path: String) -> NSImage? {
        decodeImageOffMainThread(atPath: path, maxPixel: fullMaxPixelDimension)
    }
}

/// Async thumbnail image loader backed by `AgentImageThumbnailCache`.
struct AgentAttachmentImageContentView: View {
    let attachment: ChatAttachment
    var maxPixel: Int = 640
    var fullResolution: Bool = false
    var contentMode: ContentMode = .fill

    @State private var loadedImage: NSImage?
    @State private var loadedKey: String?
    @State private var didFail: Bool = false

    private var pathKey: String {
        attachment.path ?? attachment.id.uuidString
    }

    private var taskKey: String {
        "\(attachment.id.uuidString):\(pathKey):\(maxPixel):\(fullResolution)"
    }

    private var activeImage: NSImage? {
        if let loadedImage, loadedKey == taskKey { return loadedImage }
        guard let path = attachment.path else { return nil }
        return fullResolution
            ? AgentImageThumbnailCache.shared.cachedFullImage(for: path)
            : AgentImageThumbnailCache.shared.cachedThumbnail(for: path, maxPixel: maxPixel)
    }

    var body: some View {
        Group {
            if let nsImage = activeImage {
                if contentMode == .fill {
                    // `.clipped()` only masks rendering; keep `.fill` hit-testing and `.onHover` within container bounds.
                    Color.clear
                        .overlay {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        }
                        .clipped()
                        .contentShape(Rectangle())
                } else {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            } else if didFail {
                VStack(spacing: 4) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.ui(size: 16, weight: .medium))
                        .foregroundStyle(Color.difText3)
                    Text(attachment.name)
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.difPanel)
            } else {
                ZStack {
                    Color.difPanel.opacity(0.65)
                    Image(systemName: "photo")
                        .font(.ui(size: 14, weight: .medium))
                        .foregroundStyle(Color.difText3)
                }
            }
        }
        .task(id: taskKey) {
            let expectedKey = taskKey
            didFail = false
            guard let path = attachment.path else {
                loadedImage = nil
                loadedKey = nil
                didFail = true
                return
            }
            if let cached = fullResolution
                ? AgentImageThumbnailCache.shared.cachedFullImage(for: path)
                : AgentImageThumbnailCache.shared.cachedThumbnail(for: path, maxPixel: maxPixel) {
                loadedImage = cached
                loadedKey = expectedKey
                return
            }
            loadedImage = nil
            loadedKey = nil
            let decoded = fullResolution
                ? await AgentImageThumbnailCache.shared.loadFullImage(for: path)
                : await AgentImageThumbnailCache.shared.loadThumbnail(for: path, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            if let decoded {
                loadedImage = decoded
                loadedKey = expectedKey
            } else {
                loadedImage = nil
                loadedKey = nil
                didFail = true
            }
        }
    }
}

// MARK: - Composer Liquid Glass Surface & Attachment Strip

/// Shared Liquid Glass surface roles for the floating composer panel and floating attachment tray.
enum ComposerLiquidGlassRole: Sendable {
    case composer
    case attachmentTray
}

private struct ComposerLiquidGlassPanelModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    let role: ComposerLiquidGlassRole
    let cornerRadius: CGFloat

    private var dark: Bool { colorScheme == .dark }

    private var tint: Color {
        switch role {
        case .composer:
            return dark
                ? Color(NSColor(hex: 0x161922, alpha: 0.44))
                : Color(NSColor(hex: 0xF8FAFE, alpha: 0.68))
        case .attachmentTray:
            return dark
                ? Color(NSColor(hex: 0x1A1E28, alpha: 0.50))
                : Color(NSColor(hex: 0xFFFFFF, alpha: 0.74))
        }
    }

    private var fallbackFill: Color {
        switch role {
        case .composer:
            return dark
                ? Color(NSColor(hex: 0x161922, alpha: 0.86))
                : Color(NSColor(hex: 0xF8FAFE, alpha: 0.92))
        case .attachmentTray:
            return dark
                ? Color(NSColor(hex: 0x1A1E28, alpha: 0.88))
                : Color(NSColor(hex: 0xFFFFFF, alpha: 0.94))
        }
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowRadius: CGFloat = role == .composer ? 14 : 11
        let shadowY: CGFloat = role == .composer ? 5 : 4
        let border = LinearGradient(
            colors: [
                Color.white.opacity(dark ? 0.22 : 0.76),
                Color.white.opacity(dark ? 0.07 : 0.24)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        let solidFill: Color = switch role {
        case .composer:
            dark ? Color(NSColor(hex: 0x25272C)) : Color(NSColor(hex: 0xF7F8FA))
        case .attachmentTray:
            Color.difElevated
        }

        if !panelLiquidGlass {
            content
                .background(shape.fill(solidFill))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 1))
                .shadow(color: Color.black.opacity(dark ? 0.24 : 0.08), radius: shadowRadius, y: shadowY)
        } else if #available(macOS 26.0, *), !isSnapshotRender {
            content
                .clipShape(shape)
                .glassEffect(.regular.tint(tint), in: shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.9))
                .glassExteriorShadow(
                    in: shape,
                    color: Color.black.opacity(dark ? 0.34 : 0.12),
                    radius: shadowRadius,
                    y: shadowY
                )
        } else if !isSnapshotRender {
            content
                .background(shape.fill(.ultraThinMaterial).overlay(shape.fill(tint)))
                .clipShape(shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.9))
                .shadow(color: Color.black.opacity(dark ? 0.30 : 0.10), radius: shadowRadius, y: shadowY)
        } else {
            content
                .background(shape.fill(fallbackFill))
                .clipShape(shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.9))
                .shadow(color: Color.black.opacity(dark ? 0.28 : 0.10), radius: shadowRadius, y: shadowY)
        }
    }
}

extension View {
    /// Applies a floating Liquid Glass panel surface (macOS 26+ `.glassEffect`, `.ultraThinMaterial` fallback on earlier macOS).
    func composerLiquidGlassPanel(
        role: ComposerLiquidGlassRole = .composer,
        cornerRadius: CGFloat = 16
    ) -> some View {
        modifier(ComposerLiquidGlassPanelModifier(role: role, cornerRadius: cornerRadius))
    }
}

/// Floating Liquid Glass attachment tray rendered above the composer input panel without pushing conversation layout.
struct AgentComposerAttachmentStrip: View {
    let attachments: [ChatAttachment]
    var compact: Bool = false
    var onPreviewImage: (([ChatAttachment], UUID) -> Void)? = nil
    var onInsertReference: ((ChatAttachment) -> Void)? = nil
    let onRemove: (UUID) -> Void

    private var imageAttachments: [ChatAttachment] {
        attachments.filter { $0.kind == .image }
    }

    private var fileAttachments: [ChatAttachment] {
        attachments.filter { $0.kind != .image }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 6) {
            if !imageAttachments.isEmpty {
                ViewThatFits(in: .horizontal) {
                    imageRowContent
                        .fixedSize(horizontal: true, vertical: false)

                    ScrollView(.horizontal, showsIndicators: false) {
                        imageRowContent
                    }
                }
            }

            if !fileAttachments.isEmpty {
                ViewThatFits(in: .horizontal) {
                    fileRowContent
                        .fixedSize(horizontal: true, vertical: false)

                    ScrollView(.horizontal, showsIndicators: false) {
                        fileRowContent
                    }
                }
            }
        }
        .padding(.horizontal, compact ? 8 : 10)
        .padding(.vertical, compact ? 6 : 8)
        .composerLiquidGlassPanel(role: .attachmentTray, cornerRadius: compact ? 12 : 14)
    }

    private var imageRowContent: some View {
        HStack(spacing: 8) {
            ForEach(Array(imageAttachments.enumerated()), id: \.element.id) { idx, item in
                ComposerImageTile(
                    attachment: item,
                    indexNumber: idx + 1,
                    onPreview: {
                        onPreviewImage?(imageAttachments, item.id)
                    },
                    onInsertReference: onInsertReference.map { handler in
                        { handler(item) }
                    },
                    onRemove: {
                        onRemove(item.id)
                    }
                )
            }
        }
        .padding(.vertical, 1)
    }

    private var fileRowContent: some View {
        HStack(spacing: 5) {
            ForEach(fileAttachments) { item in
                HStack(spacing: 4) {
                    Image(systemName: fileSymbol(for: item.kind))
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                    Text(item.name)
                        .font(.code(10))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                    Button {
                        onRemove(item.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Remove attachment \(item.name)", "移除附件 \(item.name)"))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.difChip))
                .overlay(Capsule().strokeBorder(Color.difHairline.opacity(0.8), lineWidth: 0.7))
            }
        }
    }

    private func fileSymbol(for kind: ChatAttachment.Kind) -> String {
        switch kind {
        case .image: return "photo"
        case .file: return "doc.text"
        case .pastedText: return "doc.on.clipboard"
        case .repoPath: return "link"
        }
    }
}

private struct ComposerImageTile: View {
    let attachment: ChatAttachment
    let indexNumber: Int
    let onPreview: () -> Void
    var onInsertReference: (() -> Void)? = nil
    let onRemove: () -> Void

    @State private var isHovering = false

    private var tileSize: CGFloat { UI.s(64) }

    var body: some View {
        let tileShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        Button(action: onPreview) {
            ZStack {
                AgentAttachmentImageContentView(
                    attachment: attachment,
                    maxPixel: 256,
                    contentMode: .fill
                )
                .frame(width: tileSize, height: tileSize)
                .clipped()
                .contentShape(Rectangle())

                if isHovering {
                    Color.black.opacity(0.18)
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Circle().fill(Color.black.opacity(0.45)))
                }
            }
            .frame(width: tileSize, height: tileSize)
            .clipShape(tileShape)
            .contentShape(tileShape)
            .overlay(alignment: .topLeading) {
                Text("#\(indexNumber)")
                    .font(.code(9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.black.opacity(0.65)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
                    .padding(4)
                    .allowsHitTesting(false)
            }
            .overlay(
                tileShape
                    .strokeBorder(
                        isHovering ? Color.difAccent.opacity(0.8) : Color.difHairline,
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )
        }
        .buttonStyle(.plain)
        .help(tooltipLabel)
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.ui(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: UI.s(17), height: UI.s(17))
                    .background(Circle().fill(Color.black.opacity(0.68)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(4)
            .opacity(isHovering ? 1 : 0.85)
            .help(L("Remove image", "移除图片"))
        }
        .overlay(alignment: .bottomTrailing) {
            if let onInsertReference, isHovering {
                Button(action: onInsertReference) {
                    Image(systemName: "text.insert")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: UI.s(18), height: UI.s(18))
                        .background(Circle().fill(Color.difAccent.opacity(0.92)))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.26), lineWidth: 0.7))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(4)
                .help(L("Insert image reference #\(indexNumber) at cursor", "在光标处插入图片引用 #\(indexNumber)"))
            }
        }
        .frame(width: tileSize, height: tileSize)
        .contentShape(Rectangle())
        .zIndex(isHovering ? 1 : 0)
        .onHover { isHovering = $0 }
    }

    private var tooltipLabel: String {
        guard attachment.byteSize > 0 else { return "#\(indexNumber) · \(attachment.name)" }
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(attachment.byteSize), countStyle: .file)
        return "#\(indexNumber) · \(attachment.name) · \(formatted)"
    }
}

// MARK: - Timeline Message Image Gallery (t3code User Message Media Layout)

/// Displays sent image attachments above the user bubble with `t3code`-style single image
/// aspect framing or 2/3/4+ multi-image collage grids, plus click-to-lightbox zoom.
struct AgentMessageImageGallery: View {
    let attachments: [ChatAttachment]
    var tightBottomCorner: Bool = false
    var onPreviewImage: ((UUID) -> Void)? = nil

    private var containerShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 14,
            bottomLeadingRadius: 14,
            bottomTrailingRadius: tightBottomCorner ? 6 : 14,
            topTrailingRadius: 14,
            style: .continuous
        )
    }

    var body: some View {
        Group {
            if attachments.count == 1, let single = attachments.first {
                singleImageView(single)
            } else if attachments.count == 2 {
                twoImageCollage
            } else if attachments.count == 3 {
                threeImageCollage
            } else {
                multiImageGrid
            }
        }
        .clipShape(containerShape)
        .overlay(
            containerShape
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
        )
        .overlay(
            containerShape
                .strokeBorder(Color.difHairline, lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private func singleImageView(_ image: ChatAttachment) -> some View {
        MessageGalleryTileButton(attachment: image, maxPixel: 760) {
            AgentAttachmentImageContentView(
                attachment: image,
                maxPixel: 760,
                contentMode: .fit
            )
            .frame(minWidth: UI.s(96), maxWidth: UI.s(330), maxHeight: UI.s(210))
            .background(Color.difPanel.opacity(0.6))
        } onTap: {
            onPreviewImage?(image.id)
        }
    }

    private var twoImageCollage: some View {
        HStack(spacing: 2) {
            ForEach(attachments.prefix(2)) { item in
                collageTile(item, width: UI.s(156), height: UI.s(148))
            }
        }
        .background(Color.difHairline)
    }

    private var threeImageCollage: some View {
        HStack(spacing: 2) {
            if let first = attachments.first {
                collageTile(first, width: UI.s(186), height: UI.s(194))
            }
            VStack(spacing: 2) {
                ForEach(Array(attachments.dropFirst().prefix(2))) { item in
                    collageTile(item, width: UI.s(126), height: UI.s(96))
                }
            }
        }
        .background(Color.difHairline)
    }

    private var multiImageGrid: some View {
        let items = attachments
        let rowCount = (items.count + 1) / 2
        return VStack(spacing: 2) {
            ForEach(0..<rowCount, id: \.self) { row in
                let leftIndex = row * 2
                let rightIndex = leftIndex + 1
                if rightIndex < items.count {
                    HStack(spacing: 2) {
                        collageTile(items[leftIndex], width: UI.s(156), height: UI.s(112))
                        collageTile(items[rightIndex], width: UI.s(156), height: UI.s(112))
                    }
                } else {
                    collageTile(items[leftIndex], width: UI.s(314), height: UI.s(118))
                }
            }
        }
        .background(Color.difHairline)
    }

    @ViewBuilder
    private func collageTile(_ item: ChatAttachment, width: CGFloat, height: CGFloat) -> some View {
        let ordinal = attachments.firstIndex(where: { $0.id == item.id }).map { $0 + 1 }
        MessageGalleryTileButton(attachment: item, maxPixel: 520, badgeNumber: attachments.count > 1 ? ordinal : nil) {
            AgentAttachmentImageContentView(
                attachment: item,
                maxPixel: 520,
                contentMode: .fill
            )
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .background(Color.difPanel.opacity(0.6))
        } onTap: {
            onPreviewImage?(item.id)
        }
    }
}

private struct MessageGalleryTileButton<Content: View>: View {
    let attachment: ChatAttachment
    let maxPixel: Int
    var badgeNumber: Int? = nil
    @ViewBuilder let content: () -> Content
    let onTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            content()
                .overlay(alignment: .topLeading) {
                    if let badgeNumber {
                        Text("#\(badgeNumber)")
                            .font(.code(9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.black.opacity(0.60)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if isHovering {
                        Color.black.opacity(0.08)
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.ui(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(6)
                                    .background(Circle().fill(Color.black.opacity(0.55)))
                                    .padding(8)
                            }
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .almaScrollGatedHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
        .onChange(of: attachment.id) { _, _ in
            if isHovering {
                isHovering = false
            }
        }
        .onDisappear {
            if isHovering {
                isHovering = false
            }
        }
        .help(L("Click to inspect \(attachment.name)", "点击查看大图：\(attachment.name)"))
    }
}

/// Shared AppKit renderer so composer `ImageReferenceAttachmentCell` and sent user bubbles draw the exact same pill.
enum ImageReferencePillRenderer {
    static func pillFont(fontScale: CGFloat) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: 11.0 * fontScale, weight: .semibold)
    }

    private static func rawTextAndLimit(
        reference: ImageReference,
        resolvedIndex: Int?,
        fontScale: CGFloat
    ) -> (text: String, maxWidth: CGFloat?) {
        if let idx = resolvedIndex ?? reference.index {
            return ("#\(idx)", nil)
        }
        return (reference.name.isEmpty ? "Image" : reference.name, 140 * fontScale)
    }

    static func displayLabelAndWidth(
        reference: ImageReference,
        resolvedIndex: Int?,
        fontScale: CGFloat
    ) -> (title: String, textWidth: CGFloat) {
        let pair = rawTextAndLimit(reference: reference, resolvedIndex: resolvedIndex, fontScale: fontScale)
        return InlineComposerPillRenderer.truncatedTextAndWidth(
            text: pair.text,
            maxTextWidth: pair.maxWidth,
            font: pillFont(fontScale: fontScale)
        )
    }

    static func size(
        reference: ImageReference,
        resolvedIndex: Int?,
        fontScale: CGFloat
    ) -> NSSize {
        let pair = rawTextAndLimit(reference: reference, resolvedIndex: resolvedIndex, fontScale: fontScale)
        return InlineComposerPillRenderer.size(
            text: pair.text,
            maxTextWidth: pair.maxWidth,
            font: pillFont(fontScale: fontScale),
            iconSize: 10.5 * fontScale,
            horizontalPadding: 5.5 * fontScale,
            gap: 3.5 * fontScale
        )
    }

    static func baselineOffset(fontScale: CGFloat) -> CGFloat {
        InlineComposerPillRenderer.baselineOffset(font: pillFont(fontScale: fontScale))
    }

    static func draw(
        in rect: NSRect,
        reference: ImageReference,
        resolvedIndex: Int?,
        fontScale: CGFloat,
        isDark: Bool
    ) {
        let pair = rawTextAndLimit(reference: reference, resolvedIndex: resolvedIndex, fontScale: fontScale)
        InlineComposerPillRenderer.draw(
            in: rect,
            style: .init(
                text: pair.text,
                suffix: "",
                maxTextWidth: pair.maxWidth,
                font: pillFont(fontScale: fontScale),
                symbolName: "photo.fill",
                symbolPointSize: 9.0 * fontScale,
                iconSize: 10.5 * fontScale,
                horizontalPadding: 5.5 * fontScale,
                gap: 3.5 * fontScale,
                cornerRadius: 5.5,
                fillColor: NSColor.systemBlue.withAlphaComponent(isDark ? 0.24 : 0.13),
                strokeColor: NSColor.systemBlue.withAlphaComponent(isDark ? 0.56 : 0.38),
                foregroundColor: isDark ? NSColor(hex: 0x93C5FD) : NSColor(hex: 0x1D4ED8)
            )
        )
    }

    static func renderPillImage(
        reference: ImageReference,
        resolvedIndex: Int?,
        fontScale: CGFloat,
        isDark: Bool
    ) -> NSImage {
        let targetSize = size(reference: reference, resolvedIndex: resolvedIndex, fontScale: fontScale)
        let image = NSImage(size: targetSize, flipped: true) { bounds in
            draw(
                in: bounds,
                reference: reference,
                resolvedIndex: resolvedIndex,
                fontScale: fontScale,
                isDark: isDark
            )
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Shared AppKit renderer so the composer's `SessionReferenceAttachmentCell` and sent user bubbles
/// draw the exact same session-reference capsule (icon, radius, colors, padding).
enum SessionReferencePillRenderer {
    static func pillFont(fontScale: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: 11.5 * fontScale, weight: .semibold)
    }

    static func displayTitle(_ reference: SessionReference) -> String {
        reference.title.isEmpty ? reference.id.uuidString : reference.title
    }

    static func size(reference: SessionReference, fontScale: CGFloat) -> NSSize {
        InlineComposerPillRenderer.size(
            text: displayTitle(reference),
            maxTextWidth: 220 * fontScale,
            font: pillFont(fontScale: fontScale),
            iconSize: 10 * fontScale,
            horizontalPadding: 6 * fontScale,
            gap: 4 * fontScale
        )
    }

    static func baselineOffset(fontScale: CGFloat) -> CGFloat {
        InlineComposerPillRenderer.baselineOffset(font: pillFont(fontScale: fontScale))
    }

    static func draw(
        in rect: NSRect,
        reference: SessionReference,
        fontScale: CGFloat,
        isDark: Bool
    ) {
        let isReview = reference.isReviewReport
        InlineComposerPillRenderer.draw(
            in: rect,
            style: .init(
                text: displayTitle(reference),
                suffix: "",
                maxTextWidth: 220 * fontScale,
                font: pillFont(fontScale: fontScale),
                symbolName: isReview ? "doc.text.magnifyingglass" : "bubble.left.fill",
                symbolPointSize: 9.5 * fontScale,
                iconSize: 10 * fontScale,
                horizontalPadding: 6 * fontScale,
                gap: 4 * fontScale,
                cornerRadius: 5.5,
                fillColor: (isReview ? NSColor.systemIndigo : NSColor.systemTeal)
                    .withAlphaComponent(isDark ? 0.22 : 0.14),
                strokeColor: (isReview ? NSColor.systemIndigo : NSColor.systemTeal)
                    .withAlphaComponent(isDark ? 0.50 : 0.40),
                foregroundColor: isReview
                    ? (isDark ? NSColor(hex: 0xA5B4FC) : NSColor(hex: 0x4338CA))
                    : (isDark ? NSColor(hex: 0x5EEAD4) : NSColor(hex: 0x0F766E))
            )
        )
    }

    static func renderPillImage(
        reference: SessionReference,
        fontScale: CGFloat,
        isDark: Bool
    ) -> NSImage {
        let targetSize = size(reference: reference, fontScale: fontScale)
        let image = NSImage(size: targetSize, flipped: true) { bounds in
            draw(in: bounds, reference: reference, fontScale: fontScale, isDark: isDark)
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// One inline session pill's tap region, expressed in the surrounding text's local coordinates (top-left, y down).
struct SessionReferencePillHitTarget: Identifiable {
    let reference: SessionReference
    let rect: CGRect

    var id: String {
        "\(reference.id.uuidString)-\(Int(rect.minX.rounded()))-\(Int(rect.minY.rounded()))"
    }
}

/// Re-lays the same string with TextKit (identical font, line spacing, pill sizes) so rendered pill images
/// inside a `Text` run can receive taps even though SwiftUI offers no per-run tap target.
enum SessionReferencePillHitTester {
    static func hitTargets(
        in text: String,
        ctFont: CTFont,
        lineSpacing: CGFloat,
        maxWidth: CGFloat,
        pillFontScale: CGFloat,
        isDark: Bool
    ) -> [SessionReferencePillHitTarget] {
        guard maxWidth > 1, text.contains(SessionReferenceCodec.tokenPrefix) else { return [] }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: ctFont as NSFont,
            .paragraphStyle: paragraph
        ]

        let attributed = NSMutableAttributedString()
        var pending: [(range: NSRange, reference: SessionReference)] = []
        for segment in SessionReferenceCodec.parseSegments(from: text) {
            switch segment {
            case .text(let chunk):
                attributed.append(NSAttributedString(string: chunk, attributes: baseAttributes))
            case .session(let reference):
                let size = SessionReferencePillRenderer.size(reference: reference, fontScale: pillFontScale)
                let attachment = NSTextAttachment()
                attachment.image = SessionReferencePillRenderer.renderPillImage(
                    reference: reference,
                    fontScale: pillFontScale,
                    isDark: isDark
                )
                attachment.bounds = CGRect(
                    x: 0,
                    y: SessionReferencePillRenderer.baselineOffset(fontScale: pillFontScale),
                    width: size.width,
                    height: size.height
                )
                let location = attributed.length
                attributed.append(NSAttributedString(attachment: attachment))
                pending.append((NSRange(location: location, length: 1), reference))
            }
        }
        guard !pending.isEmpty else { return [] }

        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        return pending.compactMap { entry in
            let glyphRange = layoutManager.glyphRange(forCharacterRange: entry.range, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container).insetBy(dx: 0, dy: 1)
            // A pill wider than the bubble is clipped when drawn, so keep its tap area inside the text bounds too.
            let visibleMaxX = min(rect.maxX, maxWidth)
            guard visibleMaxX > rect.minX else { return nil }
            rect.size.width = visibleMaxX - rect.minX
            return SessionReferencePillHitTarget(reference: entry.reference, rect: rect)
        }
    }
}

// MARK: - Full-Window Zoomable Lightbox Preview (`ExpandedImageDialog`)

/// Full-window image lightbox matching `t3code`'s `ExpandedImageDialog` + `ZoomableImage`:
/// supports prev/next navigation, zoom controls, drag-to-pan, Copy Image, Open File, and `Esc` dismissal.
struct AgentImageLightboxOverlay: View {
    let target: AgentImageLightboxTarget
    let onDismiss: () -> Void

    @State private var currentIndex: Int = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize = .zero
    @State private var copiedImage = false
    @State private var keyController = ModalOverlayKeyController()

    private var images: [ChatAttachment] { target.attachments }

    private var currentAttachment: ChatAttachment? {
        guard !images.isEmpty else { return nil }
        let idx = ((currentIndex % images.count) + images.count) % images.count
        return images[idx]
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.76)
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            if let attachment = currentAttachment {
                VStack(spacing: 12) {
                    topToolbar(for: attachment)

                    Spacer(minLength: 4)

                    ZStack {
                        AgentAttachmentImageContentView(
                            attachment: attachment,
                            maxPixel: 2400,
                            fullResolution: true,
                            contentMode: .fit
                        )
                        .id(attachment.id)
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard zoomScale > 1.01 else { return }
                                    panOffset = CGSize(
                                        width: dragBaseOffset.width + value.translation.width,
                                        height: dragBaseOffset.height + value.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    dragBaseOffset = panOffset
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy(duration: 0.2)) {
                                if zoomScale > 1.05 {
                                    resetZoom()
                                } else {
                                    zoomScale = 2.0
                                }
                            }
                        }

                        if images.count > 1 {
                            HStack {
                                Button {
                                    stepImage(-1)
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.ui(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 36)
                                        .background(Circle().fill(Color.black.opacity(0.55)))
                                        .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .difHelp(L("Previous image", "上一张图片"))

                                Spacer()

                                Button {
                                    stepImage(1)
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.ui(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 36)
                                        .background(Circle().fill(Color.black.opacity(0.55)))
                                        .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .difHelp(L("Next image", "下一张图片"))
                            }
                            .padding(.horizontal, 12)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 28)

                    Spacer(minLength: 4)

                    bottomCaptionBar(for: attachment)
                }
                .padding(.vertical, 20)
            }
        }
        .background(
            ModalOverlayKeyBridge(
                controller: keyController,
                resignTextViewFirstResponderOnAttach: true
            ) { event in
                handleKeyDown(event)
            }
        )
        .onAppear {
            currentIndex = target.clampedInitialIndex
            resetZoom()
        }
        .onChange(of: target.id) { _, _ in
            currentIndex = target.clampedInitialIndex
            resetZoom()
        }
    }

    private func topToolbar(for attachment: ChatAttachment) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        adjustZoom(-0.5)
                    }
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(zoomScale <= 0.5)
                .difHelp(L("Zoom out image", "缩小图片"))

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        resetZoom()
                    }
                } label: {
                    Text("\(Int(round(zoomScale * 100)))%")
                        .font(.code(11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(height: 28)
                }
                .buttonStyle(.plain)
                .difHelp(L("Reset Zoom", "重置缩放"))

                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        adjustZoom(0.5)
                    }
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(zoomScale >= 4.0)
                .difHelp(L("Zoom in image", "放大图片"))
            }
            .padding(.horizontal, 6)
            .background(Capsule().fill(Color.white.opacity(0.14)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))

            Spacer()

            Button {
                copyImageToPasteboard(attachment)
            } label: {
                Label(
                    copiedImage ? L("Copied", "已复制") : L("Copy Image", "复制图片"),
                    systemImage: copiedImage ? "checkmark" : "doc.on.doc"
                )
                .font(.ui(size: 11.5, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .difHelp(L("Copy image to clipboard", "复制图片到剪贴板"))

            if let path = attachment.path, FileManager.default.fileExists(atPath: path) {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: {
                    Label(L("Open", "打开"), systemImage: "arrow.up.right.square")
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .difHelp(L("Open image in system default app", "用系统默认应用打开图片"))
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.ui(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.white.opacity(0.18)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.26), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .help(L("Close (Esc)", "关闭 (Esc)"))
        }
        .padding(.horizontal, 24)
    }

    private func bottomCaptionBar(for attachment: ChatAttachment) -> some View {
        HStack(spacing: 8) {
            Text(attachment.name)
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)

            if attachment.byteSize > 0 {
                Text("· \(ByteCountFormatter.string(fromByteCount: Int64(attachment.byteSize), countStyle: .file))")
                    .font(.code(11))
                    .foregroundStyle(.white.opacity(0.68))
            }

            if images.count > 1 {
                let normalized = ((currentIndex % images.count) + images.count) % images.count
                Text("(\(normalized + 1)/\(images.count))")
                    .font(.code(11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.45)))
    }

    private func stepImage(_ delta: Int) {
        guard images.count > 1 else { return }
        withAnimation(.snappy(duration: 0.16)) {
            currentIndex = ((currentIndex + delta) % images.count + images.count) % images.count
            resetZoom()
        }
    }

    private func adjustZoom(_ delta: CGFloat) {
        zoomScale = min(4.0, max(0.5, zoomScale + delta))
        if zoomScale <= 1.01 {
            panOffset = .zero
            dragBaseOffset = .zero
        }
    }

    private func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        dragBaseOffset = .zero
    }

    private func copyImageToPasteboard(_ attachment: ChatAttachment) {
        guard let path = attachment.path, let nsImage = NSImage(contentsOfFile: path) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([nsImage])
        copiedImage = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            copiedImage = false
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let count = images.count
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 53 where mods.isEmpty: // Esc
            onDismiss()
            return true
        case 123 where mods.isEmpty && count > 1: // Left Arrow
            stepImage(-1)
            return true
        case 124 where mods.isEmpty && count > 1: // Right Arrow
            stepImage(1)
            return true
        case 24 where mods.isEmpty || mods == .shift || mods == .command: // = / +
            adjustZoom(0.5)
            return true
        case 27 where mods.isEmpty || mods == .command: // -
            adjustZoom(-0.5)
            return true
        case 29 where mods.isEmpty || mods == .command: // 0
            resetZoom()
            return true
        default:
            return false
        }
    }
}
