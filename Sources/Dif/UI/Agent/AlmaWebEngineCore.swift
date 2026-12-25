import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import WebKit

// MARK: - Weak WKScriptMessageHandler Proxy

/// Prevents retain cycles between `WKUserContentController` and Swift coordinators.
final class AlmaWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Local Image & Attachment URL Scheme Handler (`dif-asset://`)

/// Thread-safe registry mapping chat attachment IDs and allowed local image paths for `dif-asset://` requests.
final class AlmaWebAssetRegistry: @unchecked Sendable {
    static let shared = AlmaWebAssetRegistry()

    private let lock = NSLock()
    private var attachmentImages: [String: (data: Data, mimeType: String)] = [:]
    private var attachmentThumbnails: [String: (data: Data, mimeType: String)] = [:]
    private var attachmentOrder: [String] = []
    private let maxAttachments = 256

    private init() {}

    func registerAttachmentImage(id: UUID, data: Data?, filePath: String?, mimeType: String?) {
        let key = id.uuidString
        let resolvedData: Data?
        if let data, !data.isEmpty {
            resolvedData = data
        } else if let filePath, !filePath.isEmpty,
                  let diskData = try? Data(contentsOf: URL(fileURLWithPath: filePath), options: .mappedIfSafe),
                  !diskData.isEmpty {
            resolvedData = diskData
        } else {
            resolvedData = nil
        }
        guard let resolvedData else { return }
        let resolvedMime: String = {
            if let mimeType, !mimeType.isEmpty { return mimeType }
            if let filePath, let ut = UTType(filenameExtension: URL(fileURLWithPath: filePath).pathExtension),
               let mime = ut.preferredMIMEType {
                return mime
            }
            return Self.sniffImageMimeType(resolvedData) ?? "image/png"
        }()

        lock.lock()
        attachmentImages[key] = (resolvedData, resolvedMime)
        if let idx = attachmentOrder.firstIndex(of: key) {
            attachmentOrder.remove(at: idx)
        }
        attachmentOrder.append(key)
        while attachmentOrder.count > maxAttachments {
            let evicted = attachmentOrder.removeFirst()
            attachmentImages.removeValue(forKey: evicted)
            let prefix = "\(evicted)|"
            attachmentThumbnails.keys.filter { $0.hasPrefix(prefix) }.forEach {
                attachmentThumbnails.removeValue(forKey: $0)
            }
        }
        lock.unlock()
    }

    func attachmentData(forID id: String, maxPixelSize: Int? = nil) -> (data: Data, mimeType: String)? {
        guard let maxPixelSize, maxPixelSize > 0 else {
            lock.lock()
            defer { lock.unlock() }
            return attachmentImages[id]
        }
        let thumbKey = "\(id)|\(maxPixelSize)"
        lock.lock()
        if let cached = attachmentThumbnails[thumbKey] {
            lock.unlock()
            return cached
        }
        let source = attachmentImages[id]
        lock.unlock()
        guard let source else { return nil }

        let downsampled = Self.downsampleImageData(source.data, mimeType: source.mimeType, maxPixelSize: maxPixelSize) ?? source
        lock.lock()
        if attachmentImages[id] != nil {
            attachmentThumbnails[thumbKey] = downsampled
        }
        lock.unlock()
        return downsampled
    }

    nonisolated private static func downsampleImageData(
        _ data: Data,
        mimeType: String,
        maxPixelSize: Int
    ) -> (data: Data, mimeType: String)? {
        guard !mimeType.contains("gif"), !mimeType.contains("svg") else { return nil }
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? Int,
           let ph = props[kCGImagePropertyPixelHeight] as? Int,
           max(pw, ph) <= maxPixelSize {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data, "image/png")
    }

    nonisolated static func attachmentURLString(for id: UUID, maxPixelSize: Int? = nil) -> String {
        if let maxPixelSize, maxPixelSize > 0 {
            return "dif-asset://attachment?id=\(id.uuidString)&maxpx=\(maxPixelSize)"
        }
        return "dif-asset://attachment?id=\(id.uuidString)"
    }

    nonisolated static func localFileURLString(for path: String) -> String {
        var comps = URLComponents()
        comps.scheme = "dif-asset"
        comps.host = "local"
        comps.queryItems = [URLQueryItem(name: "path", value: path)]
        return comps.string ?? ""
    }

    nonisolated static func sniffImageMimeType(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.count >= 12,
           bytes[0...3] == [0x52, 0x49, 0x46, 0x46],
           bytes[8...11] == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        if let head = String(data: data.prefix(256), encoding: .utf8)?.lowercased(),
           head.contains("<svg") {
            return "image/svg+xml"
        }
        return nil
    }
}

/// Serves `dif-asset://` image requests directly inside `WKWebView` without base64 bloat.
final class AlmaWebAssetSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    private struct TaskBox: @unchecked Sendable {
        let id: ObjectIdentifier
        let task: any WKURLSchemeTask
        init(_ task: any WKURLSchemeTask) {
            self.id = ObjectIdentifier(task)
            self.task = task
        }
    }

    private let activeTasksLock = NSLock()
    nonisolated(unsafe) private var activeTaskIDs: Set<ObjectIdentifier> = []

    private static let allowedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "tiff", "tif", "heic", "heif", "ico", "avif"
    ]

    @MainActor
    private static var symbolPNGCache: [String: Data] = [:]
    @MainActor
    private static var cachedSymbolStylesheetCSS: String? = nil

    nonisolated private func registerActiveTask(_ id: ObjectIdentifier) {
        activeTasksLock.lock()
        activeTaskIDs.insert(id)
        activeTasksLock.unlock()
    }

    nonisolated private func consumeActiveTask(_ id: ObjectIdentifier) -> Bool {
        activeTasksLock.lock()
        let existed = activeTaskIDs.remove(id) != nil
        activeTasksLock.unlock()
        return existed
    }

    nonisolated private func deliverResponse(_ box: TaskBox, url: URL, data: Data, mimeType: String) {
        if Thread.isMainThread {
            guard consumeActiveTask(box.id) else { return }
            Self.respond(box.task, url: url, data: data, mimeType: mimeType)
        } else {
            DispatchQueue.main.async { [self, box] in
                guard consumeActiveTask(box.id) else { return }
                Self.respond(box.task, url: url, data: data, mimeType: mimeType)
            }
        }
    }

    nonisolated private func deliverFailure(_ box: TaskBox, error: NSError) {
        if Thread.isMainThread {
            guard consumeActiveTask(box.id) else { return }
            box.task.didFailWithError(error)
        } else {
            DispatchQueue.main.async { [self, box] in
                guard consumeActiveTask(box.id) else { return }
                box.task.didFailWithError(error)
            }
        }
    }

    nonisolated static func symbolCSSClassName(name: String, weightName: String) -> String {
        let safeName = name.map { ch -> Character in
            (ch.isLetter || ch.isNumber) ? ch : "-"
        }
        return "sf-i-\(String(safeName))-\(weightName)"
    }

    @MainActor
    static func symbolMaskStylesheetCSS() -> String {
        if let cachedSymbolStylesheetCSS { return cachedSymbolStylesheetCSS }
        let specs: [(String, CGFloat, String)] = [
            ("brain", 12.5, "semibold"),
            ("brain", 10.5, "semibold"),
            ("magnifyingglass", 12.0, "semibold"),
            ("pencil.line", 12.0, "semibold"),
            ("terminal", 12.0, "semibold"),
            ("wrench.and.screwdriver", 12.0, "semibold"),
            ("doc.text", 12.0, "semibold"),
            ("globe", 12.0, "semibold"),
            ("photo.fill", 10.5, "semibold"),
            ("chevron.down", 10.5, "medium"),
            ("chevron.down", 9.0, "semibold"),
            ("chevron.up", 10.5, "medium"),
            ("chevron.right", 10.5, "medium"),
            ("chevron.right", 9.5, "bold"),
            ("clock.arrow.circlepath", 11.5, "medium"),
            ("clock.arrow.trianglehead.counterclockwise.rotate.90", 11.0, "semibold"),
            ("arrow.left.arrow.right", 11.0, "medium"),
            ("arrow.triangle.2.circlepath", 11.0, "medium"),
            ("doc.text", 11.0, "medium"),
            ("doc.on.clipboard", 11.0, "medium"),
            ("doc.text.magnifyingglass", 10.5, "semibold"),
            ("quote.opening", 10.5, "medium"),
            ("text.bubble", 10.5, "medium"),
            ("bubble.left.and.bubble.right", 11.0, "medium"),
            ("chevron.left.forwardslash.chevron.right", 11.0, "medium"),
            ("text.alignleft", 11.0, "medium"),
            ("doc.on.doc", 11.0, "medium"),
            ("checkmark", 11.0, "medium"),
            ("arrow.uturn.backward", 11.0, "medium"),
            ("arrow.branch", 11.0, "medium"),
            ("clock", 11.0, "medium"),
            ("doc.badge.gearshape", 11.5, "medium"),
            ("quote.bubble", 11.0, "medium"),
            ("info.circle", 11.5, "medium"),
            ("point.3.connected.trianglepath.dotted", 12.0, "medium"),
            ("checkmark.circle.fill", 12.0, "medium"),
            ("xmark.circle.fill", 11.5, "medium"),
            ("exclamationmark.circle.fill", 11.5, "medium"),
            ("exclamationmark.triangle.fill", 12.5, "medium"),
            ("slash.circle", 12.0, "medium"),
            ("clock.fill", 12.0, "medium"),
            ("hand.raised", 12.0, "semibold"),
            ("hand.raised.fill", 13.0, "medium"),
            ("hand.raised.slash.fill", 12.0, "semibold"),
            ("questionmark.bubble.fill", 12.5, "medium"),
            ("questionmark.bubble.fill", 12.0, "semibold"),
            ("checkmark.shield.fill", 13.0, "medium"),
            ("checkmark.shield.fill", 12.0, "semibold"),
        ]
        var css = ""
        css.reserveCapacity(specs.count * 640)
        for (name, pt, weight) in specs {
            guard let png = renderSFSymbolPNG(name: name, pointSize: pt, weightName: weight) else { continue }
            let cls = symbolCSSClassName(name: name, weightName: weight)
            let b64 = png.base64EncodedString()
            css += ".\(cls){-webkit-mask-image:url('data:image/png;base64,\(b64)');mask-image:url('data:image/png;base64,\(b64)');}\n"
        }
        cachedSymbolStylesheetCSS = css
        return css
    }

    @MainActor
    static func renderSFSymbolPNG(name: String, pointSize: CGFloat, weightName: String) -> Data? {
        guard !name.isEmpty else { return nil }
        let cacheKey = "\(name)|\(String(format: "%.1f", Double(pointSize)))|\(weightName)"
        if let cached = symbolPNGCache[cacheKey] { return cached }
        let weight: NSFont.Weight = switch weightName {
        case "bold": .bold
        case "semibold": .semibold
        case "regular": .regular
        case "light": .light
        default: .medium
        }
        let config = NSImage.SymbolConfiguration(pointSize: max(8, pointSize), weight: weight)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let ptSize = base.size
        guard ptSize.width > 0, ptSize.height > 0 else { return nil }
        let boxSide = max(ceil(ptSize.width), ceil(ptSize.height), ceil(pointSize) + 2)
        let scale = 3
        let pxSide = max(1, Int(boxSide) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxSide,
            pixelsHigh: pxSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: boxSide, height: boxSide)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor.clear.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
            let drawRect = NSRect(
                x: (boxSide - ptSize.width) * 0.5,
                y: (boxSide - ptSize.height) * 0.5,
                width: ptSize.width,
                height: ptSize.height
            )
            base.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        if symbolPNGCache.count > 256 { symbolPNGCache.removeAll(keepingCapacity: true) }
        symbolPNGCache[cacheKey] = png
        return png
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let box = TaskBox(urlSchemeTask)
        registerActiveTask(box.id)

        guard let url = urlSchemeTask.request.url,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))
            return
        }

        switch url.host {
        case "attachment":
            let id = comps.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            let maxPx = comps.queryItems?.first(where: { $0.name == "maxpx" })?.value.flatMap(Int.init)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if let hit = AlmaWebAssetRegistry.shared.attachmentData(forID: id, maxPixelSize: maxPx) {
                    deliverResponse(box, url: url, data: hit.data, mimeType: hit.mimeType)
                } else {
                    deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                }
            }

        case "local":
            let rawPath = comps.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
            guard !rawPath.isEmpty else {
                deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                return
            }
            let fileURL = URL(fileURLWithPath: rawPath).standardizedFileURL
            let ext = fileURL.pathExtension.lowercased()
            guard Self.allowedImageExtensions.contains(ext) else {
                deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
                    deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                    return
                }
                let mime = UTType(filenameExtension: ext)?.preferredMIMEType
                    ?? AlmaWebAssetRegistry.sniffImageMimeType(data)
                    ?? "application/octet-stream"
                deliverResponse(box, url: url, data: data, mimeType: mime)
            }

        case "symbol":
            let name = comps.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
            let pt = CGFloat(Double(comps.queryItems?.first(where: { $0.name == "size" })?.value ?? "12") ?? 12)
            let weightName = comps.queryItems?.first(where: { $0.name == "weight" })?.value ?? "medium"
            if Thread.isMainThread {
                let data = MainActor.assumeIsolated {
                    Self.renderSFSymbolPNG(name: name, pointSize: pt, weightName: weightName)
                }
                if let data {
                    deliverResponse(box, url: url, data: data, mimeType: "image/png")
                } else {
                    deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                }
            } else {
                Task { @MainActor [self] in
                    if let data = Self.renderSFSymbolPNG(name: name, pointSize: pt, weightName: weightName) {
                        deliverResponse(box, url: url, data: data, mimeType: "image/png")
                    } else {
                        deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                    }
                }
            }

        default:
            deliverFailure(box, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorUnsupportedURL))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        _ = consumeActiveTask(ObjectIdentifier(urlSchemeTask))
    }

    nonisolated private static func respond(_ task: any WKURLSchemeTask, url: URL, data: Data, mimeType: String) {
        let response = URLResponse(
            url: url,
            mimeType: mimeType,
            expectedContentLength: data.count,
            textEncodingName: mimeType.hasPrefix("text/") || mimeType == "image/svg+xml" ? "utf-8" : nil
        )
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
}

// MARK: - Copy as Markdown Action Responder Protocol & Shared UI Helpers

@MainActor
@objc protocol AlmaMarkdownCopyActionResponder: AnyObject {
    @objc optional func copyAsMarkdown(_ sender: Any?)
}

@MainActor
enum AlmaMarkdownCopyUI {
    static func makeMenuItem(target: AnyObject?) -> NSMenuItem {
        let item = NSMenuItem(
            title: L("Copy as Markdown", "复制为 Markdown"),
            action: #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)),
            keyEquivalent: "c"
        )
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = target
        item.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: nil)
        return item
    }
}

/// Shared floating-pill icon button for "Copy as Markdown" with transient green checkmark feedback
/// that automatically resets on selection change or view disappearance.
struct AlmaCopyAsMarkdownPillButton<ResetID: Equatable>: View {
    let resetID: ResetID
    var verticalPadding: CGFloat = 4
    let onCopy: (@escaping @MainActor (Bool) -> Void) -> Void

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>? = nil

