import Foundation
import XCTest
@testable import DifKit

final class GitIgnoreTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-gitignore-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let root {
            try? fm.removeItem(at: root)
        }
    }

    func testCreatesGitignoreWhenMissingAndFormatsDirectories() throws {
        let result = try GitIgnore.add([
            GitIgnore.Target(path: "Sources/generated.swift", isDirectory: false),
            GitIgnore.Target(path: "build/output", isDirectory: true),
        ], in: root)

        XCTAssertTrue(result.didModifyFile)
        XCTAssertEqual(result.addedRules, ["Sources/generated.swift", "build/output/"])
        XCTAssertEqual(result.alreadyIgnoredRules, [])

        let content = try String(contentsOf: GitIgnore.gitignoreURL(in: root), encoding: .utf8)
        XCTAssertEqual(content, "Sources/generated.swift\nbuild/output/\n")
    }

    func testAppendsNewlineWhenExistingFileLacksTrailingNewline() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        try Data("*.log".utf8).write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "tmp/cache.bin", isDirectory: false),
        ], in: root)

        XCTAssertTrue(result.didModifyFile)
        XCTAssertEqual(result.addedRules, ["tmp/cache.bin"])

        let content = try String(contentsOf: gitignore, encoding: .utf8)
        XCTAssertEqual(content, "*.log\ntmp/cache.bin\n")
    }

    func testAppendsWithoutExtraBlankLineWhenTrailingNewlineExists() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        try Data("*.log\n".utf8).write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "tmp/a.txt", isDirectory: false),
            GitIgnore.Target(path: "tmp/b.txt", isDirectory: false),
        ], in: root)

        XCTAssertEqual(result.addedRules, ["tmp/a.txt", "tmp/b.txt"])
        let content = try String(contentsOf: gitignore, encoding: .utf8)
        XCTAssertEqual(content, "*.log\ntmp/a.txt\ntmp/b.txt\n")
    }

    func testDeduplicatesWhitespaceAndSlashVariants() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        let original = """
          /path/to/file  
        /dist/
        build
        # commented/out.txt
        !negated/file.txt

        """
        try Data(original.utf8).write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "path/to/file", isDirectory: false),
            GitIgnore.Target(path: "dist", isDirectory: true),
            GitIgnore.Target(path: "build", isDirectory: true),
            GitIgnore.Target(path: "commented/out.txt", isDirectory: false),
            GitIgnore.Target(path: "negated/file.txt", isDirectory: false),
            GitIgnore.Target(path: "negated/file.txt", isDirectory: false),
        ], in: root)

        XCTAssertEqual(result.alreadyIgnoredRules, ["path/to/file", "/dist/", "/build/"])
        XCTAssertEqual(result.addedRules, ["commented/out.txt", "negated/file.txt"])

        let content = try String(contentsOf: gitignore, encoding: .utf8)
        XCTAssertEqual(content, original + "commented/out.txt\nnegated/file.txt\n")
    }

    func testDirectoryOnlyRuleDoesNotSkipFileTargetWithSameName() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        try Data("output/\n".utf8).write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "output", isDirectory: false),
        ], in: root)

        XCTAssertEqual(result.addedRules, ["/output"])
        let content = try String(contentsOf: gitignore, encoding: .utf8)
        XCTAssertEqual(content, "output/\n/output\n")
    }

    func testDoesNotRewriteFileWhenAllRulesAlreadyExist() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        let original = "  /a.tmp \n"
        try Data(original.utf8).write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "a.tmp", isDirectory: false),
        ], in: root)

        XCTAssertFalse(result.didModifyFile)
        XCTAssertEqual(result.addedRules, [])
        XCTAssertEqual(result.alreadyIgnoredRules, ["/a.tmp"])
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), original)
    }

    func testRejectsGitignoreItselfAndInvalidPaths() {
        XCTAssertNil(GitIgnore.cleanRelativePath(".gitignore"))
        XCTAssertNil(GitIgnore.cleanRelativePath("/.gitignore"))
        XCTAssertNil(GitIgnore.cleanRelativePath("sub/.gitignore"))
        XCTAssertNil(GitIgnore.cleanRelativePath("../secret.txt"))
        XCTAssertNil(GitIgnore.cleanRelativePath(""))
        XCTAssertNil(GitIgnore.cleanRelativePath("/"))
        XCTAssertNil(GitIgnore.target(for: root, in: root))
        XCTAssertNil(GitIgnore.target(for: root.appendingPathComponent(".gitignore"), in: root))
        XCTAssertNil(GitIgnore.target(for: root.deletingLastPathComponent().appendingPathComponent("outside.txt"), in: root))

        XCTAssertThrowsError(try GitIgnore.add([
            GitIgnore.Target(path: ".gitignore", isDirectory: false),
        ], in: root)) { error in
            XCTAssertEqual(error as? GitIgnore.UpdateError, .noValidTargets)
        }
    }

    func testResolvesWorktreeRootAndChecksTrackedStatus() async throws {
        let mainRepo = root.appendingPathComponent("main-repo")
        let worktree = root.appendingPathComponent("linked-worktree")
        try fm.createDirectory(at: mainRepo, withIntermediateDirectories: true)

        try await runGit(["init"], in: mainRepo)
        try await runGit(["config", "user.email", "test@example.com"], in: mainRepo)
        try await runGit(["config", "user.name", "Test"], in: mainRepo)

        try Data("hello\n".utf8).write(to: mainRepo.appendingPathComponent("tracked.txt"))
        try await runGit(["add", "tracked.txt"], in: mainRepo)
        try await runGit(["commit", "-m", "initial"], in: mainRepo)

        try await runGit(["worktree", "add", "-b", "wt-branch", worktree.path], in: mainRepo)

        let untrackedInWorktree = worktree.appendingPathComponent("logs/debug.log")
        try fm.createDirectory(at: untrackedInWorktree.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("trace\n".utf8).write(to: untrackedInWorktree)

        let resolvedTarget = GitIgnore.target(for: untrackedInWorktree, in: worktree, isDirectory: false)
        XCTAssertEqual(resolvedTarget, GitIgnore.Target(path: "logs/debug.log", isDirectory: false))

        let trackedBefore = await Git.containsTrackedPath(["logs/debug.log"], in: worktree)
        XCTAssertFalse(trackedBefore)

        let trackedYes = await Git.containsTrackedPath(["tracked.txt"], in: worktree)
        XCTAssertTrue(trackedYes)

        _ = try GitIgnore.add([resolvedTarget!], in: worktree)

        XCTAssertTrue(fm.fileExists(atPath: GitIgnore.gitignoreURL(in: worktree).path))
        XCTAssertFalse(fm.fileExists(atPath: GitIgnore.gitignoreURL(in: mainRepo).path))

        let status = try await Git.status(in: worktree, gitDirectory: nil)
        XCTAssertFalse(status.changes.contains(where: { $0.path == "logs/debug.log" }))

        let listedFiles = await Git.listFiles(in: worktree)
        XCTAssertFalse(listedFiles.contains("logs/debug.log"))

        let allListedFiles = await Git.listFiles(in: worktree, includeIgnored: true)
        XCTAssertTrue(allListedFiles.contains("logs/debug.log"))
        XCTAssertTrue(allListedFiles.contains("tracked.txt"))
        XCTAssertFalse(allListedFiles.contains(where: { $0.hasSuffix("/") }))

        // Nested git repo inside an ignored directory must not emit trailing-slash directory entries.
        let nestedRepo = worktree.appendingPathComponent("logs/nested-repo", isDirectory: true)
        try fm.createDirectory(at: nestedRepo, withIntermediateDirectories: true)
        try await runGit(["init"], in: nestedRepo)
        try Data("nested\n".utf8).write(to: nestedRepo.appendingPathComponent("inner.txt"))

        let withNested = await Git.listFiles(in: worktree, includeIgnored: true)
        XCTAssertFalse(withNested.contains(where: { $0.hasSuffix("/") }))
        XCTAssertTrue(withNested.contains("logs/debug.log"))
    }

    func testPreservesGitignoreSymlinkWhenAppending() throws {
        let sharedDir = root.appendingPathComponent("shared", isDirectory: true)
        try fm.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        let targetFile = sharedDir.appendingPathComponent("common.gitignore")
        try Data("*.log\n".utf8).write(to: targetFile)

        let linkURL = GitIgnore.gitignoreURL(in: root)
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "shared/common.gitignore")

        let result = try GitIgnore.add([GitIgnore.Target(path: "tmp/cache.bin", isDirectory: false)], in: root)
        XCTAssertTrue(result.didModifyFile)

        // Symlink itself must remain intact and point to the updated target.
        let attrs = try fm.attributesOfItem(atPath: linkURL.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: linkURL.path), "shared/common.gitignore")
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "*.log\ntmp/cache.bin\n")
    }

    func testEscapesSpecialCharactersTrailingSpacesAndAnchorsRootSingleSegment() throws {
        let result = try GitIgnore.add([
            GitIgnore.Target(path: "a*b?c[1]\\x.txt", isDirectory: false),
            GitIgnore.Target(path: "trailing ", isDirectory: false),
            GitIgnore.Target(path: "cache", isDirectory: true),
            GitIgnore.Target(path: "#hashdir/file.txt", isDirectory: false),
        ], in: root)

        XCTAssertEqual(result.addedRules, [
            "/a\\*b\\?c\\[1\\]\\\\x.txt",
            "/trailing\\ ",
            "/cache/",
            "\\#hashdir/file.txt",
        ])

        // Re-adding the same special-character targets should deduplicate cleanly.
        let second = try GitIgnore.add([
            GitIgnore.Target(path: "a*b?c[1]\\x.txt", isDirectory: false),
            GitIgnore.Target(path: "trailing ", isDirectory: false),
        ], in: root)
        XCTAssertFalse(second.didModifyFile)
        XCTAssertEqual(second.alreadyIgnoredRules, ["/a\\*b\\?c\\[1\\]\\\\x.txt", "/trailing\\ "])
    }

    func testHandlesBOMCRLFAndNegationRules() throws {
        let gitignore = GitIgnore.gitignoreURL(in: root)
        // UTF-8 BOM + CRLF + a rule later negated by `!`
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(Data("/keep.tmp\r\n/readd.tmp\r\n!/readd.tmp".utf8))
        try bytes.write(to: gitignore)

        let result = try GitIgnore.add([
            GitIgnore.Target(path: "keep.tmp", isDirectory: false),
            GitIgnore.Target(path: "readd.tmp", isDirectory: false),
        ], in: root)

        XCTAssertEqual(result.alreadyIgnoredRules, ["/keep.tmp"])
        XCTAssertEqual(result.addedRules, ["/readd.tmp"])
        XCTAssertTrue(GitIgnore.containsRule("/keep.tmp", in: "\u{FEFF}/keep.tmp\r\n"))

        let updatedData = try Data(contentsOf: gitignore)
        var expectedBytes = Data([0xEF, 0xBB, 0xBF])
        expectedBytes.append(Data("/keep.tmp\r\n/readd.tmp\r\n!/readd.tmp\r\n/readd.tmp\r\n".utf8))
        XCTAssertEqual(updatedData, expectedBytes)
    }

    private func runGit(_ args: [String], in directory: URL) async throws {
        _ = try await Git.run(args, in: directory)
    }
}
