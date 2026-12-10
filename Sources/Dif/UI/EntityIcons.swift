import AppKit
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Entity Icon Utilities (Providers & Projects)

enum EntityIconUtils {
    private static let paletteHexes: [String] = [
        "0D9488", "2563EB", "7C3AED", "D97706",
        "DC2626", "059669", "DB2777", "4F46E5",
    ]

    private static func paletteColor(seed: String) -> NSColor {
        var hash: UInt64 = 14695981039346656037
        for b in seed.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        let hex = paletteHexes[Int(hash % UInt64(paletteHexes.count))]
        return NSColor(difHex: hex) ?? .systemBlue
    }

    static func paletteNSColor(seed: String) -> NSColor {
        paletteColor(seed: seed)
    }

    static func swiftUIPaletteColor(seed: String) -> Color {
        Color(nsColor: paletteColor(seed: seed))
    }

    static func monogramText(for label: String, url: URL? = nil) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let url,
           let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty,
           trimmed.isEmpty || trimmed.caseInsensitiveCompare("Custom ACP") == .orderedSame {
            var cleanHost = host.lowercased()
            for prefix in ["api.", "llm.", "gateway.", "www."] where cleanHost.hasPrefix(prefix) {
                cleanHost = String(cleanHost.dropFirst(prefix.count))
                break
            }
            candidate = cleanHost
        } else {
            candidate = trimmed
        }
        for scalar in candidate.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                return String(scalar).uppercased()
            }
        }
        return candidate.first.map { String($0).uppercased() } ?? "P"
    }

    /// Normalizes arbitrary user image bytes into compact square-padded RGBA PNG bytes (`targetPixelSize x targetPixelSize`).
    static func normalizePNGData(from data: Data, targetPixelSize: CGFloat = 128) -> Data? {
        guard let image = NSImage(data: data),
              image.size.width > 0,
              image.size.height > 0 else {
            return nil
        }
        return normalizePNGData(from: image, targetPixelSize: targetPixelSize)
    }

    static func normalizePNGData(from image: NSImage, targetPixelSize: CGFloat = 128) -> Data? {
        let px = Int(max(32, min(256, targetPixelSize.rounded())))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: CGFloat(px), height: CGFloat(px))

        NSGraphicsContext.saveGraphicsState()
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        let canvas = NSRect(x: 0, y: 0, width: px, height: px)
        let srcSize = image.size
        // Center-crop opaque photos edge-to-edge so user portraits/avatars fill square icons cleanly,
        // while keeping transparent brand logos aspect-fitted so outer edges never clip.
        let isOpaqueSource: Bool = {
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return false
            }
            switch cg.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast:
                return true
            default:
                return false
            }
        }()
        let scale = isOpaqueSource
            ? max(CGFloat(px) / max(1, srcSize.width), CGFloat(px) / max(1, srcSize.height))
            : min(CGFloat(px) / max(1, srcSize.width), CGFloat(px) / max(1, srcSize.height))
        let drawW = srcSize.width * scale
        let drawH = srcSize.height * scale
        let dest = NSRect(
            x: (canvas.width - drawW) * 0.5,
            y: (canvas.height - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: canvas).addClip()
        image.draw(in: dest, from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }

    /// Presents an open panel allowing the user to pick an image file and returns normalized PNG bytes.
    @MainActor
    static func pickCustomIconPNGData(title: String) async -> Data? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.png, .jpeg, .heic, .tiff, .gif, .bmp, .icns]
        if let webp = UTType(filenameExtension: "webp") {
            types.append(webp)
        }
        if let svg = UTType(filenameExtension: "svg") {
            types.append(svg)
        }
        panel.allowedContentTypes = types

        guard panel.runModal() == .OK, let url = panel.url,
              let rawData = try? Data(contentsOf: url) else {
            return nil
        }
        return normalizePNGData(from: rawData)
    }

    // NSCache is documented thread-safe for concurrent get/set operations.
    private nonisolated(unsafe) static let renderedBitmapCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private final class MenuIconCacheKey: NSObject {
        let data: Data
        let qSize: CGFloat
        let cornerRadiusFraction: CGFloat
        let trimTransparentMargins: Bool
        private let cachedHash: Int

        init(data: Data, qSize: CGFloat, cornerRadiusFraction: CGFloat, trimTransparentMargins: Bool) {
            self.data = data
            self.qSize = qSize
            self.cornerRadiusFraction = cornerRadiusFraction
            self.trimTransparentMargins = trimTransparentMargins
            var hasher = Hasher()
            hasher.combine(data.count)
            if !data.isEmpty {
                let prefixLen = min(32, data.count)
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        hasher.combine(bytes: UnsafeRawBufferPointer(start: base, count: prefixLen))
                        if data.count > prefixLen {
                            let tailStart = base.advanced(by: data.count - prefixLen)
                            hasher.combine(bytes: UnsafeRawBufferPointer(start: tailStart, count: prefixLen))
                        }
                    }
                }
            }
            hasher.combine(qSize)
            hasher.combine(cornerRadiusFraction)
            hasher.combine(trimTransparentMargins)
            self.cachedHash = hasher.finalize()
        }

        override var hash: Int { cachedHash }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? MenuIconCacheKey else { return false }
            return cachedHash == other.cachedHash
                && qSize == other.qSize
                && cornerRadiusFraction == other.cornerRadiusFraction
                && trimTransparentMargins == other.trimTransparentMargins
                && data == other.data
        }
    }

    private nonisolated(unsafe) static let menuIconFastCache: NSCache<MenuIconCacheKey, NSImage> = {
        let cache = NSCache<MenuIconCacheKey, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    fileprivate static func estimatedImageCost(_ image: NSImage) -> Int {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        return max(1, Int(ceil(image.size.width * image.size.height)) * 4)
    }

    /// Computes tight non-transparent artwork bounds (in pixel space of `cgImage`, CoreGraphics bottom-left origin)
    /// when a square/app-icon PNG carries uniform transparent outer margin/drop-shadow padding.
    static func trimmedContentRect(for cgImage: CGImage, alphaThreshold: UInt8 = 48) -> CGRect? {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 8, h >= 8 else { return nil }
        let sampleSide = min(128, max(w, h))
        let bytesPerRow = sampleSide * 4
        var buffer = [UInt8](repeating: 0, count: sampleSide * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer,
                  width: sampleSide,
                  height: sampleSide,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.clear(CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))

        func scan(threshold: UInt8) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
            var minX = sampleSide
            var minY = sampleSide
            var maxX = -1
            var maxY = -1
            for y in 0..<sampleSide {
                let rowOffset = y * bytesPerRow
                for x in 0..<sampleSide {
                    if buffer[rowOffset + x * 4 + 3] >= threshold {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
            guard maxX >= minX, maxY >= minY else { return nil }
            return (minX, minY, maxX, maxY)
        }

        guard let bounds = scan(threshold: alphaThreshold) ?? scan(threshold: 12) else {
            return nil
        }
        let bw = bounds.maxX - bounds.minX + 1
        let bh = bounds.maxY - bounds.minY + 1
        // Skip trivial <4% edge jitter; trim meaningful icon outer margins (e.g. macOS squircle padding).
        guard bw < Int(Double(sampleSide) * 0.96) || bh < Int(Double(sampleSide) * 0.96) else {
            return nil
        }
        let scaleX = CGFloat(w) / CGFloat(sampleSide)
        let scaleY = CGFloat(h) / CGFloat(sampleSide)
        let cropX = floor(CGFloat(bounds.minX) * scaleX)
        let cropY = floor(CGFloat(bounds.minY) * scaleY)
        let cropW = min(CGFloat(w) - cropX, ceil(CGFloat(bw) * scaleX))
        let cropH = min(CGFloat(h) - cropY, ceil(CGFloat(bh) * scaleY))
        guard cropW > 1, cropH > 1 else { return nil }
        return CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
    }

    /// Renders a Retina-backed `NSImage` at `pointSize` (`isTemplate = false`) from raw image `Data`.
    static func menuSizedNSImage(
        from data: Data,
        pointSize: CGFloat = 16,
        cornerRadiusFraction: CGFloat = 0.24,
        trimTransparentMargins: Bool = false
    ) -> NSImage? {
        let qSize = (max(10, pointSize) * 2).rounded() / 2
        let fastKey = MenuIconCacheKey(
            data: data,
            qSize: qSize,
            cornerRadiusFraction: cornerRadiusFraction,
            trimTransparentMargins: trimTransparentMargins
        )
        if let cached = menuIconFastCache.object(forKey: fastKey) {
            return cached
        }

        guard let rawSource = NSImage(data: data),
              rawSource.size.width > 0,
              rawSource.size.height > 0 else {
            return nil
        }

        var drawSource = rawSource
        var fillWhenNearSquare = false
        if trimTransparentMargins,
           let cg = rawSource.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let trimRect = trimmedContentRect(for: cg),
           let croppedCG = cg.cropping(to: trimRect) {
            drawSource = NSImage(cgImage: croppedCG, size: trimRect.size)
            let aspect = trimRect.width / max(1, trimRect.height)
            fillWhenNearSquare = (aspect >= 0.80 && aspect <= 1.25)
        } else if trimTransparentMargins {
            let aspect = rawSource.size.width / max(1, rawSource.size.height)
            fillWhenNearSquare = (aspect >= 0.80 && aspect <= 1.25)
        }

        let result = renderBitmapIcon(pointSize: qSize) { rect in
            let radius = rect.width * cornerRadiusFraction
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let srcW = max(1, drawSource.size.width)
            let srcH = max(1, drawSource.size.height)
            let scale = fillWhenNearSquare
                ? max(rect.width / srcW, rect.height / srcH)
                : min(rect.width / srcW, rect.height / srcH)
            let drawW = srcW * scale
            let drawH = srcH * scale
            let dest = NSRect(
                x: (rect.width - drawW) * 0.5,
                y: (rect.height - drawH) * 0.5,
                width: drawW,
                height: drawH
            )
            drawSource.draw(in: dest, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
        }

        menuIconFastCache.setObject(result, forKey: fastKey, cost: estimatedImageCost(result))
        return result
    }

    /// Renders a rounded colored monogram `NSImage` sized cleanly for both macOS `NSMenu` rows and SwiftUI pills.
    static func monogramNSImage(label: String, seed: String, url: URL? = nil, pointSize: CGFloat = 16) -> NSImage {
        let qSize = (max(10, pointSize) * 2).rounded() / 2
        let letter = monogramText(for: label, url: url)
        let cacheKey = "mono:\(seed):\(letter):\(qSize)" as NSString
        if let cached = renderedBitmapCache.object(forKey: cacheKey) {
            return cached
        }
        let bg = paletteColor(seed: seed)
        let rendered = renderBitmapIcon(pointSize: qSize) { rect in
            let radius = rect.width * 0.25
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            bg.setFill()
            path.fill()

            let fontSize = rect.width * (letter.count > 1 ? 0.44 : 0.54)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let attrStr = NSAttributedString(string: letter, attributes: attrs)
            let textSize = attrStr.size()
            let origin = NSPoint(
                x: (rect.width - textSize.width) * 0.5,
                y: (rect.height - textSize.height) * 0.5 - rect.height * 0.02
            )
            attrStr.draw(at: origin)
        }
        renderedBitmapCache.setObject(rendered, forKey: cacheKey, cost: estimatedImageCost(rendered))
        return rendered
    }

    /// Renders the icon matching `ProjectAvatarView` at `pointSize` for menus and sidebar lists.
    static func projectMenuNSImage(
        name: String,
        repoPath: String?,
        customIconData: Data?,
        pointSize: CGFloat = 15
    ) -> NSImage {
        if let customIconData,
           let custom = menuSizedNSImage(
               from: customIconData,
               pointSize: pointSize,
               cornerRadiusFraction: 0.28,
               trimTransparentMargins: true
           ) {
            return custom
        }
        return monogramNSImage(label: name, seed: repoPath ?? name, pointSize: pointSize)
    }

    /// Allocates a Retina-matched (up to 2x) bitmap `NSImage` whose logical size is `pointSize x pointSize`
    /// so macOS `NSMenuItem.image` renders razor-sharp with 75% lower VRAM footprint than 4x rasterization.
    fileprivate static func renderBitmapIcon(pointSize: CGFloat, draw: (NSRect) -> Void) -> NSImage {
        let clampedPoint = max(10, pointSize)
        let backingScale: CGFloat = Thread.isMainThread
            ? MainActor.assumeIsolated { NSScreen.main?.backingScaleFactor ?? 2.0 }
            : 2.0
        let scale = max(1, min(2, Int(ceil(backingScale))))
        let pixelSide = max(16, Int((clampedPoint * CGFloat(scale)).rounded()))
        let rect = NSRect(x: 0, y: 0, width: CGFloat(pixelSide), height: CGFloat(pixelSide))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSide,
            pixelsHigh: pixelSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSImage(size: NSSize(width: clampedPoint, height: clampedPoint))
        }
        // Keep rep.size equal to pixel dimensions while drawing into pixel-space `rect`,
        // then scale rep.size down to `clampedPoint` so AppKit treats it as a native Retina bitmap.
        rep.size = NSSize(width: CGFloat(pixelSide), height: CGFloat(pixelSide))

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            ctx.imageInterpolation = .high
            NSGraphicsContext.current = ctx
            draw(rect)
        }
        NSGraphicsContext.restoreGraphicsState()

        rep.size = NSSize(width: clampedPoint, height: clampedPoint)

        let img = NSImage(size: NSSize(width: clampedPoint, height: clampedPoint))
        img.addRepresentation(rep)
        img.isTemplate = false
        return img
    }
}

// MARK: - Provider Icon Service (Official Marks, Domain Favicon Fetcher, Custom & Monogram)

@MainActor
@Observable
final class ProviderIconService {
    static let shared = ProviderIconService()

    private(set) var faviconRevision: Int = 0

    @ObservationIgnored private let memoryImages: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private let memoryFaviconData: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var faviconImageKeysByHost: [String: Set<String>] = [:]
    @ObservationIgnored private var diskLoadedHosts: Set<String> = []
    @ObservationIgnored private var diskLoadingHosts: Set<String> = []
    @ObservationIgnored private var inFlightHosts: Set<String> = []
    @ObservationIgnored private var negativeAttemptDates: [String: Date] = [:]
    @ObservationIgnored private var cacheGeneration: UInt64 = 0
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "com.diffcode.favicon-disk", qos: .utility)
    @ObservationIgnored private let faviconDirURL: URL

    private func cachedMemoryImage(forKey key: String) -> NSImage? {
        memoryImages.object(forKey: key as NSString)
    }

    private func setMemoryImage(_ image: NSImage, forKey key: String, faviconHost: String? = nil) {
        memoryImages.setObject(image, forKey: key as NSString, cost: EntityIconUtils.estimatedImageCost(image))
        if let faviconHost {
            faviconImageKeysByHost[faviconHost, default: []].insert(key)
        }
    }

    private init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            faviconDirURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("provider-favicons", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
            faviconDirURL = appSupport
                .appendingPathComponent("DiffCode", isDirectory: true)
                .appendingPathComponent("provider-favicons", isDirectory: true)
        }
    }

    static func canonicalHost(for url: URL?) -> String? {
        guard let raw = url?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    /// Resolves the icon for a provider instance or kind at `size`pt (suitable for both `NSMenu` and SwiftUI).
    func iconNSImage(
        for instance: ProviderInstanceConfig?,
        kind: T3ProviderKind,
        size: CGFloat = 16
    ) -> NSImage {
        _ = faviconRevision
        let quantizedSize = (size * 2).rounded() / 2

        if let customData = instance?.customIconData, !customData.isEmpty {
            let hash = Self.sha256Hex(customData)
            let key = "custom:\(hash):\(quantizedSize)"
            if let cached = cachedMemoryImage(forKey: key) {
                return cached
            }
            if let rendered = EntityIconUtils.menuSizedNSImage(
                from: customData,
                pointSize: quantizedSize,
                cornerRadiusFraction: 0.24
            ) {
                setMemoryImage(rendered, forKey: key)
                return rendered
            }
        }

        if let instance, instance.isCustomEndpointInstance {
            let faviconSourceURL = instance.resolvedFaviconSourceURL
            if let host = Self.canonicalHost(for: faviconSourceURL) {
                if let faviconData = cachedFaviconDataInMemoryOrScheduleLoad(forHost: host, sourceURL: faviconSourceURL) {
                    let key = "fav:\(host):\(Self.sha256Hex(faviconData)):\(quantizedSize)"
                    if let cached = cachedMemoryImage(forKey: key) {
                        return cached
                    }
                    if let rendered = EntityIconUtils.menuSizedNSImage(
                        from: faviconData,
                        pointSize: quantizedSize,
                        cornerRadiusFraction: 0.24
                    ) {
                        setMemoryImage(rendered, forKey: key, faviconHost: host)
                        return rendered
                    }
                }
            }
            let label = instance.label
            let seed = faviconSourceURL?.host ?? instance.endpointURL?.host ?? instance.id
            let monoKey = "mono:\(seed):\(label):\(quantizedSize)"
            if let cached = cachedMemoryImage(forKey: monoKey) {
                return cached
            }
            let rendered = EntityIconUtils.monogramNSImage(
                label: label,
                seed: seed,
                url: faviconSourceURL,
                pointSize: quantizedSize
            )
            setMemoryImage(rendered, forKey: monoKey)
            return rendered
        }

        let brandKey = "brand:\(kind.rawValue):\(quantizedSize)"
        if let cached = cachedMemoryImage(forKey: brandKey) {
            return cached
        }
        let brand = Self.renderOfficialBrandIcon(for: kind, pointSize: quantizedSize)
        setMemoryImage(brand, forKey: brandKey)
        return brand
    }

    func hasCachedFavicon(for url: URL?) -> Bool {
        guard let host = Self.canonicalHost(for: url) else { return false }
        return cachedFaviconDataInMemoryOrScheduleLoad(forHost: host, sourceURL: nil) != nil
    }

    func isFetchingFavicon(for url: URL?) -> Bool {
        guard let host = Self.canonicalHost(for: url) else { return false }
        return inFlightHosts.contains(host)
    }

    /// Triggers an async domain favicon download from `url` and caches a normalized PNG on success.
    @discardableResult
    func fetchFaviconIfNeeded(for url: URL?, forceRefresh: Bool = false) async -> Bool {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return false
        }
        guard let url, let host = Self.canonicalHost(for: url) else {
            return false
        }
        if !forceRefresh, let inMem = memoryFaviconData.object(forKey: host as NSString), inMem.length > 0 {
            return true
        }
        if !forceRefresh {
            let generation = cacheGeneration
            let fileURL = faviconFileURL(forHost: host)
            let diskData: Data? = await runOnDiskQueue {
                guard FileManager.default.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL),
                      !data.isEmpty else {
                    return nil
                }
                return data
            }
            guard generation == self.cacheGeneration else {
                return false
            }
            diskLoadedHosts.insert(host)
            if let diskData {
                memoryFaviconData.setObject(diskData as NSData, forKey: host as NSString, cost: diskData.count)
                faviconRevision &+= 1
                return true
            }
        }
        if inFlightHosts.contains(host) {
            return false
        }
        if !forceRefresh, let last = negativeAttemptDates[host], Date().timeIntervalSince(last) < 6 * 3600 {
            return false
        }
        inFlightHosts.insert(host)
        faviconRevision &+= 1
        defer {
            inFlightHosts.remove(host)
            faviconRevision &+= 1
        }

        let candidates = Self.candidateFaviconURLs(from: url)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 4.5
        sessionConfig.timeoutIntervalForResource = 7.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        for candidate in candidates {
            if let png = await Self.downloadAndNormalizeIcon(url: candidate, session: session) {
                storeFaviconData(png, forHost: host)
                return true
            }
        }

        // Fallback: parse <link rel="icon" href="..."> from homepage HTML of origin / apex domain.
        for homeURL in Self.candidateHomepageURLs(from: url) {
            if let linkedURLs = await Self.discoverHTMLIconURLs(pageURL: homeURL, session: session) {
                for iconURL in linkedURLs.prefix(4) {
                    if let png = await Self.downloadAndNormalizeIcon(url: iconURL, session: session) {
                        storeFaviconData(png, forHost: host)
                        return true
                    }
                }
            }
        }

        negativeAttemptDates[host] = Date()
        return false
    }

    private func triggerAutoFaviconFetchIfNeeded(for url: URL?) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let host = Self.canonicalHost(for: url),
              !inFlightHosts.contains(host) else {
            return
        }
        if let last = negativeAttemptDates[host], Date().timeIntervalSince(last) < 6 * 3600 {
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.fetchFaviconIfNeeded(for: url, forceRefresh: false)
        }
    }

    /// Purely non-blocking memory lookup on the main thread; misses schedule an off-main disk read
    /// and fall back to network fetch only when no cached file exists on disk.
    private func cachedFaviconDataInMemoryOrScheduleLoad(forHost host: String, sourceURL: URL?) -> Data? {
        if let inMem = memoryFaviconData.object(forKey: host as NSString), inMem.length > 0 {
            return inMem as Data
        }
        if diskLoadedHosts.contains(host) {
            if let sourceURL {
                triggerAutoFaviconFetchIfNeeded(for: sourceURL)
            }
            return nil
        }
        guard diskLoadingHosts.insert(host).inserted else {
            return nil
        }
        let generation = cacheGeneration
        let fileURL = faviconFileURL(forHost: host)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded: Data? = await self.runOnDiskQueue {
                guard FileManager.default.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL),
                      !data.isEmpty else {
                    return nil
                }
                return data
            }
            self.diskLoadingHosts.remove(host)
            guard generation == self.cacheGeneration else { return }
            self.diskLoadedHosts.insert(host)
            if let loaded {
                self.memoryFaviconData.setObject(loaded as NSData, forKey: host as NSString, cost: loaded.count)
                self.faviconRevision &+= 1
            } else if let sourceURL {
                self.triggerAutoFaviconFetchIfNeeded(for: sourceURL)
            }
        }
        return nil
    }

    private func storeFaviconData(_ pngData: Data, forHost host: String) {
        memoryFaviconData.setObject(pngData as NSData, forKey: host as NSString, cost: pngData.count)
        diskLoadedHosts.insert(host)
        negativeAttemptDates.removeValue(forKey: host)
        if let keys = faviconImageKeysByHost.removeValue(forKey: host) {
            for key in keys {
                memoryImages.removeObject(forKey: key as NSString)
            }
        }
        let dirURL = faviconDirURL
        let fileURL = faviconFileURL(forHost: host)
        diskQueue.async {
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try? pngData.write(to: fileURL, options: .atomic)
        }
        faviconRevision &+= 1
    }

    /// Clears cached custom-provider website favicon PNG files not in `keepingHosts` off the main thread
    /// and evicts corresponding in-memory caches. When `keepingHosts` is empty, clears all favicon caches.
    @discardableResult
    func clearDiskFaviconCache(keepingHosts: Set<String> = []) async -> Int {
        let keptHosts = Set(keepingHosts.compactMap { Self.normalizedHost($0) })
        let keptFilenames = Set(keptHosts.map { Self.faviconFilename(forNormalizedHost: $0) })
        cacheGeneration &+= 1

        if keptHosts.isEmpty {
            memoryFaviconData.removeAllObjects()
            for (_, keys) in faviconImageKeysByHost {
                for key in keys {
                    memoryImages.removeObject(forKey: key as NSString)
                }
            }
            faviconImageKeysByHost.removeAll()
            diskLoadedHosts.removeAll()
            negativeAttemptDates.removeAll()
        } else {
            let trackedHosts = Set(faviconImageKeysByHost.keys)
                .union(diskLoadedHosts)
                .union(negativeAttemptDates.keys)
            for host in trackedHosts where !keptHosts.contains(host) {
                memoryFaviconData.removeObject(forKey: host as NSString)
                if let keys = faviconImageKeysByHost.removeValue(forKey: host) {
                    for key in keys {
                        memoryImages.removeObject(forKey: key as NSString)
                    }
                }
                diskLoadedHosts.remove(host)
                negativeAttemptDates.removeValue(forKey: host)
            }
        }

        let dirURL = faviconDirURL
        let removed = await runOnDiskQueue {
            let fm = FileManager.default
            var count = 0
            if let entries = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for file in entries where file.pathExtension.lowercased() == "png" {
                    if !keptFilenames.contains(file.lastPathComponent),
                       (try? fm.removeItem(at: file)) != nil {
                        count += 1
                    }
                }
            }
            return count
        }

        if keptHosts.isEmpty {
            faviconRevision &+= 1
        }
        return removed
    }

    private func runOnDiskQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            diskQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private nonisolated static func normalizedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func faviconFilename(forNormalizedHost host: String) -> String {
        let digest = SHA256.hash(data: Data(host.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(digest).png"
    }

    private func faviconFileURL(forHost host: String) -> URL {
        let normalized = Self.normalizedHost(host) ?? host.lowercased()
        return faviconDirURL.appendingPathComponent(Self.faviconFilename(forNormalizedHost: normalized), isDirectory: false)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func originURL(for url: URL) -> URL? {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        if comps.scheme == nil {
            comps.scheme = "https"
        }
        return comps.url
    }

    private static func apexHost(from host: String) -> String? {
        var stripped = host.lowercased()
        for prefix in ["api.", "llm.", "gateway.", "inference.", "ai.", "open.", "v1."] where stripped.hasPrefix(prefix) {
            let tail = String(stripped.dropFirst(prefix.count))
            if tail.contains(".") {
                stripped = tail
                return stripped
            }
        }
        let parts = stripped.split(separator: ".")
        if parts.count >= 3 {
            return parts.suffix(2).joined(separator: ".")
        }
        return nil
    }

    private static func candidateFaviconURLs(from url: URL) -> [URL] {
        var origins: [URL] = []
        if let origin = originURL(for: url) {
            origins.append(origin)
        }
        if let host = url.host?.lowercased(),
           let apex = apexHost(from: host),
           apex != host {
            if let apexOrigin = URL(string: "https://\(apex)") {
                origins.append(apexOrigin)
            }
            if let wwwOrigin = URL(string: "https://www.\(apex)") {
                origins.append(wwwOrigin)
            }
        }
        var candidates: [URL] = []
        var seen: Set<String> = []
        for origin in origins {
            for suffix in ["/apple-touch-icon.png", "/favicon.png", "/favicon.ico"] {
                let candidate = origin.appendingPathComponent(String(suffix.dropFirst()), isDirectory: false)
                if seen.insert(candidate.absoluteString).inserted {
                    candidates.append(candidate)
                }
            }
        }
        return candidates
    }

    private static func candidateHomepageURLs(from url: URL) -> [URL] {
        var results: [URL] = []
        var seen: Set<String> = []
        if let host = url.host?.lowercased(),
           let apex = apexHost(from: host),
           let apexOrigin = URL(string: "https://\(apex)") {
            if seen.insert(apexOrigin.absoluteString).inserted {
                results.append(apexOrigin)
            }
        }
        if let origin = originURL(for: url), seen.insert(origin.absoluteString).inserted {
            results.append(origin)
        }
        return results
    }

    private static func downloadAndNormalizeIcon(url: URL, session: URLSession) async -> Data? {
        var request = URLRequest(url: url)
        request.setValue("DiffCode/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              data.count <= 2_000_000 else {
            return nil
        }
        return EntityIconUtils.normalizePNGData(from: data, targetPixelSize: 128)
    }

    private static func discoverHTMLIconURLs(pageURL: URL, session: URLSession) async -> [URL]? {
        var request = URLRequest(url: pageURL)
        request.setValue("DiffCode/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        let bounded = data.prefix(128 * 1024)
        guard let html = String(data: bounded, encoding: .utf8) ?? String(data: bounded, encoding: .isoLatin1) else {
            return nil
        }
        let pattern = #"<link[^>]*rel\s*=\s*["'][^"']*icon[^"']*["'][^>]*href\s*=\s*["']([^"']+)["']|<link[^>]*href\s*=\s*["']([^"']+)["'][^>]*rel\s*=\s*["'][^"']*icon[^"']*["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var urls: [URL] = []
        var seen: Set<String> = []
        for match in regex.matches(in: html, options: [], range: range) {
            let capRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let swiftRange = Range(capRange, in: html) else { continue }
            let href = String(html[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if href.isEmpty || href.hasPrefix("data:") { continue }
            if let resolved = URL(string: href, relativeTo: pageURL)?.absoluteURL,
               seen.insert(resolved.absoluteString).inserted {
                urls.append(resolved)
            }
        }
        return urls.isEmpty ? nil : urls
    }

    // MARK: Official Brand Assets & Vector Icons (sourced from ~/my/t3code)

    private static let claudeBurstSVGPath = "m50.228 170.321 50.357-28.257.843-2.463-.843-1.361h-2.462l-8.426-.518-28.775-.778-24.952-1.037-24.175-1.296-6.092-1.297L0 125.796l.583-3.759 5.12-3.434 7.324.648 16.202 1.101 24.304 1.685 17.629 1.037 26.118 2.722h4.148l.583-1.685-1.426-1.037-1.101-1.037-25.147-17.045-27.22-18.017-14.258-10.37-7.713-5.25-3.888-4.925-1.685-10.758 7-7.713 9.397.649 2.398.648 9.527 7.323 20.35 15.75L94.817 91.9l3.889 3.24 1.555-1.102.195-.777-1.75-2.917-14.453-26.118-15.425-26.572-6.87-11.018-1.814-6.61c-.648-2.723-1.102-4.991-1.102-7.778l7.972-10.823L71.42 0 82.05 1.426l4.472 3.888 6.61 15.101 10.694 23.786 16.591 32.34 4.861 9.592 2.592 8.879.973 2.722h1.685v-1.556l1.36-18.211 2.528-22.36 2.463-28.776.843-8.1 4.018-9.722 7.971-5.25 6.222 2.981 5.12 7.324-.713 4.73-3.046 19.768-5.962 30.98-3.889 20.739h2.268l2.593-2.593 10.499-13.934 17.628-22.036 7.778-8.749 9.073-9.657 5.833-4.601h11.018l8.1 12.055-3.628 12.443-11.342 14.388-9.398 12.184-13.48 18.147-8.426 14.518.778 1.166 2.01-.194 30.46-6.481 16.462-2.982 19.637-3.37 8.88 4.148.971 4.213-3.5 8.62-20.998 5.184-24.628 4.926-36.682 8.685-.454.324.519.648 16.526 1.555 7.065.389h17.304l32.21 2.398 8.426 5.574 5.055 6.805-.843 5.184-12.962 6.611-17.498-4.148-40.83-9.721-14-3.5h-1.944v1.167l11.666 11.406 21.387 19.314 26.767 24.887 1.36 6.157-3.434 4.86-3.63-.518-23.526-17.693-9.073-7.972-20.545-17.304h-1.36v1.814l4.73 6.935 25.017 37.59 1.296 11.536-1.814 3.76-6.481 2.268-7.13-1.297-14.647-20.544-15.1-23.138-12.185-20.739-1.49.843-7.194 77.448-3.37 3.953-7.778 2.981-6.48-4.925-3.436-7.972 3.435-15.749 4.148-20.544 3.37-16.333 3.046-20.285 1.815-6.74-.13-.454-1.49.194-15.295 20.999-23.267 31.433-18.406 19.702-4.407 1.75-7.648-3.954.713-7.064 4.277-6.286 25.47-32.405 15.36-20.092 9.917-11.6-.065-1.686h-.583L44.07 198.125l-12.055 1.555-5.185-4.86.648-7.972 2.463-2.593 20.35-13.999-.064.065Z"

    private static let geminiSparkleSVGPath = "M12 0C12 6.627 6.627 12 0 12C6.627 12 12 17.373 12 24C12 17.373 17.373 12 24 12C17.373 12 12 6.627 12 0Z"

    private static let openAIBloomSVGPath = "M252.794 108.802C289.191 99.0484 326.265 110.305 351.148 135.135C385.113 126.072 422.85 134.862 449.492 161.505C476.136 188.149 484.925 225.888 475.862 259.85V259.854C500.696 284.735 511.95 321.81 502.198 358.207C492.447 394.602 464.161 421.084 430.215 430.217C421.083 464.162 394.603 492.448 358.206 502.199C321.812 511.951 284.734 500.693 259.852 475.864C225.887 484.927 188.15 476.137 161.507 449.495C134.864 422.851 126.073 385.111 135.136 351.149C110.304 326.266 99.0496 289.192 108.801 252.795C118.552 216.4 146.84 189.918 180.784 180.785C189.917 146.841 216.396 118.553 252.794 108.802ZM374.292 407.145C374.292 411.271 372.092 415.086 368.517 417.148L283.723 466.102C302.487 480.585 327.555 486.459 352.217 479.852C386.997 470.532 410.068 439.312 410.555 405.006V317.717C410.555 315.08 409.125 312.621 406.843 311.303L374.292 292.509V407.145ZM251.868 415.897C248.296 417.959 243.893 417.959 240.317 415.897L155.526 366.942C152.366 390.436 159.811 415.08 177.866 433.136H177.863C203.325 458.594 241.896 462.962 271.85 446.232L347.449 402.586C349.735 401.268 351.148 398.8 351.148 396.163V358.579L251.868 415.897ZM368.602 220.628C366.319 219.309 363.474 219.318 361.191 220.637L328.641 239.431L427.921 296.749C431.496 298.811 433.697 302.627 433.697 306.752V404.661C455.622 395.654 473.244 376.881 479.851 352.218C489.169 317.442 473.668 281.85 444.201 264.274L368.602 220.628ZM177.303 206.34C155.377 215.348 137.756 234.122 131.148 258.783C121.832 293.561 137.331 329.153 166.799 346.727L242.398 390.373C244.68 391.692 247.525 391.684 249.807 390.366L282.357 371.572L183.078 314.253C179.504 312.189 177.303 308.375 177.303 304.251V206.34ZM259.849 279.145V331.858L305.5 358.213L351.15 331.858V279.145L305.5 252.789L259.849 279.145ZM327.276 144.9C308.512 130.418 283.445 124.543 258.782 131.15C224.002 140.471 200.931 171.691 200.445 205.995V293.286C200.445 295.923 201.875 298.381 204.158 299.7L236.707 318.493V203.856C236.707 199.731 238.909 195.916 242.483 193.853L327.276 144.9ZM433.137 177.867C407.675 152.407 369.103 148.038 339.149 164.769L263.55 208.415C261.265 209.734 259.852 212.202 259.852 214.838V252.423L359.132 195.105C362.703 193.041 367.108 193.041 370.682 195.105L455.473 244.06C458.635 220.567 451.189 195.922 433.135 177.867H433.137Z"

    /// Crisp standalone model-family glyph rendered for quota pills (no text needed for Gemini/Claude).
    @MainActor
    func quotaBrandNSImage(for brand: ProviderQuotaIconBrand, size: CGFloat = 12) -> NSImage {
        let quantized = (size * 2).rounded() / 2
        let key = "quota-glyph:\(brand.rawValue):\(quantized)"
        if let cached = cachedMemoryImage(forKey: key) {
            return cached
        }
        let img = EntityIconUtils.renderBitmapIcon(pointSize: quantized) { rect in
            switch brand {
            case .gemini:
                guard let cgCtx = NSGraphicsContext.current?.cgContext else { return }
                let cgPath = SVGIconRenderer.parseCGPath(Self.geminiSparkleSVGPath)
                let target = rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06)
                let box = CGRect(x: 0, y: 0, width: 24, height: 24)
                let scale = min(target.width / box.width, target.height / box.height)
                cgCtx.saveGState()
                cgCtx.translateBy(x: target.midX, y: target.midY)
                cgCtx.scaleBy(x: scale, y: -scale)
                cgCtx.translateBy(x: -box.midX, y: -box.midY)
                cgCtx.addPath(cgPath)
                cgCtx.clip()
                let colors = [
                    (NSColor(hex: "4285F4") ?? .systemBlue).cgColor,
                    (NSColor(hex: "9B72CB") ?? .systemPurple).cgColor,
                    (NSColor(hex: "D96570") ?? .systemPink).cgColor,
                ] as CFArray
                if let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: colors,
                    locations: [0.0, 0.52, 1.0]
                ) {
                    cgCtx.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: 0, y: 24),
                        end: CGPoint(x: 24, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                }
                cgCtx.restoreGState()

            case .claude:
                SVGIconRenderer.draw(
                    paths: [SVGPathSpec(d: Self.claudeBurstSVGPath, color: NSColor(hex: "D97757") ?? .systemOrange)],
                    viewBox: CGRect(x: 0, y: 0, width: 256, height: 257),
                    in: rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06)
                )

            case .openai:
                Self.renderOfficialBrandIcon(for: .openAIAPI, pointSize: quantized).draw(in: rect)

            case .grok:
                Self.renderOfficialBrandIcon(for: .grok, pointSize: quantized).draw(in: rect)

            case .opencode:
                Self.renderOfficialBrandIcon(for: .opencode, pointSize: quantized).draw(in: rect)

            case .codebuddy:
                Self.renderOfficialBrandIcon(for: .codebuddy, pointSize: quantized).draw(in: rect)

            case .custom:
                let fallback = NSImage(systemSymbolName: "gauge.medium", accessibilityDescription: nil)
                fallback?.draw(in: rect)
            }
        }
        setMemoryImage(img, forKey: key)
        return img
    }

    private static let antigravityOfficialPNGData: Data? = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAAQAElEQVR4nOx9CbhsVXXmWvucqst7AmpQwDmoDUgQpTtGmcRIBEHhAwxEMRpCjEOa2NoK7/Hw02drGGSUJE3brdGOHe2gaaLSUdMmxAAyPhklpuOswYHG/sLorTp776z/X+vUvQY1DHeoe9/deqnp1Kl6tdZew7/+tU6StbVVryRra6teawqwla81BdjK15oCbOWrla1o3XHB0/doyvCANJanSSc7aLa/WZ2RonfION0hpd7WZLlq3Xk3f162kqWyytftH3rGS+o4H6s5HdaM66M1N9WELzpWSblW7cwIdmq3glvha/7c55siF8/m2T995Adu/aGs0rUqFeDbFz1xXcrbnpyynKgm9JQhUKmJwsWfVgg7Zbsdi5oyVM0azwuVIJmi1M5ew/NFLzYF2rTuw9d8XVbZWnUK8K2Ld3+FlnSmjMvjG+zsYv/EkQkU93P127EdaEqho2LCTRXWwJ6rkhvRXOx4e81ukr1GBSlUIDFXceE9dw/e8dhPXnGXrJK1ahTg6xc/+1F1MP6QjPSl2hXBrtdSadqxwxsTvmQIv9rjVJMJ2IRLq1DHiYphFsEFnU34cBF2jOI8Zi1qp0qlyPLNLOm4R/zpVV+UVbBWRRbwpf+913NnB/XWcUkvzUlrSal2VWquardaXa6pmuBMtqnWJLhfqtrrYqbeVMVsgR1n7zV9MLWxcyiO8cf2vG0V0yB7X9Kn2KMrfvSrz/tdWQVrxSvAl/9y71+sST9rVvqxFGKF8BsTJm7VrDbvFyhDqU0pqSk4JptEcZwpQ8GxJmEKHvscAq/Y7/aaeRC7H3+NiV5wDB+/595f3eetssLXilaAL35u731mVf5PTml9B8Fjl3NXw9qbEMWEbTu92C53wUulkohbBgi6QAlMQUyJTNj4g4WwW2iG/TyVlsPcPxWkVwZ/r0UO75o9et+TZQWvFRsDbLl0n6fX0l1lQdv28NmWv1fuYUbwAj9eG0T+JnVFtD+q0mYEeoz8zcfTvzMWSIgF8NiE3thx6umgIoDEuZRZRKVtaMzUMDuwwxgj2NP2zAkzf3blR2UFrhWpAJddtv+jm9HoWhPCkyEsM+xVEPAVCA9CrQj6LOoXpntQiqaLgNAi+zQriAQ8+jcBtwgORx44th2VRF3wkQZakCjmQ/i44D2wGVACZgtqZqazkOGQ9Rd/4UpZYWtluoCS/8RM+5MzfL2Z67GJo9PWNmYLE17GJt6xNAj8BH5fzPwXuANt49ZkVuEWEPwl3s90DY2dp3FXInGLILKx6A+mP8H02+fDdSQEj/ifWQ+V1l686O4jnruTrLC14qDgSy/f703jXA7CPofttR1p+1AQ2EtmqM5QDs6e8mlgsZHWKQM8gDq1tSwBRqNRyNXeZP9p0sDiAcVOt2OZCZqc6ecR+eEBIwJEgBYrmJrYR9gXwCkSPlZlhySD99uRh8sKWivKBXzm8v1+oSnNVSakgUIWELBJsvSm3cw+c3i7NRNuOT6AHyG6Z767SLgC5Pt0EwCEzJ83hvqlcdam81gCmgQXQB8/TvY6XAFjC7qBhFygII2AWtj7CxWHamCKd/J2n7zsD2SFrBWjABdddEzzyCfcfpXZ6z0Fib35cCJ1kL7taqJ+UIrO9rEFdyGwwrhgTAi4wr+bsIgEQsCtxwUmeNYFCAXDvw8yj3c/DxTRtn0DZYLQsf1z8QAQsQL2vj3fwExQCXSUmvTM9f/rb74jK2CtGBew7on//w2jkvaE4C0flzRCCofVmlCJ2FoiaEJGaKbunBPdQaJLQLAD841UEOm8uQZoh7kBpIqGFpgczU3YYysBKC2+RRHY3gIUEL5GUoIlgVOw+MFOmuw16F8suhL7DsOc63n2+BhZAWtFWIBPXHXQTjk3N0vO23GfM+VTRv72splyz9GJ5xeYeSHub7uyKNI6yM8AgyZbdm8R/QC6M0akb6khYOJCV6F0DWZBWsC+Y1cKaJYJXZsxwkXsfksFgRxg9wNORjqYCRshwoB1EKIE0hy97Scu/axM+VoRWUAng3daVL5ttijf/hDt13FpZFztz/z3yAzxyFI4wLqAb/F4bFH6yKzDSAdlVDxDGCFTaOy5Oqg4VwF4xKi/QdZAFLEmOwZBIm7NBlRFgE8E0Xa9w8yZgBNBJ1gVgk/MEkwd7HXTzwYPzqmbp//3bWTK10evfPHP20b7Lz0ea0ISFOzghYniFaR6cMMNIdxsimF7t5ikYZPtcWsRP1E9Hos/QkZCbBc2AudU5BHiaSNhP7HzwLxofG5x04/sQgj9MD9wqTMXkMgVJXyB6KO77+/yrdO+/PWbZIrX1GuoGel35zwwy9yaNbZdWWzHpkEZ19YUoRXs6nHx3TqbB9V2u3SWuI8t5x/BUrAWgN07b7fbe0ZlILAk3cDSP5xPYDEMO+Bxg9Ilh48DF7DqcbLPN8GnxotGsASIH5QFJk8AEFzgNRaVoHz6tluO2WMoU7ymOgj88OVH7Gau+WhkWURcCoJwpn/YpRBCMT9gwiGzB45XILfioLD5fK/rm00wZ4Bw0DY8gj/4eoSQsAt2v0UWQaDfwf6Ck6OqaAfCmCcgPdnzTooa0WDhYyICNAjVY0+hLSk0KOavnvCk+x7/cpFb/1imdE21Aozb5g0I6iqTvgbYDjEZR/0J1ADhqRUpHP7H2q1IE0dhlyJQbG3H5wyYKKEsZFkAwCCTVG6FypSgRPZjQNoZ+WNLTWgZE9it+RygwQ1PWsy2QNwgmZhC2Hs72+74Gi3BIeQHDdJD5o32nVE2nloFmNos4AOXH7FdTcNv2EZbR8mjnFsc/jHbCv9dkP+j9AfejwE7ntcht8eOBhLYJQi4tID1LEMYVAeGmqwsEiGlaxC1W0bQQsUs8k+jogOTXEsmUNYh3oPIfxwAUM5pyM8EgMTaIWqJ/EMmYOEisgRYKOgGapGmQOng7S/5zFTWCabWAozSzG/Yj7y+0HDb78nd7cGXOVumewzKuDQCr8pdjl3d1ajuQQ9Q5EFcCEEzXEtmOJAHpEovDmNgCjEwcbbI8QpxfwBApIPgUxATJhM4cIaR7ewBviSMPfISdYi4wY7ne0wJ+JI7CTvsdXb0mgI8mGWO9/U5I2GHDBqm/IgBKiP1iF2ZeDUo/gtlVih8h+4h/JpYEqB9DmAIicAAcjGlQJHH/D9/hIYF3hy+38y+CbypiPoh1EJP0eBTEE9o40wCFhISy4O4jwAD9WX6B/KQXB0tRjjizqMO2mH7i//qDpmyNZUKcMHVLz+g6/RpyLWVFTmBItTiPyfZPEy5CNlBGZT7zuJB2418jWrQ0QLgPkAhZXaOoK8wCRSU8Fg8Ml0ATGy727PiglpxB78CX99ZRtjQBBUzA22akMbwOmL/6p9eGUtQ7lACuBcYqswgph3Xdb9up36vTNmaSgWw4Oy3slf0yMrJXod1KID1u8YtAzN9CBSYfMsgfgTsv3poo0jZ7ByG/FE5EApAxDDTMPs4tJhrgN8vqPKZZpj8rNLE8EJBJEXa1yJjQFGZT9AXINZnBRJKNbYPblF4gA40hZYACQo+PCVgDxn68VqZQgWYuiDwvEuPf1QZ1u9x12d1UCfjt2wY++MW1qB2ZH8yzGZRGHEBIoOe2WuvUSVQ6UOJF8d0iOBJ6aiNFXkGxPTs/phBnG1TE34hpCOtKUWL4039TKZqWxjZAFQPloPwL19HjFCcYtpWFokYEDoTEeedCxTti73k8RdfcrlM0Zo6C1Bm0iu7XLlLweQuhYImvCrCTaX0tSBowSubC8CGhJMuUApG3uoJuecHrAUQrwdKn5z+xeKdvb/N7kQgRDcclQEnLYzleXwDrEWidskgFwYcCeXEIBsgjBwQZDDcALloeISWcASSA1gIZJQJbmCqFGDqkEAz1SdksnkQcg3NFRsCyGgbeH9r4dZAkJyNu4F2RAMbMcTP/xL3q0XphvDZcSMZWv6erB7Uyqw5grHF7rN1aFXfGQsf7DXhn6GLhhPYc3zdnh81A3vfoOLPagkVzxk6aFmlfa79jSxWyPa8IZKGOA8Q8wNltOdaoIisExS8374TagrVUUgoylG3HX74epmiNVUW4IzLTnhWZyXfSmgXvhNFPcusgddzbykDLtB3EdYFq9e3M/r5CMsqk/TETAHFXpaGmSOijtAyhENOX7D/EWZ4+tZhxxbAuQJkhx4lJzggU4vqoE4HmkGWIflA8CkoJGvgUs4SSeo0pBbAE2rOGSXnxOfti8+UYTraPvJ/yJSsqVIA2zGvQt6fvXgDYTLZqjT9ZhEsbyueCjLkLplkMGQFCsoXbThDM/zXXQMTNyKAwAK0jODLGdtZ1jAyqAlUcJh3CLj4a0gi2uoMD4QeaCMBhWzA4l82S5MV+f+AfQWZeT/jxMQuBIeTNXnaqE5Wayr1Dsug4TUFuP8CIeey9GvZsmxsJbjazJy/rV7t4561TYl+PcgaX92PQUxQ0BIkvRNHnq7E8Bn6M2mDIwd4jLgxEdVLLC0A3TOBi29ilvghcGaSibUHtAojFCEUaSJuQUgIwSOZLAYlMnOAKUBcYLue6WJ2cgJPQkcBNSz7fe2IV+z01E9+9PsyBWtqFODUv/33B5hwd+x6+q24Jche7gXzB25ArGynMPUoBdtrpG1XYvbI1ZuoCzhNlBgilQGgDvEE27UQLyBblhEMVEjVwzQzNybLBh0j9jm0Oybowm8HcLewmoREEbhAG8hEzZ22pIAAJXSb5TgAmgqql6sT6oaF1ecWNPLh4Eg76ftkCtb0WABNx3Tmz5nmiRDtg39nqZVKgGY9YAJI7iDMvl7vlqGK1/NZIOoIv9kmJYhrcmioJ2DxkOtFfEGiYIOiDoqKJZoAveSE5gJL6hMLPzTmGbGA6UILbFkIP2qYeCsVtsCem8xSI9xFi6JEgiolEFIrPyyjDAm1zEfJmgL8+DLU7mXw6R36sqr7d+xl+H77eenrq3P3oRiK35I7k4qhvvtB9M4EbYHIIiSz7WyRuO1XEjktBrANmyxZILaAmMFwPgVQ1DJM9DDCc0qAQZ3zRHA/9UAwgAQoJtLGzNgBhYJiwh8QCmZJET0HwAXIJbT4tY5RFDLhj5EjaHruLcccv/OeH/vQ92SZ11QowIZL37K/Wd7HeN9eQwYPzD3A+q6jOwiTj7CfUAx3qWcA9qMDc4WCoA6HzQlLALgHNE+D5qAt1dI9cProHNgpCrROuZthGFjWzaR61gxhmqAtyBOPLbP6D+WccWGG0KAcWAvr1Rn0UtaHUTuw7wN3AFyAISi0oXWKMpSE7sQQwkPthB+UZV5ToQBjTYcz1SttAEDI+227Fk/T8GMzDawM3cQqsnbcgGANHDdpXgB+usbLAHYexOCE7akMA8JCVrczM16iuQPoHJs/GfbD2lg6WLsO4SVRR3LKKUAGfcIGA3AIUDRqlTtfhyggmbIOaBFSCNzTwxbWgD1rpoAZ4S0HDCjB7ZIOkzUF8GVAz9GCPmtxfAAAEABJREFU3B+7memep4AkVyL6J06PFLDlLYsCIHmQCI64i3EB+3iQKiLp6wpTQ9v9jTowl3gm0MpglfHOxLrR0MN3Myx5lBMDOpC+GiANRQwRtkegomZ1PjCifwA8EHLmpJGWbUKd2Rj8nJ4hwEmY27FPNPgI57Qc1AJGEXYqw6LkA759zJvXPelj590ny7iWXQFOvPSU3c3kP8Xz/4YKQMYtBI4dTd+bWKWBGLw0nHhrlsGTeNKCkgeCygKQ7TIL3+x1kjjh1HOY/+KkLbKGWBVi0o5GEQsRBshA7QxAAM0NILUDFk1uICBgBH4NTT7VCmchHNTJTJPqLJpKmrEdBkvTsT0ZWMEInYvFaWbOU8J3boa3DfNBdpJLZBnXsiuACe4wMn0h0NoyuifcT/MPc99wlyErgAkvxPLCUiANx17KYF3AFSgzBbKFePKWpF62itAMBD8AFJBSSSNAoYc5XybNUDlOACAE0T4I2sneLWmAEfgpaggljs/8PrMAhuhzCBzUYBiTstTCNSBeAInRUoQWDqKhA3uRbO0KYHj+ITT5kfYBVIOgPc3rKd0tf1gEWuaDmf8jNUMFsOO+bn3yA/Iu7WMCFnGUrd2UfnR2wh4QNhay+RN5A+r4MBBGfBmcovO+IYDRQKII+cDWd5kQkRWKoKVWb3Ba+sB5Q8qhQ96YFAoKAIp1ZUXPAfuOlOgUjM9BssxrWcvBr/3U5vVW/bvDhJ2Y9lWPA5DS0RIUNm/A1BMUQmnX9mIpHXH+ynSxNGwMLWD8FYL5zhIAX5CVwIbMDi/xmZ2AyNnjzzoiWkrB5rEKIUu4hJAGnBjE5BGzB+BMKsjoLQGljKjBbMxIaY9g9l1lLSlAiQhMY7sV0MbMNGWUndC14CWjNqMshBJy57XMkvf95Q9t/rIs01pWC5CH7UFouUEw1wM/gH6rR/oM7HIIWeqw0jWw5As3YQHZuPFdj8dWlfMacSIlLMFXe3aAOMEet0zyWRUGE8SqevAdUIPCHJ2WBQJFfAjQzvYoJkgMCkeJIBJ1N8Ie8zYNyPZhScjOMeOkQWYAg0TwgMWkQYMYwBTCMAVS2QaNp4qC4hYUp8IKbKUKUNMhHvh5DEAXwOAuHpd4XN3Pi+9FloY5xku8TgCwBwQR7Fmmg3wNUJ8pRWai4O16BIdpL8AlVAyVYFwfDKKWsb739rFtWLexbIKE8QqghzMFxIXLn86RP8vtM9oSTPbm7wEuIEZg1pCcIErQOXnqCGvBOTaJMYn5o1+xk/2hLNNaVj6ABXiHw69D2Kzt219nuTXuI8+vqP1XjwcAy1jdXtERBKAVwCwLRVbT93hhEGVi4noWx80QS+BxZcAUEnUBUxJLBWdYuDUjjc/iMfY55r1TypYLdNjd4ACYOMd1KONmoMji8VpNAwsrwC1o+d6x8nXhcw1em5HObpH8gUMAjsLYnAX5BFZDwHF4bZTwPjumndn/U69937JxBJbNArz602ftZf7+cQzyfOdXpE/0srQCyPkTIVgAQYX8GuzggQu8cAoYi0Zk5mXnCCSf7uUFo+xN4SRrFU77sE3LQNBwGbA24SgaFhEBBqDvPAbGRWUxikS4QeIAH5Eq1Q71xQRcgD7J2aAtcQtMnVCHiElj90kTAIicVJqZwbS0KIgGsjmJ8QtlmbKBZVOAcWkOK8H0IcDDXZ/8Fi1dLARZPNAx7ye6h51fOJipCep1cso4WBxsFEVxkHUB99XCEA9Bn3ozZyLxC+3eqOgBmMtkCyMLQI7P8h28takbAk/k7igYoPPMysAmtMyKUSagYK+nAfOI7Px/M1qDTu392XvMIOzqgBFxAGqaio8p5XybmDuXli0dXDYFMFP/YmG5d8Cijfv7SPtC2KwCFgaGQhI3hz22hF7B9gF/W6J0jFyfrdygCKMKyMJew2mPYpkDf3iiRk0NbWDNB8QR5wAPnDVgcUPOrETZJyWSBEgrqhJTIoWl54b5vY8qAD8dCkUNbMQnT/LkyRWR342DioBbYKqJVx1xy47j8iJZprUsaeAxF53xyDLc9gce5Q8C1UsBAg24GZHWYVcDEJI+OyiBACIFzO46MPKlcvc7p5+dH+wCUBL8i7sFniOoolAMzn9Baxd/BOQRJAdQytV7iZOziREUZq8YAhpGOufIQyEshW4hj1RAAyDEK4MYPGuqDWiLqR+dm78OpjDTxpbnG3u3Uir7vfz8V/+dLPFaFgvQzWx3UO2BnhC+m/9hZfcPzLYpAIGUCAALtx4COXVqL0h7QtiYwR2j/uK8AKC3jUS+3zCW4JAn8oLZzS+OKXDIH0sD5B+23ncM6IcugXUIzAeKOZHS2wEUiiFkFIIauiQFSji0+2hjN1BBkVH46AhvNgUA5MUH8/9tdrCRtkdpMqxsgDhg61AA270Hg3HvuD6E1vI2fLeDOg4IcZ95zAXT6ameU7Xt18zBAaieUhXyvhrO8QOkk8ASyi7vktgN4MQ8Yn4eF0QXTyLg61BhRTNH13nlUDkAjFGCOtvcg7sWlUNWdYXdQwOzWuMgrhH9M/yaytaw8ZAwpJ0YfAJS06B0UDEGhcxpul+WZUgHlyUNtLLvwVHZ8wAwtzThUALQuT0e4AAHDwzLwJWFytB4Pw7jhIHE+2KSc+slWVqKBmBSYs2vgx9u1QXNsrLJhpVGteohcf8Kj64tx0cVMoeSBXNNYtsAqvtO69aO3GHla2NL8TqJ1JKpIAEp4AtkEOD1MejoyVLGFlT0GYy7YZppqWJQzc2BtCg+zex/we/+xYws8VpyC3D4xz+4u0XeT6DfZsTfgz3qAmUXBn7kxtvA0IfrHcFUAMVoUMC7tQnuYO8yGoIuvsvRkev1A6cIqqOCGuaf+D3YY4kBISxHk2q4GQL49ONCCqlPkxzYfZSYYbcgvIYnKHyTTxtHUNIScsLn8KsQglJaHwQtjPpBRzIFHrLg3fnEC1irJs8YcrGvfblLZQnXkiuA5f4vikCOplUC6SPPP8rBNdwCyRw5drzTwvjjQfiO+Km7hj4TSG10ELc0/QzZJ0bOewpAAxLPwsQhYuf9es5eWV2E2clJozHd6Xwd1TSRQtaqD4LIHBlevUEV3gPTJxHQQFVZObBikb02QCbpdERPGSs4iChPJ/FUEefEACu6gdWtAMh5+1IvwB4Xdm/W+Ve9+tdG2zcDvxjkNKhe2VPWA7iTE2gfnN4XSqIheJL7fG4AEjzQw4qn5w4S8RmWbJW8nUgMixsMITOwbzysEkMIkC1g9oCiR8ArBc4AZJqqbA0mk6gj8lQYWTgITQuVECXA76PghT6izD6GyiDRNAd1gbfLEq4lTQMP/YsLZro7d/yB/egz/Y73wI+7vRLxo2AHXqyvLVm/tBRe5xcRrx3AfOcoCTt324s/ZO3ApHZuysWxPboDZdYf5H/SyNnU41NipO8qgBMhkMgO4riCgETXQV+qYhjpHYvOSW6qdy96xxEgLG9RQfWQuQ5Zg/aY1UCGspMGOIybGjj3SYb17l3fePpht8sSrSW1AKO7djrA/tkzLIKUNvh4PWs3IGH8dCFsZt7VLYMG7VvC/FvgqMRlgQx657+neTVF1O8wjgRVrLcIXtSrXpL3sf8+MDo6yDT2bXR5E+4tbBpXzoqH54aLIauQMKH6AALGFSj0SBDO2TkszlJHg2vn/eiIIkhZ9ggB/oYKzYjGikplW1iB/ylLtJZUASxeOpjWsrgvF/r3YPcQ2mWqF1F95Pxk5qQ5BnAfN2BfEscJtE+c+FHqnOknV6D65L4giMBN83nvKkjiE2Xo5ZlOak8aDV4PLIGy8p+9dkg2oDAeIG2UkBF7zon3kVVADEEIG7D3EKEkKpPebELGMGZbAKISgEQcQZd5MYqmaVavAlj6dwjbb2Dyq8Zu7hk8jZdxnd/v5hwCyl7/92CRFqD6ENgUbBti+qRz135SkPKqUP6AwI8PdGQIVv2fXHzAmESox6k/Gn2EGhPnSeCOQ5RcRUZ6DhA3ZI4xoOPEMcwQYFcyWMUo89rruPSYKycnWLVUh7jggATf2NJANKEkmiYkmnqw+BT7KkuwliwGOODDf/a4qsOv+URNB30oxD4LIPzeVg/Pm9i9seNZNXOmUK29Kwh3QNJf8t8su/DdoqdoEZMw3/i1w9r3GRo0AFf/ILjoVkPZG+AxQQolYFgJ348tTpAgEaFABTBUl/mJMxOysw5YUNLq1ylDxk/VJZyc+rjBy1ssbieHkmktLOU86NTNz1qSy9ItmQUwgOfw/tIOGuncRIDc7RzVFMFeG1WXcAXeHha5foq0K80Jn4pUSbqgBYi6AE14KISPefSJ4Dyhzw6iNpSYLMbFKmHhsT6GpvpIOG52nKXhlBBgTDGzRH32hNNNcgyRTCwtIV3hcDqUi8g4rkFEZqThDoIwOCcIOMvdLEsFSWRJFGDpkMDUHMLUjoFdIHqIqTO4fG0UdFKfyvUBofQwby/8Gt3AZPlw/Ffy671JBIeoyTorUMn+DQCAxyV/rC4vn+7t9zRmins9iNRv9cwd9kF9GHiWGAfIa8uJP3ZmoKex3rxCQ26KwLi/4zWr8J5obgXyx1sniTjC2DhABBJK4lCJX5ElWkviAva46KLh9vdu/wPzkkOafgoVVb+k3mcV5nziEhgbBP2bHHp3A+KpXNC7+lkAwf1j94Xb+OpBHzd7XN3Dh7z2UYJ7WGdx68TjOmc4oHx/GFbEP0n7FlT1XJKP4/oE3phGLNFTQ566RAhbSUBDMMGqBwvgNS5l6Q0obdx6h0ORdVmfsnnzv7lTFnktiQXYbvaRB5pwhvTzAHq6wO/VIVzi+rmdw/XhGYuXf3vhi84Fir2r4Co+L9bLvb1iUIR+lSBCsn4swVtP/RC932n693cm8WvtGTRperW4tx4ROoR3iPeBUMiZBH3RySfU+sQKn2Zm+EK2vzGtRSN+/WlNY9Yp3BqMoQ6wFA4L06J0pI5xWDXqDnpvIwfLEqwliQGs5H2IB3etC5SlWo8Fau5TuNQHetwLfermibv2Y95dEXqqV/D/PViMrR1TQ0neqN7/bY+vM5l+3p663H76rw0GM9+68j/q/VqynvPu+iQ71RMNr/sle++B5uP3t+Rie4cRa1wkSoJCAulz7geH1wDRa9TTvhSYRPY8loFEEz1HxZ2Fdx0zKElhI0oPK9O6GOQIksjHZZHX0iiADA6D8MnKCwjX/X3crx7xs8GjttGj7QHixO/3wq8hfHGLEPP8e+Mdwici9GWrv7x7dvRPn7l18453P5Dvee3b9Nt2gz+MdeVMv31PHz3HPvNEE+XLNaJGzxG8skxCGMrDSCiaqCeIhxVsOorJo8hSxxgfJ2xaZCicffy1ki9Q+suVZZ9tUGVJWEKLHgPs/Ud/u0fK9Vq/wE4bETqbNXzcW58NAP6NHT0x+TlJlNP4mKhf+SnCL9xN0I2bzKCetmXDI/5cFnDtf1rdtTbjt9t3eZl6hMgYwOMDZ+lxsZYAABAASURBVI4mDyOdoMa00fuOJboAengYVytE9bHx97FrOJGbWGIQLi96i+Lzwe/dtMvVsohr0S2Ahcov8UIPGzcI26I+z/AIJjXAn6BpODpIV8AYXd2Ee3lVadJ9NpAHdr7rPbYj6rJ5y4bhuaIzCw6iXL5J/6/d/PrzThtf2DTpIzWXnZMXCNhEzg4kpyozWggvxSsVNpFxohGRVcrkiaB4HVM7NrM7twWbhOkhz53MdcqiKsCiB4HmNw/jxZu9bi/Ot1Rn9aD4o8MyAXuKY/bOBkoO8RaHWPy6AW0wazn9I2oJUITma/ajHrhlwzbn9Nd5XKx11abBFVruenZq9dM07CViTwaIHseUsAs+nyppf02pjD4FdQVnR1JKkTMklItBMsGQU0W/Iwkl2r5YFnktqgvY879dtZOFSV/xHdzyOjypTgI9YOzVsQGhwP3anG3s7kAC8SVBrYupYGRXcHnqZ/+/dPa+O495oH5+Ide+p49PNSvwDpgAyp4ziD09lKCmBGVF+nkEOkdonyCCUI/AOHlR4qaEY0yca7Ln72/Y4TuySGtRLYD94w8nSIqGjxKesXrJlu3XRSc1gZ4PMFfwmcvxK327RAAoUUVjMPZXd62bOXI5hI/1hVMGv2ew3Vt9Ig1LgN5rSCDJU0dONKGo/WKjEpeeZZTI3ge3ABEekj4Ey9DReyaZVV3US9EuqgJYpH9UhEjOtCFaNmRbfQ3IJJA+maSBceUtQu3SzAWBfkkerT16Z8JPjxoe+ZU36qws47p80/ACC+ffyjqEc048bQ1XkD1cDCCKpQY2r3RRmkZrMvCCsU85pYvA+9ARBQpaTvUoWcS1aC5grwuv2LHI8B8U4xGYyw/ZZF+cxBGRP34xTvUQmWP0EmOlC0hh8kuKkr3DtrbZbrlzm+F+yy38+euAM8Zn2Zf7D7xODBvUYjylOizlpJJ+1hnj35L6xjb1JBjXoW98JFZcuNoRxXY0u9v7T91pUQZLLpoFqDo4UrwdAhx/595UL+M6J4C5fq06ZwEmeX9KnuJltn/HGTUolvrDphkeNU3Cx9r5qe1G+8rX1NITS50GLn5BaXcN4rc1JhSylU3UzT17h4gC8gKYTkZ1VRjNrH+ZLNJaNAWwci7Mfw3z7dF8mVfyDYo3hR6xQB9N1x4fCFg20MMw/s0rr30LAZupWh87VnN7X3OkgULfrUEr4dxBRoe8wqSWYCNzJJH6PGGJ/oRcHQsDkpjFM6BMohlb2hbNDSyKAuzxh7fsbMDO82JWHwexgCAlJHF5TOwJtDjKFzEdaTXRGCrirN4e4ROv375zy4bBpTKl62826/+zTf2KGj6/BBxNcpHb9CgzazAAImicHB/vSa4cJeBjqy0854Qz73m8LMJaHAug3ZGRt9cqPanDTT0Hc8V95/CFb69Nj9tLX82L6wFJ1HSvv+G+bc6UKV9XbtQv2Bc+hzudXlwnlxTCP74kdwMqc26BOsI55M5NwO7IdBsS2YNlA40cKYuwFkUBTLhHscwbNG+mejlas1DpU4dxJfiB3jkhMqkBiF9rzREgoGhltmvKcbJZi6yA9cP70tvt3/L3k05C5xIEiFW1HyuTw/zzouTBaWQmIDEpLadQCF4CcVHcwIIrwK4X3vAEc3y/6DAtTL2PVqrxD3S17rvzJiaeVULt/b5GgZ7CB0DUbrjppHVflxWybt2sI/vH/RpDmAgCWZ2k+U+Eg2tcbxxpohPLJJSkjxP8eboFRQubPueYc+99gizwWnAF0K59pbN32lp6DMAL61Hs8f5cp805PCw6oXA5O4PduX1mINd+ceNwKiZrP5h1xUb9kgnyDOlJySIcLiHEAGjmAzJ25Lo0RJVp4mqUNzwQlGhPY/r8SlngtbAKsBmkKz3eo383+dqbeWF0E+PdA/jhrldn3cz7KtGmhR2DgXC/KSt0PfIR6V22i79BW1YcICrcz31Q60JGuRjjZwozBXH3kLyalNmI6vUQyyxOcOh04daCKsDuO3zpRVbNeqwLM+r6HtayEbTn+M/V7n2pj9yR3k2IRhe/ytlfPGWbr8gKXZ82rKJJ8hrubHXquESKGHKMhkX3+X4hDI5BUY6YTp4hVZ9QjDhh56PO6RaUL7iwFkDbV3lQh9Ko8+F9wPL86F6dPxVB33zBu9vXPiD8xg0bZt4pK3xddrJ+3n6MixwGVI6mJ6PQWexRMyjqRNiekO6egZbBa2EESr2iWo6XBVwLpgBPu/ArOypGnyYf2uzDVlKkeQ6MslJb/Wog6nWwSafvhI7p98DM3SirZNVxOskCgG5Syk49pWQyvyLSG6eiE/XEEIkanU4ZHBI2l6M7/tAjzq87yQKtBVOAdlx/U9hp69fc7i/f6o2bMdgxO6Ln/8AI+ELkXirz+6Yk19ywsf2ErJJ15dv0Hw3kP59ooJIQ5EXiKBREv0qf4/IKBN5a5sc6b8AxFAZQ4+7VskBrYRRgM4efHNdPVK99G1d20rN35gRRIxojwuQHhVvm0ECahZk3yipb3b1yugn7DkcFhTOJavz7Ufj3WQMOHvUkE595G97S/9SnnspvLVQwuCAKsOsOXz2k1sFj4e/9et9+XT8HwXraVlC++scaaJ8QEuPQBiKF2nzk+o16o6yydfVmvTNLeWffllY82/WLHVb3j4QGAgbmBPwIHNmfSC6k+gW1VHY+YoGCwQVRAKts/I7/i7zCx13eB32TOMAVVie7XyetXYwZEnv+7x2m5lRZpevJu6T32c74aq8Enu9LT2H3aWURD7BApE4KqREAFl4pQ6N9TE6UBVgPWwF2+/2v7Gdmfu9Jxy5LvE2AQDEDYF7e72PcNFqpdEKoi6jx7GtP1mW/ktZiLVQM7Wc50eO82PEUfiQ+bglIiSi9QgThmZPukhPIvAlFDnzpGaNnycNcD98CdOlNk6qdekNHb/a9q3ZeRS8i3NRz/ueQANz7zj3r2/Nkla+rTtLP2e9wSV/68DI4X1Lf5VE46mlTIp4e8m5lSkj3ANpY22ySh7kelgLsev5Xn2M7/rn074HvS5j2xES3z+/7GGBO4P7/OeUwv/eWaSN5LNYaV3mLBHc56G/ady0SJOLP5imgX/LIMQIPDOe5ilIPOeRhWoGHpQBJmzdF6daDvuKj1xzta+okq5f+9l8oQdxaGPDXN21sPyVbybruFP2a7fLfm+xwcVPQX7aylH6wiTeRC2eLaQBDGjB5YGbJMIaHsR6yAjz9nG/sbd9g3+RTdb3nD5SvHAhHBIF+mWadQwIdDtK5wFDvs2rf62QrW49+hKWFol/vHxeZ2y3BISG30JFC3/IxuJR60xEyZuh02MFn193lIa6HrABtSm+Mnn0v5ZAI6WkqGz9jx9e4TNuE5DHx/e4TrND5rus36G2ylS3UCczyvabqHGZWexSQ0b+niMXRQfpRWoHqAaLTy3nhcysi5ZPlIa6HpAC7nf/tvey7PV97/+7ovri/nysBT8w+b2JKZ5C6wxrceP2G4QWyla4rrU5gUv8w7vcmvUzaCT0G0B5QrX2yFMVTn0rF1+0tRx10Tt1VHsJ6SApgqvkOXlqz9OZ93g6XueBuTrUZ3ugkE3B6N2ZsvV628lVKeqsJ/PYQbO1BMloG6f9COSI99GmEHiH2DSe1yw+JLvegFWC3c795rH2PZ85H+Nzkp3mnnFgA7S2CM99lbjiLyLtu3jhzs2zl65pNhIePd6vIWeSx3QPwyT2rKMAC6ZXDrUWh9eV8pANfeFb3oLuIHpQC7PaB27czQZ8kfbmHbrzptTac2aSzd+6NgW7MwwNuvOFH7dmytriuPkX/0nbyf58YTHSM+OXQ5jJl8dtc+2JSYAg8zi2CoUxn7nNuXScPYj0oBUh3/ehUU4Dt/CJJGuMRwqeT8ZCc05Q8JtDa7/YeBu7HrbS/sVIInku1BipvtvTu2720kSyVwIJK/7v1WQAPkN49aPYiAoKHnWe68qDAoQesALuf/a1DzNQfrnEJ96B3iX/h3gWEQvS1TvVaQPyL4tj6ppstD5a19WPrig16V0r6KmePz+WE/Xi73nrWcKGTZlNOpXVmkWME8oYD3zM+4IF+7gNSgF3P/vvHaGo2O9IXs/rw4cU5/iHcOh/Z6/2V9rO3XHc/deMpwz+StfUT11Un6xX2u73N+wTCIQRjPk+AoqpBLvXk0GNBJ9nWfnpKunC/M+t2D+QzH5ACpLTte0zoj+jr+hOWTwR7kzBVJKqA4RgmfX38cl9eNzP4bVlbP3Ndc4paNF8/3Y+vqz04EEa1BqhWoz5QQggsE6eAiqvu1NT8Bw/k8/5VBXjGef94sgl174B3g9OvTuvQPv9v+tw+LtGqEcUG5afoPbXJx/2kyVxr6/7rnlk9zn65b/aXK6mBEYE1Ij0M7FDAxLW6BegtAWcnH3rAWflN/9pn/UwFeMbZtx1pn3Is0jz3+OnHzTyDkmZyqn7wemQA6uQwu0362yupsWO5162b9W4r9h1tP999fUjImxQNtDqXGvrlq10eOTqRsmsEWu83Pv/08c+cN/hTFeAXLvj+swynPcXn1nlw57P44pItHoHw2MlQ5j506blM7vfffv3G9tOyth7Uuvokvcl+xldWZ9Pyucrp5U4Zj7JKPC9hbSXSQpYJFHMKS2ouPOC0usdP+5yfqAB7nfW9HevYkKXq19hQ6SP+voffmftzp+gBIR+qKzIZ0f4nFvQ9IF+0tu6/rt2oViHVN0gI2EWs8zZj0INkghjHtQmDgu2zj9fbo4+94Nz69J/0GfdTgKdf8A8z41TOsp2/vQ93SJOALwX0gzyfY9Em5t8HMIv2p2T+99c3zrZvlrX1sJYFhe+3X/S9zhvQCUHUU8QoElZ3A95u5jEA2cR4jaxieVQ3qh9//ln37fIvz38/BRjmbTeacHdRvxyKTzOYTOjsGzxjztv8NE8i8ifNS66/e/3g1Wtgz8KsqzfqSfar/vm8KloUjSZUrAlHAOY/96kCHmKPklhaH5PzzMf2O+PeJ88/948pwO7nfu+1dp4X9P36cyXc8PN9e4rtfA5JdFQiUj6fiGXf7JZG7zp2a2H3LNUqP2fxQK2XTCB1DUKxhP/v/QOvdetTapxvGGUYtxCPLbrNH7/gvPqo/rwTBXjGed99Sar12JTdfysbuuaBPrUHdeOafdmtfp92+ChX+UI7GhyxZePP/ZOsrQVdW16n4+s2pZfZb/0RH0MoPmY5iDUlgkWohiOJdZI8OIeAdDN0mT5lNKof7M9LBdj9vO/+vJn635F50C4vt+bYs6d6gftjaYxCg1ol7aHg+rnxbHvcls16r6ytRVvXbpQT7Mf+ryWQv0m/TfVYoMcI6iRejw3KodRBRy+y1z5nVlLJKNE9zvnuf1Zpd+E4zppav1ZaavyyN7j8cfLh/pxmmxoQ/7y3G3OvWYr6xI2bhquum2ea1787vf4nkzGE6FPxhReviLjPh/JUz8ty9ate+iVL2W4AyKBQBBmKAAABz0lEQVSW0qWD057nfv9gixSePJmEToDHyV2xuwPdE3cJ3t0agQcYSXLamvCXfm05Rd9uEnu5/d3Z22WvCdQJ5wKrBJWoTyMDKBKOpG/Lsdi9L07Fx7NUb1t1dy8e+TulI9yChPl3RbnN1OFlN67A6R2rZV23UT9h2/nfmuAv87qBOJtIHCGMUEDnEwqqxLQ9HpwONMc+eHwP5CT1qfUMAznQMtpXe2BHo0JR9LPjHw0OvX7jcNX18K20BULtlk36Ytu6bKmr4smZz6rsiVg1rrLugWENK15qeVxKRX4g/XV4Yh6v7/ZGYqaJxmQLDLIe2Sk2m8k/EXi1rK2pWYYavtekvI9J97oejO8zAwdjomYvfqFbTx7SDRbqDy7WCYQTbL15/Xq80p7DfFeUlF960ykzH5W1NZXrulP1lus26QtN4q83z30bc7ri81l6BNE7jv3aRqrj8ynoZ5157y8Vya+xgP9pHvmLD/RRvdmcyZaayiU3bVi/aDPr19bCr0MvqDO33yvHm7SfbfnBk+yppxqwvz2ajs0EXG253Xuu2UBrMbeeeXp9dE2jnUvN99y6cf23ZG2t+qWytrbq9fDbw9fWil5rCrCVrzUF2MrXPwMAAP//z9dnYQAAAAZJREFUAwCDZN+FnSK/OAAAAABJRU5ErkJggg=="
    )

    private static let antigravityOfficialImage: NSImage? = antigravityOfficialPNGData.flatMap { NSImage(data: $0) }

    private static func renderOfficialBrandIcon(for kind: T3ProviderKind, pointSize: CGFloat) -> NSImage {
        EntityIconUtils.renderBitmapIcon(pointSize: pointSize) { rect in
            let w = rect.width
            let r = w * 0.24
            let squircle = NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r)

            switch kind {
            case .agy:
                NSGraphicsContext.saveGraphicsState()
                squircle.addClip()
                if let official = antigravityOfficialImage {
                    let insetRect = rect.insetBy(dx: w * 0.04, dy: w * 0.04)
                    official.draw(in: insetRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                } else {
                    (NSColor(hex: "4285F4") ?? .systemBlue).setFill()
                    squircle.fill()
                }
                NSGraphicsContext.restoreGraphicsState()

            case .claude:
                (NSColor(hex: "D97757") ?? .systemOrange).setFill()
                squircle.fill()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: Self.claudeBurstSVGPath,
                            color: .white
                        ),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 256, height: 257),
                    in: rect.insetBy(dx: w * 0.14, dy: w * 0.14)
                )

            case .anthropicAPI:
                (NSColor(hex: "F4EFEA") ?? .white).setFill()
                squircle.fill()
                NSColor(hex: "D97757", alpha: 0.30)?.setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: "M17.3041 3.541h-3.6718l6.696 16.918H24Zm-10.6082 0L0 20.459h3.7442l1.3693-3.5527h7.0052l1.3693 3.5528h3.7442L10.5363 3.5409Zm-.3712 10.2232 2.2914-5.9456 2.2914 5.9456Z",
                            color: NSColor(hex: "D97757") ?? .systemOrange
                        ),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 24, height: 24),
                    in: rect.insetBy(dx: w * 0.16, dy: w * 0.16)
                )

            case .codex:
                (NSColor(hex: "18181B") ?? .black).setFill()
                squircle.fill()
                NSColor.white.withAlphaComponent(0.18).setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: Self.openAIBloomSVGPath,
                            color: .white,
                            evenOdd: true
                        ),
                    ],
                    viewBox: CGRect(x: 100, y: 100, width: 411, height: 411),
                    in: rect.insetBy(dx: w * 0.14, dy: w * 0.14)
                )

            case .openAIAPI:
                (NSColor(hex: "10A37F") ?? .systemTeal).setFill()
                squircle.fill()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: Self.openAIBloomSVGPath,
                            color: .white,
                            evenOdd: true
                        ),
                    ],
                    viewBox: CGRect(x: 100, y: 100, width: 411, height: 411),
                    in: rect.insetBy(dx: w * 0.14, dy: w * 0.14)
                )

            case .opencode:
                (NSColor(hex: "211E1E") ?? .black).setFill()
                squircle.fill()
                NSColor.white.withAlphaComponent(0.16).setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(d: "M24 32H8V16H24V32Z", color: NSColor(hex: "6E6A6A") ?? .gray),
                        SVGPathSpec(d: "M24 8H8V32H24V8ZM32 40H0V0H32V40Z", color: NSColor(hex: "F1ECEC") ?? .white, evenOdd: true),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 32, height: 40),
                    in: rect.insetBy(dx: w * 0.18, dy: w * 0.14)
                )

            case .pi:
                (NSColor(hex: "18181B") ?? .black).setFill()
                squircle.fill()
                NSColor.white.withAlphaComponent(0.18).setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: "M165.29 165.29H517.36V400H400V517.36H282.65V634.72H165.29ZM282.65 282.65V400H400V282.65Z",
                            color: NSColor(hex: "F5F5F5") ?? .white,
                            evenOdd: true
                        ),
                        SVGPathSpec(
                            d: "M517.36 400H634.72V634.72H517.36Z",
                            color: NSColor(hex: "F5F5F5") ?? .white
                        ),
                    ],
                    viewBox: CGRect(x: 165.29, y: 165.29, width: 469.43, height: 469.43),
                    in: rect.insetBy(dx: w * 0.18, dy: w * 0.18)
                )

            case .grok:
                (NSColor(hex: "0F0F0F") ?? .black).setFill()
                squircle.fill()
                NSColor.white.withAlphaComponent(0.18).setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: "M9.26905 15.284L17.2479 9.36086C17.6391 9.07047 18.1981 9.18374 18.3845 9.63478C19.3655 12.0135 18.9272 14.8721 16.9755 16.8349C15.0238 18.7976 12.3082 19.228 9.8261 18.2477L7.1146 19.5102C11.0037 22.1834 15.7263 21.5223 18.6774 18.5525C21.0182 16.1985 21.7432 12.9897 21.0653 10.0961L21.0714 10.1023C20.0884 5.85143 21.3131 4.15233 23.8218 0.677913C23.8812 0.595532 23.9406 0.513151 24 0.428711L20.6987 3.74866V3.73836L9.267 15.2861",
                            color: NSColor(hex: "F5F5F5") ?? .white
                        ),
                        SVGPathSpec(
                            d: "M7.62249 16.7237C4.83113 14.0422 5.3124 9.89222 7.69417 7.49905C9.45541 5.72786 12.341 5.00497 14.86 6.06768L17.5653 4.81138C17.0779 4.45714 16.4533 4.07613 15.7365 3.80839C12.4966 2.46764 8.6178 3.13492 5.98413 5.78141C3.45081 8.32904 2.65415 12.2463 4.02219 15.5889C5.04412 18.0871 3.36889 19.8541 1.68137 21.6377C1.08337 22.2699 0.483318 22.9022 0 23.5716L7.62045 16.7257",
                            color: NSColor(hex: "F5F5F5") ?? .white
                        ),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 24, height: 24),
                    in: rect.insetBy(dx: w * 0.14, dy: w * 0.14)
                )

            case .kiro:
                let tile = "M260 0H940A260 260 0 0 1 1200 260V940A260 260 0 0 1 940 1200H260A260 260 0 0 1 0 940V260A260 260 0 0 1 260 0Z"
                let ghost = "M398.554 818.914C316.315 1001.03 491.477 1046.74 620.672 940.156C658.687 1059.66 801.052 970.473 852.234 877.795C964.787 673.567 919.318 465.357 907.64 422.374C827.637 129.443 427.623 128.946 358.8 423.865C342.651 475.544 342.402 534.18 333.458 595.051C328.986 625.86 325.507 645.488 313.83 677.785C306.873 696.424 297.68 712.819 282.773 740.645C259.915 783.881 269.604 867.113 387.87 823.883L399.051 818.914H398.554Z"
                let leftEye = "M636.123 549.353C603.328 549.353 598.359 510.097 598.359 486.742C598.359 465.623 602.086 448.977 609.293 438.293C615.504 428.852 624.697 424.131 636.123 424.131C647.555 424.131 657.492 428.852 664.447 438.541C672.398 449.474 676.623 466.12 676.623 486.742C676.623 525.998 661.471 549.353 636.375 549.353H636.123Z"
                let rightEye = "M771.24 549.353C738.445 549.353 733.477 510.097 733.477 486.742C733.477 465.623 737.203 448.977 744.41 438.293C750.621 428.852 759.814 424.131 771.24 424.131C782.672 424.131 792.609 428.852 799.564 438.541C807.516 449.474 811.74 466.12 811.74 486.742C811.74 525.998 796.588 549.353 771.492 549.353H771.24Z"
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(d: tile + ghost + leftEye + rightEye, color: NSColor(hex: "9046FF") ?? .systemPurple, evenOdd: true),
                        SVGPathSpec(d: ghost, color: .white),
                        SVGPathSpec(d: leftEye, color: .black),
                        SVGPathSpec(d: rightEye, color: .black),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 1200, height: 1200),
                    in: rect
                )

            case .fx:
                (NSColor(hex: "18181B") ?? .black).setFill()
                squircle.fill()
                NSColor.white.withAlphaComponent(0.18).setStroke()
                squircle.lineWidth = max(1, w * 0.03)
                squircle.stroke()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: "M237.89 0C243.18 0 249.38 1.42 253.03 3.07L255.09 4.01L250.08 18.63L247.68 17.75C244.9 16.72 241.94 15.8 238.49 15.8C234.98 15.8 232.79 16.56 231.08 18.32C229.23 20.23 227.63 23.64 226.23 29.76L226.23 29.76L226.23 29.76L225.14 34.85H241.67L260.43 34.95L260.69 34.95L260.84 35.17L278.85 61.63L296.74 34.95H320.87L291.68 76.74L322.1 119.75H299.33L299.18 119.55L241.14 40.48L239.35 49.4H222.07L205.69 127.21C203.93 135.71 201.19 142.84 196.78 147.87C192.27 153.01 186.2 155.75 178.34 155.75C174.18 155.75 170.75 155.11 167.91 154.11L166.24 153.52V137.18L166.9 137.4L169.53 138.28C172.18 139.16 174.41 139.8 177.14 139.8C178.53 139.8 179.7 139.53 180.73 138.98C181.76 138.43 182.68 137.6 183.52 136.44C185.3 133.99 186.72 130.13 187.9 124.67L203.76 49.4H189.87L191.76 39.44L192.04 39.35L206.82 34.47L208.15 28.64C210.52 18.21 213.77 10.94 218.71 6.32C223.74 1.61 230.13 0 237.89 0ZM273.99 99.08L260.07 120.25H234.54L261 82.02L273.99 99.08Z",
                            color: NSColor(hex: "F5F5F5") ?? .white
                        ),
                    ],
                    viewBox: CGRect(x: 166.241, y: 0, width: 155.861, height: 156),
                    in: rect.insetBy(dx: w * 0.16, dy: w * 0.16)
                )

            case .codebuddy:
                NSGraphicsContext.saveGraphicsState()
                squircle.addClip()
                if let cgCtx = NSGraphicsContext.current?.cgContext,
                   let gradient = CGGradient(
                       colorsSpace: CGColorSpaceCreateDeviceRGB(),
                       colors: [
                           (NSColor(hex: "0052D9") ?? .systemBlue).cgColor,
                           (NSColor(hex: "366EF4") ?? .systemBlue).cgColor,
                           (NSColor(hex: "6B5CFF") ?? .systemIndigo).cgColor,
                       ] as CFArray,
                       locations: [0.0, 0.55, 1.0]
                   ) {
                    cgCtx.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: rect.minX, y: rect.maxY),
                        end: CGPoint(x: rect.maxX, y: rect.minY),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                } else {
                    (NSColor(hex: "0052D9") ?? .systemBlue).setFill()
                    squircle.fill()
                }
                NSGraphicsContext.restoreGraphicsState()
                SVGIconRenderer.draw(
                    paths: [
                        SVGPathSpec(
                            d: "M10.2 5.2L5.2 12L10.2 18.8H13.4L8.6 12L13.4 5.2H10.2ZM15.2 5.2L19.8 12L15.2 18.8H12.4L16.9 12L12.4 5.2H15.2Z",
                            color: .white
                        ),
                    ],
                    viewBox: CGRect(x: 0, y: 0, width: 24, height: 24),
                    in: rect.insetBy(dx: w * 0.14, dy: w * 0.14)
                )

            case .acpCustom:
                let fallback = EntityIconUtils.monogramNSImage(label: "ACP", seed: "acp-custom", pointSize: pointSize)
                fallback.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
        }
    }
}

