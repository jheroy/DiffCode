import AppKit
import SwiftUI
import XCTest
@testable import DifKit

@MainActor
final class ExcelViewerTests: XCTestCase {

    // MARK: - Fixtures

    private func makeSampleWorkbook() -> XLSXWorkbook {
        let sheet1 = XLSXSheet(
            name: "Items",
            headers: ["ID", "Name", "Price", "Note"],
            rows: [
                ["1001", "Apple", "3.5", "Fresh"],
                ["1002", "Banana", "2.0", "Has\ttab"],
                ["1003", "Apricot", "5.0", "Line1\nLine2"],
                ["1004", "Cherry", "8.0", "Quoted \"ok\""],
            ],
            comments: [
                XLSXCellAddress(row: -1, col: 1): "Item display name",
                XLSXCellAddress(row: 0, col: 2): "USD price",
            ]
        )
        let sheet2 = XLSXSheet(
            name: "IAPMonthlyCard",
            headers: ["CardID", "Title", "Bonus"],
            rows: [
                ["M1", "Gold Apple Pass", "300"],
                ["M2", "Silver Pass", "100"],
            ],
            comments: [:]
        )
        let sheet3 = XLSXSheet(
            name: "EmptyRowsHeaderOnly",
            headers: ["AppleHeader", "Other"],
            rows: [],
            comments: [:]
        )
        return XLSXWorkbook(sheets: [sheet1, sheet2, sheet3])
    }

