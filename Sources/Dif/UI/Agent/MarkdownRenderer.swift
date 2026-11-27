import AppKit
import Foundation
import SwiftUI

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
    var children: [MarkdownBlock]

    init(
        text: String,
        isTask: Bool = false,
        isChecked: Bool = false,
        children: [MarkdownBlock] = []
    ) {
        self.text = text
        self.isTask = isTask
        self.isChecked = isChecked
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
    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return parseLines(lines)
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
        guard let raw = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .plain
        }
        let lower = raw.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "{" || $0 == ":" })
            .first
            .map(String.init) ?? raw.lowercased()

        switch lower {
        case "swift": return LanguageSpec.detect(path: "file.swift")
        case "ts", "typescript": return LanguageSpec.detect(path: "file.ts")
        case "tsx": return LanguageSpec.detect(path: "file.tsx")
        case "js", "javascript", "node": return LanguageSpec.detect(path: "file.js")
        case "jsx": return LanguageSpec.detect(path: "file.jsx")
        case "go", "golang": return LanguageSpec.detect(path: "file.go")
        case "py", "python", "python3": return LanguageSpec.detect(path: "file.py")
        case "rs", "rust": return LanguageSpec.detect(path: "file.rs")
        case "sh", "bash", "zsh", "shell", "fish", "console": return LanguageSpec.detect(path: "file.sh")
        case "json", "json5", "jsonc": return LanguageSpec.detect(path: "file.json")
        case "yaml", "yml": return LanguageSpec.detect(path: "file.yaml")
        case "sql", "sqlite", "postgres", "postgresql", "mysql": return LanguageSpec.detect(path: "file.sql")
        case "md", "markdown", "mdx": return LanguageSpec.detect(path: "file.md")
        case "kt", "kotlin", "kts": return LanguageSpec.detect(path: "file.kt")
        case "java": return LanguageSpec.detect(path: "file.java")
        case "c": return LanguageSpec.detect(path: "file.c")
        case "cpp", "c++", "cxx", "cc", "hpp", "h": return LanguageSpec.detect(path: "file.cpp")
        case "objc", "objective-c", "mm", "m": return LanguageSpec.detect(path: "file.m")
        case "cs", "csharp", "c#": return LanguageSpec.detect(path: "file.cs")
        case "rb", "ruby": return LanguageSpec.detect(path: "file.rb")
        case "php": return LanguageSpec.detect(path: "file.php")
        case "dart": return LanguageSpec.detect(path: "file.dart")
        case "lua": return LanguageSpec.detect(path: "file.lua")
        case "css", "scss", "less", "sass": return LanguageSpec.detect(path: "file.css")
        case "html", "htm", "xml", "svg", "plist": return LanguageSpec.detect(path: "file.\(lower)")
        case "toml", "ini", "env", "dotenv", "properties": return LanguageSpec.detect(path: "file.toml")
        case "proto", "protobuf": return LanguageSpec.detect(path: "file.proto")
        case "cmake": return LanguageSpec.detect(path: "file.cmake")
        case "dockerfile", "docker": return LanguageSpec.detect(path: "Dockerfile")
        case "makefile", "make": return LanguageSpec.detect(path: "Makefile")
        case "groovy", "gradle": return LanguageSpec.detect(path: "file.groovy")
        default: return LanguageSpec.detect(path: "file.\(lower)")
        }
    }

    /// Classifies each line of a unified diff / patch snippet.
    static func classifyDiffLines(_ code: String) -> [MarkdownDiffLine] {
        let normalized = code
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map { raw in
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
    }

    /// Rewrites inline-code and bare repo file path tokens (e.g. `` `Sources/Dif/App/Store.swift:404` `` or
    /// `path/to/file.swift:12:4`) into `diffcode://open?...` markdown links when the resolved file exists.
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

    // MARK: - Block Parsing Internals

    private static func parseLines(_ lines: [String]) -> [MarkdownBlock] {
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
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if let close = fenceMarker(in: candidate),
                       close.char == fence.char,
                       close.length >= fence.length,
                       close.info.isEmpty {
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
                              !startsNewBlock(lines, at: index),
                              !quoteLines.isEmpty {
                        quoteLines.append(current)
                        index += 1
                    } else {
                        break
                    }
                }
                let innerBlocks = parseLines(quoteLines)
                blocks.append(.blockquote(blocks: innerBlocks))
                continue
            }

            // 5. GFM Table (header + delimiter row)
            if index + 1 < lines.count,
               let alignments = parseTableDelimiterRow(lines[index + 1]),
               let headers = parseTableRow(line),
               !headers.isEmpty {
                let columnCount = max(headers.count, alignments.count)
                let normalizedHeaders = padRow(headers, to: columnCount)
                let normalizedAlignments = alignments.count >= columnCount
                    ? Array(alignments.prefix(columnCount))
                    : alignments + Array(repeating: .leading, count: columnCount - alignments.count)
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let rowLine = lines[index]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") || startsNewBlock(lines, at: index) {
                        break
                    }
                    if let cells = parseTableRow(rowLine) {
                        rows.append(padRow(cells, to: columnCount))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.table(headers: normalizedHeaders, alignments: normalizedAlignments, rows: rows))
                continue
            }

            // 6. Ordered or Unordered List (including task lists & nested lists)
            if let firstMarker = parseListMarker(line) {
                let isOrdered = firstMarker.ordered
                let startIndex = firstMarker.number ?? 1
                var items: [MarkdownListItem] = []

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
                        if indent > baseIndent && !nestedLines.isEmpty {
                            nestedLines.append(deindent(nextLine, by: baseIndent + 2))
                            index += 1
                            continue
                        }
                        if startsNewBlock(lines, at: index) && indent <= baseIndent {
                            break
                        }
                        if nestedLines.isEmpty {
                            itemLines.append(nextTrimmed)
                        } else {
                            nestedLines.append(deindent(nextLine, by: baseIndent + 2))
                        }
                        index += 1
                    }

                    let joined = itemLines.joined(separator: "\n")
                    let (isTask, isChecked, cleanText) = extractTaskState(from: joined)
                    let children = nestedLines.isEmpty ? [] : parseLines(nestedLines)
                    items.append(MarkdownListItem(text: cleanText, isTask: isTask, isChecked: isChecked, children: children))

                    if index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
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
                if startsNewBlock(lines, at: index) {
                    break
                }
                paragraphLines.append(candidate)
                index += 1
            }

            if !paragraphLines.isEmpty {
                let text = paragraphLines
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: "\n")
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

    private static func parseTableDelimiterRow(_ line: String) -> [MarkdownTableAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return nil }
        guard let cells = parseTableRow(trimmed), !cells.isEmpty else { return nil }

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

    private static func startsNewBlock(_ lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if fenceMarker(in: line) != nil { return true }
        if parseATXHeading(line) != nil { return true }
        if isThematicBreak(trimmed) { return true }
        if isBlockquoteLine(line) { return true }
        if parseListMarker(line) != nil { return true }
        if index + 1 < lines.count,
           parseTableDelimiterRow(lines[index + 1]) != nil,
           parseTableRow(line) != nil {
            return true
        }
        return false
    }

    // MARK: - Path & DiffCode Link Rewriting

    private static let inlineCodeRegex = try! NSRegularExpression(pattern: "`([^`\n]+)`", options: [])
    private static let barePathRegex = try! NSRegularExpression(
        pattern: #"(?<![\w:/(\[`])((?:\./|\../|/)?[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)*\.[A-Za-z0-9]{1,10})(?::(\d+)(?::(\d+))?)?(?![\w/\-`]|\.\w)"#,
        options: []
    )
    private static let markdownLinkRegex = try! NSRegularExpression(
        pattern: #"\[[^\]]*\]\([^)]+\)|`[^`\n]+`|https?://[^\s)>]+"#,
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

        let (pathPart, line, column) = splitPathAndLineColumn(candidate)
        guard !pathPart.isEmpty, pathPart.contains(".") || pathPart.contains("/") else { return nil }

        let resolvedPath: String
        if pathPart.hasPrefix("/") {
            resolvedPath = pathPart
        } else {
            let cleaned = pathPart.hasPrefix("./") ? String(pathPart.dropFirst(2)) : pathPart
            resolvedPath = (repoRootPath as NSString).appendingPathComponent(cleaned)
        }

        guard fileExists(resolvedPath) else { return nil }
        return ExternalOpenParser.makeOpenURL(
            path: resolvedPath,
            line: line,
            column: column,
            root: repoRootPath,
            mode: .auto
        )
    }

    private static func splitPathAndLineColumn(_ token: String) -> (path: String, line: Int?, column: Int?) {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return (token, nil, nil) }
        if parts.count >= 3,
           let line = Int(parts[parts.count - 2]), line >= 1,
           let col = Int(parts[parts.count - 1]), col >= 1 {
            let path = parts[..<(parts.count - 2)].joined(separator: ":")
            return (path, line, col)
        }
        if let line = Int(parts[parts.count - 1]), line >= 1 {
            let path = parts[..<(parts.count - 1)].joined(separator: ":")
            return (path, line, nil)
        }
        return (token, nil, nil)
    }
}

