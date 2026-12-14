import AppKit
import XCTest
@testable import DifKit

final class FileTreeTests: XCTestCase {
    /// In `git ls-files` order: a directory's files are listed together.
    private let paths = [
        "README.md",
        "app/build.gradle",
        "app/src/main/java/com/shop/Cart.kt",
        "app/src/main/java/com/shop/ui/CartScreen.kt",
        "app/src/main/java/com/shop/ui/Theme.kt",
        "app/src/main/res/values/strings.xml",
        "docs/guide/intro.md",
        "docs/guide/setup.md",
        "settings.gradle",
    ]

    private func rows(expanded: Set<String> = [], changes: [FileChange] = []) -> [TreeRow] {
        FileTree.rows(index: FileTreeIndex(paths: paths), expanded: expanded, changes: changes)
    }

    func testCollapsedTreeShowsFoldersBeforeFiles() {
        let top = rows()
        XCTAssertEqual(top.map(\.name), ["app", "docs/guide", "README.md", "settings.gradle"])
        XCTAssertEqual(top.map(\.isDirectory), [true, true, false, false])
        XCTAssertTrue(top.allSatisfy { $0.depth == 0 && !$0.isExpanded })
    }

    func testSingleChildChainsShareOneRow() {
        // "docs" holds nothing but "guide", so the two fold into one row that opens the inner directory.
        let docs = rows()[1]
        XCTAssertEqual(docs.name, "docs/guide")
        XCTAssertEqual(docs.path, "docs/guide")
        XCTAssertEqual(docs.id, TreeRow.directoryID("docs/guide"))
        XCTAssertEqual(docs.parentPath, "")

        let open = rows(expanded: ["app", "app/src/main"])
        XCTAssertEqual(open.map(\.name), ["app", "src/main", "java/com/shop", "res/values", "build.gradle",
                                          "docs/guide", "README.md", "settings.gradle"])
        XCTAssertEqual(open.map(\.depth), [0, 1, 2, 2, 1, 0, 0, 0])
        XCTAssertEqual(open[2].path, "app/src/main/java/com/shop")
        XCTAssertEqual(open[2].parentPath, "app/src/main")
    }

    func testAChainStopsWhereADirectoryHoldsFiles() {
        // "app" has build.gradle next to "src", so it keeps a row of its own.
        let open = rows(expanded: ["app"])
        XCTAssertEqual(open.prefix(3).map(\.name), ["app", "src/main", "build.gradle"])
        XCTAssertTrue(open[0].isExpanded)
        XCTAssertFalse(open[1].isExpanded)
    }

    func testNamesSortTheWayFinderDoes() {
        let index = FileTreeIndex(paths: ["b10.txt", "b2.txt", "a.txt", "Zeta/x", "alpha/y"])
        XCTAssertEqual(FileTree.rows(index: index, expanded: [], changes: []).map(\.name),
                       ["alpha", "Zeta", "a.txt", "b2.txt", "b10.txt"])
    }

    func testChangesMarkFilesAndCountUpThroughFolders() {
        let changes = [
            FileChange(path: "app/src/main/java/com/shop/ui/CartScreen.kt", oldPath: nil, kind: .modified),
            FileChange(path: "app/src/main/java/com/shop/Cart.kt", oldPath: nil, kind: .modified),
            FileChange(path: "README.md", oldPath: nil, kind: .modified),
        ]
        let open = rows(expanded: ["app", "app/src/main", "app/src/main/java/com/shop", "app/src/main/java/com/shop/ui"],
                        changes: changes)
        func row(_ id: String) -> TreeRow? { open.first { $0.id == id } }
        XCTAssertEqual(row(TreeRow.directoryID("app"))?.changedBelow, 2)
        XCTAssertEqual(row(TreeRow.directoryID("app/src/main"))?.changedBelow, 2)
        XCTAssertEqual(row(TreeRow.directoryID("app/src/main/java/com/shop/ui"))?.changedBelow, 1)
        XCTAssertEqual(row(TreeRow.directoryID("app/src/main/res/values"))?.changedBelow, 0)
        XCTAssertEqual(row(TreeRow.directoryID("docs/guide"))?.changedBelow, 0)
        XCTAssertEqual(row(TreeRow.fileID("app/src/main/java/com/shop/ui/CartScreen.kt"))?.change?.kind, .modified)
        XCTAssertNil(row(TreeRow.fileID("app/src/main/java/com/shop/ui/Theme.kt"))?.change)
        XCTAssertEqual(row(TreeRow.fileID("README.md"))?.change?.kind, .modified)
    }

