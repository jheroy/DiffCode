import AppKit
import Foundation
import XCTest
@testable import DifKit

final class TerminalLinkDetectorTests: XCTestCase {
    private static func displayWidth(of ch: Character) -> Int {
        guard let scalar = ch.unicodeScalars.first else { return 1 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2329...0x232A, 0x2E80...0xA4CF, 0xAC00...0xD7A3,
             0xF900...0xFAFF, 0xFE10...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
             0x2600...0x27BF, 0x1F300...0x1FAFF:
            return 2
        default:
            return 1
        }
    }

    private static func columnOf(_ substring: String, in text: String) -> Int? {
        guard let range = text.range(of: substring) else { return nil }
        return text[..<range.lowerBound].reduce(0) { $0 + displayWidth(of: $1) }
    }

    private static func statusProvider(files: Set<String>, dirs: Set<String> = []) -> TerminalLinkDetector.FileStatusProvider {
        { path in
            if files.contains(path) { return .file }
            if dirs.contains(path) { return .directory }
            return .missing
        }
    }

    private static func detectInLine(
        _ text: String,
        at col: Int,
        roots: [URL] = [],
        home: String = "/Users/tester",
        files: Set<String>,
        dirs: Set<String> = []
    ) -> TerminalFileLinkMatch? {
        var cells: [TerminalLinkCell] = []
        var c = 0
        for ch in text {
            let w = displayWidth(of: ch)
            cells.append(TerminalLinkCell(row: 0, col: c, width: w))
            c += w
        }
        return TerminalLinkDetector.detect(
            in: TerminalLinkLineMap(text: text, cells: cells, targetRow: 0, targetCol: col),
            searchRoots: roots,
            homeDirectory: home,
            fileStatus: statusProvider(files: files, dirs: dirs)
        )
    }

    func testGoCompilerRelativePathWithLineAndColumn() throws {
        let root = URL(fileURLWithPath: "/Users/dev/titan", isDirectory: true)
        let target = "/Users/dev/titan/app/webadmin/weblogic/server_activity_schedule.go"
        let line = "app/webadmin/weblogic/server_activity_schedule.go:1121:6: isValidNewServerWeekday redeclared in this block"

        for probe in ["server_activity_schedule.go", "1121", ":6"] {
            let col = try XCTUnwrap(Self.columnOf(probe, in: line)) + (probe == ":6" ? 1 : 0)
            let match = try XCTUnwrap(Self.detectInLine(line, at: col, roots: [root], files: [target]))
            XCTAssertEqual(match.fileURL.path, target)
            XCTAssertEqual(match.line, 1121)
            XCTAssertEqual(match.column, 5)
            XCTAssertEqual(match.matchedText, "app/webadmin/weblogic/server_activity_schedule.go:1121:6")
            XCTAssertEqual(match.rowSpans, [TerminalCellSpan(row: 0, startCol: 0, endCol: 56)])
        }

        XCTAssertNil(Self.detectInLine(line, at: 56, roots: [root], files: [target]))
        XCTAssertNil(Self.detectInLine(line, at: try XCTUnwrap(Self.columnOf("redeclared", in: line)), roots: [root], files: [target]))
    }

    func testAbsolutePathInsideParenthesesAfterWideCharactersAndEmoji() throws {
        let script = "/Users/wenhuxian/work/git/titan/tools/build_linux.sh"
        let deploy = "/Users/wenhuxian/work/git/titan/.vscode/deploy.sh"

        let line1 = "❌ 构建中断：远程 Docker 编译 all (\(script):252, 退出码 1)。"
        let col1 = try XCTUnwrap(Self.columnOf("\(script):252", in: line1))
        let m1 = try XCTUnwrap(Self.detectInLine(line1, at: col1 + 10, files: [script, deploy]))
        XCTAssertEqual(m1.fileURL.path, script)
        XCTAssertEqual(m1.line, 252)
        XCTAssertNil(m1.column)
        XCTAssertEqual(m1.rowSpans, [TerminalCellSpan(row: 0, startCol: col1, endCol: col1 + "\(script):252".count)])
        XCTAssertNil(Self.detectInLine(line1, at: col1 - 1, files: [script, deploy]))

        let line2 = "❌ 部署中断：编译全部服务 (\(deploy):148，退出码 1)。"
        let col2 = try XCTUnwrap(Self.columnOf("\(deploy):148", in: line2))
        let m2 = try XCTUnwrap(Self.detectInLine(line2, at: col2 + 5, files: [script, deploy]))
        XCTAssertEqual(m2.fileURL.path, deploy)
        XCTAssertEqual(m2.line, 148)
    }