    private func makeMinimalXLSXFile(at url: URL, sheets: [(name: String, headers: [String], rows: [[String]])]) throws {
        var entries: [(name: String, data: Data)] = []
        var sheetElements = ""
        var relElements = ""

        for (idx, sheet) in sheets.enumerated() {
            let n = idx + 1
            let rId = "rId\(n)"
            sheetElements += "<sheet name=\"\(sheet.name)\" sheetId=\"\(n)\" r:id=\"\(rId)\"/>"
            relElements += "<Relationship Id=\"\(rId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(n).xml\"/>"

            var rowsXML = ""
            let allRows = [sheet.headers] + sheet.rows
            for (rIdx, cells) in allRows.enumerated() {
                let rowNum = rIdx + 1
                var cellsXML = ""
                for (cIdx, value) in cells.enumerated() {
                    let colLetter = String(UnicodeScalar(65 + cIdx)!)
                    cellsXML += "<c r=\"\(colLetter)\(rowNum)\" t=\"inlineStr\"><is><t>\(value)</t></is></c>"
                }
                rowsXML += "<row r=\"\(rowNum)\">\(cellsXML)</row>"
            }
            let sheetXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
              <sheetData>\(rowsXML)</sheetData>
            </worksheet>
            """
            entries.append(("xl/worksheets/sheet\(n).xml", Data(sheetXML.utf8)))
        }

        let wbXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
                  xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets>\(sheetElements)</sheets>
        </workbook>
        """
        let relsXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          \(relElements)
        </Relationships>
        """
        entries.append(("xl/workbook.xml", Data(wbXML.utf8)))
        entries.append(("xl/_rels/workbook.xml.rels", Data(relsXML.utf8)))

        let zipData = XLSXZipArchive.create(entries: entries, compress: true)
        try zipData.write(to: url)
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.dif.tests.excel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: - 1. Sheet Switching & Pending Sheet Consumption

    func testSheetSwitchingAndFiltering() {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())
        XCTAssertEqual(state.activeSheetIndex, 0)
        XCTAssertEqual(state.activeSheetName, "Items")

        state.selectCell(row: 1, col: 1)
        XCTAssertNotNil(state.selection)

        // Switching sheets clears selection and updates active sheet.
        state.selectSheet(at: 1)
        XCTAssertEqual(state.activeSheetIndex, 1)
        XCTAssertEqual(state.activeSheetName, "IAPMonthlyCard")
        XCTAssertNil(state.selection)

        // Out-of-bounds index is safely ignored.
        state.selectSheet(at: 99)
        XCTAssertEqual(state.activeSheetIndex, 1)

        // Exact name switch
        XCTAssertTrue(state.selectSheet(named: "EmptyRowsHeaderOnly"))
        XCTAssertEqual(state.activeSheetIndex, 2)
        XCTAssertFalse(state.selectSheet(named: "DoesNotExist"))
        XCTAssertEqual(state.activeSheetIndex, 2)

        // Fuzzy & substring sheet switcher filtering
        let all = state.filterSheets(query: "")
        XCTAssertEqual(all.map(\.name), ["Items", "IAPMonthlyCard", "EmptyRowsHeaderOnly"])

        let fuzzy = state.filterSheets(query: "imc")
        XCTAssertEqual(fuzzy.first?.name, "IAPMonthlyCard")

        let sub = state.filterSheets(query: "monthly")
        XCTAssertEqual(sub.map(\.name), ["IAPMonthlyCard"])
    }

    func testViewerModelPendingExcelSheetSelection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dif-excel-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Config.xlsx")
        try makeMinimalXLSXFile(at: fileURL, sheets: [
            (name: "Alpha", headers: ["K", "V"], rows: [["a", "1"]]),
            (name: "Beta", headers: ["K", "V"], rows: [["b", "2"]]),
        ])

        let viewer = ViewerModel()
        viewer.settings = Settings.shared

        // Request a sheet BEFORE the workbook finishes loading (Quick Open flow).
        viewer.selectExcelSheet("Beta")
        XCTAssertEqual(viewer.pendingExcelSheet, "Beta")
        let token1 = viewer.excelSheetSelectToken

        let req = DiffRequest(root: dir, path: "Config.xlsx", source: .file)
        viewer.open(req)
        await viewer.loadTask?.value

        XCTAssertTrue(viewer.isSpreadsheet)
        XCTAssertNil(viewer.pendingExcelSheet, "Pending sheet should be consumed once workbook loads")
        XCTAssertEqual(viewer.activeExcelSession?.activeSheetName, "Beta")

        // Request another sheet AFTER load -> switches immediately.
        viewer.selectExcelSheet("Alpha")
        XCTAssertEqual(viewer.excelSheetSelectToken, token1 + 1)
        XCTAssertNil(viewer.pendingExcelSheet)
        XCTAssertEqual(viewer.activeExcelSession?.activeSheetName, "Alpha")
    }

    // MARK: - 2. Cross-Sheet Search Navigation (Header vs Cell + Wraparound)

    func testCrossSheetSearchNavigationAndWraparound() {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())

        // "apple" appears in:
        // 0: sheet 0, row 0, col 1 ("Apple")
        // 1: sheet 1, row 0, col 1 ("Gold Apple Pass")
        // 2: sheet 2, row -1, col 0 ("AppleHeader") — header match on 0-row sheet!
        state.updateSearch(query: "apple", mode: .caseInsensitive)

        XCTAssertEqual(state.searchMatches.count, 3)
        XCTAssertEqual(state.currentMatchIndex, 0)
        XCTAssertEqual(state.resultsLabelText, "1/3")
        XCTAssertEqual(state.activeSheetIndex, 0)
        XCTAssertEqual(state.selection, .single(row: 0, col: 1))
        XCTAssertNil(state.highlightedHeaderColumn)
        XCTAssertEqual(state.scrollTarget, ExcelScrollTarget(sheetIndex: 0, row: 0, col: 1, center: true))

        // Next -> switches automatically to sheet 1
        state.navigateSearch(1)
        XCTAssertEqual(state.currentMatchIndex, 1)
        XCTAssertEqual(state.resultsLabelText, "2/3")
        XCTAssertEqual(state.activeSheetIndex, 1)
        XCTAssertEqual(state.selection, .single(row: 0, col: 1))
        XCTAssertNil(state.highlightedHeaderColumn)

        // Next -> switches to sheet 2 header match (row == -1, 0 data rows)
        state.navigateSearch(1)
        XCTAssertEqual(state.currentMatchIndex, 2)
        XCTAssertEqual(state.resultsLabelText, "3/3")
        XCTAssertEqual(state.activeSheetIndex, 2)
        XCTAssertEqual(state.highlightedHeaderColumn, 0)
        XCTAssertNil(state.selection)
        XCTAssertEqual(state.scrollTarget, ExcelScrollTarget(sheetIndex: 2, row: -1, col: 0, center: true))

        // Next -> wraps around to index 0 (sheet 0)
        state.navigateSearch(1)
        XCTAssertEqual(state.currentMatchIndex, 0)
        XCTAssertEqual(state.activeSheetIndex, 0)

        // Previous -> wraps around backwards to index 2 (sheet 2)
        state.navigateSearch(-1)
        XCTAssertEqual(state.currentMatchIndex, 2)
        XCTAssertEqual(state.activeSheetIndex, 2)

        // Header match on a sheet WITH rows selects the entire column (0..<rowCount)
        state.updateSearch(query: "Price", mode: .caseSensitive)
        XCTAssertEqual(state.searchMatches, [XLSXSearchMatch(sheetIndex: 0, row: -1, col: 2)])
        XCTAssertEqual(state.activeSheetIndex, 0)
        XCTAssertEqual(state.highlightedHeaderColumn, 2)
        XCTAssertEqual(state.selection, ExcelCellSelection(
            anchor: ExcelCellCoordinate(row: 0, col: 2),
            extent: ExcelCellCoordinate(row: 3, col: 2)
        ))

        // Regex search mode
        state.updateSearch(query: "^100[24]$", mode: .regex)
        XCTAssertEqual(state.searchMatches.count, 2)
        XCTAssertEqual(state.searchMatches[0], XLSXSearchMatch(sheetIndex: 0, row: 1, col: 0))
        XCTAssertEqual(state.searchMatches[1], XLSXSearchMatch(sheetIndex: 0, row: 3, col: 0))

        // Clear search
        state.clearSearch()
        XCTAssertTrue(state.searchMatches.isEmpty)
        XCTAssertEqual(state.currentMatchIndex, -1)
        XCTAssertNil(state.highlightedHeaderColumn)
    }

    // MARK: - 3. Column Visibility Toggle

    func testColumnVisibilityToggleAndPerSheetIsolation() {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())

        XCTAssertEqual(state.visibleColumns(for: 0), Set([0, 1, 2, 3]))
        XCTAssertEqual(state.hiddenColumnCount(sheetIndex: 0), 0)

        state.toggleColumn(1)
        XCTAssertFalse(state.isColumnVisible(1))
        XCTAssertEqual(state.visibleColumnIndices(), [0, 2, 3])
        XCTAssertEqual(state.hiddenColumnCount(), 1)

        // Sheet 1 remains unaffected
        XCTAssertEqual(state.visibleColumns(for: 1), Set([0, 1, 2]))

        state.clearAllColumns()
        XCTAssertTrue(state.visibleColumns(for: 0).isEmpty)
        XCTAssertEqual(state.hiddenColumnCount(sheetIndex: 0), 4)

        state.selectAllColumns()
        XCTAssertEqual(state.visibleColumns(for: 0), Set([0, 1, 2, 3]))
        XCTAssertEqual(state.hiddenColumnCount(sheetIndex: 0), 0)
    }

    // MARK: - 4. Pin / Unpin / Unpin All Rows

    func testPinUnpinAndSortedOrder() {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())

        XCTAssertFalse(state.hasPinnedRows())
        XCTAssertFalse(state.areAllRowsPinned([1, 2]))

        // Pin out of order -> sortedPinnedRows must always be ascending.
        state.pinRows([3, 0, 2])
        XCTAssertEqual(state.sortedPinnedRows(), [0, 2, 3])
        XCTAssertTrue(state.hasPinnedRows())

        // areAllRowsPinned toggle logic
        XCTAssertTrue(state.areAllRowsPinned([0, 2]))
        XCTAssertFalse(state.areAllRowsPinned([0, 1]))

        // Unpin via pinned-table visual index (pinned index 1 corresponds to original row 2)
        state.unpinPinnedTableRows([1])
        XCTAssertEqual(state.sortedPinnedRows(), [0, 3])

        // Unpin specific original row
        state.unpinRows([0])
        XCTAssertEqual(state.sortedPinnedRows(), [3])

        // Unpin all
        state.unpinAllRows()
        XCTAssertTrue(state.sortedPinnedRows().isEmpty)
        XCTAssertFalse(state.hasPinnedRows())
    }

    // MARK: - 5. Selection TSV Copy Respecting Hidden Columns

    func testSelectionTSVCopyRespectsHiddenColumnsAndPinnedRows() {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())

        // Single cell returns raw value without TSV quoting.
        state.selectCell(row: 3, col: 3)
        XCTAssertEqual(state.formattedSelectionTSV(fromPinned: false), "Quoted \"ok\"")

        // Multi-cell rectangular selection skipping hidden column 1 ("Name")
        state.toggleColumn(1) // hide Name; visible columns = [0, 2, 3]
        state.selection = ExcelCellSelection(
            anchor: ExcelCellCoordinate(row: 0, col: 0),
            extent: ExcelCellCoordinate(row: 2, col: 3)
        )
        let tsv = state.formattedSelectionTSV(fromPinned: false)
        XCTAssertEqual(
            tsv,
            "1001\t3.5\tFresh\n1002\t2.0\t\"Has\ttab\"\n1003\t5.0\t\"Line1\nLine2\""
        )

        // Pinned table selection maps pinned visual rows to original rows and still skips hidden col 1.
        state.pinRows([3, 0]) // sortedPinnedRows = [0, 3]
        state.pinnedSelection = ExcelCellSelection(
            anchor: ExcelCellCoordinate(row: 0, col: 0),
            extent: ExcelCellCoordinate(row: 1, col: 3)
        )
        let pinnedTSV = state.formattedSelectionTSV(fromPinned: true)
        XCTAssertEqual(
            pinnedTSV,
            "1001\t3.5\tFresh\n1004\t8.0\t\"Quoted \"\"ok\"\"\""
        )
    }

    // MARK: - 6. Reload State Preservation & Toast

    func testReloadStatePreservationInStateAndViewerModel() async throws {
        let state = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: makeIsolatedDefaults())
        state.selectSheet(named: "Items")
        state.updateSearch(query: "Apple", mode: .caseSensitive)
        state.pinRows([0, 2, 3])
        state.toggleColumn(2) // hide Price

        // Simulate reload where:
        // - "Items" moved to sheet index 1
        // - "Items" now has only 2 rows (row 2 and row 3 are out of bounds and must be pruned!)
        // - "Items" gained a 5th column (col 4 should default to visible while col 2 stays hidden)
        let reloadedWorkbook = XLSXWorkbook(sheets: [
            XLSXSheet(name: "PrependedSheet", headers: ["X"], rows: [["1"]], comments: [:]),
            XLSXSheet(
                name: "Items",
                headers: ["ID", "Name", "Price", "Note", "Extra"],
                rows: [
                    ["1001", "Apple", "4.0", "Updated", "E1"],
                    ["1002", "Banana", "2.5", "Updated2", "E2"],
                ],
                comments: [:]
            ),
        ])

        state.applyWorkbook(reloadedWorkbook, isReload: true)

        // Active sheet preserved by name even though its index shifted from 0 -> 1.
        XCTAssertEqual(state.activeSheetIndex, 1)
        XCTAssertEqual(state.activeSheetName, "Items")
        // Search query & mode preserved, matches re-evaluated.
        XCTAssertEqual(state.searchQuery, "Apple")
        XCTAssertEqual(state.searchMode, .caseSensitive)
        XCTAssertEqual(state.searchMatches, [XLSXSearchMatch(sheetIndex: 1, row: 0, col: 1)])
        // Pinned rows clamped to new row count (0 kept; 2 & 3 dropped).
        XCTAssertEqual(state.sortedPinnedRows(), [0])
        // Hidden column 2 stays hidden, new column 4 is visible.
        XCTAssertFalse(state.isColumnVisible(2))
        XCTAssertTrue(state.isColumnVisible(4))

        // End-to-end ViewerModel reload test verifying reload toast & session preservation.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dif-excel-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("Prices.xlsx")
        try makeMinimalXLSXFile(at: fileURL, sheets: [
            (name: "SheetA", headers: ["Col1", "Col2"], rows: [["r0", "v0"], ["r1", "v1"], ["r2", "v2"]]),
            (name: "SheetB", headers: ["Key", "Val"], rows: [["k0", "foo"], ["k1", "bar"], ["k2", "baz"]]),
        ])

        let viewer = ViewerModel()
        viewer.settings = Settings.shared
        var toasts: [String] = []
        viewer.onToast = { toasts.append($0) }

        let req = DiffRequest(root: dir, path: "Prices.xlsx", source: .file)
        viewer.open(req)
        await viewer.loadTask?.value

        guard let session = viewer.activeExcelSession else {
            return XCTFail("Expected activeExcelSession after opening xlsx")
        }
        session.selectSheet(named: "SheetB")
        session.updateSearch(query: "bar", mode: .caseInsensitive)
        session.pinRows([0, 2])
        XCTAssertTrue(toasts.isEmpty)

        // Rewrite file on disk with only 2 rows in SheetB and reload.
        try makeMinimalXLSXFile(at: fileURL, sheets: [
            (name: "SheetA", headers: ["Col1", "Col2"], rows: [["r0", "v0"]]),
            (name: "SheetB", headers: ["Key", "Val"], rows: [["k0", "foo"], ["k1", "bar-new"]]),
        ])
        viewer.reload()
        await viewer.loadTask?.value

        XCTAssertEqual(viewer.activeExcelSession?.activeSheetName, "SheetB")
        XCTAssertEqual(viewer.activeExcelSession?.searchQuery, "bar")
        XCTAssertEqual(viewer.activeExcelSession?.sortedPinnedRows(), [0])
        XCTAssertEqual(toasts.count, 1)
        XCTAssertTrue(toasts[0].contains("Prices.xlsx"))
    }

    // MARK: - 7. Hide Bottom Tabs Persistence

    func testHideBottomTabsPersistsInUserDefaults() {
        let defaults = makeIsolatedDefaults()
        let state1 = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: defaults)
        XCTAssertFalse(state1.hideBottomTabs)

        state1.hideBottomTabs = true
        XCTAssertTrue(defaults.bool(forKey: ExcelViewerState.hideBottomTabsKey))

        let state2 = ExcelViewerState(workbook: makeSampleWorkbook(), defaults: defaults)
        XCTAssertTrue(state2.hideBottomTabs)
    }

    // MARK: - 8. Historical Commit Session Isolation & Stale Pending Sheet Clearing

    func testCommitSessionKeyDoesNotCollideWithLiveFile() {
        let root = URL(fileURLWithPath: "/tmp/repo")
        let liveReq = DiffRequest(root: root, path: "data/Config.xlsx", source: .file)
        let commitReq = DiffRequest(root: root, path: "data/Config.xlsx", source: .commit(hash: "abc1234", parent: nil))

        let viewer = ViewerModel()
        viewer.settings = Settings.shared

        viewer.request = liveReq
        let liveKey = viewer.excelSessionKey(for: liveReq.fileURL)

        viewer.request = commitReq
        let commitKey = viewer.excelSessionKey(for: nil)

        XCTAssertNotEqual(liveKey, commitKey)
        XCTAssertTrue(commitKey.hasPrefix("commit:abc1234:"))
    }

    func testUnmatchedPendingExcelSheetIsClearedOnLoad() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dif-excel-stale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("First.xlsx")
        try makeMinimalXLSXFile(at: fileA, sheets: [
            (name: "OnlySheet", headers: ["A"], rows: [["1"]]),
        ])
        let fileB = dir.appendingPathComponent("Second.xlsx")
        try makeMinimalXLSXFile(at: fileB, sheets: [
            (name: "Default", headers: ["A"], rows: [["1"]]),
            (name: "GhostSheet", headers: ["A"], rows: [["2"]]),
        ])

        let viewer = ViewerModel()
        viewer.settings = Settings.shared

        // Request a sheet that does NOT exist in First.xlsx
        viewer.selectExcelSheet("GhostSheet")
        viewer.open(DiffRequest(root: dir, path: "First.xlsx", source: .file))
        await viewer.loadTask?.value

        XCTAssertEqual(viewer.activeExcelSession?.activeSheetName, "OnlySheet")
        XCTAssertNil(viewer.pendingExcelSheet, "Unmatched pendingExcelSheet must be cleared after load")

        // Opening Second.xlsx later must NOT jump to GhostSheet from the stale request
        viewer.open(DiffRequest(root: dir, path: "Second.xlsx", source: .file))
        await viewer.loadTask?.value
        XCTAssertEqual(viewer.activeExcelSession?.activeSheetName, "Default")
    }

    // MARK: - 9. NSCell Copy Safety & AppKit Grid Rendering Regression Tests

    func testExcelHeaderCellCopyInsideAutoreleasepoolDoesNotCrash() {
        let cell = ExcelHeaderCell(textCell: "Price")
        cell.font = .systemFont(ofSize: 12, weight: .semibold)
        cell.hasComment = true
        cell.isSearchMatch = true
        cell.isHighlightedMatch = true
        cell.isDark = true

        // Repeatedly copy via NSCell.copy(with:) (which uses NSCopyObject bitwise memcpy)
        // and drain autorelease pools so any unretained ARC ivars would immediately double-free.
        for i in 0..<20 {
            cell.isDark = (i % 2 == 0)
            autoreleasepool {
                let copied = cell.copy() as? ExcelHeaderCell
                XCTAssertNotNil(copied)
                XCTAssertEqual(copied?.stringValue, "Price")
                XCTAssertEqual(copied?.hasComment, true)
                XCTAssertEqual(copied?.isSearchMatch, true)
                XCTAssertEqual(copied?.isHighlightedMatch, true)
                XCTAssertEqual(copied?.isDark, cell.isDark)
            }
        }
    }

    func testSearchFieldCellCopyInsideAutoreleasepoolDoesNotCrash() throws {
        var text = "query"
        let binding = Binding<String>(get: { text }, set: { text = $0 })
        let searchField = SearchField(text: binding, placeholder: "Search", focusToken: 1)
        let coordinator = searchField.makeCoordinator()
        let field = SearchField.makeConfiguredTextField(
            placeholder: "Search",
            font: .systemFont(ofSize: 13),
            coordinator: coordinator
        )

        let originalCell = try XCTUnwrap(field.cell)
        for _ in 0..<20 {
            autoreleasepool {
                let copied = originalCell.copy() as? NSCell
                XCTAssertNotNil(copied)
            }
        }

        // Verify the field still supplies its dedicated SearchFieldEditor after copying the cell.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(field.currentEditor() is SearchFieldEditor)
        window.close()
    }

    func testExcelGridHostViewLayoutDrawSwitchPinAndTeardown() throws {
        try autoreleasepool {
            let workbook = makeSampleWorkbook()
            let state = ExcelViewerState(workbook: workbook, defaults: makeIsolatedDefaults())
            // Activate search that hits both a cell and a header across sheets.
            state.updateSearch(query: "Apple", mode: .caseInsensitive)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = ExcelGridHostView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
            host.state = state
            host.applyStyle(
                cellFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                headerFont: .systemFont(ofSize: 12, weight: .semibold),
                isDark: true
            )
            host.reloadActiveSheet()

            window.contentView?.addSubview(host)

            @MainActor
            func forceLayoutAndDraw() throws {
                try autoreleasepool {
                    host.layoutSubtreeIfNeeded()
                    window.contentView?.displayIfNeeded()
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                }
            }

            try forceLayoutAndDraw()

            // Switch to light mode and force header + cell redraw.
            host.applyStyle(
                cellFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                headerFont: .systemFont(ofSize: 12, weight: .semibold),
                isDark: false
            )
            try forceLayoutAndDraw()

            // Pin a row, layout, and display.
            state.pinRows([0, 2])
            host.reloadPinnedRows()
            try forceLayoutAndDraw()

            // Switch to sheet 2 (header-only match) and redraw headers.
            state.selectSheet(at: 2)
            host.reloadActiveSheet()
            try forceLayoutAndDraw()

            // Switch to sheet 1 and scroll to a cell.
            state.selectSheet(at: 1)
            host.reloadActiveSheet()
            host.scrollTo(ExcelScrollTarget(sheetIndex: 1, row: 0, col: 1, center: true))
            try forceLayoutAndDraw()

            // Tear down cleanly from the window inside the autoreleasepool.
            host.removeFromSuperview()
            window.close()
        }
    }

    func testExcelGridHostViewResolvesCommentsOnHeadersPinnedRowsBodyCellsAndScroll() throws {
        try autoreleasepool {
            let sheet = XLSXSheet(
                name: "Comments",
                headers: ["ID", "INT_HOLISTIC", "INT_NEED_ASSIGN", "BlankNote"],
                rows: [
                    ["1", "0", "1", "a"],
                    ["2", "1", "0", "b"],
                    ["3", "1", "1", "c"],
                ],
                comments: [
                    XLSXCellAddress(row: -1, col: 1): "Holistic flag\n0: Off\n1: On",
                    XLSXCellAddress(row: -1, col: 2): "Need assign flag",
                    XLSXCellAddress(row: -1, col: 3): "   \n  ",
                    XLSXCellAddress(row: 0, col: 2): "First row note",
                    XLSXCellAddress(row: 2, col: 0): "Third row ID note",
                ]
            )
            let workbook = XLSXWorkbook(sheets: [sheet])
            let state = ExcelViewerState(workbook: workbook, defaults: makeIsolatedDefaults())

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = ExcelGridHostView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
            host.state = state
            host.applyStyle(
                cellFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                headerFont: .systemFont(ofSize: 12, weight: .semibold),
                isDark: true
            )
            host.reloadActiveSheet()
            window.contentView?.addSubview(host)
            host.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()

            // Header cells: col 1 and col 2 have comments; col 0 has none; col 3 is whitespace-only (ignored).
            let headerCol0 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 0))
            let headerCol1 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 1))
            let headerCol2 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 2))
            let headerCol3 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 3))

            XCTAssertNil(host.hoveredComment(atHostPoint: NSPoint(x: headerCol0.midX, y: headerCol0.midY)))
            let hit1 = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: headerCol1.midX, y: headerCol1.midY)))
            XCTAssertEqual(hit1.address, XLSXCellAddress(row: -1, col: 1))
            XCTAssertEqual(hit1.comment, "Holistic flag\n0: Off\n1: On")

            let hit2 = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: headerCol2.midX, y: headerCol2.midY)))
            XCTAssertEqual(hit2.address, XLSXCellAddress(row: -1, col: 2))
            XCTAssertEqual(hit2.comment, "Need assign flag")

            XCTAssertNil(host.hoveredComment(atHostPoint: NSPoint(x: headerCol3.midX, y: headerCol3.midY)))

            // Body cell comment (row 0, col 2)
            let bodyCell = try XCTUnwrap(host.cellFrameInHostForTesting(row: 0, col: 2))
            let hitBody = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: bodyCell.midX, y: bodyCell.midY)))
            XCTAssertEqual(hitBody.address, XLSXCellAddress(row: 0, col: 2))
            XCTAssertEqual(hitBody.comment, "First row note")

            // Pin row 2 and verify hovering over the pinned row resolves originalRow == 2
            state.pinRows([2])
            host.reloadPinnedRows()
            host.layoutSubtreeIfNeeded()
            let pinnedCell = try XCTUnwrap(host.pinnedCellFrameInHostForTesting(pinnedRow: 0, col: 0))
            let hitPinned = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: pinnedCell.midX, y: pinnedCell.midY)))
            XCTAssertEqual(hitPinned.address, XLSXCellAddress(row: 2, col: 0))
            XCTAssertEqual(hitPinned.comment, "Third row ID note")

            // Hide col 1 and verify col 2 shifts left and resolves cleanly
            state.toggleColumn(1)
            host.applyColumnVisibility()
            host.layoutSubtreeIfNeeded()
            let shiftedHeaderCol2 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 2))
            let hitShifted = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: shiftedHeaderCol2.midX, y: shiftedHeaderCol2.midY)))
            XCTAssertEqual(hitShifted.address, XLSXCellAddress(row: -1, col: 2))
            XCTAssertEqual(hitShifted.comment, "Need assign flag")

            // Verify presenter show + hide lifecycle and tight vertical anchoring (even after RunLoop layout)
            let ownerID = UUID()
            let screenRect = window.convertToScreen(host.convert(hitShifted.cellRectInHost, to: nil))
            ExcelCommentTooltipPresenter.shared.show(
                address: hitShifted.address,
                comment: hitShifted.comment,
                anchorScreenRect: screenRect,
                cursorScreenPoint: NSPoint(x: screenRect.midX, y: screenRect.midY),
                isDark: true,
                ownerID: ownerID,
                parentWindow: window
            )
            XCTAssertTrue(ExcelCommentTooltipPresenter.shared.isShowing(ownerID: ownerID))

            // Switch to a multi-line comment and let RunLoop run to confirm panel doesn't balloon vertically.
            ExcelCommentTooltipPresenter.shared.show(
                address: XLSXCellAddress(row: -1, col: 1),
                comment: "天赐:\n开启所需主城等级：与服务器进度条件同时满足",
                anchorScreenRect: screenRect,
                cursorScreenPoint: NSPoint(x: screenRect.midX, y: screenRect.midY),
                isDark: true,
                ownerID: ownerID,
                parentWindow: window
            )
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let panelFrame = try XCTUnwrap(ExcelCommentTooltipPresenter.shared.currentPanelFrameForTesting)
            XCTAssertLessThan(panelFrame.height, 120)
            XCTAssertEqual(panelFrame.maxY, screenRect.minY + 2, accuracy: 2)

            ExcelCommentTooltipPresenter.shared.hide(ownerID: ownerID)
            XCTAssertFalse(ExcelCommentTooltipPresenter.shared.isShowing(ownerID: ownerID))

            host.removeFromSuperview()
            window.close()
        }
    }

    func testExcelGridHostViewHorizontalAndVerticalScrollSyncWithHeaderAndPinnedRows() throws {
        try autoreleasepool {
            let headers = (0..<12).map { "Column_\($0)_HeaderTitle" }
            let rows = (0..<35).map { r in (0..<12).map { c in "Row\(r)_Col\(c)_CellValue" } }
            let sheet1 = XLSXSheet(
                name: "WideSheet",
                headers: headers,
                rows: rows,
                comments: [
                    XLSXCellAddress(row: -1, col: 6): "Header 6 comment",
                    XLSXCellAddress(row: 0, col: 6): "Body row 0 col 6 comment",
                ]
            )
            let sheet2 = XLSXSheet(
                name: "SecondSheet",
                headers: ["S2_A", "S2_B", "S2_C"],
                rows: [["1", "2", "3"]],
                comments: [:]
            )
            let workbook = XLSXWorkbook(sheets: [sheet1, sheet2])
            let state = ExcelViewerState(workbook: workbook, defaults: makeIsolatedDefaults())
            state.pinRows([0])

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false

            let host = ExcelGridHostView(frame: NSRect(x: 0, y: 0, width: 420, height: 280))
            host.state = state
            host.applyStyle(
                cellFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                headerFont: .systemFont(ofSize: 12, weight: .semibold),
                isDark: true
            )
            host.reloadActiveSheet()
            window.contentView?.addSubview(host)
            host.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()

            // Initial alignment: header col 0 at top-left (y == 0), aligned with pinned & body col 0.
            let initialHeader0 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 0))
            let initialPinned0 = try XCTUnwrap(host.pinnedCellFrameInHostForTesting(pinnedRow: 0, col: 0))
            let initialBody0 = try XCTUnwrap(host.cellFrameInHostForTesting(row: 0, col: 0))
            XCTAssertEqual(initialHeader0.minY, 0, accuracy: 0.5)
            XCTAssertEqual(initialHeader0.minX, initialBody0.minX, accuracy: 0.5)
            XCTAssertEqual(initialPinned0.minX, initialBody0.minX, accuracy: 0.5)

            // 1. Scroll content horizontally & vertically:
            //    - Header & pinned row must follow horizontal scroll (exact col alignment).
            //    - Header must stay pinned at top (minY == 0) despite vertical scroll.
            host.scrollMainContentForTesting(x: 320, y: 180)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))

            let scrolledOrigin = host.mainScrollOriginForTesting()
            XCTAssertEqual(scrolledOrigin.x, 320, accuracy: 1.0)
            XCTAssertEqual(scrolledOrigin.y, 180, accuracy: 1.0)

            let hCol5AfterMainScroll = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 5))
            let pCol5AfterMainScroll = try XCTUnwrap(host.pinnedCellFrameInHostForTesting(pinnedRow: 0, col: 5))
            let bCol5AfterMainScroll = try XCTUnwrap(host.cellFrameInHostForTesting(row: 10, col: 5))
            XCTAssertEqual(hCol5AfterMainScroll.minY, 0, accuracy: 0.5)
            XCTAssertEqual(hCol5AfterMainScroll.minX, bCol5AfterMainScroll.minX, accuracy: 0.5)
            XCTAssertEqual(hCol5AfterMainScroll.width, bCol5AfterMainScroll.width, accuracy: 0.5)
            XCTAssertEqual(pCol5AfterMainScroll.minX, bCol5AfterMainScroll.minX, accuracy: 0.5)

            // Hover comment on scrolled header col 6 must resolve cleanly once scrolled into viewport.
            host.scrollMainContentForTesting(x: 960, y: 180)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let hCol6 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 6))
            let bCol6 = try XCTUnwrap(host.cellFrameInHostForTesting(row: 10, col: 6))
            XCTAssertEqual(hCol6.minX, bCol6.minX, accuracy: 0.5)
            XCTAssertTrue(host.bounds.contains(NSPoint(x: hCol6.midX, y: hCol6.midY)))
            let hitHeader6 = try XCTUnwrap(host.hoveredComment(atHostPoint: NSPoint(x: hCol6.midX, y: hCol6.midY)))
            XCTAssertEqual(hitHeader6.address, XLSXCellAddress(row: -1, col: 6))
            XCTAssertEqual(hitHeader6.comment, "Header 6 comment")

            // 2. Scroll header horizontally: main content & pinned row must follow.
            host.scrollHeaderHorizontallyForTesting(x: 540)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))

            XCTAssertEqual(host.mainScrollOriginForTesting().x, 540, accuracy: 1.0)
            let hCol7AfterHeaderScroll = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 7))
            let pCol7AfterHeaderScroll = try XCTUnwrap(host.pinnedCellFrameInHostForTesting(pinnedRow: 0, col: 7))
            let bCol7AfterHeaderScroll = try XCTUnwrap(host.cellFrameInHostForTesting(row: 10, col: 7))
            XCTAssertEqual(hCol7AfterHeaderScroll.minY, 0, accuracy: 0.5)
            XCTAssertEqual(hCol7AfterHeaderScroll.minX, bCol7AfterHeaderScroll.minX, accuracy: 0.5)
            XCTAssertEqual(pCol7AfterHeaderScroll.minX, bCol7AfterHeaderScroll.minX, accuracy: 0.5)

            // 3. Switching sheets resets both header and body scroll to x == 0.
            state.selectSheet(at: 1)
            host.reloadActiveSheet()
            host.layoutSubtreeIfNeeded()
            let sheet2Header0 = try XCTUnwrap(host.cellFrameInHostForTesting(row: -1, col: 0))
            let sheet2Body0 = try XCTUnwrap(host.cellFrameInHostForTesting(row: 0, col: 0))
            XCTAssertEqual(sheet2Header0.minX, 0, accuracy: 0.5)
            XCTAssertEqual(sheet2Header0.minY, 0, accuracy: 0.5)
            XCTAssertEqual(sheet2Body0.minX, 0, accuracy: 0.5)

            host.removeFromSuperview()
            window.close()
        }
    }
}
