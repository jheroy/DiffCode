import AppKit
import Foundation
import SwiftUI

// MARK: - Coalesced Prose Segmentation & NSAttributedString Rendering

/// Groups consecutive prose Markdown blocks (`.heading`, `.paragraph`, `.blockquote`, `.list`, `.thematicBreak`)
/// into a single `AlmaCoalescedProseTextView` (`NSTextView`) while keeping interactive blocks (`.codeBlock`, `.diffBlock`, `.table`) standalone.
enum MarkdownCoalescedSegment {
    case prose(blocks: [MarkdownBlock], firstBlockIndex: Int)
    case standalone(block: MarkdownBlock, blockIndex: Int)

    /// Thread-safe LRU cache for `MarkdownCoalescedSegment.build(from:)` keyed by raw markdown,
    /// preventing repeated block-array scans during SwiftUI body updates and enabling background prewarm.
    private static let buildCache = BoundedLRUCache<String, [MarkdownCoalescedSegment]>(
        maxEntries: 512,
        maxBytes: 4 * 1024 * 1024
    )

    private static let chunkedBuildCache = BoundedLRUCache<String, [MarkdownCoalescedSegment]>(
        maxEntries: 256,
        maxBytes: 4 * 1024 * 1024
    )

    private static let streamingCommittedCache = BoundedLRUCache<[MarkdownBlock], [MarkdownCoalescedSegment]>(
        maxEntries: 128,
        maxBytes: 2 * 1024 * 1024
    )

    static func cachedBuild(for markdown: String, blocks: [MarkdownBlock]) -> [MarkdownCoalescedSegment] {
        guard !markdown.isEmpty else { return [] }
        if let hit = buildCache.get(markdown) {
            return hit
        }
        let built = build(from: blocks)
        buildCache.set(built, for: markdown, cost: max(256, built.count * 128 + markdown.utf8.count / 4))
        return built
    }

    static func cachedBuildChunked(for markdown: String, blocks: [MarkdownBlock]) -> [MarkdownCoalescedSegment] {
        guard !markdown.isEmpty else { return [] }
        if let hit = chunkedBuildCache.get(markdown) {
            return hit
        }
        let built = buildChunked(from: blocks)
        chunkedBuildCache.set(built, for: markdown, cost: max(256, built.count * 128 + markdown.utf8.count / 4))
        return built
    }

    static func build(from blocks: [MarkdownBlock]) -> [MarkdownCoalescedSegment] {
        var result: [MarkdownCoalescedSegment] = []
        result.reserveCapacity(blocks.count)
        var proseBuffer: [MarkdownBlock] = []
        var proseStartIdx = 0

        func flushProse() {
            guard !proseBuffer.isEmpty else { return }
            result.append(.prose(blocks: proseBuffer, firstBlockIndex: proseStartIdx))
            proseBuffer.removeAll(keepingCapacity: true)
        }

        for (idx, block) in blocks.enumerated() {
            if containsStandaloneDescendant(block) {
                flushProse()
                result.append(.standalone(block: block, blockIndex: idx))
            } else {
                if proseBuffer.isEmpty {
                    proseStartIdx = idx
                }
                proseBuffer.append(block)
            }
        }
        flushProse()
        return result
    }

    /// Streaming segment builder that isolates immutable `committed` blocks (always using consistent
    /// chunking + LRU caching so crossing block-count thresholds never tears down earlier prose views)
    /// from the actively mutating `tail` blocks.
    static func buildStreaming(
        committed: [MarkdownBlock],
        tail: [MarkdownBlock]
    ) -> [MarkdownCoalescedSegment] {
        var segments: [MarkdownCoalescedSegment] = []
        if !committed.isEmpty {
            let committedSegs: [MarkdownCoalescedSegment]
            if let hit = streamingCommittedCache.get(committed) {
                committedSegs = hit
            } else {
                let built = buildChunked(from: committed)
                streamingCommittedCache.set(built, for: committed, cost: max(256, committed.count * 256))
                committedSegs = built
            }
            segments.append(contentsOf: committedSegs)
        }
        if !tail.isEmpty {
            let offset = committed.count
            let tailSegs = build(from: tail)
            for seg in tailSegs {
                switch seg {
                case let .prose(blocks, firstBlockIndex):
                    segments.append(.prose(blocks: blocks, firstBlockIndex: firstBlockIndex + offset))
                case let .standalone(block, blockIndex):
                    segments.append(.standalone(block: block, blockIndex: blockIndex + offset))
                }
            }
        }
        return segments
    }

    /// Chunked variant for long standalone Markdown documents: coalesces consecutive prose blocks into
    /// medium-sized `AlmaCoalescedProseTextView` segments (breaking cleanly before headings and slicing
    /// giant bullet/ordered lists) so virtualized document previews mount only a small viewport subset
    /// while still cutting `NSTextView` count dramatically compared to per-block rows.
    static func buildChunked(
        from blocks: [MarkdownBlock],
        maxBlocksPerChunk: Int = 8,
        maxCharsPerChunk: Int = 2_400,
        maxListItemsPerChunk: Int = 12
    ) -> [MarkdownCoalescedSegment] {
        guard !blocks.isEmpty else { return [] }
        let safeMaxBlocks = max(1, maxBlocksPerChunk)
        let safeMaxChars = max(256, maxCharsPerChunk)
        let safeMaxListItems = max(4, maxListItemsPerChunk)

        var result: [MarkdownCoalescedSegment] = []
        result.reserveCapacity(blocks.count)
        var proseBuffer: [MarkdownBlock] = []
        var proseStartIdx = 0
        var proseCharCount = 0

        func flushProse() {
            guard !proseBuffer.isEmpty else { return }
            result.append(.prose(blocks: proseBuffer, firstBlockIndex: proseStartIdx))
            proseBuffer.removeAll(keepingCapacity: true)
            proseCharCount = 0
        }

        for (idx, block) in blocks.enumerated() {
            if containsStandaloneDescendant(block) {
                flushProse()
                result.append(.standalone(block: block, blockIndex: idx))
                continue
            }

            if case let .list(ordered, startIndex, items) = block,
               items.count > safeMaxListItems {
                flushProse()
                var offset = 0
                while offset < items.count {
                    let end = min(items.count, offset + safeMaxListItems)
                    let slice = Array(items[offset..<end])
                    let chunkBlock = MarkdownBlock.list(
                        ordered: ordered,
                        startIndex: startIndex + offset,
                        items: slice
                    )
                    result.append(.prose(blocks: [chunkBlock], firstBlockIndex: idx))
                    offset = end
                }
                continue
            }

            let blockChars = approximateCharCount(of: block)
            let isHeading: Bool = {
                if case .heading = block { return true }
                return false
            }()

            if !proseBuffer.isEmpty {
                let breakForHeading = isHeading && (proseBuffer.count >= 2 || proseCharCount >= 480)
                let exceedsLimit = proseBuffer.count >= safeMaxBlocks
                    || (proseCharCount + blockChars > safeMaxChars)
                if breakForHeading || exceedsLimit {
                    flushProse()
                }
            }

            if proseBuffer.isEmpty {
                proseStartIdx = idx
            }
            proseBuffer.append(block)
            proseCharCount += blockChars
        }

        flushProse()
        return result
    }

    private static func approximateCharCount(of block: MarkdownBlock) -> Int {
        switch block {
        case let .heading(_, text):
            return text.count + 16
        case let .paragraph(text):
            return text.count + 8
        case .thematicBreak:
            return 16
        case let .blockquote(inner):
            return inner.reduce(16) { $0 + approximateCharCount(of: $1) }
        case let .list(_, _, items):
            return items.reduce(16) { acc, item in
                acc + item.text.count + 8 + item.children.reduce(0) { $0 + approximateCharCount(of: $1) }
            }
        case let .codeBlock(_, code), let .diffBlock(code):
            return code.count
        case let .table(headers, _, rows):
            return headers.reduce(0) { $0 + $1.count } + rows.reduce(0) { acc, row in
                acc + row.reduce(0) { $0 + $1.count }
            }
        }
    }