// MARK: - Memoized Block Cache

@MainActor
private final class MarkdownBlockCache {
    static let shared = MarkdownBlockCache()

    private struct Entry {
        let text: String
        let blocks: [MarkdownBlock]
    }

    private var entries: [Int: Entry] = [:]
    private var order: [Int] = []
    private let maxEntries = 96

    func blocks(for text: String) -> [MarkdownBlock] {
        guard !text.isEmpty else { return [] }
        let key = text.hashValue
        if let hit = entries[key], hit.text == text {
            return hit.blocks
        }
        let parsed = MarkdownDocumentParser.parse(text)
        entries[key] = Entry(text: text, blocks: parsed)
        order.append(key)
        if order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        return parsed
    }
}

// MARK: - SwiftUI Markdown Renderer

/// Native, zero-dependency Alma-style GFM renderer with DiffCode syntax highlighting and `diffcode://` link dispatch.
struct AlmaMarkdownView: View {
    let markdown: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat = 12.5
    var onOpenURL: ((URL) -> OpenURLAction.Result)? = nil
    var onAskSelection: ((String) -> Void)? = nil
    var onSideChatSelection: ((String) -> Void)? = nil

    @State private var selectionCoordinator = AlmaMarkdownSelectionCoordinator()

    private var selectionEnabled: Bool {
        onAskSelection != nil || onSideChatSelection != nil
    }

