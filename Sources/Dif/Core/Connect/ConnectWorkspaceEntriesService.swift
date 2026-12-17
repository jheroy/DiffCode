import Foundation

// MARK: - Project & Filesystem RPC Errors (matching t3code packages/contracts/src/project.ts)

enum ConnectProjectEntryError: Error, Sendable {
    case searchEntries(cwd: String, queryLength: Int, limit: Int, failure: String, message: String)
    case listEntries(cwd: String, failure: String, message: String)
    case readFile(cwd: String, relativePath: String, failure: String, message: String)
    case searchContents(cwd: String, queryLength: Int, limit: Int, failure: String, message: String)

    func rpcErrorJSON() -> JSONValue {
        switch self {
        case let .searchEntries(cwd, queryLength, limit, failure, message):
            return .object([
                "_tag": .string("ProjectSearchEntriesError"),
                "cwd": .string(cwd),
                "queryLength": .int(queryLength),
                "limit": .int(limit),
                "failure": .string(failure),
                "message": .string(message),
            ])
        case let .listEntries(cwd, failure, message):
            return .object([
                "_tag": .string("ProjectListEntriesError"),
                "cwd": .string(cwd),
                "failure": .string(failure),
                "message": .string(message),
            ])
        case let .readFile(cwd, relativePath, failure, message):
            return .object([
                "_tag": .string("ProjectReadFileError"),
                "cwd": .string(cwd),
                "relativePath": .string(relativePath),
                "failure": .string(failure),
                "message": .string(message),
            ])
        case let .searchContents(cwd, queryLength, limit, failure, message):
            return .object([
                "_tag": .string("ProjectSearchContentsError"),
                "cwd": .string(cwd),
                "queryLength": .int(queryLength),
                "limit": .int(limit),
                "failure": .string(failure),
                "message": .string(message),
            ])
        }
    }
}

// MARK: - ConnectWorkspaceEntriesService