    var body: some View {
        Button {
            onCopy { ok in
                guard ok else { return }
                resetTask?.cancel()
                copied = true
                resetTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.richtext")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                .padding(.horizontal, 8)
                .padding(.vertical, verticalPadding)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .difHelp(L("Copy as Markdown (⌥⌘C)", "复制为 Markdown (⌥⌘C)"))
        .onChange(of: resetID) { _, _ in
            resetTask?.cancel()
            resetTask = nil
            copied = false
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            copied = false
        }
    }
}

// MARK: - Subclass of WKWebView with Native Keyboard Scroll & Context Menu Integration

/// `WKWebView` tailored for DiffCode's Markdown previews and Agent timelines:
/// - Transparent background matching `Color.difWindow`
/// - Preserves `AlmaScrollKeyboardSupport` (`Space`, `Shift+Space`, `Ctrl+F/B/D/U`, `gg`, `G`)
/// - Merges app-specific `NSMenuItem`s into WebKit's native right-click menu
@MainActor
final class AlmaWKWebView: WKWebView, AlmaMarkdownCopyActionResponder {
    var contextMenuItemsProvider: (() -> [NSMenuItem])?
    var contextMenuItemsForEventProvider: ((NSEvent) -> [NSMenuItem])?
    var onContextMenuClosed: (() -> Void)?
    var onKeyboardScrollAction: ((AlmaScrollKeyAction) -> Void)?
    var interceptKeyboardScrollAction: ((AlmaScrollKeyAction) -> Bool)?
    var onUserScrollWheel: (() -> Void)?
    var hasCopyableMarkdownSelection: (() -> Bool)?
    var copySelectionAsMarkdownHandler: (() -> Void)?
    private var ggKeyState = AlmaGGKeySequenceState()

    private static let sharedAssetSchemeHandler = AlmaWebAssetSchemeHandler()

    static func makeSharedConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(sharedAssetSchemeHandler, forURLScheme: "dif-asset")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        return config
    }

    init(frame: CGRect = .zero, userContentController: WKUserContentController) {
        let config = Self.makeSharedConfiguration()
        userContentController.addUserScript(WKUserScript(
            source: Self.smoothScrollScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        userContentController.addUserScript(WKUserScript(
            source: AlmaWebSelectionMarkdownSerializer.scriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController = userContentController
        super.init(frame: frame, configuration: config)
        setValue(false, forKey: "drawsBackground")
        allowsMagnification = false
        allowsBackForwardNavigationGestures = false
    }

    static var smoothScrollScriptSourceForTesting: String { smoothScrollScriptSource }

    private static let smoothScrollScriptSource: String = """
    (function(){
        if (window.__difSmoothScrollTo) return;
        window.__difIsProgrammaticScrolling = false;
        let activeRaf = 0;
        let activeDestY = 0;
        let activeIsBottom = false;
        let activeCachedMaxTop = 0;
        let activeLastBottomMeasureAt = 0;
        let activeDoneCb = null;
        let activeCancelCb = null;
        let activeProgressCb = null;
        let cancelListeners = null;

        function setJumpingClass(on) {
            const root = document.documentElement;
            if (!root) return;
            if (on) root.classList.add('dif-jumping');
            else root.classList.remove('dif-jumping');
        }

        function clearCancelListeners() {
            if (!cancelListeners) return;
            window.removeEventListener('wheel', cancelListeners.wheelFn, true);
            window.removeEventListener('mousedown', cancelListeners.pointerFn, true);
            window.removeEventListener('touchstart', cancelListeners.pointerFn, true);
            cancelListeners = null;
        }

        function cancelActiveScroll(fromUser) {
            const wasJumping = !!window.__difIsProgrammaticScrolling;
            if (activeRaf) {
                cancelAnimationFrame(activeRaf);
                activeRaf = 0;
            }
            activeIsBottom = false;
            window.__difIsProgrammaticScrolling = false;
            setJumpingClass(false);
            clearCancelListeners();
            activeDoneCb = null;
            activeProgressCb = null;
            const cancelCb = activeCancelCb;
            activeCancelCb = null;
            if (cancelCb) cancelCb(!!fromUser);
            if (fromUser) {
                if (window.__difTimeline && window.__difTimeline.onUserCancelledScroll) {
                    window.__difTimeline.onUserCancelledScroll();
                }
                if (window.__difOnSmoothScrollSettled) {
                    window.__difOnSmoothScrollSettled(true);
                }
            } else if (wasJumping && window.__difOnSmoothScrollSettled) {
                window.__difOnSmoothScrollSettled(true);
            }
        }

        function clampY(y) {
            const maxTop = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
            return Math.max(0, Math.min(maxTop, y));
        }

        window.__difCancelSmoothScroll = function() {
            cancelActiveScroll(false);
        };

        window.__difSmoothScrollTo = function(targetY, animated, options) {
            options = options || {};
            const isBottom = !!options.isBottom;
            const reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
            cancelActiveScroll(false);

            const vpH = window.innerHeight || 0;
            activeCachedMaxTop = Math.max(0, document.documentElement.scrollHeight - vpH);
            const dest0 = isBottom ? activeCachedMaxTop : Math.max(0, Math.min(activeCachedMaxTop, targetY));

            if (!animated || reduceMotion || document.hidden) {
                window.scrollTo({ top: dest0, behavior: 'auto' });
                if (options.onDone) options.onDone();
                if (window.__difOnSmoothScrollSettled) window.__difOnSmoothScrollSettled();
                return;
            }

            const startY = window.scrollY || 0;
            const initialDist = Math.abs(dest0 - startY);
            if (initialDist < 1) {
                window.scrollTo({ top: dest0, behavior: 'auto' });
                if (options.onDone) options.onDone();
                if (window.__difOnSmoothScrollSettled) window.__difOnSmoothScrollSettled();
                return;
            }

            activeDestY = dest0;
            activeIsBottom = isBottom;
            activeDoneCb = options.onDone || null;
            activeCancelCb = options.onCancel || null;
            activeProgressCb = options.onProgress || null;
            window.__difIsProgrammaticScrolling = true;
            setJumpingClass(true);
            if (window.__difPausePrewarm) window.__difPausePrewarm();
            if (window.__difOnProgrammaticScrollStart) window.__difOnProgrammaticScrollStart();

            const isShortStep = initialDist <= 160 && !isBottom;
            const useEaseOut = isShortStep || options.easing === 'out';
            const customDur = (typeof options.durationMs === 'number' && options.durationMs > 0) ? options.durationMs : 0;
            const maxDurCap = (typeof options.maxDurationMs === 'number' && options.maxDurationMs > 0) ? options.maxDurationMs : 1150;
            const duration = customDur > 0
                ? customDur
                : (isShortStep
                    ? 130
                    : Math.min(maxDurCap, Math.max(260, 220 + Math.sqrt(initialDist) * 3.8)));
            let logicalElapsed = 0;
            let lastNow = performance.now();
            activeLastBottomMeasureAt = lastNow;

            const onWheelInput = function(e) {
                if (isBottom && e && typeof e.deltaY === 'number' && e.deltaY >= -0.5) return;
                cancelActiveScroll(true);
            };
            const onPointerInput = function() { cancelActiveScroll(true); };
            cancelListeners = { wheelFn: onWheelInput, pointerFn: onPointerInput };
            window.addEventListener('wheel', onWheelInput, { capture: true, passive: true });
            window.addEventListener('mousedown', onPointerInput, { capture: true, passive: true });
            window.addEventListener('touchstart', onPointerInput, { capture: true, passive: true });

            function step(now) {
                const rawDt = Math.max(0, now - lastNow);
                lastNow = now;
                logicalElapsed += Math.min(50, rawDt);
                const t = Math.min(1, logicalElapsed / duration);
                const ease = useEaseOut
                    ? (1 - Math.pow(1 - t, 3))
                    : (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
                if (activeIsBottom && (t >= 1 || (now - activeLastBottomMeasureAt) >= 120)) {
                    activeCachedMaxTop = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
                    activeLastBottomMeasureAt = now;
                }
                const liveDest = activeIsBottom ? activeCachedMaxTop : dest0;
                activeDestY = liveDest;
                const nextY = startY + (liveDest - startY) * ease;
                window.scrollTo({ top: nextY, behavior: 'auto' });
                if (window.__difOnSmoothScrollStep) window.__difOnSmoothScrollStep();
                if (activeProgressCb) activeProgressCb(t, ease);
                if (t < 1) {
                    activeRaf = requestAnimationFrame(step);
                } else {
                    activeRaf = 0;
                    activeIsBottom = false;
                    window.__difIsProgrammaticScrolling = false;
                    setJumpingClass(false);
                    clearCancelListeners();
                    const finalDest = options.isBottom
                        ? Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0))
                        : clampY(targetY);
                    window.scrollTo({ top: finalDest, behavior: 'auto' });
                    const cb = activeDoneCb;
                    activeDoneCb = null;
                    activeCancelCb = null;
                    activeProgressCb = null;
                    if (cb) cb();
                    if (window.__difOnSmoothScrollSettled) window.__difOnSmoothScrollSettled();
                }
            }
            activeRaf = requestAnimationFrame(step);
        };

        window.__difRefreshSmoothScrollBottom = function() {
            if (activeIsBottom) {
                activeCachedMaxTop = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
                activeLastBottomMeasureAt = performance.now();
            }
        };

        window.__difSmoothScrollBy = function(deltaY, animated) {
            const base = activeRaf ? activeDestY : (window.scrollY || 0);
            window.__difSmoothScrollTo(base + deltaY, animated !== false);
        };

        window.__difSmoothScrollToBottom = function(animated) {
            window.__difSmoothScrollTo(0, animated !== false, { isBottom: true });
        };

        window.__difSmoothScrollXBy = function(deltaX, animated) {
            if (!deltaX) return;
            const behavior = (animated === false || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches))
                ? 'auto'
                : 'smooth';
            function canScrollX(el) {
                if (!el || el.scrollWidth <= el.clientWidth + 1) return false;
                const maxLeft = el.scrollWidth - el.clientWidth;
                return deltaX > 0 ? el.scrollLeft < maxLeft - 1 : el.scrollLeft > 1;
            }
            const docEl = document.scrollingElement || document.documentElement;
            if (docEl && canScrollX(docEl)) {
                window.scrollBy({ left: deltaX, behavior: behavior });
                return;
            }
            const hovered = document.querySelectorAll(':hover');
            for (let i = hovered.length - 1; i >= 0; i--) {
                let cur = hovered[i];
                while (cur && cur !== document.body && cur !== document.documentElement) {
                    if (canScrollX(cur)) {
                        const ov = getComputedStyle(cur).overflowX;
                        if (ov === 'auto' || ov === 'scroll') {
                            cur.scrollBy({ left: deltaX, behavior: behavior });
                            return;
                        }
                    }
                    cur = cur.parentElement;
                }
            }
            const vpH = window.innerHeight || 0;
            const candidates = document.querySelectorAll('.md-table-wrap, .md-code-pre, .md-mermaid-body, pre');
            for (let i = 0; i < candidates.length; i++) {
                const el = candidates[i];
                if (!canScrollX(el)) continue;
                const r = el.getBoundingClientRect();
                if (r.bottom > 0 && r.top < vpH) {
                    el.scrollBy({ left: deltaX, behavior: behavior });
                    return;
                }
            }
        };

        // Incremental offscreen CoreText glyph shaping + SVG layout + image decoding pre-warmer.
        // Runs in <= 3.5ms background slices when idle and yields immediately during any scroll/jump.
        let prewarmTimer = 0;
        let prewarmResumeTimer = 0;
        let prewarmGen = 0;
        let prewarmSelector = '';
        const warmedElements = (typeof WeakSet === 'function') ? new WeakSet() : null;

        function clearPrewarmTimers() {
            if (prewarmTimer) { clearTimeout(prewarmTimer); prewarmTimer = 0; }
            if (prewarmResumeTimer) { clearTimeout(prewarmResumeTimer); prewarmResumeTimer = 0; }
        }

        window.__difPausePrewarm = function(resumeAfterIdle) {
            prewarmGen++;
            clearPrewarmTimers();
            if (resumeAfterIdle && prewarmSelector) {
                prewarmResumeTimer = setTimeout(function(){
                    prewarmResumeTimer = 0;
                    if (!window.__difIsProgrammaticScrolling && !document.hidden) {
                        window.__difSchedulePrewarm(prewarmSelector);
                    }
                }, 420);
            }
        };

        window.addEventListener('wheel', function(){ window.__difPausePrewarm(true); }, { capture: true, passive: true });

        function resolveOutwardOrder(nodes) {
            const total = nodes.length;
            if (!total) return [];
            const vpCenterY = (window.innerHeight || 0) * 0.5;
            let lo = 0;
            let hi = total - 1;
            let anchorIdx = total - 1;
            while (lo <= hi) {
                const mid = (lo + hi) >> 1;
                const r = nodes[mid].getBoundingClientRect();
                if (r.bottom < vpCenterY) {
                    lo = mid + 1;
                    anchorIdx = mid;
                } else if (r.top > vpCenterY) {
                    hi = mid - 1;
                    anchorIdx = mid;
                } else {
                    anchorIdx = mid;
                    break;
                }
            }
            const ordered = [];
            ordered.push(nodes[anchorIdx]);
            const preferUpward = anchorIdx >= Math.max(0, total - 4);
            let up = anchorIdx - 1;
            let down = anchorIdx + 1;
            while (up >= 0 || down < total) {
                if (preferUpward) {
                    for (let k = 0; k < 2 && up >= 0; k++, up--) {
                        ordered.push(nodes[up]);
                    }
                    if (down < total) {
                        ordered.push(nodes[down++]);
                    }
                } else {
                    if (up >= 0) ordered.push(nodes[up--]);
                    if (down < total) ordered.push(nodes[down++]);
                }
            }
            return ordered;
        }

        window.__difSchedulePrewarm = function(rowSelector) {
            if (!rowSelector) return;
            prewarmSelector = rowSelector;
            const myGen = ++prewarmGen;
            clearPrewarmTimers();
            if (document.hidden || window.__difIsProgrammaticScrolling) return;

            const rawNodes = Array.from(document.querySelectorAll(rowSelector));
            const nodes = resolveOutwardOrder(rawNodes);
            const imgs = Array.from(document.querySelectorAll('img'));
            let imgIdx = 0;
            let rowIdx = 0;
            const range = document.createRange ? document.createRange() : null;

            function stepWarm() {
                prewarmTimer = 0;
                if (myGen !== prewarmGen || document.hidden || window.__difIsProgrammaticScrolling) return;

                let decodedThisTick = 0;
                while (imgIdx < imgs.length && decodedThisTick < 4) {
                    const img = imgs[imgIdx++];
                    if (warmedElements && warmedElements.has(img)) continue;
                    if (warmedElements) warmedElements.add(img);
                    if (img && typeof img.decode === 'function') {
                        img.decode().catch(function(){});
                    }
                    decodedThisTick++;
                }

                const sliceStart = performance.now();
                let warmedCount = 0;
                while (rowIdx < nodes.length && (performance.now() - sliceStart) < 3.5 && warmedCount < 14) {
                    const el = nodes[rowIdx++];
                    if (!el || !el.isConnected) continue;
                    if (warmedElements && warmedElements.has(el)) continue;
                    if (warmedElements) warmedElements.add(el);
                    try {
                        if (range) {
                            range.selectNodeContents(el);
                            range.getClientRects();
                        }
                        const svgs = el.querySelectorAll ? el.querySelectorAll('svg') : [];
                        for (let s = 0; s < svgs.length; s++) {
                            if (typeof svgs[s].getBBox === 'function') svgs[s].getBBox();
                        }
                    } catch (_) {}
                    warmedCount++;
                }

                if (imgIdx < imgs.length || rowIdx < nodes.length) {
                    prewarmTimer = setTimeout(stepWarm, 10);
                }
            }

            prewarmTimer = setTimeout(stepWarm, 35);
        };
    })();
    """

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func copySelectionAsMarkdown(completion: (@MainActor (Bool) -> Void)? = nil) {
        let js = "(function(){ return (window.__difSelectionToMarkdown && window.__difSelectionToMarkdown()) || ''; })();"
        evaluateJavaScript(js) { value, _ in
            let raw = (value as? String) ?? ""
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completion?(false)
                return
            }
            AgentSnapshotClipboard.copyText(raw)
            completion?(true)
        }
    }

    @objc func copyAsMarkdown(_ sender: Any?) {
        if let handler = copySelectionAsMarkdownHandler {
            handler()
        } else {
            copySelectionAsMarkdown()
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)) {
            return hasCopyableMarkdownSelection?() ?? true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let copyIndex = menu.items.firstIndex { item in
            item.action == #selector(NSText.copy(_:))
                || item.identifier?.rawValue == "WKMenuItemIdentifierCopy"
        }
        let hasSelection = (copyIndex != nil) || (hasCopyableMarkdownSelection?() == true)
        if hasSelection {
            let mdItem = AlmaMarkdownCopyUI.makeMenuItem(target: self)
            if let copyIndex {
                menu.insertItem(mdItem, at: copyIndex + 1)
            } else {
                menu.insertItem(mdItem, at: 0)
            }
        }
        let extraItems = contextMenuItemsForEventProvider?(event) ?? contextMenuItemsProvider?() ?? []
        guard !extraItems.isEmpty else { return }
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        for item in extraItems {
            menu.addItem(item)
        }
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        onContextMenuClosed?()
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.1 || abs(event.deltaY) > 0.01 {
            onUserScrollWheel?()
        }
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyboardScrollEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    @discardableResult
    func handleKeyboardScrollEvent(_ event: NSEvent) -> Bool {
        let parseResult = ggKeyState.handleKey(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            now: ProcessInfo.processInfo.systemUptime
        )
        switch parseResult {
        case .pendingGPrefix:
            // Wait briefly for a second 'g'; if user is inside an editable input, let JS/WebKit handle it.
            evaluateJavaScript("document.activeElement && (document.activeElement.tagName === 'INPUT' || document.activeElement.tagName === 'TEXTAREA' || document.activeElement.isContentEditable)") { [weak self] val, _ in
                if (val as? Bool) == true {
                    self?.ggKeyState.reset()
                }
            }
            return true
        case .action(let action):
            evaluateJavaScript("!!(document.activeElement && (document.activeElement.tagName === 'INPUT' || document.activeElement.tagName === 'TEXTAREA' || document.activeElement.isContentEditable))") { [weak self] val, _ in
                guard let self else { return }
                if (val as? Bool) == true {
                    self.performSuperKeyDown(event)
                } else {
                    if (self.interceptKeyboardScrollAction?(action) == true) {
                        self.onKeyboardScrollAction?(action)
                        return
                    }
                    if action == .nextTimelineNode || action == .previousTimelineNode {
                        return
                    }
                    self.performKeyboardScroll(action)
                    self.onKeyboardScrollAction?(action)
                }
            }
            return true
        case .none:
            return false
        }
    }

    private func performSuperKeyDown(_ event: NSEvent) {
        super.keyDown(with: event)
    }

    func performKeyboardScroll(_ action: AlmaScrollKeyAction) {
        let step = Int(AlmaScrollKeyboardSupport.lineStep)
        let js: String
        switch action {
        case .lineDown:
            js = "window.__difSmoothScrollBy && window.__difSmoothScrollBy(\(step), true);"
        case .lineUp:
            js = """
            if (window.__difTimeline && window.__difTimeline.markUserDetached) window.__difTimeline.markUserDetached();
            window.__difSmoothScrollBy && window.__difSmoothScrollBy(-\(step), true);
            """
        case .scrollLeft:
            js = "window.__difSmoothScrollXBy && window.__difSmoothScrollXBy(-\(step), true);"
        case .scrollRight:
            js = "window.__difSmoothScrollXBy && window.__difSmoothScrollXBy(\(step), true);"
        case .pageDown:
            js = "window.__difSmoothScrollBy && window.__difSmoothScrollBy(Math.max(44, window.innerHeight - 40), true);"
        case .pageUp:
            js = """
            if (window.__difTimeline && window.__difTimeline.markUserDetached) window.__difTimeline.markUserDetached();
            window.__difSmoothScrollBy && window.__difSmoothScrollBy(-Math.max(44, window.innerHeight - 40), true);
            """
        case .halfPageDown:
            js = "window.__difSmoothScrollBy && window.__difSmoothScrollBy(Math.max(24, Math.round(window.innerHeight * 0.5)), true);"
        case .halfPageUp:
            js = """
            if (window.__difTimeline && window.__difTimeline.markUserDetached) window.__difTimeline.markUserDetached();
            window.__difSmoothScrollBy && window.__difSmoothScrollBy(-Math.max(24, Math.round(window.innerHeight * 0.5)), true);
            """
        case .jumpToTop:
            js = """
            if (window.__difTimeline && window.__difTimeline.markUserDetached) window.__difTimeline.markUserDetached();
            window.__difSmoothScrollTo && window.__difSmoothScrollTo(0, true);
            """
        case .jumpToBottom:
            js = """
            if (window.__difTimeline && window.__difTimeline.scrollToBottom) {
                window.__difTimeline.scrollToBottom(true);
            } else if (window.__difSmoothScrollToBottom) {
                window.__difSmoothScrollToBottom(true);
            }
            """
        case .nextTimelineNode, .previousTimelineNode:
            return
        }
        evaluateJavaScript(js, completionHandler: nil)
    }
}

// MARK: - Non-Intrusive Idle Viewport & Custom Font Atlas Prewarmer

/// Silently warms WebProcess & GPUProcess custom font/glyph atlases (e.g., CFF OpenType CJK fonts)
/// and display lists across unvisited off-screen bands using a zero-interaction hidden sibling view
/// underneath the primary `WKWebView`, preserving 100% of Liquid Glass translucency and visual effects.
@MainActor
final class AlmaWebViewportPrewarmer: NSObject, WKNavigationDelegate {
    private final class PassiveWebView: WKWebView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private var warmerWebView: PassiveWebView?
    private weak var hostContainer: NSView?
    private nonisolated(unsafe) var pendingWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0
    private var bandOffsetsY: [Double] = []
    private var bandCursor: Int = 0
    private var currentDocWidth: CGFloat = 1000
    private var currentDocHeight: CGFloat = 800
    private var onCompleted: (@MainActor () -> Void)?

    deinit {
        pendingWorkItem?.cancel()
    }

    func cancel() {
        generation &+= 1
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        bandOffsetsY.removeAll(keepingCapacity: false)
        bandCursor = 0
        onCompleted = nil
        hostContainer = nil
        if let wv = warmerWebView {
            wv.navigationDelegate = nil
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
            warmerWebView = nil
        }
    }

    func schedule(
        from sourceWebView: WKWebView,
        in container: NSView,
        startFromBottom: Bool,
        delaySeconds: TimeInterval = 0.30,
        prioritySelectors: String = ".tl-subagent-group, .tl-subagent-card.standalone",
        onCompleted: (@MainActor () -> Void)? = nil
    ) {
        cancel()
        self.onCompleted = onCompleted
        let myGen = generation
        let work = DispatchWorkItem { [weak self, weak sourceWebView, weak container] in
            MainActor.assumeIsolated {
                guard let self, self.generation == myGen,
                      let sourceWebView, let container,
                      container.window != nil else { return }
                self.beginCaptureAndSweep(
                    from: sourceWebView,
                    in: container,
                    startFromBottom: startFromBottom,
                    prioritySelectors: prioritySelectors,
                    generation: myGen
                )
            }
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds, execute: work)
    }

    static func computeBandOffsets(
        scrollHeight: Double,
        viewportHeight: Double,
        currentScrollY: Double,
        startFromBottom: Bool,
        priorityTops: [Double],
        maxBands: Int = 24
    ) -> [Double] {
        guard viewportHeight >= 120, scrollHeight > viewportHeight * 1.15, maxBands > 0 else {
            return []
        }
        let step = max(620.0, viewportHeight * 0.88)
        let maxY = max(0.0, scrollHeight - viewportHeight)
        let anchorY = min(maxY, max(0.0, currentScrollY))
        var regular: [Double] = []
        var y = 0.0
        while y <= maxY {
            regular.append(y)
            y += step
        }
        if let last = regular.last, maxY - last > 80 {
            regular.append(maxY)
        }
        if startFromBottom {
            regular.reverse()
            if regular.count > 1, abs(regular[0] - maxY) < 40 {
                regular.removeFirst()
            }
        } else if regular.count > 1, regular[0] < 40 {
            regular.removeFirst()
        }
        regular.removeAll { abs($0 - anchorY) < 40 }
        regular.sort { lhs, rhs in
            let dl = abs(lhs - anchorY)
            let dr = abs(rhs - anchorY)
            if abs(dl - dr) > 1 { return dl < dr }
            return startFromBottom ? (lhs > rhs) : (lhs < rhs)
        }

        let priorityDedupGap = max(140.0, viewportHeight * 0.35)
        var selected: [Double] = []
        let sortedPriority = priorityTops
            .map { min(maxY, max(0.0, $0)) }
            .filter { abs($0 - anchorY) >= 40 }
            .sorted { abs($0 - anchorY) < abs($1 - anchorY) }

        for py in sortedPriority {
            if selected.contains(where: { abs($0 - py) < priorityDedupGap }) {
                continue
            }
            selected.append(py)
            if selected.count >= maxBands { break }
        }

        let regularDedupGap = max(140.0, step * 0.35)
        for ry in regular {
            if selected.count >= maxBands { break }
            if selected.contains(where: { abs($0 - ry) < regularDedupGap }) {
                continue
            }
            selected.append(ry)
        }
        return selected
    }

    private func beginCaptureAndSweep(
        from sourceWebView: WKWebView,
        in container: NSView,
        startFromBottom: Bool,
        prioritySelectors: String,
        generation myGen: UInt64
    ) {
        guard let window = container.window,
              !container.isHiddenOrHasHiddenAncestor,
              !NSApp.isHidden,
              (!NSApp.isRunning || window.occlusionState.contains(.visible)) else { return }

        let escapedSel = prioritySelectors
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let js = """
        (function(){
            const sh = document.documentElement.scrollHeight || 0;
            const vh = window.innerHeight || 0;
            const sy = window.scrollY || 0;
            if (vh < 120 || sh <= vh * 1.15) return null;
            const pTops = [];
            const sel = '\(escapedSel)';
            if (sel) {
                document.querySelectorAll(sel).forEach(function(el) {
                    const r = el.getBoundingClientRect();
                    if (r.height > 0) pTops.push(Math.max(0, Math.round(sy + r.top - vh * 0.25)));
                });
            }
            return { html: document.documentElement.outerHTML, sh: sh, vh: vh, sy: sy, priorityTops: pTops };
        })();
        """
        sourceWebView.evaluateJavaScript(js) { [weak self, weak sourceWebView, weak container] val, _ in
            guard let self, self.generation == myGen,
                  let sourceWebView, let container,
                  let window = container.window,
                  !container.isHiddenOrHasHiddenAncestor,
                  !NSApp.isHidden,
                  (!NSApp.isRunning || window.occlusionState.contains(.visible)),
                  let dict = val as? [String: Any],
                  let rawHTML = dict["html"] as? String,
                  let sh = (dict["sh"] as? NSNumber)?.doubleValue,
                  let vh = (dict["vh"] as? NSNumber)?.doubleValue else { return }

            let sy = (dict["sy"] as? NSNumber)?.doubleValue ?? (startFromBottom ? max(0.0, sh - vh) : 0.0)
            let pTops = (dict["priorityTops"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let offsets = Self.computeBandOffsets(
                scrollHeight: sh,
                viewportHeight: vh,
                currentScrollY: sy,
                startFromBottom: startFromBottom,
                priorityTops: pTops
            )
            guard !offsets.isEmpty else {
                let done = self.onCompleted
                self.onCompleted = nil
                done?()
                return
            }

            let sanitizedHTML = Self.stripScriptTags(from: rawHTML)
            let bounds = container.bounds
            guard bounds.width > 40, bounds.height > 40 else { return }

            self.hostContainer = container
            self.bandOffsetsY = offsets
            self.bandCursor = 0
            self.currentDocWidth = bounds.width
            self.currentDocHeight = bounds.height

            let config = AlmaWKWebView.makeSharedConfiguration()
            config.userContentController = WKUserContentController()
            let wv = PassiveWebView(frame: bounds, configuration: config)
            wv.setValue(false, forKey: "drawsBackground")
            wv.alphaValue = 0.002
            wv.autoresizingMask = [.width, .height]
            wv.navigationDelegate = self
            container.addSubview(wv, positioned: .below, relativeTo: sourceWebView)
            self.warmerWebView = wv
            wv.loadHTMLString(sanitizedHTML, baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === warmerWebView else { return }
        stepNextBand(generation: generation)
    }

    private func stepNextBand(generation myGen: UInt64) {
        guard generation == myGen,
              let wv = warmerWebView,
              let host = hostContainer,
              let window = host.window,
              !host.isHiddenOrHasHiddenAncestor,
              !NSApp.isHidden,
              (!NSApp.isRunning || window.occlusionState.contains(.visible)) else {
            if generation == myGen {
                cancel()
            }
            return
        }
        guard bandCursor < bandOffsetsY.count else {
            let done = onCompleted
            cancel()
            done?()
            return
        }
        let targetY = bandOffsetsY[bandCursor]
        bandCursor += 1

        wv.evaluateJavaScript("window.scrollTo({ top: \(targetY), behavior: 'auto' });") { [weak self] _, _ in
            guard let self, self.generation == myGen, let wv = self.warmerWebView else { return }
            let cfg = WKSnapshotConfiguration()
            cfg.rect = CGRect(x: 0, y: 0, width: max(1, self.currentDocWidth), height: max(1, self.currentDocHeight))
            cfg.snapshotWidth = 64
            wv.takeSnapshot(with: cfg) { [weak self] _, _ in
                guard let self, self.generation == myGen else { return }
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        self?.stepNextBand(generation: myGen)
                    }
                }
                self.pendingWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.006, execute: work)
            }
        }
    }

    nonisolated private static func stripScriptTags(from html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<script\\b[^>]*>[\\s\\S]*?</script>", options: [.caseInsensitive]) else {
            return html
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }
}

// MARK: - Theme & 19-Slot Typography CSS Generator

enum AlmaWebThemeCSS {
    private static func cssEscapedFontName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }

    private static func cssFontStack(family: String?, mono: Bool) -> String {
        let fallback = mono
            ? "ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace"
            : "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', 'Helvetica Neue', sans-serif"
        guard let family = family?.trimmingCharacters(in: .whitespacesAndNewlines), !family.isEmpty else {
            return fallback
        }
        return "'\(cssEscapedFontName(family))', \(fallback)"
    }

    private static func cssRGBA(_ nsColor: NSColor, isDark: Bool, alphaOverride: CGFloat? = nil) -> String {
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        var resolved: NSColor = nsColor
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = nsColor.usingColorSpace(.sRGB) ?? nsColor
            }
        } else {
            resolved = nsColor.usingColorSpace(.sRGB) ?? nsColor
        }
        let r = Int((min(1, max(0, resolved.redComponent)) * 255).rounded())
        let g = Int((min(1, max(0, resolved.greenComponent)) * 255).rounded())
        let b = Int((min(1, max(0, resolved.blueComponent)) * 255).rounded())
        let a = alphaOverride ?? resolved.alphaComponent
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "rgba(%d,%d,%d,%.3f)", r, g, b, Double(a))
    }

    private static func cssColor(_ cgColor: CGColor) -> String {
        guard let srgb = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) else { return "#888888" }
        let r = Int((min(1, max(0, srgb.redComponent)) * 255).rounded())
        let g = Int((min(1, max(0, srgb.greenComponent)) * 255).rounded())
        let b = Int((min(1, max(0, srgb.blueComponent)) * 255).rounded())
        let a = srgb.alphaComponent
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "rgba(%d,%d,%d,%.3f)", r, g, b, Double(a))
    }

