import Foundation

/// How an external or in-chat link prefers to open the target path in DiffCode.
enum OpenTargetMode: String, Equatable, Hashable, Codable, Sendable {
    case auto
    case file
    case diff
}

/// Parsed target from a `diffcode://` URL, file URL, or CLI launch argument.
struct ExternalOpenTarget: Equatable, Sendable {
    var fileURL: URL
    /// 1-based line number (`>= 1`) when specified.
    var line: Int?
    /// Optional 1-based inclusive end line (`> line`) when a range such as `#L19-L25` is specified.
    var endLine: Int? = nil
    /// 0-based UTF-16 column offset (`>= 0`) for `ViewerModel.open`/`reveal` (CLI/URL inputs are 1-based).
    var column: Int?
    /// Optional repository or linked worktree root hint (`&root=...`) from integrations such as Paseo.
    var rootURL: URL? = nil
    /// Preferred viewer mode (`&mode=diff|file|auto`), defaulting to `.auto`.
    var mode: OpenTargetMode = .auto
}

/// Resolved action for a link clicked inside Markdown content.
enum MarkdownLinkResolution: Equatable, Sendable {
    /// Same-document heading/section anchor (e.g. `#overview` or `#主设计`).
    case localAnchor(String)
    /// Local or repository file target to open inside DiffCode.
    case openInApp(ExternalOpenTarget)
    /// Safe external URL (`https://`, `http://`, `mailto:`, etc.) for the system handler.
    case openExternal(URL)
    /// Unresolvable local/relative/malformed URL that must NOT be forwarded to `NSWorkspace.shared.open`.
    case invalidLocal(path: String)
}

