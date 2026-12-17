import AppKit
import Observation

// MARK: - Pure LSP Navigation Helpers

/// Pure helpers for symbol extraction and definition-vs-reference detection.
enum LSPNavigationHelper {
    /// Returns `true` when `(fileURL, line, character)` (0-based line, 0-based UTF-16 column)
    /// lies on any of the returned `definitions`.
    static func isPositionOnDefinition(
        fileURL: URL,
        line: Int,
        character: Int,
        symbolRange: Range<Int>? = nil,
        definitions: [LSPLocation]
    ) -> Bool {
        let canonicalFile = LSPURI.canonicalFileURL(fileURL)
        for def in definitions {
            guard let defURL = def.fileURL,
                  LSPURI.canonicalFileURL(defURL) == canonicalFile else {
                continue
            }
            guard def.range.start.line == line else { continue }

            let startCol = def.range.start.character
            let endCol = def.range.end.character

            if def.range.end.line == line {
                if endCol > startCol {
                    if character >= startCol && character <= endCol {
                        return true
                    }
                    if let sym = symbolRange, sym.lowerBound < endCol && startCol < sym.upperBound {
                        return true
                    }
                } else {
                    // Zero-width range on the declaration line.
                    if character == startCol {
                        return true
                    }
                    if let sym = symbolRange, startCol >= sym.lowerBound && startCol <= sym.upperBound {
                        return true
                    }
                }
            } else if def.range.end.line > line {
                // Multi-line definition range: only match the declaration header line, never later body lines.
                if character >= startCol {
                    return true
                }
                if let sym = symbolRange, sym.upperBound >= startCol {
                    return true
                }
            }
        }
        return false
    }

    struct WorkingTreeSymbolMatch: Equatable, Sendable {
        var line: Int
        var character: Int
        var symbolRange: Range<Int>
    }

    private static func isIdentifierChar(_ c: unichar) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80
    }

    /// Extracts the identifier token name and UTF-16 range covering `utf16Column` in `line`.
    static func extractSymbol(in line: String, at utf16Column: Int) -> (name: String, range: Range<Int>)? {
        let ns = line as NSString
        let length = ns.length
        guard length > 0 else { return nil }

        var pivot = max(0, min(utf16Column, length - 1))
        if !isIdentifierChar(ns.character(at: pivot)), pivot > 0, isIdentifierChar(ns.character(at: pivot - 1)) {
            pivot -= 1
        }
        guard isIdentifierChar(ns.character(at: pivot)) else { return nil }

        var start = pivot
        var end = pivot + 1
        while start > 0, isIdentifierChar(ns.character(at: start - 1)) { start -= 1 }
        while end < length, isIdentifierChar(ns.character(at: end)) { end += 1 }
        let name = ns.substring(with: NSRange(location: start, length: end - start))
        guard !name.isEmpty else { return nil }
        return (name, start..<end)
    }

    /// Returns all UTF-16 identifier ranges matching `symbolName` as a whole identifier in `line`.
    static func identifierRanges(of symbolName: String, in line: String) -> [Range<Int>] {
        guard !symbolName.isEmpty, line.contains(symbolName) else { return [] }
        let ns = line as NSString
        let length = ns.length
        var matches: [Range<Int>] = []
        var i = 0
        while i < length {
            if !isIdentifierChar(ns.character(at: i)) {
                i += 1
                continue
            }
            let start = i
            i += 1
            while i < length, isIdentifierChar(ns.character(at: i)) { i += 1 }
            if ns.substring(with: NSRange(location: start, length: i - start)) == symbolName {
                matches.append(start..<i)
            }
        }
        return matches
    }

    /// Maps a symbol clicked in a historical commit snapshot onto the closest matching identifier
    /// occurrence in the current working-tree `diskLines` (prefers exact trimmed-line matches nearby).
    static func mapSymbolToWorkingTree(
        symbolName: String,
        clickedLineText: String,
        clickedLine: Int,
        clickedStartColumn: Int,
        offsetInSymbol: Int,
        diskLines: [String]
    ) -> WorkingTreeSymbolMatch? {
        guard !symbolName.isEmpty, !diskLines.isEmpty else { return nil }
        let trimmedClicked = clickedLineText.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedOrigin = max(0, min(clickedLine, diskLines.count - 1))
        let maxDistance = max(clampedOrigin, diskLines.count - 1 - clampedOrigin)
        let exactWindow = 50
        var nearestFallback: WorkingTreeSymbolMatch?

        func matchOnLine(_ lineIndex: Int) -> WorkingTreeSymbolMatch? {
            let ranges = identifierRanges(of: symbolName, in: diskLines[lineIndex])
            guard let best = ranges.min(by: {
                abs($0.lowerBound - clickedStartColumn) < abs($1.lowerBound - clickedStartColumn)
            }) else { return nil }
            let clampedOffset = max(0, min(offsetInSymbol, max(0, best.count - 1)))
            return WorkingTreeSymbolMatch(
                line: lineIndex,
                character: best.lowerBound + clampedOffset,
                symbolRange: best
            )
        }

        for d in 0...maxDistance {
            let candidates = d == 0 ? [clampedOrigin] : [clampedOrigin - d, clampedOrigin + d]
            for idx in candidates where idx >= 0 && idx < diskLines.count {
                guard let match = matchOnLine(idx) else { continue }
                if diskLines[idx].trimmingCharacters(in: .whitespacesAndNewlines) == trimmedClicked {
                    return match
                }
                if nearestFallback == nil {
                    nearestFallback = match
                }
            }
            if d >= exactWindow, nearestFallback != nil {
                return nearestFallback
            }
        }
        return nearestFallback
    }
}

// MARK: - References / Definitions Picker Models

/// How a symbol occurrence accesses the referenced symbol (used for All / Read / Write filtering).
enum ReferenceAccessKind: String, Sendable, Equatable, Hashable {
    case read
    case write
    case declaration
    case unknown
}

/// Filter mode for LSP references list (matches GoLand's All / Read / Write filter).
enum ReferenceAccessFilter: String, CaseIterable, Sendable, Equatable, Hashable {
    case all
    case read
    case write
}

/// Per-access-mode counts displayed in the References filter bar.
struct ReferenceAccessCounts: Equatable, Sendable {
    var all: Int = 0
    var read: Int = 0
    var write: Int = 0
}

/// One selectable location in the References / Definitions picker popup.
struct ReferenceItem: Identifiable, Equatable, Sendable {
    let id: Int
    let location: LSPLocation
    let fileURL: URL
    /// Relative path in active repo, `<repoName>/<relPath>` for other/`go.work` repos, or shortened external path.
    let displayPath: String
    /// 1-based line number.
    let lineNumber: Int
    /// 0-based UTF-16 start column.
    let column: Int
    /// 0-based UTF-16 end column on the matched line (equals `column` when zero-width or multi-line).
    let endColumn: Int
    /// Trimmed single-line snippet of the matched line.
    var linePreview: String
    /// UTF-16 range of the matched symbol within `linePreview`.
    var matchRangeInPreview: Range<Int>?
    /// True when this location corresponds to the symbol's declaration/definition.
    let isDeclaration: Bool
    /// Access kind (`read`, `write`, `declaration`, or `unknown` before source is loaded).
    var accessKind: ReferenceAccessKind

    init(
        id: Int,
        location: LSPLocation,
        fileURL: URL,
        displayPath: String,
        lineNumber: Int,
        column: Int,
        endColumn: Int,
        linePreview: String,
        matchRangeInPreview: Range<Int>?,
        isDeclaration: Bool,
        accessKind: ReferenceAccessKind = .unknown
    ) {
        self.id = id
        self.location = location
        self.fileURL = fileURL
        self.displayPath = displayPath
        self.lineNumber = lineNumber
        self.column = column
        self.endColumn = endColumn
        self.linePreview = linePreview
        self.matchRangeInPreview = matchRangeInPreview
        self.isDeclaration = isDeclaration
        self.accessKind = accessKind
    }
}

/// One syntax-highlighted line inside the References code preview pane.
struct ReferencePreviewLine: Identifiable, Equatable, Sendable {
    let id: Int
    /// 1-based line number.
    let lineNumber: Int
    /// Tab-expanded text for crisp display.
    let text: String
    /// Syntax spans remapped to `text`'s UTF-16 coordinates.
    let spans: [SyntaxSpan]
    let isMatchedLine: Bool
    /// Highlighted symbol UTF-16 range inside `text` on the matched line.
    let highlightRange: Range<Int>?
}

/// Multi-line syntax-highlighted context around the currently selected reference.
struct ReferencePreviewContext: Equatable, Sendable {
    let fileURL: URL
    let displayPath: String
    let language: LanguageSpec
    let matchedLineNumber: Int
    let lines: [ReferencePreviewLine]

    static func == (lhs: ReferencePreviewContext, rhs: ReferencePreviewContext) -> Bool {
        lhs.fileURL == rhs.fileURL
            && lhs.displayPath == rhs.displayPath
            && lhs.language === rhs.language
            && lhs.matchedLineNumber == rhs.matchedLineNumber
            && lhs.lines == rhs.lines
    }
}

/// Cached file lines and syntax spans held in memory for the lifetime of the References popup.
struct CachedPreviewFile: Sendable {
    let lines: [String]
    let language: LanguageSpec
    let spans: [[SyntaxSpan]]
}

/// Drives the References / Definitions picker popup with filtering, keyboard navigation, and cached code preview.
@MainActor
@Observable
final class ReferencesPickerModel {
    nonisolated static let contextLinesBefore = 6
    nonisolated static let contextLinesAfter = 8

    var symbolName: String = ""
    var title: String = ""
    var showsAccessFilter: Bool = false
    var accessFilter: ReferenceAccessFilter = .all {
        didSet {
            if accessFilter != oldValue {
                rebuildFiltered()
            }
        }
    }
    var filterQuery: String = "" {
        didSet {
            if filterQuery != oldValue {
                rebuildFiltered()
            }
        }
    }
    var excludeTestGo: Bool {
        didSet {
            if excludeTestGo != oldValue {
                persistAndRefilter()
            }
        }
    }
    var onlyGoFiles: Bool {
        didSet {
            if onlyGoFiles != oldValue {
                persistAndRefilter()
            }
        }
    }
    var items: [ReferenceItem] = []
    private(set) var filteredItems: [ReferenceItem] = []
    private(set) var accessFilterCounts = ReferenceAccessCounts()
    var selectedIndex: Int = 0
    var focusToken: Int = 0
    var isLoadingPreviews: Bool = false
    private(set) var previewContext: ReferencePreviewContext?
    private(set) var previewDocument: DiffDocument?

    var fileFilter: PopupFileFilter {
        PopupFileFilter(excludeTestGo: excludeTestGo, onlyGoFiles: onlyGoFiles)
    }

    /// Optional test override for the compiled unified filter lists.
    @ObservationIgnored var compiledFileFilterOverrideForTesting: CompiledFileFilter? = nil

    var activeFilterProjectURL: URL? {
        originRepoRoot ?? store?.currentProject?.url
    }

    var compiledFileFilter: CompiledFileFilter {
        compiledFileFilterOverrideForTesting
            ?? store?.settings.compiledFileFilter(for: .references, projectURL: activeFilterProjectURL)
            ?? .empty
    }

    var hasActiveFileFilter: Bool {
        compiledFileFilter.isActive || fileFilter.isActive
    }

    /// Reapplies active filter lists to loaded references (e.g., when list selections or regex rules change).
    func refilter() {
        rebuildFiltered()
    }

