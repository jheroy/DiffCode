import AppKit
import Foundation
import SwiftUI

// MARK: - Unified Bounded LRU Cache & Memory Pressure Registry

protocol RenderCacheTrimmable: AnyObject, Sendable {
    func trim(toByteFraction fraction: Double)
}

/// Coordinates memory-pressure trimming and theme-change eviction across all render/layout caches.
final class RenderCacheRegistry: @unchecked Sendable {
    static let shared = RenderCacheRegistry()

    private struct Handler: @unchecked Sendable {
        let clearOnMainActor: Bool
        let appearanceSensitive: Bool
        weak var target: (any RenderCacheTrimmable)?
    }

    private let lock = NSLock()
    private var handlers: [Handler] = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var appearanceObserver: NSObjectProtocol?

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            if event.contains(.critical) {
                self.trimAll(toFraction: 0)
            } else if event.contains(.warning) {
                self.trimAll(toFraction: 0.25)
            }
        }
        source.resume()
        self.memoryPressureSource = source

        appearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.trimAppearanceSensitive(toFraction: 0)
        }
    }

    func register(
        target: any RenderCacheTrimmable,
        clearOnMainActor: Bool = false,
        appearanceSensitive: Bool = false
    ) {
        lock.lock()
        handlers.removeAll { $0.target == nil }
        handlers.append(Handler(
            clearOnMainActor: clearOnMainActor,
            appearanceSensitive: appearanceSensitive,
            target: target
        ))
        lock.unlock()
    }

    func trimAll(toFraction fraction: Double) {
        lock.lock()
        handlers.removeAll { $0.target == nil }
        let snapshot = handlers
        lock.unlock()
        dispatchTrim(snapshot, toFraction: fraction)
    }

    func trimAppearanceSensitive(toFraction fraction: Double) {
        lock.lock()
        handlers.removeAll { $0.target == nil }
        let snapshot = handlers.filter(\.appearanceSensitive)
        lock.unlock()
        dispatchTrim(snapshot, toFraction: fraction)
    }

    private func dispatchTrim(_ targets: [Handler], toFraction fraction: Double) {
        let mainTargets = targets.filter(\.clearOnMainActor)
        let backgroundTargets = targets.filter { !$0.clearOnMainActor }
        for entry in backgroundTargets {
            entry.target?.trim(toByteFraction: fraction)
        }
        if !mainTargets.isEmpty {
            DispatchQueue.main.async {
                for entry in mainTargets {
                    entry.target?.trim(toByteFraction: fraction)
                }
            }
        }
    }
}

/// Safe pixel and dimension thresholds for substituting AppKit's default tiled `_NSViewBackingLayer`
/// with a plain single-texture `CALayer` (`RGBA8Uint`). Views exceeding these bounds stay on
/// AppKit's tiled backing layer so they never exceed Metal's 16,384 px texture cap or allocate
/// giant off-screen single bitmaps inside scroll containers.
enum PlainBackingLayerPolicy {
    /// Half of Metal's 16,384 px 2D texture dimension limit (4,096 pt at 2x Retina).
    static let maxSingleAxisPixels: CGFloat = 8_192
    /// 4M px * 4 B/px = 16 MB max RGBA8 backing store (1,048,576 pt^2 at 2x Retina).
    static let maxTotalPixels: CGFloat = 4_194_304
    /// UTF-16 length threshold above which `SelectableTextView` falls back to tiled backing storage.
    static let maxPlainLayerTextLength: Int = 4_096

    nonisolated static func canUsePlainLayer(
        size: CGSize,
        backingScale: CGFloat
    ) -> Bool {
        guard size.width.isFinite, size.height.isFinite else { return false }
        let safeScale = (backingScale.isFinite && backingScale > 0) ? backingScale : 2
        if size.width <= 0 || size.height <= 0 {
            return true
        }
        let pxWidth = size.width * safeScale
        let pxHeight = size.height * safeScale
        guard pxWidth <= maxSingleAxisPixels, pxHeight <= maxSingleAxisPixels else {
            return false
        }
        return (pxWidth * pxHeight) <= maxTotalPixels
    }
}

/// O(1) index-based doubly-linked-list LRU cache bounded by both entry count and estimated byte cost.
final class BoundedLRUCache<Key: Hashable, Value>: RenderCacheTrimmable, @unchecked Sendable {
    private struct Slot {
        var key: Key?
        var value: Value?
        var cost: Int = 0
        var prev: Int = -1
        var next: Int = -1
    }

    private let lock = NSLock()
    let maxEntries: Int
    let maxBytes: Int

    private var slots: [Slot] = []
    private var freeIndices: [Int] = []
    private var indexByKey: [Key: Int] = [:]
    private var head: Int = -1
    private var tail: Int = -1
    private var _count: Int = 0
    private var _totalBytes: Int = 0

    init(
        maxEntries: Int,
        maxBytes: Int,
        registerForMemoryPressure: Bool = true,
        clearOnMainActor: Bool = false,
        appearanceSensitive: Bool = false
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1, maxBytes)
        if registerForMemoryPressure {
            RenderCacheRegistry.shared.register(
                target: self,
                clearOnMainActor: clearOnMainActor,
                appearanceSensitive: appearanceSensitive
            )
        }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    var totalBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return _totalBytes
    }

    func get(_ key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = indexByKey[key] else { return nil }
        moveToHead(idx)
        return slots[idx].value
    }

    func set(_ value: Value, for key: Key, cost rawCost: Int = 64) {
        let cost = max(1, rawCost)
        guard cost <= maxBytes else {
            remove(key)
            return
        }
        lock.lock()
        defer { lock.unlock() }

        if let idx = indexByKey[key] {
            _totalBytes = max(0, _totalBytes - slots[idx].cost) + cost
            slots[idx].value = value
            slots[idx].cost = cost
            moveToHead(idx)
            evictIfNeeded()
            return
        }

        let idx: Int
        if let reused = freeIndices.popLast() {
            idx = reused
            slots[idx] = Slot(key: key, value: value, cost: cost, prev: -1, next: head)
        } else {
            idx = slots.count
            slots.append(Slot(key: key, value: value, cost: cost, prev: -1, next: head))
        }
        if head != -1 {
            slots[head].prev = idx
        } else {
            tail = idx
        }
        head = idx
        indexByKey[key] = idx
        _count += 1
        _totalBytes += cost
        evictIfNeeded()
    }

    @discardableResult
    func remove(_ key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = indexByKey.removeValue(forKey: key) else { return nil }
        let removed = slots[idx].value
        unlinkAndFree(idx)
        return removed
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        indexByKey.removeAll(keepingCapacity: false)
        slots.removeAll(keepingCapacity: false)
        freeIndices.removeAll(keepingCapacity: false)
        head = -1
        tail = -1
        _count = 0
        _totalBytes = 0
    }

    func trim(toByteFraction fraction: Double) {
        if fraction <= 0 {
            removeAll()
            return
        }
        let clamped = min(1.0, fraction)
        let targetBytes = Int(Double(maxBytes) * clamped)
        let targetEntries = max(0, Int(Double(maxEntries) * clamped))
        lock.lock()
        defer { lock.unlock() }
        while _count > targetEntries || _totalBytes > targetBytes {
            guard tail != -1 else { break }
            evictTail()
        }
    }

    private func moveToHead(_ idx: Int) {
        guard idx != head else { return }
        let p = slots[idx].prev
        let n = slots[idx].next
        if p != -1 { slots[p].next = n }
        if n != -1 { slots[n].prev = p } else { tail = p }
        slots[idx].prev = -1
        slots[idx].next = head
        if head != -1 { slots[head].prev = idx }
        head = idx
        if tail == -1 { tail = idx }
    }

    private func unlinkAndFree(_ idx: Int) {
        let p = slots[idx].prev
        let n = slots[idx].next
        if p != -1 { slots[p].next = n } else { head = n }
        if n != -1 { slots[n].prev = p } else { tail = p }
        _totalBytes = max(0, _totalBytes - slots[idx].cost)
        _count = max(0, _count - 1)
        slots[idx].key = nil
        slots[idx].value = nil
        slots[idx].cost = 0
        slots[idx].prev = -1
        slots[idx].next = -1
        freeIndices.append(idx)
    }

    private func evictTail() {
        let idx = tail
        guard idx != -1 else { return }
        if let key = slots[idx].key {
            indexByKey.removeValue(forKey: key)
        }
        unlinkAndFree(idx)
    }

    private func evictIfNeeded() {
        while _count > maxEntries || _totalBytes > maxBytes {
            guard tail != -1 else { break }
            evictTail()
        }
    }
}

// MARK: - AST & Parser

/// Alignment of a GFM table column.
enum MarkdownTableAlignment: String, Codable, Equatable, Hashable, Sendable {
    case leading
    case center
    case trailing
}

/// One item inside an ordered, unordered, or task list.
struct MarkdownListItem: Equatable, Hashable, Sendable {
    var text: String
    var isTask: Bool
    var isChecked: Bool
    var explicitNumber: Int?
    var children: [MarkdownBlock]

    init(
        text: String,
        isTask: Bool = false,
        isChecked: Bool = false,
        explicitNumber: Int? = nil,
        children: [MarkdownBlock] = []
    ) {
        self.text = text
        self.isTask = isTask
        self.isChecked = isChecked
        self.explicitNumber = explicitNumber
        self.children = children
    }
}

/// Classification of a line inside a fenced `diff` / `patch` code block.
enum MarkdownDiffLineKind: String, Codable, Equatable, Hashable, Sendable {
    case added
    case removed
    case hunkHeader
    case fileHeader
    case context
}

/// Classified line inside a diff code block.
struct MarkdownDiffLine: Equatable, Hashable, Sendable {
    var kind: MarkdownDiffLineKind
    var text: String
}

/// Parsed GFM block element.
enum MarkdownBlock: Equatable, Hashable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case blockquote(blocks: [MarkdownBlock])
    case list(ordered: Bool, startIndex: Int, items: [MarkdownListItem])
    case thematicBreak
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case codeBlock(lang: String?, code: String)
    case diffBlock(code: String)
}

/// Pure-Swift, zero-dependency GitHub Flavored Markdown block parser and streaming splitter.
enum MarkdownDocumentParser {
    // MARK: - Public Entry Points

    /// Parses a Markdown document into an ordered list of GFM blocks.
    static func parse(_ markdown: String, isStreaming: Bool = false) -> [MarkdownBlock] {
        parseDetailed(markdown, isStreaming: isStreaming).blocks
    }

    /// Parses a Markdown document and reports indices of top-level fenced code blocks that are still open (unclosed).
    static func parseDetailed(
        _ markdown: String,
        isStreaming: Bool = false,
        preserveLeadingWhitespace: Bool = false
    ) -> (blocks: [MarkdownBlock], openFenceBlockIndices: Set<Int>) {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let effectiveSource = isStreaming ? streamingVisibleMarkdown(normalized) : normalized
        guard !effectiveSource.isEmpty else { return ([], []) }

        // If `streamingVisibleMarkdown` stripped the active unfinished last line, the new last line
        // was definitely terminated by `\n` in `normalized`.
        let hasTrailingNewline = !isStreaming
            || normalized.hasSuffix("\n")
            || effectiveSource.utf8.count < normalized.utf8.count
        var visibleLines = effectiveSource.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var openFenceIndices: Set<Int> = []
        var blocks = parseLines(
            visibleLines,
            depth: 0,
            isStreaming: isStreaming,
            hasTrailingNewline: hasTrailingNewline,
            preserveLeadingWhitespace: preserveLeadingWhitespace,
            openFenceIndices: &openFenceIndices
        )

        // Second streaming gate (`heldTableRow`): if the document ends in an unformed text/list-body line
        // (and NOT an already-formed nested `.table` or fenced code block), withhold trailing `|`-prefixed lines
        // (and at most one trailing newline after them) so unformed table headers/delimiters never flash as raw pipes.
        if isStreaming, let lastBlock = blocks.last, endsInUnformedPipeCandidate(lastBlock) {
            var trimmedLines = visibleLines
            var trailingEmptyCount = 0
            while trimmedLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                trimmedLines.removeLast()
                trailingEmptyCount += 1
            }
            if trailingEmptyCount <= 1 {
                var removedPipeLine = false
                while let last = trimmedLines.last,
                      last.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    trimmedLines.removeLast()
                    removedPipeLine = true
                }
                if removedPipeLine {
                    visibleLines = trimmedLines
                    openFenceIndices.removeAll()
                    blocks = visibleLines.isEmpty
                        ? []
                        : parseLines(
                            visibleLines,
                            depth: 0,
                            isStreaming: true,
                            hasTrailingNewline: true,
                            preserveLeadingWhitespace: preserveLeadingWhitespace,
                            openFenceIndices: &openFenceIndices
                        )
                }
            }
        }

        return (blocks, openFenceIndices)
    }

    private static func endsInUnformedPipeCandidate(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .paragraph:
            return true
        case .blockquote(let inner):
            return inner.last.map(endsInUnformedPipeCandidate) ?? false
        case .list(_, _, let items):
            guard let lastItem = items.last else { return false }
            if lastItem.children.isEmpty {
                return true
            }
            return lastItem.children.last.map(endsInUnformedPipeCandidate) ?? false
        case .table, .codeBlock, .diffBlock, .heading, .thematicBreak:
            return false
        }
    }

    private static let streamingPrefixChars = Set("-=*+#>|_~:.)")
    private static let inlineOpeningPrefixChars = Set("*_~`[ \t")

    private static func isEmptyListPrefixCandidate(_ trimmed: String) -> Bool {
        guard let marker = parseListMarker(trimmed) else { return false }
        let content = marker.content.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let (_, _, taskBody) = extractTaskState(from: content)
        let effectiveBody = taskBody.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if effectiveBody.isEmpty {
            return true
        }
        return effectiveBody.count <= 8
            && effectiveBody.allSatisfy({ inlineOpeningPrefixChars.contains($0) })
    }

    private static func precedingOrderedListNumber(in lines: [String], before lastIndex: Int) -> Int? {
        guard lastIndex > 0 else { return nil }
        let targetIndent = leadingSpacesCount(lines[lastIndex])
        var idx = lastIndex - 1
        var sawUnindentedContent = false
        var nestedFenceClose: (char: Character, length: Int)? = nil

        while idx >= 0 {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            let lineIndent = leadingSpacesCount(line)

            if let closeFence = nestedFenceClose {
                if let openCandidate = fenceMarker(in: trimmed),
                   openCandidate.char == closeFence.char,
                   openCandidate.length >= closeFence.length {
                    nestedFenceClose = nil
                }
                idx -= 1
                continue
            }

            if trimmed.isEmpty {
                if sawUnindentedContent {
                    return nil
                }
                idx -= 1
                continue
            }

            if lineIndent > targetIndent,
               let closeCandidate = fenceMarker(in: trimmed),
               closeCandidate.info.isEmpty {
                nestedFenceClose = (closeCandidate.char, closeCandidate.length)
                idx -= 1
                continue
            }

            if let marker = parseListMarker(line) {
                if marker.indent > targetIndent {
                    idx -= 1
                    continue
                }
                if marker.indent == targetIndent {
                    return marker.ordered ? (marker.number ?? 1) : nil
                }
                return nil
            }

            if lineIndent <= targetIndent {
                if fenceMarker(in: line) != nil
                    || parseATXHeading(line) != nil
                    || isThematicBreak(trimmed)
                    || isBlockquoteLine(line)
                    || trimmed.hasPrefix("|")
                    || parseTableDelimiterRow(trimmed) != nil {
                    return nil
                }
                sawUnindentedContent = true
            }
            idx -= 1
        }
        return nil
    }

    private static func isTaskPrefixCandidate(_ trimmed: String) -> Bool {
        // Matches unfinished task-list prefixes such as `- [`, `- [ `, `- [x`, `* [`, `1. [`, `1) [x`
        // (without a closing `]`).
        guard !trimmed.contains("]") else { return false }
        var rest = Substring(trimmed)
        if let first = rest.first, first == "-" || first == "*" || first == "+" {
            rest = rest.dropFirst()
        } else {
            let digits = rest.prefix(while: { $0.isNumber })
            guard !digits.isEmpty else { return false }
            rest = rest.dropFirst(digits.count)
            guard let delim = rest.first, delim == "." || delim == ")" else { return false }
            rest = rest.dropFirst()
        }
        let spaces = rest.prefix(while: { $0 == " " || $0 == "\t" })
        guard !spaces.isEmpty else { return false }
        rest = rest.dropFirst(spaces.count)
        guard rest.first == "[" else { return false }
        let afterBracket = rest.dropFirst()
        return afterBracket.allSatisfy { $0 == " " || $0 == "\t" || $0 == "x" || $0 == "X" }
    }

    static func isIsolatedStreamingSyntaxPrefix(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        // Do not withhold plain numbers like "42" unless followed by "." or ")" as an ordered list prefix (e.g. "1.", "12)").
        if trimmed.allSatisfy({ $0.isNumber }) {
            return false
        }
        if trimmed.last == "." || trimmed.last == ")" {
            let head = trimmed.dropLast()
            if !head.isEmpty, head.allSatisfy({ $0.isNumber }) {
                return true
            }
        }
        if isTaskPrefixCandidate(trimmed) || isEmptyListPrefixCandidate(trimmed) {
            return true
        }
        return trimmed.contains(where: { streamingPrefixChars.contains($0) })
            && trimmed.allSatisfy({ streamingPrefixChars.contains($0) || $0 == " " || $0 == "\t" })
    }

    /// First streaming gate: outside open code fences, withhold an isolated trailing line
    /// made solely of Markdown block/table/list syntax prefix characters (e.g. `|`, `---`, `| -`, `1.`, `2. **`),
    /// as well as a bare trailing digit (e.g. `2`) immediately following an ordered list item.
    static func streamingVisibleMarkdown(_ normalized: String) -> String {
        guard !normalized.isEmpty else { return "" }
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return "" }

        var inFenceBeforeLast = false
        var fenceChar: Character = "`"
        var fenceLen = 0
        if lines.count > 1 {
            for idx in 0..<(lines.count - 1) {
                if let marker = fenceMarker(in: lines[idx]) {
                    if !inFenceBeforeLast {
                        inFenceBeforeLast = true
                        fenceChar = marker.char
                        fenceLen = marker.length
                    } else if marker.char == fenceChar && marker.length >= fenceLen && marker.info.isEmpty {
                        inFenceBeforeLast = false
                    }
                }
            }
        }

        if inFenceBeforeLast {
            return normalized
        }

        let lastLine = lines[lines.count - 1]
        let trimmedLast = lastLine.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let isOrderedContinuationDigits: Bool
        if !trimmedLast.isEmpty,
           trimmedLast.count <= 4,
           trimmedLast.allSatisfy({ $0.isNumber }),
           let prevNumber = precedingOrderedListNumber(in: lines, before: lines.count - 1) {
            let nextStr = String(prevNumber + 1)
            let sameStr = String(prevNumber)
            isOrderedContinuationDigits = nextStr.hasPrefix(trimmedLast) || sameStr.hasPrefix(trimmedLast)
        } else {
            isOrderedContinuationDigits = false
        }
        if isIsolatedStreamingSyntaxPrefix(trimmedLast) || isOrderedContinuationDigits {
            if lines.count == 1 {
                return ""
            }
            return lines.dropLast().joined(separator: "\n")
        }

        return normalized
    }

    /// Splits a streaming Markdown document into a stable completed prefix and a mutable trailing tail
    /// so completed earlier blocks stay cached across incremental streaming deltas.
    static func splitStreamingDocument(_ markdown: String) -> (completedPrefix: String, activeTail: String) {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return ("", "") }

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLength = 0
        var fenceStartLine = 0
        var lastStableBoundaryLine: Int? = nil

        for index in lines.indices {
            let line = lines[index]
            if let marker = fenceMarker(in: line) {
                if !inFence {
                    inFence = true
                    fenceChar = marker.char
                    fenceLength = marker.length
                    fenceStartLine = index
                } else if marker.char == fenceChar && marker.length >= fenceLength && marker.info.isEmpty {
                    inFence = false
                    lastStableBoundaryLine = index + 1
                }
                continue
            }
            if !inFence && line.trimmingCharacters(in: .whitespaces).isEmpty {
                // Only treat a blank line as a stable boundary if the previous line isn't part of a lazy list/quote continuation
                // or at least splits top-level blocks cleanly.
                if index > 0 {
                    lastStableBoundaryLine = index + 1
                }
            }
        }

        if inFence {
            guard fenceStartLine > 0 else {
                return ("", normalized)
            }
            let prefix = lines[..<fenceStartLine].joined(separator: "\n") + "\n"
            let tail = lines[fenceStartLine...].joined(separator: "\n")
            return (prefix, tail)
        }

        if let boundary = lastStableBoundaryLine, boundary > 0, boundary < lines.count {
            let prefix = lines[..<boundary].joined(separator: "\n") + "\n"
            let tail = lines[boundary...].joined(separator: "\n")
            return (prefix, tail)
        }

        return ("", normalized)
    }

    /// Maps a Markdown code fence language tag to DiffCode's `LanguageSpec`.
    static func languageSpec(forFenceLanguage tag: String?) -> LanguageSpec {
        LanguageSpec.detect(fenceTag: tag)
    }

    private final class DiffLineClassificationCache: @unchecked Sendable {
        static let shared = DiffLineClassificationCache()
        private let cache = BoundedLRUCache<String, [MarkdownDiffLine]>(
            maxEntries: 256,
            maxBytes: 2 * 1024 * 1024
        )

        func lines(for code: String) -> [MarkdownDiffLine] {
            if let hit = cache.get(code) {
                return hit
            }

            let normalized = code
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let result = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { raw in
                let line = String(raw)
                let kind: MarkdownDiffLineKind
                if line.hasPrefix("diff --git ") || line.hasPrefix("index ") || line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
                    kind = .fileHeader
                } else if line.hasPrefix("@@") {
                    kind = .hunkHeader
                } else if line.hasPrefix("+") {
                    kind = .added
                } else if line.hasPrefix("-") {
                    kind = .removed
                } else {
                    kind = .context
                }
                return MarkdownDiffLine(kind: kind, text: line)
            }

            cache.set(result, for: code, cost: max(128, code.utf8.count * 2 + result.count * 40))
            return result
        }
    }

    /// Classifies each line of a unified diff / patch snippet (cached across re-mounts).
    static func classifyDiffLines(_ code: String) -> [MarkdownDiffLine] {
        DiffLineClassificationCache.shared.lines(for: code)
    }

    private final class LinkRewriteCache: @unchecked Sendable {
        static let shared = LinkRewriteCache()

        private struct RewrittenEntry {
            let text: String
            let at: CFAbsoluteTime
            let generation: UInt64
            let checkedDisk: Bool
        }

        private struct FileExistsEntry {
            let exists: Bool
            let at: CFAbsoluteTime
            let generation: UInt64
        }

        private let generationLock = NSLock()
        private var _generation: UInt64 = 1
        private let inlineLinkCache = BoundedLRUCache<String, RewrittenEntry>(
            maxEntries: 4096,
            maxBytes: 6 * 1024 * 1024
        )
        private let fileExistsCache = BoundedLRUCache<String, FileExistsEntry>(
            maxEntries: 4096,
            maxBytes: 512 * 1024
        )
        private let ttl: CFAbsoluteTime = 300.0

        private var currentGeneration: UInt64 {
            generationLock.lock()
            let g = _generation
            generationLock.unlock()
            return g
        }

        func invalidate() {
            generationLock.lock()
            _generation &+= 1
            generationLock.unlock()
            inlineLinkCache.removeAll()
            fileExistsCache.removeAll()
        }

        func rewrite(in text: String, repoRootPath: String?) -> String {
            guard let repoRootPath, !repoRootPath.isEmpty else { return text }
            guard text.contains(".") || text.contains("/") else { return text }

            let now = CFAbsoluteTimeGetCurrent()
            let gen = currentGeneration
            let cacheKey = "\(repoRootPath)\0\(text)"

            if let hit = inlineLinkCache.get(cacheKey),
               hit.generation == gen,
               (!hit.checkedDisk || (now - hit.at) < ttl) {
                return hit.text
            }

            var checkedDisk = false
            let rewritten = MarkdownDocumentParser.rewriteRepoPathLinks(in: text, repoRootPath: repoRootPath) { path in
                checkedDisk = true
                if let cached = fileExistsCache.get(path),
                   cached.generation == gen,
                   (now - cached.at) < ttl {
                    return cached.exists
                }
                let exists = FileManager.default.fileExists(atPath: path)
                fileExistsCache.set(
                    FileExistsEntry(exists: exists, at: now, generation: gen),
                    for: path,
                    cost: max(64, path.utf8.count + 32)
                )
                return exists
            }

            inlineLinkCache.set(
                RewrittenEntry(text: rewritten, at: now, generation: gen, checkedDisk: checkedDisk),
                for: cacheKey,
                cost: max(128, cacheKey.utf8.count + rewritten.utf8.count)
            )
            return rewritten
        }

        /// Non-blocking main-thread lookup: never performs synchronous `stat()` / `FileManager.fileExists`.
        /// Returns `(text, needsAsyncResolve)` so SwiftUI views can backfill asynchronously on cache miss.
        func rewriteNonBlocking(in text: String, repoRootPath: String?) -> (text: String, needsAsyncResolve: Bool) {
            guard let repoRootPath, !repoRootPath.isEmpty else { return (text, false) }
            guard text.contains(".") || text.contains("/") else { return (text, false) }

            let now = CFAbsoluteTimeGetCurrent()
            let gen = currentGeneration
            let cacheKey = "\(repoRootPath)\0\(text)"

            if let hit = inlineLinkCache.get(cacheKey),
               hit.generation == gen,
               (!hit.checkedDisk || (now - hit.at) < ttl) {
                return (hit.text, false)
            }

            var hadCacheMiss = false
            var checkedDisk = false
            let bestEffort = MarkdownDocumentParser.rewriteRepoPathLinks(in: text, repoRootPath: repoRootPath) { path in
                checkedDisk = true
                if let cached = fileExistsCache.get(path),
                   cached.generation == gen,
                   (now - cached.at) < ttl {
                    return cached.exists
                }
                hadCacheMiss = true
                return false
            }

            if !hadCacheMiss {
                inlineLinkCache.set(
                    RewrittenEntry(text: bestEffort, at: now, generation: gen, checkedDisk: checkedDisk),
                    for: cacheKey,
                    cost: max(128, cacheKey.utf8.count + bestEffort.utf8.count)
                )
            }
            return (bestEffort, hadCacheMiss)
        }
    }

    static func invalidateLinkRewriteCache() {
        LinkRewriteCache.shared.invalidate()
    }

    /// Cached thread-safe fast-path around `rewriteRepoPathLinks` eliminating repeated regex scans and `stat()` syscalls during thread switches and background prewarming.
    static func rewriteRepoPathLinksCached(in text: String, repoRootPath: String?) -> String {
        LinkRewriteCache.shared.rewrite(in: text, repoRootPath: repoRootPath)
    }

    /// Main-thread-safe non-blocking lookup around `rewriteRepoPathLinks` that never touches the filesystem synchronously.
    static func rewriteRepoPathLinksNonBlocking(in text: String, repoRootPath: String?) -> (text: String, needsAsyncResolve: Bool) {
        LinkRewriteCache.shared.rewriteNonBlocking(in: text, repoRootPath: repoRootPath)
    }

    /// Rewrites inline-code and bare repo file path tokens (e.g. `` `Sources/Dif/App/Store.swift:404` `` or
    /// `path/to/file.swift:12:4` or `path/to/file.swift#L12`) into clickable `file:///...#L...` markdown links when resolved.
    static func rewriteRepoPathLinks(
        in text: String,
        repoRootPath: String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String {
        guard let repoRootPath, !repoRootPath.isEmpty else { return text }

        // First rewrite inline code spans (`path[:line[:col]]`) unless they sit inside `[...](...)`.
        var result = rewriteInlineCodePaths(in: text, repoRootPath: repoRootPath, fileExists: fileExists)
        // Then rewrite bare path tokens outside markdown links `[...](...)`, URLs, and inline code spans.
        result = rewriteBarePaths(in: result, repoRootPath: repoRootPath, fileExists: fileExists)
        return result
    }

    /// Shared exact-run-length backtick code-span scanner (CommonMark compliant: `` ` `` only closes on exact length 1, not `` `` ``).
    static func advancePastCodeSpan(in text: String, from start: String.Index) -> String.Index {
        var tickEnd = start
        var tickCount = 0
        while tickEnd < text.endIndex, text[tickEnd] == "`" {
            tickCount += 1
            tickEnd = text.index(after: tickEnd)
        }
        var search = tickEnd
        while search < text.endIndex {
            if text[search] == "`" {
                var runEnd = search
                var runCount = 0
                while runEnd < text.endIndex, text[runEnd] == "`" {
                    runCount += 1
                    runEnd = text.index(after: runEnd)
                }
                if runCount == tickCount {
                    return runEnd
                }
                search = runEnd
            } else {
                search = text.index(after: search)
            }
        }
        return tickEnd
    }

    /// Shared balanced link-destination scanner starting at the opening `(` of `](...)`.
    static func advancePastLinkDestination(in text: String, fromOpenParen openParen: String.Index) -> String.Index {
        var urlCursor = text.index(after: openParen)
        var depth = 1
        var escaped = false
        while urlCursor < text.endIndex, depth > 0 {
            let uCh = text[urlCursor]
            if escaped {
                escaped = false
            } else if uCh == "\\" {
                escaped = true
            } else if uCh == "(" {
                depth += 1
            } else if uCh == ")" {
                depth -= 1
            }
            urlCursor = text.index(after: urlCursor)
        }
        return urlCursor
    }

    /// Zero-allocation UTF-8 scan checking whether `text` contains `<br` (case-insensitive) before walking characters.
    private static func containsLikelyHTMLBreak(_ text: String) -> Bool {
        let utf8 = text.utf8
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            if utf8[idx] == 0x3C { // '<'
                let i1 = utf8.index(after: idx)
                if i1 < utf8.endIndex {
                    let b1 = utf8[i1]
                    if b1 == 0x62 || b1 == 0x42 { // 'b' or 'B'
                        let i2 = utf8.index(after: i1)
                        if i2 < utf8.endIndex {
                            let b2 = utf8[i2]
                            if b2 == 0x72 || b2 == 0x52 { // 'r' or 'R'
                                return true
                            }
                        }
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    /// Converts unescaped `<br>` / `<br/>` / `<br />` HTML line breaks into `\n` outside inline code spans
    /// and Markdown link URLs so GFM table cells and prose wrap onto separate lines instead of showing `<br>`.
    static func normalizeInlineHTMLBreaks(in text: String) -> String {
        guard containsLikelyHTMLBreak(text) else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]

            // Preserve backslash-escaped characters verbatim (e.g. `\<br>`).
            if ch == "\\" {
                let next = text.index(after: index)
                output.append(ch)
                if next < text.endIndex {
                    output.append(text[next])
                    index = text.index(after: next)
                } else {
                    index = next
                }
                continue
            }

            // Preserve inline code spans (`...` / ``...``) untouched with exact backtick run matching.
            if ch == "`" {
                let end = advancePastCodeSpan(in: text, from: index)
                output.append(contentsOf: text[index..<end])
                index = end
                continue
            }

            // Preserve Markdown link destinations `](...)` untouched.
            if ch == "]",
               case let afterBracket = text.index(after: index),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                let cursor = advancePastLinkDestination(in: text, fromOpenParen: afterBracket)
                output.append(contentsOf: text[index..<cursor])
                index = cursor
                continue
            }

            if ch == "<", let brEnd = matchInlineHTMLBreak(in: text, from: index) {
                while let last = output.last, last == " " || last == "\t" {
                    output.removeLast()
                }
                output.append("\n")
                var after = brEnd
                while after < text.endIndex, text[after] == " " || text[after] == "\t" {
                    after = text.index(after: after)
                }
                index = after
                continue
            }

            output.append(ch)
            index = text.index(after: index)
        }
        return output
    }

    private static func matchInlineHTMLBreak(in text: String, from start: String.Index) -> String.Index? {
        guard start < text.endIndex, text[start] == "<" else { return nil }
        var cursor = text.index(after: start)
        guard cursor < text.endIndex, text[cursor] == "b" || text[cursor] == "B" else { return nil }
        cursor = text.index(after: cursor)
        guard cursor < text.endIndex, text[cursor] == "r" || text[cursor] == "R" else { return nil }
        cursor = text.index(after: cursor)
        while cursor < text.endIndex, text[cursor] == " " || text[cursor] == "\t" {
            cursor = text.index(after: cursor)
        }
        if cursor < text.endIndex, text[cursor] == "/" {
            cursor = text.index(after: cursor)
            while cursor < text.endIndex, text[cursor] == " " || text[cursor] == "\t" {
                cursor = text.index(after: cursor)
            }
        }
        guard cursor < text.endIndex, text[cursor] == ">" else { return nil }
        return text.index(after: cursor)
    }

    // MARK: - Block Parsing Internals

    private static let maxNestingDepth = 32

    private static func parseLines(
        _ lines: [String],
        depth: Int = 0,
        isStreaming: Bool = false,
        hasTrailingNewline: Bool = true,
        preserveLeadingWhitespace: Bool = false,
        openFenceIndices: inout Set<Int>
    ) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = fenceMarker(in: line) {
                var body: [String] = []
                var didCloseFence = false
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if let close = fenceMarker(in: candidate),
                       close.char == fence.char,
                       close.length >= fence.length,
                       close.info.isEmpty {
                        didCloseFence = true
                        index += 1
                        break
                    }
                    body.append(candidate)
                    index += 1
                }
                let code = body.joined(separator: "\n")
                let lang = fence.info.isEmpty ? nil : fence.info
                if let lang, ["diff", "patch"].contains(lang.lowercased()) {
                    blocks.append(.diffBlock(code: code))
                } else {
                    if !didCloseFence {
                        openFenceIndices.insert(blocks.count)
                    }
                    blocks.append(.codeBlock(lang: lang, code: code))
                }
                continue
            }

            // 2. ATX Heading (# ... ######)
            if let heading = parseATXHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // 3. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            // 4. Blockquote (>)
            if isBlockquoteLine(line) {
                var quoteLines: [String] = []
                while index < lines.count {
                    let current = lines[index]
                    if isBlockquoteLine(current) {
                        quoteLines.append(stripBlockquotePrefix(current))
                        index += 1
                    } else if !current.trimmingCharacters(in: .whitespaces).isEmpty,
                              !startsNewBlock(lines, at: index, isStreaming: isStreaming),
                              !quoteLines.isEmpty {
                        quoteLines.append(current)
                        index += 1
                    } else {
                        break
                    }
                }
                let innerBlocks: [MarkdownBlock]
                var hasNestedTrailingOpenFence = false
                if depth + 1 >= maxNestingDepth {
                    let flatText = quoteLines
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    innerBlocks = flatText.isEmpty ? [] : [.paragraph(text: flatText)]
                } else {
                    var nestedOpenFences: Set<Int> = []
                    let nestedHasNewline = hasTrailingNewline || index < lines.count
                    innerBlocks = parseLines(
                        quoteLines,
                        depth: depth + 1,
                        isStreaming: isStreaming,
                        hasTrailingNewline: nestedHasNewline,
                        preserveLeadingWhitespace: preserveLeadingWhitespace,
                        openFenceIndices: &nestedOpenFences
                    )
                    let onlyBlankLinesRemain = lines[index...].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
                    if !innerBlocks.isEmpty, nestedOpenFences.contains(innerBlocks.count - 1), onlyBlankLinesRemain {
                        hasNestedTrailingOpenFence = true
                    }
                }
                if hasNestedTrailingOpenFence {
                    openFenceIndices.insert(blocks.count)
                }
                blocks.append(.blockquote(blocks: innerBlocks))
                continue
            }

            // 5. GFM Table (header + delimiter row with strictly matching column count)
            if let tableStart = parseTableStart(lines, at: index, isStreaming: isStreaming) {
                let headers = tableStart.headers
                let alignments = tableStart.alignments
                let columnCount = headers.count
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let rowLine = lines[index]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || startsNewBlock(lines, at: index, isStreaming: isStreaming) {
                        break
                    }
                    if isStreaming && index == lines.count - 1 && !hasTrailingNewline {
                        // Withhold the active unfinished trailing table row (even if it already starts with `|`)
                        // until `\n` arrives so half-written cells never flicker or resize table columns mid-line.
                        index += 1
                        break
                    }
                    if !rowTrimmed.contains("|") {
                        break
                    }
                    if let cells = parseTableRow(rowLine) {
                        rows.append(padRow(cells, to: columnCount))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.table(headers: headers, alignments: alignments, rows: rows))
                continue
            }

            // 6. Ordered or Unordered List (including task lists & nested lists)
            if let firstMarker = parseListMarker(line) {
                let isOrdered = firstMarker.ordered
                let startIndex = firstMarker.number ?? 1
                var items: [MarkdownListItem] = []
                var listHasTrailingOpenFence = false

                while index < lines.count {
                    guard let marker = parseListMarker(lines[index]), marker.ordered == isOrdered else {
                        break
                    }
                    let baseIndent = marker.indent
                    var itemLines: [String] = [marker.content]
                    var nestedLines: [String] = []
                    index += 1

                    while index < lines.count {
                        let nextLine = lines[index]
                        let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)

                        if nextTrimmed.isEmpty {
                            // Peek ahead: if the next non-empty line is indented beyond baseIndent or is another item of same list
                            var peek = index + 1
                            while peek < lines.count && lines[peek].trimmingCharacters(in: .whitespaces).isEmpty {
                                peek += 1
                            }
                            if peek < lines.count,
                               let nextMarker = parseListMarker(lines[peek]),
                               nextMarker.indent <= baseIndent,
                               nextMarker.ordered == isOrdered {
                                index = peek
                                break
                            }
                            if peek < lines.count && leadingSpacesCount(lines[peek]) > baseIndent {
                                nestedLines.append("")
                                index += 1
                                continue
                            }
                            break
                        }

                        if let nextMarker = parseListMarker(nextLine) {
                            if nextMarker.indent <= baseIndent {
                                break
                            }
                            nestedLines.append(deindent(nextLine, by: baseIndent + 2))
                            index += 1
                            continue
                        }

                        let indent = leadingSpacesCount(nextLine)
                        let deindented = deindent(nextLine, by: baseIndent + 2)
                        let startsIndentedChildBlock = indent > baseIndent
                            && (fenceMarker(in: deindented) != nil
                                || isBlockquoteLine(deindented)
                                || parseTableStart(lines, at: index, isStreaming: isStreaming) != nil)
                        if indent > baseIndent && (!nestedLines.isEmpty || startsIndentedChildBlock) {
                            nestedLines.append(deindented)
                            index += 1
                            continue
                        }
                        if startsNewBlock(lines, at: index, isStreaming: isStreaming) && indent <= baseIndent {
                            break
                        }
                        if nestedLines.isEmpty {
                            itemLines.append(nextTrimmed)
                        } else {
                            nestedLines.append(deindented)
                        }
                        index += 1
                    }

                    let joined = itemLines.joined(separator: "\n")
                    let (isTask, isChecked, cleanText) = extractTaskState(from: joined)
                    let children: [MarkdownBlock]
                    var itemHasTrailingOpenFence = false
                    if nestedLines.isEmpty {
                        children = []
                    } else if depth + 1 >= maxNestingDepth {
                        let flatText = nestedLines
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                            .joined(separator: "\n")
                        children = flatText.isEmpty ? [] : [.paragraph(text: flatText)]
                    } else {
                        var nestedOpenFences: Set<Int> = []
                        let nestedHasNewline = hasTrailingNewline || index < lines.count
                        children = parseLines(
                            nestedLines,
                            depth: depth + 1,
                            isStreaming: isStreaming,
                            hasTrailingNewline: nestedHasNewline,
                            preserveLeadingWhitespace: preserveLeadingWhitespace,
                            openFenceIndices: &nestedOpenFences
                        )
                        let onlyBlankLinesRemain = lines[index...].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
                        if !children.isEmpty, nestedOpenFences.contains(children.count - 1), onlyBlankLinesRemain {
                            itemHasTrailingOpenFence = true
                        }
                    }
                    items.append(MarkdownListItem(
                        text: cleanText,
                        isTask: isTask,
                        isChecked: isChecked,
                        explicitNumber: isOrdered ? marker.number : nil,
                        children: children
                    ))
                    if itemHasTrailingOpenFence {
                        listHasTrailingOpenFence = true
                    }

                    if index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                }

                if listHasTrailingOpenFence {
                    openFenceIndices.insert(blocks.count)
                }
                blocks.append(.list(ordered: isOrdered, startIndex: startIndex, items: items))
                continue
            }

            // 7. Paragraph (with optional Setext heading underline)
            var paragraphLines: [String] = [line]
            index += 1
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty {
                    break
                }
                if paragraphLines.count == 1, let setextLevel = parseSetextUnderline(candidateTrimmed) {
                    let headingText = paragraphLines[0].trimmingCharacters(in: .whitespaces)
                    blocks.append(.heading(level: setextLevel, text: headingText))
                    paragraphLines.removeAll()
                    index += 1
                    break
                }
                if startsNewBlock(lines, at: index, isStreaming: isStreaming) {
                    break
                }
                paragraphLines.append(candidate)
                index += 1
            }

            if !paragraphLines.isEmpty {
                let text: String
                if preserveLeadingWhitespace {
                    text = paragraphLines
                        .map { line -> String in
                            var end = line.endIndex
                            while end > line.startIndex {
                                let prev = line.index(before: end)
                                if line[prev] == " " || line[prev] == "\t" {
                                    end = prev
                                } else {
                                    break
                                }
                            }
                            return String(line[..<end])
                        }
                        .joined(separator: "\n")
                } else {
                    text = paragraphLines
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .joined(separator: "\n")
                }
                blocks.append(.paragraph(text: text))
            }
        }

        return blocks
    }

    private struct FenceInfo {
        let char: Character
        let length: Int
        let info: String
    }

    private static func fenceMarker(in line: String) -> FenceInfo? {
        let trimmed = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmed.count
        guard leadingSpaces <= 3, let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        // Backtick info strings cannot contain backticks (CommonMark)
        if first == "`" && rest.contains("`") {
            return nil
        }
        return FenceInfo(char: first, length: count, info: rest)
    }

    private static func parseATXHeading(_ line: String) -> (level: Int, text: String)? {
        let noLeading = line.drop(while: { $0 == " " })
        guard line.count - noLeading.count <= 3 else { return nil }
        var level = 0
        for ch in noLeading {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let afterHashes = noLeading.dropFirst(level)
        guard afterHashes.isEmpty || afterHashes.first == " " || afterHashes.first == "\t" else {
            return nil
        }
        var text = String(afterHashes).trimmingCharacters(in: .whitespaces)
        var stripped = text[...]
        while stripped.last == "#" {
            stripped = stripped.dropLast()
        }
        if stripped.count < text.count,
           stripped.isEmpty || stripped.last == " " || stripped.last == "\t" {
            text = String(stripped).trimmingCharacters(in: .whitespaces)
        }
        return (level, text)
    }

    private static func parseSetextUnderline(_ trimmed: String) -> Int? {
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.allSatisfy({ $0 == "-" }) && trimmed.count >= 2 { return 2 }
        return nil
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isBlockquoteLine(_ line: String) -> Bool {
        let dropped = line.drop(while: { $0 == " " })
        return line.count - dropped.count <= 3 && dropped.first == ">"
    }

    private static func stripBlockquotePrefix(_ line: String) -> String {
        let dropped = line.drop(while: { $0 == " " })
        guard dropped.first == ">" else { return line }
        let after = dropped.dropFirst()
        if after.first == " " { return String(after.dropFirst()) }
        return String(after)
    }

    private struct ListMarker {
        let indent: Int
        let ordered: Bool
        let number: Int?
        let content: String
    }

    private static func leadingSpacesCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func deindent(_ line: String, by spaces: Int) -> String {
        var remaining = spaces
        var idx = line.startIndex
        while idx < line.endIndex && remaining > 0 {
            if line[idx] == " " {
                remaining -= 1
                idx = line.index(after: idx)
            } else if line[idx] == "\t" {
                remaining = max(0, remaining - 2)
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        return String(line[idx...])
    }

    private static func parseListMarker(_ line: String) -> ListMarker? {
        let indent = leadingSpacesCount(line)
        let dropped = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = dropped.first else { return nil }

        if (first == "-" || first == "*" || first == "+") {
            let after = dropped.dropFirst()
            guard after.first == " " || after.first == "\t" else { return nil }
            let content = String(after.drop(while: { $0 == " " || $0 == "\t" }))
            return ListMarker(indent: indent, ordered: false, number: nil, content: content)
        }

        if first.isNumber {
            var digits = ""
            var cursor = dropped.startIndex
            while cursor < dropped.endIndex, dropped[cursor].isNumber, digits.count < 9 {
                digits.append(dropped[cursor])
                cursor = dropped.index(after: cursor)
            }
            guard !digits.isEmpty, cursor < dropped.endIndex else { return nil }
            let sep = dropped[cursor]
            guard sep == "." || sep == ")" else { return nil }
            let afterSep = dropped.index(after: cursor)
            guard afterSep < dropped.endIndex, dropped[afterSep] == " " || dropped[afterSep] == "\t" else {
                return nil
            }
            let content = String(dropped[afterSep...].drop(while: { $0 == " " || $0 == "\t" }))
            return ListMarker(indent: indent, ordered: true, number: Int(digits), content: content)
        }

        return nil
    }

    private static func extractTaskState(from text: String) -> (isTask: Bool, isChecked: Bool, cleanText: String) {
        if text.hasPrefix("[ ] ") || text == "[ ]" {
            return (true, false, String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces))
        }
        if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") || text == "[x]" || text == "[X]" {
            return (true, true, String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces))
        }
        return (false, false, text)
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var body = trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") && !body.hasSuffix("\\|") { body.removeLast() }

        var cells: [String] = []
        var current = ""
        var escaped = false
        var inCode = false

        for ch in body {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                current.append(ch)
                continue
            }
            if ch == "`" {
                inCode.toggle()
                current.append(ch)
                continue
            }
            if ch == "|" && !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current.removeAll()
                continue
            }
            current.append(ch)
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseTableDelimiterRow(
        _ line: String,
        allowTrailingEmptyCell: Bool = false
    ) -> [MarkdownTableAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return nil }
        guard var cells = parseTableRow(trimmed), !cells.isEmpty else { return nil }
        if allowTrailingEmptyCell {
            while cells.count > 1 && cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                cells.removeLast()
            }
        }

        var alignments: [MarkdownTableAlignment] = []
        for rawCell in cells {
            let cell = rawCell.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let leadingColon = cell.hasPrefix(":")
            let trailingColon = cell.hasSuffix(":")
            var middle = Substring(cell)
            if leadingColon { middle = middle.dropFirst() }
            if trailingColon && !middle.isEmpty { middle = middle.dropLast() }
            guard !middle.isEmpty, middle.allSatisfy({ $0 == "-" }) else { return nil }

            if leadingColon && trailingColon {
                alignments.append(.center)
            } else if trailingColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func padRow(_ row: [String], to count: Int) -> [String] {
        if row.count >= count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }

    private static func parseTableStart(
        _ lines: [String],
        at index: Int,
        isStreaming: Bool = false
    ) -> (headers: [String], alignments: [MarkdownTableAlignment])? {
        guard index + 1 < lines.count,
              let headers = parseTableRow(lines[index]),
              !headers.isEmpty,
              let alignments = parseTableDelimiterRow(
                  lines[index + 1],
                  allowTrailingEmptyCell: isStreaming && (index + 1 == lines.count - 1)
              ),
              alignments.count == headers.count else {
            return nil
        }
        return (headers, alignments)
    }

    private static func startsNewBlock(
        _ lines: [String],
        at index: Int,
        isStreaming: Bool = false
    ) -> Bool {
        let line = lines[index]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if fenceMarker(in: line) != nil { return true }
        if parseATXHeading(line) != nil { return true }
        if isThematicBreak(trimmed) { return true }
        if isBlockquoteLine(line) { return true }
        if parseListMarker(line) != nil { return true }
        return parseTableStart(lines, at: index, isStreaming: isStreaming) != nil
    }

    // MARK: - Path & DiffCode Link Rewriting

    private static let inlineCodeRegex = try! NSRegularExpression(pattern: "`([^`\n]+)`", options: [])
    private static let barePathRegex = try! NSRegularExpression(
        pattern: #"(?<![\w:/(\[`])((?:\./|\../|/)?[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)*\.[A-Za-z0-9]{1,10})(?::(\d+)(?::(\d+)|-\d+)?|#[Ll]?(\d+)(?:(?::\d+|[Cc]\d+))?(?:-[Ll]?\d+(?:(?::\d+|[Cc]\d+))?)?)?(?![\w/\-`]|\.\w)"#,
        options: []
    )
    private static let markdownLinkRegex = try! NSRegularExpression(
        pattern: #"\[[^\]]*\]\([^)]+\)|`[^`\n]+`|(?:https?|file)://[^\s)>]+"#,
        options: []
    )

    private static func rewriteInlineCodePaths(
        in text: String,
        repoRootPath: String,
        fileExists: (String) -> Bool
    ) -> String {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = inlineCodeRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        // Skip inline code already wrapped inside a markdown link `[`...`](...)`.
        let linkMatches = markdownLinkRegex.matches(in: text, options: [], range: fullRange)

        var output = text
        for match in matches.reversed() {
            let fullMatchRange = match.range
            let innerRange = match.range(at: 1)
            let insideExistingLink = linkMatches.contains { link in
                let linkStr = ns.substring(with: link.range)
                return linkStr.hasPrefix("[") && NSIntersectionRange(link.range, fullMatchRange).length == fullMatchRange.length
            }
            if insideExistingLink { continue }

            let candidate = ns.substring(with: innerRange).trimmingCharacters(in: .whitespaces)
            guard let url = resolveRepoLinkURL(candidate: candidate, repoRootPath: repoRootPath, fileExists: fileExists) else {
                continue
            }
            let escapedLabel = candidate.replacingOccurrences(of: "]", with: "\\]")
            let replacement = "[`\(escapedLabel)`](\(url.absoluteString))"
            if let swiftRange = Range(fullMatchRange, in: output) {
                output.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return output
    }

    private static func rewriteBarePaths(
        in text: String,
        repoRootPath: String,
        fileExists: (String) -> Bool
    ) -> String {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let protectedRanges = markdownLinkRegex.matches(in: text, options: [], range: fullRange).map(\.range)
        let matches = barePathRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        var output = text
        for match in matches.reversed() {
            let range = match.range
            if protectedRanges.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                continue
            }
            let rawToken = ns.substring(with: range)
            guard let url = resolveRepoLinkURL(candidate: rawToken, repoRootPath: repoRootPath, fileExists: fileExists) else {
                continue
            }
            let replacement = "[\(rawToken)](\(url.absoluteString))"
            if let swiftRange = Range(range, in: output) {
                output.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return output
    }

    private static func resolveRepoLinkURL(
        candidate: String,
        repoRootPath: String,
        fileExists: (String) -> Bool
    ) -> URL? {
        guard !candidate.isEmpty,
              !candidate.contains(" "),
              !candidate.contains("://") else { return nil }

        let (pathPart, line, endLine, column) = splitPathAndLineColumn(candidate)
        guard !pathPart.isEmpty, pathPart.contains(".") || pathPart.contains("/") else { return nil }

        let resolvedPath: String
        if pathPart.hasPrefix("/") {
            resolvedPath = pathPart
        } else {
            let cleaned = pathPart.hasPrefix("./") ? String(pathPart.dropFirst(2)) : pathPart
            resolvedPath = (repoRootPath as NSString).appendingPathComponent(cleaned)
        }

        guard fileExists(resolvedPath) else { return nil }
        return ExternalOpenParser.makeFileURL(
            path: resolvedPath,
            line: line,
            endLine: endLine,
            column: column
        )
    }

    private static func splitPathAndLineColumn(_ token: String) -> (path: String, line: Int?, endLine: Int?, column: Int?) {
        if let hashIdx = token.lastIndex(of: "#") {
            let base = String(token[..<hashIdx])
            let frag = String(token[token.index(after: hashIdx)...])
            let (line, endLine, col0) = ExternalOpenParser.parseLineAndColumnSpec(frag)
            if !base.isEmpty, let line {
                return (base, line, endLine, col0.map { $0 + 1 })
            }
        }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return (token, nil, nil, nil) }
        let lastPart = String(parts[parts.count - 1])
        if lastPart.contains("-") {
            let rangeParts = lastPart.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            if rangeParts.count == 2 {
                var a = String(rangeParts[0])
                var b = String(rangeParts[1])
                if a.hasPrefix("L") || a.hasPrefix("l") { a.removeFirst() }
                if b.hasPrefix("L") || b.hasPrefix("l") { b.removeFirst() }
                if let start = Int(a), start >= 1, let end = Int(b), end > start {
                    let path = parts[..<(parts.count - 1)].joined(separator: ":")
                    return (path, start, end, nil)
                }
            }
        }
        if parts.count >= 3,
           let line = Int(parts[parts.count - 2]), line >= 1,
           let col = Int(parts[parts.count - 1]), col >= 1 {
            let path = parts[..<(parts.count - 2)].joined(separator: ":")
            return (path, line, nil, col)
        }
        if let line = Int(lastPart), line >= 1 {
            let path = parts[..<(parts.count - 1)].joined(separator: ":")
            return (path, line, nil, nil)
        }
        return (token, nil, nil, nil)
    }
    static func isBlockquoteOrListStart(_ line: String) -> Bool {
        isBlockquoteLine(line) || parseListMarker(line) != nil
    }

    static func leadingIndentSpaces(_ line: String) -> Int {
        leadingSpacesCount(line)
    }

    static func parseFenceMarkerInfo(in line: String) -> (char: Character, length: Int, info: String)? {
        guard let marker = fenceMarker(in: line) else { return nil }
        return (marker.char, marker.length, marker.info)
    }
}

// MARK: - Incremental Streaming Block Parser Cursor

/// O(new bytes) incremental Markdown streaming cursor that commits closed top-level blocks once
/// without re-scanning committed prefixes or polluting the global `MarkdownBlockCache`.
final class MarkdownStreamingParserCursor {
    private var lastRawMarkdown: String = ""
    private var committedUTF8Offset: Int = 0
    private var lastTailWasStreaming: Bool = false
    private(set) var committedBlocks: [MarkdownBlock] = []
    private(set) var tailBlocks: [MarkdownBlock] = []
    private(set) var tailOpenFenceIndices: Set<Int> = []

    func reset() {
        lastRawMarkdown = ""
        committedUTF8Offset = 0
        lastTailWasStreaming = false
        committedBlocks.removeAll(keepingCapacity: false)
        tailBlocks.removeAll(keepingCapacity: false)
        tailOpenFenceIndices.removeAll(keepingCapacity: false)
    }

    func update(with markdown: String, isStreaming: Bool = true) -> (committed: [MarkdownBlock], tail: [MarkdownBlock]) {
        if markdown == lastRawMarkdown && isStreaming == lastTailWasStreaming {
            return (committedBlocks, tailBlocks)
        }
        guard !markdown.isEmpty else {
            reset()
            return ([], [])
        }
        if !lastRawMarkdown.isEmpty && !markdown.hasPrefix(lastRawMarkdown) {
            reset()
        }

        let utf8 = markdown.utf8
        if committedUTF8Offset > utf8.count {
            reset()
        }

        let tailStart = utf8.index(markdown.startIndex, offsetBy: committedUTF8Offset)
        var lineStart = tailStart
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0
        var sawListOrQuote = false
        var sawNonBlankInChunk = false
        var pendingBlankCommitIndex: String.Index? = nil
        var bestCommitIndex: String.Index? = nil

        while lineStart < markdown.endIndex {
            var lineEnd = lineStart
            var hasNewline = false
            while lineEnd < markdown.endIndex {
                if markdown[lineEnd] == "\n" {
                    hasNewline = true
                    break
                }
                lineEnd = markdown.index(after: lineEnd)
            }
            let nextLineStart = hasNewline ? markdown.index(after: lineEnd) : markdown.endIndex
            var rawLine = String(markdown[lineStart..<lineEnd])
            if rawLine.hasSuffix("\r") {
                rawLine.removeLast()
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if let marker = MarkdownDocumentParser.parseFenceMarkerInfo(in: rawLine) {
                if !inFence {
                    if let pending = pendingBlankCommitIndex {
                        bestCommitIndex = pending
                        pendingBlankCommitIndex = nil
                        sawListOrQuote = false
                        sawNonBlankInChunk = false
                    } else if sawNonBlankInChunk && !sawListOrQuote && lineStart > tailStart {
                        bestCommitIndex = lineStart
                        sawNonBlankInChunk = false
                    }
                    inFence = true
                    fenceChar = marker.char
                    fenceLen = marker.length
                    sawNonBlankInChunk = true
                } else if marker.char == fenceChar && marker.length >= fenceLen && marker.info.isEmpty {
                    inFence = false
                    if hasNewline {
                        bestCommitIndex = nextLineStart
                        pendingBlankCommitIndex = nil
                        sawListOrQuote = false
                        sawNonBlankInChunk = false
                    }
                }
            } else if !inFence {
                if trimmed.isEmpty {
                    if hasNewline && sawNonBlankInChunk && pendingBlankCommitIndex == nil {
                        pendingBlankCommitIndex = nextLineStart
                    }
                } else {
                    if let pending = pendingBlankCommitIndex {
                        let continuesListOrQuote = sawListOrQuote && (
                            MarkdownDocumentParser.leadingIndentSpaces(rawLine) > 0
                                || MarkdownDocumentParser.isBlockquoteOrListStart(rawLine)
                        )
                        let mayContinueListOrQuote = !hasNewline && sawListOrQuote && (
                            MarkdownDocumentParser.isIsolatedStreamingSyntaxPrefix(trimmed)
                                || (!trimmed.isEmpty && trimmed.count <= 4 && trimmed.allSatisfy({ $0.isNumber }))
                        )
                        if continuesListOrQuote {
                            pendingBlankCommitIndex = nil
                        } else if !mayContinueListOrQuote {
                            bestCommitIndex = pending
                            sawListOrQuote = false
                            sawNonBlankInChunk = false
                            pendingBlankCommitIndex = nil
                        }
                    }
                    sawNonBlankInChunk = true
                    if MarkdownDocumentParser.isBlockquoteOrListStart(rawLine) {
                        sawListOrQuote = true
                    }
                }
            }

            lineStart = nextLineStart
        }

        if let commitIdx = bestCommitIndex, commitIdx > tailStart {
            let newlyCommittedText = String(markdown[tailStart..<commitIdx])
            let newlyParsed = MarkdownDocumentParser.parse(newlyCommittedText)
            committedBlocks.append(contentsOf: newlyParsed)
            committedUTF8Offset = utf8.distance(from: markdown.startIndex, to: commitIdx)
        }

        let remainingStart = utf8.index(markdown.startIndex, offsetBy: committedUTF8Offset)
        let remainingText = String(markdown[remainingStart...])
        if remainingText.isEmpty {
            tailBlocks = []
            tailOpenFenceIndices = []
        } else {
            let detailed = MarkdownDocumentParser.parseDetailed(remainingText, isStreaming: isStreaming)
            tailBlocks = detailed.blocks
            tailOpenFenceIndices = detailed.openFenceBlockIndices
        }
        lastTailWasStreaming = isStreaming
        lastRawMarkdown = markdown
        return (committedBlocks, tailBlocks)
    }

    func finalizeIfMatching(_ markdown: String) -> [MarkdownBlock]? {
        guard !markdown.isEmpty, markdown == lastRawMarkdown else { return nil }
        if lastTailWasStreaming {
            let utf8 = markdown.utf8
            let remainingStart = utf8.index(markdown.startIndex, offsetBy: min(committedUTF8Offset, utf8.count))
            let remainingText = String(markdown[remainingStart...])
            let finalTail = remainingText.isEmpty ? [] : MarkdownDocumentParser.parse(remainingText, isStreaming: false)
            return committedBlocks + finalTail
        }
        return committedBlocks + tailBlocks
    }
}

// MARK: - Memoized Block Cache

final class MarkdownBlockCache: @unchecked Sendable {
    static let shared = MarkdownBlockCache()

    private let cache = BoundedLRUCache<String, [MarkdownBlock]>(
        maxEntries: 1024,
        maxBytes: 8 * 1024 * 1024
    )

    func isCached(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        return cache.get(text) != nil
    }

    func store(_ blocks: [MarkdownBlock], for text: String) {
        guard !text.isEmpty else { return }
        cache.set(blocks, for: text, cost: max(256, text.utf8.count * 2 + blocks.count * 128))
    }

    func blocks(for text: String) -> [MarkdownBlock] {
        guard !text.isEmpty else { return [] }
        if let hit = cache.get(text) {
            return hit
        }
        let parsed = MarkdownDocumentParser.parse(text)
        cache.set(parsed, for: text, cost: max(256, text.utf8.count * 2 + parsed.count * 128))
        return parsed
    }

    /// Pre-parses a batch of markdown strings (safe to invoke from background threads before mounting a long thread).
    func prewarm(markdowns: [String]) {
        prewarm(markdowns: markdowns, repoRootPath: nil, mermaidAvailableWidth: nil, mermaidTextStyle: .default)
    }

    /// Pre-parses blocks and warms inline link rewriting, inline rich parsing, syntax lexer spans,
    /// table column widths, coalesced segments, and Mermaid diagram layouts off the main thread.
    func prewarm(
        markdowns: [String],
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat? = nil,
        mermaidTextStyle: MermaidTextStyle = .default,
        typography: MarkdownTypographyStyle? = nil
    ) {
        for text in markdowns where !text.isEmpty {
            if Task.isCancelled { return }
            let parsedBlocks = blocks(for: text)
            _ = MarkdownCoalescedSegment.cachedBuild(for: text, blocks: parsedBlocks)
            prewarmNestedBlocks(
                parsedBlocks,
                repoRootPath: repoRootPath,
                mermaidAvailableWidth: mermaidAvailableWidth,
                mermaidTextStyle: mermaidTextStyle,
                typography: typography
            )
        }
    }

    /// Parses all blocks of `markdown` and prewarms only the first `maxBlocks` (above-the-fold content) off-main-thread
    /// so opening a large Markdown document mounts instantaneously while the remainder warms in the background.
    func prewarmInitial(
        markdown: String,
        maxBlocks: Int = 28,
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat? = nil,
        mermaidTextStyle: MermaidTextStyle = .default,
        typography: MarkdownTypographyStyle? = nil
    ) {
        guard !markdown.isEmpty else { return }
        let parsedBlocks = blocks(for: markdown)
        let slice = parsedBlocks.count > maxBlocks ? Array(parsedBlocks.prefix(maxBlocks)) : parsedBlocks
        prewarmNestedBlocks(
            slice,
            repoRootPath: repoRootPath,
            mermaidAvailableWidth: mermaidAvailableWidth,
            mermaidTextStyle: mermaidTextStyle,
            typography: typography
        )
    }

    private func prewarmNestedBlocks(
        _ blocks: [MarkdownBlock],
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat?,
        mermaidTextStyle: MermaidTextStyle,
        typography: MarkdownTypographyStyle?
    ) {
        for block in blocks {
            if Task.isCancelled { return }
            switch block {
            case .heading(_, let text), .paragraph(let text):
                prewarmInlineText(text, repoRootPath: repoRootPath)
            case .blockquote(let inner):
                prewarmNestedBlocks(
                    inner,
                    repoRootPath: repoRootPath,
                    mermaidAvailableWidth: mermaidAvailableWidth,
                    mermaidTextStyle: mermaidTextStyle,
                    typography: typography
                )
            case .list(_, _, let items):
                for item in items {
                    prewarmInlineText(item.text, repoRootPath: repoRootPath)
                    if !item.children.isEmpty {
                        prewarmNestedBlocks(
                            item.children,
                            repoRootPath: repoRootPath,
                            mermaidAvailableWidth: mermaidAvailableWidth,
                            mermaidTextStyle: mermaidTextStyle,
                            typography: typography
                        )
                    }
                }
            case .table(let headers, _, let rows):
                for header in headers {
                    prewarmInlineText(header, repoRootPath: repoRootPath)
                }
                for row in rows {
                    for cell in row {
                        prewarmInlineText(cell, repoRootPath: repoRootPath)
                    }
                }
                if let availableWidth = mermaidAvailableWidth, availableWidth > 1 {
                    let baseFontSize = typography?.baseFontSize ?? 13.0
                    let scale = typography?.uiScaleFactor ?? 1.0
                    let headerSlotSize = typography?.resolvedSlotStyle(for: .tableHeader).fontSize.map { CGFloat($0) }
                    let bodySlotSize = typography?.resolvedSlotStyle(for: .tableBody).fontSize.map { CGFloat($0) }
                    let resolved = MarkdownTableColumnLayout.resolveColumnWidths(
                        headers: headers,
                        rows: rows,
                        availableWidth: availableWidth,
                        fontSize: baseFontSize,
                        uiScaleFactor: scale,
                        headerFontSize: headerSlotSize,
                        bodyFontSize: bodySlotSize
                    )
                    if resolved == nil {
                        _ = MarkdownTableColumnLayout.resolveScrollableColumnWidths(
                            headers: headers,
                            rows: rows,
                            minTotalWidth: availableWidth,
                            fontSize: baseFontSize,
                            uiScaleFactor: scale,
                            headerFontSize: headerSlotSize,
                            bodyFontSize: bodySlotSize
                        )
                    }
                }
            case .codeBlock(let lang, let code):
                let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if normalizedLang == "mermaid" {
                    MermaidDiagramParser.prewarm(
                        source: code,
                        availableWidth: mermaidAvailableWidth,
                        textStyle: mermaidTextStyle
                    )
                } else {
                    MarkdownSyntaxSpanCache.shared.prewarm(code: code, rawLang: lang)
                }
            case .diffBlock(let code):
                _ = MarkdownDocumentParser.classifyDiffLines(code)
            case .thematicBreak:
                break
            }
        }
    }

    private func prewarmInlineText(_ text: String, repoRootPath: String?) {
        guard !text.isEmpty else { return }
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        let linked = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
        _ = MarkdownInlineRichParser.parse(linked)
    }
}

final class MarkdownSyntaxSpanCache: @unchecked Sendable {
    static let shared = MarkdownSyntaxSpanCache()

    private struct Key: Hashable, Sendable {
        let code: String
        let lang: String
    }

    private let cache = BoundedLRUCache<Key, [[SyntaxSpan]]>(
        maxEntries: 1024,
        maxBytes: 6 * 1024 * 1024
    )

    func spans(for code: String, rawLang: String?, lines: [String], spec: LanguageSpec) -> [[SyntaxSpan]] {
        let normalizedLang = rawLang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let key = Key(code: code, lang: normalizedLang)
        if let hit = cache.get(key) {
            return hit
        }
        let computed = Highlighter.highlight(lines, language: spec)
        let spanCount = computed.reduce(0) { $0 + $1.count }
        cache.set(computed, for: key, cost: max(256, code.utf8.count + spanCount * 12))
        return computed
    }

    func prewarm(code: String, rawLang: String?) {
        guard !code.isEmpty else { return }
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: rawLang)
        guard spec.family != .plain else { return }
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count <= 450 else { return }
        _ = spans(for: code, rawLang: rawLang, lines: lines, spec: spec)
    }
}

@MainActor
private final class MarkdownAttributedRenderCache {
    static let shared = MarkdownAttributedRenderCache()

    struct Entry {
        let attributedString: NSAttributedString
        let hasLinks: Bool
        let hasLinkOrUnderline: Bool
        let containsCJKOrFullwidth: Bool
    }

    private let cache = BoundedLRUCache<AlmaSelectableMarkdownText.Coordinator.RenderSignature, Entry>(
        maxEntries: 1024,
        maxBytes: 12 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    func get(_ key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) -> NSAttributedString? {
        cache.get(key)?.attributedString
    }

    func getEntry(_ key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) -> Entry? {
        cache.get(key)
    }

    func set(_ value: NSAttributedString, for key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) {
        var hasLinks = false
        var hasLinkOrUnderline = false
        if value.length > 0 {
            let full = NSRange(location: 0, length: value.length)
            value.enumerateAttribute(.link, in: full, options: []) { val, _, stop in
                if val != nil {
                    hasLinks = true
                    hasLinkOrUnderline = true
                    stop.pointee = true
                }
            }
            if !hasLinkOrUnderline {
                value.enumerateAttribute(.underlineStyle, in: full, options: []) { val, _, stop in
                    if ((val as? NSNumber)?.intValue ?? 0) != 0 {
                        hasLinkOrUnderline = true
                        stop.pointee = true
                    }
                }
            }
        }
        let containsCJK = value.length > 0
            ? MarkdownBackgroundLayoutManager.containsCJKOrFullwidth(
                in: value.string as NSString,
                range: NSRange(location: 0, length: value.length)
            )
            : false
        setEntry(
            Entry(
                attributedString: value,
                hasLinks: hasLinks,
                hasLinkOrUnderline: hasLinkOrUnderline,
                containsCJKOrFullwidth: containsCJK
            ),
            for: key
        )
    }

    func setEntry(_ entry: Entry, for key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) {
        let cost = max(256, key.linkedMarkdown.utf8.count + entry.attributedString.length * 16)
        cache.set(entry, for: key, cost: cost)
    }
}

@MainActor
private final class MarkdownSwiftUIAttributedCache {
    static let shared = MarkdownSwiftUIAttributedCache()

    private let cache = BoundedLRUCache<AlmaSelectableMarkdownText.Coordinator.RenderSignature, AttributedString>(
        maxEntries: 1024,
        maxBytes: 8 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    func get(_ key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) -> AttributedString? {
        cache.get(key)
    }

    func set(_ value: AttributedString, for key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) {
        let cost = max(256, key.linkedMarkdown.utf8.count * 3)
        cache.set(value, for: key, cost: cost)
    }
}

// MARK: - Markdown Typography & Rich Inline Styles

/// Font family override usable inside Markdown content (via `<serif>`, `<mono>`, `<sans>`, `<font face="...">`, or `style="font-family: ..."`).
enum MarkdownInlineFontFamily: Hashable, Sendable {
    case serif
    case sans
    case mono
    case custom(String)
}

enum MarkdownBaselineMode: Hashable, Sendable {
    case normal
    case superscript
    case `subscript`
}

/// Complete resolved inline style attributes for a single Markdown text run.
struct MarkdownInlineSpanStyle: Hashable, Sendable {
    var isBold: Bool = false
    var isItalic: Bool = false
    var isUnderline: Bool = false
    var isStrikethrough: Bool = false
    var isCode: Bool = false
    var isHighlight: Bool = false
    var isKbd: Bool = false
    var isSmall: Bool = false
    var baselineMode: MarkdownBaselineMode = .normal
    var weightOverride: CodeFontWeight? = nil
    var familyOverride: MarkdownInlineFontFamily? = nil
    var link: URL? = nil
}

struct MarkdownInlineStyledRun: Equatable, Sendable {
    let text: String
    let style: MarkdownInlineSpanStyle
}

/// Semantic block role determining which per-block font slot applies in `MarkdownTypographyStyle`.
enum MarkdownTextRole: Equatable, Hashable, Sendable {
    case body
    case heading(level: Int)
    case blockquote
    case list(depth: Int, isTask: Bool)
    case orderedMarker
    case tableHeader
    case tableBody
    case code
    case link
    case mermaid
}

/// Immutable typography snapshot shared across Markdown blocks, tables, inline text, and AppKit measurement caches.
struct MarkdownTypographyStyle: Equatable, Hashable, Sendable {
    var bodyFontFamily: String?
    var headingFontFamily: String?
    var codeFontFamily: String?
    var baseFontSize: CGFloat
    var bodyWeight: CodeFontWeight
    var boldWeight: CodeFontWeight
    var lineSpacing: CGFloat
    var codeLineSpacing: CGFloat
    var slotOverrides: [MarkdownFontSlot: String]
    var slotStyles: [MarkdownFontSlot: MarkdownSlotStyle] = [:]
    var scaleWithUI: Bool
    var uiScale: CGFloat
    var fauxBoldStrength: CGFloat = 5.5
    var bodyBrightness: Double = Settings.defaultMarkdownBodyBrightness
    var headingBrightness: Double = Settings.defaultMarkdownHeadingBrightness
    var boldBrightness: Double = Settings.defaultMarkdownBoldBrightness
    var emphasisBrightness: Double = Settings.defaultMarkdownEmphasisBrightness

    var uiScaleFactor: CGFloat {
        scaleWithUI ? uiScale : 1.0
    }

    var blockSpacing: CGFloat {
        max(6, 7 + lineSpacing * 0.65)
    }

    var listItemSpacing: CGFloat {
        max(3.5, 4 + lineSpacing * 0.45)
    }

    var chipVerticalInset: CGFloat {
        max(0, lineSpacing * 0.5 * 0.72)
    }

    var fauxBoldStrokeWidthPercent: CGFloat {
        -max(0, fauxBoldStrength)
    }

    var fauxBoldShadowOffset: CGFloat {
        max(0.35, fauxBoldStrength * 0.11)
    }

    func scaledPointSize(_ pointSize: CGFloat) -> CGFloat {
        pointSize * uiScaleFactor
    }

    func withBaseFontSize(_ newSize: CGFloat) -> MarkdownTypographyStyle {
        var copy = self
        copy.baseFontSize = newSize
        return copy
    }

    /// Compact, dictionary-free signature capturing only the typography properties that actually affect
    /// rendering an inline block of `role`, avoiding 19-slot dictionary hashing and cross-slot cache invalidation.
    struct InlineTypographyKey: Hashable, Sendable {
        let contextFamily: String?
        let contextSlot: MarkdownSlotStyle
        let codeFamily: String?
        let codeSlot: MarkdownSlotStyle
        let linkFamily: String?
        let linkSlot: MarkdownSlotStyle
        let bodyWeight: CodeFontWeight
        let boldWeight: CodeFontWeight
        let lineSpacingCentis: Int
        let uiScaleCentis: Int
        let fauxBoldCentis: Int
        let bodyBrightnessCentis: Int
        let headingBrightnessCentis: Int
        let boldBrightnessCentis: Int
        let emphasisBrightnessCentis: Int
    }

    func inlineSignatureKey(for role: MarkdownTextRole, isHeading: Bool) -> InlineTypographyKey {
        let contextRole: MarkdownTextRole = (role == .body && isHeading) ? .heading(level: 1) : role
        return InlineTypographyKey(
            contextFamily: resolvedFamily(for: contextRole),
            contextSlot: resolvedSlotStyle(for: contextRole),
            codeFamily: resolvedFamily(for: .code),
            codeSlot: resolvedSlotStyle(for: .code),
            linkFamily: resolvedFamily(for: .link),
            linkSlot: resolvedSlotStyle(for: .link),
            bodyWeight: bodyWeight,
            boldWeight: boldWeight,
            lineSpacingCentis: Int((lineSpacing * 100).rounded()),
            uiScaleCentis: Int((uiScaleFactor * 100).rounded()),
            fauxBoldCentis: Int((fauxBoldStrength * 100).rounded()),
            bodyBrightnessCentis: Int((bodyBrightness * 100).rounded()),
            headingBrightnessCentis: Int((headingBrightness * 100).rounded()),
            boldBrightnessCentis: Int((boldBrightness * 100).rounded()),
            emphasisBrightnessCentis: Int((emphasisBrightness * 100).rounded())
        )
    }

    @MainActor
    private static var cachedSlotDictionaries: (
        rawOverrides: [String: String],
        rawStyles: [String: MarkdownSlotStyle],
        bodyFamily: String?,
        headingFamily: String?,
        overrides: [MarkdownFontSlot: String],
        styles: [MarkdownFontSlot: MarkdownSlotStyle]
    )?

    @MainActor
    static func current(fontSizeOverride: CGFloat? = nil, settings: Settings = .shared) -> MarkdownTypographyStyle {
        let rawBodyFamily = settings.markdownFontFamily
        let rawHeadingFamily = settings.markdownHeadingFontFamily
        let bodyFamily = rawBodyFamily ?? settings.uiFontFamily
        let headingFamily = rawHeadingFamily ?? bodyFamily
        let rawOverrides = settings.markdownFontOverrides
        let rawStyles = settings.markdownSlotStyles
        let overrides: [MarkdownFontSlot: String]
        let styles: [MarkdownFontSlot: MarkdownSlotStyle]
        if let cached = cachedSlotDictionaries,
           cached.rawOverrides == rawOverrides,
           cached.rawStyles == rawStyles,
           cached.bodyFamily == rawBodyFamily,
           cached.headingFamily == rawHeadingFamily {
            overrides = cached.overrides
            styles = cached.styles
        } else {
            var builtOverrides: [MarkdownFontSlot: String] = [:]
            var builtStyles: [MarkdownFontSlot: MarkdownSlotStyle] = [:]
            for slot in MarkdownFontSlot.allCases {
                let slotStyle = settings.markdownSlotStyle(for: slot)
                if !slotStyle.isEmpty {
                    builtStyles[slot] = slotStyle
                }
                if let family = slotStyle.fontFamily, slot != .body && slot != .headingDefault {
                    builtOverrides[slot] = family
                }
            }
            cachedSlotDictionaries = (rawOverrides, rawStyles, rawBodyFamily, rawHeadingFamily, builtOverrides, builtStyles)
            overrides = builtOverrides
            styles = builtStyles
        }
        let bodySlot = styles[.body] ?? MarkdownSlotStyle()
        return MarkdownTypographyStyle(
            bodyFontFamily: bodyFamily,
            headingFontFamily: headingFamily,
            codeFontFamily: settings.codeFontFamily,
            baseFontSize: fontSizeOverride ?? bodySlot.fontSize.map { CGFloat($0) } ?? CGFloat(settings.markdownFontSize),
            bodyWeight: bodySlot.fontWeight ?? settings.markdownFontWeight,
            boldWeight: settings.markdownBoldFontWeight,
            lineSpacing: CGFloat(settings.markdownLineSpacing),
            codeLineSpacing: CGFloat(settings.markdownCodeLineSpacing),
            slotOverrides: overrides,
            slotStyles: styles,
            scaleWithUI: fontSizeOverride != nil,
            uiScale: UI.scale,
            fauxBoldStrength: CGFloat(settings.markdownFauxBoldStrength),
            bodyBrightness: settings.markdownBodyBrightness,
            headingBrightness: settings.markdownHeadingBrightness,
            boldBrightness: settings.markdownBoldBrightness,
            emphasisBrightness: settings.markdownEmphasisBrightness
        )
    }

    nonisolated func brightness(for role: MarkdownTextToneRole) -> Double {
        switch role {
        case .body: return bodyBrightness
        case .heading: return headingBrightness
        case .bold: return boldBrightness
        case .emphasis: return emphasisBrightness
        }
    }

    nonisolated func resolvedToneRole(
        for spanStyle: MarkdownInlineSpanStyle,
        blockRole: MarkdownTextRole,
        isHeading: Bool
    ) -> MarkdownTextToneRole {
        let effectiveIsHeading: Bool
        if case .heading = blockRole {
            effectiveIsHeading = true
        } else {
            effectiveIsHeading = isHeading
        }
        if effectiveIsHeading || blockRole == .tableHeader {
            if spanStyle.isHighlight || spanStyle.isUnderline || spanStyle.isKbd {
                return .emphasis
            }
            return .heading
        }
        if spanStyle.isHighlight || spanStyle.isUnderline || spanStyle.isKbd {
            return .emphasis
        }
        if spanStyle.isBold {
            return .bold
        }
        if spanStyle.isItalic || blockRole == .blockquote {
            return .emphasis
        }
        return .body
    }

    nonisolated static func nsColor(forBrightness brightness: Double, isDark: Bool, alpha: CGFloat = 1) -> NSColor {
        let clamped = Settings.clampedMarkdownBrightness(brightness)
        let level = clamped / 100.0
        let gray: CGFloat
        if isDark {
            // Map 40%...100% to comfortable dark-mode slate gray (0.40...0.96).
            gray = CGFloat(0.40 + (level - 0.40) / 0.60 * 0.56)
        } else {
            // Map 40%...100% in light mode to readable dark slate (0.42 down to 0.08).
            gray = CGFloat(0.42 - (level - 0.40) / 0.60 * 0.34)
        }
        let r = min(1, max(0, gray - 0.012))
        let g = min(1, max(0, gray - 0.003))
        let b = min(1, max(0, gray + 0.015))
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    func resolvedNSColor(
        for spanStyle: MarkdownInlineSpanStyle,
        blockRole: MarkdownTextRole,
        isHeading: Bool,
        baseColor: Color,
        colorScheme: ColorScheme?
    ) -> NSColor {
        if spanStyle.link != nil {
            return Palette.accent
        }
        let isMuted = (baseColor == .difText2)
        if baseColor != .difText && baseColor != .primary && !isMuted {
            return NSColor(baseColor)
        }
        let toneRole = resolvedToneRole(for: spanStyle, blockRole: blockRole, isHeading: isHeading)
        let value = brightness(for: toneRole)
        let alpha: CGFloat = isMuted ? 0.72 : 1.0
        if let colorScheme {
            return Self.nsColor(forBrightness: value, isDark: colorScheme == .dark, alpha: alpha)
        }
        return NSColor.dynamic(
            light: Self.nsColor(forBrightness: value, isDark: false, alpha: alpha),
            dark: Self.nsColor(forBrightness: value, isDark: true, alpha: alpha)
        )
    }

    func resolvedSwiftUIColor(
        for spanStyle: MarkdownInlineSpanStyle,
        blockRole: MarkdownTextRole,
        isHeading: Bool,
        baseColor: Color,
        colorScheme: ColorScheme?
    ) -> Color {
        Color(resolvedNSColor(
            for: spanStyle,
            blockRole: blockRole,
            isHeading: isHeading,
            baseColor: baseColor,
            colorScheme: colorScheme
        ))
    }

    func boostedBoldWeight(from baseWeight: CodeFontWeight) -> CodeFontWeight {
        if baseWeight.rank >= boldWeight.rank {
            let boosted = min(CodeFontWeight.allCases.count - 1, max(CodeFontWeight.bold.rank, baseWeight.rank + 2))
            return CodeFontWeight.allCases[boosted]
        }
        return boldWeight
    }

    private func rawSlotStyle(for slot: MarkdownFontSlot) -> MarkdownSlotStyle {
        var style = slotStyles[slot] ?? MarkdownSlotStyle()
        if style.fontFamily == nil, let family = slotOverrides[slot], !family.isEmpty {
            style.fontFamily = family
        }
        return style
    }

    private func mergeSlot(_ primary: MarkdownSlotStyle, fallback: MarkdownSlotStyle) -> MarkdownSlotStyle {
        MarkdownSlotStyle(
            fontFamily: primary.fontFamily ?? fallback.fontFamily,
            fontSize: primary.fontSize ?? fallback.fontSize,
            fontWeight: primary.fontWeight ?? fallback.fontWeight,
            emphasis: primary.emphasis != .regular ? primary.emphasis : fallback.emphasis
        )
    }

    private var bodyFallbackStyle: MarkdownSlotStyle {
        let rawBody = rawSlotStyle(for: .body)
        return MarkdownSlotStyle(
            fontFamily: bodyFontFamily,
            fontSize: nil,
            fontWeight: rawBody.fontWeight,
            emphasis: rawBody.emphasis
        )
    }

    func resolvedSlotStyle(for role: MarkdownTextRole) -> MarkdownSlotStyle {
        let bodyBase = bodyFallbackStyle
        switch role {
        case .body:
            var body = rawSlotStyle(for: .body)
            if body.fontFamily == nil { body.fontFamily = bodyFontFamily }
            return body
        case .heading(let level):
            let slot: MarkdownFontSlot = switch level {
            case 1: .h1
            case 2: .h2
            case 3: .h3
            default: .h4To6
            }
            let defaultHeading = mergeSlot(rawSlotStyle(for: .headingDefault), fallback: bodyBase)
            return mergeSlot(rawSlotStyle(for: slot), fallback: defaultHeading)
        case .blockquote:
            return mergeSlot(rawSlotStyle(for: .blockquote), fallback: bodyBase)
        case .list(let depth, let isTask):
            let level1 = mergeSlot(rawSlotStyle(for: .listLevel1), fallback: bodyBase)
            let depthStyle = depth <= 1 ? level1 : mergeSlot(rawSlotStyle(for: .listLevel2), fallback: level1)
            return isTask ? mergeSlot(rawSlotStyle(for: .taskList), fallback: depthStyle) : depthStyle
        case .orderedMarker:
            return rawSlotStyle(for: .orderedMarker)
        case .tableHeader:
            return mergeSlot(rawSlotStyle(for: .tableHeader), fallback: bodyBase)
        case .tableBody:
            return mergeSlot(rawSlotStyle(for: .tableBody), fallback: bodyBase)
        case .code:
            return rawSlotStyle(for: .code)
        case .link:
            return rawSlotStyle(for: .link)
        case .mermaid:
            return mergeSlot(rawSlotStyle(for: .mermaid), fallback: bodyBase)
        }
    }

    func resolvedFamily(for role: MarkdownTextRole) -> String? {
        switch role {
        case .body:
            return bodyFontFamily
        case .heading(let level):
            let slot: MarkdownFontSlot = switch level {
            case 1: .h1
            case 2: .h2
            case 3: .h3
            default: .h4To6
            }
            return rawSlotStyle(for: slot).fontFamily
                ?? rawSlotStyle(for: .headingDefault).fontFamily
                ?? headingFontFamily
                ?? bodyFontFamily
        case .blockquote, .tableHeader, .tableBody, .mermaid:
            return resolvedSlotStyle(for: role).fontFamily ?? bodyFontFamily
        case .list:
            return resolvedSlotStyle(for: role).fontFamily ?? bodyFontFamily
        case .orderedMarker, .link:
            return resolvedSlotStyle(for: role).fontFamily
        case .code:
            return resolvedSlotStyle(for: .code).fontFamily ?? codeFontFamily
        }
    }

    var mermaidTextStyle: MermaidTextStyle {
        let style = resolvedSlotStyle(for: .mermaid)
        return MermaidTextStyle(
            fontFamily: resolvedFamily(for: .mermaid),
            fontSize: style.fontSize.map { CGFloat($0) },
            fontWeight: style.fontWeight,
            isBold: style.emphasis.isBold,
            isItalic: style.emphasis.isItalic
        )
    }

    func resolvedWeight(requested: Font.Weight, style: MarkdownInlineSpanStyle, isHeading: Bool) -> CodeFontWeight {
        resolvedWeight(requested: requested, style: style, role: isHeading ? .heading(level: 1) : .body, isHeading: isHeading)
    }

    func resolvedWeight(
        requested: Font.Weight,
        style: MarkdownInlineSpanStyle,
        role: MarkdownTextRole,
        isHeading: Bool
    ) -> CodeFontWeight {
        let contextSlot = effectiveContextSlotStyle(for: role, spanStyle: style)
        let baseRequested = CodeFontWeight.from(requested)
        var weight: CodeFontWeight
        if let override = style.weightOverride {
            weight = override
        } else if let slotWeight = contextSlot.fontWeight {
            weight = slotWeight
        } else if isHeading {
            let shifted = CodeFontWeight.effectiveWeight(requested: requested, base: bodyWeight)
            weight = shifted.rank >= baseRequested.rank ? shifted : baseRequested
        } else if baseRequested == .regular {
            weight = bodyWeight
        } else {
            weight = CodeFontWeight.effectiveWeight(requested: requested, base: bodyWeight)
        }

        if style.weightOverride == nil && contextSlot.emphasis.isBold {
            weight = boostedBoldWeight(from: weight)
        }
        guard style.isBold else { return weight }
        if style.weightOverride != nil || contextSlot.emphasis.isBold || weight.rank >= boldWeight.rank {
            let boosted = min(CodeFontWeight.allCases.count - 1, max(CodeFontWeight.bold.rank, weight.rank + 2))
            return CodeFontWeight.allCases[boosted]
        }
        return boldWeight
    }

    private func effectiveContextSlotStyle(for role: MarkdownTextRole, spanStyle: MarkdownInlineSpanStyle) -> MarkdownSlotStyle {
        let roleSlot = resolvedSlotStyle(for: role)
        if spanStyle.link != nil && !spanStyle.isCode && !spanStyle.isKbd {
            return mergeSlot(resolvedSlotStyle(for: .link), fallback: roleSlot)
        }
        return roleSlot
    }

    func resolveRunPresentation(
        pointSize: CGFloat,
        requestedWeight: Font.Weight,
        style: MarkdownInlineSpanStyle,
        role: MarkdownTextRole = .body,
        isHeading: Bool = false
    ) -> (font: CTFont, needsFauxBold: Bool) {
        let effectiveIsHeading: Bool
        if case .heading = role {
            effectiveIsHeading = true
        } else {
            effectiveIsHeading = isHeading
        }
        let contextRole: MarkdownTextRole = (role == .body && isHeading) ? .heading(level: 1) : role
        let contextSlot = effectiveContextSlotStyle(for: contextRole, spanStyle: style)

        let contextPointSize = contextSlot.fontSize.map { CGFloat($0) } ?? pointSize
        var effectiveSize = scaledPointSize(contextPointSize)
        if style.isSmall { effectiveSize *= 0.86 }
        if style.baselineMode != .normal { effectiveSize *= 0.78 }

        let resolvedCodeFamily = resolvedFamily(for: .code)

        if style.isCode || style.isKbd {
            let codeSlot = resolvedSlotStyle(for: .code)
            let rawCodeSize: CGFloat = if style.isCode, let explicitCodeSize = codeSlot.fontSize, !effectiveIsHeading {
                scaledPointSize(CGFloat(explicitCodeSize))
            } else {
                effectiveSize * (style.isCode ? 0.91 : 0.88)
            }
            let monoBaseWeight: CodeFontWeight = if let inlineW = style.weightOverride {
                inlineW
            } else if let codeW = codeSlot.fontWeight {
                codeW
            } else {
                .regular
            }
            var monoWeight = (style.weightOverride == nil && codeSlot.emphasis.isBold)
                ? boostedBoldWeight(from: monoBaseWeight)
                : monoBaseWeight
            if style.isBold {
                monoWeight = (style.weightOverride != nil || codeSlot.emphasis.isBold || monoWeight.rank >= boldWeight.rank)
                    ? CodeFontWeight.allCases[min(CodeFontWeight.allCases.count - 1, max(CodeFontWeight.bold.rank, monoWeight.rank + 2))]
                    : boldWeight
            }
            let effectiveItalic = style.isItalic || codeSlot.emphasis.isItalic
            let wantsBold = style.isBold || (style.weightOverride == nil && codeSlot.emphasis.isBold)
            let needsFauxBold = wantsBold
                && style.weightOverride == nil
                && !SystemFonts.canRenderBoldDifference(
                    family: resolvedCodeFamily,
                    baseWeight: monoBaseWeight,
                    boldWeight: monoWeight,
                    italic: effectiveItalic,
                    design: .monospaced
                )
            let font = CodeFont.resolveFont(
                family: resolvedCodeFamily,
                size: rawCodeSize,
                weight: monoWeight,
                italic: effectiveItalic,
                ligatures: false
            )
            return (font, needsFauxBold)
        }

        let targetWeight = resolvedWeight(requested: requestedWeight, style: style, role: contextRole, isHeading: effectiveIsHeading)
        let effectiveItalic = style.isItalic || contextSlot.emphasis.isItalic
        let family: String?
        let design: Font.Design
        switch style.familyOverride {
        case .serif:
            family = nil
            design = .serif
        case .sans:
            family = nil
            design = .default
        case .mono:
            family = MonospaceFonts.resolvedFamilyName(for: resolvedCodeFamily)
            design = .monospaced
        case .custom(let customName):
            if let resolved = SystemFonts.resolvedFamilyName(for: customName) {
                family = resolved
            } else {
                family = resolvedFamily(for: contextRole)
            }
            design = .default
        case nil:
            if style.link != nil, let linkFamily = resolvedFamily(for: .link) {
                family = linkFamily
                design = .default
            } else if case .orderedMarker = contextRole, resolvedFamily(for: .orderedMarker) == nil {
                family = nil
                design = .monospaced
            } else {
                family = resolvedFamily(for: contextRole)
                design = .default
            }
        }

        let wantsBold = style.isBold || (style.weightOverride == nil && contextSlot.emphasis.isBold)
        let nonBoldWeight = contextSlot.fontWeight ?? (CodeFontWeight.from(requestedWeight) == .regular ? bodyWeight : CodeFontWeight.from(requestedWeight))
        let needsFauxBold = wantsBold
            && style.weightOverride == nil
            && !SystemFonts.canRenderBoldDifference(
                family: family,
                baseWeight: nonBoldWeight,
                boldWeight: targetWeight,
                italic: effectiveItalic,
                design: design
            )

        let font = SystemFonts.resolveCTFont(
            family: family,
            size: effectiveSize,
            weight: targetWeight,
            italic: effectiveItalic,
            design: design
        )
        return (font, needsFauxBold)
    }

    func resolvedCTFont(
        pointSize: CGFloat,
        requestedWeight: Font.Weight,
        style: MarkdownInlineSpanStyle,
        role: MarkdownTextRole = .body,
        isHeading: Bool = false
    ) -> CTFont {
        resolveRunPresentation(
            pointSize: pointSize,
            requestedWeight: requestedWeight,
            style: style,
            role: role,
            isHeading: isHeading
        ).font
    }

    func nsCodeFont(pointSize: CGFloat, weight: CodeFontWeight = .regular) -> NSFont {
        let codeSlot = resolvedSlotStyle(for: .code)
        let size = scaledPointSize(codeSlot.fontSize.map { CGFloat($0) } ?? pointSize)
        let family = resolvedFamily(for: .code)
        let baseW = codeSlot.fontWeight ?? weight
        let effectiveW = codeSlot.emphasis.isBold ? boostedBoldWeight(from: baseW) : baseW
        return CodeFont.resolveFont(
            family: family,
            size: size,
            weight: effectiveW,
            italic: codeSlot.emphasis.isItalic,
            ligatures: false
        ) as NSFont
    }

    func swiftUICodeFont(pointSize: CGFloat, weight: CodeFontWeight = .regular) -> Font {
        Font(nsCodeFont(pointSize: pointSize, weight: weight))
    }

    var codeBlockNeedsFauxBold: Bool {
        let codeSlot = resolvedSlotStyle(for: .code)
        guard codeSlot.emphasis.isBold else { return false }
        let baseW = codeSlot.fontWeight ?? .regular
        let effectiveW = boostedBoldWeight(from: baseW)
        return !SystemFonts.canRenderBoldDifference(
            family: resolvedFamily(for: .code),
            baseWeight: baseW,
            boldWeight: effectiveW,
            italic: codeSlot.emphasis.isItalic,
            design: .monospaced
        )
    }

    func swiftUIBulletFont(
        pointSize: CGFloat,
        weight: Font.Weight = .semibold,
        role: MarkdownTextRole,
        design: Font.Design = .default
    ) -> Font {
        let slotStyle = resolvedSlotStyle(for: role)
        let size = scaledPointSize(slotStyle.fontSize.map { CGFloat($0) } ?? pointSize)
        let baseW = slotStyle.fontWeight ?? CodeFontWeight.effectiveWeight(requested: weight, base: bodyWeight)
        let effectiveWeight = slotStyle.emphasis.isBold ? boostedBoldWeight(from: baseW) : baseW
        let customFamily = resolvedFamily(for: role)
        if case .orderedMarker = role, customFamily == nil {
            return SystemFonts.swiftUIFont(
                family: nil,
                size: size,
                weight: effectiveWeight,
                italic: slotStyle.emphasis.isItalic,
                design: .monospaced
            )
        }
        return SystemFonts.swiftUIFont(
            family: customFamily,
            size: size,
            weight: effectiveWeight,
            italic: slotStyle.emphasis.isItalic,
            design: customFamily == nil ? design : .default
        )
    }

    static let highlightBackgroundNS = NSColor.dyn(0xFEF08A, 0x713F12, lightAlpha: 0.72, darkAlpha: 0.55)
}

private struct AlmaMarkdownTypographyKey: EnvironmentKey {
    static let defaultValue: MarkdownTypographyStyle? = nil
}

extension EnvironmentValues {
    var almaMarkdownTypography: MarkdownTypographyStyle? {
        get { self[AlmaMarkdownTypographyKey.self] }
        set { self[AlmaMarkdownTypographyKey.self] = newValue }
    }
}

/// Parses inline Markdown + paired rich-text HTML tags (`<u>`, `<ins>`, `<b>`, `<i>`, `<light>`, `<thin>`,
/// `<serif>`, `<sans>`, `<mono>`, `<font face="...">`, `<span style="...">`, `<mark>`, `<kbd>`, `<sub>`, `<sup>`, etc.).
enum MarkdownInlineRichParser {
    private struct TagDelta: Hashable {
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var strikethrough: Bool?
        var highlight: Bool?
        var kbd: Bool?
        var small: Bool?
        var baselineMode: MarkdownBaselineMode?
        var weightOverride: CodeFontWeight?
        var familyOverride: MarkdownInlineFontFamily?

        var isEmpty: Bool {
            bold == nil && italic == nil && underline == nil && strikethrough == nil
                && highlight == nil && kbd == nil && small == nil && baselineMode == nil
                && weightOverride == nil && familyOverride == nil
        }

        func apply(to style: inout MarkdownInlineSpanStyle) {
            if let bold { style.isBold = style.isBold || bold }
            if let italic { style.isItalic = style.isItalic || italic }
            if let underline { style.isUnderline = style.isUnderline || underline }
            if let strikethrough { style.isStrikethrough = style.isStrikethrough || strikethrough }
            if let highlight { style.isHighlight = style.isHighlight || highlight }
            if let kbd { style.isKbd = style.isKbd || kbd }
            if let small { style.isSmall = style.isSmall || small }
            if let baselineMode { style.baselineMode = baselineMode }
            if let weightOverride { style.weightOverride = weightOverride }
            if let familyOverride { style.familyOverride = familyOverride }
        }
    }

    private struct ScannedTag {
        let range: Range<String.Index>
        let name: String
        let isClosing: Bool
        let delta: TagDelta
        var pairID: Int?
    }

    private final class InlineParseCache: @unchecked Sendable {
        static let shared = InlineParseCache()
        private let cache = BoundedLRUCache<String, [MarkdownInlineStyledRun]>(
            maxEntries: 2048,
            maxBytes: 6 * 1024 * 1024
        )

        func get(_ key: String) -> [MarkdownInlineStyledRun]? {
            cache.get(key)
        }

        func set(_ runs: [MarkdownInlineStyledRun], for key: String) {
            cache.set(runs, for: key, cost: max(128, key.utf8.count * 2 + runs.count * 48))
        }
    }

    private static func mayContainInlineMarkup(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case 0x2A, // *
                 0x5F, // _
                 0x60, // `
                 0x5B, // [
                 0x5D, // ]
                 0x3C, // <
                 0x3E, // >
                 0x7E, // ~
                 0x5C, // \
                 0x26, // &
                 0x3A: // : (auto-links such as https://, file://, mailto:)
                return true
            default:
                continue
            }
        }
        return text.contains("www.")
    }

    /// Heals unclosed inline Markdown delimiters during active streaming (unclosed backtick spans,
    /// incomplete `[text](url...` / `![alt](url...` links, unclosed emphasis/strikethrough, and trailing
    /// unclosed HTML tags) so partial tokens never trigger multi-line rewraps until closing markers arrive.
    static func healStreamingInline(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var s = text
        // Drop lone trailing escape backslash so `\*` / `\` does not flash literally.
        var trailingSlashes = 0
        for ch in s.reversed() {
            if ch == "\\" { trailingSlashes += 1 } else { break }
        }
        if trailingSlashes % 2 == 1 {
            s.removeLast()
        }
        guard !s.isEmpty else { return s }

        // 1. Heal unclosed inline backtick code spans.
        let chars = Array(s)
        var i = 0
        var openCodeLen: Int? = nil
        var openCodeStart: Int? = nil
        while i < chars.count {
            if chars[i] == "\\" && openCodeLen == nil {
                i += 2
                continue
            }
            if chars[i] == "`" {
                let start = i
                while i < chars.count && chars[i] == "`" {
                    i += 1
                }
                let runLen = i - start
                if let expected = openCodeLen {
                    if runLen == expected {
                        openCodeLen = nil
                        openCodeStart = nil
                    }
                } else {
                    openCodeLen = runLen
                    openCodeStart = start
                }
                continue
            }
            i += 1
        }
        if let expected = openCodeLen, let start = openCodeStart {
            let afterOpen = String(chars[(start + expected)...])
            if afterOpen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                s = String(chars[..<start])
            } else {
                s.append(String(repeating: "`", count: expected))
            }
            return s
        }

        // 2. Heal unclosed `[label](url...` / `![alt](url...` outside code spans so long URLs don't sprawl across lines.
        if let healedLink = healUnclosedInlineLink(in: s) {
            s = healedLink
        }

        // 3. Heal trailing partial `<tag...` or unclosed paired HTML tags (e.g. `<u>text`).
        if s.contains("<") {
            s = healUnclosedInlineHTML(in: s)
        }

        // 4. Heal unclosed `***` / `**` / `*` / `~~` emphasis delimiters outside code spans.
        s = healUnclosedEmphasisMarkers(in: s)
        return s
    }

    private static func healUnclosedInlineLink(in text: String) -> String? {
        guard text.contains("](") else { return nil }
        let chars = Array(text)
        var i = 0
        var inCodeLen: Int? = nil
        var openBracketIdx: Int? = nil
        var pendingParenContentStart: Int? = nil
        var isImageLink = false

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
            if inCodeLen != nil {
                i += 1
                continue
            }
            if pendingParenContentStart == nil {
                if c == "[" {
                    isImageLink = (i > 0 && chars[i - 1] == "!")
                    openBracketIdx = i
                } else if c == "]", let bIdx = openBracketIdx {
                    if i + 1 < chars.count && chars[i + 1] == "(" {
                        pendingParenContentStart = i + 2
                        i += 2
                        continue
                    } else if i > bIdx {
                        openBracketIdx = nil
                    }
                }
            } else {
                if c == ")" {
                    pendingParenContentStart = nil
                    openBracketIdx = nil
                    isImageLink = false
                }
            }
            i += 1
        }

        guard let parenStart = pendingParenContentStart, let bIdx = openBracketIdx else {
            return nil
        }
        if isImageLink {
            // Strip unfinished image `![alt](...` while streaming.
            let prefixEnd = max(0, bIdx - 1)
            return String(chars[..<prefixEnd])
        }
        // Keep link label styled consistently while hiding the unfinished raw URL tail.
        let prefix = String(chars[..<parenStart])
        return prefix + "#streaming)"
    }

    private static func healUnclosedInlineHTML(in text: String) -> String {
        let chars = Array(text)
        var i = 0
        var inCodeLen: Int? = nil
        var unclosedLT: Int? = nil
        var openTags: [String] = []
        let pairedSet: Set<String> = [
            "u", "ins", "s", "del", "strike", "sup", "sub", "small", "mark", "kbd", "span", "b", "strong", "i", "em", "code",
        ]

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
            if inCodeLen != nil {
                i += 1
                continue
            }
            if c == "<" {
                // Only treat `<tag` or `</tag` as HTML candidate (never math like `a < b`).
                if i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1] == "/") {
                    if let gt = chars[(i + 1)...].firstIndex(of: ">") {
                        let inner = String(chars[(i + 1)..<gt]).trimmingCharacters(in: .whitespaces)
                        let isClosing = inner.hasPrefix("/")
                        let isSelfClosing = inner.hasSuffix("/")
                        let namePart = (isClosing ? String(inner.dropFirst()) : inner)
                            .prefix(while: { $0.isLetter || $0.isNumber })
                            .lowercased()
                        if pairedSet.contains(namePart) {
                            if isClosing {
                                if let matchIdx = openTags.lastIndex(of: namePart) {
                                    openTags.remove(at: matchIdx)
                                }
                            } else if !isSelfClosing {
                                openTags.append(namePart)
                            }
                        }
                        i = gt + 1
                        continue
                    } else {
                        unclosedLT = i
                        break
                    }
                }
            }
            i += 1
        }

        var result = unclosedLT.map { String(chars[..<$0]) } ?? text
        for tag in openTags.reversed() {
            result.append("</\(tag)>")
        }
        return result
    }

    private static func healUnclosedEmphasisMarkers(in text: String) -> String {
        let chars = Array(text)
        var i = 0
        var inCodeLen: Int? = nil
        var stack: [(marker: String, index: Int)] = []

        func appendRemainingMarkers(to base: String) -> String {
            var healed = base
            for entry in stack.reversed() {
                if entry.marker == "~~", healed.hasSuffix("~") {
                    continue
                }
                let after = String(chars[(entry.index + entry.marker.count)...])
                if !after.trimmingCharacters(in: .whitespaces).isEmpty {
                    healed.append(entry.marker)
                }
            }
            return healed
        }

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
            if inCodeLen != nil {
                i += 1
                continue
            }
            if c == "*" || c == "~" {
                let start = i
                while i < chars.count && chars[i] == c {
                    i += 1
                }
                let runLen = i - start
                if runLen > 3 {
                    continue
                }
                let run = String(chars[start..<i])
                if c == "~" && runLen != 2 {
                    if runLen == 1,
                       i == chars.count,
                       let lastOpen = stack.last,
                       lastOpen.marker == "~~",
                       start > lastOpen.index + lastOpen.marker.count,
                       chars[start - 1] != "~",
                       !chars[start - 1].isWhitespace,
                       !String(chars[(lastOpen.index + lastOpen.marker.count)..<start]).trimmingCharacters(in: .whitespaces).isEmpty {
                        stack.removeLast()
                        return appendRemainingMarkers(to: text + "~")
                    }
                    continue
                }
                let prevIsSpace = start == 0 || chars[start - 1].isWhitespace
                let nextIsSpace = i >= chars.count || chars[i].isWhitespace
                if let matchIdx = stack.lastIndex(where: { $0.marker == run }), !prevIsSpace {
                    stack.remove(at: matchIdx)
                } else if c == "*",
                          i == chars.count,
                          !prevIsSpace,
                          let lastOpen = stack.last,
                          lastOpen.marker.first == "*",
                          runLen < lastOpen.marker.count,
                          start > lastOpen.index + lastOpen.marker.count,
                          chars[start - 1] != "*",
                          !String(chars[(lastOpen.index + lastOpen.marker.count)..<start]).trimmingCharacters(in: .whitespaces).isEmpty {
                    let missing = String(repeating: "*", count: lastOpen.marker.count - runLen)
                    stack.removeLast()
                    return appendRemainingMarkers(to: text + missing)
                } else if !nextIsSpace || i == chars.count {
                    stack.append((run, start))
                }
                continue
            }
            i += 1
        }

        guard let lastOpen = stack.last else { return text }
        let trailingAfterLast = String(chars[(lastOpen.index + lastOpen.marker.count)...])
        if stack.count == 1 && trailingAfterLast.trimmingCharacters(in: .whitespaces).isEmpty {
            return String(chars[..<lastOpen.index])
        }
        return appendRemainingMarkers(to: text)
    }

    static func parse(
        _ linkedMarkdown: String,
        isStreaming: Bool = false,
        userMessageMode: Bool = false
    ) -> [MarkdownInlineStyledRun] {
        guard !linkedMarkdown.isEmpty else { return [] }
        let source = isStreaming ? healStreamingInline(linkedMarkdown) : linkedMarkdown
        guard !source.isEmpty else { return [] }

        // Fast-path: pure plain text without any inline Markdown/HTML/autolink triggers bypasses cmark-gfm completely.
        if !mayContainInlineMarkup(source) {
            return [MarkdownInlineStyledRun(text: source, style: MarkdownInlineSpanStyle())]
        }

        let cacheKey = userMessageMode ? ("\u{0001}UM" + source) : source
        if !isStreaming, let hit = InlineParseCache.shared.get(cacheKey) {
            return hit
        }

        let protectedSource: String
        let protectedMap: UserMessageProtectedChars?
        if userMessageMode {
            let protection = protectUserMessageInlineDelimiters(in: source)
            protectedSource = protection.text
            protectedMap = protection.map
        } else {
            protectedSource = source
            protectedMap = nil
        }

        let htmlPrepared: (prepared: String, deltas: [Int: TagDelta], sentinel: Character?)
        if userMessageMode {
            htmlPrepared = (protectedSource, [:], nil)
        } else {
            htmlPrepared = preparePairedHTMLTags(in: protectedSource)
        }
        let (prepared, deltasByID, sentinel) = prepareCJKFriendlyAsteriskEmphasis(
            in: htmlPrepared.prepared,
            existingDeltas: htmlPrepared.deltas,
            existingSentinel: htmlPrepared.sentinel
        )

        var runs: [MarkdownInlineStyledRun]
        if let attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            runs = expandRuns(from: attr, deltasByID: deltasByID, sentinel: sentinel)
        } else {
            // Fallback if Foundation Markdown parsing rejects an unusual sequence.
            runs = [MarkdownInlineStyledRun(text: source, style: MarkdownInlineSpanStyle())]
        }

        if let protectedMap {
            runs = restoreUserMessageProtectedChars(in: runs, map: protectedMap)
        }

        if !isStreaming {
            InlineParseCache.shared.set(runs, for: cacheKey)
        }
        return runs
    }

    private struct UserMessageProtectedChars {
        let singleTilde: Character?
        let rawLessThan: Character?
        let literalUnderscore: Character?

        var isEmpty: Bool {
            singleTilde == nil && rawLessThan == nil && literalUnderscore == nil
        }
    }

    private static func pickUnusedPrivateScalar(avoiding text: String, excluding: Set<Character>) -> Character {
        let pool: [UInt32] = [0xE015, 0xE016, 0xE017, 0xE018, 0xE019, 0xE01A, 0xE01B, 0xE01C, 0xE01D, 0xE01E]
        for code in pool {
            if let scalar = UnicodeScalar(code) {
                let ch = Character(scalar)
                if !excluding.contains(ch), !text.contains(ch) {
                    return ch
                }
            }
        }
        return "\u{E01F}"
    }

    /// Protects characters that should remain literal in sent user messages:
    /// 1. Single `~` (only `~~...~~` triggers strikethrough, matching t3code's `singleTilde: false`).
    /// 2. Raw HTML `<...>` outside valid autolinks so tags/generics render as text instead of disappearing.
    /// 3. Underscores inside paths/filenames (e.g. `a/_b_/c.ts`, `__init__.py`) so they never italicize.
    private static func protectUserMessageInlineDelimiters(in text: String) -> (text: String, map: UserMessageProtectedChars?) {
        guard text.contains("~") || text.contains("<") || text.contains("_") else {
            return (text, nil)
        }

        let literalUnderscoreOffsets = Self.findPathLiteralUnderscoreIndices(in: text)
        var used: Set<Character> = []
        var tildePlaceholder: Character? = nil
        var ltPlaceholder: Character? = nil
        var underscorePlaceholder: Character? = nil

        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let ch = text[cursor]

            // Preserve backslash escapes verbatim.
            if ch == "\\" {
                let next = text.index(after: cursor)
                out.append(ch)
                if next < text.endIndex {
                    out.append(text[next])
                    cursor = text.index(after: next)
                } else {
                    cursor = next
                }
                continue
            }

            // Preserve inline code spans verbatim.
            if ch == "`" {
                let end = MarkdownDocumentParser.advancePastCodeSpan(in: text, from: cursor)
                out.append(contentsOf: text[cursor..<end])
                cursor = end
                continue
            }

            // Preserve Markdown link destinations `](...)` verbatim.
            if ch == "]",
               case let afterBracket = text.index(after: cursor),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                let end = MarkdownDocumentParser.advancePastLinkDestination(in: text, fromOpenParen: afterBracket)
                out.append(contentsOf: text[cursor..<end])
                cursor = end
                continue
            }

            if ch == "~" {
                var runEnd = cursor
                var count = 0
                while runEnd < text.endIndex, text[runEnd] == "~" {
                    count += 1
                    runEnd = text.index(after: runEnd)
                }
                if count == 1 {
                    let ph: Character
                    if let existing = tildePlaceholder {
                        ph = existing
                    } else {
                        ph = pickUnusedPrivateScalar(avoiding: text, excluding: used)
                        tildePlaceholder = ph
                        used.insert(ph)
                    }
                    out.append(ph)
                } else {
                    out.append(contentsOf: text[cursor..<runEnd])
                }
                cursor = runEnd
                continue
            }

            if ch == "<" {
                if let afterAutolink = advancePastUserMessageAutolink(in: text, from: cursor) {
                    out.append(contentsOf: text[cursor..<afterAutolink])
                    cursor = afterAutolink
                    continue
                }
                let ph: Character
                if let existing = ltPlaceholder {
                    ph = existing
                } else {
                    ph = pickUnusedPrivateScalar(avoiding: text, excluding: used)
                    ltPlaceholder = ph
                    used.insert(ph)
                }
                out.append(ph)
                cursor = text.index(after: cursor)
                continue
            }

            if ch == "_", literalUnderscoreOffsets.contains(cursor) {
                var runEnd = cursor
                while runEnd < text.endIndex, text[runEnd] == "_" {
                    runEnd = text.index(after: runEnd)
                }
                let ph: Character
                if let existing = underscorePlaceholder {
                    ph = existing
                } else {
                    ph = pickUnusedPrivateScalar(avoiding: text, excluding: used)
                    underscorePlaceholder = ph
                    used.insert(ph)
                }
                let count = text.distance(from: cursor, to: runEnd)
                for _ in 0..<count {
                    out.append(ph)
                }
                cursor = runEnd
                continue
            }

            out.append(ch)
            cursor = text.index(after: cursor)
        }

        let map = UserMessageProtectedChars(
            singleTilde: tildePlaceholder,
            rawLessThan: ltPlaceholder,
            literalUnderscore: underscorePlaceholder
        )
        return map.isEmpty ? (text, nil) : (out, map)
    }

    private static func restoreUserMessageProtectedChars(
        in runs: [MarkdownInlineStyledRun],
        map: UserMessageProtectedChars
    ) -> [MarkdownInlineStyledRun] {
        guard !map.isEmpty else { return runs }
        return runs.map { run in
            var text = run.text
            if let ph = map.singleTilde, text.contains(ph) {
                text = text.replacingOccurrences(of: String(ph), with: "~")
            }
            if let ph = map.rawLessThan, text.contains(ph) {
                text = text.replacingOccurrences(of: String(ph), with: "<")
            }
            if let ph = map.literalUnderscore, text.contains(ph) {
                text = text.replacingOccurrences(of: String(ph), with: "_")
            }
            return MarkdownInlineStyledRun(text: text, style: run.style)
        }
    }

    /// Finds underscore run start indices that belong to paths, URLs, or filenames (mirroring t3code's `literalUnderscoreRuns`).
    static func findPathLiteralUnderscoreIndices(in text: String) -> Set<String.Index> {
        guard text.contains("_") else { return [] }
        var literal: Set<String.Index> = []

        func isPathTokenChar(_ ch: Character) -> Bool {
            if ch.isLetter || ch.isNumber { return true }
            return "_/.:@%+=&?#-~".contains(ch)
        }

        func isWordScalar(_ ch: Character?) -> Bool {
            guard let ch else { return false }
            return ch.isLetter || ch.isNumber || ch == "_"
        }

        var idx = text.startIndex
        while idx < text.endIndex {
            if !isPathTokenChar(text[idx]) {
                idx = text.index(after: idx)
                continue
            }
            // Do not treat `~~` (strikethrough delimiter) as part of a path token.
            if text[idx] == "~" {
                let next = text.index(after: idx)
                if next < text.endIndex && text[next] == "~" {
                    idx = text.index(after: next)
                    continue
                }
            }
            let tokenStart = idx
            while idx < text.endIndex, isPathTokenChar(text[idx]) {
                // Stop before double-tilde `~~`
                if text[idx] == "~" {
                    let next = text.index(after: idx)
                    if next < text.endIndex && text[next] == "~" { break }
                }
                idx = text.index(after: idx)
            }
            let tokenEnd = idx
            guard tokenEnd > tokenStart else {
                idx = text.index(after: idx)
                continue
            }
            let tokenSlice = text[tokenStart..<tokenEnd]
            guard tokenSlice.contains("_") else { continue }

            // Trim trailing sentence punctuation `.:?`
            var bodyEnd = tokenEnd
            while bodyEnd > tokenStart {
                let prev = text.index(before: bodyEnd)
                if ".:?".contains(text[prev]) {
                    bodyEnd = prev
                } else {
                    break
                }
            }
            guard bodyEnd > tokenStart else { continue }

            // Skip `_yes_/_no_` emphasis alternatives
            let trimmedToken = String(text[tokenStart..<bodyEnd])
            if trimmedToken.contains("/") {
                let slashParts = trimmedToken.split(separator: "/", omittingEmptySubsequences: false)
                if slashParts.count >= 2 && slashParts.allSatisfy({ $0.count >= 3 && $0.hasPrefix("_") && $0.hasSuffix("_") }) {
                    continue
                }
            }

            // Leave trailing underscore run as potential closing emphasis delimiter
            while bodyEnd > tokenStart {
                let prev = text.index(before: bodyEnd)
                if text[prev] == "_" {
                    bodyEnd = prev
                } else {
                    break
                }
            }
            guard bodyEnd > tokenStart else { continue }

            let body = text[tokenStart..<bodyEnd]
            let isPath: Bool = {
                if body.contains("/") {
                    return body.hasPrefix("/") || body.hasPrefix("~/") || body.contains(".") || body.contains(":")
                }
                guard let dotIdx = body.lastIndex(of: ".") else { return false }
                let extPart = body[body.index(after: dotIdx)...]
                guard let first = extPart.first, first.isASCII && first.isLetter else { return false }
                // Allow optional `:line` or `:line:col` suffix
                let parts = extPart.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count <= 3 else { return false }
                guard parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
                for extra in parts.dropFirst() {
                    guard !extra.isEmpty, extra.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
                }
                return true
            }()
            guard isPath else { continue }

            var closesInside = false
            var scan = tokenStart
            while scan < bodyEnd {
                if text[scan] == "_" {
                    let runStart = scan
                    while scan < bodyEnd, text[scan] == "_" {
                        scan = text.index(after: scan)
                    }
                    if runStart > tokenStart {
                        literal.insert(runStart)
                        let afterChar: Character? = scan < bodyEnd ? text[scan] : nil
                        if !isWordScalar(afterChar) {
                            closesInside = true
                        }
                    }
                } else {
                    scan = text.index(after: scan)
                }
            }
            if closesInside, text[tokenStart] == "_" {
                literal.insert(tokenStart)
            }
        }
        return literal
    }

    private static func pickSentinel(avoiding text: String) -> Character {
        let candidates: [Character] = ["\u{E000}", "\u{E001}", "\u{E002}", "\u{E003}", "\u{F8FF}"]
        for ch in candidates where !text.contains(ch) {
            return ch
        }
        return "\u{E000}"
    }

    private static func preparePairedHTMLTags(in text: String) -> (prepared: String, deltas: [Int: TagDelta], sentinel: Character?) {
        guard text.contains("<") else { return (text, [:], nil) }

        var tags: [ScannedTag] = []
        var openStack: [(name: String, index: Int)] = []
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let ch = text[cursor]

            // Skip backslash escapes (e.g. `\<u>`).
            if ch == "\\" {
                let next = text.index(after: cursor)
                cursor = next < text.endIndex ? text.index(after: next) : next
                continue
            }

            // Skip inline code spans (`...`) with exact backtick run length matching.
            if ch == "`" {
                cursor = MarkdownDocumentParser.advancePastCodeSpan(in: text, from: cursor)
                continue
            }

            // Skip Markdown link destination `](...)`.
            if ch == "]",
               case let afterBracket = text.index(after: cursor),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                cursor = MarkdownDocumentParser.advancePastLinkDestination(in: text, fromOpenParen: afterBracket)
                continue
            }

            if ch == "<", let parsed = parseHTMLTag(in: text, from: cursor) {
                let tagIdx = tags.count
                tags.append(parsed)
                if parsed.isClosing {
                    if let matchPos = openStack.lastIndex(where: { $0.name == parsed.name }) {
                        let openIdx = openStack[matchPos].index
                        openStack.removeSubrange(matchPos..<openStack.count)
                        let pairID = openIdx
                        tags[openIdx].pairID = pairID
                        tags[tagIdx].pairID = pairID
                    }
                } else if !parsed.delta.isEmpty {
                    openStack.append((parsed.name, tagIdx))
                }
                cursor = parsed.range.upperBound
                continue
            }

            cursor = text.index(after: cursor)
        }

        let pairedTags = tags.filter { $0.pairID != nil }
        guard !pairedTags.isEmpty else { return (text, [:], nil) }

        let sentinel = pickSentinel(avoiding: text)
        var deltasByID: [Int: TagDelta] = [:]
        var output = ""
        output.reserveCapacity(text.count)
        var last = text.startIndex

        for tag in pairedTags {
            output.append(contentsOf: text[last..<tag.range.lowerBound])
            if let pairID = tag.pairID {
                if tag.isClosing {
                    output.append(sentinel)
                    output.append("C")
                    output.append(String(pairID))
                    output.append(sentinel)
                } else {
                    deltasByID[pairID] = tag.delta
                    output.append(sentinel)
                    output.append("O")
                    output.append(String(pairID))
                    output.append(sentinel)
                }
            }
            last = tag.range.upperBound
        }
        output.append(contentsOf: text[last..<text.endIndex])
        return (output, deltasByID, sentinel)
    }

    private struct AsteriskDelimiterRun {
        let range: Range<String.Index>
        let originalCount: Int
        var remaining: Int
        let canOpen: Bool
        let canClose: Bool
        var linkScopeID: Int
        var escapeAsLiteral: Bool = false
    }

    private static func isASCIIAlnum(_ ch: Character?) -> Bool {
        guard let scalar = ch?.unicodeScalars.first, ch?.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x5F
    }

    private static func isASCIIDigit(_ ch: Character?) -> Bool {
        guard let scalar = ch?.unicodeScalars.first, ch?.unicodeScalars.count == 1 else { return false }
        return scalar.value >= 0x30 && scalar.value <= 0x39
    }

    /// Detects math/Python exponentiation like `x**2 + y**2` or `2**10` so `**` is kept literal
    /// instead of falsely bolding `2 + y`, without interfering with `支持**100%**可用` or `Item**1**`.
    private static func isLikelyExponentiationOperator(
        in text: String,
        runCount: Int,
        runEnd: String.Index,
        charBefore: Character?,
        charAfter: Character?
    ) -> Bool {
        guard runCount == 2, isASCIIAlnum(charBefore), isASCIIDigit(charAfter) else {
            return false
        }
        var scan = runEnd
        while scan < text.endIndex, isASCIIDigit(text[scan]) {
            scan = text.index(after: scan)
        }
        // If digits are immediately followed by a closing `**` (e.g. `Item**1**`), treat as bold emphasis.
        if scan < text.endIndex, text[scan...].hasPrefix("**") {
            return false
        }
        return true
    }

    private struct PairedEmphasisTag {
        let pairID: Int
        let openDelimIndex: Int
        let closeDelimIndex: Int
        let isBold: Bool
    }

    /// Resolves `*` / `**` / `***` emphasis delimiters using CommonMark's delimiter-stack rules
    /// while relaxing punctuation-adjacent flanking checks so CJK text & fullwidth punctuation
    /// immediately adjacent to `**...**` (e.g. `一套**规则（Resolver）**把`) render reliably.
    private static func prepareCJKFriendlyAsteriskEmphasis(
        in text: String,
        existingDeltas: [Int: TagDelta],
        existingSentinel: Character?
    ) -> (prepared: String, deltas: [Int: TagDelta], sentinel: Character?) {
        guard text.contains("*") else {
            return (text, existingDeltas, existingSentinel)
        }

        var delimiters: [AsteriskDelimiterRun] = []
        var bracketStack: [Int] = []
        var nextLinkScopeID = 1
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let ch = text[cursor]

            // Skip backslash escapes (`\*`, `\\`, ...).
            if ch == "\\" {
                let next = text.index(after: cursor)
                cursor = next < text.endIndex ? text.index(after: next) : next
                continue
            }

            // Skip inline code spans (`...`, ``...``, ...).
            if ch == "`" {
                cursor = MarkdownDocumentParser.advancePastCodeSpan(in: text, from: cursor)
                continue
            }

            // Skip existing sentinel tokens (`\u{E000}O0\u{E000}`).
            if let existingSentinel, ch == existingSentinel,
               let afterToken = advancePastSentinelToken(in: text, from: cursor, sentinel: existingSentinel) {
                cursor = afterToken
                continue
            }

            // Skip autolinks (`<https://...>`, `<mailto:...>`).
            if ch == "<", let afterAutolink = advancePastAutolink(in: text, from: cursor) {
                cursor = afterAutolink
                continue
            }

            // Track `[...]` link text boundaries so delimiters inside link text don't pair outside.
            if ch == "[" {
                bracketStack.append(delimiters.count)
                cursor = text.index(after: cursor)
                continue
            }

            if ch == "]",
               case let afterBracket = text.index(after: cursor),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                if let openDelimStart = bracketStack.popLast(), openDelimStart < delimiters.count {
                    let scope = nextLinkScopeID
                    nextLinkScopeID += 1
                    for idx in openDelimStart..<delimiters.count where delimiters[idx].linkScopeID == 0 {
                        delimiters[idx].linkScopeID = scope
                    }
                }
                cursor = MarkdownDocumentParser.advancePastLinkDestination(in: text, fromOpenParen: afterBracket)
                continue
            }

            if ch == "]" {
                _ = bracketStack.popLast()
                cursor = text.index(after: cursor)
                continue
            }

            if ch == "*" {
                var runEnd = cursor
                var count = 0
                while runEnd < text.endIndex, text[runEnd] == "*" {
                    count += 1
                    runEnd = text.index(after: runEnd)
                }
                let charBefore = previousVisibleChar(in: text, before: cursor, sentinel: existingSentinel)
                let charAfter = nextVisibleChar(in: text, from: runEnd, sentinel: existingSentinel)
                let isExponentOp = isLikelyExponentiationOperator(
                    in: text,
                    runCount: count,
                    runEnd: runEnd,
                    charBefore: charBefore,
                    charAfter: charAfter
                )
                let precededByWhitespace = charBefore?.isWhitespace ?? true
                let followedByWhitespace = charAfter?.isWhitespace ?? true
                delimiters.append(AsteriskDelimiterRun(
                    range: cursor..<runEnd,
                    originalCount: count,
                    remaining: count,
                    canOpen: !isExponentOp && !followedByWhitespace,
                    canClose: !isExponentOp && !precededByWhitespace,
                    linkScopeID: 0,
                    escapeAsLiteral: isExponentOp
                ))
                cursor = runEnd
                continue
            }

            cursor = text.index(after: cursor)
        }

        guard delimiters.count >= 2 else {
            return (text, existingDeltas, existingSentinel)
        }

        var nextPairID = (existingDeltas.keys.max() ?? -1) + 1
        var pairedTags: [PairedEmphasisTag] = []
        var openerStack: [Int] = []

        for closerIdx in delimiters.indices {
            // Evaluate as a closer first, then push as a potential opener if remaining > 0.
            while delimiters[closerIdx].canClose && delimiters[closerIdx].remaining > 0 {
                let closerScope = delimiters[closerIdx].linkScopeID
                var matchedPos: Int? = nil
                var searchPos = openerStack.count - 1
                while searchPos >= 0 {
                    let openerIdx = openerStack[searchPos]
                    let opener = delimiters[openerIdx]
                    let closer = delimiters[closerIdx]
                    if opener.remaining > 0 && opener.linkScopeID == closerScope {
                        // CommonMark rule of 3: prevent accidental mismatched runs when either can both open and close.
                        let ruleOfThreeBlocked = (opener.canOpen && opener.canClose || closer.canOpen && closer.canClose)
                            && (opener.originalCount + closer.originalCount) % 3 == 0
                            && (opener.originalCount % 3 != 0 || closer.originalCount % 3 != 0)
                        if !ruleOfThreeBlocked {
                            matchedPos = searchPos
                            break
                        }
                    }
                    searchPos -= 1
                }

                guard let pos = matchedPos else { break }
                let openerIdx = openerStack[pos]
                let useBold = delimiters[openerIdx].remaining >= 2 && delimiters[closerIdx].remaining >= 2
                let consumed = useBold ? 2 : 1

                let pairID = nextPairID
                nextPairID += 1
                pairedTags.append(PairedEmphasisTag(
                    pairID: pairID,
                    openDelimIndex: openerIdx,
                    closeDelimIndex: closerIdx,
                    isBold: useBold
                ))

                delimiters[openerIdx].remaining -= consumed
                delimiters[closerIdx].remaining -= consumed

                // Discard any unmatched openers strictly between openerIdx and closerIdx.
                if pos + 1 < openerStack.count {
                    openerStack.removeSubrange((pos + 1)..<openerStack.count)
                }
                if delimiters[openerIdx].remaining == 0 {
                    openerStack.remove(at: pos)
                }
            }

            if delimiters[closerIdx].canOpen && delimiters[closerIdx].remaining > 0 {
                openerStack.append(closerIdx)
            }
        }

        let hasEscapedExponent = delimiters.contains(where: \.escapeAsLiteral)
        guard !pairedTags.isEmpty || hasEscapedExponent else {
            return (text, existingDeltas, existingSentinel)
        }

        let sentinel = pairedTags.isEmpty ? existingSentinel : (existingSentinel ?? pickSentinel(avoiding: text))
        var deltas = existingDeltas
        var openingByDelim: [Int: [PairedEmphasisTag]] = [:]
        var closingByDelim: [Int: [PairedEmphasisTag]] = [:]

        for tag in pairedTags {
            deltas[tag.pairID] = tag.isBold ? TagDelta(bold: true) : TagDelta(italic: true)
            openingByDelim[tag.openDelimIndex, default: []].append(tag)
            closingByDelim[tag.closeDelimIndex, default: []].append(tag)
        }

        var output = ""
        output.reserveCapacity(text.count + pairedTags.count * 8 + (hasEscapedExponent ? 8 : 0))
        var last = text.startIndex

        for idx in delimiters.indices {
            let delim = delimiters[idx]
            let opens = (openingByDelim[idx] ?? []).sorted { lhs, rhs in
                if lhs.closeDelimIndex != rhs.closeDelimIndex {
                    return lhs.closeDelimIndex > rhs.closeDelimIndex
                }
                return lhs.isBold && !rhs.isBold
            }
            let closes = (closingByDelim[idx] ?? []).sorted { lhs, rhs in
                if lhs.openDelimIndex != rhs.openDelimIndex {
                    return lhs.openDelimIndex > rhs.openDelimIndex
                }
                return !lhs.isBold && rhs.isBold
            }

            if opens.isEmpty && closes.isEmpty && !delim.escapeAsLiteral {
                continue
            }

            output.append(contentsOf: text[last..<delim.range.lowerBound])
            if let sentinel {
                for tag in closes {
                    output.append(sentinel)
                    output.append("C")
                    output.append(String(tag.pairID))
                    output.append(sentinel)
                }
            }
            if delim.escapeAsLiteral {
                output.append(String(repeating: "\\*", count: delim.originalCount))
            } else if delim.remaining > 0 {
                output.append(String(repeating: "*", count: delim.remaining))
            }
            if let sentinel {
                for tag in opens {
                    output.append(sentinel)
                    output.append("O")
                    output.append(String(tag.pairID))
                    output.append(sentinel)
                }
            }
            last = delim.range.upperBound
        }

        output.append(contentsOf: text[last..<text.endIndex])
        return (output, deltas, sentinel)
    }

    private static func advancePastSentinelToken(
        in text: String,
        from start: String.Index,
        sentinel: Character
    ) -> String.Index? {
        guard start < text.endIndex, text[start] == sentinel else { return nil }
        let kindIdx = text.index(after: start)
        guard kindIdx < text.endIndex, text[kindIdx] == "O" || text[kindIdx] == "C" else { return nil }
        var cursor = text.index(after: kindIdx)
        let digitStart = cursor
        while cursor < text.endIndex, text[cursor].isASCII && text[cursor].isNumber {
            cursor = text.index(after: cursor)
        }
        guard digitStart < cursor, cursor < text.endIndex, text[cursor] == sentinel else { return nil }
        return text.index(after: cursor)
    }

    /// Strict autolink scanner for user messages so C++/Rust generics like `std::vector<std::string>`
    /// or `Vec<crate::Foo>` stay literal text instead of being treated as `<scheme:...>` autolinks.
    private static func advancePastUserMessageAutolink(in text: String, from start: String.Index) -> String.Index? {
        guard start < text.endIndex, text[start] == "<" else { return nil }
        let contentStart = text.index(after: start)
        var cursor = contentStart
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == ">" {
                let inner = String(text[contentStart..<cursor])
                guard !inner.isEmpty, !inner.contains("::") else { return nil }
                let lower = inner.lowercased()
                let validSchemes = ["https://", "http://", "mailto:", "ftp://", "ftps://", "file://", "ssh://", "git://", "tel:"]
                if validSchemes.contains(where: { lower.hasPrefix($0) && inner.count > $0.count }) {
                    return text.index(after: cursor)
                }
                // Strict email autolink: `local@domain.tld` without `:` or whitespace
                if !inner.contains(":"),
                   let atIdx = inner.firstIndex(of: "@"),
                   atIdx > inner.startIndex,
                   inner[inner.index(after: atIdx)...].firstIndex(of: "@") == nil {
                    let domain = inner[inner.index(after: atIdx)...]
                    if let dotIdx = domain.firstIndex(of: "."),
                       dotIdx > domain.startIndex,
                       domain.index(after: dotIdx) < domain.endIndex {
                        return text.index(after: cursor)
                    }
                }
                return nil
            }
            if ch.isWhitespace || ch == "<" {
                return nil
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func advancePastAutolink(in text: String, from start: String.Index) -> String.Index? {
        guard start < text.endIndex, text[start] == "<" else { return nil }
        var cursor = text.index(after: start)
        var sawSchemeOrAt = false
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == ">" {
                return sawSchemeOrAt ? text.index(after: cursor) : nil
            }
            if ch.isWhitespace || ch == "<" {
                return nil
            }
            if ch == ":" || ch == "@" {
                sawSchemeOrAt = true
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func previousVisibleChar(
        in text: String,
        before index: String.Index,
        sentinel: Character?
    ) -> Character? {
        var cursor = index
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            if let sentinel, text[cursor] == sentinel {
                var tokenStart = cursor
                while tokenStart > text.startIndex {
                    let prev = text.index(before: tokenStart)
                    if text[prev] == sentinel {
                        cursor = prev
                        break
                    }
                    tokenStart = prev
                }
                continue
            }
            return text[cursor]
        }
        return nil
    }

    private static func nextVisibleChar(
        in text: String,
        from index: String.Index,
        sentinel: Character?
    ) -> Character? {
        var cursor = index
        while cursor < text.endIndex {
            if let sentinel,
               text[cursor] == sentinel,
               let after = advancePastSentinelToken(in: text, from: cursor, sentinel: sentinel) {
                cursor = after
                continue
            }
            return text[cursor]
        }
        return nil
    }

    private static func parseHTMLTag(in text: String, from start: String.Index) -> ScannedTag? {
        guard start < text.endIndex, text[start] == "<" else { return nil }
        var cursor = text.index(after: start)
        guard cursor < text.endIndex else { return nil }

        var isClosing = false
        if text[cursor] == "/" {
            isClosing = true
            cursor = text.index(after: cursor)
        }

        let nameStart = cursor
        while cursor < text.endIndex, text[cursor].isASCII && (text[cursor].isLetter || text[cursor].isNumber) {
            cursor = text.index(after: cursor)
        }
        guard nameStart < cursor else { return nil }
        let name = text[nameStart..<cursor].lowercased()
        guard supportedTagNames.contains(name) else { return nil }

        // Must be followed by whitespace, `/`, or `>`.
        guard cursor < text.endIndex else { return nil }
        let afterName = text[cursor]
        guard afterName == ">" || afterName == "/" || afterName.isWhitespace else { return nil }

        let attrStart = cursor
        var quote: Character? = nil
        var foundClose: String.Index? = nil
        while cursor < text.endIndex {
            let c = text[cursor]
            if let q = quote {
                if c == q { quote = nil }
            } else {
                if c == "\"" || c == "'" {
                    quote = c
                } else if c == ">" {
                    foundClose = cursor
                    break
                } else if c == "<" || c == "\n" {
                    return nil
                }
            }
            cursor = text.index(after: cursor)
        }
        guard let closeBracket = foundClose else { return nil }
        let tagEnd = text.index(after: closeBracket)
        let rawAttrs = String(text[attrStart..<closeBracket]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Ignore self-closing tags like `<span />`.
        if !isClosing && rawAttrs.hasSuffix("/") { return nil }

        let delta = isClosing ? TagDelta() : tagDelta(for: name, rawAttrs: rawAttrs)
        if !isClosing && delta.isEmpty {
            return nil
        }

        return ScannedTag(range: start..<tagEnd, name: name, isClosing: isClosing, delta: delta, pairID: nil)
    }

    private static let supportedTagNames: Set<String> = [
        "u", "ins",
        "b", "strong",
        "i", "em",
        "s", "del", "strike",
        "light", "thin", "extralight", "medium", "semibold",
        "serif", "sans", "mono",
        "mark", "kbd", "small", "sup", "sub",
        "font", "span",
    ]

    private static func tagDelta(for name: String, rawAttrs: String) -> TagDelta {
        switch name {
        case "u", "ins": return TagDelta(underline: true)
        case "b", "strong": return TagDelta(bold: true)
        case "i", "em": return TagDelta(italic: true)
        case "s", "del", "strike": return TagDelta(strikethrough: true)
        case "light": return TagDelta(weightOverride: .light)
        case "thin": return TagDelta(weightOverride: .thin)
        case "extralight": return TagDelta(weightOverride: .extraLight)
        case "medium": return TagDelta(weightOverride: .medium)
        case "semibold": return TagDelta(weightOverride: .semiBold)
        case "serif": return TagDelta(familyOverride: .serif)
        case "sans": return TagDelta(familyOverride: .sans)
        case "mono": return TagDelta(familyOverride: .mono)
        case "mark": return TagDelta(highlight: true)
        case "kbd": return TagDelta(kbd: true)
        case "small": return TagDelta(small: true)
        case "sup": return TagDelta(baselineMode: .superscript)
        case "sub": return TagDelta(baselineMode: .subscript)
        case "font":
            guard let face = extractAttribute("face", from: rawAttrs),
                  let family = parseFontFamily(face) else { return TagDelta() }
            return TagDelta(familyOverride: family)
        case "span":
            guard let styleAttr = extractAttribute("style", from: rawAttrs) else { return TagDelta() }
            return parseCSSStyle(styleAttr)
        default:
            return TagDelta()
        }
    }

    /// Extracts an HTML attribute value directly from `rawAttrs` using ASCII case-insensitive matching
    /// without mixing indices across `lowercased()` (safe for Turkish `İ` and multi-scalar Unicode characters).
    static func extractAttribute(_ attrName: String, from rawAttrs: String) -> String? {
        guard !rawAttrs.isEmpty, !attrName.isEmpty else { return nil }
        let targetBytes = Array(attrName.lowercased().utf8)
        var cursor = rawAttrs.startIndex

        while cursor < rawAttrs.endIndex {
            // Skip leading whitespace.
            while cursor < rawAttrs.endIndex, rawAttrs[cursor].isWhitespace {
                cursor = rawAttrs.index(after: cursor)
            }
            guard cursor < rawAttrs.endIndex else { break }

            // Read attribute name token up to whitespace or `=`.
            let nameStart = cursor
            while cursor < rawAttrs.endIndex, !rawAttrs[cursor].isWhitespace, rawAttrs[cursor] != "=" {
                cursor = rawAttrs.index(after: cursor)
            }
            let nameEnd = cursor
            let nameSlice = rawAttrs[nameStart..<nameEnd]

            var isMatch = (nameSlice.utf8.count == targetBytes.count)
            if isMatch {
                var i = 0
                for byte in nameSlice.utf8 {
                    let lowerByte = (byte >= 65 && byte <= 90) ? (byte + 32) : byte
                    if lowerByte != targetBytes[i] {
                        isMatch = false
                        break
                    }
                    i += 1
                }
            }

            while cursor < rawAttrs.endIndex, rawAttrs[cursor].isWhitespace {
                cursor = rawAttrs.index(after: cursor)
            }
            guard cursor < rawAttrs.endIndex, rawAttrs[cursor] == "=" else {
                continue
            }

            // Consume `=` and whitespace before value.
            cursor = rawAttrs.index(after: cursor)
            while cursor < rawAttrs.endIndex, rawAttrs[cursor].isWhitespace {
                cursor = rawAttrs.index(after: cursor)
            }
            guard cursor < rawAttrs.endIndex else { return nil }

            let firstChar = rawAttrs[cursor]
            if firstChar == "\"" || firstChar == "'" {
                let contentStart = rawAttrs.index(after: cursor)
                guard let endQuote = rawAttrs[contentStart...].firstIndex(of: firstChar) else {
                    return nil
                }
                cursor = rawAttrs.index(after: endQuote)
                if isMatch {
                    return String(rawAttrs[contentStart..<endQuote])
                }
            } else {
                let valStart = cursor
                while cursor < rawAttrs.endIndex, !rawAttrs[cursor].isWhitespace {
                    cursor = rawAttrs.index(after: cursor)
                }
                if isMatch {
                    return String(rawAttrs[valStart..<cursor])
                }
            }
        }
        return nil
    }

    private static func parseCSSStyle(_ css: String) -> TagDelta {
        var delta = TagDelta()
        for declaration in css.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let prop = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerVal = val.lowercased()

            switch prop {
            case "font-family":
                if let family = parseFontFamily(val) {
                    delta.familyOverride = family
                }
            case "font-weight":
                switch lowerVal {
                case "100", "thin": delta.weightOverride = .thin
                case "200", "extralight", "extra-light", "ultralight": delta.weightOverride = .extraLight
                case "300", "light", "lighter": delta.weightOverride = .light
                case "400", "normal", "regular": delta.weightOverride = .regular
                case "500", "medium": delta.weightOverride = .medium
                case "600", "semibold", "semi-bold", "demibold": delta.weightOverride = .semiBold
                case "700", "bold", "bolder": delta.bold = true
                case "800", "extrabold", "extra-bold", "heavy": delta.weightOverride = .extraBold
                case "900", "black": delta.weightOverride = .black
                default: break
                }
            case "font-style":
                if lowerVal.contains("italic") || lowerVal.contains("oblique") {
                    delta.italic = true
                }
            case "text-decoration", "text-decoration-line":
                if lowerVal.contains("underline") {
                    delta.underline = true
                }
                if lowerVal.contains("line-through") {
                    delta.strikethrough = true
                }
            case "background", "background-color":
                if !lowerVal.isEmpty && lowerVal != "none" && lowerVal != "transparent" {
                    delta.highlight = true
                }
            default:
                break
            }
        }
        return delta
    }

    private static func parseFontFamily(_ raw: String) -> MarkdownInlineFontFamily? {
        let candidates = raw.split(separator: ",").map { part in
            part.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }.filter { !$0.isEmpty }

        for candidate in candidates {
            let lower = candidate.lowercased()
            switch lower {
            case "serif": return .serif
            case "sans", "sans-serif", "system-ui", "-apple-system": return .sans
            case "mono", "monospace", "ui-monospace": return .mono
            default:
                if SystemFonts.resolvedFamilyName(for: candidate) != nil {
                    return .custom(candidate)
                }
            }
        }
        if let first = candidates.first {
            return .custom(first)
        }
        return nil
    }

    private static func expandRuns(
        from attr: AttributedString,
        deltasByID: [Int: TagDelta],
        sentinel: Character?
    ) -> [MarkdownInlineStyledRun] {
        var result: [MarkdownInlineStyledRun] = []
        var activeStack: [(id: Int, delta: TagDelta)] = []

        func appendSegment(_ text: String, intent: InlinePresentationIntent?, link: URL?) {
            guard !text.isEmpty else { return }
            var style = MarkdownInlineSpanStyle()
            if let intent {
                style.isCode = intent.contains(.code)
                style.isBold = intent.contains(.stronglyEmphasized)
                style.isItalic = intent.contains(.emphasized)
                style.isStrikethrough = intent.contains(.strikethrough)
            }
            style.link = link
            for entry in activeStack {
                entry.delta.apply(to: &style)
            }
            if let last = result.last, last.style == style {
                result[result.count - 1] = MarkdownInlineStyledRun(text: last.text + text, style: style)
            } else {
                result.append(MarkdownInlineStyledRun(text: text, style: style))
            }
        }

        for run in attr.runs {
            let fragment = String(attr[run.range].characters)
            let intent = run[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self]
            let link = run[AttributeScopes.FoundationAttributes.LinkAttribute.self]

            guard let sentinel,
                  !(intent?.contains(.code) ?? false),
                  fragment.contains(sentinel) else {
                appendSegment(fragment, intent: intent, link: link)
                continue
            }

            var cursor = fragment.startIndex
            while cursor < fragment.endIndex {
                guard let firstSent = fragment[cursor...].firstIndex(of: sentinel) else {
                    appendSegment(String(fragment[cursor..<fragment.endIndex]), intent: intent, link: link)
                    break
                }
                if cursor < firstSent {
                    appendSegment(String(fragment[cursor..<firstSent]), intent: intent, link: link)
                }
                let kindIdx = fragment.index(after: firstSent)
                guard kindIdx < fragment.endIndex else {
                    appendSegment(String(fragment[firstSent..<fragment.endIndex]), intent: intent, link: link)
                    break
                }
                let kind = fragment[kindIdx]
                let digitsStart = fragment.index(after: kindIdx)
                if (kind == "O" || kind == "C"),
                   let closeSent = fragment[digitsStart...].firstIndex(of: sentinel),
                   let pairID = Int(fragment[digitsStart..<closeSent]) {
                    if kind == "O", let delta = deltasByID[pairID] {
                        activeStack.append((pairID, delta))
                    } else if kind == "C", let matchIdx = activeStack.lastIndex(where: { $0.id == pairID }) {
                        activeStack.remove(at: matchIdx)
                    }
                    cursor = fragment.index(after: closeSent)
                } else {
                    appendSegment(String(fragment[firstSent...kindIdx]), intent: intent, link: link)
                    cursor = digitsStart
                }
            }
        }
        return result
    }
}

// MARK: - Source Line Locator

/// Maps rendered Markdown selections back to approximate 1-based line ranges in raw `.md` source.
enum MarkdownDocumentSourceLocator {
    private static let headingPrefixRegex = try? NSRegularExpression(pattern: #"^#{1,6}\s+"#)
    private static let listPrefixRegex = try? NSRegularExpression(pattern: #"^(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?"#)
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)
    private static let htmlTagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#)

    private final class IndexCache: @unchecked Sendable {
        static let shared = IndexCache()

        private final class Entry: @unchecked Sendable {
            let sourceLines: [String]
            private let lock = NSLock()
            private var _strippedLines: [String]?

            init(sourceLines: [String]) {
                self.sourceLines = sourceLines
            }

            func strippedLines() -> [String] {
                lock.lock()
                if let hit = _strippedLines {
                    lock.unlock()
                    return hit
                }
                lock.unlock()

                let stripped = sourceLines.map(MarkdownDocumentSourceLocator.stripInlineAndBlockSyntax)
                lock.lock()
                if _strippedLines == nil {
                    _strippedLines = stripped
                }
                let result = _strippedLines ?? stripped
                lock.unlock()
                return result
            }
        }

        private let cache = BoundedLRUCache<String, Entry>(
            maxEntries: 8,
            maxBytes: 4 * 1024 * 1024
        )

        private func entry(for markdownSource: String) -> Entry {
            if let hit = cache.get(markdownSource) {
                return hit
            }
            let normalizedSource = markdownSource
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let lines = normalizedSource.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let created = Entry(sourceLines: lines)
            cache.set(created, for: markdownSource, cost: max(256, markdownSource.utf8.count * 3))
            return created
        }

        func sourceLines(for markdownSource: String) -> [String] {
            entry(for: markdownSource).sourceLines
        }

        func strippedLines(for markdownSource: String, sourceLines: [String]) -> [String] {
            entry(for: markdownSource).strippedLines()
        }
    }

    static func lineRange(forSelectedText selectedText: String, in markdownSource: String) -> ClosedRange<Int> {
        let trimmedSelection = selectedText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSelection.isEmpty, !markdownSource.isEmpty else { return 1...1 }

        let sourceLines = IndexCache.shared.sourceLines(for: markdownSource)
        guard !sourceLines.isEmpty else { return 1...1 }

        let selectionLines = trimmedSelection
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let firstSeg = selectionLines.first else { return 1...1 }

        if selectionLines.count == 1 {
            if let idx = findLineIndex(matching: firstSeg, in: sourceLines, markdownSource: markdownSource, from: 0) {
                return (idx + 1)...(idx + 1)
            }
            return 1...1
        }

        let lastSeg = selectionLines.last ?? firstSeg
        if let startIdx = findLineIndex(matching: firstSeg, in: sourceLines, markdownSource: markdownSource, from: 0) {
            if let endIdx = findLineIndex(matching: lastSeg, in: sourceLines, markdownSource: markdownSource, from: startIdx) {
                return (startIdx + 1)...(endIdx + 1)
            }
            return (startIdx + 1)...(startIdx + 1)
        }
        return 1...1
    }

    private static func findLineIndex(
        matching needle: String,
        in sourceLines: [String],
        markdownSource: String,
        from startIndex: Int
    ) -> Int? {
        guard startIndex < sourceLines.count else { return nil }
        let normalizedNeedle = collapseWhitespace(needle)
        guard !normalizedNeedle.isEmpty else { return nil }

        for idx in startIndex..<sourceLines.count {
            if sourceLines[idx].contains(needle) || collapseWhitespace(sourceLines[idx]).contains(normalizedNeedle) {
                return idx
            }
        }
        let strippedLines = IndexCache.shared.strippedLines(for: markdownSource, sourceLines: sourceLines)
        for idx in startIndex..<strippedLines.count {
            let stripped = strippedLines[idx]
            if !stripped.isEmpty && (stripped.contains(normalizedNeedle) || (normalizedNeedle.count >= 6 && normalizedNeedle.contains(stripped))) {
                return idx
            }
        }
        return nil
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func replacingRegex(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex, !text.isEmpty else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func stripInlineAndBlockSyntax(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        // Strip blockquote prefixes (`> `)
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("#") {
            s = replacingRegex(headingPrefixRegex, in: s, with: "")
        }
        s = replacingRegex(listPrefixRegex, in: s, with: "")
        if s.contains("[") {
            s = replacingRegex(markdownLinkRegex, in: s, with: "$1")
        }
        if s.contains("<") {
            s = replacingRegex(htmlTagRegex, in: s, with: "")
        }
        for token in ["***", "**", "__", "~~", "`"] where s.contains(token) {
            s = s.replacingOccurrences(of: token, with: "")
        }
        return collapseWhitespace(s)
    }
}

// MARK: - SwiftUI Markdown Renderer

/// Stable scroll-target identifier for rows inside `AlmaMarkdownView` when anchor-assisted
/// scroll restoration is enabled (used by `MarkdownFilePreviewView`).
struct AlmaMarkdownRowAnchorID: Hashable {
    let index: Int
}

/// Lightweight registry tracking currently mounted row anchor views inside a preview `ScrollView`
/// so leaving a `LazyVStack` document captures the exact topmost visible row in O(visible rows)
/// without per-frame SwiftUI `PreferenceKey` churn.
@MainActor
final class AlmaMarkdownRowAnchorRegistry {
    private struct WeakView {
        weak var view: NSView?
    }

    private var anchorsByIndex: [Int: WeakView] = [:]

    func register(_ view: NSView, for index: Int) {
        anchorsByIndex[index] = WeakView(view: view)
    }

    func unregister(_ view: NSView, for index: Int) {
        if anchorsByIndex[index]?.view === view || anchorsByIndex[index]?.view == nil {
            anchorsByIndex.removeValue(forKey: index)
        }
    }

    func reset() {
        anchorsByIndex.removeAll(keepingCapacity: true)
    }

    /// Returns the topmost visible (or straddling viewport top) mounted row and its vertical delta
    /// relative to the clip view's visual top edge (`> 0` means the row starts below viewport top,
    /// `< 0` means the row's top edge is scrolled above viewport top).
    func topmostVisibleRow(in scrollView: NSScrollView) -> (rowIndex: Int, deltaY: CGFloat)? {
        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        let isFlipped = clipView.isFlipped
        var best: (index: Int, deltaY: CGFloat, score: CGFloat)? = nil
        var deadKeys: [Int] = []

        for (index, box) in anchorsByIndex {
            guard let view = box.view, view.window === scrollView.window else {
                deadKeys.append(index)
                continue
            }
            let rectInClip = clipView.convert(view.bounds, from: view)
            let deltaFromTop: CGFloat = isFlipped
                ? (rectInClip.minY - clipBounds.minY)
                : (clipBounds.maxY - rectInClip.maxY)
            // Prefer the last row whose top is at or slightly above viewport top, else the first visible row below top.
            if deltaFromTop <= 8 {
                let score = -deltaFromTop // smaller is closer to viewport top
                if let current = best {
                    if current.deltaY > 8 || score < current.score {
                        best = (index, deltaFromTop, score)
                    }
                } else {
                    best = (index, deltaFromTop, score)
                }
            } else if deltaFromTop < clipBounds.height {
                let score = deltaFromTop + 10_000
                if best == nil || (best!.deltaY > 8 && score < best!.score) {
                    best = (index, deltaFromTop, score)
                }
            }
        }
        for key in deadKeys {
            anchorsByIndex.removeValue(forKey: key)
        }
        guard let best else { return nil }
        return (best.index, best.deltaY)
    }

    /// Current vertical delta of a mounted row relative to the clip view's visual top edge.
    func verticalDelta(forRowIndex index: Int, in scrollView: NSScrollView) -> CGFloat? {
        guard let view = anchorsByIndex[index]?.view,
              view.window === scrollView.window else {
            return nil
        }
        let clipView = scrollView.contentView
        let rectInClip = clipView.convert(view.bounds, from: view)
        return clipView.isFlipped
            ? (rectInClip.minY - clipView.bounds.minY)
            : (clipView.bounds.maxY - rectInClip.maxY)
    }
}

private struct AlmaMarkdownRowAnchorMarker: NSViewRepresentable {
    let index: Int
    let registry: AlmaMarkdownRowAnchorRegistry

    final class MarkerView: NSView {
        var rowIndex: Int = 0
        weak var registry: AlmaMarkdownRowAnchorRegistry?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                registry?.register(self, for: rowIndex)
            } else {
                registry?.unregister(self, for: rowIndex)
            }
        }
    }

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView(frame: .zero)
        view.rowIndex = index
        view.registry = registry
        registry.register(view, for: index)
        return view
    }

    func updateNSView(_ nsView: MarkerView, context: Context) {
        if nsView.rowIndex != index || nsView.registry !== registry {
            nsView.registry?.unregister(nsView, for: nsView.rowIndex)
            nsView.rowIndex = index
            nsView.registry = registry
            registry.register(nsView, for: index)
        }
    }

    static func dismantleNSView(_ nsView: MarkerView, coordinator: ()) {
        nsView.registry?.unregister(nsView, for: nsView.rowIndex)
    }
}

private struct OptionalRowAnchorModifier: ViewModifier {
    let index: Int
    let registry: AlmaMarkdownRowAnchorRegistry?

    func body(content: Content) -> some View {
        if let registry {
            content
                .id(AlmaMarkdownRowAnchorID(index: index))
                .background(alignment: .topLeading) {
                    AlmaMarkdownRowAnchorMarker(index: index, registry: registry)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
        } else {
            content
        }
    }
}

// MARK: - Streaming Reveal Buffer & Controller

/// Adaptive catch-up byte-reveal buffer for streaming Markdown.
/// Smooths bursty token arrivals into steady 60Hz output aligned to valid UTF-8 / word / CJK / newline boundaries.
struct MarkdownStreamingRevealBuffer: Sendable {
    let catchUpSeconds: Double
    let minBytesPerSecond: Double
    let maxFrameDeltaSeconds: Double
    let clampedFallbackDeltaSeconds: Double
    let immediateThresholdBytes: Int

    private(set) var targetText: String = ""
    private(set) var displayedUTF8Count: Int = 0
    private var byteAccumulator: Double = 0

    init(
        catchUpSeconds: Double = 0.25,
        minBytesPerSecond: Double = 240.0,
        maxFrameDeltaSeconds: Double = 0.1,
        clampedFallbackDeltaSeconds: Double = 0.016,
        immediateThresholdBytes: Int = 16
    ) {
        self.catchUpSeconds = max(0.05, catchUpSeconds)
        self.minBytesPerSecond = max(1.0, minBytesPerSecond)
        self.maxFrameDeltaSeconds = max(0.02, maxFrameDeltaSeconds)
        self.clampedFallbackDeltaSeconds = max(0.004, clampedFallbackDeltaSeconds)
        self.immediateThresholdBytes = max(0, immediateThresholdBytes)
    }

    var backlogBytes: Int {
        max(0, targetText.utf8.count - displayedUTF8Count)
    }

    var hasPendingBacklog: Bool {
        displayedUTF8Count < targetText.utf8.count
    }

    var displayedText: String {
        let total = targetText.utf8.count
        if displayedUTF8Count >= total {
            return targetText
        }
        if displayedUTF8Count <= 0 {
            return ""
        }
        let endIdx = Self.safeCharacterIndex(in: targetText, utf8Offset: displayedUTF8Count)
        return String(targetText[..<endIdx])
    }

    func effectiveBytesPerSecond(forBacklog backlog: Int? = nil) -> Double {
        let pending = max(0, backlog ?? backlogBytes)
        guard pending > 0 else { return 0 }
        return max(Double(pending) / catchUpSeconds, minBytesPerSecond)
    }

    mutating func update(target: String, isStreaming: Bool, reduceMotion: Bool = false) {
        if !isStreaming || reduceMotion {
            targetText = target
            displayedUTF8Count = target.utf8.count
            byteAccumulator = 0
            return
        }
        if target.isEmpty {
            targetText = ""
            displayedUTF8Count = 0
            byteAccumulator = 0
            return
        }
        if !targetText.isEmpty && !target.hasPrefix(targetText) {
            // Non-prefix replacement (switching messages or resetting content): sync immediately.
            targetText = target
            displayedUTF8Count = target.utf8.count
            byteAccumulator = 0
            return
        }
        if targetText.isEmpty && target.utf8.count <= immediateThresholdBytes {
            targetText = target
            displayedUTF8Count = target.utf8.count
            byteAccumulator = 0
            return
        }
        targetText = target
        if displayedUTF8Count > target.utf8.count {
            displayedUTF8Count = target.utf8.count
            byteAccumulator = 0
        }
    }

    mutating func snapToEnd() {
        displayedUTF8Count = targetText.utf8.count
        byteAccumulator = 0
    }

    @discardableResult
    mutating func advance(dt rawDelta: Double) -> String {
        let pending = backlogBytes
        guard pending > 0 else {
            byteAccumulator = 0
            return displayedText
        }
        let dt: Double
        if !rawDelta.isFinite || rawDelta <= 0 {
            dt = 0
        } else if rawDelta > maxFrameDeltaSeconds {
            dt = clampedFallbackDeltaSeconds
        } else {
            dt = rawDelta
        }
        guard dt > 0 else { return displayedText }

        let rate = effectiveBytesPerSecond(forBacklog: pending)
        byteAccumulator += rate * dt

        let wholeBytes = Int(floor(byteAccumulator))
        guard wholeBytes >= 1 else { return displayedText }

        let rawTargetUTF8 = min(targetText.utf8.count, displayedUTF8Count + wholeBytes)
        if rawTargetUTF8 >= targetText.utf8.count {
            displayedUTF8Count = targetText.utf8.count
            byteAccumulator = 0
            return targetText
        }

        let currentIdx = Self.safeCharacterIndex(in: targetText, utf8Offset: displayedUTF8Count)
        let snappedIdx = Self.snappedEndIndex(in: targetText, from: currentIdx, rawUTF8Target: rawTargetUTF8)
        let snappedUTF8 = targetText.utf8.distance(from: targetText.startIndex, to: snappedIdx)
        if snappedUTF8 > displayedUTF8Count {
            let consumed = Double(snappedUTF8 - displayedUTF8Count)
            displayedUTF8Count = snappedUTF8
            byteAccumulator = max(0, byteAccumulator - consumed)
        }
        return displayedText
    }

    static func safeCharacterIndex(in text: String, utf8Offset: Int) -> String.Index {
        let total = text.utf8.count
        if utf8Offset <= 0 { return text.startIndex }
        if utf8Offset >= total { return text.endIndex }

        let utf8 = text.utf8
        var raw = utf8.index(text.startIndex, offsetBy: utf8Offset)
        var backsteps = 0
        while raw > text.startIndex && raw.samePosition(in: text.unicodeScalars) == nil && backsteps < 4 {
            raw = utf8.index(before: raw)
            backsteps += 1
        }
        guard let scalarPos = raw.samePosition(in: text.unicodeScalars) else {
            return text.startIndex
        }
        let charRange = text.rangeOfComposedCharacterSequence(at: scalarPos)
        let upperOffset = utf8.distance(from: text.startIndex, to: charRange.upperBound)
        return upperOffset <= utf8Offset ? charRange.upperBound : charRange.lowerBound
    }

    private static func snappedEndIndex(
        in text: String,
        from currentIdx: String.Index,
        rawUTF8Target: Int
    ) -> String.Index {
        let candidate = safeCharacterIndex(in: text, utf8Offset: rawUTF8Target)
        if candidate <= currentIdx {
            return currentIdx
        }
        if candidate >= text.endIndex {
            return text.endIndex
        }

        let prevChar = text[text.index(before: candidate)]
        let nextChar = text[candidate]

        if prevChar == "\n" || nextChar == "\n" || prevChar.isWhitespace || nextChar.isWhitespace {
            return candidate
        }
        if isStandaloneRevealChar(prevChar) || isStandaloneRevealChar(nextChar) {
            return candidate
        }
        if isMarkdownRunChar(prevChar), prevChar == nextChar {
            var runStart = candidate
            while runStart > currentIdx && text[text.index(before: runStart)] == prevChar {
                runStart = text.index(before: runStart)
            }
            if runStart > currentIdx {
                return runStart
            }
            var runEnd = candidate
            var steps = 0
            while runEnd < text.endIndex && text[runEnd] == prevChar && steps < 6 {
                runEnd = text.index(after: runEnd)
                steps += 1
            }
            return runEnd
        }
        if isASCIIWordChar(prevChar) && isASCIIWordChar(nextChar) {
            var wordStart = candidate
            while wordStart > currentIdx && isASCIIWordChar(text[text.index(before: wordStart)]) {
                wordStart = text.index(before: wordStart)
            }
            if wordStart > currentIdx {
                return wordStart
            }
            var wordEnd = candidate
            var lookaheadBytes = 0
            while wordEnd < text.endIndex && lookaheadBytes < 16 && isASCIIWordChar(text[wordEnd]) {
                let next = text.index(after: wordEnd)
                lookaheadBytes += text.utf8.distance(from: wordEnd, to: next)
                wordEnd = next
            }
            if wordEnd == text.endIndex || !isASCIIWordChar(text[wordEnd]) {
                return wordEnd
            }
            return candidate
        }
        return candidate
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }

    private static func isMarkdownRunChar(_ ch: Character) -> Bool {
        switch ch {
        case "*", "_", "`", "~", "-", "=", "#":
            return true
        default:
            return false
        }
    }

    private static func isStandaloneRevealChar(_ ch: Character) -> Bool {
        if ch.unicodeScalars.count > 1 {
            return true
        }
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (v >= 0x2E80 && v <= 0x9FFF)
            || (v >= 0x3040 && v <= 0x30FF)
            || (v >= 0xAC00 && v <= 0xD7AF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFF00 && v <= 0xFFEF)
            || (v >= 0x1F300 && v <= 0x1FAFF)
    }
}

/// Shared VSync-locked display-link coordinator driving streaming Markdown reveals on the main
/// actor at native ProMotion refresh rates (up to 120Hz), phase-aligned with `TimelineDampedScroller`
/// to prevent 60Hz/120Hz beat-frequency judder when multiple lines appear together.
@MainActor
final class MarkdownStreamingVSyncCoordinator {
    static let shared = MarkdownStreamingVSyncCoordinator()

    private final class DisplayLinkProxy: NSObject {
        weak var owner: MarkdownStreamingVSyncCoordinator?

        init(owner: MarkdownStreamingVSyncCoordinator) {
            self.owner = owner
        }

        @objc nonisolated func handleDisplayLink(_ link: CADisplayLink) {
            let target = owner
            MainActor.assumeIsolated {
                target?.handleVSyncFrame()
            }
        }
    }

    private struct Registration {
        let id: ObjectIdentifier
        weak var controller: MarkdownStreamingRevealController?
    }

    private var registrations: [Registration] = []
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    nonisolated(unsafe) private var fallbackTimer: Timer?

    var isRunningForTesting: Bool {
        displayLink != nil || fallbackTimer != nil
    }

    func register(_ controller: MarkdownStreamingRevealController) {
        let id = ObjectIdentifier(controller)
        if !registrations.contains(where: { $0.id == id && $0.controller != nil }) {
            registrations.append(Registration(id: id, controller: controller))
        }
        startDriverIfNeeded()
    }

    func unregister(_ controller: MarkdownStreamingRevealController) {
        let id = ObjectIdentifier(controller)
        registrations.removeAll { $0.id == id || $0.controller == nil }
        if registrations.isEmpty {
            stopDriver()
        }
    }

    private func startDriverIfNeeded() {
        guard displayLink == nil && fallbackTimer == nil, !registrations.isEmpty else { return }

        if let hostWindow = NSApp?.keyWindow ?? NSApp?.windows.first(where: { $0.isVisible && $0.screen != nil }),
           let screen = hostWindow.screen,
           let contentView = hostWindow.contentView {
            let screenFPS = screen.maximumFramesPerSecond
            let clampedFPS = min(max(screenFPS, 30), 120)
            let proxy = displayLinkProxy ?? DisplayLinkProxy(owner: self)
            displayLinkProxy = proxy
            let link = contentView.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleDisplayLink(_:)))
            let maxFPS = Float(clampedFPS)
            let minFPS: Float = clampedFPS >= 120 ? 80 : Float(min(60, clampedFPS))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
            link.add(to: .main, forMode: .common)
            displayLink = link
            return
        }

        let screenFPS = NSScreen.main?.maximumFramesPerSecond ?? 60
        let clampedFPS = min(max(screenFPS, 60), 120)
        let interval = 1.0 / Double(clampedFPS)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleVSyncFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func stopDriver() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private func handleVSyncFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        var nextActive: [Registration] = []
        nextActive.reserveCapacity(registrations.count)
        for entry in registrations {
            guard let controller = entry.controller else { continue }
            if controller.stepVSyncFrame(now: now) {
                nextActive.append(entry)
            }
        }
        registrations = nextActive
        if registrations.isEmpty {
            stopDriver()
        }
    }
}

@Observable
@MainActor
final class MarkdownStreamingRevealController {
    private var buffer = MarkdownStreamingRevealBuffer(
        catchUpSeconds: 0.14,
        minBytesPerSecond: 480.0
    )
    private(set) var renderedMarkdown: String = ""
    private(set) var isAttached: Bool = false
    private(set) var isDraining: Bool = false
    private var isLoopRegistered: Bool = false
    private var lastFrameUptime: TimeInterval?
    private var drainStartedUptime: TimeInterval?

    func isPendingPostStreamDrain(for target: String, isStreaming: Bool, bypassReveal: Bool) -> Bool {
        !bypassReveal
            && isAttached
            && !isStreaming
            && !isDraining
            && buffer.hasPendingBacklog
            && target.hasPrefix(buffer.targetText)
    }

    func displayedMarkdown(for target: String, isStreaming: Bool, bypassReveal: Bool) -> String {
        if bypassReveal || !isAttached {
            return target
        }
        if !isStreaming && !isDraining && !isPendingPostStreamDrain(for: target, isStreaming: isStreaming, bypassReveal: bypassReveal) {
            return target
        }
        if !buffer.targetText.isEmpty && !target.hasPrefix(buffer.targetText) {
            return target
        }
        return renderedMarkdown
    }

    func attach(markdown: String, isStreaming: Bool, bypassReveal: Bool) {
        isAttached = true
        isDraining = false
        drainStartedUptime = nil
        buffer.update(target: markdown, isStreaming: isStreaming, reduceMotion: bypassReveal)
        if isStreaming && !bypassReveal {
            // Keep already-mounted streaming messages visible immediately when scrolled back into view.
            buffer.snapToEnd()
        }
        renderedMarkdown = buffer.displayedText
        if !buffer.hasPendingBacklog {
            stopLoop()
        }
    }

    func sync(markdown: String, isStreaming: Bool, bypassReveal: Bool, allowPostStreamDrain: Bool = true) {
        if !isAttached {
            attach(markdown: markdown, isStreaming: isStreaming, bypassReveal: bypassReveal)
            return
        }
        let reduceMotion = bypassReveal && isStreaming
        if !isStreaming,
           allowPostStreamDrain,
           !bypassReveal,
           buffer.hasPendingBacklog,
           markdown.hasPrefix(buffer.targetText) {
            // Smoothly drain remaining buffered tail over ~110ms instead of popping in one frame on completion.
            buffer.update(target: markdown, isStreaming: true, reduceMotion: false)
            if buffer.hasPendingBacklog {
                isDraining = true
                if drainStartedUptime == nil {
                    drainStartedUptime = ProcessInfo.processInfo.systemUptime
                }
                renderedMarkdown = buffer.displayedText
                startLoopIfNeeded()
                return
            }
        }
        isDraining = false
        drainStartedUptime = nil
        buffer.update(target: markdown, isStreaming: isStreaming, reduceMotion: reduceMotion || (!isStreaming && bypassReveal))
        renderedMarkdown = buffer.displayedText
        if buffer.hasPendingBacklog && isStreaming && !bypassReveal {
            startLoopIfNeeded()
        } else {
            stopLoop()
        }
    }

    func detach() {
        isDraining = false
        drainStartedUptime = nil
        stopLoop()
    }

    @discardableResult
    func stepVSyncFrame(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let dt = lastFrameUptime.map { max(0.001, now - $0) } ?? (1.0 / 120.0)
        lastFrameUptime = now
        if isDraining {
            let elapsed = drainStartedUptime.map { now - $0 } ?? 0
            if elapsed >= 0.12 {
                buffer.snapToEnd()
                renderedMarkdown = buffer.displayedText
                isDraining = false
                drainStartedUptime = nil
                stopLoop()
                return false
            }
        }
        let speedScale = isDraining ? 4.5 : 1.0
        let nextText = buffer.advance(dt: dt * speedScale)
        if nextText != renderedMarkdown {
            renderedMarkdown = nextText
        }
        if !buffer.hasPendingBacklog {
            isDraining = false
            drainStartedUptime = nil
            stopLoop()
            return false
        }
        return true
    }

    private func startLoopIfNeeded() {
        guard !isLoopRegistered else { return }
        isLoopRegistered = true
        lastFrameUptime = ProcessInfo.processInfo.systemUptime
        MarkdownStreamingVSyncCoordinator.shared.register(self)
    }

    private func stopLoop() {
        isLoopRegistered = false
        lastFrameUptime = nil
        MarkdownStreamingVSyncCoordinator.shared.unregister(self)
    }
}

/// Native, zero-dependency Alma-style GFM renderer with DiffCode syntax highlighting and `diffcode://` link dispatch.
struct AlmaMarkdownView: View, Equatable {
    let markdown: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat? = nil
    var isStreaming: Bool = false
    var useLazyLayout: Bool = false
    var showsBuiltInSelectionPill: Bool = true
    var enableMultiBlockSelection: Bool = false
    var externalSelectionClearToken: Int = 0
    nonisolated(unsafe) var onOpenURL: ((URL) -> OpenURLAction.Result)? = nil
    nonisolated(unsafe) var onAskSelection: ((String) -> Void)? = nil
    nonisolated(unsafe) var onCiteSelection: ((String, String?, String?, String?) -> Void)? = nil
    nonisolated(unsafe) var onSideChatSelection: ((String) -> Void)? = nil
    nonisolated(unsafe) var onExternalSelectionChanged: (((text: String, anchorRect: CGRect)?) -> Void)? = nil
    nonisolated(unsafe) var onViewerAskSelection: ((String, CGRect) -> Void)? = nil
    nonisolated(unsafe) var onViewerQuoteSelection: ((String, CGRect) -> Void)? = nil
    nonisolated(unsafe) var onDocumentContextMenuItems: (() -> [NSMenuItem])? = nil
    var rowAnchorRegistry: AlmaMarkdownRowAnchorRegistry? = nil

    @State private var selectionCoordinator = AlmaMarkdownSelectionCoordinator()
    @State private var streamingCursor = MarkdownStreamingParserCursor()
    @State private var revealController = MarkdownStreamingRevealController()
    @State private var revealedStreamingBlockCount: Int = 0
    @State private var hasInitializedStreamingWatermark = false
    @Environment(\.almaMarkdownExternalAnchorView) private var externalAnchorView
    @Environment(\.almaMarkdownExternalAnchorBox) private var externalAnchorBox
    @Environment(\.almaSelectionPillHost) private var selectionPillHost
    @Environment(\.almaMarkdownTypography) private var envTypography
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.almaCoalescedProse) private var useCoalescedProse
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: AlmaMarkdownView, rhs: AlmaMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
            && lhs.isStreaming == rhs.isStreaming
            && lhs.useLazyLayout == rhs.useLazyLayout
            && lhs.showsBuiltInSelectionPill == rhs.showsBuiltInSelectionPill
            && lhs.enableMultiBlockSelection == rhs.enableMultiBlockSelection
            && lhs.externalSelectionClearToken == rhs.externalSelectionClearToken
            && (lhs.onOpenURL != nil) == (rhs.onOpenURL != nil)
            && (lhs.onAskSelection != nil) == (rhs.onAskSelection != nil)
            && (lhs.onCiteSelection != nil) == (rhs.onCiteSelection != nil)
            && (lhs.onSideChatSelection != nil) == (rhs.onSideChatSelection != nil)
            && (lhs.onExternalSelectionChanged != nil) == (rhs.onExternalSelectionChanged != nil)
            && (lhs.onViewerAskSelection != nil) == (rhs.onViewerAskSelection != nil)
            && (lhs.onViewerQuoteSelection != nil) == (rhs.onViewerQuoteSelection != nil)
            && (lhs.onDocumentContextMenuItems != nil) == (rhs.onDocumentContextMenuItems != nil)
            && (lhs.rowAnchorRegistry === rhs.rowAnchorRegistry)
    }

    private var selectionEnabled: Bool {
        !isSnapshotRender
            && (onAskSelection != nil
                || onCiteSelection != nil
                || onSideChatSelection != nil
                || onExternalSelectionChanged != nil
                || enableMultiBlockSelection)
    }

    private var hasBuiltInPillActions: Bool {
        onAskSelection != nil || onCiteSelection != nil || onSideChatSelection != nil
    }

    private enum LazyDisplayRow: Equatable {
        case block(MarkdownBlock, topSpacing: CGFloat)
        case listItem(
            item: MarkdownListItem,
            ordered: Bool,
            ordinal: Int,
            listDepth: Int,
            leadingIndent: CGFloat,
            widthReduction: CGFloat,
            topSpacing: CGFloat
        )
    }

    @MainActor
    private final class FlattenedLazyRowsCache {
        static let shared = FlattenedLazyRowsCache()
        struct Key: Hashable {
            let markdown: String
            let blockSpacingHalfPt: Int
            let listSpacingHalfPt: Int
            let nestedIndentHalfPt: Int
        }
        private let cache = BoundedLRUCache<Key, [LazyDisplayRow]>(
            maxEntries: 64,
            maxBytes: 4 * 1024 * 1024,
            clearOnMainActor: true
        )

        func rows(for markdown: String, blocks: [MarkdownBlock], blockSpacing: CGFloat, listItemSpacing: CGFloat) -> [LazyDisplayRow] {
            let nestedStep = UI.s(20)
            let key = Key(
                markdown: markdown,
                blockSpacingHalfPt: Int((blockSpacing * 2).rounded()),
                listSpacingHalfPt: Int((listItemSpacing * 2).rounded()),
                nestedIndentHalfPt: Int((nestedStep * 2).rounded())
            )
            if let hit = cache.get(key) {
                return hit
            }
            let built = AlmaMarkdownView.flattenedLazyRows(
                from: blocks,
                blockSpacing: blockSpacing,
                listItemSpacing: listItemSpacing,
                nestedIndentStep: nestedStep
            )
            cache.set(built, for: key, cost: max(256, markdown.utf8.count + built.count * 128))
            return built
        }
    }

    @MainActor
    private static func cachedFlattenedLazyRows(
        for markdown: String,
        blocks: [MarkdownBlock],
        blockSpacing: CGFloat,
        listItemSpacing: CGFloat
    ) -> [LazyDisplayRow] {
        FlattenedLazyRowsCache.shared.rows(
            for: markdown,
            blocks: blocks,
            blockSpacing: blockSpacing,
            listItemSpacing: listItemSpacing
        )
    }

    private static func flattenedLazyRows(
        from blocks: [MarkdownBlock],
        blockSpacing: CGFloat,
        listItemSpacing: CGFloat,
        nestedIndentStep: CGFloat
    ) -> [LazyDisplayRow] {
        var rows: [LazyDisplayRow] = []
        rows.reserveCapacity(blocks.count * 2)

        func appendList(
            ordered: Bool,
            startIndex: Int,
            items: [MarkdownListItem],
            depth: Int,
            leadingIndent: CGFloat,
            widthReduction: CGFloat,
            firstTopSpacing: CGFloat
        ) {
            for (itemOffset, item) in items.enumerated() {
                let top: CGFloat = itemOffset == 0 ? firstTopSpacing : listItemSpacing
                // Extract trailing nested `.list` children into top-level lazy rows so deep multi-level
                // lists (e.g. 9+ sub-bullets under one parent) mount 1 NSTextView per row instead of 10 at once.
                var retainedChildren: [MarkdownBlock] = []
                var trailingLists: [(ordered: Bool, startIndex: Int, items: [MarkdownListItem])] = []
                var hitNonListAfterTail = false
                for child in item.children.reversed() {
                    if !hitNonListAfterTail, case let .list(childOrdered, childStart, childItems) = child {
                        trailingLists.append((childOrdered, childStart, childItems))
                    } else {
                        hitNonListAfterTail = true
                        retainedChildren.append(child)
                    }
                }
                retainedChildren.reverse()
                trailingLists.reverse()

                let strippedItem = trailingLists.isEmpty
                    ? item
                    : MarkdownListItem(text: item.text, isTask: item.isTask, isChecked: item.isChecked, children: retainedChildren)
                rows.append(.listItem(
                    item: strippedItem,
                    ordered: ordered,
                    ordinal: startIndex + itemOffset,
                    listDepth: depth,
                    leadingIndent: leadingIndent,
                    widthReduction: widthReduction,
                    topSpacing: top
                ))

                for nested in trailingLists {
                    appendList(
                        ordered: nested.ordered,
                        startIndex: nested.startIndex,
                        items: nested.items,
                        depth: depth + 1,
                        leadingIndent: leadingIndent + nestedIndentStep + 2,
                        widthReduction: widthReduction + nestedIndentStep,
                        firstTopSpacing: listItemSpacing
                    )
                }
            }
        }

        for (blockIndex, block) in blocks.enumerated() {
            let blockTop: CGFloat = blockIndex == 0 ? 0 : blockSpacing
            if case let .list(ordered, startIndex, items) = block {
                appendList(
                    ordered: ordered,
                    startIndex: startIndex,
                    items: items,
                    depth: 1,
                    leadingIndent: 2,
                    widthReduction: 0,
                    firstTopSpacing: blockTop
                )
            } else {
                rows.append(.block(block, topSpacing: blockTop))
            }
        }
        return rows
    }

    var body: some View {
        let typography = envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let resolvedFontSize = typography.baseFontSize
        let motionDisabled = isSnapshotRender
            || accessibilityReduceMotion
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isEffectivelyStreaming = isStreaming
            || (!motionDisabled && (
                revealController.isDraining
                    || revealController.isPendingPostStreamDrain(for: markdown, isStreaming: isStreaming, bypassReveal: motionDisabled)
            ))
        let displayedMarkdown = revealController.displayedMarkdown(
            for: markdown,
            isStreaming: isStreaming,
            bypassReveal: motionDisabled
        )
        let (allBlocks, committedPrefixCount, tailOpenFenceIndices, committedBlocks, tailBlocks): ([MarkdownBlock], Int, Set<Int>, [MarkdownBlock], [MarkdownBlock]) = {
            if isEffectivelyStreaming {
                let updated = streamingCursor.update(with: displayedMarkdown, isStreaming: true)
                let openIndices = streamingCursor.tailOpenFenceIndices
                if updated.tail.isEmpty {
                    return (updated.committed, updated.committed.count, openIndices, updated.committed, [])
                }
                var combined = updated.committed
                combined.append(contentsOf: updated.tail)
                return (combined, updated.committed.count, openIndices, updated.committed, updated.tail)
            }
            if !markdown.isEmpty, let finalized = streamingCursor.finalizeIfMatching(markdown) {
                MarkdownBlockCache.shared.store(finalized, for: markdown)
                streamingCursor.reset()
                return (finalized, finalized.count, [], finalized, [])
            }
            streamingCursor.reset()
            let prefix = markdown.isEmpty ? [] : MarkdownBlockCache.shared.blocks(for: markdown)
            return (prefix, prefix.count, [], prefix, [])
        }()
        let useCoalesced = useCoalescedProse && !isSnapshotRender
        let coalescedSegments: [MarkdownCoalescedSegment]? = useCoalesced
            ? (isEffectivelyStreaming
                ? MarkdownCoalescedSegment.buildStreaming(committed: committedBlocks, tail: tailBlocks)
                : ((useLazyLayout && allBlocks.count > 20)
                    ? MarkdownCoalescedSegment.cachedBuildChunked(for: markdown, blocks: allBlocks)
                    : MarkdownCoalescedSegment.cachedBuild(for: markdown, blocks: allBlocks)))
            : nil
        let lazyRows: [LazyDisplayRow]? = (!useCoalesced && useLazyLayout && !isEffectivelyStreaming)
            ? Self.cachedFlattenedLazyRows(
                for: displayedMarkdown,
                blocks: allBlocks,
                blockSpacing: typography.blockSpacing,
                listItemSpacing: typography.listItemSpacing
            )
            : nil
        let _ = selectionEnabled ? syncSelectionCallbacks(
            lazyRows: lazyRows,
            coalescedSegments: coalescedSegments,
            allBlocks: allBlocks
        ) : ()
        let pillHostBindingKey: ObjectIdentifier? = (selectionEnabled && showsBuiltInSelectionPill && hasBuiltInPillActions)
            ? selectionPillHost.map { ObjectIdentifier($0) }
            : nil

        let canShowInlineSelectionPill = selectionPillHost == nil
            && showsBuiltInSelectionPill
            && hasBuiltInPillActions

        Group {
            if let coalescedSegments {
                // Outer timeline rows already virtualize flat blocks; keep typical replies in an eager VStack
                // to avoid secondary LazyVStack height jitter while scrubbing/jumping.
                if useLazyLayout && coalescedSegments.count > 20 && !isEffectivelyStreaming {
                    LazyVStack(alignment: .leading, spacing: typography.blockSpacing) {
                        coalescedSegmentRows(
                            coalescedSegments,
                            resolvedFontSize: resolvedFontSize,
                            typography: typography,
                            committedPrefixCount: committedPrefixCount,
                            isEffectivelyStreaming: isEffectivelyStreaming,
                            tailOpenFenceIndices: tailOpenFenceIndices
                        )
                    }
                } else {
                    VStack(alignment: .leading, spacing: typography.blockSpacing) {
                        coalescedSegmentRows(
                            coalescedSegments,
                            resolvedFontSize: resolvedFontSize,
                            typography: typography,
                            committedPrefixCount: committedPrefixCount,
                            isEffectivelyStreaming: isEffectivelyStreaming,
                            tailOpenFenceIndices: tailOpenFenceIndices
                        )
                    }
                }
            } else if let lazyRows {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lazyRows.enumerated()), id: \.offset) { rowIndex, row in
                        switch row {
                        case let .block(block, topSpacing):
                            MarkdownBlockView(
                                block: block,
                                repoRootPath: repoRootPath,
                                fontSize: resolvedFontSize,
                                typography: typography
                            )
                            .equatable()
                            .environment(\.almaMarkdownRowIndex, rowIndex)
                            .padding(.top, topSpacing)
                            .modifier(OptionalRowAnchorModifier(index: rowIndex, registry: rowAnchorRegistry))
                        case let .listItem(item, ordered, ordinal, listDepth, leadingIndent, widthReduction, topSpacing):
                            MarkdownListItemView(
                                item: item,
                                ordered: ordered,
                                ordinal: ordinal,
                                listDepth: listDepth,
                                inBlockquote: false,
                                repoRootPath: repoRootPath,
                                fontSize: resolvedFontSize,
                                typography: typography
                            )
                            .environment(\.almaMarkdownRowIndex, rowIndex)
                            .environment(
                                \.almaMarkdownMaxWidth,
                                widthReduction > 0 ? envMaxWidth.map { max(100, $0 - widthReduction) } : envMaxWidth
                            )
                            .padding(.leading, leadingIndent)
                            .padding(.top, topSpacing)
                            .modifier(OptionalRowAnchorModifier(index: rowIndex, registry: rowAnchorRegistry))
                        }
                    }
                }
                .task(id: "\(markdown.hashValue)-\(Int((envMaxWidth ?? 0).rounded()))-\(colorScheme == .dark ? 1 : 0)") {
                    guard let knownWidth = envMaxWidth, knownWidth > 40 else { return }
                    await Self.prewarmLazyRowsIncrementally(
                        lazyRows,
                        repoRootPath: repoRootPath,
                        fontSize: resolvedFontSize,
                        typography: typography,
                        colorScheme: colorScheme,
                        maxWidth: knownWidth
                    )
                }
            } else {
                // Single unified ForEach keeps identical block IDs as tail blocks finalize into committed blocks,
                // preventing NSTextView teardown and flicker when streaming completes, while `revealedStreamingBlockCount`
                // ensures newly committed blocks (e.g. short pre-thinking sentences closed in a single 33ms batch) still
                // animate in with `AlmaStreamingTailRevealModifier`.
                let watermark = hasInitializedStreamingWatermark ? revealedStreamingBlockCount : 0
                VStack(alignment: .leading, spacing: typography.blockSpacing) {
                    ForEach(Array(allBlocks.enumerated()), id: \.offset) { blockIndex, block in
                        let isTailBlock = isEffectivelyStreaming && blockIndex >= committedPrefixCount
                        let isOpenFence = isTailBlock && tailOpenFenceIndices.contains(blockIndex - committedPrefixCount)
                        let shouldAnimateReveal = isEffectivelyStreaming && (isTailBlock || blockIndex >= watermark)
                        MarkdownBlockView(
                            block: block,
                            repoRootPath: repoRootPath,
                            fontSize: resolvedFontSize,
                            typography: typography,
                            isStreamingBlock: isTailBlock,
                            isOpenFence: isOpenFence
                        )
                        .equatable()
                        .environment(\.almaMarkdownRowIndex, blockIndex)
                        .modifier(OptionalRowAnchorModifier(index: blockIndex, registry: rowAnchorRegistry))
                        .modifier(AlmaStreamingTailRevealModifier(isStreaming: shouldAnimateReveal))
                    }
                }
                .onAppear {
                    if !isStreaming {
                        revealedStreamingBlockCount = allBlocks.count
                        hasInitializedStreamingWatermark = true
                    } else if !hasInitializedStreamingWatermark {
                        let initialCommitted = committedPrefixCount
                        Task { @MainActor in
                            await Task.yield()
                            revealedStreamingBlockCount = max(revealedStreamingBlockCount, initialCommitted)
                            hasInitializedStreamingWatermark = true
                        }
                    }
                }
                .onChange(of: committedPrefixCount) { _, newCommitted in
                    if isStreaming {
                        Task { @MainActor in
                            await Task.yield()
                            if newCommitted > revealedStreamingBlockCount {
                                revealedStreamingBlockCount = newCommitted
                            }
                            hasInitializedStreamingWatermark = true
                        }
                    } else {
                        revealedStreamingBlockCount = max(revealedStreamingBlockCount, newCommitted)
                        hasInitializedStreamingWatermark = true
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selectionEnabled {
                AlmaMarkdownDocumentHostBridge(coordinator: selectionCoordinator)
            }
        }
        .modifier(OptionalOpenURLModifier(onOpenURL: onOpenURL, repoRootPath: repoRootPath))
        .environment(\.almaMarkdownSelectionCoordinator, selectionEnabled ? selectionCoordinator : nil)
        .environment(\.almaMarkdownTypography, typography)
        .overlay(alignment: .topLeading) {
            if canShowInlineSelectionPill {
                AlmaMarkdownInlinePillOverlay(coordinator: selectionCoordinator)
            }
        }
        .onAppear {
            syncPillHostBinding()
            revealController.attach(
                markdown: markdown,
                isStreaming: isStreaming,
                bypassReveal: motionDisabled
            )
        }
        .onChange(of: pillHostBindingKey) { _, _ in
            syncPillHostBinding()
        }
        .onChange(of: useLazyLayout && !isEffectivelyStreaming) { _, _ in
            if selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
        }
        .onChange(of: markdown) { _, newMarkdown in
            if !isEffectivelyStreaming, selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
            revealController.sync(
                markdown: newMarkdown,
                isStreaming: isStreaming,
                bypassReveal: motionDisabled
            )
        }
        .onChange(of: isStreaming) { _, newStreaming in
            revealController.sync(
                markdown: markdown,
                isStreaming: newStreaming,
                bypassReveal: motionDisabled,
                allowPostStreamDrain: !motionDisabled
            )
        }
        .onChange(of: accessibilityReduceMotion) { _, newReduceMotion in
            let nextMotionDisabled = isSnapshotRender || newReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            revealController.sync(
                markdown: markdown,
                isStreaming: isStreaming,
                bypassReveal: nextMotionDisabled,
                allowPostStreamDrain: !nextMotionDisabled
            )
        }
        .onChange(of: externalSelectionClearToken) { _, _ in
            if selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
        }
        .onDisappear {
            revealController.detach()
            if selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
        }
    }

    @ViewBuilder
    private func coalescedSegmentRows(
        _ coalescedSegments: [MarkdownCoalescedSegment],
        resolvedFontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        committedPrefixCount: Int,
        isEffectivelyStreaming: Bool,
        tailOpenFenceIndices: Set<Int>
    ) -> some View {
        ForEach(Array(coalescedSegments.enumerated()), id: \.offset) { segIndex, segment in
            switch segment {
            case let .prose(blocks, firstBlockIndex):
                let isTailProse = isEffectivelyStreaming && (firstBlockIndex + blocks.count) > committedPrefixCount
                AlmaCoalescedProseTextView(
                    blocks: blocks,
                    repoRootPath: repoRootPath,
                    fontSize: resolvedFontSize,
                    typography: typography,
                    isStreaming: isTailProse,
                    selectionCoordinator: selectionEnabled ? selectionCoordinator : nil
                )
                .equatable()
                .environment(\.almaMarkdownRowIndex, segIndex)
                .modifier(OptionalRowAnchorModifier(index: segIndex, registry: rowAnchorRegistry))
            case let .standalone(block, blockIndex):
                let isTailBlock = isEffectivelyStreaming && blockIndex >= committedPrefixCount
                let isOpenFence = isTailBlock && tailOpenFenceIndices.contains(blockIndex - committedPrefixCount)
                MarkdownBlockView(
                    block: block,
                    repoRootPath: repoRootPath,
                    fontSize: resolvedFontSize,
                    typography: typography,
                    isStreamingBlock: isTailBlock,
                    isOpenFence: isOpenFence
                )
                .equatable()
                .environment(\.almaMarkdownRowIndex, segIndex)
                .modifier(OptionalRowAnchorModifier(index: segIndex, registry: rowAnchorRegistry))
                .modifier(AlmaStreamingTailRevealModifier(isStreaming: isTailBlock))
            }
        }
    }
    private func syncPillHostBinding() {
        let hostToBind = (selectionEnabled && showsBuiltInSelectionPill && hasBuiltInPillActions) ? selectionPillHost : nil
        if selectionCoordinator.pillHostController !== hostToBind {
            selectionCoordinator.pillHostController?.deactivateIfActive(selectionCoordinator)
            selectionCoordinator.pillHostController = hostToBind
            if !selectionCoordinator.selectedText.isEmpty {
                hostToBind?.activate(selectionCoordinator)
            }
        }
    }

    private func syncSelectionCallbacks(
        lazyRows: [LazyDisplayRow]?,
        coalescedSegments: [MarkdownCoalescedSegment]?,
        allBlocks: [MarkdownBlock]
    ) {
        selectionCoordinator.onAskSelection = onAskSelection
        selectionCoordinator.onCiteSelection = onCiteSelection
        selectionCoordinator.onSideChatSelection = onSideChatSelection
        selectionCoordinator.supportsMultiBlockSelection = enableMultiBlockSelection
        selectionCoordinator.externalAnchorCoordinateView = externalAnchorView
        selectionCoordinator.externalAnchorBox = externalAnchorBox
        let resolvedRepoRoot = repoRootPath
        if let coalescedSegments {
            selectionCoordinator.documentRowCount = coalescedSegments.count
            selectionCoordinator.documentPlainTextResolver = { segIdx in
                guard segIdx >= 0, segIdx < coalescedSegments.count else { return nil }
                switch coalescedSegments[segIdx] {
                case let .prose(blocks, _):
                    return MarkdownCoalescedProseBuilder.plainText(for: blocks, repoRootPath: resolvedRepoRoot)
                case let .standalone(block, _):
                    return Self.plainText(for: block, repoRootPath: resolvedRepoRoot)
                }
            }
            selectionCoordinator.documentMarkdownResolver = { segIdx in
                guard segIdx >= 0, segIdx < coalescedSegments.count else { return nil }
                switch coalescedSegments[segIdx] {
                case let .prose(blocks, _):
                    return AlmaNativeMarkdownSelectionSerializer.serializeMarkdownBlocks(blocks)
                case let .standalone(block, _):
                    return AlmaNativeMarkdownSelectionSerializer.serializeMarkdownBlock(block)
                }
            }
        } else if let lazyRows {
            selectionCoordinator.documentRowCount = lazyRows.count
            selectionCoordinator.documentPlainTextResolver = { rowIdx in
                guard rowIdx >= 0, rowIdx < lazyRows.count else { return nil }
                return Self.plainText(for: lazyRows[rowIdx], repoRootPath: resolvedRepoRoot)
            }
            selectionCoordinator.documentMarkdownResolver = { rowIdx in
                guard rowIdx >= 0, rowIdx < lazyRows.count else { return nil }
                switch lazyRows[rowIdx] {
                case let .block(block, _):
                    return AlmaNativeMarkdownSelectionSerializer.serializeMarkdownBlock(block)
                case let .listItem(item, ordered, number, _, _, _, _):
                    return AlmaNativeMarkdownSelectionSerializer.serializeListItem(item, ordered: ordered, number: number, depth: 0)
                }
            }
        } else {
            selectionCoordinator.documentRowCount = allBlocks.count
            selectionCoordinator.documentPlainTextResolver = { blockIdx in
                guard blockIdx >= 0, blockIdx < allBlocks.count else { return nil }
                return Self.plainText(for: allBlocks[blockIdx], repoRootPath: resolvedRepoRoot)
            }
            selectionCoordinator.documentMarkdownResolver = { blockIdx in
                guard blockIdx >= 0, blockIdx < allBlocks.count else { return nil }
                return AlmaNativeMarkdownSelectionSerializer.serializeMarkdownBlock(allBlocks[blockIdx])
            }
        }
        selectionCoordinator.onExternalSelectionChanged = onExternalSelectionChanged
        selectionCoordinator.onViewerAskSelection = onViewerAskSelection
        selectionCoordinator.onViewerQuoteSelection = onViewerQuoteSelection
        selectionCoordinator.makeDocumentContextMenuItems = onDocumentContextMenuItems
    }

    private static func plainInlineText(_ raw: String, repoRootPath: String?) -> String {
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: raw)
        let linked = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: normalized, repoRootPath: repoRootPath).text
        let runs = MarkdownInlineRichParser.parse(linked)
        guard !runs.isEmpty else { return raw }
        return runs.map(\.text).joined()
    }

    private static func plainText(for row: LazyDisplayRow, repoRootPath: String?) -> String? {
        switch row {
        case let .block(block, _):
            return plainText(for: block, repoRootPath: repoRootPath)
        case let .listItem(item, _, _, _, _, _, _):
            var parts: [String] = []
            let head = plainInlineText(item.text, repoRootPath: repoRootPath)
            if !head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(head)
            }
            for child in item.children {
                if let childText = plainText(for: child, repoRootPath: repoRootPath),
                   !childText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(childText)
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        }
    }

    static func plainText(for block: MarkdownBlock, repoRootPath: String?) -> String? {
        switch block {
        case let .heading(_, text), let .paragraph(text):
            let s = plainInlineText(text, repoRootPath: repoRootPath)
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s
        case let .blockquote(inner):
            let parts = inner.compactMap { plainText(for: $0, repoRootPath: repoRootPath) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        case let .list(_, _, items):
            var parts: [String] = []
            for item in items {
                let head = plainInlineText(item.text, repoRootPath: repoRootPath)
                if !head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(head) }
                for child in item.children {
                    if let childText = plainText(for: child, repoRootPath: repoRootPath),
                       !childText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append(childText)
                    }
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        case let .codeBlock(lang, code):
            let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if normalizedLang == "mermaid", case .parsed = MermaidDiagramParser.inspect(code) {
                return nil
            }
            return code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : code
        case let .diffBlock(code):
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.isEmpty ? " " : String(line)
            }
            return lines.joined(separator: "\n")
        case let .table(headers, _, rows):
            var lines: [String] = []
            let hdr = headers.map { plainInlineText($0, repoRootPath: repoRootPath) }.joined(separator: "\t")
            if !hdr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append(hdr) }
            for row in rows {
                let line = row.map { plainInlineText($0, repoRootPath: repoRootPath) }.joined(separator: "\t")
                if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append(line) }
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        case .thematicBreak:
            return nil
        }
    }

    /// Time-sliced idle pre-layout (< 2ms per slice) warming `NSAttributedString`, paragraph heights, and flat table
    /// layouts into LRU caches right after opening a document/turn so fast scrolling hits 100% pre-measured caches.
    @MainActor
    private static func prewarmLazyRowsIncrementally(
        _ rows: [LazyDisplayRow],
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        maxWidth: CGFloat
    ) async {
        guard rows.count > 8 else { return }
        // Yield initial frame so first-paint never waits on off-screen pre-layout.
        try? await Task.sleep(for: .milliseconds(16))
        guard !Task.isCancelled else { return }

        let bulletReserve = UI.s(15) + 7
        var sliceStart = CFAbsoluteTimeGetCurrent()

        func warmInline(
            _ rawText: String,
            size: CGFloat,
            weight: Font.Weight,
            color: Color,
            isHeading: Bool,
            role: MarkdownTextRole,
            width: CGFloat
        ) {
            guard !rawText.isEmpty else { return }
            let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: rawText)
            let linked = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: normalized, repoRootPath: repoRootPath).text
            let sig = AlmaSelectableMarkdownText.Coordinator.RenderSignature(
                linkedMarkdown: linked,
                rawFallbackText: rawText,
                fontSize: size,
                weight: CodeFontWeight.from(weight),
                color: color,
                colorScheme: colorScheme,
                alignmentRaw: 0,
                isHeading: isHeading,
                role: role,
                typographyKey: typography.inlineSignatureKey(for: role, isHeading: isHeading)
            )
            if MarkdownAttributedMeasurer.cachedSize(signature: sig, maxWidth: width, maxMeasuredWidth: nil) != nil {
                return
            }
            let attr: NSAttributedString
            if let hit = MarkdownAttributedRenderCache.shared.get(sig) {
                attr = hit
            } else {
                var hasLinks = false
                var hasLinkOrUnderline = false
                let built = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                    linkedMarkdown: linked,
                    rawFallbackText: rawText,
                    fontSize: size,
                    weight: weight,
                    color: color,
                    textAlignment: .leading,
                    isHeading: isHeading,
                    role: role,
                    typography: typography,
                    colorScheme: colorScheme,
                    hasLinks: &hasLinks,
                    hasLinkOrUnderline: &hasLinkOrUnderline
                )
                let containsCJK = built.length > 0
                    ? MarkdownBackgroundLayoutManager.containsCJKOrFullwidth(
                        in: built.string as NSString,
                        range: NSRange(location: 0, length: built.length)
                    )
                    : false
                MarkdownAttributedRenderCache.shared.setEntry(
                    MarkdownAttributedRenderCache.Entry(
                        attributedString: built,
                        hasLinks: hasLinks,
                        hasLinkOrUnderline: hasLinkOrUnderline,
                        containsCJKOrFullwidth: containsCJK
                    ),
                    for: sig
                )
                attr = built
            }
            _ = MarkdownAttributedMeasurer.measureDetail(
                attr,
                signature: sig,
                maxWidth: width,
                fallbackFontSize: size,
                fallbackWeight: weight,
                fallbackRole: role,
                fallbackTypography: typography
            )
        }

        for row in rows {
            if Task.isCancelled { return }
            switch row {
            case let .block(block, _):
                switch block {
                case let .heading(level, text):
                    let delta: CGFloat = switch level {
                    case 1: 6; case 2: 4; case 3: 2.5; case 4: 1; default: 0
                    }
                    warmInline(
                        text,
                        size: fontSize + delta,
                        weight: level <= 2 ? .bold : .semibold,
                        color: level >= 5 ? .difText2 : .difText,
                        isHeading: true,
                        role: .heading(level: level),
                        width: maxWidth
                    )
                case let .paragraph(text):
                    warmInline(text, size: fontSize, weight: .regular, color: .difText, isHeading: false, role: .body, width: maxWidth)
                case let .table(headers, alignments, tableRows):
                    let headerSlotSize = typography.resolvedSlotStyle(for: .tableHeader).fontSize.map { CGFloat($0) }
                    let bodySlotSize = typography.resolvedSlotStyle(for: .tableBody).fontSize.map { CGFloat($0) }
                    let colWidths = MarkdownTableColumnLayout.resolveColumnWidths(
                        headers: headers,
                        rows: tableRows,
                        availableWidth: maxWidth,
                        fontSize: fontSize,
                        uiScaleFactor: typography.uiScaleFactor,
                        headerFontSize: headerSlotSize,
                        bodyFontSize: bodySlotSize
                    ) ?? MarkdownTableColumnLayout.resolveScrollableColumnWidths(
                        headers: headers,
                        rows: tableRows,
                        minTotalWidth: maxWidth,
                        fontSize: fontSize,
                        uiScaleFactor: typography.uiScaleFactor,
                        headerFontSize: headerSlotSize,
                        bodyFontSize: bodySlotSize
                    )
                    _ = MarkdownTablePreparedLayoutCache.shared.layout(
                        headers: headers,
                        alignments: alignments,
                        rows: tableRows,
                        columnWidths: colWidths,
                        fontSize: fontSize,
                        colorScheme: colorScheme,
                        typography: typography,
                        repoRootPath: repoRootPath,
                        linkGeneration: 0
                    )
                default:
                    break
                }
            case let .listItem(item, _, _, listDepth, _, widthReduction, _):
                let itemMaxWidth = max(100, (widthReduction > 0 ? max(100, maxWidth - widthReduction) : maxWidth) - bulletReserve)
                warmInline(
                    item.text,
                    size: fontSize,
                    weight: .regular,
                    color: item.isTask && item.isChecked ? .difText2 : .difText,
                    isHeading: false,
                    role: .list(depth: listDepth, isTask: item.isTask),
                    width: itemMaxWidth
                )
            }

            if CFAbsoluteTimeGetCurrent() - sliceStart >= 0.002 {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(6))
                if Task.isCancelled { return }
                sliceStart = CFAbsoluteTimeGetCurrent()
            }
        }
    }
}

/// Isolates observation of `selectionCoordinator.selectedText` so selecting text never re-evaluates `AlmaMarkdownView.body`.
private struct AlmaMarkdownInlinePillOverlay: View {
    let coordinator: AlmaMarkdownSelectionCoordinator

    var body: some View {
        if !coordinator.selectedText.isEmpty && !coordinator.suppressFloatingPill {
            AlmaMarkdownSelectionOverlay(coordinator: coordinator, clampToVisibleBounds: false)
                .zIndex(300)
        }
    }
}

struct OptionalOpenURLModifier: ViewModifier {
    let onOpenURL: ((URL) -> OpenURLAction.Result)?
    let repoRootPath: String?
    @Environment(\.openURL) private var parentOpenURL

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let onOpenURL {
                return onOpenURL(url)
            }
            let repoRootURL = repoRootPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            switch ExternalOpenParser.resolveMarkdownLink(url, documentURL: nil, repoRootURL: repoRootURL) {
            case .localAnchor:
                return .handled
            case .openInApp(let target):
                guard FileManager.default.fileExists(atPath: target.fileURL.path),
                      let fileURL = ExternalOpenParser.makeFileURL(
                          fileURL: target.fileURL,
                          line: target.line,
                          endLine: target.endLine,
                          column: target.column.map { $0 + 1 }
                      ) else {
                    return .discarded
                }
                parentOpenURL(fileURL)
                return .handled
            case .openExternal(let externalURL):
                guard ExternalOpenParser.isSafeSystemOpenURL(externalURL) else {
                    return .discarded
                }
                parentOpenURL(externalURL)
                return .handled
            case .invalidLocal:
                return .discarded
            }
        })
    }
}

struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let repoRootPath: String?
    let fontSize: CGFloat
    let typography: MarkdownTypographyStyle
    var inBlockquote: Bool = false
    var listDepth: Int = 1
    var isStreamingBlock: Bool = false
    var isOpenFence: Bool = false

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
            && lhs.typography == rhs.typography
            && lhs.inBlockquote == rhs.inBlockquote
            && lhs.listDepth == rhs.listDepth
            && lhs.isStreamingBlock == rhs.isStreamingBlock
            && lhs.isOpenFence == rhs.isOpenFence
    }

    var body: some View {
        switch block {
        case .heading(let level, let text):
            headingView(level: level, text: text)

        case .paragraph(let text):
            AlmaInlineMarkdownText(
                text: text,
                repoRootPath: repoRootPath,
                fontSize: fontSize,
                weight: .regular,
                color: .difText,
                role: inBlockquote ? .blockquote : .body,
                typography: typography,
                isStreaming: isStreamingBlock
            )

        case .blockquote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.difAccent.opacity(0.65))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: max(5, typography.blockSpacing * 0.72)) {
                    ForEach(Array(inner.enumerated()), id: \.offset) { childOffset, child in
                        let isLastChild = (childOffset == inner.count - 1)
                        MarkdownBlockView(
                            block: child,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize * 0.96,
                            typography: typography,
                            inBlockquote: true,
                            listDepth: listDepth,
                            isStreamingBlock: isStreamingBlock && isLastChild,
                            isOpenFence: isOpenFence && isLastChild
                        )
                    }
                }
                .foregroundStyle(Color.difText2)
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - 33) })
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .almaGlassPanel(.blockquote, cornerRadius: 9)

        case .list(let ordered, let startIndex, let items):
            VStack(alignment: .leading, spacing: typography.listItemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                    let isLastItem = (offset == items.count - 1)
                    MarkdownListItemView(
                        item: item,
                        ordered: ordered,
                        ordinal: startIndex + offset,
                        listDepth: listDepth,
                        inBlockquote: inBlockquote,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize,
                        typography: typography,
                        isStreamingItem: isStreamingBlock && isLastItem,
                        hasTrailingOpenFence: isOpenFence && isLastItem
                    )
                }
            }
            .padding(.leading, 2)

        case .thematicBreak:
            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 1)
                .padding(.vertical, 4)

        case .table(let headers, let alignments, let rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                repoRootPath: repoRootPath,
                fontSize: fontSize,
                isStreaming: isStreamingBlock
            )

        case .codeBlock(let lang, let code):
            MarkdownCodeBlockView(
                lang: lang,
                code: code,
                fontSize: fontSize,
                isStreaming: isStreamingBlock,
                isOpenFence: isOpenFence
            )

        case .diffBlock(let code):
            MarkdownDiffBlockView(code: code, fontSize: fontSize)
        }
    }

    @ViewBuilder
    private func headingView(level: Int, text: String) -> some View {
        let sizeDelta: CGFloat = switch level {
        case 1: 6
        case 2: 4
        case 3: 2.5
        case 4: 1
        default: 0
        }
        let weight: Font.Weight = level <= 2 ? .bold : .semibold
        VStack(alignment: .leading, spacing: 4) {
            AlmaInlineMarkdownText(
                text: text,
                repoRootPath: repoRootPath,
                fontSize: fontSize + sizeDelta,
                weight: weight,
                color: level >= 5 ? .difText2 : .difText,
                isHeading: true,
                role: .heading(level: level),
                typography: typography,
                isStreaming: isStreamingBlock
            )
            if level == 1 || level == 2 {
                Rectangle()
                    .fill(Color.difHairline.opacity(0.8))
                    .frame(height: 0.75)
            }
        }
        .padding(.top, level <= 2 ? 4 : 2)
    }
}

private struct MarkdownListItemView: View {
    let item: MarkdownListItem
    let ordered: Bool
    let ordinal: Int
    let listDepth: Int
    let inBlockquote: Bool
    let repoRootPath: String?
    let fontSize: CGFloat
    let typography: MarkdownTypographyStyle
    var isStreamingItem: Bool = false
    var hasTrailingOpenFence: Bool = false

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

    private var textRole: MarkdownTextRole {
        if inBlockquote && typography.slotOverrides[.blockquote] != nil {
            let depthSlot: MarkdownFontSlot = listDepth <= 1 ? .listLevel1 : .listLevel2
            if item.isTask, typography.slotOverrides[.taskList] != nil {
                return .list(depth: listDepth, isTask: true)
            }
            if typography.slotOverrides[depthSlot] != nil || (listDepth > 1 && typography.slotOverrides[.listLevel1] != nil) {
                return .list(depth: listDepth, isTask: item.isTask)
            }
            return .blockquote
        }
        return .list(depth: listDepth, isTask: item.isTask)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: typography.listItemSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                bulletView
                    .frame(minWidth: UI.s(15), alignment: .trailing)
                AlmaInlineMarkdownText(
                    text: item.text,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    weight: .regular,
                    color: item.isTask && item.isChecked ? .difText2 : .difText,
                    role: textRole,
                    typography: typography,
                    needsFirstTextBaseline: true,
                    isStreaming: isStreamingItem && item.children.isEmpty
                )
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - UI.s(15) - 7) })
            }
            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: typography.listItemSpacing) {
                    ForEach(Array(item.children.enumerated()), id: \.offset) { childOffset, child in
                        let isLastChild = (childOffset == item.children.count - 1)
                        MarkdownBlockView(
                            block: child,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize,
                            typography: typography,
                            inBlockquote: inBlockquote,
                            listDepth: listDepth + 1,
                            isStreamingBlock: isStreamingItem && isLastChild,
                            isOpenFence: hasTrailingOpenFence && isLastChild
                        )
                    }
                }
                .padding(.leading, UI.s(20))
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - UI.s(20)) })
            }
        }
    }

    @ViewBuilder
    private var bulletView: some View {
        if item.isTask {
            Image(systemName: item.isChecked ? "checkmark.square.fill" : "square")
                .font(typography.swiftUIBulletFont(pointSize: fontSize * 0.9, weight: .semibold, role: textRole))
                .foregroundStyle(item.isChecked ? Color.difAdded : Color.difText3)
        } else if ordered {
            Text("\(ordinal).")
                .font(typography.swiftUIBulletFont(pointSize: fontSize * 0.9, weight: .semibold, role: .orderedMarker, design: .monospaced))
                .foregroundStyle(Color.difText3)
        } else {
            Text("•")
                .font(typography.swiftUIBulletFont(pointSize: fontSize, weight: .bold, role: textRole))
                .foregroundStyle(Color.difText3)
        }
    }
}

/// Non-reactive reference box preserving streaming high-watermark column widths across SwiftUI passes
/// without mutating `@State` during `body` evaluation.
@MainActor
private final class StreamingTableColumnWidthBox {
    var adaptiveMemory = MarkdownTableStreamingWidthMemory()
    var scrollableMemory = MarkdownTableStreamingWidthMemory()
}

struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat
    var isStreaming: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownTypography) private var envTypography
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @State private var copiedMode: String? = nil
    @State private var tableViewportWidth: CGFloat = 0
    @State private var asyncLinkResolveGeneration: Int = 0
    @State private var streamingWidthBox = StreamingTableColumnWidthBox()

    private var activeTypography: MarkdownTypographyStyle {
        envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isSnapshotRender {
                HStack(spacing: 6) {
                    Image(systemName: "tablecells")
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                    Text(L("Table", "表格"))
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difText3)

                    Spacer(minLength: 4)

                    Menu {
                        Button {
                            let md = Self.markdownSource(headers: headers, alignments: alignments, rows: rows)
                            AgentSnapshotClipboard.copyText(md)
                            flashCopied("text")
                        } label: {
                            Label(L("Copy Original (Markdown)", "复制原内容 (Markdown)"), systemImage: "doc.on.text")
                        }

                        Button {
                            _ = AgentSnapshotClipboard.copyTableAsImage(
                                headers: headers,
                                alignments: alignments,
                                rows: rows,
                                repoRootPath: repoRootPath,
                                fontSize: fontSize,
                                colorScheme: colorScheme
                            )
                            flashCopied("image")
                        } label: {
                            Label(L("Copy as Image", "复制为图片"), systemImage: "photo")
                        }
                    } label: {
                        Label(
                            copiedMode == "image"
                                ? L("Copied Image", "已复制图片")
                                : (copiedMode == "text" ? L("Copied", "已复制") : L("Copy", "复制")),
                            systemImage: copiedMode != nil ? "checkmark" : "doc.on.doc"
                        )
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(copiedMode != nil ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .almaGlassChip(tint: copiedMode != nil ? .difAdded : nil)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .difHelp(L("Copy Markdown table or render as image", "复制表格 Markdown 原内容或复制为图片"))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(AlmaGlassPanelRole.table.appearance(isDark: colorScheme == .dark).headerFill)

                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 0.75)
            }

            let headerSlotSize = activeTypography.resolvedSlotStyle(for: .tableHeader).fontSize.map { CGFloat($0) }
            let bodySlotSize = activeTypography.resolvedSlotStyle(for: .tableBody).fontSize.map { CGFloat($0) }

            if isSnapshotRender {
                let scaleFactor = activeTypography.uiScaleFactor
                let snapshotTableWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                    ?? MarkdownTableColumnLayout.preferredSnapshotWidth(
                        headers: headers,
                        rows: rows,
                        fontSize: fontSize,
                        uiScaleFactor: scaleFactor,
                        headerFontSize: headerSlotSize,
                        bodyFontSize: bodySlotSize
                    )
                let snapshotColumnWidths = MarkdownTableColumnLayout.resolveSnapshotColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: snapshotTableWidth,
                    fontSize: fontSize,
                    uiScaleFactor: scaleFactor,
                    headerFontSize: headerSlotSize,
                    bodyFontSize: bodySlotSize
                )
                MarkdownTableGridContent(
                    headers: headers,
                    alignments: alignments,
                    rows: rows,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    columnWidths: snapshotColumnWidths
                )
                .frame(width: snapshotTableWidth, alignment: .leading)
            } else {
                let scaleFactor = activeTypography.uiScaleFactor
                let hasKnownMaxWidth = (envMaxWidth ?? 0) > 1
                if !hasKnownMaxWidth {
                    Color.clear
                        .frame(height: 0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                            if abs(tableViewportWidth - newWidth) > 0.5 {
                                tableViewportWidth = newWidth
                            }
                        }
                }

                let effectiveTableWidth: CGFloat = {
                    if let env = envMaxWidth, env > 1 {
                        return env
                    }
                    return tableViewportWidth > 1 ? tableViewportWidth : 0
                }()
                let resolvedColumnWidths = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: effectiveTableWidth,
                    fontSize: fontSize,
                    uiScaleFactor: scaleFactor,
                    headerFontSize: headerSlotSize,
                    bodyFontSize: bodySlotSize,
                    isStreaming: isStreaming,
                    preserveMemoryOnCompletion: !streamingWidthBox.adaptiveMemory.highWaterDesiredWidths.isEmpty,
                    memory: &streamingWidthBox.adaptiveMemory
                )
                let needsHorizontalScroll = (resolvedColumnWidths == nil)
                let activeColumnWidths = resolvedColumnWidths ?? MarkdownTableColumnLayout.resolveScrollableColumnWidths(
                    headers: headers,
                    rows: rows,
                    minTotalWidth: max(0, effectiveTableWidth),
                    fontSize: fontSize,
                    uiScaleFactor: scaleFactor,
                    headerFontSize: headerSlotSize,
                    bodyFontSize: bodySlotSize,
                    isStreaming: isStreaming && effectiveTableWidth > 1,
                    preserveMemoryOnCompletion: !streamingWidthBox.scrollableMemory.highWaterDesiredWidths.isEmpty,
                    memory: &streamingWidthBox.scrollableMemory
                )
                let contentWidth = needsHorizontalScroll
                    ? max(effectiveTableWidth, activeColumnWidths.reduce(0, +))
                    : effectiveTableWidth
                let hasHorizontalScrollWrapper = true
                let tableRepresentable = MarkdownNativeTableRepresentable(
                    headers: headers,
                    alignments: alignments,
                    rows: rows,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    columnWidths: activeColumnWidths,
                    typography: activeTypography,
                    linkGeneration: asyncLinkResolveGeneration,
                    hasHorizontalScrollWrapper: hasHorizontalScrollWrapper,
                    allowsHorizontalScroll: needsHorizontalScroll,
                    selectionCoordinator: selectionCoordinator,
                    onOpenURL: { url in openURL(url) }
                )
                .frame(width: max(1, contentWidth), alignment: .leading)

                ScrollView(.horizontal, showsIndicators: needsHorizontalScroll) {
                    tableRepresentable
                }
                .scrollDisabled(!needsHorizontalScroll)
                .frame(maxWidth: envMaxWidth ?? .infinity, alignment: .leading)
                .task(id: repoRootPath) {
                    guard let root = repoRootPath, !root.isEmpty else { return }
                    var misses: [(norm: String, before: String)] = []
                    for cell in headers {
                        let norm = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: cell)
                        let nonBlocking = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: norm, repoRootPath: root)
                        if nonBlocking.needsAsyncResolve {
                            misses.append((norm, nonBlocking.text))
                        }
                    }
                    for row in rows {
                        for cell in row {
                            let norm = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: cell)
                            let nonBlocking = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: norm, repoRootPath: root)
                            if nonBlocking.needsAsyncResolve {
                                misses.append((norm, nonBlocking.text))
                            }
                        }
                    }
                    guard !misses.isEmpty else { return }
                    let anyLinkChanged = await Task.detached(priority: .utility) {
                        var changed = false
                        for item in misses {
                            let resolved = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: item.norm, repoRootPath: root)
                            if resolved != item.before {
                                changed = true
                            }
                        }
                        return changed
                    }.value
                    guard !Task.isCancelled, anyLinkChanged else { return }
                    var waitedMs = 0
                    while AlmaScrollInteractionGate.isAnyTimelineScrolling && waitedMs < 600 {
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !Task.isCancelled else { return }
                        waitedMs += 50
                    }
                    asyncLinkResolveGeneration &+= 1
                }
            }
        }
        .almaGlassPanel(.table, cornerRadius: 10)
        .environment(\.almaUseFlatSurface, false)
    }

    private func flashCopied(_ mode: String) {
        copiedMode = mode
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedMode == mode { copiedMode = nil }
        }
    }

    /// Reconstructs clean GFM pipe-table Markdown from parsed cells and alignments.
    nonisolated static func markdownSource(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) -> String {
        func escapeCell(_ raw: String) -> String {
            let singleLine = raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "<br>")
            var out = ""
            out.reserveCapacity(singleLine.count + 4)
            var backslashes = 0
            for ch in singleLine {
                if ch == "\\" {
                    backslashes += 1
                    out.append(ch)
                } else if ch == "|" {
                    out.append(backslashes % 2 == 0 ? "\\|" : "|")
                    backslashes = 0
                } else {
                    backslashes = 0
                    out.append(ch)
                }
            }
            return out
        }
        func escapedRow(_ cells: [String]) -> String {
            "| " + cells.map(escapeCell).joined(separator: " | ") + " |"
        }
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return "" }
        let paddedHeaders = (0..<colCount).map { $0 < headers.count ? headers[$0] : "" }
        let dividerCells = (0..<colCount).map { col -> String in
            let align = col < alignments.count ? alignments[col] : .leading
            switch align {
            case .leading: return ":---"
            case .center: return ":---:"
            case .trailing: return "---:"
            }
        }
        var lines = [escapedRow(paddedHeaders), escapedRow(dividerCells)]
        for row in rows {
            let padded = (0..<colCount).map { $0 < row.count ? row[$0] : "" }
            lines.append(escapedRow(padded))
        }
        return lines.joined(separator: "\n")
    }
}

/// Monotonic high-watermark memory for streaming table column desired widths.
/// Ensures widths never shrink mid-stream to avoid re-wrapping completed rows; releases on completion.
struct MarkdownTableStreamingWidthMemory: Sendable {
    private(set) var highWaterDesiredWidths: [CGFloat] = []
    private(set) var trackedHeaders: [String]? = nil

    mutating func merge(
        desiredWidths: [CGFloat],
        headers: [String]? = nil,
        isStreaming: Bool,
        preserveOnCompletion: Bool = false
    ) -> [CGFloat] {
        guard isStreaming || preserveOnCompletion else {
            highWaterDesiredWidths.removeAll(keepingCapacity: false)
            trackedHeaders = nil
            return desiredWidths
        }
        guard !desiredWidths.isEmpty else {
            highWaterDesiredWidths.removeAll(keepingCapacity: false)
            trackedHeaders = nil
            return []
        }
        let headersMismatch: Bool = if let headers, let trackedHeaders {
            trackedHeaders != headers
        } else {
            false
        }
        if highWaterDesiredWidths.count != desiredWidths.count || headersMismatch {
            highWaterDesiredWidths = desiredWidths
            trackedHeaders = headers
            return desiredWidths
        }
        if let headers, trackedHeaders == nil {
            trackedHeaders = headers
        }
        var merged = desiredWidths
        for idx in desiredWidths.indices {
            merged[idx] = max(highWaterDesiredWidths[idx], desiredWidths[idx])
        }
        highWaterDesiredWidths = merged
        return merged
    }

    mutating func reset() {
        highWaterDesiredWidths.removeAll(keepingCapacity: false)
        trackedHeaders = nil
    }
}

/// Deterministic column width allocator so standard Markdown tables wrap long description columns instead of clipping horizontally.
enum MarkdownTableColumnLayout {
    private static let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)
    private static let unclosedLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)\n]*$"#)
    /// 1.0pt safety buffer added to cell desired widths to prevent fractional rounding wrap jitter.
    private static let wrapSafetyMargin: CGFloat = 1.0

    private struct CacheKey: Hashable, Sendable {
        let headers: [String]
        let rows: [[String]]
        let availableWidthHalfPt: Int
        let fontSizeCentis: Int
        let scaleCentis: Int
        let headerFontSizeCentis: Int
        let bodyFontSizeCentis: Int
    }

    private struct CachedWidths: Sendable {
        let widths: [CGFloat]?
    }

    private static let cache = BoundedLRUCache<CacheKey, CachedWidths>(
        maxEntries: 256,
        maxBytes: 1024 * 1024,
        clearOnMainActor: false
    )

    private static let scrollableCache = BoundedLRUCache<CacheKey, [CGFloat]>(
        maxEntries: 256,
        maxBytes: 1024 * 1024,
        clearOnMainActor: false
    )

    static func resolveColumnWidths(
        headers: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil
    ) -> [CGFloat]? {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0, availableWidth > 1 else { return nil }

        let key = CacheKey(
            headers: headers,
            rows: rows,
            availableWidthHalfPt: Int((availableWidth * 2).rounded()),
            fontSizeCentis: Int((fontSize * 100).rounded()),
            scaleCentis: Int(((uiScaleFactor ?? 1.0) * 100).rounded()),
            headerFontSizeCentis: headerFontSize.map { Int(($0 * 100).rounded()) } ?? -1,
            bodyFontSizeCentis: bodyFontSize.map { Int(($0 * 100).rounded()) } ?? -1
        )
        if let hit = cache.get(key) {
            return hit.widths
        }

        let desired = desiredColumnWidths(
            headers: headers,
            rows: rows,
            colCount: colCount,
            fontSize: fontSize,
            uiScaleFactor: uiScaleFactor,
            headerFontSize: headerFontSize,
            bodyFontSize: bodyFontSize
        )
        let computed = allocateColumnWidths(desiredWidths: desired, availableWidth: availableWidth)
        let cellCount = headers.count + rows.reduce(0) { $0 + $1.count }
        cache.set(CachedWidths(widths: computed), for: key, cost: max(128, cellCount * 32))
        return computed
    }

    static func resolveStreamingColumnWidths(
        headers: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil,
        isStreaming: Bool,
        preserveMemoryOnCompletion: Bool = false,
        memory: inout MarkdownTableStreamingWidthMemory
    ) -> [CGFloat]? {
        if !isStreaming && !preserveMemoryOnCompletion {
            memory.reset()
            return resolveColumnWidths(
                headers: headers,
                rows: rows,
                availableWidth: availableWidth,
                fontSize: fontSize,
                uiScaleFactor: uiScaleFactor,
                headerFontSize: headerFontSize,
                bodyFontSize: bodyFontSize
            )
        }
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0, availableWidth > 1 else { return nil }
        let minColumnFloor: CGFloat = colCount <= 4 ? 64 : 76
        if CGFloat(colCount) * minColumnFloor > availableWidth {
            return nil
        }
        let rawDesired = desiredColumnWidths(
            headers: headers,
            rows: rows,
            colCount: colCount,
            fontSize: fontSize,
            uiScaleFactor: uiScaleFactor,
            headerFontSize: headerFontSize,
            bodyFontSize: bodyFontSize
        )
        let mergedDesired = memory.merge(
            desiredWidths: rawDesired,
            headers: headers,
            isStreaming: isStreaming,
            preserveOnCompletion: preserveMemoryOnCompletion
        )
        return allocateColumnWidths(desiredWidths: mergedDesired, availableWidth: availableWidth)
    }

    static func desiredColumnWidths(
        headers: [String],
        rows: [[String]],
        colCount: Int? = nil,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil
    ) -> [CGFloat] {
        let resolvedColCount = colCount ?? max(headers.count, rows.map(\.count).max() ?? 0)
        guard resolvedColCount > 0 else { return [] }
        let minColumnFloor: CGFloat = resolvedColCount <= 4 ? 64 : 76
        var desiredWidths = Array(repeating: minColumnFloor, count: resolvedColCount)
        let scale = uiScaleFactor ?? 1.0
        let scaledHeaderFont = (headerFontSize ?? (fontSize * 0.92)) * scale
        let scaledBodyFont = (bodyFontSize ?? (fontSize * 0.92)) * scale
        for col in 0..<resolvedColCount {
            var maxWidth = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledHeaderFont) : 0
            for row in rows where col < row.count {
                maxWidth = max(maxWidth, estimatedCellWidth(row[col], fontSize: scaledBodyFont))
            }
            desiredWidths[col] = max(minColumnFloor, maxWidth + 24 + wrapSafetyMargin)
        }
        return desiredWidths
    }

    /// Continuous proportional width allocator without cliff thresholds (`180pt` or full short-column unlock).
    static func allocateColumnWidths(
        desiredWidths: [CGFloat],
        availableWidth: CGFloat
    ) -> [CGFloat]? {
        let colCount = desiredWidths.count
        guard colCount > 0, availableWidth > 1 else { return nil }
        let minColumnFloor: CGFloat = colCount <= 4 ? 64 : 76
        if CGFloat(colCount) * minColumnFloor > availableWidth {
            return nil
        }

        let clampedDesired = desiredWidths.map { max(minColumnFloor, $0) }
        let totalDesired = clampedDesired.reduce(0, +)
        if totalDesired <= availableWidth {
            let extra = availableWidth - totalDesired
            var allocated = clampedDesired
            let totalWeight = max(1, totalDesired)
            var used: CGFloat = 0
            for col in 0..<colCount {
                if col == colCount - 1 {
                    allocated[col] = max(minColumnFloor, availableWidth - used)
                } else {
                    let add = floor(extra * (clampedDesired[col] / totalWeight))
                    allocated[col] += add
                    used += allocated[col]
                }
            }
            return allocated
        }

        // Smooth continuous proportional shrink of excess width above `minColumnFloor`.
        let usableAvailable = max(0, availableWidth - CGFloat(colCount) * minColumnFloor)
        let usableDesired = clampedDesired.reduce(CGFloat(0)) { $0 + max(0, $1 - minColumnFloor) }
        var result = Array(repeating: minColumnFloor, count: colCount)
        var used: CGFloat = 0
        for col in 0..<colCount {
            if col == colCount - 1 {
                result[col] = max(minColumnFloor, availableWidth - used)
            } else {
                let excess = max(0, clampedDesired[col] - minColumnFloor)
                let share = usableDesired > 0 ? floor(usableAvailable * (excess / usableDesired)) : 0
                result[col] = minColumnFloor + share
                used += result[col]
            }
        }
        return result
    }

    static func preferredSnapshotWidth(
        headers: [String],
        rows: [[String]],
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil,
        minWidth: CGFloat = 560,
        maxWidth: CGFloat = 860
    ) -> CGFloat {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return minWidth }
        let scale = uiScaleFactor ?? 1.0
        let scaledHeaderFont = (headerFontSize ?? (fontSize * 0.92)) * scale
        let scaledBodyFont = (bodyFontSize ?? (fontSize * 0.92)) * scale
        var totalDesired: CGFloat = 0
        for col in 0..<colCount {
            var maxCell = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledHeaderFont) : 0
            for row in rows where col < row.count {
                maxCell = max(maxCell, estimatedCellWidth(row[col], fontSize: scaledBodyFont))
            }
            totalDesired += max(72, maxCell + 26 + wrapSafetyMargin)
        }
        return min(maxWidth, max(minWidth, ceil(totalDesired)))
    }

    static func resolveSnapshotColumnWidths(
        headers: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil
    ) -> [CGFloat] {
        if let resolved = resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: availableWidth,
            fontSize: fontSize,
            uiScaleFactor: uiScaleFactor,
            headerFontSize: headerFontSize,
            bodyFontSize: bodyFontSize
        ) {
            return resolved
        }
        let colCount = max(1, max(headers.count, rows.map(\.count).max() ?? 0))
        let scale = uiScaleFactor ?? 1.0
        let scaledHeaderFont = (headerFontSize ?? (fontSize * 0.92)) * scale
        let scaledBodyFont = (bodyFontSize ?? (fontSize * 0.92)) * scale
        let minFloor = max(36, floor(availableWidth / CGFloat(colCount) * 0.65))
        var weights: [CGFloat] = []
        weights.reserveCapacity(colCount)
        for col in 0..<colCount {
            var maxCell = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledHeaderFont) : 0
            for row in rows where col < row.count {
                maxCell = max(maxCell, estimatedCellWidth(row[col], fontSize: scaledBodyFont))
            }
            weights.append(max(minFloor, maxCell + 24 + wrapSafetyMargin))
        }
        let total = max(1, weights.reduce(0, +))
        var used: CGFloat = 0
        return weights.enumerated().map { idx, w in
            if idx == colCount - 1 {
                return max(minFloor, availableWidth - used)
            }
            let width = max(minFloor, floor(availableWidth * (w / total)))
            used += width
            return width
        }
    }

    static func resolveScrollableColumnWidths(
        headers: [String],
        rows: [[String]],
        minTotalWidth: CGFloat,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil
    ) -> [CGFloat] {
        var unusedMemory = MarkdownTableStreamingWidthMemory()
        return resolveScrollableColumnWidths(
            headers: headers,
            rows: rows,
            minTotalWidth: minTotalWidth,
            fontSize: fontSize,
            uiScaleFactor: uiScaleFactor,
            headerFontSize: headerFontSize,
            bodyFontSize: bodyFontSize,
            isStreaming: false,
            memory: &unusedMemory
        )
    }

    static func resolveScrollableColumnWidths(
        headers: [String],
        rows: [[String]],
        minTotalWidth: CGFloat,
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil,
        headerFontSize: CGFloat? = nil,
        bodyFontSize: CGFloat? = nil,
        isStreaming: Bool,
        preserveMemoryOnCompletion: Bool = false,
        memory: inout MarkdownTableStreamingWidthMemory
    ) -> [CGFloat] {
        let scrollCacheKey: CacheKey? = (!isStreaming && !preserveMemoryOnCompletion)
            ? CacheKey(
                headers: headers,
                rows: rows,
                availableWidthHalfPt: Int((max(0, minTotalWidth) * 2).rounded()),
                fontSizeCentis: Int((fontSize * 100).rounded()),
                scaleCentis: Int(((uiScaleFactor ?? 1.0) * 100).rounded()),
                headerFontSizeCentis: headerFontSize.map { Int(($0 * 100).rounded()) } ?? -1,
                bodyFontSizeCentis: bodyFontSize.map { Int(($0 * 100).rounded()) } ?? -1
            )
            : nil
        if let scrollCacheKey, let hit = scrollableCache.get(scrollCacheKey) {
            return hit
        }

        let colCount = max(1, max(headers.count, rows.map(\.count).max() ?? 0))
        let scale = uiScaleFactor ?? 1.0
        let scaledHeaderFont = (headerFontSize ?? (fontSize * 0.92)) * scale
        let scaledBodyFont = (bodyFontSize ?? (fontSize * 0.9)) * scale
        var rawWidths: [CGFloat] = []
        rawWidths.reserveCapacity(colCount)
        for col in 0..<colCount {
            var maxCell = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledHeaderFont) : 0
            for row in rows where col < row.count {
                maxCell = max(maxCell, estimatedCellWidth(row[col], fontSize: scaledBodyFont))
            }
            rawWidths.append(min(560, max(76, ceil(maxCell + 24 + wrapSafetyMargin))))
        }
        let widths = memory.merge(
            desiredWidths: rawWidths,
            headers: headers,
            isStreaming: isStreaming,
            preserveOnCompletion: preserveMemoryOnCompletion
        )
        let naturalTotal = widths.reduce(0, +)
        let finalWidths: [CGFloat]
        if naturalTotal < minTotalWidth, naturalTotal > 0 {
            let ratio = minTotalWidth / naturalTotal
            var used: CGFloat = 0
            finalWidths = widths.enumerated().map { idx, w in
                if idx == colCount - 1 {
                    return max(76, minTotalWidth - used)
                }
                let scaled = floor(w * ratio)
                used += scaled
                return scaled
            }
        } else {
            finalWidths = widths
        }
        if let scrollCacheKey {
            let cellCount = headers.count + rows.reduce(0) { $0 + $1.count }
            scrollableCache.set(finalWidths, for: scrollCacheKey, cost: max(128, cellCount * 32))
        }
        return finalWidths
    }

    static func estimatedCellWidth(_ rawMarkdown: String, fontSize: CGFloat) -> CGFloat {
        // Strip markdown link destinations `[label](url)` (closed and unclosed during streaming)
        // and inline backticks so long URLs don't blow up then snap-shrink column widths.
        var visible = rawMarkdown
        if visible.contains("["), let linkRegex {
            let range = NSRange(location: 0, length: (visible as NSString).length)
            visible = linkRegex.stringByReplacingMatches(in: visible, options: [], range: range, withTemplate: "$1")
        }
        if visible.contains("["), let unclosedLinkRegex {
            let range = NSRange(location: 0, length: (visible as NSString).length)
            visible = unclosedLinkRegex.stringByReplacingMatches(in: visible, options: [], range: range, withTemplate: "$1")
        }
        if visible.contains("`") {
            visible = visible.replacingOccurrences(of: "`", with: "")
        }
        if visible.contains("<") {
            visible = visible
                .replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
                .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
                .replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
        }
        if visible.contains("\n") {
            visible = visible.components(separatedBy: .newlines).max(by: { $0.count < $1.count }) ?? visible
        }

        var units: CGFloat = 0
        for scalar in visible.unicodeScalars {
            let v = scalar.value
            let isWide = (v >= 0x2E80 && v <= 0x9FFF)
                || (v >= 0xF900 && v <= 0xFAFF)
                || (v >= 0xFF00 && v <= 0xFFEF)
            units += isWide ? 1.05 : 0.62
        }
        return ceil(units * fontSize)
    }
}

/// Flat single-NSView Markdown table renderer inspired by `markdown-preview`:
/// eliminates dozens/hundreds of SwiftUI `Grid` + `.textSelection(.enabled)` subviews per table,
/// measures cell heights once into an LRU cache, and draws only rows intersecting `dirtyRect`.
@MainActor
final class MarkdownTablePreparedLayoutCache {
    static let shared = MarkdownTablePreparedLayoutCache()

    struct Key: Hashable {
        let headers: [String]
        let alignments: [MarkdownTableAlignment]
        let rows: [[String]]
        let columnWidthsHalfPt: [Int]
        let fontSizeCentis: Int
        let colorScheme: ColorScheme
        let headerTypographyKey: MarkdownTypographyStyle.InlineTypographyKey
        let bodyTypographyKey: MarkdownTypographyStyle.InlineTypographyKey
        let chipInsetCentis: Int
        let repoRootPath: String
        let hasUnresolvedLinks: Bool
    }

    struct CellEntry {
        let attributed: NSAttributedString
        let hasLinks: Bool
        let hasLinkOrUnderline: Bool
        let containsCJKOrFullwidth: Bool
    }

    struct RowBand {
        let rect: CGRect
        let cells: [CellEntry]
    }

    final class Layout {
        let colOffsets: [CGFloat]
        let colWidths: [CGFloat]
        let headerBand: RowBand
        let dividerAfterHeaderY: CGFloat
        let dataBands: [RowBand]
        let totalSize: CGSize
        let chipVerticalInset: CGFloat
        let estimatedCostBytes: Int

        init(
            colOffsets: [CGFloat],
            colWidths: [CGFloat],
            headerBand: RowBand,
            dividerAfterHeaderY: CGFloat,
            dataBands: [RowBand],
            totalSize: CGSize,
            chipVerticalInset: CGFloat,
            estimatedCostBytes: Int
        ) {
            self.colOffsets = colOffsets
            self.colWidths = colWidths
            self.headerBand = headerBand
            self.dividerAfterHeaderY = dividerAfterHeaderY
            self.dataBands = dataBands
            self.totalSize = totalSize
            self.chipVerticalInset = chipVerticalInset
            self.estimatedCostBytes = estimatedCostBytes
        }
    }

    private let cache = BoundedLRUCache<Key, Layout>(
        maxEntries: 128,
        maxBytes: 4 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    func layout(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]],
        columnWidths: [CGFloat],
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle,
        repoRootPath: String?,
        linkGeneration: Int
    ) -> Layout {
        let colCount = max(1, columnWidths.count)
        let widths = columnWidths.isEmpty ? [CGFloat(120)] : columnWidths
        let resolvedKey = Key(
            headers: headers,
            alignments: alignments,
            rows: rows,
            columnWidthsHalfPt: widths.map { Int(($0 * 2).rounded()) },
            fontSizeCentis: Int((fontSize * 100).rounded()),
            colorScheme: colorScheme,
            headerTypographyKey: typography.inlineSignatureKey(for: .tableHeader, isHeading: false),
            bodyTypographyKey: typography.inlineSignatureKey(for: .tableBody, isHeading: false),
            chipInsetCentis: Int((typography.chipVerticalInset * 100).rounded()),
            repoRootPath: repoRootPath ?? "",
            hasUnresolvedLinks: false
        )
        if let hit = cache.get(resolvedKey) {
            return hit
        }
        let unresolvedKey = Key(
            headers: headers,
            alignments: alignments,
            rows: rows,
            columnWidthsHalfPt: resolvedKey.columnWidthsHalfPt,
            fontSizeCentis: resolvedKey.fontSizeCentis,
            colorScheme: colorScheme,
            headerTypographyKey: resolvedKey.headerTypographyKey,
            bodyTypographyKey: resolvedKey.bodyTypographyKey,
            chipInsetCentis: resolvedKey.chipInsetCentis,
            repoRootPath: resolvedKey.repoRootPath,
            hasUnresolvedLinks: true
        )
        if linkGeneration == 0, let hit = cache.get(unresolvedKey) {
            return hit
        }
        let key = resolvedKey

        var hadUnresolvedLinks = false
        var colOffsets: [CGFloat] = []
        colOffsets.reserveCapacity(colCount)
        var runningX: CGFloat = 0
        for w in widths {
            colOffsets.append(runningX)
            runningX += w
        }
        let totalWidth = max(1, runningX)

        func swiftAlignment(for col: Int) -> TextAlignment {
            let align = col < alignments.count ? alignments[col] : .leading
            switch align {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }

        func buildCell(raw: String, col: Int, isHeader: Bool) -> (CellEntry, CGFloat) {
            let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: raw)
            let linkRes = MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: normalized, repoRootPath: repoRootPath)
            if linkRes.needsAsyncResolve {
                hadUnresolvedLinks = true
            }
            let linked = linkRes.text
            let cellFontSize = fontSize * (isHeader ? 0.92 : 0.90)
            let cellWeight: Font.Weight = isHeader ? .semibold : .regular
            let role: MarkdownTextRole = isHeader ? .tableHeader : .tableBody
            let textAlign = swiftAlignment(for: col)
            let alignmentRaw: Int = switch textAlign {
            case .leading: 0
            case .center: 1
            case .trailing: 2
            }
            let sig = AlmaSelectableMarkdownText.Coordinator.RenderSignature(
                linkedMarkdown: linked,
                rawFallbackText: raw,
                fontSize: cellFontSize,
                weight: CodeFontWeight.from(cellWeight),
                color: .difText,
                colorScheme: colorScheme,
                alignmentRaw: alignmentRaw,
                isHeading: false,
                role: role,
                typographyKey: isHeader ? key.headerTypographyKey : key.bodyTypographyKey
            )
            let renderEntry: MarkdownAttributedRenderCache.Entry
            if let cachedEntry = MarkdownAttributedRenderCache.shared.getEntry(sig) {
                renderEntry = cachedEntry
            } else {
                var hasLinks = false
                var hasLinkOrUnderline = false
                let built = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                    linkedMarkdown: linked,
                    rawFallbackText: raw,
                    fontSize: cellFontSize,
                    weight: cellWeight,
                    color: .difText,
                    textAlignment: textAlign,
                    isHeading: false,
                    role: role,
                    typography: typography,
                    colorScheme: colorScheme,
                    hasLinks: &hasLinks,
                    hasLinkOrUnderline: &hasLinkOrUnderline
                )
                let containsCJK = built.length > 0
                    ? MarkdownBackgroundLayoutManager.containsCJKOrFullwidth(
                        in: built.string as NSString,
                        range: NSRange(location: 0, length: built.length)
                    )
                    : false
                let entry = MarkdownAttributedRenderCache.Entry(
                    attributedString: built,
                    hasLinks: hasLinks,
                    hasLinkOrUnderline: hasLinkOrUnderline,
                    containsCJKOrFullwidth: containsCJK
                )
                MarkdownAttributedRenderCache.shared.setEntry(entry, for: sig)
                renderEntry = entry
            }
            let attr = renderEntry.attributedString
            let textMaxWidth = max(1, widths[col] - 20)
            let measured = MarkdownAttributedMeasurer.measureDetail(
                attr,
                signature: sig,
                maxWidth: textMaxWidth,
                fallbackFontSize: cellFontSize,
                fallbackWeight: cellWeight,
                fallbackRole: role,
                fallbackTypography: typography
            )
            return (
                CellEntry(
                    attributed: attr,
                    hasLinks: renderEntry.hasLinks,
                    hasLinkOrUnderline: renderEntry.hasLinkOrUnderline,
                    containsCJKOrFullwidth: renderEntry.containsCJKOrFullwidth
                ),
                measured.size.height
            )
        }

        var costBytes = 256
        var headerCells: [CellEntry] = []
        headerCells.reserveCapacity(colCount)
        var maxHeaderTextH: CGFloat = 14
        for col in 0..<colCount {
            let text = col < headers.count ? headers[col] : ""
            let (entry, h) = buildCell(raw: text, col: col, isHeader: true)
            headerCells.append(entry)
            maxHeaderTextH = max(maxHeaderTextH, h)
            costBytes += entry.attributed.length * 4 + 64
        }
        let headerHeight = ceil(maxHeaderTextH + 14)
        let headerBand = RowBand(
            rect: CGRect(x: 0, y: 0, width: totalWidth, height: headerHeight),
            cells: headerCells
        )
        var cursorY = headerHeight
        let dividerAfterHeaderY = cursorY
        cursorY += 1.0

        var dataBands: [RowBand] = []
        dataBands.reserveCapacity(rows.count)
        for (rowIndex, row) in rows.enumerated() {
            var rowCells: [CellEntry] = []
            rowCells.reserveCapacity(colCount)
            var maxRowTextH: CGFloat = 14
            for col in 0..<colCount {
                let text = col < row.count ? row[col] : ""
                let (entry, h) = buildCell(raw: text, col: col, isHeader: false)
                rowCells.append(entry)
                maxRowTextH = max(maxRowTextH, h)
                costBytes += entry.attributed.length * 4 + 64
            }
            let rowHeight = ceil(maxRowTextH + 12)
            dataBands.append(RowBand(
                rect: CGRect(x: 0, y: cursorY, width: totalWidth, height: rowHeight),
                cells: rowCells
            ))
            cursorY += rowHeight
            if rowIndex + 1 < rows.count {
                cursorY += 0.75
            }
        }

        let built = Layout(
            colOffsets: colOffsets,
            colWidths: widths,
            headerBand: headerBand,
            dividerAfterHeaderY: dividerAfterHeaderY,
            dataBands: dataBands,
            totalSize: CGSize(width: totalWidth, height: max(1, ceil(cursorY))),
            chipVerticalInset: typography.chipVerticalInset,
            estimatedCostBytes: costBytes
        )
        let targetKey = hadUnresolvedLinks ? unresolvedKey : resolvedKey
        cache.set(built, for: targetKey, cost: costBytes)
        return built
    }

    @discardableResult
    func prewarmTable(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle,
        repoRootPath: String?
    ) -> CGSize {
        let headerSlotSize = typography.resolvedSlotStyle(for: .tableHeader).fontSize.map { CGFloat($0) }
        let bodySlotSize = typography.resolvedSlotStyle(for: .tableBody).fontSize.map { CGFloat($0) }
        let colWidths = MarkdownTableColumnLayout.resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: availableWidth,
            fontSize: fontSize,
            uiScaleFactor: typography.uiScaleFactor,
            headerFontSize: headerSlotSize,
            bodyFontSize: bodySlotSize
        ) ?? MarkdownTableColumnLayout.resolveScrollableColumnWidths(
            headers: headers,
            rows: rows,
            minTotalWidth: max(0, availableWidth),
            fontSize: fontSize,
            uiScaleFactor: typography.uiScaleFactor,
            headerFontSize: headerSlotSize,
            bodyFontSize: bodySlotSize
        )
        return layout(
            headers: headers,
            alignments: alignments,
            rows: rows,
            columnWidths: colWidths,
            fontSize: fontSize,
            colorScheme: colorScheme,
            typography: typography,
            repoRootPath: repoRootPath,
            linkGeneration: 0
        ).totalSize
    }
}

struct MarkdownNativeTableRepresentable: NSViewRepresentable {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat
    let columnWidths: [CGFloat]
    let typography: MarkdownTypographyStyle
    let linkGeneration: Int
    let hasHorizontalScrollWrapper: Bool
    let allowsHorizontalScroll: Bool
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    let onOpenURL: (URL) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownRowIndex) private var rowIndex

    @MainActor
    final class CellSelectionDelegate: NSObject, NSTextViewDelegate {
        var onOpenURL: ((URL) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = ExternalOpenParser.coerceURL(from: link) {
                onOpenURL?(url)
                return true
            }
            return link is String || link is URL
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? AlmaSelectableMarkdownText.SelectableTextView else { return }
            tv.publishSelectionIfNeeded()
        }
    }

    @MainActor
    final class TableCanvasNSView: NSView, NSMenuItemValidation, AlmaScrollGatedCursorTarget, AlmaMarkdownCopyActionResponder {
        var markdownHeaders: [String] = []
        var markdownAlignments: [MarkdownTableAlignment] = []
        var markdownRows: [[String]] = []
        fileprivate var preparedLayout: MarkdownTablePreparedLayoutCache.Layout? {
            didSet {
                if preparedLayout !== oldValue {
                    cachedPlainTextMapping = nil
                    teardownActiveCellTextView()
                    if let inset = preparedLayout?.chipVerticalInset {
                        drawLayoutManager.verticalChipInset = inset
                    }
                    updateBackingLayerPreference(for: preparedLayout?.totalSize)
                    invalidateIntrinsicContentSize()
                    invalidateCursorRectsOrDefer()
                    needsDisplay = true
                }
            }
        }
        var isDark: Bool = false {
            didSet {
                if isDark != oldValue { needsDisplay = true }
            }
        }
        var hasHorizontalScrollWrapper: Bool = false
        var allowsHorizontalScroll: Bool = false
        var documentRowIndex: Int?
        weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator? {
            didSet {
                if oldValue !== selectionCoordinator {
                    oldValue?.unregisterTableView(self)
                    selectionCoordinator?.registerTableView(self)
                }
                activeCellTextView?.selectionCoordinator = selectionCoordinator
            }
        }
        var onOpenURL: ((URL) -> Void)? {
            didSet {
                cellDelegate.onOpenURL = onOpenURL
                activeCellTextView?.onOpenURL = onOpenURL
            }
        }
        var tableLogicalSelectionRange: NSRange? {
            didSet {
                if oldValue != tableLogicalSelectionRange {
                    needsDisplay = true
                }
            }
        }

        private let drawStorage = NSTextStorage()
        private let drawLayoutManager = MarkdownBackgroundLayoutManager()
        private let drawContainer: NSTextContainer
        private let backingLinkStyleHost: NSTextView
        private let cellDelegate = CellSelectionDelegate()
        private var activeCellTextView: AlmaSelectableMarkdownText.SelectableTextView?
        private var activeCellCoord: (isHeader: Bool, rowIndex: Int, colIndex: Int)?
        private var trackingAreaRef: NSTrackingArea?
        private var showingPointingHand = false
        private var needsCursorRefreshAfterScroll = false
        private var needsTrackingAreaRefreshAfterScroll = false
        private var isRegisteredForScrollGate = false
        private var needsDeferredSelectionSync = false
        private(set) var prefersPlainBackingLayer = true
        private(set) var hasPlainBackingLayer = false
        private var cachedPlainTextMapping: (
            layout: MarkdownTablePreparedLayoutCache.Layout,
            mapping: (text: String, headerRanges: [NSRange], dataRanges: [[NSRange]])
        )?

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override var acceptsFirstResponder: Bool { true }

        private var effectiveBackingScale: CGFloat {
            window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        }

        func syncBackingScale() {
            guard hasPlainBackingLayer, let layer else { return }
            let scale = effectiveBackingScale
            if layer.contentsScale != scale {
                layer.contentsScale = scale
                layer.setNeedsDisplay()
                needsDisplay = true
            }
        }

        func updateBackingLayerPreference(for targetSize: CGSize?) {
            let referenceSize = targetSize ?? bounds.size
            prefersPlainBackingLayer = PlainBackingLayerPolicy.canUsePlainLayer(
                size: referenceSize,
                backingScale: effectiveBackingScale
            )
            if superview == nil, wantsLayer, prefersPlainBackingLayer != hasPlainBackingLayer {
                layer?.contents = nil
                wantsLayer = false
                hasPlainBackingLayer = false
            }
        }

        /// Uses a plain RGBA8 `CALayer` for normal tables to avoid AppKit's 4 MB tiled `_NSViewBackingLayer`
        /// pool while falling back to the tiled backing layer for oversized tables.
        override func makeBackingLayer() -> CALayer {
            let referenceSize = preparedLayout?.totalSize ?? bounds.size
            let shouldUsePlain = prefersPlainBackingLayer
                && PlainBackingLayerPolicy.canUsePlainLayer(
                    size: referenceSize,
                    backingScale: effectiveBackingScale
                )
            guard shouldUsePlain else {
                hasPlainBackingLayer = false
                return super.makeBackingLayer()
            }
            hasPlainBackingLayer = true
            let layer = CALayer()
            layer.contentsFormat = .RGBA8Uint
            layer.contentsScale = effectiveBackingScale
            layer.needsDisplayOnBoundsChange = true
            layer.isOpaque = false
            return layer
        }

        override func setNeedsDisplay(_ invalidRect: NSRect) {
            super.setNeedsDisplay(invalidRect)
            guard hasPlainBackingLayer, let layer else { return }
            let dirty = invalidRect.insetBy(dx: -1, dy: -1).intersection(bounds)
            if invalidRect == frame || dirty.isEmpty || (dirty.width >= bounds.width - 2 && dirty.height >= bounds.height - 2) {
                layer.setNeedsDisplay()
            } else {
                layer.setNeedsDisplay(dirty)
            }
        }

        override var needsDisplay: Bool {
            get { super.needsDisplay }
            set {
                super.needsDisplay = newValue
                if newValue, hasPlainBackingLayer {
                    layer?.setNeedsDisplay()
                }
            }
        }

        func clearTransientBuffers() {
            if drawStorage.length > 0 {
                drawStorage.setAttributedString(NSAttributedString())
            }
            cachedPlainTextMapping = nil
            layer?.contents = nil
        }

        var activeCellPlainTextRange: NSRange? {
            guard let tv = activeCellTextView, let active = activeCellCoord else { return nil }
            let sel = tv.selectedRange()
            guard sel.location != NSNotFound, sel.length > 0 else { return nil }
            let cellRange = cellRangeInTablePlainText(isHeader: active.isHeader, rowIndex: active.rowIndex, colIndex: active.colIndex)
            let start = min(cellRange.length, sel.location)
            let len = min(cellRange.length - start, sel.length)
            guard len > 0 else { return nil }
            return NSRange(location: cellRange.location + start, length: len)
        }

        override init(frame frameRect: NSRect) {
            let tc = NSTextContainer(size: NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude))
            tc.lineFragmentPadding = 0
            tc.widthTracksTextView = false
            self.drawContainer = tc
            drawStorage.addLayoutManager(drawLayoutManager)
            drawLayoutManager.addTextContainer(tc)
            let linkHost = NSTextView(frame: .zero, textContainer: tc)
            linkHost.drawsBackground = false
            linkHost.isEditable = false
            linkHost.linkTextAttributes = [
                .foregroundColor: Palette.accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
            self.backingLinkStyleHost = linkHost
            super.init(frame: frameRect)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            preparedLayout?.totalSize ?? NSSize(width: NSView.noIntrinsicMetric, height: 28)
        }

        private func registerForScrollGateCursorRefresh() {
            guard !isRegisteredForScrollGate else { return }
            isRegisteredForScrollGate = true
            AlmaScrollInteractionGate.registerGlobalCursorTarget(self)
        }

        // Unregistration happens deterministically in viewDidMoveToWindow (window == nil), Pool.release,
        // and scrollGateDidSettleCursorRefresh; WeakCursorTargetTable holds a weak reference for off-window deinit.
        fileprivate func unregisterFromScrollGateCursorRefresh() {
            needsCursorRefreshAfterScroll = false
            needsTrackingAreaRefreshAfterScroll = false
            if isRegisteredForScrollGate {
                isRegisteredForScrollGate = false
                AlmaScrollInteractionGate.unregisterGlobalCursorTarget(self)
            }
        }

        private func invalidateCursorRectsOrDefer() {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                if window != nil {
                    needsCursorRefreshAfterScroll = true
                    registerForScrollGateCursorRefresh()
                }
                return
            }
            window?.invalidateCursorRects(for: self)
        }

        func scrollGateDidSettleCursorRefresh() {
            let shouldUpdateTracking = needsTrackingAreaRefreshAfterScroll
            let shouldResetCursorRects = needsCursorRefreshAfterScroll
            unregisterFromScrollGateCursorRefresh()
            guard window != nil, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            if shouldUpdateTracking {
                updateTrackingAreas()
            }
            if shouldResetCursorRects {
                window?.invalidateCursorRects(for: self)
            }
        }

        func teardownActiveCellTextView() {
            if let tv = activeCellTextView {
                tv.removeFromSuperview()
                AlmaSelectableMarkdownText.Pool.releaseInline(tv)
                activeCellTextView = nil
                invalidateCursorRectsOrDefer()
            }
            if activeCellCoord != nil {
                activeCellCoord = nil
                needsDisplay = true
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncBackingScale()
            guard window != nil else {
                unregisterFromScrollGateCursorRefresh()
                return
            }
            if needsDeferredSelectionSync {
                needsDeferredSelectionSync = false
                selectionCoordinator?.syncSelectionToTableView(self)
            }
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                needsCursorRefreshAfterScroll = true
                if trackingAreaRef == nil {
                    needsTrackingAreaRefreshAfterScroll = true
                }
                registerForScrollGateCursorRefresh()
            } else {
                let needsTracking = needsTrackingAreaRefreshAfterScroll || trackingAreaRef == nil
                unregisterFromScrollGateCursorRefresh()
                if needsTracking {
                    updateTrackingAreas()
                }
                window?.invalidateCursorRects(for: self)
            }
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            syncBackingScale()
            needsDisplay = true
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            if hasPlainBackingLayer {
                needsDisplay = true
            }
        }

        func scheduleDeferredSelectionSync() {
            needsDeferredSelectionSync = true
        }

        private func buildPlainTextMapping() -> (text: String, headerRanges: [NSRange], dataRanges: [[NSRange]]) {
            guard let layout = preparedLayout else { return ("", [], []) }
            if let cached = cachedPlainTextMapping, cached.layout === layout {
                return cached.mapping
            }
            let output = NSMutableString()
            var headerRanges: [NSRange] = []
            var dataRanges: [[NSRange]] = []

            func appendBand(_ band: MarkdownTablePreparedLayoutCache.RowBand) -> [NSRange] {
                let rowTexts = band.cells.map { $0.attributed.string }
                let rowLine = rowTexts.joined(separator: "\t")
                guard !rowLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return Array(repeating: NSRange(location: output.length, length: 0), count: band.cells.count)
                }
                if output.length > 0 {
                    output.append("\n")
                }
                var ranges: [NSRange] = []
                ranges.reserveCapacity(band.cells.count)
                for (col, cellStr) in rowTexts.enumerated() {
                    if col > 0 { output.append("\t") }
                    let loc = output.length
                    output.append(cellStr)
                    ranges.append(NSRange(location: loc, length: output.length - loc))
                }
                return ranges
            }

            headerRanges = appendBand(layout.headerBand)
            dataRanges.reserveCapacity(layout.dataBands.count)
            for band in layout.dataBands {
                dataRanges.append(appendBand(band))
            }
            let result = (output as String, headerRanges, dataRanges)
            cachedPlainTextMapping = (layout, result)
            return result
        }

        func cellID(at docPt: CGPoint, in host: NSView) -> String {
            let localPt = convert(docPt, from: host)
            let clampedPt = NSPoint(
                x: max(0, min(bounds.width - 0.5, localPt.x)),
                y: max(0, min(bounds.height - 0.5, localPt.y))
            )
            if let hit = resolveCellHit(at: clampedPt) {
                return "\(hit.isHeader ? "H" : "D"):\(hit.rowIndex):\(hit.colIndex)"
            }
            return "BORDER"
        }

        func tablePlainText() -> String {
            buildPlainTextMapping().text
        }

        func cellRangeInTablePlainText(isHeader: Bool, rowIndex: Int, colIndex: Int) -> NSRange {
            let mapping = buildPlainTextMapping()
            if isHeader {
                guard colIndex >= 0, colIndex < mapping.headerRanges.count else { return NSRange(location: 0, length: 0) }
                return mapping.headerRanges[colIndex]
            }
            guard rowIndex >= 0, rowIndex < mapping.dataRanges.count,
                  colIndex >= 0, colIndex < mapping.dataRanges[rowIndex].count else {
                return NSRange(location: 0, length: 0)
            }
            return mapping.dataRanges[rowIndex][colIndex]
        }

        func applyLogicalTableSelection(_ range: NSRange?) {
            let normalized: NSRange? = if let range, range.location != NSNotFound, range.length > 0 {
                range
            } else {
                nil
            }
            tableLogicalSelectionRange = normalized
            if normalized != nil {
                teardownActiveCellTextView()
            } else if let activeTV = activeCellTextView, activeTV.selectedRange().length > 0 {
                teardownActiveCellTextView()
            }
        }

        @objc func copy(_ sender: Any?) {
            if let coordinator = selectionCoordinator, !coordinator.selectedText.isEmpty {
                coordinator.copySelectedTextToPasteboard()
                return
            }
            if let sub = selectedTableSubstring(), !sub.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sub, forType: .string)
            }
        }

        @objc func copyAsMarkdown(_ sender: Any?) {
            if let coordinator = selectionCoordinator, !coordinator.selectedText.isEmpty {
                coordinator.copySelectedMarkdownToPasteboard()
                return
            }
            if let md = selectedTableMarkdown(), !md.isEmpty {
                AgentSnapshotClipboard.copyText(md)
            }
        }

        @objc override func selectAll(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.supportsMultiBlockSelection {
                coordinator.selectAllBlocks(in: nil)
                return
            }
            let len = (tablePlainText() as NSString).length
            guard len > 0 else { return }
            applyLogicalTableSelection(NSRange(location: 0, length: len))
            window?.makeFirstResponder(self)
        }

        @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            if menuItem.action == #selector(copy(_:))
                || menuItem.action == #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)) {
                return !(selectionCoordinator?.selectedText.isEmpty ?? true) || selectedTableSubstring() != nil
            }
            if menuItem.action == #selector(selectAll(_:)) {
                return !(tablePlainText().isEmpty)
            }
            return true
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let hasSelection = !(selectionCoordinator?.selectedText.isEmpty ?? true) || selectedTableSubstring() != nil
            let documentItems = selectionCoordinator?.makeDocumentContextMenuItems?() ?? []
            guard hasSelection || !documentItems.isEmpty else { return nil }
            let menu = NSMenu()
            if hasSelection {
                if let coordinator = selectionCoordinator {
                    let items = coordinator.makeExternalSelectionMenuItems()
                    for item in items { menu.addItem(item) }
                    if !items.isEmpty { menu.addItem(.separator()) }
                }
                let copyItem = NSMenuItem(title: L("Copy", "复制"), action: #selector(copy(_:)), keyEquivalent: "c")
                copyItem.keyEquivalentModifierMask = .command
                copyItem.target = self
                menu.addItem(copyItem)
                menu.addItem(AlmaMarkdownCopyUI.makeMenuItem(target: self))
            }
            if !tablePlainText().isEmpty {
                let selectAllItem = NSMenuItem(title: L("Select All", "全选"), action: #selector(selectAll(_:)), keyEquivalent: "a")
                selectAllItem.keyEquivalentModifierMask = .command
                selectAllItem.target = self
                menu.addItem(selectAllItem)
            }
            if !documentItems.isEmpty {
                if !menu.items.isEmpty {
                    menu.addItem(.separator())
                }
                for item in documentItems {
                    menu.addItem(item)
                }
            }
            return menu.items.isEmpty ? nil : menu
        }

        func selectedTableSubstring() -> String? {
            guard let range = tableLogicalSelectionRange, range.length > 0 else { return nil }
            let ns = tablePlainText() as NSString
            let raw = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: ns, range: range)
                .trimmingCharacters(in: CharacterSet.newlines)
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
        }

        func selectedTableMarkdown() -> String? {
            let sub = selectedTableSubstring()
            guard let sub, !sub.isEmpty else { return nil }
            let full = tablePlainText()
            let md = AlmaNativeMarkdownSelectionSerializer.serializeTableSelection(
                headers: markdownHeaders,
                alignments: markdownAlignments,
                rows: markdownRows,
                selectedPlainText: sub,
                fullTablePlainText: full
            )
            return md.isEmpty ? sub : md
        }

        func tableCharIndex(at docPt: CGPoint, in host: NSView) -> Int {
            guard let layout = preparedLayout else { return 0 }
            let localPt = convert(docPt, from: host)
            let clampedPt = NSPoint(
                x: max(0, min(bounds.width - 0.5, localPt.x)),
                y: max(0, min(bounds.height - 0.5, localPt.y))
            )
            if let hit = resolveCellHit(at: clampedPt) {
                let cellRange = cellRangeInTablePlainText(isHeader: hit.isHeader, rowIndex: hit.rowIndex, colIndex: hit.colIndex)
                guard hit.cell.attributed.length > 0 else { return cellRange.location }
                drawStorage.setAttributedString(hit.cell.attributed)
                drawContainer.containerSize = NSSize(width: hit.textFrame.width, height: .greatestFiniteMagnitude)
                drawLayoutManager.ensureLayout(for: drawContainer)
                let cellPt = NSPoint(
                    x: max(0, min(hit.textFrame.width, localPt.x - hit.textFrame.minX)),
                    y: max(0, min(hit.textFrame.height, localPt.y - hit.textFrame.minY))
                )
                var fraction: CGFloat = 0
                let idx = drawLayoutManager.characterIndex(for: cellPt, in: drawContainer, fractionOfDistanceBetweenInsertionPoints: &fraction)
                let len = hit.cell.attributed.length
                let clamped = max(0, min(len, idx))
                let localChar: Int
                if fraction >= 0.5, clamped < len {
                    let ns = hit.cell.attributed.string as NSString
                    let composed = ns.rangeOfComposedCharacterSequence(at: clamped)
                    let unit = ns.character(at: clamped)
                    localChar = (unit != 0x0A && unit != 0x0D) ? NSMaxRange(composed) : clamped
                } else {
                    localChar = clamped
                }
                return cellRange.location + min(cellRange.length, localChar)
            }
            if localPt.y <= layout.headerBand.rect.minY { return 0 }
            return (tablePlainText() as NSString).length
        }

        func characterBoundaryAnchor(forTableCharIndex tableCharIndex: Int, trailing: Bool, in host: NSView) -> (point: CGPoint, lineRect: CGRect)? {
            guard let layout = preparedLayout else { return nil }
            let mapping = buildPlainTextMapping()
            let totalLen = (mapping.text as NSString).length
            guard totalLen > 0 else { return nil }
            let clamped = max(0, min(totalLen, tableCharIndex))

            func anchorInBand(
                _ band: MarkdownTablePreparedLayoutCache.RowBand,
                ranges: [NSRange],
                verticalPad: CGFloat
            ) -> (point: CGPoint, lineRect: CGRect)? {
                for col in 0..<min(band.cells.count, ranges.count) {
                    let r = ranges[col]
                    guard clamped >= r.location, clamped <= r.location + r.length else { continue }
                    let attr = band.cells[col].attributed
                    guard attr.length > 0 else { continue }
                    let textWidth = max(1, layout.colWidths[col] - 20)
                    let origin = NSPoint(x: layout.colOffsets[col] + 10, y: band.rect.minY + verticalPad)
                    drawStorage.setAttributedString(attr)
                    drawContainer.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
                    drawLayoutManager.ensureLayout(for: drawContainer)
                    let localIdx = max(0, min(attr.length, clamped - r.location))
                    let useTrailing = localIdx >= attr.length || (trailing && localIdx > 0)
                    let glyphCharIdx = useTrailing ? localIdx - 1 : localIdx
                    let glyphRange = drawLayoutManager.glyphRange(forCharacterRange: NSRange(location: glyphCharIdx, length: 1), actualCharacterRange: nil)
                    guard glyphRange.length > 0 else { continue }
                    let glyphRect = drawLayoutManager.boundingRect(forGlyphRange: glyphRange, in: drawContainer)
                    var lineRect = drawLayoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                    let nudge = min(0.5, max(0, glyphRect.width / 4))
                    let pt = NSPoint(
                        x: origin.x + (useTrailing ? glyphRect.maxX - nudge : glyphRect.minX + nudge),
                        y: origin.y + lineRect.midY
                    )
                    lineRect.origin.x += origin.x
                    lineRect.origin.y += origin.y
                    return (host.convert(pt, from: self), host.convert(lineRect, from: self))
                }
                return nil
            }

            if let hit = anchorInBand(layout.headerBand, ranges: mapping.headerRanges, verticalPad: 7) {
                return hit
            }
            for (rowIdx, band) in layout.dataBands.enumerated() where rowIdx < mapping.dataRanges.count {
                if let hit = anchorInBand(band, ranges: mapping.dataRanges[rowIdx], verticalPad: 6) {
                    return hit
                }
            }
            return nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                if window != nil {
                    needsTrackingAreaRefreshAfterScroll = true
                    registerForScrollGateCursorRefresh()
                }
                return
            }
            if let existing = trackingAreaRef {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        private func visibleLinkRects(in visible: NSRect) -> [NSRect] {
            guard let layout = preparedLayout, !visible.isNull, !visible.isEmpty else { return [] }
            var linkRects: [NSRect] = []

            func collectBand(_ band: MarkdownTablePreparedLayoutCache.RowBand, isHeader: Bool, rowIndex: Int, vPad: CGFloat) {
                guard band.rect.intersects(visible) else { return }
                for col in 0..<min(band.cells.count, layout.colWidths.count) {
                    if let active = activeCellCoord,
                       active.isHeader == isHeader,
                       active.rowIndex == rowIndex,
                       active.colIndex == col {
                        continue
                    }
                    let cell = band.cells[col]
                    guard cell.hasLinks, cell.attributed.length > 0 else { continue }
                    let cellX = layout.colOffsets[col]
                    let cellW = layout.colWidths[col]
                    if cellX + cellW < visible.minX || cellX > visible.maxX { continue }
                    let textWidth = max(1, cellW - 20)
                    let textFrame = NSRect(
                        x: cellX + 10,
                        y: band.rect.minY + vPad,
                        width: textWidth,
                        height: max(1, band.rect.height - vPad * 2)
                    )
                    let clippedFrame = textFrame.intersection(visible)
                    guard !clippedFrame.isNull, !clippedFrame.isEmpty else { continue }
                    drawStorage.setAttributedString(cell.attributed)
                    drawContainer.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
                    drawLayoutManager.ensureLayout(for: drawContainer)
                    let entries = AlmaSelectableMarkdownText.SelectableTextView.visibleLinkCursorEntries(
                        in: clippedFrame,
                        textStorage: drawStorage,
                        layoutManager: drawLayoutManager,
                        textContainer: drawContainer,
                        textContainerOrigin: textFrame.origin
                    )
                    for entry in entries {
                        linkRects.append(entry.rect)
                    }
                }
            }

            collectBand(layout.headerBand, isHeader: true, rowIndex: -1, vPad: 7)
            for (rowIndex, band) in layout.dataBands.enumerated() {
                if band.rect.minY > visible.maxY { break }
                collectBand(band, isHeader: false, rowIndex: rowIndex, vPad: 6)
            }
            return linkRects
        }

        func cursorRectAssignments(in visible: NSRect) -> [(rect: NSRect, cursor: NSCursor)] {
            guard !visible.isNull, !visible.isEmpty else { return [] }
            let linkRects = visibleLinkRects(in: visible)
            var excludedRects = linkRects
            if let activeTV = activeCellTextView, !activeTV.isHidden {
                let activeVisible = activeTV.frame.intersection(visible)
                if !activeVisible.isNull, !activeVisible.isEmpty {
                    excludedRects.append(activeVisible)
                }
            }
            var assignments: [(rect: NSRect, cursor: NSCursor)] = []
            if excludedRects.isEmpty {
                assignments.append((rect: visible, cursor: .arrow))
            } else {
                for rect in AlmaSelectableMarkdownText.SelectableTextView.subtractingRects(excludedRects, from: visible) {
                    assignments.append((rect: rect, cursor: .arrow))
                }
            }
            for linkRect in linkRects {
                assignments.append((rect: linkRect, cursor: .pointingHand))
            }
            return assignments
        }

        override func resetCursorRects() {
            discardCursorRects()
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                needsCursorRefreshAfterScroll = true
                registerForScrollGateCursorRefresh()
                return
            }
            let visible = visibleRect.intersection(bounds)
            for entry in cursorRectAssignments(in: visible) {
                addCursorRect(entry.rect, cursor: entry.cursor)
            }
        }

        nonisolated static func shouldForwardScrollWheelToOuterResponder(
            hasHorizontalScrollWrapper: Bool,
            allowsHorizontalScroll: Bool,
            hasOuterEnclosingScrollView: Bool,
            enclosesVerticalScroll: Bool,
            enclosingDocHeight: CGFloat,
            enclosingVisibleHeight: CGFloat,
            scrollingDeltaX: CGFloat,
            scrollingDeltaY: CGFloat
        ) -> Bool {
            guard hasHorizontalScrollWrapper, hasOuterEnclosingScrollView else {
                return false
            }
            if !allowsHorizontalScroll {
                return true
            }
            guard abs(scrollingDeltaY) >= abs(scrollingDeltaX) else {
                return false
            }
            return !enclosesVerticalScroll || enclosingDocHeight <= enclosingVisibleHeight + 1.0
        }

        override func scrollWheel(with event: NSEvent) {
            if let enclosing = enclosingScrollView,
               Self.shouldForwardScrollWheelToOuterResponder(
                   hasHorizontalScrollWrapper: hasHorizontalScrollWrapper,
                   allowsHorizontalScroll: allowsHorizontalScroll,
                   hasOuterEnclosingScrollView: enclosing.enclosingScrollView != nil,
                   enclosesVerticalScroll: enclosing.hasVerticalScroller,
                   enclosingDocHeight: enclosing.documentView?.bounds.height ?? 0,
                   enclosingVisibleHeight: enclosing.contentView.bounds.height,
                   scrollingDeltaX: event.scrollingDeltaX,
                   scrollingDeltaY: event.scrollingDeltaY
               ),
               let target = enclosing.nextResponder {
                target.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }

        private func applyTableCursor(atWindowPoint windowPoint: NSPoint) {
            let pt = convert(windowPoint, from: nil)
            if let activeTV = activeCellTextView, !activeTV.isHidden, activeTV.frame.contains(pt) {
                let tvPt = activeTV.convert(windowPoint, from: nil)
                let cursor = activeTV.resolvedLinkCursor(at: tvPt) ?? .iBeam
                showingPointingHand = (cursor == .pointingHand)
                cursor.set()
                return
            }
            let hitLink = resolveLink(at: pt, tolerance: 0) != nil
            showingPointingHand = hitLink
            if hitLink {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        override func cursorUpdate(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            applyTableCursor(atWindowPoint: event.locationInWindow)
        }

        override func mouseMoved(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            applyTableCursor(atWindowPoint: event.locationInWindow)
        }

        override func mouseExited(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            if showingPointingHand {
                showingPointingHand = false
                NSCursor.arrow.set()
            }
        }

        override func mouseDown(with event: NSEvent) {
            let pt = convert(event.locationInWindow, from: nil)
            let isShiftExtend = event.modifierFlags.contains(.shift) && (selectionCoordinator?.hasShiftAnchor == true)
            if event.clickCount == 1, !isShiftExtend, let url = resolveLink(at: pt) {
                onOpenURL?(url)
                return
            }
            if let coordinator = selectionCoordinator,
               coordinator.supportsMultiBlockSelection,
               event.clickCount == 1,
               isShiftExtend {
                coordinator.trackDragSelection(startingIn: nil, initialEvent: event)
                return
            }
            if let hit = resolveCellHit(at: pt), hit.cell.attributed.length > 0 {
                tableLogicalSelectionRange = nil
                mountSelectableCellEditor(hit)
                activeCellTextView?.mouseDown(with: event)
                return
            }
            teardownActiveCellTextView()
            tableLogicalSelectionRange = nil
            super.mouseDown(with: event)
        }

        private struct CellHit {
            let isHeader: Bool
            let rowIndex: Int
            let colIndex: Int
            let band: MarkdownTablePreparedLayoutCache.RowBand
            let vPad: CGFloat
            let cell: MarkdownTablePreparedLayoutCache.CellEntry
            let textFrame: NSRect
        }

        private func resolveCellHit(at pt: NSPoint) -> CellHit? {
            guard let layout = preparedLayout, bounds.contains(pt) else { return nil }
            let hitRow: (isHeader: Bool, rowIdx: Int, band: MarkdownTablePreparedLayoutCache.RowBand, vPad: CGFloat)? = {
                if layout.headerBand.rect.contains(pt) {
                    return (true, -1, layout.headerBand, 7)
                }
                var lo = 0
                var hi = layout.dataBands.count - 1
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let r = layout.dataBands[mid].rect
                    if pt.y < r.minY {
                        hi = mid - 1
                    } else if pt.y > r.maxY {
                        lo = mid + 1
                    } else {
                        return (false, mid, layout.dataBands[mid], 6)
                    }
                }
                return nil
            }()
            guard let (isHeader, rowIdx, band, vPad) = hitRow else { return nil }
            var hitCol: Int?
            for col in 0..<layout.colWidths.count {
                let x0 = layout.colOffsets[col]
                if pt.x >= x0 && pt.x <= x0 + layout.colWidths[col] {
                    hitCol = col
                    break
                }
            }
            guard let col = hitCol, col < band.cells.count else { return nil }
            let textWidth = max(1, layout.colWidths[col] - 20)
            let textFrame = NSRect(
                x: layout.colOffsets[col] + 10,
                y: band.rect.minY + vPad,
                width: textWidth,
                height: max(1, band.rect.height - vPad * 2)
            )
            return CellHit(
                isHeader: isHeader,
                rowIndex: rowIdx,
                colIndex: col,
                band: band,
                vPad: vPad,
                cell: band.cells[col],
                textFrame: textFrame
            )
        }

        private func mountSelectableCellEditor(_ hit: CellHit) {
            let coord = (isHeader: hit.isHeader, rowIndex: hit.rowIndex, colIndex: hit.colIndex)
            if let existing = activeCellTextView, let prev = activeCellCoord,
               prev.isHeader == coord.isHeader, prev.rowIndex == coord.rowIndex, prev.colIndex == coord.colIndex {
                existing.frame = hit.textFrame
                return
            }
            teardownActiveCellTextView()
            let tv = AlmaSelectableMarkdownText.Pool.acquireInline()
            tv.delegate = cellDelegate
            tv.documentRowIndex = documentRowIndex
            tv.explicitRowCharOffset = cellRangeInTablePlainText(
                isHeader: hit.isHeader,
                rowIndex: hit.rowIndex,
                colIndex: hit.colIndex
            ).location
            tv.tableCellID = "\(hit.isHeader ? "H" : "D"):\(hit.rowIndex):\(hit.colIndex)"
            tv.selectionCoordinator = selectionCoordinator
            tv.onOpenURL = onOpenURL
            tv.proseDecorationFlags = []
            tv.blockquoteStripeSpans = []
            tv.markdownLayoutManager.verticalChipInset = preparedLayout?.chipVerticalInset ?? 0
            tv.markdownLayoutManager.hasLinkOrUnderline = hit.cell.hasLinkOrUnderline
            tv.markdownLayoutManager.containsCJKOrFullwidth = hit.cell.containsCJKOrFullwidth
            tv.markdownLayoutManager.mayContainCJKUnderlineOrLink = hit.cell.hasLinkOrUnderline && hit.cell.containsCJKOrFullwidth
            tv.frame = hit.textFrame
            tv.textContainer?.containerSize = NSSize(width: hit.textFrame.width, height: .greatestFiniteMagnitude)
            tv.isUpdatingFromSwiftUI = true
            tv.textStorage?.setAttributedString(hit.cell.attributed)
            tv.isUpdatingFromSwiftUI = false
            tv.markdownLayoutManager.ensureLayout(for: tv.textContainer!)
            addSubview(tv)
            activeCellTextView = tv
            activeCellCoord = coord
            tv.invalidateLinkCursorState(knownHasLinks: hit.cell.hasLinks)
            invalidateCursorRectsOrDefer()
            needsDisplay = true
        }

        private func resolveLink(at pt: NSPoint, tolerance: CGFloat = 2) -> URL? {
            guard let hit = resolveCellHit(at: pt), hit.cell.hasLinks, hit.cell.attributed.length > 0 else { return nil }
            drawStorage.setAttributedString(hit.cell.attributed)
            drawContainer.containerSize = NSSize(width: hit.textFrame.width, height: .greatestFiniteMagnitude)
            drawLayoutManager.ensureLayout(for: drawContainer)
            guard drawLayoutManager.numberOfGlyphs > 0 else { return nil }

            let localPt = NSPoint(x: pt.x - hit.textFrame.minX, y: pt.y - hit.textFrame.minY)
            var fraction: CGFloat = 0
            let glyphIdx = drawLayoutManager.glyphIndex(for: localPt, in: drawContainer, fractionOfDistanceThroughGlyph: &fraction)
            guard glyphIdx < drawLayoutManager.numberOfGlyphs else { return nil }
            let glyphRect = drawLayoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: drawContainer)
            let hitRect = tolerance > 0 ? glyphRect.insetBy(dx: -tolerance, dy: -tolerance) : glyphRect
            guard hitRect.contains(localPt) else { return nil }
            let charIdx = drawLayoutManager.characterIndexForGlyph(at: glyphIdx)
            guard charIdx < hit.cell.attributed.length,
                  let rawLink = hit.cell.attributed.attribute(.link, at: charIdx, effectiveRange: nil) else {
                return nil
            }
            return ExternalOpenParser.coerceURL(from: rawLink)
        }

        private func drawRowBand(
            _ band: MarkdownTablePreparedLayoutCache.RowBand,
            isHeader: Bool,
            rowIndex: Int,
            verticalPad: CGFloat,
            colOffsets: [CGFloat],
            colWidths: [CGFloat],
            dirtyRect: NSRect,
            cellPlainRanges: [NSRange]?
        ) {
            let activeTableSelection = (tableLogicalSelectionRange?.length ?? 0) > 0 ? tableLogicalSelectionRange : nil
            for col in 0..<min(band.cells.count, colWidths.count) {
                if let active = activeCellCoord,
                   active.isHeader == isHeader,
                   active.rowIndex == rowIndex,
                   active.colIndex == col {
                    continue
                }
                let cellRect = NSRect(
                    x: colOffsets[col],
                    y: band.rect.minY,
                    width: colWidths[col],
                    height: band.rect.height
                )
                guard cellRect.intersects(dirtyRect) else { continue }
                let cell = band.cells[col]
                let attr = cell.attributed
                guard attr.length > 0 else { continue }
                let textWidth = max(1, colWidths[col] - 20)
                drawLayoutManager.hasLinkOrUnderline = cell.hasLinkOrUnderline
                drawLayoutManager.containsCJKOrFullwidth = cell.containsCJKOrFullwidth
                drawLayoutManager.mayContainCJKUnderlineOrLink = cell.hasLinkOrUnderline && cell.containsCJKOrFullwidth
                drawStorage.setAttributedString(attr)
                drawContainer.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
                let glyphRange = drawLayoutManager.glyphRange(for: drawContainer)
                guard glyphRange.length > 0 else { continue }
                let origin = NSPoint(x: colOffsets[col] + 10, y: band.rect.minY + verticalPad)
                drawLayoutManager.drawBackground(forGlyphRange: glyphRange, at: origin)
                if let activeTableSelection,
                   let cellPlainRanges,
                   col < cellPlainRanges.count {
                    let cellRange = cellPlainRanges[col]
                    let inter = NSIntersectionRange(activeTableSelection, cellRange)
                    if inter.length > 0 {
                        let localRange = NSRange(location: inter.location - cellRange.location, length: inter.length)
                        let selGlyphs = drawLayoutManager.glyphRange(forCharacterRange: localRange, actualCharacterRange: nil)
                        if selGlyphs.length > 0 {
                            NSGraphicsContext.saveGraphicsState()
                            NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
                            drawLayoutManager.enumerateEnclosingRects(
                                forGlyphRange: selGlyphs,
                                withinSelectedGlyphRange: selGlyphs,
                                in: drawContainer
                            ) { rect, _ in
                                let fillRect = NSRect(
                                    x: origin.x + rect.minX,
                                    y: origin.y + rect.minY,
                                    width: rect.width,
                                    height: rect.height
                                )
                                if fillRect.intersects(dirtyRect) {
                                    fillRect.fill(using: .sourceOver)
                                }
                            }
                            NSGraphicsContext.restoreGraphicsState()
                        }
                    }
                }
                drawLayoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let layout = preparedLayout else { return }
            let mapping: (text: String, headerRanges: [NSRange], dataRanges: [[NSRange]])? =
                (tableLogicalSelectionRange?.length ?? 0) > 0 ? buildPlainTextMapping() : nil
            let headerFill = Palette.textPrimary.withAlphaComponent(0.06)
            let stripeFill = Palette.textPrimary.withAlphaComponent(0.032)
            let hairlineColor = Palette.hairline
            let rowDividerColor = Palette.hairline.withAlphaComponent(0.7)

            if layout.headerBand.rect.intersects(dirtyRect) {
                headerFill.setFill()
                layout.headerBand.rect.intersection(dirtyRect).fill()
                drawRowBand(
                    layout.headerBand,
                    isHeader: true,
                    rowIndex: -1,
                    verticalPad: 7,
                    colOffsets: layout.colOffsets,
                    colWidths: layout.colWidths,
                    dirtyRect: dirtyRect,
                    cellPlainRanges: mapping?.headerRanges
                )
            }

            let headerDivider = NSRect(x: 0, y: layout.dividerAfterHeaderY, width: layout.totalSize.width, height: 1.0)
            if headerDivider.intersects(dirtyRect) {
                hairlineColor.setFill()
                headerDivider.intersection(dirtyRect).fill()
            }

            guard !layout.dataBands.isEmpty else { return }

            // Binary-search first data row whose maxY >= dirtyRect.minY.
            var lo = 0
            var hi = layout.dataBands.count - 1
            var startRow = layout.dataBands.count
            while lo <= hi {
                let mid = (lo + hi) / 2
                if layout.dataBands[mid].rect.maxY >= dirtyRect.minY - 1 {
                    startRow = mid
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }
            guard startRow < layout.dataBands.count else { return }

            for rowIndex in startRow..<layout.dataBands.count {
                let band = layout.dataBands[rowIndex]
                if band.rect.minY > dirtyRect.maxY + 1 {
                    break
                }
                if !rowIndex.isMultiple(of: 2), band.rect.intersects(dirtyRect) {
                    stripeFill.setFill()
                    band.rect.intersection(dirtyRect).fill()
                }
                if band.rect.intersects(dirtyRect) {
                    let rowRanges = mapping.flatMap { rowIndex < $0.dataRanges.count ? $0.dataRanges[rowIndex] : nil }
                    drawRowBand(
                        band,
                        isHeader: false,
                        rowIndex: rowIndex,
                        verticalPad: 6,
                        colOffsets: layout.colOffsets,
                        colWidths: layout.colWidths,
                        dirtyRect: dirtyRect,
                        cellPlainRanges: rowRanges
                    )
                }
                if rowIndex + 1 < layout.dataBands.count {
                    let sep = NSRect(x: 0, y: band.rect.maxY, width: layout.totalSize.width, height: 0.75)
                    if sep.intersects(dirtyRect) {
                        rowDividerColor.setFill()
                        sep.intersection(dirtyRect).fill()
                    }
                }
            }
        }
    }

    @MainActor
    enum Pool {
        static let maxPooledViews = 24

        @MainActor
        private final class Storage: RenderCacheTrimmable, @unchecked Sendable {
            static let shared = Storage()

            var views: [TableCanvasNSView] = []
            nonisolated(unsafe) private var didHideObserver: NSObjectProtocol?

            private init() {
                RenderCacheRegistry.shared.register(
                    target: self,
                    clearOnMainActor: true,
                    appearanceSensitive: false
                )
                didHideObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didHideNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clear()
                    }
                }
            }

            nonisolated func trim(toByteFraction fraction: Double) {
                guard fraction < 1.0 else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self.clear()
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.clear()
                        }
                    }
                }
            }

            func clear() {
                for view in views {
                    view.clearTransientBuffers()
                }
                views.removeAll(keepingCapacity: false)
            }
        }

        static var count: Int { Storage.shared.views.count }

        static func acquire() -> TableCanvasNSView {
            if let reused = Storage.shared.views.popLast() {
                return reused
            }
            return TableCanvasNSView(frame: .zero)
        }

        static func release(_ view: TableCanvasNSView) {
            view.unregisterFromScrollGateCursorRefresh()
            view.teardownActiveCellTextView()
            view.tableLogicalSelectionRange = nil
            view.preparedLayout = nil
            view.documentRowIndex = nil
            view.markdownHeaders = []
            view.markdownAlignments = []
            view.markdownRows = []
            view.hasHorizontalScrollWrapper = false
            view.allowsHorizontalScroll = false
            view.selectionCoordinator = nil
            view.onOpenURL = nil
            view.clearTransientBuffers()
            view.updateBackingLayerPreference(for: .zero)
            if Storage.shared.views.count < maxPooledViews {
                Storage.shared.views.append(view)
            }
        }

        @discardableResult
        static func prewarmOneIfNeeded(targetCount: Int) -> Bool {
            let clamped = min(maxPooledViews, max(0, targetCount))
            guard Storage.shared.views.count < clamped else { return false }
            Storage.shared.views.append(TableCanvasNSView(frame: .zero))
            return true
        }

        static func clear() {
            Storage.shared.clear()
        }
    }

    private var resolvedLayout: MarkdownTablePreparedLayoutCache.Layout {
        MarkdownTablePreparedLayoutCache.shared.layout(
            headers: headers,
            alignments: alignments,
            rows: rows,
            columnWidths: columnWidths,
            fontSize: fontSize,
            colorScheme: colorScheme,
            typography: typography,
            repoRootPath: repoRootPath,
            linkGeneration: linkGeneration
        )
    }

    func makeNSView(context: Context) -> TableCanvasNSView {
        let view = Pool.acquire()
        view.isDark = (colorScheme == .dark)
        view.hasHorizontalScrollWrapper = hasHorizontalScrollWrapper
        view.allowsHorizontalScroll = allowsHorizontalScroll
        view.documentRowIndex = rowIndex
        view.markdownHeaders = headers
        view.markdownAlignments = alignments
        view.markdownRows = rows
        view.selectionCoordinator = selectionCoordinator
        view.onOpenURL = onOpenURL
        view.preparedLayout = resolvedLayout
        view.scheduleDeferredSelectionSync()
        return view
    }

    func updateNSView(_ nsView: TableCanvasNSView, context: Context) {
        nsView.isDark = (colorScheme == .dark)
        nsView.hasHorizontalScrollWrapper = hasHorizontalScrollWrapper
        nsView.allowsHorizontalScroll = allowsHorizontalScroll
        nsView.documentRowIndex = rowIndex
        nsView.markdownHeaders = headers
        nsView.markdownAlignments = alignments
        nsView.markdownRows = rows
        nsView.selectionCoordinator = selectionCoordinator
        nsView.onOpenURL = onOpenURL
        nsView.preparedLayout = resolvedLayout
        if nsView.window != nil {
            selectionCoordinator?.syncSelectionToTableView(nsView)
        } else {
            nsView.scheduleDeferredSelectionSync()
        }
    }

    static func dismantleNSView(_ nsView: TableCanvasNSView, coordinator: ()) {
        Pool.release(nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TableCanvasNSView, context: Context) -> CGSize? {
        resolvedLayout.totalSize
    }
}

/// Non-scrolling Grid renderer shared by inline `MarkdownTableView` and image export snapshots.
struct MarkdownTableGridContent: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat
    var columnWidths: [CGFloat]? = nil

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { col, header in
                    let colWidth = columnWidths.flatMap { col < $0.count ? $0[col] : nil }
                    AlmaInlineMarkdownText(
                        text: header,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize * 0.92,
                        weight: .semibold,
                        color: .difText,
                        textAlignment: swiftTextAlignment(for: col),
                        role: .tableHeader
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(
                        width: colWidth,
                        alignment: swiftAlignment(for: col)
                    )
                    .frame(
                        maxWidth: colWidth == nil ? .infinity : nil,
                        maxHeight: .infinity,
                        alignment: swiftAlignment(for: col)
                    )
                }
            }
            .background(Color.difText.opacity(0.06))

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 1)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                        let colWidth = columnWidths.flatMap { col < $0.count ? $0[col] : nil }
                        AlmaInlineMarkdownText(
                            text: cell,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize * 0.9,
                            weight: .regular,
                            color: .difText,
                            textAlignment: swiftTextAlignment(for: col),
                            role: .tableBody
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(
                            width: colWidth,
                            alignment: swiftAlignment(for: col)
                        )
                        .frame(
                            maxWidth: colWidth == nil ? .infinity : nil,
                            maxHeight: .infinity,
                            alignment: swiftAlignment(for: col)
                        )
                    }
                }
                .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.difText.opacity(0.032))

                if rowIndex + 1 < rows.count {
                    Rectangle()
                        .fill(Color.difHairline.opacity(0.7))
                        .frame(height: 0.75)
                }
            }
        }
        // Use native SwiftUI Text layout inside Grid cells so row heights never desync from AppKit NSTextView bounds.
        .environment(\.almaMarkdownSelectionCoordinator, nil)
        .environment(\.almaUseLightweightText, true)
    }

    private func swiftAlignment(for column: Int) -> Alignment {
        let align = column < alignments.count ? alignments[column] : .leading
        switch align {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    private func swiftTextAlignment(for column: Int) -> TextAlignment {
        let align = column < alignments.count ? alignments[column] : .leading
        switch align {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

@MainActor
enum AlmaCodeSyntaxHighlighter {
    /// Returns a syntax-highlighted `AttributedString` for a fenced code snippet using the shared Markdown highlight cache.
    static func attributedCode(code: String, lang: String?, isDark: Bool) -> AttributedString {
        let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cacheKey = MarkdownCodeHighlightCache.Key(code: code, lang: normalizedLang, isDark: isDark)
        if let cached = MarkdownCodeHighlightCache.shared.get(cacheKey) {
            return cached
        }

        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let theme: CanvasTheme = isDark ? .dark : .light
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: lang)

        guard spec.family != .plain, lines.count <= 450 else {
            var plain = AttributedString(code)
            plain[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(cgColor: theme.text)
            MarkdownCodeHighlightCache.shared.set(plain, for: cacheKey)
            return plain
        }

        let lineSpans = MarkdownSyntaxSpanCache.shared.spans(for: code, rawLang: lang, lines: lines, spec: spec)
        var result = AttributedString()

        for index in lines.indices {
            if index > 0 {
                result.append(AttributedString("\n"))
            }
            let line = lines[index]
            var attrLine = AttributedString(line)
            attrLine[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(cgColor: theme.text)

            let spans = index < lineSpans.count ? lineSpans[index] : []
            let utf16Count = line.utf16.count
            for span in spans {
                let start = max(0, Int(span.start))
                let end = min(utf16Count, start + max(0, Int(span.length)))
                guard start < end,
                      let utf16Start = line.utf16.index(line.utf16.startIndex, offsetBy: start, limitedBy: line.utf16.endIndex),
                      let utf16End = line.utf16.index(line.utf16.startIndex, offsetBy: end, limitedBy: line.utf16.endIndex),
                      let lower = AttributedString.Index(utf16Start, within: attrLine),
                      let upper = AttributedString.Index(utf16End, within: attrLine),
                      lower < upper else {
                    continue
                }
                let style = theme.style(for: span.kind, language: spec)
                attrLine[lower..<upper][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(cgColor: style.color)
            }
            result.append(attrLine)
        }
        MarkdownCodeHighlightCache.shared.set(result, for: cacheKey)
        return result
    }
}

@MainActor
private final class MarkdownCodeHighlightCache {
    static let shared = MarkdownCodeHighlightCache()

    struct Key: Hashable {
        let code: String
        let lang: String
        let isDark: Bool
    }

    private let cache = BoundedLRUCache<Key, AttributedString>(
        maxEntries: 512,
        maxBytes: 8 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    func get(_ key: Key) -> AttributedString? {
        cache.get(key)
    }

    func set(_ value: AttributedString, for key: Key) {
        cache.set(value, for: key, cost: max(256, key.code.utf8.count * 4))
    }
}

@MainActor
final class MarkdownCodeNSAttributedCache {
    static let shared = MarkdownCodeNSAttributedCache()

    struct Key: Hashable, Sendable {
        let kind: Int // 0 = code, 1 = diff
        let code: String
        let lang: String
        let isDark: Bool
        let fontSizeCentis: Int
        let codeFamily: String?
        let codeSlot: MarkdownSlotStyle
        let codeLineSpacingCentis: Int
        let boldWeight: CodeFontWeight
        let uiScaleCentis: Int
        let fauxBoldCentis: Int
    }

    private let cache = BoundedLRUCache<Key, NSAttributedString>(
        maxEntries: 512,
        maxBytes: 12 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    func get(_ key: Key) -> NSAttributedString? {
        cache.get(key)
    }

    func set(_ value: NSAttributedString, for key: Key) {
        cache.set(value, for: key, cost: max(512, key.code.utf8.count + value.length * 16))
    }

    private static let darkSyntaxNSColors: [NSColor] = CanvasTheme.dark.styles(for: nil).map {
        NSColor(cgColor: $0.color) ?? NSColor.labelColor
    }
    private static let darkGoNSColors: [NSColor] = CanvasTheme.dark.styles(for: MarkdownDocumentParser.languageSpec(forFenceLanguage: "go")).map {
        NSColor(cgColor: $0.color) ?? NSColor.labelColor
    }
    private static let lightSyntaxNSColors: [NSColor] = CanvasTheme.light.styles(for: nil).map {
        NSColor(cgColor: $0.color) ?? NSColor.labelColor
    }
    private static let lightGoNSColors: [NSColor] = CanvasTheme.light.styles(for: MarkdownDocumentParser.languageSpec(forFenceLanguage: "go")).map {
        NSColor(cgColor: $0.color) ?? NSColor.labelColor
    }
    private static let darkBaseTextColor: NSColor = NSColor(cgColor: CanvasTheme.dark.text) ?? NSColor.labelColor
    private static let lightBaseTextColor: NSColor = NSColor(cgColor: CanvasTheme.light.text) ?? NSColor.labelColor

    private static func tokenColorTable(isDark: Bool, language: LanguageSpec) -> [NSColor] {
        let isGo = (language.name == "Go")
        if isDark {
            return isGo ? darkGoNSColors : darkSyntaxNSColors
        }
        return isGo ? lightGoNSColors : lightSyntaxNSColors
    }

    static func buildCodeAttributedString(
        code: String,
        lang: String?,
        normalizedLang: String,
        isDark: Bool,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle
    ) -> (NSAttributedString, Key) {
        let cacheKey = makeKey(
            kind: 0,
            code: code,
            lang: normalizedLang,
            isDark: isDark,
            fontSize: fontSize,
            typography: typography
        )
        if let hit = shared.get(cacheKey) {
            return (hit, cacheKey)
        }

        let nsFont = typography.nsCodeFont(pointSize: fontSize * 0.92)
        let lineSpacing = max(0, typography.codeLineSpacing)
        let halfSpacing = lineSpacing * 0.5
        let baseLineHeight = MarkdownAttributedMeasurer.defaultLineHeight(for: nsFont)
        let needsFauxBold = typography.codeBlockNeedsFauxBold
        let baseTextColor = isDark ? darkBaseTextColor : lightBaseTextColor

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 0
        paragraph.minimumLineHeight = baseLineHeight + lineSpacing

        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .foregroundColor: baseTextColor,
            .paragraphStyle: paragraph,
        ]
        if needsFauxBold {
            baseAttrs[.strokeWidth] = NSNumber(value: Double(typography.fauxBoldStrokeWidthPercent))
            baseAttrs[.strokeColor] = baseTextColor
        }
        if halfSpacing > 0.001 {
            baseAttrs[.baselineOffset] = halfSpacing
        }

        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: lang)
        guard spec.family != .plain, lines.count <= 450 else {
            let plain = NSAttributedString(string: code, attributes: baseAttrs)
            shared.set(plain, for: cacheKey)
            return (plain, cacheKey)
        }

        let lineSpans = MarkdownSyntaxSpanCache.shared.spans(for: code, rawLang: lang, lines: lines, spec: spec)
        let colorTable = tokenColorTable(isDark: isDark, language: spec)
        let colorCount = colorTable.count
        let output = NSMutableAttributedString(string: code, attributes: baseAttrs)
        let totalUTF16 = output.length

        output.beginEditing()
        var lineStartUTF16 = 0
        for index in lines.indices {
            if index > 0 {
                lineStartUTF16 += 1
            }
            let line = lines[index]
            let utf16Count = (line as NSString).length
            let spans = index < lineSpans.count ? lineSpans[index] : []
            for span in spans {
                let start = max(0, Int(span.start))
                let end = min(utf16Count, start + max(0, Int(span.length)))
                guard start < end, lineStartUTF16 + end <= totalUTF16 else { continue }
                let kindIdx = Int(span.kind.rawValue)
                let color = kindIdx < colorCount ? colorTable[kindIdx] : baseTextColor
                let range = NSRange(location: lineStartUTF16 + start, length: end - start)
                output.addAttribute(.foregroundColor, value: color, range: range)
                if needsFauxBold {
                    output.addAttribute(.strokeColor, value: color, range: range)
                }
            }
            lineStartUTF16 += utf16Count
        }
        output.endEditing()

        shared.set(output, for: cacheKey)
        return (output, cacheKey)
    }

    static func buildDiffAttributedString(
        code: String,
        lines: [MarkdownDiffLine]? = nil,
        isDark: Bool,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle
    ) -> (NSAttributedString, Key) {
        let cacheKey = makeKey(
            kind: 1,
            code: code,
            lang: "diff",
            isDark: isDark,
            fontSize: fontSize,
            typography: typography
        )
        if let hit = shared.get(cacheKey) {
            return (hit, cacheKey)
        }

        let resolvedLines = lines ?? MarkdownDocumentParser.classifyDiffLines(code)
        let nsFont = typography.nsCodeFont(pointSize: fontSize * 0.91)
        let diffLineVerticalPadding = max(0.5, typography.codeLineSpacing * 0.5 + 0.5)
        let extraLineHeight = diffLineVerticalPadding * 2
        let baseLineHeight = MarkdownAttributedMeasurer.defaultLineHeight(for: nsFont)
        let needsFauxBold = typography.codeBlockNeedsFauxBold
        let strokeWidthNum: NSNumber? = needsFauxBold ? NSNumber(value: Double(typography.fauxBoldStrokeWidthPercent)) : nil

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 0
        paragraph.minimumLineHeight = baseLineHeight + extraLineHeight

        let addedColor = NSColor(Color.difAdded)
        let removedColor = NSColor(Color.difRemoved)
        let hunkColor = NSColor(Color.difAccent)
        let headerColor = NSColor(Color.difText2)
        let contextColor = NSColor(Color.difText)

        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .foregroundColor: contextColor,
            .paragraphStyle: paragraph,
        ]
        if let strokeWidthNum {
            baseAttrs[.strokeWidth] = strokeWidthNum
            baseAttrs[.strokeColor] = contextColor
        }
        if diffLineVerticalPadding > 0.001 {
            baseAttrs[.baselineOffset] = diffLineVerticalPadding
        }

        var fullText = ""
        fullText.reserveCapacity(code.utf8.count + resolvedLines.count)
        var lineOffsets: [(start: Int, length: Int, kind: MarkdownDiffLineKind)] = []
        lineOffsets.reserveCapacity(resolvedLines.count)
        var utf16Cursor = 0
        for (index, line) in resolvedLines.enumerated() {
            let textPart = line.text.isEmpty ? " " : line.text
            let hasNewline = index + 1 < resolvedLines.count
            let segLen = (textPart as NSString).length + (hasNewline ? 1 : 0)
            fullText.append(textPart)
            if hasNewline {
                fullText.append("\n")
            }
            lineOffsets.append((utf16Cursor, segLen, line.kind))
            utf16Cursor += segLen
        }

        let output = NSMutableAttributedString(string: fullText, attributes: baseAttrs)
        output.beginEditing()
        for entry in lineOffsets where entry.kind != .context && entry.length > 0 {
            let color: NSColor = switch entry.kind {
            case .added: addedColor
            case .removed: removedColor
            case .hunkHeader: hunkColor
            case .fileHeader: headerColor
            case .context: contextColor
            }
            let range = NSRange(location: entry.start, length: entry.length)
            output.addAttribute(.foregroundColor, value: color, range: range)
            if needsFauxBold {
                output.addAttribute(.strokeColor, value: color, range: range)
            }
        }
        output.endEditing()

        shared.set(output, for: cacheKey)
        return (output, cacheKey)
    }

    /// Prewarms Tier-2 `@MainActor` attributed strings & TextKit size caches for a standalone Markdown block
    /// (code block, Mermaid diagram, diff block, table, or nested blockquote/list).
    static func prewarmStandaloneBlock(
        _ block: MarkdownBlock,
        repoRootPath: String?,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle,
        colorScheme: ColorScheme,
        availableWidth: CGFloat
    ) {
        let isDark = (colorScheme == .dark)
        switch block {
        case let .codeBlock(lang, code):
            let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if normalizedLang == "mermaid" {
                MermaidDiagramParser.prewarm(
                    source: code,
                    availableWidth: availableWidth > 1 ? availableWidth : nil,
                    textStyle: typography.mermaidTextStyle
                )
            } else {
                let (attr, key) = buildCodeAttributedString(
                    code: code,
                    lang: lang,
                    normalizedLang: normalizedLang,
                    isDark: isDark,
                    fontSize: fontSize,
                    typography: typography
                )
                if MarkdownPrestyledSizeCache.shared.get(key) == nil {
                    _ = MarkdownPrestyledSizeCache.shared.measure(attr, for: key, cacheResult: true)
                }
            }
        case let .diffBlock(code):
            let (attr, key) = buildDiffAttributedString(
                code: code,
                lines: nil,
                isDark: isDark,
                fontSize: fontSize,
                typography: typography
            )
            if MarkdownPrestyledSizeCache.shared.get(key) == nil {
                _ = MarkdownPrestyledSizeCache.shared.measure(attr, for: key, cacheResult: true)
            }
        case let .table(headers, alignments, rows):
            guard availableWidth > 1 else { return }
            _ = MarkdownTablePreparedLayoutCache.shared.prewarmTable(
                headers: headers,
                alignments: alignments,
                rows: rows,
                availableWidth: availableWidth,
                fontSize: fontSize,
                colorScheme: colorScheme,
                typography: typography,
                repoRootPath: repoRootPath
            )
        case let .blockquote(inner):
            for child in inner {
                prewarmStandaloneBlock(
                    child,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize * 0.96,
                    typography: typography,
                    colorScheme: colorScheme,
                    availableWidth: max(120, availableWidth - 16)
                )
            }
        case let .list(_, _, items):
            for item in items {
                for child in item.children {
                    prewarmStandaloneBlock(
                        child,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize,
                        typography: typography,
                        colorScheme: colorScheme,
                        availableWidth: max(120, availableWidth - 22)
                    )
                }
            }
        case .heading, .paragraph, .thematicBreak:
            break
        }
    }

    static func makeKey(
        kind: Int,
        code: String,
        lang: String,
        isDark: Bool,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle
    ) -> Key {
        Key(
            kind: kind,
            code: code,
            lang: lang,
            isDark: isDark,
            fontSizeCentis: Int((fontSize * 100).rounded()),
            codeFamily: typography.resolvedFamily(for: .code),
            codeSlot: typography.resolvedSlotStyle(for: .code),
            codeLineSpacingCentis: Int((typography.codeLineSpacing * 100).rounded()),
            boldWeight: typography.boldWeight,
            uiScaleCentis: Int((typography.uiScaleFactor * 100).rounded()),
            fauxBoldCentis: Int((typography.fauxBoldStrength * 100).rounded())
        )
    }
}

/// Incremental line-by-line lexer & attributed-line cache for actively streaming code blocks.
/// Uses `Highlighter.highlightTracking` + `Highlighter.rehighlight` so appending tokens to a 150-line
/// streaming code fence only re-lexes and re-styles the 1–2 newly modified lines instead of O(L²).
@MainActor
final class MarkdownIncrementalCodeHighlighter {
    private var lastLang: String = ""
    private var lastLines: [String] = []
    private var lineSpans: [[SyntaxSpan]] = []
    private var lineStates: [Highlighter.State] = []

    private struct StyleKey: Equatable {
        let isDark: Bool
        let fontSizeCentis: Int
        let codeFamily: String?
        let codeSlot: MarkdownSlotStyle
        let codeLineSpacingCentis: Int
        let boldWeight: CodeFontWeight
        let uiScaleCentis: Int
        let fauxBoldCentis: Int
    }

    private var lastStyleKey: StyleKey?
    private var cachedAttributedLines: [NSAttributedString] = []
    private var lastCode: String = ""
    private var lastFullAttributed: NSAttributedString?

    func reset() {
        lastLang = ""
        lastLines.removeAll(keepingCapacity: false)
        lineSpans.removeAll(keepingCapacity: false)
        lineStates.removeAll(keepingCapacity: false)
        lastStyleKey = nil
        cachedAttributedLines.removeAll(keepingCapacity: false)
        lastCode = ""
        lastFullAttributed = nil
    }

    /// Incrementally updates lexical spans for `lines`, returning `(spans, recomputedRange)`.
    @discardableResult
    func updateSpans(lines: [String], normalizedLang: String, spec: LanguageSpec) -> (spans: [[SyntaxSpan]], recomputed: Range<Int>) {
        guard spec.family != .plain, lines.count <= 450 else {
            lastLang = normalizedLang
            lastLines = lines
            lineSpans = Array(repeating: [], count: lines.count)
            lineStates = []
            return (lineSpans, 0..<lines.count)
        }

        if lastLang == normalizedLang,
           !lastLines.isEmpty,
           lineSpans.count == lastLines.count,
           lineStates.count == lastLines.count + 1 {
            let sharedLimit = min(lastLines.count, lines.count)
            var commonPrefix = 0
            while commonPrefix < sharedLimit, lastLines[commonPrefix] == lines[commonPrefix] {
                commonPrefix += 1
            }
            if commonPrefix == lines.count && lastLines.count == lines.count {
                return (lineSpans, lines.count..<lines.count)
            }
            if commonPrefix > 0, commonPrefix < lines.count {
                var nextSpans = Array(lineSpans.prefix(commonPrefix))
                nextSpans.append(contentsOf: Array(repeating: [SyntaxSpan](), count: lines.count - commonPrefix))
                var nextStates = Array(lineStates.prefix(commonPrefix + 1))
                nextStates.append(contentsOf: Array(repeating: Highlighter.State(), count: lines.count - commonPrefix))
                let range = Highlighter.rehighlight(
                    lines,
                    language: spec,
                    from: commonPrefix,
                    count: lines.count - commonPrefix,
                    spans: &nextSpans,
                    states: &nextStates
                )
                lastLines = lines
                lineSpans = nextSpans
                lineStates = nextStates
                return (lineSpans, range)
            }
        }

        let tracked = Highlighter.highlightTracking(lines, language: spec)
        lastLang = normalizedLang
        lastLines = lines
        lineSpans = tracked.spans
        lineStates = tracked.states
        return (lineSpans, 0..<lines.count)
    }

    func attributedCode(
        code: String,
        normalizedLang: String,
        spec: LanguageSpec,
        isDark: Bool,
        fontSize: CGFloat,
        typography: MarkdownTypographyStyle
    ) -> NSAttributedString {
        let styleKey = StyleKey(
            isDark: isDark,
            fontSizeCentis: Int((fontSize * 100).rounded()),
            codeFamily: typography.resolvedFamily(for: .code),
            codeSlot: typography.resolvedSlotStyle(for: .code),
            codeLineSpacingCentis: Int((typography.codeLineSpacing * 100).rounded()),
            boldWeight: typography.boldWeight,
            uiScaleCentis: Int((typography.uiScaleFactor * 100).rounded()),
            fauxBoldCentis: Int((typography.fauxBoldStrength * 100).rounded())
        )
        if code == lastCode, normalizedLang == lastLang, styleKey == lastStyleKey, let cached = lastFullAttributed {
            return cached
        }

        let theme: CanvasTheme = isDark ? .dark : .light
        let nsFont = typography.nsCodeFont(pointSize: fontSize * 0.92)
        let lineSpacing = max(0, typography.codeLineSpacing)
        let halfSpacing = lineSpacing * 0.5
        let baseLineHeight = MarkdownAttributedMeasurer.defaultLineHeight(for: nsFont)
        let needsFauxBold = typography.codeBlockNeedsFauxBold
        let baseTextColor = NSColor(cgColor: theme.text) ?? NSColor.labelColor

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 0
        paragraph.minimumLineHeight = baseLineHeight + lineSpacing

        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .foregroundColor: baseTextColor,
            .paragraphStyle: paragraph,
        ]
        if needsFauxBold {
            baseAttrs[.strokeWidth] = NSNumber(value: Double(typography.fauxBoldStrokeWidthPercent))
            baseAttrs[.strokeColor] = baseTextColor
        }
        if halfSpacing > 0.001 {
            baseAttrs[.baselineOffset] = halfSpacing
        }

        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard spec.family != .plain, lines.count <= 450 else {
            let plain = NSAttributedString(string: code, attributes: baseAttrs)
            lastCode = code
            lastStyleKey = styleKey
            lastFullAttributed = plain
            cachedAttributedLines.removeAll(keepingCapacity: false)
            return plain
        }

        let styleChanged = (styleKey != lastStyleKey)
        let (spans, recomputed) = updateSpans(lines: lines, normalizedLang: normalizedLang, spec: spec)
        let dirtyRange: Range<Int>
        if styleChanged || cachedAttributedLines.count < recomputed.lowerBound {
            cachedAttributedLines = Array(repeating: NSAttributedString(), count: lines.count)
            dirtyRange = 0..<lines.count
        } else {
            if cachedAttributedLines.count > lines.count {
                cachedAttributedLines.removeLast(cachedAttributedLines.count - lines.count)
            } else if cachedAttributedLines.count < lines.count {
                cachedAttributedLines.append(contentsOf: Array(repeating: NSAttributedString(), count: lines.count - cachedAttributedLines.count))
            }
            dirtyRange = recomputed
        }

        for index in dirtyRange {
            let line = lines[index]
            let attrLine = NSMutableAttributedString(string: line, attributes: baseAttrs)
            let utf16Count = (line as NSString).length
            let lineTokenSpans = index < spans.count ? spans[index] : []
            for span in lineTokenSpans {
                let start = max(0, Int(span.start))
                let end = min(utf16Count, start + max(0, Int(span.length)))
                guard start < end else { continue }
                let style = theme.style(for: span.kind, language: spec)
                let color = NSColor(cgColor: style.color) ?? baseTextColor
                let range = NSRange(location: start, length: end - start)
                attrLine.addAttribute(.foregroundColor, value: color, range: range)
                if needsFauxBold {
                    attrLine.addAttribute(.strokeColor, value: color, range: range)
                }
            }
            cachedAttributedLines[index] = attrLine
        }

        let output = NSMutableAttributedString()
        let newlineAttr = NSAttributedString(string: "\n", attributes: baseAttrs)
        for index in cachedAttributedLines.indices {
            if index > 0 {
                output.append(newlineAttr)
            }
            output.append(cachedAttributedLines[index])
        }

        lastCode = code
        lastStyleKey = styleKey
        lastFullAttributed = output
        return output
    }
}

@Observable
@MainActor
private final class MermaidStreamingController {
    private var stabilizer = MermaidStreamingStabilizer(throttleInterval: 0.25)
    private(set) var hasEvaluated = false
    private(set) var cachedDiagram: MermaidDiagram?
    private(set) var cachedStatus: MermaidParseStatus = .incomplete
    private var deferredTask: Task<Void, Never>?
    private var latestCode: String = ""
    private var latestIsOpenFence: Bool = false
    private var latestIsStreaming: Bool = false

    func current(code: String, isOpenFence: Bool, isStreaming: Bool) -> (diagram: MermaidDiagram?, status: MermaidParseStatus) {
        if !isStreaming && !isOpenFence {
            if let cached = cachedDiagram, hasEvaluated, latestCode == code {
                return (cached, .parsed(cached))
            }
            let status = MermaidDiagramParser.inspect(code)
            if case let .parsed(diagram) = status {
                return (diagram, status)
            }
            if let cached = cachedDiagram {
                return (cached, .parsed(cached))
            }
            return (nil, status)
        }
        if hasEvaluated {
            return (cachedDiagram, cachedStatus)
        }
        let trimmed = MermaidDiagramParser.streamingInspectSource(for: code, isOpenFence: isOpenFence)
        let status = trimmed.isEmpty ? .incomplete : MermaidDiagramParser.inspect(trimmed)
        let diagram: MermaidDiagram? = if case let .parsed(parsed) = status { parsed } else { nil }
        return (diagram, status)
    }

    func refresh(code: String, isOpenFence: Bool, isStreaming: Bool) {
        latestCode = code
        latestIsOpenFence = isOpenFence
        latestIsStreaming = isStreaming
        hasEvaluated = true
        let now = ProcessInfo.processInfo.systemUptime
        let result = stabilizer.evaluate(
            code: code,
            isOpenFence: isOpenFence,
            isStreaming: isStreaming,
            now: now
        )
        cachedDiagram = result.diagram
        cachedStatus = result.status

        if let delay = result.deferredRefreshDelay, isOpenFence {
            scheduleDeferredRefresh(after: delay)
        } else {
            cancelDeferred()
        }
    }

    func cancelDeferred() {
        deferredTask?.cancel()
        deferredTask = nil
    }

    private func scheduleDeferredRefresh(after delay: TimeInterval) {
        guard deferredTask == nil else { return }
        let ms = max(16, Int((delay * 1000).rounded()))
        deferredTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self else { return }
            self.deferredTask = nil
            self.refresh(
                code: self.latestCode,
                isOpenFence: self.latestIsOpenFence,
                isStreaming: self.latestIsStreaming
            )
        }
    }
}

enum MarkdownCodeWrapState {
    static func codeKey(normalizedLang: String, code: String) -> String {
        "code-wrap-\(normalizedLang)-\(code.hashValue)-\(code.utf8.count)"
    }

    static func diffKey(code: String) -> String {
        "diff-wrap-\(code.hashValue)-\(code.utf8.count)"
    }

    @MainActor
    static func effectiveWrapped(
        key: String,
        syncedKey: String?,
        localWrapped: Bool,
        isStreaming: Bool,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> Bool {
        if syncedKey == key {
            return localWrapped
        }
        if let stored = rowStateStore?.codeBlockSoftWrapByKey[key] {
            return stored
        }
        if isStreaming && localWrapped {
            return true
        }
        return syncedKey == nil ? localWrapped : false
    }

    @MainActor
    static func syncOnAppear(
        key: String,
        softWrap: inout Bool,
        syncedKey: inout String?,
        rowStateStore: AlmaTimelineRowStateStore?
    ) {
        let stored = rowStateStore?.codeBlockSoftWrapByKey[key] ?? false
        if softWrap != stored {
            softWrap = stored
        }
        syncedKey = key
    }

    @MainActor
    static func migrateOnCodeChange(
        oldCode: String,
        newCode: String,
        oldKey: String,
        newKey: String,
        isStreaming: Bool,
        softWrap: inout Bool,
        syncedKey: inout String?,
        rowStateStore: AlmaTimelineRowStateStore?
    ) {
        let wasWrapped = softWrap || (rowStateStore?.codeBlockSoftWrapByKey[oldKey] == true)
        let isStreamingGrowth = wasWrapped && (isStreaming || (!oldCode.isEmpty && newCode.hasPrefix(oldCode)))
        if isStreamingGrowth {
            softWrap = true
            syncedKey = newKey
            if let rowStateStore {
                if oldKey != newKey {
                    rowStateStore.codeBlockSoftWrapByKey.removeValue(forKey: oldKey)
                }
                rowStateStore.codeBlockSoftWrapByKey[newKey] = true
            }
            return
        }
        let stored = rowStateStore?.codeBlockSoftWrapByKey[newKey] ?? false
        if softWrap != stored {
            softWrap = stored
        }
        syncedKey = newKey
    }

    @MainActor
    static func toggle(
        key: String,
        currentlyWrapped: Bool,
        softWrap: inout Bool,
        syncedKey: inout String?,
        rowStateStore: AlmaTimelineRowStateStore?
    ) {
        let nextValue = !currentlyWrapped
        softWrap = nextValue
        syncedKey = key
        if let rowStateStore {
            if nextValue {
                rowStateStore.codeBlockSoftWrapByKey[key] = true
            } else {
                rowStateStore.codeBlockSoftWrapByKey.removeValue(forKey: key)
            }
        }
    }
}

private struct MarkdownCodeWrapToggleButton: View {
    let isWrapped: Bool
    var iconOnly: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: iconOnly ? 0 : 3.5) {
                Image(systemName: "arrow.turn.down.left")
                    .font(.ui(size: 9.5, weight: .semibold))
                if !iconOnly {
                    Text(L("Wrap", "换行"))
                        .font(.ui(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isWrapped ? Color.difAccent : Color.difText2)
            .padding(.horizontal, iconOnly ? 6 : 7)
            .padding(.vertical, iconOnly ? 3 : 2.5)
            .almaGlassChip(tint: isWrapped ? .difAccent : nil)
        }
        .buttonStyle(.plain)
        .help(isWrapped
              ? L("Disable soft wrap (horizontal scroll)", "关闭自动换行（横向滚动）")
              : L("Enable soft wrap for long lines", "开启长行自动换行"))
        .accessibilityLabel(isWrapped ? L("Disable soft wrap", "关闭自动换行") : L("Enable soft wrap", "开启自动换行"))
    }
}

private struct MarkdownCodeBlockView: View {
    let lang: String?
    let code: String
    let fontSize: CGFloat
    var isStreaming: Bool = false
    var isOpenFence: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @Environment(\.almaLiquidGlassEnabled) private var liquidGlassEnabled
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaTimelineViewportHeight) private var envTimelineViewportHeight
    @Environment(\.almaMarkdownTypography) private var envTypography
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @State private var copied = false
    @State private var copiedKind: String? = nil
    @State private var showMermaidSource = false
    @State private var syncedMermaidStateKey: String? = nil
    @State private var softWrap = false
    @State private var syncedWrapStateKey: String? = nil
    @State private var showMermaidFullscreen = false
    @State private var mermaidViewportWidth: CGFloat = 0
    @State private var incrementalHighlighter = MarkdownIncrementalCodeHighlighter()
    @State private var mermaidController = MermaidStreamingController()

    private var normalizedLang: String {
        lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private var isMermaid: Bool {
        normalizedLang == "mermaid"
    }

    private var mermaidStateKey: String {
        "mermaid-\(code.hashValue)-\(code.utf8.count)"
    }

    private var codeWrapStateKey: String {
        MarkdownCodeWrapState.codeKey(normalizedLang: normalizedLang, code: code)
    }

    private var supportsBrowserPreview: Bool {
        ["mermaid", "html", "htm", "svg"].contains(normalizedLang)
    }

    var body: some View {
        let measuredWidth: CGFloat? = mermaidViewportWidth > 1 ? mermaidViewportWidth : nil
        let effectiveAvailableWidth: CGFloat? = switch (measuredWidth, envMaxWidth) {
        case let (m?, e?) where e > 1: min(m, e)
        case let (m?, _): m
        case let (nil, e?) where e > 1: e
        default: nil
        }

        let activeTypography = envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let mermaidStyle = activeTypography.mermaidTextStyle
        let (rawMermaid, mermaidStatus): (MermaidDiagram?, MermaidParseStatus?) = {
            guard isMermaid else { return (nil, nil) }
            let resolved = mermaidController.current(
                code: code,
                isOpenFence: isOpenFence,
                isStreaming: isStreaming
            )
            return (resolved.diagram, resolved.status)
        }()
        let effectiveMermaid: MermaidDiagram? = rawMermaid.map {
            MermaidDiagramView.responsiveDiagram(
                for: $0,
                availableWidth: isSnapshotRender ? nil : effectiveAvailableWidth,
                textStyle: mermaidStyle,
                allowOrientationFlip: !isOpenFence
            )
        }
        let parsedMermaid = effectiveMermaid
        let effectiveShowMermaidSource: Bool = {
            guard isMermaid else { return false }
            let key = mermaidStateKey
            if syncedMermaidStateKey == key {
                return showMermaidSource
            }
            if let stored = rowStateStore?.mermaidShowSourceByKey[key] {
                return stored
            }
            return syncedMermaidStateKey == nil ? showMermaidSource : false
        }()
        let effectiveSoftWrap = MarkdownCodeWrapState.effectiveWrapped(
            key: codeWrapStateKey,
            syncedKey: syncedWrapStateKey,
            localWrapped: softWrap,
            isStreaming: isStreaming,
            rowStateStore: rowStateStore
        )
        let mermaidNaturalSize: CGSize? = if let effectiveMermaid, !effectiveShowMermaidSource {
            MermaidDiagramView.preferredContentSize(
                for: effectiveMermaid,
                zoomScale: 1.0,
                textStyle: mermaidStyle,
                availableWidth: effectiveAvailableWidth
            )
        } else {
            nil
        }
        let maxInlineHeight = MermaidDiagramView.resolvedInlineMaxHeight(viewportHeight: envTimelineViewportHeight)
        let outerWidth = effectiveAvailableWidth ?? mermaidViewportWidth
        let innerViewport = max(0, outerWidth - 20)
        let inlineFitLayout: MermaidDiagramView.InlineFitLayout? = {
            guard let effectiveMermaid, let mermaidNaturalSize, !isSnapshotRender else {
                return nil
            }
            return MermaidDiagramView.resolvedInlineFitLayout(
                for: effectiveMermaid,
                naturalSize: mermaidNaturalSize,
                maxInlineHeight: maxInlineHeight,
                innerViewportWidth: innerViewport,
                outerPadding: 10,
                textStyle: mermaidStyle,
                availableWidth: effectiveAvailableWidth
            )
        }()
        let inlineZoomScale = inlineFitLayout?.zoomScale ?? 1.0
        let snapshotCardWidth: CGFloat? = if isSnapshotRender, let mermaidNaturalSize {
            {
                let desired = max(320, ceil(mermaidNaturalSize.width) + 24)
                if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                    return min(desired, effectiveAvailableWidth)
                }
                return desired
            }()
        } else {
            nil
        }

        let panelRole: AlmaGlassPanelRole = parsedMermaid != nil ? .mermaid : .codeBlock
        let roleAppearance = panelRole.appearance(isDark: colorScheme == .dark)

        let card = VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: parsedMermaid != nil ? 4 : 8) {
                if let parsedMermaid {
                    HStack(spacing: 4) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                        Text("mermaid · \(parsedMermaid.kindBadge)")
                            .font(.code(10.5, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(normalizedLang.isEmpty ? "text" : normalizedLang)
                        .font(.code(10.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                }

                Spacer(minLength: parsedMermaid != nil ? 4 : 8)

                if !isSnapshotRender {
                    if parsedMermaid != nil {
                        Button {
                            let nextValue = !effectiveShowMermaidSource
                            let key = mermaidStateKey
                            withAnimation(.snappy(duration: 0.16)) {
                                showMermaidSource = nextValue
                                syncedMermaidStateKey = key
                                if let rowStateStore {
                                    if nextValue {
                                        rowStateStore.mermaidShowSourceByKey[key] = true
                                    } else {
                                        rowStateStore.mermaidShowSourceByKey.removeValue(forKey: key)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: effectiveShowMermaidSource ? "chart.bar.doc.horizontal" : "chevron.left.forwardslash.chevron.right")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                Text(effectiveShowMermaidSource ? L("Diagram", "图表") : L("Source", "源码"))
                                    .font(.ui(size: 10, weight: .medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .almaGlassChip()
                        }
                        .buttonStyle(.plain)
                        .help(effectiveShowMermaidSource ? L("Show rendered diagram", "显示渲染图表") : L("Show Mermaid source", "显示 Mermaid 源码"))

                        Button {
                            showMermaidFullscreen = true
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.ui(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .almaGlassChip()
                        }
                        .buttonStyle(.plain)
                        .help(L("Fullscreen zoomable diagram preview", "全屏缩放预览"))
                        .accessibilityLabel(L("Zoom", "放大"))
                    }

                    if parsedMermaid == nil || effectiveShowMermaidSource {
                        MarkdownCodeWrapToggleButton(
                            isWrapped: effectiveSoftWrap,
                            iconOnly: parsedMermaid != nil
                        ) {
                            withAnimation(.snappy(duration: 0.16)) {
                                MarkdownCodeWrapState.toggle(
                                    key: codeWrapStateKey,
                                    currentlyWrapped: effectiveSoftWrap,
                                    softWrap: &softWrap,
                                    syncedKey: &syncedWrapStateKey,
                                    rowStateStore: rowStateStore
                                )
                            }
                        }
                    }

                    if supportsBrowserPreview {
                        Button {
                            openInBrowser()
                        } label: {
                            if parsedMermaid != nil {
                                Image(systemName: "safari")
                                    .font(.ui(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .almaGlassChip(tint: .difAccent)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "safari")
                                        .font(.ui(size: 10, weight: .semibold))
                                    Text(L("Open in Browser", "在浏览器打开"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .almaGlassChip(tint: .difAccent)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(L("Render in default browser", "在默认浏览器中预览"))
                        .accessibilityLabel(L("Open in Browser", "在浏览器打开"))
                    }

                    if let parsedMermaid {
                        Menu {
                            Button {
                                copyToPasteboard(code, kind: "text")
                            } label: {
                                Label(L("Copy Original (Mermaid)", "复制原内容 (Mermaid 代码)"), systemImage: "doc.on.text")
                            }

                            Button {
                                if AgentSnapshotClipboard.copyMermaidDiagramAsImage(parsedMermaid, colorScheme: colorScheme) {
                                    flashCopied(kind: "image")
                                }
                            } label: {
                                Label(L("Copy as Image", "复制为图片"), systemImage: "photo")
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .almaGlassChip(tint: copied ? .difAdded : nil)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .difHelp(copiedKind == "image" ? L("Copied Diagram Image", "已复制图表图片") : (copied ? L("Copied", "已复制") : L("Copy Original or Image", "复制原内容或复制为图片")))
                    } else {
                        Button {
                            copyToPasteboard(code, kind: "text")
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.ui(size: 10, weight: .semibold))
                                Text(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .almaGlassChip(tint: copied ? .difAdded : nil)
                        }
                        .buttonStyle(.plain)
                        .help(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                        .accessibilityLabel(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                    }
                }
            }
            .padding(.horizontal, parsedMermaid != nil ? 9 : 10)
            .padding(.vertical, 6)
            .background(roleAppearance.headerFill)

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

            if let parsedMermaid, !effectiveShowMermaidSource {
                if isSnapshotRender {
                    let size = mermaidNaturalSize ?? MermaidDiagramView.preferredContentSize(
                        for: parsedMermaid,
                        zoomScale: 1.0,
                        textStyle: mermaidStyle,
                        availableWidth: effectiveAvailableWidth
                    )
                    MermaidDiagramView(diagram: parsedMermaid, textStyle: mermaidStyle, availableWidth: effectiveAvailableWidth)
                        .frame(width: max(260, ceil(size.width)), height: max(80, ceil(size.height)))
                        .padding(10)
                        .background(roleAppearance.innerBodyTint)
                } else {
                    let needsMermaidHScroll = inlineFitLayout?.needsHorizontalScroll ?? false
                    let needsMermaidVScroll = inlineFitLayout?.needsVerticalScroll ?? false
                    let diagramContent = MermaidDiagramView(
                        diagram: parsedMermaid,
                        zoomScale: inlineZoomScale,
                        textStyle: mermaidStyle,
                        availableWidth: effectiveAvailableWidth
                    )
                    .environment(\.almaMermaidDiagramSource, code)
                    .frame(minWidth: innerViewport, alignment: .center)
                    .padding(10)

                    Group {
                        if needsMermaidHScroll && needsMermaidVScroll {
                            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                                diagramContent
                            }
                            .frame(maxHeight: maxInlineHeight)
                        } else if needsMermaidVScroll {
                            ScrollView(.vertical, showsIndicators: true) {
                                diagramContent
                            }
                            .frame(maxHeight: maxInlineHeight)
                        } else if needsMermaidHScroll {
                            ScrollView(.horizontal, showsIndicators: true) {
                                diagramContent
                            }
                        } else {
                            diagramContent
                        }
                    }
                    .frame(maxWidth: effectiveAvailableWidth ?? .infinity)
                    .background(roleAppearance.innerBodyTint)
                }
            } else {
                if isMermaid, mermaidStatus == .incomplete {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(L("Waiting for complete diagram…", "等待完整图表…"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText3)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 7)
                }

                if isSnapshotRender {
                    let codeFont = activeTypography.swiftUICodeFont(pointSize: fontSize * 0.92)
                    let needsFauxBold = activeTypography.codeBlockNeedsFauxBold
                    let fauxBoldShadow = needsFauxBold ? Color.difText.opacity(0.65) : .clear
                    let fauxBoldOffset = needsFauxBold ? activeTypography.fauxBoldShadowOffset : 0
                    Text(highlightedAttributedCode)
                        .font(codeFont)
                        .shadow(color: fauxBoldShadow, radius: 0, x: fauxBoldOffset, y: 0)
                        .lineSpacing(activeTypography.codeLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    let (nsCode, cacheKey) = highlightedNSAttributedCode(using: activeTypography)
                    let outerCodeWidth = effectiveAvailableWidth ?? mermaidViewportWidth
                    let needsCodeHScroll = Self.estimatedCodeNeedsHorizontalScroll(
                        code: code,
                        fontSize: fontSize * 0.92 * activeTypography.uiScaleFactor,
                        availableWidth: outerCodeWidth
                    )
                    let codeTextView = AlmaSelectablePrestyledText(
                        attributedString: nsCode,
                        contentKey: cacheKey,
                        selectionCoordinator: selectionCoordinator,
                        horizontalPadding: 10,
                        verticalPadding: 10,
                        minWidth: effectiveAvailableWidth ?? 0,
                        allowSizeCache: !isStreaming,
                        softWrapWidth: (effectiveSoftWrap && outerCodeWidth > 1) ? outerCodeWidth : nil
                    )
                    if effectiveSoftWrap && outerCodeWidth > 1 {
                        codeTextView
                            .frame(maxWidth: outerCodeWidth, alignment: .leading)
                    } else {
                        ScrollView(.horizontal, showsIndicators: needsCodeHScroll) {
                            codeTextView
                        }
                        .scrollDisabled(!needsCodeHScroll)
                        .frame(maxWidth: effectiveAvailableWidth ?? .infinity, alignment: .leading)
                    }
                }
            }
        }
        .almaGlassPanel(panelRole, cornerRadius: 10)
        .environment(\.almaUseFlatSurface, panelRole == .mermaid ? false : useFlatSurface)

        VStack(alignment: .leading, spacing: 0) {
            if !isSnapshotRender && (envMaxWidth ?? 0) <= 1 {
                Color.clear
                    .frame(height: 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                        if abs(mermaidViewportWidth - newWidth) > 0.5 {
                            mermaidViewportWidth = newWidth
                        }
                    }
            }

            if let snapshotCardWidth {
                if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                    card
                        .frame(maxWidth: snapshotCardWidth)
                        .frame(maxWidth: effectiveAvailableWidth, alignment: .center)
                } else {
                    card
                        .frame(maxWidth: snapshotCardWidth)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            } else if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                card
                    .frame(maxWidth: effectiveAvailableWidth, alignment: .leading)
            } else {
                card
            }
        }
        .frame(maxWidth: envMaxWidth ?? .infinity, alignment: .leading)
        .onAppear {
            MarkdownCodeWrapState.syncOnAppear(
                key: codeWrapStateKey,
                softWrap: &softWrap,
                syncedKey: &syncedWrapStateKey,
                rowStateStore: rowStateStore
            )
            if isMermaid {
                let key = mermaidStateKey
                let stored = rowStateStore?.mermaidShowSourceByKey[key] ?? false
                if showMermaidSource != stored {
                    showMermaidSource = stored
                }
                syncedMermaidStateKey = key
                mermaidController.refresh(code: code, isOpenFence: isOpenFence, isStreaming: isStreaming)
            }
        }
        .onChange(of: code) { oldCode, newCode in
            MarkdownCodeWrapState.migrateOnCodeChange(
                oldCode: oldCode,
                newCode: newCode,
                oldKey: MarkdownCodeWrapState.codeKey(normalizedLang: normalizedLang, code: oldCode),
                newKey: MarkdownCodeWrapState.codeKey(normalizedLang: normalizedLang, code: newCode),
                isStreaming: isStreaming,
                softWrap: &softWrap,
                syncedKey: &syncedWrapStateKey,
                rowStateStore: rowStateStore
            )
            if isMermaid {
                let key = "mermaid-\(newCode.hashValue)-\(newCode.utf8.count)"
                let stored = rowStateStore?.mermaidShowSourceByKey[key] ?? false
                if showMermaidSource != stored {
                    showMermaidSource = stored
                }
                syncedMermaidStateKey = key
                mermaidController.refresh(code: newCode, isOpenFence: isOpenFence, isStreaming: isStreaming)
            }
        }
        .onChange(of: isOpenFence) { _, newOpen in
            if isMermaid {
                mermaidController.refresh(code: code, isOpenFence: newOpen, isStreaming: isStreaming)
            }
        }
        .onChange(of: isStreaming) { _, newStreaming in
            if isMermaid {
                mermaidController.refresh(code: code, isOpenFence: isOpenFence, isStreaming: newStreaming)
            }
        }
        .onDisappear {
            mermaidController.cancelDeferred()
        }
        .sheet(isPresented: $showMermaidFullscreen) {
            if let rawMermaid {
                MermaidFullscreenPreviewSheet(
                    diagram: rawMermaid,
                    sourceCode: code,
                    textStyle: mermaidStyle,
                    onCopy: { copyToPasteboard(code) },
                    onOpenInBrowser: { openInBrowser() }
                )
                .environment(\.almaMarkdownSelectionCoordinator, nil)
                .environment(\.almaUseFlatSurface, false)
                .environment(\.almaLiquidGlassEnabled, liquidGlassEnabled)
            }
        }
    }

    /// Microsecond pure-string horizontal overflow estimate replacing synchronous `NSAttributedString.size()`
    /// so scrolling past dozens of historical code blocks never stalls the main thread with CoreText layout.
    nonisolated static func estimatedCodeNeedsHorizontalScroll(
        code: String,
        fontSize: CGFloat,
        availableWidth: CGFloat
    ) -> Bool {
        guard availableWidth > 1 else { return true }
        let usableWidth = max(1, availableWidth - 20)
        let asciiWidth = max(4.0, fontSize * 0.64)
        let wideWidth = max(8.0, fontSize * 1.12)
        var lineWidth: CGFloat = 0
        for scalar in code.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D {
                lineWidth = 0
                continue
            }
            if v == 0x09 {
                lineWidth += asciiWidth * 4
            } else if v < 0x80 {
                lineWidth += asciiWidth
            } else {
                lineWidth += wideWidth
            }
            if lineWidth > usableWidth {
                return true
            }
        }
        return false
    }

    private var highlightedAttributedCode: AttributedString {
        AlmaCodeSyntaxHighlighter.attributedCode(code: code, lang: lang, isDark: colorScheme == .dark)
    }

    private func highlightedNSAttributedCode(using activeTypography: MarkdownTypographyStyle) -> (NSAttributedString, MarkdownCodeNSAttributedCache.Key) {
        let isDark = colorScheme == .dark
        if isStreaming {
            let cacheKey = MarkdownCodeNSAttributedCache.makeKey(
                kind: 0,
                code: code,
                lang: normalizedLang,
                isDark: isDark,
                fontSize: fontSize,
                typography: activeTypography
            )
            let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: lang)
            let incremental = incrementalHighlighter.attributedCode(
                code: code,
                normalizedLang: normalizedLang,
                spec: spec,
                isDark: isDark,
                fontSize: fontSize,
                typography: activeTypography
            )
            return (incremental, cacheKey)
        }
        incrementalHighlighter.reset()
        return MarkdownCodeNSAttributedCache.buildCodeAttributedString(
            code: code,
            lang: lang,
            normalizedLang: normalizedLang,
            isDark: isDark,
            fontSize: fontSize,
            typography: activeTypography
        )
    }

    private func copyToPasteboard(_ value: String, kind: String = "text") {
        AgentSnapshotClipboard.copyText(value)
        flashCopied(kind: kind)
    }

    private func flashCopied(kind: String) {
        copied = true
        copiedKind = kind
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedKind == kind {
                copied = false
                copiedKind = nil
            }
        }
    }

    private func openInBrowser() {
        let htmlContent: String
        switch normalizedLang {
        case "html", "htm":
            htmlContent = code
        case "svg":
            htmlContent = """
            <!DOCTYPE html>
            <html><head><meta charset="utf-8"><title>DiffCode SVG Preview</title>
            <style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#111318;color:#e5e7eb;padding:24px;}svg{max-width:100%;height:auto;background:#fff;border-radius:8px;padding:12px;}</style>
            </head><body>\(code)</body></html>
            """
        default: // mermaid
            let escaped = code
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            htmlContent = """
            <!DOCTYPE html>
            <html><head><meta charset="utf-8"><title>DiffCode Mermaid Preview</title>
            <style>body{margin:0;padding:24px;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#0f1117;color:#e6edf3;} .card{max-width:1200px;margin:0 auto;background:#161b22;border:1px solid #30363d;border-radius:12px;padding:24px;overflow:auto;}</style>
            </head><body><div class="card"><pre class="mermaid">\(escaped)</pre></div>
            <script type="module">
            import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';
            mermaid.initialize({ startOnLoad: true, theme: 'dark' });
            </script></body></html>
            """
        }

        let fm = FileManager.default
        let previewDir = fm.temporaryDirectory.appendingPathComponent("diffcode-previews", isDirectory: true)
        do {
            try fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
            let safeTag = normalizedLang.isEmpty ? "mermaid" : normalizedLang.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            let digest = Self.stableFNV1aHex(htmlContent)
            let fileURL = previewDir.appendingPathComponent("preview-\(safeTag.isEmpty ? "code" : safeTag)-\(digest).html")
            if !fm.fileExists(atPath: fileURL.path) {
                try htmlContent.write(to: fileURL, atomically: true, encoding: .utf8)
            } else {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            }
            Self.pruneOldPreviewFiles(in: previewDir, keeping: fileURL.lastPathComponent)
            NSWorkspace.shared.open(fileURL)
        } catch {
            // Silently ignore write failures in preview helper
        }
    }

    private static func stableFNV1aHex(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16, uppercase: false)
    }

    private static func pruneOldPreviewFiles(in directory: URL, keeping currentFileName: String) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let now = Date()
        let cutoff = now.addingTimeInterval(-24 * 3600)
        var dated: [(url: URL, date: Date)] = []
        for url in urls where url.pathExtension == "html" && url.lastPathComponent != currentFileName {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            } else {
                dated.append((url, mtime))
            }
        }
        let maxRetainedOthers = 15
        if dated.count > maxRetainedOthers {
            dated.sort { $0.date > $1.date }
            for stale in dated.dropFirst(maxRetainedOthers) {
                try? fm.removeItem(at: stale.url)
            }
        }
    }
}

private struct MarkdownDiffBlockView: View {
    let code: String
    let fontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownTypography) private var envTypography
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @State private var copied = false
    @State private var softWrap = false
    @State private var syncedWrapStateKey: String? = nil
    @State private var diffViewportWidth: CGFloat = 0

    private var diffWrapStateKey: String {
        MarkdownCodeWrapState.diffKey(code: code)
    }

    private var activeTypography: MarkdownTypographyStyle {
        envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
    }

    private var activeCodeFont: Font {
        activeTypography.swiftUICodeFont(pointSize: fontSize * 0.91)
    }

    private var diffLineVerticalPadding: CGFloat {
        max(0.5, activeTypography.codeLineSpacing * 0.5 + 0.5)
    }

    var body: some View {
        let lines = MarkdownDocumentParser.classifyDiffLines(code)
        let addedCount = lines.filter { $0.kind == .added }.count
        let removedCount = lines.filter { $0.kind == .removed }.count
        let measuredWidth: CGFloat? = diffViewportWidth > 1 ? diffViewportWidth : nil
        let effectiveAvailableWidth: CGFloat? = switch (measuredWidth, envMaxWidth) {
        case let (m?, e?) where e > 1: min(m, e)
        case let (m?, _): m
        case let (nil, e?) where e > 1: e
        default: nil
        }
        let outerDiffWidth = effectiveAvailableWidth ?? diffViewportWidth
        let effectiveSoftWrap = MarkdownCodeWrapState.effectiveWrapped(
            key: diffWrapStateKey,
            syncedKey: syncedWrapStateKey,
            localWrapped: softWrap,
            isStreaming: false,
            rowStateStore: rowStateStore
        )

        let card = VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("diff")
                    .font(.code(10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                if addedCount > 0 {
                    Text("+\(addedCount)")
                        .font(.code(10.5, weight: .semibold))
                        .foregroundStyle(Color.difAdded)
                }
                if removedCount > 0 {
                    Text("-\(removedCount)")
                        .font(.code(10.5, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                }
                Spacer(minLength: 8)
                if !isSnapshotRender {
                    MarkdownCodeWrapToggleButton(isWrapped: effectiveSoftWrap) {
                        withAnimation(.snappy(duration: 0.16)) {
                            MarkdownCodeWrapState.toggle(
                                key: diffWrapStateKey,
                                currentlyWrapped: effectiveSoftWrap,
                                softWrap: &softWrap,
                                syncedKey: &syncedWrapStateKey,
                                rowStateStore: rowStateStore
                            )
                        }
                    }

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.ui(size: 10, weight: .semibold))
                            Text(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                                .font(.ui(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .almaGlassChip(tint: copied ? .difAdded : nil)
                    }
                    .buttonStyle(.plain)
                    .difHelp(copied ? L("Copied diff text", "已复制 Diff 文本") : L("Copy raw diff block", "复制该 Diff 块内容"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AlmaGlassPanelRole.diffBlock.appearance(isDark: colorScheme == .dark).headerFill)

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

            if isSnapshotRender {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        let lineColor = foreground(for: line.kind)
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(activeCodeFont)
                            .foregroundStyle(lineColor)
                            .shadow(
                                color: activeTypography.codeBlockNeedsFauxBold ? lineColor.opacity(0.85) : .clear,
                                radius: 0,
                                x: activeTypography.codeBlockNeedsFauxBold ? activeTypography.fauxBoldShadowOffset : 0,
                                y: 0
                            )
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, diffLineVerticalPadding)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                    }
                }
                .padding(.vertical, 4)
            } else {
                let (nsDiff, cacheKey) = diffNSAttributedString(lines: lines)
                let diffTextView = AlmaSelectablePrestyledText(
                    attributedString: nsDiff,
                    contentKey: cacheKey,
                    selectionCoordinator: selectionCoordinator,
                    horizontalPadding: 10,
                    verticalPadding: 4,
                    minWidth: envMaxWidth.flatMap { $0 > 1 ? $0 : nil } ?? 0,
                    lineBackgrounds: lines.map { nsBackground(for: $0.kind) },
                    softWrapWidth: (effectiveSoftWrap && outerDiffWidth > 1) ? outerDiffWidth : nil
                )
                if effectiveSoftWrap && outerDiffWidth > 1 {
                    diffTextView
                        .frame(maxWidth: outerDiffWidth, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        diffTextView
                    }
                }
            }
        }
        .almaGlassPanel(.diffBlock, cornerRadius: 10)

        VStack(alignment: .leading, spacing: 0) {
            if !isSnapshotRender && (envMaxWidth ?? 0) <= 1 {
                Color.clear
                    .frame(height: 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                        if abs(diffViewportWidth - newWidth) > 0.5 {
                            diffViewportWidth = newWidth
                        }
                    }
            }

            if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                card
                    .frame(maxWidth: effectiveAvailableWidth, alignment: .leading)
            } else {
                card
            }
        }
        .frame(maxWidth: envMaxWidth ?? .infinity, alignment: .leading)
        .onAppear {
            MarkdownCodeWrapState.syncOnAppear(
                key: diffWrapStateKey,
                softWrap: &softWrap,
                syncedKey: &syncedWrapStateKey,
                rowStateStore: rowStateStore
            )
        }
        .onChange(of: code) { oldCode, newCode in
            MarkdownCodeWrapState.migrateOnCodeChange(
                oldCode: oldCode,
                newCode: newCode,
                oldKey: MarkdownCodeWrapState.diffKey(code: oldCode),
                newKey: MarkdownCodeWrapState.diffKey(code: newCode),
                isStreaming: false,
                softWrap: &softWrap,
                syncedKey: &syncedWrapStateKey,
                rowStateStore: rowStateStore
            )
        }
    }

    private func diffNSAttributedString(lines: [MarkdownDiffLine]) -> (NSAttributedString, MarkdownCodeNSAttributedCache.Key) {
        MarkdownCodeNSAttributedCache.buildDiffAttributedString(
            code: code,
            lines: lines,
            isDark: colorScheme == .dark,
            fontSize: fontSize,
            typography: activeTypography
        )
    }

    private func nsBackground(for kind: MarkdownDiffLineKind) -> NSColor? {
        switch kind {
        case .added: return NSColor(Color.difAdded).withAlphaComponent(0.13)
        case .removed: return NSColor(Color.difRemoved).withAlphaComponent(0.13)
        case .hunkHeader: return NSColor(Color.difAccent).withAlphaComponent(0.10)
        case .fileHeader: return NSColor(Color.difChip).withAlphaComponent(0.45)
        case .context: return nil
        }
    }

    private func foreground(for kind: MarkdownDiffLineKind) -> Color {
        switch kind {
        case .added: return .difAdded
        case .removed: return .difRemoved
        case .hunkHeader: return .difAccent
        case .fileHeader: return .difText2
        case .context: return .difText
        }
    }

    private func background(for kind: MarkdownDiffLineKind) -> Color {
        switch kind {
        case .added: return Color.difAdded.opacity(0.13)
        case .removed: return Color.difRemoved.opacity(0.13)
        case .hunkHeader: return Color.difAccent.opacity(0.10)
        case .fileHeader: return Color.difChip.opacity(0.45)
        case .context: return .clear
        }
    }
}

/// Renders inline GFM spans with rich HTML text styles, multi-font mixing, and clickable `diffcode://` and standard links.
struct AlmaInlineMarkdownText: View {
    let text: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat = 12.5
    var weight: Font.Weight = .regular
    var color: Color = .difText
    var textAlignment: TextAlignment = .leading
    var isHeading: Bool = false
    var role: MarkdownTextRole? = nil
    var typography: MarkdownTypographyStyle? = nil
    var needsFirstTextBaseline: Bool = false
    var isStreaming: Bool = false

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaUseLightweightText) private var useLightweightText
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @Environment(\.almaMarkdownTypography) private var envTypography
    @State private var asyncResolvedLink: (key: String, text: String)? = nil

    var body: some View {
        let resolvedTypography = typography ?? envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let resolvedRole = role ?? (isHeading ? .heading(level: 1) : .body)
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        let linkLookupKey = repoRootPath.map { "\($0)\0\(normalized)" } ?? ""
        let linkResult: (text: String, needsAsyncResolve: Bool) = {
            if isSnapshotRender {
                return (MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath), false)
            }
            if let asyncResolvedLink, asyncResolvedLink.key == linkLookupKey {
                return (asyncResolvedLink.text, false)
            }
            return MarkdownDocumentParser.rewriteRepoPathLinksNonBlocking(in: normalized, repoRootPath: repoRootPath)
        }()
        let linkedRaw = linkResult.text
        let linked = isStreaming ? MarkdownInlineRichParser.healStreamingInline(linkedRaw) : linkedRaw
        let fallbackText = isStreaming ? MarkdownInlineRichParser.healStreamingInline(text) : text
        let asyncTaskKey = linkResult.needsAsyncResolve ? linkLookupKey : ""
        let horizontalAlignment: Alignment = switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        Group {
            if !isSnapshotRender && !useLightweightText {
                let selectable = AlmaSelectableMarkdownText(
                    linkedMarkdown: linked,
                    rawFallbackText: fallbackText,
                    fontSize: fontSize,
                    weight: weight,
                    color: color,
                    textAlignment: textAlignment,
                    isHeading: isHeading,
                    role: resolvedRole,
                    typography: resolvedTypography,
                    selectionCoordinator: selectionCoordinator,
                    onOpenURL: { url in openURL(url) }
                )
                if needsFirstTextBaseline {
                    let maxWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                    let baseline = MarkdownAttributedMeasurer.firstBaseline(
                        linkedMarkdown: linked,
                        rawFallbackText: fallbackText,
                        fontSize: fontSize,
                        weight: weight,
                        color: color,
                        colorScheme: colorScheme,
                        maxWidth: maxWidth,
                        textAlignment: textAlignment,
                        isHeading: isHeading,
                        role: resolvedRole,
                        typography: resolvedTypography
                    )
                    selectable.alignmentGuide(.firstTextBaseline) { _ in baseline }
                } else {
                    selectable
                }
            } else {
                let attr = cachedSwiftUIAttributedString(from: linked, role: resolvedRole, typography: resolvedTypography)
                Text(attr)
                    .foregroundStyle(color)
                    .tint(Color.difAccent)
                    .lineSpacing(resolvedTypography.lineSpacing)
                    .multilineTextAlignment(textAlignment)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: horizontalAlignment)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: asyncTaskKey) {
            guard !asyncTaskKey.isEmpty, let root = repoRootPath else { return }
            let source = normalized
            let resolved = await Task.detached(priority: .utility) {
                MarkdownDocumentParser.rewriteRepoPathLinksCached(in: source, repoRootPath: root)
            }.value
            guard !Task.isCancelled else { return }
            if resolved != linked {
                asyncResolvedLink = (asyncTaskKey, resolved)
            }
        }
    }

    private func cachedSwiftUIAttributedString(
        from linked: String,
        role: MarkdownTextRole,
        typography: MarkdownTypographyStyle
    ) -> AttributedString {
        let alignmentRaw: Int = switch textAlignment {
        case .leading: 0
        case .center: 1
        case .trailing: 2
        }
        let sig = AlmaSelectableMarkdownText.Coordinator.RenderSignature(
            linkedMarkdown: linked,
            rawFallbackText: text,
            fontSize: fontSize,
            weight: CodeFontWeight.from(weight),
            color: color,
            colorScheme: colorScheme,
            alignmentRaw: alignmentRaw,
            isHeading: isHeading,
            role: role,
            typographyKey: typography.inlineSignatureKey(for: role, isHeading: isHeading)
        )
        if let hit = MarkdownSwiftUIAttributedCache.shared.get(sig) {
            return hit
        }
        let built = buildSwiftUIAttributedString(from: linked, role: role, typography: typography)
        MarkdownSwiftUIAttributedCache.shared.set(built, for: sig)
        return built
    }

    private func buildSwiftUIAttributedString(
        from linked: String,
        role: MarkdownTextRole,
        typography: MarkdownTypographyStyle
    ) -> AttributedString {
        let runs = MarkdownInlineRichParser.parse(linked)
        guard !runs.isEmpty else {
            var fallback = AttributedString(text)
            let presentation = typography.resolveRunPresentation(
                pointSize: fontSize,
                requestedWeight: weight,
                style: MarkdownInlineSpanStyle(),
                role: role,
                isHeading: isHeading
            )
            fallback[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = Font(presentation.font)
            fallback[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = typography.resolvedSwiftUIColor(
                for: MarkdownInlineSpanStyle(),
                blockRole: role,
                isHeading: isHeading,
                baseColor: color,
                colorScheme: colorScheme
            )
            if presentation.needsFauxBold {
                fallback[AttributeScopes.AppKitAttributes.StrokeWidthAttribute.self] = Double(typography.fauxBoldStrokeWidthPercent)
            }
            return fallback
        }

        var output = AttributedString()
        for run in runs {
            var segment = AttributedString(run.text)
            let presentation = typography.resolveRunPresentation(
                pointSize: fontSize,
                requestedWeight: weight,
                style: run.style,
                role: role,
                isHeading: isHeading
            )
            segment[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = Font(presentation.font)
            if let link = run.style.link {
                segment[AttributeScopes.FoundationAttributes.LinkAttribute.self] = link
                segment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(Palette.accent)
            } else {
                segment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = typography.resolvedSwiftUIColor(
                    for: run.style,
                    blockRole: role,
                    isHeading: isHeading,
                    baseColor: color,
                    colorScheme: colorScheme
                )
            }
            if run.style.isUnderline {
                segment[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            }
            if presentation.needsFauxBold {
                segment[AttributeScopes.AppKitAttributes.StrokeWidthAttribute.self] = Double(typography.fauxBoldStrokeWidthPercent)
            }
            if run.style.isStrikethrough {
                segment[AttributeScopes.SwiftUIAttributes.StrikethroughStyleAttribute.self] = .single
            }
            if run.style.baselineMode != .normal {
                let effectiveSize = typography.scaledPointSize(fontSize)
                let offset = run.style.baselineMode == .superscript ? effectiveSize * 0.34 : -effectiveSize * 0.18
                segment[AttributeScopes.SwiftUIAttributes.BaselineOffsetAttribute.self] = offset
            }
            if run.style.isHighlight {
                segment[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color(MarkdownTypographyStyle.highlightBackgroundNS)
            } else if (run.style.isCode || run.style.isKbd) && run.style.link == nil {
                segment[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color(Palette.chip)
            }
            output.append(segment)
        }
        return output
    }
}

// MARK: - Selection Coordinator & AppKit Selectable Text (Item 10)

@MainActor
final class AlmaActiveSelectionRegistry {
    static let shared = AlmaActiveSelectionRegistry()
    weak var activeCoordinator: AlmaMarkdownSelectionCoordinator?

    var activeSelectionHostView: NSView? {
        activeCoordinator?.documentHostView
    }

    var hasActiveSelection: Bool {
        activeCoordinator?.hasActiveSelectionOrAnchor == true
    }

    private struct WeakPillHost {
        weak var view: NSView?
    }
    private var externalPillHosts: [WeakPillHost] = []

    private init() {}

    func activate(_ coordinator: AlmaMarkdownSelectionCoordinator) {
        if let previous = activeCoordinator, previous !== coordinator {
            activeCoordinator = coordinator
            previous.clearSelection()
        } else {
            activeCoordinator = coordinator
        }
    }

    func deactivateIfActive(_ coordinator: AlmaMarkdownSelectionCoordinator) {
        if activeCoordinator === coordinator {
            activeCoordinator = nil
        }
    }

    func clearActiveIfBound(to host: AlmaSelectionPillHost) {
        guard let active = activeCoordinator, active.pillHostController === host else { return }
        active.clearSelection()
    }

    func registerExternalPillHost(_ view: NSView) {
        externalPillHosts.removeAll { $0.view == nil || $0.view === view }
        externalPillHosts.append(WeakPillHost(view: view))
    }

    func unregisterExternalPillHost(_ view: NSView) {
        externalPillHosts.removeAll { $0.view == nil || $0.view === view }
    }

    func containsPointInExternalPillHost(_ event: NSEvent) -> Bool {
        externalPillHosts.removeAll { $0.view == nil }
        for box in externalPillHosts {
            guard let host = box.view,
                  let hostWindow = host.window,
                  event.window === hostWindow else { continue }
            let pt = host.convert(event.locationInWindow, from: nil)
            if host.bounds.contains(pt) {
                return true
            }
        }
        return false
    }
}

/// Ancestor-level host coordinating floating selection pill rendering outside clipped message cards
/// and sibling tool/thinking glass panels so the pill stays unobstructed and clickable.
@Observable
@MainActor
final class AlmaSelectionPillHost {
    private struct WeakCoordinatorBox {
        weak var value: AlmaMarkdownSelectionCoordinator?
    }

    private var coordinatorBox = WeakCoordinatorBox(value: nil)

    var activeCoordinator: AlmaMarkdownSelectionCoordinator? {
        get { coordinatorBox.value }
        set { coordinatorBox = WeakCoordinatorBox(value: newValue) }
    }

    func activate(_ coordinator: AlmaMarkdownSelectionCoordinator) {
        if coordinatorBox.value !== coordinator {
            coordinatorBox = WeakCoordinatorBox(value: coordinator)
        }
    }

    func deactivateIfActive(_ coordinator: AlmaMarkdownSelectionCoordinator) {
        if coordinatorBox.value === coordinator {
            coordinatorBox = WeakCoordinatorBox(value: nil)
        }
    }
}

@Observable
@MainActor
final class AlmaMarkdownSelectionCoordinator: @unchecked Sendable {
    struct WeakTextView {
        weak var view: AlmaSelectableMarkdownText.SelectableTextView?
    }
    private struct WeakTableView {
        weak var view: MarkdownNativeTableRepresentable.TableCanvasNSView?
    }
    private struct WeakClipView {
        weak var view: NSClipView?
    }

    var selectedText: String = ""
    var selectionLocalRect: CGRect = .zero
    var selectionVersion: Int = 0
    var selectedPrefix: String? = nil
    var selectedSuffix: String? = nil
    var isAnnotatingCitation: Bool = false
    var suppressFloatingPill: Bool = false
    weak var activeTextView: NSTextView?

    @ObservationIgnored weak var pillHostView: NSView?
    @ObservationIgnored weak var pillHostController: AlmaSelectionPillHost?
    @ObservationIgnored weak var documentHostView: NSView?
    @ObservationIgnored weak var externalAnchorCoordinateView: NSView?
    @ObservationIgnored var externalAnchorBox: AlmaMarkdownAnchorBox?
    @ObservationIgnored private var registeredTextViews: [ObjectIdentifier: WeakTextView] = [:]
    @ObservationIgnored private var registeredTableViews: [ObjectIdentifier: WeakTableView] = [:]
    @ObservationIgnored private var selectedTextViews: [WeakTextView] = []
    @ObservationIgnored private var selectedTableViews: [WeakTableView] = []
    @ObservationIgnored private var isMultiBlockSelectionActive = false
    @ObservationIgnored nonisolated(unsafe) private var eventMonitor: Any?
    @ObservationIgnored private var observedClipViews: [WeakClipView] = []
    @ObservationIgnored nonisolated(unsafe) private var clipBoundsObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var selectionActivationID: Int = 0
    @ObservationIgnored private var isScrollRefreshScheduled = false
    @ObservationIgnored private var lastScrollRefreshTimestamp: CFAbsoluteTime = 0
    @ObservationIgnored nonisolated(unsafe) private var scrollRefreshWorkItem: DispatchWorkItem?

    struct SelectionAnchor {
        weak var textView: AlmaSelectableMarkdownText.SelectableTextView?
        var mountGeneration: Int = 0
        var tableCellID: String? = nil
        var rowIndex: Int?
        var charIndex: Int
        var rowCharOffset: Int
        var docPoint: CGPoint
        var preferTrailing: Bool = false
    }

    private struct LogicalSelection {
        let startRow: Int
        let startChar: Int
        let endRow: Int
        let endChar: Int
    }

    private enum ResolvedShiftAnchor {
        case mounted(point: CGPoint, anchor: SelectionAnchor)
        case unmounted(virtualPoint: CGPoint, anchor: SelectionAnchor)
    }

    @MainActor
    private enum DragElement {
        case textView(AlmaSelectableMarkdownText.SelectableTextView, frame: CGRect)
        case table(MarkdownNativeTableRepresentable.TableCanvasNSView, frame: CGRect)

        var frame: CGRect {
            switch self {
            case let .textView(_, frame), let .table(_, frame): return frame
            }
        }
        var rowIndex: Int? {
            switch self {
            case let .textView(tv, _): return tv.documentRowIndex
            case let .table(tbl, _): return tbl.documentRowIndex
            }
        }
    }

    @ObservationIgnored var supportsMultiBlockSelection: Bool = false
    @ObservationIgnored var documentRowCount: Int = 0
    /// True while `trackDragSelection` owns the mouse loop. Each block's `setSelectedRange` posts
    /// `textViewDidChangeSelection` → async `publishSelectionIfNeeded`; if those ran mid-drag they would call
    /// single-block `updateSelection`, which wipes every other block's range and breaks cross-paragraph selection.
    @ObservationIgnored private(set) var isTrackingDragSelection = false
    @ObservationIgnored private var clickAnchor: SelectionAnchor?
    @ObservationIgnored private var selectionEndAnchor: SelectionAnchor?
    @ObservationIgnored private var logicalSelection: LogicalSelection?
    @ObservationIgnored private weak var externalCustomSourceView: NSView?
    @ObservationIgnored private var externalCustomLocalRect: CGRect = .zero
    @ObservationIgnored private var externalCustomClearHandler: (() -> Void)?
    @ObservationIgnored private var externalCustomCopyAsMarkdownHandler: ((@escaping @MainActor (Bool) -> Void) -> Void)?
    @ObservationIgnored var documentPlainTextResolver: ((Int) -> String?)?
    @ObservationIgnored var documentMarkdownResolver: ((Int) -> String?)?
    @ObservationIgnored var onAskSelection: ((String) -> Void)?
    @ObservationIgnored var onCiteSelection: ((String, String?, String?, String?) -> Void)?
    @ObservationIgnored var onSideChatSelection: ((String) -> Void)?
    @ObservationIgnored var onExternalSelectionChanged: (((text: String, anchorRect: CGRect)?) -> Void)?
    @ObservationIgnored var onViewerAskSelection: ((String, CGRect) -> Void)?
    @ObservationIgnored var onViewerQuoteSelection: ((String, CGRect) -> Void)?
    @ObservationIgnored var makeDocumentContextMenuItems: (() -> [NSMenuItem])?
    @ObservationIgnored var onExternalAnnotationStateChanged: ((Bool) -> Void)?

    var hasMultiBlockSelection: Bool {
        guard isMultiBlockSelectionActive else { return false }
        if activeSelectedTextViews.count + activeSelectedTableViews.count > 1 { return true }
        if let logical = logicalSelection, logical.endRow > logical.startRow { return true }
        if let tbl = activeSelectedTableViews.first,
           let r = tbl.tableLogicalSelectionRange,
           r.length > 0 {
            return true
        }
        return false
    }

    var hasActiveSelectionOrAnchor: Bool {
        !selectedText.isEmpty || clickAnchor != nil || logicalSelection != nil
    }

    var hasShiftAnchor: Bool {
        externalCustomSourceView == nil && (clickAnchor != nil || !selectedText.isEmpty)
    }

    var primaryMountedSelectedTextView: AlmaSelectableMarkdownText.SelectableTextView? {
        activeSelectedTextViews.first
    }

    var activeExternalCustomAnchorView: NSView? {
        externalCustomSourceView
    }

    /// Returns `true` when `cell` currently hosts an active text/table/mermaid selection or drag anchor
    /// so a virtualized Markdown container keeps that cell mounted (and never hidden) while selected.
    func isCellPinnedForSelection(_ cell: NSView, documentRowIndex: Int? = nil) -> Bool {
        guard hasActiveSelectionOrAnchor || isTrackingDragSelection else { return false }
        if let rowIndex = documentRowIndex, let anchor = clickAnchor, anchor.rowIndex == rowIndex {
            return true
        }
        if let active = activeTextView, active.isDescendant(of: cell) {
            return true
        }
        if let custom = externalCustomSourceView, custom.isDescendant(of: cell) {
            return true
        }
        for tv in activeSelectedTextViews where tv.isDescendant(of: cell) {
            return true
        }
        for tbl in activeSelectedTableViews where tbl.isDescendant(of: cell) {
            return true
        }
        return false
    }

    private var activeSelectedTextViews: [AlmaSelectableMarkdownText.SelectableTextView] {
        selectedTextViews.compactMap(\.view).filter { $0.selectedRange().length > 0 && $0.window != nil }
    }

    private var activeSelectedTableViews: [MarkdownNativeTableRepresentable.TableCanvasNSView] {
        selectedTableViews.compactMap(\.view).filter {
            ($0.tableLogicalSelectionRange?.length ?? 0) > 0 && $0.window != nil
        }
    }

    func registerTextView(_ textView: AlmaSelectableMarkdownText.SelectableTextView) {
        registeredTextViews[ObjectIdentifier(textView)] = WeakTextView(view: textView)
    }

    func unregisterTextView(_ textView: AlmaSelectableMarkdownText.SelectableTextView) {
        registeredTextViews.removeValue(forKey: ObjectIdentifier(textView))
    }

    fileprivate func registerTableView(_ tableView: MarkdownNativeTableRepresentable.TableCanvasNSView) {
        registeredTableViews[ObjectIdentifier(tableView)] = WeakTableView(view: tableView)
    }

    fileprivate func unregisterTableView(_ tableView: MarkdownNativeTableRepresentable.TableCanvasNSView) {
        registeredTableViews.removeValue(forKey: ObjectIdentifier(tableView))
    }

    deinit {
        scrollRefreshWorkItem?.cancel()
        scrollRefreshWorkItem = nil
        if let monitor = eventMonitor {
            if Thread.isMainThread {
                NSEvent.removeMonitor(monitor)
            } else {
                nonisolated(unsafe) let captured = monitor
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(captured)
                }
            }
        }
        for observer in clipBoundsObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Slices `ns` cleanly without ever splitting a UTF-16 surrogate pair (Emoji / CJK Extension B-F).
    nonisolated static func safeUTF16Substring(in ns: NSString, range: NSRange) -> String {
        guard range.location != NSNotFound, range.length > 0, ns.length > 0 else { return "" }
        var start = max(0, min(ns.length, range.location))
        var end = max(start, min(ns.length, range.location + range.length))
        // If `start` lands on a trailing/low surrogate (0xDC00...0xDFFF), skip it so we don't emit a lone surrogate.
        if start < end {
            let firstUnit = ns.character(at: start)
            if firstUnit >= 0xDC00 && firstUnit <= 0xDFFF {
                start += 1
            }
        }
        // If `end - 1` lands on a leading/high surrogate (0xD800...0xDBFF), trim it before the cut.
        if end > start {
            let lastUnit = ns.character(at: end - 1)
            if lastUnit >= 0xD800 && lastUnit <= 0xDBFF {
                end -= 1
            }
        }
        guard end > start else { return "" }
        return ns.substring(with: NSRange(location: start, length: end - start))
    }

    private func isAnchorTextViewValid(
        _ anchor: SelectionAnchor,
        in host: NSView
    ) -> AlmaSelectableMarkdownText.SelectableTextView? {
        guard let tv = anchor.textView,
              tv.window === host.window,
              !tv.isHidden,
              tv.mountGeneration == anchor.mountGeneration,
              tv.documentRowIndex == anchor.rowIndex,
              tv.tableCellID == anchor.tableCellID else {
            return nil
        }
        return tv
    }

    private func clearAllTableSelections(except keeping: MarkdownNativeTableRepresentable.TableCanvasNSView? = nil) {
        for box in selectedTableViews {
            guard let tbl = box.view, tbl !== keeping else { continue }
            tbl.applyLogicalTableSelection(nil)
        }
        for box in registeredTableViews.values {
            guard let tbl = box.view, tbl !== keeping else { continue }
            if tbl.tableLogicalSelectionRange != nil {
                tbl.applyLogicalTableSelection(nil)
            }
        }
    }

    func updateSelection(
        text: String,
        localRect: CGRect,
        from textView: NSTextView,
        preservingAnchor preservedAnchor: SelectionAnchor? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if activeTextView === textView && !isMultiBlockSelectionActive {
                clearSelection()
            }
            return
        }
        AlmaActiveSelectionRegistry.shared.activate(self)
        if externalCustomSourceView != nil {
            let clearExternal = externalCustomClearHandler
            externalCustomSourceView = nil
            externalCustomLocalRect = .zero
            externalCustomClearHandler = nil
            externalCustomCopyAsMarkdownHandler = nil
            clearExternal?()
        }
        clearMultiBlockTextViewHighlights(except: textView)
        clearAllTableSelections()
        selectedTableViews = []
        isMultiBlockSelectionActive = false
        let wasAnnotating = isAnnotatingCitation
        isAnnotatingCitation = false
        if wasAnnotating {
            onExternalAnnotationStateChanged?(false)
        }
        suppressFloatingPill = false
        let sel = textView.selectedRange()
        if let selectable = textView as? AlmaSelectableMarkdownText.SelectableTextView {
            selectable.applyUnifiedSelectionAppearance(false)
            selectedTextViews = [WeakTextView(view: selectable)]
            let rowIdx = selectable.documentRowIndex
            let rowOffset = selectable.explicitRowCharOffset ?? (documentHostView.map { rowCharOffset(for: selectable, in: $0) } ?? 0)
            if let rowIdx, sel.location != NSNotFound, sel.length > 0 {
                logicalSelection = LogicalSelection(
                    startRow: rowIdx,
                    startChar: rowOffset + sel.location,
                    endRow: rowIdx,
                    endChar: rowOffset + sel.location + sel.length
                )
            } else {
                logicalSelection = nil
            }
            if let preservedAnchor {
                clickAnchor = preservedAnchor
                selectionEndAnchor = nil
            } else if let host = documentHostView, sel.location != NSNotFound {
                let startPt = selectable.characterBoundaryAnchor(sel.location, trailing: false, in: host)?.point
                    ?? host.convert(localRect.origin, from: selectable)
                let endIdx = sel.location + sel.length
                let endPt = selectable.characterBoundaryAnchor(endIdx, trailing: true, in: host)?.point
                    ?? host.convert(CGPoint(x: localRect.maxX, y: localRect.maxY), from: selectable)
                clickAnchor = SelectionAnchor(
                    textView: selectable,
                    mountGeneration: selectable.mountGeneration,
                    tableCellID: selectable.tableCellID,
                    rowIndex: rowIdx,
                    charIndex: sel.location,
                    rowCharOffset: rowOffset,
                    docPoint: startPt,
                    preferTrailing: false
                )
                selectionEndAnchor = SelectionAnchor(
                    textView: selectable,
                    mountGeneration: selectable.mountGeneration,
                    tableCellID: selectable.tableCellID,
                    rowIndex: rowIdx,
                    charIndex: endIdx,
                    rowCharOffset: rowOffset,
                    docPoint: endPt,
                    preferTrailing: true
                )
            }
        } else {
            selectedTextViews = []
            logicalSelection = nil
        }
        activeTextView = textView
        selectedText = trimmed
        let nsFull = textView.string as NSString
        if sel.location != NSNotFound, sel.location <= nsFull.length {
            let prefixStart = max(0, sel.location - 32)
            let prefixLen = max(0, sel.location - prefixStart)
            let rawPrefix = Self.safeUTF16Substring(in: nsFull, range: NSRange(location: prefixStart, length: prefixLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            selectedPrefix = rawPrefix.isEmpty ? nil : rawPrefix

            let selEnd = min(nsFull.length, sel.location + sel.length)
            let suffixLen = min(32, max(0, nsFull.length - selEnd))
            let rawSuffix = Self.safeUTF16Substring(in: nsFull, range: NSRange(location: selEnd, length: suffixLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            selectedSuffix = rawSuffix.isEmpty ? nil : rawSuffix
        } else {
            selectedPrefix = nil
            selectedSuffix = nil
        }
        selectionLocalRect = localRect
        selectionActivationID &+= 1
        selectionVersion &+= 1
        installEventMonitorIfNeeded()
        installClipBoundsObserverIfNeeded(for: textView)
        pillHostController?.activate(self)
        publishExternalSelectionIfNeeded()
    }

    fileprivate func updateMultiBlockSelection(
        _ textViews: [AlmaSelectableMarkdownText.SelectableTextView],
        selectedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView] = [],
        preservingAnchor preservedAnchor: SelectionAnchor? = nil,
        logicalBounds: (startRow: Int, startChar: Int, endRow: Int, endChar: Int)? = nil
    ) {
        let ordered = textViews.filter { $0.selectedRange().length > 0 }
        let orderedTables = selectedTables.filter { ($0.tableLogicalSelectionRange?.length ?? 0) > 0 }
        let logical: LogicalSelection? = logicalBounds.map {
            LogicalSelection(startRow: $0.startRow, startChar: $0.startChar, endRow: $0.endRow, endChar: $0.endChar)
        }
        let joined = resolveJoinedSelectedText(mountedOrdered: ordered, mountedTables: orderedTables, logical: logical)
        guard !joined.isEmpty else {
            clearSelection()
            return
        }
        AlmaActiveSelectionRegistry.shared.activate(self)
        if externalCustomSourceView != nil {
            let clearExternal = externalCustomClearHandler
            externalCustomSourceView = nil
            externalCustomLocalRect = .zero
            externalCustomClearHandler = nil
            externalCustomCopyAsMarkdownHandler = nil
            clearExternal?()
        }
        let spansMultiple = ordered.count + orderedTables.count > 1
            || (logical.map { $0.endRow > $0.startRow } ?? false)
            || !orderedTables.isEmpty
        isMultiBlockSelectionActive = spansMultiple
        let wasAnnotating = isAnnotatingCitation
        isAnnotatingCitation = false
        if wasAnnotating {
            onExternalAnnotationStateChanged?(false)
        }
        suppressFloatingPill = false
        logicalSelection = logical
        selectedTextViews = ordered.map { WeakTextView(view: $0) }
        selectedTableViews = orderedTables.map { WeakTableView(view: $0) }
        for tv in ordered {
            tv.applyUnifiedSelectionAppearance(spansMultiple)
        }
        if let preservedAnchor {
            clickAnchor = preservedAnchor
            selectionEndAnchor = nil
        }
        let anchorView = ordered.first
        activeTextView = anchorView
        selectedText = joined
        selectedPrefix = nil
        selectedSuffix = nil
        if let anchorView {
            selectionLocalRect = anchorView.boundingRectForSelectedRange(anchorView.selectedRange())
        } else if let firstTable = orderedTables.first {
            selectionLocalRect = firstTable.bounds
        } else {
            selectionLocalRect = .zero
        }
        selectionActivationID &+= 1
        selectionVersion &+= 1
        installEventMonitorIfNeeded()
        if let clipSource: NSView = anchorView ?? orderedTables.first ?? documentHostView {
            installClipBoundsObserverIfNeeded(for: clipSource)
        }
        pillHostController?.activate(self)
        publishExternalSelectionIfNeeded()
    }

    func clearIfActive(_ textView: NSTextView) {
        if isMultiBlockSelectionActive {
            if let fr = textView.window?.firstResponder as? NSTextView,
               fr.isEditable,
               fr !== textView {
                clearSelection()
            }
            return
        }
        guard activeTextView === textView else { return }
        clearSelection()
    }

    /// Handles a single `SelectableTextView` being dismantled (e.g. scrolled out of a `LazyVStack`).
    /// Keeps the logical selection and `clickAnchor` intact while the hosting document remains mounted.
    func handleTextViewDismantled(_ textView: AlmaSelectableMarkdownText.SelectableTextView) {
        unregisterTextView(textView)
        if clickAnchor?.textView === textView {
            clickAnchor?.textView = nil
        }
        if selectionEndAnchor?.textView === textView {
            selectionEndAnchor?.textView = nil
        }
        guard documentHostView?.window != nil else {
            clearIfActive(textView)
            return
        }
        selectedTextViews.removeAll { $0.view == nil || $0.view === textView }
        if activeTextView === textView {
            if let fallback = activeSelectedTextViews.first {
                activeTextView = fallback
                selectionLocalRect = fallback.boundingRectForSelectedRange(fallback.selectedRange())
            } else {
                activeTextView = nil
            }
        }
    }

    /// Re-applies the active range when `LazyVStack` re-mounts a row on scroll-back.
    func syncSelectionToNewlyMountedTextView(_ tv: AlmaSelectableMarkdownText.SelectableTextView) {
        guard tv.tableCellID == nil else { return }
        guard let logical = logicalSelection,
              let rowIdx = tv.documentRowIndex else {
            return
        }
        guard tv.window != nil, !tv.bounds.isEmpty else {
            tv.scheduleDeferredSelectionSync()
            return
        }
        let nsLen = (tv.string as NSString).length
        guard nsLen > 0 else { return }
        if rowIdx < logical.startRow || rowIdx > logical.endRow {
            if tv.selectedRange().length > 0 || tv.isUsingUnifiedSelectionAppearance {
                tv.isUpdatingFromSwiftUI = true
                tv.applyUnifiedSelectionAppearance(false)
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                tv.isUpdatingFromSwiftUI = false
            }
            return
        }
        // Multi-subview blocks (e.g. blockquotes sharing `rowIdx`) offset within the row.
        let subOffset = tv.explicitRowCharOffset ?? (documentHostView.map { rowCharOffset(for: tv, in: $0) } ?? 0)
        let targetRange: NSRange
        if logical.startRow == logical.endRow {
            let s = max(0, min(nsLen, logical.startChar - subOffset))
            let e = max(s, min(nsLen, logical.endChar - subOffset))
            targetRange = NSRange(location: s, length: e - s)
        } else if rowIdx == logical.startRow {
            let s = max(0, min(nsLen, logical.startChar - subOffset))
            targetRange = NSRange(location: s, length: max(0, nsLen - s))
        } else if rowIdx == logical.endRow {
            let e = max(0, min(nsLen, logical.endChar - subOffset))
            targetRange = NSRange(location: 0, length: e)
        } else {
            targetRange = NSRange(location: 0, length: nsLen)
        }
        guard targetRange.length > 0 else {
            if tv.selectedRange().length > 0 || tv.isUsingUnifiedSelectionAppearance {
                tv.isUpdatingFromSwiftUI = true
                tv.applyUnifiedSelectionAppearance(false)
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                tv.isUpdatingFromSwiftUI = false
            }
            return
        }
        let spansMultiple = logical.endRow > logical.startRow
        tv.isUpdatingFromSwiftUI = true
        tv.applyUnifiedSelectionAppearance(spansMultiple)
        if tv.selectedRange() != targetRange {
            tv.setSelectedRange(targetRange)
        }
        tv.isUpdatingFromSwiftUI = false
        if !selectedTextViews.contains(where: { $0.view === tv }) {
            selectedTextViews.append(WeakTextView(view: tv))
        }
        if activeTextView == nil || activeTextView?.window == nil {
            activeTextView = tv
            selectionLocalRect = tv.boundingRectForSelectedRange(targetRange)
            selectionVersion &+= 1
            installClipBoundsObserverIfNeeded(for: tv)
            publishExternalSelectionIfNeeded()
        }
    }

    fileprivate func syncSelectionToTableView(_ tableView: MarkdownNativeTableRepresentable.TableCanvasNSView) {
        guard let logical = logicalSelection,
              let rowIdx = tableView.documentRowIndex else {
            if tableView.tableLogicalSelectionRange != nil {
                tableView.applyLogicalTableSelection(nil)
            }
            return
        }
        guard tableView.window != nil else {
            tableView.scheduleDeferredSelectionSync()
            return
        }
        if rowIdx < logical.startRow || rowIdx > logical.endRow {
            if tableView.tableLogicalSelectionRange != nil {
                tableView.applyLogicalTableSelection(nil)
            }
            return
        }
        let tableLen = (tableView.tablePlainText() as NSString).length
        guard tableLen > 0 else { return }
        let s = (rowIdx == logical.startRow) ? max(0, min(tableLen, logical.startChar)) : 0
        let e = (rowIdx == logical.endRow) ? max(s, min(tableLen, logical.endChar)) : tableLen
        guard e > s else { return }
        let targetRange = NSRange(location: s, length: e - s)
        if let activeRange = tableView.activeCellPlainTextRange, activeRange == targetRange {
            return
        }
        tableView.applyLogicalTableSelection(targetRange)
        if !selectedTableViews.contains(where: { $0.view === tableView }) {
            selectedTableViews.append(WeakTableView(view: tableView))
        }
        if activeTextView == nil || activeTextView?.window == nil {
            selectionLocalRect = tableView.bounds
            selectionVersion &+= 1
            installClipBoundsObserverIfNeeded(for: tableView)
            publishExternalSelectionIfNeeded()
        }
    }

    func clearSelection(preservingClickAnchor: Bool = false) {
        removeEventMonitor()
        removeClipBoundsObserver()
        scrollRefreshWorkItem?.cancel()
        scrollRefreshWorkItem = nil
        isScrollRefreshScheduled = false
        pillHostView = nil
        let prevActiveTextView = activeTextView
        let prevSelectedTextViews = activeSelectedTextViews
        let clearExternal = externalCustomClearHandler
        externalCustomSourceView = nil
        externalCustomLocalRect = .zero
        externalCustomClearHandler = nil
        externalCustomCopyAsMarkdownHandler = nil
        let wasAnnotating = isAnnotatingCitation
        isAnnotatingCitation = false
        suppressFloatingPill = false
        logicalSelection = nil
        if !preservingClickAnchor {
            clickAnchor = nil
            selectionEndAnchor = nil
        }
        clearMultiBlockTextViewHighlights(except: nil)
        clearAllTableSelections()
        activeTextView?.setSelectedRange(NSRange(location: 0, length: 0))
        prevActiveTextView?.needsDisplay = true
        for tv in prevSelectedTextViews {
            tv.needsDisplay = true
        }
        activeTextView = nil
        selectedTextViews = []
        selectedTableViews = []
        isMultiBlockSelectionActive = false
        selectedText = ""
        selectedPrefix = nil
        selectedSuffix = nil
        selectionLocalRect = .zero
        selectionActivationID &+= 1
        selectionVersion &+= 1
        clearExternal?()
        if wasAnnotating {
            onExternalAnnotationStateChanged?(false)
        }
        pillHostController?.deactivateIfActive(self)
        if !preservingClickAnchor || clickAnchor == nil {
            AlmaActiveSelectionRegistry.shared.deactivateIfActive(self)
        }
        onExternalSelectionChanged?(nil)
    }

    /// Registers a non-`NSTextView` selection (such as rendered Mermaid diagram text) so it shares the
    /// floating selection pill, external Viewer overlay, and cross-block exclusivity with Markdown text.
    func updateExternalCustomSelection(
        text: String,
        localRect: CGRect,
        from sourceView: NSView,
        prefix: String? = nil,
        suffix: String? = nil,
        suppressFloatingPill: Bool = false,
        onCopyAsMarkdown: ((@escaping @MainActor (Bool) -> Void) -> Void)? = nil,
        onClear: @escaping () -> Void
    ) {
        if let hostWindow = documentHostView?.window,
           let sourceWindow = sourceView.window,
           hostWindow !== sourceWindow {
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearExternalCustomSelectionIfActive(from: sourceView)
            return
        }
        AlmaActiveSelectionRegistry.shared.activate(self)
        if externalCustomSourceView !== sourceView {
            let prevClear = externalCustomClearHandler
            externalCustomSourceView = nil
            externalCustomClearHandler = nil
            externalCustomCopyAsMarkdownHandler = nil
            prevClear?()
        }
        clearMultiBlockTextViewHighlights(except: nil)
        clearAllTableSelections()
        activeTextView = nil
        selectedTextViews = []
        selectedTableViews = []
        isMultiBlockSelectionActive = false
        let wasAnnotating = isAnnotatingCitation
        isAnnotatingCitation = false
        if wasAnnotating {
            onExternalAnnotationStateChanged?(false)
        }
        self.suppressFloatingPill = suppressFloatingPill
        logicalSelection = nil
        clickAnchor = nil
        selectionEndAnchor = nil
        externalCustomSourceView = sourceView
        externalCustomLocalRect = localRect
        externalCustomClearHandler = onClear
        externalCustomCopyAsMarkdownHandler = onCopyAsMarkdown
        selectedText = trimmed
        selectedPrefix = prefix
        selectedSuffix = suffix
        selectionLocalRect = localRect
        selectionActivationID &+= 1
        selectionVersion &+= 1
        installEventMonitorIfNeeded()
        installClipBoundsObserverIfNeeded(for: sourceView)
        if !suppressFloatingPill {
            pillHostController?.activate(self)
            publishExternalSelectionIfNeeded()
        }
    }

    func clearExternalCustomSelectionIfActive(from sourceView: NSView) {
        guard externalCustomSourceView === sourceView else { return }
        externalCustomClearHandler = nil
        externalCustomCopyAsMarkdownHandler = nil
        clearSelection()
    }

    func copySelectedTextToPasteboard() {
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(trimmed, forType: .string)
    }

    var canCopySelectionAsMarkdown: Bool {
        !selectedText.isEmpty
    }

    func copySelectedMarkdownToPasteboard(completion: (@MainActor (Bool) -> Void)? = nil) {
        if let externalHandler = externalCustomCopyAsMarkdownHandler {
            externalHandler(completion ?? { _ in })
            return
        }
        let md = resolveJoinedSelection(
            mountedOrdered: activeSelectedTextViews,
            mountedTables: activeSelectedTableViews,
            logical: logicalSelection,
            asMarkdown: true
        )
        let finalText = md.isEmpty ? selectedText.trimmingCharacters(in: .whitespacesAndNewlines) : md
        guard !finalText.isEmpty else {
            completion?(false)
            return
        }
        AgentSnapshotClipboard.copyText(finalText)
        completion?(true)
    }

    func beginCitationAnnotation() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty, onCiteSelection != nil else { return }
        suppressFloatingPill = false
        isAnnotatingCitation = true
        onExternalAnnotationStateChanged?(true)
        pillHostController?.activate(self)
        refreshSelectionTextViewsDisplay()
    }

    func submitCitationAnnotation(_ comment: String?) {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else {
            clearSelection()
            return
        }
        let prefix = selectedPrefix
        let suffix = selectedSuffix
        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedComment = (trimmedComment?.isEmpty == false) ? trimmedComment : nil
        clearSelection()
        if let onCiteSelection {
            onCiteSelection(snippet, prefix, suffix, normalizedComment)
        } else {
            onAskSelection?(snippet)
        }
    }

    private func refreshSelectionTextViewsDisplay() {
        activeTextView?.needsDisplay = true
        for box in selectedTextViews {
            box.view?.needsDisplay = true
        }
    }

    func makeExternalSelectionMenuItems() -> [NSMenuItem] {
        var customItems: [NSMenuItem] = []
        if onViewerAskSelection != nil {
            let item = NSMenuItem(title: L("Ask Agent…", "向 Agent 提问…"), action: #selector(handleMenuViewerAsk(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            customItems.append(item)
        }
        if onViewerQuoteSelection != nil {
            let item = NSMenuItem(title: L("Insert Selection into Agent Thread", "插入到 Agent 会话输入框"), action: #selector(handleMenuViewerQuote(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
            customItems.append(item)
        }
        if onAskSelection != nil || onCiteSelection != nil {
            let item = NSMenuItem(title: L("Cite & Ask in Thread", "引用并在当前会话提问"), action: #selector(handleMenuCiteAndAsk(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
            customItems.append(item)
        }
        if onSideChatSelection != nil {
            let item = NSMenuItem(title: L("Ask in Side Chat", "Side Chat（旁聊）"), action: #selector(handleMenuSideChat(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
            customItems.append(item)
        }
        return customItems
    }

    @objc private func handleMenuViewerAsk(_ sender: Any?) { triggerViewerAsk() }
    @objc private func handleMenuViewerQuote(_ sender: Any?) { triggerViewerQuote() }
    @objc private func handleMenuCiteAndAsk(_ sender: Any?) { triggerAsk() }
    @objc private func handleMenuSideChat(_ sender: Any?) { triggerSideChat() }

    func triggerAsk() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        if onCiteSelection != nil {
            beginCitationAnnotation()
        } else {
            clearSelection()
            onAskSelection?(snippet)
        }
    }

    func triggerSideChat() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        clearSelection()
        onSideChatSelection?(snippet)
    }

    func triggerViewerAsk() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        let anchor = resolvedAnchorRectInExternalSpace() ?? selectionLocalRect
        clearSelection()
        onViewerAskSelection?(snippet, anchor)
    }

    func triggerViewerQuote() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        let anchor = resolvedAnchorRectInExternalSpace() ?? selectionLocalRect
        clearSelection()
        onViewerQuoteSelection?(snippet, anchor)
    }

    func selectAllBlocks(in fallbackTV: AlmaSelectableMarkdownText.SelectableTextView? = nil) {
        guard let host = documentHostView ?? externalAnchorCoordinateView ?? fallbackTV?.superview else {
            if let fallbackTV {
                let len = (fallbackTV.string as NSString).length
                fallbackTV.setSelectedRange(NSRange(location: 0, length: len))
                fallbackTV.publishSelectionIfNeeded()
            }
            return
        }
        let elements = discoverSelectableElements(in: host)
        guard !elements.isEmpty || documentRowCount > 0 else { return }
        var selectedTVs: [AlmaSelectableMarkdownText.SelectableTextView] = []
        var selectedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView] = []
        for elem in elements {
            switch elem {
            case let .textView(tv, _):
                let len = (tv.string as NSString).length
                if len > 0 {
                    tv.setSelectedRange(NSRange(location: 0, length: len))
                    selectedTVs.append(tv)
                }
            case let .table(tbl, _):
                let len = (tbl.tablePlainText() as NSString).length
                if len > 0 {
                    tbl.applyLogicalTableSelection(NSRange(location: 0, length: len))
                    selectedTables.append(tbl)
                }
            }
        }
        if let first = selectedTVs.first {
            (host.window ?? first.window)?.makeFirstResponder(first)
        }
        let logicalBounds: (startRow: Int, startChar: Int, endRow: Int, endChar: Int)? = {
            if documentRowCount > 0, let resolver = documentPlainTextResolver {
                var firstRow: Int?
                var lastRow: Int?
                var lastLen = 0
                for r in 0..<documentRowCount {
                    if let plain = resolver(r), !plain.isEmpty {
                        if firstRow == nil { firstRow = r }
                        lastRow = r
                        lastLen = (plain as NSString).length
                    }
                }
                if let firstRow, let lastRow {
                    return (firstRow, 0, lastRow, lastLen)
                }
            }
            if let firstRow = elements.first?.rowIndex, let lastRow = elements.last?.rowIndex {
                let lastLen: Int = switch elements.last {
                case let .textView(tv, _): (tv.string as NSString).length
                case let .table(tbl, _): (tbl.tablePlainText() as NSString).length
                case nil: 0
                }
                return (firstRow, 0, lastRow, lastLen)
            }
            return nil
        }()
        if let bounds = logicalBounds {
            clickAnchor = SelectionAnchor(
                textView: selectedTVs.first,
                mountGeneration: selectedTVs.first?.mountGeneration ?? 0,
                tableCellID: selectedTVs.first?.tableCellID,
                rowIndex: bounds.startRow,
                charIndex: bounds.startChar,
                rowCharOffset: 0,
                docPoint: elements.first?.frame.origin ?? .zero,
                preferTrailing: false
            )
            selectionEndAnchor = SelectionAnchor(
                textView: selectedTVs.last,
                mountGeneration: selectedTVs.last?.mountGeneration ?? 0,
                tableCellID: selectedTVs.last?.tableCellID,
                rowIndex: bounds.endRow,
                charIndex: bounds.endChar,
                rowCharOffset: 0,
                docPoint: elements.last.map { CGPoint(x: $0.frame.maxX, y: $0.frame.maxY) } ?? .zero,
                preferTrailing: true
            )
        } else {
            clickAnchor = nil
            selectionEndAnchor = nil
        }
        updateMultiBlockSelection(selectedTVs, selectedTables: selectedTables, logicalBounds: logicalBounds)
    }

    func trackDragSelection(
        startingIn startTV: AlmaSelectableMarkdownText.SelectableTextView?,
        initialEvent: NSEvent
    ) {
        guard let host = documentHostView,
              let window = host.window ?? startTV?.window else {
            return
        }

        func locationInTargetWindow(for event: NSEvent) -> NSPoint {
            if event.window === window {
                return event.locationInWindow
            }
            let screenPt = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            return window.convertPoint(fromScreen: screenPt)
        }

        let initialWinPt = locationInTargetWindow(for: initialEvent)
        let clickDocPt = host.convert(initialWinPt, from: nil)
        let isShiftClick = initialEvent.modifierFlags.contains(.shift)
        let hitTable: MarkdownNativeTableRepresentable.TableCanvasNSView? = {
            guard startTV == nil else { return nil }
            return discoverRegisteredTableViews(in: host).first {
                $0.frame.insetBy(dx: -4, dy: -4).contains(clickDocPt)
            }?.view
        }()
        let startCharIdx: Int = {
            if let startTV {
                let local = startTV.convert(initialWinPt, from: nil)
                return startTV.characterIndexForInsertion(at: local)
            }
            if let hitTable {
                return hitTable.tableCharIndex(at: clickDocPt, in: host)
            }
            return 0
        }()
        let startRowIdx = startTV?.documentRowIndex
            ?? hitTable?.documentRowIndex
            ?? nearestRowIndex(forDocPoint: clickDocPt, in: host)
        let startRowOffset = startTV.map { $0.explicitRowCharOffset ?? rowCharOffset(for: $0, in: host) } ?? 0
        let startTableCellID = startTV?.tableCellID ?? hitTable?.cellID(at: clickDocPt, in: host)
        let pendingOrigin = SelectionAnchor(
            textView: startTV,
            mountGeneration: startTV?.mountGeneration ?? 0,
            tableCellID: startTableCellID,
            rowIndex: startRowIdx,
            charIndex: startCharIdx,
            rowCharOffset: startRowOffset,
            docPoint: clickDocPt,
            preferTrailing: false
        )

        // Shift+click extends from the stored click/selection anchor (survives scrolling & LazyVStack dismantles);
        // subsequent drags keep that same anchor.
        let resolvedShift = isShiftClick
            ? resolveShiftAnchor(in: host, clickDocPt: clickDocPt, clickRowIndex: startRowIdx)
            : nil
        let activeOrigin: SelectionAnchor = switch resolvedShift {
        case let .mounted(_, anchor), let .unmounted(_, anchor): anchor
        case nil: pendingOrigin
        }
        let startDocPt: CGPoint = switch resolvedShift {
        case let .mounted(pt, _): pt
        case let .unmounted(vPt, _): vPt
        case nil: clickDocPt
        }
        let pinnedOriginChar: PinnedTextViewChar? = {
            if let tv = isAnchorTextViewValid(activeOrigin, in: host) {
                return PinnedTextViewChar(
                    tv: tv,
                    mountGeneration: tv.mountGeneration,
                    rowIndex: tv.documentRowIndex,
                    charIndex: activeOrigin.charIndex
                )
            }
            return nil
        }()
        let pinnedCurChar: PinnedTextViewChar? = startTV.map {
            PinnedTextViewChar(
                tv: $0,
                mountGeneration: $0.mountGeneration,
                rowIndex: $0.documentRowIndex,
                charIndex: startCharIdx
            )
        }
        let startFrameInHost = startTV.map { host.convert($0.bounds, from: $0) } ?? .zero
        var multiBlockActive = (startTV == nil) || resolvedShift != nil

        if let startTV, !isShiftClick {
            clearMultiBlockTextViewHighlights(except: startTV)
            clearAllTableSelections()
        }
        if resolvedShift != nil {
            applyMultiBlockDrag(
                in: host,
                startDocPt: startDocPt,
                curDocPt: clickDocPt,
                pinnedAnchor: pinnedOriginChar,
                pinnedCur: pinnedCurChar,
                originAnchor: activeOrigin
            )
        }

        isTrackingDragSelection = true
        defer { isTrackingDragSelection = false }
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { [weak self] event, stop in
            guard let self, let event else {
                stop.pointee = true
                return
            }

            switch event.type {
            case .leftMouseDragged:
                let curWinPt = locationInTargetWindow(for: event)
                self.autoScrollHostIfNeeded(host: host, locationInWindow: curWinPt)
                let curDocPt = host.convert(curWinPt, from: nil)

                if !multiBlockActive, let startTV {
                    let verticallyInsideStart = curDocPt.y >= startFrameInHost.minY - 3
                        && curDocPt.y <= startFrameInHost.maxY + 3
                    let horizontallyInsideCell = startTV.tableCellID == nil
                        || (curDocPt.x >= startFrameInHost.minX - 4 && curDocPt.x <= startFrameInHost.maxX + 4)
                    if verticallyInsideStart && horizontallyInsideCell {
                        let local = startTV.convert(curWinPt, from: nil)
                        let curIdx = startTV.characterIndexForInsertion(at: local)
                        let loc = min(startCharIdx, curIdx)
                        let len = abs(curIdx - startCharIdx)
                        startTV.setSelectedRange(NSRange(location: loc, length: len))
                        return
                    }
                    multiBlockActive = true
                }

                // Refresh `startDocPt` from `activeOrigin.textView` if still mounted (handles dynamic row layout shifts).
                let liveStartDocPt: CGPoint = {
                    if let tv = self.isAnchorTextViewValid(activeOrigin, in: host),
                       let pt = tv.characterBoundaryAnchor(activeOrigin.charIndex, trailing: activeOrigin.preferTrailing, in: host)?.point {
                        return pt
                    }
                    return startDocPt
                }()
                self.applyMultiBlockDrag(
                    in: host,
                    startDocPt: liveStartDocPt,
                    curDocPt: curDocPt,
                    pinnedAnchor: pinnedOriginChar,
                    originAnchor: activeOrigin
                )

            case .leftMouseUp:
                stop.pointee = true
                if !multiBlockActive, let startTV {
                    let range = startTV.selectedRange()
                    let ns = startTV.string as NSString
                    let raw = (range.location != NSNotFound && range.length > 0 && range.location + range.length <= ns.length)
                        ? ns.substring(with: range)
                        : ""
                    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.clearSelection(preservingClickAnchor: false)
                        startTV.setSelectedRange(NSRange(location: startCharIdx, length: 0))
                        self.clickAnchor = pendingOrigin
                        AlmaActiveSelectionRegistry.shared.activate(self)
                        window.makeFirstResponder(startTV)
                    } else {
                        window.makeFirstResponder(startTV)
                        let rect = startTV.boundingRectForSelectedRange(range)
                        self.updateSelection(text: raw, localRect: rect, from: startTV, preservingAnchor: activeOrigin)
                    }
                } else {
                    let elements = self.discoverSelectableElements(in: host)
                    let allTVs: [AlmaSelectableMarkdownText.SelectableTextView] = elements.compactMap {
                        if case let .textView(tv, _) = $0 { return tv }
                        return nil
                    }
                    let selectedTVs = allTVs.filter { tv in
                        let r = tv.selectedRange()
                        guard r.location != NSNotFound, r.length > 0 else { return false }
                        let ns = tv.string as NSString
                        guard r.location + r.length <= ns.length else { return false }
                        return !ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    let selectedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView] = elements.compactMap {
                        guard case let .table(tbl, _) = $0,
                              let sub = tbl.selectedTableSubstring(),
                              !sub.isEmpty else { return nil }
                        return tbl
                    }
                    if selectedTVs.isEmpty && selectedTables.isEmpty {
                        self.clearSelection(preservingClickAnchor: isShiftClick)
                        if !isShiftClick {
                            self.clickAnchor = (startTV != nil || hitTable != nil) ? pendingOrigin : nil
                            if self.clickAnchor != nil {
                                AlmaActiveSelectionRegistry.shared.activate(self)
                            }
                        }
                        if let startTV {
                            startTV.setSelectedRange(NSRange(location: startCharIdx, length: 0))
                            window.makeFirstResponder(startTV)
                        }
                    } else {
                        if let first = selectedTVs.first {
                            window.makeFirstResponder(first)
                        } else if let firstTbl = selectedTables.first {
                            window.makeFirstResponder(firstTbl)
                        }
                        let logicalBounds = self.computeLogicalBounds(
                            selectedTVs: selectedTVs,
                            selectedTables: selectedTables,
                            allMountedTVs: allTVs,
                            allElements: elements,
                            originAnchor: activeOrigin,
                            host: host
                        )
                        let spansUnmountedRows = logicalBounds.map { bounds in
                            var mountedRows = Set(selectedTVs.compactMap(\.documentRowIndex))
                            for tbl in selectedTables {
                                if let r = tbl.documentRowIndex { mountedRows.insert(r) }
                            }
                            return (bounds.startRow...bounds.endRow).contains { !mountedRows.contains($0) }
                        } ?? false
                        if selectedTables.isEmpty, selectedTVs.count == 1, !spansUnmountedRows, let only = selectedTVs.first {
                            let r = only.selectedRange()
                            let ns = only.string as NSString
                            guard r.location != NSNotFound, r.length > 0, r.location + r.length <= ns.length else {
                                self.clearSelection()
                                return
                            }
                            let raw = ns.substring(with: r)
                            let rect = only.boundingRectForSelectedRange(r)
                            self.updateSelection(text: raw, localRect: rect, from: only, preservingAnchor: activeOrigin)
                        } else {
                            self.updateMultiBlockSelection(
                                selectedTVs,
                                selectedTables: selectedTables,
                                preservingAnchor: activeOrigin,
                                logicalBounds: logicalBounds
                            )
                        }
                    }
                }

            default:
                break
            }
        }
    }

    private func resolveShiftAnchor(
        in host: NSView,
        clickDocPt: CGPoint,
        clickRowIndex: Int?
    ) -> ResolvedShiftAnchor? {
        if let anchor = clickAnchor {
            // If selection came from double-click / Select All, pick the far end relative to `clickDocPt` or row.
            if let endAnchor = selectionEndAnchor {
                if let startTV = isAnchorTextViewValid(anchor, in: host),
                   let endTV = isAnchorTextViewValid(endAnchor, in: host),
                   let startRes = startTV.characterBoundaryAnchor(anchor.charIndex, trailing: false, in: host),
                   let endRes = endTV.characterBoundaryAnchor(endAnchor.charIndex, trailing: true, in: host) {
                    let clickBeforeStart = clickDocPt.y < startRes.lineRect.minY
                        || (clickDocPt.y <= startRes.lineRect.maxY && clickDocPt.x < startRes.point.x)
                    return clickBeforeStart
                        ? .mounted(point: endRes.point, anchor: endAnchor)
                        : .mounted(point: startRes.point, anchor: anchor)
                }
                if let anchorRow = anchor.rowIndex,
                   let targetRow = clickRowIndex ?? nearestRowIndex(forDocPoint: clickDocPt, in: host),
                   targetRow < anchorRow {
                    if let endTV = isAnchorTextViewValid(endAnchor, in: host),
                       let endRes = endTV.characterBoundaryAnchor(endAnchor.charIndex, trailing: endAnchor.preferTrailing, in: host) {
                        return .mounted(point: endRes.point, anchor: endAnchor)
                    }
                    return .unmounted(virtualPoint: CGPoint(x: 100_000, y: 1_000_000), anchor: endAnchor)
                }
            }
            if let tv = isAnchorTextViewValid(anchor, in: host),
               let res = tv.characterBoundaryAnchor(anchor.charIndex, trailing: anchor.preferTrailing, in: host) {
                return .mounted(point: res.point, anchor: anchor)
            }
            if let rowIdx = anchor.rowIndex {
                if anchor.tableCellID != nil {
                    if let tableView = discoverRegisteredTableViews(in: host).first(where: { $0.view.documentRowIndex == rowIdx })?.view,
                       let res = tableView.characterBoundaryAnchor(
                           forTableCharIndex: anchor.rowCharOffset + anchor.charIndex,
                           trailing: anchor.preferTrailing,
                           in: host
                       ) {
                        return .mounted(point: res.point, anchor: anchor)
                    }
                } else {
                    let sameRowTVs = discoverSelectableTextViews(in: host).filter { $0.documentRowIndex == rowIdx }
                    if !sameRowTVs.isEmpty {
                        let targetCharInRow = anchor.rowCharOffset + anchor.charIndex
                        var runningOffset = 0
                        var matchedTV: AlmaSelectableMarkdownText.SelectableTextView?
                        var localChar = anchor.charIndex
                        for candidate in sameRowTVs where candidate.tableCellID == nil {
                            let len = (candidate.string as NSString).length
                            if targetCharInRow <= runningOffset + len {
                                matchedTV = candidate
                                localChar = max(0, min(len, targetCharInRow - runningOffset))
                                break
                            }
                            runningOffset += len + 2
                        }
                        if let mounted = matchedTV,
                           let res = mounted.characterBoundaryAnchor(localChar, trailing: anchor.preferTrailing, in: host) {
                            var updated = anchor
                            updated.textView = mounted
                            updated.mountGeneration = mounted.mountGeneration
                            updated.charIndex = localChar
                            updated.rowCharOffset = runningOffset
                            return .mounted(point: res.point, anchor: updated)
                        }
                    }
                }
                if let targetRow = clickRowIndex ?? nearestRowIndex(forDocPoint: clickDocPt, in: host) {
                    let anchorIsAbove = rowIdx < targetRow
                    let virtualPt = anchorIsAbove
                        ? CGPoint(x: 0, y: -1_000_000)
                        : CGPoint(x: 100_000, y: 1_000_000)
                    return .unmounted(virtualPoint: virtualPt, anchor: anchor)
                }
            }
            return .mounted(point: anchor.docPoint, anchor: anchor)
        }
        if let fallbackPt = shiftExtendAnchorDocPoint(in: host, clickDocPt: clickDocPt) {
            let fallbackAnchor = SelectionAnchor(
                textView: nil,
                rowIndex: nearestRowIndex(forDocPoint: fallbackPt, in: host),
                charIndex: 0,
                rowCharOffset: 0,
                docPoint: fallbackPt
            )
            return .mounted(point: fallbackPt, anchor: fallbackAnchor)
        }
        return nil
    }

    private func computeLogicalBounds(
        selectedTVs: [AlmaSelectableMarkdownText.SelectableTextView],
        selectedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView],
        allMountedTVs: [AlmaSelectableMarkdownText.SelectableTextView],
        allElements: [DragElement],
        originAnchor: SelectionAnchor,
        host: NSView
    ) -> (startRow: Int, startChar: Int, endRow: Int, endChar: Int)? {
        let selectedRowEndpoints: [(row: Int, startChar: Int, endChar: Int)] = {
            var list: [(row: Int, startChar: Int, endChar: Int)] = []
            for tv in selectedTVs {
                guard let row = tv.documentRowIndex else { continue }
                let r = tv.selectedRange()
                let subOff = tv.explicitRowCharOffset ?? rowCharOffset(for: tv, in: host, precomputedAll: allMountedTVs)
                list.append((row, subOff + r.location, subOff + r.location + r.length))
            }
            for tbl in selectedTables {
                guard let row = tbl.documentRowIndex, let r = tbl.tableLogicalSelectionRange, r.length > 0 else { continue }
                list.append((row, r.location, r.location + r.length))
            }
            return list.sorted { lhs, rhs in
                if lhs.row != rhs.row { return lhs.row < rhs.row }
                return lhs.startChar < rhs.startChar
            }
        }()
        guard let firstSel = selectedRowEndpoints.first,
              let lastSel = selectedRowEndpoints.last else {
            return nil
        }
        let allRowIndices = allElements.compactMap(\.rowIndex)
        let firstMountedRow = allRowIndices.min() ?? firstSel.row
        let lastMountedRow = allRowIndices.max() ?? lastSel.row
        if let originRow = originAnchor.rowIndex {
            let originCharInRow = originAnchor.rowCharOffset + originAnchor.charIndex
            if originRow < firstMountedRow {
                return (originRow, originCharInRow, lastSel.row, lastSel.endChar)
            }
            if originRow > lastMountedRow {
                return (firstSel.row, firstSel.startChar, originRow, originCharInRow)
            }
        }
        return (firstSel.row, firstSel.startChar, lastSel.row, lastSel.endChar)
    }

    private func resolveJoinedSelectedText(
        mountedOrdered: [AlmaSelectableMarkdownText.SelectableTextView],
        mountedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView] = [],
        logical: LogicalSelection?
    ) -> String {
        resolveJoinedSelection(
            mountedOrdered: mountedOrdered,
            mountedTables: mountedTables,
            logical: logical,
            asMarkdown: false
        )
    }

    private func resolveJoinedSelection(
        mountedOrdered: [AlmaSelectableMarkdownText.SelectableTextView],
        mountedTables: [MarkdownNativeTableRepresentable.TableCanvasNSView] = [],
        logical: LogicalSelection?,
        asMarkdown: Bool
    ) -> String {
        if asMarkdown && mountedOrdered.isEmpty && mountedTables.isEmpty {
            if let tv = activeTextView as? AlmaSelectableMarkdownText.SelectableTextView,
               let md = tv.selectedMarkdown() {
                return md
            }
            if let tv = activeTextView, let storage = tv.textStorage {
                let md = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
                    storage,
                    range: tv.selectedRange()
                )
                if !md.isEmpty { return md }
            }
            return selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let canUseLogical = logical != nil
            && logical!.endRow >= logical!.startRow
            && (asMarkdown || documentPlainTextResolver != nil)
        guard canUseLogical, let logical else {
            var items: [String] = mountedOrdered.compactMap {
                asMarkdown ? $0.selectedMarkdown() : Self.selectedSubstring(in: $0)
            }
            items.append(contentsOf: mountedTables.compactMap {
                asMarkdown ? $0.selectedTableMarkdown() : $0.selectedTableSubstring()
            })
            return items.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var byRow: [Int: [AlmaSelectableMarkdownText.SelectableTextView]] = [:]
        for tv in mountedOrdered {
            if let rowIdx = tv.documentRowIndex {
                byRow[rowIdx, default: []].append(tv)
            }
        }
        var tableByRow: [Int: MarkdownNativeTableRepresentable.TableCanvasNSView] = [:]
        for tbl in mountedTables {
            if let rowIdx = tbl.documentRowIndex {
                tableByRow[rowIdx] = tbl
            }
        }

        func resolveOffscreenRow(_ rowIdx: Int) -> String? {
            if asMarkdown && rowIdx > logical.startRow && rowIdx < logical.endRow,
               let mdRow = documentMarkdownResolver?(rowIdx)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !mdRow.isEmpty {
                return mdRow
            }
            guard let plain = documentPlainTextResolver?(rowIdx) else { return nil }
            let ns = plain as NSString
            let start = (rowIdx == logical.startRow) ? max(0, min(ns.length, logical.startChar)) : 0
            let end = (rowIdx == logical.endRow) ? max(start, min(ns.length, logical.endChar)) : ns.length
            if asMarkdown && start == 0 && end >= ns.length,
               let mdRow = documentMarkdownResolver?(rowIdx)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !mdRow.isEmpty {
                return mdRow
            }
            guard end > start else { return nil }
            let sub = Self.safeUTF16Substring(in: ns, range: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return sub.isEmpty ? nil : sub
        }

        var chunks: [String] = []
        for rowIdx in logical.startRow...logical.endRow {
            if let tbl = tableByRow[rowIdx],
               let sub = asMarkdown ? tbl.selectedTableMarkdown() : tbl.selectedTableSubstring() {
                chunks.append(sub)
            } else if let tvs = byRow[rowIdx], !tvs.isEmpty {
                let isSingleTableCellWithWiderLogical = tvs.count == 1
                    && tvs[0].tableCellID != nil
                    && (logical.endRow > logical.startRow
                        || logical.startChar != (tvs[0].explicitRowCharOffset ?? 0) + tvs[0].selectedRange().location
                        || logical.endChar != (tvs[0].explicitRowCharOffset ?? 0) + NSMaxRange(tvs[0].selectedRange()))
                if isSingleTableCellWithWiderLogical, let fallback = resolveOffscreenRow(rowIdx) {
                    chunks.append(fallback)
                } else {
                    for tv in tvs {
                        if let sub = asMarkdown ? tv.selectedMarkdown() : Self.selectedSubstring(in: tv) {
                            chunks.append(sub)
                        }
                    }
                }
            } else if let offscreen = resolveOffscreenRow(rowIdx) {
                chunks.append(offscreen)
            }
        }
        return chunks.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func selectedSubstring(in tv: NSTextView) -> String? {
        let range = tv.selectedRange()
        let ns = tv.string as NSString
        guard range.location != NSNotFound, range.length > 0, range.location + range.length <= ns.length else {
            return nil
        }
        let sub = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        return sub.isEmpty ? nil : sub
    }

    private func rowCharOffset(
        for target: AlmaSelectableMarkdownText.SelectableTextView,
        in host: NSView,
        precomputedAll: [AlmaSelectableMarkdownText.SelectableTextView]? = nil
    ) -> Int {
        if let explicit = target.explicitRowCharOffset {
            return explicit
        }
        guard let rowIdx = target.documentRowIndex else { return 0 }
        // Fast path: most rows only mount 1 text view; skip coordinate conversion & sorting.
        var candidateCount = 0
        for box in registeredTextViews.values {
            if let tv = box.view, tv.documentRowIndex == rowIdx {
                candidateCount += 1
                if candidateCount > 1 { break }
            }
        }
        guard candidateCount > 1 else { return 0 }
        let all = precomputedAll ?? discoverSelectableTextViews(in: host)
        let sameRow = all.filter { $0.documentRowIndex == rowIdx }
        guard sameRow.count > 1 else { return 0 }
        var offset = 0
        for tv in sameRow {
            if tv === target { break }
            offset += (tv.string as NSString).length + 2
        }
        return offset
    }

    private func nearestRowIndex(forDocPoint point: CGPoint, in host: NSView) -> Int? {
        let all = discoverSelectableElements(in: host)
        guard !all.isEmpty else { return nil }
        if let exact = all.firstIndex(where: { $0.frame.insetBy(dx: -8, dy: -6).contains(point) }) {
            return all[exact].rowIndex
        }
        var bestIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (idx, elem) in all.enumerated() where elem.rowIndex != nil {
            let frame = elem.frame
            let dy: CGFloat
            if point.y < frame.minY {
                dy = frame.minY - point.y
            } else if point.y > frame.maxY {
                dy = point.y - frame.maxY
            } else {
                dy = 0
            }
            if dy < bestDist {
                bestDist = dy
                bestIdx = idx
            }
        }
        return bestIdx.flatMap { all[$0].rowIndex }
    }

    /// Far end of the current selection relative to `clickDocPt` (selection end when clicking before its start,
    /// otherwise its start), so Shift+click grows or shrinks the selection toward the click point.
    private func shiftExtendAnchorDocPoint(in host: NSView, clickDocPt: CGPoint) -> CGPoint? {
        guard !selectedText.isEmpty else { return nil }
        var views = activeSelectedTextViews.filter { $0.window === host.window }
        if views.isEmpty,
           let active = activeTextView as? AlmaSelectableMarkdownText.SelectableTextView,
           active.window === host.window,
           active.selectedRange().length > 0 {
            views = [active]
        }
        let ordered = views
            .map { (tv: $0, frame: host.convert($0.bounds, from: $0)) }
            .sorted { lhs, rhs in
                if abs(lhs.frame.minY - rhs.frame.minY) > 3 {
                    return lhs.frame.minY < rhs.frame.minY
                }
                return lhs.frame.minX < rhs.frame.minX
            }
            .map(\.tv)
        guard let first = ordered.first, let last = ordered.last else { return nil }
        let firstRange = first.selectedRange()
        let lastRange = last.selectedRange()
        guard let start = first.characterBoundaryAnchor(firstRange.location, trailing: false, in: host),
              let end = last.characterBoundaryAnchor(lastRange.location + lastRange.length, trailing: true, in: host) else {
            return nil
        }
        let clickBeforeStart = clickDocPt.y < start.lineRect.minY
            || (clickDocPt.y <= start.lineRect.maxY && clickDocPt.x < start.point.x)
        return clickBeforeStart ? end.point : start.point
    }

    private struct PinnedTextViewChar {
        let tv: AlmaSelectableMarkdownText.SelectableTextView
        let mountGeneration: Int
        let rowIndex: Int?
        let charIndex: Int
    }

    private func applyMultiBlockDrag(
        in host: NSView,
        startDocPt: CGPoint,
        curDocPt: CGPoint,
        pinnedAnchor: PinnedTextViewChar? = nil,
        pinnedCur: PinnedTextViewChar? = nil,
        originAnchor: SelectionAnchor? = nil
    ) {
        let elements = discoverSelectableElements(in: host)
        guard !elements.isEmpty else { return }

        let frames = elements.map(\.frame)
        let draggingBackward = curDocPt.y < startDocPt.y - 1
            || (abs(curDocPt.y - startDocPt.y) <= 1 && curDocPt.x < startDocPt.x)
        let topPt = draggingBackward ? curDocPt : startDocPt
        let bottomPt = draggingBackward ? startDocPt : curDocPt
        let topPinned = draggingBackward ? pinnedCur : pinnedAnchor
        let bottomPinned = draggingBackward ? pinnedAnchor : pinnedCur

        let topIdx = findEndpointTextViewIndex(point: topPt, frames: frames, pickFirstAfter: true)
        let bottomIdx = findEndpointTextViewIndex(point: bottomPt, frames: frames, pickFirstAfter: false)

        guard let topIdx, let bottomIdx, topIdx <= bottomIdx else {
            for elem in elements {
                switch elem {
                case let .textView(tv, _):
                    tv.applyUnifiedSelectionAppearance(false)
                    tv.setSelectedRange(NSRange(location: 0, length: 0))
                case let .table(tbl, _):
                    tbl.applyLogicalTableSelection(nil)
                }
            }
            return
        }

        func charIndex(for tv: AlmaSelectableMarkdownText.SelectableTextView, docPt: CGPoint, pinned: PinnedTextViewChar?) -> Int {
            let nsLen = (tv.string as NSString).length
            if let pinned,
               pinned.tv === tv,
               tv.mountGeneration == pinned.mountGeneration,
               tv.documentRowIndex == pinned.rowIndex {
                return max(0, min(nsLen, pinned.charIndex))
            }
            let local = tv.convert(docPt, from: host)
            return max(0, min(nsLen, tv.characterIndexForInsertion(at: local)))
        }

        func tableChar(for tbl: MarkdownNativeTableRepresentable.TableCanvasNSView, docPt: CGPoint, isStartEndpoint: Bool) -> Int {
            if let originAnchor,
               originAnchor.tableCellID != nil,
               originAnchor.rowIndex == tbl.documentRowIndex,
               ((isStartEndpoint && !draggingBackward) || (!isStartEndpoint && draggingBackward)) {
                return max(0, min((tbl.tablePlainText() as NSString).length, originAnchor.rowCharOffset + originAnchor.charIndex))
            }
            return tbl.tableCharIndex(at: docPt, in: host)
        }

        for (idx, elem) in elements.enumerated() {
            switch elem {
            case let .textView(tv, _):
                let nsLen = (tv.string as NSString).length
                guard nsLen > 0 else {
                    tv.setSelectedRange(NSRange(location: 0, length: 0))
                    continue
                }
                if idx < topIdx || idx > bottomIdx {
                    tv.applyUnifiedSelectionAppearance(false)
                    tv.setSelectedRange(NSRange(location: 0, length: 0))
                } else if topIdx == bottomIdx {
                    let i1 = charIndex(for: tv, docPt: topPt, pinned: topPinned)
                    let i2 = charIndex(for: tv, docPt: bottomPt, pinned: bottomPinned)
                    tv.applyUnifiedSelectionAppearance(false)
                    tv.setSelectedRange(NSRange(location: min(i1, i2), length: abs(i2 - i1)))
                } else if idx == topIdx {
                    let startChar = charIndex(for: tv, docPt: topPt, pinned: topPinned)
                    tv.applyUnifiedSelectionAppearance(true)
                    tv.setSelectedRange(NSRange(location: startChar, length: max(0, nsLen - startChar)))
                } else if idx == bottomIdx {
                    let endChar = charIndex(for: tv, docPt: bottomPt, pinned: bottomPinned)
                    tv.applyUnifiedSelectionAppearance(true)
                    tv.setSelectedRange(NSRange(location: 0, length: endChar))
                } else {
                    tv.applyUnifiedSelectionAppearance(true)
                    tv.setSelectedRange(NSRange(location: 0, length: nsLen))
                }
            case let .table(tbl, _):
                let tableLen = (tbl.tablePlainText() as NSString).length
                guard tableLen > 0 else {
                    tbl.applyLogicalTableSelection(nil)
                    continue
                }
                if idx < topIdx || idx > bottomIdx {
                    tbl.applyLogicalTableSelection(nil)
                } else if topIdx == bottomIdx {
                    let i1 = tableChar(for: tbl, docPt: topPt, isStartEndpoint: true)
                    let i2 = tableChar(for: tbl, docPt: bottomPt, isStartEndpoint: false)
                    tbl.applyLogicalTableSelection(NSRange(location: min(i1, i2), length: abs(i2 - i1)))
                } else if idx == topIdx {
                    let startChar = tableChar(for: tbl, docPt: topPt, isStartEndpoint: true)
                    tbl.applyLogicalTableSelection(NSRange(location: startChar, length: max(0, tableLen - startChar)))
                } else if idx == bottomIdx {
                    let endChar = tableChar(for: tbl, docPt: bottomPt, isStartEndpoint: false)
                    tbl.applyLogicalTableSelection(NSRange(location: 0, length: endChar))
                } else {
                    tbl.applyLogicalTableSelection(NSRange(location: 0, length: tableLen))
                }
            }
        }
    }

    private func findEndpointTextViewIndex(
        point: CGPoint,
        frames: [CGRect],
        pickFirstAfter: Bool
    ) -> Int? {
        // First check if point is horizontally & vertically inside a text view (handles multi-column rows).
        if let exact = frames.firstIndex(where: { $0.insetBy(dx: -8, dy: -4).contains(point) }) {
            return exact
        }
        if pickFirstAfter {
            if let idx = frames.firstIndex(where: { f in
                point.y <= f.maxY + 4 && !(point.y >= f.minY - 4 && point.x > f.maxX)
            }) {
                return idx
            }
            return nil
        } else {
            if let idx = frames.lastIndex(where: { f in
                point.y >= f.minY - 4 && !(point.y <= f.maxY + 4 && point.x < f.minX)
            }) {
                return idx
            }
            return nil
        }
    }

    private func discoverRegisteredTableViews(in root: NSView) -> [(view: MarkdownNativeTableRepresentable.TableCanvasNSView, frame: CGRect)] {
        var deadKeys: [ObjectIdentifier] = []
        let targetWindow = root.window
        var result: [(view: MarkdownNativeTableRepresentable.TableCanvasNSView, frame: CGRect)] = []
        for (id, box) in registeredTableViews {
            guard let tbl = box.view else {
                deadKeys.append(id)
                continue
            }
            guard !tbl.isHidden, tbl.alphaValue > 0.01, !tbl.bounds.isEmpty else { continue }
            if let targetWindow, tbl.window !== targetWindow { continue }
            result.append((tbl, root.convert(tbl.bounds, from: tbl)))
        }
        for id in deadKeys {
            registeredTableViews.removeValue(forKey: id)
        }
        return result
    }

    private func discoverSelectableElements(in root: NSView) -> [DragElement] {
        var deadKeys: [ObjectIdentifier] = []
        let targetWindow = root.window
        var elements: [DragElement] = []
        elements.reserveCapacity(registeredTextViews.count + registeredTableViews.count)
        for (id, box) in registeredTextViews {
            guard let tv = box.view else {
                deadKeys.append(id)
                continue
            }
            guard tv.tableCellID == nil else { continue }
            guard !tv.isHidden, tv.alphaValue > 0.01, !tv.bounds.isEmpty else { continue }
            if let targetWindow, tv.window !== targetWindow { continue }
            elements.append(.textView(tv, frame: root.convert(tv.bounds, from: tv)))
        }
        for id in deadKeys {
            registeredTextViews.removeValue(forKey: id)
        }
        for (tbl, frame) in discoverRegisteredTableViews(in: root) {
            elements.append(.table(tbl, frame: frame))
        }
        elements.sort { lhs, rhs in
            if abs(lhs.frame.minY - rhs.frame.minY) > 3 {
                return lhs.frame.minY < rhs.frame.minY
            }
            return lhs.frame.minX < rhs.frame.minX
        }
        return elements
    }

    private func discoverSelectableTextViews(in root: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
        var deadKeys: [ObjectIdentifier] = []
        let targetWindow = root.window
        var entries: [(view: AlmaSelectableMarkdownText.SelectableTextView, frame: CGRect)] = []
        entries.reserveCapacity(registeredTextViews.count)
        for (id, box) in registeredTextViews {
            guard let tv = box.view else {
                deadKeys.append(id)
                continue
            }
            guard !tv.isHidden, tv.alphaValue > 0.01, !tv.bounds.isEmpty else { continue }
            if let targetWindow, tv.window !== targetWindow { continue }
            entries.append((tv, root.convert(tv.bounds, from: tv)))
        }
        for id in deadKeys {
            registeredTextViews.removeValue(forKey: id)
        }
        entries.sort { lhs, rhs in
            if abs(lhs.frame.minY - rhs.frame.minY) > 3 {
                return lhs.frame.minY < rhs.frame.minY
            }
            return lhs.frame.minX < rhs.frame.minX
        }
        return entries.map(\.view)
    }

    private func autoScrollHostIfNeeded(host: NSView, locationInWindow: NSPoint) {
        var cursor: NSView? = host
        var scrolledX = false
        var scrolledY = false
        let edgeThreshold: CGFloat = 22
        while let scrollView = cursor?.enclosingScrollView {
            cursor = scrollView.superview
            guard let docView = scrollView.documentView else { continue }
            let clipView = scrollView.contentView
            let ptInClip = clipView.convert(locationInWindow, from: nil)
            let bounds = clipView.bounds
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            if !scrolledX, docView.bounds.width > bounds.width + 1 {
                if ptInClip.x < bounds.minX + edgeThreshold {
                    dx = -min(28, max(6, (bounds.minX + edgeThreshold - ptInClip.x) * 0.45))
                } else if ptInClip.x > bounds.maxX - edgeThreshold {
                    dx = min(28, max(6, (ptInClip.x - (bounds.maxX - edgeThreshold)) * 0.45))
                }
            }
            if !scrolledY, docView.bounds.height > bounds.height + 1 {
                if clipView.isFlipped {
                    if ptInClip.y < bounds.minY + edgeThreshold {
                        dy = -min(28, max(6, (bounds.minY + edgeThreshold - ptInClip.y) * 0.45))
                    } else if ptInClip.y > bounds.maxY - edgeThreshold {
                        dy = min(28, max(6, (ptInClip.y - (bounds.maxY - edgeThreshold)) * 0.45))
                    }
                } else {
                    if ptInClip.y > bounds.maxY - edgeThreshold {
                        dy = min(28, max(6, (ptInClip.y - (bounds.maxY - edgeThreshold)) * 0.45))
                    } else if ptInClip.y < bounds.minY + edgeThreshold {
                        dy = -min(28, max(6, (bounds.minY + edgeThreshold - ptInClip.y) * 0.45))
                    }
                }
            }
            guard abs(dx) > 0.5 || abs(dy) > 0.5 else { continue }
            let proposedRect = NSRect(
                origin: NSPoint(x: bounds.origin.x + dx, y: bounds.origin.y + dy),
                size: bounds.size
            )
            let constrainedOrigin = clipView.constrainBoundsRect(proposedRect).origin
            if abs(constrainedOrigin.x - bounds.origin.x) > 0.5 { scrolledX = true }
            if abs(constrainedOrigin.y - bounds.origin.y) > 0.5 { scrolledY = true }
            if abs(constrainedOrigin.x - bounds.origin.x) > 0.5 || abs(constrainedOrigin.y - bounds.origin.y) > 0.5 {
                clipView.scroll(to: constrainedOrigin)
                scrollView.reflectScrolledClipView(clipView)
            }
            if scrolledX && scrolledY { break }
        }
    }

    private func clearMultiBlockTextViewHighlights(except keeping: NSTextView?) {
        for box in selectedTextViews {
            guard let tv = box.view, tv !== keeping else { continue }
            tv.applyUnifiedSelectionAppearance(false)
            if tv.selectedRange().length > 0 {
                tv.setSelectedRange(NSRange(location: 0, length: 0))
            }
        }
        for box in registeredTextViews.values {
            guard let tv = box.view, tv !== keeping else { continue }
            if tv.isUsingUnifiedSelectionAppearance {
                tv.applyUnifiedSelectionAppearance(false)
            }
            if tv.selectedRange().length > 0 {
                tv.setSelectedRange(NSRange(location: 0, length: 0))
            }
        }
    }

    fileprivate static func enclosingClipViews(for view: NSView) -> [NSClipView] {
        var result: [NSClipView] = []
        var cursor: NSView? = view
        while let scroll = cursor?.enclosingScrollView {
            result.append(scroll.contentView)
            cursor = scroll.superview
        }
        return result
    }

    fileprivate static func verticalScrollClipViews(for view: NSView) -> [NSClipView] {
        enclosingClipViews(for: view).filter { clipView in
            guard let scrollView = clipView.enclosingScrollView else { return false }
            let docHeight = scrollView.documentView?.bounds.height ?? 0
            return scrollView.hasVerticalScroller || docHeight > clipView.bounds.height + 1
        }
    }

    private static func clippedRectInTargetView(
        _ localRect: CGRect,
        from sourceView: NSView,
        to targetView: NSView
    ) -> CGRect? {
        var rect = targetView.convert(localRect, from: sourceView)
        for clipView in enclosingClipViews(for: sourceView) {
            let visibleInTarget = targetView.convert(clipView.bounds, from: clipView)
            rect = rect.intersection(visibleInTarget)
            if rect.isNull || rect.isEmpty {
                return nil
            }
        }
        return rect
    }

    func resolvedAnchorRectInExternalSpace() -> CGRect? {
        guard !selectedText.isEmpty,
              let coordView = externalAnchorBox?.view ?? externalAnchorCoordinateView ?? documentHostView,
              let targetWindow = coordView.window else {
            return nil
        }

        let views = activeSelectedTextViews.filter { $0.window === targetWindow }
        let tables = activeSelectedTableViews.filter { $0.window === targetWindow }
        var unionRect: CGRect? = nil
        if views.isEmpty && tables.isEmpty {
            if let active = activeTextView as? AlmaSelectableMarkdownText.SelectableTextView,
               active.window === targetWindow,
               active.selectedRange().length > 0 {
                let local = active.boundingRectForSelectedRange(active.selectedRange())
                unionRect = Self.clippedRectInTargetView(local, from: active, to: coordView)
            } else if let customSource = externalCustomSourceView, customSource.window === targetWindow {
                unionRect = Self.clippedRectInTargetView(externalCustomLocalRect, from: customSource, to: coordView)
            }
        } else {
            for tv in views {
                let local = tv.boundingRectForSelectedRange(tv.selectedRange())
                if let clipped = Self.clippedRectInTargetView(local, from: tv, to: coordView) {
                    unionRect = unionRect?.union(clipped) ?? clipped
                }
            }
            for tbl in tables {
                if let clipped = Self.clippedRectInTargetView(tbl.bounds, from: tbl, to: coordView) {
                    unionRect = unionRect?.union(clipped) ?? clipped
                }
            }
        }
        return unionRect
    }

    func resolvedAnchorForCoordinateView(_ targetView: NSView) -> (rect: CGRect, clipSources: [NSView])? {
        guard let targetWindow = targetView.window, !selectedText.isEmpty else { return nil }
        let views = activeSelectedTextViews.filter { $0.window === targetWindow }
        let tables = activeSelectedTableViews.filter { $0.window === targetWindow }
        var unionRect: CGRect?
        var visibleSources: [NSView] = []
        for tv in views {
            let local = tv.boundingRectForSelectedRange(tv.selectedRange())
            if let clipped = Self.clippedRectInTargetView(local, from: tv, to: targetView) {
                unionRect = unionRect?.union(clipped) ?? clipped
                visibleSources.append(tv)
            }
        }
        for tbl in tables {
            if let clipped = Self.clippedRectInTargetView(tbl.bounds, from: tbl, to: targetView) {
                unionRect = unionRect?.union(clipped) ?? clipped
                visibleSources.append(tbl)
            }
        }
        if unionRect == nil {
            if let active = activeTextView as? AlmaSelectableMarkdownText.SelectableTextView,
               active.window === targetWindow,
               active.selectedRange().length > 0 {
                let local = active.boundingRectForSelectedRange(active.selectedRange())
                if let clipped = Self.clippedRectInTargetView(local, from: active, to: targetView) {
                    unionRect = clipped
                    visibleSources.append(active)
                }
            } else if let customSource = externalCustomSourceView, customSource.window === targetWindow {
                if let clipped = Self.clippedRectInTargetView(externalCustomLocalRect, from: customSource, to: targetView) {
                    unionRect = clipped
                    visibleSources.append(customSource)
                }
            }
        }
        guard let rect = unionRect else { return nil }
        if let docHost = documentHostView, docHost.window === targetWindow {
            visibleSources.append(docHost)
        }
        return (rect, visibleSources)
    }

    private func publishExternalSelectionIfNeeded() {
        guard let onExternalSelectionChanged else { return }
        guard !selectedText.isEmpty else {
            onExternalSelectionChanged(nil)
            return
        }
        if let rect = resolvedAnchorRectInExternalSpace() {
            onExternalSelectionChanged((selectedText, rect))
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.selectedText.isEmpty else { return }
                if let deferredRect = self.resolvedAnchorRectInExternalSpace() {
                    self.onExternalSelectionChanged?((self.selectedText, deferredRect))
                }
            }
        }
    }

    private func installEventMonitorIfNeeded() {
        guard !selectedText.isEmpty else { return }
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleMonitoredEvent(event)
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func installClipBoundsObserverIfNeeded(for view: NSView) {
        guard !selectedText.isEmpty else {
            removeClipBoundsObserver()
            return
        }
        let clipViews = Self.enclosingClipViews(for: view)
        guard !clipViews.isEmpty else {
            removeClipBoundsObserver()
            return
        }
        if observedClipViews.count == clipViews.count,
           zip(observedClipViews, clipViews).allSatisfy({ $0.view === $1 }),
           clipBoundsObservers.count == clipViews.count {
            return
        }
        removeClipBoundsObserver()
        for clipView in clipViews {
            clipView.postsBoundsChangedNotifications = true
            observedClipViews.append(WeakClipView(view: clipView))
            let token = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleScrollRefresh()
                }
            }
            clipBoundsObservers.append(token)
        }
    }

    private func removeClipBoundsObserver() {
        for observer in clipBoundsObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        clipBoundsObservers.removeAll()
        observedClipViews.removeAll()
    }

    private func handleMonitoredEvent(_ event: NSEvent) -> NSEvent? {
        guard !selectedText.isEmpty else {
            removeEventMonitor()
            return event
        }
        if let host = documentHostView, host.isHiddenOrHasHiddenAncestor {
            clearSelection()
            return event
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            let targetWindow = activeTextView?.window
                ?? primaryMountedSelectedTextView?.window
                ?? activeSelectedTableViews.first?.window
                ?? externalCustomSourceView?.window
                ?? documentHostView?.window
            if let targetWindow, event.window !== targetWindow {
                return event
            }
            if let pillHostView,
               let pillWindow = pillHostView.window,
               event.window === pillWindow {
                let pointInPill = pillHostView.convert(event.locationInWindow, from: nil)
                if pillHostView.bounds.contains(pointInPill) {
                    return event
                }
            }
            if AlmaActiveSelectionRegistry.shared.containsPointInExternalPillHost(event) {
                return event
            }

            // Clicking or dragging any enclosing scrollbars (including horizontal code/table/Mermaid scrollers) must not clear selection.
            let scrollerAnchorViews: [NSView] = [
                documentHostView,
                activeTextView,
                activeSelectedTableViews.first,
                externalCustomSourceView,
            ].compactMap { $0 }
            for anchor in scrollerAnchorViews {
                var cursor: NSView? = anchor
                while let scrollView = cursor?.enclosingScrollView {
                    cursor = scrollView.superview
                    guard event.window === scrollView.window else { continue }
                    for scroller in [scrollView.verticalScroller, scrollView.horizontalScroller].compactMap({ $0 }) {
                        if !scroller.isHidden, scroller.bounds.contains(scroller.convert(event.locationInWindow, from: nil)) {
                            return event
                        }
                    }
                }
            }

            // Shift+click inside this document extends the selection (handled by `trackDragSelection`); keep it.
            if event.type == .leftMouseDown,
               supportsMultiBlockSelection,
               event.modifierFlags.contains(.shift),
               let host = documentHostView,
               let hostWindow = host.window,
               event.window === hostWindow {
                let pointInHost = host.convert(event.locationInWindow, from: nil)
                if !host.visibleRect.isEmpty, host.visibleRect.contains(pointInHost) {
                    return event
                }
            }

            let selectedViews = activeSelectedTextViews
            if !isAnnotatingCitation, !selectedViews.isEmpty {
                for tv in selectedViews {
                    guard let tvWindow = tv.window, event.window === tvWindow else { continue }
                    let pt = tv.convert(event.locationInWindow, from: nil)
                    if !tv.visibleRect.isEmpty, tv.visibleRect.contains(pt) {
                        return event
                    }
                }
            }

            let selectedTables = activeSelectedTableViews
            if !isAnnotatingCitation, !selectedTables.isEmpty {
                for tbl in selectedTables {
                    guard let tblWindow = tbl.window, event.window === tblWindow else { continue }
                    let pt = tbl.convert(event.locationInWindow, from: nil)
                    if !tbl.visibleRect.isEmpty, tbl.visibleRect.contains(pt) {
                        return event
                    }
                }
            }

            if !isAnnotatingCitation,
               let customSource = externalCustomSourceView,
               let customWindow = customSource.window,
               event.window === customWindow {
                let pt = customSource.convert(event.locationInWindow, from: nil)
                if !customSource.visibleRect.isEmpty, customSource.visibleRect.contains(pt) {
                    return event
                }
            }

            guard let textView = activeTextView,
                  let textWindow = textView.window,
                  event.window === textWindow else {
                clearSelection()
                return event
            }

            let pointInTextView = textView.convert(event.locationInWindow, from: nil)
            let visible = textView.visibleRect
            let isInsideTextView = !isAnnotatingCitation && !visible.isEmpty && visible.contains(pointInTextView)
            if !isInsideTextView {
                clearSelection()
            }
            return event

        case .keyDown:
            let targetWindow = activeTextView?.window
                ?? primaryMountedSelectedTextView?.window
                ?? externalCustomSourceView?.window
                ?? documentHostView?.window
            guard let targetWindow, event.window === targetWindow else {
                return event
            }
            let firstResponderHasMarkedText = (targetWindow.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            if event.keyCode == 53 {
                let activeHasMarked = activeTextView?.hasMarkedText() == true
                if !activeHasMarked && !firstResponderHasMarkedText {
                    clearSelection()
                    return nil
                }
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (flags == .command || flags == [.command, .option]),
               event.charactersIgnoringModifiers?.lowercased() == "c",
               !selectedText.isEmpty {
                let isMarkdownCopy = (flags == [.command, .option])
                let fr = targetWindow.firstResponder
                let responderHandlesCopy: Bool = {
                    if let frTV = fr as? AlmaSelectableMarkdownText.SelectableTextView {
                        return frTV.selectionCoordinator === self && frTV.selectedRange().length > 0
                    }
                    if let frTable = fr as? MarkdownNativeTableRepresentable.TableCanvasNSView {
                        return frTable.selectionCoordinator === self && (frTable.tableLogicalSelectionRange?.length ?? 0) > 0
                    }
                    if let frMermaid = fr as? MermaidTextSelectionNSView, frMermaid === externalCustomSourceView {
                        return true
                    }
                    if let frWeb = fr as? AlmaWKWebView, frWeb === externalCustomSourceView {
                        return true
                    }
                    return false
                }()
                let isEditingOrSelectingOtherText: Bool = {
                    guard let frTV = fr as? NSTextView else { return false }
                    if frTV.isEditable { return true }
                    return !responderHandlesCopy && frTV.selectedRange().length > 0
                }()
                if !responderHandlesCopy && !isEditingOrSelectingOtherText {
                    if isMarkdownCopy {
                        copySelectedMarkdownToPasteboard()
                    } else {
                        copySelectedTextToPasteboard()
                    }
                    return nil
                }
            }
            return event

        case .scrollWheel:
            guard let anchorWindow = activeTextView?.window
                ?? primaryMountedSelectedTextView?.window
                ?? externalCustomSourceView?.window
                ?? documentHostView?.window,
                  event.window === anchorWindow else {
                return event
            }
            scheduleScrollRefresh()
            return event

        default:
            return event
        }
    }

    private func scheduleScrollRefresh() {
        guard !selectedText.isEmpty else {
            removeEventMonitor()
            removeClipBoundsObserver()
            return
        }
        guard !isScrollRefreshScheduled else { return }
        isScrollRefreshScheduled = true
        let capturedActivationID = selectionActivationID
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval: CFAbsoluteTime = AlmaScrollInteractionGate.isAnyTimelineScrolling ? 0.032 : 0.016
        let delay = max(0, minInterval - (now - lastScrollRefreshTimestamp))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scrollRefreshWorkItem = nil
                self.isScrollRefreshScheduled = false
                self.lastScrollRefreshTimestamp = CFAbsoluteTimeGetCurrent()
                guard self.selectionActivationID == capturedActivationID,
                      !self.selectedText.isEmpty,
                      let anchorView = self.activeTextView
                        ?? self.primaryMountedSelectedTextView
                        ?? self.activeSelectedTableViews.first
                        ?? self.externalCustomSourceView,
                      anchorView.window != nil else {
                    // Keep selection alive while scrolled off-screen; hide external pill until scrolled back.
                    if !self.selectedText.isEmpty, self.documentHostView?.window != nil {
                        self.onExternalSelectionChanged?(nil)
                        self.selectionVersion &+= 1
                    }
                    return
                }
                if self.onExternalSelectionChanged != nil {
                    if let rect = self.resolvedAnchorRectInExternalSpace() {
                        self.selectionVersion &+= 1
                        self.onExternalSelectionChanged?((self.selectedText, rect))
                    } else {
                        // Selection scrolled out of view: hide only the floating overlay, preserve selection for Shift+click / Copy.
                        self.onExternalSelectionChanged?(nil)
                    }
                    return
                }
                self.selectionVersion &+= 1
            }
        }
        scrollRefreshWorkItem = work
        if delay <= 0.001 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}

private struct AlmaMarkdownSelectionKey: EnvironmentKey {
    static let defaultValue: AlmaMarkdownSelectionCoordinator? = nil
}

private struct AlmaMarkdownMaxWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct AlmaTimelineViewportHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct AlmaMarkdownExternalAnchorViewKey: EnvironmentKey {
    static let defaultValue: NSView? = nil
}

/// Non-reactive weak reference container for an external anchor coordinate `NSView`,
/// avoiding an initial `@State` mutation that would force a second full-tree SwiftUI pass.
@MainActor
final class AlmaMarkdownAnchorBox {
    weak var view: NSView?
}

private struct AlmaMarkdownExternalAnchorBoxKey: EnvironmentKey {
    static let defaultValue: AlmaMarkdownAnchorBox? = nil
}

private struct AlmaUseLightweightTextKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct AlmaCoalescedProseKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct AlmaSelectionPillHostKey: EnvironmentKey {
    static let defaultValue: AlmaSelectionPillHost? = nil
}

private struct AlmaMarkdownRowIndexKey: EnvironmentKey {
    static let defaultValue: Int? = nil
}

extension EnvironmentValues {
    var almaMarkdownSelectionCoordinator: AlmaMarkdownSelectionCoordinator? {
        get { self[AlmaMarkdownSelectionKey.self] }
        set { self[AlmaMarkdownSelectionKey.self] = newValue }
    }

    var almaMarkdownMaxWidth: CGFloat? {
        get { self[AlmaMarkdownMaxWidthKey.self] }
        set { self[AlmaMarkdownMaxWidthKey.self] = newValue }
    }

    var almaTimelineViewportHeight: CGFloat? {
        get { self[AlmaTimelineViewportHeightKey.self] }
        set { self[AlmaTimelineViewportHeightKey.self] = newValue }
    }

    var almaMarkdownExternalAnchorView: NSView? {
        get { self[AlmaMarkdownExternalAnchorViewKey.self] }
        set { self[AlmaMarkdownExternalAnchorViewKey.self] = newValue }
    }

    var almaMarkdownExternalAnchorBox: AlmaMarkdownAnchorBox? {
        get { self[AlmaMarkdownExternalAnchorBoxKey.self] }
        set { self[AlmaMarkdownExternalAnchorBoxKey.self] = newValue }
    }

    fileprivate var almaUseLightweightText: Bool {
        get { self[AlmaUseLightweightTextKey.self] }
        set { self[AlmaUseLightweightTextKey.self] = newValue }
    }

    var almaCoalescedProse: Bool {
        get { self[AlmaCoalescedProseKey.self] }
        set { self[AlmaCoalescedProseKey.self] = newValue }
    }

    var almaSelectionPillHost: AlmaSelectionPillHost? {
        get { self[AlmaSelectionPillHostKey.self] }
        set { self[AlmaSelectionPillHostKey.self] = newValue }
    }

    var almaMarkdownRowIndex: Int? {
        get { self[AlmaMarkdownRowIndexKey.self] }
        set { self[AlmaMarkdownRowIndexKey.self] = newValue }
    }
}

extension NSAttributedString.Key {
    static let almaInlineCodeChip = NSAttributedString.Key("dif.almaInlineCodeChip")
    static let almaInlineCodeSemantic = NSAttributedString.Key("dif.almaInlineCodeSemantic")
}

/// Lightweight AppKit `NSTextView` wrapper supporting exact substring selection, context menu actions,
/// floating selection pill, and clickable `diffcode://` / `https://` links without nested scroll views.
/// Custom `NSLayoutManager` that trims inline `.backgroundColor` rects symmetrically top & bottom so chip backgrounds
/// do not bleed into inter-line spacing while keeping selection highlights full-height, and draws CJK underlines cleanly
/// below glyph descenders before glyphs render while leaving pure-English/Latin underlines in AppKit's original path.
final class MarkdownBackgroundLayoutManager: NSLayoutManager {
    private static var inlineCodeChipFillColor: NSColor {
        NSColor.dyn(0x475569, 0x94A3B8, lightAlpha: 0.09, darkAlpha: 0.13)
    }

    private static var inlineCodeChipBorderColor: NSColor {
        NSColor.dyn(0x475569, 0xCBD5E1, lightAlpha: 0.16, darkAlpha: 0.14)
    }

    var verticalChipInset: CGFloat = 0
    var isUsingUnifiedSelectionAppearance: Bool = false
    var isAnnotatingCitation: Bool = false
    var citationHighlightRange: NSRange? = nil
    var citationHighlightAlpha: CGFloat = 0
    var hasLinkOrUnderline: Bool = true
    var containsCJKOrFullwidth: Bool = true
    var mayContainCJKUnderlineOrLink: Bool = true

    static func containsCJKOrFullwidth(in text: NSString, range: NSRange) -> Bool {
        guard range.location != NSNotFound,
              range.length > 0,
              range.location + range.length <= text.length else { return false }
        let end = range.location + range.length
        var i = range.location
        while i < end {
            let unit = text.character(at: i)
            if (unit >= 0x4E00 && unit <= 0x9FFF)
                || (unit >= 0x3400 && unit <= 0x4DBF)
                || (unit >= 0xF900 && unit <= 0xFAFF)
                || (unit >= 0x3000 && unit <= 0x31FF)
                || (unit >= 0xFF00 && unit <= 0xFFEF)
                || (unit >= 0xAC00 && unit <= 0xD7AF) {
                return true
            }
            // Check CJK Extension B-F surrogate pairs (U+20000...U+2EBEF -> high surrogate 0xD840...0xD87A).
            if unit >= 0xD840 && unit <= 0xD87A && i + 1 < end {
                let low = text.character(at: i + 1)
                if low >= 0xDC00 && low <= 0xDFFF {
                    let scalar = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                    if scalar >= 0x20000 && scalar <= 0x2EBEF {
                        return true
                    }
                    i += 1
                }
            }
            i += 1
        }
        return false
    }

    override func drawUnderline(
        forGlyphRange glyphRange: NSRange,
        underlineType underlineVal: NSUnderlineStyle,
        baselineOffset: CGFloat,
        lineFragmentRect lineRect: NSRect,
        lineFragmentGlyphRange lineGlyphRange: NSRange,
        containerOrigin: NSPoint
    ) {
        guard let storage = textStorage, glyphRange.location != NSNotFound, glyphRange.length > 0 else {
            super.drawUnderline(
                forGlyphRange: glyphRange,
                underlineType: underlineVal,
                baselineOffset: baselineOffset,
                lineFragmentRect: lineRect,
                lineFragmentGlyphRange: lineGlyphRange,
                containerOrigin: containerOrigin
            )
            return
        }
        let fullString = storage.string as NSString
        let charRange = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard charRange.location != NSNotFound, charRange.length > 0 else { return }

        // Keep pure-English / Latin underlines (including English links) 100% on AppKit's original renderer.
        guard self.containsCJKOrFullwidth, Self.containsCJKOrFullwidth(in: fullString, range: charRange) else {
            super.drawUnderline(
                forGlyphRange: glyphRange,
                underlineType: underlineVal,
                baselineOffset: baselineOffset,
                lineFragmentRect: lineRect,
                lineFragmentGlyphRange: lineGlyphRange,
                containerOrigin: containerOrigin
            )
            return
        }

        // Mixed line-level calls can combine CJK and pure-English runs: only forward pure-English sub-runs to AppKit.
        storage.enumerateAttributes(in: charRange, options: []) { _, subCharRange, _ in
            guard !Self.containsCJKOrFullwidth(in: fullString, range: subCharRange) else { return }
            let subGlyphRange = NSIntersectionRange(
                self.glyphRange(forCharacterRange: subCharRange, actualCharacterRange: nil),
                glyphRange
            )
            guard subGlyphRange.length > 0 else { return }
            super.drawUnderline(
                forGlyphRange: subGlyphRange,
                underlineType: underlineVal,
                baselineOffset: baselineOffset,
                lineFragmentRect: lineRect,
                lineFragmentGlyphRange: lineGlyphRange,
                containerOrigin: containerOrigin
            )
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, glyphsToShow.location != NSNotFound, glyphsToShow.length > 0 else { return }

        if citationHighlightAlpha > 0.005,
           let hlCharRange = citationHighlightRange,
           hlCharRange.location != NSNotFound,
           hlCharRange.length > 0,
           hlCharRange.location < storage.length,
           let container = textContainers.first {
            let clampedLen = min(hlCharRange.length, storage.length - hlCharRange.location)
            let safeCharRange = NSRange(location: hlCharRange.location, length: clampedLen)
            let hlGlyphRange = glyphRange(forCharacterRange: safeCharRange, actualCharacterRange: nil)
            let visibleHLGlyphs = NSIntersectionRange(hlGlyphRange, glyphsToShow)
            if visibleHLGlyphs.length > 0 {
                let fill = NSColor.controlAccentColor.withAlphaComponent(0.26 * citationHighlightAlpha)
                let stroke = NSColor.controlAccentColor.withAlphaComponent(0.55 * citationHighlightAlpha)
                NSGraphicsContext.saveGraphicsState()
                enumerateEnclosingRects(
                    forGlyphRange: visibleHLGlyphs,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: container
                ) { rect, _ in
                    var drawRect = rect.offsetBy(dx: origin.x, dy: origin.y)
                    drawRect = drawRect.insetBy(dx: -2, dy: -0.5)
                    let path = NSBezierPath(roundedRect: drawRect, xRadius: 4, yRadius: 4)
                    fill.setFill()
                    path.fill()
                    stroke.setStroke()
                    path.lineWidth = 0.75
                    path.stroke()
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        guard mayContainCJKUnderlineOrLink else { return }

        let visibleCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard visibleCharRange.location != NSNotFound,
              visibleCharRange.length > 0,
              visibleCharRange.location < storage.length else { return }
        let safeVisibleChars = NSIntersectionRange(visibleCharRange, NSRange(location: 0, length: storage.length))
        guard safeVisibleChars.length > 0 else { return }

        // Only inspect the narrow local ranges carrying `.link` or `.underlineStyle` instead of enumerating every plain-text run.
        var candidateRanges: [NSRange] = []
        storage.enumerateAttribute(.link, in: safeVisibleChars, options: []) { value, range, _ in
            if value != nil {
                candidateRanges.append(range)
            }
        }
        storage.enumerateAttribute(.underlineStyle, in: safeVisibleChars, options: []) { value, range, _ in
            if ((value as? NSNumber)?.intValue ?? 0) != 0 {
                candidateRanges.append(range)
            }
        }
        guard !candidateRanges.isEmpty else { return }

        let mergedRanges: [NSRange]
        if candidateRanges.count == 1 {
            mergedRanges = candidateRanges
        } else {
            candidateRanges.sort { $0.location < $1.location }
            var merged: [NSRange] = []
            merged.reserveCapacity(candidateRanges.count)
            for r in candidateRanges {
                if let last = merged.last, r.location <= NSMaxRange(last) {
                    let newEnd = max(NSMaxRange(last), NSMaxRange(r))
                    merged[merged.count - 1] = NSRange(location: last.location, length: newEnd - last.location)
                } else {
                    merged.append(r)
                }
            }
            mergedRanges = merged
        }

        let fullString = storage.string as NSString
        for candidateRange in mergedRanges {
            // Only custom-draw CJK/fullwidth underlines below descenders; English/Latin runs stay on super.drawUnderline.
            guard Self.containsCJKOrFullwidth(in: fullString, range: candidateRange) else { continue }
            let runGlyphRange = NSIntersectionRange(
                glyphRange(forCharacterRange: candidateRange, actualCharacterRange: nil),
                glyphsToShow
            )
            guard runGlyphRange.location != NSNotFound, runGlyphRange.length > 0 else { continue }

            enumerateLineFragments(forGlyphRange: runGlyphRange) { lineRect, _, container, lineGlyphRange, _ in
                let clippedGlyphRange = NSIntersectionRange(lineGlyphRange, runGlyphRange)
                guard clippedGlyphRange.length > 0 else { return }
                let lineCharRange = self.characterRange(forGlyphRange: clippedGlyphRange, actualGlyphRange: nil)
                let targetCharRange = NSIntersectionRange(lineCharRange, candidateRange)
                guard targetCharRange.location != NSNotFound, targetCharRange.length > 0 else { return }

                let lineBaselineOffset = self.location(forGlyphAt: lineGlyphRange.location).y
                let baselineY = lineRect.minY + lineBaselineOffset

                storage.enumerateAttributes(in: targetCharRange, options: []) { attrs, subCharRange, _ in
                    let rawUnderline = (attrs[.underlineStyle] as? NSNumber)?.intValue ?? 0
                    let isLink = attrs[.link] != nil
                    guard rawUnderline != 0 || isLink else { return }

                    // Trim trailing newline so the underline does not overshoot the visual text on line endings.
                    var effectiveCharRange = subCharRange
                    while effectiveCharRange.length > 0 {
                        let lastScalar = fullString.character(at: effectiveCharRange.location + effectiveCharRange.length - 1)
                        if lastScalar == 0x0A || lastScalar == 0x0D {
                            effectiveCharRange.length -= 1
                        } else {
                            break
                        }
                    }
                    guard effectiveCharRange.length > 0 else { return }
                    guard Self.containsCJKOrFullwidth(in: fullString, range: effectiveCharRange) else { return }

                    let runFont = (attrs[.font] as? NSFont) ?? NSFont.systemFont(ofSize: 12.5)
                    let runFontSize = runFont.pointSize
                    let runDescender = abs(runFont.descender)

                    let uStyle = NSUnderlineStyle(rawValue: rawUnderline)
                    let thicknessScale: CGFloat = uStyle.contains(.thick) ? 1.45 : (isLink && rawUnderline == 0 ? 0.85 : 1.0)
                    let thickness = max(1.15, min(1.85, runFontSize * 0.09)) * thicknessScale
                    let desiredOffset = max(runDescender * 0.78, runFontSize * 0.26)
                    let underlineY = min(lineRect.maxY - thickness - 0.15, baselineY + desiredOffset)

                    let subGlyphs = NSIntersectionRange(
                        self.glyphRange(forCharacterRange: effectiveCharRange, actualCharacterRange: nil),
                        clippedGlyphRange
                    )
                    guard subGlyphs.length > 0 else { return }
                    let rect = self.boundingRect(forGlyphRange: subGlyphs, in: container)
                    guard rect.width > 0.5 else { return }

                    let drawColor = (attrs[.underlineColor] as? NSColor)
                        ?? (attrs[.foregroundColor] as? NSColor)
                        ?? NSColor.labelColor
                    NSGraphicsContext.saveGraphicsState()
                    drawColor.setFill()
                    let bar = NSRect(x: origin.x + rect.minX, y: origin.y + underlineY, width: rect.width, height: thickness)
                    NSBezierPath(rect: bar).fill()
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
    }

    private static func colorsMatch(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        if lhs == rhs { return true }
        if let l = lhs.usingColorSpace(.sRGB), let r = rhs.usingColorSpace(.sRGB) {
            return abs(l.redComponent - r.redComponent) < 0.005
                && abs(l.greenComponent - r.greenComponent) < 0.005
                && abs(l.blueComponent - r.blueComponent) < 0.005
                && abs(l.alphaComponent - r.alphaComponent) < 0.005
        }
        return lhs.cgColor == rhs.cgColor
    }

    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        let isAttributeBackground: Bool = {
            guard charRange.location != NSNotFound,
                  let storage = textStorage,
                  charRange.location < storage.length,
                  let attrColor = storage.attribute(.backgroundColor, at: charRange.location, effectiveRange: nil) as? NSColor else {
                return false
            }
            return Self.colorsMatch(attrColor, color)
        }()

        // AppKit's `super.fillBackgroundRectArray` ignores custom `color` and paints `unemphasizedSelectedContentBackgroundColor`
        // (gray) on non-firstResponder NSTextViews. Fill the selection rects directly so every block shares the exact same blue.
        if !isAttributeBackground,
           (isUsingUnifiedSelectionAppearance || isAnnotatingCitation) {
            let unifiedColor = NSColor.controlAccentColor.withAlphaComponent(0.28)
            NSGraphicsContext.saveGraphicsState()
            unifiedColor.setFill()
            for idx in 0..<rectCount {
                rectArray[idx].fill(using: .sourceOver)
            }
            NSGraphicsContext.restoreGraphicsState()
            return
        }

        guard rectCount > 0, isAttributeBackground else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        let isInlineCodeChip: Bool = {
            guard charRange.location != NSNotFound,
                  let storage = textStorage,
                  charRange.location < storage.length else { return false }
            return storage.attribute(.almaInlineCodeChip, at: charRange.location, effectiveRange: nil) != nil
        }()

        if isInlineCodeChip {
            let chipFill = Self.inlineCodeChipFillColor
            let chipStroke = Self.inlineCodeChipBorderColor
            NSGraphicsContext.saveGraphicsState()
            for idx in 0..<rectCount {
                let raw = rectArray[idx]
                let maxInset = max(0, (raw.height - 10) * 0.5)
                let dy = min(max(verticalChipInset, 1.5), maxInset)
                let pillRect = NSRect(
                    x: raw.minX + 0.25,
                    y: raw.minY + dy,
                    width: max(4, raw.width - 0.5),
                    height: max(10, raw.height - dy * 2)
                )
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                chipFill.setFill()
                path.fill()
                let strokeRect = pillRect.insetBy(dx: 0.25, dy: 0.25)
                if strokeRect.width > 2, strokeRect.height > 2 {
                    let borderPath = NSBezierPath(roundedRect: strokeRect, xRadius: 4.25, yRadius: 4.25)
                    borderPath.lineWidth = 0.65
                    chipStroke.setStroke()
                    borderPath.stroke()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            return
        }

        guard verticalChipInset > 0.25 else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        var adjusted: [NSRect] = []
        adjusted.reserveCapacity(rectCount)
        for idx in 0..<rectCount {
            var rect = rectArray[idx]
            let maxInset = max(0, (rect.height - 8) * 0.5)
            let inset = min(verticalChipInset, maxInset)
            if inset > 0.25 {
                rect = rect.insetBy(dx: 0, dy: inset)
            }
            adjusted.append(rect)
        }
        adjusted.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                super.fillBackgroundRectArray(base, count: buf.count, forCharacterRange: charRange, color: color)
            }
        }
    }
}

extension NSLayoutManager {
    /// Ensures layout for `textContainer` and returns the tight bounding rectangle occupied by
    /// rendered line fragments and any trailing empty line fragment.
    ///
    /// Unlike `usedRect(for:)`, which can report the full `containerSize.width` (up to `1e7`)
    /// when `allowsNonContiguousLayout` is enabled or when an attached `NSTextView` ends with
    /// spaces before a newline, summing line-fragment used rects always yields accurate bounds.
    func almaTightUsedRect(for textContainer: NSTextContainer) -> NSRect {
        ensureLayout(for: textContainer)
        let rawUsed = usedRect(for: textContainer)
        var union = NSRect.null
        let containerGlyphRange = glyphRange(for: textContainer)
        if containerGlyphRange.location != NSNotFound, containerGlyphRange.length > 0 {
            enumerateLineFragments(forGlyphRange: containerGlyphRange) { _, lineUsed, _, _, _ in
                union = union.union(lineUsed)
            }
        }
        let extra = extraLineFragmentUsedRect
        let minY = union.isNull ? min(0, rawUsed.minY) : min(union.minY, 0)
        let maxY = max(
            union.isNull ? 0 : union.maxY,
            max(rawUsed.maxY, extra.height > 0 ? extra.maxY : 0)
        )
        if union.isNull {
            return NSRect(x: 0, y: minY, width: 0, height: max(0, maxY - minY))
        }
        return NSRect(
            x: union.minX,
            y: minY,
            width: max(0, union.width),
            height: max(0, maxY - minY)
        )
    }
}

struct AlmaSelectableMarkdownText: NSViewRepresentable {
    let linkedMarkdown: String
    let rawFallbackText: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let color: Color
    var textAlignment: TextAlignment = .leading
    var isHeading: Bool = false
    var role: MarkdownTextRole? = nil
    var typography: MarkdownTypographyStyle? = nil
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    let onOpenURL: (URL) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownRowIndex) private var rowIndex

    final class SelectableTextView: NSTextView, AlmaScrollGatedCursorTarget, AlmaMarkdownCopyActionResponder {
        weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator? {
            didSet {
                if oldValue !== selectionCoordinator {
                    oldValue?.unregisterTextView(self)
                    selectionCoordinator?.registerTextView(self)
                }
            }
        }
        var onOpenURL: ((URL) -> Void)?
        var documentRowIndex: Int?
        var mountGeneration: Int = 0
        var explicitRowCharOffset: Int?
        var tableCellID: String?
        var markdownHeadingLevel: Int?
        var needsDeferredSelectionSync = false
        var isDeferredSyncDispatched = false
        var isDraggingSelection = false
        var isUpdatingFromSwiftUI = false
        var lastAppliedSignature: Coordinator.RenderSignature?
        var lastAppliedEnvMaxWidth: CGFloat?
        var lastAppliedPrestyledKey: MarkdownCodeNSAttributedCache.Key?
        var lastAppliedPrestyledWrapWidth: CGFloat?
        var lastAppliedCoalescedKey: MarkdownCoalescedProseKey?
        var cachedPrestyledNaturalSize: CGSize?
        var cachedPrestyledMeasuredWrapWidth: CGFloat?
        var lastLaidOutWidth: CGFloat?
        var proseDecorationFlags: MarkdownProseDecorationFlags = []
        var blockquoteStripeSpans: [MarkdownBlockquoteStripeSpan] = []
        var isUsingUnifiedSelectionAppearance = false
        var prestyledLineBackgrounds: [NSColor?] = [] {
            didSet {
                if oldValue != prestyledLineBackgrounds {
                    needsDisplay = true
                }
            }
        }
        private var cachedLineRanges: [NSRange] = []
        private var cachedLineRangesTextLength: Int = -1
        private var cachedLineRangesStringSnapshot: String = ""
        private var linkCursorTrackingArea: NSTrackingArea?
        private var cachedHasLinkOrCursorAttributes = false
        private var needsCursorRefreshAfterScroll = false
        private var needsTrackingAreaRefreshAfterScroll = false
        private var isRegisteredForScrollGate = false
        let markdownLayoutManager = MarkdownBackgroundLayoutManager()
        var isPublishScheduled = false
        private var citationHighlightTask: Task<Void, Never>?

        func clearCitationHighlight() {
            citationHighlightTask?.cancel()
            citationHighlightTask = nil
            if markdownLayoutManager.citationHighlightRange != nil || markdownLayoutManager.citationHighlightAlpha > 0 {
                markdownLayoutManager.citationHighlightRange = nil
                markdownLayoutManager.citationHighlightAlpha = 0
                needsDisplay = true
            }
        }

        func boundingRectInView(forCharacterRange charRange: NSRange) -> NSRect? {
            guard let storage = textStorage,
                  charRange.location != NSNotFound,
                  charRange.length > 0,
                  charRange.location < storage.length,
                  let textContainer else { return nil }
            let clampedLen = min(charRange.length, storage.length - charRange.location)
            let safeRange = NSRange(location: charRange.location, length: clampedLen)
            markdownLayoutManager.ensureLayout(for: textContainer)
            let glyphRange = markdownLayoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return nil }
            let rect = markdownLayoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        }

        func flashCitationHighlight(range: NSRange) {
            guard let storage = textStorage,
                  range.location != NSNotFound,
                  range.length > 0,
                  range.location < storage.length else { return }
            let clampedLen = min(range.length, storage.length - range.location)
            let safeRange = NSRange(location: range.location, length: clampedLen)
            citationHighlightTask?.cancel()
            markdownLayoutManager.citationHighlightRange = safeRange
            markdownLayoutManager.citationHighlightAlpha = 1.0
            needsDisplay = true
            citationHighlightTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1350))
                guard !Task.isCancelled else { return }
                let steps = 10
                for step in 1...steps {
                    try? await Task.sleep(for: .milliseconds(35))
                    guard !Task.isCancelled, let self else { return }
                    self.markdownLayoutManager.citationHighlightAlpha = max(0, 1.0 - CGFloat(step) / CGFloat(steps))
                    self.needsDisplay = true
                }
                self?.clearCitationHighlight()
            }
        }

        func clearCachedLineRanges() {
            cachedLineRanges.removeAll(keepingCapacity: false)
            cachedLineRangesTextLength = -1
            cachedLineRangesStringSnapshot = ""
        }

        override init(frame frameRect: NSRect = .zero) {
            let textStorage = NSTextStorage()
            markdownLayoutManager.allowsNonContiguousLayout = true
            textStorage.addLayoutManager(markdownLayoutManager)
            let width = frameRect.width > 0 ? frameRect.width : 400
            let textContainer = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            textContainer.widthTracksTextView = true
            textContainer.lineFragmentPadding = 0
            markdownLayoutManager.addTextContainer(textContainer)
            super.init(frame: frameRect, textContainer: textContainer)
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func scroll(_ point: NSPoint) {
            guard !isUpdatingFromSwiftUI, isDraggingSelection else {
                return
            }
            super.scroll(point)
        }

        override func scrollToVisible(_ rect: NSRect) -> Bool {
            guard !isUpdatingFromSwiftUI, isDraggingSelection else {
                return false
            }
            return super.scrollToVisible(rect)
        }

        override func scrollRangeToVisible(_ range: NSRange) {
            guard !isUpdatingFromSwiftUI, isDraggingSelection else {
                return
            }
            super.scrollRangeToVisible(range)
        }

        func applyUnifiedSelectionAppearance(_ unified: Bool) {
            markdownLayoutManager.isUsingUnifiedSelectionAppearance = unified
            guard isUsingUnifiedSelectionAppearance != unified else { return }
            isUsingUnifiedSelectionAppearance = unified
            if unified {
                selectedTextAttributes = [
                    .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.28),
                ]
            } else {
                selectedTextAttributes = [
                    .backgroundColor: NSColor.selectedTextBackgroundColor,
                ]
            }
            needsDisplay = true
        }

        private func resolvedPrestyledLineRanges(for nsText: NSString) -> [NSRange] {
            let currentStr = string
            if cachedLineRangesTextLength == nsText.length,
               cachedLineRangesStringSnapshot == currentStr {
                return cachedLineRanges
            }
            var ranges: [NSRange] = []
            ranges.reserveCapacity(min(prestyledLineBackgrounds.count, 512))
            var charLocation = 0
            while charLocation < nsText.length && ranges.count < prestyledLineBackgrounds.count {
                let lineRange = nsText.lineRange(for: NSRange(location: charLocation, length: 0))
                ranges.append(lineRange)
                let nextLocation = lineRange.location + lineRange.length
                if nextLocation <= charLocation { break }
                charLocation = nextLocation
            }
            cachedLineRanges = ranges
            cachedLineRangesTextLength = nsText.length
            cachedLineRangesStringSnapshot = currentStr
            return ranges
        }

        override func drawBackground(in rect: NSRect) {
            markdownLayoutManager.isAnnotatingCitation = selectionCoordinator?.isAnnotatingCitation ?? false
            if !proseDecorationFlags.isEmpty,
               let textStorage,
               textStorage.length > 0,
               let layoutManager,
               let textContainer {
                var containerRect = rect
                containerRect.origin.x -= textContainerOrigin.x
                containerRect.origin.y -= textContainerOrigin.y
                let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
                if visibleGlyphRange.location != NSNotFound {
                    let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)
                    if visibleCharRange.location != NSNotFound && visibleCharRange.length > 0 {
                        drawCoalescedDecorations(
                            in: rect,
                            visibleCharRange: visibleCharRange,
                            textStorage: textStorage,
                            layoutManager: layoutManager,
                            textContainer: textContainer
                        )
                    }
                }
            }
            if !prestyledLineBackgrounds.isEmpty,
               let layoutManager,
               let textContainer {
                let nsText = string as NSString
                if nsText.length > 0 {
                    var containerRect = rect
                    containerRect.origin.x -= textContainerOrigin.x
                    containerRect.origin.y -= textContainerOrigin.y
                    let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
                    if visibleGlyphRange.location != NSNotFound {
                        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)
                        if visibleCharRange.location != NSNotFound {
                            let visibleStart = visibleCharRange.location
                            let visibleEnd = visibleCharRange.location + visibleCharRange.length
                            let lineRanges = resolvedPrestyledLineRanges(for: nsText)
                            if !lineRanges.isEmpty {
                                // Binary-search first line whose end >= visibleStart.
                                var lo = 0
                                var hi = lineRanges.count - 1
                                var firstLine = lineRanges.count
                                while lo <= hi {
                                    let mid = (lo + hi) / 2
                                    let r = lineRanges[mid]
                                    if r.location + r.length > visibleStart {
                                        firstLine = mid
                                        hi = mid - 1
                                    } else {
                                        lo = mid + 1
                                    }
                                }
                                if firstLine < lineRanges.count {
                                    NSGraphicsContext.saveGraphicsState()
                                    for lineIndex in firstLine..<min(lineRanges.count, prestyledLineBackgrounds.count) {
                                        let lineRange = lineRanges[lineIndex]
                                        if lineRange.location > visibleEnd { break }
                                        guard let bg = prestyledLineBackgrounds[lineIndex] else { continue }
                                        let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
                                        if glyphRange.length > 0 {
                                            var lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                                            lineRect.origin.y += textContainerOrigin.y
                                            if lineRect.minY > rect.maxY { break }
                                            let band = NSRect(x: rect.minX, y: lineRect.minY, width: rect.width, height: lineRect.height)
                                            if band.intersects(rect) {
                                                bg.setFill()
                                                band.fill(using: .sourceOver)
                                            }
                                        }
                                    }
                                    NSGraphicsContext.restoreGraphicsState()
                                }
                            }
                        }
                    }
                }
            }
            super.drawBackground(in: rect)
        }

        func scheduleDeferredSelectionSync() {
            needsDeferredSelectionSync = true
        }

        private func flushDeferredSelectionSyncIfReady() {
            guard needsDeferredSelectionSync, window != nil, !bounds.isEmpty else { return }
            guard !isDeferredSyncDispatched else { return }
            isDeferredSyncDispatched = true
            let capturedGen = mountGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isDeferredSyncDispatched = false
                guard self.mountGeneration == capturedGen,
                      self.needsDeferredSelectionSync,
                      self.window != nil,
                      !self.bounds.isEmpty else {
                    return
                }
                self.needsDeferredSelectionSync = false
                self.selectionCoordinator?.syncSelectionToNewlyMountedTextView(self)
            }
        }

        private func registerForScrollGateCursorRefresh() {
            guard !isRegisteredForScrollGate else { return }
            isRegisteredForScrollGate = true
            AlmaScrollInteractionGate.registerGlobalCursorTarget(self)
        }

        // Unregistration happens deterministically in viewDidMoveToWindow (window == nil), Pool.resetCommonState,
        // and scrollGateDidSettleCursorRefresh; WeakCursorTargetTable holds a weak reference for off-window deinit.
        fileprivate func unregisterFromScrollGateCursorRefresh() {
            needsCursorRefreshAfterScroll = false
            needsTrackingAreaRefreshAfterScroll = false
            if isRegisteredForScrollGate {
                isRegisteredForScrollGate = false
                AlmaScrollInteractionGate.unregisterGlobalCursorTarget(self)
            }
        }

        fileprivate func clearLinkCursorTrackingAreaForPoolReset() {
            if let existing = linkCursorTrackingArea {
                removeTrackingArea(existing)
                linkCursorTrackingArea = nil
            }
        }

        func scrollGateDidSettleCursorRefresh() {
            let shouldUpdateTracking = needsTrackingAreaRefreshAfterScroll
            let shouldResetCursorRects = needsCursorRefreshAfterScroll
            unregisterFromScrollGateCursorRefresh()
            guard window != nil, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            if shouldUpdateTracking {
                updateTrackingAreas()
            }
            if shouldResetCursorRects {
                window?.invalidateCursorRects(for: self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            flushDeferredSelectionSyncIfReady()
            guard window != nil else {
                unregisterFromScrollGateCursorRefresh()
                return
            }
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                needsCursorRefreshAfterScroll = true
                if cachedHasLinkOrCursorAttributes != (linkCursorTrackingArea != nil) {
                    needsTrackingAreaRefreshAfterScroll = true
                }
                registerForScrollGateCursorRefresh()
            } else {
                let needsTracking = needsTrackingAreaRefreshAfterScroll
                    || (cachedHasLinkOrCursorAttributes != (linkCursorTrackingArea != nil))
                unregisterFromScrollGateCursorRefresh()
                if needsTracking {
                    updateTrackingAreas()
                }
                window?.invalidateCursorRects(for: self)
            }
        }

        override func layout() {
            super.layout()
            flushDeferredSelectionSyncIfReady()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let widthChanged = abs(bounds.width - newSize.width) > 0.5
            super.setFrameSize(newSize)
            if widthChanged,
               newSize.width > 1,
               let textContainer,
               textContainer.widthTracksTextView {
                let targetContainerWidth = max(1, newSize.width - textContainerInset.width * 2)
                if let prev = lastLaidOutWidth, abs(prev - targetContainerWidth) <= 0.5 {
                    flushDeferredSelectionSyncIfReady()
                    return
                }
                textContainer.containerSize = NSSize(
                    width: targetContainerWidth,
                    height: .greatestFiniteMagnitude
                )
                lastLaidOutWidth = targetContainerWidth
                if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                    if window != nil {
                        needsCursorRefreshAfterScroll = true
                        registerForScrollGateCursorRefresh()
                    }
                } else {
                    window?.invalidateCursorRects(for: self)
                }
                needsDisplay = true
            }
            flushDeferredSelectionSyncIfReady()
        }

        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
               let enclosing = enclosingScrollView,
               enclosing.enclosingScrollView != nil,
               let docView = enclosing.documentView,
               (!enclosing.hasVerticalScroller || docView.bounds.height <= enclosing.contentView.bounds.height + 1.0),
               docView.bounds.width > enclosing.contentView.bounds.width + 1.0,
               let target = enclosing.nextResponder {
                target.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
        }

        /// Subtracts `holes` from `rect` into non-overlapping rectangles so `.iBeam` and `.pointingHand` cursor rects never overlap.
        nonisolated static func subtractingRects(_ holes: [NSRect], from rect: NSRect) -> [NSRect] {
            guard !rect.isNull, !rect.isEmpty else { return [] }
            var pieces: [NSRect] = [rect]
            for hole in holes {
                let clippedHole = hole.intersection(rect)
                guard !clippedHole.isNull, clippedHole.width > 0.01, clippedHole.height > 0.01 else { continue }
                var next: [NSRect] = []
                next.reserveCapacity(pieces.count + 3)
                for piece in pieces {
                    let cut = piece.intersection(clippedHole)
                    if cut.isNull || cut.width <= 0.01 || cut.height <= 0.01 {
                        next.append(piece)
                        continue
                    }
                    let topH = cut.minY - piece.minY
                    if topH > 0.01 {
                        next.append(NSRect(x: piece.minX, y: piece.minY, width: piece.width, height: topH))
                    }
                    let bottomH = piece.maxY - cut.maxY
                    if bottomH > 0.01 {
                        next.append(NSRect(x: piece.minX, y: cut.maxY, width: piece.width, height: bottomH))
                    }
                    let leftW = cut.minX - piece.minX
                    if leftW > 0.01 {
                        next.append(NSRect(x: piece.minX, y: cut.minY, width: leftW, height: cut.height))
                    }
                    let rightW = piece.maxX - cut.maxX
                    if rightW > 0.01 {
                        next.append(NSRect(x: cut.maxX, y: cut.minY, width: rightW, height: cut.height))
                    }
                }
                pieces = next
                if pieces.count > 512 {
                    break
                }
            }
            return pieces
        }

        static func visibleLinkCursorEntries(
            in rect: NSRect,
            textStorage: NSTextStorage,
            layoutManager: NSLayoutManager,
            textContainer: NSTextContainer,
            textContainerOrigin: NSPoint,
            defaultLinkCursor: NSCursor = .pointingHand
        ) -> [(rect: NSRect, cursor: NSCursor)] {
            guard textStorage.length > 0, !rect.isNull, !rect.isEmpty else { return [] }
            let containerRect = rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
            let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
            guard visibleGlyphs.location != NSNotFound, visibleGlyphs.length > 0 else { return [] }
            let visibleChars = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
            guard visibleChars.location != NSNotFound, visibleChars.length > 0 else { return [] }

            let nsText = textStorage.string as NSString
            var entries: [(rect: NSRect, cursor: NSCursor)] = []
            textStorage.enumerateAttributes(in: visibleChars, options: []) { attrs, subRange, _ in
                let explicitCursor = attrs[.cursor] as? NSCursor
                let hasLink = attrs[.link] != nil
                guard let cursor = explicitCursor ?? (hasLink ? defaultLinkCursor : nil) else { return }

                var trimmedRange = subRange
                while trimmedRange.length > 0 {
                    let ch = nsText.character(at: trimmedRange.location + trimmedRange.length - 1)
                    if ch == 0x0A || ch == 0x0D {
                        trimmedRange.length -= 1
                    } else {
                        break
                    }
                }
                guard trimmedRange.length > 0 else { return }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: trimmedRange, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return }

                layoutManager.enumerateEnclosingRects(
                    forGlyphRange: glyphRange,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: textContainer
                ) { enclosingRect, _ in
                    let inView = enclosingRect
                        .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
                        .intersection(rect)
                    if !inView.isNull, inView.width > 0.5, inView.height > 0.5 {
                        entries.append((rect: inView, cursor: cursor))
                    }
                }
            }
            return entries
        }

        func invalidateLinkCursorState(knownHasLinks: Bool? = nil) {
            let hasLinks: Bool
            if let knownHasLinks {
                hasLinks = knownHasLinks
            } else {
                var found = false
                if let storage = textStorage, storage.length > 0 {
                    let full = NSRange(location: 0, length: storage.length)
                    storage.enumerateAttributes(in: full, options: []) { attrs, _, stop in
                        if attrs[.link] != nil || attrs[.cursor] != nil {
                            found = true
                            stop.pointee = true
                        }
                    }
                }
                hasLinks = found
            }
            let trackingChanged = hasLinks != cachedHasLinkOrCursorAttributes
            if trackingChanged {
                cachedHasLinkOrCursorAttributes = hasLinks
            }
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                if window != nil {
                    if trackingChanged {
                        needsTrackingAreaRefreshAfterScroll = true
                    }
                    needsCursorRefreshAfterScroll = true
                    registerForScrollGateCursorRefresh()
                } else if trackingChanged {
                    needsTrackingAreaRefreshAfterScroll = true
                    needsCursorRefreshAfterScroll = true
                }
                return
            }
            if trackingChanged {
                updateTrackingAreas()
            }
            window?.invalidateCursorRects(for: self)
        }

        func resolvedLinkCursor(at viewPoint: NSPoint) -> NSCursor? {
            guard bounds.contains(viewPoint),
                  let layoutManager,
                  let textContainer,
                  let storage = textStorage,
                  storage.length > 0 else {
                return nil
            }
            let containerPt = NSPoint(
                x: viewPoint.x - textContainerOrigin.x,
                y: viewPoint.y - textContainerOrigin.y
            )
            let visibleContainer = visibleRect.intersection(bounds).offsetBy(
                dx: -textContainerOrigin.x,
                dy: -textContainerOrigin.y
            )
            if !visibleContainer.isNull, !visibleContainer.isEmpty {
                _ = layoutManager.glyphRange(forBoundingRect: visibleContainer, in: textContainer)
            }
            guard layoutManager.numberOfGlyphs > 0 else { return nil }

            var fraction: CGFloat = 0
            let glyphIdx = layoutManager.glyphIndex(
                for: containerPt,
                in: textContainer,
                fractionOfDistanceThroughGlyph: &fraction
            )
            guard glyphIdx < layoutManager.numberOfGlyphs else { return nil }
            let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
            guard charIdx < storage.length else { return nil }

            var effectiveRange = NSRange(location: NSNotFound, length: 0)
            let attrs = storage.attributes(at: charIdx, effectiveRange: &effectiveRange)
            let explicitCursor = attrs[.cursor] as? NSCursor
            let hasLink = attrs[.link] != nil
            guard let cursor = explicitCursor ?? (hasLink ? NSCursor.pointingHand : nil) else {
                return nil
            }

            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyphIdx, length: 1),
                in: textContainer
            )
            if glyphRect.contains(containerPt) {
                return cursor
            }

            var trimmedRange = effectiveRange
            let nsText = storage.string as NSString
            while trimmedRange.length > 0 {
                let ch = nsText.character(at: trimmedRange.location + trimmedRange.length - 1)
                if ch == 0x0A || ch == 0x0D {
                    trimmedRange.length -= 1
                } else {
                    break
                }
            }
            guard trimmedRange.length > 0 else { return nil }
            let runGlyphs = layoutManager.glyphRange(forCharacterRange: trimmedRange, actualCharacterRange: nil)
            guard runGlyphs.location != NSNotFound, runGlyphs.length > 0 else { return nil }
            var matched = false
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: runGlyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainer
            ) { enclosingRect, stop in
                if enclosingRect.contains(containerPt) {
                    matched = true
                    stop.pointee = true
                }
            }
            return matched ? cursor : nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard cachedHasLinkOrCursorAttributes || linkCursorTrackingArea != nil else {
                return
            }
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                if window != nil {
                    needsTrackingAreaRefreshAfterScroll = true
                    registerForScrollGateCursorRefresh()
                }
                return
            }
            if let existing = linkCursorTrackingArea {
                removeTrackingArea(existing)
                linkCursorTrackingArea = nil
            }
            guard cachedHasLinkOrCursorAttributes else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            linkCursorTrackingArea = area
        }

        func cursorRectAssignments(in visible: NSRect) -> [(rect: NSRect, cursor: NSCursor)] {
            guard !visible.isNull, !visible.isEmpty else { return [] }
            guard cachedHasLinkOrCursorAttributes, let textStorage, let layoutManager, let textContainer else {
                return [(rect: visible, cursor: .iBeam)]
            }
            let linkEntries = Self.visibleLinkCursorEntries(
                in: visible,
                textStorage: textStorage,
                layoutManager: layoutManager,
                textContainer: textContainer,
                textContainerOrigin: textContainerOrigin
            )
            if linkEntries.isEmpty {
                return [(rect: visible, cursor: .iBeam)]
            }
            var assignments: [(rect: NSRect, cursor: NSCursor)] = []
            for rect in Self.subtractingRects(linkEntries.map(\.rect), from: visible) {
                assignments.append((rect: rect, cursor: .iBeam))
            }
            assignments.append(contentsOf: linkEntries)
            return assignments
        }

        override func resetCursorRects() {
            discardCursorRects()
            if AlmaScrollInteractionGate.isAnyTimelineScrolling {
                needsCursorRefreshAfterScroll = true
                registerForScrollGateCursorRefresh()
                return
            }
            let visible = visibleRect.intersection(bounds)
            for entry in cursorRectAssignments(in: visible) {
                addCursorRect(entry.rect, cursor: entry.cursor)
            }
        }

        private func isFrontmostHitView(forWindowPoint windowPoint: NSPoint) -> Bool {
            guard let window, let contentView = window.contentView else { return false }
            guard let hit = contentView.hitTest(windowPoint) else { return false }
            return hit === self || hit.isDescendant(of: self)
        }

        override func cursorUpdate(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            let pt = convert(event.locationInWindow, from: nil)
            let visible = visibleRect.intersection(bounds)
            guard visible.contains(pt), isFrontmostHitView(forWindowPoint: event.locationInWindow) else {
                super.cursorUpdate(with: event)
                return
            }
            if let cursor = resolvedLinkCursor(at: pt) {
                cursor.set()
            } else {
                NSCursor.iBeam.set()
            }
        }

        override func mouseMoved(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            super.mouseMoved(with: event)
            let pt = convert(event.locationInWindow, from: nil)
            let visible = visibleRect.intersection(bounds)
            guard visible.contains(pt), isFrontmostHitView(forWindowPoint: event.locationInWindow) else {
                return
            }
            if let cursor = resolvedLinkCursor(at: pt) {
                cursor.set()
            } else {
                NSCursor.iBeam.set()
            }
        }

        override func mouseExited(with event: NSEvent) {
            if AlmaScrollInteractionGate.isAnyTimelineScrolling { return }
            super.mouseExited(with: event)
            if NSCursor.current == .pointingHand,
               let window,
               !(window.contentView?.hitTest(event.locationInWindow) is SelectableTextView) {
                NSCursor.arrow.set()
            }
        }

        private func isClickOnLink(_ event: NSEvent) -> Bool {
            guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
                return false
            }
            var viewPt = convert(event.locationInWindow, from: nil)
            viewPt.x -= textContainerOrigin.x
            viewPt.y -= textContainerOrigin.y
            var fraction: CGFloat = 0
            let glyphIdx = layoutManager.glyphIndex(
                for: viewPt,
                in: textContainer,
                fractionOfDistanceThroughGlyph: &fraction
            )
            guard glyphIdx < layoutManager.numberOfGlyphs else { return false }
            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyphIdx, length: 1),
                in: textContainer
            )
            guard glyphRect.insetBy(dx: -2, dy: -2).contains(viewPt) else { return false }
            let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
            guard charIdx < storage.length else { return false }
            return storage.attribute(.link, at: charIdx, effectiveRange: nil) != nil
        }

        override func mouseDown(with event: NSEvent) {
            if let coordinator = selectionCoordinator,
               coordinator.supportsMultiBlockSelection,
               event.clickCount == 1 {
                let isShiftExtend = event.modifierFlags.contains(.shift) && coordinator.hasShiftAnchor
                if isShiftExtend || !isClickOnLink(event) {
                    coordinator.trackDragSelection(startingIn: self, initialEvent: event)
                    return
                }
            }
            isDraggingSelection = true
            defer {
                isDraggingSelection = false
                publishSelectionIfNeeded()
            }
            super.mouseDown(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            isDraggingSelection = false
            publishSelectionIfNeeded()
        }

        override func keyUp(with event: NSEvent) {
            super.keyUp(with: event)
            publishSelectionIfNeeded()
        }

        func selectedMarkdown() -> String? {
            let range = selectedRange()
            guard range.location != NSNotFound, range.length > 0, let storage = textStorage else {
                return nil
            }
            let codeLang: String? = {
                guard let key = lastAppliedPrestyledKey else { return nil }
                if key.kind == 1 { return "diff" }
                return key.lang
            }()
            let md = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
                storage,
                range: range,
                headingLevel: markdownHeadingLevel,
                codeBlockLanguage: codeLang
            )
            return md.isEmpty ? nil : md
        }

        override func copy(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                coordinator.copySelectedTextToPasteboard()
                return
            }
            super.copy(sender)
        }

        @objc func copyAsMarkdown(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                coordinator.copySelectedMarkdownToPasteboard()
                return
            }
            if let md = selectedMarkdown(), !md.isEmpty {
                AgentSnapshotClipboard.copyText(md)
                return
            }
            copy(sender)
        }

        override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            if menuItem.action == #selector(copy(_:)),
               selectionCoordinator?.hasMultiBlockSelection == true {
                return true
            }
            if menuItem.action == #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)) {
                return selectionCoordinator?.hasMultiBlockSelection == true || selectedRange().length > 0
            }
            return super.validateMenuItem(menuItem)
        }

        override func selectAll(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.supportsMultiBlockSelection {
                coordinator.selectAllBlocks(in: self)
                return
            }
            super.selectAll(sender)
            publishSelectionIfNeeded()
        }

        override func resignFirstResponder() -> Bool {
            let capturedVersion = selectionCoordinator?.selectionVersion
            let resigned = super.resignFirstResponder()
            if resigned {
                // Defer slightly so floating overlay pill button clicks fire before selection clears,
                // and verify selectionVersion didn't advance (e.g. a new selection replaced it).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard let self,
                          self.window?.firstResponder !== self,
                          let coordinator = self.selectionCoordinator,
                          coordinator.activeTextView === self,
                          coordinator.selectionVersion == capturedVersion,
                          !coordinator.isAnnotatingCitation else {
                        return
                    }
                    coordinator.clearIfActive(self)
                }
            }
            return resigned
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let baseMenu = super.menu(for: event) ?? NSMenu()
            let documentItems = selectionCoordinator?.makeDocumentContextMenuItems?() ?? []
            let hasMulti = selectionCoordinator?.hasMultiBlockSelection == true
            let range = selectedRange()
            let selectedSingle = (range.length > 0 && range.location + range.length <= (string as NSString).length)
                ? (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let hasSelection = hasMulti || !selectedSingle.isEmpty

            func appendingDocumentItems(to menu: NSMenu) -> NSMenu {
                guard !documentItems.isEmpty else { return menu }
                if !menu.items.isEmpty {
                    menu.addItem(.separator())
                }
                for item in documentItems {
                    menu.addItem(item)
                }
                return menu
            }

            func copiedBaseMenu() -> NSMenu {
                let menu = NSMenu()
                for item in baseMenu.items {
                    if let copy = item.copy() as? NSMenuItem {
                        menu.addItem(copy)
                    }
                }
                return menu
            }

            guard hasSelection else {
                guard !documentItems.isEmpty else { return baseMenu }
                return appendingDocumentItems(to: copiedBaseMenu())
            }

            var customItems: [NSMenuItem] = []
            if selectionCoordinator?.onViewerAskSelection != nil {
                let askViewerItem = NSMenuItem(
                    title: L("Ask Agent…", "向 Agent 提问…"),
                    action: #selector(handleViewerAsk(_:)),
                    keyEquivalent: ""
                )
                askViewerItem.target = self
                askViewerItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
                customItems.append(askViewerItem)
            }
            if selectionCoordinator?.onViewerQuoteSelection != nil {
                let quoteViewerItem = NSMenuItem(
                    title: L("Insert Selection into Agent Thread", "插入到 Agent 会话输入框"),
                    action: #selector(handleViewerQuote(_:)),
                    keyEquivalent: ""
                )
                quoteViewerItem.target = self
                quoteViewerItem.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
                customItems.append(quoteViewerItem)
            }
            if selectionCoordinator?.onAskSelection != nil || selectionCoordinator?.onCiteSelection != nil {
                let askItem = NSMenuItem(
                    title: L("Cite & Ask in Thread", "引用并在当前会话提问"),
                    action: #selector(handleAskInCurrentThread(_:)),
                    keyEquivalent: ""
                )
                askItem.target = self
                askItem.image = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
                customItems.append(askItem)
            }
            if selectionCoordinator?.onSideChatSelection != nil {
                let sideItem = NSMenuItem(
                    title: L("Ask in Side Chat", "Side Chat（旁聊）"),
                    action: #selector(handleAskInSideChat(_:)),
                    keyEquivalent: ""
                )
                sideItem.target = self
                sideItem.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
                customItems.append(sideItem)
            }

            func appendingBaseItemsWithCopyMarkdown(to menu: NSMenu) {
                var inserted = false
                for item in baseMenu.items {
                    if let copy = item.copy() as? NSMenuItem {
                        menu.addItem(copy)
                        if copy.action == #selector(NSText.copy(_:)) {
                            menu.addItem(AlmaMarkdownCopyUI.makeMenuItem(target: self))
                            inserted = true
                        }
                    }
                }
                if !inserted {
                    menu.insertItem(AlmaMarkdownCopyUI.makeMenuItem(target: self), at: 0)
                }
            }

            if hasMulti {
                let menu = NSMenu()
                for item in customItems { menu.addItem(item) }
                if !customItems.isEmpty { menu.addItem(.separator()) }
                let copyItem = NSMenuItem(
                    title: L("Copy", "复制"),
                    action: #selector(handleCopyMultiBlock(_:)),
                    keyEquivalent: "c"
                )
                copyItem.keyEquivalentModifierMask = .command
                copyItem.target = self
                menu.addItem(copyItem)
                menu.addItem(AlmaMarkdownCopyUI.makeMenuItem(target: self))
                return appendingDocumentItems(to: menu)
            }

            let menu = NSMenu()
            if !customItems.isEmpty {
                for item in customItems { menu.addItem(item) }
                menu.addItem(.separator())
            }
            appendingBaseItemsWithCopyMarkdown(to: menu)
            return appendingDocumentItems(to: menu)
        }

        @objc private func handleCopyMultiBlock(_ sender: Any?) {
            selectionCoordinator?.copySelectedTextToPasteboard()
        }

        @objc private func handleViewerAsk(_ sender: Any?) {
            selectionCoordinator?.triggerViewerAsk()
        }

        @objc private func handleViewerQuote(_ sender: Any?) {
            selectionCoordinator?.triggerViewerQuote()
        }

        @objc private func handleAskInCurrentThread(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                coordinator.triggerAsk()
                return
            }
            let range = selectedRange()
            let nsFull = string as NSString
            guard range.location != NSNotFound, range.length > 0, range.location + range.length <= nsFull.length else { return }
            let selected = nsFull.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return }
            if let coordinator = selectionCoordinator, coordinator.onCiteSelection != nil {
                if coordinator.activeTextView !== self || coordinator.selectedText != selected {
                    coordinator.updateSelection(
                        text: selected,
                        localRect: boundingRectForSelectedRange(range),
                        from: self
                    )
                }
                coordinator.beginCitationAnnotation()
                return
            }
            selectionCoordinator?.clearSelection()
            selectionCoordinator?.onAskSelection?(selected)
        }

        @objc private func handleAskInSideChat(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                coordinator.triggerSideChat()
                return
            }
            let range = selectedRange()
            let nsFull = string as NSString
            guard range.location != NSNotFound, range.length > 0, range.location + range.length <= nsFull.length else { return }
            let selected = nsFull.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return }
            selectionCoordinator?.clearSelection()
            selectionCoordinator?.onSideChatSelection?(selected)
        }

        func publishSelectionIfNeeded() {
            guard !isUpdatingFromSwiftUI, !isDraggingSelection else { return }
            guard !isPublishScheduled else { return }
            isPublishScheduled = true
            let capturedGen = mountGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isPublishScheduled = false
                guard self.mountGeneration == capturedGen,
                      self.window != nil,
                      !self.isUpdatingFromSwiftUI,
                      !self.isDraggingSelection else {
                    return
                }
                if self.selectionCoordinator?.hasMultiBlockSelection == true
                    || self.selectionCoordinator?.isTrackingDragSelection == true {
                    return
                }
                let range = self.selectedRange()
                let nsFull = self.string as NSString
                guard range.location != NSNotFound, range.length > 0, range.location + range.length <= nsFull.length else {
                    self.selectionCoordinator?.clearIfActive(self)
                    return
                }
                let rawSelected = nsFull.substring(with: range)
                guard !rawSelected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.selectionCoordinator?.clearIfActive(self)
                    return
                }
                let rect = self.boundingRectForSelectedRange(range)
                self.selectionCoordinator?.updateSelection(text: rawSelected, localRect: rect, from: self)
            }
        }

        /// `host`-space point that `characterIndexForInsertion(at:)` maps back to `charIndex`, plus its line rect.
        /// `trailing` anchors on the right edge of the previous glyph (selection end) instead of the left edge of the next.
        func characterBoundaryAnchor(_ charIndex: Int, trailing: Bool, in host: NSView) -> (point: CGPoint, lineRect: CGRect)? {
            guard let layoutManager, let textContainer else { return nil }
            let ns = string as NSString
            guard ns.length > 0 else { return nil }
            let idx = max(0, min(ns.length, charIndex))
            var useTrailing = idx >= ns.length || (trailing && idx > 0)
            // A boundary right after a hard line break sits at the start of the next line, not after the newline glyph.
            if useTrailing, idx < ns.length, ns.character(at: idx - 1) == 0x0A {
                useTrailing = false
            }
            let glyphCharIdx = useTrailing ? idx - 1 : idx
            layoutManager.ensureLayout(for: textContainer)
            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: NSRange(location: glyphCharIdx, length: 1),
                actualCharacterRange: nil
            )
            guard glyphRange.length > 0 else { return nil }
            let glyphRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            var lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let nudge = min(0.5, max(0, glyphRect.width / 4))
            var local = CGPoint(
                x: useTrailing ? glyphRect.maxX - nudge : glyphRect.minX + nudge,
                y: lineRect.midY
            )
            local.x += textContainerOrigin.x
            local.y += textContainerOrigin.y
            lineRect.origin.x += textContainerOrigin.x
            lineRect.origin.y += textContainerOrigin.y
            return (host.convert(local, from: self), host.convert(lineRect, from: self))
        }

        func boundingRectForSelectedRange(_ charRange: NSRange) -> CGRect {
            guard let layoutManager, let textContainer else {
                return CGRect(x: 0, y: 0, width: max(1, bounds.width), height: 18)
            }
            let nsLen = (string as NSString).length
            let safeCharRange: NSRange
            if charRange.location == NSNotFound || charRange.location > nsLen {
                safeCharRange = NSRange(location: 0, length: 0)
            } else {
                safeCharRange = NSRange(
                    location: charRange.location,
                    length: min(max(0, charRange.length), nsLen - charRange.location)
                )
            }
            if bounds.width > 0, abs(textContainer.containerSize.width - bounds.width) > 0.5 {
                textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
            }
            layoutManager.ensureLayout(for: textContainer)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: safeCharRange, actualCharacterRange: nil)
            if glyphRange.length > 0 {
                layoutManager.ensureLayout(forGlyphRange: glyphRange)
            }
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            if (rect.isEmpty || rect.width <= 0 || rect.height <= 0), glyphRange.length > 0 {
                rect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            }
            if (rect.isEmpty || rect.width <= 0 || rect.height <= 0), layoutManager.numberOfGlyphs > 0 {
                let clampedIdx = min(max(0, glyphRange.location), layoutManager.numberOfGlyphs - 1)
                rect = layoutManager.lineFragmentRect(forGlyphAt: clampedIdx, effectiveRange: nil)
            }
            if rect.isEmpty || rect.width <= 0 || rect.height <= 0 {
                let used = layoutManager.almaTightUsedRect(for: textContainer)
                rect = (used.width > 0 && used.height > 0)
                    ? used
                    : CGRect(x: 0, y: 0, width: max(1, bounds.width), height: 18)
            }
            rect.origin.x += textContainerOrigin.x
            rect.origin.y += textContainerOrigin.y
            return rect
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaSelectableMarkdownText
        var cachedSignature: RenderSignature?
        fileprivate var cachedEntry: MarkdownAttributedRenderCache.Entry?

        struct RenderSignature: Hashable {
            let linkedMarkdown: String
            let rawFallbackText: String
            let fontSize: CGFloat
            let weight: CodeFontWeight
            let color: Color
            let colorScheme: ColorScheme
            let alignmentRaw: Int
            let isHeading: Bool
            let role: MarkdownTextRole
            let typographyKey: MarkdownTypographyStyle.InlineTypographyKey
        }

        init(_ parent: AlmaSelectableMarkdownText) {
            self.parent = parent
        }

        private static func alignmentKey(_ alignment: TextAlignment) -> Int {
            switch alignment {
            case .leading: return 0
            case .center: return 1
            case .trailing: return 2
            }
        }

        func makeSignature(
            for parent: AlmaSelectableMarkdownText,
            colorScheme: ColorScheme
        ) -> (signature: RenderSignature, typography: MarkdownTypographyStyle) {
            let resolvedTypography = parent.typography ?? MarkdownTypographyStyle.current(fontSizeOverride: parent.fontSize)
            let resolvedRole = parent.role ?? (parent.isHeading ? .heading(level: 1) : .body)
            let sig = RenderSignature(
                linkedMarkdown: parent.linkedMarkdown,
                rawFallbackText: parent.rawFallbackText,
                fontSize: parent.fontSize,
                weight: CodeFontWeight.from(parent.weight),
                color: parent.color,
                colorScheme: colorScheme,
                alignmentRaw: Self.alignmentKey(parent.textAlignment),
                isHeading: parent.isHeading,
                role: resolvedRole,
                typographyKey: resolvedTypography.inlineSignatureKey(for: resolvedRole, isHeading: parent.isHeading)
            )
            return (sig, resolvedTypography)
        }

        fileprivate func renderedEntry(
            for parent: AlmaSelectableMarkdownText,
            signature: RenderSignature,
            typography: MarkdownTypographyStyle
        ) -> MarkdownAttributedRenderCache.Entry {
            if signature == cachedSignature, let cachedEntry {
                return cachedEntry
            }
            if let globalHit = MarkdownAttributedRenderCache.shared.getEntry(signature) {
                cachedSignature = signature
                cachedEntry = globalHit
                return globalHit
            }
            var hasLinks = false
            var hasLinkOrUnderline = false
            let built = Self.buildAttributedString(
                linkedMarkdown: parent.linkedMarkdown,
                rawFallbackText: parent.rawFallbackText,
                fontSize: parent.fontSize,
                weight: parent.weight,
                color: parent.color,
                textAlignment: parent.textAlignment,
                isHeading: parent.isHeading,
                role: signature.role,
                typography: typography,
                colorScheme: signature.colorScheme,
                hasLinks: &hasLinks,
                hasLinkOrUnderline: &hasLinkOrUnderline
            )
            let containsCJK = built.length > 0
                ? MarkdownBackgroundLayoutManager.containsCJKOrFullwidth(
                    in: built.string as NSString,
                    range: NSRange(location: 0, length: built.length)
                )
                : false
            let entry = MarkdownAttributedRenderCache.Entry(
                attributedString: built,
                hasLinks: hasLinks,
                hasLinkOrUnderline: hasLinkOrUnderline,
                containsCJKOrFullwidth: containsCJK
            )
            cachedSignature = signature
            cachedEntry = entry
            MarkdownAttributedRenderCache.shared.setEntry(entry, for: signature)
            return entry
        }

        func attributedString(
            for parent: AlmaSelectableMarkdownText,
            signature: RenderSignature,
            typography: MarkdownTypographyStyle
        ) -> NSAttributedString {
            renderedEntry(for: parent, signature: signature, typography: typography).attributedString
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = ExternalOpenParser.coerceURL(from: link) {
                parent.onOpenURL(url)
                return true
            }
            return link is String || link is URL
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? SelectableTextView else { return }
            tv.publishSelectionIfNeeded()
        }

        static func buildAttributedString(
            linkedMarkdown: String,
            rawFallbackText: String,
            fontSize: CGFloat,
            weight: Font.Weight,
            color: Color,
            textAlignment: TextAlignment = .leading,
            isHeading: Bool = false,
            role: MarkdownTextRole? = nil,
            typography: MarkdownTypographyStyle? = nil,
            colorScheme: ColorScheme? = nil
        ) -> NSAttributedString {
            var unusedHasLinks = false
            var unusedHasLinkOrUnderline = false
            return buildAttributedString(
                linkedMarkdown: linkedMarkdown,
                rawFallbackText: rawFallbackText,
                fontSize: fontSize,
                weight: weight,
                color: color,
                textAlignment: textAlignment,
                isHeading: isHeading,
                role: role,
                typography: typography,
                colorScheme: colorScheme,
                hasLinks: &unusedHasLinks,
                hasLinkOrUnderline: &unusedHasLinkOrUnderline
            )
        }

        static func buildAttributedString(
            linkedMarkdown: String,
            rawFallbackText: String,
            fontSize: CGFloat,
            weight: Font.Weight,
            color: Color,
            textAlignment: TextAlignment = .leading,
            isHeading: Bool = false,
            role: MarkdownTextRole? = nil,
            typography: MarkdownTypographyStyle? = nil,
            colorScheme: ColorScheme? = nil,
            hasLinks: inout Bool,
            hasLinkOrUnderline: inout Bool,
            isStreaming: Bool = false
        ) -> NSAttributedString {
            let resolvedTypography = typography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
            let resolvedRole = role ?? (isHeading ? .heading(level: 1) : .body)
            let basePresentation = resolvedTypography.resolveRunPresentation(
                pointSize: fontSize,
                requestedWeight: weight,
                style: MarkdownInlineSpanStyle(),
                role: resolvedRole,
                isHeading: isHeading
            )
            let baseFont = basePresentation.font as NSFont
            let effectiveLineSpacing = max(0, resolvedTypography.lineSpacing)
            let halfSpacing = effectiveLineSpacing * 0.5
            let baseLineHeight = MarkdownAttributedMeasurer.defaultLineHeight(for: baseFont)

            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = 0
            paragraphStyle.minimumLineHeight = baseLineHeight + effectiveLineSpacing
            paragraphStyle.alignment = switch textAlignment {
            case .leading: .left
            case .center: .center
            case .trailing: .right
            }

            let baseNSColor = resolvedTypography.resolvedNSColor(
                for: MarkdownInlineSpanStyle(),
                blockRole: resolvedRole,
                isHeading: isHeading,
                baseColor: color,
                colorScheme: colorScheme
            )

            let runs = MarkdownInlineRichParser.parse(linkedMarkdown, isStreaming: isStreaming)
            guard !runs.isEmpty else {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: baseNSColor,
                    .paragraphStyle: paragraphStyle,
                ]
                if basePresentation.needsFauxBold {
                    attrs[.strokeWidth] = NSNumber(value: Double(resolvedTypography.fauxBoldStrokeWidthPercent))
                    attrs[.strokeColor] = baseNSColor
                }
                if halfSpacing > 0.001 {
                    attrs[.baselineOffset] = halfSpacing
                }
                return NSAttributedString(string: rawFallbackText, attributes: attrs)
            }

            let output = NSMutableAttributedString()
            for run in runs {
                let presentation = resolvedTypography.resolveRunPresentation(
                    pointSize: fontSize,
                    requestedWeight: weight,
                    style: run.style,
                    role: resolvedRole,
                    isHeading: isHeading
                )
                let runFont = presentation.font as NSFont
                let runColor = resolvedTypography.resolvedNSColor(
                    for: run.style,
                    blockRole: resolvedRole,
                    isHeading: isHeading,
                    baseColor: color,
                    colorScheme: colorScheme
                )
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: runFont,
                    .foregroundColor: runColor,
                    .paragraphStyle: paragraphStyle,
                ]

                if run.style.isUnderline {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[.underlineColor] = runColor
                    hasLinkOrUnderline = true
                }
                if presentation.needsFauxBold {
                    attrs[.strokeWidth] = NSNumber(value: Double(resolvedTypography.fauxBoldStrokeWidthPercent))
                    attrs[.strokeColor] = runColor
                }
                if run.style.isStrikethrough {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                var totalBaseline = halfSpacing
                if run.style.baselineMode != .normal {
                    let effectiveSize = resolvedTypography.scaledPointSize(fontSize)
                    let scriptOffset = run.style.baselineMode == .superscript ? effectiveSize * 0.34 : -effectiveSize * 0.18
                    totalBaseline += scriptOffset
                }
                if abs(totalBaseline) > 0.001 {
                    attrs[.baselineOffset] = totalBaseline
                }
                if run.style.isCode || run.style.isKbd {
                    attrs[.almaInlineCodeSemantic] = NSNumber(value: true)
                }
                if run.style.isHighlight {
                    attrs[.backgroundColor] = MarkdownTypographyStyle.highlightBackgroundNS
                } else if (run.style.isCode || run.style.isKbd), run.style.link == nil {
                    attrs[.backgroundColor] = Palette.chip
                    attrs[.almaInlineCodeChip] = NSNumber(value: true)
                }
                if let link = run.style.link {
                    attrs[.link] = link
                    attrs[.cursor] = NSCursor.pointingHand
                    hasLinks = true
                    hasLinkOrUnderline = true
                }

                output.append(NSAttributedString(string: run.text, attributes: attrs))
            }
            return output
        }

        static func nsFontWeight(_ weight: Font.Weight) -> NSFont.Weight {
            CodeFontWeight.from(weight).nsWeight
        }
    }

    @MainActor
    enum Pool {
        static let maxInlineViews = 160
        static let maxPrestyledViews = 64

        @MainActor
        private final class Storage: RenderCacheTrimmable, @unchecked Sendable {
            static let shared = Storage()

            var inlineViews: [SelectableTextView] = []
            var prestyledViews: [SelectableTextView] = []
            nonisolated(unsafe) private var didHideObserver: NSObjectProtocol?

            private init() {
                RenderCacheRegistry.shared.register(
                    target: self,
                    clearOnMainActor: true,
                    appearanceSensitive: false
                )
                didHideObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didHideNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clear()
                    }
                }
            }

            nonisolated func trim(toByteFraction fraction: Double) {
                guard fraction < 1.0 else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self.clear()
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.clear()
                        }
                    }
                }
            }

            func clear() {
                for tv in inlineViews {
                    tv.layer?.contents = nil
                }
                for tv in prestyledViews {
                    tv.layer?.contents = nil
                }
                inlineViews.removeAll(keepingCapacity: false)
                prestyledViews.removeAll(keepingCapacity: false)
            }
        }

        static var inlineCount: Int { Storage.shared.inlineViews.count }
        static var prestyledCount: Int { Storage.shared.prestyledViews.count }

        static func acquireInline() -> SelectableTextView {
            if let tv = Storage.shared.inlineViews.popLast() {
                return tv
            }
            let tv = SelectableTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.clipsToBounds = true
            tv.drawsBackground = false
            tv.isRichText = true
            tv.importsGraphics = false
            tv.displaysLinkToolTips = true
            tv.textContainerInset = .zero
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = true
            tv.isVerticallyResizable = false
            tv.isHorizontallyResizable = false
            tv.linkTextAttributes = [
                .foregroundColor: Palette.accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
            return tv
        }

        static func releaseInline(_ tv: SelectableTextView) {
            resetCommonState(tv)
            if Storage.shared.inlineViews.count < maxInlineViews {
                Storage.shared.inlineViews.append(tv)
            }
        }

        static func acquirePrestyled() -> SelectableTextView {
            if let tv = Storage.shared.prestyledViews.popLast() {
                return tv
            }
            let tv = SelectableTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.clipsToBounds = true
            tv.drawsBackground = false
            tv.isRichText = true
            tv.importsGraphics = false
            tv.displaysLinkToolTips = true
            tv.markdownLayoutManager.allowsNonContiguousLayout = false
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            tv.isVerticallyResizable = false
            tv.isHorizontallyResizable = false
            return tv
        }

        static func releasePrestyled(_ tv: SelectableTextView) {
            resetCommonState(tv)
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            if Storage.shared.prestyledViews.count < maxPrestyledViews {
                Storage.shared.prestyledViews.append(tv)
            }
        }

        @discardableResult
        static func prewarmOneInlineIfNeeded(targetCount: Int) -> Bool {
            let clamped = min(maxInlineViews, max(0, targetCount))
            guard Storage.shared.inlineViews.count < clamped else { return false }
            let tv = SelectableTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.clipsToBounds = true
            tv.drawsBackground = false
            tv.isRichText = true
            tv.importsGraphics = false
            tv.displaysLinkToolTips = true
            tv.textContainerInset = .zero
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = true
            tv.isVerticallyResizable = false
            tv.isHorizontallyResizable = false
            tv.linkTextAttributes = [
                .foregroundColor: Palette.accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
            Storage.shared.inlineViews.append(tv)
            return true
        }

        @discardableResult
        static func prewarmOnePrestyledIfNeeded(targetCount: Int) -> Bool {
            let clamped = min(maxPrestyledViews, max(0, targetCount))
            guard Storage.shared.prestyledViews.count < clamped else { return false }
            let tv = SelectableTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.clipsToBounds = true
            tv.drawsBackground = false
            tv.isRichText = true
            tv.importsGraphics = false
            tv.displaysLinkToolTips = true
            tv.markdownLayoutManager.allowsNonContiguousLayout = false
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            tv.isVerticallyResizable = false
            tv.isHorizontallyResizable = false
            Storage.shared.prestyledViews.append(tv)
            return true
        }

        static func clear() {
            Storage.shared.clear()
        }

        private static func resetCommonState(_ tv: SelectableTextView) {
            tv.selectionCoordinator?.handleTextViewDismantled(tv)
            tv.selectionCoordinator = nil
            tv.documentRowIndex = nil
            tv.explicitRowCharOffset = nil
            tv.tableCellID = nil
            tv.markdownHeadingLevel = nil
            tv.needsDeferredSelectionSync = false
            tv.isDeferredSyncDispatched = false
            tv.isPublishScheduled = false
            tv.mountGeneration &+= 1
            tv.delegate = nil
            tv.onOpenURL = nil
            tv.isDraggingSelection = false
            tv.isUpdatingFromSwiftUI = true
            tv.applyUnifiedSelectionAppearance(false)
            if tv.selectedRange() != NSRange(location: 0, length: 0) {
                tv.setSelectedRange(NSRange(location: 0, length: 0))
            }
            tv.prestyledLineBackgrounds = []
            tv.proseDecorationFlags = []
            tv.blockquoteStripeSpans = []
            tv.clearCachedLineRanges()
            tv.clearCitationHighlight()
            tv.markdownLayoutManager.isAnnotatingCitation = false
            tv.markdownLayoutManager.verticalChipInset = 0
            tv.markdownLayoutManager.hasLinkOrUnderline = true
            tv.markdownLayoutManager.containsCJKOrFullwidth = true
            tv.markdownLayoutManager.mayContainCJKUnderlineOrLink = true
            if (tv.textStorage?.length ?? 0) > 0 {
                tv.textStorage?.setAttributedString(NSAttributedString())
            }
            tv.clearLinkCursorTrackingAreaForPoolReset()
            tv.invalidateLinkCursorState(knownHasLinks: false)
            tv.unregisterFromScrollGateCursorRefresh()
            tv.frame = .zero
            tv.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
            tv.lastAppliedSignature = nil
            tv.lastAppliedEnvMaxWidth = nil
            tv.lastAppliedPrestyledKey = nil
            tv.lastAppliedPrestyledWrapWidth = nil
            tv.lastAppliedCoalescedKey = nil
            tv.cachedPrestyledNaturalSize = nil
            tv.cachedPrestyledMeasuredWrapWidth = nil
            tv.lastLaidOutWidth = nil
            tv.isUpdatingFromSwiftUI = false
            tv.layer?.contents = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SelectableTextView {
        let tv = Pool.acquireInline()
        tv.delegate = context.coordinator
        tv.documentRowIndex = rowIndex
        tv.markdownHeadingLevel = resolvedHeadingLevel
        tv.selectionCoordinator = selectionCoordinator
        tv.onOpenURL = onOpenURL
        tv.linkTextAttributes = [
            .foregroundColor: Palette.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        let (sig, resolvedTypography) = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        let rendered = context.coordinator.renderedEntry(for: self, signature: sig, typography: resolvedTypography)
        tv.proseDecorationFlags = []
        tv.blockquoteStripeSpans = []
        tv.markdownLayoutManager.verticalChipInset = resolvedTypography.chipVerticalInset
        tv.markdownLayoutManager.hasLinkOrUnderline = rendered.hasLinkOrUnderline
        tv.markdownLayoutManager.containsCJKOrFullwidth = rendered.containsCJKOrFullwidth
        tv.markdownLayoutManager.mayContainCJKUnderlineOrLink = rendered.hasLinkOrUnderline && rendered.containsCJKOrFullwidth
        if let targetWidth = envMaxWidth.flatMap({ $0 > 1 ? $0 : nil }),
           let textContainer = tv.textContainer {
            textContainer.containerSize = NSSize(
                width: max(1, targetWidth - tv.textContainerInset.width * 2),
                height: .greatestFiniteMagnitude
            )
        }
        tv.isUpdatingFromSwiftUI = true
        tv.textStorage?.setAttributedString(rendered.attributedString)
        tv.isUpdatingFromSwiftUI = false
        tv.invalidateLinkCursorState(knownHasLinks: rendered.hasLinks)
        tv.lastAppliedSignature = sig
        tv.lastAppliedEnvMaxWidth = envMaxWidth
        tv.lastLaidOutWidth = nil
        tv.scheduleDeferredSelectionSync()
        return tv
    }

    private var resolvedHeadingLevel: Int? {
        if case let .heading(level) = role {
            return min(6, max(1, level))
        }
        return isHeading ? 1 : nil
    }

    func updateNSView(_ nsView: SelectableTextView, context: Context) {
        context.coordinator.parent = self
        nsView.documentRowIndex = rowIndex
        nsView.markdownHeadingLevel = resolvedHeadingLevel
        nsView.selectionCoordinator = selectionCoordinator
        nsView.onOpenURL = onOpenURL
        let (sig, resolvedTypography) = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        let signatureChanged = nsView.lastAppliedSignature != sig
        let insetChanged = abs(nsView.markdownLayoutManager.verticalChipInset - resolvedTypography.chipVerticalInset) > 0.1
        if insetChanged {
            nsView.markdownLayoutManager.verticalChipInset = resolvedTypography.chipVerticalInset
            nsView.needsDisplay = true
        }
        if signatureChanged {
            let rendered = context.coordinator.renderedEntry(for: self, signature: sig, typography: resolvedTypography)
            let attr = rendered.attributedString
            nsView.isUpdatingFromSwiftUI = true
            let samePlainText = (nsView.string == attr.string)
            if !samePlainText {
                nsView.clearCitationHighlight()
            }
            let prevSelection = nsView.selectedRange()
            nsView.proseDecorationFlags = []
            nsView.blockquoteStripeSpans = []
            nsView.markdownLayoutManager.hasLinkOrUnderline = rendered.hasLinkOrUnderline
            nsView.markdownLayoutManager.containsCJKOrFullwidth = rendered.containsCJKOrFullwidth
            nsView.markdownLayoutManager.mayContainCJKUnderlineOrLink = rendered.hasLinkOrUnderline && rendered.containsCJKOrFullwidth
            nsView.textStorage?.setAttributedString(attr)
            if samePlainText,
               prevSelection.location != NSNotFound,
               prevSelection.length > 0,
               prevSelection.location + prevSelection.length <= attr.length {
                nsView.setSelectedRange(prevSelection)
            } else {
                nsView.applyUnifiedSelectionAppearance(false)
                if nsView.selectedRange() != NSRange(location: 0, length: 0) {
                    nsView.setSelectedRange(NSRange(location: 0, length: 0))
                }
                nsView.selectionCoordinator?.clearIfActive(nsView)
            }
            nsView.lastAppliedSignature = sig
            nsView.lastLaidOutWidth = nil
            nsView.isUpdatingFromSwiftUI = false
            nsView.invalidateLinkCursorState(knownHasLinks: rendered.hasLinks)
        }
        let maxWidthChanged: Bool = switch (nsView.lastAppliedEnvMaxWidth, envMaxWidth) {
        case (nil, nil): false
        case let (lhs?, rhs?): abs(lhs - rhs) > 0.5
        default: true
        }
        if signatureChanged || maxWidthChanged {
            nsView.lastAppliedEnvMaxWidth = envMaxWidth
            if let textContainer = nsView.textContainer, let layoutManager = nsView.layoutManager {
                let targetWidth = (nsView.bounds.width > 1 ? nsView.bounds.width : nil)
                    ?? envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                if let targetWidth {
                    let containerWidth = max(1, targetWidth - nsView.textContainerInset.width * 2)
                    if signatureChanged || nsView.lastLaidOutWidth.map({ abs($0 - containerWidth) > 0.5 }) ?? true {
                        textContainer.containerSize = NSSize(
                            width: containerWidth,
                            height: .greatestFiniteMagnitude
                        )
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
        selectionCoordinator?.syncSelectionToNewlyMountedTextView(nsView)
    }

    static func dismantleNSView(_ nsView: SelectableTextView, coordinator: Coordinator) {
        Pool.releaseInline(nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableTextView, context: Context) -> CGSize? {
        let (sig, resolvedTypography) = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        if let w = proposal.width {
            if w <= 0 {
                // Minimum-width probe (e.g. inside HStack/Grid) must not trigger a 1pt per-character full TextKit layout.
                let minHeight = max(1, ceil(resolvedTypography.scaledPointSize(fontSize) + resolvedTypography.lineSpacing))
                return CGSize(width: 1, height: minHeight)
            }
            let targetMaxWidth: CGFloat? = if !w.isFinite {
                envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
            } else {
                envMaxWidth.flatMap { $0 > 1 ? min(w, $0) : nil } ?? w
            }
            if let hit = MarkdownAttributedMeasurer.cachedSize(signature: sig, maxWidth: targetMaxWidth, maxMeasuredWidth: nil) {
                return hit
            }
            let attr = context.coordinator.attributedString(for: self, signature: sig, typography: resolvedTypography)
            if nsView.lastAppliedSignature == sig,
               let textContainer = nsView.textContainer {
                return MarkdownAttributedMeasurer.measureInPlaceOnView(
                    nsView: nsView,
                    textContainer: textContainer,
                    signature: sig,
                    maxWidth: targetMaxWidth,
                    maxMeasuredWidth: nil
                )
            }
            return MarkdownAttributedMeasurer.measure(attr, signature: sig, maxWidth: targetMaxWidth)
        }
        if let hit = MarkdownAttributedMeasurer.cachedSize(signature: sig, maxWidth: nil, maxMeasuredWidth: envMaxWidth) {
            return hit
        }
        let attr = context.coordinator.attributedString(for: self, signature: sig, typography: resolvedTypography)
        if nsView.lastAppliedSignature == sig,
           let textContainer = nsView.textContainer {
            return MarkdownAttributedMeasurer.measureInPlaceOnView(
                nsView: nsView,
                textContainer: textContainer,
                signature: sig,
                maxWidth: nil,
                maxMeasuredWidth: envMaxWidth
            )
        }
        return MarkdownAttributedMeasurer.measure(attr, signature: sig, maxWidth: nil, maxMeasuredWidth: envMaxWidth)
    }
}

@MainActor
enum MarkdownAttributedMeasurer {
    typealias RenderSignature = AlmaSelectableMarkdownText.Coordinator.RenderSignature

    private struct CacheKey: Hashable {
        let signature: RenderSignature
        let maxWidthHalfPt: Int
        let maxMeasuredHalfPt: Int
    }

    private struct FirstLineBaselineKey: Hashable {
        let fontSizeCentis: Int
        let weight: CodeFontWeight
        let role: MarkdownTextRole
        let isHeading: Bool
        let typographyKey: MarkdownTypographyStyle.InlineTypographyKey
        let startsWithInlineCode: Bool
    }

    struct Measurement: Equatable {
        let size: CGSize
        let firstBaseline: CGFloat
    }

    private static let cache = BoundedLRUCache<CacheKey, Measurement>(
        maxEntries: 4096,
        maxBytes: 4 * 1024 * 1024,
        clearOnMainActor: true,
        appearanceSensitive: true
    )

    private static var firstLineBaselineCache: [FirstLineBaselineKey: CGFloat] = [:]

    private static let textStorage = NSTextStorage()
    private static let layoutManager: MarkdownBackgroundLayoutManager = {
        let lm = MarkdownBackgroundLayoutManager()
        textStorage.addLayoutManager(lm)
        return lm
    }()
    private static let textContainer: NSTextContainer = {
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        layoutManager.addTextContainer(tc)
        return tc
    }()

    static func defaultLineHeight(for font: NSFont) -> CGFloat {
        layoutManager.defaultLineHeight(for: font)
    }

    private static func quantize(_ value: CGFloat?) -> Int {
        guard let value, value.isFinite else { return -1 }
        return Int((value * 2).rounded())
    }

    fileprivate static func cachedSize(
        signature: RenderSignature,
        maxWidth: CGFloat?,
        maxMeasuredWidth: CGFloat?
    ) -> CGSize? {
        let key = CacheKey(
            signature: signature,
            maxWidthHalfPt: quantize(maxWidth),
            maxMeasuredHalfPt: quantize(maxMeasuredWidth)
        )
        return cache.get(key)?.size
    }

    /// Performs the single TextKit layout pass directly on `nsView`'s own `markdownLayoutManager` when `sizeThatFits`
    /// runs right after `makeNSView`, eliminating the duplicate offscreen + onscreen double layout on first scroll-in.
    fileprivate static func measureInPlaceOnView(
        nsView: AlmaSelectableMarkdownText.SelectableTextView,
        textContainer: NSTextContainer,
        signature: RenderSignature,
        maxWidth: CGFloat?,
        maxMeasuredWidth: CGFloat?
    ) -> CGSize {
        let containerWidth = maxWidth ?? maxMeasuredWidth.flatMap { $0 > 1 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
        textContainer.containerSize = NSSize(
            width: max(1, containerWidth),
            height: CGFloat.greatestFiniteMagnitude
        )
        let lm = nsView.markdownLayoutManager
        let used = lm.almaTightUsedRect(for: textContainer)
        nsView.lastLaidOutWidth = containerWidth

        let naturalWidth = max(1, ceil(used.width))
        let width: CGFloat
        if let maxWidth {
            width = maxWidth
        } else if let maxMeasuredWidth, maxMeasuredWidth > 1 {
            width = min(naturalWidth, maxMeasuredWidth)
        } else {
            width = naturalWidth
        }
        let height = max(1, ceil(used.height))
        let size = CGSize(width: width, height: height)

        let baseline: CGFloat
        if lm.numberOfGlyphs > 0 {
            let lineFrag = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
            let glyphPoint = lm.location(forGlyphAt: 0)
            let computed = lineFrag.minY + glyphPoint.y
            baseline = (computed.isFinite && computed > 0) ? computed : max(10, signature.fontSize)
        } else {
            baseline = max(10, signature.fontSize)
        }

        let cacheKey = CacheKey(
            signature: signature,
            maxWidthHalfPt: quantize(maxWidth),
            maxMeasuredHalfPt: quantize(maxMeasuredWidth)
        )
        cache.set(
            Measurement(size: size, firstBaseline: baseline),
            for: cacheKey,
            cost: max(128, signature.linkedMarkdown.utf8.count + 128)
        )
        return size
    }

    /// O(1) role-scoped first-line baseline lookup: avoids building full `NSAttributedString` and running full-paragraph
    /// TextKit layout just to align a list item's bullet marker with its first line.
    static func firstBaseline(
        linkedMarkdown: String,
        rawFallbackText: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color,
        colorScheme: ColorScheme,
        maxWidth: CGFloat?,
        textAlignment: TextAlignment = .leading,
        isHeading: Bool = false,
        role: MarkdownTextRole? = nil,
        typography: MarkdownTypographyStyle? = nil
    ) -> CGFloat {
        let resolvedTypography = typography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let resolvedRole = role ?? (isHeading ? .heading(level: 1) : .body)
        let typoKey = resolvedTypography.inlineSignatureKey(for: resolvedRole, isHeading: isHeading)
        let startsWithCode = linkedMarkdown.first == "`"
        let key = FirstLineBaselineKey(
            fontSizeCentis: Int((fontSize * 100).rounded()),
            weight: CodeFontWeight.from(weight),
            role: resolvedRole,
            isHeading: isHeading,
            typographyKey: typoKey,
            startsWithInlineCode: startsWithCode
        )
        if let hit = firstLineBaselineCache[key] {
            return hit
        }
        let sample = startsWithCode ? "`Ag`" : "Ag"
        let built = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: sample,
            rawFallbackText: "Ag",
            fontSize: fontSize,
            weight: weight,
            color: color,
            textAlignment: .leading,
            isHeading: isHeading,
            role: resolvedRole,
            typography: resolvedTypography,
            colorScheme: colorScheme
        )
        let m = measureDetail(
            built,
            signature: nil,
            maxWidth: 400,
            fallbackFontSize: fontSize,
            fallbackWeight: weight,
            fallbackRole: resolvedRole,
            fallbackTypography: resolvedTypography
        )
        if firstLineBaselineCache.count > 128 {
            firstLineBaselineCache.removeAll(keepingCapacity: true)
        }
        firstLineBaselineCache[key] = m.firstBaseline
        return m.firstBaseline
    }

    fileprivate static func measure(
        _ attr: NSAttributedString,
        signature: RenderSignature? = nil,
        maxWidth: CGFloat?,
        maxMeasuredWidth: CGFloat? = nil
    ) -> CGSize {
        measureDetail(
            attr,
            signature: signature,
            maxWidth: maxWidth,
            maxMeasuredWidth: maxMeasuredWidth,
            fallbackFontSize: 12.5,
            fallbackWeight: .regular
        ).size
    }

    static func measureDetail(
        _ attr: NSAttributedString,
        signature: RenderSignature? = nil,
        maxWidth: CGFloat?,
        maxMeasuredWidth: CGFloat? = nil,
        fallbackFontSize: CGFloat = 12.5,
        fallbackWeight: Font.Weight = .regular,
        fallbackRole: MarkdownTextRole = .body,
        fallbackTypography: MarkdownTypographyStyle? = nil
    ) -> Measurement {
        let cacheKey = signature.map {
            CacheKey(
                signature: $0,
                maxWidthHalfPt: quantize(maxWidth),
                maxMeasuredHalfPt: quantize(maxMeasuredWidth)
            )
        }
        if let cacheKey, let cached = cache.get(cacheKey) {
            return cached
        }

        let containerWidth = maxWidth ?? maxMeasuredWidth.flatMap { $0 > 1 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
        textStorage.setAttributedString(attr)
        textContainer.containerSize = NSSize(
            width: containerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        let used = layoutManager.almaTightUsedRect(for: textContainer)
        let naturalWidth = max(1, ceil(used.width))
        let width: CGFloat
        if let maxWidth {
            width = maxWidth
        } else if let maxMeasuredWidth, maxMeasuredWidth > 1 {
            width = min(naturalWidth, maxMeasuredWidth)
        } else {
            width = naturalWidth
        }
        let height = max(1, ceil(used.height))
        let size = CGSize(width: width, height: height)

        let baseline: CGFloat
        if layoutManager.numberOfGlyphs > 0 {
            let lineFrag = layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
            let glyphPoint = layoutManager.location(forGlyphAt: 0)
            let computed = lineFrag.minY + glyphPoint.y
            if computed.isFinite && computed > 0 {
                baseline = computed
            } else {
                let fallbackFont = (fallbackTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fallbackFontSize))
                    .resolvedCTFont(
                        pointSize: fallbackFontSize,
                        requestedWeight: fallbackWeight,
                        style: MarkdownInlineSpanStyle(),
                        role: fallbackRole,
                        isHeading: false
                    ) as NSFont
                baseline = fallbackFont.ascender
            }
        } else {
            let fallbackFont = (fallbackTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fallbackFontSize))
                .resolvedCTFont(
                    pointSize: fallbackFontSize,
                    requestedWeight: fallbackWeight,
                    style: MarkdownInlineSpanStyle(),
                    role: fallbackRole,
                    isHeading: false
                ) as NSFont
            baseline = fallbackFont.ascender
        }

        let measurement = Measurement(size: size, firstBaseline: baseline)
        if let cacheKey {
            cache.set(measurement, for: cacheKey, cost: max(128, cacheKey.signature.linkedMarkdown.utf8.count + 128))
        }
        return measurement
    }
}

/// Pure layout helper computing the floating selection pill and popover bubble positions within an overlay container.
enum AlmaSelectionPillLayout {
    struct Placement: Equatable {
        let x: CGFloat
        let y: CGFloat
    }

    struct BubblePlacement: Equatable {
        let x: CGFloat
        let y: CGFloat
        let arrowEdge: AlmaPopoverArrowEdge
        let arrowCenterX: CGFloat
    }

    /// Resolves the floating pill origin inside `containerSize` (flipped top-left coordinates).
    /// Returns `nil` when `clampToVisibleBounds` is true and the selection is outside the unobstructed viewport.
    static func resolvePlacement(
        anchorRect: CGRect,
        containerSize: CGSize,
        pillSize: CGSize,
        visibleTopY: CGFloat,
        visibleBottomY: CGFloat,
        bottomExclusionInset: CGFloat,
        clampToVisibleBounds: Bool
    ) -> Placement? {
        let pillW = pillSize.width > 0 ? pillSize.width : 232
        let pillH = pillSize.height > 0 ? pillSize.height : 28
        let effectiveTop = max(0, visibleTopY)

        if !clampToVisibleBounds {
            let clampedX = max(4, min(max(4, containerSize.width - pillW - 4), anchorRect.midX - pillW * 0.5))
            let clearanceAbove = anchorRect.minY - effectiveTop
            let neededAbove = max(34, pillH + 6)
            let yPos = clearanceAbove < neededAbove
                ? anchorRect.maxY + 6
                : anchorRect.minY - neededAbove
            return Placement(x: clampedX, y: max(2, yPos))
        }

        let effectiveBottom = max(effectiveTop, min(containerSize.height, visibleBottomY) - max(0, bottomExclusionInset))
        let visibleBounds = CGRect(
            x: -10000,
            y: effectiveTop,
            width: 20000,
            height: max(0, effectiveBottom - effectiveTop)
        )
        let visibleRect = anchorRect.intersection(visibleBounds)
        guard !visibleRect.isNull, visibleRect.height >= 2 else {
            return nil
        }

        let clampedX = max(4, min(max(4, containerSize.width - pillW - 4), visibleRect.midX - pillW * 0.5))
        let gap: CGFloat = 6
        let neededAbove = max(34, pillH + gap)
        let neededBelow = pillH + gap
        let clearanceAbove = visibleRect.minY - effectiveTop
        let clearanceBelow = effectiveBottom - visibleRect.maxY

        let rawY: CGFloat
        if clearanceAbove >= neededAbove {
            rawY = visibleRect.minY - neededAbove
        } else if clearanceBelow >= neededBelow {
            rawY = visibleRect.maxY + gap
        } else if clearanceAbove >= clearanceBelow {
            rawY = visibleRect.minY - neededAbove
        } else {
            rawY = visibleRect.maxY + gap
        }

        let maxAllowedY = max(effectiveTop + 2, effectiveBottom - pillH - 2)
        let clampedY = min(maxAllowedY, max(effectiveTop + 2, rawY))
        return Placement(x: clampedX, y: clampedY)
    }

    /// Resolves a pointing popover bubble's origin, arrow edge, and arrow horizontal offset relative to `anchorRect`.
    static func resolveBubblePlacement(
        anchorRect: CGRect,
        containerSize: CGSize,
        bubbleSize: CGSize,
        visibleTopY: CGFloat,
        visibleBottomY: CGFloat,
        bottomExclusionInset: CGFloat,
        clampToVisibleBounds: Bool,
        gap: CGFloat = 4
    ) -> BubblePlacement? {
        let bubbleW = bubbleSize.width > 0 ? bubbleSize.width : 340
        let bubbleH = bubbleSize.height > 0 ? bubbleSize.height : 156
        let effectiveTop = max(0, visibleTopY)

        let targetRect: CGRect
        let effectiveBottom: CGFloat
        if clampToVisibleBounds {
            effectiveBottom = max(effectiveTop, min(containerSize.height, visibleBottomY) - max(0, bottomExclusionInset))
            let visibleBounds = CGRect(
                x: -10000,
                y: effectiveTop,
                width: 20000,
                height: max(0, effectiveBottom - effectiveTop)
            )
            let intersected = anchorRect.intersection(visibleBounds)
            guard !intersected.isNull, intersected.height >= 2 else {
                return nil
            }
            targetRect = intersected
        } else {
            effectiveBottom = max(effectiveTop, containerSize.height)
            targetRect = anchorRect
        }

        let minX: CGFloat = 8
        let maxX = max(minX, containerSize.width - bubbleW - 8)
        let clampedX = max(minX, min(maxX, targetRect.midX - bubbleW * 0.5))

        let clearanceAbove = targetRect.minY - effectiveTop
        let clearanceBelow = effectiveBottom - targetRect.maxY
        let needed = bubbleH + gap

        let arrowEdge: AlmaPopoverArrowEdge
        let rawY: CGFloat
        if clearanceAbove >= needed {
            arrowEdge = .bottom
            rawY = targetRect.minY - bubbleH - gap
        } else if clearanceBelow >= needed {
            arrowEdge = .top
            rawY = targetRect.maxY + gap
        } else if clearanceAbove >= clearanceBelow {
            arrowEdge = .bottom
            rawY = targetRect.minY - bubbleH - gap
        } else {
            arrowEdge = .top
            rawY = targetRect.maxY + gap
        }

        let minY = effectiveTop + 2
        let maxY = max(minY, effectiveBottom - bubbleH - 2)
        let clampedY = min(maxY, max(minY, rawY))
        let arrowCenterX = targetRect.midX - clampedX
        return BubblePlacement(
            x: clampedX,
            y: clampedY,
            arrowEdge: arrowEdge,
            arrowCenterX: arrowCenterX
        )
    }
}

/// Top-level overlay rendering the active Markdown selection pill above sibling cards, glass panels, and clipped containers.
struct AlmaSelectionPillHostOverlay: View {
    let host: AlmaSelectionPillHost
    var bottomExclusionInset: CGFloat = 0

    var body: some View {
        if let coordinator = host.activeCoordinator,
           !coordinator.selectedText.isEmpty {
            AlmaMarkdownSelectionOverlay(
                coordinator: coordinator,
                bottomExclusionInset: bottomExclusionInset,
                clampToVisibleBounds: true
            )
            .id(ObjectIdentifier(coordinator))
        }
    }
}

private struct AlmaSelectionPillHostModifier: ViewModifier {
    let bottomExclusionInset: CGFloat
    @State private var host = AlmaSelectionPillHost()

    func body(content: Content) -> some View {
        ZStack(alignment: .bottom) {
            content
                .environment(\.almaSelectionPillHost, host)
            AlmaSelectionPillHostOverlay(
                host: host,
                bottomExclusionInset: bottomExclusionInset
            )
            .zIndex(25)
        }
    }
}

extension View {
    /// Installs an ancestor-level host overlay so Markdown selection pills render above clipped cards and glass panels.
    func almaSelectionPillHost(bottomExclusionInset: CGFloat = 0) -> some View {
        modifier(AlmaSelectionPillHostModifier(bottomExclusionInset: bottomExclusionInset))
    }
}

private struct AlmaMarkdownSelectionOverlay: View {
    var coordinator: AlmaMarkdownSelectionCoordinator
    var bottomExclusionInset: CGFloat = 0
    var clampToVisibleBounds: Bool = false

    private struct ResolvedAnchor: Equatable {
        let rect: CGRect
        let visibleTopY: CGFloat
        let visibleBottomY: CGFloat
    }

    private static let annotationArrowHeight: CGFloat = 8

    @State private var resolvedAnchor: ResolvedAnchor? = nil
    @State private var pillSize: CGSize = CGSize(width: 264, height: 28)
    @State private var annotationBubbleSize: CGSize = CGSize(
        width: 340,
        height: AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3) + 86
    )

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                AlmaSelectionCoordinateBridge(
                    coordinator: coordinator,
                    selectionVersion: coordinator.selectionVersion,
                    onResolveRect: { resolved, visibleTopY, visibleBottomY in
                        let next = ResolvedAnchor(
                            rect: resolved,
                            visibleTopY: visibleTopY,
                            visibleBottomY: visibleBottomY
                        )
                        if resolvedAnchor != next {
                            resolvedAnchor = next
                        }
                    },
                    onClearAnchor: {
                        if resolvedAnchor != nil {
                            resolvedAnchor = nil
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)

                if let anchor = resolvedAnchor {
                    if coordinator.isAnnotatingCitation {
                        if let bubblePlacement = AlmaSelectionPillLayout.resolveBubblePlacement(
                            anchorRect: anchor.rect,
                            containerSize: proxy.size,
                            bubbleSize: annotationBubbleSize,
                            visibleTopY: anchor.visibleTopY,
                            visibleBottomY: anchor.visibleBottomY,
                            bottomExclusionInset: bottomExclusionInset,
                            clampToVisibleBounds: clampToVisibleBounds
                        ) {
                            AlmaCitationAnnotationPopoverCard(
                                containerWidth: proxy.size.width,
                                arrowEdge: bubblePlacement.arrowEdge,
                                arrowHeight: Self.annotationArrowHeight,
                                onSubmit: { comment in
                                    coordinator.submitCitationAnnotation(comment)
                                },
                                onCancel: {
                                    coordinator.clearSelection()
                                }
                            )
                            .popoverBubblePanel(
                                cornerRadius: 13,
                                arrowWidth: 20,
                                arrowHeight: Self.annotationArrowHeight,
                                arrowEdge: bubblePlacement.arrowEdge,
                                arrowCenterX: bubblePlacement.arrowCenterX
                            )
                            .background {
                                GeometryReader { bubbleProxy in
                                    Color.clear
                                        .onChange(of: bubbleProxy.size, initial: true) { _, newSize in
                                            if abs(annotationBubbleSize.width - newSize.width) > 0.5
                                                || abs(annotationBubbleSize.height - newSize.height) > 0.5 {
                                                annotationBubbleSize = newSize
                                            }
                                        }
                                }
                                AlmaSelectionPillHostBridge(coordinator: coordinator)
                                    .allowsHitTesting(false)
                            }
                            .offset(x: bubblePlacement.x, y: bubblePlacement.y)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                    } else if let placement = AlmaSelectionPillLayout.resolvePlacement(
                        anchorRect: anchor.rect,
                        containerSize: proxy.size,
                        pillSize: pillSize,
                        visibleTopY: anchor.visibleTopY,
                        visibleBottomY: anchor.visibleBottomY,
                        bottomExclusionInset: bottomExclusionInset,
                        clampToVisibleBounds: clampToVisibleBounds
                    ) {
                        selectionActionPill
                            .background(
                                ZStack {
                                    Capsule()
                                        .fill(Color.difElevated)
                                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                                    GeometryReader { pillProxy in
                                        Color.clear
                                            .onChange(of: pillProxy.size, initial: true) { _, newSize in
                                                if abs(pillSize.width - newSize.width) > 0.5 || abs(pillSize.height - newSize.height) > 0.5 {
                                                    pillSize = newSize
                                                }
                                            }
                                    }
                                    AlmaSelectionPillHostBridge(coordinator: coordinator)
                                        .allowsHitTesting(false)
                                }
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.difHairline, lineWidth: 1)
                            )
                            .offset(x: placement.x, y: placement.y)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
            }
        }
        .zIndex(300)
    }

    private var selectionActionPill: some View {
        HStack(spacing: 4) {
            if coordinator.onAskSelection != nil || coordinator.onCiteSelection != nil {
                Button {
                    coordinator.triggerAsk()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "quote.bubble")
                            .font(.ui(size: 10, weight: .semibold))
                        Text(L("Cite & Ask", "引用提问"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Add a comment and cite selection in the composer", "为选中内容添加批注并引用到输入框"))
            }

            if (coordinator.onAskSelection != nil || coordinator.onCiteSelection != nil) && coordinator.onSideChatSelection != nil {
                Rectangle()
                    .fill(Color.difHairline)
                    .frame(width: 1, height: 14)
            }

            if coordinator.onSideChatSelection != nil {
                Button {
                    coordinator.triggerSideChat()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.ui(size: 10, weight: .semibold))
                        Text(L("Side Chat", "旁聊"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Open selection in a focused side chat drawer", "用选中内容打开旁聊深入讨论"))
            }

            if coordinator.canCopySelectionAsMarkdown {
                if coordinator.onAskSelection != nil
                    || coordinator.onCiteSelection != nil
                    || coordinator.onSideChatSelection != nil {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(width: 1, height: 14)
                }

                AlmaCopyAsMarkdownPillButton(
                    resetID: coordinator.selectionVersion,
                    verticalPadding: 4
                ) { completion in
                    coordinator.copySelectedMarkdownToPasteboard(completion: completion)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .contentShape(Capsule())
    }
}

/// Isolated multiline citation annotation card rendered inside the pointing Liquid Glass popover bubble.
private struct AlmaCitationAnnotationPopoverCard: View {
    let containerWidth: CGFloat
    let arrowEdge: AlmaPopoverArrowEdge
    let arrowHeight: CGFloat
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var draftAnnotation: String = ""
    @State private var editorHeight: CGFloat = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3)
    @State private var isEditorFocused: Bool = false
    @State private var focusToken: Int = 1

    private var cardWidth: CGFloat {
        min(360, max(250, containerWidth - 24))
    }

    var body: some View {
        let dark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "quote.opening")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Add Citation Note", "添加批注说明"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 4)
                Button {
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .difHelp(L("Cancel (Esc)", "取消 (Esc)"))
            }

            AlmaMultilineAnnotationEditor(
                text: $draftAnnotation,
                placeholder: L(
                    "Add a comment or instruction (optional)…",
                    "输入批注说明（可选）…"
                ),
                fontSize: 12,
                minLines: 3,
                maxLines: 6,
                focusToken: focusToken,
                onHeightChange: { updated in
                    if abs(editorHeight - updated) > 0.5 {
                        editorHeight = updated
                    }
                },
                onFocusChange: { focused in
                    isEditorFocused = focused
                },
                onSubmit: {
                    submit()
                },
                onCancel: onCancel
            )
            .frame(height: editorHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(dark ? Color.black.opacity(0.24) : Color.black.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isEditorFocused ? Color.difAccent.opacity(0.6) : Color.difHairline,
                        lineWidth: isEditorFocused ? 1 : 0.75
                    )
            )

            HStack(spacing: 6) {
                Text(L("Enter confirm · Shift+Enter newline", "Enter 确认 · Shift+Enter 换行"))
                    .font(.ui(size: 9.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    onCancel()
                } label: {
                    Text(L("Cancel", "取消"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    submit()
                } label: {
                    Text(L("Confirm", "确定"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlassControl(.accent, in: Capsule())
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 10 + (arrowEdge == .top ? arrowHeight : 0))
        .padding(.bottom, 10 + (arrowEdge == .bottom ? arrowHeight : 0))
        .frame(width: cardWidth)
        .contentShape(Rectangle())
        .onAppear {
            focusToken &+= 1
        }
    }

    private func submit() {
        let comment = draftAnnotation
        draftAnnotation = ""
        onSubmit(comment)
    }
}

private struct AlmaSelectionPillHostBridge: NSViewRepresentable {
    let coordinator: AlmaMarkdownSelectionCoordinator

    final class HostView: NSView {
        weak var coordinator: AlmaMarkdownSelectionCoordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                coordinator?.pillHostView = self
            } else if coordinator?.pillHostView === self {
                coordinator?.pillHostView = nil
            }
        }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.coordinator = coordinator
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.coordinator = coordinator
        if nsView.window != nil {
            coordinator.pillHostView = nsView
        }
    }
}

private struct AlmaSelectionCoordinateBridge: NSViewRepresentable {
    let coordinator: AlmaMarkdownSelectionCoordinator
    let selectionVersion: Int
    let onResolveRect: (CGRect, CGFloat, CGFloat) -> Void
    let onClearAnchor: () -> Void

    final class FlippedPassthroughView: NSView {
        weak var coordinator: AlmaMarkdownSelectionCoordinator?
        var onResolveRect: ((CGRect, CGFloat, CGFloat) -> Void)?
        var onClearAnchor: (() -> Void)?
        private var pendingResolve = false
        private struct WeakClipView { weak var view: NSClipView? }
        private var observedClipViews: [WeakClipView] = []
        nonisolated(unsafe) private var clipBoundsObservers: [NSObjectProtocol] = []

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            for observer in clipBoundsObservers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeClipBoundsObserver()
            } else {
                scheduleResolveIfReady()
            }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            scheduleResolveIfReady()
        }

        override func layout() {
            super.layout()
            scheduleResolveIfReady()
        }

        func scheduleResolveIfReady() {
            guard window != nil, bounds.width > 0 else { return }
            guard !pendingResolve else { return }
            pendingResolve = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingResolve = false
                self.resolveNow()
            }
        }

        private func syncClipBoundsObserver(for sources: [NSView]) {
            var clipViews: [NSClipView] = []
            var seen = Set<ObjectIdentifier>()
            for src in sources {
                for cv in AlmaMarkdownSelectionCoordinator.enclosingClipViews(for: src) {
                    if seen.insert(ObjectIdentifier(cv)).inserted {
                        clipViews.append(cv)
                    }
                }
            }
            guard !clipViews.isEmpty else {
                removeClipBoundsObserver()
                return
            }
            if observedClipViews.count == clipViews.count,
               zip(observedClipViews, clipViews).allSatisfy({ $0.view === $1 }),
               clipBoundsObservers.count == clipViews.count {
                return
            }
            removeClipBoundsObserver()
            for clipView in clipViews {
                clipView.postsBoundsChangedNotifications = true
                observedClipViews.append(WeakClipView(view: clipView))
                let token = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clipView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.scheduleResolveIfReady()
                    }
                }
                clipBoundsObservers.append(token)
            }
        }

        private func removeClipBoundsObserver() {
            for observer in clipBoundsObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            clipBoundsObservers.removeAll()
            observedClipViews.removeAll()
        }

        private func resolveNow() {
            guard window != nil,
                  bounds.width > 0,
                  let coordinator,
                  !coordinator.selectedText.isEmpty,
                  let resolved = coordinator.resolvedAnchorForCoordinateView(self) else {
                onClearAnchor?()
                return
            }
            syncClipBoundsObserver(for: resolved.clipSources)
            let converted = resolved.rect
            var visibleTopY: CGFloat = 0
            var visibleBottomY: CGFloat = bounds.height
            var verticalClipViews: [NSClipView] = []
            var seenVertical = Set<ObjectIdentifier>()
            for src in resolved.clipSources {
                for cv in AlmaMarkdownSelectionCoordinator.verticalScrollClipViews(for: src) {
                    if seenVertical.insert(ObjectIdentifier(cv)).inserted {
                        verticalClipViews.append(cv)
                    }
                }
            }
            if !verticalClipViews.isEmpty {
                for clipView in verticalClipViews {
                    let clipInOverlay = convert(clipView.bounds, from: clipView)
                    visibleTopY = max(visibleTopY, clipInOverlay.minY)
                    visibleBottomY = min(visibleBottomY, clipInOverlay.maxY)
                }
                if visibleBottomY <= visibleTopY || converted.maxY < visibleTopY || converted.minY > visibleBottomY {
                    onClearAnchor?()
                    return
                }
            }
            onResolveRect?(converted, visibleTopY, visibleBottomY)
        }
    }

    func makeNSView(context: Context) -> FlippedPassthroughView {
        let view = FlippedPassthroughView()
        view.coordinator = coordinator
        view.onResolveRect = onResolveRect
        view.onClearAnchor = onClearAnchor
        return view
    }

    func updateNSView(_ nsView: FlippedPassthroughView, context: Context) {
        _ = selectionVersion
        nsView.coordinator = coordinator
        nsView.onResolveRect = onResolveRect
        nsView.onClearAnchor = onClearAnchor
        nsView.scheduleResolveIfReady()
    }
}

struct AlmaSelectablePrestyledText: NSViewRepresentable {
    let attributedString: NSAttributedString
    let contentKey: MarkdownCodeNSAttributedCache.Key
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 10
    var minWidth: CGFloat = 0
    var lineBackgrounds: [NSColor?] = []
    var allowSizeCache: Bool = true
    var softWrapWidth: CGFloat? = nil
    var hasLinks: Bool = false
    var onOpenURL: (URL) -> Void = { _ in }

    private var normalizedWrapWidth: CGFloat? {
        guard let softWrapWidth, softWrapWidth > 1 else { return nil }
        return floor(softWrapWidth)
    }

    @Environment(\.almaMarkdownRowIndex) private var rowIndex

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaSelectablePrestyledText

        init(_ parent: AlmaSelectablePrestyledText) {
            self.parent = parent
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = ExternalOpenParser.coerceURL(from: link) {
                parent.onOpenURL(url)
                return true
            }
            return link is String || link is URL
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? AlmaSelectableMarkdownText.SelectableTextView else { return }
            tv.publishSelectionIfNeeded()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AlmaSelectableMarkdownText.SelectableTextView {
        let tv = AlmaSelectableMarkdownText.Pool.acquirePrestyled()
        tv.delegate = context.coordinator
        tv.documentRowIndex = rowIndex
        tv.selectionCoordinator = selectionCoordinator
        tv.onOpenURL = onOpenURL
        tv.textContainerInset = NSSize(width: horizontalPadding, height: verticalPadding)
        tv.prestyledLineBackgrounds = lineBackgrounds
        tv.proseDecorationFlags = []
        tv.blockquoteStripeSpans = []
        tv.markdownLayoutManager.hasLinkOrUnderline = hasLinks
        tv.markdownLayoutManager.containsCJKOrFullwidth = hasLinks
        tv.markdownLayoutManager.mayContainCJKUnderlineOrLink = hasLinks
        let wrapWidth = normalizedWrapWidth
        let containerWidth = wrapWidth.map { max(1, $0 - horizontalPadding * 2) } ?? CGFloat.greatestFiniteMagnitude
        tv.textContainer?.widthTracksTextView = (wrapWidth != nil)
        tv.textContainer?.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
        tv.isUpdatingFromSwiftUI = true
        tv.textStorage?.setAttributedString(attributedString)
        tv.isUpdatingFromSwiftUI = false
        tv.invalidateLinkCursorState(knownHasLinks: hasLinks)
        tv.lastAppliedPrestyledKey = contentKey
        tv.lastAppliedPrestyledWrapWidth = wrapWidth
        tv.cachedPrestyledNaturalSize = nil
        tv.cachedPrestyledMeasuredWrapWidth = nil
        tv.lastLaidOutWidth = wrapWidth.map { max(1, $0 - horizontalPadding * 2) }
        tv.scheduleDeferredSelectionSync()
        return tv
    }

    func updateNSView(_ nsView: AlmaSelectableMarkdownText.SelectableTextView, context: Context) {
        context.coordinator.parent = self
        nsView.documentRowIndex = rowIndex
        nsView.selectionCoordinator = selectionCoordinator
        nsView.onOpenURL = onOpenURL
        nsView.textContainerInset = NSSize(width: horizontalPadding, height: verticalPadding)
        nsView.prestyledLineBackgrounds = lineBackgrounds
        let wrapWidth = normalizedWrapWidth
        let keyChanged = nsView.lastAppliedPrestyledKey != contentKey
        let wrapChanged = nsView.lastAppliedPrestyledWrapWidth != wrapWidth
        if keyChanged || wrapChanged {
            let containerWidth = wrapWidth.map { max(1, $0 - horizontalPadding * 2) } ?? CGFloat.greatestFiniteMagnitude
            nsView.textContainer?.widthTracksTextView = (wrapWidth != nil)
            nsView.textContainer?.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
            nsView.isUpdatingFromSwiftUI = true
            if keyChanged {
                let samePlainText = (nsView.string == attributedString.string)
                let prevSelection = nsView.selectedRange()
                nsView.proseDecorationFlags = []
                nsView.blockquoteStripeSpans = []
                nsView.markdownLayoutManager.hasLinkOrUnderline = hasLinks
                nsView.markdownLayoutManager.containsCJKOrFullwidth = hasLinks
                nsView.markdownLayoutManager.mayContainCJKUnderlineOrLink = hasLinks
                nsView.textStorage?.setAttributedString(attributedString)
                if samePlainText,
                   prevSelection.location != NSNotFound,
                   prevSelection.length > 0,
                   prevSelection.location + prevSelection.length <= attributedString.length {
                    nsView.setSelectedRange(prevSelection)
                } else {
                    nsView.applyUnifiedSelectionAppearance(false)
                    if nsView.selectedRange() != NSRange(location: 0, length: 0) {
                        nsView.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    nsView.selectionCoordinator?.clearIfActive(nsView)
                }
                nsView.lastAppliedPrestyledKey = contentKey
                nsView.invalidateLinkCursorState(knownHasLinks: hasLinks)
            }
            nsView.lastAppliedPrestyledWrapWidth = wrapWidth
            nsView.cachedPrestyledNaturalSize = nil
            nsView.cachedPrestyledMeasuredWrapWidth = nil
            nsView.lastLaidOutWidth = wrapWidth.map { max(1, $0 - horizontalPadding * 2) }
            nsView.isUpdatingFromSwiftUI = false
            nsView.invalidateIntrinsicContentSize()
            nsView.needsLayout = true
            nsView.needsDisplay = true
        }
        selectionCoordinator?.syncSelectionToNewlyMountedTextView(nsView)
    }

    static func dismantleNSView(_ nsView: AlmaSelectableMarkdownText.SelectableTextView, coordinator: Coordinator) {
        AlmaSelectableMarkdownText.Pool.releasePrestyled(nsView)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: AlmaSelectableMarkdownText.SelectableTextView,
        context: Context
    ) -> CGSize? {
        measuredSize(for: proposal, nsView: nsView)
    }

    func measuredSize(
        for proposal: ProposedViewSize,
        nsView: AlmaSelectableMarkdownText.SelectableTextView
    ) -> CGSize {
        if let wrapWidth = normalizedWrapWidth {
            if let proposed = proposal.width, proposed <= 0 {
                // Minimum-width probe (e.g. inside HStack/Grid) must not trigger a 1pt per-character full TextKit layout.
                return CGSize(width: 1, height: max(1, ceil(14 + verticalPadding * 2)))
            }
            let effectiveWrapWidth: CGFloat = if let proposed = proposal.width, proposed.isFinite, proposed > 1 {
                floor(min(wrapWidth, proposed))
            } else {
                wrapWidth
            }
            let textWrapWidth = max(1, effectiveWrapWidth - horizontalPadding * 2)
            let wrappedSize: CGSize
            if nsView.lastAppliedPrestyledKey == contentKey,
               nsView.cachedPrestyledMeasuredWrapWidth == effectiveWrapWidth,
               let cached = nsView.cachedPrestyledNaturalSize {
                wrappedSize = cached
            } else if nsView.lastAppliedPrestyledKey == contentKey,
                      nsView.textContainer != nil,
                      effectiveWrapWidth == wrapWidth {
                wrappedSize = MarkdownPrestyledSizeCache.shared.measureInPlaceOnView(
                    nsView: nsView,
                    for: contentKey,
                    maxWidth: textWrapWidth,
                    cacheResult: false
                )
                nsView.cachedPrestyledMeasuredWrapWidth = effectiveWrapWidth
            } else {
                wrappedSize = MarkdownPrestyledSizeCache.shared.measure(
                    attributedString,
                    for: contentKey,
                    maxWidth: textWrapWidth,
                    cacheResult: false
                )
            }
            let width = max(1, effectiveWrapWidth)
            let height = max(1, wrappedSize.height + verticalPadding * 2)
            return CGSize(width: width, height: height)
        }
        let naturalSize: CGSize
        if nsView.lastAppliedPrestyledKey == contentKey,
           nsView.cachedPrestyledMeasuredWrapWidth == nil,
           let cached = nsView.cachedPrestyledNaturalSize {
            naturalSize = cached
        } else if allowSizeCache, let globalHit = MarkdownPrestyledSizeCache.shared.get(contentKey) {
            naturalSize = globalHit
            if nsView.lastAppliedPrestyledKey == contentKey {
                nsView.cachedPrestyledNaturalSize = globalHit
                nsView.cachedPrestyledMeasuredWrapWidth = nil
            }
        } else if nsView.lastAppliedPrestyledKey == contentKey, nsView.textContainer != nil {
            naturalSize = MarkdownPrestyledSizeCache.shared.measureInPlaceOnView(
                nsView: nsView,
                for: contentKey,
                cacheResult: allowSizeCache
            )
            nsView.cachedPrestyledMeasuredWrapWidth = nil
        } else {
            // Measure `self.attributedString` directly via off-view TextKit scratch storage so calling
            // `sizeThatFits` before `updateNSView` never measures stale `nsView.textStorage` or pollutes the cache.
            naturalSize = MarkdownPrestyledSizeCache.shared.measure(
                attributedString,
                for: contentKey,
                cacheResult: allowSizeCache
            )
            if nsView.lastAppliedPrestyledKey == contentKey, nsView.cachedPrestyledMeasuredWrapWidth == nil {
                nsView.cachedPrestyledNaturalSize = naturalSize
            }
        }
        let naturalWidth = naturalSize.width + horizontalPadding * 2
        let width = max(1, max(minWidth, max(proposal.width ?? 0, naturalWidth)))
        let height = max(1, naturalSize.height + verticalPadding * 2)
        return CGSize(width: width, height: height)
    }
}

@MainActor
final class MarkdownPrestyledSizeCache {
    static let shared = MarkdownPrestyledSizeCache()

    private let cache = BoundedLRUCache<MarkdownCodeNSAttributedCache.Key, CGSize>(
        maxEntries: 1024,
        maxBytes: 1024 * 1024,
        clearOnMainActor: true
    )

    private let scratchStorage = NSTextStorage()
    private let scratchLayoutManager = NSLayoutManager()
    private let scratchTextContainer: NSTextContainer = {
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        return tc
    }()

    private init() {
        scratchStorage.addLayoutManager(scratchLayoutManager)
        scratchLayoutManager.addTextContainer(scratchTextContainer)
    }

    func get(_ key: MarkdownCodeNSAttributedCache.Key) -> CGSize? {
        cache.get(key)
    }

    func set(_ value: CGSize, for key: MarkdownCodeNSAttributedCache.Key) {
        cache.set(value, for: key, cost: max(128, key.code.utf8.count + 96))
    }

    /// Performs a single TextKit layout pass directly on `nsView`'s own `markdownLayoutManager`,
    /// eliminating duplicate offscreen + onscreen layout when mounting code or diff blocks.
    func measureInPlaceOnView(
        nsView: AlmaSelectableMarkdownText.SelectableTextView,
        for key: MarkdownCodeNSAttributedCache.Key,
        maxWidth: CGFloat? = nil,
        cacheResult: Bool = true
    ) -> CGSize {
        let shouldCache = cacheResult && maxWidth == nil
        if shouldCache, let hit = cache.get(key) {
            nsView.cachedPrestyledNaturalSize = hit
            nsView.cachedPrestyledMeasuredWrapWidth = nil
            return hit
        }
        guard let textContainer = nsView.textContainer else {
            let fallback = measure(
                nsView.textStorage ?? NSAttributedString(),
                for: key,
                maxWidth: maxWidth,
                cacheResult: shouldCache
            )
            nsView.cachedPrestyledNaturalSize = fallback
            return fallback
        }
        let targetWidth = maxWidth.map { max(1, $0) } ?? CGFloat.greatestFiniteMagnitude
        let targetContainerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        if textContainer.containerSize != targetContainerSize {
            textContainer.containerSize = targetContainerSize
        }
        let lm = nsView.markdownLayoutManager
        let used = lm.almaTightUsedRect(for: textContainer)
        let resolvedWidth = maxWidth.map { ceil(max(1, $0)) } ?? ceil(max(0, used.maxX))
        let size = CGSize(width: resolvedWidth, height: ceil(used.height))
        nsView.cachedPrestyledNaturalSize = size
        if maxWidth == nil {
            nsView.cachedPrestyledMeasuredWrapWidth = nil
        }
        if shouldCache {
            set(size, for: key)
        }
        return size
    }

    func measure(
        _ attributedString: NSAttributedString,
        for key: MarkdownCodeNSAttributedCache.Key,
        maxWidth: CGFloat? = nil,
        cacheResult: Bool = true
    ) -> CGSize {
        let shouldCache = cacheResult && maxWidth == nil
        if shouldCache, let hit = cache.get(key) {
            return hit
        }
        let targetWidth = maxWidth.map { max(1, $0) } ?? CGFloat.greatestFiniteMagnitude
        scratchStorage.setAttributedString(attributedString)
        scratchTextContainer.containerSize = NSSize(
            width: targetWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        let used = scratchLayoutManager.almaTightUsedRect(for: scratchTextContainer)
        let resolvedWidth = maxWidth.map { ceil(max(1, $0)) } ?? ceil(max(0, used.maxX))
        let size = CGSize(width: resolvedWidth, height: ceil(used.height))
        if shouldCache {
            set(size, for: key)
        }
        return size
    }
}

private struct AlmaMarkdownDocumentHostBridge: NSViewRepresentable {
    let coordinator: AlmaMarkdownSelectionCoordinator

    final class HostView: NSView {
        weak var coordinator: AlmaMarkdownSelectionCoordinator?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                coordinator?.documentHostView = self
            } else if coordinator?.documentHostView === self {
                coordinator?.documentHostView = nil
                if let coordinator, coordinator.hasActiveSelectionOrAnchor {
                    DispatchQueue.main.async { [weak coordinator] in
                        guard let coordinator,
                              coordinator.hasActiveSelectionOrAnchor,
                              coordinator.documentHostView?.window == nil,
                              coordinator.activeExternalCustomAnchorView?.window == nil else {
                            return
                        }
                        coordinator.clearSelection()
                    }
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            if let coordinator,
               coordinator.supportsMultiBlockSelection,
               event.clickCount == 1 {
                coordinator.trackDragSelection(startingIn: nil, initialEvent: event)
                return
            }
            super.mouseDown(with: event)
        }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.coordinator = coordinator
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.coordinator = coordinator
        if nsView.window != nil {
            coordinator.documentHostView = nsView
        }
    }
}

/// Registers an external selection overlay view (e.g. `SelectionQuickAskOverlay`) so clicking it
/// does not clear the active `AlmaMarkdownSelectionCoordinator` on mouseDown.
struct AlmaExternalSelectionPillHostBridge: NSViewRepresentable {
    final class HostView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                AlmaActiveSelectionRegistry.shared.registerExternalPillHost(self)
            } else {
                AlmaActiveSelectionRegistry.shared.unregisterExternalPillHost(self)
            }
        }
    }

    func makeNSView(context: Context) -> HostView { HostView() }
    func updateNSView(_ nsView: HostView, context: Context) {
        if nsView.window != nil {
            AlmaActiveSelectionRegistry.shared.registerExternalPillHost(nsView)
        }
    }
}

/// Provides a stable flipped `NSView` coordinate space for anchoring viewer selection popups
/// without mutating SwiftUI `@State` (preventing a redundant second full-tree layout pass).
struct AlmaMarkdownAnchorBoxBridge: NSViewRepresentable {
    let box: AlmaMarkdownAnchorBox

    final class HostView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        if box.view !== nsView {
            box.view = nsView
        }
    }
}

/// Subtle upward float + opacity reveal matching Alma's `streamingTextReveal` keyframes for newly arriving tail blocks.
private struct AlmaStreamingTailRevealModifier: ViewModifier {
    let isStreaming: Bool
    @State private var revealed: Bool

    init(isStreaming: Bool) {
        self.isStreaming = isStreaming
        _revealed = State(initialValue: !isStreaming)
    }

    func body(content: Content) -> some View {
        let isVisible = revealed
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : 4)
            .onAppear {
                guard !revealed else { return }
                if !isStreaming {
                    revealed = true
                    return
                }
                withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.22)) {
                    revealed = true
                }
            }
            .onChange(of: isStreaming) { _, active in
                if !active && !revealed {
                    withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.16)) {
                        revealed = true
                    }
                }
            }
    }
}

// MARK: - Native Markdown Selection Serializer

enum AlmaNativeMarkdownSelectionSerializer {
    private struct SemanticRunStyle: Equatable {
        let isCode: Bool
        let isBold: Bool
        let isItalic: Bool
        let isStrike: Bool
        let linkHref: String?
    }

    private struct SemanticRun {
        var text: String
        let style: SemanticRunStyle
    }

    nonisolated static func maxBacktickRun(in text: String) -> Int {
        var maxRun = 0
        var cur = 0
        for ch in text {
            if ch == "`" {
                cur += 1
                if cur > maxRun { maxRun = cur }
            } else {
                cur = 0
            }
        }
        return maxRun
    }

    nonisolated static func makeInlineCode(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !text.isEmpty else { return "" }
        let ticks = String(repeating: "`", count: maxBacktickRun(in: text) + 1)
        let needsPad = text.hasPrefix("`") || text.hasSuffix("`")
            || (text.hasPrefix(" ") && text.hasSuffix(" ") && !text.trimmingCharacters(in: .whitespaces).isEmpty)
        return needsPad ? "\(ticks) \(text) \(ticks)" : "\(ticks)\(text)\(ticks)"
    }

    nonisolated static func makeFence(_ raw: String, language: String?) -> String {
        var body = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if body.hasSuffix("\n") {
            body.removeLast()
        }
        let ticks = String(repeating: "`", count: max(3, maxBacktickRun(in: body) + 1))
        let cleanLang = (language ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init) ?? ""
        return "\(ticks)\(cleanLang)\n\(body)\n\(ticks)"
    }

    nonisolated static func serializeMermaidSource(_ source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return makeFence(source, language: "mermaid")
    }

    nonisolated static func preservingOuterWhitespace(_ inner: String, open: String, close: String) -> String {
        guard !inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return inner }
        var startIdx = inner.startIndex
        while startIdx < inner.endIndex, inner[startIdx].isWhitespace {
            startIdx = inner.index(after: startIdx)
        }
        var endIdx = inner.endIndex
        while endIdx > startIdx {
            let prev = inner.index(before: endIdx)
            if inner[prev].isWhitespace {
                endIdx = prev
            } else {
                break
            }
        }
        return "\(inner[..<startIdx])\(open)\(inner[startIdx..<endIdx])\(close)\(inner[endIdx...])"
    }

    nonisolated static func wrapInline(_ marker: String, _ inner: String) -> String {
        preservingOuterWhitespace(inner, open: marker, close: marker)
    }

    nonisolated static func formatDestination(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let needsAngle = trimmed.contains { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "<" || $0 == ">" }
        if needsAngle {
            let safe = trimmed
                .replacingOccurrences(of: "<", with: "%3C")
                .replacingOccurrences(of: ">", with: "%3E")
            return "<\(safe)>"
        }
        return trimmed
    }

    nonisolated static func serializeTableSelection(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]],
        selectedPlainText: String?,
        fullTablePlainText: String?
    ) -> String {
        let rawSelected = (selectedPlainText ?? "").trimmingCharacters(in: .newlines)
        guard !rawSelected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let rawFull = (fullTablePlainText ?? "").trimmingCharacters(in: .newlines)
        if !headers.isEmpty,
           !rawFull.isEmpty,
           normalizedWhitespace(rawSelected) == normalizedWhitespace(rawFull) {
            return MarkdownTableView.markdownSource(headers: headers, alignments: alignments, rows: rows)
        }
        let rawLines = rawSelected
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty || $0.contains("\t") }
        let matrix = rawLines.map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false).map { cell in
                String(cell).trimmingCharacters(in: CharacterSet(charactersIn: " "))
            }
        }
        let colCount = matrix.map(\.count).max() ?? 0
        guard matrix.count > 1 || colCount > 1 else {
            return rawSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let subHeaders = matrix[0]
        let subRows = Array(matrix.dropFirst())
        let subAligns: [MarkdownTableAlignment] = (0..<colCount).map { idx in
            idx < alignments.count ? alignments[idx] : .leading
        }
        return MarkdownTableView.markdownSource(headers: subHeaders, alignments: subAligns, rows: subRows)
    }

    nonisolated private static func normalizedWhitespace(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    nonisolated private static func blockquoteDepth(for attributeValue: Any?) -> Int {
        guard let attributeValue else { return 0 }
        if let str = attributeValue as? String {
            let parts = str.split(separator: ",").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return max(1, parts.count)
        }
        if let num = attributeValue as? NSNumber {
            return max(1, num.intValue)
        }
        return 1
    }

    nonisolated private static func prefixBlockquote(_ line: String, depth: Int) -> String {
        guard depth > 0 else { return line }
        let prefix = String(repeating: "> ", count: depth)
        return line.isEmpty ? prefix.trimmingCharacters(in: .whitespaces) : "\(prefix)\(line)"
    }

    nonisolated static func serializeAttributedSelection(
        _ attributedString: NSAttributedString,
        range: NSRange,
        headingLevel: Int? = nil,
        codeBlockLanguage: String? = nil
    ) -> String {
        let fullLen = attributedString.length
        guard fullLen > 0,
              range.location != NSNotFound,
              range.length > 0,
              range.location < fullLen else {
            return ""
        }
        let clampedLen = min(range.length, fullLen - range.location)
        let safeRange = NSRange(location: range.location, length: clampedLen)
        let nsFull = attributedString.string as NSString

        if let codeBlockLanguage {
            let picked = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: nsFull, range: safeRange)
            guard !picked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
            let fullLineRange = nsFull.lineRange(for: safeRange)
            let beforeStart = safeRange.location == 0
                || nsFull.character(at: safeRange.location - 1) == 0x0A
                || nsFull.character(at: safeRange.location - 1) == 0x0D
            let selEnd = NSMaxRange(safeRange)
            let afterEnd = selEnd >= fullLen
                || nsFull.character(at: selEnd) == 0x0A
                || nsFull.character(at: selEnd) == 0x0D
            let isWholeOrMultiline = picked.contains("\n")
                || picked.contains("\r")
                || (beforeStart && afterEnd)
                || (safeRange.location == 0 && selEnd == fullLen)
                || (safeRange == fullLineRange)
            return isWholeOrMultiline
                ? makeFence(picked, language: codeBlockLanguage)
                : makeInlineCode(picked)
        }

        let selEnd = NSMaxRange(safeRange)
        let spansMultipleLines = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: nsFull, range: safeRange).contains("\n")
        var outputLines: [String] = []
        var cursor = safeRange.location

        while cursor < selEnd {
            let lineRange = nsFull.lineRange(for: NSRange(location: cursor, length: 0))
            let lineEnd = NSMaxRange(lineRange)
            var contentEnd = lineEnd
            if contentEnd > lineRange.location, nsFull.character(at: contentEnd - 1) == 0x0A {
                contentEnd -= 1
            }
            if contentEnd > lineRange.location, nsFull.character(at: contentEnd - 1) == 0x0D {
                contentEnd -= 1
            }
            let segStart = max(cursor, lineRange.location)
            let segEnd = min(selEnd, contentEnd)
            let segRange = NSRange(location: segStart, length: max(0, segEnd - segStart))
            let inspectIndex = segRange.length > 0 ? segRange.location : (segStart < min(selEnd, lineEnd) ? segStart : NSNotFound)
            let bqDepth = inspectIndex != NSNotFound
                ? blockquoteDepth(for: attributedString.attribute(.almaBlockquoteStripe, at: inspectIndex, effectiveRange: nil))
                : 0
            let isThematicRule = inspectIndex != NSNotFound
                && attributedString.attribute(.almaThematicRule, at: inspectIndex, effectiveRange: nil) != nil

            if isThematicRule {
                outputLines.append(prefixBlockquote("---", depth: bqDepth))
                cursor = max(cursor + 1, lineEnd)
                continue
            }

            if segRange.length == 0 {
                if !outputLines.isEmpty {
                    outputLines.append(prefixBlockquote("", depth: bqDepth))
                }
                cursor = max(cursor + 1, lineEnd)
                continue
            }

            let attrHeadingLevel = (attributedString.attribute(.almaHeadingLevel, at: segRange.location, effectiveRange: nil) as? NSNumber)?.intValue
            let effectiveHeadingLevel = attrHeadingLevel ?? headingLevel
            let atLineStart = (segStart == lineRange.location)
            let fullLinePlain = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(
                in: nsFull,
                range: NSRange(location: lineRange.location, length: max(0, contentEnd - lineRange.location))
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let segPlain = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: nsFull, range: segRange)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let applyHeadingPrefix = (effectiveHeadingLevel != nil) && (atLineStart || segPlain == fullLinePlain)
            let suppressHeadingBold = (effectiveHeadingLevel != nil)

            var mergedRuns: [SemanticRun] = []
            attributedString.enumerateAttributes(in: segRange, options: []) { attrs, runRange, _ in
                let rawRun = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: nsFull, range: runRange)
                guard !rawRun.isEmpty else { return }

                let isCode = (attrs[.almaInlineCodeSemantic] != nil || attrs[.almaInlineCodeChip] != nil)
                var isBold = false
                var isItalic = false
                if !isCode, let font = attrs[.font] as? NSFont {
                    let traits = font.fontDescriptor.symbolicTraits
                    isBold = !suppressHeadingBold && traits.contains(.bold)
                    isItalic = traits.contains(.italic)
                }
                let isStrike = !isCode && (((attrs[.strikethroughStyle] as? NSNumber)?.intValue ?? 0) != 0)
                let linkHref: String? = {
                    guard let linkVal = attrs[.link] else { return nil }
                    let raw: String? = (linkVal as? URL)?.absoluteString ?? (linkVal as? String)
                    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !trimmed.isEmpty,
                          !trimmed.lowercased().hasPrefix("javascript:") else {
                        return nil
                    }
                    return trimmed
                }()
                let style = SemanticRunStyle(
                    isCode: isCode,
                    isBold: isBold,
                    isItalic: isItalic,
                    isStrike: isStrike,
                    linkHref: linkHref
                )
                if let last = mergedRuns.last, last.style == style {
                    mergedRuns[mergedRuns.count - 1].text.append(rawRun)
                } else {
                    mergedRuns.append(SemanticRun(text: rawRun, style: style))
                }
            }

            var lineMarkdown = ""
            for run in mergedRuns {
                var chunk = run.style.isCode ? makeInlineCode(run.text) : run.text
                if !run.style.isCode {
                    if run.style.isBold { chunk = wrapInline("**", chunk) }
                    if run.style.isItalic { chunk = wrapInline("*", chunk) }
                    if run.style.isStrike { chunk = wrapInline("~~", chunk) }
                }
                if let href = run.style.linkHref {
                    chunk = preservingOuterWhitespace(chunk, open: "[", close: "](\(formatDestination(href)))")
                }
                lineMarkdown += chunk
            }

            lineMarkdown = normalizeBulletMarkers(in: lineMarkdown)

            if applyHeadingPrefix, let level = effectiveHeadingLevel {
                let clamped = min(6, max(1, level))
                let trimmed = lineMarkdown.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    lineMarkdown = "\(String(repeating: "#", count: clamped)) \(trimmed)"
                }
            }

            if bqDepth > 0 && (atLineStart || spansMultipleLines || segPlain == fullLinePlain) {
                lineMarkdown = prefixBlockquote(lineMarkdown, depth: bqDepth)
            }

            outputLines.append(lineMarkdown)
            cursor = max(cursor + 1, lineEnd)
        }

        return outputLines.joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static let bulletMarkerMap: [(prefix: String, replacement: String)] = [
        ("•\t", "- "), ("• ", "- "),
        ("◦\t", "- "), ("◦ ", "- "),
        ("▪\t", "- "), ("▪ ", "- "),
        ("☑\t", "- [x] "), ("☑ ", "- [x] "),
        ("☐\t", "- [ ] "), ("☐ ", "- [ ] "),
    ]

    nonisolated static func normalizeBulletMarkers(in line: String) -> String {
        let leadingSpaces = String(line.prefix { $0 == " " || $0 == "\t" })
        let rest = String(line.dropFirst(leadingSpaces.count))
        for entry in bulletMarkerMap where rest.hasPrefix(entry.prefix) {
            return "\(leadingSpaces)\(entry.replacement)\(rest.dropFirst(entry.prefix.count))"
        }
        // Normalize ordered list markers rendered with a tab (`1.\tItem` -> `1. Item`).
        var digitEnd = rest.startIndex
        while digitEnd < rest.endIndex, rest[digitEnd].isASCII && rest[digitEnd].isNumber {
            digitEnd = rest.index(after: digitEnd)
        }
        if digitEnd > rest.startIndex,
           digitEnd < rest.endIndex,
           rest[digitEnd] == "." {
            let afterDot = rest.index(after: digitEnd)
            if afterDot < rest.endIndex, rest[afterDot] == "\t" {
                let afterTab = rest.index(after: afterDot)
                return "\(leadingSpaces)\(rest[..<digitEnd]). \(rest[afterTab...])"
            }
        }
        return line
    }

    nonisolated static func serializeMarkdownBlocks(_ blocks: [MarkdownBlock]) -> String {
        blocks.map { serializeMarkdownBlock($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    nonisolated static func serializeMarkdownBlock(_ block: MarkdownBlock) -> String {
        switch block {
        case let .heading(level, text):
            let clamped = min(6, max(1, level))
            return "\(String(repeating: "#", count: clamped)) \(text)"
        case let .paragraph(text):
            return text
        case let .blockquote(inner):
            let innerMD = serializeMarkdownBlocks(inner)
            guard !innerMD.isEmpty else { return "" }
            return innerMD
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
        case let .list(ordered, startIndex, items):
            var num = startIndex
            var lines: [String] = []
            for item in items {
                if ordered, let explicit = item.explicitNumber {
                    num = explicit
                }
                lines.append(serializeListItem(item, ordered: ordered, number: num, depth: 0))
                num += 1
            }
            return lines.joined(separator: "\n")
        case .thematicBreak:
            return "---"
        case let .table(headers, alignments, rows):
            return MarkdownTableView.markdownSource(headers: headers, alignments: alignments, rows: rows)
        case let .codeBlock(lang, code):
            return makeFence(code, language: lang)
        case let .diffBlock(code):
            return makeFence(code, language: "diff")
        }
    }

    nonisolated static func serializeListItem(
        _ item: MarkdownListItem,
        ordered: Bool,
        number: Int,
        depth: Int
    ) -> String {
        let indent = String(repeating: "  ", count: depth)
        let marker: String
        if ordered {
            marker = "\(number). "
        } else if item.isTask {
            marker = item.isChecked ? "- [x] " : "- [ ] "
        } else {
            marker = "- "
        }
        var parts: [String] = []
        let head = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append(head.isEmpty ? "\(indent)\(marker)" : "\(indent)\(marker)\(head)")
        for child in item.children {
            switch child {
            case let .list(childOrdered, childStart, childItems):
                var childNum = childStart
                for childItem in childItems {
                    if childOrdered, let explicit = childItem.explicitNumber {
                        childNum = explicit
                    }
                    parts.append(serializeListItem(childItem, ordered: childOrdered, number: childNum, depth: depth + 1))
                    childNum += 1
                }
            default:
                let childMD = serializeMarkdownBlock(child)
                if !childMD.isEmpty {
                    let indented = childMD
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map { $0.isEmpty ? "" : "\(indent)  \($0)" }
                        .joined(separator: "\n")
                    parts.append(indented)
                }
            }
        }
        return parts.joined(separator: "\n")
    }
}
