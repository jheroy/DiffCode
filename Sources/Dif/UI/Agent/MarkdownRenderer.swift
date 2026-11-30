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

    private final class LinkRewriteCache: @unchecked Sendable {
        static let shared = LinkRewriteCache()
        private let lock = NSLock()
        private var inlineLinkCache: [String: String] = [:]
        private var inlineLinkOrder: [String] = []
        private var fileExistsCache: [String: (exists: Bool, at: CFAbsoluteTime)] = [:]

        func rewrite(in text: String, repoRootPath: String?) -> String {
            guard let repoRootPath, !repoRootPath.isEmpty else { return text }
            let cacheKey = "\(repoRootPath)\0\(text)"

            lock.lock()
            if let hit = inlineLinkCache[cacheKey] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            let now = CFAbsoluteTimeGetCurrent()
            let rewritten = MarkdownDocumentParser.rewriteRepoPathLinks(in: text, repoRootPath: repoRootPath) { path in
                lock.lock()
                if let cached = fileExistsCache[path], (now - cached.at) < 5.0 {
                    lock.unlock()
                    return cached.exists
                }
                lock.unlock()

                let exists = FileManager.default.fileExists(atPath: path)
                lock.lock()
                if fileExistsCache.count >= 2048 {
                    fileExistsCache.removeAll(keepingCapacity: true)
                }
                fileExistsCache[path] = (exists, now)
                lock.unlock()
                return exists
            }

            lock.lock()
            if inlineLinkCache[cacheKey] == nil {
                if inlineLinkOrder.count >= 1024 {
                    let oldest = inlineLinkOrder.removeFirst()
                    inlineLinkCache.removeValue(forKey: oldest)
                }
                inlineLinkCache[cacheKey] = rewritten
                inlineLinkOrder.append(cacheKey)
            }
            lock.unlock()
            return rewritten
        }
    }

    /// Cached thread-safe fast-path around `rewriteRepoPathLinks` eliminating repeated regex scans and `stat()` syscalls during thread switches and background prewarming.
    static func rewriteRepoPathLinksCached(in text: String, repoRootPath: String?) -> String {
        LinkRewriteCache.shared.rewrite(in: text, repoRootPath: repoRootPath)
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

    /// Converts unescaped `<br>` / `<br/>` / `<br />` HTML line breaks into `\n` outside inline code spans
    /// and Markdown link URLs so GFM table cells and prose wrap onto separate lines instead of showing `<br>`.
    static func normalizeInlineHTMLBreaks(in text: String) -> String {
        guard text.contains("<") else { return text }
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

            // Preserve inline code spans (`...` / ``...``) untouched.
            if ch == "`" {
                var tickEnd = index
                while tickEnd < text.endIndex, text[tickEnd] == "`" {
                    tickEnd = text.index(after: tickEnd)
                }
                let fence = String(text[index..<tickEnd])
                if let closeRange = text.range(of: fence, range: tickEnd..<text.endIndex) {
                    output.append(contentsOf: text[index..<closeRange.upperBound])
                    index = closeRange.upperBound
                } else {
                    output.append(contentsOf: fence)
                    index = tickEnd
                }
                continue
            }

            // Preserve Markdown link destinations `](...)` untouched.
            if ch == "]",
               case let afterBracket = text.index(after: index),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                var cursor = text.index(after: afterBracket)
                var depth = 1
                var escapedInURL = false
                while cursor < text.endIndex, depth > 0 {
                    let uCh = text[cursor]
                    if escapedInURL {
                        escapedInURL = false
                    } else if uCh == "\\" {
                        escapedInURL = true
                    } else if uCh == "(" {
                        depth += 1
                    } else if uCh == ")" {
                        depth -= 1
                    }
                    cursor = text.index(after: cursor)
                }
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
        pattern: #"(?<![\w:/(\[`])((?:\./|\../|/)?[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)*\.[A-Za-z0-9]{1,10})(?::(\d+)(?::(\d+))?|#[Ll]?(\d+)(?:-[Ll]?\d+)?(?::(\d+))?)?(?![\w/\-`]|\.\w)"#,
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
        return ExternalOpenParser.makeFileURL(
            path: resolvedPath,
            line: line,
            column: column
        )
    }

    private static func splitPathAndLineColumn(_ token: String) -> (path: String, line: Int?, column: Int?) {
        if let hashIdx = token.lastIndex(of: "#") {
            let base = String(token[..<hashIdx])
            var frag = String(token[token.index(after: hashIdx)...])
            if frag.hasPrefix("L") || frag.hasPrefix("l") {
                frag.removeFirst()
            }
            if let dash = frag.firstIndex(of: "-") {
                frag = String(frag[..<dash])
            }
            var col: Int? = nil
            if let colon = frag.lastIndex(of: ":") {
                let colStr = String(frag[frag.index(after: colon)...])
                if let colVal = Int(colStr), colVal >= 1 {
                    col = colVal
                    frag = String(frag[..<colon])
                }
            }
            if !base.isEmpty, let line = Int(frag), line >= 1 {
                return (base, line, col)
            }
        }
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

final class MarkdownBlockCache: @unchecked Sendable {
    static let shared = MarkdownBlockCache()

    private let lock = NSLock()
    private var entries: [String: [MarkdownBlock]] = [:]
    private var order: [String] = []
    private let maxEntries = 4096

    func blocks(for text: String) -> [MarkdownBlock] {
        guard !text.isEmpty else { return [] }
        lock.lock()
        if let hit = entries[text] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let parsed = MarkdownDocumentParser.parse(text)

        lock.lock()
        if entries[text] == nil {
            entries[text] = parsed
            order.append(text)
            if order.count > maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }
        lock.unlock()
        return parsed
    }

    /// Pre-parses a batch of markdown strings (safe to invoke from background threads before mounting a long thread).
    func prewarm(markdowns: [String]) {
        prewarm(markdowns: markdowns, repoRootPath: nil, mermaidAvailableWidth: nil)
    }

    /// Pre-parses blocks and warms inline link rewriting, syntax lexer spans, and Mermaid diagram layouts off the main thread.
    func prewarm(
        markdowns: [String],
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat? = nil
    ) {
        for text in markdowns where !text.isEmpty {
            let parsedBlocks = blocks(for: text)
            prewarmNestedBlocks(
                parsedBlocks,
                repoRootPath: repoRootPath,
                mermaidAvailableWidth: mermaidAvailableWidth
            )
        }
    }

    private func prewarmNestedBlocks(
        _ blocks: [MarkdownBlock],
        repoRootPath: String?,
        mermaidAvailableWidth: CGFloat?
    ) {
        for block in blocks {
            switch block {
            case .heading(_, let text), .paragraph(let text):
                prewarmInlineText(text, repoRootPath: repoRootPath)
            case .blockquote(let inner):
                prewarmNestedBlocks(inner, repoRootPath: repoRootPath, mermaidAvailableWidth: mermaidAvailableWidth)
            case .list(_, _, let items):
                for item in items {
                    prewarmInlineText(item.text, repoRootPath: repoRootPath)
                    if !item.children.isEmpty {
                        prewarmNestedBlocks(item.children, repoRootPath: repoRootPath, mermaidAvailableWidth: mermaidAvailableWidth)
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
            case .codeBlock(let lang, let code):
                let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if normalizedLang == "mermaid" {
                    MermaidDiagramParser.prewarm(source: code, availableWidth: mermaidAvailableWidth)
                } else {
                    MarkdownSyntaxSpanCache.shared.prewarm(code: code, rawLang: lang)
                }
            case .diffBlock, .thematicBreak:
                break
            }
        }
    }

    private func prewarmInlineText(_ text: String, repoRootPath: String?) {
        guard !text.isEmpty else { return }
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        _ = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
    }
}

final class MarkdownSyntaxSpanCache: @unchecked Sendable {
    static let shared = MarkdownSyntaxSpanCache()

    private struct Key: Hashable {
        let code: String
        let lang: String
    }

    private let lock = NSLock()
    private var entries: [Key: [[SyntaxSpan]]] = [:]
    private var order: [Key] = []
    private let maxEntries = 2048

    func spans(for code: String, rawLang: String?, lines: [String], spec: LanguageSpec) -> [[SyntaxSpan]] {
        let normalizedLang = rawLang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let key = Key(code: code, lang: normalizedLang)
        lock.lock()
        if let hit = entries[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let computed = Highlighter.highlight(lines, language: spec)

        lock.lock()
        if entries[key] == nil {
            if order.count >= maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            order.append(key)
            entries[key] = computed
        }
        lock.unlock()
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

    private var entries: [AlmaSelectableMarkdownText.Coordinator.RenderSignature: NSAttributedString] = [:]
    private var order: [AlmaSelectableMarkdownText.Coordinator.RenderSignature] = []
    private let maxEntries = 4096

    func get(_ key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) -> NSAttributedString? {
        entries[key]
    }

    func set(_ value: NSAttributedString, for key: AlmaSelectableMarkdownText.Coordinator.RenderSignature) {
        if entries[key] == nil {
            if order.count >= maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            order.append(key)
        }
        entries[key] = value
    }
}

// MARK: - SwiftUI Markdown Renderer

/// Native, zero-dependency Alma-style GFM renderer with DiffCode syntax highlighting and `diffcode://` link dispatch.
struct AlmaMarkdownView: View, Equatable {
    let markdown: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat = 12.5
    var isStreaming: Bool = false
    var useLazyLayout: Bool = false
    var onOpenURL: ((URL) -> OpenURLAction.Result)? = nil
    var onAskSelection: ((String) -> Void)? = nil
    var onCiteSelection: ((String, String?, String?) -> Void)? = nil
    var onSideChatSelection: ((String) -> Void)? = nil

    @State private var selectionCoordinator = AlmaMarkdownSelectionCoordinator()

    nonisolated static func == (lhs: AlmaMarkdownView, rhs: AlmaMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
            && lhs.isStreaming == rhs.isStreaming
            && lhs.useLazyLayout == rhs.useLazyLayout
    }

    private var selectionEnabled: Bool {
        onAskSelection != nil || onCiteSelection != nil || onSideChatSelection != nil
    }

    var body: some View {
        let _ = syncSelectionCallbacks()
        let (prefixBlocks, tailBlocks): ([MarkdownBlock], [MarkdownBlock]) = {
            if isStreaming {
                let split = MarkdownDocumentParser.splitStreamingDocument(markdown)
                let prefix = split.completedPrefix.isEmpty
                    ? []
                    : MarkdownBlockCache.shared.blocks(for: split.completedPrefix)
                let tail = split.activeTail.isEmpty
                    ? []
                    : MarkdownDocumentParser.parse(split.activeTail)
                return (prefix, tail)
            }
            let prefix = markdown.isEmpty ? [] : MarkdownBlockCache.shared.blocks(for: markdown)
            return (prefix, [])
        }()

        Group {
            if useLazyLayout && !isStreaming && tailBlocks.isEmpty {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(prefixBlocks.enumerated()), id: \.offset) { _, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: fontSize)
                            .equatable()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(prefixBlocks.enumerated()), id: \.offset) { _, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: fontSize)
                            .equatable()
                    }
                    ForEach(Array(tailBlocks.enumerated()), id: \.offset) { index, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: fontSize)
                            .equatable()
                            .id("tail-\(prefixBlocks.count + index)")
                            .modifier(AlmaStreamingTailRevealModifier(isStreaming: isStreaming))
                    }
                }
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
        selectionCoordinator.onCiteSelection = onCiteSelection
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

private struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let repoRootPath: String?
    let fontSize: CGFloat

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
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
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - 33) })
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .almaGlassPanel(.blockquote, cornerRadius: 9)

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

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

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
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - UI.s(15) - 7) })
            }
            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(block: child, repoRootPath: repoRootPath, fontSize: fontSize)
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

struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @State private var copiedMode: String? = nil
    @State private var tableViewportWidth: CGFloat = 0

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

            if isSnapshotRender {
                let snapshotTableWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                    ?? MarkdownTableColumnLayout.preferredSnapshotWidth(
                        headers: headers,
                        rows: rows,
                        fontSize: fontSize
                    )
                let snapshotColumnWidths = MarkdownTableColumnLayout.resolveSnapshotColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: snapshotTableWidth,
                    fontSize: fontSize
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
                let resolvedColumnWidths = MarkdownTableColumnLayout.resolveColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: effectiveTableWidth,
                    fontSize: fontSize
                )
                Group {
                    if let resolvedColumnWidths {
                        MarkdownTableGridContent(
                            headers: headers,
                            alignments: alignments,
                            rows: rows,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize,
                            columnWidths: resolvedColumnWidths
                        )
                        .frame(width: effectiveTableWidth, alignment: .leading)
                    } else {
                        ScrollView(.horizontal, showsIndicators: true) {
                            MarkdownTableGridContent(
                                headers: headers,
                                alignments: alignments,
                                rows: rows,
                                repoRootPath: repoRootPath,
                                fontSize: fontSize
                            )
                            .frame(minWidth: max(0, effectiveTableWidth), alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: envMaxWidth ?? .infinity, alignment: .leading)
            }
        }
        .almaGlassPanel(.table, cornerRadius: 10)
    }

    private func flashCopied(_ mode: String) {
        copiedMode = mode
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedMode == mode { copiedMode = nil }
        }
    }

    /// Reconstructs clean GFM pipe-table Markdown from parsed cells and alignments.
    static func markdownSource(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) -> String {
        func escapedRow(_ cells: [String]) -> String {
            "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |"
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

/// Deterministic column width allocator so standard Markdown tables wrap long description columns instead of clipping horizontally.
@MainActor
enum MarkdownTableColumnLayout {
    static func resolveColumnWidths(
        headers: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat
    ) -> [CGFloat]? {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0, availableWidth > 1 else { return nil }

        let minColumnFloor: CGFloat = colCount <= 4 ? 64 : 76
        if CGFloat(colCount) * minColumnFloor > availableWidth {
            return nil
        }

        var desiredWidths = Array(repeating: minColumnFloor, count: colCount)
        let scaledFont = fontSize * 0.92 * UI.scale
        for col in 0..<colCount {
            var maxWidth = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledFont) : 0
            for row in rows where col < row.count {
                maxWidth = max(maxWidth, estimatedCellWidth(row[col], fontSize: scaledFont))
            }
            desiredWidths[col] = max(minColumnFloor, maxWidth + 24)
        }

        let totalDesired = desiredWidths.reduce(0, +)
        if totalDesired <= availableWidth {
            let extra = availableWidth - totalDesired
            var allocated = desiredWidths
            let totalWeight = max(1, totalDesired)
            var used: CGFloat = 0
            for col in 0..<colCount {
                if col == colCount - 1 {
                    allocated[col] = max(minColumnFloor, availableWidth - used)
                } else {
                    let add = floor(extra * (desiredWidths[col] / totalWeight))
                    allocated[col] += add
                    used += allocated[col]
                }
            }
            return allocated
        }

        // Preserve concise short columns (e.g. Status / Category) on single lines, dedicating remaining width to verbose columns.
        let compactThreshold = min(180, availableWidth * 0.28)
        var fixedShortIndices = Set<Int>()
        for col in 0..<colCount where desiredWidths[col] <= compactThreshold {
            fixedShortIndices.insert(col)
        }
        // Only lock short columns if the remaining wide columns still retain comfortable wrapping room.
        let lockedSum = fixedShortIndices.reduce(CGFloat(0)) { $0 + desiredWidths[$1] }
        let flexCount = colCount - fixedShortIndices.count
        if flexCount == 0 || (availableWidth - lockedSum) < CGFloat(flexCount) * minColumnFloor {
            fixedShortIndices.removeAll()
        }

        var result = desiredWidths
        var usedWidth: CGFloat = 0
        var flexIndices: [Int] = []
        for col in 0..<colCount {
            if fixedShortIndices.contains(col) {
                usedWidth += desiredWidths[col]
            } else {
                flexIndices.append(col)
            }
        }

        if flexIndices.isEmpty {
            let scale = availableWidth / max(1, totalDesired)
            var acc: CGFloat = 0
            for col in 0..<colCount {
                if col == colCount - 1 {
                    result[col] = max(minColumnFloor, availableWidth - acc)
                } else {
                    result[col] = max(minColumnFloor, floor(desiredWidths[col] * scale))
                    acc += result[col]
                }
            }
            return result
        }

        let remainingForFlex = max(CGFloat(flexIndices.count) * minColumnFloor, availableWidth - usedWidth)
        let flexDesiredSum = max(1, flexIndices.reduce(CGFloat(0)) { $0 + desiredWidths[$1] })
        var flexUsed: CGFloat = 0
        for (i, col) in flexIndices.enumerated() {
            if i == flexIndices.count - 1 {
                result[col] = max(minColumnFloor, remainingForFlex - flexUsed)
            } else {
                let share = floor(remainingForFlex * (desiredWidths[col] / flexDesiredSum))
                result[col] = max(minColumnFloor, share)
                flexUsed += result[col]
            }
        }
        return result
    }

    static func preferredSnapshotWidth(
        headers: [String],
        rows: [[String]],
        fontSize: CGFloat,
        minWidth: CGFloat = 560,
        maxWidth: CGFloat = 860
    ) -> CGFloat {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return minWidth }
        let scaledFont = fontSize * 0.92 * UI.scale
        var totalDesired: CGFloat = 0
        for col in 0..<colCount {
            var maxCell = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledFont) : 0
            for row in rows where col < row.count {
                maxCell = max(maxCell, estimatedCellWidth(row[col], fontSize: scaledFont))
            }
            totalDesired += max(72, maxCell + 26)
        }
        return min(maxWidth, max(minWidth, ceil(totalDesired)))
    }

    static func resolveSnapshotColumnWidths(
        headers: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        fontSize: CGFloat
    ) -> [CGFloat] {
        if let resolved = resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: availableWidth,
            fontSize: fontSize
        ) {
            return resolved
        }
        let colCount = max(1, max(headers.count, rows.map(\.count).max() ?? 0))
        let scaledFont = fontSize * 0.92 * UI.scale
        let minFloor = max(36, floor(availableWidth / CGFloat(colCount) * 0.65))
        var weights: [CGFloat] = []
        weights.reserveCapacity(colCount)
        for col in 0..<colCount {
            var maxCell = col < headers.count ? estimatedCellWidth(headers[col], fontSize: scaledFont) : 0
            for row in rows where col < row.count {
                maxCell = max(maxCell, estimatedCellWidth(row[col], fontSize: scaledFont))
            }
            weights.append(max(minFloor, maxCell + 24))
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

    private static func estimatedCellWidth(_ rawMarkdown: String, fontSize: CGFloat) -> CGFloat {
        // Strip markdown link destinations `[label](url)` and inline backticks so long file URLs don't skew width estimates.
        var visible = rawMarkdown
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
        visible = visible.components(separatedBy: .newlines).max(by: { $0.count < $1.count }) ?? visible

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
                        textAlignment: swiftTextAlignment(for: col)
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
                            textAlignment: swiftTextAlignment(for: col)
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
private final class MarkdownCodeHighlightCache {
    static let shared = MarkdownCodeHighlightCache()

    struct Key: Hashable {
        let code: String
        let lang: String
        let isDark: Bool
    }

    private var entries: [Key: AttributedString] = [:]
    private var order: [Key] = []
    private let maxEntries = 2048

    func get(_ key: Key) -> AttributedString? {
        entries[key]
    }

    func set(_ value: AttributedString, for key: Key) {
        if entries[key] == nil {
            if order.count >= maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            order.append(key)
        }
        entries[key] = value
    }
}

private struct MarkdownCodeBlockView: View {
    let lang: String?
    let code: String
    let fontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @State private var copied = false
    @State private var copiedKind: String? = nil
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
        let measuredWidth: CGFloat? = mermaidViewportWidth > 1 ? mermaidViewportWidth : nil
        let effectiveAvailableWidth: CGFloat? = switch (measuredWidth, envMaxWidth) {
        case let (m?, e?) where e > 1: min(m, e)
        case let (m?, _): m
        case let (nil, e?) where e > 1: e
        default: nil
        }

        let mermaidStatus: MermaidParseStatus? = isMermaid ? MermaidDiagramParser.inspect(code) : nil
        let rawMermaid: MermaidDiagram? = if case let .parsed(diagram) = mermaidStatus { diagram } else { nil }
        let effectiveMermaid: MermaidDiagram? = rawMermaid.map {
            MermaidDiagramView.responsiveDiagram(
                for: $0,
                availableWidth: isSnapshotRender ? nil : effectiveAvailableWidth
            )
        }
        let parsedMermaid = effectiveMermaid
        let desiredMermaidCardWidth: CGFloat? = if let effectiveMermaid, !showMermaidSource {
            max(320, ceil(MermaidDiagramView.preferredContentSize(for: effectiveMermaid, zoomScale: 1.0).width) + 24)
        } else {
            nil
        }
        let boundedMermaidCardWidth: CGFloat? = if let desiredMermaidCardWidth {
            if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                min(desiredMermaidCardWidth, effectiveAvailableWidth)
            } else {
                desiredMermaidCardWidth
            }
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
                            .almaGlassChip()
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
                                .almaGlassChip()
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

            if let parsedMermaid, !showMermaidSource {
                if isSnapshotRender {
                    let size = MermaidDiagramView.preferredContentSize(for: parsedMermaid, zoomScale: 1.0)
                    MermaidDiagramView(diagram: parsedMermaid)
                        .frame(width: max(260, ceil(size.width)), height: max(80, ceil(size.height)))
                        .padding(10)
                        .background(roleAppearance.innerBodyTint)
                } else {
                    let outerWidth = effectiveAvailableWidth ?? mermaidViewportWidth
                    let innerViewport = max(0, outerWidth - 20)
                    let innerDesired = boundedMermaidCardWidth.map { max(0, $0 - 20) } ?? innerViewport
                    ScrollView(.horizontal, showsIndicators: true) {
                        MermaidDiagramView(diagram: parsedMermaid)
                            .frame(minWidth: min(innerViewport, innerDesired), alignment: .center)
                            .padding(10)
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
                    Text(highlightedAttributedCode)
                        .font(.code(fontSize * 0.92))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(highlightedAttributedCode)
                            .font(.code(fontSize * 0.92))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: effectiveAvailableWidth ?? .infinity)
                }
            }
        }
        .almaGlassPanel(panelRole, cornerRadius: 10)

        Group {
            if (envMaxWidth ?? 0) <= 1 {
                Color.clear
                    .frame(height: 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                        if abs(mermaidViewportWidth - newWidth) > 0.5 {
                            mermaidViewportWidth = newWidth
                        }
                    }
            }

            if let boundedMermaidCardWidth {
                if let effectiveAvailableWidth, effectiveAvailableWidth > 1 {
                    card
                        .frame(maxWidth: boundedMermaidCardWidth)
                        .frame(maxWidth: effectiveAvailableWidth, alignment: .center)
                } else {
                    card
                        .frame(maxWidth: boundedMermaidCardWidth)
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
        .sheet(isPresented: $showMermaidFullscreen) {
            if let rawMermaid {
                MermaidFullscreenPreviewSheet(
                    diagram: rawMermaid,
                    sourceCode: code,
                    onCopy: { copyToPasteboard(code) },
                    onOpenInBrowser: { openInBrowser() }
                )
            }
        }
    }

    private var highlightedAttributedCode: AttributedString {
        let isDark = colorScheme == .dark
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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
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
                if !isSnapshotRender {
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
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.code(fontSize * 0.91))
                            .foregroundStyle(foreground(for: line.kind))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                    }
                }
                .padding(.vertical, 4)
            } else {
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
        }
        .almaGlassPanel(.diffBlock, cornerRadius: 10)
        .frame(maxWidth: envMaxWidth ?? .infinity, alignment: .leading)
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
    var textAlignment: TextAlignment = .leading

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator

    var body: some View {
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        let linked = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
        let horizontalAlignment: Alignment = switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        if let selectionCoordinator {
            let maxWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
            let baseline = MarkdownAttributedMeasurer.firstBaseline(
                linkedMarkdown: linked,
                rawFallbackText: text,
                fontSize: fontSize,
                weight: weight,
                color: color,
                colorScheme: colorScheme,
                maxWidth: maxWidth
            )
            AlmaSelectableMarkdownText(
                linkedMarkdown: linked,
                rawFallbackText: text,
                fontSize: fontSize,
                weight: weight,
                color: color,
                selectionCoordinator: selectionCoordinator,
                onOpenURL: { url in openURL(url) }
            )
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
        } else if var attr = try? AttributedString(
            markdown: linked,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            let _ = styleInlineRuns(&attr)
            Text(attr)
                .font(.ui(size: fontSize, weight: weight))
                .foregroundStyle(color)
                .tint(Color.difAccent)
                .multilineTextAlignment(textAlignment)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: horizontalAlignment)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(text)
                .font(.ui(size: fontSize, weight: weight))
                .foregroundStyle(color)
                .multilineTextAlignment(textAlignment)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: horizontalAlignment)
                .fixedSize(horizontal: false, vertical: true)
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
    var selectedPrefix: String? = nil
    var selectedSuffix: String? = nil
    weak var activeTextView: NSTextView?

    @ObservationIgnored weak var pillHostView: NSView?
    @ObservationIgnored nonisolated(unsafe) private var eventMonitor: Any?
    @ObservationIgnored private var selectionActivationID: Int = 0
    @ObservationIgnored private var isScrollRefreshScheduled = false

    @ObservationIgnored var onAskSelection: ((String) -> Void)?
    @ObservationIgnored var onCiteSelection: ((String, String?, String?) -> Void)?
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
        let nsFull = textView.string as NSString
        let sel = textView.selectedRange()
        if sel.location != NSNotFound, sel.location <= nsFull.length {
            let prefixStart = max(0, sel.location - 32)
            let prefixLen = max(0, sel.location - prefixStart)
            let rawPrefix = nsFull.substring(with: NSRange(location: prefixStart, length: prefixLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            selectedPrefix = rawPrefix.isEmpty ? nil : rawPrefix

            let selEnd = min(nsFull.length, sel.location + sel.length)
            let suffixLen = min(32, max(0, nsFull.length - selEnd))
            let rawSuffix = nsFull.substring(with: NSRange(location: selEnd, length: suffixLen))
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
        selectedPrefix = nil
        selectedSuffix = nil
        selectionLocalRect = .zero
        selectionActivationID &+= 1
        selectionVersion &+= 1
        AlmaActiveSelectionRegistry.shared.deactivateIfActive(self)
    }

    func triggerAsk() {
        let snippet = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return }
        let prefix = selectedPrefix
        let suffix = selectedSuffix
        clearSelection()
        if let onCiteSelection {
            onCiteSelection(snippet, prefix, suffix)
        } else {
            onAskSelection?(snippet)
        }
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

private struct AlmaMarkdownMaxWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    fileprivate var almaMarkdownSelectionCoordinator: AlmaMarkdownSelectionCoordinator? {
        get { self[AlmaMarkdownSelectionKey.self] }
        set { self[AlmaMarkdownSelectionKey.self] = newValue }
    }

    var almaMarkdownMaxWidth: CGFloat? {
        get { self[AlmaMarkdownMaxWidthKey.self] }
        set { self[AlmaMarkdownMaxWidthKey.self] = newValue }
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
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

    final class SelectableTextView: NSTextView {
        weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator?
        var onOpenURL: ((URL) -> Void)?
        var isDraggingSelection = false
        var isUpdatingFromSwiftUI = false
        var lastAppliedSignature: Coordinator.RenderSignature?
        var lastAppliedEnvMaxWidth: CGFloat?
        private var isPublishScheduled = false

        override func setFrameSize(_ newSize: NSSize) {
            let widthChanged = abs(bounds.width - newSize.width) > 0.5
            super.setFrameSize(newSize)
            if widthChanged, newSize.width > 1, let textContainer, let layoutManager {
                textContainer.containerSize = NSSize(
                    width: max(1, newSize.width - textContainerInset.width * 2),
                    height: .greatestFiniteMagnitude
                )
                layoutManager.ensureLayout(for: textContainer)
                needsDisplay = true
            }
        }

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
            let nsFull = string as NSString
            let selected = nsFull.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return }
            let pStart = max(0, range.location - 32)
            let rawPrefix = nsFull.substring(with: NSRange(location: pStart, length: range.location - pStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sStart = min(nsFull.length, range.location + range.length)
            let sLen = min(32, max(0, nsFull.length - sStart))
            let rawSuffix = nsFull.substring(with: NSRange(location: sStart, length: sLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let coordinator = selectionCoordinator
            coordinator?.clearSelection()
            if let onCite = coordinator?.onCiteSelection {
                onCite(selected, rawPrefix.isEmpty ? nil : rawPrefix, rawSuffix.isEmpty ? nil : rawSuffix)
            } else {
                coordinator?.onAskSelection?(selected)
            }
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

        struct RenderSignature: Hashable {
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
            if let globalHit = MarkdownAttributedRenderCache.shared.get(signature) {
                cachedSignature = signature
                cachedAttributed = globalHit
                return globalHit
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
            MarkdownAttributedRenderCache.shared.set(built, for: signature)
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

        static func buildAttributedString(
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

        static func nsFontWeight(_ weight: Font.Weight) -> NSFont.Weight {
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
        let signatureChanged = nsView.lastAppliedSignature != sig
        if signatureChanged {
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
                    textContainer.containerSize = NSSize(
                        width: max(1, targetWidth - nsView.textContainerInset.width * 2),
                        height: .greatestFiniteMagnitude
                    )
                    layoutManager.ensureLayout(for: textContainer)
                }
            }
            nsView.invalidateIntrinsicContentSize()
            nsView.needsLayout = true
            nsView.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableTextView, context: Context) -> CGSize? {
        let sig = context.coordinator.makeSignature(for: self, colorScheme: colorScheme)
        let attr = context.coordinator.attributedString(for: self, signature: sig)
        if let w = proposal.width {
            if !w.isFinite {
                return MarkdownAttributedMeasurer.measure(
                    attr,
                    signature: sig,
                    maxWidth: envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                )
            }
            if w <= 0 {
                // Minimum-width probe (e.g. inside HStack/Grid) must not fall back to unbounded single-line width.
                let measured = MarkdownAttributedMeasurer.measure(attr, signature: sig, maxWidth: 1)
                return CGSize(width: 1, height: measured.height)
            }
            let capped = envMaxWidth.flatMap { $0 > 1 ? min(w, $0) : nil } ?? w
            return MarkdownAttributedMeasurer.measure(attr, signature: sig, maxWidth: capped)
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

    struct Measurement: Equatable {
        let size: CGSize
        let firstBaseline: CGFloat
    }

    private static var cache: [CacheKey: Measurement] = [:]
    private static var cacheOrder: [CacheKey] = []
    private static let maxCacheEntries = 8192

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

    private static func quantize(_ value: CGFloat?) -> Int {
        guard let value, value.isFinite else { return -1 }
        return Int((value * 2).rounded())
    }

    static func firstBaseline(
        linkedMarkdown: String,
        rawFallbackText: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color,
        colorScheme: ColorScheme,
        maxWidth: CGFloat?
    ) -> CGFloat {
        let sig = RenderSignature(
            linkedMarkdown: linkedMarkdown,
            rawFallbackText: rawFallbackText,
            fontSize: fontSize,
            weightRaw: "\(weight)",
            color: color,
            colorScheme: colorScheme,
            uiScale: UI.scale,
            codeFontFamily: Settings.shared.codeFontFamily
        )
        let attr: NSAttributedString
        if let hit = MarkdownAttributedRenderCache.shared.get(sig) {
            attr = hit
        } else {
            let built = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
                linkedMarkdown: linkedMarkdown,
                rawFallbackText: rawFallbackText,
                fontSize: fontSize,
                weight: weight,
                color: color
            )
            MarkdownAttributedRenderCache.shared.set(built, for: sig)
            attr = built
        }
        let m = measureDetail(
            attr,
            signature: sig,
            maxWidth: maxWidth,
            fallbackFontSize: fontSize,
            fallbackWeight: weight
        )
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
        fallbackWeight: Font.Weight = .regular
    ) -> Measurement {
        let cacheKey = signature.map {
            CacheKey(
                signature: $0,
                maxWidthHalfPt: quantize(maxWidth),
                maxMeasuredHalfPt: quantize(maxMeasuredWidth)
            )
        }
        if let cacheKey, let cached = cache[cacheKey] {
            return cached
        }

        let containerWidth = maxWidth ?? maxMeasuredWidth.flatMap { $0 > 1 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
        textStorage.setAttributedString(attr)
        textContainer.containerSize = NSSize(
            width: containerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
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
                baseline = NSFont.systemFont(
                    ofSize: fallbackFontSize * UI.scale,
                    weight: AlmaSelectableMarkdownText.Coordinator.nsFontWeight(fallbackWeight)
                ).ascender
            }
        } else {
            baseline = NSFont.systemFont(
                ofSize: fallbackFontSize * UI.scale,
                weight: AlmaSelectableMarkdownText.Coordinator.nsFontWeight(fallbackWeight)
            ).ascender
        }

        let measurement = Measurement(size: size, firstBaseline: baseline)
        if let cacheKey {
            if cache[cacheKey] == nil {
                if cacheOrder.count >= maxCacheEntries {
                    let oldest = cacheOrder.removeFirst()
                    cache.removeValue(forKey: oldest)
                }
                cacheOrder.append(cacheKey)
            }
            cache[cacheKey] = measurement
        }
        return measurement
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
                            .difHelp(L("Cite selection as a reference chip in the current composer", "将选中内容以引用卡片插入当前输入框提问"))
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

/// Subtle upward float + opacity reveal matching Alma's `streamingTextReveal` keyframes for newly arriving tail blocks.
private struct AlmaStreamingTailRevealModifier: ViewModifier {
    let isStreaming: Bool
    @State private var revealed: Bool

    init(isStreaming: Bool) {
        self.isStreaming = isStreaming
        _revealed = State(initialValue: !isStreaming)
    }

    func body(content: Content) -> some View {
        let isVisible = revealed || !isStreaming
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
                    revealed = true
                }
            }
    }
}