/// Parses external open requests from `diffcode://` URLs, `file://` URLs, and CLI arguments.
enum ExternalOpenParser {
    /// Builds a canonical `diffcode://open?path=...` magic link for a repository file path and optional 1-based position or line range.
    static func makeOpenURL(
        path: String,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil,
        root: String? = nil,
        mode: OpenTargetMode = .auto
    ) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "diffcode"
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: trimmed)]
        if let line, line >= 1 {
            items.append(URLQueryItem(name: "line", value: String(line)))
            if let endLine, endLine > line {
                items.append(URLQueryItem(name: "endLine", value: String(endLine)))
            }
            if let column, column >= 1 {
                items.append(URLQueryItem(name: "column", value: String(column)))
            }
        }
        if let root {
            let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRoot.isEmpty {
                items.append(URLQueryItem(name: "root", value: trimmedRoot))
            }
        }
        if mode != .auto {
            items.append(URLQueryItem(name: "mode", value: mode.rawValue))
        }
        components.queryItems = items
        // Escape parentheses so Markdown `[label](diffcode://...)` links never terminate early.
        if let query = components.percentEncodedQuery, query.contains("(") || query.contains(")") {
            components.percentEncodedQuery = query
                .replacingOccurrences(of: "(", with: "%28")
                .replacingOccurrences(of: ")", with: "%29")
        }
        return components.url
    }

    /// Builds a canonical `diffcode://open?path=...` magic link from a local file URL and optional 1-based position or line range.
    static func makeOpenURL(
        fileURL: URL,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil,
        root: URL? = nil,
        mode: OpenTargetMode = .auto
    ) -> URL? {
        makeOpenURL(
            path: fileURL.standardizedFileURL.path,
            line: line,
            endLine: endLine,
            column: column,
            root: root?.standardizedFileURL.path,
            mode: mode
        )
    }

    /// Builds a standard `file:///...#L<line>[-L<endLine>]` URL for a local file path and optional 1-based position or line range.
    static func makeFileURL(
        path: String,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil
    ) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        guard var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) else {
            return fileURL
        }
        if let line, line >= 1 {
            var frag = (column.flatMap { $0 >= 1 ? "L\(line):\($0)" : nil }) ?? "L\(line)"
            if let endLine, endLine > line {
                frag += "-L\(endLine)"
            }
            components.fragment = frag
        }
        // Escape parentheses so Markdown `[label](file://...)` links never terminate early.
        let encodedPath = components.percentEncodedPath
        if encodedPath.contains("(") || encodedPath.contains(")") {
            components.percentEncodedPath = encodedPath
                .replacingOccurrences(of: "(", with: "%28")
                .replacingOccurrences(of: ")", with: "%29")
        }
        return components.url
    }

    /// Builds a standard `file:///...#L<line>[-L<endLine>]` URL from a local file URL and optional 1-based position or line range.
    static func makeFileURL(
        fileURL: URL,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil
    ) -> URL? {
        makeFileURL(path: fileURL.standardizedFileURL.path, line: line, endLine: endLine, column: column)
    }

    /// Parses any URL clicked inside Agent chat or review conversations (`file://`, `diffcode://`, or scheme-less path/line links).
    static func parseChatLink(_ url: URL, rootURL: URL?) -> ExternalOpenTarget? {
        if let parsed = parseURL(url) {
            var updated = parsed
            if updated.rootURL == nil {
                updated.rootURL = rootURL
            }
            return updated
        }
        let decodedPath: String
        let frag: String?
        if let shorthand = colonLineShorthandString(from: url) {
            let parts = shorthand.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            decodedPath = String(parts[0])
            frag = parts.count > 1 ? String(parts[1]) : nil
        } else {
            guard url.scheme == nil else { return nil }
            decodedPath = url.path
            frag = decodedFragment(of: url)
        }
        guard !decodedPath.isEmpty else { return nil }
        let baseDir = rootURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        var target = resolveSchemeLessTarget(
            decodedPath: decodedPath,
            decodedFragment: frag,
            baseDir: baseDir,
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
        if let rootURL, !decodedPath.hasPrefix("/") {
            guard isWithinRoot(target.fileURL, rootURL: rootURL) else { return nil }
        } else if let rootURL, containsParentTraversalSegment(decodedPath) {
            guard isWithinRoot(target.fileURL, rootURL: rootURL) else { return nil }
        }
        target.rootURL = rootURL
        return target
    }

    /// Resolves any URL clicked inside rendered Markdown, prioritizing `documentURL`'s directory then falling back to `repoRootURL`.
    static func resolveMarkdownLink(
        _ url: URL,
        documentURL: URL?,
        repoRootURL: URL?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> MarkdownLinkResolution {
        if url.scheme == nil && url.path.isEmpty {
            return .localAnchor(decodedFragment(of: url) ?? "")
        }

        if url.scheme?.lowercased() == "diffcode" {
            if let target = parseURL(url) {
                return .openInApp(target)
            }
            return .invalidLocal(path: url.absoluteString)
        }

        if url.isFileURL {
            if var target = parseURL(url) {
                if target.rootURL == nil {
                    target.rootURL = repoRootURL ?? documentURL?.deletingLastPathComponent()
                }
                return .openInApp(target)
            }
            return .invalidLocal(path: url.path)
        }

        let decodedPath: String
        let frag: String?
        if let shorthand = colonLineShorthandString(from: url) {
            let parts = shorthand.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            decodedPath = String(parts[0])
            frag = parts.count > 1 ? String(parts[1]) : nil
        } else if url.scheme != nil {
            return isSafeSystemOpenURL(url) ? .openExternal(url) : .invalidLocal(path: url.absoluteString)
        } else {
            decodedPath = url.path
            frag = decodedFragment(of: url)
        }

        guard !decodedPath.isEmpty else {
            return .localAnchor(frag ?? "")
        }

        if decodedPath.hasPrefix("/") {
            var target = resolveSchemeLessTarget(
                decodedPath: decodedPath,
                decodedFragment: frag,
                baseDir: URL(fileURLWithPath: "/", isDirectory: true),
                fileExists: fileExists
            )
            if let repoRootURL, isWithinRoot(target.fileURL, rootURL: repoRootURL) {
                target.rootURL = repoRootURL
                return .openInApp(target)
            }
            if fileExists(target.fileURL.path) {
                target.rootURL = target.fileURL.deletingLastPathComponent()
                return .openInApp(target)
            }
            return .invalidLocal(path: target.fileURL.lastPathComponent)
        }

        let documentDir = documentURL?.deletingLastPathComponent()
        if let documentDir {
            var docTarget = resolveSchemeLessTarget(
                decodedPath: decodedPath,
                decodedFragment: frag,
                baseDir: documentDir,
                fileExists: fileExists
            )
            if fileExists(docTarget.fileURL.path) {
                if let repoRootURL, isWithinRoot(docTarget.fileURL, rootURL: repoRootURL) {
                    docTarget.rootURL = repoRootURL
                } else {
                    docTarget.rootURL = docTarget.fileURL.deletingLastPathComponent()
                }
                return .openInApp(docTarget)
            }
        }

        if let repoRootURL,
           repoRootURL.standardizedFileURL != documentDir?.standardizedFileURL {
            var repoTarget = resolveSchemeLessTarget(
                decodedPath: decodedPath,
                decodedFragment: frag,
                baseDir: repoRootURL,
                fileExists: fileExists
            )
            if isWithinRoot(repoTarget.fileURL, rootURL: repoRootURL),
               fileExists(repoTarget.fileURL.path) {
                repoTarget.rootURL = repoRootURL
                return .openInApp(repoTarget)
            }
        }

        if let documentDir, let repoRootURL {
            var docTarget = resolveSchemeLessTarget(
                decodedPath: decodedPath,
                decodedFragment: frag,
                baseDir: documentDir,
                fileExists: fileExists
            )
            if isWithinRoot(docTarget.fileURL, rootURL: repoRootURL) {
                docTarget.rootURL = repoRootURL
                return .openInApp(docTarget)
            }
        } else if let repoRootURL {
            var repoTarget = resolveSchemeLessTarget(
                decodedPath: decodedPath,
                decodedFragment: frag,
                baseDir: repoRootURL,
                fileExists: fileExists
            )
            if isWithinRoot(repoTarget.fileURL, rootURL: repoRootURL) {
                repoTarget.rootURL = repoRootURL
                return .openInApp(repoTarget)
            }
        }

        return .invalidLocal(path: decodedPath)
    }

    /// Returns true only when `url` is safe to hand off to `NSWorkspace.shared.open` without triggering macOS `-50`.
    static func isSafeSystemOpenURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return false
        }
        if scheme == "diffcode" || scheme == "javascript" || scheme == "data" {
            return false
        }
        if scheme == "file" {
            return FileManager.default.fileExists(atPath: url.standardizedFileURL.path)
        }
        if colonLineShorthandString(from: url) != nil {
            return false
        }
        if explicitExternalSchemes.contains(scheme) {
            return true
        }
        return url.absoluteString.contains("://") && !(url.host ?? "").isEmpty
    }

    /// Coerces an AppKit `NSTextView` link value (`URL` or `String`, including unescaped paths) into a `URL`.
    static func coerceURL(from link: Any) -> URL? {
        if let url = link as? URL {
            return url
        }
        guard let raw = (link as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let url = URL(string: raw) {
            return url
        }
        if let hashIdx = raw.firstIndex(of: "#") {
            let prefix = String(raw[..<hashIdx])
            let frag = String(raw[raw.index(after: hashIdx)...])
            if let encodedPrefix = prefix.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let encodedFrag = frag.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let url = URL(string: "\(encodedPrefix)#\(encodedFrag)") {
                return url
            }
        } else if let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: encoded) {
            return url
        }
        if raw.hasPrefix("/") && !raw.contains("://") {
            return URL(fileURLWithPath: raw)
        }
        return nil
    }

    /// Parses a `file://` or `diffcode://open?path=...&line=...&column=...` URL.
    static func parseURL(_ url: URL) -> ExternalOpenTarget? {
        if url.isFileURL {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var (line, endLine, column) = parseLineAndColumnSpec(components?.fragment)
            if line == nil, let qLine = components?.queryItems?.first(where: { $0.name == "line" })?.value {
                (line, endLine, column) = parseLineAndColumnSpec(qLine)
            }
            if endLine == nil, let line,
               let qEnd = components?.queryItems?.first(where: { $0.name == "endLine" || $0.name == "end_line" })?.value,
               let endVal = parsePositiveInt(qEnd), endVal > line {
                endLine = endVal
            }
            if column == nil, let qCol = components?.queryItems?.first(where: { $0.name == "column" })?.value,
               let col1 = parsePositiveInt(qCol) {
                column = col1 - 1
            }
            let rawPath = url.standardizedFileURL.path
            var resolvedURL = url.standardizedFileURL
            if line == nil, !FileManager.default.fileExists(atPath: rawPath) {
                let stripped = parsePathAndPosition(rawPath, forcePositionSplit: true)
                if stripped.line != nil {
                    resolvedURL = stripped.fileURL
                    line = stripped.line
                    endLine = stripped.endLine
                    if column == nil { column = stripped.column }
                }
            }
            return ExternalOpenTarget(
                fileURL: resolvedURL,
                line: line,
                endLine: line != nil ? endLine : nil,
                column: line != nil ? column : nil
            )
        }
        guard url.scheme?.lowercased() == "diffcode",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let host = components.host?.lowercased() ?? ""
        guard host.isEmpty || host == "open" || host == "file" else { return nil }
        let queryPath = components.queryItems?.first(where: { $0.name == "path" })?.value
        let fallbackPath = (host == "file" && !components.path.isEmpty) ? components.path : nil
        guard let rawPath = (queryPath?.isEmpty == false ? queryPath : fallbackPath),
              !rawPath.isEmpty else {
            return nil
        }
        let lineItem = components.queryItems?.first(where: { $0.name == "line" })
        let endLineItem = components.queryItems?.first(where: { $0.name == "endLine" || $0.name == "end_line" })
        let colItem = components.queryItems?.first(where: { $0.name == "column" })
        let rootItem = components.queryItems?.first(where: { $0.name == "root" })?.value
        let modeItem = components.queryItems?.first(where: { $0.name == "mode" })?.value
        var line: Int?
        var endLine: Int?
        var parsedCol: Int?
        if let lineItem {
            (line, endLine, parsedCol) = parseLineAndColumnSpec(lineItem.value)
        } else if let fragment = components.fragment, !fragment.isEmpty {
            (line, endLine, parsedCol) = parseLineAndColumnSpec(fragment)
        }
        if let line, endLine == nil,
           let endVal = parsePositiveInt(endLineItem?.value), endVal > line {
            endLine = endVal
        }
        var column = parseLineSpec(colItem?.value).map { $0 - 1 } ?? parsedCol
        let rootURL: URL? = (rootItem?.isEmpty == false)
            ? URL(fileURLWithPath: rootItem!).standardizedFileURL
            : nil
        let baseDir = rootURL ?? URL(fileURLWithPath: "/")
        var resolvedFileURL = resolvePath(rawPath, currentDirectory: baseDir)
        let mode = modeItem.flatMap { OpenTargetMode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) } ?? .auto
        if lineItem == nil && line == nil {
            let parsedSuffix = parsePathAndPosition(
                rawPath,
                currentDirectory: baseDir,
                forcePositionSplit: true
            )
            if parsedSuffix.line != nil {
                resolvedFileURL = parsedSuffix.fileURL
                line = parsedSuffix.line
                endLine = parsedSuffix.endLine
                if column == nil {
                    column = parsedSuffix.column
                }
            }
        }
        if let rootURL {
            if !rawPath.hasPrefix("/") || containsParentTraversalSegment(rawPath) {
                guard isWithinRoot(resolvedFileURL, rootURL: rootURL) else { return nil }
            }
        }
        return ExternalOpenTarget(
            fileURL: resolvedFileURL,
            line: line,
            endLine: line != nil ? endLine : nil,
            column: line != nil ? column : nil,
            rootURL: rootURL,
            mode: mode
        )
    }

    /// Parses CLI arguments (excluding argv[0]), supporting VS Code/T3 Code flags (`--goto`, `--new-window`, `--line`, `--column`),
    /// macOS launch flags (`-NS*`, `-Apple*`, `-psn_*`), `diffcode://` URLs, and `path[:line[:column]]` tokens.
    static func parseArguments(
        _ arguments: [String],
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> [ExternalOpenTarget] {
        var targets: [ExternalOpenTarget] = []
        var literalOnly = false
        var pendingLine: Int?
        var pendingColumn: Int?
        var index = 0

        func applyPending(to target: inout ExternalOpenTarget) {
            if target.line == nil, let line = pendingLine {
                target.line = line
                if target.column == nil, let col = pendingColumn {
                    target.column = col
                }
            } else if target.line != nil, target.column == nil, let col = pendingColumn {
                target.column = col
            }
            pendingLine = nil
            pendingColumn = nil
        }

        while index < arguments.count {
            let arg = arguments[index]
            if !literalOnly {
                if arg == "--" {
                    literalOnly = true
                    index += 1
                    continue
                }
                if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                    index += 2
                    continue
                }
                if arg.hasPrefix("-psn_") {
                    index += 1
                    continue
                }
                if arg == "--new-window" || arg == "-n" || arg == "--reuse-window" || arg == "-r" || arg == "--wait" || arg == "-w" {
                    index += 1
                    continue
                }
                if arg == "-g" || arg == "--goto" {
                    if index + 1 < arguments.count {
                        var parsed = parsePathAndPosition(
                            arguments[index + 1],
                            currentDirectory: currentDirectory,
                            forcePositionSplit: true
                        )
                        applyPending(to: &parsed)
                        targets.append(parsed)
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                if arg == "--line" {
                    if index + 1 < arguments.count {
                        if let parsed = parsePositiveInt(arguments[index + 1]) {
                            pendingLine = parsed
                        }
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                if arg.hasPrefix("--line=") {
                    if let parsed = parsePositiveInt(String(arg.dropFirst("--line=".count))) {
                        pendingLine = parsed
                    }
                    index += 1
                    continue
                }
                if arg == "--column" {
                    if index + 1 < arguments.count {
                        if let parsed = parsePositiveInt(arguments[index + 1]) {
                            pendingColumn = parsed - 1
                        }
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                if arg.hasPrefix("--column=") {
                    if let parsed = parsePositiveInt(String(arg.dropFirst("--column=".count))) {
                        pendingColumn = parsed - 1
                    }
                    index += 1
                    continue
                }
                if arg.lowercased().hasPrefix("diffcode://"),
                   let url = URL(string: arg),
                   var parsed = parseURL(url) {
                    applyPending(to: &parsed)
                    targets.append(parsed)
                    index += 1
                    continue
                }
            }

            var parsed = parsePathAndPosition(
                arg,
                currentDirectory: currentDirectory,
                forcePositionSplit: false
            )
            applyPending(to: &parsed)
            targets.append(parsed)
            index += 1
        }

        if (pendingLine != nil || pendingColumn != nil), !targets.isEmpty {
            var last = targets.removeLast()
            applyPending(to: &last)
            targets.append(last)
        }
        return targets
    }

    /// Parses a path, `path#Lline[:col]`, or `path:line[:column]` token while preserving filenames containing `#` or `:`.
    static func parsePathAndPosition(
        _ raw: String,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        forcePositionSplit: Bool
    ) -> ExternalOpenTarget {
        let directURL = resolvePath(raw, currentDirectory: currentDirectory)
        if FileManager.default.fileExists(atPath: directURL.path) {
            return ExternalOpenTarget(fileURL: directURL, line: nil, column: nil)
        }

        if let hashIndex = raw.lastIndex(of: "#") {
            let fragment = String(raw[raw.index(after: hashIndex)...])
            let baseRaw = String(raw[..<hashIndex])
            let (fragLine, fragEndLine, fragColumn) = parseLineAndColumnSpec(fragment)
            if let fragLine, !baseRaw.isEmpty {
                let baseURL = resolvePath(baseRaw, currentDirectory: currentDirectory)
                if FileManager.default.fileExists(atPath: baseURL.path) || forcePositionSplit {
                    return ExternalOpenTarget(fileURL: baseURL, line: fragLine, endLine: fragEndLine, column: fragColumn)
                }
            }
        }

        if let firstColon = raw.lastIndex(of: ":") {
            let suffix1 = String(raw[raw.index(after: firstColon)...])
            let prefix1 = String(raw[..<firstColon])
            if let (rangeStart, rangeEnd) = parseColonLineRange(suffix1), !prefix1.isEmpty {
                let prefix1URL = resolvePath(prefix1, currentDirectory: currentDirectory)
                if FileManager.default.fileExists(atPath: prefix1URL.path) || forcePositionSplit {
                    return ExternalOpenTarget(fileURL: prefix1URL, line: rangeStart, endLine: rangeEnd, column: nil)
                }
            }
            if let num1 = parsePositiveInt(suffix1), !prefix1.isEmpty {
                let prefix1URL = resolvePath(prefix1, currentDirectory: currentDirectory)
                if FileManager.default.fileExists(atPath: prefix1URL.path) {
                    return ExternalOpenTarget(fileURL: prefix1URL, line: num1, column: nil)
                }
                if let secondColon = prefix1.lastIndex(of: ":") {
                    let suffix2 = String(prefix1[prefix1.index(after: secondColon)...])
                    let prefix2 = String(prefix1[..<secondColon])
                    if let num2 = parsePositiveInt(suffix2), !prefix2.isEmpty {
                        let prefix2URL = resolvePath(prefix2, currentDirectory: currentDirectory)
                        if FileManager.default.fileExists(atPath: prefix2URL.path) || forcePositionSplit {
                            return ExternalOpenTarget(fileURL: prefix2URL, line: num2, column: num1 - 1)
                        }
                    }
                }
                if forcePositionSplit {
                    return ExternalOpenTarget(fileURL: prefix1URL, line: num1, column: nil)
                }
            }
        }

        return ExternalOpenTarget(fileURL: directURL, line: nil, column: nil)
    }

    /// Returns true if `candidate` resolves inside `rootURL` both lexically (blocking `..` traversal)
    /// and after symlink resolution (blocking symlinks that escape `rootURL`).
    static func isWithinRoot(_ candidate: URL, rootURL: URL) -> Bool {
        let stdRoot = rootURL.standardizedFileURL.path
        let stdCandidate = candidate.standardizedFileURL.path
        guard isPath(stdCandidate, within: stdRoot) else { return false }

        let realRoot = resolveRealPathPreservingMissingTail(rootURL).path
        let realCandidate = resolveRealPathPreservingMissingTail(candidate).path
        return isPath(realCandidate, within: realRoot)
    }

    private static func containsParentTraversalSegment(_ rawPath: String) -> Bool {
        rawPath.split(separator: "/").contains("..")
    }

    private static func isPath(_ candidate: String, within root: String) -> Bool {
        if candidate == root { return true }
        let prefix = root == "/" ? "/" : (root.hasSuffix("/") ? root : root + "/")
        return candidate.hasPrefix(prefix)
    }

    /// Resolves symlinks on the deepest existing ancestor of `url`, then re-appends any non-existent trailing segments.
    private static func resolveRealPathPreservingMissingTail(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailing: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            trailing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    private static let explicitExternalSchemes: Set<String> = [
        "http", "https", "mailto", "tel", "sms", "facetime", "facetime-audio",
        "ftp", "ftps", "ssh", "git"
    ]

    private static let ignoredPseudoSchemes: Set<String> = [
        "http", "https", "mailto", "tel", "sms", "facetime", "facetime-audio",
        "ftp", "ftps", "ssh", "git", "data", "javascript", "about", "file", "diffcode"
    ]

    /// Detects scheme-less `path:line[:col]` links misparsed by Foundation `URL` as having a scheme (e.g. `foo.md:42`).
    private static func colonLineShorthandString(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty,
              !ignoredPseudoSchemes.contains(scheme),
              !url.absoluteString.contains("://") else {
            return nil
        }
        let raw = url.absoluteString
        let withoutFragment = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        let parts = withoutFragment.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        if parts.count >= 3,
           parsePositiveInt(String(parts[parts.count - 2])) != nil,
           parsePositiveInt(String(parts[parts.count - 1])) != nil,
           !parts[..<(parts.count - 2)].joined(separator: ":").isEmpty {
            return raw
        }
        if (parsePositiveInt(String(parts[parts.count - 1])) != nil || parseColonLineRange(String(parts[parts.count - 1])) != nil),
           !parts[..<(parts.count - 1)].joined(separator: ":").isEmpty {
            return raw
        }
        return nil
    }

    private static func decodedFragment(of url: URL) -> String? {
        if let decoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment {
            return decoded
        }
        return url.fragment?.removingPercentEncoding ?? url.fragment
    }

    private static func resolveSchemeLessTarget(
        decodedPath: String,
        decodedFragment: String?,
        baseDir: URL,
        fileExists: (String) -> Bool
    ) -> ExternalOpenTarget {
        if let frag = decodedFragment, !frag.isEmpty {
            let literalRaw = "\(decodedPath)#\(frag)"
            let literalURL = resolvePath(literalRaw, currentDirectory: baseDir)
            if fileExists(literalURL.path) {
                return ExternalOpenTarget(fileURL: literalURL, line: nil, column: nil)
            }
        }
        var target = parsePathAndPosition(decodedPath, currentDirectory: baseDir, forcePositionSplit: true)
        if target.line == nil, let frag = decodedFragment, !frag.isEmpty {
            let (fragLine, fragEndLine, fragColumn) = parseLineAndColumnSpec(frag)
            if let fragLine {
                target.line = fragLine
                target.endLine = fragEndLine
                target.column = fragColumn
            }
        }
        return target
    }

    private static func resolvePath(_ path: String, currentDirectory: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let directory = currentDirectory.hasDirectoryPath
            ? currentDirectory
            : URL(fileURLWithPath: currentDirectory.path, isDirectory: true)
        return URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
    }

    private static func parseLineSpec(_ raw: String?) -> Int? {
        parseLineAndColumnSpec(raw).line
    }

    /// Parses `#L42`, `#L42-L58`, `#42-58`, `#42`, `#L42:7`, `#L42C7`, or `#L42:7-L58:12` into 1-based `line`, optional inclusive `endLine` (`> line`), and 0-based `column`.
    static func parseLineAndColumnSpec(_ raw: String?) -> (line: Int?, endLine: Int?, column: Int?) {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return (nil, nil, nil)
        }
        if text.hasPrefix("L") || text.hasPrefix("l") {
            text.removeFirst()
        }
        var endPart: String? = nil
        if let dash = text.firstIndex(of: "-") {
            endPart = String(text[text.index(after: dash)...])
            text = String(text[..<dash])
        }
        let (startLine, col) = parseSingleLineAndColumn(text)
        guard let startLine else {
            return (nil, nil, nil)
        }
        var endLine: Int? = nil
        if var endText = endPart?.trimmingCharacters(in: .whitespacesAndNewlines), !endText.isEmpty {
            if endText.hasPrefix("L") || endText.hasPrefix("l") {
                endText.removeFirst()
            }
            if let parsedEnd = parseSingleLineAndColumn(endText).line, parsedEnd > startLine {
                endLine = parsedEnd
            }
        }
        return (startLine, endLine, col)
    }

    private static func parseSingleLineAndColumn(_ raw: String) -> (line: Int?, column: Int?) {
        var text = raw
        var col: Int? = nil
        if let colon = text.lastIndex(of: ":") {
            let colPart = String(text[text.index(after: colon)...])
            if let col1 = parsePositiveInt(colPart) {
                col = col1 - 1
                text = String(text[..<colon])
            }
        } else if let cIdx = text.lastIndex(where: { $0 == "C" || $0 == "c" }) {
            let colPart = String(text[text.index(after: cIdx)...])
            if let col1 = parsePositiveInt(colPart) {
                col = col1 - 1
                text = String(text[..<cIdx])
            }
        }
        return (parsePositiveInt(text), col)
    }

    /// Parses a colon-suffix line range such as `19-25` (or `L19-L25`) into `(start, end)` when `end > start`.
    private static func parseColonLineRange(_ raw: String) -> (start: Int, end: Int)? {
        guard raw.contains("-") else { return nil }
        let parts = raw.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        var a = String(parts[0])
        var b = String(parts[1])
        if a.hasPrefix("L") || a.hasPrefix("l") { a.removeFirst() }
        if b.hasPrefix("L") || b.hasPrefix("l") { b.removeFirst() }
        guard let start = parsePositiveInt(a), let end = parsePositiveInt(b), end > start else {
            return nil
        }
        return (start, end)
    }

    private static func parsePositiveInt(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(raw), value >= 1 else {
            return nil
        }
        return value
    }
}