    var body: some View {
        let _ = syncSelectionCallbacks()
        let split = MarkdownDocumentParser.splitStreamingDocument(markdown)
        let prefixBlocks = split.completedPrefix.isEmpty
            ? []
            : MarkdownBlockCache.shared.blocks(for: split.completedPrefix)
        let tailBlocks = split.activeTail.isEmpty
            ? []
            : MarkdownDocumentParser.parse(split.activeTail)

        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(prefixBlocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: fontSize)
            }
            ForEach(Array(tailBlocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: fontSize)
                    .id("tail-\(prefixBlocks.count + index)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(OptionalOpenURLModifier(onOpenURL: onOpenURL))
        .environment(\.almaMarkdownSelectionCoordinator, selectionEnabled ? selectionCoordinator : nil)
        .overlay(alignment: .topLeading) {
            if selectionEnabled && !selectionCoordinator.selectedText.isEmpty {
                AlmaMarkdownSelectionOverlay(coordinator: selectionCoordinator)
            }
        }
        .zIndex(selectionEnabled && !selectionCoordinator.selectedText.isEmpty ? 300 : 0)
    }

    private func syncSelectionCallbacks() {
        selectionCoordinator.onAskSelection = onAskSelection
        selectionCoordinator.onSideChatSelection = onSideChatSelection
    }
}

private struct OptionalOpenURLModifier: ViewModifier {
    let onOpenURL: ((URL) -> OpenURLAction.Result)?