private struct SVGPathSpec {
    let d: String
    let color: NSColor
    var evenOdd: Bool = false
}

private enum SVGIconRenderer {
    static func draw(paths: [SVGPathSpec], viewBox: CGRect, in targetRect: NSRect) {
        guard viewBox.width > 0, viewBox.height > 0, targetRect.width > 0, targetRect.height > 0,
              let cgCtx = NSGraphicsContext.current?.cgContext else {
            return
        }
        let scale = min(targetRect.width / viewBox.width, targetRect.height / viewBox.height)
        cgCtx.saveGState()
        cgCtx.translateBy(x: targetRect.midX, y: targetRect.midY)
        cgCtx.scaleBy(x: scale, y: -scale)
        cgCtx.translateBy(x: -viewBox.midX, y: -viewBox.midY)

        for spec in paths {
            let cgPath = parseCGPath(spec.d)
            cgCtx.addPath(cgPath)
            cgCtx.setFillColor(spec.color.cgColor)
            cgCtx.fillPath(using: spec.evenOdd ? .evenOdd : .winding)
        }
        cgCtx.restoreGState()
    }

    static func parseCGPath(_ d: String) -> CGPath {
        enum Token {
            case command(Character)
            case number(Double)
        }

        func tokenize(_ input: String) -> [Token] {
            var tokens: [Token] = []
            let scalars = Array(input.unicodeScalars)
            var i = 0
            while i < scalars.count {
                let u = scalars[i]
                if u == "," || u.properties.isWhitespace {
                    i += 1
                    continue
                }
                if (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122) {
                    tokens.append(.command(Character(u)))
                    i += 1
                    continue
                }
                if u == "-" || u == "+" || u == "." || (u.value >= 48 && u.value <= 57) {
                    let start = i
                    if u == "-" || u == "+" { i += 1 }
                    while i < scalars.count && scalars[i].value >= 48 && scalars[i].value <= 57 { i += 1 }
                    if i < scalars.count && scalars[i] == "." {
                        i += 1
                        while i < scalars.count && scalars[i].value >= 48 && scalars[i].value <= 57 { i += 1 }
                    }
                    if i < scalars.count && (scalars[i] == "e" || scalars[i] == "E") {
                        i += 1
                        if i < scalars.count && (scalars[i] == "-" || scalars[i] == "+") { i += 1 }
                        while i < scalars.count && scalars[i].value >= 48 && scalars[i].value <= 57 { i += 1 }
                    }
                    let slice = String(String.UnicodeScalarView(scalars[start..<i]))
                    if let val = Double(slice) {
                        tokens.append(.number(val))
                    }
                    continue
                }
                i += 1
            }
            return tokens
        }

        let tokens = tokenize(d)
        let path = CGMutablePath()
        var idx = 0
        var cmd: Character = "M"
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicCtrl: CGPoint?

        func nextNumber() -> Double? {
            guard idx < tokens.count, case .number(let val) = tokens[idx] else { return nil }
            idx += 1
            return val
        }

        func hasNumber() -> Bool {
            guard idx < tokens.count, case .number = tokens[idx] else { return false }
            return true
        }

        func appendArc(
            from p0: CGPoint,
            to p1: CGPoint,
            rx inRx: Double,
            ry inRy: Double,
            angleDeg: Double,
            largeArc: Bool,
            sweep: Bool
        ) {
            if p0 == p1 { return }
            var rx = abs(inRx)
            var ry = abs(inRy)
            if rx < 1e-6 || ry < 1e-6 {
                path.addLine(to: p1)
                return
            }
            let phi = angleDeg * .pi / 180.0
            let cosP = cos(phi)
            let sinP = sin(phi)
            let dx2 = Double(p0.x - p1.x) * 0.5
            let dy2 = Double(p0.y - p1.y) * 0.5
            let x1p = cosP * dx2 + sinP * dy2
            let y1p = -sinP * dx2 + cosP * dy2
            var rx2 = rx * rx
            var ry2 = ry * ry
            let x1p2 = x1p * x1p
            let y1p2 = y1p * y1p
            let lambda = x1p2 / rx2 + y1p2 / ry2
            if lambda > 1.0 {
                let s = sqrt(lambda)
                rx *= s
                ry *= s
                rx2 = rx * rx
                ry2 = ry * ry
            }
            let denom = rx2 * y1p2 + ry2 * x1p2
            guard denom > 1e-12 else {
                path.addLine(to: p1)
                return
            }
            let num = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
            let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(num / denom)
            let cxp = coef * (rx * y1p / ry)
            let cyp = coef * (-ry * x1p / rx)
            let cx = cosP * cxp - sinP * cyp + Double(p0.x + p1.x) * 0.5
            let cy = sinP * cxp + cosP * cyp + Double(p0.y + p1.y) * 0.5

            func vecAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
                let dot = ux * vx + uy * vy
                let len = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
                guard len > 1e-12 else { return 0 }
                let clamped = max(-1.0, min(1.0, dot / len))
                let sign = (ux * vy - uy * vx) < 0 ? -1.0 : 1.0
                return sign * acos(clamped)
            }

            let theta1 = vecAngle(1.0, 0.0, (x1p - cxp) / rx, (y1p - cyp) / ry)
            var dTheta = vecAngle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
            if !sweep && dTheta > 0 { dTheta -= 2.0 * .pi }
            if sweep && dTheta < 0 { dTheta += 2.0 * .pi }

            let segCount = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
            let delta = dTheta / Double(segCount)
            let alpha = (4.0 / 3.0) * tan(delta * 0.25)

            for s in 0..<segCount {
                let t1 = theta1 + Double(s) * delta
                let t2 = theta1 + Double(s + 1) * delta
                let c1x = cos(t1) - alpha * sin(t1)
                let c1y = sin(t1) + alpha * cos(t1)
                let c2x = cos(t2) + alpha * sin(t2)
                let c2y = sin(t2) - alpha * cos(t2)
                let ex = cos(t2)
                let ey = sin(t2)

                func map(_ px: Double, _ py: Double) -> CGPoint {
                    let sx = px * rx
                    let sy = py * ry
                    return CGPoint(
                        x: cx + cosP * sx - sinP * sy,
                        y: cy + sinP * sx + cosP * sy
                    )
                }
                path.addCurve(to: map(ex, ey), control1: map(c1x, c1y), control2: map(c2x, c2y))
            }
        }

