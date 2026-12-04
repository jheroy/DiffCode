import AppKit
import XCTest
@testable import DifKit

final class CopyPathTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "dif-copypath") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testResolveFileURLInsideAndOutsideRepo() throws {
        let workspace = try makeTempDir()
        let repo = workspace.appendingPathComponent("MyProject", isDirectory: true)
        let siblingRepo = workspace.appendingPathComponent("MyProject-extra", isDirectory: true)
        let nestedDir = repo.appendingPathComponent("Sources/App", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingRepo, withIntermediateDirectories: true)

        let fileURL = nestedDir.appendingPathComponent("Store.swift")
        let siblingFileURL = siblingRepo.appendingPathComponent("Other.swift")

        let inside = ProjectPathResolver.resolve(fileURL: fileURL, repoURL: repo)
        XCTAssertEqual(inside.relativePath, "Sources/App/Store.swift")
        XCTAssertEqual(inside.absolutePath, fileURL.standardizedFileURL.path)

        let dirInside = ProjectPathResolver.resolve(fileURL: nestedDir, repoURL: repo)
        XCTAssertEqual(dirInside.relativePath, "Sources/App")
        XCTAssertEqual(dirInside.absolutePath, nestedDir.standardizedFileURL.path)

        let repoItself = ProjectPathResolver.resolve(fileURL: repo, repoURL: repo)
        XCTAssertNil(repoItself.relativePath)
        XCTAssertEqual(repoItself.absolutePath, repo.standardizedFileURL.path)

        let sibling = ProjectPathResolver.resolve(fileURL: siblingFileURL, repoURL: repo)
        XCTAssertNil(sibling.relativePath)
        XCTAssertEqual(sibling.absolutePath, siblingFileURL.standardizedFileURL.path)

