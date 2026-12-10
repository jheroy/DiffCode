import Foundation

/// Identifies an Agent Workspace session shown in `.replaceViewer` (main-window) mode for jump history.
struct AgentSessionJumpTarget: Equatable, Hashable, Sendable {
    enum Kind: Equatable, Hashable, Sendable {
        case thread(UUID)
        case draft(UUID)
    }

    var kind: Kind
    var projectID: UUID? = nil

    var threadID: UUID? {
        if case .thread(let id) = kind { return id }
        return nil
    }

    var draftID: UUID? {
        if case .draft(let id) = kind { return id }
        return nil
    }
}

/// A recorded position for IDE-style Back (`⌘[`) / Forward (`⌘]`) navigation.
struct JumpLocation: Equatable, Hashable, Sendable {
    var fileURL: URL
    var projectID: UUID?
    var relativePath: String?
    /// 1-based line number.
    var line: Int
    /// 0-based UTF-16 column offset.
    var column: Int
    var isExternal: Bool
    /// Exact viewer request (`.worktree`, `.commit`, `.commitSteps`, `.file`, `.externalFile`) so Back/Forward
    /// restores the same diff or file view the user navigated from.
    var request: DiffRequest? = nil
    /// Active AI group hunk filter when `request` was recorded.
    var groupHunks: GroupHunkFilter? = nil
    /// Sidebar tab raw value (`ProjectTab.rawValue`) active when `request` was recorded.
    var projectTabRaw: String? = nil
    /// True when the recorded direct Markdown file was displayed in rendered preview mode.
    var isMarkdownRendered: Bool = false
    /// True when the recorded plain-file view was opened via an LSP jump and should preserve the
    /// Changes list selection if the file has no local/compared changes.
    var preservesChangesSelection: Bool = false
    /// Non-nil when this entry represents an Agent Workspace session shown in `.replaceViewer` (main-window) mode.
    var agentSession: AgentSessionJumpTarget? = nil

    static func agentSession(_ target: AgentSessionJumpTarget) -> JumpLocation {
        let syntheticID: String
        switch target.kind {
        case .thread(let id):
            syntheticID = "thread/\(id.uuidString.lowercased())"
        case .draft(let id):
            syntheticID = "draft/\(id.uuidString.lowercased())"
        }
        return JumpLocation(
            fileURL: URL(fileURLWithPath: "/dif-agent-session/\(syntheticID)"),
            projectID: target.projectID,
            relativePath: nil,
            line: 1,
            column: 0,
            isExternal: false,
            request: nil,
            groupHunks: nil,
            projectTabRaw: nil,
            isMarkdownRendered: false,
            agentSession: target
        )
    }
}

/// Bounded Back/Forward navigation history stack for definition jumps.
struct JumpHistory: Equatable, Sendable {
    let maxEntries: Int
    private(set) var backStack: [JumpLocation] = []
    private(set) var forwardStack: [JumpLocation] = []