        while idx < tokens.count {
            if case .command(let nextCmd) = tokens[idx] {
                cmd = nextCmd
                idx += 1
                if cmd == "Z" || cmd == "z" {
                    path.closeSubpath()
                    current = subpathStart
                    lastCubicCtrl = nil
                    continue
                }
            }
            if !hasNumber() { continue }

            switch cmd {
            case "M", "m":
                guard let x = nextNumber(), let y = nextNumber() else { break }
                let dest = cmd == "m" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.move(to: dest)
                current = dest
                subpathStart = dest
                lastCubicCtrl = nil
                cmd = (cmd == "m") ? "l" : "L"

            case "L", "l":
                guard let x = nextNumber(), let y = nextNumber() else { break }
                let dest = cmd == "l" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: dest)
                current = dest
                lastCubicCtrl = nil

            case "H", "h":
                guard let x = nextNumber() else { break }
                let dest = CGPoint(x: cmd == "h" ? current.x + x : x, y: current.y)
                path.addLine(to: dest)
                current = dest
                lastCubicCtrl = nil

            case "V", "v":
                guard let y = nextNumber() else { break }
                let dest = CGPoint(x: current.x, y: cmd == "v" ? current.y + y : y)
                path.addLine(to: dest)
                current = dest
                lastCubicCtrl = nil

            case "C", "c":
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { break }
                let c1 = cmd == "c" ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = cmd == "c" ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let dest = cmd == "c" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: dest, control1: c1, control2: c2)
                lastCubicCtrl = c2
                current = dest

