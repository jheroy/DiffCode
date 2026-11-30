import XCTest
@testable import DifKit

final class PopupFileFilterTests: XCTestCase {
    func testPopupFileFilterMatchesPaths() {
        let allPass = PopupFileFilter(excludeTestGo: false, onlyGoFiles: false)
        XCTAssertTrue(allPass.matches(path: "foo_test.go"))
        XCTAssertTrue(allPass.matches(path: "README.md"))

        let noTestGo = PopupFileFilter(excludeTestGo: true, onlyGoFiles: false)
        XCTAssertFalse(noTestGo.matches(path: "foo_test.go"))
        XCTAssertFalse(noTestGo.matches(path: "test.go"))
        XCTAssertFalse(noTestGo.matches(path: "a/b/bar_test.go"))
        XCTAssertFalse(noTestGo.matches(path: "a/b/UPPER_TEST.GO"))
        XCTAssertTrue(noTestGo.matches(path: "testing.go"))
        XCTAssertTrue(noTestGo.matches(path: "test_helper.go"))
        XCTAssertTrue(noTestGo.matches(path: "main.go"))
        XCTAssertTrue(noTestGo.matches(path: "schema.proto"))
        XCTAssertTrue(noTestGo.matches(path: "FooTests.swift"))

        let onlyGo = PopupFileFilter(excludeTestGo: false, onlyGoFiles: true)
        XCTAssertTrue(onlyGo.matches(path: "main.go"))
        XCTAssertTrue(onlyGo.matches(path: "a/b/foo_test.go"))
        XCTAssertTrue(onlyGo.matches(path: "pkg/SERVER.GO"))
        XCTAssertFalse(onlyGo.matches(path: "api.proto"))
        XCTAssertFalse(onlyGo.matches(path: "README.md"))
        XCTAssertFalse(onlyGo.matches(path: "config.json"))
        XCTAssertFalse(onlyGo.matches(path: "deploy.yaml"))
        XCTAssertFalse(onlyGo.matches(path: "App.swift"))
        XCTAssertFalse(onlyGo.matches(path: "go.mod"))

        let onlyProdGo = PopupFileFilter(excludeTestGo: true, onlyGoFiles: true)
        XCTAssertTrue(onlyProdGo.matches(path: "main.go"))
        XCTAssertTrue(onlyProdGo.matches(path: "internal/testing.go"))
        XCTAssertTrue(onlyProdGo.matches(path: "internal/test_helper.go"))
        XCTAssertFalse(onlyProdGo.matches(path: "internal/handler_test.go"))
        XCTAssertFalse(onlyProdGo.matches(path: "test.go"))
        XCTAssertFalse(onlyProdGo.matches(path: "README.md"))
        XCTAssertFalse(onlyProdGo.matches(path: "service.proto"))
    }

    func testUserDefaultsPersistencePerScope() {
        let suiteName = "PopupFileFilterTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(PopupFileFilter.load(scope: .references, defaults: defaults), PopupFileFilter())
        XCTAssertEqual(PopupFileFilter.load(scope: .findInPath, defaults: defaults), PopupFileFilter())

        PopupFileFilter(excludeTestGo: true, onlyGoFiles: false).save(scope: .references, defaults: defaults)
        PopupFileFilter(excludeTestGo: false, onlyGoFiles: true).save(scope: .findInPath, defaults: defaults)

        XCTAssertEqual(
            PopupFileFilter.load(scope: .references, defaults: defaults),
            PopupFileFilter(excludeTestGo: true, onlyGoFiles: false)
        )
        XCTAssertEqual(
            PopupFileFilter.load(scope: .findInPath, defaults: defaults),
            PopupFileFilter(excludeTestGo: false, onlyGoFiles: true)
        )
    }

    @MainActor
    func testReferencesPickerModelFilteringAndSelectionClamping() {
        let suiteName = "PopupFileFilterTests.Refs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func makeItem(id: Int, path: String, line: Int, preview: String) -> ReferenceItem {
            let url = URL(fileURLWithPath: "/tmp/repo/\(path)")
            let loc = LSPLocation(
                uri: url.absoluteString,
                range: LSPRange(start: LSPPosition(line: line - 1, character: 0), end: LSPPosition(line: line - 1, character: 4))
            )
            return ReferenceItem(
                id: id,
                location: loc,
                fileURL: url,
                displayPath: path,
                lineNumber: line,
                column: 0,
                endColumn: 4,
                linePreview: preview,
                matchRangeInPreview: nil,
                isDeclaration: false
            )
        }