    init(maxEntries: Int = 100) {
        self.maxEntries = max(1, maxEntries)
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func hasGoBack(
        allowingAgentSessions: Bool,
        where predicate: ((JumpLocation) -> Bool)? = nil
    ) -> Bool {
        backStack.contains { loc in
            guard allowingAgentSessions || loc.agentSession == nil else { return false }
            return predicate?(loc) ?? true
        }
    }

    func hasGoForward(
        allowingAgentSessions: Bool,
        where predicate: ((JumpLocation) -> Bool)? = nil
    ) -> Bool {
        forwardStack.contains { loc in
            guard allowingAgentSessions || loc.agentSession == nil else { return false }
            return predicate?(loc) ?? true
        }
    }

    /// Records the origin before executing a jump, clearing the forward stack.
    /// Deduplicates consecutive entries pointing to the same canonical file and line.
    mutating func push(_ location: JumpLocation) {
        let normalized = Self.canonicalize(location)
        forwardStack.removeAll()
        if let last = backStack.last, Self.isSameSpot(last, normalized) {
            backStack[backStack.count - 1] = normalized
            return
        }
        backStack.append(normalized)
        if backStack.count > maxEntries {
            backStack.removeFirst(backStack.count - maxEntries)
        }
    }

    /// Pops the previous location from the back stack and records `current` on the forward stack.
    mutating func back(
        from current: JumpLocation?,
        matching predicate: ((JumpLocation) -> Bool)? = nil
    ) -> JumpLocation? {
        let normalizedCurrent = current.map(Self.canonicalize)
        while let target = backStack.popLast() {
            if let predicate, !predicate(target) {
                continue
            }
            if let normalizedCurrent, Self.isSameSpot(target, normalizedCurrent) {
                continue
            }
            if let normalizedCurrent {
                appendDeduped(normalizedCurrent, to: &forwardStack)
            }
            return target
        }
        return nil
    }

    /// Pops the next location from the forward stack and records `current` on the back stack.
    mutating func forward(
        from current: JumpLocation?,
        matching predicate: ((JumpLocation) -> Bool)? = nil
    ) -> JumpLocation? {
        let normalizedCurrent = current.map(Self.canonicalize)
        while let target = forwardStack.popLast() {
            if let predicate, !predicate(target) {
                continue
            }
            if let normalizedCurrent, Self.isSameSpot(target, normalizedCurrent) {
                continue
            }
            if let normalizedCurrent {
                appendDeduped(normalizedCurrent, to: &backStack)
            }
            return target
        }
        return nil
    }

    mutating func clear() {
        backStack.removeAll()
        forwardStack.removeAll()
    }

    mutating func removeAgentThread(_ threadID: UUID) {
        removeAgentLocations { $0.threadID == threadID }
    }

    mutating func removeAgentDraft(_ draftID: UUID) {
        removeAgentLocations { $0.draftID == draftID }
    }

    mutating func removeAllAgentSessions() {
        removeAgentLocations { _ in true }
    }

    mutating func removeTrailingAgentSession(_ target: AgentSessionJumpTarget) {
        if let last = backStack.last, last.agentSession?.kind == target.kind {
            backStack.removeLast()
        }
    }

    mutating func pruneAgentSessions(where shouldRemove: (AgentSessionJumpTarget) -> Bool) {
        removeAgentLocations(where: shouldRemove)
    }

    private mutating func removeAgentLocations(where shouldRemove: (AgentSessionJumpTarget) -> Bool) {
        backStack.removeAll { loc in
            guard let session = loc.agentSession else { return false }
            return shouldRemove(session)
        }
        forwardStack.removeAll { loc in
            guard let session = loc.agentSession else { return false }
            return shouldRemove(session)
        }
        Self.compactAdjacentDuplicates(in: &backStack)
        Self.compactAdjacentDuplicates(in: &forwardStack)
    }

    private func appendDeduped(_ location: JumpLocation, to stack: inout [JumpLocation]) {
        if let last = stack.last, Self.isSameSpot(last, location) {
            stack[stack.count - 1] = location
            return
        }
        stack.append(location)
        if stack.count > maxEntries {
            stack.removeFirst(stack.count - maxEntries)
        }
    }

    private static func compactAdjacentDuplicates(in stack: inout [JumpLocation]) {
        guard stack.count > 1 else { return }
        var compacted: [JumpLocation] = []
        compacted.reserveCapacity(stack.count)
        for item in stack {
            if let last = compacted.last, isSameSpot(last, item) {
                compacted[compacted.count - 1] = item
            } else {
                compacted.append(item)
            }
        }
        stack = compacted
    }

    private static func canonicalize(_ location: JumpLocation) -> JumpLocation {
        if location.agentSession != nil {
            return location
        }
        var copy = location
        copy.fileURL = LSPURI.canonicalFileURL(location.fileURL)
        return copy
    }

    private static func isSameSpot(_ a: JumpLocation, _ b: JumpLocation) -> Bool {
        if a.agentSession != nil || b.agentSession != nil {
            return a.agentSession?.kind == b.agentSession?.kind
        }
        if a.fileURL != b.fileURL || a.line != b.line || a.groupHunks != b.groupHunks {
            return false
        }
        if a.request == b.request {
            return true
        }
        // Switching a live working-tree Markdown file between Diff (edit) and Direct file (preview/plain)
        // is a display-mode change on the same file rather than a distinct jump target.
        if LanguageSpec.detect(path: a.fileURL.path).family == .markdown,
           let reqA = a.request, let reqB = b.request,
           !reqA.isCommitDiff, !reqB.isCommitDiff,
           !reqA.isExternalFile, !reqB.isExternalFile {
            return true
        }
        return false
    }
}

/// How a resolved LSP definition location maps onto DiffCode's projects and viewer.
enum LSPNavigationTarget: Equatable, Sendable {
    /// Inside the currently selected project.
    case activeProject(projectID: UUID, relativePath: String, fileURL: URL, line: Int, column: Int)
    /// Inside another open project in `AppStore.projects` (e.g. a sibling `go.work` repository already added).
    case otherProject(projectID: UUID, relativePath: String, fileURL: URL, line: Int, column: Int)
    /// Outside all open projects: a sibling `go.work` repository not added to DiffCode, or an external file (`$GOROOT`, `pkg/mod`, …).
    case externalReadOnly(fileURL: URL, repoRoot: URL?, workspaceRoot: URL?, displayPath: String, line: Int, column: Int)
}

/// Pure resolver mapping LSP `textDocument/definition` responses to project or external read-only targets.
enum LSPTargetResolver {
    struct ProjectRef: Equatable, Sendable {
        var id: UUID
        var rootURL: URL
    }

