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

    @MainActor
    static func current(fontSizeOverride: CGFloat? = nil, settings: Settings = .shared) -> MarkdownTypographyStyle {
        let bodyFamily = settings.markdownFontFamily ?? settings.uiFontFamily
        let headingFamily = settings.markdownHeadingFontFamily ?? bodyFamily
        var overrides: [MarkdownFontSlot: String] = [:]
        var styles: [MarkdownFontSlot: MarkdownSlotStyle] = [:]
        for slot in MarkdownFontSlot.allCases {
            let slotStyle = settings.markdownSlotStyle(for: slot)
            if !slotStyle.isEmpty {
                styles[slot] = slotStyle
            }
            if let family = slotStyle.fontFamily, slot != .body && slot != .headingDefault {
                overrides[slot] = family
            }
        }
        let bodySlot = settings.markdownSlotStyle(for: .body)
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
            fauxBoldStrength: CGFloat(settings.markdownFauxBoldStrength)
        )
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
            } else {
                family = resolvedFamily(for: contextRole)
            }
            design = .default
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

    func swiftUICodeFont(pointSize: CGFloat, weight: CodeFontWeight = .regular) -> Font {
        let codeSlot = resolvedSlotStyle(for: .code)
        let size = scaledPointSize(codeSlot.fontSize.map { CGFloat($0) } ?? pointSize)
        let family = resolvedFamily(for: .code)
        let baseW = codeSlot.fontWeight ?? weight
        let effectiveW = codeSlot.emphasis.isBold ? boostedBoldWeight(from: baseW) : baseW
        return Font(CodeFont.resolveFont(
            family: family,
            size: size,
            weight: effectiveW,
            italic: codeSlot.emphasis.isItalic,
            ligatures: false
        ))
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

    static func parse(_ linkedMarkdown: String) -> [MarkdownInlineStyledRun] {
        guard !linkedMarkdown.isEmpty else { return [] }

        let (prepared, deltasByID, sentinel) = preparePairedHTMLTags(in: linkedMarkdown)

        if let attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return expandRuns(from: attr, deltasByID: deltasByID, sentinel: sentinel)
        }

        // Fallback if Foundation Markdown parsing rejects an unusual sequence.
        return [MarkdownInlineStyledRun(text: linkedMarkdown, style: MarkdownInlineSpanStyle())]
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

            // Skip inline code spans (`...`).
            if ch == "`" {
                var tickEnd = cursor
                while tickEnd < text.endIndex, text[tickEnd] == "`" {
                    tickEnd = text.index(after: tickEnd)
                }
                let fence = String(text[cursor..<tickEnd])
                if let closeRange = text.range(of: fence, range: tickEnd..<text.endIndex) {
                    cursor = closeRange.upperBound
                } else {
                    cursor = tickEnd
                }
                continue
            }

            // Skip Markdown link destination `](...)`.
            if ch == "]",
               case let afterBracket = text.index(after: cursor),
               afterBracket < text.endIndex,
               text[afterBracket] == "(" {
                var urlCursor = text.index(after: afterBracket)
                var depth = 1
                var escapedInURL = false
                while urlCursor < text.endIndex, depth > 0 {
                    let uCh = text[urlCursor]
                    if escapedInURL {
                        escapedInURL = false
                    } else if uCh == "\\" {
                        escapedInURL = true
                    } else if uCh == "(" {
                        depth += 1
                    } else if uCh == ")" {
                        depth -= 1
                    }
                    urlCursor = text.index(after: urlCursor)
                }
                cursor = urlCursor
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

    private static func extractAttribute(_ attrName: String, from rawAttrs: String) -> String? {
        guard !rawAttrs.isEmpty else { return nil }
        let lower = rawAttrs.lowercased()
        let target = attrName.lowercased()
        var searchStart = lower.startIndex

        while let eqRange = lower.range(of: target, range: searchStart..<lower.endIndex) {
            let beforeOK = eqRange.lowerBound == lower.startIndex || lower[lower.index(before: eqRange.lowerBound)].isWhitespace
            var after = eqRange.upperBound
            while after < lower.endIndex, lower[after].isWhitespace {
                after = lower.index(after: after)
            }
            guard beforeOK, after < lower.endIndex, lower[after] == "=" else {
                searchStart = eqRange.upperBound
                continue
            }
            var valStart = rawAttrs.index(after: after)
            while valStart < rawAttrs.endIndex, rawAttrs[valStart].isWhitespace {
                valStart = rawAttrs.index(after: valStart)
            }
            guard valStart < rawAttrs.endIndex else { return nil }
            let firstChar = rawAttrs[valStart]
            if firstChar == "\"" || firstChar == "'" {
                let contentStart = rawAttrs.index(after: valStart)
                if let endQuote = rawAttrs[contentStart...].firstIndex(of: firstChar) {
                    return String(rawAttrs[contentStart..<endQuote])
                }
                return nil
            } else {
                var valEnd = valStart
                while valEnd < rawAttrs.endIndex, !rawAttrs[valEnd].isWhitespace {
                    valEnd = rawAttrs.index(after: valEnd)
                }
                return String(rawAttrs[valStart..<valEnd])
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

// MARK: - SwiftUI Markdown Renderer

/// Native, zero-dependency Alma-style GFM renderer with DiffCode syntax highlighting and `diffcode://` link dispatch.
struct AlmaMarkdownView: View, Equatable {
    let markdown: String
    var repoRootPath: String? = nil
    var fontSize: CGFloat? = nil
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
        let typography = MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let resolvedFontSize = typography.baseFontSize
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
                LazyVStack(alignment: .leading, spacing: typography.blockSpacing) {
                    ForEach(Array(prefixBlocks.enumerated()), id: \.offset) { _, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: resolvedFontSize, typography: typography)
                            .equatable()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: typography.blockSpacing) {
                    ForEach(Array(prefixBlocks.enumerated()), id: \.offset) { _, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: resolvedFontSize, typography: typography)
                            .equatable()
                    }
                    ForEach(Array(tailBlocks.enumerated()), id: \.offset) { index, block in
                        MarkdownBlockView(block: block, repoRootPath: repoRootPath, fontSize: resolvedFontSize, typography: typography)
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
        .environment(\.almaMarkdownTypography, typography)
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
    let typography: MarkdownTypographyStyle
    var inBlockquote: Bool = false
    var listDepth: Int = 1

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fontSize == rhs.fontSize
            && lhs.typography == rhs.typography
            && lhs.inBlockquote == rhs.inBlockquote
            && lhs.listDepth == rhs.listDepth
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
                typography: typography
            )

        case .blockquote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.difAccent.opacity(0.65))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: max(5, typography.blockSpacing * 0.72)) {
                    ForEach(Array(inner.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(
                            block: child,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize * 0.96,
                            typography: typography,
                            inBlockquote: true,
                            listDepth: listDepth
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
                    MarkdownListItemView(
                        item: item,
                        ordered: ordered,
                        ordinal: startIndex + offset,
                        listDepth: listDepth,
                        inBlockquote: inBlockquote,
                        repoRootPath: repoRootPath,
                        fontSize: fontSize,
                        typography: typography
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
                color: level >= 5 ? .difText2 : .difText,
                isHeading: true,
                role: .heading(level: level),
                typography: typography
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
                    typography: typography
                )
                .environment(\.almaMarkdownMaxWidth, envMaxWidth.map { max(100, $0 - UI.s(15) - 7) })
            }
            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: typography.listItemSpacing) {
                    ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(
                            block: child,
                            repoRootPath: repoRootPath,
                            fontSize: fontSize,
                            typography: typography,
                            inBlockquote: inBlockquote,
                            listDepth: listDepth + 1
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

struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let repoRootPath: String?
    let fontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownTypography) private var envTypography
    @State private var copiedMode: String? = nil
    @State private var tableViewportWidth: CGFloat = 0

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

            if isSnapshotRender {
                let scaleFactor = activeTypography.uiScaleFactor
                let snapshotTableWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
                    ?? MarkdownTableColumnLayout.preferredSnapshotWidth(
                        headers: headers,
                        rows: rows,
                        fontSize: fontSize,
                        uiScaleFactor: scaleFactor
                    )
                let snapshotColumnWidths = MarkdownTableColumnLayout.resolveSnapshotColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: snapshotTableWidth,
                    fontSize: fontSize,
                    uiScaleFactor: scaleFactor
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
                let resolvedColumnWidths = MarkdownTableColumnLayout.resolveColumnWidths(
                    headers: headers,
                    rows: rows,
                    availableWidth: effectiveTableWidth,
                    fontSize: fontSize,
                    uiScaleFactor: scaleFactor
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
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil
    ) -> [CGFloat]? {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0, availableWidth > 1 else { return nil }

        let minColumnFloor: CGFloat = colCount <= 4 ? 64 : 76
        if CGFloat(colCount) * minColumnFloor > availableWidth {
            return nil
        }

        var desiredWidths = Array(repeating: minColumnFloor, count: colCount)
        let scaledFont = fontSize * 0.92 * (uiScaleFactor ?? 1.0)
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
        uiScaleFactor: CGFloat? = nil,
        minWidth: CGFloat = 560,
        maxWidth: CGFloat = 860
    ) -> CGFloat {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return minWidth }
        let scaledFont = fontSize * 0.92 * (uiScaleFactor ?? 1.0)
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
        fontSize: CGFloat,
        uiScaleFactor: CGFloat? = nil
    ) -> [CGFloat] {
        if let resolved = resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: availableWidth,
            fontSize: fontSize,
            uiScaleFactor: uiScaleFactor
        ) {
            return resolved
        }
        let colCount = max(1, max(headers.count, rows.map(\.count).max() ?? 0))
        let scaledFont = fontSize * 0.92 * (uiScaleFactor ?? 1.0)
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
    @Environment(\.almaMarkdownTypography) private var envTypography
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

        let activeTypography = envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let mermaidStyle = activeTypography.mermaidTextStyle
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
            max(320, ceil(MermaidDiagramView.preferredContentSize(for: effectiveMermaid, zoomScale: 1.0, textStyle: mermaidStyle).width) + 24)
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
                    let size = MermaidDiagramView.preferredContentSize(for: parsedMermaid, zoomScale: 1.0, textStyle: mermaidStyle)
                    MermaidDiagramView(diagram: parsedMermaid, textStyle: mermaidStyle)
                        .frame(width: max(260, ceil(size.width)), height: max(80, ceil(size.height)))
                        .padding(10)
                        .background(roleAppearance.innerBodyTint)
                } else {
                    let outerWidth = effectiveAvailableWidth ?? mermaidViewportWidth
                    let innerViewport = max(0, outerWidth - 20)
                    let innerDesired = boundedMermaidCardWidth.map { max(0, $0 - 20) } ?? innerViewport
                    ScrollView(.horizontal, showsIndicators: true) {
                        MermaidDiagramView(diagram: parsedMermaid, textStyle: mermaidStyle)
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

                let codeFont = activeTypography.swiftUICodeFont(pointSize: fontSize * 0.92)
                let fauxBoldShadow = activeTypography.codeBlockNeedsFauxBold ? Color.difText.opacity(0.65) : .clear
                let fauxBoldOffset = activeTypography.codeBlockNeedsFauxBold ? activeTypography.fauxBoldShadowOffset : 0
                if isSnapshotRender {
                    Text(highlightedAttributedCode)
                        .font(codeFont)
                        .shadow(color: fauxBoldShadow, radius: 0, x: fauxBoldOffset, y: 0)
                        .lineSpacing(activeTypography.codeLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(highlightedAttributedCode)
                            .font(codeFont)
                            .shadow(color: fauxBoldShadow, radius: 0, x: fauxBoldOffset, y: 0)
                            .lineSpacing(activeTypography.codeLineSpacing)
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
                    textStyle: mermaidStyle,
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
    @Environment(\.almaMarkdownTypography) private var envTypography
    @State private var copied = false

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
                ScrollView(.horizontal, showsIndicators: true) {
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
                                .padding(.horizontal, 10)
                                .padding(.vertical, diffLineVerticalPadding)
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

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @Environment(\.almaMarkdownTypography) private var envTypography

    var body: some View {
        let resolvedTypography = typography ?? envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)
        let resolvedRole = role ?? (isHeading ? .heading(level: 1) : .body)
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: text)
        let linked = MarkdownDocumentParser.rewriteRepoPathLinksCached(in: normalized, repoRootPath: repoRootPath)
        let horizontalAlignment: Alignment = switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        if !isSnapshotRender {
            let maxWidth = envMaxWidth.flatMap { $0 > 1 ? $0 : nil }
            let baseline = MarkdownAttributedMeasurer.firstBaseline(
                linkedMarkdown: linked,
                rawFallbackText: text,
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
            AlmaSelectableMarkdownText(
                linkedMarkdown: linked,
                rawFallbackText: text,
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
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
        } else {
            let attr = buildSwiftUIAttributedString(from: linked, role: resolvedRole, typography: resolvedTypography)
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
/// Custom `NSLayoutManager` that trims inline `.backgroundColor` rects symmetrically top & bottom so chip backgrounds
/// do not bleed into inter-line spacing while keeping selection highlights full-height, and draws CJK underlines cleanly
/// below glyph descenders before glyphs render while leaving pure-English/Latin underlines in AppKit's original path.
final class MarkdownBackgroundLayoutManager: NSLayoutManager {
    var verticalChipInset: CGFloat = 0

    private static func containsCJKOrFullwidth(in text: NSString, range: NSRange) -> Bool {
        guard range.location != NSNotFound,
              range.length > 0,
              range.location + range.length <= text.length else { return false }
        let slice = text.substring(with: range)
        for scalar in slice.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2EBEF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3000...0x31FF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
                || (0xAC00...0xD7AF).contains(v) {
                return true
            }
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
        guard Self.containsCJKOrFullwidth(in: fullString, range: charRange) else {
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

        let fullString = storage.string as NSString
        enumerateLineFragments(forGlyphRange: glyphsToShow) { lineRect, _, container, lineGlyphRange, _ in
            let clippedGlyphRange = NSIntersectionRange(lineGlyphRange, glyphsToShow)
            guard clippedGlyphRange.length > 0 else { return }
            let lineCharRange = self.characterRange(forGlyphRange: clippedGlyphRange, actualGlyphRange: nil)
            guard lineCharRange.location != NSNotFound, lineCharRange.length > 0 else { return }

            let lineBaselineOffset = self.location(forGlyphAt: lineGlyphRange.location).y
            let baselineY = lineRect.minY + lineBaselineOffset

            storage.enumerateAttributes(in: lineCharRange, options: []) { attrs, subCharRange, _ in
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
                // Only custom-draw CJK/fullwidth underlines below descenders; English/Latin runs stay on super.drawUnderline.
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
                drawColor.setFill()
                let bar = NSRect(x: origin.x + rect.minX, y: origin.y + underlineY, width: rect.width, height: thickness)
                NSBezierPath(rect: bar).fill()
            }
        }
    }

    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        guard verticalChipInset > 0.25,
              rectCount > 0,
              charRange.location != NSNotFound,
              let storage = textStorage,
              charRange.location < storage.length,
              let attrColor = storage.attribute(.backgroundColor, at: charRange.location, effectiveRange: nil) as? NSColor,
              attrColor == color else {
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

    final class SelectableTextView: NSTextView {
        weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator?
        var onOpenURL: ((URL) -> Void)?
        var isDraggingSelection = false
        var isUpdatingFromSwiftUI = false
        var lastAppliedSignature: Coordinator.RenderSignature?
        var lastAppliedEnvMaxWidth: CGFloat?
        let markdownLayoutManager = MarkdownBackgroundLayoutManager()
        private var isPublishScheduled = false

        init() {
            let textStorage = NSTextStorage()
            textStorage.addLayoutManager(markdownLayoutManager)
            let textContainer = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
            textContainer.widthTracksTextView = true
            textContainer.lineFragmentPadding = 0
            markdownLayoutManager.addTextContainer(textContainer)
            super.init(frame: .zero, textContainer: textContainer)
        }

        required init?(coder: NSCoder) {
            nil
        }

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
            let alignmentRaw: Int
            let isHeading: Bool
            let role: MarkdownTextRole
            let typography: MarkdownTypographyStyle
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

        func makeSignature(for parent: AlmaSelectableMarkdownText, colorScheme: ColorScheme) -> RenderSignature {
            let resolvedTypography = parent.typography ?? MarkdownTypographyStyle.current(fontSizeOverride: parent.fontSize)
            let resolvedRole = parent.role ?? (parent.isHeading ? .heading(level: 1) : .body)
            return RenderSignature(
                linkedMarkdown: parent.linkedMarkdown,
                rawFallbackText: parent.rawFallbackText,
                fontSize: parent.fontSize,
                weightRaw: "\(parent.weight)",
                color: parent.color,
                colorScheme: colorScheme,
                alignmentRaw: Self.alignmentKey(parent.textAlignment),
                isHeading: parent.isHeading,
                role: resolvedRole,
                typography: resolvedTypography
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
                color: parent.color,
                textAlignment: parent.textAlignment,
                isHeading: parent.isHeading,
                role: signature.role,
                typography: signature.typography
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
            color: Color,
            textAlignment: TextAlignment = .leading,
            isHeading: Bool = false,
            role: MarkdownTextRole? = nil,
            typography: MarkdownTypographyStyle? = nil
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

            let baseNSColor = NSColor(color)

            let runs = MarkdownInlineRichParser.parse(linkedMarkdown)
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
                let runColor = run.style.link != nil ? Palette.accent : baseNSColor
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: runFont,
                    .foregroundColor: runColor,
                    .paragraphStyle: paragraphStyle,
                ]

                if run.style.isUnderline {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[.underlineColor] = runColor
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
                if run.style.isHighlight {
                    attrs[.backgroundColor] = MarkdownTypographyStyle.highlightBackgroundNS
                } else if (run.style.isCode || run.style.isKbd), run.style.link == nil {
                    attrs[.backgroundColor] = Palette.chip
                }
                if let link = run.style.link {
                    attrs[.link] = link
                    attrs[.cursor] = NSCursor.pointingHand
                }

                output.append(NSAttributedString(string: run.text, attributes: attrs))
            }
            return output
        }

        static func nsFontWeight(_ weight: Font.Weight) -> NSFont.Weight {
            CodeFontWeight.from(weight).nsWeight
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
        tv.markdownLayoutManager.verticalChipInset = sig.typography.chipVerticalInset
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
        let insetChanged = abs(nsView.markdownLayoutManager.verticalChipInset - sig.typography.chipVerticalInset) > 0.1
        if insetChanged {
            nsView.markdownLayoutManager.verticalChipInset = sig.typography.chipVerticalInset
            nsView.needsDisplay = true
        }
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
        let alignmentRaw: Int = switch textAlignment {
        case .leading: 0
        case .center: 1
        case .trailing: 2
        }
        let sig = RenderSignature(
            linkedMarkdown: linkedMarkdown,
            rawFallbackText: rawFallbackText,
            fontSize: fontSize,
            weightRaw: "\(weight)",
            color: color,
            colorScheme: colorScheme,
            alignmentRaw: alignmentRaw,
            isHeading: isHeading,
            role: resolvedRole,
            typography: resolvedTypography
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
                color: color,
                textAlignment: textAlignment,
                isHeading: isHeading,
                role: resolvedRole,
                typography: resolvedTypography
            )
            MarkdownAttributedRenderCache.shared.set(built, for: sig)
            attr = built
        }
        let m = measureDetail(
            attr,
            signature: sig,
            maxWidth: maxWidth,
            fallbackFontSize: fontSize,
            fallbackWeight: weight,
            fallbackRole: resolvedRole,
            fallbackTypography: resolvedTypography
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