    func testPlainPathAndMultiRootFallback() throws {
        let stdlib = "/usr/local/go/src/time/time.go"
        let stdLine = "✅ Restored time.Now monotonic clock: \(stdlib)"
        let mStd = try XCTUnwrap(Self.detectInLine(stdLine, at: try XCTUnwrap(Self.columnOf(stdlib, in: stdLine)) + 8, files: [stdlib]))
        XCTAssertEqual(mStd.fileURL.path, stdlib)
        XCTAssertNil(mStd.line)

        let subDir = URL(fileURLWithPath: "/Users/dev/titan/app/webadmin", isDirectory: true)
        let repoRoot = URL(fileURLWithPath: "/Users/dev/titan", isDirectory: true)
        let files: Set<String> = [
            "/Users/dev/titan/app/webadmin/weblogic/server.go",
            "/Users/dev/titan/app/webadmin/local.go",
        ]
        let m1 = try XCTUnwrap(Self.detectInLine("app/webadmin/weblogic/server.go:42:3: error", at: 5, roots: [subDir, repoRoot], files: files))
        XCTAssertEqual(m1.fileURL.path, "/Users/dev/titan/app/webadmin/weblogic/server.go")
        XCTAssertEqual(m1.line, 42)
        XCTAssertEqual(m1.column, 2)

        let m2 = try XCTUnwrap(Self.detectInLine("local.go:9", at: 2, roots: [subDir, repoRoot], files: files))
        XCTAssertEqual(m2.fileURL.path, "/Users/dev/titan/app/webadmin/local.go")
        XCTAssertEqual(m2.line, 9)
    }

    func testColonRangesZeroColumnAndPositiveSignRejection() throws {
        let root = URL(fileURLWithPath: "/repo", isDirectory: true)
        let file = "/repo/foo.go"

        // `:line:col-endCol`
        let mRange = try XCTUnwrap(Self.detectInLine("foo.go:10:5-12: err", at: 3, roots: [root], files: [file]))
        XCTAssertEqual(mRange.fileURL.path, file)
        XCTAssertEqual(mRange.line, 10)
        XCTAssertEqual(mRange.column, 4)

        // `:line:0` (0-based column)
        let mZeroCol = try XCTUnwrap(Self.detectInLine("foo.go:10:0: err", at: 3, roots: [root], files: [file]))
        XCTAssertEqual(mZeroCol.line, 10)
        XCTAssertEqual(mZeroCol.column, 0)

        // `:line:0-4`
        let mZeroColRange = try XCTUnwrap(Self.detectInLine("foo.go:10:0-4", at: 3, roots: [root], files: [file]))
        XCTAssertEqual(mZeroColRange.line, 10)
        XCTAssertEqual(mZeroColRange.column, 0)

        // `+10` must NOT be parsed as line 10
        XCTAssertNil(Self.detectInLine("foo.go:+10", at: 3, roots: [root], files: [file]))
        // `:0` line number must NOT be accepted
        XCTAssertNil(Self.detectInLine("foo.go:0", at: 3, roots: [root], files: [file]))
        // `:line-endLine`
        let mLines = try XCTUnwrap(Self.detectInLine("foo.go:10-20", at: 3, roots: [root], files: [file]))
        XCTAssertEqual(mLines.line, 10)
        XCTAssertEqual(mLines.endLine, 20)
        XCTAssertNil(mLines.column)
    }

    func testPrefixColonAndMultipleEqualsSplitting() throws {
        let root = URL(fileURLWithPath: "/repo", isDirectory: true)
        let files: Set<String> = [
            "/repo/app/foo.go",
            "/repo/src/main.swift",
            "/repo/main.go",
            "/tmp/a=b/c.go",
            "/repo/dir/a=1.go",
        ]

        // `error:app/foo.go:10`, `warn:src/main.swift:42`, `error:main.go:10`
        let l1 = "error:app/foo.go:10"
        let m1 = try XCTUnwrap(Self.detectInLine(l1, at: try XCTUnwrap(Self.columnOf("foo.go", in: l1)), roots: [root], files: files))
        XCTAssertEqual(m1.fileURL.path, "/repo/app/foo.go")
        XCTAssertEqual(m1.line, 10)

        let l2 = "warn:src/main.swift:42"
        let m2 = try XCTUnwrap(Self.detectInLine(l2, at: try XCTUnwrap(Self.columnOf("main.swift", in: l2)), roots: [root], files: files))
        XCTAssertEqual(m2.fileURL.path, "/repo/src/main.swift")
        XCTAssertEqual(m2.line, 42)

        let l3 = "error:main.go:10"
        let m3 = try XCTUnwrap(Self.detectInLine(l3, at: try XCTUnwrap(Self.columnOf("main.go", in: l3)), roots: [root], files: files))
        XCTAssertEqual(m3.fileURL.path, "/repo/main.go")
        XCTAssertEqual(m3.line, 10)

        // Multiple `=` in flags/paths
        let eq1 = "--file=/tmp/a=b/c.go:10"
        let me1 = try XCTUnwrap(Self.detectInLine(eq1, at: try XCTUnwrap(Self.columnOf("c.go", in: eq1)), roots: [root], files: files))
        XCTAssertEqual(me1.fileURL.path, "/tmp/a=b/c.go")
        XCTAssertEqual(me1.line, 10)

        let eq2 = "--out=dir/a=1.go:10"
        let me2 = try XCTUnwrap(Self.detectInLine(eq2, at: try XCTUnwrap(Self.columnOf("dir", in: eq2)), roots: [root], files: files))
        XCTAssertEqual(me2.fileURL.path, "/repo/dir/a=1.go")
        XCTAssertEqual(me2.line, 10)
    }

