import Foundation

/// File system status for a candidate path checked by `TerminalLinkDetector`.
enum TerminalPathStatus: Equatable, Sendable {
    case missing
    case file
    case directory
}

/// Maps one logical character in a terminal line group back to its buffer cell coordinates.
struct TerminalLinkCell: Equatable, Sendable {
    /// 0-based buffer-absolute row index.
    let row: Int
    /// 0-based column index.
    let col: Int
    /// Display cell width (`1` for narrow glyphs, `2` for wide/CJK/emoji glyphs).
    let width: Int
}

/// A soft-wrapped logical line group extracted from the terminal buffer around a hovered cell.
///
/// Stores `[Character]` directly (1:1 with `cells`) so combining marks in adjacent cells never
/// coalesce inside a `String` and break index alignment.
struct TerminalLinkLineMap: Equatable, Sendable {
    let chars: [Character]
    let cells: [TerminalLinkCell]
    let targetRow: Int
    let targetCol: Int

    init(chars: [Character], cells: [TerminalLinkCell], targetRow: Int, targetCol: Int) {
        self.chars = chars
        self.cells = cells
        self.targetRow = targetRow
        self.targetCol = targetCol
    }

    init(text: String, cells: [TerminalLinkCell], targetRow: Int, targetCol: Int) {
        self.chars = Array(text)
        self.cells = cells
        self.targetRow = targetRow
        self.targetCol = targetCol
    }
}

/// Half-open column span `[startCol, endCol)` on a specific buffer-absolute row.
struct TerminalCellSpan: Equatable, Sendable {
    let row: Int
    let startCol: Int
    let endCol: Int
}

/// A verified local file location detected in terminal output.
struct TerminalFileLinkMatch: Equatable, Sendable {
    let fileURL: URL
    /// 1-based line number (`>= 1`) when present.
    let line: Int?
    /// Optional 1-based inclusive end line (`> line`) when present.
    let endLine: Int?
    /// 0-based UTF-16 column offset (`>= 0`) for `ViewerModel`, converted from terminal output.
    let column: Int?
    /// Exact text matched in the terminal line (excluding outer wrappers and trailing punctuation).
    let matchedText: String
    /// Highlight spans across one or more wrapped buffer rows, sorted by `row`.
    let rowSpans: [TerminalCellSpan]

    func asExternalOpenTarget(rootURL: URL? = nil) -> ExternalOpenTarget {
        ExternalOpenTarget(
            fileURL: fileURL,
            line: line,
            endLine: endLine,
            column: column,
            rootURL: rootURL,
            mode: .file
        )
    }
}

/// Pure detector for clickable compiler/runtime file references in terminal output.
///
/// Supports relative and absolute paths with optional line/column suffixes:
/// - `path:line:col`, `path:line:col-endCol`, `path:line-endLine`, `path:line`
/// - `path(line,col)`, `path(line, col)`, `path(line)`
/// - `path#L12`, `path#L12-L20`, `path#L12C5`, `path#L12:5`
/// - `File "/path/to/file.py", line 42` and quoted paths with spaces
/// - Plain existing paths (e.g. `/usr/local/go/src/time/time.go`, `app/foo.go`)
enum TerminalLinkDetector {
    typealias FileStatusProvider = (String) -> TerminalPathStatus

    private struct ResolvedLocation {
        let fileURL: URL
        let line: Int?
        let endLine: Int?
        let column: Int?
        let matchRange: Range<Int>
    }

    private struct ParsedLocationSpec {
        let pathEndIndex: Int
        let matchEndIndex: Int
        let line: Int?
        let endLine: Int?
        let column: Int?
    }

    private static let pythonLineSuffixRegex = try! NSRegularExpression(
        pattern: #"^ *, *line +([0-9]+)\b"#
    )

