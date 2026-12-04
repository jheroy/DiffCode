import AppKit
import Foundation

extension AppStore {
    func clampedFileCacheLimit() -> Int {
        min(
            Settings.fileCacheLimitRange.upperBound,
            max(Settings.fileCacheLimitRange.lowerBound, settings.fileCacheLimit)
        )
    }

    /// Updates the per-project file & position cache limit, saves Settings, and immediately trims excess LRU entries.
    func updateFileCacheLimit(_ newLimit: Int) {
        let clamped = min(
            Settings.fileCacheLimitRange.upperBound,
            max(Settings.fileCacheLimitRange.lowerBound, newLimit)
        )
        if settings.fileCacheLimit != clamped {
            settings.fileCacheLimit = clamped
        }
        settings.save()

        var evictedViewportKeys: [String] = []
        var evictedMarkdownKeys: [String] = []

        for (repoKey, entries) in projectViewportLRUByRepoKey where entries.count > clamped {
            let trimmed = Array(entries.prefix(clamped))
            let dropped = entries.dropFirst(clamped)
            projectViewportLRUByRepoKey[repoKey] = trimmed
            for entry in dropped {
                evictedViewportKeys.append(entry.key)
                if let mdKey = entry.markdownKey {
                    evictedMarkdownKeys.append(mdKey)
                }
            }
        }

        for (repoKey, paths) in recentPathsByRepoKey where paths.count > clamped {
            recentPathsByRepoKey[repoKey] = Array(paths.prefix(clamped))
        }

        trimGlobalRecentFiles()
        pruneEvictedViewerEntries(viewportKeys: evictedViewportKeys, markdownKeys: evictedMarkdownKeys)
        fileCacheStorage.trimAll(maxEntries: clamped)
    }

    /// Handles a viewport/Markdown-scroll update or restore from `ViewerModel`, maintaining per-project MRU order.
    func handleViewerViewportCacheEvent(_ event: ViewerModel.ViewportCacheEvent) {
        guard !event.isExternal else { return }
        guard let project = resolvingProjectForViewportEvent(event) else { return }

        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
        let limit = clampedFileCacheLimit()
        var entries = projectViewportLRUByRepoKey[repoKey] ?? []

        var existingIndex: Int?
        for idx in entries.indices where entries[idx].key == event.viewportKey {
            existingIndex = idx
            break
        }

        let existing = existingIndex.map { entries.remove(at: $0) }
        let mergedViewport: PersistedFileViewportState? = {
            if let vp = event.viewport {
                return Self.persistedViewportState(from: vp)
            }
            return existing?.viewport
        }()
        let mergedMarkdown: PersistedMarkdownPreviewScroll? = {
            if let md = event.markdownScroll {
                return Self.persistedMarkdownScroll(from: md)
            }
            return existing?.markdownScroll
        }()
        let mergedEntry = PersistedFileViewportEntry(
            key: event.viewportKey,
            relativePath: event.relativePath ?? existing?.relativePath,
            viewport: mergedViewport,
            markdownKey: event.markdownKey ?? existing?.markdownKey,
            markdownScroll: mergedMarkdown
        )

        guard mergedEntry.hasContent else {
            projectViewportLRUByRepoKey[repoKey] = entries
            schedulePersistFileCache(for: project)
            return
        }

        entries.insert(mergedEntry, at: 0)
        var evictedViewportKeys: [String] = []
        var evictedMarkdownKeys: [String] = []
        if entries.count > limit {
            let dropped = entries.dropFirst(limit)
            entries = Array(entries.prefix(limit))
            for entry in dropped {
                evictedViewportKeys.append(entry.key)
                if let mdKey = entry.markdownKey {
                    evictedMarkdownKeys.append(mdKey)
                }
            }
        }
        projectViewportLRUByRepoKey[repoKey] = entries
        pruneEvictedViewerEntries(viewportKeys: evictedViewportKeys, markdownKeys: evictedMarkdownKeys)
        schedulePersistFileCache(for: project)
    }