    func testQuotedPathsPythonTracebackAndNonMispairedQuotes() throws {
        let root = URL(fileURLWithPath: "/repo", isDirectory: true)
        let files: Set<String> = [
            "/repo/scripts/run.py",
            "/repo/app.go",
            "/repo/all",
            "/Users/dev/My Project/run.py",
        ]

        // Python traceback hovering on path AND hovering on `, line 88`
        let pyLine = #"  File "/repo/scripts/run.py", line 88, in main"#
        let mPath = try XCTUnwrap(Self.detectInLine(pyLine, at: try XCTUnwrap(Self.columnOf("run.py", in: pyLine)), roots: [root], files: files))
        XCTAssertEqual(mPath.fileURL.path, "/repo/scripts/run.py")
        XCTAssertEqual(mPath.line, 88)

        let mLine = try XCTUnwrap(Self.detectInLine(pyLine, at: try XCTUnwrap(Self.columnOf("line 88", in: pyLine)) + 2, roots: [root], files: files))
        XCTAssertEqual(mLine.fileURL.path, "/repo/scripts/run.py")
        XCTAssertEqual(mLine.line, 88)

        // Quoted path with spaces and `:line:col`
        let spaced = #"open "/Users/dev/My Project/run.py:10:4" now"#
        let mSpaced = try XCTUnwrap(Self.detectInLine(spaced, at: try XCTUnwrap(Self.columnOf("My Project", in: spaced)), roots: [root], files: files))
        XCTAssertEqual(mSpaced.fileURL.path, "/Users/dev/My Project/run.py")
        XCTAssertEqual(mSpaced.line, 10)
        XCTAssertEqual(mSpaced.column, 3)

        // Bare word in quotes must NOT match even if a file named `all` exists
        let bareQuote = #"target "all" failed"#
        XCTAssertNil(Self.detectInLine(bareQuote, at: try XCTUnwrap(Self.columnOf("all", in: bareQuote)), roots: [root], files: files))

        // Multiple quotes on same line must NOT mis-pair across unquoted path between them
        let multiQuote = #"say "hi" /repo/app.go and "bye""#
        let mBetween = try XCTUnwrap(Self.detectInLine(multiQuote, at: try XCTUnwrap(Self.columnOf("/repo/app.go", in: multiQuote)) + 2, roots: [root], files: files))
        XCTAssertEqual(mBetween.fileURL.path, "/repo/app.go")
    }

