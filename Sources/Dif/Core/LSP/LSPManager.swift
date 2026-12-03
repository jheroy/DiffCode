import Foundation

/// Coordinates per-workspace LSP server processes, document synchronization,
/// semantic token decoding, go-to-definition queries, and idle server reaping.
actor LSPManager {
    /// Shared app-wide manager (enabled in Direct edition, disabled in sandboxed App Store edition).
    static let shared = LSPManager(respectsEdition: true)

    private struct ServerKey: Hashable, Sendable {
        let serverID: String
        let rootPath: String
    }

    private struct ServerInstance {
        let key: ServerKey
        let launchID: UUID
        let descriptor: LSPServerDescriptor
        let workspace: LSPWorkspaceContext
        let executablePath: String
        let transport: LSPTransport
        let capabilities: LSPServerCapabilities
        var lastActivity: ContinuousClock.Instant
        var openDocuments: [String: LSPDocumentSession]
    }

    private struct ProgressEntry: Equatable, Sendable {
        let token: LSPJSONRPCID
        var title: String
        var message: String?
        var percentage: Int?
    }

    private enum TransportEvent: Sendable {
        case notification(method: String, params: JSONValue?)
        case exit(status: Int32)
    }

    /// Global gating flag. Defaults to `AppEnvironment.hasLSP` (`true` in Direct edition, `false` in App Store edition).
    private(set) var isEnabled: Bool
    private let respectsEdition: Bool
    private var idleTimeout: Duration?
    private let serverOverrides: [String: LSPResolvedServer]
    private let serverResolver: (@Sendable (LSPServerDescriptor) -> LSPResolvedServer?)?

    private struct PendingStart {
        let launchID: UUID
        let id: UUID
        let task: Task<ServerInstance?, Never>
    }

    private var servers: [ServerKey: ServerInstance] = [:]
    private var starting: [ServerKey: PendingStart] = [:]
    private var unavailableServerIDs: Set<String> = []
    private var resolvedServerCache: [String: LSPResolvedServer] = [:]
    private var documentToServer: [String: ServerKey] = [:]
    private var reaperTask: Task<Void, Never>?

    private var statusContinuations: [UUID: AsyncStream<LSPStatusInfo>.Continuation] = [:]
    private var serverStatuses: [ServerKey: LSPStatusInfo] = [:]
    private var activeProgresses: [ServerKey: [ProgressEntry]] = [:]
    private var recentErrorDetails: [ServerKey: String] = [:]
    private var resolvedServerPaths: [ServerKey: String] = [:]
    private var launchDescriptors: [ServerKey: LSPServerDescriptor] = [:]
    private var launchWorkspaces: [ServerKey: LSPWorkspaceContext] = [:]
    private var intentionallyShutDownLaunchIDs: Set<UUID> = []
    private var activeLaunchEventContinuations: [UUID: AsyncStream<TransportEvent>.Continuation] = [:]

    init(
        isEnabled: Bool = AppEnvironment.hasLSP,
        idleTimeout: Duration? = .seconds(300),
        serverOverrides: [String: LSPResolvedServer] = [:],
        respectsEdition: Bool = false,
        serverResolver: (@Sendable (LSPServerDescriptor) -> LSPResolvedServer?)? = nil
    ) {
        self.isEnabled = isEnabled
        self.respectsEdition = respectsEdition
        self.idleTimeout = idleTimeout
        self.serverOverrides = serverOverrides
        self.serverResolver = serverResolver
    }

    /// Effective runtime enablement: `LSPManager.shared` also respects `AppEnvironment.hasLSP` dynamically
    /// so the sandboxed App Store edition can never spawn language server processes.
    var isEffectivelyEnabled: Bool {
        isEnabled && (!respectsEdition || AppEnvironment.hasLSP)
    }

    /// Enables or disables LSP support at runtime. Disabling immediately shuts down all running servers.
    func setEnabled(_ enabled: Bool) async {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            await shutdownAll()
        }
    }

    /// Returns the current idle release timeout (`nil` disables automatic shutdown).
    func currentIdleTimeout() -> Duration? {
        idleTimeout
    }

    /// Updates the idle release timeout at runtime (`nil` keeps idle servers alive until quit).
    func setIdleTimeout(_ timeout: Duration?) async {
        guard idleTimeout != timeout else { return }
        idleTimeout = timeout
        reaperTask?.cancel()
        reaperTask = nil
        guard timeout != nil, !servers.isEmpty else { return }
        let stillHasServers = await reapIdleServers()
        if stillHasServers {
            ensureReaperRunning()
        }
    }

    /// Clears the negative binary-availability cache (e.g. after a user installs an LSP server).
    func resetAvailabilityCache() {
        unavailableServerIDs.removeAll()
        resolvedServerCache.removeAll()
        LSPBinaryLocator.resetCache()
        for (key, statusInfo) in serverStatuses where statusInfo.phase == .unavailable {
            serverStatuses.removeValue(forKey: key)
        }
    }

    /// Number of currently live LSP server processes managed by this instance.
    func runningServerCount() -> Int {
        servers.count
    }

    /// Returns whether an LSP server binary is configured and installed for `language`.
    func isServerAvailable(for language: LanguageSpec) -> Bool {
        guard isEffectivelyEnabled, let descriptor = LSPServerRegistry.descriptor(for: language) else { return false }
        if serverOverrides[descriptor.id] != nil { return true }
        if unavailableServerIDs.contains(descriptor.id) { return false }
        if resolvedServerCache[descriptor.id] != nil { return true }
        let resolved = serverResolver?(descriptor) ?? LSPServerRegistry.resolveServer(for: descriptor)
        if let resolved {
            resolvedServerCache[descriptor.id] = resolved
            return true
        }
        return false
    }

    /// Broadcasts lifecycle and `$/progress` status updates for all managed servers.
    func statusUpdates() -> AsyncStream<LSPStatusInfo> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<LSPStatusInfo>.makeStream()
        statusContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusContinuation(id: id) }
        }
        return stream
    }

    /// Queries the current known LSP status for `fileURL` (returning `.unavailable` if `descriptor.id` is cached unavailable).
    func status(
        forFileURL fileURL: URL,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) -> LSPStatusInfo? {
        guard isEffectivelyEnabled else { return nil }
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        guard let descriptor = resolveDescriptor(forFileURL: canonicalFile, language: language) else { return nil }
        let workspace = LSPWorkspaceResolver.resolve(fileURL: canonicalFile, descriptor: descriptor, repoRoot: repoRoot)
        let key = ServerKey(serverID: descriptor.id, rootPath: workspace.rootURL.path)
        if let known = serverStatuses[key] {
            return known
        }
        if serverOverrides[descriptor.id] == nil && unavailableServerIDs.contains(descriptor.id) {
            return makeStatusInfo(
                descriptor: descriptor,
                workspaceRoot: workspace.rootURL,
                executablePath: nil,
                phase: .unavailable,
                detail: nil
            )
        }
        return nil
    }

    /// Pre-checks binary availability off the actor and starts (or reuses) the LSP server for `fileURL`.
    @discardableResult
    func prewarmServer(
        forFileURL fileURL: URL,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> LSPStatusInfo? {
        guard isEffectivelyEnabled else { return nil }
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        guard let descriptor = resolveDescriptor(forFileURL: canonicalFile, language: language) else { return nil }
        let workspace = LSPWorkspaceResolver.resolve(fileURL: canonicalFile, descriptor: descriptor, repoRoot: repoRoot)
        let key = ServerKey(serverID: descriptor.id, rootPath: workspace.rootURL.path)

        let resolved = await checkServerAvailability(for: descriptor)
        guard !Task.isCancelled, isEffectivelyEnabled else { return nil }

        guard let resolved else {
            unavailableServerIDs.insert(descriptor.id)
            let info = makeStatusInfo(
                descriptor: descriptor,
                workspaceRoot: workspace.rootURL,
                executablePath: nil,
                phase: .unavailable,
                detail: nil
            )
            if serverStatuses[key] != info {
                emitStatus(info, for: key)
            }
            return info
        }

        _ = await ensureServer(descriptor: descriptor, workspace: workspace, preResolved: resolved)
        return status(forFileURL: canonicalFile, language: language, repoRoot: repoRoot)
    }

    /// Clears availability caches for `fileURL`'s language server, tears down any existing/failed server for its workspace,
    /// and immediately prewarms a fresh server instance.
    @discardableResult
    func restartServer(
        forFileURL fileURL: URL,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> LSPStatusInfo? {
        guard isEffectivelyEnabled else { return nil }
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        guard let descriptor = resolveDescriptor(forFileURL: canonicalFile, language: language) else { return nil }
        let workspace = LSPWorkspaceResolver.resolve(fileURL: canonicalFile, descriptor: descriptor, repoRoot: repoRoot)
        let key = ServerKey(serverID: descriptor.id, rootPath: workspace.rootURL.path)

        unavailableServerIDs.remove(descriptor.id)
        resolvedServerCache.removeValue(forKey: descriptor.id)
        LSPBinaryLocator.resetCache()
        for (otherKey, statusInfo) in serverStatuses where otherKey.serverID == descriptor.id && statusInfo.phase == .unavailable {
            serverStatuses.removeValue(forKey: otherKey)
        }
        clearTransientState(for: key, keepStatus: false)

        if let pending = starting.removeValue(forKey: key) {
            intentionallyShutDownLaunchIDs.insert(pending.launchID)
            activeLaunchEventContinuations.removeValue(forKey: pending.launchID)?.finish()
            pending.task.cancel()
            _ = await pending.task.value
        }

        if let existing = servers[key] {
            intentionallyShutDownLaunchIDs.insert(existing.launchID)
            evictServer(key: key)
            await existing.transport.shutdown()
        }

        return await prewarmServer(forFileURL: canonicalFile, language: language, repoRoot: repoRoot)
    }

    /// Returns the capabilities of the server currently owning `uri`, if one is running.
    func capabilities(forURI uri: String) -> LSPServerCapabilities? {
        let normalized = LSPURI.normalize(uri)
        guard let key = documentToServer[normalized] else { return nil }
        return servers[key]?.capabilities
    }

    /// Returns the currently tracked document session for `uri`, if open.
    func openSession(forURI uri: String) -> LSPDocumentSession? {
        let normalized = LSPURI.normalize(uri)
        guard let key = documentToServer[normalized] else { return nil }
        return servers[key]?.openDocuments[normalized]
    }

    /// Returns captured trailing stderr output for the server currently owning `uri`, if running.
    func recentStderr(forURI uri: String) async -> String? {
        let normalized = LSPURI.normalize(uri)
        guard let key = documentToServer[normalized],
              let server = servers[key] else { return nil }
        return await server.transport.recentStderr()
    }

    /// Convenience `fileURL` overload for `recentStderr`.
    func recentStderr(forFileURL fileURL: URL) async -> String? {
        await recentStderr(forURI: LSPURI.uri(from: fileURL))
    }

    // MARK: - Workspace Queries (UI Helpers)

    /// Returns all workspace / member roots associated with `fileURL` (including all `go.work` repos).
    nonisolated func workspaceRoots(for fileURL: URL, repoRoot: URL? = nil) -> [URL] {
        GoWorkspaceResolver.workspaceRoots(for: fileURL, repoRoot: repoRoot)
    }

    /// Returns the repository/module root containing a definition jump target `targetURL`,
    /// allowing the UI to detect cross-repo jumps inside a `go.work` workspace.
    nonisolated func containingRepoRoot(for targetURL: URL, relativeTo fileURL: URL, repoRoot: URL? = nil) -> URL? {
        GoWorkspaceResolver.containingRepoRoot(for: targetURL, relativeTo: fileURL, repoRoot: repoRoot)
    }

    /// Returns discovered `go.work` workspace info for `fileURL`/`repoRoot`, if any.
    nonisolated func goWorkspace(for fileURL: URL, repoRoot: URL? = nil) -> GoWorkspaceInfo? {
        GoWorkspaceResolver.resolve(for: fileURL, repoRoot: repoRoot)
    }

    // MARK: - Document Lifecycle

    /// Opens (or updates if already open) a document in the appropriate LSP server.
    func didOpen(
        uri: String,
        languageId: String,
        version: Int,
        text: String,
        workspaceRoot: URL? = nil,
        isPinned: Bool = true
    ) async {
        guard isEffectivelyEnabled else { return }
        guard let fileURL = LSPURI.fileURL(from: uri) else { return }
        let normalizedURI = LSPURI.uri(from: fileURL)

        let descriptor = LSPServerRegistry.descriptor(forLanguageID: languageId)
            ?? LSPServerRegistry.descriptor(for: LanguageSpec.detect(path: fileURL.path))
        guard let descriptor else { return }

        let workspace = LSPWorkspaceResolver.resolve(fileURL: fileURL, descriptor: descriptor, repoRoot: workspaceRoot)
        guard !Task.isCancelled else { return }
        guard let server = await ensureServer(descriptor: descriptor, workspace: workspace) else { return }
        let key = server.key
        guard !Task.isCancelled, isEffectivelyEnabled, servers[key] != nil else { return }

        // If already open on the same server, send didChange (or close+reopen if language changed)
        // because LSP servers such as gopls reject duplicate didOpen notifications and ignore
        // didChange notifications whose version is <= the last seen version.
        if let existingKey = documentToServer[normalizedURI], existingKey == key,
           let existing = servers[key]?.openDocuments[normalizedURI] {
            if existing.languageID == languageId {
                if isPinned {
                    servers[key]?.openDocuments[normalizedURI]?.isPinned = true
                }
                let monotonicVersion = max(version, existing.version + 1)
                await didChange(uri: normalizedURI, version: monotonicVersion, text: text)
                return
            } else {
                await didClose(uri: normalizedURI)
            }
        } else if documentToServer[normalizedURI] != nil {
            await didClose(uri: normalizedURI)
        }

        let params: JSONValue = .object([
            "textDocument": .object([
                "uri": .string(normalizedURI),
                "languageId": .string(languageId),
                "version": .int(version),
                "text": .string(text),
            ]),
        ])

        do {
            try await server.transport.notify(method: "textDocument/didOpen", params: params)
            let session = LSPDocumentSession(
                uri: normalizedURI,
                fileURL: fileURL,
                languageID: languageId,
                version: version,
                workspaceRoot: workspace.rootURL,
                isPinned: isPinned
            )
            servers[key]?.openDocuments[normalizedURI] = session
            servers[key]?.lastActivity = .now
            documentToServer[normalizedURI] = key
        } catch {
            // Transport died mid-write; exit handler will clean up.
        }
    }

    /// Convenience overload taking a local `fileURL` and optional `LanguageSpec`/`repoRoot`.
    @discardableResult
    func didOpen(
        fileURL: URL,
        text: String,
        version: Int = 1,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil,
        isPinned: Bool = true
    ) async -> LSPDocumentSession? {
        let uri = LSPURI.uri(from: fileURL)
        let langID = LSPServerRegistry.languageID(for: fileURL, language: language)
        await didOpen(uri: uri, languageId: langID, version: version, text: text, workspaceRoot: repoRoot, isPinned: isPinned)
        return openSession(forURI: uri)
    }

    /// Sends a full-document `textDocument/didChange` notification for an open document.
    /// If the document is not currently open (e.g. server restarted or an earlier `didOpen` was skipped),
    /// automatically opens it with `text` instead of dropping the update.
    func didChange(
        uri: String,
        version: Int,
        text: String,
        languageId: String? = nil,
        workspaceRoot: URL? = nil
    ) async {
        guard isEffectivelyEnabled else { return }
        let normalizedURI = LSPURI.normalize(uri)
        guard let key = documentToServer[normalizedURI],
              let server = servers[key] else {
            if let fileURL = LSPURI.fileURL(from: normalizedURI) {
                let resolvedLangID = languageId ?? LSPServerRegistry.languageID(for: fileURL, language: nil)
                await didOpen(
                    uri: normalizedURI,
                    languageId: resolvedLangID,
                    version: max(1, version),
                    text: text,
                    workspaceRoot: workspaceRoot
                )
            }
            return
        }

        guard server.capabilities.textDocumentSync != .none else { return }

        let effectiveVersion: Int
        if let existing = server.openDocuments[normalizedURI] {
            effectiveVersion = max(version, existing.version + 1)
        } else {
            effectiveVersion = max(1, version)
        }

        let params: JSONValue = .object([
            "textDocument": .object([
                "uri": .string(normalizedURI),
                "version": .int(effectiveVersion),
            ]),
            "contentChanges": .array([
                .object(["text": .string(text)]),
            ]),
        ])

        do {
            try await server.transport.notify(method: "textDocument/didChange", params: params)
            servers[key]?.openDocuments[normalizedURI]?.version = effectiveVersion
            servers[key]?.lastActivity = .now
        } catch {
            // Ignore write failure on dying transport.
        }
    }

    /// Convenience `fileURL` overload for `didChange`.
    func didChange(
        fileURL: URL,
        version: Int,
        text: String,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async {
        let langID = language.map { LSPServerRegistry.languageID(for: fileURL, language: $0) }
        await didChange(
            uri: LSPURI.uri(from: fileURL),
            version: version,
            text: text,
            languageId: langID,
            workspaceRoot: repoRoot
        )
    }

    /// Sends a `textDocument/didSave` notification for an open document, auto-reopening it first if needed.
    func didSave(
        uri: String,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async {
        guard isEffectivelyEnabled else { return }
        let normalizedURI = LSPURI.normalize(uri)
        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot,
            isPinnedOnAutoOpen: true
        ) else { return }

        var payload: [String: JSONValue] = [
            "textDocument": .object(["uri": .string(normalizedURI)]),
        ]
        if let text {
            payload["text"] = .string(text)
        }

        do {
            try await server.transport.notify(method: "textDocument/didSave", params: .object(payload))
            servers[key]?.lastActivity = .now
        } catch {
            // Ignore write failure on dying transport.
        }
    }

    /// Convenience `fileURL` overload for `didSave`.
    func didSave(
        fileURL: URL,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async {
        await didSave(uri: LSPURI.uri(from: fileURL), text: text, language: language, workspaceRoot: repoRoot)
    }

    /// Sends `textDocument/didClose` and removes document tracking.
    func didClose(uri: String) async {
        let normalizedURI = LSPURI.normalize(uri)
        guard let key = documentToServer.removeValue(forKey: normalizedURI) else { return }
        // Stamp lastActivity before unpinning and before awaiting notify so a concurrent reaper tick
        // always starts the idle countdown from the close/switch-away instant.
        servers[key]?.lastActivity = .now
        servers[key]?.openDocuments.removeValue(forKey: normalizedURI)
        guard let server = servers[key] else { return }

        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
        ])
        try? await server.transport.notify(method: "textDocument/didClose", params: params)
        servers[key]?.lastActivity = .now
        ensureReaperRunning()
    }

    /// Convenience `fileURL` overload for `didClose`.
    func didClose(fileURL: URL) async {
        await didClose(uri: LSPURI.uri(from: fileURL))
    }

    /// Forwards external filesystem changes to any already-running LSP servers whose workspace covers
    /// the affected files. Never cold-starts a server and never bumps `lastActivity` so idle servers
    /// can still be reaped normally.
    func didChangeWatchedFiles(_ events: [LSPFileEvent]) async {
        guard isEffectivelyEnabled, !servers.isEmpty, !events.isEmpty else { return }

        // Deduplicate by canonical path while keeping the highest-impact change type in a burst
        // (deleted > created > changed).
        var deduped: [String: (fileURL: URL, event: LSPFileEvent)] = [:]
        deduped.reserveCapacity(events.count)
        var order: [String] = []
        order.reserveCapacity(events.count)

        for raw in events {
            guard let fileURL = LSPURI.fileURL(from: raw.uri) else { continue }
            let canonical = LSPURI.canonicalFileURL(fileURL)
            guard !Self.isIgnoredWatchedPath(canonical) else { continue }
            let normalized = LSPFileEvent(fileURL: canonical, type: raw.type)
            let key = canonical.path
            if let existing = deduped[key] {
                if Self.changePriority(normalized.type) > Self.changePriority(existing.event.type) {
                    deduped[key] = (canonical, normalized)
                }
            } else {
                deduped[key] = (canonical, normalized)
                order.append(key)
            }
        }
        guard !order.isEmpty else { return }

        let resolved = order.compactMap { deduped[$0] }
        let liveServers = Array(servers.values)

        for server in liveServers {
            let matching = resolved.compactMap { item -> JSONValue? in
                guard Self.isFile(item.fileURL, inside: server.workspace),
                      Self.isWatchedFileRelevant(item.fileURL, forServerID: server.descriptor.id) else {
                    return nil
                }
                return .object([
                    "uri": .string(item.event.uri),
                    "type": .int(item.event.type.rawValue),
                ])
            }
            guard !matching.isEmpty else { continue }
            let params: JSONValue = .object(["changes": .array(matching)])
            try? await server.transport.notify(method: "workspace/didChangeWatchedFiles", params: params)
        }
    }

    private static func changePriority(_ type: LSPFileChangeType) -> Int {
        switch type {
        case .changed: return 1
        case .created: return 2
        case .deleted: return 3
        }
    }

    private static func isIgnoredWatchedPath(_ fileURL: URL) -> Bool {
        for component in fileURL.pathComponents {
            switch component {
            case ".git", "node_modules", ".build", "target", "dist":
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func isFile(_ fileURL: URL, inside workspace: LSPWorkspaceContext) -> Bool {
        if LSPURI.isPath(fileURL, inside: workspace.rootURL) { return true }
        if workspace.workspaceFolders.contains(where: { LSPURI.isPath(fileURL, inside: $0) }) { return true }
        if workspace.goWorkspace?.contains(fileURL) == true { return true }
        return false
    }

    private static func isWatchedFileRelevant(_ fileURL: URL, forServerID serverID: String) -> Bool {
        let ext = fileURL.pathExtension.lowercased()
        let name = fileURL.lastPathComponent
        switch serverID {
        case LSPServerRegistry.go.id:
            return ext == "go" || ext == "s" || name == "go.mod" || name == "go.sum" || name == "go.work" || name == "go.work.sum"
        case LSPServerRegistry.rust.id:
            return ext == "rs" || name == "Cargo.toml" || name == "Cargo.lock"
        case LSPServerRegistry.swift.id:
            return ext == "swift" || name == "Package.swift" || name == "Package.resolved"
        case LSPServerRegistry.typescript.id:
            return ["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "json"].contains(ext)
        case LSPServerRegistry.python.id:
            return ["py", "pyi", "pyw"].contains(ext)
                || ["pyproject.toml", "pyrightconfig.json", "setup.py", "setup.cfg"].contains(name)
        case LSPServerRegistry.cFamily.id:
            return ["c", "cc", "cpp", "cxx", "h", "hh", "hpp", "hxx", "inl", "m", "mm"].contains(ext)
                || name == "compile_commands.json" || name == "CMakeLists.txt"
        default:
            return true
        }
    }

    // MARK: - Semantic Tokens & Definition

    /// Requests full semantic tokens for an open document and decodes them into per-line spans.
    func semanticTokens(uri: String) async -> [Int: [LSPSemanticSpan]]? {
        guard isEffectivelyEnabled else { return nil }
        let normalizedURI = LSPURI.normalize(uri)
        guard let key = documentToServer[normalizedURI],
              let server = servers[key],
              server.capabilities.semanticTokensFull,
              let legend = server.capabilities.semanticTokensLegend else {
            return nil
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/semanticTokens/full",
                params: params,
                timeout: .seconds(15)
            )
            servers[key]?.lastActivity = .now
            guard let rawData = response["data"]?.arrayValue else { return nil }
            let ints = rawData.compactMap(\.intValue)
            return LSPSemanticTokensDecoder.decode(data: ints, legend: legend)
        } catch {
            return nil
        }
    }

    /// Convenience `fileURL` overload for `semanticTokens`.
    func semanticTokens(fileURL: URL) async -> [Int: [LSPSemanticSpan]]? {
        await semanticTokens(uri: LSPURI.uri(from: fileURL))
    }

    /// Ensures `normalizedURI` has an open document session on a running LSP server, auto-reopening it
    /// from `text` or disk if the server restarted, was idle-reaped, or an earlier `didOpen` never ran.
    private func ensureDocumentOpen(
        normalizedURI: String,
        text: String?,
        language: LanguageSpec?,
        workspaceRoot: URL?,
        isPinnedOnAutoOpen: Bool = false
    ) async -> (key: ServerKey, server: ServerInstance)? {
        if let key = documentToServer[normalizedURI],
           let server = servers[key] {
            if await server.transport.isRunning {
                return (key, server)
            } else {
                evictServer(key: key)
            }
        }
        guard let fileURL = LSPURI.fileURL(from: normalizedURI) else { return nil }
        let resolvedText: String
        if let text {
            resolvedText = text
        } else if let data = try? Data(contentsOf: fileURL) {
            resolvedText = TextCodec.decode(data)
        } else {
            return nil
        }
        let langID = LSPServerRegistry.languageID(for: fileURL, language: language)
        await didOpen(
            uri: normalizedURI,
            languageId: langID,
            version: 1,
            text: resolvedText,
            workspaceRoot: workspaceRoot,
            isPinned: isPinnedOnAutoOpen
        )
        guard let key = documentToServer[normalizedURI],
              let server = servers[key] else {
            return nil
        }
        return (key, server)
    }

    /// Resolves `textDocument/definition` at a 0-based `(line, character)` UTF-16 position.
    func definition(
        uri: String,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> [LSPLocation] {
        guard isEffectivelyEnabled else { return [] }
        let normalizedURI = LSPURI.normalize(uri)
        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
            "position": .object([
                "line": .int(line),
                "character": .int(character),
            ]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/definition",
                params: params,
                timeout: .seconds(10)
            )
            servers[key]?.lastActivity = .now
            return LSPDefinitionDecoder.decode(from: response)
        } catch {
            return []
        }
    }

    /// Convenience `fileURL` overload for `definition`.
    func definition(
        fileURL: URL,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> [LSPLocation] {
        await definition(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Resolves `textDocument/implementation` at a 0-based `(line, character)` UTF-16 position.
    func implementation(
        uri: String,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> [LSPLocation] {
        guard isEffectivelyEnabled else { return [] }
        let normalizedURI = LSPURI.normalize(uri)
        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }
        guard server.capabilities.implementationProvider else {
            return []
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
            "position": .object([
                "line": .int(line),
                "character": .int(character),
            ]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/implementation",
                params: params,
                timeout: .seconds(15)
            )
            servers[key]?.lastActivity = .now
            let decoded = LSPDefinitionDecoder.decode(from: response)
            return Self.deduplicateLocations(decoded)
        } catch {
            return []
        }
    }

    /// Convenience `fileURL` overload for `implementation`.
    func implementation(
        fileURL: URL,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> [LSPLocation] {
        await implementation(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Resolves `textDocument/typeDefinition` at a 0-based `(line, character)` UTF-16 position.
    func typeDefinition(
        uri: String,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> [LSPLocation] {
        guard isEffectivelyEnabled else { return [] }
        let normalizedURI = LSPURI.normalize(uri)
        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }
        guard server.capabilities.typeDefinitionProvider else {
            return []
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
            "position": .object([
                "line": .int(line),
                "character": .int(character),
            ]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/typeDefinition",
                params: params,
                timeout: .seconds(10)
            )
            servers[key]?.lastActivity = .now
            let decoded = LSPDefinitionDecoder.decode(from: response)
            return Self.deduplicateLocations(decoded)
        } catch {
            return []
        }
    }

    /// Convenience `fileURL` overload for `typeDefinition`.
    func typeDefinition(
        fileURL: URL,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> [LSPLocation] {
        await typeDefinition(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Resolves `textDocument/references` at a 0-based `(line, character)` UTF-16 position.
    func references(
        uri: String,
        line: Int,
        character: Int,
        includeDeclaration: Bool = true,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> [LSPLocation] {
        guard isEffectivelyEnabled else { return [] }
        let normalizedURI = LSPURI.normalize(uri)
        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) else {
            return []
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
            "position": .object([
                "line": .int(line),
                "character": .int(character),
            ]),
            "context": .object([
                "includeDeclaration": .bool(includeDeclaration),
            ]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/references",
                params: params,
                timeout: .seconds(15)
            )
            servers[key]?.lastActivity = .now
            let decoded = LSPDefinitionDecoder.decode(from: response)
            return Self.deduplicateLocations(decoded)
        } catch {
            return []
        }
    }

    /// Convenience `fileURL` overload for `references`.
    func references(
        fileURL: URL,
        line: Int,
        character: Int,
        includeDeclaration: Bool = true,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> [LSPLocation] {
        await references(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            includeDeclaration: includeDeclaration,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Resolves `textDocument/documentHighlight` at a 0-based `(line, character)` UTF-16 position,
    /// distinguishing valid highlights from unavailability (`unavailable`) vs transient RPC failure/timeout (`failed`).
    func documentHighlightResult(
        uri: String,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> LSPDocumentHighlightResult {
        guard isEffectivelyEnabled else { return .unavailable }
        let normalizedURI = LSPURI.normalize(uri)
        let fileURL = LSPURI.fileURL(from: normalizedURI)
        let descriptor = language.flatMap { LSPServerRegistry.descriptor(for: $0) }
            ?? fileURL.flatMap { LSPServerRegistry.descriptor(for: LanguageSpec.detect(path: $0.path)) }
        guard let descriptor else { return .unavailable }
        if serverOverrides[descriptor.id] == nil, unavailableServerIDs.contains(descriptor.id) {
            return .unavailable
        }

        guard let (key, server) = await ensureDocumentOpen(
            normalizedURI: normalizedURI,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) else {
            return unavailableServerIDs.contains(descriptor.id) ? .unavailable : .failed
        }
        guard server.capabilities.documentHighlightProvider else {
            return .unavailable
        }

        servers[key]?.lastActivity = .now
        let params: JSONValue = .object([
            "textDocument": .object(["uri": .string(normalizedURI)]),
            "position": .object([
                "line": .int(line),
                "character": .int(character),
            ]),
        ])

        do {
            let response = try await server.transport.request(
                method: "textDocument/documentHighlight",
                params: params,
                timeout: .seconds(10)
            )
            servers[key]?.lastActivity = .now
            return .highlights(LSPDocumentHighlightDecoder.decode(from: response))
        } catch {
            return .failed
        }
    }

    /// Convenience `fileURL` overload for `documentHighlightResult`.
    func documentHighlightResult(
        fileURL: URL,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> LSPDocumentHighlightResult {
        await documentHighlightResult(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Resolves `textDocument/documentHighlight` at a 0-based `(line, character)` UTF-16 position.
    func documentHighlight(
        uri: String,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        workspaceRoot: URL? = nil
    ) async -> [LSPDocumentHighlight] {
        switch await documentHighlightResult(
            uri: uri,
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: workspaceRoot
        ) {
        case .highlights(let highlights):
            return highlights
        case .unavailable, .failed:
            return []
        }
    }

    /// Convenience `fileURL` overload for `documentHighlight`.
    func documentHighlight(
        fileURL: URL,
        line: Int,
        character: Int,
        text: String? = nil,
        language: LanguageSpec? = nil,
        repoRoot: URL? = nil
    ) async -> [LSPDocumentHighlight] {
        await documentHighlight(
            uri: LSPURI.uri(from: fileURL),
            line: line,
            character: character,
            text: text,
            language: language,
            workspaceRoot: repoRoot
        )
    }

    /// Deduplicates identical `(canonicalFileURL, range.start.line, range.start.character)` entries
    /// while preserving stable first-seen order.
    nonisolated static func deduplicateLocations(_ locations: [LSPLocation]) -> [LSPLocation] {
        struct Key: Hashable {
            let path: String
            let line: Int
            let character: Int
        }
        var seen: Set<Key> = []
        seen.reserveCapacity(locations.count)
        var result: [LSPLocation] = []
        result.reserveCapacity(locations.count)
        for loc in locations {
            let keyPath = loc.fileURL.map { LSPURI.canonicalFileURL($0).path } ?? LSPURI.normalize(loc.uri)
            let key = Key(path: keyPath, line: loc.range.start.line, character: loc.range.start.character)
            if seen.insert(key).inserted {
                result.append(loc)
            }
        }
        return result
    }

    // MARK: - Shutdown & Idle Reaping

    /// Gracefully shuts down all active LSP server processes and clears internal state.
    func shutdownAll() async {
        reaperTask?.cancel()
        reaperTask = nil

        let inFlight = starting
        starting.removeAll()
        for (key, pending) in inFlight {
            intentionallyShutDownLaunchIDs.insert(pending.launchID)
            activeLaunchEventContinuations.removeValue(forKey: pending.launchID)?.finish()
            pending.task.cancel()
            clearTransientState(for: key, keepStatus: false)
        }

        let active = servers
        servers.removeAll()
        documentToServer.removeAll()
        for (key, instance) in active {
            intentionallyShutDownLaunchIDs.insert(instance.launchID)
            activeLaunchEventContinuations.removeValue(forKey: instance.launchID)?.finish()
            clearTransientState(for: key, keepStatus: false)
        }
        serverStatuses.removeAll()
        activeProgresses.removeAll()
        recentErrorDetails.removeAll()
        resolvedServerPaths.removeAll()
        launchDescriptors.removeAll()
        launchWorkspaces.removeAll()

        await withTaskGroup(of: Void.self) { group in
            for (_, instance) in active {
                group.addTask {
                    await instance.transport.shutdown()
                }
            }
            for (_, pending) in inFlight {
                group.addTask {
                    _ = await pending.task.value
                }
            }
        }
    }

    // MARK: - Server Startup & Initialization

    private func ensureServer(
        descriptor: LSPServerDescriptor,
        workspace: LSPWorkspaceContext,
        preResolved: LSPResolvedServer? = nil
    ) async -> ServerInstance? {
        guard isEffectivelyEnabled else { return nil }
        let key = ServerKey(serverID: descriptor.id, rootPath: workspace.rootURL.path)

        if let existing = servers[key] {
            if await existing.transport.isRunning {
                servers[key]?.lastActivity = .now
                return servers[key]
            } else {
                evictServer(key: key)
            }
        }

        if let pendingStart = starting[key] {
            return await pendingStart.task.value
        }

        if serverOverrides[descriptor.id] == nil && unavailableServerIDs.contains(descriptor.id) {
            return nil
        }

        let startID = UUID()
        let launchID = UUID()
        clearTransientState(for: key, keepStatus: false)
        launchDescriptors[key] = descriptor
        launchWorkspaces[key] = workspace
        let initialExecutable = preResolved?.executablePath ?? serverOverrides[descriptor.id]?.executablePath
        if let initialExecutable {
            resolvedServerPaths[key] = initialExecutable
        }
        emitStatus(
            makeStatusInfo(
                descriptor: descriptor,
                workspaceRoot: workspace.rootURL,
                executablePath: initialExecutable,
                phase: .starting,
                detail: nil
            ),
            for: key
        )

        let startTask = Task<ServerInstance?, Never> { [weak self] in
            guard let self else { return nil }
            let instance = await self.launchAndInitializeServer(
                key: key,
                startID: startID,
                launchID: launchID,
                descriptor: descriptor,
                workspace: workspace,
                preResolved: preResolved
            )
            return await self.finishServerStart(key: key, startID: startID, instance: instance)
        }
        starting[key] = PendingStart(launchID: launchID, id: startID, task: startTask)
        return await startTask.value
    }

    /// Atomically publishes a newly initialized server into `servers[key]` before any waiter resumes,
    /// or tears it down if `shutdownAll()` / disablement superseded this startup.
    private func finishServerStart(
        key: ServerKey,
        startID: UUID,
        instance: ServerInstance?
    ) async -> ServerInstance? {
        let stillCurrent = starting[key]?.id == startID
        if stillCurrent {
            starting.removeValue(forKey: key)
        }
        guard let instance else { return nil }
        guard stillCurrent, !Task.isCancelled, isEffectivelyEnabled else {
            intentionallyShutDownLaunchIDs.insert(instance.launchID)
            activeLaunchEventContinuations.removeValue(forKey: instance.launchID)?.finish()
            await instance.transport.shutdown()
            return nil
        }
        servers[key] = instance
        ensureReaperRunning()

        let phase: LSPServerPhase
        if let latest = activeProgresses[key]?.last {
            phase = .indexing(title: latest.title, message: latest.message, percentage: latest.percentage)
        } else {
            phase = .ready
        }
        emitStatus(
            makeStatusInfo(
                descriptor: instance.descriptor,
                workspaceRoot: instance.workspace.rootURL,
                executablePath: instance.executablePath,
                phase: phase,
                detail: recentErrorDetails[key]
            ),
            for: key
        )
        return instance
    }

    private func launchAndInitializeServer(
        key: ServerKey,
        startID: UUID,
        launchID: UUID,
        descriptor: LSPServerDescriptor,
        workspace: LSPWorkspaceContext,
        preResolved: LSPResolvedServer?
    ) async -> ServerInstance? {
        let resolved: LSPResolvedServer?
        if let preResolved {
            resolved = preResolved
        } else {
            resolved = await checkServerAvailability(for: descriptor)
        }

        guard let resolved else {
            unavailableServerIDs.insert(descriptor.id)
            if !Task.isCancelled, isEffectivelyEnabled, starting[key]?.id == startID {
                emitStatus(
                    makeStatusInfo(
                        descriptor: descriptor,
                        workspaceRoot: workspace.rootURL,
                        executablePath: nil,
                        phase: .unavailable,
                        detail: nil
                    ),
                    for: key
                )
            }
            return nil
        }

        resolvedServerPaths[key] = resolved.executablePath

        let (eventStream, eventContinuation) = AsyncStream<TransportEvent>.makeStream()
        activeLaunchEventContinuations[launchID] = eventContinuation
        Task { [weak self] in
            for await event in eventStream {
                guard let self else { break }
                switch event {
                case .notification(let method, let params):
                    await self.handleNotification(method: method, params: params, key: key, launchID: launchID)
                case .exit(let status):
                    await self.handleServerExit(key: key, launchID: launchID, status: status)
                }
            }
            await self?.cleanupLaunchTracking(launchID: launchID)
        }

        let configSettings = descriptor.configurationSettings
        let effectiveEnvironment = LSPServerRegistry.mergedEnvironment(
            base: resolved.environment,
            defaults: descriptor.extraEnvironment
        )
        let transport = LSPTransport(
            executable: resolved.executablePath,
            arguments: resolved.arguments,
            environment: effectiveEnvironment,
            workingDirectory: workspace.rootURL,
            onNotification: { method, params in
                eventContinuation.yield(.notification(method: method, params: params))
            },
            onServerRequest: { method, params in
                LSPTransport.defaultServerRequestResponse(
                    method: method,
                    params: params,
                    configurationSettings: configSettings
                )
            },
            onExit: { status in
                eventContinuation.yield(.exit(status: status))
                eventContinuation.finish()
            }
        )

        guard !Task.isCancelled else {
            intentionallyShutDownLaunchIDs.insert(launchID)
            activeLaunchEventContinuations.removeValue(forKey: launchID)?.finish()
            return nil
        }
        do {
            try await transport.start()
        } catch {
            intentionallyShutDownLaunchIDs.insert(launchID)
            activeLaunchEventContinuations.removeValue(forKey: launchID)?.finish()
            if !Task.isCancelled, isEffectivelyEnabled, starting[key]?.id == startID {
                let stderr = await transport.recentStderr()
                let errInfo = Self.formatError(
                    stderr: stderr,
                    recentError: recentErrorDetails[key],
                    fallbackMessage: error.localizedDescription
                )
                emitStatus(
                    makeStatusInfo(
                        descriptor: descriptor,
                        workspaceRoot: workspace.rootURL,
                        executablePath: resolved.executablePath,
                        phase: .error(errInfo.message),
                        detail: errInfo.detail
                    ),
                    for: key
                )
            }
            return nil
        }

        guard !Task.isCancelled else {
            intentionallyShutDownLaunchIDs.insert(launchID)
            activeLaunchEventContinuations.removeValue(forKey: launchID)?.finish()
            await transport.shutdown()
            return nil
        }

        let initParams = Self.buildInitializeParams(descriptor: descriptor, workspace: workspace)
        do {
            let initResult = try await transport.request(
                method: "initialize",
                params: initParams,
                timeout: .seconds(15)
            )
            guard !Task.isCancelled else {
                intentionallyShutDownLaunchIDs.insert(launchID)
                activeLaunchEventContinuations.removeValue(forKey: launchID)?.finish()
                await transport.shutdown()
                return nil
            }
            let capabilities = LSPServerCapabilities.parse(from: initResult)
            try await transport.notify(method: "initialized", params: .object([:]))
            return ServerInstance(
                key: key,
                launchID: launchID,
                descriptor: descriptor,
                workspace: workspace,
                executablePath: resolved.executablePath,
                transport: transport,
                capabilities: capabilities,
                lastActivity: .now,
                openDocuments: [:]
            )
        } catch {
            intentionallyShutDownLaunchIDs.insert(launchID)
            await transport.shutdown()
            var stderr = await transport.recentStderr()
            if stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? await Task.sleep(for: .milliseconds(20))
                stderr = await transport.recentStderr()
            }
            activeLaunchEventContinuations.removeValue(forKey: launchID)?.finish()
            if !Task.isCancelled, isEffectivelyEnabled, starting[key]?.id == startID {
                let errInfo = Self.formatError(
                    stderr: stderr,
                    recentError: recentErrorDetails[key],
                    fallbackMessage: error.localizedDescription
                )
                emitStatus(
                    makeStatusInfo(
                        descriptor: descriptor,
                        workspaceRoot: workspace.rootURL,
                        executablePath: resolved.executablePath,
                        phase: .error(errInfo.message),
                        detail: errInfo.detail
                    ),
                    for: key
                )
            }
            return nil
        }
    }

    private static func buildInitializeParams(
        descriptor: LSPServerDescriptor,
        workspace: LSPWorkspaceContext
    ) -> JSONValue {
        let rootURI = LSPURI.uri(from: workspace.rootURL)
        let folders: [JSONValue] = workspace.workspaceFolders.map { folder in
            .object([
                "uri": .string(LSPURI.uri(from: folder)),
                "name": .string(folder.lastPathComponent),
            ])
        }

        var params: [String: JSONValue] = [
            "processId": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": .object([
                "name": .string("DiffCode"),
                "version": .string("1.0"),
            ]),
            "rootPath": .string(workspace.rootURL.path),
            "rootUri": .string(rootURI),
            "workspaceFolders": .array(folders),
            "capabilities": .object([
                "general": .object([
                    "positionEncodings": .array([.string("utf-16")]),
                ]),
                "window": .object([
                    "workDoneProgress": .bool(true),
                ]),
                "workspace": .object([
                    "workspaceFolders": .bool(true),
                    "configuration": .bool(true),
                    "didChangeWatchedFiles": .object([
                        "dynamicRegistration": .bool(true),
                    ]),
                ]),
                "textDocument": .object([
                    "synchronization": .object([
                        "dynamicRegistration": .bool(false),
                        "willSave": .bool(false),
                        "willSaveWaitUntil": .bool(false),
                        "didSave": .bool(true),
                    ]),
                    "definition": .object([
                        "dynamicRegistration": .bool(false),
                        "linkSupport": .bool(true),
                    ]),
                    "typeDefinition": .object([
                        "dynamicRegistration": .bool(false),
                        "linkSupport": .bool(true),
                    ]),
                    "implementation": .object([
                        "dynamicRegistration": .bool(false),
                        "linkSupport": .bool(true),
                    ]),
                    "references": .object([
                        "dynamicRegistration": .bool(false),
                    ]),
                    "documentHighlight": .object([
                        "dynamicRegistration": .bool(false),
                    ]),
                    "semanticTokens": .object([
                        "dynamicRegistration": .bool(false),
                        "requests": .object([
                            "range": .bool(false),
                            "full": .bool(true),
                        ]),
                        "tokenTypes": .array(LSPSemanticTokensLegend.clientTokenTypes.map { .string($0) }),
                        "tokenModifiers": .array(LSPSemanticTokensLegend.clientTokenModifiers.map { .string($0) }),
                        "formats": .array([.string("relative")]),
                        "overlappingTokenSupport": .bool(false),
                        "multilineTokenSupport": .bool(false),
                    ]),
                ]),
            ]),
        ]

        if let initOptions = descriptor.initializationOptions {
            params["initializationOptions"] = initOptions
        }

        return .object(params)
    }

    // MARK: - Status, Progress & Exit Helpers

    private func resolveDescriptor(forFileURL fileURL: URL, language: LanguageSpec?) -> LSPServerDescriptor? {
        if let language, let desc = LSPServerRegistry.descriptor(for: language) {
            return desc
        }
        let detected = LanguageSpec.detect(path: fileURL.path)
        if let desc = LSPServerRegistry.descriptor(for: detected) {
            return desc
        }
        let langID = LSPServerRegistry.languageID(for: fileURL, language: language)
        return LSPServerRegistry.descriptor(forLanguageID: langID)
    }

    private func checkServerAvailability(for descriptor: LSPServerDescriptor) async -> LSPResolvedServer? {
        if let override = serverOverrides[descriptor.id] {
            return override
        }
        if unavailableServerIDs.contains(descriptor.id) {
            return nil
        }
        if let cached = resolvedServerCache[descriptor.id] {
            return cached
        }
        let resolver = serverResolver
        let resolved = await Task.detached(priority: .userInitiated) {
            if let resolver {
                return resolver(descriptor)
            }
            return LSPServerRegistry.resolveServer(for: descriptor)
        }.value
        if let resolved {
            resolvedServerCache[descriptor.id] = resolved
        }
        return resolved
    }

    private func removeStatusContinuation(id: UUID) {
        statusContinuations.removeValue(forKey: id)
    }

    private func cleanupLaunchTracking(launchID: UUID) {
        intentionallyShutDownLaunchIDs.remove(launchID)
        activeLaunchEventContinuations.removeValue(forKey: launchID)
    }

    private func emitStatus(_ info: LSPStatusInfo, for key: ServerKey) {
        serverStatuses[key] = info
        for continuation in statusContinuations.values {
            continuation.yield(info)
        }
    }

    private func clearTransientState(for key: ServerKey, keepStatus: Bool) {
        activeProgresses.removeValue(forKey: key)
        recentErrorDetails.removeValue(forKey: key)
        resolvedServerPaths.removeValue(forKey: key)
        launchDescriptors.removeValue(forKey: key)
        launchWorkspaces.removeValue(forKey: key)
        if !keepStatus {
            serverStatuses.removeValue(forKey: key)
        }
    }

    private static func resolveServerName(executablePath: String?, descriptor: LSPServerDescriptor) -> String {
        if let executablePath, !executablePath.isEmpty {
            let name = URL(fileURLWithPath: executablePath).lastPathComponent
            if !name.isEmpty {
                return name
            }
        }
        return descriptor.candidates.first?.executableName ?? descriptor.id
    }

    private func makeStatusInfo(
        descriptor: LSPServerDescriptor,
        workspaceRoot: URL,
        executablePath: String?,
        phase: LSPServerPhase,
        detail: String?
    ) -> LSPStatusInfo {
        LSPStatusInfo(
            serverID: descriptor.id,
            serverName: Self.resolveServerName(executablePath: executablePath, descriptor: descriptor),
            workspaceRoot: workspaceRoot,
            executablePath: executablePath,
            phase: phase,
            detail: detail
        )
    }

    private static func formatError(
        stderr: String,
        recentError: String?,
        fallbackMessage: String
    ) -> (message: String, detail: String?) {
        let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRecent = recentError?.trimmingCharacters(in: .whitespacesAndNewlines)

        var detailParts: [String] = []
        if let trimmedRecent, !trimmedRecent.isEmpty {
            detailParts.append(trimmedRecent)
        }
        if !trimmedStderr.isEmpty, trimmedRecent != trimmedStderr {
            detailParts.append(trimmedStderr)
        }
        let detail = detailParts.isEmpty ? fallbackMessage : detailParts.joined(separator: "\n")

        let messageSource = !trimmedStderr.isEmpty
            ? trimmedStderr
            : (trimmedRecent?.isEmpty == false ? trimmedRecent! : fallbackMessage)
        let firstLine = messageSource
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? fallbackMessage

        return (message: firstLine, detail: detail)
    }

    private func handleNotification(
        method: String,
        params: JSONValue?,
        key: ServerKey,
        launchID: UUID
    ) {
        let isStartingThis = starting[key]?.launchID == launchID
        let runningInstance = servers[key]
        let isRunningThis = runningInstance?.launchID == launchID
        guard isStartingThis || isRunningThis else { return }

        guard let descriptor = runningInstance?.descriptor ?? launchDescriptors[key],
              let workspace = runningInstance?.workspace ?? launchWorkspaces[key] else {
            return
        }
        let executablePath = runningInstance?.executablePath ?? resolvedServerPaths[key]

        switch method {
        case "$/progress":
            guard let token = LSPJSONRPCID.from(params?["token"]),
                  let value = params?["value"],
                  let kind = value["kind"]?.stringValue else {
                return
            }

            var entries = activeProgresses[key] ?? []
            switch kind {
            case "begin":
                let title = value["title"]?.stringValue ?? ""
                let message = value["message"]?.stringValue
                let percentage = value["percentage"]?.intValue
                entries.removeAll { $0.token == token }
                entries.append(ProgressEntry(token: token, title: title, message: message, percentage: percentage))
                activeProgresses[key] = entries

            case "report":
                if let idx = entries.firstIndex(where: { $0.token == token }) {
                    var entry = entries.remove(at: idx)
                    if let message = value["message"]?.stringValue {
                        entry.message = message
                    }
                    if let percentage = value["percentage"]?.intValue {
                        entry.percentage = percentage
                    }
                    entries.append(entry)
                    activeProgresses[key] = entries
                } else if let title = value["title"]?.stringValue {
                    entries.append(
                        ProgressEntry(
                            token: token,
                            title: title,
                            message: value["message"]?.stringValue,
                            percentage: value["percentage"]?.intValue
                        )
                    )
                    activeProgresses[key] = entries
                } else {
                    return
                }

            case "end":
                entries.removeAll { $0.token == token }
                if entries.isEmpty {
                    activeProgresses.removeValue(forKey: key)
                } else {
                    activeProgresses[key] = entries
                }

            default:
                return
            }

            let nextPhase: LSPServerPhase
            if let latest = activeProgresses[key]?.last {
                nextPhase = .indexing(title: latest.title, message: latest.message, percentage: latest.percentage)
            } else if isRunningThis {
                nextPhase = .ready
            } else {
                nextPhase = .starting
            }
            emitStatus(
                makeStatusInfo(
                    descriptor: descriptor,
                    workspaceRoot: workspace.rootURL,
                    executablePath: executablePath,
                    phase: nextPhase,
                    detail: recentErrorDetails[key]
                ),
                for: key
            )

        case "window/showMessage":
            guard params?["type"]?.intValue == 1,
                  let message = params?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !message.isEmpty else {
                return
            }
            recentErrorDetails[key] = message
            if let current = serverStatuses[key] {
                let updated = LSPStatusInfo(
                    serverID: current.serverID,
                    serverName: current.serverName,
                    workspaceRoot: current.workspaceRoot,
                    executablePath: current.executablePath,
                    phase: current.phase,
                    detail: message
                )
                if updated != current {
                    emitStatus(updated, for: key)
                }
            }

        default:
            break
        }
    }

    private func handleServerExit(key: ServerKey, launchID: UUID, status: Int32) async {
        if intentionallyShutDownLaunchIDs.remove(launchID) != nil {
            return
        }
        if starting[key]?.launchID == launchID {
            return
        }
        guard let instance = servers[key], instance.launchID == launchID else {
            return
        }

        var stderr = await instance.transport.recentStderr()
        if stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
            stderr = await instance.transport.recentStderr()
        }

        if intentionallyShutDownLaunchIDs.remove(launchID) != nil {
            return
        }
        guard servers[key]?.launchID == launchID, isEffectivelyEnabled else {
            return
        }

        evictServer(key: key)
        activeProgresses.removeValue(forKey: key)

        let fallback = "LSP server exited unexpectedly (status \(status))"
        let errInfo = Self.formatError(
            stderr: stderr,
            recentError: recentErrorDetails[key],
            fallbackMessage: fallback
        )
        emitStatus(
            makeStatusInfo(
                descriptor: instance.descriptor,
                workspaceRoot: instance.workspace.rootURL,
                executablePath: instance.executablePath,
                phase: .error(errInfo.message),
                detail: errInfo.detail
            ),
            for: key
        )
    }

    private func evictServer(key: ServerKey) {
        if let removed = servers.removeValue(forKey: key) {
            activeLaunchEventContinuations.removeValue(forKey: removed.launchID)?.finish()
        }
        documentToServer = documentToServer.filter { $0.value != key }
        if servers.isEmpty {
            reaperTask?.cancel()
            reaperTask = nil
        }
    }

    private func ensureReaperRunning() {
        guard reaperTask == nil, !servers.isEmpty, let idleTimeout else { return }
        let checkInterval = Self.reaperInterval(for: idleTimeout)
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                guard !Task.isCancelled, let self else { break }
                let stillHasServers = await self.reapIdleServers()
                if !stillHasServers { break }
            }
        }
    }

    private static func reaperInterval(for idleTimeout: Duration) -> Duration {
        let half = idleTimeout / 2
        let maxInterval: Duration = .seconds(30)
        let minInterval: Duration = .milliseconds(50)
        if half > maxInterval { return maxInterval }
        if half < minInterval { return minInterval }
        return half
    }

    private func reapIdleServers() async -> Bool {
        guard let idleTimeout else {
            reaperTask = nil
            return false
        }
        let now = ContinuousClock.now
        var toShutdown: [ServerInstance] = []
        for (key, instance) in servers {
            let hasPinnedDocument = instance.openDocuments.values.contains(where: \.isPinned)
            if !hasPinnedDocument, now - instance.lastActivity >= idleTimeout {
                toShutdown.append(instance)
                intentionallyShutDownLaunchIDs.insert(instance.launchID)
                evictServer(key: key)
                clearTransientState(for: key, keepStatus: false)
            }
        }
        for instance in toShutdown {
            await instance.transport.shutdown()
        }
        if servers.isEmpty {
            reaperTask = nil
            return false
        }
        return true
    }
}
