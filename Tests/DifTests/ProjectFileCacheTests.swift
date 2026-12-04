import AppKit
import XCTest
@testable import DifKit

final class ProjectFileCacheTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func runGit(_ arguments: [String], in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-c", "user.name=Dif Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = dir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @MainActor
    private func withIsolatedStore(
        storageFile: URL,
        _ body: @MainActor (AppStore, CodeScrollContainer) async throws -> Void
    ) async throws {
        let store = AppStore.shared
        let prevStorage = store.fileCacheStorage
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevExternal = store.externalRequest
        let prevRecent = store.recent
        let prevLRU = store.projectViewportLRUByRepoKey
        let prevRecentMap = store.recentPathsByRepoKey
        let prevLimit = store.settings.fileCacheLimit
        let prevViewportMem = store.viewer.fileViewportMemory
        let prevMDMem = store.viewer.markdownPreviewScrollMemory
        let prevContainer = store.viewer.container
        let prevRenderMD = store.settings.renderMarkdownPreview

        for (_, task) in store.fileCachePersistTasks { task.cancel() }
        store.fileCachePersistTasks.removeAll()

        defer {
            for (_, task) in store.fileCachePersistTasks { task.cancel() }
            store.fileCachePersistTasks.removeAll()
            store.viewer.loadTask?.cancel()
            store.viewer.clear()
            store.fileCacheStorage = prevStorage
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.externalRequest = prevExternal
            store.recent = prevRecent
            store.projectViewportLRUByRepoKey = prevLRU
            store.recentPathsByRepoKey = prevRecentMap
            store.settings.fileCacheLimit = prevLimit
            store.settings.renderMarkdownPreview = prevRenderMD
            store.settings.save()
            store.viewer.syncMarkdownPreviewSettings()
            store.viewer.fileViewportMemory = prevViewportMem
            store.viewer.markdownPreviewScrollMemory = prevMDMem
            if let prevContainer {
                store.viewer.attach(prevContainer)
            } else {
                store.viewer.container = nil
            }
        }

        store.viewer.clear()
        store.viewer.fileViewportMemory = [:]
        store.viewer.markdownPreviewScrollMemory = [:]
        store.projectViewportLRUByRepoKey = [:]
        store.recentPathsByRepoKey = [:]
        store.recent = []
        store.externalRequest = nil
        store.fileCacheStorage = ProjectFileCacheStorage(fileURL: storageFile)
        store.settings.fileCacheLimit = Settings.defaultFileCacheLimit

        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 900, height: 360))
        container.layoutSubtreeIfNeeded()
        store.viewer.attach(container)

        try await body(store, container)
    }

    @MainActor
    func testFileCacheLimitSettingsDefaultPersistenceAndClamping() throws {
        let suiteName = "dif.tests.file-cache-limit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertEqual(initial.fileCacheLimit, 30)

        initial.fileCacheLimit = 45
        initial.save()
        let reloaded = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertEqual(reloaded.fileCacheLimit, 45)

        defaults.set(999, forKey: "fileCacheLimit")
        let clampedHigh = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertEqual(clampedHigh.fileCacheLimit, Settings.fileCacheLimitRange.upperBound)

        defaults.set(1, forKey: "fileCacheLimit")
        let clampedLow = Settings(defaults: defaults, secretBackend: DisabledSecretBackend())
        XCTAssertEqual(clampedLow.fileCacheLimit, Settings.fileCacheLimitRange.lowerBound)
    }

    func testProjectFileCacheStoragePersistsPerProjectAndEnforcesDefault30AndCustomLimits() throws {
        let dir = try makeTempDir("dif-cache-storage")
        let storageFile = dir.appendingPathComponent("project-file-cache.json")
        let repoA = dir.appendingPathComponent("RepoA", isDirectory: true)
        let repoB = dir.appendingPathComponent("RepoB", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let entriesA = (0..<40).map { i in
            PersistedFileViewportEntry(
                key: "file:\(repoA.path)/File\(i).swift",
                relativePath: "File\(i).swift",
                viewport: PersistedFileViewportState(
                    scrollOrigin: PersistedScrollOrigin(x: 0, y: Double(i * 10)),
                    caret: PersistedTextPosition(row: i, column: 2)
                )
            )
        }
        let recentsA = (0..<40).map { "File\($0).swift" }
        let cacheA = PersistedProjectFileCache(
            activeFile: PersistedProjectActiveFile(tab: "files", browsedPath: "File0.swift", treeSelectedID: "f:File0.swift"),
            recentPaths: recentsA,
            viewports: entriesA
        )

        let cacheB = PersistedProjectFileCache(
            activeFile: PersistedProjectActiveFile(tab: "changes", selectedChangeID: "f:Changed.swift"),
            recentPaths: ["Changed.swift"],
            viewports: [
                PersistedFileViewportEntry(
                    key: "worktree:HEAD:\(repoB.path):Changed.swift",
                    relativePath: "Changed.swift",
                    viewport: PersistedFileViewportState(
                        scrollOrigin: PersistedScrollOrigin(x: 0, y: 240),
                        caret: PersistedTextPosition(row: 18, column: 4),
                        focusedHunk: 1,
                        expandedFoldSegments: [0, 2]
                    )
                )
            ]
        )

        let writer = ProjectFileCacheStorage(fileURL: storageFile)
        writer.save(cacheA, for: repoA) // default maxEntries = 30
        writer.save(cacheB, for: repoB)

        let reader = ProjectFileCacheStorage(fileURL: storageFile)
        let loadedA = try XCTUnwrap(reader.load(for: repoA))
        XCTAssertEqual(loadedA.viewports.count, 30)
        XCTAssertEqual(loadedA.recentPaths.count, 30)
        XCTAssertEqual(loadedA.viewports.first?.relativePath, "File0.swift")
        XCTAssertEqual(loadedA.viewports.last?.relativePath, "File29.swift")
        XCTAssertEqual(loadedA.activeFile?.browsedPath, "File0.swift")

        let loadedB = try XCTUnwrap(reader.load(for: repoB))
        XCTAssertEqual(loadedB.viewports.count, 1)
        XCTAssertEqual(loadedB.activeFile?.selectedChangeID, "f:Changed.swift")

        reader.trimAll(maxEntries: 8)
        let trimmedA = try XCTUnwrap(ProjectFileCacheStorage(fileURL: storageFile).load(for: repoA))
        XCTAssertEqual(trimmedA.viewports.count, 8)
        XCTAssertEqual(trimmedA.recentPaths.count, 8)
        XCTAssertEqual(trimmedA.viewports.last?.relativePath, "File7.swift")

        reader.delete(for: repoA)
        XCTAssertNil(ProjectFileCacheStorage(fileURL: storageFile).load(for: repoA))
        XCTAssertNotNil(ProjectFileCacheStorage(fileURL: storageFile).load(for: repoB))
    }

    @MainActor
    func testWindowFlushPersistsCurrentAndPreviousFileAndRestoresOnRelaunch() async throws {
        let dir = try makeTempDir("dif-cache-relaunch")
        let storageFile = dir.appendingPathComponent("project-file-cache.json")
        let repo = dir.appendingPathComponent("Repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        let makeLines: (String) -> String = { prefix in
            (1...240).map { "let \(prefix)_line_\($0) = \($0)" }.joined(separator: "\n") + "\n"
        }
        try makeLines("prev").write(to: repo.appendingPathComponent("Prev.swift"), atomically: true, encoding: .utf8)
        try makeLines("curr").write(to: repo.appendingPathComponent("Curr.swift"), atomically: true, encoding: .utf8)
        try makeLines("diff").write(to: repo.appendingPathComponent("Diff.swift"), atomically: true, encoding: .utf8)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Initial"], in: repo)

        let updatedDiff = (1...240).map { $0 == 120 ? "let diff_line_120 = 9999" : "let diff_line_\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try updatedDiff.write(to: repo.appendingPathComponent("Diff.swift"), atomically: true, encoding: .utf8)

        var recordedPrevScrollY: CGFloat = 0
        var recordedCurrScrollY: CGFloat = 0

        try await withIsolatedStore(storageFile: storageFile) { store, container in
            let project1 = Project(url: repo)
            project1.status = try await Git.status(in: repo)
            project1.hasLoaded = true
            store.projects = [project1]
            store.selectedProjectID = project1.id

            // Open previous file, scroll & move caret
            store.openFile(in: project1, path: "Prev.swift", line: nil)
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()
            container.canvas.placeCaret(line: 90, column: 3)
            container.restoreScrollOrigin(CGPoint(x: 0, y: 780))
            recordedPrevScrollY = container.scrollOrigin.y

            // Open current file, scroll & move caret (without switching away before window close!)
            store.openFile(in: project1, path: "Curr.swift", line: nil)
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()
            container.canvas.placeCaret(line: 150, column: 5)
            container.restoreScrollOrigin(CGPoint(x: 0, y: 1240))
            recordedCurrScrollY = container.scrollOrigin.y

            // Simulate closing main window / terminating: flushes current & previous file + positions to disk
            store.flushAllPersistedFileCaches()

            // Simulate cold relaunch with fresh storage reader and brand new Project instance
            store.viewer.clear()
            store.viewer.fileViewportMemory = [:]
            store.viewer.markdownPreviewScrollMemory = [:]
            store.projectViewportLRUByRepoKey = [:]
            store.recentPathsByRepoKey = [:]
            store.recent = []
            store.fileCacheStorage = ProjectFileCacheStorage(fileURL: storageFile)

            let project2 = Project(url: repo)
            store.projects = [project2]
            store.restoreFileCacheState(for: project2)
            store.selectedProjectID = project2.id
            store.promoteSelectedProjectRecentFilesToFront()
            store.syncViewer()
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()

            // Current file is restored with exact scroll & caret
            XCTAssertEqual(project2.browsedPath, "Curr.swift")
            XCTAssertEqual(store.viewer.request?.path, "Curr.swift")
            XCTAssertEqual(container.scrollOrigin.y, recordedCurrScrollY, accuracy: 2.0)
            XCTAssertEqual(store.viewer.currentCaretPosition(), TextPosition(row: 150, column: 5))

            // Previous file is right behind it in `recent` (⌘E highlights index 1 = Prev.swift)
            let quickOpen = QuickOpenModel()
            quickOpen.store = store
            quickOpen.prepare(scope: .recent)
            XCTAssertGreaterThanOrEqual(quickOpen.items.count, 2)
            XCTAssertEqual(quickOpen.selected, 1)
            if case .file(_, let prevPath, _, _) = quickOpen.items[1] {
                XCTAssertEqual(prevPath, "Prev.swift")
            } else {
                XCTFail("Expected previous file at index 1 in .recent")
            }

            // Switching to previous file restores Prev.swift's persisted scroll & caret
            quickOpen.activate(1)
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()
            XCTAssertEqual(store.viewer.request?.path, "Prev.swift")
            XCTAssertEqual(container.scrollOrigin.y, recordedPrevScrollY, accuracy: 2.0)
            XCTAssertEqual(store.viewer.currentCaretPosition(), TextPosition(row: 90, column: 3))

            // Verify Changes selection survives pre-refresh syncViewer() on launch
            await project2.refreshAndWait()
            project2.tab = .changes
            project2.browsedPath = nil
            project2.selectedChangeID = ChangeRow.fileID("Diff.swift")
            store.changeSelectionChanged(project2)
            await store.viewer.loadTask?.value
            XCTAssertEqual(store.viewer.request?.path, "Diff.swift")
            container.layoutSubtreeIfNeeded()
            container.canvas.placeCaret(line: 119, column: 4)
            container.restoreScrollOrigin(CGPoint(x: 0, y: 920))
            let diffScrollY = container.scrollOrigin.y
            store.flushAllPersistedFileCaches()

            store.viewer.clear()
            store.viewer.fileViewportMemory = [:]
            store.projectViewportLRUByRepoKey = [:]
            store.recentPathsByRepoKey = [:]
            store.recent = []
            store.fileCacheStorage = ProjectFileCacheStorage(fileURL: storageFile)

            let project3 = Project(url: repo) // hasLoaded == false initially
            store.projects = [project3]
            store.restoreFileCacheState(for: project3)
            store.selectedProjectID = project3.id
            store.syncViewer()
            XCTAssertEqual(project3.selectedChangeID, ChangeRow.fileID("Diff.swift"))

            await project3.refreshAndWait()
            store.syncViewer()
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()
            XCTAssertEqual(store.viewer.request?.path, "Diff.swift")
            XCTAssertEqual(container.scrollOrigin.y, diffScrollY, accuracy: 2.0)
            XCTAssertEqual(store.viewer.currentCaretPosition(), TextPosition(row: 119, column: 4))
        }
    }

    @MainActor
    func testLRUEvictionInStoreRespectsConfiguredLimitAndPromotesReopenedFile() async throws {
        let dir = try makeTempDir("dif-cache-lru")
        let storageFile = dir.appendingPathComponent("project-file-cache.json")
        let repo = dir.appendingPathComponent("Repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        for i in 0..<8 {
            let content = (1...180).map { "let f\(i)_l\($0) = \($0)" }.joined(separator: "\n") + "\n"
            try content.write(to: repo.appendingPathComponent("F\(i).swift"), atomically: true, encoding: .utf8)
        }

        try await withIsolatedStore(storageFile: storageFile) { store, container in
            let project = Project(url: repo)
            project.hasLoaded = true
            store.projects = [project]
            store.selectedProjectID = project.id
            store.updateFileCacheLimit(5)

            for i in 0..<5 {
                store.openFile(in: project, path: "F\(i).swift", line: nil)
                await store.viewer.loadTask?.value
                container.layoutSubtreeIfNeeded()
                container.canvas.placeCaret(line: 20 + i, column: 1)
                container.restoreScrollOrigin(CGPoint(x: 0, y: CGFloat(200 + i * 20)))
            }
            // Touch F0 again so F0 becomes MRU and F1 becomes the oldest LRU victim
            store.openFile(in: project, path: "F0.swift", line: nil)
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()

            // Open F5 -> evicts F1, keeps F0
            store.openFile(in: project, path: "F5.swift", line: nil)
            await store.viewer.loadTask?.value
            container.layoutSubtreeIfNeeded()
            container.canvas.placeCaret(line: 55, column: 2)
            container.restoreScrollOrigin(CGPoint(x: 0, y: 450))
            store.flushAllPersistedFileCaches()

            let keyF0 = ViewerModel.fileViewportKey(for: DiffRequest(root: repo, path: "F0.swift", source: .file))!
            let keyF1 = ViewerModel.fileViewportKey(for: DiffRequest(root: repo, path: "F1.swift", source: .file))!
            let keyF5 = ViewerModel.fileViewportKey(for: DiffRequest(root: repo, path: "F5.swift", source: .file))!

            XCTAssertNotNil(store.viewer.fileViewportMemory[keyF0])
            XCTAssertNil(store.viewer.fileViewportMemory[keyF1])
            XCTAssertNotNil(store.viewer.fileViewportMemory[keyF5])

            let persisted = try XCTUnwrap(ProjectFileCacheStorage(fileURL: storageFile).load(for: repo))
            XCTAssertEqual(persisted.viewports.count, 5)
            XCTAssertEqual(persisted.viewports.first?.relativePath, "F5.swift")
            XCTAssertTrue(persisted.viewports.contains(where: { $0.relativePath == "F0.swift" }))
            XCTAssertFalse(persisted.viewports.contains(where: { $0.relativePath == "F1.swift" }))
        }
    }

    @MainActor
    func testSameKeyOverwritesInPlaceWhileDifferentModesStayIndependentAndPrunesDeletedDirectories() async throws {
        let dir = try makeTempDir("dif-cache-key-prune")
        let storageFile = dir.appendingPathComponent("project-file-cache.json")
        let repo = dir.appendingPathComponent("Repo", isDirectory: true)
        let deletedWorktree = dir.appendingPathComponent("DeletedWT", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: deletedWorktree, withIntermediateDirectories: true)

        try await withIsolatedStore(storageFile: storageFile) { store, _ in
            let project = Project(url: repo)
            project.hasLoaded = true
            store.projects = [project]
            store.selectedProjectID = project.id
            store.agentPaneVisible = true

            // Same file in plain file, worktree diff, and commit diff stays independent;
            // updating the same key overwrites its previous position in-place.
            let fileKey = "file:\(repo.appendingPathComponent("Sources/App.swift").path)"
            let wtKey = "worktree:HEAD:\(repo.path):Sources/App.swift"
            let commitKey = "commit:abc123::\(repo.path):Sources/App.swift"

            store.viewer.fileViewportMemory[fileKey] = FileViewportState(
                scrollOrigin: CGPoint(x: 0, y: 120),
                caret: TextPosition(row: 10, column: 2),
                focusedHunk: nil,
                expandedFoldSegments: []
            )
            store.handleViewerViewportCacheEvent(ViewerModel.ViewportCacheEvent(
                rootURL: repo,
                isExternal: false,
                viewportKey: fileKey,
                relativePath: "Sources/App.swift",
                viewport: store.viewer.fileViewportMemory[fileKey],
                markdownKey: nil,
                markdownScroll: nil
            ))

            store.viewer.fileViewportMemory[wtKey] = FileViewportState(
                scrollOrigin: CGPoint(x: 0, y: 340),
                caret: TextPosition(row: 30, column: 4),
                focusedHunk: 1,
                expandedFoldSegments: []
            )
            store.handleViewerViewportCacheEvent(ViewerModel.ViewportCacheEvent(
                rootURL: repo,
                isExternal: false,
                viewportKey: wtKey,
                relativePath: "Sources/App.swift",
                viewport: store.viewer.fileViewportMemory[wtKey],
                markdownKey: nil,
                markdownScroll: nil
            ))

            store.viewer.fileViewportMemory[commitKey] = FileViewportState(
                scrollOrigin: CGPoint(x: 0, y: 560),
                caret: TextPosition(row: 50, column: 0),
                focusedHunk: 2,
                expandedFoldSegments: []
            )
            store.handleViewerViewportCacheEvent(ViewerModel.ViewportCacheEvent(
                rootURL: repo,
                isExternal: false,
                viewportKey: commitKey,
                relativePath: "Sources/App.swift",
                viewport: store.viewer.fileViewportMemory[commitKey],
                markdownKey: nil,
                markdownScroll: nil
            ))

            // Update plain file position again -> overwrites fileKey in-place without adding a 4th slot.
            store.viewer.fileViewportMemory[fileKey] = FileViewportState(
                scrollOrigin: CGPoint(x: 0, y: 780),
                caret: TextPosition(row: 70, column: 1),
                focusedHunk: nil,
                expandedFoldSegments: []
            )
            store.handleViewerViewportCacheEvent(ViewerModel.ViewportCacheEvent(
                rootURL: repo,
                isExternal: false,
                viewportKey: fileKey,
                relativePath: "Sources/App.swift",
                viewport: store.viewer.fileViewportMemory[fileKey],
                markdownKey: nil,
                markdownScroll: nil
            ))

            XCTAssertEqual(store.viewer.fileViewportMemory[fileKey]?.scrollOrigin?.y, 780)
            XCTAssertEqual(store.viewer.fileViewportMemory[wtKey]?.scrollOrigin?.y, 340)
            XCTAssertEqual(store.viewer.fileViewportMemory[commitKey]?.scrollOrigin?.y, 560)

            store.flushAllPersistedFileCaches()
            let loaded = try XCTUnwrap(ProjectFileCacheStorage(fileURL: storageFile).load(for: repo))
            XCTAssertEqual(loaded.viewports.count, 3)
            XCTAssertEqual(loaded.viewports.first?.key, fileKey)
            XCTAssertEqual(loaded.viewports.first?.viewport?.scrollOrigin?.y, 780)
            XCTAssertEqual(loaded.activeFile?.agentPaneVisible, true)

            // Save a cache for a worktree, delete it on disk, verify pruning & stale-generation guard.
            let storage = ProjectFileCacheStorage(fileURL: storageFile)
            storage.save(
                PersistedProjectFileCache(recentPaths: ["Dead.swift"]),
                for: deletedWorktree,
                maxEntries: 30
            )
            let genBeforeDelete = storage.currentGeneration(for: deletedWorktree)
            try FileManager.default.removeItem(at: deletedWorktree)
            storage.pruneMissingDirectories(keepingRepoURLs: [repo])
            XCTAssertNil(storage.load(for: deletedWorktree))

            // Stale background write using pre-delete generation must not resurrect the deleted worktree cache.
            storage.save(
                PersistedProjectFileCache(recentPaths: ["Resurrected.swift"]),
                for: deletedWorktree,
                maxEntries: 30,
                expectedGeneration: genBeforeDelete
            )
            XCTAssertNil(storage.load(for: deletedWorktree))
            XCTAssertNotNil(storage.load(for: repo))
        }
    }
}
