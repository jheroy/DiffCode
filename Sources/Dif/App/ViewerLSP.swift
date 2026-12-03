import AppKit

/// Tracks the live document currently synchronized with `LSPManager`.
struct ActiveLSPDocument: Equatable {
    let fileURL: URL
    let language: LanguageSpec
    let repoRoot: URL?
    var version: Int

    static func == (lhs: ActiveLSPDocument, rhs: ActiveLSPDocument) -> Bool {
        lhs.fileURL == rhs.fileURL
            && lhs.language === rhs.language
            && lhs.repoRoot == rhs.repoRoot
            && lhs.version == rhs.version
    }
}

/// Coalesced latest pending LSP document synchronization operation (prevents unbounded Task chains).
struct PendingLSPSyncOp {
    enum Kind {
        case open
        case change
        case save(hadPendingChange: Bool)
    }

    let kind: Kind
    let fileURL: URL
    let text: String
    let version: Int
    let language: LanguageSpec
    let repoRoot: URL?
    weak var doc: DiffDocument?
}

/// Async LSP document synchronization and semantic highlighting overlay for `ViewerModel`.
///
/// Only active on live workspace files (single-file / external read-only browsing and working-tree
/// right pane) and gated on `AppEnvironment.hasLSP`. Historical commit diffs and the HEAD left pane
/// never attach to LSP.
///
/// Document lifecycle notifications (`didClose`, `didOpen`, `didChange`, `didSave`) run inside a
/// single bounded serial drain loop (`lspLifecycleTask`) with latest-wins coalescing for sync ops,
/// preventing unbounded chained Tasks during rapid file switching or typing bursts while ensuring
/// every active document receives `didOpen` before trailing `didChange`/`didSave`.
extension ViewerModel {
    /// Debounce delay after keystrokes before sending `didChange` and refreshing semantic tokens.
    static let lspChangeDelay: TimeInterval = 0.18

    /// Whether the currently displayed document is eligible for LSP navigation (`⌘+Click` / context menu).
    /// Active for live workspace files, and for historical commit diffs whose file still exists on disk
    /// (resolved read-only against the working tree without overwriting LSP's open document state).
    var isCurrentDocumentLSPEnabled: Bool {
        guard AppEnvironment.hasLSP,
              let request,
              let doc = document,
              case .text = doc.content,
              LSPServerRegistry.descriptor(for: doc.language) != nil else {
            return false
        }
        if request.isLiveFile { return true }
        return request.isCommitDiff && request.kind != .deleted && Self.isRegularFileOnDisk(request.fileURL)
    }

    /// Whether `ViewerModel` should synchronize `doc.right` text and semantic tokens with `LSPManager`.
    /// Strictly limited to live workspace files so historical snapshots never overwrite working-tree buffers.
    var isCurrentDocumentLSPSyncEnabled: Bool {
        isCurrentDocumentLSPEnabled && (request?.isLiveFile == true)
    }

    /// Whether the footer bar should display an LSP status badge for the current document.
    var shouldShowLSPStatusInFooter: Bool {
        AppEnvironment.hasLSP && isCurrentDocumentLSPEnabled && lspStatus != nil
    }