    @ObservationIgnored var origin: JumpLocation?
    @ObservationIgnored var originFileURL: URL?
    @ObservationIgnored var originRepoRoot: URL?
    @ObservationIgnored weak var store: AppStore?
    @ObservationIgnored weak var previewContainer: CodeScrollContainer?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var fileCache: [URL: CachedPreviewFile] = [:]
    @ObservationIgnored private var previewDocuments: [URL: DiffDocument] = [:]
    @ObservationIgnored private var previewKey: URL?
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private(set) var rebuildFilteredCount: Int = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = PopupFileFilter.load(scope: .references, defaults: defaults)
        self.excludeTestGo = saved.excludeTestGo
        self.onlyGoFiles = saved.onlyGoFiles
    }

    var selectedItem: ReferenceItem? {
        guard filteredItems.indices.contains(selectedIndex) else { return nil }
        return filteredItems[selectedIndex]
    }

    /// Cycles the Read/Write/All filter tab (`delta = +1` forward, `-1` backward).
    func cycleAccessFilter(_ delta: Int = 1) {
        guard showsAccessFilter else { return }
        let all = ReferenceAccessFilter.allCases
        guard let idx = all.firstIndex(of: accessFilter) else { return }
        let next = (idx + delta % all.count + all.count) % all.count
        accessFilter = all[next]
    }

    /// Populates the picker with resolved LSP locations and begins caching file snippets & previews.
    func prepare(
        symbolName: String,
        title: String,
        locations: [LSPLocation],
        declarations: [LSPLocation] = [],
        showsAccessFilter: Bool = false,
        origin: JumpLocation?,
        originFileURL: URL?,
        originRepoRoot: URL?
    ) {
        loadTask?.cancel()
        loadTask = nil
        generation &+= 1
        let currentGen = generation

        self.symbolName = symbolName
        self.title = title
        self.showsAccessFilter = showsAccessFilter
        self.accessFilter = .all
        self.origin = origin
        self.originFileURL = originFileURL
        self.originRepoRoot = originRepoRoot
        self.fileCache.removeAll()
        self.previewDocuments.removeAll()
        self.previewKey = nil
        self.previewDocument = nil
        self.previewContainer?.show(nil, mode: .single, preserveScroll: false)
        self.filterQuery = ""
        self.selectedIndex = 0
        self.previewContext = nil
        self.focusToken += 1
        self.rebuildFilteredCount = 0

        // Seed the in-memory cache with the currently open live document (captures unsaved edits & semantic tokens).
        if let viewer = store?.viewer,
           let activeURL = viewer.lspDocument?.fileURL,
           let doc = viewer.document,
           case .text = doc.content {
            fileCache[LSPURI.canonicalFileURL(activeURL)] = CachedPreviewFile(
                lines: doc.right.lines,
                language: doc.language,
                spans: doc.right.spans
            )
        }

        let activeRef = store?.currentProject.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) }
        let openRefs = store?.projects.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) } ?? []
        let canonicalOrigin = originFileURL.map { LSPURI.canonicalFileURL($0) }

        let deduped = LSPManager.deduplicateLocations(locations)
        var built: [ReferenceItem] = []
        built.reserveCapacity(deduped.count)

        for loc in deduped {
            guard let rawURL = loc.fileURL else { continue }
            let fileURL = LSPURI.canonicalFileURL(rawURL)
            let displayPath = Self.resolveDisplayPath(
                location: loc,
                originFileURL: originFileURL,
                originRepoRoot: originRepoRoot,
                activeProject: activeRef,
                openProjects: openRefs,
                store: store
            )
            let lineNumber = max(1, loc.range.start.line + 1)
            let column = max(0, loc.range.start.character)
            let endColumn = (loc.range.end.line == loc.range.start.line && loc.range.end.character > column)
                ? loc.range.end.character
                : column
            let isDecl = !declarations.isEmpty && LSPNavigationHelper.isPositionOnDefinition(
                fileURL: fileURL,
                line: loc.range.start.line,
                character: column,
                definitions: declarations
            )

            var previewText = ""
            var matchRange: Range<Int>? = nil
            var accessKind: ReferenceAccessKind = isDecl ? .declaration : .unknown
            if let cached = fileCache[fileURL], (lineNumber - 1) < cached.lines.count {
                let trimmed = Self.trimLinePreview(
                    cached.lines[lineNumber - 1],
                    column: column,
                    endColumn: endColumn,
                    symbolName: symbolName
                )
                previewText = trimmed.text
                matchRange = trimmed.matchRange
                accessKind = Self.classifyAccess(
                    lines: cached.lines,
                    lineIndex: lineNumber - 1,
                    column: column,
                    endColumn: endColumn,
                    symbolName: symbolName,
                    isDeclaration: isDecl,
                    language: cached.language
                )
            }

            built.append(ReferenceItem(
                id: built.count,
                location: loc,
                fileURL: fileURL,
                displayPath: displayPath,
                lineNumber: lineNumber,
                column: column,
                endColumn: endColumn,
                linePreview: previewText,
                matchRangeInPreview: matchRange,
                isDeclaration: isDecl,
                accessKind: accessKind
            ))
        }

        // Order declarations first, then same-file references, then alphabetically by path and line number.
        built.sort { lhs, rhs in
            if lhs.isDeclaration != rhs.isDeclaration { return lhs.isDeclaration }
            if let canonicalOrigin {
                let lhsOrigin = lhs.fileURL == canonicalOrigin
                let rhsOrigin = rhs.fileURL == canonicalOrigin
                if lhsOrigin != rhsOrigin { return lhsOrigin }
            }
            let pathOrder = lhs.displayPath.localizedStandardCompare(rhs.displayPath)
            if pathOrder != .orderedSame { return pathOrder == .orderedAscending }
            if lhs.lineNumber != rhs.lineNumber { return lhs.lineNumber < rhs.lineNumber }
            return lhs.column < rhs.column
        }

        // Re-index IDs cleanly after sorting.
        self.items = built.enumerated().map { idx, item in
            ReferenceItem(
                id: idx,
                location: item.location,
                fileURL: item.fileURL,
                displayPath: item.displayPath,
                lineNumber: item.lineNumber,
                column: item.column,
                endColumn: item.endColumn,
                linePreview: item.linePreview,
                matchRangeInPreview: item.matchRangeInPreview,
                isDeclaration: item.isDeclaration,
                accessKind: item.accessKind
            )
        }
        rebuildFiltered()

        // Collect unique uncached file URLs, prioritizing the first selected item's file for instant preview.
        var uncachedOrder: [URL] = []
        var seenURLs: Set<URL> = Set(fileCache.keys)
        if let firstURL = selectedItem?.fileURL, seenURLs.insert(firstURL).inserted {
            uncachedOrder.append(firstURL)
        }
        for item in self.items {
            if seenURLs.insert(item.fileURL).inserted {
                uncachedOrder.append(item.fileURL)
            }
        }

        guard !uncachedOrder.isEmpty else {
            isLoadingPreviews = false
            return
        }

        isLoadingPreviews = true
        let urlsToLoad = uncachedOrder
        let sym = symbolName
        let firstPriorityURL = selectedItem?.fileURL
        let batchSize = 12
        let maxConcurrency = 4
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var remaining = urlsToLoad

            // Load the initially selected item's file first so its code preview appears immediately.
            if let firstURL = firstPriorityURL, let idx = remaining.firstIndex(of: firstURL) {
                remaining.remove(at: idx)
                let loaded = await withTaskGroup(of: CachedPreviewFile?.self) { group -> CachedPreviewFile? in
                    group.addTask(priority: .userInitiated) {
                        guard !Task.isCancelled else { return nil }
                        return Self.readFileForPreview(at: firstURL)
                    }
                    return await group.next() ?? nil
                }
                guard !Task.isCancelled, self.generation == currentGen else { return }
                if let loaded {
                    self.fileCache[firstURL] = loaded
                    self.applyLoadedFiles([(firstURL, loaded)], symbolName: sym)
                }
            }

            // Stream remaining files with structured cancellation and coalesce UI rebuilds into batches.
            var start = 0
            while start < remaining.count {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                let end = min(start + batchSize, remaining.count)
                let slice = Array(remaining[start..<end])
                start = end

                let batchLoaded: [(URL, CachedPreviewFile)] = await withTaskGroup(
                    of: (URL, CachedPreviewFile)?.self
                ) { group in
                    var nextIndex = 0
                    let initial = min(maxConcurrency, slice.count)
                    while nextIndex < initial {
                        let url = slice[nextIndex]
                        nextIndex += 1
                        group.addTask(priority: .userInitiated) {
                            guard !Task.isCancelled, let file = Self.readFileForPreview(at: url) else { return nil }
                            return (url, file)
                        }
                    }

                    var results: [(URL, CachedPreviewFile)] = []
                    results.reserveCapacity(slice.count)
                    for await entry in group {
                        if let entry {
                            results.append(entry)
                        }
                        if !Task.isCancelled, nextIndex < slice.count {
                            let url = slice[nextIndex]
                            nextIndex += 1
                            group.addTask(priority: .userInitiated) {
                                guard !Task.isCancelled, let file = Self.readFileForPreview(at: url) else { return nil }
                                return (url, file)
                            }
                        }
                    }
                    return results
                }

                guard !Task.isCancelled, self.generation == currentGen else { return }
                if !batchLoaded.isEmpty {
                    for (url, file) in batchLoaded {
                        self.fileCache[url] = file
                    }
                    self.applyLoadedFiles(batchLoaded, symbolName: sym)
                }
            }

            guard !Task.isCancelled, self.generation == currentGen else { return }
            self.isLoadingPreviews = false
        }
    }

    /// Loads items directly (primarily for unit testing filtering & preview extraction without an `AppStore`).
    func setItemsForTesting(
        symbolName: String,
        title: String,
        items: [ReferenceItem],
        cachedFiles: [URL: CachedPreviewFile] = [:],
        showsAccessFilter: Bool = true
    ) {
        loadTask?.cancel()
        loadTask = nil
        self.symbolName = symbolName
        self.title = title
        self.showsAccessFilter = showsAccessFilter
        self.accessFilter = .all
        self.fileCache = cachedFiles
        self.previewDocuments.removeAll()
        self.previewKey = nil
        self.previewDocument = nil
        self.filterQuery = ""
        self.items = items.map { item in
            guard item.accessKind == .unknown,
                  let cached = cachedFiles[item.fileURL],
                  (item.lineNumber - 1) >= 0,
                  (item.lineNumber - 1) < cached.lines.count else {
                return item
            }
            var copy = item
            copy.accessKind = Self.classifyAccess(
                lines: cached.lines,
                lineIndex: item.lineNumber - 1,
                column: item.column,
                endColumn: item.endColumn,
                symbolName: symbolName,
                isDeclaration: item.isDeclaration,
                language: cached.language
            )
            return copy
        }
        self.selectedIndex = 0
        rebuildFiltered()
    }

    func move(_ delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let next = min(filteredItems.count - 1, max(0, selectedIndex + delta))
        guard next != selectedIndex else { return }
        selectedIndex = next
        updatePreviewForSelection()
    }

    func select(_ index: Int) {
        guard filteredItems.indices.contains(index) else { return }
        selectedIndex = index
        updatePreviewForSelection()
    }

    func activate(_ index: Int? = nil) {
        let targetIndex = index ?? selectedIndex
        guard let store, filteredItems.indices.contains(targetIndex) else { return }
        let item = filteredItems[targetIndex]
        let savedOrigin = origin
        let savedOriginFile = originFileURL
        let savedOriginRepo = originRepoRoot
        store.dismissPopup(restoreFocus: false)
        store.navigateToLSPLocation(
            item.location,
            origin: savedOrigin,
            originFileURL: savedOriginFile,
            originRepoRoot: savedOriginRepo
        )
    }

    func attachPreview(_ container: CodeScrollContainer) {
        previewContainer = container
        container.canvas.codeFont = CodeFont.current(store?.settings ?? .shared)
        container.show(previewDocument, mode: .single, preserveScroll: false)
        positionPreview()
    }

    func applyCodeFont() {
        previewContainer?.canvas.codeFont = CodeFont.current(store?.settings ?? .shared)
    }

    /// Frees cached file contents when the popup closes.
    func release() {
        loadTask?.cancel()
        loadTask = nil
        generation &+= 1
        isLoadingPreviews = false
        fileCache.removeAll()
        previewDocuments.removeAll()
        previewKey = nil
        previewDocument = nil
        previewContainer?.show(nil, mode: .single, preserveScroll: false)
        previewContainer = nil
        previewContext = nil
    }

    private func persistAndRefilter() {
        fileFilter.save(scope: .references, defaults: defaults)
        rebuildFiltered()
    }

    private func rebuildFiltered() {
        rebuildFilteredCount += 1
        let previousID = selectedItem?.id
        let baseMatching = Self.filterItems(
            items,
            query: filterQuery,
            fileFilter: fileFilter,
            compiledFileFilter: compiledFileFilter,
            accessFilter: .all
        )
        var readCount = 0
        var writeCount = 0
        for item in baseMatching {
            switch item.accessKind {
            case .read: readCount += 1
            case .write: writeCount += 1
            case .declaration, .unknown: break
            }
        }
        accessFilterCounts = ReferenceAccessCounts(all: baseMatching.count, read: readCount, write: writeCount)

        let filtered: [ReferenceItem]
        switch accessFilter {
        case .all:
            filtered = baseMatching
        case .read:
            filtered = baseMatching.filter { $0.accessKind == .read }
        case .write:
            filtered = baseMatching.filter { $0.accessKind == .write }
        }
        filteredItems = filtered
        if let previousID, let idx = filtered.firstIndex(where: { $0.id == previousID }) {
            selectedIndex = idx
        } else {
            selectedIndex = 0
        }
        updatePreviewForSelection()
    }

    private func applyLoadedFiles(_ loadedFiles: [(URL, CachedPreviewFile)], symbolName: String) {
        guard !loadedFiles.isEmpty else { return }
        let filesByURL = Dictionary(uniqueKeysWithValues: loadedFiles)
        var didMutate = false
        for i in items.indices {
            guard let file = filesByURL[items[i].fileURL] else { continue }
            let lineIdx = items[i].lineNumber - 1
            guard lineIdx >= 0, lineIdx < file.lines.count else { continue }
            let trimmed = Self.trimLinePreview(
                file.lines[lineIdx],
                column: items[i].column,
                endColumn: items[i].endColumn,
                symbolName: symbolName
            )
            items[i].linePreview = trimmed.text
            items[i].matchRangeInPreview = trimmed.matchRange
            items[i].accessKind = Self.classifyAccess(
                lines: file.lines,
                lineIndex: lineIdx,
                column: items[i].column,
                endColumn: items[i].endColumn,
                symbolName: symbolName,
                isDeclaration: items[i].isDeclaration,
                language: file.language
            )
            didMutate = true
        }
        if didMutate {
            rebuildFiltered()
        } else if let selectedURL = selectedItem?.fileURL, filesByURL[selectedURL] != nil {
            updatePreviewForSelection()
        }
    }

    func updatePreviewForSelection() {
        guard let item = selectedItem,
              let cached = fileCache[item.fileURL] else {
            previewContext = nil
            previewDocument = nil
            previewKey = nil
            previewContainer?.show(nil, mode: .single, preserveScroll: false)
            return
        }
        previewContext = Self.extractContext(
            fileURL: item.fileURL,
            displayPath: item.displayPath,
            lines: cached.lines,
            spans: cached.spans,
            language: cached.language,
            lineNumber: item.lineNumber,
            column: item.column,
            endColumn: item.endColumn,
            symbolName: symbolName
        )

        let doc: DiffDocument
        if let existing = previewDocuments[item.fileURL] {
            doc = existing
        } else {
            let buffer = TextBuffer(lines: cached.lines)
            buffer.spans = cached.spans
            let created = DiffDocument(
                left: .empty,
                right: buffer,
                hunks: [],
                language: cached.language,
                isPlainFile: true
            )
            previewDocuments[item.fileURL] = created
            doc = created
        }

        previewDocument = doc
        if previewKey != item.fileURL || previewContainer?.canvas.document !== doc {
            previewKey = item.fileURL
            previewContainer?.show(doc, mode: .single, preserveScroll: false)
        }
        positionPreview()
    }

    private func positionPreview() {
        guard let container = previewContainer,
              let item = selectedItem,
              let doc = previewDocument,
              case .text = doc.content,
              !doc.right.lines.isEmpty else {
            previewContainer?.canvas.focusLine = nil
            previewContainer?.canvas.setHighlightedRanges([[:], [:]], navigation: [], current: -1)
            return
        }

        let targetID = item.id
        let line = max(0, min(item.lineNumber - 1, doc.right.lines.count - 1))
        container.whenLaidOut { [weak self, weak container] in
            guard let self, let container, self.selectedItem?.id == targetID else { return }
            container.canvas.focusLine = (.right, line)
            container.scroll(toRow: line, fraction: 0.4, animated: false)
        }

        var ranges: [Int: [Range<Int>]] = [:]
        for ref in filteredItems where ref.fileURL == item.fileURL {
            let refLine = ref.lineNumber - 1
            guard refLine >= 0, refLine < doc.right.lines.count else { continue }
            if let range = Self.rawHighlightRange(
                in: doc.right.lines[refLine],
                column: ref.column,
                endColumn: ref.endColumn,
                symbolName: symbolName
            ) {
                ranges[refLine, default: []].append(range)
            }
        }
        let currentRange = Self.rawHighlightRange(
            in: doc.right.lines[line],
            column: item.column,
            endColumn: item.endColumn,
            symbolName: symbolName
        )
        let nav: [SearchMatch] = currentRange.map { [SearchMatch(side: .right, line: line, range: $0)] } ?? []
        container.canvas.setHighlightedRanges([[:], ranges], navigation: nav, current: nav.isEmpty ? -1 : 0)
    }

    // MARK: - Pure Filtering, Snippet & Context Helpers

    /// Filters reference items by access mode, file filter lists/toggles, and space-separated case-insensitive tokens.
    nonisolated static func filterItems(
        _ items: [ReferenceItem],
        query: String,
        fileFilter: PopupFileFilter = PopupFileFilter(),
        compiledFileFilter: CompiledFileFilter = .empty,
        accessFilter: ReferenceAccessFilter = .all
    ) -> [ReferenceItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = trimmed.isEmpty ? [] : trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard accessFilter != .all || fileFilter.isActive || compiledFileFilter.isActive || !tokens.isEmpty else { return items }
        return items.filter { item in
            switch accessFilter {
            case .all: break
            case .read: if item.accessKind != .read { return false }
            case .write: if item.accessKind != .write { return false }
            }
            guard fileFilter.matches(path: item.displayPath) else { return false }
            guard compiledFileFilter.matches(path: item.displayPath) else { return false }
            return tokens.allSatisfy { token in
                item.displayPath.localizedCaseInsensitiveContains(token)
                    || item.linePreview.localizedCaseInsensitiveContains(token)
                    || "\(item.lineNumber)".contains(token)
            }
        }
    }

    /// Classifies a symbol occurrence at `(lineIndex, column..<endColumn)` as `read`, `write`, or `declaration`.
    nonisolated static func classifyAccess(
        lines: [String],
        lineIndex: Int,
        column: Int,
        endColumn: Int,
        symbolName: String = "",
        isDeclaration: Bool = false,
        language: LanguageSpec? = nil
    ) -> ReferenceAccessKind {
        ReferenceAccessClassifier.classify(
            lines: lines,
            lineIndex: lineIndex,
            column: column,
            endColumn: endColumn,
            symbolName: symbolName,
            isDeclaration: isDeclaration,
            language: language
        )
    }

    /// Extracts a multi-line syntax-highlighted context window around `lineNumber` (1-based)
    /// with 4-column tab expansion and remapped syntax/highlight UTF-16 ranges.
    nonisolated static func extractContext(
        fileURL: URL,
        displayPath: String,
        lines: [String],
        spans: [[SyntaxSpan]],
        language: LanguageSpec,
        lineNumber: Int,
        column: Int,
        endColumn: Int,
        symbolName: String = "",
        linesBefore: Int = contextLinesBefore,
        linesAfter: Int = contextLinesAfter
    ) -> ReferencePreviewContext? {
        guard !lines.isEmpty else { return nil }
        let targetIdx = max(0, min(lineNumber - 1, lines.count - 1))
        let startIdx = max(0, targetIdx - max(0, linesBefore))
        let endIdx = min(lines.count - 1, targetIdx + max(0, linesAfter))

        var previewLines: [ReferencePreviewLine] = []
        previewLines.reserveCapacity(endIdx - startIdx + 1)

        for idx in startIdx...endIdx {
            let rawLine = lines[idx]
            let rawSpans = idx < spans.count ? spans[idx] : []
            let isMatched = (idx == targetIdx)
            let rawHighlight = isMatched
                ? rawHighlightRange(in: rawLine, column: column, endColumn: endColumn, symbolName: symbolName)
                : nil

            let expanded = expandTabs(rawLine, spans: rawSpans, highlight: rawHighlight)
            previewLines.append(ReferencePreviewLine(
                id: idx + 1,
                lineNumber: idx + 1,
                text: expanded.text,
                spans: expanded.spans,
                isMatchedLine: isMatched,
                highlightRange: expanded.highlight
            ))
        }

        return ReferencePreviewContext(
            fileURL: fileURL,
            displayPath: displayPath,
            language: language,
            matchedLineNumber: targetIdx + 1,
            lines: previewLines
        )
    }

    /// Computes the UTF-16 highlight range for a symbol reference on a raw line.
    nonisolated static func rawHighlightRange(
        in rawLine: String,
        column: Int,
        endColumn: Int,
        symbolName: String
    ) -> Range<Int>? {
        let lineLen = (rawLine as NSString).length
        let clampedStart = max(0, min(column, lineLen))
        if endColumn > clampedStart {
            return clampedStart..<min(endColumn, lineLen)
        }
        if !symbolName.isEmpty {
            let symLen = (symbolName as NSString).length
            let candidateEnd = min(lineLen, clampedStart + symLen)
            if candidateEnd > clampedStart {
                return clampedStart..<candidateEnd
            }
        }
        return nil
    }

    /// Expands `\t` to 4-column tab stops while accurately remapping UTF-16 `SyntaxSpan`s and highlight range.
    nonisolated static func expandTabs(
        _ line: String,
        spans: [SyntaxSpan],
        highlight: Range<Int>?,
        tabWidth: Int = 4
    ) -> (text: String, spans: [SyntaxSpan], highlight: Range<Int>?) {
        guard line.utf8.contains(9) else {
            return (line, spans, highlight)
        }
        let ns = line as NSString
        let length = ns.length
        var map = [Int](repeating: 0, count: length + 1)
        var units: [unichar] = []
        units.reserveCapacity(length + 16)
        var visualCol = 0

        for i in 0..<length {
            map[i] = units.count
            let c = ns.character(at: i)
            if c == 9 {
                let spaces = tabWidth - (visualCol % tabWidth)
                for _ in 0..<spaces { units.append(32) }
                visualCol += spaces
            } else {
                units.append(c)
                visualCol += 1
            }
        }
        map[length] = units.count

        let expandedText = String(utf16CodeUnits: units, count: units.count)
        let mappedSpans: [SyntaxSpan] = spans.compactMap { span in
            let s0 = max(0, min(Int(span.start), length))
            let s1 = max(s0, min(Int(span.start + span.length), length))
            let newStart = map[s0]
            let newEnd = map[s1]
            guard newEnd > newStart else { return nil }
            return SyntaxSpan(start: Int32(newStart), length: Int32(newEnd - newStart), kind: span.kind)
        }
        let mappedHighlight: Range<Int>? = highlight.flatMap { range in
            let h0 = map[max(0, min(range.lowerBound, length))]
            let h1 = map[max(0, min(range.upperBound, length))]
            return h1 > h0 ? h0..<h1 : nil
        }
        return (expandedText, mappedSpans, mappedHighlight)
    }

    /// Trims leading indentation for single-line reference list rows while keeping the matched symbol visible.
    nonisolated static func trimLinePreview(
        _ rawLine: String,
        column: Int,
        endColumn: Int,
        symbolName: String
    ) -> (text: String, matchRange: Range<Int>?) {
        let ns = rawLine as NSString
        let length = ns.length
        guard length > 0 else { return ("", nil) }

        var rawMatch: Range<Int>? = nil
        let clampedStart = max(0, min(column, length))
        if endColumn > clampedStart {
            rawMatch = clampedStart..<min(endColumn, length)
        } else if !symbolName.isEmpty {
            let symLen = (symbolName as NSString).length
            let candidateEnd = min(length, clampedStart + symLen)
            if candidateEnd > clampedStart {
                rawMatch = clampedStart..<candidateEnd
            }
        }

        var skip = 0
        while skip < length, ns.character(at: skip) == 32 || ns.character(at: skip) == 9 {
            skip += 1
        }
        if let match = rawMatch, match.lowerBound < skip {
            skip = match.lowerBound
        }
        if let match = rawMatch, match.lowerBound - skip > 56 {
            skip = match.lowerBound - 36
        }

        let sliced = skip > 0 ? ns.substring(from: skip) : rawLine
        let shiftedMatch = rawMatch.map { ($0.lowerBound - skip)..<($0.upperBound - skip) }
        let expanded = expandTabs(sliced, spans: [], highlight: shiftedMatch, tabWidth: 2)
        return (expanded.text, expanded.highlight)
    }

    private static func resolveDisplayPath(
        location: LSPLocation,
        originFileURL: URL?,
        originRepoRoot: URL?,
        activeProject: LSPTargetResolver.ProjectRef?,
        openProjects: [LSPTargetResolver.ProjectRef],
        store: AppStore?
    ) -> String {
        guard let rawURL = location.fileURL else { return location.uri }
        let target = LSPTargetResolver.resolve(
            fileURL: rawURL,
            line: max(1, location.range.start.line + 1),
            column: max(0, location.range.start.character),
            originFileURL: originFileURL,
            originRepoRoot: originRepoRoot,
            activeProject: activeProject,
            openProjects: openProjects
        )
        switch target {
        case .activeProject(_, let rel, _, _, _):
            return rel
        case .otherProject(let projectID, let rel, _, _, _):
            if let name = store?.project(projectID)?.name, !name.isEmpty {
                return "\(name)/\(rel)"
            }
            return rel
        case .externalReadOnly(_, _, _, let display, _, _):
            return display
        }
    }

    nonisolated private static func readFileForPreview(at url: URL) -> CachedPreviewFile? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= DiffLoader.maxTextBytes,
              !TextCodec.looksBinary(data) else {
            return nil
        }
        let text = TextCodec.decode(data)
        let lines = TextCodec.splitLines(text)
        let language = LanguageSpec.detect(path: url.path)
        let spans = Highlighter.highlight(lines, language: language)
        return CachedPreviewFile(lines: lines, language: language, spans: spans)
    }
}