            case "S", "s":
                guard let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { break }
                let c1: CGPoint = {
                    if let prev = lastCubicCtrl {
                        return CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                    }
                    return current
                }()
                let c2 = cmd == "s" ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let dest = cmd == "s" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: dest, control1: c1, control2: c2)
                lastCubicCtrl = c2
                current = dest

            case "Q", "q":
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { break }
                let ctrl = cmd == "q" ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let dest = cmd == "q" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: dest, control: ctrl)
                current = dest
                lastCubicCtrl = nil

            case "A", "a":
                guard let rx = nextNumber(), let ry = nextNumber(),
                      let xRot = nextNumber(),
                      let largeFlag = nextNumber(), let sweepFlag = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { break }
                let dest = cmd == "a" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                appendArc(
                    from: current,
                    to: dest,
                    rx: rx,
                    ry: ry,
                    angleDeg: xRot,
                    largeArc: largeFlag != 0,
                    sweep: sweepFlag != 0
                )
                current = dest
                lastCubicCtrl = nil

            default:
                _ = nextNumber()
                lastCubicCtrl = nil
            }
        }
        return path
    }
}

// MARK: - SwiftUI Provider & Project Icon Views

struct ProviderIconView: View {
    var instance: ProviderInstanceConfig?
    var kind: T3ProviderKind
    var size: CGFloat = 14