    func testTypeScriptParenFormatsHashRangesAndSoftWrap() throws {
        let root = URL(fileURLWithPath: "/repo", isDirectory: true)
        let files: Set<String> = ["/repo/src/app.ts", "/repo/app/webadmin/weblogic/server_activity_schedule.go"]

        for tsLine in ["src/app.ts(12,5): error TS2304", "src/app.ts(12, 5): error TS2304"] {
            let col = tsLine.contains(", 5") ? 15 : 4
            let m = try XCTUnwrap(Self.detectInLine(tsLine, at: col, roots: [root], files: files))
            XCTAssertEqual(m.fileURL.path, "/repo/src/app.ts")
            XCTAssertEqual(m.line, 12)
            XCTAssertEqual(m.column, 4)
        }

        let hashLine = "See src/app.ts#L10-L20 for details"
        let mh = try XCTUnwrap(Self.detectInLine(hashLine, at: try XCTUnwrap(Self.columnOf("src/app.ts", in: hashLine)) + 3, roots: [root], files: files))
        XCTAssertEqual(mh.line, 10)
        XCTAssertEqual(mh.endLine, 20)

        // Combining characters in separate cells must preserve 1:1 chars/cells alignment
        let combiningChars: [Character] = ["e", "\u{0301}", " ", "s", "r", "c", "/", "a", "p", "p", ".", "t", "s", ":", "7"]
        let combiningCells = combiningChars.enumerated().map { TerminalLinkCell(row: 0, col: $0.offset, width: 1) }
        let mComb = try XCTUnwrap(TerminalLinkDetector.detect(
            in: TerminalLinkLineMap(chars: combiningChars, cells: combiningCells, targetRow: 0, targetCol: 5),
            searchRoots: [root],
            fileStatus: Self.statusProvider(files: files)
        ))
        XCTAssertEqual(mComb.fileURL.path, "/repo/src/app.ts")
        XCTAssertEqual(mComb.line, 7)

        // Soft-wrapped line across 2 rows
        let row0 = "  app/webadmin/weblogic/server_"
        let row1 = "activity_schedule.go:1121:6: err"
        let chars = Array(row0) + Array(row1)
        let cells = row0.indices.enumerated().map { TerminalLinkCell(row: 10, col: $0.offset, width: 1) }
            + row1.indices.enumerated().map { TerminalLinkCell(row: 11, col: $0.offset, width: 1) }
        let mWrap = try XCTUnwrap(TerminalLinkDetector.detect(
            in: TerminalLinkLineMap(chars: chars, cells: cells, targetRow: 11, targetCol: 5),
            searchRoots: [root],
            fileStatus: Self.statusProvider(files: files)
        ))
        XCTAssertEqual(mWrap.line, 1121)
        XCTAssertEqual(mWrap.column, 5)
        XCTAssertEqual(mWrap.rowSpans, [
            TerminalCellSpan(row: 10, startCol: 2, endCol: row0.count),
            TerminalCellSpan(row: 11, startCol: 0, endCol: "activity_schedule.go:1121:6".count),
        ])
    }

    func testRejectsDirectoriesMissingPathsVersionsAndWebURLs() throws {
        let root = URL(fileURLWithPath: "/Users/dev/titan", isDirectory: true)
        let files: Set<String> = ["/Users/dev/titan/all"]
        let dirs: Set<String> = ["/Users/dev/titan/app/webadmin/weblogic"]

        XCTAssertNil(Self.detectInLine("# git.7piratesgames.com/7pirates/titan/app/webadmin/weblogic", at: 10, roots: [root], files: files, dirs: dirs))
        XCTAssertNil(Self.detectInLine("app/webadmin/weblogic", at: 5, roots: [root], files: files, dirs: dirs))
        let wordLine = "编译 all 失败 v1.26.0"
        XCTAssertNil(Self.detectInLine(wordLine, at: try XCTUnwrap(Self.columnOf("all", in: wordLine)), roots: [root], files: files, dirs: dirs))
        XCTAssertNil(Self.detectInLine(wordLine, at: try XCTUnwrap(Self.columnOf("v1.26.0", in: wordLine)), roots: [root], files: files, dirs: dirs))
        XCTAssertNil(Self.detectInLine("https://example.com/app/main.go:10", at: 12, roots: [root], files: files, dirs: dirs))
    }