    /// Picks the best definition location: prefers the first location whose canonical file or 0-based line
    /// differs from the clicked origin; falls back to the first valid file location.
    static func pickBestLocation(
        from locations: [LSPLocation],
        originFileURL: URL,
        originLine: Int
    ) -> LSPLocation? {
        let valid = locations.filter { $0.fileURL != nil }
        guard !valid.isEmpty else { return nil }
        let canonicalOrigin = LSPURI.canonicalFileURL(originFileURL)
        if let different = valid.first(where: { loc in
            guard let url = loc.fileURL else { return false }
            return LSPURI.canonicalFileURL(url) != canonicalOrigin || loc.range.start.line != originLine
        }) {
            return different
        }
        return valid.first
    }

    /// Resolves an `LSPLocation` into an active-project, other-project, or external read-only navigation target.
    static func resolve(
        location: LSPLocation,
        originFileURL: URL,
        originRepoRoot: URL?,
        activeProject: ProjectRef?,
        openProjects: [ProjectRef]
    ) -> LSPNavigationTarget? {
        guard let rawURL = location.fileURL else { return nil }
        let targetURL = LSPURI.canonicalFileURL(rawURL)
        let targetLine = max(1, location.range.start.line + 1)
        let targetCol = max(0, location.range.start.character)

        return resolve(
            fileURL: targetURL,
            line: targetLine,
            column: targetCol,
            originFileURL: originFileURL,
            originRepoRoot: originRepoRoot,
            activeProject: activeProject,
            openProjects: openProjects
        )
    }