    /// Returns true if `block` is or contains any interactive/nested block (`.table`, `.codeBlock`, `.diffBlock`)
    /// that must be rendered by `MarkdownBlockView` instead of coalesced into flat prose.
    static func containsStandaloneDescendant(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .table, .codeBlock, .diffBlock:
            return true
        case .heading, .paragraph, .thematicBreak:
            return false
        case let .blockquote(inner):
            return inner.contains(where: containsStandaloneDescendant)
        case let .list(_, _, items):
            return items.contains { item in
                item.children.contains(where: containsStandaloneDescendant)
            }
        }
    }
}

extension NSAttributedString.Key {
    static let almaBlockquoteStripe = NSAttributedString.Key("dif.almaBlockquoteStripe")
    static let almaThematicRule = NSAttributedString.Key("dif.almaThematicRule")
    static let almaHeadingDivider = NSAttributedString.Key("dif.almaHeadingDivider")
    static let almaHeadingLevel = NSAttributedString.Key("dif.almaHeadingLevel")
}

struct MarkdownProseDecorationFlags: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let blockquoteStripe = MarkdownProseDecorationFlags(rawValue: 1 << 0)
    static let headingDivider = MarkdownProseDecorationFlags(rawValue: 1 << 1)
    static let thematicRule = MarkdownProseDecorationFlags(rawValue: 1 << 2)
}

struct MarkdownBlockquoteStripeSpan: Equatable, Sendable {
    let groupID: Int
    let xHalfPt: Int
    let charRange: NSRange
}

struct MarkdownCoalescedProseKey: Hashable, Sendable {
    let blocksHash: Int
    let blockCount: Int
    let repoRootPath: String?
    let fontSizeCentis: Int
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    let asyncLinkRevision: Int

    /// Global LRU cache key normalized to `asyncLinkRevision = 0` so recycled cells mounting
    /// after repo-path links finish resolving hit the warm cache immediately instead of missing.
    var normalizedForGlobalCache: MarkdownCoalescedProseKey {
        guard asyncLinkRevision != 0 else { return self }
        return MarkdownCoalescedProseKey(
            blocksHash: blocksHash,
            blockCount: blockCount,
            repoRootPath: repoRootPath,
            fontSizeCentis: fontSizeCentis,
            colorScheme: colorScheme,
            typography: typography,
            asyncLinkRevision: 0
        )
    }

    /// Cache key for content containing unresolved repo-path links (never collides with resolved `0` entries,
    /// yet prevents repeated NSAttributedString builds and TextKit measurement during fast scrolling).
    var unresolvedCacheKey: MarkdownCoalescedProseKey {
        MarkdownCoalescedProseKey(
            blocksHash: blocksHash,
            blockCount: blockCount,
            repoRootPath: repoRootPath,
            fontSizeCentis: fontSizeCentis,
            colorScheme: colorScheme,
            typography: typography,
            asyncLinkRevision: -1
        )
    }
}

@MainActor
final class MarkdownCoalescedProseCache {
    static let shared = MarkdownCoalescedProseCache()

    struct AttributedResult {
        let attributedString: NSAttributedString
        let unresolvedLinkSources: [String]
        let decorationFlags: MarkdownProseDecorationFlags
        let blockquoteStripeSpans: [MarkdownBlockquoteStripeSpan]
        let hasLinkOrUnderline: Bool
        let containsCJKOrFullwidth: Bool
    }