        let items = [
            makeItem(id: 0, path: "pkg/handler_test.go", line: 10, preview: "Greet()"),
            makeItem(id: 1, path: "pkg/handler.go", line: 20, preview: "func Greet()"),
            makeItem(id: 2, path: "pkg/testing.go", line: 30, preview: "helper Greet()"),
            makeItem(id: 3, path: "docs/README.md", line: 4, preview: "Greet docs"),
        ]

        let cachedFiles: [URL: CachedPreviewFile] = [
            items[1].fileURL: CachedPreviewFile(
                lines: Array(repeating: "func Greet()", count: 25),
                language: .detect(path: "handler.go"),
                spans: []
            ),
        ]

        let model = ReferencesPickerModel(defaults: defaults)
        model.setItemsForTesting(symbolName: "Greet", title: "Greet", items: items, cachedFiles: cachedFiles)
        XCTAssertEqual(model.filteredItems.map(\.id), [0, 1, 2, 3])

        // Select the last item (.md), then turn on onlyGoFiles -> selection clamps safely to 0.
        model.select(3)
        XCTAssertEqual(model.selectedIndex, 3)

        model.onlyGoFiles = true
        XCTAssertEqual(model.filteredItems.map(\.id), [0, 1, 2])
        XCTAssertEqual(model.selectedIndex, 0)

        // Select handler.go (index 1), then exclude *test.go -> handler.go stays selected and preview updates.
        model.select(1)
        XCTAssertEqual(model.selectedItem?.id, 1)

        model.excludeTestGo = true
        XCTAssertEqual(model.filteredItems.map(\.id), [1, 2])
        XCTAssertEqual(model.selectedItem?.id, 1)
        XCTAssertEqual(model.previewContext?.displayPath, "pkg/handler.go")

        // Combine with text filterQuery.
        model.filterQuery = "testing"
        XCTAssertEqual(model.filteredItems.map(\.id), [2])
        XCTAssertEqual(model.selectedIndex, 0)