    /// Generates the dynamic `:root` CSS custom properties + syntax palette matching `isDark` and `typography`.
    @MainActor
    static func dynamicThemeVariablesCSS(
        isDark: Bool,
        typography: MarkdownTypographyStyle,
        liquidGlassEnabled: Bool = false
    ) -> String {
        let scheme: ColorScheme = isDark ? .dark : .light
        let bodyColor = MarkdownTypographyStyle.nsColor(forBrightness: typography.bodyBrightness, isDark: isDark)
        let headingColor = MarkdownTypographyStyle.nsColor(forBrightness: typography.headingBrightness, isDark: isDark)
        let boldColor = MarkdownTypographyStyle.nsColor(forBrightness: typography.boldBrightness, isDark: isDark)
        let emphasisColor = MarkdownTypographyStyle.nsColor(forBrightness: typography.emphasisBrightness, isDark: isDark)

        func slotProps(
            prefix: String,
            role: MarkdownTextRole,
            defaultSize: CGFloat,
            defaultWeight: CodeFontWeight,
            isMono: Bool = false
        ) -> String {
            let slot = typography.resolvedSlotStyle(for: role)
            let family = typography.resolvedFamily(for: role)
            let rawSize = slot.fontSize.map { CGFloat($0) } ?? defaultSize
            let size = typography.scaledPointSize(rawSize)
            let baseWeight = slot.fontWeight ?? defaultWeight
            let isBold = slot.emphasis.isBold
            let effWeight = isBold ? typography.boostedBoldWeight(from: baseWeight) : baseWeight
            let isItalic = slot.emphasis.isItalic
            let needsFaux = isBold && !SystemFonts.canRenderBoldDifference(
                family: family,
                baseWeight: baseWeight,
                boldWeight: effWeight,
                italic: isItalic,
                design: isMono ? .monospaced : .default
            )
            let shadow = needsFaux
                ? String(format: "%.2fpx 0 0 currentColor", Double(typography.fauxBoldShadowOffset))
                : "none"
            return """
            --md-\(prefix)-font: \(cssFontStack(family: family, mono: isMono));
            --md-\(prefix)-size: \(String(format: "%.2f", Double(size)))px;
            --md-\(prefix)-weight: \(Int(effWeight.cssWeight));
            --md-\(prefix)-style: \(isItalic ? "italic" : "normal");
            --md-\(prefix)-shadow: \(shadow);
            """
        }

        func rawSlotProps(
            prefix: String,
            slotKind: MarkdownFontSlot,
            defaultFamily: String?,
            defaultSize: CGFloat,
            defaultWeight: CodeFontWeight,
            isMono: Bool = false
        ) -> String {
            let settings = Settings.shared
            let slot = settings.markdownSlotStyle(for: slotKind)
            let bodySlot = settings.markdownSlotStyle(for: .body)
            let family = slot.fontFamily ?? defaultFamily
            let rawSize = slot.fontSize.map { CGFloat($0) } ?? ((!isMono ? bodySlot.fontSize.map { CGFloat($0) } : nil) ?? defaultSize)
            let size = typography.scaledPointSize(rawSize)
            let baseWeight = slot.fontWeight ?? (!isMono ? (bodySlot.fontWeight ?? defaultWeight) : defaultWeight)
            let effEmphasis = (!isMono && slot.emphasis == .regular) ? bodySlot.emphasis : slot.emphasis
            let effWeight = effEmphasis.isBold ? typography.boostedBoldWeight(from: baseWeight) : baseWeight
            let needsFaux = effEmphasis.isBold && !SystemFonts.canRenderBoldDifference(
                family: family,
                baseWeight: baseWeight,
                boldWeight: effWeight,
                italic: effEmphasis.isItalic,
                design: isMono ? .monospaced : .default
            )
            let shadow = needsFaux
                ? String(format: "%.2fpx 0 0 currentColor", Double(typography.fauxBoldShadowOffset))
                : "none"
            return """
            --md-\(prefix)-font: \(cssFontStack(family: family, mono: isMono));
            --md-\(prefix)-size: \(String(format: "%.2f", Double(size)))px;
            --md-\(prefix)-weight: \(Int(effWeight.cssWeight));
            --md-\(prefix)-style: \(effEmphasis.isItalic ? "italic" : "normal");
            --md-\(prefix)-shadow: \(shadow);
            """
        }

        let base = typography.baseFontSize
        let bodyFamily = typography.bodyFontFamily
        let codeFamily = typography.codeFontFamily
        let boldCanRender = SystemFonts.canRenderBoldDifference(
            family: bodyFamily,
            baseWeight: typography.bodyWeight,
            boldWeight: typography.boostedBoldWeight(from: typography.bodyWeight),
            italic: false,
            design: .default
        )
        let strongFauxShadow = boldCanRender
            ? "none"
            : String(format: "%.2fpx 0 0 currentColor", Double(typography.fauxBoldShadowOffset))

        let linkSlot = typography.resolvedSlotStyle(for: .link)
        let linkWeightCSS = linkSlot.fontWeight.map { "\(Int($0.cssWeight))" } ?? "inherit"
        let linkStyleCSS = linkSlot.emphasis.isItalic ? "italic" : "inherit"
        let linkFamilyCSS = typography.resolvedFamily(for: .link).map { cssFontStack(family: $0, mono: false) } ?? "inherit"

        let ordSlot = typography.resolvedSlotStyle(for: .orderedMarker)
        let ordFamilyCSS = typography.resolvedFamily(for: .orderedMarker).map { cssFontStack(family: $0, mono: true) }
            ?? "ui-monospace, SFMono-Regular, Menlo, monospace"

        let bodySizePx = typography.scaledPointSize(typography.resolvedSlotStyle(for: .body).fontSize.map { CGFloat($0) } ?? base)
        let lineHeightPx = bodySizePx * 1.32 + typography.lineSpacing
        let codeSizePx = typography.scaledPointSize(typography.resolvedSlotStyle(for: .code).fontSize.map { CGFloat($0) } ?? (base * 0.91))
        let codeLineHeightPx = codeSizePx * 1.30 + typography.codeLineSpacing

        let canvasTheme = isDark ? CanvasTheme.dark : CanvasTheme.light
        var syntaxRules = ""
        for idx in 0..<canvasTheme.syntax.count {
            let st = canvasTheme.syntax[idx]
            let color = cssColor(st.color)
            let fw = st.bold ? "font-weight: 700;" : ""
            let fs = st.italic ? "font-style: italic;" : ""
            syntaxRules += ".tok-\(idx){color:\(color);\(fw)\(fs)}"
        }
        for idx in 0..<canvasTheme.goSyntax.count {
            let st = canvasTheme.goSyntax[idx]
            let color = cssColor(st.color)
            let fw = st.bold ? "font-weight: 700;" : ""
            let fs = st.italic ? "font-style: italic;" : ""
            syntaxRules += ".lang-go .tok-\(idx){color:\(color);\(fw)\(fs)}"
        }

        let _ = scheme
        return """
        :root {
            color-scheme: \(isDark ? "dark" : "light");
            --dif-window: \(cssRGBA(Palette.window, isDark: isDark));
            --dif-sidebar: \(cssRGBA(Palette.sidebar, isDark: isDark));
            --dif-panel: \(cssRGBA(Palette.panel, isDark: isDark));
            --dif-elevated: \(cssRGBA(Palette.elevated, isDark: isDark));
            --dif-border: \(cssRGBA(Palette.border, isDark: isDark));
            --dif-hairline: \(cssRGBA(Palette.hairline, isDark: isDark));
            --dif-text: \(cssRGBA(Palette.textPrimary, isDark: isDark));
            --dif-text2: \(cssRGBA(Palette.textSecondary, isDark: isDark));
            --dif-text3: \(cssRGBA(Palette.textTertiary, isDark: isDark));
            --dif-accent: \(cssRGBA(Palette.accent, isDark: isDark));
            --dif-hover: \(cssRGBA(Palette.hover, isDark: isDark));
            --dif-selection: \(cssRGBA(Palette.selection, isDark: isDark));
            --dif-chip: \(cssRGBA(Palette.chip, isDark: isDark));
            --dif-added: \(cssRGBA(Palette.added, isDark: isDark));
            --dif-removed: \(cssRGBA(Palette.removed, isDark: isDark));
            --dif-moved-accent: \(cssRGBA(Palette.movedAccent, isDark: isDark));
            --dif-orange: \(isDark ? "#F59E0B" : "#D97706");
            --dif-indigo: \(isDark ? "#818CF8" : "#4F46E5");
            --dif-glass-bg: \(liquidGlassEnabled ? (isDark ? "rgba(43,45,48,0.66)" : "rgba(247,248,250,0.74)") : "var(--dif-panel)");
            --dif-glass-bg-elevated: \(liquidGlassEnabled ? (isDark ? "rgba(54,56,61,0.68)" : "rgba(248,249,251,0.78)") : "var(--dif-elevated)");
            --dif-glass-bg-light: \(liquidGlassEnabled ? (isDark ? "rgba(54,56,61,0.68)" : "rgba(248,249,251,0.78)") : "var(--dif-panel)");
            --dif-glass-well-bg: \(liquidGlassEnabled ? (isDark ? "rgba(33,35,39,0.58)" : "rgba(252,253,255,0.66)") : "var(--dif-panel)");
            --dif-glass-chip-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.075)" : "rgba(255,255,255,0.60)") : "var(--dif-panel)");
            --dif-glass-pill-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.085)" : "rgba(255,255,255,0.64)") : "var(--dif-chip)");
            --dif-glass-hdr-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.045)" : "rgba(255,255,255,0.42)") : "color-mix(in srgb, var(--dif-sidebar) 55%, var(--dif-panel))");
            --dif-glass-table-bg: \(liquidGlassEnabled ? (isDark ? "rgba(38,40,44,0.64)" : "rgba(248,249,251,0.72)") : "var(--dif-window)");
            --dif-glass-table-th-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.055)" : "rgba(255,255,255,0.50)") : "var(--dif-panel)");
            --dif-glass-quote-bg: \(liquidGlassEnabled ? (isDark ? "rgba(43,45,48,0.52)" : "rgba(247,248,250,0.64)") : "transparent");
            --dif-glass-quote-pad: \(liquidGlassEnabled ? "8px 12px" : "3px 0 3px 12px");
            --dif-glass-quote-radius: \(liquidGlassEnabled ? "8px" : "0px");
            --dif-glass-quote-border: \(liquidGlassEnabled ? (isDark ? "1px solid rgba(255,255,255,0.12)" : "1px solid rgba(15,23,42,0.09)") : "0px solid transparent");
            --dif-glass-blur: \(liquidGlassEnabled ? "blur(14px) saturate(145%)" : "none");
            --dif-glass-blur-sm: \(liquidGlassEnabled ? "blur(10px) saturate(135%)" : "none");
            --dif-glass-border: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.14)" : "rgba(15,23,42,0.10)") : "var(--dif-hairline)");
            --dif-glass-shadow: \(liquidGlassEnabled ? (isDark ? "0 4px 14px rgba(0,0,0,0.20)" : "0 3px 12px rgba(15,23,42,0.06)") : "none");
            --dif-glass-shadow-sm: \(liquidGlassEnabled ? (isDark ? "0 2px 8px rgba(0,0,0,0.15)" : "0 2px 6px rgba(15,23,42,0.05)") : "none");
            --dif-glass-activity-hover: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.065)" : "rgba(255,255,255,0.52)") : "var(--dif-panel)");
            --dif-glass-activity-ring: \(liquidGlassEnabled ? (isDark ? "inset 0 0 0 0.75px rgba(255,255,255,0.12)" : "inset 0 0 0 0.75px rgba(15,23,42,0.08)") : "none");
            --dif-glass-badge-bg: \(liquidGlassEnabled ? (isDark ? "rgba(54,58,66,0.58)" : "rgba(255,255,255,0.72)") : "var(--dif-window)");
            --dif-glass-badge-selected-bg: \(liquidGlassEnabled ? (isDark ? "rgba(76,82,92,0.72)" : "rgba(255,255,255,0.88)") : "var(--dif-panel)");
            --dif-glass-badge-border: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.16)" : "rgba(15,23,42,0.12)") : "color-mix(in srgb, var(--dif-text) 16%, transparent)");
            --dif-glass-cutout: \(liquidGlassEnabled ? "transparent" : "var(--dif-window)");
            --dif-glass-cutout-hover: \(liquidGlassEnabled ? "transparent" : "var(--dif-panel)");
            --dif-panel-rim: \(liquidGlassEnabled ? (isDark ? "inset 0 0.5px 0 rgba(255,255,255,0.14)" : "inset 0 0.5px 0 rgba(255,255,255,0.65)") : "none");
            --dif-panel-shadow: \(liquidGlassEnabled ? "var(--dif-glass-shadow), var(--dif-panel-rim)" : "none");
            --dif-panel-thinking-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.065)" : "rgba(0,0,0,0.04)") : "color-mix(in srgb, var(--dif-chip) 60%, var(--dif-panel))");
            --dif-panel-thinking-body-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.045)" : "rgba(0,0,0,0.03)") : "color-mix(in srgb, var(--dif-chip) 50%, var(--dif-window))");
            --dif-panel-thinking-border: var(--dif-glass-border);
            --dif-panel-thinking-hdr: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.085)" : "rgba(0,0,0,0.05)") : "var(--dif-hover)");
            --dif-panel-activity-bg: \(liquidGlassEnabled ? (isDark ? "rgba(43,48,57,0.52)" : "rgba(239,243,249,0.80)") : (isDark ? "rgb(38,42,50)" : "rgb(241,244,249)"));
            --dif-panel-activity-border: \(isDark ? "rgba(150,168,196,0.22)" : "rgba(74,102,140,0.18)");
            --dif-panel-activity-hdr: \(liquidGlassEnabled ? (isDark ? "rgba(150,168,196,0.09)" : "rgba(74,102,140,0.06)") : (isDark ? "rgba(150,168,196,0.06)" : "rgba(74,102,140,0.04)"));
            --dif-panel-tool-bg: \(liquidGlassEnabled ? (isDark ? "rgba(38,46,56,0.52)" : "rgba(235,243,251,0.80)") : (isDark ? "rgb(34,41,50)" : "rgb(238,245,252)"));
            --dif-panel-tool-border: \(isDark ? "rgba(126,162,202,0.24)" : "rgba(64,122,180,0.20)");
            --dif-panel-tool-running-bg: \(liquidGlassEnabled ? (isDark ? "rgba(53,37,22,0.54)" : "rgba(255,243,226,0.78)") : (isDark ? "rgb(45,32,20)" : "rgb(255,245,230)"));
            --dif-panel-tool-running-border: \(isDark ? "rgba(245,158,11,0.42)" : "rgba(217,119,6,0.36)");
            --dif-panel-tool-error-bg: \(liquidGlassEnabled ? (isDark ? "rgba(56,29,35,0.54)" : "rgba(255,236,239,0.78)") : (isDark ? "rgb(48,25,30)" : "rgb(255,240,242)"));
            --dif-panel-tool-error-border: color-mix(in srgb, var(--dif-removed) 38%, transparent);
            --dif-panel-subagent-bg: \(liquidGlassEnabled ? (isDark ? "rgba(52,40,84,0.48)" : "rgba(240,234,254,0.82)") : (isDark ? "rgb(42,33,64)" : "rgb(243,238,255)"));
            --dif-panel-subagent-border: \(isDark ? "rgba(154,130,236,0.32)" : "rgba(118,68,220,0.24)");
            --dif-panel-subagent-running-bg: \(liquidGlassEnabled ? (isDark ? "rgba(62,45,102,0.54)" : "rgba(235,226,255,0.86)") : (isDark ? "rgb(49,36,76)" : "rgb(238,231,255)"));
            --dif-panel-subagent-running-border: \(isDark ? "rgba(174,148,252,0.44)" : "rgba(118,68,220,0.34)");
            --dif-panel-subagent-card-bg: \(liquidGlassEnabled ? (isDark ? "rgba(28,24,44,0.54)" : "rgba(255,255,255,0.68)") : (isDark ? "rgb(31,26,48)" : "rgb(250,248,255)"));
            --dif-panel-subagent-card-border: \(isDark ? "rgba(154,130,236,0.22)" : "rgba(118,68,220,0.18)");
            --dif-panel-approval-pending-bg: \(liquidGlassEnabled ? (isDark ? "rgba(51,36,20,0.55)" : "rgba(255,244,227,0.78)") : (isDark ? "rgb(44,31,18)" : "rgb(255,246,232)"));
            --dif-panel-approval-pending-border: \(isDark ? "rgba(245,158,11,0.46)" : "rgba(217,119,6,0.38)");
            --dif-panel-approval-resolved-bg: \(liquidGlassEnabled ? (isDark ? "rgba(30,38,37,0.48)" : "rgba(239,245,243,0.72)") : (isDark ? "rgb(27,34,33)" : "rgb(242,247,245)"));
            --dif-panel-changed-bg: \(liquidGlassEnabled ? (isDark ? "rgba(24,40,34,0.50)" : "rgba(234,247,240,0.75)") : (isDark ? "rgb(22,36,30)" : "rgb(237,248,242)"));
            --dif-panel-changed-border: color-mix(in srgb, var(--dif-added) 26%, transparent);
            --dif-panel-status-bg: \(liquidGlassEnabled ? (isDark ? "rgba(32,35,44,0.48)" : "rgba(243,245,248,0.72)") : (isDark ? "rgb(29,32,40)" : "rgb(244,246,249)"));
            --dif-well-row-bg: \(liquidGlassEnabled ? (isDark ? "rgba(255,255,255,0.055)" : "rgba(255,255,255,0.50)") : (isDark ? "rgba(255,255,255,0.045)" : "rgba(255,255,255,0.65)"));
            --dif-well-row-border: \(isDark ? "rgba(255,255,255,0.11)" : "rgba(0,0,0,0.08)");
            --dif-well-row-running-bg: \(isDark ? "rgba(245,184,46,0.075)" : "rgba(234,179,8,0.065)");
            --dif-well-row-running-border: \(isDark ? "rgba(245,158,11,0.26)" : "rgba(217,119,6,0.22)");
            --dif-well-row-error-bg: color-mix(in srgb, var(--dif-removed) 8%, transparent);
            --dif-well-row-error-border: color-mix(in srgb, var(--dif-removed) 26%, transparent);
            --dif-well-input-bg: \(liquidGlassEnabled ? (isDark ? "rgba(16,22,34,0.44)" : "rgba(233,238,247,0.72)") : (isDark ? "rgb(19,24,35)" : "rgb(235,240,248)"));
            --dif-well-input-border: \(isDark ? "rgba(122,154,208,0.18)" : "rgba(74,111,165,0.16)");
            --dif-well-output-bg: \(liquidGlassEnabled ? (isDark ? "rgba(15,30,28,0.44)" : "rgba(235,247,242,0.76)") : (isDark ? "rgb(18,32,30)" : "rgb(237,248,243)"));
            --dif-well-output-border: \(isDark ? "rgba(78,185,148,0.22)" : "rgba(47,154,110,0.18)");
            --dif-well-error-bg: \(liquidGlassEnabled ? (isDark ? "rgba(44,20,25,0.48)" : "rgba(253,236,239,0.78)") : (isDark ? "rgb(42,21,26)" : "rgb(253,237,240)"));
            --dif-well-error-border: color-mix(in srgb, var(--dif-removed) 32%, transparent);
            --dif-mermaid-bg: \(isDark ? (liquidGlassEnabled ? "rgba(24,33,50,0.50)" : "rgba(23,31,46,0.72)") : (liquidGlassEnabled ? "rgba(235,243,253,0.78)" : "rgba(239,245,253,0.88)"));
            --dif-mermaid-border: \(isDark ? "rgba(98,152,238,0.26)" : "rgba(59,125,221,0.22)");
            --dif-mermaid-hdr: \(isDark ? "rgba(78,134,228,0.11)" : "rgba(59,125,221,0.08)");
            --dif-mermaid-body: \(isDark ? "rgba(16,22,34,0.22)" : "rgba(247,250,255,0.36)");
            --dif-mermaid-node: \(isDark ? "#232B3A" : "#EDF4FE");
            --dif-mermaid-chip: \(isDark ? "rgba(78,134,228,0.16)" : "rgba(59,125,221,0.10)");

            --md-color-body: \(cssRGBA(bodyColor, isDark: isDark));
            --md-color-heading: \(cssRGBA(headingColor, isDark: isDark));
            --md-color-bold: \(cssRGBA(boldColor, isDark: isDark));
            --md-color-emphasis: \(cssRGBA(emphasisColor, isDark: isDark));
            --md-bold-weight: \(Int(typography.boldWeight.cssWeight));
            --md-strong-shadow: \(strongFauxShadow);

            --md-line-height: \(String(format: "%.2f", Double(lineHeightPx)))px;
            --md-code-line-height: \(String(format: "%.2f", Double(codeLineHeightPx)))px;
            --md-block-spacing: \(String(format: "%.2f", Double(typography.blockSpacing)))px;
            --md-list-spacing: \(String(format: "%.2f", Double(typography.listItemSpacing)))px;
            --md-chip-pad-y: \(String(format: "%.2f", Double(typography.chipVerticalInset)))px;

            \(slotProps(prefix: "body", role: .body, defaultSize: base, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "h1", role: .heading(level: 1), defaultSize: base + 6, defaultWeight: .bold))
            \(slotProps(prefix: "h2", role: .heading(level: 2), defaultSize: base + 4, defaultWeight: .bold))
            \(slotProps(prefix: "h3", role: .heading(level: 3), defaultSize: base + 2.5, defaultWeight: .semiBold))
            \(slotProps(prefix: "h4", role: .heading(level: 4), defaultSize: base + 1, defaultWeight: .semiBold))
            \(slotProps(prefix: "quote", role: .blockquote, defaultSize: base * 0.96, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "list1", role: .list(depth: 1, isTask: false), defaultSize: base, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "list2", role: .list(depth: 2, isTask: false), defaultSize: base, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "task", role: .list(depth: 1, isTask: true), defaultSize: base, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "th", role: .tableHeader, defaultSize: base * 0.92, defaultWeight: .semiBold))
            \(slotProps(prefix: "td", role: .tableBody, defaultSize: base * 0.90, defaultWeight: typography.bodyWeight))
            \(slotProps(prefix: "code", role: .code, defaultSize: base * 0.91, defaultWeight: .regular, isMono: true))
            --md-link-font: \(linkFamilyCSS);
            --md-link-weight: \(linkWeightCSS);
            --md-link-style: \(linkStyleCSS);
            --md-ord-font: \(ordFamilyCSS);
            --md-ord-weight: \(ordSlot.fontWeight.map { "\(Int($0.cssWeight))" } ?? "500");

            \(rawSlotProps(prefix: "thinking", slotKind: .thinking, defaultFamily: bodyFamily, defaultSize: max(10.5, base - 1.5), defaultWeight: .regular))
            \(rawSlotProps(prefix: "tool", slotKind: .toolOutput, defaultFamily: codeFamily, defaultSize: 11.5, defaultWeight: .regular, isMono: true))
            \(rawSlotProps(prefix: "user", slotKind: .userBubble, defaultFamily: bodyFamily, defaultSize: base, defaultWeight: typography.bodyWeight))
        }
        \(syntaxRules)
        """
    }