    static func defaultFileStatus(at path: String) -> TerminalPathStatus {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return .missing
        }
        return isDir.boolValue ? .directory : .file
    }

    /// Detects a verified local file link under `(lineMap.targetRow, lineMap.targetCol)`.
    static func detect(
        in lineMap: TerminalLinkLineMap,
        searchRoots: [URL],
        homeDirectory: String = NSHomeDirectory(),
        fileStatus: FileStatusProvider = defaultFileStatus
    ) -> TerminalFileLinkMatch? {
        let chars = lineMap.chars
        guard !chars.isEmpty, chars.count == lineMap.cells.count else { return nil }

        guard let targetIndex = lineMap.cells.firstIndex(where: { cell in
            cell.row == lineMap.targetRow
                && lineMap.targetCol >= cell.col
                && lineMap.targetCol < cell.col + max(1, cell.width)
        }) else {
            return nil
        }

        let normalizedRoots = deduplicatedRoots(searchRoots)

        // 1. Check properly paired quotes (Python tracebacks `File "/path", line 42` and quoted paths with spaces).
        if let quoted = detectQuotedLocation(
            chars: chars,
            targetIndex: targetIndex,
            searchRoots: normalizedRoots,
            homeDirectory: homeDirectory,
            fileStatus: fileStatus
        ) {
            return makeMatch(resolved: quoted, chars: chars, cells: lineMap.cells)
        }

        // Fast reject on whitespace or hard delimiters directly under the cursor.
        if isHardDelimiter(chars[targetIndex]) {
            return nil
        }

        // 2. General token extraction around `targetIndex`.
        guard let rawBounds = extractCandidateBounds(chars: chars, targetIndex: targetIndex) else {
            return nil
        }

        for slice in candidateSlices(chars: chars, bounds: rawBounds, targetIndex: targetIndex) {
            if let resolved = resolveSlice(
                chars: chars,
                range: slice,
                requiredTargetIndex: targetIndex,
                searchRoots: normalizedRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) {
                return makeMatch(resolved: resolved, chars: chars, cells: lineMap.cells)
            }
        }

        return nil
    }

    /// Parses a standalone link string (e.g. from OSC 8 hyperlinks or `file://` URLs) into an existing local target.
    static func parseExplicitLocalLink(
        _ rawLink: String,
        searchRoots: [URL],
        homeDirectory: String = NSHomeDirectory(),
        fileStatus: FileStatusProvider = defaultFileStatus
    ) -> ExternalOpenTarget? {
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let schemeRange = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
            if scheme == "diffcode" {
                guard let url = URL(string: trimmed),
                      let parsed = ExternalOpenParser.parseURL(url),
                      fileStatus(parsed.fileURL.path) == .file else {
                    return nil
                }
                return parsed
            }
            if scheme == "file" {
                return parseFileURLString(trimmed, fileStatus: fileStatus)
            }
            return nil
        }
        if trimmed.lowercased().hasPrefix("mailto:") {
            return nil
        }

        let normalizedRoots = deduplicatedRoots(searchRoots)
        let chars = Array(trimmed)
        let fullRange = 0..<chars.count

        // Support standalone Python traceback strings or quoted paths (e.g. `File "/repo/run.py", line 42`).
        for pair in pairedQuoteRanges(in: chars) {
            if let resolved = resolveQuotedPair(
                chars: chars,
                leftQuote: pair.left,
                rightQuote: pair.right,
                targetIndex: nil,
                searchRoots: normalizedRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) {
                return ExternalOpenTarget(
                    fileURL: resolved.fileURL,
                    line: resolved.line,
                    endLine: resolved.endLine,
                    column: resolved.column,
                    rootURL: normalizedRoots.first,
                    mode: .file
                )
            }
        }

        // Try the whole trimmed string plus prefix splits (`--file=...`, `error:...`) without fake cells.
        for slice in standaloneCandidateSlices(chars: chars, bounds: fullRange) {
            if let resolved = resolveSlice(
                chars: chars,
                range: slice,
                requiredTargetIndex: nil,
                searchRoots: normalizedRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) {
                return ExternalOpenTarget(
                    fileURL: resolved.fileURL,
                    line: resolved.line,
                    endLine: resolved.endLine,
                    column: resolved.column,
                    rootURL: normalizedRoots.first,
                    mode: .file
                )
            }
        }

        return nil
    }

    private static func parseFileURLString(
        _ raw: String,
        fileStatus: FileStatusProvider
    ) -> ExternalOpenTarget? {
        if let url = URL(string: raw),
           let parsed = ExternalOpenParser.parseURL(url),
           fileStatus(parsed.fileURL.path) == .file {
            return parsed
        }
        // Fallback for `file://` URLs with unescaped spaces or non-ASCII characters.
        let parts = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let baseString = String(parts[0])
        let fragment = parts.count > 1 ? String(parts[1]) : nil
        guard let fileURL = LSPURI.fileURL(from: baseString),
              fileStatus(fileURL.path) == .file else {
            return nil
        }
        let parsedFrag = ExternalOpenParser.parseLineAndColumnSpec(fragment)
        return ExternalOpenTarget(
            fileURL: fileURL,
            line: parsedFrag.line,
            endLine: parsedFrag.endLine,
            column: parsedFrag.line != nil ? parsedFrag.column : nil,
            mode: .file
        )
    }

    private static func makeMatch(
        resolved: ResolvedLocation,
        chars: [Character],
        cells: [TerminalLinkCell]
    ) -> TerminalFileLinkMatch? {
        let spans = buildRowSpans(cells: cells, range: resolved.matchRange)
        guard !spans.isEmpty else { return nil }
        return TerminalFileLinkMatch(
            fileURL: resolved.fileURL,
            line: resolved.line,
            endLine: resolved.endLine,
            column: resolved.column,
            matchedText: String(chars[resolved.matchRange]),
            rowSpans: spans
        )
    }

    // MARK: - Quoted Paths & Python Tracebacks

    /// Scans left-to-right for non-overlapping matching quote pairs (`"..."` / `'...'`) so
    /// adjacent quoted tokens on the same line never mis-pair across unquoted text between them.
    private static func pairedQuoteRanges(in chars: [Character]) -> [(left: Int, right: Int)] {
        var pairs: [(left: Int, right: Int)] = []
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" || ch == "'" {
                var j = i + 1
                var foundClose: Int?
                while j < chars.count {
                    if chars[j] == "\n" || chars[j] == "\r" { break }
                    if chars[j] == ch {
                        foundClose = j
                        break
                    }
                    j += 1
                }
                if let close = foundClose {
                    if close > i + 1 {
                        pairs.append((left: i, right: close))
                    }
                    i = close + 1
                    continue
                }
            }
            i += 1
        }
        return pairs
    }

    private static func detectQuotedLocation(
        chars: [Character],
        targetIndex: Int,
        searchRoots: [URL],
        homeDirectory: String,
        fileStatus: FileStatusProvider
    ) -> ResolvedLocation? {
        for pair in pairedQuoteRanges(in: chars) {
            if let resolved = resolveQuotedPair(
                chars: chars,
                leftQuote: pair.left,
                rightQuote: pair.right,
                targetIndex: targetIndex,
                searchRoots: searchRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) {
                return resolved
            }
        }
        return nil
    }

    private static func resolveQuotedPair(
        chars: [Character],
        leftQuote: Int,
        rightQuote: Int,
        targetIndex: Int?,
        searchRoots: [URL],
        homeDirectory: String,
        fileStatus: FileStatusProvider
    ) -> ResolvedLocation? {
        let pathStart = leftQuote + 1
        let pathEnd = rightQuote
        guard pathStart < pathEnd else { return nil }

        let pySuffix = parsePythonLineSuffix(chars: chars, afterQuoteIndex: rightQuote)
        let allowedEnd = pySuffix?.endIndex ?? pathEnd
        if let targetIndex {
            guard targetIndex >= pathStart && targetIndex < allowedEnd else { return nil }
            // Avoid matching if cursor is on the closing quote when there is no `, line N` suffix.
            if pySuffix == nil && targetIndex >= pathEnd { return nil }
        }

        // Case 1: Python traceback `File "/path/to/file.py", line 42`
        if let pySuffix {
            let rawPath = String(chars[pathStart..<pathEnd])
            guard let resolvedURL = resolveExistingFile(
                rawPath: rawPath,
                hasLineSpec: true,
                searchRoots: searchRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) else {
                return nil
            }
            let highlightRange = (targetIndex.map { $0 >= pathEnd } ?? false)
                ? pathStart..<pySuffix.endIndex
                : pathStart..<pathEnd
            return ResolvedLocation(
                fileURL: resolvedURL,
                line: pySuffix.line,
                endLine: nil,
                column: nil,
                matchRange: highlightRange
            )
        }

        // Case 2: Ordinary quoted path (possibly containing spaces and/or `:line:col`).
        // Must satisfy normal path/filename rules (never treats bare words like `"all"` as clickable).
        return resolveSlice(
            chars: chars,
            range: pathStart..<pathEnd,
            requiredTargetIndex: targetIndex,
            searchRoots: searchRoots,
            homeDirectory: homeDirectory,
            fileStatus: fileStatus
        )
    }

    private static func parsePythonLineSuffix(
        chars: [Character],
        afterQuoteIndex: Int
    ) -> (line: Int, endIndex: Int)? {
        let suffixStart = afterQuoteIndex + 1
        guard suffixStart < chars.count else { return nil }
        let tailLimit = min(chars.count, suffixStart + 32)
        let tail = String(chars[suffixStart..<tailLimit])
        let nsRange = NSRange(tail.startIndex..<tail.endIndex, in: tail)
        guard let match = pythonLineSuffixRegex.firstMatch(in: tail, options: [], range: nsRange),
              let fullRange = Range(match.range, in: tail),
              let numRange = Range(match.range(at: 1), in: tail),
              let line = ExternalOpenParser.parsePositiveInt(String(tail[numRange])) else {
            return nil
        }
        let matchedCharCount = tail.distance(from: tail.startIndex, to: fullRange.upperBound)
        return (line, suffixStart + matchedCharCount)
    }

    // MARK: - Candidate Extraction

    private static func extractCandidateBounds(chars: [Character], targetIndex: Int) -> Range<Int>? {
        var start = targetIndex
        while start > 0 && !isHardDelimiter(chars[start - 1]) {
            start -= 1
        }
        var end = targetIndex + 1
        while end < chars.count && !isHardDelimiter(chars[end]) {
            end += 1
        }

        // Allow `, <digits>)` inside TypeScript/MSBuild `file.ts(12, 5)` when `end` stopped at a space after `,`.
        if end < chars.count && chars[end] == " " && end > start && chars[end - 1] == "," {
            var look = end
            while look < chars.count && chars[look] == " " { look += 1 }
            let colStart = look
            while look < chars.count && chars[look].isASCII && chars[look].isNumber { look += 1 }
            if look > colStart && look < chars.count && chars[look] == ")" {
                end = look + 1
            }
        }

        // Also handle cursor hovering over `5)` in `file.ts(12, 5):` where `start` stopped after space.
        if start >= 2 && chars[start - 1] == " " {
            var look = start - 1
            while look > 0 && chars[look] == " " { look -= 1 }
            if chars[look] == "," {
                var back = look
                while back > 0 && !isHardDelimiter(chars[back - 1]) {
                    back -= 1
                }
                if hasParenLocationSuffix(chars: chars, range: back..<end) {
                    start = back
                }
            }
        }

        guard start < end else { return nil }
        return start..<end
    }

    private static func candidateSlices(
        chars: [Character],
        bounds: Range<Int>,
        targetIndex: Int
    ) -> [Range<Int>] {
        var slices: [Range<Int>] = []
        func appendTrimmed(_ raw: Range<Int>) {
            guard let trimmed = trimEnclosingPunctuation(chars: chars, range: raw, targetIndex: targetIndex) else {
                return
            }
            if !slices.contains(trimmed) {
                slices.append(trimmed)
            }
        }

        appendTrimmed(bounds)

        // Handle comma-delimited lists like `(/path/a.sh:252, exit 1)` or `a.go:10,b.go:20`.
        if !hasParenLocationSuffix(chars: chars, range: bounds),
           let commaSub = subrangeAroundTarget(chars: chars, in: bounds, targetIndex: targetIndex, splittingOn: ",") {
            appendTrimmed(commaSub)
        }

        // Handle `key=/path/to/file.go:10` including paths containing `=` (`--file=/tmp/a=b/c.go:10`).
        for idx in bounds.lowerBound..<targetIndex where chars[idx] == "=" {
            appendTrimmed((idx + 1)..<bounds.upperBound)
        }

        // Handle `prefix:path:line` (e.g. `error:app/foo.go:10`, `warn:main.go:10`, `label:/tmp/a.go:10`).
        for idx in bounds.lowerBound..<targetIndex where chars[idx] == ":" && idx + 1 < bounds.upperBound {
            let next = chars[idx + 1]
            let prefixHasSlash = chars[bounds.lowerBound..<idx].contains("/")
            if next == "/" || next == "." || next == "~" || (!prefixHasSlash && idx > bounds.lowerBound) {
                appendTrimmed((idx + 1)..<bounds.upperBound)
            }
        }

        return slices
    }

    private static func standaloneCandidateSlices(
        chars: [Character],
        bounds: Range<Int>
    ) -> [Range<Int>] {
        var slices: [Range<Int>] = []
        func appendTrimmed(_ raw: Range<Int>) {
            guard let trimmed = trimEnclosingPunctuation(chars: chars, range: raw, targetIndex: nil) else {
                return
            }
            if !slices.contains(trimmed) {
                slices.append(trimmed)
            }
        }

        appendTrimmed(bounds)
        for idx in bounds where chars[idx] == "=" && idx + 1 < bounds.upperBound {
            appendTrimmed((idx + 1)..<bounds.upperBound)
        }
        for idx in bounds where chars[idx] == ":" && idx + 1 < bounds.upperBound {
            let next = chars[idx + 1]
            let prefixHasSlash = chars[bounds.lowerBound..<idx].contains("/")
            if next == "/" || next == "." || next == "~" || (!prefixHasSlash && idx > bounds.lowerBound) {
                appendTrimmed((idx + 1)..<bounds.upperBound)
            }
        }
        return slices
    }

    private static func subrangeAroundTarget(
        chars: [Character],
        in bounds: Range<Int>,
        targetIndex: Int,
        splittingOn separator: Character
    ) -> Range<Int>? {
        var left = targetIndex
        while left > bounds.lowerBound && chars[left - 1] != separator {
            left -= 1
        }
        var right = targetIndex + 1
        while right < bounds.upperBound && chars[right] != separator {
            right += 1
        }
        if left == bounds.lowerBound && right == bounds.upperBound {
            return nil
        }
        return left..<right
    }

    private static func trimEnclosingPunctuation(
        chars: [Character],
        range: Range<Int>,
        targetIndex: Int?
    ) -> Range<Int>? {
        var start = range.lowerBound
        var end = range.upperBound

        while start < end && isLeadingWrapper(chars[start]) {
            start += 1
        }

        while start < end {
            let last = chars[end - 1]
            if last == ")" {
                if hasParenLocationSuffix(chars: chars, range: start..<end) {
                    break
                }
                let openCount = chars[start..<end].filter { $0 == "(" }.count
                let closeCount = chars[start..<end].filter { $0 == ")" }.count
                if closeCount > openCount {
                    end -= 1
                    continue
                }
                break
            }
            if isTrailingPunctuation(last) {
                end -= 1
                continue
            }
            break
        }

        guard start < end else { return nil }
        if let targetIndex {
            guard targetIndex >= start && targetIndex < end else { return nil }
        }
        return start..<end
    }

    // MARK: - Resolution

    private static func resolveSlice(
        chars: [Character],
        range: Range<Int>,
        requiredTargetIndex: Int?,
        searchRoots: [URL],
        homeDirectory: String,
        fileStatus: FileStatusProvider
    ) -> ResolvedLocation? {
        let token = String(chars[range])
        guard !token.isEmpty else { return nil }

        // Handle explicit `file://...` URLs; reject other URL schemes like `http://`, `https://`.
        if let schemeRange = token.range(of: "://") {
            let scheme = String(token[..<schemeRange.lowerBound]).lowercased()
            if scheme == "file", let parsed = parseFileURLString(token, fileStatus: fileStatus) {
                return ResolvedLocation(
                    fileURL: parsed.fileURL,
                    line: parsed.line,
                    endLine: parsed.endLine,
                    column: parsed.column,
                    matchRange: range
                )
            }
            return nil
        }

        // Parse optional trailing location spec (`:line:col`, `:line:col-endCol`, `:line`, `(line,col)`, `#Lline`).
        if let spec = parseLocationSpec(chars: chars, range: range),
           spec.pathEndIndex > range.lowerBound,
           requiredTargetIndex.map({ $0 < spec.matchEndIndex }) ?? true {
            let rawPath = String(chars[range.lowerBound..<spec.pathEndIndex])
            if let fileURL = resolveExistingFile(
                rawPath: rawPath,
                hasLineSpec: spec.line != nil,
                searchRoots: searchRoots,
                homeDirectory: homeDirectory,
                fileStatus: fileStatus
            ) {
                return ResolvedLocation(
                    fileURL: fileURL,
                    line: spec.line,
                    endLine: spec.endLine,
                    column: spec.column,
                    matchRange: range.lowerBound..<spec.matchEndIndex
                )
            }
        }

        // Fallback: treat the entire slice as a plain file path without line/column.
        if let fileURL = resolveExistingFile(
            rawPath: token,
            hasLineSpec: false,
            searchRoots: searchRoots,
            homeDirectory: homeDirectory,
            fileStatus: fileStatus
        ) {
            return ResolvedLocation(
                fileURL: fileURL,
                line: nil,
                endLine: nil,
                column: nil,
                matchRange: range
            )
        }

        return nil
    }

    private static func parseLocationSpec(chars: [Character], range: Range<Int>) -> ParsedLocationSpec? {
        let start = range.lowerBound
        let end = range.upperBound

        // 1. `#L12`, `#L12-L20`, `#L12C5`, `#L12:5` (reusing `ExternalOpenParser.parseLineAndColumnSpec`).
        if let hashIdx = chars[start..<end].lastIndex(of: "#"), hashIdx > start {
            let frag = String(chars[(hashIdx + 1)..<end])
            if let first = frag.first, first == "L" || first == "l" {
                let parsed = ExternalOpenParser.parseLineAndColumnSpec(frag)
                let hasValidRange = !frag.contains("-") || parsed.endLine != nil
                if let line = parsed.line, hasValidRange {
                    return ParsedLocationSpec(
                        pathEndIndex: hashIdx,
                        matchEndIndex: end,
                        line: line,
                        endLine: parsed.endLine,
                        column: parsed.column
                    )
                }
            }
        }

        // 2. `(line)` or `(line,col)` or `(line, col)`
        if let paren = parseParenLocation(chars: chars, range: range) {
            return paren
        }

        // 3. `:line:col`, `:line:col-endCol`, `:line-endLine`, `:line`
        return parseColonLocation(chars: chars, range: range)
    }

    private static func parseNonNegativeInt(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(raw), value >= 0 else {
            return nil
        }
        return value
    }

    private static func zeroBasedColumn(from parsedCol: Int) -> Int {
        parsedCol > 0 ? parsedCol - 1 : 0
    }

    private static func parseParenLocation(chars: [Character], range: Range<Int>) -> ParsedLocationSpec? {
        let start = range.lowerBound
        let end = range.upperBound
        guard end - start >= 4, chars[end - 1] == ")" else { return nil }
        guard let openIdx = chars[start..<(end - 1)].lastIndex(of: "("), openIdx > start else {
            return nil
        }

        let inner = String(chars[(openIdx + 1)..<(end - 1)])
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        if parts.count == 1, let line = ExternalOpenParser.parsePositiveInt(parts[0]) {
            return ParsedLocationSpec(
                pathEndIndex: openIdx,
                matchEndIndex: end,
                line: line,
                endLine: nil,
                column: nil
            )
        }
        if parts.count == 2,
           let line = ExternalOpenParser.parsePositiveInt(parts[0]),
           let col = parseNonNegativeInt(parts[1]) {
            return ParsedLocationSpec(
                pathEndIndex: openIdx,
                matchEndIndex: end,
                line: line,
                endLine: nil,
                column: zeroBasedColumn(from: col)
            )
        }
        return nil
    }

    private static func parseColonLocation(chars: [Character], range: Range<Int>) -> ParsedLocationSpec? {
        let start = range.lowerBound
        let end = range.upperBound

        guard let lastColon = chars[start..<end].lastIndex(of: ":"), lastColon > start else {
            return nil
        }
        let tail = String(chars[(lastColon + 1)..<end])
        guard !tail.isEmpty else { return nil }

        // Case A: range tail `a-b` — either `:line:col-endCol` or `:line-endLine`.
        if let dashIdx = tail.firstIndex(of: "-") {
            let lhs = String(tail[..<dashIdx])
            let rhs = String(tail[tail.index(after: dashIdx)...])

            if let prevColon = chars[start..<lastColon].lastIndex(of: ":"), prevColon > start,
               let line = ExternalOpenParser.parsePositiveInt(String(chars[(prevColon + 1)..<lastColon])),
               let startCol = parseNonNegativeInt(lhs),
               let endCol = parseNonNegativeInt(rhs),
               endCol >= startCol {
                return ParsedLocationSpec(
                    pathEndIndex: prevColon,
                    matchEndIndex: end,
                    line: line,
                    endLine: nil,
                    column: zeroBasedColumn(from: startCol)
                )
            }

            if let line = ExternalOpenParser.parsePositiveInt(lhs),
               let endLine = ExternalOpenParser.parsePositiveInt(rhs),
               endLine > line {
                return ParsedLocationSpec(
                    pathEndIndex: lastColon,
                    matchEndIndex: end,
                    line: line,
                    endLine: endLine,
                    column: nil
                )
            }
            return nil
        }

        // Case B: single numeric tail — either `:line:col` (allowing 0-based col) or `:line`.
        guard let lastNum = parseNonNegativeInt(tail) else { return nil }

        if let prevColon = chars[start..<lastColon].lastIndex(of: ":"), prevColon > start {
            let mid = String(chars[(prevColon + 1)..<lastColon])
            if let line = ExternalOpenParser.parsePositiveInt(mid) {
                return ParsedLocationSpec(
                    pathEndIndex: prevColon,
                    matchEndIndex: end,
                    line: line,
                    endLine: nil,
                    column: zeroBasedColumn(from: lastNum)
                )
            }
        }

        guard lastNum >= 1 else { return nil }
        return ParsedLocationSpec(
            pathEndIndex: lastColon,
            matchEndIndex: end,
            line: lastNum,
            endLine: nil,
            column: nil
        )
    }

    private static func hasParenLocationSuffix(chars: [Character], range: Range<Int>) -> Bool {
        var trimmedEnd = range.upperBound
        while trimmedEnd > range.lowerBound && isTrailingPunctuation(chars[trimmedEnd - 1]) {
            trimmedEnd -= 1
        }
        guard trimmedEnd > range.lowerBound else { return false }
        return parseParenLocation(chars: chars, range: range.lowerBound..<trimmedEnd) != nil
    }

    // MARK: - Path Lookup

    private static func resolveExistingFile(
        rawPath: String,
        hasLineSpec: Bool,
        searchRoots: [URL],
        homeDirectory: String,
        fileStatus: FileStatusProvider
    ) -> URL? {
        guard !rawPath.isEmpty, rawPath != "~" else { return nil }

        // Guard against matching plain words without slashes or file extensions when no line number is present.
        if !hasLineSpec && !rawPath.contains("/") && !rawPath.hasPrefix("~") {
            guard looksLikeStandaloneFilename(rawPath) else { return nil }
        }

        if rawPath.hasPrefix("~/") {
            let expanded = URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent(String(rawPath.dropFirst(2)))
                .standardizedFileURL
            return fileStatus(expanded.path) == .file ? expanded : nil
        }

        if rawPath.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: rawPath).standardizedFileURL
            return fileStatus(candidate.path) == .file ? candidate : nil
        }

        // Single pass per candidate form: exact relative path, git diff `a/`/`b/` strip, or repo-folder strip.
        let gitStripped: String? = (rawPath.hasPrefix("a/") || rawPath.hasPrefix("b/")) && rawPath.count > 2
            ? String(rawPath.dropFirst(2))
            : nil
        let splitFirst: (segment: String, remainder: String)? = rawPath.firstIndex(of: "/").flatMap { idx in
            let rem = String(rawPath[rawPath.index(after: idx)...])
            return rem.isEmpty ? nil : (String(rawPath[..<idx]), rem)
        }

        let relativeForms: [(path: String, requiredRootName: String?)] = [
            (rawPath, nil),
            gitStripped.map { ($0, nil) },
            splitFirst.map { ($0.remainder, $0.segment) },
        ].compactMap { $0 }

        for form in relativeForms {
            for root in searchRoots {
                if let requiredName = form.requiredRootName, root.lastPathComponent != requiredName {
                    continue
                }
                let candidate = root.appendingPathComponent(form.path).standardizedFileURL
                if fileStatus(candidate.path) == .file {
                    return candidate
                }
            }
        }

        return nil
    }

    private static func looksLikeStandaloneFilename(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        let stem = name[..<dot]
        let ext = name[name.index(after: dot)...]
        guard !stem.isEmpty, !ext.isEmpty, ext.count <= 12 else { return false }
        return ext.contains(where: { $0.isLetter })
    }

    private static func deduplicatedRoots(_ roots: [URL]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        result.reserveCapacity(roots.count)
        for root in roots {
            let canonical = LSPURI.canonicalFileURL(root)
            guard !canonical.path.isEmpty, seen.insert(canonical.path).inserted else { continue }
            result.append(canonical)
        }
        return result
    }

    // MARK: - Cell Span Aggregation

    /// Single-pass linear aggregation: cells within `range` are already ordered by `(row, col)`.
    private static func buildRowSpans(cells: [TerminalLinkCell], range: Range<Int>) -> [TerminalCellSpan] {
        guard range.lowerBound >= 0, range.upperBound <= cells.count, range.lowerBound < range.upperBound else {
            return []
        }
        var spans: [TerminalCellSpan] = []
        for idx in range {
            let cell = cells[idx]
            let cellEnd = cell.col + max(1, cell.width)
            if let last = spans.last, last.row == cell.row {
                spans[spans.count - 1] = TerminalCellSpan(
                    row: last.row,
                    startCol: min(last.startCol, cell.col),
                    endCol: max(last.endCol, cellEnd)
                )
            } else {
                spans.append(TerminalCellSpan(row: cell.row, startCol: cell.col, endCol: cellEnd))
            }
        }
        return spans
    }

    // MARK: - Character Classification

    private static func isHardDelimiter(_ ch: Character) -> Bool {
        if ch.isWhitespace || ch.isNewline { return true }
        switch ch {
        case "\"", "'", "`", "<", ">", "[", "]", "{", "}", ";", "|", "\\",
             "，", "。", "：", "；", "（", "）", "【", "】", "、", "《", "》", "「", "」", "『", "』", "！", "？":
            return true
        default:
            return false
        }
    }

    /// Wrappers not already excluded by `isHardDelimiter` that may precede a path token.
    private static func isLeadingWrapper(_ ch: Character) -> Bool {
        ch == "(" || ch == "," || ch == ":"
    }

    /// Trailing punctuation not already excluded by `isHardDelimiter`.
    private static func isTrailingPunctuation(_ ch: Character) -> Bool {
        ch == "." || ch == "," || ch == ":" || ch == "!" || ch == "?"
    }
}