    func testOpeningEveryAncestorMakesAFileVisible() {
        let path = "app/src/main/java/com/shop/ui/Theme.kt"
        XCTAssertEqual(FileTree.ancestors(of: path),
                       ["app", "app/src", "app/src/main", "app/src/main/java", "app/src/main/java/com",
                        "app/src/main/java/com/shop", "app/src/main/java/com/shop/ui"])
        XCTAssertEqual(FileTree.ancestors(of: "README.md"), [])

        XCTAssertFalse(rows().contains { $0.id == TreeRow.fileID(path) })
        let revealed = rows(expanded: Set(FileTree.ancestors(of: path)))
        XCTAssertTrue(revealed.contains { $0.id == TreeRow.fileID(path) })
    }

    func testEnclosingRowsAreTheFoldersAboveARow() {
        let open = rows(expanded: Set(FileTree.ancestors(of: "app/src/main/java/com/shop/ui/Theme.kt")))
        let index = open.firstIndex { $0.id == TreeRow.fileID("app/src/main/java/com/shop/ui/Theme.kt") }!
        XCTAssertEqual(FileTree.enclosing(open, at: index).map(\.name), ["app", "src/main", "java/com/shop", "ui"])
        XCTAssertEqual(FileTree.enclosing(open, at: 0), [])
        XCTAssertEqual(FileTree.enclosing(open, at: open.count + 3), [])
    }

    func testFilteredRowsAreFlatAndKeepTheirMatchPositions() {
        let matches = Fuzzy.rank(query: "cart", in: paths, limit: 10)
        let flat = FileTree.rows(matches: matches,
                                 changes: [FileChange(path: "app/src/main/java/com/shop/Cart.kt", oldPath: nil, kind: .added)])
        // Fuzzy matching also finds c-a-r-t scattered through "src/main/res/…/strings.xml"; the real hits rank first.
        XCTAssertEqual(Set(flat.prefix(2).map(\.name)), ["Cart.kt", "CartScreen.kt"])
        XCTAssertTrue(flat.allSatisfy { $0.depth == 0 && !$0.isDirectory && !$0.positions.isEmpty })
        XCTAssertEqual(flat.first { $0.name == "Cart.kt" }?.change?.kind, .added)
    }

    func testIndentTightensForDeepTreesInANarrowPanel() {
        let shallow = [TreeRow(id: "d:a", path: "a", name: "a", depth: 1, isDirectory: true)]
        let deep = [TreeRow(id: "d:a", path: "a", name: "a", depth: 12, isDirectory: true)]
        let roomy = FileTreePanel.indent(for: shallow, width: 300)
        let tight = FileTreePanel.indent(for: deep, width: 200)
        XCTAssertGreaterThan(roomy, tight)
        XCTAssertGreaterThanOrEqual(tight, 5)
        // The whole indentation never takes more than about a third of the panel.
        XCTAssertLessThanOrEqual(tight * 12, 200 * 0.3 + 12)
    }

    @MainActor
    func testFileTreeContextMenuIncludesOpenWithDefaultAppForExistingFilesOnly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-tree-menu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("README.md")
        try "hello\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let subDir = dir.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let store = AppStore.shared
        let prevOpener = store.openWithDefaultApplication
        let prevToast = store.toast
        let prevToastAction = store.toastAction
        var openedURLs: [URL] = []
        defer {
            store.openWithDefaultApplication = prevOpener
            store.dismissToast()
            store.toast = prevToast
            store.toastAction = prevToastAction
        }
        store.openWithDefaultApplication = { url in
            openedURLs.append(url)
            return true
        }

        let project = Project(url: dir)
        let openTitle = L("Open", "打开")
        let defaultAppTitle = L("Open with Default App", "使用默认程序打开")

        // 1. Existing file row includes both "Open with Default App" and "Rename…" after "Open", and invokes the default-app opener.
        let fileRow = TreeRow(id: TreeRow.fileID("README.md"), path: "README.md", name: "README.md", depth: 0, isDirectory: false)
        let fileMenu = FileTreePanel.contextMenu(for: fileRow, in: project, store: store, toggle: {}, open: {})
        let openIndex = try XCTUnwrap(fileMenu.items.firstIndex { $0.title == openTitle })
        let defaultIndex = try XCTUnwrap(fileMenu.items.firstIndex { $0.title == defaultAppTitle })
        let renameIndex = try XCTUnwrap(fileMenu.items.firstIndex { $0.title == L("Rename…", "重命名…") })
        XCTAssertEqual(defaultIndex, openIndex + 1)
        XCTAssertEqual(renameIndex, defaultIndex + 1)