    private var iconService: ProviderIconService { .shared }

    var body: some View {
        let img = iconService.iconNSImage(for: instance, kind: kind, size: size)
        Image(nsImage: img)
            .resizable()
            .interpolation(.high)
            .frame(width: UI.s(size), height: UI.s(size))
            .accessibilityHidden(true)
    }
}

struct ProjectAvatarView: View {
    var name: String
    var repoPath: String?
    var customIconData: Data?
    var size: CGFloat = 20

    var body: some View {
        let img = EntityIconUtils.projectMenuNSImage(
            name: name,
            repoPath: repoPath,
            customIconData: customIconData,
            pointSize: size
        )
        Image(nsImage: img)
            .resizable()
            .interpolation(.high)
            .frame(width: UI.s(size), height: UI.s(size))
            .accessibilityHidden(true)
    }
}

// MARK: - Aligned Checkmark Menu Building Blocks

/// Renders a SwiftUI `Menu` choice row backed by AppKit `NSMenuItem.state` + `NSMenuItem.image`
/// so checkmarks and leading icons occupy dedicated uniform columns across every row.
struct AlignedMenuChoiceRow<Icon: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Toggle(isOn: Binding(
            get: { isSelected },
            set: { _ in action() }
        )) {
            Label {
                Text(title)
            } icon: {
                icon()
            }
        }
    }
}