    private let cache = BoundedLRUCache<MarkdownCoalescedProseKey, AttributedResult>(
        maxEntries: 384,
        maxBytes: 12 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    private struct SizeKey: Hashable {
        let proseKey: MarkdownCoalescedProseKey
        let maxWidthHalfPt: Int
    }

    private let sizeCache = BoundedLRUCache<SizeKey, CGSize>(
        maxEntries: 768,
        maxBytes: 512 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    private let scratchStorage = NSTextStorage()
    private let scratchLayoutManager = NSLayoutManager()
    private let scratchTextContainer: NSTextContainer = {
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        return tc
    }()

    private init() {
        scratchStorage.addLayoutManager(scratchLayoutManager)
        scratchLayoutManager.addTextContainer(scratchTextContainer)
    }

    static func makeKey(
        blocks: [MarkdownBlock],
        blocksHash: Int? = nil,
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        asyncLinkRevision: Int = 0
    ) -> MarkdownCoalescedProseKey {
        let resolvedHash: Int
        if let blocksHash {
            resolvedHash = blocksHash
        } else {
            var hasher = Hasher()
            hasher.combine(blocks)
            resolvedHash = hasher.finalize()
        }
        return MarkdownCoalescedProseKey(
            blocksHash: resolvedHash,
            blockCount: blocks.count,
            repoRootPath: repoRootPath,
            fontSizeCentis: Int((fontSize * 100).rounded()),
            colorScheme: colorScheme,
            typography: typography,
            asyncLinkRevision: asyncLinkRevision
        )
    }

    func attributedString(
        for blocks: [MarkdownBlock],
        key: MarkdownCoalescedProseKey,
        fontSize: CGFloat,
        preferCachedLinks: Bool,
        allowCache: Bool,
        isStreamingTail: Bool = false
    ) -> AttributedResult {
        let globalKey = key.normalizedForGlobalCache
        if allowCache, let hit = cache.get(globalKey) {
            return hit
        }
        if allowCache, key.asyncLinkRevision == 0, let unresolvedHit = cache.get(key.unresolvedCacheKey) {
            return unresolvedHit
        }
        var unresolved: [String] = []
        let result = MarkdownCoalescedProseBuilder.buildResult(
            blocks: blocks,
            repoRootPath: key.repoRootPath,
            fontSize: fontSize,
            typography: key.typography,
            colorScheme: key.colorScheme,
            preferCachedLinks: preferCachedLinks,
            unresolvedLinkSources: &unresolved,
            isStreamingTail: isStreamingTail
        )
        if allowCache {
            let cost = max(256, result.attributedString.length * 4 + result.blockquoteStripeSpans.count * 32 + 128)
            let targetKey = result.unresolvedLinkSources.isEmpty ? globalKey : key.unresolvedCacheKey
            cache.set(result, for: targetKey, cost: cost)
        }
        return result
    }

    func isSizeCached(key: MarkdownCoalescedProseKey, maxWidth: CGFloat?) -> Bool {
        cachedSize(key: key, maxWidth: maxWidth) != nil
    }

    func cachedSize(key: MarkdownCoalescedProseKey, maxWidth: CGFloat?, allowUnresolved: Bool = false) -> CGSize? {
        let sKey = SizeKey(proseKey: key.normalizedForGlobalCache, maxWidthHalfPt: maxWidth.map { Int(($0 * 2).rounded()) } ?? -1)
        if let hit = sizeCache.get(sKey) {
            return hit
        }
        if allowUnresolved && key.asyncLinkRevision == 0 {
            let uKey = SizeKey(proseKey: key.unresolvedCacheKey, maxWidthHalfPt: sKey.maxWidthHalfPt)
            return sizeCache.get(uKey)
        }
        return nil
    }

    func measure(
        _ attr: NSAttributedString,
        key: MarkdownCoalescedProseKey,
        maxWidth: CGFloat?,
        allowCache: Bool,
        hasUnresolvedLinks: Bool = false
    ) -> CGSize {
        let widthHalf = maxWidth.map { Int(($0 * 2).rounded()) } ?? -1
        let sKey = SizeKey(proseKey: key.normalizedForGlobalCache, maxWidthHalfPt: widthHalf)
        if allowCache, let hit = sizeCache.get(sKey) {
            return hit
        }
        if allowCache && hasUnresolvedLinks && key.asyncLinkRevision == 0 {
            let uKey = SizeKey(proseKey: key.unresolvedCacheKey, maxWidthHalfPt: widthHalf)
            if let hit = sizeCache.get(uKey) {
                return hit
            }
        }
        let containerWidth = maxWidth.flatMap { $0 > 1 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
        scratchStorage.setAttributedString(attr)
        scratchTextContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        let used = scratchLayoutManager.almaTightUsedRect(for: scratchTextContainer)
        var extraBottomPadding: CGFloat = 0
        if attr.length > 0 && attr.attribute(.almaHeadingDivider, at: attr.length - 1, effectiveRange: nil) != nil {
            extraBottomPadding = 5
        }
        let width = maxWidth.flatMap { $0 > 1 ? $0 : nil } ?? max(1, ceil(used.width))
        let height = max(1, ceil(used.height + extraBottomPadding))
        let size = CGSize(width: width, height: height)
        if allowCache {
            let targetKey = hasUnresolvedLinks
                ? SizeKey(proseKey: key.unresolvedCacheKey, maxWidthHalfPt: widthHalf)
                : sKey
            sizeCache.set(size, for: targetKey, cost: 160)
        }
        return size
    }

    /// Performs the single TextKit layout pass directly on `nsView`'s own `markdownLayoutManager` when `sizeThatFits`
    /// runs after `makeNSView`/`updateNSView`, eliminating the offscreen + onscreen double layout on first mount.
    func measureInPlaceOnView(
        nsView: AlmaSelectableMarkdownText.SelectableTextView,
        key: MarkdownCoalescedProseKey,
        maxWidth: CGFloat?,
        allowCache: Bool,
        hasUnresolvedLinks: Bool = false
    ) -> CGSize {
        let widthHalf = maxWidth.map { Int(($0 * 2).rounded()) } ?? -1
        let sKey = SizeKey(proseKey: key.normalizedForGlobalCache, maxWidthHalfPt: widthHalf)
        if allowCache, let hit = sizeCache.get(sKey) {
            return hit
        }
        if allowCache && hasUnresolvedLinks && key.asyncLinkRevision == 0 {
            let uKey = SizeKey(proseKey: key.unresolvedCacheKey, maxWidthHalfPt: widthHalf)
            if let hit = sizeCache.get(uKey) {
                return hit
            }
        }
        guard let textContainer = nsView.textContainer, let storage = nsView.textStorage else {
            return measure(
                nsView.textStorage ?? NSAttributedString(),
                key: key,
                maxWidth: maxWidth,
                allowCache: allowCache,
                hasUnresolvedLinks: hasUnresolvedLinks
            )
        }
        let insetWidth = nsView.textContainerInset.width * 2
        let containerWidth = maxWidth.flatMap { $0 > 1 ? max(1, $0 - insetWidth) : nil } ?? CGFloat.greatestFiniteMagnitude
        if abs(textContainer.containerSize.width - containerWidth) > 0.5 || textContainer.containerSize.height != .greatestFiniteMagnitude {
            textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }
        let lm = nsView.markdownLayoutManager
        let used = lm.almaTightUsedRect(for: textContainer)
        nsView.lastLaidOutWidth = containerWidth

        var extraBottomPadding: CGFloat = 0
        if storage.length > 0 && storage.attribute(.almaHeadingDivider, at: storage.length - 1, effectiveRange: nil) != nil {
            extraBottomPadding = 5
        }
        let width = maxWidth.flatMap { $0 > 1 ? $0 : nil } ?? max(1, ceil(used.width + insetWidth))
        let height = max(1, ceil(used.height + extraBottomPadding + nsView.textContainerInset.height * 2))
        let size = CGSize(width: width, height: height)
        if allowCache {
            let targetKey = hasUnresolvedLinks
                ? SizeKey(proseKey: key.unresolvedCacheKey, maxWidthHalfPt: widthHalf)
                : sKey
            sizeCache.set(size, for: targetKey, cost: 160)
        }
        return size
    }

    /// Prewarms a single coalesced prose chunk's `NSAttributedString`, decoration metadata, and TextKit size cache.
    /// Returns the exact measured height when `maxWidth` is provided and all repo links are already resolved.
    @discardableResult
    func prewarmSegment(
        blocks: [MarkdownBlock],
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        maxWidth: CGFloat?
    ) -> CGFloat? {
        guard !blocks.isEmpty else { return nil }
        let resolvedMaxWidth = maxWidth.flatMap { $0 > 1 ? $0 : nil }
        let key = Self.makeKey(
            blocks: blocks,
            repoRootPath: repoRootPath,
            fontSize: fontSize,
            typography: typography,
            colorScheme: colorScheme,
            asyncLinkRevision: 0
        )
        if let resolvedMaxWidth,
           cache.get(key) != nil,
           let cached = cachedSize(key: key, maxWidth: resolvedMaxWidth) {
            return cached.height
        }
        let result = attributedString(
            for: blocks,
            key: key,
            fontSize: fontSize,
            preferCachedLinks: false,
            allowCache: true
        )
        if !result.unresolvedLinkSources.isEmpty {
            if let root = repoRootPath, !root.isEmpty {
                let sources = result.unresolvedLinkSources
                Task.detached(priority: .utility) {
                    for src in sources {
                        _ = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: src, repoRootPath: root)
                    }
                }
            }
            return nil
        }
        guard let resolvedMaxWidth else { return nil }
        return measure(
            result.attributedString,
            key: key,
            maxWidth: resolvedMaxWidth,
            allowCache: true
        ).height
    }

    /// Prewarms coalesced prose `NSAttributedString`, decoration metadata, and optionally height cache for a Markdown message.
    func prewarm(
        markdown: String,
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        maxWidth: CGFloat?
    ) {
        guard !markdown.isEmpty else { return }
        let parsedBlocks = MarkdownBlockCache.shared.blocks(for: markdown)
        guard !parsedBlocks.isEmpty else { return }
        let segments = MarkdownCoalescedSegment.cachedBuild(for: markdown, blocks: parsedBlocks)
        for segment in segments {
            guard case let .prose(blocks, _) = segment, !blocks.isEmpty else { continue }
            _ = prewarmSegment(
                blocks: blocks,
                repoRootPath: repoRootPath,
                fontSize: fontSize,
                typography: typography,
                colorScheme: colorScheme,
                maxWidth: maxWidth
            )
        }
    }
}

@MainActor
enum MarkdownCoalescedProseBuilder {
    static func plainText(for blocks: [MarkdownBlock], repoRootPath: String?) -> String? {
        var out = ""
        for block in blocks {
            appendPlainBlock(block, to: &out, repoRootPath: repoRootPath)
        }
        while out.hasSuffix("\n") {
            out.removeLast()
        }
        return out.isEmpty ? nil : out
    }

    private static func plainInlineString(_ raw: String, repoRootPath: String?) -> String {
        let linked = resolveLinks(in: raw, repoRootPath: repoRootPath, preferCached: false).text
        let runs = MarkdownInlineRichParser.parse(linked)
        guard !runs.isEmpty else { return raw }
        return runs.map(\.text).joined()
    }

    private static func appendPlainBlock(
        _ block: MarkdownBlock,
        to output: inout String,
        repoRootPath: String?
    ) {
        switch block {
        case let .heading(_, text), let .paragraph(text):
            let s = plainInlineString(text, repoRootPath: repoRootPath)
            if !(s as NSString).length.isZeroCompat {
                output.append(s)
                output.append("\n")
            }
        case let .blockquote(inner):
            for child in inner {
                appendPlainBlock(child, to: &output, repoRootPath: repoRootPath)
            }
        case let .list(ordered, startIndex, items):
            for (idx, item) in items.enumerated() {
                appendPlainListItem(item, ordered: ordered, ordinal: startIndex + idx, to: &output, repoRootPath: repoRootPath)
            }
        case .thematicBreak:
            output.append(" \n")
        case .table, .codeBlock, .diffBlock:
            break
        }
    }

    private static func appendPlainListItem(
        _ item: MarkdownListItem,
        ordered: Bool,
        ordinal: Int,
        to output: inout String,
        repoRootPath: String?
    ) {
        let marker: String = if item.isTask {
            item.isChecked ? "☑\t" : "☐\t"
        } else if ordered {
            "\(ordinal).\t"
        } else {
            "•\t"
        }
        output.append(marker)
        output.append(plainInlineString(item.text, repoRootPath: repoRootPath))
        output.append("\n")
        for child in item.children {
            switch child {
            case let .list(childOrdered, childStart, childItems):
                for (subIdx, subItem) in childItems.enumerated() {
                    appendPlainListItem(subItem, ordered: childOrdered, ordinal: childStart + subIdx, to: &output, repoRootPath: repoRootPath)
                }
            default:
                appendPlainBlock(child, to: &output, repoRootPath: repoRootPath)
            }
        }
    }

    private struct MarkerWidthKey: Hashable {
        let marker: String
        let fontName: String
        let pointSizeCentis: Int
    }

    private static var markerWidthCache: [MarkerWidthKey: CGFloat] = [:]

    private static func cachedMarkerWidth(for visibleMarker: String, font: NSFont) -> CGFloat {
        let key = MarkerWidthKey(
            marker: visibleMarker,
            fontName: font.fontName,
            pointSizeCentis: Int((font.pointSize * 100).rounded())
        )
        if let hit = markerWidthCache[key] {
            return hit
        }
        let width = ceil((visibleMarker as NSString).size(withAttributes: [.font: font]).width)
        if markerWidthCache.count >= 256 {
            markerWidthCache.removeAll(keepingCapacity: true)
        }
        markerWidthCache[key] = width
        return width
    }

    private struct StripeLayer {
        let groupID: Int
        let xOffset: CGFloat
    }

    private struct BuildAccumulator {
        var decorationFlags: MarkdownProseDecorationFlags = []
        var blockquoteStripeSpans: [MarkdownBlockquoteStripeSpan] = []
        var hasLinkOrUnderline: Bool = false
    }

    static func build(
        blocks: [MarkdownBlock],
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        preferCachedLinks: Bool,
        unresolvedLinkSources: inout [String]
    ) -> NSAttributedString {
        buildResult(
            blocks: blocks,
            repoRootPath: repoRootPath,
            fontSize: fontSize,
            typography: typography,
            colorScheme: colorScheme,
            preferCachedLinks: preferCachedLinks,
            unresolvedLinkSources: &unresolvedLinkSources
        ).attributedString
    }

    static func buildResult(
        blocks: [MarkdownBlock],
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        preferCachedLinks: Bool,
        unresolvedLinkSources: inout [String],
        isStreamingTail: Bool = false
    ) -> MarkdownCoalescedProseCache.AttributedResult {
        let output = NSMutableAttributedString()
        var nextBlockquoteGroupID = 1
        var acc = BuildAccumulator()
        for (idx, block) in blocks.enumerated() {
            appendBlock(
                block,
                to: output,
                repoRootPath: repoRootPath,
                fontSize: fontSize,
                typography: typography,
                colorScheme: colorScheme,
                inBlockquote: false,
                blockquoteLayers: [],
                nextBlockquoteGroupID: &nextBlockquoteGroupID,
                leadingIndent: 0,
                listDepth: 1,
                isFirstOverall: idx == 0,
                isLastOverall: idx == blocks.count - 1,
                preferCachedLinks: preferCachedLinks,
                unresolvedLinkSources: &unresolvedLinkSources,
                accumulator: &acc,
                isStreamingTail: isStreamingTail
            )
        }
        // Strip trailing newlines and zero out last paragraph spacing (keep divider breathing room on trailing H1/H2).
        while output.length > 0 && output.attributedSubstring(from: NSRange(location: output.length - 1, length: 1)).string == "\n" {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        if output.length > 0 {
            let lastParaRange = (output.string as NSString).paragraphRange(for: NSRange(location: output.length - 1, length: 0))
            let hasHeadingDivider = output.attribute(.almaHeadingDivider, at: lastParaRange.location, effectiveRange: nil) != nil
            if let existing = output.attribute(.paragraphStyle, at: lastParaRange.location, effectiveRange: nil) as? NSParagraphStyle,
               let mutable = existing.mutableCopy() as? NSMutableParagraphStyle {
                mutable.paragraphSpacing = hasHeadingDivider ? 5 : 0
                output.addAttribute(.paragraphStyle, value: mutable, range: lastParaRange)
            }
        }
        let finalLength = output.length
        var clampedSpans: [MarkdownBlockquoteStripeSpan] = []
        if !acc.blockquoteStripeSpans.isEmpty && finalLength > 0 {
            clampedSpans.reserveCapacity(acc.blockquoteStripeSpans.count)
            for span in acc.blockquoteStripeSpans {
                let start = span.charRange.location
                let end = min(finalLength, NSMaxRange(span.charRange))
                if end > start {
                    clampedSpans.append(
                        MarkdownBlockquoteStripeSpan(
                            groupID: span.groupID,
                            xHalfPt: span.xHalfPt,
                            charRange: NSRange(location: start, length: end - start)
                        )
                    )
                }
            }
        }
        var flags = acc.decorationFlags
        if !clampedSpans.isEmpty {
            flags.insert(.blockquoteStripe)
        }
        let containsCJK = finalLength > 0
            ? MarkdownBackgroundLayoutManager.containsCJKOrFullwidth(
                in: output.string as NSString,
                range: NSRange(location: 0, length: finalLength)
            )
            : false
        return MarkdownCoalescedProseCache.AttributedResult(
            attributedString: output,
            unresolvedLinkSources: unresolvedLinkSources,
            decorationFlags: flags,
            blockquoteStripeSpans: clampedSpans,
            hasLinkOrUnderline: acc.hasLinkOrUnderline,
            containsCJKOrFullwidth: containsCJK
        )
    }

    private static func stripeAttributeValue(layers: [StripeLayer]) -> NSString? {
        guard !layers.isEmpty else { return nil }
        let encoded = layers.map { "\($0.groupID)@\(Int(($0.xOffset * 2).rounded()))" }.joined(separator: ",")
        return encoded as NSString
    }

    private static func appendNewline(to output: NSMutableAttributedString, stripeValue: NSString?) {
        if let stripeValue {
            output.append(NSAttributedString(string: "\n", attributes: [.almaBlockquoteStripe: stripeValue]))
        } else {
            output.append(NSAttributedString(string: "\n"))
        }
    }

    private static func appendBlock(
        _ block: MarkdownBlock,
        to output: NSMutableAttributedString,
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        inBlockquote: Bool,
        blockquoteLayers: [StripeLayer],
        nextBlockquoteGroupID: inout Int,
        leadingIndent: CGFloat,
        listDepth: Int,
        isFirstOverall: Bool,
        isLastOverall: Bool,
        preferCachedLinks: Bool,
        unresolvedLinkSources: inout [String],
        accumulator: inout BuildAccumulator,
        isStreamingTail: Bool = false
    ) {
        let stripeValue = stripeAttributeValue(layers: blockquoteLayers)
        let isStreamingActiveBlock = isStreamingTail && isLastOverall
        switch block {
        case let .heading(level, text):
            let sizeDelta: CGFloat = switch level {
            case 1: 6
            case 2: 4
            case 3: 2.5
            case 4: 1
            default: 0
            }
            let weight: Font.Weight = level <= 2 ? .bold : .semibold
            let baseColor: Color = level >= 5 ? .difText2 : .difText
            let linkRes = resolveLinks(in: text, repoRootPath: repoRootPath, preferCached: preferCachedLinks)
            if linkRes.needsAsyncResolve {
                unresolvedLinkSources.append(linkRes.normalizedSource)
            }
            var runHasLinks = false
            var runHasLinkOrUnderline = false
            let effectiveLinked = isStreamingActiveBlock
                ? MarkdownInlineRichParser.healStreamingInline(linkRes.text)
                : linkRes.text
            let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                linkedMarkdown: effectiveLinked,
                rawFallbackText: isStreamingActiveBlock ? effectiveLinked : text,
                fontSize: fontSize + sizeDelta,
                weight: weight,
                color: baseColor,
                isHeading: true,
                role: .heading(level: level),
                typography: typography,
                colorScheme: colorScheme,
                hasLinks: &runHasLinks,
                hasLinkOrUnderline: &runHasLinkOrUnderline,
                isStreaming: isStreamingActiveBlock
            )
            if runHasLinkOrUnderline {
                accumulator.hasLinkOrUnderline = true
            }
            let mutable = NSMutableAttributedString(attributedString: attr)
            let range = NSRange(location: 0, length: mutable.length)
            if range.length > 0 {
                let pStyle = (mutable.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    ?? NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = leadingIndent
                pStyle.headIndent = leadingIndent
                pStyle.paragraphSpacingBefore = isFirstOverall ? 0 : (level <= 2 ? 6 : 3)
                pStyle.paragraphSpacing = isLastOverall
                    ? (level <= 2 ? 5 : 0)
                    : (typography.blockSpacing + (level <= 2 ? 5 : 1))
                mutable.addAttribute(.paragraphStyle, value: pStyle, range: range)
                mutable.addAttribute(.almaHeadingLevel, value: NSNumber(value: min(6, max(1, level))), range: range)
                if level <= 2 {
                    mutable.addAttribute(.almaHeadingDivider, value: NSNumber(value: true), range: range)
                    accumulator.decorationFlags.insert(.headingDivider)
                }
                if let stripeValue {
                    mutable.addAttribute(.almaBlockquoteStripe, value: stripeValue, range: range)
                }
                output.append(mutable)
                appendNewline(to: output, stripeValue: stripeValue)
            }

        case let .paragraph(text):
            let linkRes = resolveLinks(in: text, repoRootPath: repoRootPath, preferCached: preferCachedLinks)
            if linkRes.needsAsyncResolve {
                unresolvedLinkSources.append(linkRes.normalizedSource)
            }
            let role: MarkdownTextRole = inBlockquote ? .blockquote : .body
            var runHasLinks = false
            var runHasLinkOrUnderline = false
            let effectiveLinked = isStreamingActiveBlock
                ? MarkdownInlineRichParser.healStreamingInline(linkRes.text)
                : linkRes.text
            let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                linkedMarkdown: effectiveLinked,
                rawFallbackText: isStreamingActiveBlock ? effectiveLinked : text,
                fontSize: fontSize,
                weight: .regular,
                color: inBlockquote ? .difText2 : .difText,
                isHeading: false,
                role: role,
                typography: typography,
                colorScheme: colorScheme,
                hasLinks: &runHasLinks,
                hasLinkOrUnderline: &runHasLinkOrUnderline,
                isStreaming: isStreamingActiveBlock
            )
            if runHasLinkOrUnderline {
                accumulator.hasLinkOrUnderline = true
            }
            let mutable = NSMutableAttributedString(attributedString: attr)
            let range = NSRange(location: 0, length: mutable.length)
            if range.length > 0 {
                let pStyle = (mutable.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    ?? NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = leadingIndent
                pStyle.headIndent = leadingIndent
                pStyle.paragraphSpacing = isLastOverall ? 0 : (inBlockquote ? max(5, typography.blockSpacing * 0.72) : typography.blockSpacing)
                mutable.addAttribute(.paragraphStyle, value: pStyle, range: range)
                if let stripeValue {
                    mutable.addAttribute(.almaBlockquoteStripe, value: stripeValue, range: range)
                }
                output.append(mutable)
                appendNewline(to: output, stripeValue: stripeValue)
            }

        case let .blockquote(inner):
            let layerID = nextBlockquoteGroupID
            nextBlockquoteGroupID += 1
            let bqStripeX = leadingIndent + 2
            let bqIndent = leadingIndent + 14
            let childLayers = blockquoteLayers + [StripeLayer(groupID: layerID, xOffset: bqStripeX)]
            let spanStart = output.length
            for (i, child) in inner.enumerated() {
                appendBlock(
                    child,
                    to: output,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize * 0.96,
                    typography: typography,
                    colorScheme: colorScheme,
                    inBlockquote: true,
                    blockquoteLayers: childLayers,
                    nextBlockquoteGroupID: &nextBlockquoteGroupID,
                    leadingIndent: bqIndent,
                    listDepth: listDepth,
                    isFirstOverall: isFirstOverall && i == 0,
                    isLastOverall: isLastOverall && i == inner.count - 1,
                    preferCachedLinks: preferCachedLinks,
                    unresolvedLinkSources: &unresolvedLinkSources,
                    accumulator: &accumulator,
                    isStreamingTail: isStreamingTail
                )
            }
            let spanEnd = output.length
            if spanEnd > spanStart {
                accumulator.blockquoteStripeSpans.append(
                    MarkdownBlockquoteStripeSpan(
                        groupID: layerID,
                        xHalfPt: Int((bqStripeX * 2).rounded()),
                        charRange: NSRange(location: spanStart, length: spanEnd - spanStart)
                    )
                )
            }

        case let .list(ordered, startIndex, items):
            let trailingBlockSpacing: CGFloat = isLastOverall
                ? 0
                : (inBlockquote ? max(5, typography.blockSpacing * 0.72) : typography.blockSpacing)
            for (idx, item) in items.enumerated() {
                appendListItem(
                    item,
                    ordered: ordered,
                    ordinal: startIndex + idx,
                    depth: listDepth,
                    inBlockquote: inBlockquote,
                    blockquoteLayers: blockquoteLayers,
                    nextBlockquoteGroupID: &nextBlockquoteGroupID,
                    baseIndent: leadingIndent,
                    to: output,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    typography: typography,
                    colorScheme: colorScheme,
                    isLastItem: isLastOverall && idx == items.count - 1,
                    isLastInParentList: idx == items.count - 1,
                    trailingBlockSpacing: trailingBlockSpacing,
                    preferCachedLinks: preferCachedLinks,
                    unresolvedLinkSources: &unresolvedLinkSources,
                    accumulator: &accumulator,
                    isStreamingTail: isStreamingTail
                )
            }

        case .thematicBreak:
            let pStyle = NSMutableParagraphStyle()
            pStyle.firstLineHeadIndent = leadingIndent
            pStyle.headIndent = leadingIndent
            pStyle.minimumLineHeight = 12
            pStyle.maximumLineHeight = 12
            pStyle.paragraphSpacing = isLastOverall ? 0 : typography.blockSpacing
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8),
                .foregroundColor: NSColor.clear,
                .paragraphStyle: pStyle,
                .almaThematicRule: NSNumber(value: Double(leadingIndent)),
            ]
            if let stripeValue {
                attrs[.almaBlockquoteStripe] = stripeValue
            }
            output.append(NSAttributedString(string: " \n", attributes: attrs))
            accumulator.decorationFlags.insert(.thematicRule)

        case .table, .codeBlock, .diffBlock:
            break
        }
    }

    private static func appendListItem(
        _ item: MarkdownListItem,
        ordered: Bool,
        ordinal: Int,
        depth: Int,
        inBlockquote: Bool,
        blockquoteLayers: [StripeLayer],
        nextBlockquoteGroupID: inout Int,
        baseIndent: CGFloat,
        to output: NSMutableAttributedString,
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        isLastItem: Bool,
        isLastInParentList: Bool,
        trailingBlockSpacing: CGFloat,
        preferCachedLinks: Bool,
        unresolvedLinkSources: inout [String],
        accumulator: inout BuildAccumulator,
        isStreamingTail: Bool = false
    ) {
        let stripeValue = stripeAttributeValue(layers: blockquoteLayers)
        let isStreamingActiveItem = isStreamingTail && isLastItem && item.children.isEmpty
        let textRole: MarkdownTextRole = {
            if inBlockquote && typography.slotOverrides[.blockquote] != nil {
                let depthSlot: MarkdownFontSlot = depth <= 1 ? .listLevel1 : .listLevel2
                if item.isTask, typography.slotOverrides[.taskList] != nil {
                    return .list(depth: depth, isTask: true)
                }
                if typography.slotOverrides[depthSlot] != nil || (depth > 1 && typography.slotOverrides[.listLevel1] != nil) {
                    return .list(depth: depth, isTask: item.isTask)
                }
                return .blockquote
            }
            return .list(depth: depth, isTask: item.isTask)
        }()

        let markerString: String
        let markerRole: MarkdownTextRole
        let markerColor: NSColor
        if item.isTask {
            markerString = item.isChecked ? "☑\t" : "☐\t"
            markerRole = textRole
            markerColor = item.isChecked ? Palette.added : Palette.textTertiary
        } else if ordered {
            markerString = "\(ordinal).\t"
            markerRole = .orderedMarker
            markerColor = Palette.textTertiary
        } else {
            markerString = "•\t"
            markerRole = textRole
            markerColor = Palette.textTertiary
        }

        let markerPresentation = typography.resolveRunPresentation(
            pointSize: (ordered || item.isTask) ? fontSize * 0.9 : fontSize,
            requestedWeight: (ordered || item.isTask) ? .semibold : .bold,
            style: MarkdownInlineSpanStyle(),
            role: markerRole,
            isHeading: false
        )
        let markerFont = markerPresentation.font as NSFont
        let visibleMarker = markerString.replacingOccurrences(of: "\t", with: "")
        let measuredMarkerWidth = Self.cachedMarkerWidth(for: visibleMarker, font: markerFont)

        let stepIndent = UI.s(20)
        let markerWidth = max(UI.s(18), measuredMarkerWidth + UI.s(7))
        let itemLeading = baseIndent + CGFloat(max(0, depth - 1)) * stepIndent + 2
        let textTabStop = itemLeading + markerWidth

        let linkRes = resolveLinks(in: item.text, repoRootPath: repoRootPath, preferCached: preferCachedLinks)
        if linkRes.needsAsyncResolve {
            unresolvedLinkSources.append(linkRes.normalizedSource)
        }
        var runHasLinks = false
        var runHasLinkOrUnderline = false
        let effectiveLinked = isStreamingActiveItem
            ? MarkdownInlineRichParser.healStreamingInline(linkRes.text)
            : linkRes.text
        let bodyAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: effectiveLinked,
            rawFallbackText: isStreamingActiveItem ? effectiveLinked : item.text,
            fontSize: fontSize,
            weight: .regular,
            color: item.isTask && item.isChecked ? .difText2 : (inBlockquote ? .difText2 : .difText),
            isHeading: false,
            role: textRole,
            typography: typography,
            colorScheme: colorScheme,
            hasLinks: &runHasLinks,
            hasLinkOrUnderline: &runHasLinkOrUnderline,
            isStreaming: isStreamingActiveItem
        )
        if runHasLinkOrUnderline {
            accumulator.hasLinkOrUnderline = true
        }

        let combined = NSMutableAttributedString()
        let basePara = (bodyAttr.length > 0
            ? (bodyAttr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
            : nil) ?? NSMutableParagraphStyle()
        basePara.firstLineHeadIndent = itemLeading
        basePara.headIndent = textTabStop
        basePara.tabStops = [NSTextTab(textAlignment: .left, location: textTabStop)]
        let useTrailingBlockSpacing = isLastInParentList && item.children.isEmpty
        basePara.paragraphSpacing = useTrailingBlockSpacing ? trailingBlockSpacing : typography.listItemSpacing

        var markerAttrs: [NSAttributedString.Key: Any] = [
            .font: markerFont,
            .foregroundColor: markerColor,
            .paragraphStyle: basePara,
        ]
        if markerPresentation.needsFauxBold {
            markerAttrs[.strokeWidth] = NSNumber(value: Double(typography.fauxBoldStrokeWidthPercent))
            markerAttrs[.strokeColor] = markerColor
        }
        if typography.lineSpacing > 0.001 {
            markerAttrs[.baselineOffset] = typography.lineSpacing * 0.5
        }
        combined.append(NSAttributedString(string: markerString, attributes: markerAttrs))
        combined.append(bodyAttr)

        let fullRange = NSRange(location: 0, length: combined.length)
        let nsStr = combined.string as NSString
        let firstNewline = nsStr.range(of: "\n")
        if firstNewline.location != NSNotFound && NSMaxRange(firstNewline) < combined.length {
            let lastNewline = nsStr.range(of: "\n", options: .backwards)
            let headEnd = NSMaxRange(firstNewline)
            let tailStart = NSMaxRange(lastNewline)
            let headPara = (basePara.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            headPara.paragraphSpacing = 0
            combined.addAttribute(.paragraphStyle, value: headPara, range: NSRange(location: 0, length: headEnd))

            if tailStart > headEnd {
                let midPara = (basePara.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                midPara.firstLineHeadIndent = textTabStop
                midPara.paragraphSpacing = 0
                combined.addAttribute(.paragraphStyle, value: midPara, range: NSRange(location: headEnd, length: tailStart - headEnd))
            }

            let continuationPara = (basePara.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            continuationPara.firstLineHeadIndent = textTabStop
            combined.addAttribute(.paragraphStyle, value: continuationPara, range: NSRange(location: tailStart, length: combined.length - tailStart))
        } else {
            combined.addAttribute(.paragraphStyle, value: basePara, range: fullRange)
        }
        if let stripeValue {
            combined.addAttribute(.almaBlockquoteStripe, value: stripeValue, range: fullRange)
        }
        output.append(combined)
        appendNewline(to: output, stripeValue: stripeValue)

        for (cIdx, child) in item.children.enumerated() {
            let childIsLastOverall = isLastItem && cIdx == item.children.count - 1
            let childIsLastInList = isLastInParentList && cIdx == item.children.count - 1
            switch child {
            case let .list(childOrdered, childStart, childItems):
                for (subIdx, subItem) in childItems.enumerated() {
                    appendListItem(
                        subItem,
                        ordered: childOrdered,
                        ordinal: childStart + subIdx,
                        depth: depth + 1,
                        inBlockquote: inBlockquote,
                        blockquoteLayers: blockquoteLayers,
                        nextBlockquoteGroupID: &nextBlockquoteGroupID,
                        baseIndent: baseIndent,
                        to: output,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize,
                        typography: typography,
                        colorScheme: colorScheme,
                        isLastItem: childIsLastOverall && subIdx == childItems.count - 1,
                        isLastInParentList: childIsLastInList && subIdx == childItems.count - 1,
                        trailingBlockSpacing: trailingBlockSpacing,
                        preferCachedLinks: preferCachedLinks,
                        unresolvedLinkSources: &unresolvedLinkSources,
                        accumulator: &accumulator,
                        isStreamingTail: isStreamingTail
                    )
                }
            default:
                appendBlock(
                    child,
                    to: output,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    typography: typography,
                    colorScheme: colorScheme,
                    inBlockquote: inBlockquote,
                    blockquoteLayers: blockquoteLayers,
                    nextBlockquoteGroupID: &nextBlockquoteGroupID,
                    leadingIndent: textTabStop,
                    listDepth: depth + 1,
                    isFirstOverall: false,
                    isLastOverall: childIsLastOverall && trailingBlockSpacing == 0,
                    preferCachedLinks: preferCachedLinks,
                    unresolvedLinkSources: &unresolvedLinkSources,
                    accumulator: &accumulator,
                    isStreamingTail: isStreamingTail
                )
            }
        }
    }

    private static func resolveLinks(
        in text: String,
        repoRootPath: String?,
        preferCached: Bool
    ) -> (text: String, normalizedSource: String, needsAsyncResolve: Bool) {
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        if preferCached {
            let resolved = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
            return (resolved, normalized, false)
        }
        let nonBlocking = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: normalized, repoRootPath: repoRootPath)
        return (nonBlocking.text, normalized, nonBlocking.needsAsyncResolve)
    }
}

private extension Int {
    var isZeroCompat: Bool { self == 0 }
}

// MARK: - Background Decoration Drawing in SelectableTextView

extension AlmaSelectableMarkdownText.SelectableTextView {
    func drawCoalescedDecorations(
        in dirtyRect: NSRect,
        visibleCharRange: NSRange,
        textStorage: NSTextStorage,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer
    ) {
        let flags = proseDecorationFlags
        guard !flags.isEmpty else { return }
        let fullLength = textStorage.length
        guard fullLength > 0, visibleCharRange.location != NSNotFound, visibleCharRange.length > 0 else { return }

        let clampedVisible = NSIntersectionRange(visibleCharRange, NSRange(location: 0, length: fullLength))
        guard clampedVisible.length > 0 else { return }

        // Expand visibleCharRange by at most 1 line before and after so dividers/rules near dirtyRect edges never clip.
        let nsString = textStorage.string as NSString
        let expandedScanRange: NSRange = {
            var start = clampedVisible.location
            if start > 0 {
                start = nsString.lineRange(for: NSRange(location: start - 1, length: 0)).location
            }
            var end = NSMaxRange(clampedVisible)
            if end < fullLength {
                let nextLine = nsString.lineRange(for: NSRange(location: end, length: 0))
                end = min(fullLength, NSMaxRange(nextLine))
            }
            return NSRange(location: start, length: max(0, end - start))
        }()
        guard expandedScanRange.length > 0 else { return }

        if flags.contains(.blockquoteStripe), !blockquoteStripeSpans.isEmpty {
            let scanStart = expandedScanRange.location
            let scanEnd = NSMaxRange(expandedScanRange)
            for span in blockquoteStripeSpans {
                let spanStart = span.charRange.location
                let spanEnd = min(fullLength, NSMaxRange(span.charRange))
                guard spanEnd > spanStart, spanEnd > scanStart, spanStart < scanEnd else { continue }
                let clampedSpan = NSRange(location: spanStart, length: spanEnd - spanStart)
                let glyphRange = layoutManager.glyphRange(forCharacterRange: clampedSpan, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { continue }
                var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                rect.origin.y += textContainerOrigin.y
                let barX = textContainerOrigin.x + CGFloat(span.xHalfPt) * 0.5
                let barRect = NSRect(x: barX, y: rect.minY + 1, width: 2.5, height: max(4, rect.height - 2))
                if barRect.intersects(dirtyRect) {
                    Palette.accent.withAlphaComponent(0.55).setFill()
                    NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
                }
            }
        }

        if flags.contains(.headingDivider) {
            let scanEnd = NSMaxRange(expandedScanRange)
            textStorage.enumerateAttribute(.almaHeadingDivider, in: expandedScanRange, options: []) { value, range, _ in
                guard value != nil else { return }
                var effectiveHeadingRange = range
                if NSMaxRange(range) == scanEnd && scanEnd < fullLength {
                    var fullAttrRange = NSRange(location: 0, length: 0)
                    if textStorage.attribute(.almaHeadingDivider, at: range.location, effectiveRange: &fullAttrRange) != nil {
                        effectiveHeadingRange = fullAttrRange
                    }
                }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: effectiveHeadingRange, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return }
                let lastGlyph = NSMaxRange(glyphRange) - 1
                var usedLine = layoutManager.lineFragmentUsedRect(forGlyphAt: lastGlyph, effectiveRange: nil)
                usedLine.origin.y += textContainerOrigin.y
                let indent = (textStorage.attribute(.paragraphStyle, at: effectiveHeadingRange.location, effectiveRange: nil) as? NSParagraphStyle)?.firstLineHeadIndent ?? 0
                let lineX = textContainerOrigin.x + indent
                let lineW = max(20, bounds.width - lineX - textContainerOrigin.x)
                let lineRect = NSRect(x: lineX, y: usedLine.maxY + 2, width: lineW, height: 0.75)
                if lineRect.intersects(dirtyRect) {
                    Palette.hairline.withAlphaComponent(0.75).setFill()
                    lineRect.fill()
                }
            }
        }

        if flags.contains(.thematicRule) {
            textStorage.enumerateAttribute(.almaThematicRule, in: expandedScanRange, options: []) { value, range, _ in
                guard value != nil else { return }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return }
                var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                rect.origin.y += textContainerOrigin.y
                let indent = CGFloat((value as? NSNumber)?.doubleValue ?? 0)
                let lineX = textContainerOrigin.x + indent
                let lineW = max(20, bounds.width - lineX - textContainerOrigin.x)
                let lineRect = NSRect(x: lineX, y: rect.midY, width: lineW, height: 1.0)
                if lineRect.intersects(dirtyRect) {
                    Palette.hairline.setFill()
                    lineRect.fill()
                }
            }
        }
    }
}

// MARK: - Single NSTextView for Coalesced Prose Blocks

struct AlmaCoalescedProseTextView: NSViewRepresentable, Equatable {
    let blocks: [MarkdownBlock]
    let repoRootPath: String?
    let fontSize: CGFloat
    let typography: MarkdownTypographyStyle
    let isStreaming: Bool
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator?

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownRowIndex) private var rowIndex
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @State private var asyncLinkRevision: Int = 0

    nonisolated static func == (lhs: AlmaCoalescedProseTextView, rhs: AlmaCoalescedProseTextView) -> Bool {
        lhs.blocks == rhs.blocks
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
            && lhs.typography == rhs.typography
            && lhs.isStreaming == rhs.isStreaming
            && lhs.selectionCoordinator === rhs.selectionCoordinator
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaCoalescedProseTextView
        var cachedBlocks: [MarkdownBlock]?
        var cachedBlocksHash: Int = 0
        var cachedKey: MarkdownCoalescedProseKey?
        var cachedResult: MarkdownCoalescedProseCache.AttributedResult?
        var inFlightAsyncRevision: Int?

        init(_ parent: AlmaCoalescedProseTextView) {
            self.parent = parent
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = ExternalOpenParser.coerceURL(from: link) {
                parent.openURL(url)
                return true
            }
            return link is String || link is URL
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? AlmaSelectableMarkdownText.SelectableTextView else { return }
            tv.publishSelectionIfNeeded()
        }

        func resolveContent(
            colorScheme: ColorScheme,
            asyncLinkRevision: Int,
            isSnapshotRender: Bool
        ) -> (key: MarkdownCoalescedProseKey, result: MarkdownCoalescedProseCache.AttributedResult) {
            let fontSizeCentis = Int((parent.fontSize * 100).rounded())
            if let existingKey = cachedKey,
               let existingResult = cachedResult,
               existingKey.blockCount == parent.blocks.count,
               existingKey.repoRootPath == parent.repoRootPath,
               existingKey.fontSizeCentis == fontSizeCentis,
               existingKey.colorScheme == colorScheme,
               existingKey.typography == parent.typography,
               existingKey.asyncLinkRevision == asyncLinkRevision,
               let prevBlocks = cachedBlocks,
               prevBlocks == parent.blocks,
               (!isSnapshotRender || existingResult.unresolvedLinkSources.isEmpty) {
                return (existingKey, existingResult)
            }

            let blocksHash: Int
            if let prevBlocks = cachedBlocks, prevBlocks == parent.blocks {
                blocksHash = cachedBlocksHash
            } else {
                var hasher = Hasher()
                hasher.combine(parent.blocks)
                blocksHash = hasher.finalize()
                cachedBlocks = parent.blocks
                cachedBlocksHash = blocksHash
            }
            let key = MarkdownCoalescedProseCache.makeKey(
                blocks: parent.blocks,
                blocksHash: blocksHash,
                repoRootPath: parent.repoRootPath,
                fontSize: parent.fontSize,
                typography: parent.typography,
                colorScheme: colorScheme,
                asyncLinkRevision: asyncLinkRevision
            )
            if key == cachedKey, let existingResult = cachedResult, (!isSnapshotRender || existingResult.unresolvedLinkSources.isEmpty) {
                return (key, existingResult)
            }
            let result = MarkdownCoalescedProseCache.shared.attributedString(
                for: parent.blocks,
                key: key,
                fontSize: parent.fontSize,
                preferCachedLinks: isSnapshotRender,
                allowCache: !parent.isStreaming,
                isStreamingTail: parent.isStreaming
            )
            cachedKey = key
            cachedResult = result
            return (key, result)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AlmaSelectableMarkdownText.SelectableTextView {
        let tv = AlmaSelectableMarkdownText.Pool.acquireInline()
        tv.delegate = context.coordinator
        tv.documentRowIndex = rowIndex
        tv.selectionCoordinator = selectionCoordinator
        tv.onOpenURL = { url in openURL(url) }
        tv.linkTextAttributes = [
            .foregroundColor: Palette.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        let resolved = context.coordinator.resolveContent(
            colorScheme: colorScheme,
            asyncLinkRevision: asyncLinkRevision,
            isSnapshotRender: isSnapshotRender
        )
        let result = resolved.result
        tv.proseDecorationFlags = result.decorationFlags
        tv.blockquoteStripeSpans = result.blockquoteStripeSpans
        tv.markdownLayoutManager.verticalChipInset = typography.chipVerticalInset
        tv.markdownLayoutManager.hasLinkOrUnderline = result.hasLinkOrUnderline
        tv.markdownLayoutManager.containsCJKOrFullwidth = result.containsCJKOrFullwidth
        tv.markdownLayoutManager.mayContainCJKUnderlineOrLink = result.hasLinkOrUnderline && result.containsCJKOrFullwidth
        if let targetWidth = envMaxWidth.flatMap({ $0 > 1 ? $0 : nil }),
           let textContainer = tv.textContainer {
            let containerWidth = max(1, targetWidth - tv.textContainerInset.width * 2)
            textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }
        tv.isUpdatingFromSwiftUI = true
        tv.textStorage?.setAttributedString(result.attributedString)
        tv.isUpdatingFromSwiftUI = false
        tv.invalidateLinkCursorState(knownHasLinks: result.hasLinkOrUnderline)
        tv.lastAppliedCoalescedKey = resolved.key
        tv.lastAppliedEnvMaxWidth = envMaxWidth
        tv.lastLaidOutWidth = nil
        tv.scheduleDeferredSelectionSync()
        scheduleAsyncLinkPrewarmIfNeeded(sources: result.unresolvedLinkSources, coordinator: context.coordinator)
        return tv
    }

    func updateNSView(_ nsView: AlmaSelectableMarkdownText.SelectableTextView, context: Context) {
        context.coordinator.parent = self
        nsView.documentRowIndex = rowIndex
        nsView.selectionCoordinator = selectionCoordinator
        nsView.onOpenURL = { url in openURL(url) }

        let resolved = context.coordinator.resolveContent(
            colorScheme: colorScheme,
            asyncLinkRevision: asyncLinkRevision,
            isSnapshotRender: isSnapshotRender
        )
        let key = resolved.key
        let result = resolved.result
        let attr = result.attributedString
        let keyChanged = nsView.lastAppliedCoalescedKey != key
        let insetChanged = abs(nsView.markdownLayoutManager.verticalChipInset - typography.chipVerticalInset) > 0.1
        if insetChanged {
            nsView.markdownLayoutManager.verticalChipInset = typography.chipVerticalInset
            nsView.needsDisplay = true
        }
        var shouldPublishPreservedSelection = false
        if keyChanged {
            nsView.isUpdatingFromSwiftUI = true
            let oldText = nsView.string
            let newText = attr.string
            if oldText != newText {
                nsView.clearCitationHighlight()
            }
            let oldNS = oldText as NSString
            let newNS = newText as NSString
            let prevSelection = nsView.selectedRange()
            let canPreserveSelection: Bool = {
                guard prevSelection.location != NSNotFound, prevSelection.length > 0 else { return false }
                let prevEnd = prevSelection.location + prevSelection.length
                guard prevEnd <= oldNS.length, prevEnd <= newNS.length else { return false }
                if oldText == newText { return true }
                guard isStreaming else { return false }
                return oldNS.substring(to: prevEnd) == newNS.substring(to: prevEnd)
            }()
            nsView.proseDecorationFlags = result.decorationFlags
            nsView.blockquoteStripeSpans = result.blockquoteStripeSpans
            nsView.markdownLayoutManager.hasLinkOrUnderline = result.hasLinkOrUnderline
            nsView.markdownLayoutManager.containsCJKOrFullwidth = result.containsCJKOrFullwidth
            nsView.markdownLayoutManager.mayContainCJKUnderlineOrLink = result.hasLinkOrUnderline && result.containsCJKOrFullwidth
            nsView.textStorage?.setAttributedString(attr)
            if canPreserveSelection {
                nsView.setSelectedRange(prevSelection)
                shouldPublishPreservedSelection = true
            } else {
                nsView.applyUnifiedSelectionAppearance(false)
                if nsView.selectedRange() != NSRange(location: 0, length: 0) {
                    nsView.setSelectedRange(NSRange(location: 0, length: 0))
                }
                nsView.selectionCoordinator?.clearIfActive(nsView)
            }
            nsView.lastAppliedCoalescedKey = key
            nsView.lastLaidOutWidth = nil
            nsView.isUpdatingFromSwiftUI = false
            nsView.invalidateLinkCursorState(knownHasLinks: result.hasLinkOrUnderline)
        }

        let maxWidthChanged: Bool = switch (nsView.lastAppliedEnvMaxWidth, envMaxWidth) {
        case (nil, nil): false
        case let (lhs?, rhs?): abs(lhs - rhs) > 0.5
        default: true
        }
        if keyChanged || maxWidthChanged {
            nsView.lastAppliedEnvMaxWidth = envMaxWidth
            if let textContainer = nsView.textContainer, let layoutManager = nsView.layoutManager {
                let targetWidth = (nsView.bounds.width > 1 ? nsView.bounds.width : nil)
                    ?? envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                if let targetWidth {
                    let containerWidth = max(1, targetWidth - nsView.textContainerInset.width * 2)
                    if keyChanged || nsView.lastLaidOutWidth.map({ abs($0 - containerWidth) > 0.5 }) ?? true {
                        textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
                        // When non-contiguous layout is active, avoid forcing full eager glyph generation
                        // on offscreen lines during scroll recycling; AppKit lays out visible lines on draw
                        // and `sizeThatFits` already hits `MarkdownCoalescedProseCache.sizeCache`.
                        if !layoutManager.allowsNonContiguousLayout {
                            layoutManager.ensureLayout(for: textContainer)
                        }
                        nsView.lastLaidOutWidth = containerWidth
                    }
                }
            }
            nsView.invalidateIntrinsicContentSize()
            nsView.needsLayout = true
            nsView.needsDisplay = true
        }
        if shouldPublishPreservedSelection {
            nsView.publishSelectionIfNeeded()
        }
        selectionCoordinator?.syncSelectionToNewlyMountedTextView(nsView)
        scheduleAsyncLinkPrewarmIfNeeded(sources: result.unresolvedLinkSources, coordinator: context.coordinator)
    }

    private func scheduleAsyncLinkPrewarmIfNeeded(sources: [String], coordinator: Coordinator) {
        guard !sources.isEmpty, !isSnapshotRender, let root = repoRootPath, !root.isEmpty else { return }
        let revisionAtSchedule = asyncLinkRevision
        guard coordinator.inFlightAsyncRevision != revisionAtSchedule else { return }
        coordinator.inFlightAsyncRevision = revisionAtSchedule
        Task.detached(priority: .utility) {
            var anyLinkChanged = false
            for src in sources {
                let before = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: src, repoRootPath: root).text
                let after = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: src, repoRootPath: root)
                if after != before {
                    anyLinkChanged = true
                }
            }
            let linkDidChange = anyLinkChanged
            await MainActor.run {
                if coordinator.inFlightAsyncRevision == revisionAtSchedule {
                    coordinator.inFlightAsyncRevision = nil
                }
                guard linkDidChange else { return }
                Task { @MainActor in
                    var waitedMs = 0
                    while AlmaScrollInteractionGate.isAnyTimelineScrolling && waitedMs < 600 {
                        try? await Task.sleep(for: .milliseconds(50))
                        waitedMs += 50
                    }
                    if asyncLinkRevision == revisionAtSchedule {
                        asyncLinkRevision &+= 1
                    }
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: AlmaSelectableMarkdownText.SelectableTextView, coordinator: Coordinator) {
        AlmaSelectableMarkdownText.Pool.releaseInline(nsView)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: AlmaSelectableMarkdownText.SelectableTextView,
        context: Context
    ) -> CGSize? {
        context.coordinator.parent = self
        let resolved = context.coordinator.resolveContent(
            colorScheme: colorScheme,
            asyncLinkRevision: asyncLinkRevision,
            isSnapshotRender: isSnapshotRender
        )
        let key = resolved.key
        let result = resolved.result
        let targetMaxWidth: CGFloat? = {
            if let w = proposal.width {
                if w <= 0 { return nil }
                if !w.isFinite { return envMaxWidth.flatMap { $0 > 1 ? $0 : nil } }
                return envMaxWidth.flatMap { $0 > 1 ? min(w, $0) : nil } ?? w
            }
            return envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
        }()
        if let w = proposal.width, w <= 0 {
            return CGSize(width: 1, height: max(1, ceil(typography.scaledPointSize(fontSize) + typography.lineSpacing)))
        }
        let allowSizeCache = !isStreaming
        if allowSizeCache,
           let hit = MarkdownCoalescedProseCache.shared.cachedSize(
               key: key,
               maxWidth: targetMaxWidth,
               allowUnresolved: result.unresolvedLinkSources.isEmpty == false
           ) {
            return hit
        }
        let hasUnresolved = !result.unresolvedLinkSources.isEmpty
        if nsView.lastAppliedCoalescedKey == key, nsView.textContainer != nil {
            return MarkdownCoalescedProseCache.shared.measureInPlaceOnView(
                nsView: nsView,
                key: key,
                maxWidth: targetMaxWidth,
                allowCache: allowSizeCache,
                hasUnresolvedLinks: hasUnresolved
            )
        }
        return MarkdownCoalescedProseCache.shared.measure(
            result.attributedString,
            key: key,
            maxWidth: targetMaxWidth,
            allowCache: allowSizeCache,
            hasUnresolvedLinks: hasUnresolved
        )
    }
}