    /// Records `path` in `recent` and the project's persisted MRU list, bounded by `settings.fileCacheLimit`.
    func noteRecent(_ project: Project, _ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let limit = clampedFileCacheLimit()

        let entry = RecentFile(projectID: project.id, path: trimmed)
        recent.removeAll { $0 == entry }
        recent.insert(entry, at: 0)
        trimGlobalRecentFiles()

        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
        var repoPaths = recentPathsByRepoKey[repoKey] ?? []
        repoPaths.removeAll { $0 == trimmed }
        repoPaths.insert(trimmed, at: 0)
        if repoPaths.count > limit {
            repoPaths.removeLast(repoPaths.count - limit)
        }
        recentPathsByRepoKey[repoKey] = repoPaths
        schedulePersistFileCache(for: project)
    }

    /// Restores a project's persisted opened file selection, MRU recent files, and LRU viewport positions.
    func restoreFileCacheState(for project: Project) {
        let limit = clampedFileCacheLimit()
        guard let cache = fileCacheStorage.load(for: project.url, maxEntries: limit) else { return }
        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)

        if !cache.viewports.isEmpty {
            projectViewportLRUByRepoKey[repoKey] = cache.viewports
            for entry in cache.viewports {
                viewer.registerViewportOwnership(
                    viewportKey: entry.key,
                    markdownKey: entry.markdownKey,
                    relativePath: entry.relativePath,
                    rootURL: project.url
                )
                if let vp = entry.viewport, viewer.fileViewportMemory[entry.key] == nil {
                    viewer.fileViewportMemory[entry.key] = Self.viewerViewportState(from: vp)
                }
                if let mdKey = entry.markdownKey,
                   let mdScroll = entry.markdownScroll,
                   viewer.markdownPreviewScrollMemory[mdKey] == nil {
                    viewer.markdownPreviewScrollMemory[mdKey] = Self.viewerMarkdownScroll(from: mdScroll)
                }
            }
        }

        if !cache.recentPaths.isEmpty {
            recentPathsByRepoKey[repoKey] = cache.recentPaths
            for path in cache.recentPaths {
                let entry = RecentFile(projectID: project.id, path: path)
                if !recent.contains(entry) {
                    recent.append(entry)
                }
            }
            trimGlobalRecentFiles()
        }

        guard let active = cache.activeFile else { return }
        if let isMD = active.isMarkdownRendered {
            project.preferredMarkdownRendered = isMD
        }
        if let savedAgentVisible = active.agentPaneVisible {
            project.preferredAgentPaneVisible = savedAgentVisible
        }
        if let rawTab = active.tab, let restoredTab = ProjectTab(rawValue: rawTab) {
            let resolvedTab: ProjectTab = (AppEnvironment.isAppStore && restoredTab == .groups) ? .changes : restoredTab
            switch resolvedTab {
            case .groups:
                if !project.aiGroupSessions.isEmpty {
                    project.tab = .groups
                    project.hasUserChosenTab = true
                }
            case .log:
                project.tab = .log
                project.hasUserChosenTab = true
            case .files:
                project.tab = .files
                project.hasUserChosenTab = true
            case .changes:
                project.tab = .changes
            }
        }

