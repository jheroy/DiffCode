import AppKit
import SwiftUI

// MARK: - Composer Live Rich-Text Markdown Parser & Editing Engine

/// Pure-Swift live Markdown parser, editing helpers (list/quote/code-block continuation,
/// indentation, surround-selection, shortcuts), and AppKit `NSTextView` live-preview styler
/// for Agent composer inputs.
///
/// The underlying `NSTextStorage` always stores canonical Markdown source text (plus inline
/// attachment placeholders `\u{FFFC}`), guaranteeing lossless serialization, IME composition safety,
/// native undo/redo, and exact `@`/`/` completion offsets.
enum AlmaComposerMarkdownParser {
    struct InlineMarks: OptionSet, Hashable, Sendable {
        let rawValue: UInt8
        static let bold = InlineMarks(rawValue: 1 << 0)
        static let italic = InlineMarks(rawValue: 1 << 1)
        static let strikethrough = InlineMarks(rawValue: 1 << 2)
        static let code = InlineMarks(rawValue: 1 << 3)
    }

    struct InlineSpan: Equatable, Sendable {
        let groupID: Int
        let fullRange: NSRange
        let openDelimiterRange: NSRange
        let contentRange: NSRange
        let closeDelimiterRange: NSRange
        let marks: InlineMarks
    }

    struct InlineStyledGroup: Equatable, Sendable {
        let id: Int
        let fullRange: NSRange
        let spans: [InlineSpan]
    }

    struct CodeLine: Equatable, Sendable {
        let range: NSRange
        let text: String
    }

    struct CodeBlockInfo: Equatable, Sendable {
        let fullRange: NSRange
        let openLineIndex: Int
        let openLineRange: NSRange
        let closeLineRange: NSRange?
        let bodyRange: NSRange
        let fence: String
        let language: String
        let codeLines: [CodeLine]

        var isClosed: Bool { closeLineRange != nil }
    }