/// Text-only aligned checkmark row inside SwiftUI `Menu` (reserves AppKit checkmark gutter evenly).
struct AlignedMenuPlainChoiceRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Toggle(isOn: Binding(
            get: { isSelected },
            set: { _ in action() }
        )) {
            Text(title)
        }
    }
}

// MARK: - Unified Provider & Model Menu (Composer, Settings AI Tasks, AI Grouping)

/// Shared reasoning / thinking effort picker reused across the Agent composer, UnifiedProviderModelPicker,
/// and Agent Settings defaults panel so option menus, symbols, and labels stay consistent.
struct UnifiedReasoningEffortPicker: View {
    enum LabelStyle {
        case composerCapsule
        case settingsRow(showLeadingIcon: Bool = true, fixedWidth: CGFloat? = nil)
        case compactCard
    }

    var choices: [(value: String, label: String)]
    var currentValue: String?
    var autoOptionTitle: String? = nil
    var autoLabelFallback: String = L("Auto", "自动")
    var showIconsInMenu: Bool = true
    var style: LabelStyle = .settingsRow()
    var tooltip: String = L("Reasoning / Thought Level", "思考 / 推理深度")
    var onSelect: (String?) -> Void

    static func symbolName(for value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none":
            return "nosign"
        case "minimal", "min":
            return "circle.dotted"
        case "low":
            return "tortoise"
        case "medium", "med":
            return "brain"
        case "high":
            return "bolt.fill"
        case "xhigh", "very_high", "very-high", "veryhigh", "max":
            return "sparkles"
        default:
            return "brain"
        }
    }

    private var normalizedCurrentValue: String? {
        guard let raw = ProviderInstanceConfig.nonEmpty(currentValue) else { return nil }
        return choices.first(where: { $0.value.caseInsensitiveCompare(raw) == .orderedSame })?.value ?? raw
    }

    private var currentDisplayLabel: String {
        guard let active = normalizedCurrentValue else {
            return autoLabelFallback
        }
        return AgentModelDisplayHelpers.friendlyReasoningLabel(
            active,
            fallback: choices.first(where: { $0.value.caseInsensitiveCompare(active) == .orderedSame })?.label
        )
    }

    var body: some View {
        Group {
            if isComposerCapsuleStyle {
                ComposerHoverMenu(
                    isIconOnly: false,
                    horizontalFixedSize: isHorizontalFixedSize,
                    tooltip: tooltip
                ) {
                    menuItems
                } label: {
                    pickerLabel
                }
            } else {
                Menu {
                    menuItems
                } label: {
                    pickerLabel
                        .contentShape(RoundedRectangle(cornerRadius: nonCapsuleCornerRadius, style: .continuous))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: isHorizontalFixedSize, vertical: true)
                .difHelp(tooltip)
            }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        if let autoOptionTitle {
            if showIconsInMenu {
                AlignedMenuChoiceRow(
                    title: autoOptionTitle,
                    isSelected: normalizedCurrentValue == nil
                ) {
                    onSelect(nil)
                } icon: {
                    Image(systemName: "brain")
                }
            } else {
                AlignedMenuPlainChoiceRow(
                    title: autoOptionTitle,
                    isSelected: normalizedCurrentValue == nil
                ) {
                    onSelect(nil)
                }
            }
            Divider()
        }

        ForEach(choices, id: \.value) { choice in
            let isSelected = normalizedCurrentValue?.caseInsensitiveCompare(choice.value) == .orderedSame
            if showIconsInMenu {
                AlignedMenuChoiceRow(
                    title: choice.label,
                    isSelected: isSelected
                ) {
                    onSelect(choice.value)
                } icon: {
                    Image(systemName: Self.symbolName(for: choice.value))
                }
            } else {
                AlignedMenuPlainChoiceRow(
                    title: choice.label,
                    isSelected: isSelected
                ) {
                    onSelect(choice.value)
                }
            }
        }
    }

    private var nonCapsuleCornerRadius: CGFloat {
        if case .compactCard = style { return 5.5 }
        return 6
    }

    private var isComposerCapsuleStyle: Bool {
        if case .composerCapsule = style { return true }
        return false
    }

    private var isHorizontalFixedSize: Bool {
        switch style {
        case .composerCapsule, .compactCard:
            return true
        case .settingsRow(_, let fixedWidth):
            return fixedWidth == nil
        }
    }

    @ViewBuilder
    private var pickerLabel: some View {
        switch style {
        case .composerCapsule:
            HStack(spacing: 4) {
                Image(systemName: "brain")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                Text(currentDisplayLabel)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
            }

        case .settingsRow(let showLeadingIcon, let fixedWidth):
            HStack(spacing: fixedWidth != nil ? 6 : 4) {
                if showLeadingIcon {
                    Image(systemName: "brain")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(normalizedCurrentValue != nil ? Color.difAccent : Color.difText2)
                }
                Text(currentDisplayLabel)
                    .font(.ui(size: fixedWidth != nil ? 11.5 : 11, weight: fixedWidth != nil ? .regular : .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                if fixedWidth != nil {
                    Spacer(minLength: 4)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: fixedWidth != nil ? 9.5 : 8.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, fixedWidth != nil ? 9 : 8)
            .frame(width: fixedWidth, height: fixedWidth != nil ? UI.s(24) : nil)
            .frame(minHeight: fixedWidth == nil ? UI.s(24) : nil)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: fixedWidth != nil ? 0.75 : 1)
            )

        case .compactCard:
            HStack(spacing: 4) {
                Image(systemName: "brain")
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(normalizedCurrentValue != nil ? Color.difAccent : Color.difText2)
                Text(currentDisplayLabel)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 7)
            .frame(minHeight: UI.s(23))
            .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(Color.difChip))
            .overlay(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 1)
            )
        }
    }
}