    private static func isRegularFileOnDisk(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    static func expectedLSPKey(
        forFileURL fileURL: URL,
        language: LanguageSpec?,
        repoRoot: URL?
    ) -> (serverID: String, workspaceRootPath: String)? {
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        let canonicalRepo = repoRoot.map { LSPURI.canonicalFileURL($0) }
        let detected = language ?? LanguageSpec.detect(path: canonicalFile.path)
        guard let descriptor = LSPServerRegistry.descriptor(for: detected)
            ?? LSPServerRegistry.descriptor(forLanguageID: LSPServerRegistry.languageID(for: canonicalFile, language: detected)) else {
            return nil
        }
        let workspace = LSPWorkspaceResolver.resolve(fileURL: canonicalFile, descriptor: descriptor, repoRoot: canonicalRepo)
        return (descriptor.id, LSPURI.canonicalFileURL(workspace.rootURL).path)
    }

    func startLSPStatusSubscriptionIfNeeded() {
        guard lspStatusTask == nil else { return }
        restartLSPStatusSubscription()
    }

    func restartLSPStatusSubscription() {
        lspStatusTask?.cancel()
        let manager = lspManager
        lspStatusTask = Task { @MainActor [weak self] in
            let stream = await manager.statusUpdates()
            guard !Task.isCancelled else { return }
            if let self,
               self.lspManager === manager,
               self.lspStatus == nil,
               let req = self.request,
               self.lspExpectedKey != nil {
                let fileURL = LSPURI.canonicalFileURL(req.fileURL)
                let repoRoot = req.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
                let lang = self.document?.language ?? LanguageSpec.detect(path: req.path)
                if let snapshot = await manager.status(forFileURL: fileURL, language: lang, repoRoot: repoRoot) {
                    self.applyIncomingLSPStatus(snapshot)
                }
            }
            for await info in stream {
                guard !Task.isCancelled, let self, self.lspManager === manager else { break }
                self.applyIncomingLSPStatus(info)
            }
        }
    }

    func applyIncomingLSPStatus(_ info: LSPStatusInfo) {
        guard let expected = lspExpectedKey else { return }
        let normalizedRoot = LSPURI.canonicalFileURL(info.workspaceRoot).path
        guard info.serverID == expected.serverID,
              normalizedRoot == expected.workspaceRootPath else {
            return
        }
        if lspStatus != info {
            lspStatus = info
        }
    }

    private func updateExpectedLSPKey(_ nextKey: (serverID: String, workspaceRootPath: String)?) {
        if lspExpectedKey?.serverID != nextKey?.serverID
            || lspExpectedKey?.workspaceRootPath != nextKey?.workspaceRootPath {
            lspStatus = nil
        }
        lspExpectedKey = nextKey
    }

    private func seedInitialLSPStatusIfNeeded(
        forFileURL fileURL: URL,
        language: LanguageSpec,
        repoRoot: URL?
    ) {
        guard lspStatus == nil else { return }
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        let canonicalRepo = repoRoot.map { LSPURI.canonicalFileURL($0) }
        guard let descriptor = LSPServerRegistry.descriptor(for: language)
            ?? LSPServerRegistry.descriptor(forLanguageID: LSPServerRegistry.languageID(for: canonicalFile, language: language)) else {
            return
        }
        let workspace = LSPWorkspaceResolver.resolve(fileURL: canonicalFile, descriptor: descriptor, repoRoot: canonicalRepo)
        let placeholder = LSPStatusInfo(
            serverID: descriptor.id,
            serverName: descriptor.candidates.first?.executableName ?? descriptor.id,
            workspaceRoot: workspace.rootURL,
            executablePath: nil,
            phase: .starting,
            detail: nil
        )
        applyIncomingLSPStatus(placeholder)
    }

    func cancelLSPPrewarmAndClearStatus() {
        lspPrewarmTask?.cancel()
        lspPrewarmTask = nil
        lspPrewarmTarget = nil
        lspRetryTask?.cancel()
        lspRetryTask = nil
        lspExpectedKey = nil
        lspStatus = nil
    }

    /// Starts prewarming the language server for `request` in parallel with `DiffLoader.load`.
    func prewarmLSP(for request: DiffRequest, language: LanguageSpec? = nil) {
        guard AppEnvironment.hasLSP else {
            cancelLSPPrewarmAndClearStatus()
            return
        }
        guard request.isLiveFile || (request.isCommitDiff && request.kind != .deleted && Self.isRegularFileOnDisk(request.fileURL)) else {
            cancelLSPPrewarmAndClearStatus()
            return
        }
        let fileURL = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = request.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
        let resolvedLang = language ?? LanguageSpec.detect(path: request.path)
        guard let expectedKey = Self.expectedLSPKey(forFileURL: fileURL, language: resolvedLang, repoRoot: repoRoot) else {
            cancelLSPPrewarmAndClearStatus()
            return
        }

        startLSPStatusSubscriptionIfNeeded()
        updateExpectedLSPKey(expectedKey)
        seedInitialLSPStatusIfNeeded(forFileURL: fileURL, language: resolvedLang, repoRoot: repoRoot)

        if let target = lspPrewarmTarget,
           lspPrewarmTask != nil,
           target.fileURL == fileURL,
           target.serverID == expectedKey.serverID,
           target.workspaceRootPath == expectedKey.workspaceRootPath {
            return
        }

        lspPrewarmTask?.cancel()
        lspRetryTask?.cancel()
        lspRetryTask = nil

        let manager = lspManager
        let target = (fileURL: fileURL, serverID: expectedKey.serverID, workspaceRootPath: expectedKey.workspaceRootPath)
        lspPrewarmTarget = target

        lspPrewarmTask = Task { @MainActor [weak self] in
            defer {
                if let self,
                   self.lspPrewarmTarget?.fileURL == target.fileURL,
                   self.lspPrewarmTarget?.serverID == target.serverID,
                   self.lspPrewarmTarget?.workspaceRootPath == target.workspaceRootPath {
                    self.lspPrewarmTarget = nil
                    self.lspPrewarmTask = nil
                }
            }
            if let current = await manager.status(forFileURL: fileURL, language: resolvedLang, repoRoot: repoRoot) {
                guard let self, !Task.isCancelled, self.lspManager === manager else { return }
                self.reconcileLSPStatus(current, forFileURL: fileURL)
            }
            guard !Task.isCancelled else { return }
            if let prewarmed = await manager.prewarmServer(forFileURL: fileURL, language: resolvedLang, repoRoot: repoRoot) {
                guard let self, !Task.isCancelled, self.lspManager === manager else { return }
                self.reconcileLSPStatus(prewarmed, forFileURL: fileURL)
            }
        }
    }

    private func reconcileLSPStatus(_ status: LSPStatusInfo, forFileURL fileURL: URL) {
        applyIncomingLSPStatus(status)
        if status.phase == .unavailable, lspDocument?.fileURL == fileURL {
            lspDocument = nil
        }
    }

    private func syncStatusAfterOpen(
        manager: LSPManager,
        fileURL: URL,
        language: LanguageSpec,
        repoRoot: URL?
    ) async {
        guard let postStatus = await manager.status(forFileURL: fileURL, language: language, repoRoot: repoRoot),
              lspManager === manager else {
            return
        }
        reconcileLSPStatus(postStatus, forFileURL: fileURL)
    }

    private func enqueueLSPClose(_ url: URL) {
        if pendingLSPSyncOp?.fileURL == url {
            pendingLSPSyncOp = nil
        }
        if !pendingLSPCloseURLs.contains(url) {
            pendingLSPCloseURLs.append(url)
        }
        ensureLSPLifecycleDrainRunning()
    }

    private func enqueueLSPSync(_ op: PendingLSPSyncOp) {
        pendingLSPCloseURLs.removeAll { $0 == op.fileURL }
        pendingLSPSyncOp = op
        ensureLSPLifecycleDrainRunning()
    }

    @discardableResult
    private func ensureLSPLifecycleDrainRunning() -> Task<Void, Never> {
        if let existing = lspLifecycleTask {
            return existing
        }
        let manager = lspManager
        let task = Task { @MainActor [weak self] in
            defer { self?.lspLifecycleTask = nil }
            while let self {
                if !self.pendingLSPCloseURLs.isEmpty {
                    let closeURL = self.pendingLSPCloseURLs.removeFirst()
                    await manager.didClose(fileURL: closeURL)
                    continue
                }
                guard let op = self.pendingLSPSyncOp else { break }
                self.pendingLSPSyncOp = nil

                guard let doc = op.doc,
                      self.lspDocument?.fileURL == op.fileURL,
                      self.document === doc else {
                    continue
                }

                switch op.kind {
                case .open:
                    await manager.didOpen(
                        fileURL: op.fileURL,
                        text: op.text,
                        version: op.version,
                        language: op.language,
                        repoRoot: op.repoRoot
                    )
                    await self.syncStatusAfterOpen(
                        manager: manager,
                        fileURL: op.fileURL,
                        language: op.language,
                        repoRoot: op.repoRoot
                    )
                case .change:
                    let uri = LSPURI.uri(from: op.fileURL)
                    let session = await manager.openSession(forURI: uri)
                    guard self.lspDocument?.fileURL == op.fileURL, self.document === doc else { continue }
                    if session == nil {
                        await manager.didOpen(
                            fileURL: op.fileURL,
                            text: op.text,
                            version: op.version,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                        await self.syncStatusAfterOpen(
                            manager: manager,
                            fileURL: op.fileURL,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                    } else {
                        await manager.didChange(
                            fileURL: op.fileURL,
                            version: op.version,
                            text: op.text,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                    }
                case .save(let hadPendingChange):
                    let uri = LSPURI.uri(from: op.fileURL)
                    let session = await manager.openSession(forURI: uri)
                    guard self.lspDocument?.fileURL == op.fileURL, self.document === doc else { continue }
                    if session == nil {
                        await manager.didOpen(
                            fileURL: op.fileURL,
                            text: op.text,
                            version: op.version,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                        await self.syncStatusAfterOpen(
                            manager: manager,
                            fileURL: op.fileURL,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                    } else if hadPendingChange {
                        await manager.didChange(
                            fileURL: op.fileURL,
                            version: op.version,
                            text: op.text,
                            language: op.language,
                            repoRoot: op.repoRoot
                        )
                    }
                    guard self.lspDocument?.fileURL == op.fileURL, self.document === doc else { continue }
                    await manager.didSave(
                        fileURL: op.fileURL,
                        text: op.text,
                        language: op.language,
                        repoRoot: op.repoRoot
                    )
                }
            }
        }
        lspLifecycleTask = task
        return task
    }

    private func scheduleSemanticTokensRefresh(for fileURL: URL, doc: DiffDocument, generation: UInt64) {
        let manager = lspManager
        lspTask?.cancel()
        lspTask = Task { @MainActor [weak self, weak doc] in
            defer {
                if let self, self.lspGeneration == generation {
                    self.lspTask = nil
                }
            }
            if let lifecycle = self?.lspLifecycleTask {
                await lifecycle.value
            }
            guard let self, let doc, !Task.isCancelled, self.lspGeneration == generation, self.document === doc else { return }
            guard let tokens = await manager.semanticTokens(fileURL: fileURL) else { return }
            guard !Task.isCancelled, self.lspGeneration == generation, self.document === doc else { return }
            let changed = doc.right.applySemanticTokens(tokens)
            if !changed.isEmpty {
                self.container?.canvas.invalidateSyntax(side: .right, lines: changed)
            }
        }
    }

    /// Synchronizes LSP document state whenever a new document is applied in the viewer.
    func syncLSPForCurrentDocument(prewarm: Bool = true) {
        container?.canvas.isLSPEnabled = isCurrentDocumentLSPEnabled

        guard AppEnvironment.hasLSP, isCurrentDocumentLSPEnabled, let request, let doc = document else {
            closeLSPDocument()
            cancelLSPPrewarmAndClearStatus()
            return
        }

        let fileURL = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = request.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
        let expectedKey = Self.expectedLSPKey(forFileURL: fileURL, language: doc.language, repoRoot: repoRoot)
        startLSPStatusSubscriptionIfNeeded()
        updateExpectedLSPKey(expectedKey)
        seedInitialLSPStatusIfNeeded(forFileURL: fileURL, language: doc.language, repoRoot: repoRoot)

        guard isCurrentDocumentLSPSyncEnabled else {
            closeLSPDocument()
            if prewarm {
                prewarmLSP(for: request, language: doc.language)
            }
            return
        }

        if prewarm {
            prewarmLSP(for: request, language: doc.language)
        }

        let previousURL = lspDocument.flatMap { $0.fileURL != fileURL ? $0.fileURL : nil }

        lspDebounceTimer?.invalidate()
        lspDebounceTimer = nil
        lspTask?.cancel()
        lspGeneration &+= 1
        let gen = lspGeneration

        let nextVersion: Int
        if let previous = lspDocument, previous.fileURL == fileURL {
            nextVersion = previous.version + 1
        } else {
            nextVersion = 1
        }

        let active = ActiveLSPDocument(fileURL: fileURL, language: doc.language, repoRoot: repoRoot, version: nextVersion)
        lspDocument = active
        let text = doc.right.lines.joined(separator: "\n")

        if let oldURL = previousURL {
            enqueueLSPClose(oldURL)
        }
        enqueueLSPSync(PendingLSPSyncOp(
            kind: .open,
            fileURL: fileURL,
            text: text,
            version: nextVersion,
            language: doc.language,
            repoRoot: repoRoot,
            doc: doc
        ))
        scheduleSemanticTokensRefresh(for: fileURL, doc: doc, generation: gen)
    }

    /// Re-verifies LSP canvas flag & active document sync on same-file early returns in `ViewerModel.open`.
    func ensureLSPSyncedAfterEarlyReturn() {
        container?.canvas.isLSPEnabled = isCurrentDocumentLSPEnabled
        startLSPStatusSubscriptionIfNeeded()

        guard AppEnvironment.hasLSP, isCurrentDocumentLSPEnabled, let request, let doc = document else {
            closeLSPDocument()
            cancelLSPPrewarmAndClearStatus()
            return
        }

        let canonical = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = request.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
        let expectedKey = Self.expectedLSPKey(forFileURL: canonical, language: doc.language, repoRoot: repoRoot)
        updateExpectedLSPKey(expectedKey)

        if isCurrentDocumentLSPSyncEnabled {
            if lspDocument?.fileURL != canonical, lspStatus?.phase != .unavailable {
                syncLSPForCurrentDocument()
                return
            }
            guard lspLifecycleTask == nil else { return }
            let manager = lspManager
            let expectedRequest = request
            let expectedDoc = doc
            let uri = LSPURI.uri(from: canonical)
            Task { @MainActor [weak self] in
                let session = await manager.openSession(forURI: uri)
                let managerStatus = await manager.status(forFileURL: canonical, language: doc.language, repoRoot: repoRoot)
                guard let self,
                      self.lspManager === manager,
                      self.request == expectedRequest,
                      self.document === expectedDoc,
                      self.isCurrentDocumentLSPSyncEnabled,
                      self.lspLifecycleTask == nil else {
                    return
                }
                if let managerStatus, self.lspStatus == nil {
                    self.reconcileLSPStatus(managerStatus, forFileURL: canonical)
                }
                if self.lspStatus?.phase == .unavailable {
                    if self.lspDocument?.fileURL == canonical {
                        self.lspDocument = nil
                    }
                    return
                }
                let hasErrorPhase: Bool
                if case .error = self.lspStatus?.phase {
                    hasErrorPhase = true
                } else {
                    hasErrorPhase = false
                }
                if session == nil || self.lspStatus == nil || hasErrorPhase {
                    self.syncLSPForCurrentDocument()
                }
            }
        } else {
            let needsPrewarm: Bool
            if lspStatus == nil {
                needsPrewarm = true
            } else if case .error = lspStatus?.phase {
                needsPrewarm = true
            } else {
                needsPrewarm = false
            }
            if needsPrewarm {
                prewarmLSP(for: request, language: doc.language)
            }
        }
    }

    /// Restarts the workspace LSP server for the current document and resynchronizes live files.
    @discardableResult
    func retryLSPConnection() -> Task<Void, Never>? {
        guard AppEnvironment.hasLSP, isCurrentDocumentLSPEnabled, let request, let doc = document else {
            return nil
        }
        startLSPStatusSubscriptionIfNeeded()
        let fileURL = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = request.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
        let expectedKey = Self.expectedLSPKey(forFileURL: fileURL, language: doc.language, repoRoot: repoRoot)
        updateExpectedLSPKey(expectedKey)
        if let existing = lspStatus,
           existing.serverID == expectedKey?.serverID,
           LSPURI.canonicalFileURL(existing.workspaceRoot).path == expectedKey?.workspaceRootPath {
            lspStatus = LSPStatusInfo(
                serverID: existing.serverID,
                serverName: existing.serverName,
                workspaceRoot: existing.workspaceRoot,
                executablePath: existing.executablePath,
                phase: .starting,
                detail: nil
            )
        } else {
            seedInitialLSPStatusIfNeeded(forFileURL: fileURL, language: doc.language, repoRoot: repoRoot)
        }

        lspPrewarmTask?.cancel()
        lspPrewarmTask = nil
        lspPrewarmTarget = nil
        lspRetryTask?.cancel()

        let manager = lspManager
        let expectedRequest = request
        let task = Task { @MainActor [weak self] in
            let restarted = await manager.restartServer(
                forFileURL: fileURL,
                language: doc.language,
                repoRoot: repoRoot
            )
            guard let self,
                  !Task.isCancelled,
                  self.lspManager === manager,
                  self.request == expectedRequest,
                  self.document === doc else {
                return
            }
            if let restarted {
                self.reconcileLSPStatus(restarted, forFileURL: fileURL)
            }
            if restarted?.phase == .unavailable {
                return
            }
            if self.isCurrentDocumentLSPSyncEnabled {
                self.syncLSPForCurrentDocument(prewarm: false)
                await self.lspTask?.value
            }
        }
        lspRetryTask = task
        return task
    }

    /// Closes any active LSP document and cancels pending semantic token fetches.
    func closeLSPDocument() {
        lspDebounceTimer?.invalidate()
        lspDebounceTimer = nil
        lspTask?.cancel()
        lspTask = nil
        lspGeneration &+= 1
        pendingLSPSyncOp = nil
        if let active = lspDocument {
            lspDocument = nil
            enqueueLSPClose(active.fileURL)
        }
    }

    /// Schedules a debounced `didChange` + `semanticTokens` refresh after an edit.
    func scheduleLSPChange() {
        guard AppEnvironment.hasLSP, lspDocument != nil, document != nil else { return }
        lspDebounceTimer?.invalidate()
        let timer = Timer(timeInterval: Self.lspChangeDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lspDebounceTimer = nil
                if self.editor?.marked != nil {
                    self.scheduleLSPChange()
                    return
                }
                self.pushLSPChangeAndRefreshTokens()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lspDebounceTimer = timer
    }

    /// Immediately flushes any pending debounced `didChange` notification (e.g. before `definition`),
    /// reopening the document if its LSP session is missing.
    func flushLSPChangeIfNeeded() async {
        if lspDebounceTimer == nil {
            await lspLifecycleTask?.value
            return
        }
        lspDebounceTimer?.invalidate()
        lspDebounceTimer = nil
        guard var active = lspDocument, let doc = document, case .text = doc.content else {
            await lspLifecycleTask?.value
            return
        }
        active.version += 1
        lspDocument = active
        lspTask?.cancel()
        lspTask = nil
        let text = doc.right.lines.joined(separator: "\n")
        enqueueLSPSync(PendingLSPSyncOp(
            kind: .change,
            fileURL: active.fileURL,
            text: text,
            version: active.version,
            language: active.language,
            repoRoot: active.repoRoot,
            doc: doc
        ))
        await lspLifecycleTask?.value
    }

    /// Ensures the active document is open and synchronized in `LSPManager` before querying `definition` / `references`.
    /// Self-heals if the server restarted, was idle-reaped, or an earlier open did not complete.
    @discardableResult
    func ensureLSPDocumentSynced() async -> ActiveLSPDocument? {
        guard isCurrentDocumentLSPSyncEnabled else { return nil }
        if lspDocument == nil {
            syncLSPForCurrentDocument()
        }
        await flushLSPChangeIfNeeded()
        guard let active = lspDocument, let doc = document, case .text = doc.content else { return nil }
        let fileURL = active.fileURL
        let uri = LSPURI.uri(from: fileURL)
        if await lspManager.openSession(forURI: uri) == nil {
            guard var current = lspDocument, current.fileURL == fileURL, document === doc else { return nil }
            current.version += 1
            lspDocument = current
            let text = doc.right.lines.joined(separator: "\n")
            enqueueLSPSync(PendingLSPSyncOp(
                kind: .open,
                fileURL: fileURL,
                text: text,
                version: current.version,
                language: current.language,
                repoRoot: current.repoRoot,
                doc: doc
            ))
            await lspLifecycleTask?.value
        }
        guard lspDocument?.fileURL == fileURL, document === doc else { return nil }
        return lspDocument
    }

    /// Notifies LSP that the active document was saved to disk, flushing any pending change first.
    func notifyLSPSaved() {
        guard AppEnvironment.hasLSP, let active = lspDocument, let doc = document, case .text = doc.content else { return }
        let hadPendingChange = lspDebounceTimer != nil
        lspDebounceTimer?.invalidate()
        lspDebounceTimer = nil

        var updated = active
        if hadPendingChange {
            updated.version += 1
            lspDocument = updated
        }
        lspTask?.cancel()
        lspGeneration &+= 1
        let gen = lspGeneration
        let text = doc.right.lines.joined(separator: "\n")

        enqueueLSPSync(PendingLSPSyncOp(
            kind: .save(hadPendingChange: hadPendingChange),
            fileURL: updated.fileURL,
            text: text,
            version: updated.version,
            language: updated.language,
            repoRoot: updated.repoRoot,
            doc: doc
        ))
        scheduleSemanticTokensRefresh(for: updated.fileURL, doc: doc, generation: gen)
    }

    private func pushLSPChangeAndRefreshTokens() {
        guard AppEnvironment.hasLSP, var active = lspDocument, let doc = document, case .text = doc.content else { return }
        active.version += 1
        lspDocument = active
        lspTask?.cancel()
        lspGeneration &+= 1
        let gen = lspGeneration
        let text = doc.right.lines.joined(separator: "\n")

        enqueueLSPSync(PendingLSPSyncOp(
            kind: .change,
            fileURL: active.fileURL,
            text: text,
            version: active.version,
            language: active.language,
            repoRoot: active.repoRoot,
            doc: doc
        ))
        scheduleSemanticTokensRefresh(for: active.fileURL, doc: doc, generation: gen)
    }
}