// MARK: - AppStore LSP Navigation

/// Go-to-definition (`⌘+Click` / context menu), Find All References + Preview Picker,
/// cross-repo (`go.work`) / external read-only file navigation, and Back (`⌘[`) / Forward (`⌘]`) jump stack.
extension AppStore {
    var canNavigateBack: Bool {
        jumpHistory.hasGoBack(
            allowingAgentSessions: !AppEnvironment.isAppStore && settings.agentLayoutMode == .replaceViewer,
            where: { self.jumpLocationBelongsToActiveProject($0) }
        )
    }
    var canNavigateForward: Bool {
        jumpHistory.hasGoForward(
            allowingAgentSessions: !AppEnvironment.isAppStore && settings.agentLayoutMode == .replaceViewer,
            where: { self.jumpLocationBelongsToActiveProject($0) }
        )
    }

    /// Clears external read-only file mode when the user switches files, tabs, commits, or projects.
    func exitExternalFileMode() {
        if externalRequest != nil { externalRequest = nil }
    }

    /// Cancels any in-flight LSP definition/implementation/typeDefinition/references lookup when the viewer changes files.
    func cancelPendingLSPNavigation() {
        definitionTask?.cancel()
        definitionTask = nil
    }

    private struct ResolvedLSPQueryTarget {
        let request: DiffRequest
        let documentLoadGeneration: UInt64
        let fileURL: URL
        let repoRoot: URL?
        let language: LanguageSpec
        let line: Int
        let character: Int
        let text: String?
        let symbolName: String
        let symbolRange: Range<Int>?
        let isLiveDocument: Bool
    }