        fileMenu.performActionForItem(at: defaultIndex)
        XCTAssertEqual(openedURLs.map(\.standardizedFileURL), [fileURL.standardizedFileURL])

        // 2. Directory row does not include "Open with Default App" or "Rename…".
        let dirRow = TreeRow(id: TreeRow.directoryID("Sources"), path: "Sources", name: "Sources", depth: 0, isDirectory: true)
        let dirMenu = FileTreePanel.contextMenu(for: dirRow, in: project, store: store, toggle: {}, open: {})
        XCTAssertFalse(dirMenu.items.contains { $0.title == defaultAppTitle })
        XCTAssertFalse(dirMenu.items.contains { $0.title == L("Rename…", "重命名…") })

        // 3. Deleted / missing file row does not include "Open with Default App", "Rename…", or "Delete…".
        let missingRow = TreeRow(
            id: TreeRow.fileID("Deleted.swift"),
            path: "Deleted.swift",
            name: "Deleted.swift",
            depth: 0,
            isDirectory: false,
            change: FileChange(path: "Deleted.swift", oldPath: nil, kind: .deleted)
        )
        let missingMenu = FileTreePanel.contextMenu(for: missingRow, in: project, store: store, toggle: {}, open: {})
        XCTAssertFalse(missingMenu.items.contains { $0.title == defaultAppTitle })
        XCTAssertFalse(missingMenu.items.contains { $0.title == L("Rename…", "重命名…") })
        XCTAssertFalse(missingMenu.items.contains { $0.title == L("Delete…", "删除…") })

        // 4. Existing file and directory rows both expose a red "Delete…" menu item.
        let deleteTitle = L("Delete…", "删除…")
        let fileDeleteItem = try XCTUnwrap(fileMenu.items.first { $0.title == deleteTitle })
        let fileDeleteColor = fileDeleteItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(fileDeleteColor, NSColor.systemRed)