    /// Resolves a canonical local file URL + 1-based line into a navigation target.
    static func resolve(
        fileURL: URL,
        line: Int,
        column: Int,
        originFileURL: URL?,
        originRepoRoot: URL?,
        activeProject: ProjectRef?,
        openProjects: [ProjectRef]
    ) -> LSPNavigationTarget {
        let targetURL = LSPURI.canonicalFileURL(fileURL)
        let targetLine = max(1, line)
        let targetCol = max(0, column)

        // Pick the most specific matching open project (deepest root path wins when nested).
        let matching = openProjects
            .filter { LSPURI.isPath(targetURL, inside: $0.rootURL) }
            .sorted { LSPURI.canonicalFileURL($0.rootURL).path.count > LSPURI.canonicalFileURL($1.rootURL).path.count }

        if let active = activeProject, LSPURI.isPath(targetURL, inside: active.rootURL) {
            // If a more specific nested open project owns the file, prefer it; otherwise keep active project.
            if let best = matching.first, best.id != active.id,
               LSPURI.canonicalFileURL(best.rootURL).path.count > LSPURI.canonicalFileURL(active.rootURL).path.count,
               let rel = relativePath(of: targetURL, inside: best.rootURL) {
                return .otherProject(projectID: best.id, relativePath: rel, fileURL: targetURL, line: targetLine, column: targetCol)
            }
            if let rel = relativePath(of: targetURL, inside: active.rootURL) {
                return .activeProject(projectID: active.id, relativePath: rel, fileURL: targetURL, line: targetLine, column: targetCol)
            }
        }

        if let other = matching.first, let rel = relativePath(of: targetURL, inside: other.rootURL) {
            return .otherProject(projectID: other.id, relativePath: rel, fileURL: targetURL, line: targetLine, column: targetCol)
        }

        // Case 3: External read-only file (sibling `go.work` repo not in `openProjects`, or stdlib / pkg cache).
        let goWork = originFileURL.flatMap { GoWorkspaceResolver.resolve(for: $0, repoRoot: originRepoRoot) }
            ?? GoWorkspaceResolver.resolve(for: targetURL, repoRoot: nil)
        let containingRepo: URL?
        if let originFileURL {
            containingRepo = GoWorkspaceResolver.containingRepoRoot(
                for: targetURL,
                relativeTo: originFileURL,
                repoRoot: originRepoRoot
            )
        } else {
            containingRepo = GoWorkspaceResolver.containingRepoRoot(
                for: targetURL,
                relativeTo: targetURL,
                repoRoot: nil
            )
        }
        // Keep the active go.work root or origin module workspace root when jumping into external files
        // ($GOROOT, ~/go/pkg/mod) so chained jumps reuse the already-running language server.
        let originWorkspaceRoot: URL? = originFileURL.map {
            GoWorkspaceResolver.workspaceRoot(for: $0, repoRoot: originRepoRoot)
        } ?? originRepoRoot.map { LSPURI.canonicalFileURL($0) }
        let workspaceRoot = goWork?.rootURL ?? originWorkspaceRoot ?? containingRepo
        let display = displayPath(for: targetURL, containingRepo: containingRepo)
        return .externalReadOnly(
            fileURL: targetURL,
            repoRoot: containingRepo,
            workspaceRoot: workspaceRoot,
            displayPath: display,
            line: targetLine,
            column: targetCol
        )
    }

    /// Computes the relative path of `child` inside `parent`, or `nil` if `child` is not strictly inside `parent`.
    static func relativePath(of child: URL, inside parent: URL) -> String? {
        let childPath = LSPURI.canonicalFileURL(child).path
        let parentPath = LSPURI.canonicalFileURL(parent).path
        let prefix = parentPath == "/" ? "/" : parentPath + "/"
        guard childPath.hasPrefix(prefix) else { return nil }
        let rel = String(childPath.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    /// Formats a clear header label for an external file: `<repoName>/<relPath>` when inside a known repo/module,
    /// otherwise a `~`-shortened path.
    static func displayPath(for fileURL: URL, containingRepo: URL?) -> String {
        let canonical = LSPURI.canonicalFileURL(fileURL)
        if let repo = containingRepo, let rel = relativePath(of: canonical, inside: repo) {
            let repoName = LSPURI.canonicalFileURL(repo).lastPathComponent
            if !repoName.isEmpty {
                return "\(repoName)/\(rel)"
            }
        }
        return shortenedPath(canonical)
    }

    /// Replaces the user's home directory prefix with `~` for compact display.
    static func shortenedPath(_ fileURL: URL) -> String {
        let path = LSPURI.canonicalFileURL(fileURL).path
        let home = LSPURI.canonicalFileURL(URL(fileURLWithPath: Sandbox.realHome)).path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~/" + String(path.dropFirst(home.count + 1))
        }
        return path
    }
}