    private func isLSPQueryStillValid(for resolved: ResolvedLSPQueryTarget) -> Bool {
        guard viewer.documentLoadGeneration == resolved.documentLoadGeneration,
              viewer.request == resolved.request else { return false }
        if resolved.isLiveDocument {
            return viewer.lspDocument?.fileURL == resolved.fileURL
        }
        return true
    }

    private func resolveLSPQueryTarget(
        line: Int,
        character: Int,
        emptyToast: String = L("No definition found", "未找到定义")
    ) async -> ResolvedLSPQueryTarget? {
        guard AppEnvironment.hasLSP,
              viewer.isCurrentDocumentLSPEnabled,
              let request = viewer.request,
              let doc = viewer.document,
              case .text = doc.content else {
            return nil
        }

        let loadGen = viewer.documentLoadGeneration
        let symbol = symbolAt(line: line, utf16Column: character)

        if request.isLiveFile {
            guard let active = await viewer.ensureLSPDocumentSynced() else { return nil }
            guard !Task.isCancelled,
                  viewer.documentLoadGeneration == loadGen,
                  viewer.request == request,
                  viewer.lspDocument?.fileURL == active.fileURL else {
                return nil
            }
            let liveText = viewer.document?.right.lines.joined(separator: "\n")
            return ResolvedLSPQueryTarget(
                request: request,
                documentLoadGeneration: loadGen,
                fileURL: active.fileURL,
                repoRoot: active.repoRoot,
                language: active.language,
                line: line,
                character: character,
                text: liveText,
                symbolName: symbol?.name ?? "",
                symbolRange: symbol?.range,
                isLiveDocument: true
            )
        }

        // Historical commit view: resolve against the current working-tree file on disk without
        // sending historical snapshot text via didOpen (which would overwrite live LSP buffers).
        guard let symbol else {
            showToast(emptyToast)
            return nil
        }

        let fileURL = LSPURI.canonicalFileURL(request.fileURL)
        let repoRoot = (request.lspRepoRoot ?? request.root)
        let canonicalRepoRoot = LSPURI.canonicalFileURL(repoRoot)
        let clickedLineText = doc.right.lines.indices.contains(line) ? doc.right.lines[line] : ""
        let offsetInSymbol = max(0, min(character - symbol.range.lowerBound, max(0, symbol.range.count - 1)))

        let diskLines: [String]? = await Task.detached(priority: .userInitiated) {
            if let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber,
               fileSize.intValue > DiffLoader.maxTextBytes {
                return nil
            }
            guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
                  data.count <= DiffLoader.maxTextBytes,
                  !TextCodec.looksBinary(data) else {
                return nil
            }
            return TextCodec.splitLines(TextCodec.decode(data))
        }.value

        guard !Task.isCancelled,
              viewer.documentLoadGeneration == loadGen,
              viewer.request == request,
              viewer.document === doc else { return nil }
        guard let diskLines,
              let mapped = LSPNavigationHelper.mapSymbolToWorkingTree(
                  symbolName: symbol.name,
                  clickedLineText: clickedLineText,
                  clickedLine: line,
                  clickedStartColumn: symbol.range.lowerBound,
                  offsetInSymbol: offsetInSymbol,
                  diskLines: diskLines
              ) else {
            showToast(L("Symbol not found in current working tree", "当前工作区文件中未找到该符号"))
            return nil
        }

        return ResolvedLSPQueryTarget(
            request: request,
            documentLoadGeneration: loadGen,
            fileURL: fileURL,
            repoRoot: canonicalRepoRoot,
            language: doc.language,
            line: mapped.line,
            character: mapped.character,
            text: nil,
            symbolName: symbol.name,
            symbolRange: mapped.symbolRange,
            isLiveDocument: false
        )
    }