    /// Core CSS shared by both Long Markdown Preview and Long Agent Timeline.
    static let sharedMarkdownCSS: String = """
    *, *::before, *::after { box-sizing: border-box; }
    html, body {
        margin: 0;
        padding: 0;
        background: transparent;
        color: var(--md-color-body);
        font-family: var(--md-body-font);
        font-size: var(--md-body-size);
        font-weight: var(--md-body-weight);
        font-style: var(--md-body-style);
        text-shadow: var(--md-body-shadow);
        line-height: var(--md-line-height);
        -webkit-font-smoothing: antialiased;
        text-rendering: optimizeSpeed;
        overflow-x: hidden;
    }
    ::selection {
        background: var(--dif-selection);
    }

    .dif-md {
        color: var(--md-color-body);
        font-family: var(--md-body-font);
        font-size: var(--md-body-size);
        font-weight: var(--md-body-weight);
        line-height: var(--md-line-height);
        word-wrap: break-word;
        overflow-wrap: break-word;
    }
    .dif-md > *:first-child { margin-top: 0 !important; }
    .dif-md > *:last-child { margin-bottom: 0 !important; }

    .dif-md p {
        margin: 0 0 var(--md-block-spacing) 0;
    }
    .dif-md h1, .dif-md h2, .dif-md h3, .dif-md h4, .dif-md h5, .dif-md h6 {
        color: var(--md-color-heading);
        margin: calc(var(--md-block-spacing) * 1.45) 0 calc(var(--md-block-spacing) * 0.72) 0;
        line-height: 1.28;
        scroll-margin-top: 16px;
    }
    .dif-md h1 {
        font-family: var(--md-h1-font);
        font-size: var(--md-h1-size);
        font-weight: var(--md-h1-weight);
        font-style: var(--md-h1-style);
        text-shadow: var(--md-h1-shadow);
        padding-bottom: 5px;
        border-bottom: 1px solid var(--dif-hairline);
    }
    .dif-md h2 {
        font-family: var(--md-h2-font);
        font-size: var(--md-h2-size);
        font-weight: var(--md-h2-weight);
        font-style: var(--md-h2-style);
        text-shadow: var(--md-h2-shadow);
        padding-bottom: 4px;
        border-bottom: 1px solid color-mix(in srgb, var(--dif-hairline) 70%, transparent);
    }
    .dif-md h3 {
        font-family: var(--md-h3-font);
        font-size: var(--md-h3-size);
        font-weight: var(--md-h3-weight);
        font-style: var(--md-h3-style);
        text-shadow: var(--md-h3-shadow);
    }
    .dif-md h4, .dif-md h5, .dif-md h6 {
        font-family: var(--md-h4-font);
        font-size: var(--md-h4-size);
        font-weight: var(--md-h4-weight);
        font-style: var(--md-h4-style);
        text-shadow: var(--md-h4-shadow);
    }

    .dif-md strong, .dif-md .md-bold {
        color: var(--md-color-bold);
        font-weight: var(--md-bold-weight);
        text-shadow: var(--md-strong-shadow);
    }
    .dif-md em, .dif-md .md-italic {
        color: var(--md-color-emphasis);
        font-style: italic;
    }
    .dif-md a {
        color: var(--dif-accent);
        font-family: var(--md-link-font);
        font-weight: var(--md-link-weight);
        font-style: var(--md-link-style);
        text-decoration: none;
        cursor: pointer;
    }
    .dif-md a:hover {
        text-decoration: underline;
    }
    .dif-md code.md-inline-code {
        font-family: var(--md-code-font);
        font-size: var(--md-code-size);
        font-weight: var(--md-code-weight);
        font-style: var(--md-code-style);
        background: var(--dif-chip);
        padding: calc(1px + var(--md-chip-pad-y) * 0.25) 5px;
        border-radius: 4px;
    }
    .dif-md a code.md-inline-code {
        color: var(--dif-accent);
    }
    .dif-md kbd {
        font-family: var(--md-code-font);
        font-size: 0.88em;
        color: var(--md-color-emphasis);
        background: var(--dif-panel);
        border: 1px solid var(--dif-hairline);
        border-radius: 4px;
        padding: 1px 5px;
    }
    .dif-md mark {
        background: color-mix(in srgb, #F59E0B 26%, transparent);
        color: inherit;
        padding: 0 3px;
        border-radius: 3px;
    }
    .dif-md u { text-decoration: underline; text-underline-offset: 2px; }
    .dif-md s { text-decoration: line-through; opacity: 0.72; }
    .dif-md small { font-size: 0.86em; }
    .dif-md sup, .dif-md sub { font-size: 0.78em; }

    .dif-md blockquote {
        margin: 0 0 var(--md-block-spacing) 0;
        padding: var(--dif-glass-quote-pad);
        border: var(--dif-glass-quote-border);
        border-left: 2.5px solid color-mix(in srgb, var(--dif-accent) 55%, transparent);
        border-radius: var(--dif-glass-quote-radius);
        background: var(--dif-glass-quote-bg);
        backdrop-filter: var(--dif-glass-blur-sm);
        -webkit-backdrop-filter: var(--dif-glass-blur-sm);
        box-shadow: var(--dif-glass-shadow-sm);
        color: var(--md-color-emphasis);
        font-family: var(--md-quote-font);
        font-size: var(--md-quote-size);
        font-weight: var(--md-quote-weight);
        font-style: var(--md-quote-style);
        text-shadow: var(--md-quote-shadow);
    }
    .dif-md blockquote > *:last-child { margin-bottom: 0; }

    .dif-md ul, .dif-md ol {
        margin: 0 0 var(--md-block-spacing) 0;
        padding-left: 20px;
        font-family: var(--md-list1-font);
        font-size: var(--md-list1-size);
        font-weight: var(--md-list1-weight);
        font-style: var(--md-list1-style);
    }
    .dif-md ul ul, .dif-md ul ol, .dif-md ol ul, .dif-md ol ol {
        margin: var(--md-list-spacing) 0 0 0;
        font-family: var(--md-list2-font);
        font-size: var(--md-list2-size);
        font-weight: var(--md-list2-weight);
        font-style: var(--md-list2-style);
    }
    .dif-md li {
        margin-bottom: var(--md-list-spacing);
    }
    .dif-md li:last-child { margin-bottom: 0; }
    .dif-md ol > li::marker {
        font-family: var(--md-ord-font);
        font-weight: var(--md-ord-weight);
        color: var(--dif-text2);
    }
    .dif-md ul.md-task-list {
        list-style: none;
        padding-left: 4px;
        font-family: var(--md-task-font);
        font-size: var(--md-task-size);
        font-weight: var(--md-task-weight);
    }
    .dif-md li.md-task-item {
        display: flex;
        align-items: flex-start;
        gap: 7px;
    }
    .dif-md .md-task-content {
        flex: 1;
        min-width: 0;
    }
    .dif-md .md-task-box {
        flex: 0 0 auto;
        width: 14px;
        height: 14px;
        margin-top: calc((var(--md-line-height) - 14px) * 0.5);
        border-radius: 3.5px;
        border: 1.2px solid var(--dif-text3);
        display: inline-flex;
        align-items: center;
        justify-content: center;
        font-size: 10px;
        line-height: 1;
        color: #fff;
    }
    .dif-md .md-task-box.checked {
        background: var(--dif-accent);
        border-color: var(--dif-accent);
    }

    .dif-md hr {
        border: none;
        border-top: 1px solid var(--dif-hairline);
        margin: calc(var(--md-block-spacing) * 1.3) 0;
    }

    /* Tables */
    .md-table-card {
        position: relative;
        margin: 0 0 var(--md-block-spacing) 0;
        border: 1px solid var(--dif-glass-border);
        border-radius: 8px;
        overflow: hidden;
        background: var(--dif-glass-table-bg);
        backdrop-filter: var(--dif-glass-blur);
        -webkit-backdrop-filter: var(--dif-glass-blur);
        box-shadow: var(--dif-glass-shadow);
    }
    .dif-md li > .md-table-card,
    .dif-md .md-task-content > .md-table-card {
        margin-top: var(--md-list-spacing);
    }
    .dif-md li > .md-table-card:last-child,
    .dif-md .md-task-content > .md-table-card:last-child {
        margin-bottom: 0;
    }
    .md-table-wrap {
        overflow-x: auto;
        border-radius: inherit;
    }
    .md-table-actions {
        position: absolute;
        top: 6px;
        right: 8px;
        z-index: 4;
        display: flex;
        align-items: center;
        gap: 4px;
        opacity: 0;
        pointer-events: none;
        transition: opacity 0.14s ease-out;
    }
    .md-table-card:hover .md-table-actions,
    .md-table-card:focus-within .md-table-actions,
    .md-table-actions.menu-open,
    .md-table-actions.copied {
        opacity: 1;
        pointer-events: auto;
    }
    .md-table-copy-btn {
        appearance: none;
        display: inline-flex;
        align-items: center;
        gap: 4px;
        padding: 3px 8px;
        border-radius: 999px;
        border: 0.75px solid var(--dif-glass-border);
        background: var(--dif-glass-bg-elevated);
        backdrop-filter: var(--dif-glass-blur-sm);
        -webkit-backdrop-filter: var(--dif-glass-blur-sm);
        box-shadow: var(--dif-glass-shadow-sm);
        color: var(--dif-text2);
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        font-size: 10.5px;
        font-weight: 500;
        cursor: pointer;
    }
    .md-table-copy-btn:hover {
        color: var(--dif-text);
        border-color: color-mix(in srgb, var(--dif-text) 24%, var(--dif-glass-border));
    }
    .md-table-copy-btn.copied {
        color: var(--dif-added);
    }
    .md-table {
        width: var(--md-table-w, 100%);
        min-width: var(--md-table-min-w, 0);
        table-layout: var(--md-table-layout, auto);
        border-collapse: collapse;
        border-spacing: 0;
    }
    .md-table th {
        background: var(--dif-glass-table-th-bg);
        color: var(--md-color-heading);
        font-family: var(--md-th-font);
        font-size: var(--md-th-size);
        font-weight: var(--md-th-weight);
        font-style: var(--md-th-style);
        text-shadow: var(--md-th-shadow);
        padding: 7px 11px;
        border-bottom: 1px solid var(--dif-hairline);
        border-right: 1px solid color-mix(in srgb, var(--dif-hairline) 65%, transparent);
        white-space: normal;
        overflow-wrap: anywhere;
        word-break: break-word;
    }
    .md-table td {
        font-family: var(--md-td-font);
        font-size: var(--md-td-size);
        font-weight: var(--md-td-weight);
        font-style: var(--md-td-style);
        text-shadow: var(--md-td-shadow);
        padding: 6px 11px;
        border-bottom: 1px solid color-mix(in srgb, var(--dif-hairline) 65%, transparent);
        border-right: 1px solid color-mix(in srgb, var(--dif-hairline) 65%, transparent);
        vertical-align: top;
        overflow-wrap: anywhere;
        word-break: break-word;
    }
    .md-table code.md-inline-code {
        overflow-wrap: anywhere;
        word-break: break-word;
        -webkit-box-decoration-break: clone;
        box-decoration-break: clone;
    }
    .md-table th:last-child, .md-table td:last-child { border-right: none; }
    .md-table tbody tr:last-child td { border-bottom: none; }
    .md-table tbody tr:nth-child(even) td {
        background: color-mix(in srgb, var(--dif-panel) 45%, transparent);
    }

    /* Code & Diff Blocks */
    .md-code-card {
        margin: 0 0 var(--md-block-spacing) 0;
        border: 1px solid var(--dif-glass-border);
        border-radius: 8px;
        overflow: hidden;
        background: var(--dif-glass-bg);
        backdrop-filter: var(--dif-glass-blur);
        -webkit-backdrop-filter: var(--dif-glass-blur);
        box-shadow: var(--dif-glass-shadow);
    }
    .md-code-hdr {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 8px;
        padding: 5px 10px;
        border-bottom: 1px solid var(--dif-glass-border);
        background: var(--dif-glass-hdr-bg);
        font-size: 10.5px;
        color: var(--dif-text2);
        user-select: none;
    }
    .md-code-lang {
        font-family: var(--md-code-font);
        font-weight: 600;
        color: var(--dif-text2);
        letter-spacing: 0.01em;
        min-width: 0;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
    }
    .md-code-actions {
        display: flex;
        align-items: center;
        gap: 6px;
        flex-shrink: 0;
    }
    .md-mini-btn {
        appearance: none;
        border: 1px solid transparent;
        background: transparent;
        color: var(--dif-text2);
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        font-size: 10.5px;
        font-weight: 500;
        padding: 2px 7px;
        border-radius: 5px;
        cursor: pointer;
        display: inline-flex;
        align-items: center;
        gap: 4px;
        white-space: nowrap;
        flex-shrink: 0;
    }
    .md-btn-ico, .md-btn-chev {
        flex: 0 0 auto;
        display: block;
    }
    .md-mini-btn:hover {
        background: var(--dif-hover);
        color: var(--dif-text);
    }
    .md-mini-btn.copied {
        color: var(--dif-added);
    }
    .md-mini-btn.active {
        color: var(--dif-accent);
        background: color-mix(in srgb, var(--dif-accent) 14%, transparent);
        border-color: color-mix(in srgb, var(--dif-accent) 28%, transparent);
    }
    .md-mini-btn.active:hover {
        color: var(--dif-accent);
        background: color-mix(in srgb, var(--dif-accent) 20%, transparent);
    }
    .md-code-pre {
        margin: 0;
        padding: 9px 11px;
        overflow-x: auto;
        font-family: var(--md-code-font);
        font-size: var(--md-code-size);
        font-weight: var(--md-code-weight);
        font-style: var(--md-code-style);
        line-height: var(--md-code-line-height);
        tab-size: 4;
        white-space: pre;
    }
    .md-code-card.soft-wrap .md-code-pre {
        white-space: pre-wrap;
        overflow-wrap: anywhere;
        overflow-x: hidden;
    }
    .md-diff-line {
        display: block;
        padding: 0 11px;
        margin: 0 -11px;
        min-height: var(--md-code-line-height);
    }
    .md-diff-add {
        background: color-mix(in srgb, var(--dif-added) 14%, transparent);
        color: var(--dif-added);
    }
    .md-diff-del {
        background: color-mix(in srgb, var(--dif-removed) 14%, transparent);
        color: var(--dif-removed);
    }
    .md-diff-hunk {
        background: color-mix(in srgb, var(--dif-accent) 12%, transparent);
        color: var(--dif-accent);
        font-weight: 600;
    }
    .md-diff-meta {
        color: var(--dif-text3);
        font-weight: 600;
    }

    /* Mermaid Card (Bluish Glass Palette matching AlmaGlassPanelRole.mermaid) */
    .md-mermaid-card {
        background: var(--dif-mermaid-bg);
        border-color: var(--dif-mermaid-border);
    }
    .md-mermaid-card .md-code-hdr {
        background: var(--dif-mermaid-hdr);
        border-bottom-color: var(--dif-mermaid-border);
    }
    .md-mermaid-card .md-code-lang::before {
        content: "◈ ";
        color: var(--dif-accent);
    }
    .md-mermaid-body {
        padding: 10px 12px;
        overflow-x: auto;
        display: flex;
        justify-content: center;
        background: var(--dif-mermaid-body);
    }
    .md-mermaid-body svg.dif-mermaid-svg {
        max-width: 100%;
        height: auto;
        display: block;
        user-select: text;
    }
    .md-mermaid-src { display: none; }
    .md-mermaid-card .md-wrap-btn { display: none; }
    .md-code-card.show-source .md-mermaid-body { display: none; }
    .md-code-card.show-source .md-mermaid-src { display: block; }
    .md-code-card.show-source .md-wrap-btn { display: inline-flex; }

    /* Local/Remote Markdown Images */
    .md-img {
        max-width: 100%;
        height: auto;
        border-radius: 7px;
        border: 1px solid var(--dif-glass-border);
        box-shadow: var(--dif-glass-shadow-sm);
        margin: 4px 0;
        vertical-align: middle;
    }

    /* High-speed jump optimizations: avoid hover hit-testing without sacrificing any visual effect */
    html.dif-jumping body {
        pointer-events: none !important;
    }
    """
}