        let noRepo = ProjectPathResolver.resolve(fileURL: fileURL, repoURL: nil)
        XCTAssertNil(noRepo.relativePath)
        XCTAssertEqual(noRepo.absolutePath, fileURL.standardizedFileURL.path)
    }

    func testResolvePathAndSymlinkCanonicalization() throws {
        let workspace = try makeTempDir()
        let realRepo = workspace.appendingPathComponent("RealRepo", isDirectory: true)
        let subDir = realRepo.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let fileURL = subDir.appendingPathComponent("File.swift")
        try "let x = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let symlinkRepo = workspace.appendingPathComponent("LinkRepo", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRepo, withDestinationURL: realRepo)

        let viaSymlink = ProjectPathResolver.resolve(fileURL: fileURL, repoURL: symlinkRepo)
        XCTAssertEqual(viaSymlink.relativePath, "Sources/File.swift")

        let cleaned = ProjectPathResolver.resolve(path: "./Sources//Deleted.swift", in: realRepo)
        XCTAssertEqual(cleaned.relativePath, "Sources/Deleted.swift")
        XCTAssertEqual(cleaned.absolutePath, realRepo.appendingPathComponent("Sources/Deleted.swift").standardizedFileURL.path)

        let escaped = ProjectPathResolver.resolve(path: "../Outside.swift", in: realRepo)
        XCTAssertNil(escaped.relativePath)

        let empty = ProjectPathResolver.resolve(path: ".", in: realRepo)
        XCTAssertNil(empty.relativePath)
    }

    func testResolveDiffRequestForProjectAndExternalFiles() throws {
        let workspace = try makeTempDir()
        let repo = workspace.appendingPathComponent("Repo", isDirectory: true)
        let externalDir = workspace.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let projectReq = DiffRequest(
            root: repo,
            path: "Sources/Main.swift",
            oldPath: nil,
            kind: .modified,
            source: .worktree(base: "HEAD")
        )
        let resolvedProject = ProjectPathResolver.resolve(request: projectReq, activeRepoURL: repo)
        XCTAssertEqual(resolvedProject.relativePath, "Sources/Main.swift")
        XCTAssertEqual(resolvedProject.absolutePath, repo.appendingPathComponent("Sources/Main.swift").standardizedFileURL.path)
        XCTAssertEqual(resolvedProject.formatted(relative: true, lineNumber: 42), "Sources/Main.swift:42")
        XCTAssertEqual(
            resolvedProject.formatted(relative: false, lineNumber: 42),
            "\(repo.appendingPathComponent("Sources/Main.swift").standardizedFileURL.path):42"
        )

        let externalFile = externalDir.appendingPathComponent("Stdlib.swift")
        let externalReq = DiffRequest(
            root: externalDir,
            path: "Stdlib.swift",
            oldPath: nil,
            kind: nil,
            source: .externalFile(displayPath: externalFile.path, workspaceRoot: nil)
        )
        let resolvedExternal = ProjectPathResolver.resolve(request: externalReq, activeRepoURL: repo)
        XCTAssertNil(resolvedExternal.relativePath)
        XCTAssertEqual(resolvedExternal.absolutePath, externalFile.standardizedFileURL.path)
        XCTAssertNil(resolvedExternal.formatted(relative: true, lineNumber: 10))
        XCTAssertEqual(resolvedExternal.formatted(relative: false, lineNumber: 10), "\(externalFile.standardizedFileURL.path):10")
    }

    @MainActor
    func testCommandsAndMenusExposeRelativeAndAbsolutePathOptions() throws {
        let workspace = try makeTempDir()
        let repo = workspace.appendingPathComponent("Repo", isDirectory: true)
        let externalDir = workspace.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let store = AppStore.shared
        let prevReq = store.viewer.request
        let prevDoc = store.viewer.document
        let prevContainer = store.viewer.container
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevToast = store.toast
        defer {
            store.viewer.request = prevReq
            store.viewer.document = prevDoc
            store.viewer.container = prevContainer
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.toast = prevToast
        }

        let commandIDs = Set(store.commands.map(\.id))
        XCTAssertTrue(commandIDs.contains("file.copyPath"))
        XCTAssertTrue(commandIDs.contains("file.copyAbsolutePath"))
        XCTAssertTrue(commandIDs.contains("file.copyReference"))
        XCTAssertTrue(commandIDs.contains("file.copyAbsoluteReference"))

        let project = Project(url: repo)
        store.projects = [project]
        store.selectedProjectID = project.id

        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        let doc = DiffDocument(
            left: .empty,
            right: TextBuffer(lines: ["line 1", "line 2", "line 3"]),
            hunks: [],
            language: .swift,
            isPlainFile: true
        )
        store.viewer.container = container
        store.viewer.document = doc
        container.show(doc, mode: .single, preserveScroll: false)
        store.viewer.request = DiffRequest(
            root: repo,
            path: "Sources/Demo.swift",
            oldPath: nil,
            kind: nil,
            source: .file
        )

        let projectMenu = try XCTUnwrap(store.viewerContextMenu())
        let relTitle = L("Copy Relative Path", "复制相对工程路径")
        let absTitle = L("Copy Absolute Path", "复制绝对路径")
        let relLineTitle = L("Copy Relative Path with Line Number", "复制相对工程路径和行号")
        let absLineTitle = L("Copy Absolute Path with Line Number", "复制绝对路径和行号")

        XCTAssertEqual(projectMenu.items.first { $0.title == relTitle }?.isEnabled, true)
        XCTAssertEqual(projectMenu.items.first { $0.title == absTitle }?.isEnabled, true)
        XCTAssertEqual(projectMenu.items.first { $0.title == relLineTitle }?.isEnabled, true)
        XCTAssertEqual(projectMenu.items.first { $0.title == absLineTitle }?.isEnabled, true)

        store.copyRelativePath()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Sources/Demo.swift")

        store.copyAbsolutePath()
        XCTAssertEqual(
            NSPasteboard.general.string(forType: .string),
            repo.appendingPathComponent("Sources/Demo.swift").standardizedFileURL.path
        )

        store.viewer.request = DiffRequest(
            root: externalDir,
            path: "Out.swift",
            oldPath: nil,
            kind: nil,
            source: .externalFile(displayPath: externalDir.appendingPathComponent("Out.swift").path, workspaceRoot: nil)
        )
        let externalMenu = try XCTUnwrap(store.viewerContextMenu())
        XCTAssertEqual(externalMenu.items.first { $0.title == relTitle }?.isEnabled, false)
        XCTAssertEqual(externalMenu.items.first { $0.title == absTitle }?.isEnabled, true)
        XCTAssertEqual(externalMenu.items.first { $0.title == relLineTitle }?.isEnabled, false)
        XCTAssertEqual(externalMenu.items.first { $0.title == absLineTitle }?.isEnabled, true)

        let listMenu = NSMenu()
        store.addCopyPathMenuItems(forProjectPath: "Sources/Demo.swift", in: project, to: listMenu)
        XCTAssertEqual(listMenu.items.map(\.title), [relTitle, absTitle])

        let treeRowFile = TreeRow(
            id: "file:Sources/Demo.swift",
            path: "Sources/Demo.swift",
            name: "Demo.swift",
            depth: 1,
            isDirectory: false
        )
        let treeMenu = FileTreePanel.contextMenu(for: treeRowFile, in: project, store: store, toggle: {}, open: {})
        XCTAssertEqual(Array(treeMenu.items.suffix(2).map(\.title)), [relTitle, absTitle])

        let commit = Commit(
            hash: "abc123456789",
            parents: [],
            author: "Test",
            email: "test@example.invalid",
            date: Date(),
            refs: [],
            subject: "Initial"
        )
        let fileChange = FileChange(path: "Sources/Demo.swift", oldPath: nil, kind: .modified)
        let commitMenu = store.commitFileMenu(fileChange, in: [commit], project: project)
        XCTAssertEqual(Array(commitMenu.items.suffix(2).map(\.title)), [relTitle, absTitle])
    }
}