    /// Smart `⌘+Click` handler:
    /// - If the clicked position IS the symbol's definition/declaration, queries `textDocument/references`
    ///   and opens the References Picker Popup with preview.
    /// - If the clicked position is a reference, jumps directly to a single definition or opens the picker
    ///   when multiple definitions are returned.
    func smartLSPNavigate(line: Int, character: Int) {
        guard AppEnvironment.hasLSP, viewer.isCurrentDocumentLSPEnabled else { return }
        let lsp = viewer.lspManager

        definitionTask?.cancel()
        definitionTask = Task { @MainActor [weak self] in
            guard let self, let resolved = await self.resolveLSPQueryTarget(line: line, character: character) else { return }
            let origin = self.makeJumpLocation(
                from: resolved.request,
                line1Based: line + 1,
                column: character
            )
            let rawDefs = await lsp.definition(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
            guard !Task.isCancelled, self.isLSPQueryStillValid(for: resolved) else { return }

            let defs = LSPManager.deduplicateLocations(rawDefs).filter { $0.fileURL != nil }
            let isOnDef = LSPNavigationHelper.isPositionOnDefinition(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                symbolRange: resolved.symbolRange,
                definitions: defs
            )

            if isOnDef {
                var refs = await lsp.references(
                    fileURL: resolved.fileURL,
                    line: resolved.line,
                    character: resolved.character,
                    includeDeclaration: false,
                    text: resolved.text,
                    language: resolved.language,
                    repoRoot: resolved.repoRoot
                )
                guard !Task.isCancelled, self.isLSPQueryStillValid(for: resolved) else { return }

                refs = refs.filter { $0.fileURL != nil }
                if refs.isEmpty {
                    // Fallback: some servers require includeDeclaration: true; filter out the clicked definition itself.
                    let allRefs = await lsp.references(
                        fileURL: resolved.fileURL,
                        line: resolved.line,
                        character: resolved.character,
                        includeDeclaration: true,
                        text: resolved.text,
                        language: resolved.language,
                        repoRoot: resolved.repoRoot
                    ).filter { $0.fileURL != nil }
                    guard !Task.isCancelled, self.isLSPQueryStillValid(for: resolved) else { return }

                    let nonSelf = allRefs.filter { loc in
                        !LSPNavigationHelper.isPositionOnDefinition(
                            fileURL: resolved.fileURL,
                            line: resolved.line,
                            character: resolved.character,
                            symbolRange: resolved.symbolRange,
                            definitions: [loc]
                        )
                    }
                    refs = nonSelf
                }

                guard !refs.isEmpty else {
                    self.showToast(L("No references found", "未找到引用"))
                    return
                }

                let name = resolved.symbolName
                let title = name.isEmpty
                    ? L("References", "所有引用")
                    : L("References to \(name)", "引用：\(name)")
                self.presentReferencesPicker(
                    symbolName: name,
                    title: title,
                    locations: refs,
                    declarations: defs,
                    showsAccessFilter: true,
                    origin: origin,
                    originFileURL: resolved.fileURL,
                    originRepoRoot: resolved.repoRoot
                )
                return
            }

            guard !defs.isEmpty else {
                self.showToast(L("No definition found", "未找到定义"))
                return
            }

            if defs.count == 1 {
                self.navigateToLSPLocation(
                    defs[0],
                    origin: origin,
                    originFileURL: resolved.fileURL,
                    originRepoRoot: resolved.repoRoot
                )
            } else {
                let name = resolved.symbolName
                let title = name.isEmpty
                    ? L("Definitions", "声明列表")
                    : L("Definitions of \(name)", "声明：\(name)")
                self.presentReferencesPicker(
                    symbolName: name,
                    title: title,
                    locations: defs,
                    declarations: defs,
                    origin: origin,
                    originFileURL: resolved.fileURL,
                    originRepoRoot: resolved.repoRoot
                )
            }
        }
    }

    private func navigateToLSPSymbolTargets(
        atLine line: Int,
        utf16Column character: Int,
        emptyToast: String,
        pickerTitle: @escaping @MainActor (String) -> String,
        passTargetsAsDeclarations: Bool,
        query: @escaping @MainActor (LSPManager, ResolvedLSPQueryTarget) async -> [LSPLocation]
    ) {
        guard AppEnvironment.hasLSP, viewer.isCurrentDocumentLSPEnabled else { return }
        let lsp = viewer.lspManager

        definitionTask?.cancel()
        definitionTask = Task { @MainActor [weak self] in
            guard let self,
                  let resolved = await self.resolveLSPQueryTarget(
                      line: line,
                      character: character,
                      emptyToast: emptyToast
                  ) else { return }
            let origin = self.makeJumpLocation(
                from: resolved.request,
                line1Based: line + 1,
                column: character
            )
            let rawTargets = await query(lsp, resolved)
            guard !Task.isCancelled, self.isLSPQueryStillValid(for: resolved) else { return }

            let targets = LSPManager.deduplicateLocations(rawTargets).filter { $0.fileURL != nil }
            guard !targets.isEmpty else {
                self.showToast(emptyToast)
                return
            }

            if targets.count == 1 {
                self.navigateToLSPLocation(
                    targets[0],
                    origin: origin,
                    originFileURL: resolved.fileURL,
                    originRepoRoot: resolved.repoRoot
                )
            } else {
                let name = resolved.symbolName
                self.presentReferencesPicker(
                    symbolName: name,
                    title: pickerTitle(name),
                    locations: targets,
                    declarations: passTargetsAsDeclarations ? targets : [],
                    origin: origin,
                    originFileURL: resolved.fileURL,
                    originRepoRoot: resolved.repoRoot
                )
            }
        }
    }

    /// Explicit "Go to Definition" (e.g. from context menu): always resolves `textDocument/definition`.
    func goToDefinition(atLine line: Int, utf16Column character: Int) {
        navigateToLSPSymbolTargets(
            atLine: line,
            utf16Column: character,
            emptyToast: L("No definition found", "未找到定义"),
            pickerTitle: { name in
                name.isEmpty ? L("Definitions", "声明列表") : L("Definitions of \(name)", "声明：\(name)")
            },
            passTargetsAsDeclarations: true
        ) { lsp, resolved in
            await lsp.definition(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
        }
    }

    /// Compatibility overload forwarding to `goToDefinition(atLine:utf16Column:)`.
    func goToDefinition(line: Int, character: Int) {
        goToDefinition(atLine: line, utf16Column: character)
    }

    /// Explicit "Go to Implementation" (`gi` / `gu` / `⌥⌘+Click` / context menu):
    /// resolves `textDocument/implementation` (interface <-> concrete implementations).
    func goToImplementation(atLine line: Int, utf16Column character: Int) {
        navigateToLSPSymbolTargets(
            atLine: line,
            utf16Column: character,
            emptyToast: L("No implementations found", "未找到实现"),
            pickerTitle: { name in
                name.isEmpty ? L("Implementations", "实现列表") : L("Implementations of \(name)", "实现：\(name)")
            },
            passTargetsAsDeclarations: false
        ) { lsp, resolved in
            await lsp.implementation(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
        }
    }

    /// Explicit "Go to Type Definition" (`gy` / context menu / Command):
    /// resolves `textDocument/typeDefinition` (variable, parameter, or field -> its type/struct definition).
    func goToTypeDefinition(atLine line: Int, utf16Column character: Int) {
        navigateToLSPSymbolTargets(
            atLine: line,
            utf16Column: character,
            emptyToast: L("No type definition found", "未找到类型定义"),
            pickerTitle: { name in
                name.isEmpty ? L("Type Definitions", "类型定义列表") : L("Type Definition of \(name)", "类型定义：\(name)")
            },
            passTargetsAsDeclarations: false
        ) { lsp, resolved in
            await lsp.typeDefinition(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
        }
    }

    /// Explicit "Find All References" (e.g. from context menu): resolves `textDocument/references`
    /// with `includeDeclaration: true` and presents the References Picker Popup with preview.
    func findAllReferences(atLine line: Int, utf16Column character: Int) {
        guard AppEnvironment.hasLSP, viewer.isCurrentDocumentLSPEnabled else { return }
        let lsp = viewer.lspManager

        definitionTask?.cancel()
        definitionTask = Task { @MainActor [weak self] in
            guard let self,
                  let resolved = await self.resolveLSPQueryTarget(
                      line: line,
                      character: character,
                      emptyToast: L("No references found", "未找到引用")
                  ) else { return }
            let origin = self.makeJumpLocation(
                from: resolved.request,
                line1Based: line + 1,
                column: character
            )
            async let refsTask = lsp.references(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                includeDeclaration: true,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
            async let defsTask = lsp.definition(
                fileURL: resolved.fileURL,
                line: resolved.line,
                character: resolved.character,
                text: resolved.text,
                language: resolved.language,
                repoRoot: resolved.repoRoot
            )
            let (rawRefs, rawDefs) = await (refsTask, defsTask)
            guard !Task.isCancelled, self.isLSPQueryStillValid(for: resolved) else { return }

            let refs = LSPManager.deduplicateLocations(rawRefs).filter { $0.fileURL != nil }
            guard !refs.isEmpty else {
                self.showToast(L("No references found", "未找到引用"))
                return
            }

            let name = resolved.symbolName
            let title = name.isEmpty
                ? L("References", "所有引用")
                : L("References to \(name)", "引用：\(name)")
            self.presentReferencesPicker(
                symbolName: name,
                title: title,
                locations: refs,
                declarations: rawDefs,
                showsAccessFilter: true,
                origin: origin,
                originFileURL: resolved.fileURL,
                originRepoRoot: resolved.repoRoot
            )
        }
    }

    /// Presents the References / Definitions picker popup with code preview.
    func presentReferencesPicker(
        symbolName: String,
        title: String,
        locations: [LSPLocation],
        declarations: [LSPLocation] = [],
        showsAccessFilter: Bool = false,
        origin: JumpLocation?,
        originFileURL: URL?,
        originRepoRoot: URL?
    ) {
        references.prepare(
            symbolName: symbolName,
            title: title,
            locations: locations,
            declarations: declarations,
            showsAccessFilter: showsAccessFilter,
            origin: origin,
            originFileURL: originFileURL,
            originRepoRoot: originRepoRoot
        )
        present(.references)
    }

    /// Navigates to an `LSPLocation` (active repo, other open project, `go.work` sibling repo, or external file),
    /// pushing `origin` onto `jumpHistory` when moving to a new file or line.
    func navigateToLSPLocation(
        _ location: LSPLocation,
        origin: JumpLocation?,
        originFileURL: URL?,
        originRepoRoot: URL?
    ) {
        guard let targetURL = location.fileURL else {
            showToast(L("No definition found", "未找到定义"))
            return
        }

        let canonicalTarget = LSPURI.canonicalFileURL(targetURL)
        let targetLine0 = location.range.start.line
        let targetCol = max(0, location.range.start.character)
        let targetLine1 = max(1, targetLine0 + 1)

        if let currentRequest = viewer.request,
           currentRequest.isLiveFile,
           LSPURI.canonicalFileURL(currentRequest.fileURL) == canonicalTarget,
           let doc = viewer.document,
           case .text = doc.content,
           !viewer.isLoading {
            if let origin,
               (origin.fileURL != canonicalTarget || origin.line != targetLine1),
               jumpLocationBelongsToActiveProject(origin) {
                jumpHistory.push(origin)
            }
            viewer.reveal(line: targetLine1, column: targetCol)
            viewer.focusCanvas()
            return
        }

        let activeRef = currentProject.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) }
        let openRefs = projects.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) }
        let fallbackOriginFile = originFileURL ?? viewer.lspDocument?.fileURL ?? canonicalTarget
        let fallbackOriginRepo = originRepoRoot ?? viewer.lspDocument?.repoRoot
        guard let target = LSPTargetResolver.resolve(
            location: location,
            originFileURL: fallbackOriginFile,
            originRepoRoot: fallbackOriginRepo,
            activeProject: activeRef,
            openProjects: openRefs
        ) else {
            showToast(L("No definition found", "未找到定义"))
            return
        }

        // Cross-project jumps switch to another project; keep each project's jump history isolated.
        if case .otherProject = target {
            // Do not record across project boundaries or wipe the outgoing project's forward stack.
        } else if let origin, jumpLocationBelongsToActiveProject(origin) {
            jumpHistory.push(origin)
        }
        isNavigatingJumpHistory = true
        defer { isNavigatingJumpHistory = false }
        navigate(to: target)
    }

    /// Records an in-file jump origin (`line0Based`, `column`) on the unified jump list unless currently walking jump history.
    func recordJumpOrigin(line0Based: Int, column: Int) {
        guard !isNavigatingJumpHistory,
              let request = viewer.request,
              requestBelongsToActiveProject(request) else { return }
        let origin = makeJumpLocation(from: request, line1Based: line0Based + 1, column: column)
        jumpHistory.push(origin)
    }

    /// Records a cross-file jump origin (`previousRequest`, `line0Based`, `column`) unless currently walking jump history.
    func recordJumpOrigin(from request: DiffRequest, line0Based: Int, column: Int) {
        guard !isNavigatingJumpHistory,
              requestBelongsToActiveProject(request) else { return }
        let origin = makeJumpLocation(from: request, line1Based: line0Based + 1, column: column)
        jumpHistory.push(origin)
    }

    /// Records the current viewer caret as a jump origin when jumping to a different 1-based line in the same file.
    func recordCurrentJumpOriginIfDifferent(targetLine1Based: Int) {
        guard !isNavigatingJumpHistory,
              let request = viewer.request,
              requestBelongsToActiveProject(request) else { return }
        let pos = viewer.currentCaretPosition()
        guard targetLine1Based != pos.row + 1 else { return }
        let origin = makeJumpLocation(from: request, line1Based: pos.row + 1, column: pos.column)
        jumpHistory.push(origin)
    }

    /// `<C-o>` / `⌘[`: Navigates back to the previous recorded jump location within the active project.
    func navigateBack() {
        pruneInvalidAgentTargetsFromJumpHistory()
        let current = currentJumpLocation().flatMap { jumpLocationBelongsToActiveProject($0) ? $0 : nil }
        guard let target = jumpHistory.back(
            from: current,
            matching: { self.jumpLocationBelongsToActiveProject($0) }
        ) else { return }
        definitionTask?.cancel()
        isNavigatingJumpHistory = true
        defer { isNavigatingJumpHistory = false }
        jumpToLocation(target)
    }

    /// `<C-i>` / `⌘]`: Navigates forward to the next recorded jump location within the active project.
    func navigateForward() {
        pruneInvalidAgentTargetsFromJumpHistory()
        let current = currentJumpLocation().flatMap { jumpLocationBelongsToActiveProject($0) ? $0 : nil }
        guard let target = jumpHistory.forward(
            from: current,
            matching: { self.jumpLocationBelongsToActiveProject($0) }
        ) else { return }
        definitionTask?.cancel()
        isNavigatingJumpHistory = true
        defer { isNavigatingJumpHistory = false }
        jumpToLocation(target)
    }

    // MARK: - Navigation Helpers

    func currentReplaceModeAgentJumpTarget() -> AgentSessionJumpTarget? {
        guard !AppEnvironment.isAppStore, settings.agentLayoutMode == .replaceViewer else { return nil }
        if let sideID = agentWorkspace.activeSideChatThreadID,
           !agentWorkspace.isSideChatMinimizedToOrb,
           let side = agentWorkspace.threads.first(where: { $0.id == sideID && !$0.isArchived && !$0.isSettled }) {
            let ownerID = owningProject(forThread: side)?.id ?? currentProject?.id
            return AgentSessionJumpTarget(kind: .thread(side.id), projectID: ownerID)
        }
        if let thread = agentWorkspace.selectedThread, !thread.isArchived, !thread.isSettled {
            let ownerID = owningProject(forThread: thread)?.id ?? currentProject?.id
            return AgentSessionJumpTarget(kind: .thread(thread.id), projectID: ownerID)
        }
        if let draft = agentWorkspace.activeDraft {
            let ownerID = owningProject(forDraft: draft)?.id ?? currentProject?.id
            return AgentSessionJumpTarget(kind: .draft(draft.id), projectID: ownerID)
        }
        return nil
    }

    func isAgentJumpTargetValid(_ target: AgentSessionJumpTarget) -> Bool {
        guard !AppEnvironment.isAppStore,
              settings.agentLayoutMode == .replaceViewer else {
            return false
        }
        switch target.kind {
        case .thread(let threadID):
            guard let thread = agentWorkspace.threads.first(where: { $0.id == threadID }) else {
                return false
            }
            return !thread.isArchived && !thread.isSettled
        case .draft(let draftID):
            return agentWorkspace.draftThreads.contains(where: { $0.id == draftID })
                || agentWorkspace.pendingDraft?.id == draftID
        }
    }

    func noteOutgoingViewerRequestBeforeProjectSwitch(from oldProjectID: UUID?, to newProjectID: UUID?) {
        guard oldProjectID != newProjectID else { return }
        guard let req = viewer.request else {
            suppressedOutgoingViewerRequestOnProjectSwitch = nil
            return
        }
        if let existing = suppressedOutgoingViewerRequestOnProjectSwitch, existing.request == req {
            return
        }
        suppressedOutgoingViewerRequestOnProjectSwitch = (request: req, fromProjectID: oldProjectID)
    }

    func requestBelongsToActiveProject(_ request: DiffRequest) -> Bool {
        if let suppressed = suppressedOutgoingViewerRequestOnProjectSwitch,
           suppressed.request == request,
           suppressed.fromProjectID != selectedProjectID {
            return false
        }
        if request.isExternalFile {
            return true
        }
        let canonicalRoot = LSPURI.canonicalFileURL(request.root)
        if let owningProject = projects.first(where: { LSPURI.canonicalFileURL($0.url) == canonicalRoot }) {
            return owningProject.id == selectedProjectID
        }
        return true
    }

    func jumpLocationBelongsToActiveProject(_ location: JumpLocation) -> Bool {
        if let agentTarget = location.agentSession {
            return agentTarget.projectID == selectedProjectID
        }
        if let request = location.request {
            if request.isExternalFile {
                return location.projectID == selectedProjectID
            }
            let canonicalRoot = LSPURI.canonicalFileURL(request.root)
            if let owningProject = projects.first(where: { LSPURI.canonicalFileURL($0.url) == canonicalRoot }) {
                return owningProject.id == selectedProjectID
            }
            return location.projectID == selectedProjectID
        }
        return location.projectID == selectedProjectID
    }

    func mutateAllJumpHistories(_ body: (inout JumpHistory) -> Void) {
        let projectIDs = Array(jumpHistoriesByProjectID.keys)
        for id in projectIDs {
            var history = jumpHistoriesByProjectID[id] ?? JumpHistory()
            body(&history)
            jumpHistoriesByProjectID[id] = history
        }
        body(&noProjectJumpHistory)
    }

    func recordViewerJumpOriginBeforeEnteringReplaceAgent() {
        guard !AppEnvironment.isAppStore,
              !isNavigatingJumpHistory,
              settings.agentLayoutMode == .replaceViewer,
              !agentPaneVisible,
              let origin = currentJumpLocation(),
              jumpLocationBelongsToActiveProject(origin) else {
            return
        }
        jumpHistory.push(origin)
    }

    func removeAgentSessionFromNavigationHistory(threadID: UUID) {
        mutateAllJumpHistories { $0.removeAgentThread(threadID) }
        if replaceViewerReturnAgentSession?.threadID == threadID {
            replaceViewerReturnAgentSession = nil
        }
    }

    func removeAgentSessionFromNavigationHistory(draftID: UUID) {
        mutateAllJumpHistories { $0.removeAgentDraft(draftID) }
        if replaceViewerReturnAgentSession?.draftID == draftID {
            replaceViewerReturnAgentSession = nil
        }
    }

    func pruneInvalidAgentTargetsFromJumpHistory() {
        if AppEnvironment.isAppStore || settings.agentLayoutMode != .replaceViewer {
            mutateAllJumpHistories { $0.removeAllAgentSessions() }
            replaceViewerReturnAgentSession = nil
            return
        }
        mutateAllJumpHistories { history in
            history.pruneAgentSessions { target in
                !isAgentJumpTargetValid(target)
            }
        }
        if let ret = replaceViewerReturnAgentSession, !isAgentJumpTargetValid(ret) {
            replaceViewerReturnAgentSession = nil
        }
    }

    func returnToReplaceAgentSessionAfterClosingViewerIfNeeded() {
        guard !AppEnvironment.isAppStore,
              settings.agentLayoutMode == .replaceViewer else {
            replaceViewerReturnAgentSession = nil
            return
        }
        guard let target = replaceViewerReturnAgentSession else { return }
        replaceViewerReturnAgentSession = nil
        guard isAgentJumpTargetValid(target) else {
            pruneInvalidAgentTargetsFromJumpHistory()
            return
        }
        jumpHistory.removeTrailingAgentSession(target)
        openAgentJumpTarget(target)
    }

    private func openAgentJumpTarget(_ target: AgentSessionJumpTarget) {
        guard isAgentJumpTargetValid(target) else { return }
        suppressedOutgoingViewerRequestForReplaceAgent = nil
        switch target.kind {
        case .thread(let threadID):
            openAgentThreadInPanel(threadID, recordJumpOrigin: false)
        case .draft(let draftID):
            selectAgentDraftFromUI(draftID, recordJumpOrigin: false)
        }
    }

    private func symbolAt(line: Int, utf16Column: Int) -> (name: String, range: Range<Int>)? {
        guard let doc = viewer.document,
              case .text = doc.content,
              line >= 0,
              line < doc.right.lines.count else { return nil }
        return LSPNavigationHelper.extractSymbol(in: doc.right.lines[line], at: utf16Column)
    }

    private func currentJumpLocation() -> JumpLocation? {
        if isAgentReplacingMainViewer {
            guard let agentTarget = currentReplaceModeAgentJumpTarget() else { return nil }
            return .agentSession(agentTarget)
        }
        guard let request = viewer.request else { return nil }
        let pos = viewer.currentCaretPosition()
        return makeJumpLocation(from: request, line1Based: pos.row + 1, column: pos.column)
    }

    func makeJumpLocation(from request: DiffRequest, line1Based: Int, column: Int) -> JumpLocation {
        let canonicalFile = LSPURI.canonicalFileURL(request.fileURL)
        let groupHunks = viewer.request == request ? viewer.highlightedGroupHunks : nil
        let isMarkdownPreview: Bool = {
            guard request.isDirectFile,
                  LanguageSpec.detect(path: request.path).family == .markdown else {
                return false
            }
            if viewer.request == request {
                return viewer.isMarkdownRendered
            }
            return viewer.rememberedMarkdownRendered(for: request) ?? viewer.isMarkdownRendered
        }()
        if request.isExternalFile {
            return JumpLocation(
                fileURL: canonicalFile,
                projectID: selectedProjectID,
                relativePath: nil,
                line: max(1, line1Based),
                column: max(0, column),
                isExternal: true,
                request: request,
                groupHunks: groupHunks,
                isMarkdownRendered: isMarkdownPreview
            )
        }
        let canonicalRoot = LSPURI.canonicalFileURL(request.root)
        let project = projects.first { LSPURI.canonicalFileURL($0.url) == canonicalRoot } ?? currentProject
        let preservesChangesSelection = request.source == .file
            && project?.browsedPath == request.path
            && (project?.browsedPreservesChangesSelection ?? false)
        return JumpLocation(
            fileURL: canonicalFile,
            projectID: project?.id,
            relativePath: request.path,
            line: max(1, line1Based),
            column: max(0, column),
            isExternal: false,
            request: request,
            groupHunks: groupHunks,
            projectTabRaw: project?.tab.rawValue,
            isMarkdownRendered: isMarkdownPreview,
            preservesChangesSelection: preservesChangesSelection
        )
    }

    private func navigate(to target: LSPNavigationTarget) {
        switch target {
        case .activeProject(let projectID, let relativePath, _, let line, let column):
            guard let project = projects.first(where: { $0.id == projectID }) ?? currentProject else { return }
            exitExternalFileMode()
            openFileForLSP(in: project, path: relativePath, line: line, column: column)
            viewer.focusCanvas()

        case .otherProject(let projectID, let relativePath, _, let line, let column):
            guard let project = projects.first(where: { $0.id == projectID }) else { return }
            exitExternalFileMode()
            uncollapseAncestors(of: project)
            openFileForLSP(in: project, path: relativePath, line: line, column: column)
            viewer.focusCanvas()

        case .externalReadOnly(let fileURL, let repoRoot, let workspaceRoot, let displayPath, let line, let column):
            openExternalFile(
                fileURL: fileURL,
                repoRoot: repoRoot,
                workspaceRoot: workspaceRoot,
                displayPath: displayPath,
                line: line,
                column: column
            )
        }
    }

    private func jumpToLocation(_ location: JumpLocation) {
        guard jumpLocationBelongsToActiveProject(location) else { return }
        if let agentTarget = location.agentSession {
            guard isAgentJumpTargetValid(agentTarget) else {
                pruneInvalidAgentTargetsFromJumpHistory()
                return
            }
            replaceViewerReturnAgentSession = nil
            openAgentJumpTarget(agentTarget)
            return
        }

        if let savedRequest = location.request {
            let isDirectMarkdown = savedRequest.isDirectFile
                && LanguageSpec.detect(path: savedRequest.path).family == .markdown
            let targetLine: Int? = (isDirectMarkdown && location.isMarkdownRendered) ? nil : location.line
            let targetColumn: Int? = (isDirectMarkdown && location.isMarkdownRendered) ? nil : location.column

            if viewer.request == savedRequest,
               viewer.highlightedGroupHunks == location.groupHunks,
               viewer.document != nil,
               !viewer.isLoading {
                showViewerFromReplaceAgentIfNeeded()
                if !savedRequest.isExternalFile {
                    let canonicalRoot = LSPURI.canonicalFileURL(savedRequest.root)
                    if let project = location.projectID.flatMap({ id in projects.first { $0.id == id } })
                        ?? projects.first(where: { LSPURI.canonicalFileURL($0.url) == canonicalRoot }) {
                        syncChangesSelection(
                            for: savedRequest,
                            in: project,
                            preserveIfUnchanged: location.preservesChangesSelection
                        )
                    }
                }
                if isDirectMarkdown {
                    viewer.setMarkdownRendered(
                        location.isMarkdownRendered,
                        persistGlobalDefault: false,
                        forDocumentKey: ViewerModel.markdownDocumentKey(for: savedRequest)
                    )
                    if location.isMarkdownRendered {
                        viewer.resignCanvasFocusIfNeededForMarkdownPreview()
                        return
                    }
                }
                viewer.reveal(line: location.line, column: location.column, resetVimToNormal: true)
                viewer.focusCanvas()
                return
            }
            if savedRequest.isExternalFile {
                showViewerFromReplaceAgentIfNeeded()
                externalRequest = savedRequest
                viewer.setBaseStamp(nil)
                syncGroupHunkFilter(nil, for: savedRequest)
                if isDirectMarkdown {
                    viewer.setMarkdownRendered(
                        location.isMarkdownRendered,
                        persistGlobalDefault: false,
                        forDocumentKey: ViewerModel.markdownDocumentKey(for: savedRequest)
                    )
                }
                viewer.open(savedRequest, line: targetLine, column: targetColumn)
                viewer.focusCanvas()
                return
            }
            let canonicalRoot = LSPURI.canonicalFileURL(savedRequest.root)
            if let project = location.projectID.flatMap({ id in projects.first { $0.id == id } })
                ?? projects.first(where: { LSPURI.canonicalFileURL($0.url) == canonicalRoot }) {
                switchSelectedProjectForNavigation(to: project, showViewer: true)
                exitExternalFileMode()
                pendingGroupHunkFocus = nil
                if let tabRaw = location.projectTabRaw, let tab = ProjectTab(rawValue: tabRaw), project.tab != tab {
                    project.tab = tab
                }
                if savedRequest.source == .file {
                    project.browsedPath = savedRequest.path
                    project.browsedPreservesChangesSelection = location.preservesChangesSelection
                    markInChanges(
                        savedRequest.path,
                        in: project,
                        preserveIfUnchanged: location.preservesChangesSelection
                    )
                } else {
                    project.browsedPath = nil
                    syncChangesSelection(for: savedRequest, in: project, preserveIfUnchanged: false)
                }
                viewer.setBaseStamp(savedRequest.isCommitDiff ? nil : project.status.headOID)
                syncGroupHunkFilter(location.groupHunks, for: savedRequest)
                if isDirectMarkdown {
                    viewer.setMarkdownRendered(
                        location.isMarkdownRendered,
                        persistGlobalDefault: false,
                        forDocumentKey: ViewerModel.markdownDocumentKey(for: savedRequest)
                    )
                }
                viewer.open(savedRequest, line: targetLine, column: targetColumn, preserveScroll: false)
                follow(savedRequest.path, in: project)
                viewer.focusCanvas()
                return
            }
        }

        let targetURL = LSPURI.canonicalFileURL(location.fileURL)
        if let currentRequest = viewer.request,
           currentRequest.isLiveFile,
           LSPURI.canonicalFileURL(currentRequest.fileURL) == targetURL,
           viewer.document != nil,
           !viewer.isLoading {
            // Same currently open file: restore exact caret + scroll in-place without reloading from disk or losing edits.
            showViewerFromReplaceAgentIfNeeded()
            if currentRequest.isDirectFile,
               LanguageSpec.detect(path: currentRequest.path).family == .markdown {
                viewer.setMarkdownRendered(
                    location.isMarkdownRendered,
                    persistGlobalDefault: false,
                    forDocumentKey: ViewerModel.markdownDocumentKey(for: currentRequest)
                )
                if location.isMarkdownRendered {
                    viewer.resignCanvasFocusIfNeededForMarkdownPreview()
                    return
                }
            }
            viewer.reveal(line: location.line, column: location.column, resetVimToNormal: true)
            viewer.focusCanvas()
            return
        }

        let isFallbackMarkdownPreview = location.isMarkdownRendered
            && LanguageSpec.detect(path: location.fileURL.path).family == .markdown
        let fallbackLine: Int? = isFallbackMarkdownPreview ? nil : location.line
        let fallbackCol: Int? = isFallbackMarkdownPreview ? nil : location.column

        if !location.isExternal,
           let projectID = location.projectID,
           let project = projects.first(where: { $0.id == projectID }),
           let relativePath = location.relativePath {
            exitExternalFileMode()
            uncollapseAncestors(of: project)
            if isFallbackMarkdownPreview {
                viewer.setMarkdownRendered(
                    true,
                    persistGlobalDefault: false,
                    forDocumentKey: ViewerModel.markdownDocumentKey(forURL: location.fileURL)
                )
                openFile(in: project, path: relativePath, line: nil, column: nil)
            } else {
                openFileForLSP(in: project, path: relativePath, line: fallbackLine, column: fallbackCol)
            }
            viewer.focusCanvas()
            return
        }

        // Re-resolve in case a project was added/removed or the location is external.
        let activeRef = currentProject.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) }
        let openRefs = projects.map { LSPTargetResolver.ProjectRef(id: $0.id, rootURL: $0.url) }
        let target = LSPTargetResolver.resolve(
            fileURL: location.fileURL,
            line: fallbackLine ?? 1,
            column: fallbackCol ?? 0,
            originFileURL: viewer.lspDocument?.fileURL,
            originRepoRoot: viewer.lspDocument?.repoRoot,
            activeProject: activeRef,
            openProjects: openRefs
        )
        if isFallbackMarkdownPreview {
            viewer.setMarkdownRendered(
                true,
                persistGlobalDefault: false,
                forDocumentKey: ViewerModel.markdownDocumentKey(forURL: location.fileURL)
            )
            switch target {
            case .activeProject(let projectID, let relativePath, _, _, _):
                guard let project = projects.first(where: { $0.id == projectID }) ?? currentProject else { return }
                exitExternalFileMode()
                openFile(in: project, path: relativePath, line: nil, column: nil)
                viewer.focusCanvas()
            case .otherProject(let projectID, let relativePath, _, _, _):
                guard let project = projects.first(where: { $0.id == projectID }) else { return }
                exitExternalFileMode()
                uncollapseAncestors(of: project)
                openFile(in: project, path: relativePath, line: nil, column: nil)
                viewer.focusCanvas()
            case .externalReadOnly(let fileURL, let repoRoot, let workspaceRoot, let displayPath, _, _):
                openExternalFile(
                    fileURL: fileURL,
                    repoRoot: repoRoot,
                    workspaceRoot: workspaceRoot,
                    displayPath: displayPath,
                    line: nil,
                    column: nil
                )
            }
            return
        }
        navigate(to: target)
    }

    func openExternalFile(
        fileURL: URL,
        repoRoot: URL?,
        workspaceRoot: URL?,
        displayPath: String,
        line: Int?,
        endLine: Int? = nil,
        column: Int? = nil
    ) {
        let canonical = LSPURI.canonicalFileURL(fileURL)
        let baseRoot = repoRoot.map { LSPURI.canonicalFileURL($0) } ?? canonical.deletingLastPathComponent()
        let relPath = LSPTargetResolver.relativePath(of: canonical, inside: baseRoot) ?? canonical.lastPathComponent
        let req = DiffRequest(
            root: baseRoot,
            path: relPath,
            oldPath: nil,
            kind: nil,
            source: .externalFile(displayPath: displayPath, workspaceRoot: workspaceRoot)
        )
        externalRequest = req
        viewer.setBaseStamp(nil)
        viewer.open(req, line: line, endLine: endLine, column: column)
        viewer.focusCanvas()
    }

    private func uncollapseAncestors(of project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        let owners = projects.map { p in p.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        let parents = ProjectTree.parents(projects.map(\.url.path), owners: owners)
        let folded = ProjectTree.ancestors(of: index, parents: parents).map { projects[$0].url.path }
        if !collapsedProjects.isDisjoint(with: folded) {
            collapsedProjects.subtract(folded)
        }
    }
}