        let dirURL = dir.appendingPathComponent("Sources")
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let dirWithDiskMenu = FileTreePanel.contextMenu(for: dirRow, in: project, store: store, toggle: {}, open: {})
        let dirDeleteItem = try XCTUnwrap(dirWithDiskMenu.items.first { $0.title == deleteTitle })
        let dirDeleteColor = dirDeleteItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(dirDeleteColor, NSColor.systemRed)
    }

    @MainActor
    func testTreeMultiSelectionBatchMenuAndDeleteConfirmation() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("dif-tree-batch-\(UUID().uuidString)")
        let subDir = dir.appendingPathComponent("Sources")
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("A.swift")
        let fileB = subDir.appendingPathComponent("B.swift")
        try "a".write(to: fileA, atomically: true, encoding: .utf8)
        try "b".write(to: fileB, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: dir) }

        let project = Project(url: dir)
        let rowDir = TreeRow(id: TreeRow.directoryID("Sources"), path: "Sources", name: "Sources", depth: 0, isDirectory: true, isExpanded: true)
        let rowB = TreeRow(id: TreeRow.fileID("Sources/B.swift"), path: "Sources/B.swift", name: "B.swift", depth: 1, isDirectory: false)
        let rowA = TreeRow(id: TreeRow.fileID("A.swift"), path: "A.swift", name: "A.swift", depth: 0, isDirectory: false)
        let rows = [rowDir, rowB, rowA]

        // Selecting a parent folder and its child collapses the child for deletion.
        project.treeSelectedID = rowDir.id
        project.treeSelectedIDs = [rowDir.id, rowB.id, rowA.id]
        let targets = FileTreePanel.contextTargets(for: rowA, in: rows, project: project)
        XCTAssertEqual(targets.map(\.path), ["Sources", "A.swift", "Sources/B.swift"].filter { path in targets.contains { $0.path == path } })
        let normalized = AppStore.normalizedTreeTargets(targets, in: project)
        XCTAssertEqual(normalized.map(\.path), ["Sources", "A.swift"])

        let store = AppStore.shared
        let batchMenu = FileTreePanel.contextMenu(for: rowA, rows: rows, in: project, store: store, toggle: {}, open: {})
        let batchDeleteTitle = L("Delete 2 Items…", "删除 2 项…")
        let deleteItem = try XCTUnwrap(batchMenu.items.first { $0.title == batchDeleteTitle })
        let color = deleteItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, NSColor.systemRed)

        // Clicking delete shows a destructive confirmation dialog before touching disk.
        let prevDialog = store.dialog
        let prevPopup = store.popup
        defer {
            store.dialog = prevDialog
            store.popup = prevPopup
        }
        store.deleteTreeRows(targets, in: project)
        XCTAssertEqual(store.popup, .dialog)
        XCTAssertEqual(store.dialog?.style, .destructive)
        XCTAssertTrue(fm.fileExists(atPath: fileA.path))
        XCTAssertTrue(fm.fileExists(atPath: subDir.path))
        store.answerDialog(confirmed: false)
        XCTAssertTrue(fm.fileExists(atPath: fileA.path))
        XCTAssertTrue(fm.fileExists(atPath: subDir.path))
    }

    func testHideHiddenFilesFiltersDotEntriesEmptyParentsAndFoldsChains() {
        let index = FileTreeIndex(paths: [
            ".env",
            ".github/workflows/ci.yml",
            "onlyHidden/.secret",
            "pkg/.DS_Store",
            "pkg/sub/Main.swift",
            "README.md",
        ])
        let changes = [
            FileChange(path: ".env", oldPath: nil, kind: .modified),
            FileChange(path: "pkg/.DS_Store", oldPath: nil, kind: .untracked),
            FileChange(path: "pkg/sub/Main.swift", oldPath: nil, kind: .modified),
        ]

        XCTAssertTrue(FileTree.isHiddenPath(".env"))
        XCTAssertTrue(FileTree.isHiddenPath(".github/workflows/ci.yml"))
        XCTAssertTrue(FileTree.isHiddenPath("pkg/.DS_Store"))
        XCTAssertFalse(FileTree.isHiddenPath("pkg/sub/Main.swift"))

        let visibleAll = FileTree.rows(index: index, expanded: ["pkg", "pkg/sub"], changes: changes, showHidden: true)
        XCTAssertTrue(visibleAll.contains(where: { $0.path == ".env" }))
        XCTAssertTrue(visibleAll.contains(where: { $0.path == ".github/workflows" }))
        XCTAssertTrue(visibleAll.contains(where: { $0.path == "onlyHidden" }))
        XCTAssertEqual(visibleAll.first(where: { $0.path == "pkg" })?.changedBelow, 2)

        let hiddenOff = FileTree.rows(index: index, expanded: ["pkg/sub"], changes: changes, showHidden: false)
        XCTAssertEqual(hiddenOff.map(\.name), ["pkg/sub", "Main.swift", "README.md"])
        XCTAssertEqual(hiddenOff.first(where: { $0.path == "pkg/sub" })?.changedBelow, 1)
        XCTAssertEqual(index.nonHiddenPaths, ["pkg/sub/Main.swift", "README.md"])

        let matches = [
            Fuzzy.Ranked(path: ".env", score: 100, positions: [1]),
            Fuzzy.Ranked(path: "pkg/.DS_Store", score: 90, positions: [4]),
            Fuzzy.Ranked(path: "pkg/sub/Main.swift", score: 80, positions: [8]),
        ]
        XCTAssertEqual(FileTree.rows(matches: matches, changes: changes, showHidden: true).map(\.path),
                       [".env", "pkg/.DS_Store", "pkg/sub/Main.swift"])
        XCTAssertEqual(FileTree.rows(matches: matches, changes: changes, showHidden: false).map(\.path),
                       ["pkg/sub/Main.swift"])
    }
}

final class SidebarLayoutTests: XCTestCase {
    func testAFewProjectsTakeOnlyTheRoomTheyNeed() {
        let one = SidebarView.projectsHeight(count: 1, available: 800)
        let three = SidebarView.projectsHeight(count: 3, available: 800)
        XCTAssertGreaterThanOrEqual(one, SidebarView.rowHeight)
        XCTAssertLessThan(one, SidebarView.rowHeight * 1.5)
        XCTAssertGreaterThan(three, SidebarView.rowHeight * 3)
        XCTAssertLessThan(three, SidebarView.rowHeight * 3.5)
    }