// MARK: - Markdown AST & Inline Styled Runs -> HTML Renderer

enum AlmaWebMarkdownRenderer {
    nonisolated static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count + 8)
        for ch in text {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    nonisolated static func slugifyHeading(_ text: String) -> String {
        let lower = text.lowercased()
        var out = ""
        var lastWasDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF) {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if scalar == "-" || scalar == "_" || CharacterSet.whitespaces.contains(scalar) {
                if !lastWasDash && !out.isEmpty {
                    out.append("-")
                    lastWasDash = true
                }
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "section" : out
    }

    struct InlineTokenReplacement: Hashable, Sendable {
        let html: String
        let plainText: String
    }

    struct RenderOptions: Hashable, Sendable {
        var userMessageMode: Bool = false
        var preserveLeadingWhitespace: Bool = false
        var extraRootClass: String = ""

        nonisolated static let standard = RenderOptions()
        nonisolated static let userMessage = RenderOptions(
            userMessageMode: true,
            preserveLeadingWhitespace: true,
            extraRootClass: "tl-user-md"
        )
    }

    private struct RenderedHTMLCacheKey: Hashable {
        let markdown: String
        let repoRootPath: String
        let documentFilePath: String
        let mermaidWidthPx: Int
        let mermaidTextStyle: MermaidTextStyle
        let wrapRows: Bool
        let options: RenderOptions
    }

    private static let htmlCacheLock = NSLock()
    private nonisolated(unsafe) static var htmlCache: [RenderedHTMLCacheKey: String] = [:]
    private nonisolated(unsafe) static var htmlCacheOrder: [RenderedHTMLCacheKey] = []

    /// Renders a complete Markdown document into HTML blocks wrapped in `.dif-md`.
    nonisolated static func renderMarkdownHTML(
        _ markdown: String,
        repoRootPath: String?,
        documentFilePath: String? = nil,
        isStreaming: Bool = false,
        mermaidAvailableWidth: CGFloat? = nil,
        mermaidTextStyle: MermaidTextStyle = .default,
        wrapEachTopLevelBlockWithIndex: Bool = false,
        options: RenderOptions = .standard,
        inlineTokenReplacements: [String: InlineTokenReplacement] = [:]
    ) -> String {
        let canCache = !isStreaming && inlineTokenReplacements.isEmpty
        let cacheKey: RenderedHTMLCacheKey? = canCache
            ? RenderedHTMLCacheKey(
                markdown: markdown,
                repoRootPath: repoRootPath ?? "",
                documentFilePath: documentFilePath ?? "",
                mermaidWidthPx: Int((mermaidAvailableWidth ?? 0).rounded()),
                mermaidTextStyle: mermaidTextStyle,
                wrapRows: wrapEachTopLevelBlockWithIndex,
                options: options
            )
            : nil
        if let cacheKey {
            htmlCacheLock.lock()
            let cached = htmlCache[cacheKey]
            htmlCacheLock.unlock()
            if let cached { return cached }
        }

        let detailed = MarkdownDocumentParser.parseDetailed(
            markdown,
            isStreaming: isStreaming,
            preserveLeadingWhitespace: options.preserveLeadingWhitespace
        )
        let blocks = detailed.blocks
        let openFenceIndices = detailed.openFenceBlockIndices
        guard !blocks.isEmpty else { return "" }

        let rootClass = options.extraRootClass.isEmpty ? "dif-md" : "dif-md \(options.extraRootClass)"
        var html = "<div class=\"\(rootClass)\">"
        var usedSlugs: [String: Int] = [:]
        for (idx, block) in blocks.enumerated() {
            let blockHTML = renderBlock(
                block,
                repoRootPath: repoRootPath,
                documentFilePath: documentFilePath,
                isStreaming: isStreaming,
                isOpenFence: openFenceIndices.contains(idx),
                mermaidAvailableWidth: mermaidAvailableWidth,
                mermaidTextStyle: mermaidTextStyle,
                options: options,
                inlineTokenReplacements: inlineTokenReplacements,
                usedSlugs: &usedSlugs
            )
            if wrapEachTopLevelBlockWithIndex {
                html += "<div class=\"md-doc-row\" data-row-index=\"\(idx)\">\(blockHTML)</div>"
            } else {
                html += blockHTML
            }
        }
        html += "</div>"

        if let cacheKey {
            htmlCacheLock.lock()
            if htmlCache[cacheKey] == nil {
                if htmlCacheOrder.count >= 512, let evicted = htmlCacheOrder.first {
                    htmlCacheOrder.removeFirst()
                    htmlCache.removeValue(forKey: evicted)
                }
                htmlCacheOrder.append(cacheKey)
            }
            htmlCache[cacheKey] = html
            htmlCacheLock.unlock()
        }
        return html
    }

    private nonisolated static func replaceInlineTokensWithPlainText(
        _ text: String,
        replacements: [String: InlineTokenReplacement]
    ) -> String {
        guard !replacements.isEmpty, !text.isEmpty else { return text }
        var out = text
        for (token, rep) in replacements where out.contains(token) {
            out = out.replacingOccurrences(of: token, with: rep.plainText)
        }
        return out
    }

    nonisolated static func renderBlock(
        _ block: MarkdownBlock,
        repoRootPath: String?,
        documentFilePath: String? = nil,
        isStreaming: Bool,
        isOpenFence: Bool,
        mermaidAvailableWidth: CGFloat?,
        mermaidTextStyle: MermaidTextStyle,
        options: RenderOptions = .standard,
        inlineTokenReplacements: [String: InlineTokenReplacement] = [:],
        usedSlugs: inout [String: Int]
    ) -> String {
        switch block {
        case .heading(let level, let text):
            let clamped = min(6, max(1, level))
            let plainForSlug = replaceInlineTokensWithPlainText(text, replacements: inlineTokenReplacements)
            let baseSlug = slugifyHeading(plainForSlug)
            let seen = usedSlugs[baseSlug, default: 0]
            usedSlugs[baseSlug] = seen + 1
            let slug = seen == 0 ? baseSlug : "\(baseSlug)-\(seen)"
            let inline = renderInline(
                text,
                repoRootPath: repoRootPath,
                documentFilePath: documentFilePath,
                isStreaming: isStreaming,
                options: options,
                inlineTokenReplacements: inlineTokenReplacements
            )
            return "<h\(clamped) id=\"\(escapeHTML(slug))\">\(inline)</h\(clamped)>"

        case .paragraph(let text):
            let inline = renderInline(
                text,
                repoRootPath: repoRootPath,
                documentFilePath: documentFilePath,
                isStreaming: isStreaming,
                options: options,
                inlineTokenReplacements: inlineTokenReplacements
            )
            return "<p>\(inline)</p>"

        case .blockquote(let innerBlocks):
            var inner = ""
            for child in innerBlocks {
                inner += renderBlock(
                    child,
                    repoRootPath: repoRootPath,
                    documentFilePath: documentFilePath,
                    isStreaming: isStreaming,
                    isOpenFence: false,
                    mermaidAvailableWidth: mermaidAvailableWidth,
                    mermaidTextStyle: mermaidTextStyle,
                    options: options,
                    inlineTokenReplacements: inlineTokenReplacements,
                    usedSlugs: &usedSlugs
                )
            }
            return "<blockquote>\(inner)</blockquote>"

        case .list(let ordered, let startIndex, let items):
            let hasTasks = items.contains { $0.isTask }
            let tag = ordered ? "ol" : "ul"
            let startAttr = (ordered && startIndex != 1) ? " start=\"\(startIndex)\"" : ""
            let classAttr = (!ordered && hasTasks) ? " class=\"md-task-list\"" : ""
            var out = "<\(tag)\(startAttr)\(classAttr)>"
            var expectedNumber = startIndex
            for item in items {
                var liAttrs = ""
                if item.isTask {
                    liAttrs += " class=\"md-task-item\""
                }
                if ordered && options.userMessageMode, let explicit = item.explicitNumber {
                    if explicit != expectedNumber {
                        liAttrs += " value=\"\(explicit)\""
                        expectedNumber = explicit
                    }
                    expectedNumber += 1
                } else if ordered {
                    expectedNumber += 1
                }
                out += "<li\(liAttrs)>"
                if item.isTask {
                    out += "<span class=\"md-task-box\(item.isChecked ? " checked" : "")\">\(item.isChecked ? "✓" : "")</span>"
                    out += "<div class=\"md-task-content\">"
                }
                if !item.text.isEmpty {
                    out += renderInline(
                        item.text,
                        repoRootPath: repoRootPath,
                        documentFilePath: documentFilePath,
                        isStreaming: isStreaming,
                        options: options,
                        inlineTokenReplacements: inlineTokenReplacements
                    )
                }
                for child in item.children {
                    out += renderBlock(
                        child,
                        repoRootPath: repoRootPath,
                        documentFilePath: documentFilePath,
                        isStreaming: isStreaming,
                        isOpenFence: false,
                        mermaidAvailableWidth: mermaidAvailableWidth,
                        mermaidTextStyle: mermaidTextStyle,
                        options: options,
                        inlineTokenReplacements: inlineTokenReplacements,
                        usedSlugs: &usedSlugs
                    )
                }
                if item.isTask {
                    out += "</div>"
                }
                out += "</li>"
            }
            out += "</\(tag)>"
            return out

        case .thematicBreak:
            return "<hr/>"

        case .table(let headers, let alignments, let rows):
            return renderTableCard(
                headers: headers,
                alignments: alignments,
                rows: rows,
                repoRootPath: repoRootPath,
                documentFilePath: documentFilePath,
                isStreaming: isStreaming,
                availableWidth: mermaidAvailableWidth,
                fontSize: mermaidTextStyle.fontSize ?? 13.0,
                options: options,
                inlineTokenReplacements: inlineTokenReplacements
            )

        case .codeBlock(let lang, let code):
            let cleanCode = replaceInlineTokensWithPlainText(code, replacements: inlineTokenReplacements)
            let normalizedLang = (lang ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedLang == "mermaid",
               let svgExport = MermaidSVGExporter.export(
                source: cleanCode,
                availableWidth: mermaidAvailableWidth,
                textStyle: mermaidTextStyle,
                allowOrientationFlip: !isOpenFence
               ) {
                return renderMermaidCard(
                    code: cleanCode,
                    kindBadge: svgExport.kindBadge,
                    svgMarkup: svgExport.svgMarkup
                )
            }
            return renderCodeCard(lang: lang, code: cleanCode)

        case .diffBlock(let code):
            let cleanCode = replaceInlineTokensWithPlainText(code, replacements: inlineTokenReplacements)
            return renderDiffCard(code: cleanCode)
        }
    }

    private nonisolated static func renderTableCard(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]],
        repoRootPath: String?,
        documentFilePath: String?,
        isStreaming: Bool,
        availableWidth: CGFloat?,
        fontSize: CGFloat,
        options: RenderOptions = .standard,
        inlineTokenReplacements: [String: InlineTokenReplacement] = [:]
    ) -> String {
        let plainHeaders = headers.map { replaceInlineTokensWithPlainText($0, replacements: inlineTokenReplacements) }
        let plainRows = rows.map { row in
            row.map { replaceInlineTokensWithPlainText($0, replacements: inlineTokenReplacements) }
        }
        let payload = AlmaWebTablePayload(headers: plainHeaders, alignments: alignments, rows: plainRows)
        let payloadAttr: String = {
            guard let data = try? JSONEncoder().encode(payload),
                  let raw = String(data: data, encoding: .utf8) else {
                return ""
            }
            return escapeHTML(raw)
        }()
        let copyLabel = escapeHTML(L("Copy", "复制"))
        let copyTitle = escapeHTML(L("Copy Markdown table or render as image", "复制表格 Markdown 原内容或复制为图片"))

        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        let (wrapStyleAttr, colgroupHTML) = buildTableColumnSizing(
            headers: plainHeaders,
            rows: plainRows,
            colCount: colCount,
            availableWidth: availableWidth,
            fontSize: fontSize
        )

        var out = "<div class=\"md-table-card\" data-table-payload=\"\(payloadAttr)\"><div class=\"md-table-wrap\"\(wrapStyleAttr)><table class=\"md-table\">\(colgroupHTML)<thead><tr>"
        for cIdx in 0..<colCount {
            let align = cIdx < alignments.count ? cssAlign(alignments[cIdx]) : "left"
            let h = cIdx < headers.count ? headers[cIdx] : ""
            let content = h.isEmpty
                ? "&nbsp;"
                : renderInline(
                    h,
                    repoRootPath: repoRootPath,
                    documentFilePath: documentFilePath,
                    isStreaming: isStreaming,
                    options: options,
                    inlineTokenReplacements: inlineTokenReplacements
                )
            out += "<th style=\"text-align:\(align)\">\(content)</th>"
        }
        out += "</tr></thead><tbody>"
        for row in rows {
            out += "<tr>"
            for cIdx in 0..<colCount {
                let align = cIdx < alignments.count ? cssAlign(alignments[cIdx]) : "left"
                let cellText = cIdx < row.count ? row[cIdx] : ""
                let content = cellText.isEmpty
                    ? "&nbsp;"
                    : renderInline(
                        cellText,
                        repoRootPath: repoRootPath,
                        documentFilePath: documentFilePath,
                        isStreaming: isStreaming,
                        options: options,
                        inlineTokenReplacements: inlineTokenReplacements
                    )
                out += "<td style=\"text-align:\(align)\">\(content)</td>"
            }
            out += "</tr>"
        }
        out += """
        </tbody></table></div><div class="md-table-actions"><button type="button" class="md-table-copy-btn" data-action="copy-table-menu" title="\(copyTitle)">\(Self.copyIconSVG)<span>\(copyLabel)</span>\(Self.chevronDownSVG)</button></div></div>
        """
        return out
    }

    private nonisolated static func buildTableColumnSizing(
        headers: [String],
        rows: [[String]],
        colCount: Int,
        availableWidth: CGFloat?,
        fontSize: CGFloat
    ) -> (wrapStyleAttr: String, colgroupHTML: String) {
        guard colCount > 0 else { return ("", "") }
        let effectiveWidth = max(240, availableWidth ?? 720)
        let resolvedFont = max(10, fontSize)

        if let fitted = MarkdownTableColumnLayout.resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: effectiveWidth,
            fontSize: resolvedFont
        ), fitted.count == colCount {
            let total = max(1, fitted.reduce(0, +))
            let minColRatio = max(0.02, (fitted.min() ?? 64) / total)
            let minTableWidth = min(effectiveWidth, ceil(48.0 / minColRatio))
            var cols = "<colgroup>"
            let posix = Locale(identifier: "en_US_POSIX")
            for width in fitted {
                let pct = (width / total) * 100.0
                cols += String(format: "<col style=\"width:%.3f%%\"/>", locale: posix, pct)
            }
            cols += "</colgroup>"
            let styleAttr = " style=\"--md-table-layout:fixed;--md-table-min-w:\(Int(minTableWidth))px;\""
            return (styleAttr, cols)
        }

        let scrollable = MarkdownTableColumnLayout.resolveScrollableColumnWidths(
            headers: headers,
            rows: rows,
            minTotalWidth: effectiveWidth,
            fontSize: resolvedFont
        )
        guard scrollable.count == colCount else { return ("", "") }
        let totalW = max(effectiveWidth, ceil(scrollable.reduce(0, +)))
        var cols = "<colgroup>"
        for width in scrollable {
            cols += "<col style=\"width:\(Int(ceil(width)))px;\"/>"
        }
        cols += "</colgroup>"
        let styleAttr = " style=\"--md-table-layout:fixed;--md-table-w:\(Int(totalW))px;\""
        return (styleAttr, cols)
    }

    private nonisolated static func cssAlign(_ align: MarkdownTableAlignment) -> String {
        switch align {
        case .leading: return "left"
        case .center: return "center"
        case .trailing: return "right"
        }
    }

    private nonisolated static let copyIconSVG = "<svg class=\"md-btn-ico\" width=\"11\" height=\"11\" viewBox=\"0 0 16 16\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><rect x=\"5.5\" y=\"5.5\" width=\"8\" height=\"8\" rx=\"1.6\"/><path d=\"M3.5 10.5H3A1.5 1.5 0 0 1 1.5 9V3A1.5 1.5 0 0 1 3 1.5h6A1.5 1.5 0 0 1 10.5 3v.5\"/></svg>"
    private nonisolated static let wrapIconSVG = "<svg class=\"md-btn-ico\" width=\"11\" height=\"11\" viewBox=\"0 0 16 16\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M2.5 4h11\"/><path d=\"M2.5 8h8a2.25 2.25 0 0 1 0 4.5H7.5\"/><path d=\"M9.2 10.7L7.3 12.5l1.9 1.8\"/><path d=\"M2.5 12.5h2.5\"/></svg>"
    private nonisolated static let chevronDownSVG = "<svg class=\"md-btn-chev\" width=\"8\" height=\"8\" viewBox=\"0 0 12 12\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M3 4.5L6 7.5L9 4.5\"/></svg>"

    private nonisolated static func renderWrapButton(iconOnly: Bool = false) -> String {
        let wrapLabel = escapeHTML(L("Wrap", "换行"))
        let enableTitle = escapeHTML(L("Enable soft wrap for long lines", "开启长行自动换行"))
        let disableTitle = escapeHTML(L("Disable soft wrap (horizontal scroll)", "关闭自动换行（横向滚动）"))
        let labelHTML = iconOnly ? "" : "<span>\(wrapLabel)</span>"
        return "<button type=\"button\" class=\"md-mini-btn md-wrap-btn\" data-action=\"toggle-code-wrap\" aria-pressed=\"false\" title=\"\(enableTitle)\" aria-label=\"\(enableTitle)\" data-title-wrap=\"\(enableTitle)\" data-title-nowrap=\"\(disableTitle)\">\(Self.wrapIconSVG)\(labelHTML)</button>"
    }

    private nonisolated static func renderMermaidCard(
        code: String,
        kindBadge: String,
        svgMarkup: String
    ) -> String {
        let copyLabel = escapeHTML(L("Copy", "复制"))
        let copyTitle = escapeHTML(L("Copy Original or Image", "复制原内容或复制为图片"))
        let sourceLabel = escapeHTML(L("Source", "源码"))
        let diagramLabel = escapeHTML(L("Diagram", "图表"))
        let browserLabel = escapeHTML(L("Browser", "浏览器"))
        let wrapButton = renderWrapButton(iconOnly: true)
        let encodedCode = escapeHTML(code)
        return """
        <div class="md-code-card md-mermaid-card" data-mermaid-source="\(encodedCode)">
            <div class="md-code-hdr">
                <span class="md-code-lang">mermaid · \(escapeHTML(kindBadge))</span>
                <div class="md-code-actions">
                    <button type="button" class="md-mini-btn" data-action="toggle-mermaid-src" data-label-src="\(sourceLabel)" data-label-diag="\(diagramLabel)">\(sourceLabel)</button>
                    \(wrapButton)
                    <button type="button" class="md-mini-btn" data-action="open-mermaid-browser">\(browserLabel)</button>
                    <button type="button" class="md-mini-btn" data-action="copy-mermaid-menu" title="\(copyTitle)">\(Self.copyIconSVG)<span>\(copyLabel)</span>\(Self.chevronDownSVG)</button>
                </div>
            </div>
            <div class="md-mermaid-body">\(svgMarkup)</div>
            <pre class="md-code-pre md-mermaid-src"><code>\(encodedCode)</code></pre>
        </div>
        """
    }

    private nonisolated static func renderCodeCard(lang: String?, code: String) -> String {
        let trimmedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerLang = trimmedLang.lowercased()
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: trimmedLang)
        let highlighted = renderHighlightedCode(code: code, spec: spec, rawLang: trimmedLang)
        let copyLabel = escapeHTML(L("Copy", "复制"))
        let wrapButton = renderWrapButton()
        let canOpenInBrowser = (lowerLang == "html" || lowerLang == "htm" || lowerLang == "svg")
        let browserButton = canOpenInBrowser
            ? "<button type=\"button\" class=\"md-mini-btn\" data-action=\"open-code-browser\" data-lang=\"\(escapeHTML(lowerLang))\">\(escapeHTML(L("Browser", "浏览器")))</button>"
            : ""
        let langBadge = trimmedLang.isEmpty ? "text" : escapeHTML(trimmedLang)
        let langClass = spec.name == "Go" ? " lang-go" : ""
        return """
        <div class="md-code-card\(langClass)" data-code-lang="\(escapeHTML(trimmedLang))" data-code-source="\(escapeHTML(code))">
            <div class="md-code-hdr">
                <span class="md-code-lang">\(langBadge)</span>
                <div class="md-code-actions">\(wrapButton)\(browserButton)<button type="button" class="md-mini-btn" data-action="copy-code">\(copyLabel)</button></div>
            </div>
            <pre class="md-code-pre"><code>\(highlighted)</code></pre>
        </div>
        """
    }

    /// Syntax-highlights a standalone code snippet (e.g. quoted code cards inside user bubbles).
    nonisolated static func renderHighlightedCodeSnippet(
        code: String,
        language: String?,
        filePath: String?
    ) -> (html: String, isGo: Bool) {
        let candidate = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedLang: String = {
            if !candidate.isEmpty { return candidate }
            if let filePath, !filePath.isEmpty {
                return URL(fileURLWithPath: filePath).pathExtension.lowercased()
            }
            return ""
        }()
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: resolvedLang)
        let html = renderHighlightedCode(code: code, spec: spec, rawLang: resolvedLang)
        return (html, spec.name == "Go")
    }

    private nonisolated static func renderHighlightedCode(
        code: String,
        spec: LanguageSpec,
        rawLang: String?
    ) -> String {
        guard spec.family != .plain else { return escapeHTML(code) }
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count <= 450 else { return escapeHTML(code) }
        let spanLines = MarkdownSyntaxSpanCache.shared.spans(for: code, rawLang: rawLang, lines: lines, spec: spec)
        var out = ""
        out.reserveCapacity(code.utf8.count * 2)
        for (idx, line) in lines.enumerated() {
            if idx > 0 { out.append("\n") }
            let spans = idx < spanLines.count ? spanLines[idx] : []
            if spans.isEmpty {
                out += escapeHTML(line)
                continue
            }
            let utf16 = line.utf16
            var cursor = utf16.startIndex
            var offset = 0
            for span in spans {
                let s = max(offset, Int(span.start))
                let e = min(utf16.count, Int(span.start + span.length))
                guard s < e else { continue }
                if s > offset {
                    let gapStart = utf16.index(utf16.startIndex, offsetBy: offset)
                    let gapEnd = utf16.index(utf16.startIndex, offsetBy: s)
                    out += escapeHTML(String(decoding: Array(utf16[gapStart..<gapEnd]), as: UTF16.self))
                }
                let runStart = utf16.index(utf16.startIndex, offsetBy: s)
                let runEnd = utf16.index(utf16.startIndex, offsetBy: e)
                let tokenText = String(decoding: Array(utf16[runStart..<runEnd]), as: UTF16.self)
                if span.kind == .plain {
                    out += escapeHTML(tokenText)
                } else {
                    out += "<span class=\"tok-\(span.kind.rawValue)\">\(escapeHTML(tokenText))</span>"
                }
                offset = e
                cursor = runEnd
            }
            if cursor < utf16.endIndex {
                out += escapeHTML(String(decoding: Array(utf16[cursor..<utf16.endIndex]), as: UTF16.self))
            }
        }
        return out
    }

    private nonisolated static func renderDiffCard(code: String) -> String {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var additions = 0
        var deletions = 0
        var body = ""
        for (idx, line) in lines.enumerated() {
            if idx > 0 { body += "\n" }
            let cls: String
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff --git") || line.hasPrefix("index ") {
                cls = "md-diff-line md-diff-meta"
            } else if line.hasPrefix("@@") {
                cls = "md-diff-line md-diff-hunk"
            } else if line.hasPrefix("+") {
                additions += 1
                cls = "md-diff-line md-diff-add"
            } else if line.hasPrefix("-") {
                deletions += 1
                cls = "md-diff-line md-diff-del"
            } else {
                cls = "md-diff-line"
            }
            body += "<span class=\"\(cls)\">\(escapeHTML(line))</span>"
        }
        let copyLabel = escapeHTML(L("Copy", "复制"))
        let wrapButton = renderWrapButton()
        let statsHTML = "<span style=\"color:var(--dif-added);margin-left:6px;\">+\(additions)</span><span style=\"color:var(--dif-removed);margin-left:4px;\">-\(deletions)</span>"
        return """
        <div class="md-code-card" data-code-lang="diff" data-code-source="\(escapeHTML(code))">
            <div class="md-code-hdr">
                <span class="md-code-lang">diff \(statsHTML)</span>
                <div class="md-code-actions">\(wrapButton)<button type="button" class="md-mini-btn" data-action="copy-code">\(copyLabel)</button></div>
            </div>
            <pre class="md-code-pre"><code>\(body)</code></pre>
        </div>
        """
    }

    // MARK: - Inline Formatting + Images + Auto-Linked Repo Paths

    nonisolated static func renderInline(
        _ text: String,
        repoRootPath: String?,
        documentFilePath: String? = nil,
        isStreaming: Bool = false,
        options: RenderOptions = .standard,
        inlineTokenReplacements: [String: InlineTokenReplacement] = [:]
    ) -> String {
        guard !text.isEmpty else { return "" }
        // Split out inline Markdown images `![alt](src)` outside code spans before passing text segments to `MarkdownInlineRichParser`.
        let segments = splitInlineImages(in: text, isStreaming: isStreaming)
        var out = ""
        var atLineStart = options.preserveLeadingWhitespace
        for seg in segments {
            switch seg {
            case .text(let chunk):
                let normalized = options.userMessageMode
                    ? chunk
                    : MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: chunk)
                let linked = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
                let runs = MarkdownInlineRichParser.parse(
                    linked,
                    isStreaming: isStreaming,
                    userMessageMode: options.userMessageMode
                )
                for run in runs {
                    out += renderStyledRun(
                        run,
                        preserveLeadingWhitespace: options.preserveLeadingWhitespace,
                        atLineStart: &atLineStart,
                        inlineTokenReplacements: inlineTokenReplacements
                    )
                }
            case .image(let alt, let src):
                atLineStart = false
                if let resolved = resolveImageSrc(src, repoRootPath: repoRootPath, documentFilePath: documentFilePath) {
                    out += "<img class=\"md-img\" src=\"\(escapeHTML(resolved))\" data-md-src=\"\(escapeHTML(src))\" alt=\"\(escapeHTML(alt))\" decoding=\"async\"/>"
                } else {
                    out += escapeHTML(alt.isEmpty ? src : alt)
                }
            }
        }
        return out
    }

    private nonisolated static func renderStyledRun(
        _ run: MarkdownInlineStyledRun,
        preserveLeadingWhitespace: Bool = false,
        atLineStart: inout Bool,
        inlineTokenReplacements: [String: InlineTokenReplacement] = [:]
    ) -> String {
        let style = run.style
        var content = ""
        if preserveLeadingWhitespace && !style.isCode {
            let pieces = run.text.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, piece) in pieces.enumerated() {
                if idx > 0 {
                    content += "<br/>"
                    atLineStart = true
                }
                if piece.isEmpty { continue }
                if atLineStart {
                    var cursor = piece.startIndex
                    while cursor < piece.endIndex, piece[cursor] == " " || piece[cursor] == "\t" {
                        cursor = piece.index(after: cursor)
                    }
                    if cursor > piece.startIndex {
                        let spaces = String(piece[..<cursor])
                        content += "<span class=\"tl-leading-ws\" data-leading-whitespace=\"true\">\(escapeHTML(spaces))</span>"
                    }
                    if cursor < piece.endIndex {
                        atLineStart = false
                        content += escapeHTML(String(piece[cursor...]))
                    }
                } else {
                    content += escapeHTML(String(piece))
                }
            }
        } else {
            content = escapeHTML(run.text).replacingOccurrences(of: "\n", with: "<br/>")
            if !run.text.isEmpty {
                atLineStart = run.text.hasSuffix("\n")
            }
        }

        if !inlineTokenReplacements.isEmpty {
            for (token, rep) in inlineTokenReplacements where content.contains(token) {
                let replacement = style.isCode ? escapeHTML(rep.plainText) : rep.html
                content = content.replacingOccurrences(of: token, with: replacement)
            }
        }

        if style.isCode {
            content = "<code class=\"md-inline-code\">\(content)</code>"
        } else if style.isKbd {
            content = "<kbd>\(content)</kbd>"
        }

        if style.isBold { content = "<strong>\(content)</strong>" }
        if style.isItalic { content = "<em>\(content)</em>" }
        if style.isUnderline { content = "<u>\(content)</u>" }
        if style.isStrikethrough { content = "<s>\(content)</s>" }
        if style.isHighlight { content = "<mark>\(content)</mark>" }
        if style.isSmall { content = "<small>\(content)</small>" }
        if style.baselineMode == .superscript { content = "<sup>\(content)</sup>" }
        if style.baselineMode == .subscript { content = "<sub>\(content)</sub>" }

        var extraStyles: [String] = []
        if let w = style.weightOverride {
            extraStyles.append("font-weight:\(Int(w.cssWeight))")
        }
        if let fam = style.familyOverride {
            switch fam {
            case .serif:
                extraStyles.append("font-family:Georgia, 'Times New Roman', serif")
            case .sans:
                extraStyles.append("font-family:-apple-system, BlinkMacSystemFont, sans-serif")
            case .mono:
                extraStyles.append("font-family:ui-monospace, SFMono-Regular, Menlo, monospace")
            case .custom(let name):
                let safe = name.replacingOccurrences(of: "'", with: "")
                extraStyles.append("font-family:'\(escapeHTML(safe))', sans-serif")
            }
        }
        if !extraStyles.isEmpty {
            content = "<span style=\"\(extraStyles.joined(separator: ";"))\">\(content)</span>"
        }
        if let link = style.link {
            content = "<a href=\"\(escapeHTML(link.absoluteString))\">\(content)</a>"
        }
        return content
    }

    private enum InlineSegment {
        case text(String)
        case image(alt: String, src: String)
    }

    private nonisolated static func splitInlineImages(in text: String, isStreaming: Bool) -> [InlineSegment] {
        guard text.contains("![") else { return [.text(text)] }
        let chars = Array(text)
        var out: [InlineSegment] = []
        var bufStart = 0
        var i = 0
        var inCodeLen: Int? = nil

        while i < chars.count {
            let c = chars[i]
            if c == "\\" && inCodeLen == nil {
                i += 2
                continue
            }
            if c == "`" {
                let start = i
                while i < chars.count && chars[i] == "`" { i += 1 }
                let len = i - start
                if let expected = inCodeLen {
                    if len == expected { inCodeLen = nil }
                } else {
                    inCodeLen = len
                }
                continue
            }
            if inCodeLen == nil,
               c == "!",
               i + 1 < chars.count,
               chars[i + 1] == "[" {
                if let closeBracket = chars[(i + 2)...].firstIndex(of: "]"),
                   closeBracket + 1 < chars.count,
                   chars[closeBracket + 1] == "(" {
                    var cursor = closeBracket + 2
                    var depth = 1
                    var escaped = false
                    while cursor < chars.count, depth > 0 {
                        let ch = chars[cursor]
                        if escaped {
                            escaped = false
                        } else if ch == "\\" {
                            escaped = true
                        } else if ch == "(" {
                            depth += 1
                        } else if ch == ")" {
                            depth -= 1
                        }
                        if depth > 0 {
                            cursor += 1
                        }
                    }
                    if depth == 0 {
                        if i > bufStart {
                            out.append(.text(String(chars[bufStart..<i])))
                        }
                        let alt = String(chars[(i + 2)..<closeBracket])
                        let rawSrc = String(chars[(closeBracket + 2)..<cursor])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanSrc = rawSrc.split(separator: " ", maxSplits: 1).first.map(String.init) ?? rawSrc
                        out.append(.image(alt: alt, src: cleanSrc))
                        i = cursor + 1
                        bufStart = i
                        continue
                    } else if isStreaming {
                        // Withhold unfinished streaming `![alt](...`
                        if i > bufStart {
                            out.append(.text(String(chars[bufStart..<i])))
                        }
                        return out
                    }
                }
            }
            i += 1
        }
        if bufStart < chars.count {
            out.append(.text(String(chars[bufStart..<chars.count])))
        }
        return out
    }

    private nonisolated static func resolveImageSrc(
        _ raw: String,
        repoRootPath: String?,
        documentFilePath: String?
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("data:image/") {
            return trimmed
        }
        if lower.hasPrefix("file://"), let url = URL(string: trimmed) {
            return AlmaWebAssetRegistry.localFileURLString(for: url.path)
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return AlmaWebAssetRegistry.localFileURLString(for: expanded)
        }
        if let documentFilePath, !documentFilePath.isEmpty {
            let docDir = URL(fileURLWithPath: documentFilePath).deletingLastPathComponent()
            let candidate = docDir.appendingPathComponent(trimmed).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: candidate) {
                return AlmaWebAssetRegistry.localFileURLString(for: candidate)
            }
        }
        if let repoRootPath, !repoRootPath.isEmpty {
            let candidate = URL(fileURLWithPath: repoRootPath).appendingPathComponent(trimmed).standardizedFileURL.path
            return AlmaWebAssetRegistry.localFileURLString(for: candidate)
        }
        return nil
    }
}