/// Implements `projects.searchEntries`, `projects.listEntries`, `projects.readFile`, `projects.searchContents`,
/// and `filesystem.getMetadata` for `t3code` mobile/web `@` mentions and file inspector.
actor ConnectWorkspaceEntriesService {
    private struct CachedIndex {
        let files: [String]
        let directories: [String]
        let cachedAt: Date
    }

    private static let cacheTTL: TimeInterval = 5.0
    private static let maxCachedWorkspaces = 16
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg", "avif", "ico", "bmp", "heic", "heif",
    ]
    private static let maxReadFileBytes = 1024 * 1024

    private var indexCacheByCwd: [String: CachedIndex] = [:]

    private static func containsGitInternalSegment(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { $0.lowercased() == ".git" }
    }

    // MARK: - projects.searchEntries

    func searchEntries(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectProjectEntryError.searchEntries(
                cwd: "",
                queryLength: 0,
                limit: 20,
                failure: "workspace_root_not_found",
                message: "Missing workspace cwd."
            )
        }
        let rawQuery = obj["query"]?.stringValue ?? ""
        let limit = min(200, max(1, obj["limit"]?.intValue ?? 20))
        let kindFilter = obj["kind"]?.stringValue
        let imageOnly = obj["imageOnly"]?.boolValue ?? false

        let rootURL = try validateWorkspaceRoot(rawCwd) { failure, message in
            ConnectProjectEntryError.searchEntries(
                cwd: rawCwd,
                queryLength: rawQuery.count,
                limit: limit,
                failure: failure,
                message: message
            )
        }

        let index = await loadOrRefreshIndex(for: rootURL)
        let normalizedQuery = Self.normalizePathQuery(rawQuery)

        struct Candidate {
            let path: String
            let kind: String
        }

        var candidates: [Candidate] = []
        if kindFilter == nil || kindFilter == "file" {
            for f in index.files {
                if imageOnly {
                    let ext = URL(fileURLWithPath: f).pathExtension.lowercased()
                    guard Self.imageExtensions.contains(ext) else { continue }
                }
                candidates.append(Candidate(path: f, kind: "file"))
            }
        }
        if !imageOnly, (kindFilter == nil || kindFilter == "directory") {
            for d in index.directories {
                candidates.append(Candidate(path: d, kind: "directory"))
            }
        }

        if normalizedQuery.isEmpty {
            // Prefer visible (non-hidden) entries first so hidden build directories don't crowd the list.
            var visible: [Candidate] = []
            visible.reserveCapacity(min(limit, candidates.count))
            var hidden: [Candidate] = []
            for candidate in candidates {
                if !FileTree.isHiddenPath(candidate.path) {
                    visible.append(candidate)
                    if visible.count >= limit { break }
                } else if hidden.count < limit {
                    hidden.append(candidate)
                }
            }
            if visible.count < limit, !hidden.isEmpty {
                visible.append(contentsOf: hidden.prefix(limit - visible.count))
            }
            return .object([
                "entries": .array(visible.map { .object(["path": .string($0.path), "kind": .string($0.kind)]) }),
                "truncated": .bool(candidates.count > limit),
            ])
        }

        let lowerQuery = normalizedQuery.lowercased()
        var scored: [(candidate: Candidate, rank: Int, pathLength: Int)] = []
        scored.reserveCapacity(min(candidates.count, 128))

        for candidate in candidates {
            if let rank = Self.scoreEntryMatch(path: candidate.path, lowerQuery: lowerQuery, kind: candidate.kind) {
                scored.append((candidate, rank, candidate.path.count))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.pathLength != rhs.pathLength { return lhs.pathLength < rhs.pathLength }
            return lhs.candidate.path.localizedStandardCompare(rhs.candidate.path) == .orderedAscending
        }

        let truncated = scored.count > limit
        let top = scored.prefix(limit).map {
            JSONValue.object([
                "path": .string($0.candidate.path),
                "kind": .string($0.candidate.kind),
            ])
        }
        return .object([
            "entries": .array(top),
            "truncated": .bool(truncated),
        ])
    }

    // MARK: - projects.listEntries

    func listEntries(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            throw ConnectProjectEntryError.listEntries(
                cwd: "",
                failure: "workspace_root_not_found",
                message: "Missing workspace cwd."
            )
        }
        let rootURL = try validateWorkspaceRoot(rawCwd) { failure, message in
            ConnectProjectEntryError.listEntries(cwd: rawCwd, failure: failure, message: message)
        }

        guard let rawDirectoryPath = obj["directoryPath"]?.stringValue else {
            let index = await loadOrRefreshIndex(for: rootURL)
            let maxEntries = 2_000
            let files = index.files.prefix(maxEntries).map {
                JSONValue.object(["path": .string($0), "kind": .string("file")])
            }
            return .object([
                "entries": .array(files),
                "truncated": .bool(index.files.count > maxEntries),
            ])
        }

        let cleanRel = rawDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetURL = cleanRel.isEmpty
            ? rootURL
            : rootURL.appendingPathComponent(cleanRel, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()

        guard targetURL.path == rootURL.path || targetURL.path.hasPrefix(rootURL.path + "/") else {
            throw ConnectProjectEntryError.listEntries(
                cwd: rawCwd,
                failure: "directory_list_failed",
                message: "Directory must stay inside the workspace."
            )
        }
        let targetRelPath = targetURL.path == rootURL.path
            ? ""
            : String(targetURL.path.dropFirst((rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/").count))
        if Self.containsGitInternalSegment(cleanRel) || Self.containsGitInternalSegment(targetRelPath) {
            throw ConnectProjectEntryError.listEntries(
                cwd: rawCwd,
                failure: "directory_list_failed",
                message: "Cannot list .git internals."
            )
        }

        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: targetURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw ConnectProjectEntryError.listEntries(
                cwd: rawCwd,
                failure: "directory_list_failed",
                message: "Failed to list directory '\(rawDirectoryPath)'."
            )
        }

        var items: [(name: String, relPath: String, kind: String)] = []
        for childURL in contents {
            let name = childURL.lastPathComponent
            if name == ".git" { continue }
            let vals = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let kind: String
            if vals?.isDirectory == true {
                kind = "directory"
            } else if vals?.isSymbolicLink == true {
                let resolved = childURL.resolvingSymlinksInPath()
                guard resolved.path == rootURL.path || resolved.path.hasPrefix(rootURL.path + "/") else {
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { continue }
                kind = isDir.boolValue ? "directory" : "file"
            } else {
                kind = "file"
            }
            let relPath = cleanRel.isEmpty ? name : "\(cleanRel)/\(name)"
            items.append((name: name, relPath: relPath, kind: kind))
        }

        let ignoredSet = await Self.checkGitIgnored(paths: items.map(\.relPath), in: rootURL)
        items.sort { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == "directory" }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let entries: [JSONValue] = items.map { item in
            var entry: [String: JSONValue] = [
                "path": .string(item.relPath),
                "kind": .string(item.kind),
            ]
            if ignoredSet.contains(item.relPath) {
                entry["ignored"] = .bool(true)
            }
            return .object(entry)
        }

        return .object([
            "entries": .array(entries),
            "truncated": .bool(false),
        ])
    }

    // MARK: - projects.readFile

    func readFile(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let rawRelPath = obj["relativePath"]?.stringValue,
              !rawRelPath.isEmpty else {
            throw ConnectProjectEntryError.readFile(
                cwd: obj["cwd"]?.stringValue ?? "",
                relativePath: obj["relativePath"]?.stringValue ?? "",
                failure: "operation_failed",
                message: "Missing cwd or relativePath."
            )
        }
        let allowMissing = obj["allowMissing"]?.boolValue ?? false
        let rootURL = try validateWorkspaceRoot(rawCwd) { failure, message in
            ConnectProjectEntryError.readFile(cwd: rawCwd, relativePath: rawRelPath, failure: failure, message: message)
        }

        let candidateURL: URL
        if rawRelPath.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: rawRelPath).standardizedFileURL
        } else {
            candidateURL = rootURL.appendingPathComponent(rawRelPath).standardizedFileURL
        }
        let resolvedURL = candidateURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard resolvedURL.path.hasPrefix(rootPrefix) else {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "resolved_path_outside_root",
                message: "Path '\(rawRelPath)' resolves outside the workspace root."
            )
        }

        let relativeNormalized = String(resolvedURL.path.dropFirst(rootPrefix.count))
        if Self.containsGitInternalSegment(relativeNormalized) || Self.containsGitInternalSegment(rawRelPath) {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "resolved_path_outside_root",
                message: "Cannot read .git internals."
            )
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
            if allowMissing {
                return .object([
                    "relativePath": .string(relativeNormalized),
                    "contents": .string(""),
                    "byteLength": .int(0),
                    "truncated": .bool(false),
                    "exists": .bool(false),
                ])
            }
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "operation_failed",
                message: "File not found: '\(rawRelPath)'."
            )
        }
        guard !isDir.boolValue else {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "path_not_file",
                message: "Path '\(rawRelPath)' is not a regular file."
            )
        }

        let fileAttrs = try? fm.attributesOfItem(atPath: resolvedURL.path)
        let reportedSize = (fileAttrs?[.size] as? NSNumber)?.intValue
        guard let handle = try? FileHandle(forReadingFrom: resolvedURL) else {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "operation_failed",
                message: "Failed to read file '\(rawRelPath)'."
            )
        }
        defer { try? handle.close() }
        let readChunk: Data
        do {
            readChunk = try handle.read(upToCount: Self.maxReadFileBytes + 1) ?? Data()
        } catch {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "operation_failed",
                message: "Failed to read file '\(rawRelPath)'."
            )
        }

        let sample = readChunk.prefix(8192)
        if sample.contains(0) {
            throw ConnectProjectEntryError.readFile(
                cwd: rawCwd,
                relativePath: rawRelPath,
                failure: "binary_file",
                message: "File '\(rawRelPath)' appears to be binary."
            )
        }

        let actualByteLength = max(reportedSize ?? readChunk.count, readChunk.count)
        let truncated = readChunk.count > Self.maxReadFileBytes || actualByteLength > Self.maxReadFileBytes
        let contents: String
        if truncated {
            contents = ConnectUTF8Safety.decodePrefixSafely(Data(readChunk.prefix(Self.maxReadFileBytes)))
        } else {
            contents = String(decoding: readChunk, as: UTF8.self)
        }
        return .object([
            "relativePath": .string(relativeNormalized),
            "contents": .string(contents),
            "byteLength": .int(actualByteLength),
            "truncated": .bool(truncated),
            "exists": .bool(true),
        ])
    }

    // MARK: - projects.searchContents

    func searchContents(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        guard let rawCwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              let query = obj["query"]?.stringValue,
              !query.isEmpty else {
            throw ConnectProjectEntryError.searchContents(
                cwd: obj["cwd"]?.stringValue ?? "",
                queryLength: 0,
                limit: 100,
                failure: "workspace_root_not_found",
                message: "Missing cwd or query."
            )
        }
        let limit = min(500, max(1, obj["limit"]?.intValue ?? 100))
        let caseSensitive = obj["caseSensitive"]?.boolValue ?? false
        let wholeWord = obj["wholeWord"]?.boolValue ?? false
        let useRegex = obj["useRegex"]?.boolValue ?? false

        let rootURL = try validateWorkspaceRoot(rawCwd) { failure, message in
            ConnectProjectEntryError.searchContents(
                cwd: rawCwd,
                queryLength: query.count,
                limit: limit,
                failure: failure,
                message: message
            )
        }

        var args = ["grep", "-n", "--column", "-I"]
        if !caseSensitive { args.append("-i") }
        if wholeWord { args.append("-w") }
        args.append(useRegex ? "-E" : "-F")
        args += ["-e", query]

        let output = (try? await Git.runString(
            args,
            in: rootURL,
            okStatuses: [0, 1],
            environment: ConnectVCSService.nonInteractiveGitEnv
        )) ?? ""

        var matches: [JSONValue] = []
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        let truncated = lines.count > limit
        for line in lines.prefix(limit) {
            // format: path:lineNumber:col:lineContent
            let parts = line.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let lineNum = Int(parts[1]), lineNum >= 1,
                  let col = Int(parts[2]), col >= 1 else {
                continue
            }
            let filePath = String(parts[0])
            let lineContent = String(parts[3])
            let startOffset = max(0, col - 1)
            let endOffset = min(lineContent.count, startOffset + max(1, query.count))
            matches.append(.object([
                "path": .string(filePath),
                "lineNumber": .int(lineNum),
                "lineContent": .string(lineContent),
                "matchRanges": .array([
                    .object([
                        "start": .int(startOffset),
                        "end": .int(endOffset),
                    ]),
                ]),
            ]))
        }

        return .object([
            "matches": .array(matches),
            "truncated": .bool(truncated),
        ])
    }

    // MARK: - filesystem.getMetadata

    func getMetadata(payload: JSONValue) async -> JSONValue {
        let paths = payload.objectValue?["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let fm = FileManager.default
        let entries: [JSONValue] = paths.prefix(64).map { rawPath in
            let expanded = (rawPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                return .null
            }
            if isDir.boolValue {
                return .object(["kind": .string("directory")])
            }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let fileType = attrs?[.type] as? FileAttributeType
            if fileType == .typeRegular {
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                var obj: [String: JSONValue] = [
                    "kind": .string("file"),
                    "byteLength": .int(max(0, size)),
                ]
                if let mime = Self.mimeType(forPathExtension: url.pathExtension) {
                    obj["mimeType"] = .string(mime)
                }
                return .object(obj)
            }
            return .object(["kind": .string("other")])
        }
        return .object(["entries": .array(entries)])
    }

    // MARK: - Index & Matching Helpers

    private func validateWorkspaceRoot(
        _ rawCwd: String,
        makeError: (_ failure: String, _ message: String) -> ConnectProjectEntryError
    ) throws -> URL {
        let url = URL(fileURLWithPath: rawCwd, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw makeError("workspace_root_not_found", "Workspace folder does not exist: '\(rawCwd)'.")
        }
        guard isDir.boolValue else {
            throw makeError("workspace_root_not_directory", "Workspace path is not a directory: '\(rawCwd)'.")
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func loadOrRefreshIndex(for rootURL: URL) async -> CachedIndex {
        let key = rootURL.path
        let now = Date()
        if let cached = indexCacheByCwd[key], now.timeIntervalSince(cached.cachedAt) < Self.cacheTTL {
            return cached
        }
        let files = await Self.listWorkspaceFiles(in: rootURL, maxFiles: 100_000)
        var dirSet: Set<String> = []
        for filePath in files {
            var current = (filePath as NSString).deletingLastPathComponent
            while !current.isEmpty && current != "." {
                if !dirSet.insert(current).inserted { break }
                current = (current as NSString).deletingLastPathComponent
            }
        }
        let directories = dirSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let entry = CachedIndex(files: files, directories: directories, cachedAt: now)
        indexCacheByCwd[key] = entry
        if indexCacheByCwd.count > Self.maxCachedWorkspaces {
            let overflow = indexCacheByCwd.count - Self.maxCachedWorkspaces
            let oldestKeys = indexCacheByCwd
                .sorted { $0.value.cachedAt < $1.value.cachedAt }
                .prefix(overflow)
                .map(\.key)
            for oldKey in oldestKeys {
                indexCacheByCwd.removeValue(forKey: oldKey)
            }
        }
        return entry
    }

    /// Collects workspace-relative file paths reusing `Git.listFiles` (including `.gitignore`d files) with a `FileManager` fallback for non-Git folders.
    private nonisolated static func listWorkspaceFiles(in rootURL: URL, maxFiles: Int) async -> [String] {
        if await Git.repositoryRoot(for: rootURL) != nil {
            let gitFiles = await Git.listFiles(in: rootURL, includeIgnored: true)
                .filter { !$0.isEmpty }
            let bounded = gitFiles.count > maxFiles ? Array(gitFiles.prefix(maxFiles)) : gitFiles
            return bounded.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: scanDirectoryFilesSync(in: rootURL, maxFiles: maxFiles))
            }
        }
    }

    private nonisolated static func scanDirectoryFilesSync(in rootURL: URL, maxFiles: Int) -> [String] {
        let ignoredDirs: Set<String> = [".git", "node_modules", ".build", ".DerivedData", "DerivedData", ".swiftpm"]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var files: [String] = []
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if vals?.isDirectory == true {
                if ignoredDirs.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true else { continue }
            let path = url.path
            guard path.hasPrefix(rootPrefix) else { continue }
            let rel = String(path.dropFirst(rootPrefix.count))
            if !rel.isEmpty {
                files.append(rel)
                if files.count >= maxFiles { break }
            }
        }
        return files.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    nonisolated static func normalizePathQuery(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = trimmed.first, first == "@" || first == "." || first == "/" {
            trimmed.removeFirst()
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func scoreEntryMatch(path: String, lowerQuery: String, kind: String) -> Int? {
        let lowerPath = path.lowercased()
        let fileName = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        let kindPenalty = (kind == "file") ? 0 : 100
        let hiddenPenalty = FileTree.isHiddenPath(path) ? 200 : 0
        let penalty = kindPenalty + hiddenPenalty

        if fileName == lowerQuery { return 0 + penalty }
        if fileName.hasPrefix(lowerQuery) { return 10 + penalty }
        if lowerPath.hasPrefix(lowerQuery) { return 20 + penalty }
        if fileName.contains(lowerQuery) { return 30 + penalty }
        if lowerPath.contains(lowerQuery) { return 40 + penalty }
        if Fuzzy.match(query: Array(lowerQuery.utf8), candidate: lowerPath, wantPositions: false) != nil {
            return 60 + penalty
        }
        return nil
    }

    private static func checkGitIgnored(paths: [String], in rootURL: URL) async -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let stdinData = Data((paths.map { "./\($0)" }.joined(separator: "\0") + "\0").utf8)
        guard let result = try? await ConnectSubprocessRunner.run(
            executable: Git.executable,
            arguments: ["-c", "core.fsmonitor=false", "check-ignore", "-z", "--stdin"],
            cwd: rootURL,
            environment: ConnectVCSService.nonInteractiveGitEnv,
            stdinData: stdinData,
            timeoutSeconds: 5.0
        ), !result.timedOut, result.exitCode == 0 || result.exitCode == 1 else {
            return []
        }
        let text = String(decoding: result.stdout, as: UTF8.self)
        var ignored: Set<String> = []
        for item in text.split(separator: "\0", omittingEmptySubsequences: true) {
            var s = String(item)
            if s.hasPrefix("./") { s.removeFirst(2) }
            ignored.insert(s)
        }
        return ignored
    }

    private static func mimeType(forPathExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "json": return "application/json"
        case "md": return "text/markdown"
        case "txt", "log": return "text/plain"
        case "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "html", "css": return "text/plain"
        default: return nil
        }
    }
}