    /// Single shared list prefix parser used by both document classification and list editing.
    struct ParsedListPrefix: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case bullet(Character)
            case ordered(numberText: String, delimiter: Character)
            case task(isChecked: Bool, bracketOffsetUTF16: Int)
        }

        let indent: String
        let indentSpaces: Int
        let indentWidth: Int
        let kind: Kind
        let markerEndUTF16: Int

        nonisolated static func measureIndentWidth(_ str: String) -> Int {
            var col = 0
            for ch in str {
                if ch == " " { col += 1 }
                else if ch == "\t" { col += 4 - (col % 4) }
                else { break }
            }
            return col
        }

        nonisolated func nextLineMarker() -> String {
            switch kind {
            case .bullet(let ch):
                return "\(indent)\(ch) "
            case .task:
                return "\(indent)- [ ] "
            case .ordered(let numberText, let delimiter):
                return "\(indent)\(Self.incrementNumberText(numberText))\(delimiter) "
            }
        }

        nonisolated static func incrementNumberText(_ numberText: String) -> String {
            guard let num = Int(numberText), num < Int.max - 1 else { return numberText }
            let raw = String(num + 1)
            if numberText.hasPrefix("0"), raw.count < numberText.count {
                return String(repeating: "0", count: numberText.count - raw.count) + raw
            }
            return raw
        }
    }

    enum LineKind: Equatable, Sendable {
        case paragraph
        case heading(level: Int, markerRange: NSRange, contentRange: NSRange)
        case blockquote(depth: Int, markerRange: NSRange, contentRange: NSRange)
        case bulletList(indent: Int, markerRange: NSRange, contentRange: NSRange)
        case orderedList(indent: Int, numberText: String, delimiter: Character, markerRange: NSRange, contentRange: NSRange)
        case taskList(indent: Int, isChecked: Bool, markerRange: NSRange, checkboxBracketRange: NSRange, contentRange: NSRange)
        case thematicBreak
        case codeFenceOpen(blockIndex: Int)
        case codeFenceBody(blockIndex: Int)
        case codeFenceClose(blockIndex: Int)
    }

    struct ParsedLine: Equatable, Sendable {
        let lineRange: NSRange        // excludes trailing \n
        let lineWithNewlineRange: NSRange
        let kind: LineKind
    }

    struct DocumentLayout: Equatable, Sendable {
        let lines: [ParsedLine]
        let codeBlocks: [CodeBlockInfo]
        let inlineGroups: [InlineStyledGroup]
    }

    // MARK: - Shared List Prefix Parser

    nonisolated static func parseListPrefix(_ line: String) -> ParsedListPrefix? {
        let ns = line as NSString
        let len = ns.length
        var indentEnd = 0
        var indentSpaces = 0
        while indentEnd < len {
            let u = ns.character(at: indentEnd)
            if u == 0x20 {
                indentEnd += 1
                indentSpaces += 1
            } else if u == 0x09 {
                indentEnd += 1
                indentSpaces += 2
            } else {
                break
            }
        }
        guard indentEnd < len else { return nil }
        let indent = ns.substring(with: NSRange(location: 0, length: indentEnd))
        let indentWidth = ParsedListPrefix.measureIndentWidth(indent)
        let first = ns.character(at: indentEnd)

        if first == 0x2D || first == 0x2A || first == 0x2B { // '-', '*', '+'
            let afterBullet = indentEnd + 1
            guard afterBullet < len, (ns.character(at: afterBullet) == 0x20 || ns.character(at: afterBullet) == 0x09) else {
                return nil
            }
            var afterSpace = afterBullet
            while afterSpace < len, (ns.character(at: afterSpace) == 0x20 || ns.character(at: afterSpace) == 0x09) {
                afterSpace += 1
            }
            if first == 0x2D,
               afterSpace + 3 <= len,
               ns.character(at: afterSpace) == 0x5B,     // '['
               ns.character(at: afterSpace + 2) == 0x5D { // ']'
                let state = ns.character(at: afterSpace + 1)
                if state == 0x20 || state == 0x78 || state == 0x58 {
                    let afterBracket = afterSpace + 3
                    if afterBracket == len || ns.character(at: afterBracket) == 0x20 || ns.character(at: afterBracket) == 0x09 {
                        let end = afterBracket < len ? afterBracket + 1 : afterBracket
                        return ParsedListPrefix(
                            indent: indent,
                            indentSpaces: indentSpaces,
                            indentWidth: indentWidth,
                            kind: .task(isChecked: state != 0x20, bracketOffsetUTF16: afterSpace),
                            markerEndUTF16: end
                        )
                    }
                }
            }
            let bulletChar = Character(UnicodeScalar(first)!)
            return ParsedListPrefix(
                indent: indent,
                indentSpaces: indentSpaces,
                indentWidth: indentWidth,
                kind: .bullet(bulletChar),
                markerEndUTF16: afterSpace
            )
        }

        if first >= 0x30 && first <= 0x39 {
            var pos = indentEnd
            while pos < len, ns.character(at: pos) >= 0x30, ns.character(at: pos) <= 0x39, (pos - indentEnd) < 9 {
                pos += 1
            }
            guard pos > indentEnd, pos + 1 < len else { return nil }
            let delim = ns.character(at: pos)
            let space = ns.character(at: pos + 1)
            guard (delim == 0x2E || delim == 0x29), (space == 0x20 || space == 0x09) else { return nil }
            var afterSpace = pos + 1
            while afterSpace < len, (ns.character(at: afterSpace) == 0x20 || ns.character(at: afterSpace) == 0x09) {
                afterSpace += 1
            }
            let numText = ns.substring(with: NSRange(location: indentEnd, length: pos - indentEnd))
            return ParsedListPrefix(
                indent: indent,
                indentSpaces: indentSpaces,
                indentWidth: indentWidth,
                kind: .ordered(numberText: numText, delimiter: delim == 0x29 ? ")" : "."),
                markerEndUTF16: afterSpace
            )
        }

        return nil
    }

    // MARK: - Block Parsing

    nonisolated static func parseDocument(_ text: String) -> DocumentLayout {
        let ns = text as NSString
        let totalLen = ns.length
        guard totalLen > 0 else {
            return DocumentLayout(lines: [], codeBlocks: [], inlineGroups: [])
        }

        var rawLines: [(range: NSRange, withNewline: NSRange, text: String)] = []
        var offset = 0
        while offset <= totalLen {
            let searchRange = NSRange(location: offset, length: totalLen - offset)
            let nlRange = ns.range(of: "\n", options: [], range: searchRange)
            if nlRange.location == NSNotFound {
                let r = NSRange(location: offset, length: totalLen - offset)
                rawLines.append((r, r, ns.substring(with: r)))
                break
            } else {
                let r = NSRange(location: offset, length: nlRange.location - offset)
                let withNL = NSRange(location: offset, length: nlRange.location - offset + 1)
                rawLines.append((r, withNL, ns.substring(with: r)))
                offset = nlRange.location + 1
                if offset == totalLen {
                    let tail = NSRange(location: totalLen, length: 0)
                    rawLines.append((tail, tail, ""))
                    break
                }
            }
        }

        var parsedLines: [ParsedLine] = []
        parsedLines.reserveCapacity(rawLines.count)
        var codeBlocks: [CodeBlockInfo] = []
        var inlineGroups: [InlineStyledGroup] = []
        var nextGroupID = 0

        var idx = 0
        while idx < rawLines.count {
            let entry = rawLines[idx]
            if let opener = parseOpeningFence(entry.text) {
                let blockIdx = codeBlocks.count
                let openLineIdx = parsedLines.count
                let openRange = entry.range
                parsedLines.append(ParsedLine(
                    lineRange: entry.range,
                    lineWithNewlineRange: entry.withNewline,
                    kind: .codeFenceOpen(blockIndex: blockIdx)
                ))
                var bodyLines: [CodeLine] = []
                var closeRange: NSRange? = nil
                var fullEnd = entry.range.location + entry.range.length
                idx += 1

                while idx < rawLines.count {
                    let cand = rawLines[idx]
                    if isClosingFence(cand.text, matching: opener.fence) {
                        closeRange = cand.range
                        fullEnd = cand.range.location + cand.range.length
                        parsedLines.append(ParsedLine(
                            lineRange: cand.range,
                            lineWithNewlineRange: cand.withNewline,
                            kind: .codeFenceClose(blockIndex: blockIdx)
                        ))
                        idx += 1
                        break
                    }
                    bodyLines.append(CodeLine(range: cand.range, text: cand.text))
                    fullEnd = cand.range.location + cand.range.length
                    parsedLines.append(ParsedLine(
                        lineRange: cand.range,
                        lineWithNewlineRange: cand.withNewline,
                        kind: .codeFenceBody(blockIndex: blockIdx)
                    ))
                    idx += 1
                }

                let hasNewlineAfterOpen = entry.withNewline.length > entry.range.length
                let bodyStart = min(totalLen, openRange.location + openRange.length + (hasNewlineAfterOpen ? 1 : 0))
                let bodyEnd: Int = {
                    if let closeRange {
                        return max(bodyStart, closeRange.location > 0 ? closeRange.location - 1 : closeRange.location)
                    }
                    return fullEnd
                }()
                let bodyRange = NSRange(location: bodyStart, length: max(0, bodyEnd - bodyStart))
                let fullRange = NSRange(location: openRange.location, length: max(0, fullEnd - openRange.location))
                codeBlocks.append(CodeBlockInfo(
                    fullRange: fullRange,
                    openLineIndex: openLineIdx,
                    openLineRange: openRange,
                    closeLineRange: closeRange,
                    bodyRange: bodyRange,
                    fence: opener.fence,
                    language: opener.language,
                    codeLines: bodyLines
                ))
                continue
            }

            let kind = classifyLine(entry.text, lineRange: entry.range)
            parsedLines.append(ParsedLine(
                lineRange: entry.range,
                lineWithNewlineRange: entry.withNewline,
                kind: kind
            ))

            let inlineSearchRange: NSRange? = {
                switch kind {
                case .paragraph:
                    return entry.range
                case .heading(_, _, let contentRange),
                     .blockquote(_, _, let contentRange),
                     .bulletList(_, _, let contentRange),
                     .orderedList(_, _, _, _, let contentRange),
                     .taskList(_, _, _, _, let contentRange):
                    return contentRange
                case .thematicBreak, .codeFenceOpen, .codeFenceBody, .codeFenceClose:
                    return nil
                }
            }()

            if let searchRange = inlineSearchRange, searchRange.length > 0 {
                let sub = ns.substring(with: searchRange)
                let groups = parseInlineGroups(in: sub, baseOffset: searchRange.location, nextGroupID: &nextGroupID)
                inlineGroups.append(contentsOf: groups)
            }
            idx += 1
        }

        return DocumentLayout(lines: parsedLines, codeBlocks: codeBlocks, inlineGroups: inlineGroups)
    }

    nonisolated static func parseOpeningFence(_ line: String) -> (fence: String, language: String)? {
        let trimmedLeft = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmedLeft.count
        guard leadingSpaces <= 3, let first = trimmedLeft.first, first == "`" || first == "~" else {
            return nil
        }
        var count = 0
        for ch in trimmedLeft {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmedLeft.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && rest.contains("`") { return nil }
        return (String(repeating: String(first), count: count), rest)
    }

    nonisolated static func isClosingFence(_ line: String, matching openerFence: String) -> Bool {
        guard let ch = openerFence.first else { return false }
        let trimmedLeft = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmedLeft.count
        guard leadingSpaces <= 3 else { return false }
        var count = 0
        for c in trimmedLeft {
            if c == ch { count += 1 } else { break }
        }
        guard count >= openerFence.count else { return false }
        return trimmedLeft.dropFirst(count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    private nonisolated static func classifyLine(_ line: String, lineRange: NSRange) -> LineKind {
        let ns = line as NSString
        let len = ns.length
        guard len > 0 else { return .paragraph }

        var leadingUTF16 = 0
        var indentSpaces = 0
        while leadingUTF16 < len {
            let u = ns.character(at: leadingUTF16)
            if u == 0x20 {
                leadingUTF16 += 1
                indentSpaces += 1
            } else if u == 0x09 {
                leadingUTF16 += 1
                indentSpaces += 2
            } else {
                break
            }
        }
        if leadingUTF16 == len { return .paragraph }

        // 1. Thematic break (---, ***, ___)
        if indentSpaces <= 3 {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let compact = trimmed.filter { $0 != " " && $0 != "\t" }
            if compact.count >= 3,
               let first = compact.first,
               (first == "-" || first == "*" || first == "_"),
               compact.allSatisfy({ $0 == first }) {
                return .thematicBreak
            }
        }

        // 2. ATX Heading (# .. ###### followed by space)
        if indentSpaces <= 3, ns.character(at: leadingUTF16) == 0x23 { // '#'
            var hashCount = 0
            var pos = leadingUTF16
            while pos < len, ns.character(at: pos) == 0x23, hashCount < 7 {
                hashCount += 1
                pos += 1
            }
            if (1...6).contains(hashCount), pos < len, (ns.character(at: pos) == 0x20 || ns.character(at: pos) == 0x09) {
                var afterSpaces = pos
                while afterSpaces < len, (ns.character(at: afterSpaces) == 0x20 || ns.character(at: afterSpaces) == 0x09) {
                    afterSpaces += 1
                }
                let markerRange = NSRange(location: lineRange.location, length: afterSpaces)
                let contentRange = NSRange(location: lineRange.location + afterSpaces, length: max(0, len - afterSpaces))
                return .heading(level: hashCount, markerRange: markerRange, contentRange: contentRange)
            }
        }

        // 3. Blockquote (> or >> ...)
        if indentSpaces <= 3, ns.character(at: leadingUTF16) == 0x3E { // '>'
            var pos = leadingUTF16
            var depth = 0
            while pos < len, ns.character(at: pos) == 0x3E {
                depth += 1
                pos += 1
                if pos < len, ns.character(at: pos) == 0x20 {
                    pos += 1
                }
            }
            let markerRange = NSRange(location: lineRange.location, length: pos)
            let contentRange = NSRange(location: lineRange.location + pos, length: max(0, len - pos))
            return .blockquote(depth: depth, markerRange: markerRange, contentRange: contentRange)
        }

        // 4. Bullet / Task / Ordered lists (via shared `parseListPrefix`)
        if let list = parseListPrefix(line) {
            let markerRange = NSRange(location: lineRange.location, length: list.markerEndUTF16)
            let contentRange = NSRange(location: lineRange.location + list.markerEndUTF16, length: max(0, len - list.markerEndUTF16))
            switch list.kind {
            case .bullet:
                return .bulletList(indent: list.indentSpaces, markerRange: markerRange, contentRange: contentRange)
            case .task(let isChecked, let bracketOffset):
                return .taskList(
                    indent: list.indentSpaces,
                    isChecked: isChecked,
                    markerRange: markerRange,
                    checkboxBracketRange: NSRange(location: lineRange.location + bracketOffset, length: 3),
                    contentRange: contentRange
                )
            case .ordered(let numberText, let delimiter):
                return .orderedList(
                    indent: list.indentSpaces,
                    numberText: numberText,
                    delimiter: delimiter,
                    markerRange: markerRange,
                    contentRange: contentRange
                )
            }
        }

        return .paragraph
    }

    // MARK: - Inline Parsing (mirroring t3code `composer-rich-text.ts`)

    private struct DelimiterFrame {
        let delimiter: String
        let mark: InlineMarks
        let openStartUTF16: Int
        let openLenUTF16: Int
        var childSpans: [InlineSpan]
    }

    nonisolated static func parseInlineGroups(
        in text: String,
        baseOffset: Int,
        nextGroupID: inout Int
    ) -> [InlineStyledGroup] {
        guard !text.isEmpty else { return [] }
        var hasTrigger = false
        for b in text.utf8 {
            if b == 0x2A || b == 0x5F || b == 0x7E || b == 0x60 {
                hasTrigger = true
                break
            }
        }
        guard hasTrigger else { return [] }

        let literalUnderscoreUTF16 = literalUnderscoreUTF16Offsets(in: text)
        let ns = text as NSString
        let len = ns.length

        var completedSpans: [InlineSpan] = []
        var stack: [DelimiterFrame] = []

        func isWordCodeUnit(_ u: unichar) -> Bool {
            if u == 0x5F { return true }
            if (u >= 0x30 && u <= 0x39) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) { return true }
            if let scalar = UnicodeScalar(u) {
                return CharacterSet.alphanumerics.contains(scalar)
            }
            return false
        }

        func isWhitespaceCodeUnit(_ u: unichar) -> Bool {
            u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D
        }

        var i = 0
        while i < len {
            let u = ns.character(at: i)

            if u == 0x5C { // '\'
                i = min(len, i + 2)
                continue
            }

            if u == 0xFFFC {
                i += 1
                continue
            }

            if u == 0x60 { // '`'
                var runEnd = i
                while runEnd < len, ns.character(at: runEnd) == 0x60 {
                    runEnd += 1
                }
                let runLen = runEnd - i
                if runLen == 1 {
                    let searchStart = i + 1
                    let closeRange = ns.range(of: "`", options: [], range: NSRange(location: searchStart, length: len - searchStart))
                    if closeRange.location != NSNotFound, closeRange.location > searchStart {
                        let afterClose = closeRange.location + 1
                        let nextIsTick = afterClose < len && ns.character(at: afterClose) == 0x60
                        let contentSub = ns.substring(with: NSRange(location: searchStart, length: closeRange.location - searchStart))
                        if !nextIsTick && !contentSub.contains("\n") && !contentSub.contains("\u{FFFC}") {
                            let span = InlineSpan(
                                groupID: -1,
                                fullRange: NSRange(location: baseOffset + i, length: afterClose - i),
                                openDelimiterRange: NSRange(location: baseOffset + i, length: 1),
                                contentRange: NSRange(location: baseOffset + searchStart, length: closeRange.location - searchStart),
                                closeDelimiterRange: NSRange(location: baseOffset + closeRange.location, length: 1),
                                marks: .code
                            )
                            if stack.isEmpty {
                                completedSpans.append(span)
                            } else {
                                stack[stack.count - 1].childSpans.append(span)
                            }
                            i = afterClose
                            continue
                        }
                    }
                }
                i = runEnd
                continue
            }

            if u != 0x2A && u != 0x5F && u != 0x7E {
                i += 1
                continue
            }

            var runEnd = i
            while runEnd < len, ns.character(at: runEnd) == u {
                runEnd += 1
            }

            if u == 0x5F && literalUnderscoreUTF16.contains(i) {
                i = runEnd
                continue
            }

            let hasBefore = i > 0
            let hasAfter = runEnd < len
            let beforeUnit: unichar = hasBefore ? ns.character(at: i - 1) : 0
            let afterUnit: unichar = hasAfter ? ns.character(at: runEnd) : 0
            let wordBefore = hasBefore && isWordCodeUnit(beforeUnit)
            let wordAfter = hasAfter && isWordCodeUnit(afterUnit)

            let canClose = hasBefore && !isWhitespaceCodeUnit(beforeUnit) && (u != 0x5F || !wordAfter)
            let canOpen = hasAfter && !isWhitespaceCodeUnit(afterUnit) && (u != 0x5F || !wordBefore)

            let delimChar = String(UnicodeScalar(u)!)
            var cursor = i
            while cursor < runEnd {
                let remaining = runEnd - cursor
                let top = stack.last
                let opensNestedBold = (top?.mark == .italic)
                    && remaining == 2
                    && canOpen
                    && (u == 0x2A || u == 0x5F)
                    && !stack.contains(where: { $0.mark == .bold })

                if !opensNestedBold,
                   canClose,
                   let top,
                   top.delimiter.first == delimChar.first,
                   top.openLenUTF16 <= remaining {
                    let frame = stack.removeLast()
                    let closeStart = cursor
                    let closeLen = frame.openLenUTF16
                    let contentStart = frame.openStartUTF16 + frame.openLenUTF16
                    let contentLen = max(0, closeStart - contentStart)
                    if contentLen > 0 {
                        let span = InlineSpan(
                            groupID: -1,
                            fullRange: NSRange(location: baseOffset + frame.openStartUTF16, length: (closeStart + closeLen) - frame.openStartUTF16),
                            openDelimiterRange: NSRange(location: baseOffset + frame.openStartUTF16, length: frame.openLenUTF16),
                            contentRange: NSRange(location: baseOffset + contentStart, length: contentLen),
                            closeDelimiterRange: NSRange(location: baseOffset + closeStart, length: closeLen),
                            marks: frame.mark
                        )
                        if stack.isEmpty {
                            completedSpans.append(span)
                            completedSpans.append(contentsOf: frame.childSpans)
                        } else {
                            stack[stack.count - 1].childSpans.append(span)
                            stack[stack.count - 1].childSpans.append(contentsOf: frame.childSpans)
                        }
                    } else {
                        if stack.isEmpty {
                            completedSpans.append(contentsOf: frame.childSpans)
                        } else {
                            stack[stack.count - 1].childSpans.append(contentsOf: frame.childSpans)
                        }
                    }
                    cursor += closeLen
                } else if canOpen && (u != 0x7E || remaining >= 2) {
                    let delimLen = (u == 0x7E || remaining >= 2) ? 2 : 1
                    let mark: InlineMarks = (u == 0x7E) ? .strikethrough : (delimLen == 2 ? .bold : .italic)
                    if stack.contains(where: { $0.mark == mark }) {
                        cursor = runEnd
                        continue
                    }
                    stack.append(DelimiterFrame(
                        delimiter: String(repeating: delimChar, count: delimLen),
                        mark: mark,
                        openStartUTF16: cursor,
                        openLenUTF16: delimLen,
                        childSpans: []
                    ))
                    cursor += delimLen
                } else {
                    cursor = runEnd
                }
            }
            i = runEnd
        }

        for frame in stack {
            completedSpans.append(contentsOf: frame.childSpans)
        }

        guard !completedSpans.isEmpty else { return [] }

        let sorted = completedSpans.sorted {
            if $0.fullRange.location != $1.fullRange.location {
                return $0.fullRange.location < $1.fullRange.location
            }
            return $0.fullRange.length > $1.fullRange.length
        }

        var groups: [InlineStyledGroup] = []
        var curStart = sorted[0].fullRange.location
        var curEnd = sorted[0].fullRange.location + sorted[0].fullRange.length
        var curSpans: [InlineSpan] = []

        func flushGroup() {
            let gid = nextGroupID
            nextGroupID += 1
            let tagged = curSpans.map {
                InlineSpan(
                    groupID: gid,
                    fullRange: $0.fullRange,
                    openDelimiterRange: $0.openDelimiterRange,
                    contentRange: $0.contentRange,
                    closeDelimiterRange: $0.closeDelimiterRange,
                    marks: $0.marks
                )
            }
            groups.append(InlineStyledGroup(
                id: gid,
                fullRange: NSRange(location: curStart, length: curEnd - curStart),
                spans: tagged
            ))
            curSpans.removeAll(keepingCapacity: true)
        }

        for span in sorted {
            let sStart = span.fullRange.location
            let sEnd = sStart + span.fullRange.length
            if !curSpans.isEmpty && sStart >= curEnd {
                flushGroup()
                curStart = sStart
                curEnd = sEnd
            } else {
                curEnd = max(curEnd, sEnd)
            }
            curSpans.append(span)
        }
        if !curSpans.isEmpty {
            flushGroup()
        }

        return groups
    }

    private nonisolated static func literalUnderscoreUTF16Offsets(in text: String) -> Set<Int> {
        let indices = MarkdownInlineRichParser.findPathLiteralUnderscoreIndices(in: text)
        guard !indices.isEmpty else { return [] }
        var offsets: Set<Int> = []
        offsets.reserveCapacity(indices.count)
        for idx in indices {
            offsets.insert(idx.utf16Offset(in: text))
        }
        return offsets
    }
}

// MARK: - Smart Markdown Editing Helpers (List/Quote/CodeBlock/Surround/Shortcuts)

enum AlmaComposerMarkdownEditing {
    struct AtomicReplacement: Equatable, Sendable {
        let range: NSRange
        let text: String
    }

    /// Represents one or more non-overlapping local text replacements applied in descending offset order
    /// within a single undo group so inline `NSTextAttachment` chips (`\u{FFFC}`) outside edited prefixes remain intact.
    struct TextEdit: Equatable, Sendable {
        let replacements: [AtomicReplacement]
        let selectionAfter: NSRange

        nonisolated init(replacements: [AtomicReplacement], selectionAfter: NSRange) {
            self.replacements = replacements
            self.selectionAfter = selectionAfter
        }

        nonisolated init(replaceRange: NSRange, replacement: String, selectionAfter: NSRange) {
            self.replacements = [AtomicReplacement(range: replaceRange, text: replacement)]
            self.selectionAfter = selectionAfter
        }

        nonisolated var singleReplacement: String? {
            replacements.count == 1 ? replacements[0].text : nil
        }

        nonisolated func applying(to source: String) -> String {
            let mutable = NSMutableString(string: source)
            for rep in replacements.sorted(by: { $0.range.location > $1.range.location }) {
                mutable.replaceCharacters(in: rep.range, with: rep.text)
            }
            return mutable as String
        }
    }

    enum FormattingShortcut: Equatable, Sendable {
        case bold
        case italic
        case code
        case strikethrough

        var delimiter: String {
            switch self {
            case .bold: return "**"
            case .italic: return "*"
            case .code: return "`"
            case .strikethrough: return "~~"
            }
        }
    }

    private nonisolated static func lineBounds(in ns: NSString, at utf16Pos: Int) -> (start: Int, end: Int, text: String) {
        let clamped = min(max(0, utf16Pos), ns.length)
        var start = clamped
        while start > 0, ns.character(at: start - 1) != 0x0A {
            start -= 1
        }
        var end = clamped
        while end < ns.length, ns.character(at: end) != 0x0A {
            end += 1
        }
        let text = ns.substring(with: NSRange(location: start, length: end - start))
        return (start, end, text)
    }

    private nonisolated static func leadingWhitespace(of line: String) -> String {
        var end = line.startIndex
        while end < line.endIndex, line[end] == " " || line[end] == "\t" {
            end = line.index(after: end)
        }
        return String(line[..<end])
    }

    private nonisolated static func parsedLine(
        at utf16Location: Int,
        in layout: AlmaComposerMarkdownParser.DocumentLayout
    ) -> AlmaComposerMarkdownParser.ParsedLine? {
        for line in layout.lines {
            let start = line.lineRange.location
            let end = start + line.lineRange.length
            if utf16Location >= start && utf16Location <= end {
                return line
            }
        }
        return nil
    }

    private nonisolated static func activeCodeBlock(
        in layout: AlmaComposerMarkdownParser.DocumentLayout,
        for selection: NSRange
    ) -> AlmaComposerMarkdownParser.CodeBlockInfo? {
        let selStart = selection.location
        let selEnd = selection.location + selection.length
        for block in layout.codeBlocks {
            let openLineEnd = block.openLineRange.location + block.openLineRange.length
            guard selStart > openLineEnd else { continue }
            let bodyStart = block.bodyRange.location
            let bodyEnd = block.bodyRange.location + block.bodyRange.length
            if selStart >= bodyStart && selEnd <= bodyEnd {
                return block
            }
        }
        return nil
    }

    /// Returns whether plain `Enter` should be captured by the Markdown editor (inside a code block body,
    /// or at the end of an opening code fence line — never a closing fence line).
    nonisolated static func shouldCapturePlainEnter(in text: String, selection: NSRange) -> Bool {
        guard selection.length == 0 else { return false }
        let layout = AlmaComposerMarkdownParser.parseDocument(text)
        if activeCodeBlock(in: layout, for: selection) != nil {
            return true
        }
        if let line = parsedLine(at: selection.location, in: layout),
           case .codeFenceOpen = line.kind,
           selection.location == line.lineRange.location + line.lineRange.length {
            return true
        }
        return false
    }

    /// Computes a smart newline edit (code fence creation/indentation/exit, list continuation/exit, quote continuation/exit).
    /// When `isPlainEnter` is `true`, only code-block rules run; list/quote rules run on `Shift+Enter` (`isPlainEnter == false`).
    nonisolated static func editForNewline(
        in text: String,
        selection: NSRange,
        isPlainEnter: Bool
    ) -> TextEdit? {
        let ns = text as NSString
        let layout = AlmaComposerMarkdownParser.parseDocument(text)

        // 1. Inside an existing fenced code block body
        if let block = activeCodeBlock(in: layout, for: selection) {
            if selection.length == 0 {
                let line = lineBounds(in: ns, at: selection.location)
                // Double trailing blank lines at the end of a code block -> exit block cleanly
                let bodyEnd = block.bodyRange.location + block.bodyRange.length
                if selection.location == bodyEnd,
                   line.text.trimmingCharacters(in: .whitespaces).isEmpty,
                   line.start > block.bodyRange.location {
                    let prevLine = lineBounds(in: ns, at: line.start - 1)
                    if prevLine.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        let deleteStart = max(block.bodyRange.location, prevLine.start > block.bodyRange.location ? prevLine.start - 1 : prevLine.start)
                        let deleteEnd = block.closeLineRange.map { $0.location + $0.length } ?? bodyEnd
                        let removeRange = NSRange(location: deleteStart, length: deleteEnd - deleteStart)
                        let replacement = "\n\(block.fence)\n"
                        let caret = removeRange.location + (replacement as NSString).length
                        return TextEdit(
                            replaceRange: removeRange,
                            replacement: replacement,
                            selectionAfter: NSRange(location: caret, length: 0)
                        )
                    }
                }
            }

            // Inherit leading indentation inside code block
            let line = lineBounds(in: ns, at: selection.location)
            let beforeCursor = ns.substring(with: NSRange(location: line.start, length: max(0, selection.location - line.start)))
            let indent = leadingWhitespace(of: beforeCursor)
            let insertion = "\n" + indent
            let nextCaret = selection.location + (insertion as NSString).length
            return TextEdit(
                replaceRange: selection,
                replacement: insertion,
                selectionAfter: NSRange(location: nextCaret, length: 0)
            )
        }

        // 2. Opening a fenced code block (strictly `.codeFenceOpen`, never `.codeFenceClose`)
        if selection.length == 0,
           let parsed = parsedLine(at: selection.location, in: layout),
           case .codeFenceOpen(let blockIdx) = parsed.kind,
           selection.location == parsed.lineRange.location + parsed.lineRange.length {
            let block = layout.codeBlocks[blockIdx]
            if block.isClosed {
                return TextEdit(
                    replaceRange: selection,
                    replacement: "\n",
                    selectionAfter: NSRange(location: selection.location + 1, length: 0)
                )
            }
            return TextEdit(
                replaceRange: selection,
                replacement: "\n\n\(block.fence)",
                selectionAfter: NSRange(location: selection.location + 1, length: 0)
            )
        }

        guard !isPlainEnter, selection.length == 0 else { return nil }

        let line = lineBounds(in: ns, at: selection.location)

        // 3. List continuation & empty list item exit (bullet, ordered, task)
        if let parsed = AlmaComposerMarkdownParser.parseListPrefix(line.text) {
            let markerEnd = line.start + parsed.markerEndUTF16
            if selection.location >= markerEnd {
                let trailingContent = ns.substring(with: NSRange(location: markerEnd, length: line.end - markerEnd))
                if trailingContent.trimmingCharacters(in: .whitespaces).isEmpty {
                    let prefixRange = NSRange(location: line.start, length: line.end - line.start)
                    if let parent = findParentListPrefix(in: ns, beforeLineStart: line.start, childIndentWidth: parsed.indentWidth) {
                        let replacement = parent.nextLineMarker()
                        return TextEdit(
                            replaceRange: prefixRange,
                            replacement: replacement,
                            selectionAfter: NSRange(location: line.start + (replacement as NSString).length, length: 0)
                        )
                    }
                    return TextEdit(
                        replaceRange: prefixRange,
                        replacement: "",
                        selectionAfter: NSRange(location: line.start, length: 0)
                    )
                }

                // Non-empty item: insert next marker at caret + localize number renumbering on following items
                let nextMarker = parsed.nextLineMarker()
                let insertion = "\n" + nextMarker
                let caretAfter = selection.location + (insertion as NSString).length
                var replacements = [AtomicReplacement(range: selection, text: insertion)]

                if case .ordered(let numberText, let delimiter) = parsed.kind,
                   let baseNum = Int(numberText) {
                    let followUps = renumberFollowingOrderedItems(
                        in: ns,
                        afterLineEnd: line.end,
                        indentWidth: parsed.indentWidth,
                        delimiter: delimiter,
                        startExpected: baseNum + 2
                    )
                    replacements.append(contentsOf: followUps)
                }

                return TextEdit(
                    replacements: replacements,
                    selectionAfter: NSRange(location: caretAfter, length: 0)
                )
            }
        }

        // 4. Blockquote continuation & empty blockquote exit
        let trimmedLeft = line.text.drop(while: { $0 == " " })
        let leadingSpaces = line.text.count - trimmedLeft.count
        if leadingSpaces <= 3, trimmedLeft.first == ">" {
            var quotePrefix = String(repeating: " ", count: leadingSpaces)
            var rest = trimmedLeft
            while rest.first == ">" {
                quotePrefix.append(">")
                rest = rest.dropFirst()
                if rest.first == " " {
                    quotePrefix.append(" ")
                    rest = rest.dropFirst()
                }
            }
            let prefixLen = (quotePrefix as NSString).length
            if selection.location >= line.start + prefixLen {
                if rest.trimmingCharacters(in: .whitespaces).isEmpty {
                    let replaceRange = NSRange(location: line.start, length: line.end - line.start)
                    return TextEdit(
                        replaceRange: replaceRange,
                        replacement: "",
                        selectionAfter: NSRange(location: line.start, length: 0)
                    )
                }
                let normalizedPrefix = quotePrefix.hasSuffix(" ") ? quotePrefix : (quotePrefix + " ")
                let insertion = "\n" + normalizedPrefix
                return TextEdit(
                    replaceRange: selection,
                    replacement: insertion,
                    selectionAfter: NSRange(location: selection.location + (insertion as NSString).length, length: 0)
                )
            }
        }

        return nil
    }

    private nonisolated static func findParentListPrefix(
        in ns: NSString,
        beforeLineStart lineStart: Int,
        childIndentWidth: Int
    ) -> AlmaComposerMarkdownParser.ParsedListPrefix? {
        guard childIndentWidth > 0 else { return nil }
        var cursor = lineStart
        while cursor > 0 {
            let prev = lineBounds(in: ns, at: cursor - 1)
            guard let parsed = AlmaComposerMarkdownParser.parseListPrefix(prev.text) else { return nil }
            if parsed.indentWidth < childIndentWidth {
                return parsed
            }
            cursor = prev.start
        }
        return nil
    }

    /// Returns minimal per-line numeric prefix replacements so item bodies (and any inline attachments) stay untouched.
    private nonisolated static func renumberFollowingOrderedItems(
        in ns: NSString,
        afterLineEnd: Int,
        indentWidth: Int,
        delimiter: Character,
        startExpected: Int
    ) -> [AtomicReplacement] {
        var pos = afterLineEnd
        var expected = startExpected
        var edits: [AtomicReplacement] = []

        while pos < ns.length {
            let nextStart = pos + 1
            if nextStart > ns.length { break }
            let nextLine = lineBounds(in: ns, at: nextStart)
            pos = nextLine.end

            if nextLine.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
            let w = AlmaComposerMarkdownParser.ParsedListPrefix.measureIndentWidth(leadingWhitespace(of: nextLine.text))
            if w < indentWidth { break }
            if w > indentWidth { continue }

            guard let parsed = AlmaComposerMarkdownParser.parseListPrefix(nextLine.text),
                  case .ordered(let curNumText, let curDelim) = parsed.kind,
                  curDelim == delimiter else {
                break
            }

            let indentUTF16 = (parsed.indent as NSString).length
            let numStart = nextLine.start + indentUTF16
            let numLen = (curNumText as NSString).length
            let replacementNum: String = {
                let raw = String(expected)
                if curNumText.hasPrefix("0"), raw.count < curNumText.count {
                    return String(repeating: "0", count: curNumText.count - raw.count) + raw
                }
                return raw
            }()

            if replacementNum != curNumText {
                edits.append(AtomicReplacement(
                    range: NSRange(location: numStart, length: numLen),
                    text: replacementNum
                ))
            }
            expected += 1
        }

        return edits
    }

    /// Handles `Tab` / `Shift+Tab` indentation inside code blocks and list items using local line-prefix edits.
    nonisolated static func editForTab(
        in text: String,
        selection: NSRange,
        shift: Bool
    ) -> TextEdit? {
        let ns = text as NSString
        let layout = AlmaComposerMarkdownParser.parseDocument(text)

        if activeCodeBlock(in: layout, for: selection) != nil {
            if selection.length == 0 && !shift {
                return TextEdit(
                    replaceRange: selection,
                    replacement: "  ",
                    selectionAfter: NSRange(location: selection.location + 2, length: 0)
                )
            }
            return indentOrOutdentLineRange(in: ns, selection: selection, outdent: shift)
        }

        let startLine = lineBounds(in: ns, at: selection.location)
        if AlmaComposerMarkdownParser.parseListPrefix(startLine.text) != nil {
            return indentOrOutdentLineRange(in: ns, selection: selection, outdent: shift)
        }

        return nil
    }

    /// Emits per-line leading-space insertions/deletions only, preserving inline attachments on every line.
    private nonisolated static func indentOrOutdentLineRange(
        in ns: NSString,
        selection: NSRange,
        outdent: Bool
    ) -> TextEdit? {
        let startLine = lineBounds(in: ns, at: selection.location)
        let endProbe = selection.length > 0 ? max(selection.location, selection.location + selection.length - 1) : selection.location
        let endLine = lineBounds(in: ns, at: endProbe)

        var lineStarts: [(start: Int, text: String)] = []
        var cursor = startLine.start
        while cursor <= endLine.start {
            let line = lineBounds(in: ns, at: cursor)
            lineStarts.append((line.start, line.text))
            if line.end >= endLine.end || line.end >= ns.length { break }
            cursor = line.end + 1
        }

        var replacements: [AtomicReplacement] = []
        var firstDelta = 0
        var totalDelta = 0

        for (idx, item) in lineStarts.enumerated() {
            let delta: Int
            if outdent {
                if item.text.hasPrefix("  ") {
                    replacements.append(AtomicReplacement(range: NSRange(location: item.start, length: 2), text: ""))
                    delta = -2
                } else if item.text.hasPrefix("\t") || item.text.hasPrefix(" ") {
                    replacements.append(AtomicReplacement(range: NSRange(location: item.start, length: 1), text: ""))
                    delta = -1
                } else {
                    delta = 0
                }
            } else {
                if item.text.isEmpty && lineStarts.count > 1 {
                    delta = 0
                } else {
                    replacements.append(AtomicReplacement(range: NSRange(location: item.start, length: 0), text: "  "))
                    delta = 2
                }
            }
            if idx == 0 { firstDelta = delta }
            totalDelta += delta
        }

        guard !replacements.isEmpty else { return nil }
        let newLoc = max(startLine.start, selection.location + firstDelta)
        let newLen = selection.length > 0 ? max(0, selection.length + totalDelta - firstDelta) : 0
        return TextEdit(
            replacements: replacements,
            selectionAfter: NSRange(location: newLoc, length: newLen)
        )
    }

    /// Handles smart `Backspace` at the start of a code block body (preserving body attachments)
    /// or immediately after an empty list prefix.
    nonisolated static func editForBackspace(in text: String, selection: NSRange) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        let ns = text as NSString
        let layout = AlmaComposerMarkdownParser.parseDocument(text)

        // 1. At start of a code block body (strictly after an open fence + newline) -> delete only the fences
        for block in layout.codeBlocks {
            let openLineEnd = block.openLineRange.location + block.openLineRange.length
            guard block.bodyRange.location > openLineEnd else { continue }
            if selection.location == block.bodyRange.location {
                let openDeleteRange = NSRange(
                    location: block.openLineRange.location,
                    length: block.bodyRange.location - block.openLineRange.location
                )
                var replacements = [AtomicReplacement(range: openDeleteRange, text: "")]
                if let closeRange = block.closeLineRange {
                    let closeDeleteStart = max(block.bodyRange.location, closeRange.location > 0 ? closeRange.location - 1 : closeRange.location)
                    let closeDeleteRange = NSRange(
                        location: closeDeleteStart,
                        length: (closeRange.location + closeRange.length) - closeDeleteStart
                    )
                    replacements.append(AtomicReplacement(range: closeDeleteRange, text: ""))
                }
                return TextEdit(
                    replacements: replacements,
                    selectionAfter: NSRange(location: block.openLineRange.location, length: 0)
                )
            }
        }

        // 2. Right after an empty list prefix (`- |`, `1. |`, `- [ ] |`) -> clear the whole prefix
        let line = lineBounds(in: ns, at: selection.location)
        if let parsed = AlmaComposerMarkdownParser.parseListPrefix(line.text),
           selection.location == line.start + parsed.markerEndUTF16 {
            let replaceRange = NSRange(location: line.start, length: parsed.markerEndUTF16)
            return TextEdit(
                replaceRange: replaceRange,
                replacement: "",
                selectionAfter: NSRange(location: line.start, length: 0)
            )
        }

        return nil
    }

    /// Surrounds a non-empty single-line selection when the user types `*`, `~`, or `` ` ``.
    nonisolated static func editForSurroundSelection(
        in text: String,
        selection: NSRange,
        trigger: Character
    ) -> TextEdit? {
        guard selection.length > 0 else { return nil }
        let delimiter: String
        switch trigger {
        case "`": delimiter = "`"
        case "*": delimiter = "*"
        case "~": delimiter = "~~"
        default: return nil
        }

        let ns = text as NSString
        guard selection.location + selection.length <= ns.length else { return nil }
        let selected = ns.substring(with: selection)
        if selected.contains("\n") || selected.contains("\u{FFFC}") { return nil }
        let layout = AlmaComposerMarkdownParser.parseDocument(text)
        if activeCodeBlock(in: layout, for: selection) != nil { return nil }

        let dLen = (delimiter as NSString).length
        return TextEdit(
            replacements: [
                AtomicReplacement(range: NSRange(location: selection.location, length: 0), text: delimiter),
                AtomicReplacement(range: NSRange(location: selection.location + selection.length, length: 0), text: delimiter),
            ],
            selectionAfter: NSRange(location: selection.location + dLen, length: selection.length)
        )
    }

    /// Applies or toggles a keyboard formatting shortcut (`Cmd+B`, `Cmd+I`, `Cmd+E`, `Cmd+Shift+X`).
    nonisolated static func editForToggleFormattingShortcut(
        in text: String,
        selection: NSRange,
        shortcut: FormattingShortcut
    ) -> TextEdit? {
        let ns = text as NSString
        guard selection.location + selection.length <= ns.length else { return nil }
        let layout = AlmaComposerMarkdownParser.parseDocument(text)
        if activeCodeBlock(in: layout, for: selection) != nil { return nil }

        let d = shortcut.delimiter
        let dLen = (d as NSString).length

        if selection.length == 0 {
            return TextEdit(
                replaceRange: selection,
                replacement: d + d,
                selectionAfter: NSRange(location: selection.location + dLen, length: 0)
            )
        }

        let selected = ns.substring(with: selection)
        if selected.contains("\n") || selected.contains("\u{FFFC}") { return nil }

        // Helper to count contiguous `*` adjacent to an index so `.italic` doesn't unwrap `**bold**`
        func countAdjacentStars(before pos: Int) -> Int {
            var count = 0
            var idx = pos - 1
            while idx >= 0, ns.character(at: idx) == 0x2A {
                count += 1
                idx -= 1
            }
            return count
        }
        func countAdjacentStars(from pos: Int) -> Int {
            var count = 0
            var idx = pos
            while idx < ns.length, ns.character(at: idx) == 0x2A {
                count += 1
                idx += 1
            }
            return count
        }

        // 1. Check matching delimiters immediately outside the selection
        if selection.location >= dLen,
           selection.location + selection.length + dLen <= ns.length {
            let before = ns.substring(with: NSRange(location: selection.location - dLen, length: dLen))
            let after = ns.substring(with: NSRange(location: selection.location + selection.length, length: dLen))
            let canUnwrapOuter: Bool = {
                guard before == d && after == d else { return false }
                if shortcut == .italic {
                    let leftStars = countAdjacentStars(before: selection.location)
                    let rightStars = countAdjacentStars(from: selection.location + selection.length)
                    return (leftStars % 2 == 1) && (rightStars % 2 == 1)
                }
                return true
            }()
            if canUnwrapOuter {
                return TextEdit(
                    replacements: [
                        AtomicReplacement(range: NSRange(location: selection.location - dLen, length: dLen), text: ""),
                        AtomicReplacement(range: NSRange(location: selection.location + selection.length, length: dLen), text: ""),
                    ],
                    selectionAfter: NSRange(location: selection.location - dLen, length: selection.length)
                )
            }
        }

        // 2. Check matching delimiters at start & end of selection itself
        if selected.hasPrefix(d), selected.hasSuffix(d), selection.length > dLen * 2 {
            let canUnwrapInner: Bool = {
                if shortcut == .italic {
                    var left = 0
                    for ch in selected { if ch == "*" { left += 1 } else { break } }
                    var right = 0
                    for ch in selected.reversed() { if ch == "*" { right += 1 } else { break } }
                    return (left % 2 == 1) && (right % 2 == 1)
                }
                return true
            }()
            if canUnwrapInner {
                return TextEdit(
                    replacements: [
                        AtomicReplacement(range: NSRange(location: selection.location, length: dLen), text: ""),
                        AtomicReplacement(range: NSRange(location: selection.location + selection.length - dLen, length: dLen), text: ""),
                    ],
                    selectionAfter: NSRange(location: selection.location, length: selection.length - dLen * 2)
                )
            }
        }

        return TextEdit(
            replacements: [
                AtomicReplacement(range: NSRange(location: selection.location, length: 0), text: d),
                AtomicReplacement(range: NSRange(location: selection.location + selection.length, length: 0), text: d),
            ],
            selectionAfter: NSRange(location: selection.location + dLen, length: selection.length)
        )
    }

    /// Toggles a task list checkbox `[ ]` <-> `[x]` at `checkboxBracketRange`.
    nonisolated static func editForToggleTaskCheckbox(
        in text: String,
        checkboxBracketRange: NSRange,
        currentSelection: NSRange
    ) -> TextEdit? {
        let ns = text as NSString
        guard checkboxBracketRange.length == 3,
              checkboxBracketRange.location + 3 <= ns.length else { return nil }
        let current = ns.substring(with: checkboxBracketRange)
        let next: String
        if current == "[ ]" {
            next = "[x]"
        } else if current == "[x]" || current == "[X]" {
            next = "[ ]"
        } else {
            return nil
        }
        return TextEdit(
            replaceRange: checkboxBracketRange,
            replacement: next,
            selectionAfter: currentSelection
        )
    }
}