// MARK: - Shared Table & Mermaid Copy Menu Helper

struct AlmaWebTablePayload: Codable, Sendable {
    let headers: [String]
    let alignments: [String]
    let rows: [[String]]

    nonisolated init(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]]) {
        self.headers = headers
        self.alignments = alignments.map { align in
            switch align {
            case .leading: return "l"
            case .center: return "c"
            case .trailing: return "r"
            }
        }
        self.rows = rows
    }

    nonisolated var markdownTableAlignments: [MarkdownTableAlignment] {
        alignments.map { token in
            switch token {
            case "c": return .center
            case "r": return .trailing
            default: return .leading
            }
        }
    }
}

@MainActor
enum AlmaWebCopyMenuHelper {
    private final class MenuActionTarget: NSObject {
        private let handler: () -> Void
        init(_ handler: @escaping () -> Void) {
            self.handler = handler
            super.init()
        }
        @objc func performAction(_ sender: NSMenuItem) {
            handler()
        }
    }

    static let sharedMarkdownActionHelpersJS: String = """
    (function(){
        if (window.__difHandleMarkdownButtonClick) return;
        let menuSeq = 0;
        window.__difFinishCopyMenu = function(menuID, flashLabel) {
            if (!menuID) return;
            const btn = document.querySelector('button[data-copy-menu-id="' + menuID + '"]');
            if (!btn) return;
            btn.removeAttribute('data-copy-menu-id');
            const tableActions = btn.closest('.md-table-actions');
            if (tableActions) tableActions.classList.remove('menu-open');
            if (!flashLabel) return;
            if (!btn._difOrigHTML) btn._difOrigHTML = btn.innerHTML;
            if (btn._difCopyTimer) clearTimeout(btn._difCopyTimer);
            btn.classList.add('copied');
            if (tableActions) tableActions.classList.add('copied');
            btn.textContent = '✓ ' + flashLabel;
            btn._difCopyTimer = setTimeout(function(){
                btn.classList.remove('copied');
                if (tableActions) tableActions.classList.remove('copied');
                if (btn._difOrigHTML) btn.innerHTML = btn._difOrigHTML;
                btn._difCopyTimer = 0;
            }, 1300);
        };
        window.__difSetCodeWrapState = function(card, wrapped) {
            if (!card) return false;
            const isWrapped = !!wrapped;
            card.classList.toggle('soft-wrap', isWrapped);
            const wrapBtn = card.querySelector(':scope > .md-code-hdr .md-wrap-btn');
            if (wrapBtn) {
                wrapBtn.classList.toggle('active', isWrapped);
                wrapBtn.setAttribute('aria-pressed', isWrapped ? 'true' : 'false');
                const nextTitle = isWrapped
                    ? (wrapBtn.getAttribute('data-title-nowrap') || 'Disable soft wrap')
                    : (wrapBtn.getAttribute('data-title-wrap') || 'Enable soft wrap');
                wrapBtn.setAttribute('title', nextTitle);
                wrapBtn.setAttribute('aria-label', nextTitle);
            }
            return isWrapped;
        };
        window.__difHandleMarkdownButtonClick = function(btn, post) {
            const act = btn.getAttribute('data-action');
            if (act === 'copy-table-menu') {
                const tableCard = btn.closest('.md-table-card');
                if (!tableCard) return;
                const payload = tableCard.getAttribute('data-table-payload') || '';
                if (!payload) return;
                menuSeq += 1;
                const menuID = 'm' + menuSeq;
                if (!btn._difOrigHTML) btn._difOrigHTML = btn.innerHTML;
                btn.setAttribute('data-copy-menu-id', menuID);
                const tableActions = btn.closest('.md-table-actions');
                if (tableActions) tableActions.classList.add('menu-open');
                const rect = btn.getBoundingClientRect();
                post({
                    type: 'action',
                    action: 'copy-table-menu',
                    payload: payload,
                    menuID: menuID,
                    x: rect.left,
                    y: rect.bottom + 2
                });
                return;
            }
            if (act === 'copy-mermaid-menu') {
                const card = btn.closest('.md-mermaid-card');
                if (!card) return;
                const src = card.getAttribute('data-mermaid-source') || '';
                menuSeq += 1;
                const menuID = 'm' + menuSeq;
                if (!btn._difOrigHTML) btn._difOrigHTML = btn.innerHTML;
                btn.setAttribute('data-copy-menu-id', menuID);
                const rect = btn.getBoundingClientRect();
                post({
                    type: 'action',
                    action: 'copy-mermaid-menu',
                    code: src,
                    menuID: menuID,
                    x: rect.left,
                    y: rect.bottom + 2
                });
                return;
            }
            const card = btn.closest('.md-code-card');
            if (!card) return;
            if (act === 'copy-code') {
                const src = card.getAttribute('data-code-source') || card.getAttribute('data-mermaid-source') || '';
                post({ type: 'copyText', text: src });
                const orig = btn.textContent;
                btn.classList.add('copied');
                btn.textContent = '✓';
                setTimeout(function(){ btn.classList.remove('copied'); btn.textContent = orig; }, 1200);
            } else if (act === 'toggle-mermaid-src') {
                const showing = card.classList.toggle('show-source');
                btn.textContent = showing ? (btn.getAttribute('data-label-diag') || 'Diagram') : (btn.getAttribute('data-label-src') || 'Source');
            } else if (act === 'toggle-code-wrap') {
                window.__difSetCodeWrapState(card, !card.classList.contains('soft-wrap'));
            } else if (act === 'open-code-browser') {
                post({ type: 'action', action: 'open-code-browser', code: card.getAttribute('data-code-source') || '', lang: btn.getAttribute('data-lang') || 'html' });
            } else if (act === 'open-mermaid-browser') {
                post({ type: 'action', action: 'open-mermaid-browser', code: card.getAttribute('data-mermaid-source') || '' });
            }
        };
    })();
    """