    func testParseExplicitLocalLinkVariants() throws {
        let root = URL(fileURLWithPath: "/repo", isDirectory: true)
        let files: Set<String> = [
            "/repo/foo.go",
            "/repo/a.go",
            "/repo/run.py",
            "/Users/dev/我的 项目/a.go",
        ]
        let provider = Self.statusProvider(files: files)

        let p1 = try XCTUnwrap(TerminalLinkDetector.parseExplicitLocalLink("(foo.go:10)", searchRoots: [root], fileStatus: provider))
        XCTAssertEqual(p1.fileURL.path, "/repo/foo.go")
        XCTAssertEqual(p1.line, 10)

        let p2 = try XCTUnwrap(TerminalLinkDetector.parseExplicitLocalLink("--file=/repo/a.go:10", searchRoots: [root], fileStatus: provider))
        XCTAssertEqual(p2.fileURL.path, "/repo/a.go")
        XCTAssertEqual(p2.line, 10)

        let p3 = try XCTUnwrap(TerminalLinkDetector.parseExplicitLocalLink("error:/repo/a.go:10", searchRoots: [root], fileStatus: provider))
        XCTAssertEqual(p3.fileURL.path, "/repo/a.go")
        XCTAssertEqual(p3.line, 10)

        let p4 = try XCTUnwrap(TerminalLinkDetector.parseExplicitLocalLink(#"File "/repo/run.py", line 42"#, searchRoots: [root], fileStatus: provider))
        XCTAssertEqual(p4.fileURL.path, "/repo/run.py")
        XCTAssertEqual(p4.line, 42)

        // Unescaped spaces & CJK in `file://` URL
        let p5 = try XCTUnwrap(TerminalLinkDetector.parseExplicitLocalLink("file:///Users/dev/我的 项目/a.go#L15:4", searchRoots: [], fileStatus: provider))
        XCTAssertEqual(p5.fileURL.path, "/Users/dev/我的 项目/a.go")
        XCTAssertEqual(p5.line, 15)
        XCTAssertEqual(p5.column, 3)

        XCTAssertNil(TerminalLinkDetector.parseExplicitLocalLink("https://example.com/foo.go", searchRoots: [root], fileStatus: provider))
        XCTAssertNil(TerminalLinkDetector.parseExplicitLocalLink("mailto:dev@example.com", searchRoots: [root], fileStatus: provider))
    }

    @MainActor
    func testDifTerminalViewEndToEndOSC8OSC7AndCellMetrics() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-termlink-test-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("app/webadmin/weblogic", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let goFile = subDir.appendingPathComponent("server_activity_schedule.go")
        try "package weblogic\n".write(to: goFile, atomically: true, encoding: .utf8)
        let readmeFile = tmpDir.appendingPathComponent("README.md")
        try "# Readme\n".write(to: readmeFile, atomically: true, encoding: .utf8)

        let view = DifTerminalView(frame: NSRect(x: 0, y: 0, width: 1200, height: 300))
        view.searchRootsProvider = { [tmpDir] }

        // Cell size must stay constant single-cell width even when caret rests on a wide CJK glyph.
        let initialCell = view.resolvedCellSize()
        view.feed(text: "app/webadmin/weblogic/server_activity_schedule.go:1121:6: redeclared\r\n")
        // Row 1: Explicit OSC 8 external link whose display text matches local `README.md` must NOT be hijacked.
        view.feed(text: "\u{1B}]8;;https://example.com\u{07}README.md\u{1B}]8;;\u{07}\r\n")
        // Row 2: Explicit OSC 8 local file link should resolve directly.
        view.feed(text: "\u{1B}]8;;\(goFile.absoluteString)#L20:3\u{07}open-go\u{1B}]8;;\u{07}\r\n")
        // Move cursor onto a wide CJK character and confirm resolvedCellSize does not double.
        view.feed(text: "中文\u{08}")
        XCTAssertEqual(view.resolvedCellSize(), initialCell)

        let row0 = try XCTUnwrap(view.detectFileLink(atBufferRow: 0, col: 25))
        XCTAssertEqual(row0.fileURL.standardizedFileURL.path, goFile.standardizedFileURL.path)
        XCTAssertEqual(row0.line, 1121)
        XCTAssertEqual(row0.column, 5)

        // Row 1: external OSC 8 URL is left to SwiftTerm, not hijacked by local README.md
        XCTAssertNil(view.detectFileLink(atBufferRow: 1, col: 2))

        // Row 2: local OSC 8 URL resolves to goFile:20:2 (0-based col)
        let row2 = try XCTUnwrap(view.detectFileLink(atBufferRow: 2, col: 2))
        XCTAssertEqual(row2.fileURL.standardizedFileURL.path, goFile.standardizedFileURL.path)
        XCTAssertEqual(row2.line, 20)
        XCTAssertEqual(row2.column, 2)

        // OSC 7 host filtering: local host accepted, remote SSH host ignored, empty string clears.
        XCTAssertNotNil(DifTerminalView.parseLocalOSC7Directory("file://localhost\(tmpDir.path)"))
        XCTAssertNotNil(DifTerminalView.parseLocalOSC7Directory("file://\(ProcessInfo.processInfo.hostName)\(tmpDir.path)"))
        XCTAssertNil(DifTerminalView.parseLocalOSC7Directory("file://remote-ssh-host.invalid/var/tmp"))
        view.hostCurrentDirectoryUpdate(source: view, directory: "file://localhost\(tmpDir.path)")
        XCTAssertEqual(view.osc7Directory?.standardizedFileURL.path, tmpDir.standardizedFileURL.path)
        view.hostCurrentDirectoryUpdate(source: view, directory: "file://remote-ssh-host.invalid/var/tmp")
        XCTAssertEqual(view.osc7Directory?.standardizedFileURL.path, tmpDir.standardizedFileURL.path)
        view.hostCurrentDirectoryUpdate(source: view, directory: "")
        XCTAssertNil(view.osc7Directory)
    }
}