// MARK: - AppKit Live-Preview Styler & Background Decoration Renderer

@MainActor
final class AlmaComposerMarkdownStyler {
    struct CheckboxHitTarget {
        let rect: NSRect
        let bracketRange: NSRange
    }

    struct DecorationState {
        var layout: AlmaComposerMarkdownParser.DocumentLayout = .init(lines: [], codeBlocks: [], inlineGroups: [])
        var activeLineIndices: Set<Int> = []
        var inlineCodeRanges: [NSRange] = []
    }

    private(set) var state = DecorationState()

    private static let hiddenDelimiterFont = NSFont.systemFont(ofSize: 0.01)

    static func selectionTouches(_ selection: NSRange, range: NSRange) -> Bool {
        let rStart = range.location
        let rEnd = range.location + range.length
        if selection.length == 0 {
            return selection.location >= rStart && selection.location <= rEnd
        }
        let sStart = selection.location
        let sEnd = selection.location + selection.length
        return sStart < rEnd && sEnd > rStart
    }

    /// Applies rich live-preview attributes across `textStorage` without mutating characters or undo history.
    func applyStyling(
        to textView: NSTextView,
        baseFont: NSFont,
        isEnabled: Bool
    ) {
        guard let storage = textView.textStorage else { return }
        let totalLen = storage.length
        let fullRange = NSRange(location: 0, length: totalLen)
        let baseParagraph = NSMutableParagraphStyle()
        baseParagraph.lineBreakMode = .byWordWrapping

        if !isEnabled || totalLen == 0 {
            state = DecorationState()
            if totalLen > 0 {
                resetBaseAttributes(in: storage, range: fullRange, baseFont: baseFont, paragraphStyle: baseParagraph)
            }
            return
        }

        let rawText = storage.string
        let selection = textView.selectedRange()
        let layout = AlmaComposerMarkdownParser.parseDocument(rawText)
        let isDark = textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let syntaxColor = Palette.textTertiary
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, baseFont.pointSize - 0.5), weight: .regular)
        let codeSmallFont = NSFont.monospacedSystemFont(ofSize: max(9.5, baseFont.pointSize - 1.0), weight: .regular)

        var activeLineIndices: Set<Int> = []
        for (lineIdx, line) in layout.lines.enumerated() {
            if Self.selectionTouches(selection, range: line.lineRange) {
                activeLineIndices.insert(lineIdx)
            }
        }

        var activeGroupIDs: Set<Int> = []
        for group in layout.inlineGroups {
            if Self.selectionTouches(selection, range: group.fullRange) {
                activeGroupIDs.insert(group.id)
            }
        }

        var inlineCodeRanges: [NSRange] = []

        storage.beginEditing()
        resetBaseAttributes(in: storage, range: fullRange, baseFont: baseFont, paragraphStyle: baseParagraph)

        // 1. Block-level styling (headings, quotes, lists, tasks, thematic breaks, code fences)
        for (lineIdx, line) in layout.lines.enumerated() {
            let lineActive = activeLineIndices.contains(lineIdx)
            switch line.kind {
            case .paragraph:
                break

            case .heading(let level, let markerRange, let contentRange):
                let scale: CGFloat = switch level {
                case 1: 1.32
                case 2: 1.20
                case 3: 1.11
                default: 1.04
                }
                let headingFont = NSFont.systemFont(ofSize: baseFont.pointSize * scale, weight: .semibold)
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = lineIdx == 0 ? 0 : 4
                p.paragraphSpacing = 2
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                if contentRange.length > 0 {
                    applyFontPreservingAttachments(headingFont, in: storage, range: contentRange)
                }
                applySyntaxVisibility(in: storage, range: markerRange, visible: lineActive, font: headingFont, color: syntaxColor)

            case .blockquote(let depth, let markerRange, _):
                let indent = CGFloat(min(4, max(1, depth))) * 12.0
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = indent
                p.headIndent = indent
                p.paragraphSpacing = 2
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                applyColorPreservingAttachments(Palette.textSecondary, in: storage, range: line.lineRange)
                applySyntaxVisibility(in: storage, range: markerRange, visible: lineActive, font: baseFont, color: syntaxColor)

            case .bulletList(let indent, let markerRange, _):
                let leftPad = 16.0 + CGFloat(min(6, indent / 2)) * 14.0
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = leftPad
                p.headIndent = leftPad
                p.paragraphSpacing = 1.5
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                applySyntaxVisibility(in: storage, range: markerRange, visible: lineActive, font: baseFont, color: syntaxColor)

            case .orderedList(let indent, _, _, let markerRange, _):
                let leftPad = 6.0 + CGFloat(min(6, indent / 2)) * 14.0
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = leftPad
                p.headIndent = leftPad + 16.0
                p.paragraphSpacing = 1.5
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                let numFont = NSFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .medium)
                applyFontPreservingAttachments(numFont, in: storage, range: markerRange)
                applyColorPreservingAttachments(Palette.textSecondary, in: storage, range: markerRange)

            case .taskList(let indent, let isChecked, let markerRange, _, let contentRange):
                let leftPad = 20.0 + CGFloat(min(6, indent / 2)) * 14.0
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = leftPad
                p.headIndent = leftPad
                p.paragraphSpacing = 1.5
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                applySyntaxVisibility(in: storage, range: markerRange, visible: lineActive, font: codeSmallFont, color: syntaxColor)
                if isChecked && contentRange.length > 0 {
                    applyColorPreservingAttachments(Palette.textSecondary, in: storage, range: contentRange)
                    storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: contentRange)
                }

            case .thematicBreak:
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = 3
                p.paragraphSpacing = 3
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                if lineActive {
                    applyFontPreservingAttachments(codeSmallFont, in: storage, range: line.lineRange)
                    applyColorPreservingAttachments(syntaxColor, in: storage, range: line.lineRange)
                } else {
                    applyColorPreservingAttachments(.clear, in: storage, range: line.lineRange)
                }

            case .codeFenceOpen:
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 10
                p.headIndent = 10
                p.paragraphSpacingBefore = lineIdx == 0 ? 2 : 5
                p.paragraphSpacing = 2
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                if lineActive {
                    applyFontPreservingAttachments(codeSmallFont, in: storage, range: line.lineRange)
                    applyColorPreservingAttachments(syntaxColor, in: storage, range: line.lineRange)
                } else {
                    applyFontPreservingAttachments(NSFont.monospacedSystemFont(ofSize: max(8.5, baseFont.pointSize - 2.5), weight: .regular), in: storage, range: line.lineRange)
                    applyColorPreservingAttachments(.clear, in: storage, range: line.lineRange)
                }

            case .codeFenceBody:
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 10
                p.headIndent = 10
                p.tailIndent = -10
                p.lineSpacing = 1.5
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                applyFontPreservingAttachments(codeFont, in: storage, range: line.lineRange)

            case .codeFenceClose:
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 10
                p.headIndent = 10
                p.paragraphSpacing = 4
                storage.addAttribute(.paragraphStyle, value: p, range: line.lineWithNewlineRange)
                if lineActive {
                    applyFontPreservingAttachments(codeSmallFont, in: storage, range: line.lineRange)
                    applyColorPreservingAttachments(syntaxColor, in: storage, range: line.lineRange)
                } else {
                    applyFontPreservingAttachments(NSFont.monospacedSystemFont(ofSize: 4, weight: .regular), in: storage, range: line.lineRange)
                    applyColorPreservingAttachments(.clear, in: storage, range: line.lineRange)
                }
            }
        }

        // 2. Syntax highlighting inside fenced code blocks (reusing MarkdownSyntaxSpanCache)
        let theme = isDark ? CanvasTheme.dark : CanvasTheme.light
        for block in layout.codeBlocks {
            guard !block.codeLines.isEmpty else { continue }
            let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: block.language)
            guard spec.family != .plain, block.codeLines.count <= 200 else { continue }
            let linesText = block.codeLines.map(\.text)
            let codeSource = linesText.joined(separator: "\n")
            let spanLines = MarkdownSyntaxSpanCache.shared.spans(
                for: codeSource,
                rawLang: block.language.isEmpty ? nil : block.language,
                lines: linesText,
                spec: spec
            )
            for (idx, lineInfo) in block.codeLines.enumerated() where idx < spanLines.count {
                let lineLen = lineInfo.range.length
                for span in spanLines[idx] {
                    guard span.kind != .plain else { continue }
                    let s = max(0, Int(span.start))
                    let e = min(lineLen, s + max(0, Int(span.length)))
                    guard s < e else { continue }
                    let tokenRange = NSRange(location: lineInfo.range.location + s, length: e - s)
                    let cgColor = theme.style(for: span.kind, language: spec).color
                    if let nsColor = NSColor(cgColor: cgColor) {
                        storage.addAttribute(.foregroundColor, value: nsColor, range: tokenRange)
                    }
                }
            }
        }

        // 3. Inline Markdown formatting (bold, italic, strike, code) + reveal-on-caret-touch
        for group in layout.inlineGroups {
            let groupActive = activeGroupIDs.contains(group.id)
            for span in group.spans {
                if span.marks.contains(.code) {
                    applyFontPreservingAttachments(codeFont, in: storage, range: span.contentRange)
                    inlineCodeRanges.append(span.contentRange)
                }
                if span.marks.contains(.bold) || span.marks.contains(.italic) {
                    applyFontTraitsPreservingAttachments(
                        bold: span.marks.contains(.bold),
                        italic: span.marks.contains(.italic),
                        in: storage,
                        range: span.contentRange
                    )
                }
                if span.marks.contains(.strikethrough) {
                    storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
                    applyColorPreservingAttachments(Palette.textSecondary, in: storage, range: span.contentRange)
                }
            }
            for span in group.spans {
                applySyntaxVisibility(
                    in: storage,
                    range: span.openDelimiterRange,
                    visible: groupActive,
                    font: codeSmallFont,
                    color: syntaxColor
                )
                applySyntaxVisibility(
                    in: storage,
                    range: span.closeDelimiterRange,
                    visible: groupActive,
                    font: codeSmallFont,
                    color: syntaxColor
                )
            }
        }

        storage.endEditing()

        state = DecorationState(
            layout: layout,
            activeLineIndices: activeLineIndices,
            inlineCodeRanges: inlineCodeRanges
        )
    }

    /// Computes clickable checkbox hit targets on demand without mutating state during `drawBackground`.
    func checkboxHitTargets(in textView: NSTextView) -> [CheckboxHitTarget] {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              let storage = textView.textStorage,
              storage.length > 0 else {
            return []
        }
        let origin = textView.textContainerOrigin
        var targets: [CheckboxHitTarget] = []
        for (lineIdx, line) in state.layout.lines.enumerated() {
            guard !state.activeLineIndices.contains(lineIdx),
                  case .taskList(let indent, _, _, let bracketRange, _) = line.kind,
                  line.lineRange.location + line.lineRange.length <= storage.length,
                  let lineRect = lineFragmentRect(for: line.lineRange, layoutManager: layoutManager, textContainer: textContainer, origin: origin) else {
                continue
            }
            let boxSize: CGFloat = 11.5
            let boxX = origin.x + 6.5 + CGFloat(min(6, indent / 2)) * 14.0
            let boxY = lineRect.minY + (lineRect.height - boxSize) * 0.5
            let boxRect = NSRect(x: boxX, y: boxY, width: boxSize, height: boxSize)
            targets.append(CheckboxHitTarget(rect: boxRect.insetBy(dx: -3, dy: -3), bracketRange: bracketRange))
        }
        return targets
    }

    func checkboxRange(at pointInView: NSPoint, in textView: NSTextView) -> NSRange? {
        checkboxHitTargets(in: textView).first(where: { $0.rect.contains(pointInView) })?.bracketRange
    }

    /// Draws code-block cards, language badges, inline-code pills, blockquote bars,
    /// bullet dots, task checkboxes, and thematic break lines behind the text.
    func drawDecorations(in textView: NSTextView, dirtyRect: NSRect) {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              let storage = textView.textStorage,
              storage.length > 0 else {
            return
        }

        let origin = textView.textContainerOrigin
        let isDark = textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let containerWidth = max(40, textView.bounds.width - origin.x * 2)

        // 1. Fenced code block cards
        for block in state.layout.codeBlocks {
            guard block.fullRange.location + block.fullRange.length <= storage.length else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: block.fullRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            rect.origin.x = origin.x + 2
            rect.origin.y += origin.y - 2
            rect.size.width = max(40, containerWidth - 4)
            rect.size.height += 4
            guard rect.intersects(dirtyRect) else { continue }

            let cardPath = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            let fillColor = isDark
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.black.withAlphaComponent(0.038)
            let strokeColor = isDark
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.black.withAlphaComponent(0.09)
            fillColor.setFill()
            cardPath.fill()
            strokeColor.setStroke()
            cardPath.lineWidth = 0.75
            cardPath.stroke()

            // Language badge in top-right corner only when open fence line isn't being edited as raw syntax
            if !block.language.isEmpty, !state.activeLineIndices.contains(block.openLineIndex) {
                let openGlyph = layoutManager.glyphRange(forCharacterRange: block.openLineRange, actualCharacterRange: nil)
                let openRect = layoutManager.boundingRect(forGlyphRange: openGlyph, in: textContainer)
                let badgeAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .medium),
                    .foregroundColor: Palette.textTertiary,
                ]
                let label = block.language as NSString
                let size = label.size(withAttributes: badgeAttrs)
                let badgePoint = NSPoint(
                    x: rect.maxX - size.width - 8,
                    y: origin.y + openRect.minY + max(0, (openRect.height - size.height) * 0.5)
                )
                label.draw(at: badgePoint, withAttributes: badgeAttrs)
            }
        }

        // 2. Inline code pill backgrounds
        let codePillFill = isDark
            ? NSColor.white.withAlphaComponent(0.09)
            : NSColor.black.withAlphaComponent(0.06)
        let codePillBorder = isDark
            ? NSColor.white.withAlphaComponent(0.11)
            : NSColor.black.withAlphaComponent(0.08)
        for range in state.inlineCodeRanges {
            guard range.location + range.length <= storage.length, range.length > 0 else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainer
            ) { rawRect, _ in
                var pill = rawRect.offsetBy(dx: origin.x, dy: origin.y)
                pill = pill.insetBy(dx: -2.5, dy: 0.5)
                guard pill.intersects(dirtyRect) else { return }
                let path = NSBezierPath(roundedRect: pill, xRadius: 3.5, yRadius: 3.5)
                codePillFill.setFill()
                path.fill()
                codePillBorder.setStroke()
                path.lineWidth = 0.5
                path.stroke()
            }
        }

        // 3. Block-level line decorations (quotes, bullets, task checkboxes, horizontal rules)
        for (lineIdx, line) in state.layout.lines.enumerated() {
            guard line.lineRange.location + line.lineRange.length <= storage.length else { continue }
            let lineActive = state.activeLineIndices.contains(lineIdx)

            switch line.kind {
            case .blockquote(let depth, _, _):
                guard let lineRect = lineFragmentRect(for: line.lineRange, layoutManager: layoutManager, textContainer: textContainer, origin: origin) else { continue }
                guard lineRect.intersects(dirtyRect) else { continue }
                let levels = min(4, max(1, depth))
                for lvl in 0..<levels {
                    let barX = origin.x + 5 + CGFloat(lvl) * 10
                    let barRect = NSRect(x: barX, y: lineRect.minY + 1.5, width: 2.2, height: max(8, lineRect.height - 3))
                    let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.1, yRadius: 1.1)
                    Palette.accent.withAlphaComponent(0.55).setFill()
                    barPath.fill()
                }

            case .bulletList(let indent, _, _):
                guard !lineActive else { continue }
                guard let lineRect = lineFragmentRect(for: line.lineRange, layoutManager: layoutManager, textContainer: textContainer, origin: origin) else { continue }
                guard lineRect.intersects(dirtyRect) else { continue }
                let dotX = origin.x + 10.5 + CGFloat(min(6, indent / 2)) * 14.0
                let dotSize: CGFloat = 4.2
                let dotRect = NSRect(
                    x: dotX - dotSize * 0.5,
                    y: lineRect.minY + (lineRect.height - dotSize) * 0.5,
                    width: dotSize,
                    height: dotSize
                )
                Palette.textSecondary.setFill()
                NSBezierPath(ovalIn: dotRect).fill()

            case .taskList(let indent, let isChecked, _, _, _):
                guard !lineActive else { continue }
                guard let lineRect = lineFragmentRect(for: line.lineRange, layoutManager: layoutManager, textContainer: textContainer, origin: origin) else { continue }
                let boxSize: CGFloat = 11.5
                let boxX = origin.x + 6.5 + CGFloat(min(6, indent / 2)) * 14.0
                let boxY = lineRect.minY + (lineRect.height - boxSize) * 0.5
                let boxRect = NSRect(x: boxX, y: boxY, width: boxSize, height: boxSize)
                guard boxRect.intersects(dirtyRect) else { continue }
                let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 3, yRadius: 3)
                if isChecked {
                    Palette.accent.setFill()
                    boxPath.fill()
                    let check = NSBezierPath()
                    check.move(to: NSPoint(x: boxRect.minX + 2.8, y: boxRect.midY + 0.3))
                    check.line(to: NSPoint(x: boxRect.minX + 4.9, y: boxRect.maxY - 3.0))
                    check.line(to: NSPoint(x: boxRect.maxX - 2.6, y: boxRect.minY + 3.0))
                    NSColor.white.setStroke()
                    check.lineWidth = 1.4
                    check.lineCapStyle = .round
                    check.lineJoinStyle = .round
                    check.stroke()
                } else {
                    Palette.textTertiary.setStroke()
                    boxPath.lineWidth = 1.15
                    boxPath.stroke()
                }

            case .thematicBreak:
                guard !lineActive else { continue }
                guard let lineRect = lineFragmentRect(for: line.lineRange, layoutManager: layoutManager, textContainer: textContainer, origin: origin) else { continue }
                guard lineRect.intersects(dirtyRect) else { continue }
                let y = round(lineRect.midY) + 0.5
                let rule = NSBezierPath()
                rule.move(to: NSPoint(x: origin.x + 4, y: y))
                rule.line(to: NSPoint(x: origin.x + containerWidth - 4, y: y))
                Palette.hairline.setStroke()
                rule.lineWidth = 1.0
                rule.stroke()

            case .paragraph, .heading, .orderedList, .codeFenceOpen, .codeFenceBody, .codeFenceClose:
                break
            }
        }
    }

    // MARK: - Private Attribute Helpers

    private func lineFragmentRect(
        for charRange: NSRange,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        origin: NSPoint
    ) -> NSRect? {
        let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let glyphIndex = glyphRange.location
        guard glyphIndex != NSNotFound, glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        var rect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        return rect
    }

    private func resetBaseAttributes(
        in storage: NSTextStorage,
        range: NSRange,
        baseFont: NSFont,
        paragraphStyle: NSParagraphStyle
    ) {
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, subRange, _ in
            guard value == nil else { return }
            storage.addAttributes([
                .font: baseFont,
                .foregroundColor: Palette.textPrimary,
                .paragraphStyle: paragraphStyle,
            ], range: subRange)
            storage.removeAttribute(.strikethroughStyle, range: subRange)
            storage.removeAttribute(.backgroundColor, range: subRange)
        }
    }

    private func applySyntaxVisibility(
        in storage: NSTextStorage,
        range: NSRange,
        visible: Bool,
        font: NSFont,
        color: NSColor
    ) {
        guard range.length > 0, range.location + range.length <= storage.length else { return }
        if visible {
            applyFontPreservingAttachments(font, in: storage, range: range)
            applyColorPreservingAttachments(color, in: storage, range: range)
        } else {
            applyFontPreservingAttachments(Self.hiddenDelimiterFont, in: storage, range: range)
            applyColorPreservingAttachments(.clear, in: storage, range: range)
        }
    }

    private func applyFontPreservingAttachments(_ font: NSFont, in storage: NSTextStorage, range: NSRange) {
        guard range.length > 0, range.location + range.length <= storage.length else { return }
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, subRange, _ in
            guard value == nil else { return }
            storage.addAttribute(.font, value: font, range: subRange)
        }
    }

    private func applyColorPreservingAttachments(_ color: NSColor, in storage: NSTextStorage, range: NSRange) {
        guard range.length > 0, range.location + range.length <= storage.length else { return }
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, subRange, _ in
            guard value == nil else { return }
            storage.addAttribute(.foregroundColor, value: color, range: subRange)
        }
    }

    private func applyFontTraitsPreservingAttachments(
        bold: Bool,
        italic: Bool,
        in storage: NSTextStorage,
        range: NSRange
    ) {
        guard range.length > 0, range.location + range.length <= storage.length else { return }
        let manager = NSFontManager.shared
        storage.enumerateAttributes(in: range, options: []) { attrs, subRange, _ in
            guard attrs[.attachment] == nil else { return }
            let existing = (attrs[.font] as? NSFont) ?? NSFont.systemFont(ofSize: 12)
            var next = existing
            if bold {
                next = manager.convert(next, toHaveTrait: .boldFontMask)
            }
            if italic {
                next = manager.convert(next, toHaveTrait: .italicFontMask)
            }
            storage.addAttribute(.font, value: next, range: subRange)
        }
    }
}