/// Shared menu helper rendering `[Provider Icon] [Custom/Resolved Model Display Name]` pills and
/// consistent aligned checkmark submenus across Agent Composer, Settings AI Tasks, Thread Auto-Title, and AI Grouping.
struct UnifiedProviderModelPicker: View {
    enum LabelStyle {
        case capsule
        case settingsRow
        case compactCard
    }

    enum PickerMode {
        case combined
        case modelOnly
    }

    var selection: ModelSelection
    var instances: [ProviderInstanceConfig]
    var availableModels: [ProviderModelDescriptor]
    var availableProviders: [ProviderHealthStatus]
    var style: LabelStyle = .settingsRow
    var pickerMode: PickerMode = .combined
    var isRefreshing: Bool = false
    var showRefreshButton: Bool = true
    var showReasoningPicker: Bool = true
    var followDefaultTitle: String? = nil
    var isFollowingDefault: Bool = false
    var onSelectFollowDefault: (() -> Void)? = nil
    var fixedWidth: CGFloat? = nil
    var showProviderPrefixInSummary: Bool = false
    var tooltipOverride: String? = nil
    var onSelect: (ModelSelection) -> Void
    var onRefresh: (() -> Void)? = nil
    var onManageProviders: (() -> Void)? = nil

    private var iconService: ProviderIconService { .shared }

    nonisolated static func resolveBaseDescriptor(
        provider: T3ProviderKind,
        modelID: String?,
        availableModels: [ProviderModelDescriptor]
    ) -> ProviderModelDescriptor? {
        let scoped = availableModels.filter { $0.provider == provider }
        let baseModels = AgentModelDisplayHelpers.baseModels(from: scoped, selectedModelID: nil)
        return AgentModelDisplayHelpers.matchingBaseDescriptor(
            selectedID: modelID,
            provider: provider,
            baseModels: baseModels,
            rawAvailableModels: scoped
        ) ?? baseModels.first(where: \.isDefault) ?? baseModels.first
    }

