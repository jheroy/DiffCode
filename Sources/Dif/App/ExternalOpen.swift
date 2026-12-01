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
    /// 0-based UTF-16 column offset (`>= 0`) for `ViewerModel.open`/`reveal` (CLI/URL inputs are 1-based).
    var column: Int?
    /// Optional repository or linked worktree root hint (`&root=...`) from integrations such as Paseo.
    var rootURL: URL? = nil
    /// Preferred viewer mode (`&mode=diff|file|auto`), defaulting to `.auto`.
    var mode: OpenTargetMode = .auto
}

/// Parses external open requests from `diffcode://` URLs, `file://` URLs, and CLI arguments.
enum ExternalOpenParser {
    /// Builds a canonical `diffcode://open?path=...` magic link for a repository file path and optional 1-based position.
    static func makeOpenURL(
        path: String,
        line: Int? = nil,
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

    /// Builds a canonical `diffcode://open?path=...` magic link from a local file URL and optional 1-based position.
    static func makeOpenURL(
        fileURL: URL,
        line: Int? = nil,
        column: Int? = nil,
        root: URL? = nil,
        mode: OpenTargetMode = .auto
    ) -> URL? {
        makeOpenURL(
            path: fileURL.standardizedFileURL.path,
            line: line,
            column: column,
            root: root?.standardizedFileURL.path,
            mode: mode
        )
    }

    /// Builds a standard `file:///...#L<line>` URL for a local file path and optional 1-based position.
    static func makeFileURL(
        path: String,
        line: Int? = nil,
        column: Int? = nil
    ) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        guard var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) else {
            return fileURL
        }
        if let line, line >= 1 {
            if let column, column >= 1 {
                components.fragment = "L\(line):\(column)"
            } else {
                components.fragment = "L\(line)"
            }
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

    /// Builds a standard `file:///...#L<line>` URL from a local file URL and optional 1-based position.
    static func makeFileURL(
        fileURL: URL,
        line: Int? = nil,
        column: Int? = nil
    ) -> URL? {
        makeFileURL(path: fileURL.standardizedFileURL.path, line: line, column: column)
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
        guard url.scheme == nil else { return nil }
        let decodedPath = url.path
        let reconstructed = !decodedPath.isEmpty
            ? decodedPath + (url.fragment.map { "#\($0)" } ?? "")
            : url.absoluteString
        guard !reconstructed.isEmpty else { return nil }
        let baseDir = rootURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        var target = parsePathAndPosition(reconstructed, currentDirectory: baseDir, forcePositionSplit: true)
        if let rootURL, !reconstructed.hasPrefix("/") {
            guard isWithinRoot(target.fileURL, rootURL: rootURL) else { return nil }
        } else if let rootURL, containsParentTraversalSegment(reconstructed) {
            guard isWithinRoot(target.fileURL, rootURL: rootURL) else { return nil }
        }
        target.rootURL = rootURL
        return target
    }

    /// Parses a `file://` or `diffcode://open?path=...&line=...&column=...` URL.
    static func parseURL(_ url: URL) -> ExternalOpenTarget? {
        if url.isFileURL {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var (line, column) = parseLineAndColumnSpec(components?.fragment)
            if line == nil, let qLine = components?.queryItems?.first(where: { $0.name == "line" })?.value {
                (line, column) = parseLineAndColumnSpec(qLine)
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
                    if column == nil { column = stripped.column }
                }
            }
            return ExternalOpenTarget(
                fileURL: resolvedURL,
                line: line,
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
        let colItem = components.queryItems?.first(where: { $0.name == "column" })
        let rootItem = components.queryItems?.first(where: { $0.name == "root" })?.value
        let modeItem = components.queryItems?.first(where: { $0.name == "mode" })?.value
        var line: Int?
        if let lineItem {
            line = parseLineSpec(lineItem.value)
        } else if let fragment = components.fragment, !fragment.isEmpty {
            line = parseLineSpec(fragment)
        }
        var column = parseLineSpec(colItem?.value).map { $0 - 1 }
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
            let (fragLine, fragColumn) = parseLineAndColumnSpec(fragment)
            if let fragLine, !baseRaw.isEmpty {
                let baseURL = resolvePath(baseRaw, currentDirectory: currentDirectory)
                if FileManager.default.fileExists(atPath: baseURL.path) || forcePositionSplit {
                    return ExternalOpenTarget(fileURL: baseURL, line: fragLine, column: fragColumn)
                }
            }
        }

        if let firstColon = raw.lastIndex(of: ":") {
            let suffix1 = String(raw[raw.index(after: firstColon)...])
            let prefix1 = String(raw[..<firstColon])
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

    /// Parses `#L42`, `#L42-L58`, `#42`, `#L42:7`, or `#L42C7` into 1-based `line` and 0-based `column`.
    private static func parseLineAndColumnSpec(_ raw: String?) -> (line: Int?, column: Int?) {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return (nil, nil)
        }
        if text.hasPrefix("L") || text.hasPrefix("l") {
            text.removeFirst()
        }
        var col: Int? = nil
        if let dash = text.firstIndex(of: "-") {
            text = String(text[..<dash])
        }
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

    private static func parsePositiveInt(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(raw), value >= 1 else {
            return nil
        }
        return value
    }
}
