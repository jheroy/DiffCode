import Foundation
import XCTest
@testable import DifKit

final class AICodeReviewerTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "dif-ai-review") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeRepo(prefix: String = "dif-ai-review-repo") throws -> URL {
        let dir = try makeTempDir(prefix)
        try runGit(["init", "-q", "-b", "main"], in: dir)
        return dir
    }

    private func writeFile(_ relPath: String, content: String, in root: URL) throws {
        let url = root.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func runGit(_ arguments: [String], in dir: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Git.executable)
        p.arguments = [
            "-c", "user.name=Dif Tests",
            "-c", "user.email=tests@example.invalid",
            "-c", "commit.gpgsign=false",
        ] + arguments
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func gitOutput(_ arguments: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Git.executable)
        p.arguments = arguments
        p.currentDirectoryURL = dir
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Independent Review Model Settings

    @MainActor
    func testSettingsReviewProviderAndModelAreIndependentFromCommitAndGrouping() {
        let suiteName = "dif-review-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        settings.setAIProvider(.agy, for: .commit)
        settings.setAIModel("gemini-3.8-flash", for: .agy, task: .commit)

        settings.setAIProvider(.claude, for: .grouping)
        settings.setAIModel("claude-sonnet-4-5", for: .claude, task: .grouping)

        settings.setAIProvider(.codex, for: .review)
        settings.setAIModel("gpt-5.3-codex", for: .codex, task: .review)

        XCTAssertEqual(settings.aiProvider(for: .commit), .agy)
        XCTAssertEqual(settings.aiProvider(for: .grouping), .claude)
        XCTAssertEqual(settings.aiProvider(for: .review), .codex)

        XCTAssertEqual(settings.aiModel(for: .agy, task: .commit), "gemini-3.8-flash")
        XCTAssertEqual(settings.aiModel(for: .claude, task: .grouping), "claude-sonnet-4-5")
        XCTAssertEqual(settings.aiModel(for: .codex, task: .review), "gpt-5.3-codex")
        XCTAssertNil(settings.aiModel(for: .codex, task: .commit))
        XCTAssertNil(settings.aiModel(for: .codex, task: .grouping))

        // Reload from persisted defaults to verify round-trip independence.
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.aiProvider(for: .commit), .agy)
        XCTAssertEqual(reloaded.aiProvider(for: .grouping), .claude)
        XCTAssertEqual(reloaded.aiProvider(for: .review), .codex)
        XCTAssertEqual(reloaded.aiModel(for: .agy, task: .commit), "gemini-3.8-flash")
        XCTAssertEqual(reloaded.aiModel(for: .claude, task: .grouping), "claude-sonnet-4-5")
        XCTAssertEqual(reloaded.aiModel(for: .codex, task: .review), "gpt-5.3-codex")
    }

    // MARK: - Context-Rich Diff Collection

    func testCollectWorkingTreeDiffIncludesContextExactLineNumbersAndRespectsExcludedLines() async throws {
        let repo = try makeRepo()
        let initialLines = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Sources/Worker.swift", content: initialLines, in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Initial"], in: repo)

        var updated = (1...20).map { "line \($0)" }
        updated[3] = "line 4 updated"     // 0-based index 3 -> 1-based L4
        updated[15] = "line 16 unchecked" // 0-based index 15 -> 1-based L16 (will be excluded)
        try writeFile("Sources/Worker.swift", content: updated.joined(separator: "\n") + "\n", in: repo)

        let status = try await Git.status(in: repo)
        let excluded: [String: Set<ChangeLine>] = [
            "Sources/Worker.swift": [
                ChangeLine(removed: true, line: 15, text: "line 16"),
                ChangeLine(removed: false, line: 15, text: "line 16 unchecked"),
            ],
        ]

        let payload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .workingTree(
                files: status.changes,
                excludedLines: excluded,
                isInitial: false,
                isPartialSelection: true
            ),
            contextLines: 2
        )

        XCTAssertEqual(payload.fileCount, 1)
        XCTAssertEqual(payload.totalHunks, 1)
        let file = try XCTUnwrap(payload.files.first)
        XCTAssertEqual(file.firstTargetLine, 4)
        XCTAssertTrue(file.body.contains("  [L2] line 2"))
        XCTAssertTrue(file.body.contains("- [old L4] line 4"))
        XCTAssertTrue(file.body.contains("+ [L4] line 4 updated"))
        XCTAssertTrue(file.body.contains("  [L6] line 6"))
        XCTAssertFalse(file.body.contains("line 16 unchecked"))
    }

    func testCollectGroupDiffAcrossWorkingTreeComparisonAndCommits() async throws {
        let repo = try makeRepo()
        let baseLines = (1...25).map { "let item\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try writeFile("Split.swift", content: baseLines, in: repo)
        try writeFile("Other.swift", content: "let other = 1\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Base"], in: repo)
        let baseHash = try gitOutput(["rev-parse", "HEAD"], in: repo)

        var featureLines = (1...25).map { "let item\($0) = \($0)" }
        featureLines[1] = "let item2 = 200"   // hunk 0
        featureLines[21] = "let item22 = 220" // hunk 1
        try writeFile("Split.swift", content: featureLines.joined(separator: "\n") + "\n", in: repo)
        try writeFile("Other.swift", content: "let other = 2\n", in: repo)

        // 1. Working tree group targeting only hunk 1 of Split.swift
        let wtStatus = try await Git.status(in: repo)
        let groupA = AIHunkGroup(
            name: "Group A",
            summary: "Update item22",
            files: [AIHunkGroupFile(path: "Split.swift", hunkIndices: [1], coversWholeFile: false, hunkSpans: nil)]
        )
        let groupB = AIHunkGroup(
            name: "Group B",
            summary: "Update item2 and Other",
            files: [
                AIHunkGroupFile(path: "Split.swift", hunkIndices: [0], coversWholeFile: false, hunkSpans: nil),
                AIHunkGroupFile(path: "Other.swift", hunkIndices: [0], coversWholeFile: true, hunkSpans: nil),
            ]
        )

        let wtPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .group(
                group: groupA,
                allGroups: [groupA, groupB],
                source: .workingTree,
                files: wtStatus.changes,
                isInitial: false
            )
        )
        XCTAssertEqual(wtPayload.fileCount, 1)
        XCTAssertEqual(wtPayload.totalHunks, 1)
        XCTAssertTrue(wtPayload.files[0].body.contains("+ [L22] let item22 = 220"))
        XCTAssertFalse(wtPayload.files[0].body.contains("item2 = 200"))

        // Commit changes and test comparison + commits sources
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Feature changes"], in: repo)
        let headHash = try gitOutput(["rev-parse", "HEAD"], in: repo)

        let compFiles = try await Git.compareFiles(base: baseHash, head: headHash, in: repo)
        let compSource = AIHunkGroupingSource.ComparisonSource(
            title: "Base",
            baseHash: baseHash,
            targetRef: baseHash,
            forkPoint: false,
            headTitle: "HEAD",
            headHash: headHash,
            stashUntrackedHash: nil,
            isStash: false
        )
        let compPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .group(
                group: groupA,
                allGroups: [groupA, groupB],
                source: .comparison(compSource),
                files: compFiles,
                isInitial: false
            )
        )
        XCTAssertEqual(compPayload.fileCount, 1)
        XCTAssertTrue(compPayload.files[0].body.contains("+ [L22] let item22 = 220"))
        XCTAssertFalse(compPayload.files[0].body.contains("item2 = 200"))

        let commitsSource = AIHunkGroupingSource.CommitsSource(
            commitHashes: [headHash],
            oldestParentHash: baseHash,
            isNonContiguous: false,
            primarySubject: "Feature changes",
            skippedMergeCount: 0,
            fileSteps: [:]
        )
        let commitPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .group(
                group: groupA,
                allGroups: [groupA, groupB],
                source: .commits(commitsSource),
                files: compFiles,
                isInitial: false
            )
        )
        XCTAssertEqual(commitPayload.fileCount, 1)
        XCTAssertTrue(commitPayload.files[0].body.contains("+ [L22] let item22 = 220"))
        XCTAssertFalse(commitPayload.files[0].body.contains("item2 = 200"))

        // Verify full SHAs in comparison-grouped and commits-grouped context lines.
        let compCtx = compPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(compCtx.contains(baseHash))
        XCTAssertTrue(compCtx.contains(headHash))
        let commitCtx = commitPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(commitCtx.contains(headHash))
        XCTAssertTrue(commitCtx.contains(baseHash))
    }

    func testCollectDiffIncludesFullCommitHashesAndRevisionMetadataAcrossAllScopes() async throws {
        let repo = try makeRepo()
        try writeFile("Alpha.swift", content: "let a = 1\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Commit 1"], in: repo)
        let c1 = try gitOutput(["rev-parse", "HEAD"], in: repo)

        try writeFile("Alpha.swift", content: "let a = 2\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Commit 2"], in: repo)
        let c2 = try gitOutput(["rev-parse", "HEAD"], in: repo)

        try writeFile("Beta.swift", content: "let b = 1\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Commit 3"], in: repo)
        let c3 = try gitOutput(["rev-parse", "HEAD"], in: repo)

        // 1. Working tree with nil repoContext resolves HEAD automatically
        try writeFile("Beta.swift", content: "let b = 2\n", in: repo)
        let wtStatus = try await Git.status(in: repo)
        let wtPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .workingTree(files: wtStatus.changes, excludedLines: [:], isInitial: false, isPartialSelection: false),
            repoContext: AIReviewRepoContext(branch: "main", headOID: nil)
        )
        let wtContext = wtPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(wtContext.contains("main"))
        XCTAssertTrue(wtContext.contains(c3))
        XCTAssertTrue(wtPayload.revisionSummary?.contains(String(c3.prefix(7))) == true)

        // 2. Two-commit comparison
        let compFiles = try await Git.compareFiles(base: c1, head: c3, in: repo)
        let twoCommitSource = AIHunkGroupingSource.ComparisonSource(
            title: "v1",
            baseHash: c1,
            targetRef: "refs/heads/base",
            forkPoint: true,
            headTitle: "main",
            headHash: c3,
            stashUntrackedHash: nil,
            isStash: false
        )
        let compPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .comparison(twoCommitSource, files: compFiles)
        )
        let compContext = compPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(compContext.contains(c1))
        XCTAssertTrue(compContext.contains(c3))
        XCTAssertTrue(compContext.contains("refs/heads/base"))
        XCTAssertTrue(compContext.contains("git show \(c3):"))

        // 3. Comparison vs working tree
        let vsWTFiles = try await Git.compareFiles(base: c1, head: nil, in: repo)
        let vsWTSource = AIHunkGroupingSource.ComparisonSource(
            title: "base",
            baseHash: c1,
            targetRef: "refs/heads/base",
            forkPoint: false,
            headTitle: nil,
            headHash: nil,
            stashUntrackedHash: nil,
            isStash: false
        )
        let vsWTPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .comparison(vsWTSource, files: vsWTFiles),
            repoContext: AIReviewRepoContext(branch: "main", headOID: c3)
        )
        let vsWTContext = vsWTPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(vsWTContext.contains(c1))
        XCTAssertTrue(vsWTContext.contains(c3))

        // 4. Stash comparison
        let stashSource = AIHunkGroupingSource.ComparisonSource(
            title: "WIP on main",
            baseHash: c2,
            targetRef: c2,
            forkPoint: false,
            headTitle: "stash@{0}",
            headHash: c3,
            stashUntrackedHash: c1,
            isStash: true
        )
        let stashPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .comparison(stashSource, files: compFiles)
        )
        let stashContext = stashPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(stashContext.contains(c2))
        XCTAssertTrue(stashContext.contains(c3))
        XCTAssertTrue(stashContext.contains(c1))

        // 5. Session with contiguous commit range & non-contiguous commits
        let contiguousGroup = AIHunkGroup(
            name: "Range Group",
            summary: "c2..c3",
            files: compFiles.map { AIHunkGroupFile(path: $0.path, hunkIndices: [0], coversWholeFile: true, hunkSpans: nil) }
        )
        let contiguousCommits = AIHunkGroupingSource.CommitsSource(
            commitHashes: [c3, c2],
            oldestParentHash: c1,
            isNonContiguous: false,
            primarySubject: nil,
            skippedMergeCount: 0,
            fileSteps: [:]
        )
        let rangeSessionPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .session(source: .commits(contiguousCommits), groups: [contiguousGroup], files: compFiles, isInitial: false)
        )
        let rangeCtx = rangeSessionPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(rangeCtx.contains(c3))
        XCTAssertTrue(rangeCtx.contains(c2))
        XCTAssertTrue(rangeCtx.contains(c1))
        XCTAssertEqual(rangeSessionPayload.revisionSummary, "\(c2.prefix(7))..\(c3.prefix(7))")

        // Non-contiguous commits with per-file commit SHA annotation
        let stepAlpha = FileCommitStep(hash: c2, parent: c1, path: "Alpha.swift", oldPath: nil, kind: .modified)
        let stepBeta = FileCommitStep(hash: c3, parent: c2, path: "Beta.swift", oldPath: nil, kind: .added)
        let nonContigCommits = AIHunkGroupingSource.CommitsSource(
            commitHashes: [c3, c2],
            oldestParentHash: nil,
            isNonContiguous: true,
            primarySubject: nil,
            skippedMergeCount: 0,
            fileSteps: ["Alpha.swift": [stepAlpha], "Beta.swift": [stepBeta]]
        )
        let nonContigPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .session(source: .commits(nonContigCommits), groups: [contiguousGroup], files: compFiles, isInitial: false)
        )
        let nonContigCtx = nonContigPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(nonContigCtx.contains(c3))
        XCTAssertTrue(nonContigCtx.contains(c2))
        let alphaHeader = nonContigPayload.files.first { $0.path == "Alpha.swift" }?.header ?? ""
        XCTAssertTrue(alphaHeader.contains("[commits: \(c2)]"))
        let betaHeader = nonContigPayload.files.first { $0.path == "Beta.swift" }?.header ?? ""
        XCTAssertTrue(betaHeader.contains("[commits: \(c3)]"))
    }

    // MARK: - Prompt, Markdown Cleaning & File Output

    func testBuildPromptIncludesMagicLinkFormatDiagramCriteriaAndReviewSections() {
        let repoRoot = URL(fileURLWithPath: "/tmp/My Repo/diffcode")
        let payload = AIReviewPayload(
            title: "Auth Refactor",
            scopeContextLines: ["审查范围：AI 逻辑分组「Auth Refactor」"],
            files: [
                AIReviewDiffFile(
                    path: "Sources/Auth Client.swift",
                    oldPath: nil,
                    kind: .modified,
                    summaryLine: "M Sources/Auth Client.swift (+10 -2)",
                    header: "### Sources/Auth Client.swift [modified]",
                    body: "@@ -10,2 +10,3 @@\n+ [L11] let token = fetch()",
                    hunkCount: 1,
                    firstTargetLine: 11
                ),
            ],
            totalHunks: 1
        )

        let zhPrompt = AICodeReviewer.buildPrompt(payload: payload, repoRoot: repoRoot, isChinese: true)
        XCTAssertTrue(zhPrompt.contains("只读"))
        XCTAssertTrue(zhPrompt.contains("git show"))
        XCTAssertFalse(zhPrompt.contains("不要调用任何工具"))
        XCTAssertTrue(zhPrompt.contains("file://"))
        XCTAssertTrue(zhPrompt.contains("file:///tmp/My%20Repo/diffcode/Sources/Auth%20Client.swift#L11"))
        XCTAssertTrue(zhPrompt.contains("3 个以上功能节点"))
        XCTAssertTrue(zhPrompt.contains("跨服务器"))
        XCTAssertTrue(zhPrompt.contains("mermaid"))
        XCTAssertTrue(zhPrompt.contains("sequenceDiagram"))
        XCTAssertTrue(zhPrompt.contains("潜在问题与风险"))
        XCTAssertTrue(zhPrompt.contains("人工审查重点关注"))

        let enPrompt = AICodeReviewer.buildPrompt(payload: payload, repoRoot: repoRoot, isChinese: false)
        XCTAssertTrue(enPrompt.contains("Read-Only Inspection Only"))
        XCTAssertTrue(enPrompt.contains("git show"))
        XCTAssertFalse(enPrompt.contains("Do NOT invoke any tools"))
        XCTAssertTrue(enPrompt.contains("file:///tmp/My%20Repo/diffcode/Sources/Auth%20Client.swift#L11"))
        XCTAssertTrue(enPrompt.contains("more than 3 functional nodes"))
        XCTAssertTrue(enPrompt.contains("across servers"))
        XCTAssertTrue(enPrompt.contains("Potential Issues & Risks"))
        XCTAssertTrue(enPrompt.contains("Reviewer Focus Checklist"))

        let headered = AICodeReviewer.withMetadataHeader(
            "# Code Review: Auth Refactor\n\nBody",
            repoName: "diffcode",
            scopeTitle: "Auth Refactor",
            revisionSummary: "abc1234..def5678",
            provider: .claude,
            model: "sonnet",
            fileCount: 1,
            hunkCount: 1,
            isChinese: false
        )
        XCTAssertTrue(headered.contains("**Commits**: `abc1234..def5678`"))
    }

    func testCleanMarkdownResponsePreservesInnerMermaidFences() {
        let wrapped = """
        ```markdown
        # 代码审查报告：Auth

        ## 3. 流程与交互图
        ```mermaid
        sequenceDiagram
            Client->>Server: Request
        ```

        ## 4. 潜在问题与风险
        - 无明显问题
        ```
        """
        let cleaned = AICodeReviewer.cleanMarkdownResponse(wrapped)
        XCTAssertFalse(cleaned.hasPrefix("```markdown"))
        XCTAssertTrue(cleaned.hasPrefix("# 代码审查报告：Auth"))
        XCTAssertTrue(cleaned.contains("```mermaid"))
        XCTAssertTrue(cleaned.contains("sequenceDiagram"))
        XCTAssertTrue(cleaned.hasSuffix("- 无明显问题"))

        let raw = "# Code Review\n\n```swift\nlet x = 1\n```"
        XCTAssertEqual(AICodeReviewer.cleanMarkdownResponse(raw), raw)
    }

    func testWriteReportCreatesSanitizedMarkdownAndPrunesOldReports() throws {
        let repo = try makeTempDir("repo-root")
        let reportsDir = try makeTempDir("reports-out")

        var createdURLs: [URL] = []
        for idx in 1...4 {
            let url = try AICodeReviewer.writeReport(
                "# Report \(idx)",
                repoRoot: repo,
                scopeSlug: "group:Auth/Fix*Test?",
                baseDirectory: reportsDir,
                maxRetainedFiles: 2,
                now: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + idx * 10))
            )
            createdURLs.append(url)
        }

        let remaining = try FileManager.default.contentsOfDirectory(at: reportsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
        XCTAssertEqual(remaining.count, 2)
        for url in remaining {
            XCTAssertTrue(url.lastPathComponent.contains("group-Auth-Fix-Test"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdURLs[3].path))
    }

    // MARK: - End-to-End Generation & Store Action

    @MainActor
    func testEndToEndGenerateAndStoreReviewActionOpensGeneratedMarkdown() async throws {
        let repo = try makeRepo()
        try writeFile("Service.swift", content: "func greet() -> String { \"hi\" }\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "Initial"], in: repo)
        try writeFile("Service.swift", content: "func greet() -> String { \"hello\" }\n", in: repo)

        let binDir = try makeTempDir("acp-review-bin")
        let agyURL = binDir.appendingPathComponent("agy")
        let mockACP = """
        #!/usr/bin/env python3
        import json, sys

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        selected_model = None
        for raw in sys.stdin:
            msg = json.loads(raw)
            m = msg.get("method")
            i = msg.get("id")
            if m == "initialize":
                emit({"jsonrpc":"2.0","id":i,"result":{"protocolVersion":1}})
            elif m == "session/new":
                emit({"jsonrpc":"2.0","id":i,"result":{"sessionId":"s-review"}})
            elif m == "session/set_model":
                selected_model = msg["params"]["modelId"]
                emit({"jsonrpc":"2.0","id":i,"result":{}})
            elif m == "session/prompt":
                # Exercise read-only tool inspection during review generation
                emit({"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"tc-r1"}}})
                emit({"jsonrpc":"2.0","id":"fs-r1","method":"fs/read_text_file","params":{"sessionId":"s-review","path":"Service.swift","line":1,"limit":5}})
                fs_resp = json.loads(sys.stdin.readline())
                assert "hello" in fs_resp["result"]["content"]
                emit({"jsonrpc":"2.0","id":"perm-r1","method":"session/request_permission","params":{"toolCall":{"kind":"execute","rawInput":{"command":"git show HEAD:Service.swift"}},"options":[{"optionId":"allow_once","kind":"allow_once"}]}})
                perm_resp = json.loads(sys.stdin.readline())
                assert perm_resp["result"]["outcome"]["optionId"] == "allow_once"
                reply = f"# 代码审查报告：测试\\n\\n使用模型 {selected_model}，[Service.swift:1](diffcode://open?path=/{'tmp'}/Service.swift&line=1)"
                emit({"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":reply}}}})
                emit({"jsonrpc":"2.0","id":i,"result":{"stopReason":"end_turn"}})
            elif m == "session/close":
                emit({"jsonrpc":"2.0","id":i,"result":{}})
                break
        """
        try Data(mockACP.utf8).write(to: agyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agyURL.path)

        let service = LocalAgentService(
            searchPaths: [binDir.path],
            environment: ProcessInfo.processInfo.environment
        )
        let store = AppStore.shared
        let prevOpener = store.openReviewFile
        let prevProvider = store.settings.aiProvider(for: .review)
        let prevModel = store.settings.aiModel(for: .agy, task: .review)
        let prevToast = store.toast
        let prevToastAction = store.toastAction
        defer {
            store.openReviewFile = prevOpener
            store.settings.setAIProvider(prevProvider, for: .review)
            store.settings.setAIModel(prevModel, for: .agy, task: .review)
            store.toast = prevToast
            store.toastAction = prevToastAction
        }

        store.settings.setAIProvider(.agy, for: .review)
        store.settings.setAIModel("gemini-4-argon", for: .agy, task: .review)

        var openedURLs: [URL] = []
        store.openReviewFile = { url in
            openedURLs.append(url)
            return true
        }

        let project = Project(url: repo)
        let status = try await Git.status(in: repo)
        project.status = status

        store.runAIReview(
            in: project,
            target: .workingTree,
            scope: .workingTree(
                files: status.changes,
                excludedLines: [:],
                isInitial: false,
                isPartialSelection: false
            ),
            service: service
        )

        await project.aiReviewTask?.value
        XCTAssertNil(project.activeReviewTarget)
        // Completing a review no longer auto-opens the report in the default Markdown app; it shows a completion toast with an action button.
        XCTAssertTrue(openedURLs.isEmpty)
        let completionToast = try XCTUnwrap(store.toast)
        XCTAssertFalse(completionToast.isEmpty)
        let completionAction = try XCTUnwrap(store.toastAction)

        let thread = try XCTUnwrap(
            store.agentWorkspace.threads
                .filter {
                    $0.origin == .review
                        && AppStore.readOnlyThread($0, belongsToProjectID: project.id, projectPath: project.url.path)
                        && $0.reviewMetadata?.targetKind == Project.AIReviewTarget.workingTree.targetKind
                }
                .max(by: { $0.updatedAt < $1.updatedAt })
        )
        XCTAssertEqual(thread.origin, .review)
        XCTAssertEqual(thread.runtimeMode, .readOnly)
        XCTAssertEqual(thread.latestTurnStatus, .completed)
        let reportPath = try XCTUnwrap(thread.reviewMetadata?.reportFilePath)
        let reportURL = URL(fileURLWithPath: reportPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL.path))
        let content = try String(contentsOf: reportURL, encoding: .utf8)
        XCTAssertTrue(content.contains("gemini-4-argon"))
        XCTAssertTrue(content.contains("diffcode://open?path="))
        XCTAssertFalse(thread.turns.isEmpty)
        XCTAssertFalse(thread.turns.first?.fullPrompt?.isEmpty ?? true)

        completionAction.handler()
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertEqual(openedURLs.first?.standardizedFileURL.path, reportURL.standardizedFileURL.path)

        // When default Markdown app fails to open on manual click, offer Reveal in Finder fallback toast.
        store.openReviewFile = { _ in false }
        store.openReviewReportFile(reportURL)
        XCTAssertNotNil(store.toast)
        XCTAssertNotNil(store.toastAction)

        let ref = SessionReference(thread: thread)
        XCTAssertEqual(ref.kind, .reviewReport)
        XCTAssertEqual(ref.reportFilePath, reportURL.standardizedFileURL.path)

        store.openAgentThreadInPanel(thread.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, thread.id)
    }

    @MainActor
    func testReviewThreadCreationFailureAndWorkingTreeCommitCleanup() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dif-conv-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repo = tempDir.appendingPathComponent("repo")
        let binDir = tempDir.appendingPathComponent("bin")
        let stateDir = tempDir.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        func runGit(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repo
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try runGit(["init"])
        try runGit(["config", "user.email", "test@example.com"])
        try runGit(["config", "user.name", "Test User"])
        let sourceDir = repo.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let targetFile = sourceDir.appendingPathComponent("App.swift")
        try Data("let v = 1\n".utf8).write(to: targetFile)
        try runGit(["add", "."])
        try runGit(["commit", "-m", "init"])
        try Data("let v = 2\n// changed\n".utf8).write(to: targetFile)

        let agyURL = binDir.appendingPathComponent("agy")
        let modeFile = stateDir.appendingPathComponent("mode.txt")
        try Data("native".utf8).write(to: modeFile)

        let mockACP = """
        #!/usr/bin/env python3
        import json, sys, pathlib

        mode_file = pathlib.Path("\(modeFile.path)")
        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            mid = msg.get("id")
            method = msg.get("method")
            params = msg.get("params") or {}
            mode = mode_file.read_text().strip() if mode_file.exists() else "native"

            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": f"sess-{mode}"}})
            elif method in ("session/set_model", "session/set_config_option"):
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            elif method == "session/prompt":
                sid = params.get("sessionId", "")
                if mode == "fail-init":
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                    continue
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "# Review\\n[Sources/App.swift:1](diffcode://open?path=Sources/App.swift&line=1)"}}}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        try Data(mockACP.utf8).write(to: agyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agyURL.path)

        let service = LocalAgentService(
            searchPaths: [binDir.path],
            environment: ProcessInfo.processInfo.environment
        )
        let store = AppStore.shared
        let prevOpener = store.openReviewFile
        let prevProvider = store.settings.aiProvider(for: .review)
        let prevModel = store.settings.aiModel(for: .agy, task: .review)
        defer {
            store.openReviewFile = prevOpener
            store.settings.setAIProvider(prevProvider, for: .review)
            store.settings.setAIModel(prevModel, for: .agy, task: .review)
            store.dismissPopup()
        }
        store.openReviewFile = { _ in true }
        store.settings.setAIProvider(.agy, for: .review)
        store.settings.setAIModel("gemini-4-argon", for: .agy, task: .review)

        let project = Project(url: repo)
        let status = try await Git.status(in: repo)
        project.status = status

        store.runAIReview(
            in: project,
            target: .workingTree,
            scope: .workingTree(
                files: status.changes,
                excludedLines: [:],
                isInitial: false,
                isPartialSelection: false
            ),
            service: service
        )
        await project.aiReviewTask?.value

        let reviewThread = try XCTUnwrap(store.reviewThread(for: .workingTree, in: project))
        XCTAssertEqual(reviewThread.providerSessionID, "sess-native")
        XCTAssertEqual(reviewThread.turns.count, 1)
        XCTAssertEqual(reviewThread.latestTurnStatus, .completed)

        // Initial failure records error and keeps review thread openable in Agent panel
        try Data("fail-init".utf8).write(to: modeFile)
        store.runAIReview(
            in: project,
            target: .workingTree,
            scope: .workingTree(
                files: status.changes,
                excludedLines: [:],
                isInitial: false,
                isPartialSelection: false
            ),
            service: service
        )
        await project.aiReviewTask?.value
        XCTAssertNotNil(project.aiReviewError)
        XCTAssertEqual(store.reviewThread(for: .workingTree, in: project)?.latestTurnStatus?.isFailed, true)
    }

    func testGroupScopeFiltersCommitsToGroupFilesAndAttachesSubjects() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("dif-grp-commits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }

        func git(_ args: [String]) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repo
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        _ = try git(["init"])
        _ = try git(["config", "user.email", "test@example.com"])
        _ = try git(["config", "user.name", "Test User"])
        try Data("let a = 1\n".utf8).write(to: repo.appendingPathComponent("Target.swift"))
        try Data("let b = 1\n".utf8).write(to: repo.appendingPathComponent("Other.swift"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-m", "initial commit"])
        let c1 = try git(["rev-parse", "HEAD"])

        try Data("let b = 2\n".utf8).write(to: repo.appendingPathComponent("Other.swift"))
        _ = try git(["commit", "-am", "unrelated update 1"])
        let c2 = try git(["rev-parse", "HEAD"])

        try Data("let a = 2\n".utf8).write(to: repo.appendingPathComponent("Target.swift"))
        _ = try git(["commit", "-am", "fix target bug"])
        let c3 = try git(["rev-parse", "HEAD"])

        try Data("let b = 3\n".utf8).write(to: repo.appendingPathComponent("Other.swift"))
        _ = try git(["commit", "-am", "unrelated update 2"])
        let c4 = try git(["rev-parse", "HEAD"])

        let targetGroup = AIHunkGroup(
            name: "Target Bugfix",
            summary: "Fixes Target.swift only",
            files: [AIHunkGroupFile(path: "Target.swift", hunkIndices: [0], coversWholeFile: true, hunkSpans: nil)]
        )
        let diffFiles = try await Git.compareFiles(base: c1, head: c4, in: repo)

        // 1. Contiguous range [c4, c3, c2] scoped to Target Bugfix -> only c3 should be listed + subject attached
        let contigCommits = AIHunkGroupingSource.CommitsSource(
            commitHashes: [c4, c3, c2],
            oldestParentHash: c1,
            isNonContiguous: false,
            primarySubject: nil,
            skippedMergeCount: 0,
            fileSteps: [:]
        )
        let contigPayload = try await AICodeReviewer.collectDiff(
            repoRoot: repo,
            scope: .group(group: targetGroup, allGroups: [targetGroup], source: .commits(contigCommits), files: diffFiles, isInitial: false)
        )
        let contigContext = contigPayload.scopeContextLines.joined(separator: "\n")
        XCTAssertTrue(contigContext.contains(c3))
        XCTAssertTrue(contigContext.contains("fix target bug"))
        XCTAssertFalse(contigContext.contains(c2))
        XCTAssertEqual(contigPayload.revisionSummary, String(c3.prefix(7)))

        // 2. Non-contiguous multi-commit selection with 10 SHAs, only c3 touching Target.swift
        let extraSHAs = (1...8).map { String(format: "%040x", $0) }
        let nonContigCommits = AIHunkGroupingSource.CommitsSource(
            commitHashes: [c4, c3, c2] + extraSHAs,
            oldestParentHash: nil,
            isNonContiguous: true,
            primarySubject: nil,
            skippedMergeCount: 2,
            fileSteps: [
                "Target.swift": [FileCommitStep(hash: c3, parent: c2, path: "Target.swift", oldPath: nil, kind: .modified)],
                "Other.swift": [FileCommitStep(hash: c4, parent: c3, path: "Other.swift", oldPath: nil, kind: .modified)]
            ]
        )
        let nonContigScope = AIReviewScope.group(
            group: targetGroup,
            allGroups: [targetGroup],
            source: .commits(nonContigCommits),
            files: diffFiles,
            isInitial: false
        )
        let nonContigLines = nonContigScope.promptContextLines().joined(separator: "\n")
        XCTAssertTrue(nonContigLines.contains(c3))
        XCTAssertFalse(nonContigLines.contains(c4))
        XCTAssertFalse(nonContigLines.contains(extraSHAs[0]))
        XCTAssertTrue(nonContigLines.contains("1"))
        XCTAssertTrue(nonContigLines.contains("11"))
        XCTAssertEqual(nonContigScope.revisionSummary(), String(c3.prefix(7)))
    }

    func testAICodeReviewerAndAIHunkGrouperPassReadOnlyGitEnvAndJSONSchemaViaProviderRegistry() async throws {
        let repo = try makeRepo(prefix: "dif-provider-registry-bridge")
        try writeFile("App.swift", content: "let x = 1\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)
        try writeFile("App.swift", content: "let x = 2\n", in: repo)

        let spy = SpyStructuredDriver(kind: .claude)
        let storeFile = repo.appendingPathComponent(".tmp-providers.json")
        let registry = ProviderRegistry(
            fileURL: storeFile,
            drivers: [.claude: spy],
            credentialStore: NoopProviderCredentialStore()
        )
        try await registry.saveConfigs([
            ProviderInstanceConfig(id: "claude-test", kind: .claude, label: "Claude", isEnabled: true)
        ])

        let selection = ModelSelection(provider: .claude, instanceID: "claude-test", modelID: "claude-sonnet-4-6")

        // 1. AICodeReviewer in .readOnly mode must inject read-only Git env vars.
        let status = try await Git.status(in: repo)
        spy.nextResponse = "# Review\n\nLooks good."
        let review = try await AICodeReviewer.generate(
            repoRoot: repo,
            scope: .workingTree(files: status.changes, excludedLines: [:], isInitial: false, isPartialSelection: false),
            modelSelection: selection,
            toolAccess: .readOnly,
            reportsDirectory: try makeTempDir("reports"),
            providerRegistry: registry
        )
        XCTAssertTrue(review.markdown.contains("Looks good."))
        let reviewCaptured = spy.lastCapture()
        XCTAssertEqual(reviewCaptured?.config.environmentOverrides["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(reviewCaptured?.config.environmentOverrides["GIT_PAGER"], "cat")
        XCTAssertEqual(reviewCaptured?.config.environmentOverrides["GIT_TERMINAL_PROMPT"], "0")

        // 2. AIHunkGrouper must pass responseJSONSchema through ProviderRegistry to StructuredOutputSupportingDriver.
        spy.nextResponse = #"{"groups":[{"name":"Update value","summary":"Change x","hunk_ids":["App.swift#0"]}]}"#
        let grouped = try await AIHunkGrouper.generateGroups(
            repoRoot: repo,
            source: .workingTree,
            files: status.changes,
            modelSelection: selection,
            providerRegistry: registry
        )
        XCTAssertEqual(grouped.groups.count, 1)
        let groupCaptured = spy.lastCapture()
        XCTAssertEqual(groupCaptured?.jsonSchema, AIHunkGrouper.responseJSONSchema)
        XCTAssertEqual(groupCaptured?.config.environmentOverrides["GIT_OPTIONAL_LOCKS"], "0")

        // 3. AICommitGenerator maps ProviderDriverError cleanly.
        XCTAssertEqual(AICommitGenerator.mapProviderError(.unavailableInAppStore), .unavailableInAppStore)
        XCTAssertEqual(AICommitGenerator.mapProviderError(.notInstalled(.agy, detail: "missing")), .cliNotFound)
        XCTAssertEqual(AICommitGenerator.mapProviderError(.timedOut(.claude, operation: "turn")), .timedOut)
        if case .executionFailed(let code, let detail) = AICommitGenerator.mapProviderError(.authenticationRequired(.openAIAPI, detail: "bad key")) {
            XCTAssertEqual(code, 1)
            XCTAssertTrue(detail.contains("bad key"))
        } else {
            XCTFail("Expected .executionFailed for authenticationRequired")
        }
    }

    func testCustomPromptPresetsPlaceholderSubstitutionAndAutoLinkFallback() {
        let repoRoot = URL(fileURLWithPath: "/tmp/demo-repo")
        let file = AIReviewDiffFile(
            path: "Sources/Auth.swift",
            oldPath: nil,
            kind: .modified,
            summaryLine: "- [M] `Sources/Auth.swift` (+3 / -1, 1 hunk)",
            header: "### File: Sources/Auth.swift [modified]",
            body: "@@ -1,1 +1,3 @@\n+[L12] let token = issue()",
            hunkCount: 1,
            firstTargetLine: 12
        )
        let payload = AIReviewPayload(
            title: "工作区未提交变更",
            scopeContextLines: ["审查范围：工作区全部未提交变更"],
            files: [file],
            totalHunks: 1,
            revisionSummary: "main @ abc1234"
        )

        // 1. Custom template with explicit placeholders substitutes them directly without duplicate fallback block.
        let withPlaceholders = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: true,
            promptTemplate: "安全审查：{{report_title}}\n根目录：{{repo_root}}\n示例：{{example_link}}"
        )
        XCTAssertTrue(withPlaceholders.contains("安全审查：工作区未提交变更"))
        XCTAssertTrue(withPlaceholders.contains("根目录：/tmp/demo-repo"))
        XCTAssertTrue(withPlaceholders.contains("Sources/Auth.swift:12"))
        XCTAssertFalse(withPlaceholders.contains("## 仓库路径与文件定位链接参考"))

        // 2. Concise custom prompt without placeholders automatically appends repository link reference.
        let concisePrompt = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: true,
            promptTemplate: "只检查并发安全、竞态和内存泄漏。"
        )
        XCTAssertTrue(concisePrompt.contains("只检查并发安全、竞态和内存泄漏。"))
        XCTAssertTrue(concisePrompt.contains("## 仓库路径与文件定位链接参考"))
        XCTAssertTrue(concisePrompt.contains("/tmp/demo-repo"))
        XCTAssertTrue(concisePrompt.contains("Sources/Auth.swift:12"))

        // 3. Metadata header includes prompt name when provided.
        let report = AICodeReviewer.withMetadataHeader(
            "# 代码审查报告：测试\n\n正文",
            repoName: "demo-repo",
            scopeTitle: "工作区未提交变更",
            revisionSummary: "main @ abc1234",
            promptName: "安全专项审查",
            provider: .claude,
            model: "claude-sonnet-4-6",
            fileCount: 1,
            hunkCount: 1,
            isChinese: true
        )
        XCTAssertTrue(report.contains("**提示词**：`安全专项审查`"))
    }

    @MainActor
    func testReviewPromptPresetsPersistenceCRUDAndDefaultFallback() throws {
        let suiteName = "DifTests.ReviewPrompts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.effectiveReviewPromptPresets.count, 1)
        let builtInID = settings.effectiveReviewPromptPresets[0].id
        XCTAssertEqual(settings.defaultReviewPromptPresetID, builtInID)

        // Add second preset and customize both.
        let security = settings.addReviewPromptPreset(name: "安全审查", prompt: "重点审查鉴权与注入漏洞")
        XCTAssertEqual(settings.effectiveReviewPromptPresets.count, 2)
        settings.setDefaultReviewPromptPreset(id: security.id)
        XCTAssertEqual(settings.defaultReviewPromptPreset.id, security.id)
        XCTAssertEqual(settings.reviewPromptPreset(id: security.id).prompt, "重点审查鉴权与注入漏洞")

        // Reload from persisted defaults.
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.effectiveReviewPromptPresets.count, 2)
        XCTAssertEqual(reloaded.defaultReviewPromptPresetID, security.id)
        XCTAssertEqual(reloaded.defaultReviewPromptPreset.name, "安全审查")

        // Deleting default falls back to remaining preset; deleting the last preset is prevented.
        reloaded.deleteReviewPromptPreset(id: security.id)
        XCTAssertEqual(reloaded.effectiveReviewPromptPresets.count, 1)
        XCTAssertEqual(reloaded.defaultReviewPromptPresetID, builtInID)
        reloaded.deleteReviewPromptPreset(id: builtInID)
        XCTAssertEqual(reloaded.effectiveReviewPromptPresets.count, 1)
    }

    func testCommitsScopeCollectsHistoryCommitDiff() async throws {
        let repo = try makeRepo(prefix: "dif-history-commit-review")
        try writeFile("Core.swift", content: "let v = 1\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "initial"], in: repo)
        let firstSHA = try runGit(["rev-parse", "HEAD"], in: repo)

        try writeFile("Core.swift", content: "let v = 2\nlet w = 3\n", in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "feat: update v and add w"], in: repo)
        let secondSHA = try runGit(["rev-parse", "HEAD"], in: repo)

        let commitsSource = AIHunkGroupingSource.CommitsSource(
            commitHashes: [secondSHA],
            oldestParentHash: firstSHA,
            isNonContiguous: false,
            primarySubject: "feat: update v and add w",
            skippedMergeCount: 0,
            fileSteps: [:]
        )
        let scope = AIReviewScope.commits(
            commitsSource,
            files: [FileChange(path: "Core.swift", oldPath: nil, kind: .modified, additions: 2, deletions: 1)]
        )
        let payload = try await AICodeReviewer.collectDiff(repoRoot: repo, scope: scope, isChinese: true)
        XCTAssertEqual(payload.fileCount, 1)
        XCTAssertEqual(payload.revisionSummary, String(secondSHA.prefix(7)))
        XCTAssertTrue(payload.files[0].body.contains("let w = 3"))
    }

    @MainActor
    func testSettingsAIReviewRuntimeModeDefaultsAndPersistence() throws {
        let suiteName = "DifTests.ReviewRuntimeMode.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.aiReviewRuntimeMode, .readOnly)

        settings.aiReviewRuntimeMode = .approvalRequired
        settings.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.aiReviewRuntimeMode, .approvalRequired)

        reloaded.aiReviewRuntimeMode = .fullAccess
        reloaded.save()

        let reloadedFull = Settings(defaults: defaults)
        XCTAssertEqual(reloadedFull.aiReviewRuntimeMode, .fullAccess)
    }

    func testProviderRegistryOneShotForwardsSubagentDeltasRuntimeRequestsAndRecoverySemantics() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("dif-review-stream-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Subagent & SwarmBoard forwarding + interactive permission resolution on Turn #1
        let interactiveSession = SpyReviewStreamSession(provider: .codex, handlesRecoveryInternally: false)
        interactiveSession.behavior = .subagentAndPermission
        let interactiveDriver = SpyReviewStreamDriver(kind: .codex, session: interactiveSession)
        let registry = ProviderRegistry(drivers: [.codex: interactiveDriver])

        let store = ThreadStore(directoryURL: tempDir.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempDir.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { _ in nil }
        )

        let turn = try await engine.beginExternalManagedTurn(
            title: "Review: Interactive",
            origin: .review,
            projectID: UUID(),
            repoRootPath: tempDir.path,
            worktreePath: tempDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .approvalRequired,
            userMessage: "Review changes"
        )

        let resolverTask = Task {
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                if let current = await engine.thread(id: turn.record.id),
                   let items = current.turns.last?.items,
                   let pendingID = items.compactMap({ item -> String? in
                       if case let .runtimeRequest(requestID, _, _, _, resolution) = item.kind, resolution == nil {
                           return requestID
                       }
                       return nil
                   }).first {
                    _ = try? await engine.execute(.resolveRuntimeRequest(
                        threadID: turn.record.id,
                        requestID: pendingID,
                        resolution: RuntimeRequestResolution(decision: .allowOnce)
                    ))
                    return
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }

        let result = try await registry.generateTextWithStream(
            prompt: "Review this",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            cwd: tempDir,
            runtimeMode: .approvalRequired,
            timeoutSeconds: 10,
            onDelta: { delta in
                Task {
                    await engine.applyExternalStreamDelta(delta, threadID: turn.record.id, turnID: turn.turnID)
                }
            },
            onRuntimeRequest: { delta, session in
                switch delta {
                case .permissionRequested(let id, _, _, _, _, _):
                    let resolution = await engine.awaitRuntimeRequestResolution(threadID: turn.record.id, requestID: id)
                    try? await session.respondToPermission(requestID: id, decision: resolution.decision)
                case .userInputRequested(let id, _, _):
                    let resolution = await engine.awaitRuntimeRequestResolution(threadID: turn.record.id, requestID: id)
                    try? await session.respondToUserInput(requestID: id, answers: resolution.answers)
                default:
                    break
                }
            }
        )
        await resolverTask.value
        XCTAssertEqual(result.text, "# Review Complete")
        XCTAssertEqual(interactiveSession.permissionDecisions, [.allowOnce])

        // Wait briefly for async delta tasks to settle before finishing external turn
        try? await Task.sleep(nanoseconds: 100_000_000)
        await engine.finishExternalManagedTurn(
            threadID: turn.record.id,
            turnID: turn.turnID,
            status: .completed,
            finalMarkdown: result.text
        )
        let savedThread = await engine.thread(id: turn.record.id)
        XCTAssertEqual(savedThread?.subagentEntries.count, 1)
        XCTAssertEqual(savedThread?.subagentEntries.first?.status, AgentSubagentStatus.completed)
        XCTAssertEqual(savedThread?.swarmBoardState?.title, "Review Swarm")

        // 2. Outer recovery emits onDelta(.statusNote) and ignores pre-denial filler text
        let preDenialSession = SpyReviewStreamSession(provider: .codex, handlesRecoveryInternally: false)
        preDenialSession.behavior = .preDenialTextThenRecover
        let recoveryRegistry = ProviderRegistry(drivers: [.codex: SpyReviewStreamDriver(kind: .codex, session: preDenialSession)])

        final class DeltaRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ProviderStreamDelta] = []
            func append(_ d: ProviderStreamDelta) { lock.withLock { items.append(d) } }
            func snapshot() -> [ProviderStreamDelta] { lock.withLock { items } }
        }
        let recorder = DeltaRecorder()
        let recovered = try await recoveryRegistry.generateTextWithStream(
            prompt: "Review this",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            cwd: tempDir,
            runtimeMode: .readOnly,
            timeoutSeconds: 10,
            onDelta: { recorder.append($0) }
        )
        XCTAssertEqual(recovered.text, "# Recovered Final Review")
        XCTAssertEqual(preDenialSession.promptCount, 2)
        XCTAssertTrue(recorder.snapshot().contains {
            if case .statusNote(let note) = $0 { return note.contains("Tool call blocked") }
            return false
        })

        // 3. Drivers handling recovery internally do not trigger duplicate outer recovery
        let internalSession = SpyReviewStreamSession(provider: .agy, handlesRecoveryInternally: true)
        internalSession.behavior = .preDenialTextAndDeniedOnly
        let internalRegistry = ProviderRegistry(drivers: [.agy: SpyReviewStreamDriver(kind: .agy, session: internalSession)])
        do {
            _ = try await internalRegistry.generateTextWithStream(
                prompt: "Review this",
                modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
                cwd: tempDir,
                runtimeMode: .readOnly,
                timeoutSeconds: 10
            )
            XCTFail("Expected read-only denial error when no post-denial text exists")
        } catch {
            XCTAssertEqual(internalSession.promptCount, 1)
        }
    }

    func testGenerateTextWithStreamRenewsIdleTimeoutAndEnforcesTotalTimeout() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-review-idle-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Active streaming deltas (e.g. subagent updates) renew idle timeout beyond a single timeoutSeconds window
        let renewedSession = SpyReviewStreamSession(provider: .agy, handlesRecoveryInternally: true)
        renewedSession.behavior = .slowStreamingUpdates(count: 5, intervalSeconds: 0.06)
        let renewedRegistry = ProviderRegistry(drivers: [.agy: SpyReviewStreamDriver(kind: .agy, session: renewedSession)])

        let renewedResult = try await renewedRegistry.generateTextWithStream(
            prompt: "Review slow subagents",
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
            cwd: tempDir,
            runtimeMode: .readOnly,
            timeoutSeconds: 0.15,
            maxTotalTimeoutSeconds: 1.5
        )
        XCTAssertEqual(renewedResult.text, "# Slow Stream Complete")

        // 2. Continuous stream exceeding maxTotalTimeoutSeconds still triggers timedOut
        let runawaySession = SpyReviewStreamSession(provider: .agy, handlesRecoveryInternally: true)
        runawaySession.behavior = .slowStreamingUpdates(count: 15, intervalSeconds: 0.04)
        let runawayRegistry = ProviderRegistry(drivers: [.agy: SpyReviewStreamDriver(kind: .agy, session: runawaySession)])

        do {
            _ = try await runawayRegistry.generateTextWithStream(
                prompt: "Runaway stream",
                modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
                cwd: tempDir,
                runtimeMode: .readOnly,
                timeoutSeconds: 0.15,
                maxTotalTimeoutSeconds: 0.25
            )
            XCTFail("Expected total timeout to terminate runaway stream")
        } catch let error as ProviderDriverError {
            XCTAssertEqual(error, .timedOut(.agy, operation: "one-shot generation"))
        }

        // 3. Silent hang without deltas fails promptly on idle timeout
        let silentSession = SpyReviewStreamSession(provider: .agy, handlesRecoveryInternally: true)
        silentSession.behavior = .silentHang
        let silentRegistry = ProviderRegistry(drivers: [.agy: SpyReviewStreamDriver(kind: .agy, session: silentSession)])

        do {
            _ = try await silentRegistry.generateTextWithStream(
                prompt: "Silent hang",
                modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
                cwd: tempDir,
                runtimeMode: .readOnly,
                timeoutSeconds: 0.10,
                maxTotalTimeoutSeconds: 1.0
            )
            XCTFail("Expected idle timeout on silent hang")
        } catch let error as ProviderDriverError {
            XCTAssertEqual(error, .timedOut(.agy, operation: "one-shot generation"))
        }
    }

    // MARK: - Source Session Metadata, Auto-Fix Review Presets & Auto-Review Coupling

    func testReviewPromptPresetAutoFixCodableAndBuiltInDefaultReadOnly() throws {
        // Legacy JSON without `autoFixInSourceSession` decodes as false.
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Review",
          "prompt": "Check everything",
          "isBuiltInDefault": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AIReviewPromptPreset.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.autoFixInSourceSession)

        // Built-in default preset always stays read-only even if initialized with autoFix=true.
        let builtIn = AIReviewPromptPreset(
            id: AICodeReviewer.defaultPromptPresetID,
            name: "Default",
            prompt: "Template",
            isBuiltInDefault: true,
            autoFixInSourceSession: true
        )
        XCTAssertFalse(builtIn.autoFixInSourceSession)

        // Custom preset preserves autoFixInSourceSession = true across Codable round-trip.
        let custom = AIReviewPromptPreset(
            name: "Auto-Fix Review",
            prompt: "Find issues",
            isBuiltInDefault: false,
            autoFixInSourceSession: true
        )
        let data = try JSONEncoder().encode(custom)
        let roundTripped = try JSONDecoder().decode(AIReviewPromptPreset.self, from: data)
        XCTAssertTrue(roundTripped.autoFixInSourceSession)
    }

    func testBuildPromptWithSourceSessionMetadataAndAutoFixWorkflow() {
        let repoRoot = URL(fileURLWithPath: "/tmp/demo-repo")
        let sourceID = UUID()
        let reviewID = UUID()
        let payload = AIReviewPayload(
            title: "Session Changes · Fix Auth",
            scopeContextLines: ["审查范围：会话改动"],
            files: [
                AIReviewDiffFile(
                    path: "Sources/Auth.swift",
                    oldPath: nil,
                    kind: .modified,
                    summaryLine: "M Sources/Auth.swift (+5 -1)",
                    header: "### Sources/Auth.swift [modified]",
                    body: "@@ -1,2 +1,3 @@\n+ [L2] let ok = true",
                    hunkCount: 1,
                    firstTargetLine: 2
                ),
            ],
            totalHunks: 1
        )
        let sourceRef = SessionReference(
            id: sourceID,
            title: "Fix Auth",
            repoRootPath: repoRoot.path,
            worktreePath: repoRoot.path,
            provider: "claude",
            modelID: "sonnet",
            turnCount: 3
        )

        // 1. Read-only preset carries source metadata but does NOT inject auto-fix loop instructions.
        let readOnlyContext = AIReviewSourceSessionContext(
            reference: sourceRef,
            reviewThreadID: reviewID,
            autoFixInSourceSession: false,
            canUseDifCLI: false,
            effectiveRuntimeMode: .readOnly
        )
        let readOnlyPrompt = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: true,
            sourceSessionContext: readOnlyContext
        )
        XCTAssertTrue(readOnlyPrompt.contains(sourceID.uuidString))
        XCTAssertTrue(readOnlyPrompt.contains("被审查的原会话元数据"))
        XCTAssertFalse(readOnlyPrompt.contains("dif session send \(sourceID.uuidString)"))

        // 2. Auto-fix preset carries source metadata + dif CLI reminder + send-back fix & re-verify workflow.
        let autoFixContext = AIReviewSourceSessionContext(
            reference: sourceRef,
            reviewThreadID: reviewID,
            autoFixInSourceSession: true,
            canUseDifCLI: true,
            effectiveRuntimeMode: .fullAccess
        )
        let autoFixZh = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: true,
            sourceSessionContext: autoFixContext
        )
        XCTAssertTrue(autoFixZh.contains(sourceID.uuidString))
        XCTAssertTrue(autoFixZh.contains(reviewID.uuidString))
        XCTAssertTrue(autoFixZh.contains("dif session send \(sourceID.uuidString) --wait --timeout 600 --stdin"))
        XCTAssertTrue(autoFixZh.contains("修复完成后再复核一遍"))

        let autoFixEn = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: repoRoot,
            isChinese: false,
            sourceSessionContext: autoFixContext
        )
        XCTAssertTrue(autoFixEn.contains("Source Session Fix & Re-Verification Workflow"))
        XCTAssertTrue(autoFixEn.contains("dif session send \(sourceID.uuidString) --wait --timeout 600 --stdin"))
        XCTAssertTrue(autoFixEn.contains("Re-Verify After Fixes Complete"))
    }

    func testSessionReviewExecutionPlanResolution() {
        // Read-only preset keeps configured readOnly mode and cliControlMode = .off
        let readOnlyPlan = SessionReviewExecutionPlan.resolve(
            sourceThreadRuntimeMode: .fullAccess,
            configuredReviewRuntimeMode: .readOnly,
            presetAutoFix: false,
            isDifCLISkillDisabled: false,
            isAppStore: false
        )
        XCTAssertEqual(readOnlyPlan.cliControlMode, .off)
        XCTAssertEqual(readOnlyPlan.runtimeMode, .readOnly)
        XCTAssertFalse(readOnlyPlan.autoFixEnabled)

        // Auto-fix preset enables dif control and aligns runtimeMode to source session (>= approvalRequired)
        let autoFixPlan = SessionReviewExecutionPlan.resolve(
            sourceThreadRuntimeMode: .fullAccess,
            configuredReviewRuntimeMode: .readOnly,
            presetAutoFix: true,
            isDifCLISkillDisabled: false,
            isAppStore: false
        )
        XCTAssertEqual(autoFixPlan.cliControlMode, .enabled)
        XCTAssertEqual(autoFixPlan.runtimeMode, .fullAccess)
        XCTAssertTrue(autoFixPlan.autoFixEnabled)

        // Disabled review tools remain disabled
        let disabledPlan = SessionReviewExecutionPlan.resolve(
            sourceThreadRuntimeMode: .fullAccess,
            configuredReviewRuntimeMode: .disabled,
            presetAutoFix: true,
            isDifCLISkillDisabled: false,
            isAppStore: false
        )
        XCTAssertEqual(disabledPlan.cliControlMode, .off)
        XCTAssertEqual(disabledPlan.runtimeMode, .disabled)
        XCTAssertFalse(disabledPlan.autoFixEnabled)

        // Providers without local shell CLI capability (e.g. HTTP API / remote endpoint) fall back to read-only
        let noShellPlan = SessionReviewExecutionPlan.resolve(
            sourceThreadRuntimeMode: .fullAccess,
            configuredReviewRuntimeMode: .readOnly,
            presetAutoFix: true,
            isDifCLISkillDisabled: false,
            supportsLocalShellCLI: false,
            isAppStore: false
        )
        XCTAssertEqual(noShellPlan.cliControlMode, .off)
        XCTAssertEqual(noShellPlan.runtimeMode, .readOnly)
        XCTAssertFalse(noShellPlan.autoFixEnabled)
    }

    func testAutoReviewTriggerPolicyEligibilityAndAntiLoop() {
        let changedFile = TurnChangedFile(path: "Sources/Foo.swift", statusCode: "M", additions: 3, deletions: 1)
        let turn1 = AgentTurnRecord(
            userMessage: "Implement feature",
            status: .completed,
            changedFiles: [changedFile]
        )
        let turn2ReadOnly = AgentTurnRecord(
            userMessage: "Explain how it works",
            status: .completed,
            changedFiles: []
        )
        let reviewSenderID = UUID()
        let reviewFixPrompt = AgentPromptContextEnvelope.wrap(
            context: """
            [Message from another DiffCode code review session]
            Sender Session ID: `\(reviewSenderID.uuidString)`
            Sender Title: Review
            """,
            userMessage: "Please fix issue 1"
        )
        let turn3FromReview = AgentTurnRecord(
            userMessage: "Please fix issue 1",
            fullPrompt: reviewFixPrompt,
            status: .completed,
            changedFiles: [changedFile]
        )

        var thread = AgentThreadRecord(
            title: "Feature",
            origin: .chat,
            cliControlMode: .enabled,
            autoReviewOnFinish: true,
            turns: [turn1],
            isRunning: false
        )

        // 1. Eligible on first completed turn with file changes
        let eligible1 = AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn1,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        )
        XCTAssertEqual(eligible1?.map(\.path), ["Sources/Foo.swift"])

        // 2. Skipped when a review is already active
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn1,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: true,
            isAppStore: false
        ))

        // 3. Skipped when queued messages remain
        thread.queuedMessages = [QueuedThreadMessage(text: "Follow up")]
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn1,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))
        thread.queuedMessages = []

        // 4. Skipped when subsequent turn made no new file changes after lastReviewedTurnID
        thread.turns = [turn1, turn2ReadOnly]
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn2ReadOnly,
            lastReviewedTurnID: turn1.id,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        // 5. Skipped when turn was dispatched by a review session (anti-loop)
        thread.turns = [turn1, turn3FromReview]
        XCTAssertEqual(AutoReviewTriggerPolicy.extractCrossSessionSenderID(from: turn3FromReview.fullPrompt), reviewSenderID)
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn3FromReview,
            lastReviewedTurnID: turn1.id,
            hasActiveReviewForThread: false,
            senderThreadOrigin: .review,
            isAppStore: false
        ))

        // 6. Follow-up read-only user Q&A after a review-dispatched fix turn must NOT trigger a duplicate review
        // even if lastReviewedTurnID was not advanced past turn3FromReview (e.g. after app restart).
        let turn4UserQA = AgentTurnRecord(
            userMessage: "Explain the fix",
            status: .completed,
            changedFiles: []
        )
        thread.turns = [turn1, turn3FromReview, turn4UserQA]
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn4UserQA,
            lastReviewedTurnID: turn1.id,
            hasActiveReviewForThread: false,
            senderThreadOrigin: nil,
            isAppStore: false
        ))

        // 7. Spawned child sessions (spawnedByThreadID != nil) and .review sessions never qualify for auto-review
        var spawnedChild = thread
        spawnedChild.turns = [turn1]
        spawnedChild.spawnedByThreadID = UUID()
        XCTAssertFalse(spawnedChild.supportsAutoReviewOnFinish)
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: spawnedChild,
            finishedTurn: turn1,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        var reviewThread = thread
        reviewThread.origin = .review
        reviewThread.turns = [turn1]
        XCTAssertFalse(reviewThread.supportsAutoReviewOnFinish)
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: reviewThread,
            finishedTurn: turn1,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))
    }

    func testOrchestrationAutoReviewAndCLIControlTwoWayCoupling() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-autoreview-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            driverLookup: { _ in nil }
        )
        let presetID = UUID()
        let created = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Auto Review Coupling",
            origin: .chat,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        )))
        XCTAssertEqual(created.cliControlMode, .off)
        XCTAssertFalse(created.autoReviewOnFinish)

        // Enabling autoReviewOnFinish automatically enables dif operable mode (.enabled)
        let enabled = try XCTUnwrap(try await engine.execute(
            .setAutoReviewConfig(threadID: created.id, enabled: true, promptPresetID: presetID)
        ))
        XCTAssertTrue(enabled.autoReviewOnFinish)
        XCTAssertEqual(enabled.autoReviewPromptPresetID, presetID)
        XCTAssertEqual(enabled.cliControlMode, .enabled)

        // ThreadIndexEntry round-trip preserves autoReviewOnFinish and preset ID
        let entry = ThreadIndexEntry(record: enabled)
        let stub = AgentThreadRecord(indexEntry: entry)
        XCTAssertTrue(stub.autoReviewOnFinish)
        XCTAssertEqual(stub.autoReviewPromptPresetID, presetID)
        XCTAssertEqual(stub.cliControlMode, .enabled)

        // Rule 1B: Lowering cliControlMode to .readOnly automatically disables autoReviewOnFinish
        let lowered = try XCTUnwrap(try await engine.execute(.setCLIControlMode(threadID: created.id, mode: .readOnly)))
        XCTAssertEqual(lowered.cliControlMode, .readOnly)
        XCTAssertFalse(lowered.autoReviewOnFinish)
        XCTAssertEqual(lowered.autoReviewPromptPresetID, presetID)

        // Child sessions spawned via `dif` (spawnedByThreadID != nil) must NOT enable autoReviewOnFinish
        // or bypass parent cliControlMode ceiling via `.setAutoReviewConfig`.
        let childRecord = AgentThreadRecord(
            title: "Spawned Child",
            origin: .chat,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            runtimeMode: .autoAcceptEdits,
            cliControlMode: .readOnly,
            spawnedByThreadID: created.id
        )
        try await store.save(childRecord)
        let attemptedChild = try XCTUnwrap(try await engine.execute(
            .setAutoReviewConfig(threadID: childRecord.id, enabled: true, promptPresetID: presetID)
        ))
        XCTAssertFalse(attemptedChild.autoReviewOnFinish)
        XCTAssertNil(attemptedChild.autoReviewPromptPresetID)
        XCTAssertEqual(attemptedChild.cliControlMode, .readOnly)

        // Review threads must also reject enabling autoReviewOnFinish / raising cliControlMode
        let reviewRecord = AgentThreadRecord(
            title: "Review Thread",
            origin: .review,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            runtimeMode: .readOnly,
            cliControlMode: .off
        )
        try await store.save(reviewRecord)
        let attemptedReview = try XCTUnwrap(try await engine.execute(
            .setAutoReviewConfig(threadID: reviewRecord.id, enabled: true, promptPresetID: presetID)
        ))
        XCTAssertFalse(attemptedReview.autoReviewOnFinish)
        XCTAssertNil(attemptedReview.autoReviewPromptPresetID)
        XCTAssertEqual(attemptedReview.cliControlMode, .off)
    }

    func testAutoReviewReusesExistingReviewThreadAndBuildsFollowUpPrompt() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-autoreview-reuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            driverLookup: { _ in nil }
        )

        let sourceThread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Feature Impl",
            origin: .chat,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        )))

        // Round 1 review creates a new review thread linked to `sourceThread.id`.
        let initialMeta = AgentReviewThreadMetadata(
            targetKind: Project.AIReviewTarget.workingTree.targetKind,
            sourceThreadID: sourceThread.id,
            autoFixInSourceSession: true,
            reviewScopeTitle: "Session Changes · Feature Impl",
            reviewPromptName: "Default",
            reviewFileCount: 1,
            reviewChangedFiles: ["Sources/Foo.swift"]
        )
        let round1 = try await engine.beginExternalManagedTurn(
            title: "审查：会话改动 · Feature Impl",
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            cliControlMode: .enabled,
            userMessage: "Round 1 review",
            reviewMetadata: initialMeta
        )

        // While Round 1 review is still running, it is detected as running and not reusable yet.
        let isRunningRound1 = await engine.hasRunningReviewThread(forSourceThreadID: sourceThread.id)
        XCTAssertTrue(isRunningRound1)
        let whileRunningReusable = await engine.latestReusableReviewThread(forSourceThreadID: sourceThread.id)
        XCTAssertNil(whileRunningReusable)

        await engine.finishExternalManagedTurn(
            threadID: round1.record.id,
            turnID: round1.turnID,
            status: .completed,
            finalMarkdown: "## Round 1 Findings\n1. Check nil guard.",
            sessionID: "claude-review-sess-001",
            reviewMetadata: initialMeta
        )

        // ThreadIndexEntry stores reviewSourceThreadID for fast restart-safe lookup.
        let indexEntries = await store.indexEntries(includeArchived: false)
        let reviewIndex = try XCTUnwrap(indexEntries.first(where: { $0.id == round1.record.id }))
        XCTAssertEqual(reviewIndex.reviewSourceThreadID, sourceThread.id)

        // After Round 1 finishes, follow-up auto-review resolves the same existing review thread.
        let reusable = await engine.latestReusableReviewThread(forSourceThreadID: sourceThread.id)
        XCTAssertEqual(reusable?.id, round1.record.id)
        XCTAssertEqual(reusable?.providerSessionID, "claude-review-sess-001")

        // Round 2 follow-up appends a turn to the SAME review thread, preserves title and providerSessionID.
        let round2 = try await engine.beginExternalManagedTurn(
            threadID: round1.record.id,
            title: "Should Not Overwrite Title",
            preserveExistingTitle: true,
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            cliControlMode: .enabled,
            userMessage: "继续审查 · Session Changes · Feature Impl",
            reviewMetadata: initialMeta
        )
        XCTAssertEqual(round2.record.id, round1.record.id)
        XCTAssertEqual(round2.record.title, "审查：会话改动 · Feature Impl")
        XCTAssertEqual(round2.record.turns.count, 2)
        XCTAssertEqual(round2.record.providerSessionID, "claude-review-sess-001")
        XCTAssertEqual(round2.record.turns.last?.providerSessionID, "claude-review-sess-001")

        await engine.finishExternalManagedTurn(
            threadID: round2.record.id,
            turnID: round2.turnID,
            status: .completed,
            finalMarkdown: "## Round 2 Verdict\nAll resolved.",
            sessionID: "claude-review-sess-001",
            reviewMetadata: initialMeta
        )

        // Round 3 with a switched provider clears the old providerSessionID and records handover on the reused thread.
        let round3 = try await engine.beginExternalManagedTurn(
            threadID: round1.record.id,
            title: "Should Still Preserve Title",
            preserveExistingTitle: true,
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .readOnly,
            cliControlMode: .enabled,
            userMessage: "继续审查 · Round 3",
            reviewMetadata: initialMeta
        )
        XCTAssertEqual(round3.record.id, round1.record.id)
        XCTAssertEqual(round3.record.turns.count, 3)
        XCTAssertNil(round3.record.providerSessionID)
        XCTAssertNotNil(round3.record.turns.last?.handover)
        await engine.finishExternalManagedTurn(
            threadID: round3.record.id,
            turnID: round3.turnID,
            status: .completed,
            finalMarkdown: "## Round 3 Verdict\nOK.",
            sessionID: "codex-review-sess-003",
            reviewMetadata: initialMeta
        )

        // Archiving the review thread makes it non-reusable so future auto-reviews cleanly create a new thread.
        _ = try await engine.execute(.archiveThread(threadID: round1.record.id, archived: true))
        let afterArchive = await engine.latestReusableReviewThread(
            forSourceThreadID: sourceThread.id,
            preferredReviewThreadID: round1.record.id
        )
        XCTAssertNil(afterArchive)

        // Verify follow-up review prompt & portable history preamble formatting.
        let payload = AIReviewPayload(
            title: "Session Changes · Feature Impl",
            scopeContextLines: ["Repository: Demo"],
            files: [
                AIReviewDiffFile(
                    path: "Sources/Foo.swift",
                    oldPath: nil,
                    kind: .modified,
                    summaryLine: "- `Sources/Foo.swift` (+2/-1)",
                    header: "### Sources/Foo.swift",
                    body: "@@ -1,1 +1,2 @@\n+let ok = true",
                    hunkCount: 1,
                    firstTargetLine: 2
                ),
            ],
            totalHunks: 1,
            revisionSummary: "Working tree"
        )
        let followUpContext = AIReviewSourceSessionContext(
            reference: SessionReference(thread: sourceThread),
            reviewThreadID: round1.record.id,
            autoFixInSourceSession: false,
            canUseDifCLI: false,
            effectiveRuntimeMode: .readOnly,
            isFollowUpReview: true
        )
        let zhPrompt = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: tmpDir,
            isChinese: true,
            sourceSessionContext: followUpContext,
            portableHistoryPreamble: "[Portable History Summary]"
        )
        XCTAssertTrue(zhPrompt.hasPrefix("[Portable History Summary]"))
        XCTAssertTrue(zhPrompt.contains("后续修改继续审查说明"))

        let enPrompt = AICodeReviewer.buildPrompt(
            payload: payload,
            repoRoot: tmpDir,
            isChinese: false,
            sourceSessionContext: followUpContext
        )
        XCTAssertTrue(enPrompt.contains("Follow-Up Review on Subsequent Source Session Changes"))
    }

    func testResumeFallbackRetryPolicyAndSubstantiveProgressGuard() async throws {
        // Pure policy checks
        XCTAssertTrue(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.protocolError(.claude, detail: "session not found"),
            hadSubstantiveProgress: false
        ))
        XCTAssertTrue(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.sessionNotStarted(.claude),
            hadSubstantiveProgress: false
        ))
        XCTAssertFalse(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.protocolError(.claude, detail: "session not found"),
            hadSubstantiveProgress: true
        ))
        XCTAssertFalse(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.timedOut(.claude, operation: "sendPrompt"),
            hadSubstantiveProgress: false
        ))
        XCTAssertFalse(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.authenticationRequired(.claude, detail: "login required"),
            hadSubstantiveProgress: false
        ))
        XCTAssertFalse(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: ProviderDriverError.protocolError(.claude, detail: "HTTP 429 rate limit exceeded"),
            hadSubstantiveProgress: false
        ))
        XCTAssertFalse(AICodeReviewer.shouldRetryWithoutResumeSession(
            error: CancellationError(),
            hadSubstantiveProgress: false
        ))

        // End-to-end checks with a real git working-tree diff and custom ProviderRegistry driver.
        let repoDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-resume-retry-repo-\(UUID().uuidString)", isDirectory: true)
        let reportsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-resume-retry-reports-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: repoDir)
            try? FileManager.default.removeItem(at: reportsDir)
        }

        func runGit(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = repoDir
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try runGit(["init"])
        try runGit(["config", "user.email", "test@example.com"])
        try runGit(["config", "user.name", "Test"])
        let fileURL = repoDir.appendingPathComponent("Sample.swift")
        try "let a = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try runGit(["add", "Sample.swift"])
        try runGit(["commit", "-m", "init"])
        try "let a = 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let status = try await Git.status(in: repoDir)
        let scope = AIReviewScope.workingTree(
            files: status.changes,
            excludedLines: [:],
            isInitial: false,
            isPartialSelection: true
        )
        let selection = ModelSelection(provider: .claude, modelID: "claude-sonnet")

        let storeFile = repoDir.appendingPathComponent(".tmp-providers.json")
        final class TurnFailedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func count() -> Int { lock.withLock { value } }
        }

        // Case 1: Resumed attempt fails early with no substantive progress -> retries once with portable history and succeeds.
        let recoverableDriver = SpyResumeFallbackDriver(kind: .claude, mode: .failEarlyThenSucceed)
        let recoverableRegistry = ProviderRegistry(
            fileURL: storeFile,
            drivers: [.claude: recoverableDriver],
            credentialStore: NoopProviderCredentialStore()
        )
        let turnFailedCounter = TurnFailedCounter()
        let recoveredResult = try await AICodeReviewer.generate(
            repoRoot: repoDir,
            scope: scope,
            provider: .claude,
            model: "claude-sonnet",
            modelSelection: selection,
            isChinese: true,
            resumeSessionID: "expired-session-id",
            portableHistoryPreamble: "[Portable Review History]",
            runtimeMode: .readOnly,
            persistSession: true,
            reportsDirectory: reportsDir,
            providerRegistry: recoverableRegistry,
            onDelta: { delta in
                if case .turnFailed = delta {
                    turnFailedCounter.increment()
                }
            }
        )
        XCTAssertTrue(recoveredResult.markdown.contains("Recovered Review"))
        let recoveredCalls = recoverableDriver.recordedCalls()
        XCTAssertEqual(recoveredCalls.count, 2)
        XCTAssertEqual(recoveredCalls[0].resumeSessionID, "expired-session-id")
        XCTAssertNil(recoveredCalls[1].resumeSessionID)
        XCTAssertTrue(recoveredCalls[1].prompt.hasPrefix("[Portable Review History]"))
        XCTAssertEqual(turnFailedCounter.count(), 0)

        // Case 2: Resumed attempt fails AFTER emitting substantive output -> MUST NOT retry.
        let midStreamDriver = SpyResumeFallbackDriver(kind: .claude, mode: .emitProgressThenFail)
        let midStreamRegistry = ProviderRegistry(
            fileURL: storeFile,
            drivers: [.claude: midStreamDriver],
            credentialStore: NoopProviderCredentialStore()
        )
        do {
            _ = try await AICodeReviewer.generate(
                repoRoot: repoDir,
                scope: scope,
                provider: .claude,
                model: "claude-sonnet",
                modelSelection: selection,
                isChinese: true,
                resumeSessionID: "active-session-id",
                portableHistoryPreamble: "[Portable Review History]",
                runtimeMode: .readOnly,
                persistSession: true,
                reportsDirectory: reportsDir,
                providerRegistry: midStreamRegistry
            )
            XCTFail("Expected mid-stream failure without retry")
        } catch {
            XCTAssertEqual(midStreamDriver.recordedCalls().count, 1)
        }

        // Case 3: Resumed attempt times out -> MUST NOT retry.
        let timeoutDriver = SpyResumeFallbackDriver(kind: .claude, mode: .failWithTimeout)
        let timeoutRegistry = ProviderRegistry(
            fileURL: storeFile,
            drivers: [.claude: timeoutDriver],
            credentialStore: NoopProviderCredentialStore()
        )
        do {
            _ = try await AICodeReviewer.generate(
                repoRoot: repoDir,
                scope: scope,
                provider: .claude,
                model: "claude-sonnet",
                modelSelection: selection,
                isChinese: true,
                resumeSessionID: "active-session-id",
                portableHistoryPreamble: "[Portable Review History]",
                runtimeMode: .readOnly,
                persistSession: true,
                reportsDirectory: reportsDir,
                providerRegistry: timeoutRegistry
            )
            XCTFail("Expected timeout failure without retry")
        } catch {
            XCTAssertEqual(timeoutDriver.recordedCalls().count, 1)
        }
    }

    func testBeginExternalManagedTurnRejectsOrFallsBackWhenTargetBusyOrArchived() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-external-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(threadStore: store, driverLookup: { _ in nil })

        let activeReview = try await engine.beginExternalManagedTurn(
            title: "Review: Active",
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            userMessage: "Active turn"
        )

        // Strict reuse against a running review thread must throw `.threadBusy` without disturbing it.
        do {
            _ = try await engine.beginExternalManagedTurn(
                threadID: activeReview.record.id,
                title: "Should Fail",
                preserveExistingTitle: true,
                fallbackToNewThreadIfUnavailable: false,
                origin: .review,
                projectID: nil,
                repoRootPath: tmpDir.path,
                worktreePath: tmpDir.path,
                branch: "main",
                modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
                runtimeMode: .readOnly,
                userMessage: "Follow-up"
            )
            XCTFail("Expected OrchestrationError.threadBusy")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .threadBusy(activeReview.record.id))
        }

        // Fallback reuse against a running thread must atomically create a brand-new thread with `fallbackUserMessage`
        // and leave the busy thread completely untouched.
        let fallbackFromBusy = try await engine.beginExternalManagedTurn(
            threadID: activeReview.record.id,
            title: "Review: Fallback",
            preserveExistingTitle: true,
            fallbackToNewThreadIfUnavailable: true,
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            userMessage: "Follow-up Header",
            fallbackUserMessage: "Fresh Review Header"
        )
        XCTAssertNotEqual(fallbackFromBusy.record.id, activeReview.record.id)
        XCTAssertEqual(fallbackFromBusy.record.turns.count, 1)
        XCTAssertEqual(fallbackFromBusy.record.turns.first?.userMessage, "Fresh Review Header")

        let untouchedBusy = await engine.thread(id: activeReview.record.id)
        XCTAssertEqual(untouchedBusy?.isRunning, true)
        XCTAssertEqual(untouchedBusy?.turns.count, 1)
        XCTAssertEqual(untouchedBusy?.turns.first?.id, activeReview.turnID)

        // Finish and archive the original thread; reusing with fallback creates a new unarchived thread.
        await engine.finishExternalManagedTurn(
            threadID: activeReview.record.id,
            turnID: activeReview.turnID,
            status: .completed,
            finalMarkdown: "Done"
        )
        _ = try await engine.execute(.archiveThread(threadID: activeReview.record.id, archived: true))

        let fallbackFromArchived = try await engine.beginExternalManagedTurn(
            threadID: activeReview.record.id,
            title: "Review: After Archive",
            preserveExistingTitle: true,
            fallbackToNewThreadIfUnavailable: true,
            origin: .review,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .readOnly,
            userMessage: "Follow-up Header",
            fallbackUserMessage: "Fresh After Archive"
        )
        XCTAssertNotEqual(fallbackFromArchived.record.id, activeReview.record.id)
        XCTAssertFalse(fallbackFromArchived.record.isArchived)
        XCTAssertEqual(fallbackFromArchived.record.turns.first?.userMessage, "Fresh After Archive")
        let stillArchived = await engine.thread(id: activeReview.record.id)
        XCTAssertEqual(stillArchived?.isArchived, true)
        XCTAssertEqual(stillArchived?.turns.count, 1)
    }

    func testAutoReviewPersistedWatermarkAndCompletedReviewTimestampSuppressReadOnlyFollowUp() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-watermark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(threadStore: store, driverLookup: { _ in nil })

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let fileA = TurnChangedFile(path: "Sources/A.swift", statusCode: "M", additions: 5, deletions: 1)
        let fileB = TurnChangedFile(path: "Sources/B.swift", statusCode: "M", additions: 2, deletions: 0)
        let turn1Edit = AgentTurnRecord(
            userMessage: "Implement A",
            status: .completed,
            startedAt: base,
            finishedAt: base.addingTimeInterval(10),
            changedFiles: [fileA]
        )
        let turn2QA = AgentTurnRecord(
            userMessage: "Explain A without editing anything",
            status: .completed,
            startedAt: base.addingTimeInterval(120),
            finishedAt: base.addingTimeInterval(130),
            changedFiles: []
        )
        let turn3Edit = AgentTurnRecord(
            userMessage: "Modify B",
            status: .completed,
            startedAt: base.addingTimeInterval(200),
            finishedAt: base.addingTimeInterval(210),
            changedFiles: [fileB]
        )

        var source = AgentThreadRecord(
            title: "Feature A",
            origin: .chat,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            cliControlMode: .enabled,
            autoReviewOnFinish: true,
            turns: [turn1Edit, turn2QA],
            isRunning: false
        )
        try await store.save(source)

        // 1. Persist watermark at turn1Edit and verify monotonic advance (cannot move backward).
        await engine.advanceLastReviewedTurnID(turn1Edit.id, forThreadID: source.id)
        let reloaded = try XCTUnwrap(await store.thread(id: source.id))
        XCTAssertEqual(reloaded.lastReviewedTurnID, turn1Edit.id)

        // Even with in-memory `lastReviewedTurnID: nil` (simulating app restart), read-only turn2QA must NOT re-trigger.
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: reloaded,
            finishedTurn: turn2QA,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        // Monotonic guard: advancing to turn2QA succeeds, then attempting to revert to turn1Edit is ignored.
        await engine.advanceLastReviewedTurnID(turn2QA.id, forThreadID: source.id)
        await engine.advanceLastReviewedTurnID(turn1Edit.id, forThreadID: source.id)
        let afterMonotonic = try XCTUnwrap(await store.thread(id: source.id))
        XCTAssertEqual(afterMonotonic.lastReviewedTurnID, turn2QA.id)

        // Once a genuinely new edit turn (turn3Edit) completes after the watermark, auto-review triggers again.
        var withNewEdit = afterMonotonic
        withNewEdit.turns.append(turn3Edit)
        let eligibleAfterNewEdit = AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: withNewEdit,
            finishedTurn: turn3Edit,
            lastReviewedTurnID: nil,
            hasActiveReviewForThread: false,
            isAppStore: false
        )
        XCTAssertEqual(eligibleAfterNewEdit?.map(\.path), ["Sources/A.swift", "Sources/B.swift"])

        // 2. Legacy thread without persisted `lastReviewedTurnID` still skips read-only Q&A via completed review timestamp
        // (including when that review thread was later archived).
        source.lastReviewedTurnID = nil
        let reviewTurn = AgentTurnRecord(
            userMessage: "Review turn 1",
            status: .completed,
            startedAt: base.addingTimeInterval(30),
            finishedAt: base.addingTimeInterval(90)
        )
        let legacyReview = AgentThreadRecord(
            title: "Review: Feature A",
            origin: .review,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            turns: [reviewTurn],
            isArchived: true,
            isRunning: false,
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: source.id
            )
        )
        try await store.save(legacyReview)

        let completedReviewStartedAt = await engine.latestCompletedReviewStartedAt(forSourceThreadID: source.id)
        XCTAssertEqual(completedReviewStartedAt, base.addingTimeInterval(30))

        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: source,
            finishedTurn: turn2QA,
            lastReviewedTurnID: nil,
            lastCompletedReviewStartedAt: completedReviewStartedAt,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        // New edit completed AFTER `completedReviewStartedAt` DOES trigger review.
        source.turns.append(turn3Edit)
        let legacyEligibleAfterNewEdit = AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: source,
            finishedTurn: turn3Edit,
            lastReviewedTurnID: nil,
            lastCompletedReviewStartedAt: completedReviewStartedAt,
            hasActiveReviewForThread: false,
            isAppStore: false
        )
        XCTAssertEqual(legacyEligibleAfterNewEdit?.map(\.path), ["Sources/A.swift", "Sources/B.swift"])
    }

    func testWatermarkExactPrecedenceRewindPruningAndNoOpPersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-watermark-edge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let engine = OrchestrationEngine(threadStore: store, driverLookup: { _ in nil })

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let fileA = TurnChangedFile(path: "Sources/A.swift", statusCode: "M", additions: 4, deletions: 1)
        let fileB = TurnChangedFile(path: "Sources/B.swift", statusCode: "M", additions: 3, deletions: 0)
        let turn1 = AgentTurnRecord(
            userMessage: "Edit A",
            status: .completed,
            startedAt: base,
            finishedAt: base.addingTimeInterval(10),
            changedFiles: [fileA]
        )
        let turn2 = AgentTurnRecord(
            userMessage: "Edit B",
            status: .completed,
            startedAt: base.addingTimeInterval(20),
            finishedAt: base.addingTimeInterval(30),
            changedFiles: [fileB]
        )
        let turn3QA = AgentTurnRecord(
            userMessage: "Read-only question",
            status: .completed,
            startedAt: base.addingTimeInterval(100),
            finishedAt: base.addingTimeInterval(110),
            changedFiles: []
        )

        // 1. Exact watermark (turn1) MUST NOT be overridden by a later manual Q&A turn in the review session
        // (e.g. review Q&A at +60s > turn2.finishedAt at +30s). Turn 2's edit B must still qualify!
        var thread = AgentThreadRecord(
            title: "Feature",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            cliControlMode: .enabled,
            autoReviewOnFinish: true,
            lastReviewedTurnID: turn1.id,
            turns: [turn1, turn2, turn3QA],
            isRunning: false
        )
        let stillEligible = AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn3QA,
            lastReviewedTurnID: turn1.id,
            lastCompletedReviewStartedAt: base.addingTimeInterval(60),
            hasActiveReviewForThread: false,
            isAppStore: false
        )
        XCTAssertEqual(stillEligible?.map(\.path), ["Sources/A.swift", "Sources/B.swift"])

        // 2. Merging in-memory and persisted watermarks takes the later valid index and ignores dangling UUIDs.
        thread.lastReviewedTurnID = turn2.id
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn3QA,
            lastReviewedTurnID: turn1.id,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: thread,
            finishedTurn: turn3QA,
            lastReviewedTurnID: UUID(),
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        // 3. No-op monotonic advance must not rewrite the thread file on disk.
        thread.turns = [turn1, turn2]
        thread.lastReviewedTurnID = turn2.id
        try await store.save(thread)
        let threadFileURL = tmpDir.appendingPathComponent("\(thread.id.uuidString).json")
        let mtimeBefore = try FileManager.default.attributesOfItem(atPath: threadFileURL.path)[.modificationDate] as? Date
        try await Task.sleep(nanoseconds: 50_000_000)
        let noOpResult = await engine.advanceLastReviewedTurnID(turn1.id, forThreadID: thread.id)
        XCTAssertEqual(noOpResult, turn2.id)
        let mtimeAfter = try FileManager.default.attributesOfItem(atPath: threadFileURL.path)[.modificationDate] as? Date
        XCTAssertEqual(mtimeBefore, mtimeAfter)

        // 4. Rewinding turn2 prunes persisted `lastReviewedTurnID` from dangling turn2 -> turn1.
        let rewound = try XCTUnwrap(try await engine.execute(.rewindThread(threadID: thread.id, upToTurnID: turn2.id)))
        XCTAssertEqual(rewound.turns.map(\.id), [turn1.id])
        XCTAssertEqual(rewound.lastReviewedTurnID, turn1.id)

        var rewoundWithQA = rewound
        rewoundWithQA.turns.append(turn3QA)
        XCTAssertNil(AutoReviewTriggerPolicy.eligibleChangedFiles(
            for: rewoundWithQA,
            finishedTurn: turn3QA,
            lastReviewedTurnID: turn2.id,
            hasActiveReviewForThread: false,
            isAppStore: false
        ))

        // Rewinding the very first turn leaves `turns` empty and prunes `lastReviewedTurnID` to nil.
        let rewoundEmpty = try XCTUnwrap(try await engine.execute(.rewindThread(threadID: thread.id, upToTurnID: turn1.id)))
        XCTAssertTrue(rewoundEmpty.turns.isEmpty)
        XCTAssertNil(rewoundEmpty.lastReviewedTurnID)

        // 5. `latestCompletedReviewStartedAt` uses indexed fast path and ignores unrelated project-wide reviews.
        let otherProjectReview = AgentThreadRecord(
            title: "Project Review",
            origin: .review,
            projectID: UUID(),
            repoRootPath: "/tmp/unrelated-repo",
            worktreePath: "/tmp/unrelated-repo",
            turns: [
                AgentTurnRecord(
                    userMessage: "Project review",
                    status: .completed,
                    startedAt: base.addingTimeInterval(500),
                    finishedAt: base.addingTimeInterval(520)
                ),
            ],
            isArchived: true,
            isRunning: false,
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: nil
            )
        )
        let matchedReview = AgentThreadRecord(
            title: "Session Review",
            origin: .review,
            projectID: thread.projectID,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            turns: [
                AgentTurnRecord(
                    userMessage: "Session review",
                    status: .completed,
                    startedAt: base.addingTimeInterval(45),
                    finishedAt: base.addingTimeInterval(55)
                ),
            ],
            isRunning: false,
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: thread.id
            )
        )
        try await store.save(otherProjectReview)
        try await store.save(matchedReview)

        let resolvedTimestamp = await engine.latestCompletedReviewStartedAt(
            forSourceThreadID: thread.id,
            sourceProjectID: thread.projectID,
            sourceRepoRootPath: tmpDir.path,
            sourceWorktreePath: tmpDir.path
        )
        XCTAssertEqual(resolvedTimestamp, base.addingTimeInterval(45))

        // 6. Concurrent debounced delta writes + atomic `advanceLastReviewedTurnID` never clobber streamed output.
        let streamingThread = AgentThreadRecord(
            title: "Streaming Concurrency",
            origin: .chat,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            turns: [turn1, turn2],
            isRunning: true
        )
        try await store.save(streamingThread)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<40 {
                    _ = try? await store.mutateReturning(id: streamingThread.id, persistPolicy: .debounced) { rec in
                        rec.turns[1].assistantMarkdown += "[\(i)]"
                    }
                }
            }
            group.addTask {
                for _ in 0..<20 {
                    await engine.advanceLastReviewedTurnID(turn1.id, forThreadID: streamingThread.id)
                }
                await engine.advanceLastReviewedTurnID(turn2.id, forThreadID: streamingThread.id)
            }
        }
        let finalStreamed = try XCTUnwrap(await store.thread(id: streamingThread.id))
        let expectedMarkdown = (0..<40).map { "[\($0)]" }.joined()
        XCTAssertEqual(finalStreamed.turns[1].assistantMarkdown, expectedMarkdown)
        XCTAssertEqual(finalStreamed.lastReviewedTurnID, turn2.id)
    }
}

private final class SpyReviewStreamSession: T3ProviderSession, @unchecked Sendable {
    enum Behavior {
        case subagentAndPermission
        case preDenialTextThenRecover
        case preDenialTextAndDeniedOnly
        case slowStreamingUpdates(count: Int, intervalSeconds: TimeInterval)
        case silentHang
    }

    let provider: T3ProviderKind
    let sessionID: String = "spy-review-stream-session"
    let handlesReadOnlyDenialRecoveryInternally: Bool
    var behavior: Behavior = .subagentAndPermission
    private let lock = NSLock()
    private(set) var promptCount: Int = 0
    private(set) var permissionDecisions: [RuntimeRequestDecision] = []
    private var permContinuation: CheckedContinuation<RuntimeRequestDecision, Never>?

    init(provider: T3ProviderKind, handlesRecoveryInternally: Bool) {
        self.provider = provider
        self.handlesReadOnlyDenialRecoveryInternally = handlesRecoveryInternally
    }

    var isAlive: Bool {
        get async { true }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let count = lock.withLock {
            promptCount += 1
            return promptCount
        }
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        switch behavior {
        case .subagentAndPermission:
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "sub-review-1",
                childSessionID: "child-review-1",
                title: "Security Audit",
                status: .running
            )))
            onDelta(.swarmBoardUpdated(SwarmBoardState(swarmID: "swarm-review-1", title: "Review Swarm")))
            let decision = await withCheckedContinuation { cont in
                lock.withLock { permContinuation = cont }
                onDelta(.permissionRequested(
                    id: "perm-1",
                    title: "Run swift test",
                    kind: "execute",
                    detail: "swift test",
                    rawCommand: "swift test",
                    targetPaths: []
                ))
            }
            lock.withLock { permissionDecisions.append(decision) }
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "sub-review-1",
                childSessionID: "child-review-1",
                title: "Security Audit",
                status: .completed
            )))
            onDelta(.messageDelta("# Review Complete"))
            onDelta(.turnCompleted(stopReason: "end_turn"))

        case .preDenialTextThenRecover:
            if count == 1 {
                onDelta(.messageDelta("Let me check..."))
                onDelta(.toolCallUpdated(
                    id: "tc-ro-1",
                    title: "execute",
                    status: .permissionDenied,
                    input: nil,
                    output: "command blocked"
                ))
                onDelta(.turnCompleted(stopReason: "cancelled"))
            } else {
                onDelta(.messageDelta("# Recovered Final Review"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            }

        case .preDenialTextAndDeniedOnly:
            onDelta(.messageDelta("Let me check..."))
            onDelta(.toolCallUpdated(
                id: "tc-ro-2",
                title: "execute",
                status: .permissionDenied,
                input: nil,
                output: "command blocked"
            ))
            onDelta(.turnCompleted(stopReason: "cancelled"))

        case .slowStreamingUpdates(let count, let intervalSeconds):
            let ns = UInt64(max(0.005, intervalSeconds) * 1_000_000_000)
            for idx in 1...max(1, count) {
                try await Task.sleep(nanoseconds: ns)
                try Task.checkCancellation()
                onDelta(.subagentUpdated(SubagentUpdatePayload(
                    subagentID: "sub-slow-\(idx)",
                    childSessionID: "child-slow-\(idx)",
                    title: "Slow Auditor \(idx)",
                    status: .completed
                )))
            }
            onDelta(.messageDelta("# Slow Stream Complete"))
            onDelta(.turnCompleted(stopReason: "end_turn"))

        case .silentHang:
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    func steer(_ prompt: String) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        let cont = lock.withLock {
            let c = permContinuation
            permContinuation = nil
            return c
        }
        cont?.resume(returning: decision)
    }
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
}

private final class SpyReviewStreamDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    private let session: SpyReviewStreamSession

    init(kind: T3ProviderKind, session: SpyReviewStreamSession) {
        self.kind = kind
        self.session = session
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        session
    }
}

private final class SpyStructuredSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind
    let sessionID: String = "spy-session-1"
    private let response: String

    init(provider: T3ProviderKind, response: String) {
        self.provider = provider
        self.response = response
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        onDelta(.messageDelta(response))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
}

private final class SpyStructuredDriver: StructuredOutputSupportingDriver, @unchecked Sendable {
    struct Capture: Sendable {
        let config: ProviderInstanceConfig
        let runtimeMode: RuntimeMode
        let jsonSchema: String?
    }

    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .cliStreamJson
    private let lock = NSLock()
    private var capture: Capture?
    var nextResponse: String = ""

    init(kind: T3ProviderKind) {
        self.kind = kind
    }

    func lastCapture() -> Capture? {
        lock.withLock { capture }
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: nil
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
    ) async throws -> any T3ProviderSession {
        lock.withLock {
            capture = Capture(config: config, runtimeMode: runtimeMode, jsonSchema: jsonSchema)
        }
        return SpyStructuredSession(provider: kind, response: nextResponse)
    }
}

private final class SpyResumeFallbackDriver: T3ProviderDriver, @unchecked Sendable {
    enum Mode: Sendable {
        case failEarlyThenSucceed
        case emitProgressThenFail
        case failWithTimeout
    }

    struct CallRecord: Sendable {
        let resumeSessionID: String?
        let prompt: String
    }

    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    private let mode: Mode
    private let lock = NSLock()
    private var calls: [CallRecord] = []

    init(kind: T3ProviderKind, mode: Mode) {
        self.kind = kind
        self.mode = mode
    }

    func recordedCalls() -> [CallRecord] {
        lock.withLock { calls }
    }

    func recordPrompt(resumeSessionID: String?, prompt: String) -> Int {
        lock.withLock {
            calls.append(CallRecord(resumeSessionID: resumeSessionID, prompt: prompt))
            return calls.count
        }
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        SpyResumeFallbackSession(driver: self, resumeSessionID: resumeSessionID, mode: mode)
    }
}

private final class SpyResumeFallbackSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind
    let sessionID: String = "spy-resume-fallback-session"
    private let driver: SpyResumeFallbackDriver
    private let resumeSessionID: String?
    private let mode: SpyResumeFallbackDriver.Mode

    init(driver: SpyResumeFallbackDriver, resumeSessionID: String?, mode: SpyResumeFallbackDriver.Mode) {
        self.provider = driver.kind
        self.driver = driver
        self.resumeSessionID = resumeSessionID
        self.mode = mode
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let callIndex = driver.recordPrompt(resumeSessionID: resumeSessionID, prompt: prompt)
        switch mode {
        case .failEarlyThenSucceed:
            if callIndex == 1 {
                onDelta(.turnFailed("session not found"))
                throw ProviderDriverError.protocolError(provider, detail: "session not found")
            }
            onDelta(.sessionStarted(sessionID: "fresh-session-2", metadata: [:]))
            onDelta(.messageDelta("# Recovered Review"))
            onDelta(.turnCompleted(stopReason: "end_turn"))
        case .emitProgressThenFail:
            onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
            onDelta(.messageDelta("Partial findings already streamed..."))
            throw ProviderDriverError.protocolError(provider, detail: "network dropped mid-stream")
        case .failWithTimeout:
            throw ProviderDriverError.timedOut(provider, operation: "sendPrompt")
        }
    }

    func steer(_ prompt: String) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
}