// MARK: - Reference Read/Write Access Classifier

/// Token-based source analyzer classifying symbol occurrences as `read`, `write`, or `declaration`.
enum ReferenceAccessClassifier {
    private enum TokenKind: Equatable {
        case ident(String)
        case op(String)
        case open(unichar)
        case close(unichar)
        case other
    }

    private struct Token {
        let range: Range<Int>
        let kind: TokenKind
    }

    private static let compoundAssignOps: Set<String> = [
        "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "&^=", "??=", "||=", "&&="
    ]
    private static let exprOps: Set<String> = [
        "==", "!=", "===", "!==", "<", ">", "<=", ">=", "&&", "||", "+", "-", "*", "/", "%",
        "&", "|", "^", "<<", ">>", "&^", "!", "~", "=>", "??"
    ]
    private static let rhsKeywords: Set<String> = ["return", "case", "range", "in"]
    private static let declOnlyKeywords: Set<String> = [
        "func", "fn", "function", "def", "type", "struct", "class", "interface", "enum", "protocol", "trait"
    ]
    private static let multiCharOps: [String] = [
        "===", "!==", "<<=", ">>=", "&^=", "??=", "||=", "&&=",
        ":=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=",
        "++", "--", "<-", "==", "!=", "<=", ">=", "=>", "::", "?.", "&&", "||", "<<", ">>", "&^"
    ]
    private static let hashCommentLanguages: Set<String> = ["Python", "Ruby", "Shell", "YAML", "TOML", "Perl"]