    static func anchorPoint(from body: [String: Any], in webView: WKWebView) -> NSPoint? {
        guard let x = (body["x"] as? NSNumber)?.doubleValue,
              let y = (body["y"] as? NSNumber)?.doubleValue else { return nil }
        let flippedY = webView.isFlipped ? CGFloat(y) : (webView.bounds.height - CGFloat(y))
        return NSPoint(x: CGFloat(x), y: flippedY)
    }

    static func presentTableCopyMenu(
        payloadJSON: String,
        repoRootPath: String?,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        webView: WKWebView,
        anchorPoint: NSPoint,
        menuID: String?
    ) {
        guard let data = payloadJSON.data(using: .utf8),
              let payload = try? JSONDecoder().decode(AlmaWebTablePayload.self, from: data) else {
            finishCopyMenu(in: webView, menuID: menuID, flashLabel: nil)
            return
        }
        var chosenLabel: String? = nil
        let alignments = payload.markdownTableAlignments

        let copyTextTarget = MenuActionTarget {
            let md = MarkdownTableView.markdownSource(
                headers: payload.headers,
                alignments: alignments,
                rows: payload.rows
            )
            AgentSnapshotClipboard.copyText(md)
            chosenLabel = L("Copied", "已复制")
        }
        let copyImgTarget = MenuActionTarget {
            if AgentSnapshotClipboard.copyTableAsImage(
                headers: payload.headers,
                alignments: alignments,
                rows: payload.rows,
                repoRootPath: repoRootPath,
                fontSize: fontSize,
                colorScheme: colorScheme
            ) {
                chosenLabel = L("Copied Image", "已复制图片")
            }
        }

        let menu = NSMenu()
        let textItem = NSMenuItem(
            title: L("Copy Original (Markdown)", "复制原内容 (Markdown)"),
            action: #selector(MenuActionTarget.performAction(_:)),
            keyEquivalent: ""
        )
        textItem.target = copyTextTarget
        textItem.image = NSImage(systemSymbolName: "doc.on.text", accessibilityDescription: nil)
        menu.addItem(textItem)

        let imgItem = NSMenuItem(
            title: L("Copy as Image", "复制为图片"),
            action: #selector(MenuActionTarget.performAction(_:)),
            keyEquivalent: ""
        )
        imgItem.target = copyImgTarget
        imgItem.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        menu.addItem(imgItem)

        _ = withExtendedLifetime((copyTextTarget, copyImgTarget)) {
            menu.popUp(positioning: nil, at: anchorPoint, in: webView)
        }
        finishCopyMenu(in: webView, menuID: menuID, flashLabel: chosenLabel)
    }

    static func presentMermaidCopyMenu(
        source: String,
        colorScheme: ColorScheme,
        webView: WKWebView,
        anchorPoint: NSPoint,
        menuID: String?
    ) {
        var chosenLabel: String? = nil
        let copyTextTarget = MenuActionTarget {
            AgentSnapshotClipboard.copyText(source)
            chosenLabel = L("Copied", "已复制")
        }
        let parsedDiagram: MermaidDiagram? = {
            if case .parsed(let diagram) = MermaidDiagramParser.inspect(source) {
                return diagram
            }
            return nil
        }()
        let copyImgTarget = MenuActionTarget {
            if let parsedDiagram,
               AgentSnapshotClipboard.copyMermaidDiagramAsImage(parsedDiagram, colorScheme: colorScheme) {
                chosenLabel = L("Copied Image", "已复制图片")
            }
        }

        let menu = NSMenu()
        let textItem = NSMenuItem(
            title: L("Copy Original (Mermaid)", "复制原内容 (Mermaid 代码)"),
            action: #selector(MenuActionTarget.performAction(_:)),
            keyEquivalent: ""
        )
        textItem.target = copyTextTarget
        textItem.image = NSImage(systemSymbolName: "doc.on.text", accessibilityDescription: nil)
        menu.addItem(textItem)

        if parsedDiagram != nil {
            let imgItem = NSMenuItem(
                title: L("Copy as Image", "复制为图片"),
                action: #selector(MenuActionTarget.performAction(_:)),
                keyEquivalent: ""
            )
            imgItem.target = copyImgTarget
            imgItem.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            menu.addItem(imgItem)
        }

        _ = withExtendedLifetime((copyTextTarget, copyImgTarget)) {
            menu.popUp(positioning: nil, at: anchorPoint, in: webView)
        }
        finishCopyMenu(in: webView, menuID: menuID, flashLabel: chosenLabel)
    }

    private static func finishCopyMenu(in webView: WKWebView, menuID: String?, flashLabel: String?) {
        guard let menuID, !menuID.isEmpty,
              let idData = try? JSONEncoder().encode(menuID),
              let idJSON = String(data: idData, encoding: .utf8) else {
            return
        }
        let labelJSON: String = {
            guard let flashLabel,
                  let data = try? JSONEncoder().encode(flashLabel),
                  let str = String(data: data, encoding: .utf8) else {
                return "null"
            }
            return str
        }()
        webView.evaluateJavaScript(
            "window.__difFinishCopyMenu && window.__difFinishCopyMenu(\(idJSON), \(labelJSON));",
            completionHandler: nil
        )
    }
}

// MARK: - WebKit Selection to Markdown Serializer