    func body(content: Content) -> some View {
        if let onOpenURL {
            content.environment(\.openURL, OpenURLAction { url in
                onOpenURL(url)
            })
        } else {
            content
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let repoRootPath: String?
    let fontSize: CGFloat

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
                color: .difText
            )

        case .blockquote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.difAccent.opacity(0.65))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(inner.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(block: child, repoRootPath: repoRootPath, fontSize: fontSize * 0.96)
                    }
                }
                .foregroundStyle(Color.difText2)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.difChip.opacity(0.45))
            )

        case .list(let ordered, let startIndex, let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                    MarkdownListItemView(
                        item: item,
                        ordered: ordered,
                        ordinal: startIndex + offset,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize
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
                fontSize: fontSize
            )

        case .codeBlock(let lang, let code):
            MarkdownCodeBlockView(lang: lang, code: code, fontSize: fontSize)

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
                color: level >= 5 ? .difText2 : .difText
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
    let repoRootPath: String?
    let fontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                bulletView
                    .frame(minWidth: UI.s(15), alignment: .trailing)
                AlmaInlineMarkdownText(
                    text: item.text,
                    repoRootPath: repoRootPath,
                    fontSize: fontSize,
                    weight: .regular,
                    color: item.isTask && item.isChecked ? .difText2 : .difText
                )
            }
            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(block: child, repoRootPath: repoRootPath, fontSize: fontSize)
                    }
                }
                .padding(.leading, UI.s(20))
            }
        }
    }

    @ViewBuilder
    private var bulletView: some View {
        if item.isTask {
            Image(systemName: item.isChecked ? "checkmark.square.fill" : "square")
                .font(.ui(size: fontSize * 0.9, weight: .semibold))
                .foregroundStyle(item.isChecked ? Color.difAdded : Color.difText3)
        } else if ordered {
            Text("\(ordinal).")
                .font(.ui(size: fontSize * 0.9, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.difText3)
        } else {
            Text("•")
                .font(.ui(size: fontSize, weight: .bold))
                .foregroundStyle(Color.difText3)
        }
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, header in
                        AlmaInlineMarkdownText(
                            text: header,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize * 0.92,
                            weight: .semibold,
                            color: .difText
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: swiftAlignment(for: col))
                        .background(Color.difChip.opacity(0.9))
                    }
                }

                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 1)

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                            AlmaInlineMarkdownText(
                                text: cell,
                                repoRootPath: repoRootPath,
                                fontSize: fontSize * 0.9,
                                weight: .regular,
                                color: .difText
                            )
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: swiftAlignment(for: col))
                            .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.difChip.opacity(0.32))
                        }
                    }

                    if rowIndex + 1 < rows.count {
                        Rectangle()
                            .fill(Color.difHairline.opacity(0.7))
                            .frame(height: 0.75)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 1)
            )
        }
    }

    private func swiftAlignment(for column: Int) -> Alignment {
        let align = column < alignments.count ? alignments[column] : .leading
        switch align {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private struct MarkdownCodeBlockView: View {
    let lang: String?
    let code: String
    let fontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var showMermaidSource = false
    @State private var showMermaidFullscreen = false
    @State private var mermaidViewportWidth: CGFloat = 0

    private var normalizedLang: String {
        lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private var isMermaid: Bool {
        normalizedLang == "mermaid"
    }

    private var supportsBrowserPreview: Bool {
        ["mermaid", "html", "htm", "svg"].contains(normalizedLang)
    }

    var body: some View {
        let mermaidStatus: MermaidParseStatus? = isMermaid ? MermaidDiagramParser.inspect(code) : nil
        let parsedMermaid: MermaidDiagram? = if case let .parsed(diagram) = mermaidStatus { diagram } else { nil }
        let desiredMermaidCardWidth: CGFloat? = if let parsedMermaid, !showMermaidSource {
            max(320, ceil(MermaidDiagramView.preferredContentSize(for: parsedMermaid, zoomScale: 1.0).width) + 24)
        } else {
            nil
        }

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

                if parsedMermaid != nil {
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            showMermaidSource.toggle()
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: showMermaidSource ? "chart.bar.doc.horizontal" : "chevron.left.forwardslash.chevron.right")
                                .font(.ui(size: 9.5, weight: .semibold))
                            Text(showMermaidSource ? L("Diagram", "图表") : L("Source", "源码"))
                                .font(.ui(size: 10, weight: .medium))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                    .help(showMermaidSource ? L("Show rendered diagram", "显示渲染图表") : L("Show Mermaid source", "显示 Mermaid 源码"))

                    Button {
                        showMermaidFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                    .help(L("Fullscreen zoomable diagram preview", "全屏缩放预览"))
                    .accessibilityLabel(L("Zoom", "放大"))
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
                                .background(Capsule().fill(Color.difSelection.opacity(0.7)))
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
                            .background(Capsule().fill(Color.difSelection.opacity(0.7)))
                        }
                    }
                    .buttonStyle(.plain)
                    .help(L("Render in default browser", "在默认浏览器中预览"))
                    .accessibilityLabel(L("Open in Browser", "在浏览器打开"))
                }

                Button {
                    copyToPasteboard(code)
                } label: {
                    if parsedMermaid != nil {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.difChip))
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.ui(size: 10, weight: .semibold))
                            Text(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                                .font(.ui(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.difChip))
                    }
                }
                .buttonStyle(.plain)
                .help(copied ? L("Copied", "已复制") : L("Copy", "复制"))
                .accessibilityLabel(copied ? L("Copied", "已复制") : L("Copy", "复制"))
            }
            .padding(.horizontal, parsedMermaid != nil ? 9 : 10)
            .padding(.vertical, 6)
            .background(Color.difChip.opacity(0.65))

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

            if let parsedMermaid, !showMermaidSource {
                ScrollView(.horizontal, showsIndicators: true) {
                    MermaidDiagramView(diagram: parsedMermaid)
                        .padding(10)
                        .frame(minWidth: max(0, mermaidViewportWidth), alignment: .center)
                }
                .background(
                    Color.difWindow.opacity(0.5)
                        .background(
                            GeometryReader { proxy in
                                Color.clear
                                    .onChange(of: proxy.size.width, initial: true) { _, newWidth in
                                        if abs(mermaidViewportWidth - newWidth) > 0.5 {
                                            mermaidViewportWidth = newWidth
                                        }
                                    }
                            }
                        )
                )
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

                ScrollView(.horizontal, showsIndicators: true) {
                    Text(highlightedAttributedCode)
                        .font(.code(fontSize * 0.92))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.difPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        Group {
            if let desiredMermaidCardWidth {
                card
                    .frame(maxWidth: desiredMermaidCardWidth)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                card
            }
        }
        .sheet(isPresented: $showMermaidFullscreen) {
            if let parsedMermaid {
                MermaidFullscreenPreviewSheet(
                    diagram: parsedMermaid,
                    sourceCode: code,
                    onCopy: { copyToPasteboard(code) },
                    onOpenInBrowser: { openInBrowser() }
                )
            }
        }
    }

    private var highlightedAttributedCode: AttributedString {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let theme: CanvasTheme = colorScheme == .dark ? .dark : .light
        let spec = MarkdownDocumentParser.languageSpec(forFenceLanguage: lang)

        guard spec.family != .plain, lines.count <= 450 else {
            var plain = AttributedString(code)
            plain[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(cgColor: theme.text)
            return plain
        }

        let lineSpans = Highlighter.highlight(lines, language: spec)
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
        return result
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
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

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("diffcode-preview-\(UUID().uuidString.prefix(8)).html")
        do {
            try htmlContent.write(to: fileURL, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open(fileURL)
        } catch {
            // Silently ignore write failures in preview helper
        }
    }
}

private struct MarkdownDiffBlockView: View {
    let code: String
    let fontSize: CGFloat

    @State private var copied = false

    var body: some View {
        let lines = MarkdownDocumentParser.classifyDiffLines(code)
        let addedCount = lines.filter { $0.kind == .added }.count
        let removedCount = lines.filter { $0.kind == .removed }.count

        VStack(alignment: .leading, spacing: 0) {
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
                    .background(Capsule().fill(Color.difChip))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.difChip.opacity(0.65))

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.code(fontSize * 0.91))
                            .foregroundStyle(foreground(for: line.kind))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.difPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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

/// Renders inline GFM spans with clickable `diffcode://` and standard links.
struct AlmaInlineMarkdownText: View {
    let text: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat = 12.5
    var weight: Font.Weight = .regular
    var color: Color = .difText

    @Environment(\.openURL) private var openURL
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator

    var body: some View {
        let linked = MarkdownDocumentParser.rewriteRepoPathLinks(in: text, repoRootPath: repoRootPath)
        if let selectionCoordinator {
            AlmaSelectableMarkdownText(
                linkedMarkdown: linked,
                rawFallbackText: text,
                fontSize: fontSize,
                weight: weight,
                color: color,
                selectionCoordinator: selectionCoordinator,
                onOpenURL: { url in openURL(url) }
            )
        } else if var attr = try? AttributedString(
            markdown: linked,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            let _ = styleInlineRuns(&attr)
            Text(attr)
                .font(.ui(size: fontSize, weight: weight))
                .foregroundStyle(color)
                .tint(Color.difAccent)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(text)
                .font(.ui(size: fontSize, weight: weight))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func styleInlineRuns(_ attr: inout AttributedString) {
        let codeFont = Font.code(fontSize * 0.91)
        for run in attr.runs {
            let intent = run[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self]
            let link = run[AttributeScopes.FoundationAttributes.LinkAttribute.self]
            if let intent, intent.contains(.code) {
                attr[run.range][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = codeFont
                if link == nil {
                    attr[run.range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color(Palette.chip)
                }
            }
            if link != nil {
                attr[run.range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(Palette.accent)
            }
        }
    }
}

// MARK: - Selection Coordinator & AppKit Selectable Text (Item 10)

@MainActor
final class AlmaActiveSelectionRegistry {
    static let shared = AlmaActiveSelectionRegistry()
    weak var activeCoordinator: AlmaMarkdownSelectionCoordinator?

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
}

@Observable
@MainActor
final class AlmaMarkdownSelectionCoordinator: @unchecked Sendable {
    var selectedText: String = ""
    var selectionLocalRect: CGRect = .zero
    var selectionVersion: Int = 0
    weak var activeTextView: NSTextView?

    @ObservationIgnored weak var pillHostView: NSView?
    @ObservationIgnored nonisolated(unsafe) private var eventMonitor: Any?
    @ObservationIgnored private var selectionActivationID: Int = 0
    @ObservationIgnored private var isScrollRefreshScheduled = false

    @ObservationIgnored var onAskSelection: ((String) -> Void)?
    @ObservationIgnored var onSideChatSelection: ((String) -> Void)?

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    func updateSelection(text: String, localRect: CGRect, from textView: NSTextView) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if activeTextView === textView {
                clearSelection()
            }
            return
        }
        AlmaActiveSelectionRegistry.shared.activate(self)
        if activeTextView !== textView {
            // Deselect the previously active sibling text view so only one block shows selection at a time.
            activeTextView?.setSelectedRange(NSRange(location: 0, length: 0))
        }
        activeTextView = textView
        selectedText = trimmed
        selectionLocalRect = localRect
        selectionActivationID &+= 1
        selectionVersion &+= 1
        installEventMonitorIfNeeded()
    }

    func clearIfActive(_ textView: NSTextView) {
        guard activeTextView === textView else { return }
        clearSelection()
    }

    func clearSelection() {
        removeEventMonitor()
        isScrollRefreshScheduled = false
        pillHostView = nil
        activeTextView?.setSelectedRange(NSRange(location: 0, length: 0))
        activeTextView = nil
        selectedText = ""
        selectionLocalRect = .zero
        selectionActivationID &+= 1
        selectionVersion &+= 1
        AlmaActiveSelectionRegistry.shared.deactivateIfActive(self)
    }

    func triggerAsk() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        clearSelection()
        onAskSelection?(snippet)
    }

    func triggerSideChat() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        clearSelection()
        onSideChatSelection?(snippet)
    }

    private func installEventMonitorIfNeeded() {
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

    private func handleMonitoredEvent(_ event: NSEvent) -> NSEvent? {
        guard !selectedText.isEmpty else {
            removeEventMonitor()
            return event
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if let pillHostView,
               let pillWindow = pillHostView.window,
               event.window === pillWindow {
                let pointInPill = pillHostView.convert(event.locationInWindow, from: nil)
                if pillHostView.bounds.contains(pointInPill) {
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
            let isInsideTextView = !visible.isEmpty && visible.contains(pointInTextView)
            if !isInsideTextView {
                clearSelection()
            }
            return event

        case .keyDown:
            if let textView = activeTextView,
               let textWindow = textView.window,
               event.window === textWindow,
               event.keyCode == 53,
               !textView.hasMarkedText() {
                clearSelection()
                return nil
            }
            return event

        case .scrollWheel:
            guard let textView = activeTextView,
                  let textWindow = textView.window,
                  event.window === textWindow else {
                return event
            }
            scheduleScrollRefresh()
            return event

        default:
            return event
        }
    }

    private func scheduleScrollRefresh() {
        guard !isScrollRefreshScheduled else { return }
        isScrollRefreshScheduled = true
        let capturedActivationID = selectionActivationID
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScrollRefreshScheduled = false
            guard self.selectionActivationID == capturedActivationID,
                  !self.selectedText.isEmpty,
                  let textView = self.activeTextView,
                  textView.window != nil else {
                return
            }
            let visible = textView.visibleRect
            let target = self.selectionLocalRect
            let minVisibleOverlap = min(6, max(1, target.height * 0.35))
            let intersection = visible.intersection(target)
            if visible.isEmpty || intersection.isNull || intersection.height < minVisibleOverlap || intersection.width < 1 {
                self.clearSelection()
            } else {
                self.selectionVersion &+= 1
            }
        }
    }
}

private struct AlmaMarkdownSelectionKey: EnvironmentKey {
    static let defaultValue: AlmaMarkdownSelectionCoordinator? = nil
}

private extension EnvironmentValues {
    var almaMarkdownSelectionCoordinator: AlmaMarkdownSelectionCoordinator? {
        get { self[AlmaMarkdownSelectionKey.self] }
        set { self[AlmaMarkdownSelectionKey.self] = newValue }
    }
}

/// Lightweight AppKit `NSTextView` wrapper supporting exact substring selection, context menu actions,
/// floating selection pill, and clickable `diffcode://` / `https://` links without nested scroll views.
struct AlmaSelectableMarkdownText: NSViewRepresentable {
    let linkedMarkdown: String
    let rawFallbackText: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let color: Color
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator
    let onOpenURL: (URL) -> Void

    @Environment(\.colorScheme) private var colorScheme

    final class SelectableTextView: NSTextView {
        weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator?
        var onOpenURL: ((URL) -> Void)?
        var isDraggingSelection = false
        var isUpdatingFromSwiftUI = false
        var lastAppliedSignature: Coordinator.RenderSignature?
        private var isPublishScheduled = false

        override func scrollWheel(with event: NSEvent) {
            nextResponder?.scrollWheel(with: event)
        }

        override func mouseDown(with event: NSEvent) {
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

        override func selectAll(_ sender: Any?) {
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
                          coordinator.selectionVersion == capturedVersion else {
                        return
                    }
                    coordinator.clearIfActive(self)
                }
            }
            return resigned
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let baseMenu = super.menu(for: event) ?? NSMenu()
            let range = selectedRange()
            guard range.length > 0 else { return baseMenu }
            let selected = (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return baseMenu }

            var customItems: [NSMenuItem] = []
            if selectionCoordinator?.onAskSelection != nil {
                let askItem = NSMenuItem(
                    title: L("Ask in Current Thread", "在当前会话提问"),
                    action: #selector(handleAskInCurrentThread(_:)),
                    keyEquivalent: ""
                )
                askItem.target = self
                askItem.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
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

            if !customItems.isEmpty {
                let menu = NSMenu()
                for item in customItems { menu.addItem(item) }
                menu.addItem(.separator())
                for item in baseMenu.items {
                    if let copy = item.copy() as? NSMenuItem {
                        menu.addItem(copy)
                    }
                }
                return menu
            }
            return baseMenu
        }

        @objc private func handleAskInCurrentThread(_ sender: Any?) {
            let range = selectedRange()
            guard range.length > 0 else { return }
            let selected = (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return }
            selectionCoordinator?.clearSelection()
            selectionCoordinator?.onAskSelection?(selected)
        }

        @objc private func handleAskInSideChat(_ sender: Any?) {
            let range = selectedRange()
            guard range.length > 0 else { return }
            let selected = (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return }
            selectionCoordinator?.clearSelection()
            selectionCoordinator?.onSideChatSelection?(selected)
        }

        func publishSelectionIfNeeded() {
            guard !isUpdatingFromSwiftUI, !isDraggingSelection else { return }
            guard !isPublishScheduled else { return }
            isPublishScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isPublishScheduled = false
                guard !self.isUpdatingFromSwiftUI, !self.isDraggingSelection else { return }
                let range = self.selectedRange()
                guard range.length > 0 else {
                    self.selectionCoordinator?.clearIfActive(self)
                    return
                }
                let rawSelected = (self.string as NSString).substring(with: range)
                guard !rawSelected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.selectionCoordinator?.clearIfActive(self)
                    return
                }
                let rect = self.boundingRectForSelectedRange(range)
                self.selectionCoordinator?.updateSelection(text: rawSelected, localRect: rect, from: self)
            }
        }

        private func boundingRectForSelectedRange(_ charRange: NSRange) -> CGRect {
            guard let layoutManager, let textContainer else {
                return CGRect(x: 0, y: 0, width: max(1, bounds.width), height: 18)
            }
            if bounds.width > 0, abs(textContainer.containerSize.width - bounds.width) > 0.5 {
                textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
            }
            layoutManager.ensureLayout(for: textContainer)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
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
                let used = layoutManager.usedRect(for: textContainer)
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
        var cachedAttributed: NSAttributedString = NSAttributedString()

        struct RenderSignature: Equatable {
            let linkedMarkdown: String
            let rawFallbackText: String
            let fontSize: CGFloat
            let weightRaw: String
            let color: Color
            let colorScheme: ColorScheme
            let uiScale: CGFloat
            let codeFontFamily: String?
        }

        init(_ parent: AlmaSelectableMarkdownText) {
            self.parent = parent
        }

        func makeSignature(for parent: AlmaSelectableMarkdownText, colorScheme: ColorScheme) -> RenderSignature {
            RenderSignature(
                linkedMarkdown: parent.linkedMarkdown,
                rawFallbackText: parent.rawFallbackText,
                fontSize: parent.fontSize,
                weightRaw: "\(parent.weight)",
                color: parent.color,
                colorScheme: colorScheme,
                uiScale: UI.scale,
                codeFontFamily: Settings.shared.codeFontFamily
            )
        }

        func attributedString(for parent: AlmaSelectableMarkdownText, signature: RenderSignature) -> NSAttributedString {
            if signature == cachedSignature {
                return cachedAttributed
            }
            let built = Self.buildAttributedString(
                linkedMarkdown: parent.linkedMarkdown,
                rawFallbackText: parent.rawFallbackText,
                fontSize: parent.fontSize,
                weight: parent.weight,
                color: parent.color
            )
            cachedSignature = signature
            cachedAttributed = built
            return built
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL {
                parent.onOpenURL(url)
                return true
            }
            if let str = link as? String, let url = URL(string: str) {
                parent.onOpenURL(url)
                return true
            }
            return false
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? SelectableTextView else { return }
            tv.publishSelectionIfNeeded()
        }

        private static func buildAttributedString(
            linkedMarkdown: String,
            rawFallbackText: String,
            fontSize: CGFloat,
            weight: Font.Weight,
            color: Color
        ) -> NSAttributedString {
            let scaledSize = fontSize * UI.scale
            let baseNSWeight = nsFontWeight(weight)
            let baseFont = NSFont.systemFont(ofSize: scaledSize, weight: baseNSWeight)
            let baseNSColor = NSColor(color)

            guard let attr = try? AttributedString(
                markdown: linkedMarkdown,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) else {
                return NSAttributedString(
                    string: rawFallbackText,
                    attributes: [.font: baseFont, .foregroundColor: baseNSColor]
                )
            }

            let output = NSMutableAttributedString()
            for run in attr.runs {
                let fragment = String(attr[run.range].characters)
                let intent = run[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self]
                let link = run[AttributeScopes.FoundationAttributes.LinkAttribute.self]

                var runFont = baseFont
                if let intent {
                    if intent.contains(.code) {
                        runFont = MonospaceFonts.font(family: Settings.shared.codeFontFamily, size: fontSize * 0.91 * UI.scale)
                    } else {
                        if intent.contains(.stronglyEmphasized) {
                            runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask)
                        }
                        if intent.contains(.emphasized) {
                            runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
                        }
                    }
                }

                var attrs: [NSAttributedString.Key: Any] = [
                    .font: runFont,
                    .foregroundColor: link != nil ? Palette.accent : baseNSColor,
                ]

                if let intent, intent.contains(.code), link == nil {
                    attrs[.backgroundColor] = Palette.chip
                }
                if let intent, intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                if let link {
                    attrs[.link] = link
                    attrs[.cursor] = NSCursor.pointingHand
                }

                output.append(NSAttributedString(string: fragment, attributes: attrs))
            }
            return output
        }

        private static func nsFontWeight(_ weight: Font.Weight) -> NSFont.Weight {
            switch weight {
            case .ultraLight: return .ultraLight
            case .thin: return .thin
            case .light: return .light
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            case .heavy: return .heavy
            case .black: return .black
            default: return .regular
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SelectableTextView {
        let tv = SelectableTextView()
        tv.delegate = context.coordinator
        tv.selectionCoordinator = selectionCoordinator
        tv.onOpenURL = onOpenURL
        tv.isEditable = false
        tv.isSelectable = true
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
        let sig = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        let attr = context.coordinator.attributedString(for: self, signature: sig)
        tv.textStorage?.setAttributedString(attr)
        tv.lastAppliedSignature = sig
        return tv
    }

    func updateNSView(_ nsView: SelectableTextView, context: Context) {
        context.coordinator.parent = self
        nsView.selectionCoordinator = selectionCoordinator
        nsView.onOpenURL = onOpenURL
        let sig = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        if nsView.lastAppliedSignature != sig {
            let attr = context.coordinator.attributedString(for: self, signature: sig)
            nsView.isUpdatingFromSwiftUI = true
            let prevSelection = nsView.selectedRange()
            nsView.textStorage?.setAttributedString(attr)
            if prevSelection.length > 0 && prevSelection.location + prevSelection.length <= attr.length {
                nsView.setSelectedRange(prevSelection)
            }
            nsView.lastAppliedSignature = sig
            nsView.isUpdatingFromSwiftUI = false
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableTextView, context: Context) -> CGSize? {
        let sig = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        let attr = context.coordinator.attributedString(for: self, signature: sig)
        let targetWidth: CGFloat? = if let w = proposal.width, w.isFinite, w > 0 { w } else { nil }
        return MarkdownAttributedMeasurer.measure(attr, maxWidth: targetWidth)
    }
}

@MainActor
private enum MarkdownAttributedMeasurer {
    private static let textStorage = NSTextStorage()
    private static let layoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        textStorage.addLayoutManager(lm)
        return lm
    }()
    private static let textContainer: NSTextContainer = {
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        layoutManager.addTextContainer(tc)
        return tc
    }()

    static func measure(_ attr: NSAttributedString, maxWidth: CGFloat?) -> CGSize {
        textStorage.setAttributedString(attr)
        textContainer.containerSize = NSSize(
            width: maxWidth ?? CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let width = maxWidth ?? max(1, ceil(used.width))
        let height = max(1, ceil(used.height))
        return CGSize(width: width, height: height)
    }
}

private struct AlmaMarkdownSelectionOverlay: View {
    var coordinator: AlmaMarkdownSelectionCoordinator

    private struct ResolvedAnchor: Equatable {
        let rect: CGRect
        let visibleTopY: CGFloat
    }

    @State private var resolvedAnchor: ResolvedAnchor? = nil
    @State private var pillSize: CGSize = CGSize(width: 232, height: 28)

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                AlmaSelectionCoordinateBridge(
                    coordinator: coordinator,
                    selectionVersion: coordinator.selectionVersion,
                    onResolveRect: { resolved, visibleTopY in
                        let next = ResolvedAnchor(rect: resolved, visibleTopY: visibleTopY)
                        if resolvedAnchor != next {
                            resolvedAnchor = next
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)

                if let anchor = resolvedAnchor {
                    let pillW = pillSize.width > 0 ? pillSize.width : 232
                    let pillH = pillSize.height > 0 ? pillSize.height : 28
                    let clampedX = max(4, min(max(4, proxy.size.width - pillW - 4), anchor.rect.midX - pillW * 0.5))
                    let clearanceAbove = anchor.rect.minY - anchor.visibleTopY
                    let yPos = clearanceAbove < 38
                        ? anchor.rect.maxY + 6
                        : anchor.rect.minY - max(34, pillH + 6)

                    HStack(spacing: 4) {
                        if coordinator.onAskSelection != nil {
                            Button {
                                coordinator.triggerAsk()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "text.bubble")
                                        .font(.ui(size: 10, weight: .semibold))
                                    Text(L("Ask in Thread", "在当前会话提问"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if coordinator.onAskSelection != nil && coordinator.onSideChatSelection != nil {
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
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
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
                    .offset(x: clampedX, y: max(2, yPos))
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
        }
        .zIndex(300)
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
    let onResolveRect: (CGRect, CGFloat) -> Void

    final class FlippedPassthroughView: NSView {
        weak var coordinator: AlmaMarkdownSelectionCoordinator?
        var onResolveRect: ((CGRect, CGFloat) -> Void)?
        private var pendingResolve = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleResolveIfReady()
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

        private func resolveNow() {
            guard let window,
                  bounds.width > 0,
                  let coordinator,
                  !coordinator.selectedText.isEmpty,
                  let source = coordinator.activeTextView,
                  source.window === window else {
                return
            }
            let converted = convert(coordinator.selectionLocalRect, from: source)
            let visibleTopY: CGFloat
            if let clipView = source.enclosingScrollView?.contentView {
                let clipInOverlay = convert(clipView.bounds, from: clipView)
                visibleTopY = max(0, clipInOverlay.minY)
            } else {
                visibleTopY = 0
            }
            onResolveRect?(converted, visibleTopY)
        }
    }

    func makeNSView(context: Context) -> FlippedPassthroughView {
        let view = FlippedPassthroughView()
        view.coordinator = coordinator
        view.onResolveRect = onResolveRect
        return view
    }

    func updateNSView(_ nsView: FlippedPassthroughView, context: Context) {
        _ = selectionVersion
        nsView.coordinator = coordinator
        nsView.onResolveRect = onResolveRect
        nsView.scheduleResolveIfReady()
    }
}