    static func classify(
        lines: [String],
        lineIndex: Int,
        column: Int,
        endColumn: Int,
        symbolName: String = "",
        isDeclaration: Bool = false,
        language: LanguageSpec? = nil
    ) -> ReferenceAccessKind {
        guard lines.indices.contains(lineIndex) else {
            return isDeclaration ? .declaration : .unknown
        }
        let line = lines[lineIndex]
        guard let symRange = resolveSymbolRange(in: line, column: column, endColumn: endColumn, symbolName: symbolName) else {
            return isDeclaration ? .declaration : .unknown
        }

        let allowHashComment = language.map { hashCommentLanguages.contains($0.name) } ?? false
        let tokens = tokenize(line, allowHashComment: allowHashComment)
        let targetIdx = tokens.firstIndex { $0.range.lowerBound <= symRange.lowerBound && symRange.lowerBound < $0.range.upperBound }
        let beforeTokens = targetIdx.map { Array(tokens[..<$0]) } ?? tokens.filter { $0.range.upperBound <= symRange.lowerBound }
        var afterTokens = targetIdx.map { Array(tokens[($0 + 1)...]) } ?? tokens.filter { $0.range.lowerBound >= symRange.upperBound }

        let beforeCtx = scanBackward(beforeTokens)

        if beforeCtx.immediatePrefixIncDec {
            return .write
        }
        if !isDeclaration, beforeCtx.precededByDeclKeyword {
            return .declaration
        }

        // Append continuation lines when multi-target LHS spans across trailing commas.
        if case .op(",") = afterTokens.last?.kind {
            let maxExtra = min(lines.count - 1, lineIndex + 3)
            if lineIndex + 1 <= maxExtra {
                for nextIdx in (lineIndex + 1)...maxExtra {
                    let extra = tokenize(lines[nextIdx], allowHashComment: allowHashComment)
                    afterTokens.append(contentsOf: extra)
                    if case .op(",") = extra.last?.kind {
                        continue
                    }
                    break
                }
            }
        }

        if isDeclaration {
            return classifyDeclaration(
                beforeCtx: beforeCtx,
                afterTokens: afterTokens,
                language: language
            )
        }

        if let nextTok = afterTokens.first {
            switch nextTok.kind {
            case .op("."), .op("::"), .op("?."):
                return .read
            case .op("++"), .op("--"), .op(":="), .op("<-"):
                return .write
            case .op(let op) where compoundAssignOps.contains(op):
                return .write
            case .op("="):
                if language?.name == "Python", beforeCtx.enclosingOpener == 40 /* '(' */, !beforeCtx.openerPrecededByFor {
                    return .read
                }
                return .write
            case .op(":"):
                if beforeCtx.hasRHSKeyword || beforeCtx.hasTernaryQuestion {
                    return .read
                }
                let effectiveOpener = beforeCtx.enclosingOpener
                    ?? findEnclosingOpenerAbove(lines: lines, beforeLine: lineIndex, allowHashComment: allowHashComment)
                return effectiveOpener == 123 /* '{' */ ? .write : .read
            default:
                break
            }
        }

        if beforeCtx.hasAssignment || beforeCtx.hasChannelRead || beforeCtx.hasRHSKeyword || beforeCtx.hasExprOp {
            return .read
        }
        if beforeCtx.enclosingOpener != nil {
            return .read
        }

        if isIndexedWrite(afterTokens: afterTokens) || isMultiTargetLHS(afterTokens: afterTokens) {
            return .write
        }
        if beforeCtx.startsWithFor, case .ident("in") = afterTokens.first?.kind {
            return .write
        }

        return .read
    }