enum AlmaWebSelectionMarkdownSerializer {
    nonisolated static let scriptSource: String = #"""
    (function(){
        if (window.__difSelectionToMarkdown) return;

        const IGNORED_SELECTOR = [
            '[hidden]',
            '[data-dif-md-skip="1"]',
            '.md-code-hdr',
            '.md-table-actions',
            '.md-task-box',
            'button',
            'noscript',
            'script',
            'style',
            '.tl-assistant-footer',
            '.tl-user-footer',
            '.tl-hover-tools',
            '.tl-time-label',
            '.tl-p-time-host',
            '.tl-p-dur',
            '.tl-p-timer-pill',
            '.tl-p-running-bar',
            '.tl-turn-meta',
            '.tl-chip-strip',
            '.tl-bubble-footer',
            '.tl-ref-row',
            '.tl-actions',
            '.tl-handover',
            '.tl-earlier-banner',
            '.tl-activity-hdr',
            '.tl-phase-badge',
            '.tl-phase-overflow',
            '.tl-phase-subhdr',
            '.tl-orb-canvas',
            '.tl-svg'
        ].join(',');

        const INLINE_WRAP_MAP = {
            STRONG: ['**', '**'], B: ['**', '**'],
            EM: ['*', '*'], I: ['*', '*'],
            S: ['~~', '~~'], DEL: ['~~', '~~'], STRIKE: ['~~', '~~'],
            MARK: ['==', '=='],
            U: ['<u>', '</u>'],
            SUP: ['<sup>', '</sup>'],
            SUB: ['<sub>', '</sub>']
        };

        const BLOCK_TAGS = new Set([
            'H1','H2','H3','H4','H5','H6',
            'P','BLOCKQUOTE','UL','OL','LI','PRE','HR','TABLE','DIV','SECTION','ARTICLE'
        ]);

        const COLLAPSE_RULES = [
            ['.md-mermaid-src', '.md-code-card', 'show-source'],
            ['.tl-prompt-collapse', null, 'open'],
            ['.tl-activity-body', '.tl-activity-cluster', 'open'],
            ['.tl-tool-collapse', '.tl-tool-row', 'open'],
            ['.tl-p-collapse', '.tl-p-panel', 'open'],
            ['.tl-p-think-collapse', '.tl-p-think', 'open'],
            ['.tl-p-tool-collapse', '.tl-p-tool-well, .tl-p-tool-item', 'open'],
            ['.tl-p-output-collapse', '.tl-p-output-wrap', 'open']
        ];

        function closestEl(node, selector) {
            if (!node) return null;
            const el = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
            return (el && typeof el.closest === 'function') ? el.closest(selector) : null;
        }

        function isIgnoredEl(el) {
            return !!(el && el.nodeType === Node.ELEMENT_NODE
                && typeof el.matches === 'function'
                && el.matches(IGNORED_SELECTOR));
        }

        function isBlockElement(el) {
            return !!(el && el.nodeType === Node.ELEMENT_NODE && BLOCK_TAGS.has(el.tagName));
        }

        function parseOlNum(el, attr, fallback) {
            const raw = el && el.getAttribute ? el.getAttribute(attr) : null;
            if (raw === null || raw === '') return fallback;
            const n = parseInt(raw, 10);
            return isNaN(n) ? fallback : n;
        }

        function taskMarker(li) {
            if (!li || !li.classList || !li.classList.contains('md-task-item')) return null;
            const box = li.querySelector(':scope > .md-task-box');
            return (box && box.classList && box.classList.contains('checked')) ? '- [x] ' : '- [ ] ';
        }

        function maxBacktickRun(str) {
            let maxRun = 0, cur = 0;
            for (let i = 0; i < str.length; i++) {
                if (str.charCodeAt(i) === 96) {
                    cur++;
                    if (cur > maxRun) maxRun = cur;
                } else {
                    cur = 0;
                }
            }
            return maxRun;
        }

        function makeInlineCode(raw) {
            const text = String(raw || '').replace(/\r\n?/g, '\n');
            if (!text) return '';
            const ticks = '`'.repeat(maxBacktickRun(text) + 1);
            const needsPad = text.startsWith('`') || text.endsWith('`')
                || (text.startsWith(' ') && text.endsWith(' ') && text.trim().length > 0);
            return needsPad ? (ticks + ' ' + text + ' ' + ticks) : (ticks + text + ticks);
        }

        function makeFence(raw, lang) {
            let body = String(raw || '').replace(/\r\n?/g, '\n');
            if (body.endsWith('\n')) body = body.slice(0, -1);
            const ticks = '`'.repeat(Math.max(3, maxBacktickRun(body) + 1));
            const cleanLang = String(lang || '').trim().split(/\s+/)[0] || '';
            return ticks + cleanLang + '\n' + body + '\n' + ticks;
        }

        function wrapPreservingWS(inner, open, close) {
            if (!inner || !inner.trim()) return inner || '';
            const m = inner.match(/^(\s*)([\s\S]*?)(\s*)$/);
            return m ? (m[1] + open + m[2] + close + m[3]) : (open + inner + close);
        }

        function formatDestination(url) {
            const trimmed = String(url || '').trim();
            if (!trimmed) return '';
            if (/[\s()<>]/.test(trimmed)) {
                return '<' + trimmed.replace(/[<>]/g, function(ch){ return ch === '<' ? '%3C' : '%3E'; }) + '>';
            }
            return trimmed;
        }

        function escapeAltText(alt) {
            return String(alt || '').replace(/\r\n?/g, '\n').replace(/\n+/g, ' ').replace(/\]/g, '\\]');
        }

        function escapeUnescapedPipes(str) {
            let out = '';
            let backslashes = 0;
            for (let i = 0; i < str.length; i++) {
                const ch = str.charAt(i);
                if (ch === '\\') {
                    backslashes++;
                    out += ch;
                } else if (ch === '|') {
                    out += (backslashes % 2 === 0) ? '\\|' : '|';
                    backslashes = 0;
                } else {
                    backslashes = 0;
                    out += ch;
                }
            }
            return out;
        }

        function escapeTableCell(str) {
            const normalized = String(str || '')
                .replace(/\r\n?/g, '\n')
                .trim()
                .replace(/\n+/g, '<br>');
            return escapeUnescapedPipes(normalized);
        }

        function alignToken(align) {
            const a = String(align || '').toLowerCase();
            if (a === 'center' || a === 'c') return ':---:';
            if (a === 'right' || a === 'r') return '---:';
            return ':---';
        }

        function serializeTableNode(tableRoot) {
            const trs = Array.from(tableRoot.querySelectorAll('tr'));
            if (!trs.length) return '';
            const parsedRows = [];
            let maxCols = 0;
            const alignments = [];
            for (let i = 0; i < trs.length; i++) {
                const cellEls = Array.from(trs[i].children).filter(function(c){
                    return c.tagName === 'TH' || c.tagName === 'TD';
                });
                if (!cellEls.length) continue;
                const rowVals = [];
                for (let c = 0; c < cellEls.length; c++) {
                    const cell = cellEls[c];
                    const align = (cell.style && cell.style.textAlign) || 'left';
                    const span = Math.max(1, parseInt(cell.getAttribute('colspan') || '1', 10) || 1);
                    const cellMd = escapeTableCell(serializeChildren(cell, { inTableCell: true }));
                    for (let s = 0; s < span; s++) {
                        if (alignments.length <= rowVals.length) alignments.push(align);
                        rowVals.push(s === 0 ? cellMd : '');
                    }
                }
                if (rowVals.length > maxCols) maxCols = rowVals.length;
                parsedRows.push(rowVals);
            }
            if (!parsedRows.length || maxCols <= 0) return '';
            function padRow(r) {
                const out = [];
                for (let c = 0; c < maxCols; c++) out.push(c < r.length ? r[c] : '');
                return '| ' + out.join(' | ') + ' |';
            }
            const sep = [];
            for (let c = 0; c < maxCols; c++) sep.push(alignToken(c < alignments.length ? alignments[c] : 'left'));
            const lines = [padRow(parsedRows[0]), '| ' + sep.join(' | ') + ' |'];
            for (let i = 1; i < parsedRows.length; i++) lines.push(padRow(parsedRows[i]));
            return lines.join('\n');
        }

        function resolveCodeCardLang(card) {
            const explicit = card.getAttribute('data-code-lang');
            if (explicit !== null) return explicit.trim();
            const badge = card.querySelector('.md-code-lang');
            if (!badge) return '';
            const txt = (badge.textContent || '').trim();
            if (!txt || txt.toLowerCase() === 'text') return '';
            if (txt.toLowerCase().startsWith('diff')) return 'diff';
            if (txt.toLowerCase().startsWith('mermaid')) return 'mermaid';
            return txt.split(/\s+/)[0] || '';
        }

        function intersectRange(range, container) {
            if (!container) return null;
            try {
                const r = document.createRange();
                r.selectNodeContents(container);
                if (range.compareBoundaryPoints(Range.END_TO_START, r) >= 0) return null;
                if (range.compareBoundaryPoints(Range.START_TO_END, r) <= 0) return null;
                if (range.compareBoundaryPoints(Range.START_TO_START, r) > 0) {
                    r.setStart(range.startContainer, range.startOffset);
                }
                if (range.compareBoundaryPoints(Range.END_TO_END, r) < 0) {
                    r.setEnd(range.endContainer, range.endOffset);
                }
                return r;
            } catch (_) {
                return null;
            }
        }

        function isSelectionCoveringWholeOrLineOfCode(range, codeEl, selectedText) {
            if (selectedText.indexOf('\n') !== -1) return true;
            const full = (codeEl.textContent || '').replace(/\r\n?/g, '\n');
            if (selectedText.trim() === full.trim() && full.trim().length > 0) return true;
            try {
                const beforeRange = document.createRange();
                beforeRange.selectNodeContents(codeEl);
                if (range.compareBoundaryPoints(Range.START_TO_START, beforeRange) > 0) {
                    beforeRange.setEnd(range.startContainer, range.startOffset);
                } else {
                    beforeRange.collapse(true);
                }
                const afterRange = document.createRange();
                afterRange.selectNodeContents(codeEl);
                if (range.compareBoundaryPoints(Range.END_TO_END, afterRange) < 0) {
                    afterRange.setStart(range.endContainer, range.endOffset);
                } else {
                    afterRange.collapse(false);
                }
                const beforeStr = beforeRange.toString();
                const afterStr = afterRange.toString();
                return (beforeStr.length === 0 || beforeStr.endsWith('\n'))
                    && (afterStr.length === 0 || afterStr.startsWith('\n'));
            } catch (_) {
                return false;
            }
        }

        function isSelectionAtElementStart(range, el) {
            try {
                const br = document.createRange();
                br.selectNodeContents(el);
                if (range.compareBoundaryPoints(Range.START_TO_START, br) > 0) {
                    br.setEnd(range.startContainer, range.startOffset);
                    const frag = br.cloneContents();
                    frag.querySelectorAll(IGNORED_SELECTOR).forEach(function(n){ n.remove(); });
                    return (frag.textContent || '').trim().length === 0;
                }
                return true;
            } catch (_) {
                return false;
            }
        }

        function findStartLIInOL(olEl, startContainer, startOffset) {
            if (startContainer === olEl) {
                const nodes = olEl.childNodes;
                for (let i = Math.max(0, startOffset); i < nodes.length; i++) {
                    const n = nodes[i];
                    if (n.nodeType === Node.ELEMENT_NODE && n.tagName === 'LI') return n;
                }
                return null;
            }
            const li = closestEl(startContainer, 'li');
            return (li && li.parentElement === olEl) ? li : null;
        }

        function computeOrderedListItemNumber(olEl, targetLi) {
            let num = parseOlNum(olEl, 'start', 1);
            const children = olEl.children;
            for (let i = 0; i < children.length; i++) {
                const child = children[i];
                if (child.tagName !== 'LI') continue;
                num = parseOlNum(child, 'value', num);
                if (child === targetLi) return num;
                num += 1;
            }
            return num;
        }

        function markCollapsedHiddenElements(range) {
            const marked = [];
            const ca = range.commonAncestorContainer;
            const root = (ca && ca.nodeType === Node.ELEMENT_NODE ? ca : (ca && ca.parentElement)) || document.body;
            if (!root || typeof root.querySelectorAll !== 'function') return marked;
            for (let r = 0; r < COLLAPSE_RULES.length; r++) {
                const sel = COLLAPSE_RULES[r][0];
                const ownerSel = COLLAPSE_RULES[r][1];
                const openClass = COLLAPSE_RULES[r][2];
                const nodes = root.querySelectorAll(sel);
                for (let i = 0; i < nodes.length; i++) {
                    const el = nodes[i];
                    const owner = ownerSel ? el.closest(ownerSel) : el;
                    if (!owner || !owner.classList.contains(openClass)) {
                        el.setAttribute('data-dif-md-skip', '1');
                        marked.push(el);
                    }
                }
            }
            return marked;
        }

        function serializeCodeCardNode(card) {
            if (card.classList && card.classList.contains('md-mermaid-card')) {
                if (card.classList.contains('show-source')) {
                    const srcEl = card.querySelector('.md-mermaid-src code') || card.querySelector('.md-mermaid-src');
                    const picked = srcEl ? (srcEl.textContent || '') : '';
                    return picked.trim() ? makeFence(picked, 'mermaid') : '';
                }
                const bodyEl = card.querySelector('.md-mermaid-body');
                if (!bodyEl) return '';
                const src = card.getAttribute('data-mermaid-source');
                return src ? makeFence(src, 'mermaid') : '';
            }
            const codeEl = card.querySelector('pre code') || card.querySelector('pre');
            const codeText = codeEl ? (codeEl.textContent || '') : '';
            if (!codeText.trim()) return '';
            return makeFence(codeText, resolveCodeCardLang(card));
        }

        function serializeList(listEl, ctx) {
            const isOrdered = listEl.tagName === 'OL';
            const baseIndent = (ctx && ctx.listIndent) || '';
            let num = isOrdered ? parseOlNum(listEl, 'data-dif-ol-start', parseOlNum(listEl, 'start', 1)) : 1;
            const outLines = [];
            const children = Array.from(listEl.children);
            for (let i = 0; i < children.length; i++) {
                const child = children[i];
                if (child.tagName !== 'LI') {
                    const extra = serializeNode(child, ctx).trim();
                    if (extra) outLines.push(baseIndent + extra);
                    continue;
                }
                let marker = '- ';
                if (isOrdered) {
                    num = parseOlNum(child, 'value', num);
                    marker = num + '. ';
                    num += 1;
                } else {
                    marker = taskMarker(child) || '- ';
                }
                const contIndent = baseIndent + ' '.repeat(marker.length);
                const itemText = serializeMixedNodes(
                    child.querySelector(':scope > .md-task-content') || child,
                    { listIndent: contIndent, inListItem: true }
                );
                if (!itemText) continue;
                const itemLines = itemText.split('\n');
                outLines.push(itemLines.map(function(line, idx){
                    if (idx === 0) return baseIndent + marker + line;
                    if (!line.trim()) return '';
                    return line.startsWith(contIndent) ? line : (contIndent + line);
                }).join('\n'));
            }
            return outLines.join('\n');
        }

        function serializeMixedNodes(container, ctx) {
            const parts = [];
            let inlineBuf = '';
            const isListItem = !!(ctx && ctx.inListItem);
            function flushInline() {
                const cleaned = inlineBuf.replace(/[ \t]+\n/g, '\n').trim();
                if (cleaned) parts.push({ kind: 'inline', text: cleaned });
                inlineBuf = '';
            }
            const nodes = Array.from(container.childNodes);
            for (let i = 0; i < nodes.length; i++) {
                const n = nodes[i];
                if (n.nodeType === Node.ELEMENT_NODE && isIgnoredEl(n)) continue;
                if (n.nodeType === Node.ELEMENT_NODE && isBlockElement(n)) {
                    flushInline();
                    const isList = (n.tagName === 'UL' || n.tagName === 'OL');
                    const blk = isList
                        ? serializeList(n, ctx)
                        : serializeNode(n, ctx).trim();
                    if (blk) parts.push({ kind: isList ? 'list' : 'block', text: blk });
                } else {
                    inlineBuf += serializeNode(n, Object.assign({}, ctx, { inInline: true }));
                }
            }
            flushInline();
            if (!parts.length) return '';
            let out = parts[0].text;
            for (let i = 1; i < parts.length; i++) {
                const sep = (isListItem && parts[i].kind === 'list') ? '\n' : '\n\n';
                out += sep + parts[i].text;
            }
            return out;
        }

        function serializeChildren(parent, ctx) {
            let out = '';
            const nodes = Array.from(parent.childNodes);
            for (let i = 0; i < nodes.length; i++) out += serializeNode(nodes[i], ctx);
            return out;
        }

        function serializeNode(node, ctx) {
            ctx = ctx || {};
            if (!node) return '';
            if (node.nodeType === Node.TEXT_NODE) {
                return (node.nodeValue || '').replace(/\r\n?/g, '\n');
            }
            if (node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) {
                return serializeMixedNodes(node, ctx);
            }
            if (node.nodeType !== Node.ELEMENT_NODE || isIgnoredEl(node)) return '';

            const tag = node.tagName;
            if (node.classList && (node.classList.contains('md-mermaid-card') || node.classList.contains('md-code-card'))) {
                return serializeCodeCardNode(node);
            }
            if (node.classList && node.classList.contains('md-table-card')) {
                const tableEl = node.querySelector('table');
                return tableEl ? serializeTableNode(tableEl) : '';
            }

            const inlineWrap = INLINE_WRAP_MAP[tag];
            if (inlineWrap) {
                return wrapPreservingWS(
                    serializeChildren(node, Object.assign({}, ctx, { inInline: true })),
                    inlineWrap[0],
                    inlineWrap[1]
                );
            }

            switch (tag) {
                case 'H1': case 'H2': case 'H3': case 'H4': case 'H5': case 'H6': {
                    const inner = serializeChildren(node, Object.assign({}, ctx, { inInline: true })).trim();
                    return inner ? ('#'.repeat(parseInt(tag.charAt(1), 10)) + ' ' + inner) : '';
                }
                case 'P':
                    return serializeChildren(node, Object.assign({}, ctx, { inInline: true })).trim();
                case 'BR':
                    return ctx.inTableCell ? '\n' : '  \n';
                case 'HR':
                    return '---';
                case 'KBD': {
                    const inner = (node.textContent || '').trim();
                    return inner ? ('<kbd>' + inner + '</kbd>') : '';
                }
                case 'CODE':
                    if (node.parentElement && node.parentElement.tagName === 'PRE') return node.textContent || '';
                    return makeInlineCode(node.textContent || '');
                case 'PRE': {
                    const codeChild = node.querySelector('code');
                    const raw = codeChild ? (codeChild.textContent || '') : (node.textContent || '');
                    return raw ? makeFence(raw, '') : '';
                }
                case 'A': {
                    const href = (node.getAttribute('href') || '').trim();
                    const label = serializeChildren(node, Object.assign({}, ctx, { inInline: true }));
                    if (!href || /^javascript:/i.test(href)) return label;
                    const dest = formatDestination(href);
                    if (!label.trim()) return dest;
                    return wrapPreservingWS(label, '[', '](' + dest + ')');
                }
                case 'IMG': {
                    const alt = escapeAltText(node.getAttribute('alt') || '');
                    const mdSrc = (node.getAttribute('data-md-src') || '').trim();
                    const rawSrc = (node.getAttribute('src') || '').trim();
                    const src = mdSrc || (rawSrc && !rawSrc.startsWith('dif-asset://') ? rawSrc : '');
                    return src ? ('![' + alt + '](' + formatDestination(src) + ')') : alt;
                }
                case 'BLOCKQUOTE': {
                    const inner = serializeMixedNodes(node, ctx).trim();
                    if (!inner) return '';
                    return inner.split('\n').map(function(l){ return l.length ? ('> ' + l) : '>'; }).join('\n');
                }
                case 'UL':
                case 'OL':
                    return serializeList(node, ctx);
                case 'LI': {
                    const marker = taskMarker(node) || '- ';
                    const content = serializeMixedNodes(
                        node.querySelector(':scope > .md-task-content') || node,
                        { listIndent: ' '.repeat(marker.length), inListItem: true }
                    );
                    return content ? (marker + content) : '';
                }
                case 'TABLE':
                    return serializeTableNode(node);
                case 'THEAD': case 'TBODY': case 'TFOOT': case 'TR': {
                    const wrapTable = document.createElement('table');
                    wrapTable.appendChild(node.cloneNode(true));
                    return serializeTableNode(wrapTable);
                }
                case 'DIV': case 'SECTION': case 'ARTICLE':
                    return serializeMixedNodes(node, ctx);
                default:
                    return serializeChildren(node, ctx);
            }
        }

        function wrapWithInlineAncestors(fragment, commonAncestor) {
            let cur = commonAncestor && commonAncestor.nodeType === Node.TEXT_NODE
                ? commonAncestor.parentElement
                : commonAncestor;
            let content = fragment;
            while (cur && cur.nodeType === Node.ELEMENT_NODE) {
                if (isBlockElement(cur)) break;
                const tag = cur.tagName;
                if (tag === 'CODE' && cur.parentElement && cur.parentElement.tagName === 'PRE') {
                    const raw = content.textContent || '';
                    if (raw.indexOf('\n') !== -1) {
                        const pre = document.createElement('pre');
                        const code = document.createElement('code');
                        code.textContent = raw;
                        pre.appendChild(code);
                        const nextFrag = document.createDocumentFragment();
                        nextFrag.appendChild(pre);
                        return nextFrag;
                    }
                }
                if (INLINE_WRAP_MAP[tag] || tag === 'CODE' || tag === 'KBD' || tag === 'A') {
                    const shell = cur.cloneNode(false);
                    shell.appendChild(content);
                    const nextFrag = document.createDocumentFragment();
                    nextFrag.appendChild(shell);
                    content = nextFrag;
                }
                cur = cur.parentElement;
            }
            return content;
        }

        function applyBlockAncestorContext(markdown, range) {
            if (!markdown) return '';
            const ca = range.commonAncestorContainer;
            const caEl = ca && ca.nodeType === Node.TEXT_NODE ? ca.parentElement : ca;
            if (!caEl || caEl.nodeType !== Node.ELEMENT_NODE) return markdown;
            let out = markdown;

            const headingEl = caEl.closest('h1,h2,h3,h4,h5,h6');
            if (headingEl && headingEl.contains(range.startContainer) && headingEl.contains(range.endContainer)) {
                if (range.toString().trim() === (headingEl.textContent || '').trim()
                    || isSelectionAtElementStart(range, headingEl)) {
                    out = '#'.repeat(parseInt(headingEl.tagName.charAt(1), 10)) + ' ' + out;
                }
            }

            const liEl = caEl.closest('li');
            if (liEl && liEl.contains(range.startContainer) && liEl.contains(range.endContainer)
                && isSelectionAtElementStart(range, liEl)) {
                const parentList = liEl.parentElement;
                const marker = (parentList && parentList.tagName === 'OL')
                    ? (computeOrderedListItemNumber(parentList, liEl) + '. ')
                    : (taskMarker(liEl) || '- ');
                out = marker + out;
            }

            let bqDepth = 0, outerBq = null, cursor = caEl;
            while (cursor && cursor.nodeType === Node.ELEMENT_NODE) {
                if (cursor.tagName === 'BLOCKQUOTE'
                    && cursor.contains(range.startContainer)
                    && cursor.contains(range.endContainer)) {
                    bqDepth += 1;
                    outerBq = cursor;
                }
                cursor = cursor.parentElement;
            }
            if (bqDepth > 0 && outerBq) {
                if (out.indexOf('\n') !== -1
                    || isSelectionAtElementStart(range, outerBq)
                    || range.toString().trim() === (outerBq.textContent || '').trim()) {
                    const prefix = '> '.repeat(bqDepth);
                    out = out.split('\n').map(function(l){ return l.length ? (prefix + l) : prefix.trimEnd(); }).join('\n');
                }
            }
            return out;
        }

        function normalizeFinalMarkdown(md) {
            const lines = String(md || '').replace(/\r\n?/g, '\n').split('\n');
            const out = [];
            let fenceChar = '', fenceLen = 0, blankRun = 0;
            for (let i = 0; i < lines.length; i++) {
                const line = lines[i];
                const m = line.match(/^\s*(`{3,}|~{3,})(.*)$/);
                if (fenceLen === 0) {
                    const opensFence = m && (m[1].charAt(0) === '~' || m[2].indexOf('`') === -1);
                    if (opensFence) {
                        fenceChar = m[1].charAt(0);
                        fenceLen = m[1].length;
                        blankRun = 0;
                        out.push(line);
                        continue;
                    }
                    if (!line.trim()) {
                        blankRun += 1;
                        if (blankRun <= 1 && out.length > 0) out.push('');
                    } else {
                        blankRun = 0;
                        out.push(line.endsWith('  ') ? line : line.replace(/[ \t]+$/, ''));
                    }
                } else {
                    out.push(line);
                    if (new RegExp('^\\s*' + fenceChar + '{' + fenceLen + ',}\\s*$').test(line)) {
                        fenceChar = '';
                        fenceLen = 0;
                    }
                }
            }
            while (out.length && !out[out.length - 1].trim()) out.pop();
            return out.join('\n');
        }

        window.__difSelectionToMarkdown = function() {
            const sel = window.getSelection && window.getSelection();
            if (!sel || sel.isCollapsed || !sel.rangeCount) return '';
            const rawPlain = sel.toString();
            if (!rawPlain || !rawPlain.trim()) return '';
            try {
                const range = sel.getRangeAt(0);

                // 1. Single Mermaid / Code card fast path
                const startCard = closestEl(range.startContainer, '.md-mermaid-card, .md-code-card');
                const endCard = closestEl(range.endContainer, '.md-mermaid-card, .md-code-card');
                if (startCard && startCard === endCard) {
                    if (startCard.classList.contains('md-mermaid-card')) {
                        const startSrc = closestEl(range.startContainer, '.md-mermaid-src');
                        const endSrc = closestEl(range.endContainer, '.md-mermaid-src');
                        if (startSrc && startSrc === endSrc) {
                            const codeEl = startSrc.querySelector('code') || startSrc;
                            const inter = intersectRange(range, codeEl);
                            const picked = inter ? inter.toString() : '';
                            if (picked.trim()) {
                                return isSelectionCoveringWholeOrLineOfCode(range, codeEl, picked)
                                    ? makeFence(picked, 'mermaid')
                                    : makeInlineCode(picked);
                            }
                        }
                        const fullMermaid = startCard.getAttribute('data-mermaid-source') || '';
                        return fullMermaid ? makeFence(fullMermaid, 'mermaid') : rawPlain.trim();
                    }
                    const lang = resolveCodeCardLang(startCard);
                    const codeEl = startCard.querySelector('pre code') || startCard.querySelector('pre');
                    const inter = intersectRange(range, codeEl);
                    const picked = inter ? inter.toString() : '';
                    if (picked.trim()) {
                        return isSelectionCoveringWholeOrLineOfCode(range, codeEl, picked)
                            ? makeFence(picked, lang)
                            : makeInlineCode(picked);
                    }
                    return '';
                }

                // 2. Single Table card fast path
                const startTableCard = closestEl(range.startContainer, '.md-table-card');
                const endTableCard = closestEl(range.endContainer, '.md-table-card');
                if (startTableCard && startTableCard === endTableCard) {
                    const startCell = closestEl(range.startContainer, 'th, td');
                    const endCell = closestEl(range.endContainer, 'th, td');
                    if (!(startCell && startCell === endCell)) {
                        const tableEl = startTableCard.querySelector('table');
                        const inter = intersectRange(range, tableEl);
                        if (inter) {
                            const wrap = document.createElement('table');
                            wrap.appendChild(inter.cloneContents());
                            const subTable = serializeTableNode(wrap);
                            if (subTable) return subTable;
                        }
                    }
                }

                // 3. Mark collapsed hidden nodes & partial <ol> starting numbers prior to cloneContents()
                const markedOLs = [];
                const markedHidden = markCollapsedHiddenElements(range);
                let frag;
                try {
                    let node = range.startContainer;
                    while (node && node !== range.commonAncestorContainer && node !== document.body) {
                        if (node.nodeType === Node.ELEMENT_NODE && node.tagName === 'OL') {
                            const startLi = findStartLIInOL(node, range.startContainer, range.startOffset);
                            if (startLi) {
                                node.setAttribute('data-dif-ol-start', String(computeOrderedListItemNumber(node, startLi)));
                                markedOLs.push(node);
                            }
                        } else if (node.nodeType === Node.ELEMENT_NODE && node.tagName === 'LI'
                            && node.parentElement && node.parentElement.tagName === 'OL') {
                            const ol = node.parentElement;
                            if (ol !== range.commonAncestorContainer && !ol.hasAttribute('data-dif-ol-start')) {
                                ol.setAttribute('data-dif-ol-start', String(computeOrderedListItemNumber(ol, node)));
                                markedOLs.push(ol);
                            }
                        }
                        node = node.parentElement;
                    }
                    frag = range.cloneContents();
                } finally {
                    for (let i = 0; i < markedOLs.length; i++) markedOLs[i].removeAttribute('data-dif-ol-start');
                    for (let i = 0; i < markedHidden.length; i++) markedHidden[i].removeAttribute('data-dif-md-skip');
                }

                // 4. Wrap fragment when commonAncestor is <OL>/<UL> (cloneContents omits container itself)
                const caEl = range.commonAncestorContainer && range.commonAncestorContainer.nodeType === Node.ELEMENT_NODE
                    ? range.commonAncestorContainer
                    : null;
                if (caEl && (caEl.tagName === 'OL' || caEl.tagName === 'UL')) {
                    const listShell = caEl.cloneNode(false);
                    if (caEl.tagName === 'OL') {
                        const startLi = findStartLIInOL(caEl, range.startContainer, range.startOffset);
                        if (startLi) {
                            listShell.setAttribute('data-dif-ol-start', String(computeOrderedListItemNumber(caEl, startLi)));
                        }
                    }
                    listShell.appendChild(frag);
                    const nextFrag = document.createDocumentFragment();
                    nextFrag.appendChild(listShell);
                    frag = nextFrag;
                }

                const wrapped = wrapWithInlineAncestors(frag, range.commonAncestorContainer);
                let md = serializeMixedNodes(wrapped, {});
                md = applyBlockAncestorContext(md, range);
                md = normalizeFinalMarkdown(md);
                return md || rawPlain.trim();
            } catch (_) {
                return rawPlain.trim();
            }
        };
    })();
    """#
}
