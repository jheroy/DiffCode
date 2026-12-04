import AppKit
import Foundation
import SwiftUI

// MARK: - Coalesced Prose Segmentation & NSAttributedString Rendering

/// Groups consecutive prose Markdown blocks (`.heading`, `.paragraph`, `.blockquote`, `.list`, `.thematicBreak`)
/// into a single `AlmaCoalescedProseTextView` (`NSTextView`) while keeping interactive blocks (`.codeBlock`, `.diffBlock`, `.table`) standalone.
enum MarkdownCoalescedSegment {
    case prose(blocks: [MarkdownBlock], firstBlockIndex: Int)
    case standalone(block: MarkdownBlock, blockIndex: Int)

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
}

struct MarkdownCoalescedProseKey: Hashable, Sendable {
    let blocksHash: Int
    let blockCount: Int
    let repoRootPath: String?
    let fontSizeCentis: Int
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    let asyncLinkRevision: Int
}

@MainActor
final class MarkdownCoalescedProseCache {
    static let shared = MarkdownCoalescedProseCache()

    struct AttributedResult {
        let attributedString: NSAttributedString
        let unresolvedLinkSources: [String]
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

    func attributedString(
        for blocks: [MarkdownBlock],
        key: MarkdownCoalescedProseKey,
        fontSize: CGFloat,
        preferCachedLinks: Bool,
        allowCache: Bool
    ) -> AttributedResult {
        if allowCache, let hit = cache.get(key) {
            return hit
        }
        var unresolved: [String] = []
        let built = MarkdownCoalescedProseBuilder.build(
            blocks: blocks,
            repoRootPath: key.repoRootPath,
            fontSize: fontSize,
            typography: key.typography,
            colorScheme: key.colorScheme,
            preferCachedLinks: preferCachedLinks,
            unresolvedLinkSources: &unresolved
        )
        let result = AttributedResult(attributedString: built, unresolvedLinkSources: unresolved)
        // Skip persisting unresolved link states in global cache so warmed repo-path links take effect immediately on next pass.
        if allowCache && unresolved.isEmpty {
            cache.set(result, for: key, cost: max(256, built.length * 4 + 128))
        }
        return result
    }

    func cachedSize(key: MarkdownCoalescedProseKey, maxWidth: CGFloat?) -> CGSize? {
        let sKey = SizeKey(proseKey: key, maxWidthHalfPt: maxWidth.map { Int(($0 * 2).rounded()) } ?? -1)
        return sizeCache.get(sKey)
    }