    var body: some View {
        let enabledInstances = instances.filter(\.isEnabled)
        let activeInstance = resolveActiveInstance(in: enabledInstances)
        let resolvedDescriptor = resolveBaseDescriptor()
        let labelText = resolvePillModelLabel(activeInstance: activeInstance)
        let tooltipText = tooltipOverride ?? resolveFullTooltip(activeInstance: activeInstance, modelDisplay: labelText)
        let reasoningChoices = resolveReasoningChoices(descriptor: resolvedDescriptor)

        HStack(spacing: 6) {
            if style == .capsule {
                ComposerHoverMenu(
                    isIconOnly: false,
                    horizontalFixedSize: true,
                    tooltip: tooltipText
                ) {
                    menuContent(enabledInstances: enabledInstances)
                } label: {
                    pillLabel(activeInstance: activeInstance, title: labelText)
                }
            } else {
                Menu {
                    menuContent(enabledInstances: enabledInstances)
                } label: {
                    pillLabel(activeInstance: activeInstance, title: labelText)
                        .contentShape(RoundedRectangle(cornerRadius: style == .compactCard ? 5.5 : 6, style: .continuous))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .difHelp(tooltipText)
            }

            if showReasoningPicker && !isFollowingDefault && !reasoningChoices.isEmpty {
                reasoningMenu(descriptor: resolvedDescriptor, choices: reasoningChoices)
            }

            if showRefreshButton, let onRefresh {
                ZStack {
                    IconButton(
                        symbol: "arrow.clockwise",
                        help: L("Refresh model list", "刷新模型列表"),
                        size: style == .compactCard ? 11 : 11.5
                    ) {
                        onRefresh()
                    }
                    .opacity(isRefreshing ? 0 : 1)
                    .disabled(isRefreshing)
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                            .frame(width: UI.s(22), height: UI.s(22))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func reasoningMenu(
        descriptor: ProviderModelDescriptor?,
        choices: [(value: String, label: String)]
    ) -> some View {
        let currentEffort = AgentModelDisplayHelpers.resolvedReasoningEffort(for: selection, descriptor: descriptor)
        UnifiedReasoningEffortPicker(
            choices: choices,
            currentValue: currentEffort,
            autoOptionTitle: L("Auto (Default)", "自动（默认）"),
            autoLabelFallback: L("Auto", "自动"),
            showIconsInMenu: true,
            style: style == .compactCard ? .compactCard : .settingsRow(showLeadingIcon: true, fixedWidth: nil)
        ) { nextEffort in
            var updated = AgentModelDisplayHelpers.normalizedBaseSelection(selection, availableModels: availableModels)
            updated.reasoningEffort = nextEffort
            if let optID = AgentModelDisplayHelpers.thinkingOption(in: descriptor)?.id {
                updated.options.removeAll { $0.optionID == optID }
                if let nextEffort {
                    updated.options.append(ProviderOptionSelection(optionID: optID, value: nextEffort))
                }
            }
            onSelect(updated)
        }
    }

    private func resolveBaseDescriptor() -> ProviderModelDescriptor? {
        Self.resolveBaseDescriptor(
            provider: selection.provider,
            modelID: selection.modelID,
            availableModels: availableModels
        )
    }

    private func resolveReasoningChoices(descriptor: ProviderModelDescriptor?) -> [(value: String, label: String)] {
        AgentModelDisplayHelpers.reasoningChoices(for: descriptor, provider: selection.provider)
    }

    @ViewBuilder
    private func pillLabel(activeInstance: ProviderInstanceConfig?, title: String) -> some View {
        switch style {
        case .capsule:
            HStack(spacing: 5) {
                if pickerMode == .combined {
                    leadingIcon(activeInstance: activeInstance, size: 13)
                }
                Text(title)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: UI.s(178), alignment: .leading)

        case .settingsRow:
            HStack(spacing: 6) {
                leadingIcon(activeInstance: activeInstance, size: fixedWidth != nil ? 13 : 14)
                Text(title)
                    .font(.ui(size: 11.5, weight: fixedWidth != nil ? .regular : .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(fixedWidth != nil ? .middle : .tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: fixedWidth != nil ? 9.5 : 9, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 9)
            .frame(width: fixedWidth, height: fixedWidth != nil ? UI.s(24) : nil)
            .frame(minWidth: fixedWidth == nil ? UI.s(210) : nil, maxWidth: fixedWidth == nil ? UI.s(265) : nil, minHeight: fixedWidth == nil ? UI.s(24) : nil)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: fixedWidth != nil ? 0.75 : 1)
            )

        case .compactCard:
            HStack(spacing: 5) {
                leadingIcon(activeInstance: activeInstance, size: 13)
                Text(title)
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: UI.s(23), alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(Color.difChip))
            .overlay(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func leadingIcon(activeInstance: ProviderInstanceConfig?, size: CGFloat) -> some View {
        if isFollowingDefault {
            Image(systemName: "sparkles")
                .font(.ui(size: 11))
                .foregroundStyle(Color.difAccent)
        } else {
            ProviderIconView(instance: activeInstance, kind: selection.provider, size: size)
        }
    }

    @ViewBuilder
    private func menuContent(enabledInstances: [ProviderInstanceConfig]) -> some View {
        let configuredLoaded = !instances.isEmpty
        let kindsToShow: [T3ProviderKind] = configuredLoaded
            ? T3ProviderKind.allCases.filter { kind in enabledInstances.contains(where: { $0.kind == kind }) }
            : T3ProviderKind.allCases

        if let followDefaultTitle, let onSelectFollowDefault {
            AlignedMenuChoiceRow(
                title: followDefaultTitle,
                isSelected: isFollowingDefault
            ) {
                onSelectFollowDefault()
            } icon: {
                Image(systemName: "sparkles")
            }
            Divider()
        }

        if let onRefresh {
            Button {
                onRefresh()
            } label: {
                Label(L("Refresh Providers & Models", "刷新 Provider 与模型"), systemImage: "arrow.clockwise")
            }
        }
        if let onManageProviders {
            Button {
                onManageProviders()
            } label: {
                Label(L("Manage Providers & Instances…", "管理 Providers 与实例…"), systemImage: "slider.horizontal.3")
            }
        }
        if onRefresh != nil || onManageProviders != nil {
            Divider()
        }

        if pickerMode == .modelOnly {
            let kind = selection.provider
            let activeInstance = resolveActiveInstance(in: enabledInstances)
            let rawModels = availableModels.filter { $0.provider == kind }
            let baseModels = AgentModelDisplayHelpers.baseModels(from: rawModels, selectedModelID: nil)
            let mergedModels = AgentModelDisplayHelpers.mergedModels(
                for: activeInstance,
                kind: kind,
                baseModels: baseModels
            )

            let isAuto = selection.modelID == nil
            let defaultModelName = mergedModels.first(where: \.isDefault).map {
                activeInstance?.modelDisplayNames[$0.id] ?? $0.name
            }
            let autoTitle = defaultModelName.map {
                L("Auto (\($0))", "自动（\($0)）")
            } ?? L("Auto (Default)", "自动（默认）")

            AlignedMenuChoiceRow(
                title: autoTitle,
                isSelected: isAuto
            ) {
                onSelect(ModelSelection(provider: kind, instanceID: activeInstance?.id, modelID: nil))
            } icon: {
                Image(systemName: "sparkles")
            }

            if !mergedModels.isEmpty {
                Divider()
                ForEach(mergedModels, id: \.id) { model in
                    let isModelSelected = AgentModelDisplayHelpers.isModelMatch(
                        model,
                        selectedID: selection.modelID,
                        availableModels: rawModels
                    )
                    let displayName = activeInstance?.modelDisplayNames[model.id] ?? model.name
                    AlignedMenuChoiceRow(
                        title: displayName,
                        isSelected: isModelSelected
                    ) {
                        var next = AgentModelDisplayHelpers.selectionPreservingEffort(
                            for: model,
                            provider: kind,
                            previous: selection,
                            previousDescriptor: resolveBaseDescriptor()
                        )
                        next.instanceID = activeInstance?.id
                        onSelect(next)
                    } icon: {
                        Image(nsImage: iconService.iconNSImage(for: activeInstance, kind: kind, size: 16))
                    }
                }
            } else {
                Text(L("No models available", "暂无可用模型"))
            }
        } else if kindsToShow.isEmpty {
            Text(L("No enabled providers. Enable one in Provider Settings.", "没有启用的 Provider，请先在设置中启用。"))
        } else {
            ForEach(kindsToShow) { kind in
                let kindInstances = enabledInstances.filter { $0.kind == kind }
                let rawModels = availableModels.filter { $0.provider == kind }
                let baseModels = AgentModelDisplayHelpers.baseModels(from: rawModels, selectedModelID: nil)

                if kindInstances.count > 1 {
                    let isKindSelected = !isFollowingDefault && selection.provider == kind
                    Menu {
                        ForEach(kindInstances) { instance in
                            let health = availableProviders.first(where: { $0.instanceID == instance.id })
                                ?? availableProviders.first(where: { $0.provider == kind })
                            instanceMenuEntry(
                                instance: instance,
                                kind: kind,
                                baseModels: baseModels,
                                health: health,
                                isSelectedInstance: isKindSelected && (selection.instanceID == nil || selection.instanceID == instance.id)
                            )
                        }
                    } label: {
                        Label {
                            Text(isKindSelected ? "\(kind.displayName) ✓" : kind.displayName)
                        } icon: {
                            Image(nsImage: iconService.iconNSImage(for: kindInstances.first, kind: kind, size: 16))
                        }
                    }
                } else {
                    let singleInstance = kindInstances.first
                    let instID = singleInstance?.id
                    let health = instID.flatMap { id in availableProviders.first(where: { $0.instanceID == id }) }
                        ?? availableProviders.first(where: { $0.provider == kind })
                    let isSelectedInstance = !isFollowingDefault
                        && selection.provider == kind
                        && (selection.instanceID == nil || instID == nil || selection.instanceID == instID)
                    instanceMenuEntry(
                        instance: singleInstance,
                        kind: kind,
                        baseModels: baseModels,
                        health: health,
                        isSelectedInstance: isSelectedInstance
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func instanceMenuEntry(
        instance: ProviderInstanceConfig?,
        kind: T3ProviderKind,
        baseModels: [ProviderModelDescriptor],
        health: ProviderHealthStatus?,
        isSelectedInstance: Bool
    ) -> some View {
        let instModels = AgentModelDisplayHelpers.mergedModels(
            for: instance,
            kind: kind,
            baseModels: baseModels
        )
        let instLabel = instance?.label ?? kind.displayName
        let providerNSImage = iconService.iconNSImage(for: instance, kind: kind, size: 16)
        let installedSuffix = (health != nil && health?.isInstalled == false && !kind.isHTTPAPI)
            ? L(" (Not installed)", "（未安装）") : ""

        if instModels.isEmpty {
            AlignedMenuChoiceRow(
                title: instLabel + installedSuffix,
                isSelected: isSelectedInstance && selection.modelID == nil
            ) {
                onSelect(ModelSelection(
                    provider: kind,
                    instanceID: instance?.id,
                    modelID: nil,
                    reasoningEffort: selection.provider == kind ? selection.reasoningEffort : nil,
                    options: selection.provider == kind ? selection.options : []
                ))
            } icon: {
                Image(nsImage: providerNSImage)
            }
        } else {
            let activeTitle = isSelectedInstance ? "\(instLabel) ✓" : instLabel
            Menu {
                let defaultDesc = instModels.first(where: \.isDefault)
                let autoTitle = defaultDesc.map { L("Auto (\($0.name))", "默认（\($0.name)）") }
                    ?? L("Auto (Default)", "自动（默认模型）")
                AlignedMenuChoiceRow(
                    title: autoTitle,
                    isSelected: isSelectedInstance && selection.modelID == nil
                ) {
                    onSelect(ModelSelection(
                        provider: kind,
                        instanceID: instance?.id,
                        modelID: nil,
                        reasoningEffort: selection.provider == kind ? selection.reasoningEffort : nil,
                        options: selection.provider == kind ? selection.options : []
                    ))
                } icon: {
                    Image(nsImage: providerNSImage)
                }

                Divider()

                ForEach(instModels) { model in
                    let matched = AgentModelDisplayHelpers.isModelMatch(
                        model,
                        selectedID: selection.modelID,
                        availableModels: availableModels
                    )
                    let menuTitle: String = {
                        var parts = [model.name]
                        if let rate = model.formattedCreditMultiplier {
                            parts.append(rate)
                        }
                        if let promo = model.promotionLabel, !promo.isEmpty {
                            parts.append(promo)
                        }
                        return parts.joined(separator: " · ")
                    }()
                    AlignedMenuChoiceRow(
                        title: menuTitle,
                        isSelected: isSelectedInstance && matched
                    ) {
                        let basePrevious = AgentModelDisplayHelpers.normalizedBaseSelection(
                            selection,
                            availableModels: availableModels
                        )
                        var updated = AgentModelDisplayHelpers.selectionPreservingEffort(
                            for: model,
                            provider: kind,
                            previous: basePrevious,
                            previousDescriptor: availableModels.first(where: { $0.id == basePrevious.modelID && $0.provider == selection.provider })
                        )
                        updated.instanceID = instance?.id
                        onSelect(AgentModelDisplayHelpers.normalizedBaseSelection(updated, availableModels: availableModels))
                    } icon: {
                        Image(nsImage: providerNSImage)
                    }
                }
            } label: {
                Label {
                    Text(activeTitle + installedSuffix)
                } icon: {
                    Image(nsImage: providerNSImage)
                }
            }
        }
    }

    private func resolveActiveInstance(in enabledInstances: [ProviderInstanceConfig]) -> ProviderInstanceConfig? {
        if let instanceID = selection.instanceID,
           let match = instances.first(where: { $0.id == instanceID && $0.kind == selection.provider }) {
            return match
        }
        return enabledInstances.first(where: { $0.kind == selection.provider })
            ?? instances.first(where: { $0.kind == selection.provider })
    }

    private func resolvePillModelLabel(activeInstance: ProviderInstanceConfig?) -> String {
        if isFollowingDefault, let followDefaultTitle {
            return followDefaultTitle
        }
        let instancePrefix = showProviderPrefixInSummary
            ? "\(activeInstance?.label ?? selection.provider.displayName) · "
            : ""
        if let resolved = AgentModelDisplayHelpers.resolvedModelDisplayName(
            for: selection,
            instance: activeInstance,
            availableModels: availableModels
        ) {
            return instancePrefix + resolved
        }
        if showProviderPrefixInSummary {
            return instancePrefix + L("Default", "默认")
        }
        let baseModels = AgentModelDisplayHelpers.baseModels(
            from: availableModels.filter { $0.provider == selection.provider },
            selectedModelID: nil
        )
        let instModels = AgentModelDisplayHelpers.mergedModels(
            for: activeInstance,
            kind: selection.provider,
            baseModels: baseModels
        )
        if let defaultDesc = instModels.first(where: \.isDefault) ?? instModels.first {
            return L("Auto (\(defaultDesc.name))", "自动（\(defaultDesc.name)）")
        }
        return L("Auto (Default)", "自动（默认）")
    }

    private func resolveFullTooltip(activeInstance: ProviderInstanceConfig?, modelDisplay: String) -> String {
        let providerLabel = activeInstance?.label ?? selection.provider.displayName
        if let modelID = ProviderInstanceConfig.nonEmpty(selection.modelID), modelID != modelDisplay {
            return "\(providerLabel) · \(modelDisplay) (\(modelID))"
        }
        return "\(providerLabel) · \(modelDisplay)"
    }
}

/// SwiftUI view rendering crisp brand glyphs (Gemini sparkle, Claude burst, etc.) at `size`pt.
struct ProviderQuotaBrandGlyphView: View {
    let brand: ProviderQuotaIconBrand
    var size: CGFloat = 12

    var body: some View {
        Image(nsImage: ProviderIconService.shared.quotaBrandNSImage(for: brand, size: size))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

struct UnifiedProviderPicker: View {
    var selection: ModelSelection
    var instances: [ProviderInstanceConfig]
    var availableModels: [ProviderModelDescriptor]
    var onSelect: (ModelSelection) -> Void
    var onRefresh: (() -> Void)? = nil
    var onManageProviders: (() -> Void)? = nil

    private var iconService: ProviderIconService { .shared }

    private func resolveActiveInstance(in enabledInstances: [ProviderInstanceConfig]) -> ProviderInstanceConfig? {
        if let instanceID = selection.instanceID,
           let matched = enabledInstances.first(where: { $0.id == instanceID && $0.kind == selection.provider }) {
            return matched
        }
        return enabledInstances.first(where: { $0.kind == selection.provider })
    }

    var body: some View {
        let enabledInstances = instances.filter(\.isEnabled)
        let activeInstance = resolveActiveInstance(in: enabledInstances)
        let configuredLoaded = !instances.isEmpty
        let kindsToShow: [T3ProviderKind] = configuredLoaded
            ? T3ProviderKind.allCases.filter { kind in enabledInstances.contains(where: { $0.kind == kind }) }
            : T3ProviderKind.allCases
        let activeName = activeInstance?.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (activeInstance?.label ?? selection.provider.displayName)
            : selection.provider.displayName

        ComposerHoverMenu(
            isIconOnly: true,
            horizontalFixedSize: true,
            tooltip: "\(L("Provider", "服务商")): \(activeName)"
        ) {
            if let onRefresh {
                Button {
                    onRefresh()
                } label: {
                    Label(L("Refresh Providers & Models", "刷新 Provider 与模型"), systemImage: "arrow.clockwise")
                }
            }
            if let onManageProviders {
                Button {
                    onManageProviders()
                } label: {
                    Label(L("Manage Providers & Instances…", "管理 Providers 与实例…"), systemImage: "slider.horizontal.3")
                }
            }
            if onRefresh != nil || onManageProviders != nil {
                Divider()
            }

            if kindsToShow.isEmpty {
                Text(L("No enabled providers. Enable one in Provider Settings.", "没有启用的 Provider，请先在设置中启用。"))
            } else {
                ForEach(kindsToShow) { kind in
                    let kindInstances = enabledInstances.filter { $0.kind == kind }
                    if kindInstances.isEmpty {
                        let isSelected = selection.provider == kind
                        AlignedMenuChoiceRow(title: kind.displayName, isSelected: isSelected) {
                            selectProvider(kind: kind, instance: nil)
                        } icon: {
                            Image(nsImage: iconService.iconNSImage(for: nil, kind: kind, size: 16))
                        }
                    } else {
                        ForEach(kindInstances) { instance in
                            let isSelected = selection.provider == kind
                                && (selection.instanceID == nil || selection.instanceID == instance.id)
                            let label = instance.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? kind.displayName
                                : instance.label
                            AlignedMenuChoiceRow(title: label, isSelected: isSelected) {
                                selectProvider(kind: kind, instance: instance)
                            } icon: {
                                Image(nsImage: iconService.iconNSImage(for: instance, kind: kind, size: 16))
                            }
                        }
                    }
                }
            }
        } label: {
            ProviderIconView(instance: activeInstance, kind: selection.provider, size: 13.5)
        }
    }

    private func selectProvider(kind: T3ProviderKind, instance: ProviderInstanceConfig?) {
        let rawModels = availableModels.filter { $0.provider == kind }
        let baseModels = AgentModelDisplayHelpers.baseModels(from: rawModels, selectedModelID: nil)
        let mergedModels = AgentModelDisplayHelpers.mergedModels(
            for: instance,
            kind: kind,
            baseModels: baseModels
        )
        let defaultModel = mergedModels.first(where: \.isDefault) ?? mergedModels.first
        let previousDescriptor = UnifiedProviderModelPicker.resolveBaseDescriptor(
            provider: selection.provider,
            modelID: selection.modelID,
            availableModels: availableModels
        )
        var next: ModelSelection
        if let defaultModel {
            next = AgentModelDisplayHelpers.selectionPreservingEffort(
                for: defaultModel,
                provider: kind,
                previous: selection,
                previousDescriptor: previousDescriptor
            )
            next.instanceID = instance?.id
        } else {
            next = ModelSelection(provider: kind, instanceID: instance?.id, modelID: nil)
        }
        onSelect(next)
    }
}

/// Capsule-styled hover `Menu` for the composer toolbar so padding, height, and hit shape stay inside
/// the menu label and the entire pill area responds to clicks instead of shrinking to the inner text bounds.
struct ComposerHoverMenu<MenuContent: View, LabelContent: View>: View {
    var isIconOnly: Bool = false
    var horizontalFixedSize: Bool = true
    var tooltip: String? = nil
    @ViewBuilder var content: () -> MenuContent
    @ViewBuilder var label: () -> LabelContent

    @State private var isHovered = false

    var body: some View {
        Menu {
            content()
        } label: {
            label()
                .padding(.horizontal, isIconOnly ? 0 : 6.5)
                .frame(width: isIconOnly ? UI.s(24) : nil, height: UI.s(24))
                .background(
                    Capsule()
                        .fill(isHovered ? Color.difText.opacity(0.11) : Color.clear)
                        .allowsHitTesting(false)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(isHovered ? Color.difText.opacity(0.22) : Color.clear, lineWidth: 0.85)
                        .allowsHitTesting(false)
                )
                .liquidGlassControl(.neutral, in: Capsule(), isVisible: isHovered, interactive: false)
                .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: horizontalFixedSize, vertical: true)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .difHelp(tooltip)
    }
}

extension T3ProviderKind {
    var isHTTPAPI: Bool {
        self == .openAIAPI || self == .anthropicAPI
    }
}

private extension NSColor {
    convenience init?(difHex hex: String, alpha: CGFloat = 1.0) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    convenience init?(hex: String, alpha: CGFloat = 1.0) {
        self.init(difHex: hex, alpha: alpha)
    }
}