    private struct BackwardContext {
        var enclosingOpener: unichar?
        var openerPrecededByFor = false
        var immediatePrefixIncDec = false
        var precededByDeclKeyword = false
        var hasAssignment = false
        var hasChannelRead = false
        var hasRHSKeyword = false
        var hasTernaryQuestion = false
        var hasExprOp = false
        var isTypeOrFuncDeclPrefix = false
        var isConstPrefix = false
        var startsWithFor = false
    }

    private static func classifyDeclaration(
        beforeCtx: BackwardContext,
        afterTokens: [Token],
        language: LanguageSpec?
    ) -> ReferenceAccessKind {
        if beforeCtx.isTypeOrFuncDeclPrefix {
            return .declaration
        }
        if beforeCtx.enclosingOpener == 40 /* '(' */, !beforeCtx.openerPrecededByFor {
            return .declaration
        }
        if language?.name == "Go", beforeCtx.isConstPrefix {
            return .declaration
        }

        var depth = 0
        for tok in afterTokens {
            switch tok.kind {
            case .open:
                depth += 1
            case .close:
                if depth == 0 { return .declaration }
                depth -= 1
            case .op(";"):
                if depth == 0 { return .declaration }
            case .op("="), .op(":="):
                if depth == 0 { return .write }
            default:
                break
            }
        }
        return .declaration
    }

    private static func scanBackward(_ beforeTokens: [Token]) -> BackwardContext {
        var ctx = BackwardContext()
        guard !beforeTokens.isEmpty else { return ctx }

        if let last = beforeTokens.last {
            if case .op(let op) = last.kind, op == "++" || op == "--" {
                ctx.immediatePrefixIncDec = true
            } else if case .ident(let word) = last.kind, declOnlyKeywords.contains(word) {
                ctx.precededByDeclKeyword = true
            }
        }

        var depth = 0
        var statementStartIndex = 0
        var i = beforeTokens.count - 1
        while i >= 0 {
            let tok = beforeTokens[i]
            switch tok.kind {
            case .close:
                depth += 1
            case .open(let ch):
                if depth == 0 {
                    ctx.enclosingOpener = ch
                    if ch == 40 /* '(' */, i > 0, case .ident("for") = beforeTokens[i - 1].kind {
                        ctx.openerPrecededByFor = true
                    }
                    statementStartIndex = i + 1
                    i = -1
                    continue
                }
                depth -= 1
            case .op(";"):
                if depth == 0 {
                    statementStartIndex = i + 1
                    i = -1
                    continue
                }
            default:
                break
            }
            i -= 1
        }

        // Inspect tokens within the active statement slice at depth 0.
        var stmtDepth = 0
        for idx in statementStartIndex..<beforeTokens.count {
            let tok = beforeTokens[idx]
            switch tok.kind {
            case .open:
                stmtDepth += 1
            case .close:
                stmtDepth = max(0, stmtDepth - 1)
            case .ident(let word) where stmtDepth == 0:
                if idx == statementStartIndex && word == "for" {
                    ctx.startsWithFor = true
                }
                if rhsKeywords.contains(word) { ctx.hasRHSKeyword = true }
                if declOnlyKeywords.contains(word) { ctx.isTypeOrFuncDeclPrefix = true }
                if word == "const" { ctx.isConstPrefix = true }
            case .op(let op) where stmtDepth == 0:
                if op == "=" || op == ":=" || compoundAssignOps.contains(op) {
                    ctx.hasAssignment = true
                } else if op == "?" {
                    ctx.hasTernaryQuestion = true
                } else if exprOps.contains(op) {
                    ctx.hasExprOp = true
                } else if op == "<-", idx == beforeTokens.count - 1 {
                    ctx.hasChannelRead = true
                }
            default:
                break
            }
        }
        return ctx
    }

    private static func isIndexedWrite(afterTokens: [Token]) -> Bool {
        var idx = 0
        guard idx < afterTokens.count, case .open(91 /* '[' */) = afterTokens[idx].kind else {
            return false
        }
        while idx < afterTokens.count, case .open(91) = afterTokens[idx].kind {
            var bracketDepth = 0
            while idx < afterTokens.count {
                if case .open(91) = afterTokens[idx].kind { bracketDepth += 1 }
                else if case .close(93) = afterTokens[idx].kind {
                    bracketDepth -= 1
                    idx += 1
                    if bracketDepth == 0 { break }
                    continue
                }
                idx += 1
            }
            if bracketDepth != 0 { return false }
        }
        guard idx < afterTokens.count else { return false }
        let tail = Array(afterTokens[idx...])
        return isAssignOrTargetTail(tail)
    }

    private static func isMultiTargetLHS(afterTokens: [Token]) -> Bool {
        guard let first = afterTokens.first, case .op(",") = first.kind else {
            return false
        }
        return isAssignOrTargetTail(afterTokens)
    }

    private static func isAssignOrTargetTail(_ tokens: [Token]) -> Bool {
        var idx = 0
        var bracketDepth = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if bracketDepth > 0 {
                if case .open(91) = tok.kind { bracketDepth += 1 }
                else if case .close(93) = tok.kind { bracketDepth -= 1 }
                idx += 1
                continue
            }
            switch tok.kind {
            case .op("="), .op(":="):
                return true
            case .op("++"), .op("--"), .op("<-"):
                return idx == 0
            case .op(let op) where compoundAssignOps.contains(op):
                return idx == 0
            case .op(","), .op("."), .ident:
                idx += 1
            case .open(91 /* '[' */):
                bracketDepth = 1
                idx += 1
            default:
                return false
            }
        }
        return false
    }

    private static func findEnclosingOpenerAbove(
        lines: [String],
        beforeLine lineIndex: Int,
        allowHashComment: Bool
    ) -> unichar? {
        let lowerBound = max(0, lineIndex - 25)
        var closeParens = 0
        var closeBrackets = 0
        var closeBraces = 0

        var idx = lineIndex - 1
        while idx >= lowerBound {
            let tokens = tokenize(lines[idx], allowHashComment: allowHashComment)
            for tok in tokens.reversed() {
                switch tok.kind {
                case .close(41): closeParens += 1
                case .close(93): closeBrackets += 1
                case .close(125): closeBraces += 1
                case .open(40):
                    if closeParens > 0 { closeParens -= 1 } else { return 40 }
                case .open(91):
                    if closeBrackets > 0 { closeBrackets -= 1 } else { return 91 }
                case .open(123):
                    if closeBraces > 0 { closeBraces -= 1 } else { return 123 }
                default:
                    break
                }
            }
            idx -= 1
        }
        return nil
    }

    private static func resolveSymbolRange(
        in line: String,
        column: Int,
        endColumn: Int,
        symbolName: String
    ) -> Range<Int>? {
        let len = (line as NSString).length
        guard len > 0 else { return nil }
        let start = max(0, min(column, len))
        if endColumn > start {
            return start..<min(endColumn, len)
        }
        if !symbolName.isEmpty {
            let symLen = (symbolName as NSString).length
            let end = min(len, start + symLen)
            if end > start { return start..<end }
        }
        return LSPNavigationHelper.extractSymbol(in: line, at: start)?.range
    }

    private static func isIdentStart(_ c: unichar) -> Bool {
        (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80
    }

    private static func isIdentContinue(_ c: unichar) -> Bool {
        isIdentStart(c) || (c >= 48 && c <= 57)
    }

    private static func tokenize(_ line: String, allowHashComment: Bool) -> [Token] {
        let ns = line as NSString
        let len = ns.length
        var tokens: [Token] = []
        var i = 0

        while i < len {
            let c = ns.character(at: i)
            if c == 32 || c == 9 || c == 13 || c == 10 {
                i += 1
                continue
            }
            // Line comments
            if c == 47 /* '/' */, i + 1 < len, ns.character(at: i + 1) == 47 {
                break
            }
            if allowHashComment, c == 35 /* '#' */ {
                break
            }
            // Inline block comment
            if c == 47 /* '/' */, i + 1 < len, ns.character(at: i + 1) == 42 /* '*' */ {
                i += 2
                while i + 1 < len, !(ns.character(at: i) == 42 && ns.character(at: i + 1) == 47) {
                    i += 1
                }
                i = (i + 1 < len) ? i + 2 : len
                continue
            }
            // Quoted string / character / raw string literals
            if c == 34 /* '"' */ || c == 39 /* '\'' */ || c == 96 /* '`' */ {
                let quote = c
                let start = i
                i += 1
                while i < len {
                    let ch = ns.character(at: i)
                    if quote != 96, ch == 92 /* '\\' */ {
                        i = min(len, i + 2)
                        continue
                    }
                    i += 1
                    if ch == quote { break }
                }
                tokens.append(Token(range: start..<i, kind: .other))
                continue
            }
            // Identifiers
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < len, isIdentContinue(ns.character(at: i)) { i += 1 }
                let word = ns.substring(with: NSRange(location: start, length: i - start))
                tokens.append(Token(range: start..<i, kind: .ident(word)))
                continue
            }
            // Numbers
            if c >= 48 && c <= 57 {
                let start = i
                i += 1
                while i < len, isIdentContinue(ns.character(at: i)) || ns.character(at: i) == 46 {
                    i += 1
                }
                tokens.append(Token(range: start..<i, kind: .other))
                continue
            }
            // Grouping delimiters
            if c == 40 || c == 91 || c == 123 {
                tokens.append(Token(range: i..<(i + 1), kind: .open(c)))
                i += 1
                continue
            }
            if c == 41 || c == 93 || c == 125 {
                tokens.append(Token(range: i..<(i + 1), kind: .close(c)))
                i += 1
                continue
            }
            // Multi-character operators
            var matchedOp: String?
            for op in multiCharOps {
                let opLen = (op as NSString).length
                if i + opLen <= len, ns.substring(with: NSRange(location: i, length: opLen)) == op {
                    matchedOp = op
                    break
                }
            }
            if let op = matchedOp {
                let opLen = (op as NSString).length
                tokens.append(Token(range: i..<(i + opLen), kind: .op(op)))
                i += opLen
                continue
            }
            // Single-character operator/punctuation
            let chStr = ns.substring(with: NSRange(location: i, length: 1))
            tokens.append(Token(range: i..<(i + 1), kind: .op(chStr)))
            i += 1
        }
        return tokens
    }
}