    func measure(
        _ attr: NSAttributedString,
        key: MarkdownCoalescedProseKey,
        maxWidth: CGFloat?,
        allowCache: Bool
    ) -> CGSize {
        let sKey = SizeKey(proseKey: key, maxWidthHalfPt: maxWidth.map { Int(($0 * 2).rounded()) } ?? -1)
        if allowCache, let hit = sizeCache.get(sKey) {
            return hit
        }
        let containerWidth = maxWidth.flatMap { $0 > 1 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
        scratchStorage.setAttributedString(attr)
        scratchTextContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        scratchLayoutManager.ensureLayout(for: scratchTextContainer)
        let used = scratchLayoutManager.usedRect(for: scratchTextContainer)
        var extraBottomPadding: CGFloat = 0
        if attr.length > 0 && attr.attribute(.almaHeadingDivider, at: attr.length - 1, effectiveRange: nil) != nil {
            extraBottomPadding = 5
        }
        let width = maxWidth.flatMap { $0 > 1 ? $0 : nil } ?? max(1, ceil(used.width))
        let height = max(1, ceil(used.height + extraBottomPadding))
        let size = CGSize(width: width, height: height)
        if allowCache {
            sizeCache.set(size, for: sKey, cost: 160)
        }
        return size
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

    private struct StripeLayer {
        let groupID: Int
        let xOffset: CGFloat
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
        let output = NSMutableAttributedString()
        var nextBlockquoteGroupID = 1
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
                unresolvedLinkSources: &unresolvedLinkSources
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
        return output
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
        unresolvedLinkSources: inout [String]
    ) {
        let stripeValue = stripeAttributeValue(layers: blockquoteLayers)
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
            let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                linkedMarkdown: linkRes.text,
                rawFallbackText: text,
                fontSize: fontSize + sizeDelta,
                weight: weight,
                color: baseColor,
                isHeading: true,
                role: .heading(level: level),
                typography: typography,
                colorScheme: colorScheme
            )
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
                if level <= 2 {
                    mutable.addAttribute(.almaHeadingDivider, value: NSNumber(value: true), range: range)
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
            let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                linkedMarkdown: linkRes.text,
                rawFallbackText: text,
                fontSize: fontSize,
                weight: .regular,
                color: inBlockquote ? .difText2 : .difText,
                isHeading: false,
                role: role,
                typography: typography,
                colorScheme: colorScheme
            )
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
                    unresolvedLinkSources: &unresolvedLinkSources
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
                    unresolvedLinkSources: &unresolvedLinkSources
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
        unresolvedLinkSources: inout [String]
    ) {
        let stripeValue = stripeAttributeValue(layers: blockquoteLayers)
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
        let measuredMarkerWidth = ceil((visibleMarker as NSString).size(withAttributes: [.font: markerFont]).width)

        let stepIndent = UI.s(20)
        let markerWidth = max(UI.s(18), measuredMarkerWidth + UI.s(7))
        let itemLeading = baseIndent + CGFloat(max(0, depth - 1)) * stepIndent + 2
        let textTabStop = itemLeading + markerWidth

        let linkRes = resolveLinks(in: item.text, repoRootPath: repoRootPath, preferCached: preferCachedLinks)
        if linkRes.needsAsyncResolve {
            unresolvedLinkSources.append(linkRes.normalizedSource)
        }
        let bodyAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: linkRes.text,
            rawFallbackText: item.text,
            fontSize: fontSize,
            weight: .regular,
            color: item.isTask && item.isChecked ? .difText2 : (inBlockquote ? .difText2 : .difText),
            isHeading: false,
            role: textRole,
            typography: typography,
            colorScheme: colorScheme
        )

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
                        unresolvedLinkSources: &unresolvedLinkSources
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
                    unresolvedLinkSources: &unresolvedLinkSources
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
    private struct BlockquoteStripeKey: Hashable {
        let groupID: Int
        let xHalfPt: Int
    }

    func drawCoalescedDecorations(
        in dirtyRect: NSRect,
        visibleCharRange: NSRange,
        textStorage: NSTextStorage,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer
    ) {
        let fullRange = NSRange(location: 0, length: textStorage.length)
        guard fullRange.length > 0 else { return }

        var stripeSpans: [BlockquoteStripeKey: NSRange] = [:]
        textStorage.enumerateAttribute(.almaBlockquoteStripe, in: fullRange, options: []) { value, range, _ in
            guard let raw = value as? NSString else { return }
            for layerTok in (raw as String).split(separator: ",") {
                let parts = layerTok.split(separator: "@", maxSplits: 1)
                guard parts.count == 2,
                      let groupID = Int(parts[0]),
                      let xHalfPt = Int(parts[1]) else { continue }
                let key = BlockquoteStripeKey(groupID: groupID, xHalfPt: xHalfPt)
                if let existing = stripeSpans[key] {
                    let start = min(existing.location, range.location)
                    let end = max(NSMaxRange(existing), NSMaxRange(range))
                    stripeSpans[key] = NSRange(location: start, length: end - start)
                } else {
                    stripeSpans[key] = range
                }
            }
        }
        for (key, charRange) in stripeSpans {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            rect.origin.y += textContainerOrigin.y
            let barX = textContainerOrigin.x + CGFloat(key.xHalfPt) * 0.5
            let barRect = NSRect(x: barX, y: rect.minY + 1, width: 2.5, height: max(4, rect.height - 2))
            if barRect.intersects(dirtyRect) {
                Palette.accent.withAlphaComponent(0.55).setFill()
                NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
            }
        }

        textStorage.enumerateAttribute(.almaHeadingDivider, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let lastGlyph = NSMaxRange(glyphRange) - 1
            var usedLine = layoutManager.lineFragmentUsedRect(forGlyphAt: lastGlyph, effectiveRange: nil)
            usedLine.origin.y += textContainerOrigin.y
            let indent = (textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?.firstLineHeadIndent ?? 0
            let lineX = textContainerOrigin.x + indent
            let lineW = max(20, bounds.width - lineX - textContainerOrigin.x)
            let lineRect = NSRect(x: lineX, y: usedLine.maxY + 2, width: lineW, height: 0.75)
            if lineRect.intersects(dirtyRect) {
                Palette.hairline.withAlphaComponent(0.75).setFill()
                lineRect.fill()
            }
        }

        textStorage.enumerateAttribute(.almaThematicRule, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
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

// MARK: - Single NSTextView for Coalesced Prose Blocks

struct AlmaCoalescedProseTextView: NSViewRepresentable {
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

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaCoalescedProseTextView
        var cachedKey: MarkdownCoalescedProseKey?
        var cachedAttr: NSAttributedString = NSAttributedString()
        var cachedUnresolvedLinkSources: [String] = []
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
        ) -> (key: MarkdownCoalescedProseKey, attr: NSAttributedString, unresolvedSources: [String]) {
            var hasher = Hasher()
            hasher.combine(parent.blocks)
            let key = MarkdownCoalescedProseKey(
                blocksHash: hasher.finalize(),
                blockCount: parent.blocks.count,
                repoRootPath: parent.repoRootPath,
                fontSizeCentis: Int((parent.fontSize * 100).rounded()),
                colorScheme: colorScheme,
                typography: parent.typography,
                asyncLinkRevision: asyncLinkRevision
            )
            if key == cachedKey && (!isSnapshotRender || cachedUnresolvedLinkSources.isEmpty) {
                return (key, cachedAttr, cachedUnresolvedLinkSources)
            }
            let result = MarkdownCoalescedProseCache.shared.attributedString(
                for: parent.blocks,
                key: key,
                fontSize: parent.fontSize,
                preferCachedLinks: isSnapshotRender,
                allowCache: !parent.isStreaming
            )
            cachedKey = key
            cachedAttr = result.attributedString
            cachedUnresolvedLinkSources = result.unresolvedLinkSources
            return (key, result.attributedString, result.unresolvedLinkSources)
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
        tv.markdownLayoutManager.verticalChipInset = typography.chipVerticalInset
        if let targetWidth = envMaxWidth.flatMap({ $0 > 1 ? $0 : nil }),
           let textContainer = tv.textContainer {
            let containerWidth = max(1, targetWidth - tv.textContainerInset.width * 2)
            textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }
        tv.isUpdatingFromSwiftUI = true
        tv.textStorage?.setAttributedString(resolved.attr)
        tv.isUpdatingFromSwiftUI = false
        tv.invalidateLinkCursorState()
        tv.lastAppliedCoalescedKey = resolved.key
        tv.lastAppliedEnvMaxWidth = envMaxWidth
        tv.lastLaidOutWidth = nil
        tv.scheduleDeferredSelectionSync()
        scheduleAsyncLinkPrewarmIfNeeded(sources: resolved.unresolvedSources, coordinator: context.coordinator)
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
        let attr = resolved.attr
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
            nsView.invalidateLinkCursorState()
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
                        layoutManager.ensureLayout(for: textContainer)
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
        scheduleAsyncLinkPrewarmIfNeeded(sources: resolved.unresolvedSources, coordinator: context.coordinator)
    }

    private func scheduleAsyncLinkPrewarmIfNeeded(sources: [String], coordinator: Coordinator) {
        guard !sources.isEmpty, !isSnapshotRender, let root = repoRootPath, !root.isEmpty else { return }
        let revisionAtSchedule = asyncLinkRevision
        guard coordinator.inFlightAsyncRevision != revisionAtSchedule else { return }
        coordinator.inFlightAsyncRevision = revisionAtSchedule
        Task.detached(priority: .utility) {
            for src in sources {
                _ = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: src, repoRootPath: root)
            }
            await MainActor.run {
                if coordinator.inFlightAsyncRevision == revisionAtSchedule {
                    coordinator.inFlightAsyncRevision = nil
                }
                if asyncLinkRevision == revisionAtSchedule {
                    asyncLinkRevision &+= 1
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
        let resolved = context.coordinator.resolveContent(
            colorScheme: colorScheme,
            asyncLinkRevision: asyncLinkRevision,
            isSnapshotRender: isSnapshotRender
        )
        let key = resolved.key
        let attr = resolved.attr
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
        let allowSizeCache = !isStreaming && resolved.unresolvedSources.isEmpty
        if allowSizeCache, let hit = MarkdownCoalescedProseCache.shared.cachedSize(key: key, maxWidth: targetMaxWidth) {
            return hit
        }
        return MarkdownCoalescedProseCache.shared.measure(
            attr,
            key: key,
            maxWidth: targetMaxWidth,
            allowCache: allowSizeCache
        )
    }
}