        let fm = FileManager.default
        if let browsed = active.browsedPath, !browsed.isEmpty {
            let fullPath = project.url.appendingPathComponent(browsed).path
            if fm.fileExists(atPath: fullPath) {
                project.browsedPath = browsed
                project.hasUserChosenTab = true
            }
        }
        if let treeID = active.treeSelectedID, !treeID.isEmpty {
            if treeID.hasPrefix("f:") {
                let relPath = String(treeID.dropFirst(2))
                if fm.fileExists(atPath: project.url.appendingPathComponent(relPath).path) {
                    project.treeSelectedID = treeID
                }
            } else {
                project.treeSelectedID = treeID
            }
        }
        if let changeID = active.selectedChangeID, changeID.hasPrefix("f:") {
            project.selectedChangeID = changeID
            project.selectedChangeIDs = [changeID]
            project.hasUserChosenTab = true
        }
    }

    /// Ensures the selected project's MRU recent files appear first in `recent` after cold-start restoration,
    /// so `⌘E` immediately offers its current and previous files.
    func promoteSelectedProjectRecentFilesToFront() {
        guard let project = currentProject else { return }
        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
        let paths = recentPathsByRepoKey[repoKey] ?? []
        guard !paths.isEmpty else { return }
        let entries = paths.map { RecentFile(projectID: project.id, path: $0) }
        recent.removeAll { $0.projectID == project.id }
        recent.insert(contentsOf: entries, at: 0)
        trimGlobalRecentFiles()
    }

    /// Captures the live active viewer viewport and persists all project file caches synchronously.
    /// Invoked when closing the main window or terminating the application so both current and previous files are saved.
    func flushAllPersistedFileCaches() {
        if let current = currentProject {
            if externalRequest == nil,
               let req = viewer.request,
               !req.isExternalFile,
               ProjectFileCacheStorage.repoKey(for: req.root) == ProjectFileCacheStorage.repoKey(for: current.url) {
                viewer.recordCurrentViewportToMemory()
                current.preferredMarkdownRendered = viewer.isMarkdownRendered
            }
        }
        for (_, task) in fileCachePersistTasks {
            task.cancel()
        }
        fileCachePersistTasks.removeAll()
        for project in projects {
            persistFileCache(for: project)
        }
    }

    /// Captures the live active viewer viewport and schedules an off-main-thread debounced write for the current project.
    func captureAndSchedulePersistCurrentFileCache() {
        guard let current = currentProject else { return }
        if externalRequest == nil,
           let req = viewer.request,
           !req.isExternalFile,
           ProjectFileCacheStorage.repoKey(for: req.root) == ProjectFileCacheStorage.repoKey(for: current.url) {
            viewer.recordCurrentViewportToMemory()
            current.preferredMarkdownRendered = viewer.isMarkdownRendered
        }
        schedulePersistFileCache(for: current)
    }

    func persistFileCache(for project: Project) {
        fileCachePersistTasks.removeValue(forKey: project.id)?.cancel()
        guard projects.contains(where: { $0.id == project.id }) else { return }
        let snapshot = persistedFileCacheSnapshot(for: project)
        let limit = clampedFileCacheLimit()
        if snapshot.isEmpty {
            fileCacheStorage.delete(for: project.url)
        } else {
            fileCacheStorage.save(snapshot, for: project.url, maxEntries: limit)
        }
    }

    func schedulePersistFileCache(for project: Project) {
        fileCachePersistTasks.removeValue(forKey: project.id)?.cancel()
        guard projects.contains(where: { $0.id == project.id }) else { return }
        fileCachePersistTasks[project.id] = Task { @MainActor [weak self, weak project] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self, let project, self.projects.contains(where: { $0.id == project.id }) else { return }
            self.fileCachePersistTasks.removeValue(forKey: project.id)
            let snapshot = self.persistedFileCacheSnapshot(for: project)
            let repoURL = project.url
            let storage = self.fileCacheStorage
            let limit = self.clampedFileCacheLimit()
            let expectedGeneration = storage.currentGeneration(for: repoURL)
            await Task.detached(priority: .utility) {
                if snapshot.isEmpty {
                    storage.delete(for: repoURL)
                } else {
                    storage.save(snapshot, for: repoURL, maxEntries: limit, expectedGeneration: expectedGeneration)
                }
            }.value
        }
    }

    func deletePersistedFileCache(for project: Project, resolvedURL: URL? = nil) {
        fileCachePersistTasks.removeValue(forKey: project.id)?.cancel()
        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
        let dropped = projectViewportLRUByRepoKey.removeValue(forKey: repoKey) ?? []
        recentPathsByRepoKey.removeValue(forKey: repoKey)
        if let resolvedURL {
            let resolvedKey = ProjectFileCacheStorage.repoKey(for: resolvedURL)
            if resolvedKey != repoKey {
                let extraDropped = projectViewportLRUByRepoKey.removeValue(forKey: resolvedKey) ?? []
                recentPathsByRepoKey.removeValue(forKey: resolvedKey)
                pruneEvictedViewerEntries(
                    viewportKeys: extraDropped.map(\.key),
                    markdownKeys: extraDropped.compactMap(\.markdownKey)
                )
            }
        }
        recent.removeAll { $0.projectID == project.id }
        pruneEvictedViewerEntries(
            viewportKeys: dropped.map(\.key),
            markdownKeys: dropped.compactMap(\.markdownKey)
        )
        fileCacheStorage.delete(for: project.url)
        if let resolvedURL, resolvedURL.path != project.url.path {
            fileCacheStorage.delete(for: resolvedURL)
        }
    }

    /// Prunes persisted file cache entries whose repository or worktree directories were deleted outside the app.
    func pruneMissingFileCacheDirectories() {
        let storage = fileCacheStorage
        let keeping = projects.map(\.url)
        Task.detached(priority: .utility) {
            storage.pruneMissingDirectories(keepingRepoURLs: keeping)
        }
    }

    func persistedFileCacheSnapshot(for project: Project) -> PersistedProjectFileCache {
        let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
        let limit = clampedFileCacheLimit()
        let isSelected = (project.id == selectedProjectID)
        let isMD: Bool? = {
            if isSelected {
                return viewer.isMarkdownRendered
            }
            if let ws = worktreeStates[project.id] {
                return ws.isMarkdownRendered
            }
            return project.preferredMarkdownRendered
        }()
        let persistedAgentVisible: Bool? = {
            if AppEnvironment.isAppStore || settings.agentLayoutMode == .detachedWindow {
                return project.preferredAgentPaneVisible
            }
            if isSelected {
                return agentPaneVisible
            }
            if let ws = worktreeStates[project.id] {
                return ws.agentPaneVisible
            }
            return project.preferredAgentPaneVisible
        }()
        let active = PersistedProjectActiveFile(
            tab: project.tab.rawValue,
            browsedPath: project.browsedPath,
            selectedChangeID: project.selectedChangeID,
            treeSelectedID: project.treeSelectedID,
            isMarkdownRendered: isMD,
            agentPaneVisible: persistedAgentVisible
        )

        var recentPaths = recentPathsByRepoKey[repoKey] ?? []
        if isSelected,
           externalRequest == nil,
           let activePath = activeFileRelativePath(for: project),
           !activePath.isEmpty {
            recentPaths.removeAll { $0 == activePath }
            recentPaths.insert(activePath, at: 0)
        }
        if recentPaths.count > limit {
            recentPaths = Array(recentPaths.prefix(limit))
        }

        let viewports = Array((projectViewportLRUByRepoKey[repoKey] ?? []).prefix(limit))
        return ProjectFileCacheStorage.normalized(
            PersistedProjectFileCache(
                activeFile: active.hasContent ? active : nil,
                recentPaths: recentPaths,
                viewports: viewports
            ),
            maxEntries: limit
        )
    }

    private func activeFileRelativePath(for project: Project) -> String? {
        if let browsed = project.browsedPath, !browsed.isEmpty {
            return browsed
        }
        if project.id == selectedProjectID,
           externalRequest == nil,
           let req = viewer.request,
           !req.isExternalFile,
           ProjectFileCacheStorage.repoKey(for: req.root) == ProjectFileCacheStorage.repoKey(for: project.url) {
            return req.path
        }
        switch project.tab {
        case .changes:
            if let id = project.selectedChangeID, id.hasPrefix("f:") {
                return String(id.dropFirst(2))
            }
        case .files:
            if let id = project.treeSelectedID, id.hasPrefix("f:") {
                return String(id.dropFirst(2))
            }
        case .groups:
            return project.activeAIGroupSession?.activeGroup.flatMap { _ in
                project.activeAIGroupSession?.selectedGroupFilePath
            }
        case .log:
            if let id = project.selectedCommitFileID, id.hasPrefix("f:") {
                return String(id.dropFirst(2))
            }
        }
        return nil
    }

    private func resolvingProjectForViewportEvent(_ event: ViewerModel.ViewportCacheEvent) -> Project? {
        if let rootURL = event.rootURL {
            let targetKey = ProjectFileCacheStorage.repoKey(for: rootURL)
            if let match = projects.first(where: { ProjectFileCacheStorage.repoKey(for: $0.url) == targetKey }) {
                return match
            }
        }
        if let mdKey = event.markdownKey, !mdKey.isEmpty {
            let canonicalMD = URL(fileURLWithPath: mdKey).standardizedFileURL.resolvingSymlinksInPath().path
            var bestProject: Project?
            var bestPrefixLength = -1
            for project in projects {
                let repoKey = ProjectFileCacheStorage.repoKey(for: project.url)
                if canonicalMD == repoKey || canonicalMD.hasPrefix(repoKey + "/") {
                    if repoKey.count > bestPrefixLength {
                        bestPrefixLength = repoKey.count
                        bestProject = project
                    }
                }
            }
            if let bestProject {
                return bestProject
            }
        }
        return nil
    }

    private func trimGlobalRecentFiles() {
        let perProjectLimit = clampedFileCacheLimit()
        var countsByProject: [UUID: Int] = [:]
        var filtered: [RecentFile] = []
        filtered.reserveCapacity(recent.count)
        for entry in recent {
            let count = countsByProject[entry.projectID, default: 0]
            guard count < perProjectLimit else { continue }
            countsByProject[entry.projectID] = count + 1
            filtered.append(entry)
        }
        let globalCap = max(40, perProjectLimit * max(1, projects.count))
        if filtered.count > globalCap {
            filtered.removeLast(filtered.count - globalCap)
        }
        recent = filtered
    }

    private func pruneEvictedViewerEntries(viewportKeys: [String], markdownKeys: [String]) {
        guard !viewportKeys.isEmpty || !markdownKeys.isEmpty else { return }
        let liveViewportKeys: Set<String> = Set(projectViewportLRUByRepoKey.values.flatMap { $0.map(\.key) })
        let liveMarkdownKeys: Set<String> = Set(projectViewportLRUByRepoKey.values.flatMap { $0.compactMap(\.markdownKey) })

        for key in viewportKeys where !liveViewportKeys.contains(key) {
            viewer.fileViewportMemory.removeValue(forKey: key)
        }
        for mdKey in markdownKeys where !liveMarkdownKeys.contains(mdKey) {
            viewer.markdownPreviewScrollMemory.removeValue(forKey: mdKey)
        }
    }

    private static func persistedViewportState(from state: ViewerModel.FileViewportState) -> PersistedFileViewportState {
        PersistedFileViewportState(
            scrollOrigin: state.scrollOrigin.map {
                PersistedScrollOrigin(x: Double($0.x), y: Double($0.y))
            },
            caret: state.caret.map {
                PersistedTextPosition(row: $0.row, column: $0.column)
            },
            focusedHunk: state.focusedHunk,
            expandedFoldSegments: Array(state.expandedFoldSegments).sorted()
        )
    }

    private static func viewerViewportState(from persisted: PersistedFileViewportState) -> ViewerModel.FileViewportState {
        ViewerModel.FileViewportState(
            scrollOrigin: persisted.scrollOrigin.map {
                CGPoint(x: CGFloat($0.x), y: CGFloat($0.y))
            },
            caret: persisted.caret.map {
                TextPosition(row: $0.row, column: $0.column)
            },
            focusedHunk: persisted.focusedHunk,
            expandedFoldSegments: Set(persisted.expandedFoldSegments)
        )
    }

    private static func persistedMarkdownScroll(from state: ViewerModel.MarkdownPreviewScrollState) -> PersistedMarkdownPreviewScroll {
        PersistedMarkdownPreviewScroll(
            offsetY: Double(state.offsetY),
            anchorRowIndex: state.anchorRowIndex,
            anchorRowDeltaY: Double(state.anchorRowDeltaY)
        )
    }

    private static func viewerMarkdownScroll(from persisted: PersistedMarkdownPreviewScroll) -> ViewerModel.MarkdownPreviewScrollState {
        ViewerModel.MarkdownPreviewScrollState(
            offsetY: CGFloat(persisted.offsetY),
            anchorRowIndex: persisted.anchorRowIndex,
            anchorRowDeltaY: CGFloat(persisted.anchorRowDeltaY)
        )
    }
}