        // Persisted toggles survive reopening a new model instance.
        let reopened = ReferencesPickerModel(defaults: defaults)
        XCTAssertTrue(reopened.excludeTestGo)
        XCTAssertTrue(reopened.onlyGoFiles)
    }

    @MainActor
    func testFindInPathModelFilteringAndRestoration() {
        let suiteName = "PopupFileFilterTests.Find.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let projectID = UUID()
        let rawHits = [
            FindInPathModel.Hit(id: 0, projectID: projectID, path: "pkg/service_test.go", line: 12, text: "Run()", match: 0..<3),
            FindInPathModel.Hit(id: 1, projectID: projectID, path: "pkg/service.go", line: 45, text: "func Run()", match: 5..<8),
            FindInPathModel.Hit(id: 2, projectID: projectID, path: "pkg/test_helper.go", line: 8, text: "Run()", match: 0..<3),
            FindInPathModel.Hit(id: 3, projectID: projectID, path: "api/service.proto", line: 3, text: "rpc Run", match: 4..<7),
        ]

        let model = FindInPathModel(defaults: defaults)
        model.setHitsForTesting(rawHits)
        XCTAssertEqual(model.totalHitCount, 4)
        XCTAssertEqual(model.hits.count, 4)
        XCTAssertEqual(model.fileCount, 4)

        // Select the proto hit (index 3), then enable onlyGoFiles -> clamps to valid index.
        model.select(3)
        model.onlyGoFiles = true
        XCTAssertEqual(model.hits.map(\.path), ["pkg/service_test.go", "pkg/service.go", "pkg/test_helper.go"])
        XCTAssertEqual(model.fileCount, 3)
        XCTAssertEqual(model.selected, 0)

        // Select service.go (index 1), then enable excludeTestGo -> service.go stays selected!
        model.select(1)
        model.excludeTestGo = true
        XCTAssertEqual(model.hits.map(\.path), ["pkg/service.go", "pkg/test_helper.go"])
        XCTAssertEqual(model.fileCount, 2)
        XCTAssertEqual(model.hits[model.selected].path, "pkg/service.go")

        // Turning both off restores all original hits cleanly.
        model.onlyGoFiles = false
        model.excludeTestGo = false
        XCTAssertEqual(model.hits.count, 4)
        XCTAssertEqual(model.fileCount, 4)

        // Persistence check.
        model.excludeTestGo = true
        let reopened = FindInPathModel(defaults: defaults)
        XCTAssertTrue(reopened.excludeTestGo)
        XCTAssertFalse(reopened.onlyGoFiles)
    }

    func testReferenceAccessClassifierAcrossGoAndCommonPatterns() {
        func classify(
            _ lines: [String],
            lineIndex: Int = 0,
            symbol: String,
            occurrenceIndex: Int = 0,
            isDeclaration: Bool = false,
            language: LanguageSpec = .go
        ) -> ReferenceAccessKind {
            let line = lines[lineIndex]
            let ranges = LSPNavigationHelper.identifierRanges(of: symbol, in: line)
            XCTAssertTrue(ranges.indices.contains(occurrenceIndex), "Missing \(symbol) in \(line)")
            let r = ranges[occurrenceIndex]
            return ReferencesPickerModel.classifyAccess(
                lines: lines,
                lineIndex: lineIndex,
                column: r.lowerBound,
                endColumn: r.upperBound,
                symbolName: symbol,
                isDeclaration: isDeclaration,
                language: language
            )
        }

        // Screenshot scenario: pure var declaration, assignment write, return read.
        XCTAssertEqual(
            classify(["\tdeliveryIAPRefundApply func(rid int64, orderId string) error"], symbol: "deliveryIAPRefundApply", isDeclaration: true),
            .declaration
        )
        XCTAssertEqual(
            classify(["\tdeliveryIAPRefundApply = applier"], symbol: "deliveryIAPRefundApply"),
            .write
        )
        XCTAssertEqual(
            classify(["\treturn deliveryIAPRefundApply"], symbol: "deliveryIAPRefundApply"),
            .read
        )

        // Variable initializations & declarations.
        XCTAssertEqual(classify(["\tx := 1"], symbol: "x", isDeclaration: true), .write)
        XCTAssertEqual(classify(["var x int = 1"], symbol: "x", isDeclaration: true), .write)
        XCTAssertEqual(classify(["var x func() error = nil"], symbol: "x", isDeclaration: true), .write)
        XCTAssertEqual(classify(["const x = 1"], symbol: "x", isDeclaration: true, language: .go), .declaration)
        XCTAssertEqual(classify(["func f(x int) { x = 2 }"], symbol: "f", isDeclaration: true), .declaration)
        XCTAssertEqual(classify(["func f(x int) { x = 2 }"], symbol: "x", isDeclaration: true), .declaration)

        // Assignments, compound assignments, inc/dec, channel send/recv.
        XCTAssertEqual(classify(["\tx += 2"], symbol: "x"), .write)
        XCTAssertEqual(classify(["\tx++"], symbol: "x"), .write)
        XCTAssertEqual(classify(["\t++x"], symbol: "x", language: .detect(path: "main.cpp")), .write)
        XCTAssertEqual(classify(["\tch <- val"], symbol: "ch"), .write)
        XCTAssertEqual(classify(["\tval = <-ch"], symbol: "ch"), .read)

        // Multi-target LHS (single-line and multi-line) vs RHS.
        XCTAssertEqual(classify(["\ta, b = f()"], symbol: "a"), .write)
        XCTAssertEqual(classify(["\ta, b = f()"], symbol: "b"), .write)
        XCTAssertEqual(classify(["\ta, b = f()"], symbol: "f"), .read)
        XCTAssertEqual(classify(["\ta,", "\tb = 1, 2"], lineIndex: 0, symbol: "a"), .write)
        XCTAssertEqual(classify(["let x = a, y = b"], symbol: "a", language: .javascript), .read)
        XCTAssertEqual(classify(["let x = a, y = b"], symbol: "y", language: .javascript), .write)

        // Indexing and member access.
        XCTAssertEqual(classify(["\tm[k] = v"], symbol: "m"), .write)
        XCTAssertEqual(classify(["\tm[k] = v"], symbol: "k"), .read)
        XCTAssertEqual(classify(["\ts.Field = v"], symbol: "Field"), .write)
        XCTAssertEqual(classify(["\ts.Field = v"], symbol: "s"), .read)

        // Composite literals vs slices / switch / ternary.
        XCTAssertEqual(classify(["\ts := S{Field: 10}"], symbol: "Field"), .write)
        XCTAssertEqual(classify(["\ts := S{", "\t\tField: 10,", "\t}"], lineIndex: 1, symbol: "Field"), .write)
        XCTAssertEqual(classify(["\t_ = arr[Start:End]"], symbol: "Start"), .read)
        XCTAssertEqual(classify(["\tcase Target:"], symbol: "Target"), .read)
        XCTAssertEqual(classify(["\tv := cond ? A : B"], symbol: "A", language: .detect(path: "main.ts")), .read)

        // Comparisons & calls.
        XCTAssertEqual(classify(["\tif x == nil {}"], symbol: "x"), .read)
        XCTAssertEqual(classify(["\t_ = pkg.Greet(\"world\")"], symbol: "Greet"), .read)
    }

    @MainActor
    func testReferencesPickerModelAccessFilteringCountsAndTabCycling() {
        let suiteName = "PopupFileFilterTests.Access.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fileA = URL(fileURLWithPath: "/tmp/repo/service.go")
        let fileTest = URL(fileURLWithPath: "/tmp/repo/service_test.go")
        let linesA = [
            "package service",
            "var deliveryIAPRefundApply func(rid int64, orderId string) error",
            "func setApplier(applier func(rid int64, orderId string) error) {",
            "\tdeliveryIAPRefundApply = applier",
            "}",
            "func getApplier() func(rid int64, orderId string) error {",
            "\treturn deliveryIAPRefundApply",
            "}",
        ]
        let linesTest = [
            "package service",
            "func TestApplier() {",
            "\tdeliveryIAPRefundApply = nil",
            "}",
        ]

        func makeRef(id: Int, url: URL, path: String, line: Int, col: Int, isDecl: Bool) -> ReferenceItem {
            let sym = "deliveryIAPRefundApply"
            let endCol = col + (sym as NSString).length
            let loc = LSPLocation(
                uri: url.absoluteString,
                range: LSPRange(start: LSPPosition(line: line - 1, character: col), end: LSPPosition(line: line - 1, character: endCol))
            )
            return ReferenceItem(
                id: id,
                location: loc,
                fileURL: url,
                displayPath: path,
                lineNumber: line,
                column: col,
                endColumn: endCol,
                linePreview: "",
                matchRangeInPreview: nil,
                isDeclaration: isDecl
            )
        }

        let items = [
            makeRef(id: 0, url: fileA, path: "service.go", line: 2, col: 4, isDecl: true),
            makeRef(id: 1, url: fileA, path: "service.go", line: 4, col: 1, isDecl: false),
            makeRef(id: 2, url: fileA, path: "service.go", line: 7, col: 8, isDecl: false),
            makeRef(id: 3, url: fileTest, path: "service_test.go", line: 3, col: 1, isDecl: false),
        ]
        let cache: [URL: CachedPreviewFile] = [
            fileA: CachedPreviewFile(lines: linesA, language: .go, spans: []),
            fileTest: CachedPreviewFile(lines: linesTest, language: .go, spans: []),
        ]

        let model = ReferencesPickerModel(defaults: defaults)
        model.setItemsForTesting(
            symbolName: "deliveryIAPRefundApply",
            title: "引用：deliveryIAPRefundApply",
            items: items,
            cachedFiles: cache
        )

        XCTAssertEqual(model.accessFilter, .all)
        XCTAssertEqual(model.accessFilterCounts, ReferenceAccessCounts(all: 4, read: 1, write: 2))
        XCTAssertEqual(model.filteredItems.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(model.items[0].accessKind, .declaration)
        XCTAssertEqual(model.items[1].accessKind, .write)
        XCTAssertEqual(model.items[2].accessKind, .read)
        XCTAssertEqual(model.items[3].accessKind, .write)

        // Filter by Read.
        model.accessFilter = .read
        XCTAssertEqual(model.filteredItems.map(\.id), [2])
        XCTAssertEqual(model.selectedItem?.id, 2)

        // Filter by Write, then exclude *test.go -> counts and filtered items update together.
        model.accessFilter = .write
        XCTAssertEqual(model.filteredItems.map(\.id), [1, 3])
        model.select(1)
        XCTAssertEqual(model.selectedItem?.id, 3)
        model.excludeTestGo = true
        XCTAssertEqual(model.accessFilterCounts, ReferenceAccessCounts(all: 3, read: 1, write: 1))
        XCTAssertEqual(model.filteredItems.map(\.id), [1])
        XCTAssertEqual(model.selectedIndex, 0)

        // Tab cycling: write -> all -> read -> write; Shift+Tab reverses.
        model.cycleAccessFilter(1)
        XCTAssertEqual(model.accessFilter, .all)
        model.cycleAccessFilter(1)
        XCTAssertEqual(model.accessFilter, .read)
        model.cycleAccessFilter(-1)
        XCTAssertEqual(model.accessFilter, .all)
    }
}
