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

    private static func isRegularFileOnDisk(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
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
    func syncLSPForCurrentDocument() {
        container?.canvas.isLSPEnabled = isCurrentDocumentLSPEnabled

        guard isCurrentDocumentLSPSyncEnabled, let request, let doc = document else {
            closeLSPDocument()
            return
        }

        let fileURL = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = request.lspRepoRoot.map { LSPURI.canonicalFileURL($0) }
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
        guard isCurrentDocumentLSPSyncEnabled, let request else { return }
        let canonical = LSPURI.canonicalFileURL(request.fileURL)
        if lspDocument?.fileURL != canonical {
            syncLSPForCurrentDocument()
        }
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