    func testManyProjectsLeaveMostOfTheSidebarToTheTree() {
        let many = SidebarView.projectsHeight(count: 40, available: 800)
        XCTAssertLessThanOrEqual(many, 800 * 0.34)
        // The cut falls mid-row, so the list visibly continues.
        let rows = many / (SidebarView.rowHeight + 2)
        XCTAssertEqual(rows - rows.rounded(.down), 0.5, accuracy: 0.01)
        // Even in a short sidebar a couple of projects stay reachable.
        XCTAssertGreaterThanOrEqual(SidebarView.projectsHeight(count: 40, available: 200), SidebarView.rowHeight * 2)
    }

    /// The divider goes where it is dragged, from a row and a half down to the file tree's bar.
    func testADraggedHeightIsKeptAsItIs() {
        let room: CGFloat = 700
        let mostOfIt = SidebarView.projectsHeight(count: 40, available: 800, chosen: 600, room: room)
        XCTAssertEqual(mostOfIt, 600)
        // Dragged all the way down, the tree keeps its bar.
        let all = SidebarView.projectsHeight(count: 40, available: 800, chosen: 5000, room: room)
        XCTAssertEqual(all, (room - 1 - SidebarView.treeMinimum).rounded())
        // With a few projects the space under them stays, to drop folders on.
        XCTAssertEqual(SidebarView.projectsHeight(count: 3, available: 800, chosen: 600, room: room), 600)
        // Dragged up, a row and a half stays.
        let least = SidebarView.projectsHeight(count: 40, available: 800, chosen: 0, room: room)
        XCTAssertEqual(least, ((SidebarView.rowHeight + 2) * 1.5).rounded())
    }

    /// A terminal dragged as high as it goes leaves the sidebar its least, and in that the projects, however the
    /// divider was dragged, and the tree's bar still fit between the heading and the footer.
    @MainActor
    func testTheLeastHeightHoldsWhatTheSidebarCannotDoWithout() {
        let titlebar: CGFloat = 38
        let least = SidebarView.minimumHeight(titlebar: titlebar)
        // Less the title bar's strip, the heading, the line over the footer and the footer.
        let room = least - titlebar - (UI.s(24) + 4) - 1 - UI.s(34)
        for chosen in [nil, 0, 120, 5000] as [Double?] {
            let projects = SidebarView.projectsHeight(count: 40, available: least, chosen: chosen, room: room)
            XCTAssertLessThanOrEqual(projects + 1 + SidebarView.treeMinimum, room, "chosen \(String(describing: chosen))")
        }
    }
}

final class ShellTests: XCTestCase {
    func testPlainPathsAreTypedAsTheyAre() {
        XCTAssertEqual(Shell.quote("app/src/main/Cart.kt"), "app/src/main/Cart.kt")
        XCTAssertEqual(Shell.quote("app/src/main/Cart.kt:12-18"), "app/src/main/Cart.kt:12-18")
    }

    func testAnythingTheShellWouldInterpretIsQuoted() {
        XCTAssertEqual(Shell.quote("My Notes/a b.txt"), "'My Notes/a b.txt'")
        XCTAssertEqual(Shell.quote("it's.txt"), "'it'\\''s.txt'")
        XCTAssertEqual(Shell.quote("$(rm -rf ~).txt"), "'$(rm -rf ~).txt'")
        XCTAssertEqual(Shell.quote("a;b&c|d.txt"), "'a;b&c|d.txt'")
        XCTAssertEqual(Shell.quote("文档/说明.md"), "'文档/说明.md'")
        XCTAssertEqual(Shell.quote(""), "''")
    }

    func testTheTerminalEnvironmentDescribesAnXtermAndDropsTheAppsOwnSwitches() {
        setenv("DIF_ACTIONS", "files", 1)
        defer { unsetenv("DIF_ACTIONS") }
        let env = Shell.environment(directory: "/tmp/project")
        XCTAssertTrue(env.contains("TERM=xterm-256color"))
        XCTAssertTrue(env.contains("TERM_PROGRAM=DiffCode"))
        XCTAssertFalse(env.contains { $0.hasPrefix("DIF_") })
        XCTAssertTrue(env.contains { $0.hasPrefix("LANG=") || $0.hasPrefix("LC_ALL=") || $0.hasPrefix("LC_CTYPE=") })
    }
}
