import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import DifKit

final class T3CodeFeaturesTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-t3features-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - 1. Task Steps Overlay Auto-Close

    @MainActor
    func testTaskStepsOverlayHidesAutomaticallyWhenAllStepsCompleted() {
        let inProgressSteps = [
            AgentTaskStep(id: "1", title: "Read files", status: .done),
            AgentTaskStep(id: "2", title: "Edit code", status: .inProgress),
        ]
        XCTAssertTrue(AgentTaskStepsOverlay.shouldDisplay(steps: inProgressSteps, isDismissed: false))
        XCTAssertFalse(AgentTaskStepsOverlay.shouldDisplay(steps: inProgressSteps, isDismissed: true))

        let allDoneSteps = [
            AgentTaskStep(id: "1", title: "Read files", status: .done),
            AgentTaskStep(id: "2", title: "Edit code", status: .skipped),
        ]
        XCTAssertFalse(AgentTaskStepsOverlay.shouldDisplay(steps: allDoneSteps, isDismissed: false))

        let failedSteps = [
            AgentTaskStep(id: "1", title: "Read files", status: .done),
            AgentTaskStep(id: "2", title: "Run tests", status: .failed),
        ]
        XCTAssertTrue(AgentTaskStepsOverlay.shouldDisplay(steps: failedSteps, isDismissed: false))
        XCTAssertFalse(AgentTaskStepsOverlay.shouldDisplay(steps: [], isDismissed: false))
    }

    // MARK: - 2. Session-Isolated Changed Files

    func testSessionFileAttributionIsolatesSameDirectorySessions() throws {
        let repo = tempRoot.appendingPathComponent("repo-attr", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let repoCanonical = CanonicalPathCache.resolve(repo.path)

        let items = [
            AgentTurnItem(kind: .toolCall(
                id: "tc-1",
                title: "edit_file",
                kind: "edit",
                input: "{\"TargetFile\":\"\(repoCanonical)/Sources/FileA.swift\"}",
                output: "ok",
                status: .outputAvailable
            )),
        ]
        let attr = SessionFileAttribution.analyze(items: items, repoRoot: repo)
        XCTAssertEqual(attr.editedPaths, ["Sources/FileA.swift"])
        XCTAssertFalse(attr.hasShellCommands)

        let candidates = [
            TurnChangedFile(path: "Sources/FileA.swift", statusCode: "M", additions: 3, deletions: 1),
            TurnChangedFile(path: "Sources/FileB.swift", statusCode: "M", additions: 10, deletions: 2),
        ]
        let filteredNoShell = SessionFileAttribution.filterChangedFiles(
            candidates,
            selfAttribution: attr,
            peerExcludedPaths: [],
            hasOverlappingPeerRuns: false
        )
        XCTAssertEqual(filteredNoShell.map(\.path), ["Sources/FileA.swift"])

        let attrWithShell = SessionFileAttribution.TurnAttribution(
            editedPaths: ["Sources/FileA.swift"],
            hasShellCommands: true
        )
        let filteredWithPeer = SessionFileAttribution.filterChangedFiles(
            candidates,
            selfAttribution: attrWithShell,
            peerExcludedPaths: ["Sources/FileB.swift"],
            hasOverlappingPeerRuns: true
        )
        XCTAssertEqual(filteredWithPeer.map(\.path), ["Sources/FileA.swift"])
    }

    func testSessionFileAttributionHandlesEscapedSlashesOversizedPayloadsTitlesAndUnresolvedEdits() throws {
        let repo = tempRoot.appendingPathComponent("repo-attr-bugs", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let repoCanonical = CanonicalPathCache.resolve(repo.path)

        // 1. formatCompactToolPayload must NOT escape slashes and must preserve TargetFile even for >4000-char payloads.
        let hugeBody = String(repeating: "let file: TurnChangedFile = make(path: String)\n", count: 160)
        let compact = ACPTransport.formatCompactToolPayload([
            "CodeContent": hugeBody,
            "TargetFile": "\(repoCanonical)/Sources/Dif/HugeFile.swift",
        ])
        XCTAssertNotNil(compact)
        XCTAssertFalse(compact?.contains("\\/") ?? true, "JSON serialization should use .withoutEscapingSlashes")
        XCTAssertTrue(compact?.contains("\(repoCanonical)/Sources/Dif/HugeFile.swift") ?? false)

        // 2. Broken JSON (escaped slashes + appended location path + Swift code mentioning `file:` / `path:`) still extracts real path.
        let escapedWithLocation = """
        {"CodeContent":"func demo(file: TurnChangedFile, path: String) {}","TargetFile":"\(repoCanonical.replacingOccurrences(of: "/", with: "\\/"))\\/Sources\\/Dif\\/Escaped.swift"}
        \(repoCanonical)/Sources/Dif/LocationOnly.swift
        """
        let extractedFromBroken = SessionFileAttribution.extractNormalizedPaths(from: escapedWithLocation, repoRoot: repo)
        XCTAssertTrue(extractedFromBroken.contains("Sources/Dif/Escaped.swift"))
        XCTAssertTrue(extractedFromBroken.contains("Sources/Dif/LocationOnly.swift"))
        XCTAssertFalse(extractedFromBroken.contains("TurnChangedFile"))
        XCTAssertFalse(extractedFromBroken.contains("String"))

        // 3. Tool calls whose path is only in `title` (`File Sources/Dif/...` with `kind: "edit"`) or `output` diff headers are attributed.
        let items: [AgentTurnItem] = [
            AgentTurnItem(kind: .toolCall(
                id: "tc-title",
                title: "File Sources/Dif/UI/Agent/AgentWorkspaceView.swift",
                kind: "edit",
                input: nil,
                output: nil,
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
            AgentTurnItem(kind: .toolCall(
                id: "tc-huge",
                title: "write_file",
                kind: "edit",
                input: compact,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
            AgentTurnItem(kind: .toolCall(
                id: "tc-patch-out",
                title: "apply_patch",
                kind: "edit",
                input: nil,
                output: "*** Update File: Sources/Dif/App/CommitActions.swift\n@@ -1 +1 @@\n-a\n+b",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
        ]
        let attr = SessionFileAttribution.analyze(items: items, repoRoot: repo)
        XCTAssertFalse(attr.hasUnresolvedEditTools)
        XCTAssertEqual(
            attr.editedPaths,
            [
                "Sources/Dif/UI/Agent/AgentWorkspaceView.swift",
                "Sources/Dif/HugeFile.swift",
                "Sources/Dif/App/CommitActions.swift",
            ]
        )

        // 4. If an edit tool cannot be resolved to any path, filterChangedFiles must NOT drop other Git-modified files.
        let partialItems: [AgentTurnItem] = [
            AgentTurnItem(kind: .toolCall(
                id: "tc-known",
                title: "File Sources/Dif/Known.swift",
                kind: "edit",
                input: nil,
                output: nil,
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
            AgentTurnItem(kind: .toolCall(
                id: "tc-unknown",
                title: "edit_file",
                kind: "edit",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
        ]
        let partialAttr = SessionFileAttribution.analyze(items: partialItems, repoRoot: repo)
        XCTAssertTrue(partialAttr.hasUnresolvedEditTools)
        let candidates = [
            TurnChangedFile(path: "Sources/Dif/Known.swift", statusCode: "M", additions: 1, deletions: 0),
            TurnChangedFile(path: "Sources/Dif/OtherEdited.swift", statusCode: "M", additions: 5, deletions: 2),
        ]
        let preserved = SessionFileAttribution.filterChangedFiles(
            candidates,
            selfAttribution: partialAttr,
            peerExcludedPaths: [],
            hasOverlappingPeerRuns: false
        )
        XCTAssertEqual(preserved.map(\.path), ["Sources/Dif/Known.swift", "Sources/Dif/OtherEdited.swift"])

        // 5. mergeToolCallUpdate preserves previously attached location lines when incremental update drops them.
        let merged = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: "edit_file",
            previousKind: "edit",
            previousInput: "{\"old\":1}\n\(repoCanonical)/Sources/Dif/Preserved.swift",
            incomingTitle: "edit_file",
            incomingInput: "{\"new\":2}"
        )
        XCTAssertTrue(merged.input?.contains("\(repoCanonical)/Sources/Dif/Preserved.swift") ?? false)
    }

    func testStreamingDeltaCoalescerMergesAdjacentTextAndRespectsDiscreteBoundaries() {
        var coalescer = StreamingDeltaCoalescer()
        let threadID = UUID()
        let turnID = UUID()

        XCTAssertTrue(StreamingDeltaCoalescer.isCoalescable(.messageDelta("a")))
        XCTAssertTrue(StreamingDeltaCoalescer.isCoalescable(.thinkingDelta("t")))
        XCTAssertTrue(StreamingDeltaCoalescer.isCoalescable(.toolCallUpdated(id: "1", title: nil, status: .inputStreaming, input: nil, output: "line1")))
        XCTAssertFalse(StreamingDeltaCoalescer.isCoalescable(.toolCallUpdated(id: "1", title: nil, status: .outputAvailable, input: nil, output: "done")))
        XCTAssertFalse(StreamingDeltaCoalescer.isCoalescable(.toolCallStarted(id: "1", title: "run", kind: "execute", input: nil, segmentKey: nil)))

        coalescer.append(threadID: threadID, turnID: turnID, delta: .thinkingDelta("step "))
        coalescer.append(threadID: threadID, turnID: turnID, delta: .thinkingDelta("one"))
        coalescer.append(threadID: threadID, turnID: turnID, delta: .messageDelta("Hello "))
        coalescer.append(threadID: threadID, turnID: turnID, delta: .messageDelta("world"))

        let drained = coalescer.drain()
        XCTAssertTrue(coalescer.isEmpty)
        XCTAssertEqual(drained.count, 2)
        guard case .thinkingDelta(let thought) = drained[0].delta,
              case .messageDelta(let reply) = drained[1].delta else {
            return XCTFail("Expected coalesced thinkingDelta followed by messageDelta")
        }
        XCTAssertEqual(thought, "step one")
        XCTAssertEqual(reply, "Hello world")
    }

    func testOrchestrationEngineIsolatesChangedFilesAcrossSameDirectorySessions() async throws {
        let repoDir = tempRoot.appendingPathComponent("git-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("A.swift", "let a = 1\n", in: repoDir)
        try writeFile("B.swift", "let b = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let driver = DualSessionMockDriver(repoDir: repoDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? driver : nil }
        )

        let threadA = try await engine.execute(.createThread(
            id: nil,
            title: "Session A",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))!
        let threadB = try await engine.execute(.createThread(
            id: nil,
            title: "Session B",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))!

        // Session A Turn 1 edits only A.swift -> toTreeOID is frozen immediately on completion.
        _ = try await engine.execute(.dispatchMessage(threadID: threadA.id, text: "edit A", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: threadA.id)?.isRunning == false }

        // Session B Turn 1 edits only B.swift in the same directory.
        _ = try await engine.execute(.dispatchMessage(threadID: threadB.id, text: "edit B", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: threadB.id)?.isRunning == false }

        // Session A Turn 2 starts & edits A.swift again -> Turn 1 must NOT absorb Session B's B.swift!
        _ = try await engine.execute(.dispatchMessage(threadID: threadA.id, text: "edit A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: threadA.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let finalA = await engine.thread(id: threadA.id)!
        let finalB = await engine.thread(id: threadB.id)!
        XCTAssertEqual(finalA.turns[0].changedFiles.map(\.path), ["A.swift"])
        XCTAssertNotNil(finalA.turns[0].changedFiles.first?.toTreeOID)
        XCTAssertEqual(finalA.turns[1].changedFiles.map(\.path), ["A.swift"])
        XCTAssertEqual(finalB.turns[0].changedFiles.map(\.path), ["B.swift"])

        // No-op turn skips post-turn tree snapshot even when unchanged untracked files already exist.
        try writeFile("notes.tmp", "hello\n", in: repoDir)
        let noopSnap = try await checkpoints.capture(threadID: threadA.id, turnID: UUID(), repoRoot: repoDir)
        let unchangedOutcome = await checkpoints.capturePostTurnSnapshotIfChanged(since: noopSnap)
        if case .unchanged? = unchangedOutcome {
            // Expected
        } else {
            XCTFail("Expected .unchanged when no files were modified since pre-snapshot")
        }

        // Editing an existing untracked file triggers .snapshot instead of .unchanged.
        try writeFile("notes.tmp", "hello updated\n", in: repoDir)
        let changedOutcome = await checkpoints.capturePostTurnSnapshotIfChanged(since: noopSnap)
        if case .snapshot = changedOutcome {
            // Expected
        } else {
            XCTFail("Expected .snapshot when a pre-existing untracked file changed")
        }
    }

    // MARK: - 3. Draft State Persistence Across Restarts

    @MainActor
    func testAgentDraftStatePersistsAndRestoresAcrossRestart() {
        let storageURL = tempRoot.appendingPathComponent("agent-drafts.json", isDirectory: false)
        let storage = AgentDraftStorage(fileURL: storageURL)

        let existingThread = AgentThreadRecord(
            id: UUID(),
            title: "Existing Thread",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: ModelSelection(provider: .agy)
        )
        let draftAttachment = ChatAttachment(
            id: UUID(),
            kind: .file,
            name: "notes.txt",
            path: "/tmp/notes.txt",
            mimeType: "text/plain"
        )

        let vm1 = AgentWorkspaceViewModel()
        vm1.threads = [existingThread]
        vm1.onDraftStateChanged = { state, immediate in
            if immediate {
                storage.saveImmediately(state)
            } else {
                storage.saveImmediately(state)
            }
        }
        vm1.selectRealThread(existingThread.id)
        vm1.draftText = "Unsent work on existing thread"
        vm1.pendingAttachments = [draftAttachment]
        vm1.syncActiveRealThreadUnsentState(for: existingThread.id)

        vm1.beginNewDraft(
            projectID: existingThread.projectID,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: "soul-engineer"
        )
        vm1.draftText = "Brand new unsent draft"
        vm1.syncActiveDraftContent()
        vm1.flushDraftPersistence()

        // Simulate app restart with fresh ViewModel & storage instance.
        let reloadedStorage = AgentDraftStorage(fileURL: storageURL)
        let loadedState = reloadedStorage.load()

        let vm2 = AgentWorkspaceViewModel()
        vm2.threads = [existingThread]
        vm2.restorePersistedDraftState(loadedState)

        XCTAssertEqual(vm2.draftThreads.count, 1)
        XCTAssertEqual(vm2.draftThreads.first?.draftText, "Brand new unsent draft")
        XCTAssertEqual(vm2.activeDraftID, vm2.draftThreads.first?.id)
        XCTAssertEqual(vm2.draftText, "Brand new unsent draft")
        XCTAssertTrue(vm2.hasUnsentInput(for: existingThread.id))

        vm2.selectRealThread(existingThread.id)
        XCTAssertEqual(vm2.draftText, "Unsent work on existing thread")
        XCTAssertEqual(vm2.pendingAttachments, [draftAttachment])
    }

    // MARK: - 4. Session Metadata Copy, Pasteboard, Token Display & Prompt Expansion

    @MainActor
    func testSessionReferenceCopyPasteTokensAndPromptExpansion() throws {
        let threadID = UUID()
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Fix Auth Session",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo-wt",
            providerSessionID: "acp-session-99",
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen")
        )

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        AgentSnapshotClipboard.copySessionID(thread.id, pasteboard: pb)
        XCTAssertEqual(pb.string(forType: .string), threadID.uuidString)

        AgentSnapshotClipboard.copySessionMetadata(thread, pasteboard: pb)
        let sessionData = try XCTUnwrap(pb.data(forType: AgentSnapshotClipboard.sessionReferencePasteboardType))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedRef = try decoder.decode(SessionReference.self, from: sessionData)
        XCTAssertEqual(decodedRef.id, threadID)
        XCTAssertEqual(decodedRef.title, "Fix Auth Session")
        XCTAssertEqual(decodedRef.worktreePath, "/tmp/repo-wt")
        XCTAssertEqual(decodedRef.providerSessionID, "acp-session-99")

        // Clipboard managers drop the custom flavor; the remaining plain-text JSON must still round-trip.
        let plainJSON = try XCTUnwrap(pb.string(forType: .string))
        let recovered = try XCTUnwrap(SessionReferenceCodec.decodeClipboardPayload(plainJSON))
        XCTAssertEqual(recovered, decodedRef)
        XCTAssertNil(SessionReferenceCodec.decodeClipboardPayload("just some prose"))
        XCTAssertNil(SessionReferenceCodec.decodeClipboardPayload("{\"unrelated\": true}"))
        XCTAssertNil(SessionReferenceCodec.decodeClipboardPayload(
            "{\"id\":\"\(threadID.uuidString)\",\"title\":\"x\",\"turns\":[]}"
        ))

        let token = SessionReferenceCodec.encodeToken(decodedRef)
        let rawComposer = "Please inspect \(token) for regressions"
        XCTAssertEqual(
            SessionReferenceCodec.plainDisplayString(from: rawComposer),
            "Please inspect Fix Auth Session for regressions"
        )

        // Prompt envelope keeps UI token in userMessage while expanding full metadata in fullPrompt.
        let extracted = AgentPromptContextEnvelope.extract(from: rawComposer)
        XCTAssertEqual(extracted.userMessage, rawComposer)
        let fullPrompt = try XCTUnwrap(extracted.fullPrompt)
        XCTAssertTrue(fullPrompt.contains("[Referenced Sessions Metadata]"))
        XCTAssertTrue(fullPrompt.contains(threadID.uuidString))
        XCTAssertTrue(fullPrompt.contains("Fix Auth Session"))
        XCTAssertTrue(fullPrompt.contains("/tmp/repo-wt"))
        XCTAssertTrue(fullPrompt.contains("acp-session-99"))

        // Title fallback strips encoded tokens into clean session name.
        XCTAssertEqual(
            ThreadTitleService.inputPrefixFallbackTitle(from: rawComposer, attachmentNames: []),
            "Please inspect Fix Auth Session for regressions"
        )

        // Composer TextView round-trips inline attachment pill + serialized token.
        let tv = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        tv.isRichText = true
        tv.isEditable = true
        tv.setProgrammaticSerializedText(rawComposer)
        XCTAssertEqual(tv.serializedSessionText(), rawComposer)
        let att = tv.textStorage?.attribute(.attachment, at: 15, effectiveRange: nil) as? SessionReferenceTextAttachment
        XCTAssertEqual(att?.reference.id, threadID)
        XCTAssertEqual(att?.reference.title, "Fix Auth Session")

        // Bubble tap targets must sit exactly on the rendered pill, at the same size.
        let pillScale: CGFloat = 13.0 / 12.0
        let targets = SessionReferencePillHitTester.hitTargets(
            in: rawComposer,
            ctFont: SystemFonts.resolveCTFont(family: nil, size: 13, weight: .regular),
            lineSpacing: 2,
            maxWidth: 260,
            pillFontScale: pillScale,
            isDark: false
        )
        XCTAssertEqual(targets.count, 1)
        let target = try XCTUnwrap(targets.first)
        let pillSize = SessionReferencePillRenderer.size(reference: target.reference, fontScale: pillScale)
        XCTAssertEqual(target.rect.width, pillSize.width, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(target.rect.height, pillSize.height - 4)
        XCTAssertEqual(target.reference.id, threadID)
    }

    @MainActor
    func testReviewReportMetadataCopyPasteIntoAnotherSession() throws {
        let projectID = UUID()
        let repoRoot = URL(fileURLWithPath: "/tmp/review-repo")
        let reportURL = URL(fileURLWithPath: "/tmp/reviews/20261202-working-tree.md")
        let conv = AgentConversation(
            projectID: projectID,
            repoRoot: repoRoot,
            kind: .review,
            reviewTarget: .workingTree,
            title: "工作区未提交变更",
            provider: .claude,
            model: "claude-sonnet-4-6",
            toolAccess: .readOnly,
            initialUserPromptDisplay: "工作区未提交变更"
        )
        conv.reportFileURL = reportURL
        conv.remoteSessionID = "review-remote-1"
        conv.reviewScopeTitle = "工作区未提交变更"
        conv.reviewRevisionSummary = "main @ 1a2b3c4"
        conv.reviewPromptName = "安全审查"
        conv.reviewFileCount = 2
        conv.reviewHunkCount = 5
        conv.reviewChangedFiles = ["Sources/Auth.swift", "Sources/API.swift"]

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let copiedRef = AgentSnapshotClipboard.copyReviewReportMetadata(conv, pasteboard: pb)
        XCTAssertTrue(copiedRef.isReviewReport)
        XCTAssertEqual(copiedRef.reportFilePath, reportURL.standardizedFileURL.path)
        XCTAssertEqual(copiedRef.reviewPromptName, "安全审查")

        // Pasteboard holds structured session reference flavor + readable JSON fallback.
        let sessionData = try XCTUnwrap(pb.data(forType: AgentSnapshotClipboard.sessionReferencePasteboardType))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SessionReference.self, from: sessionData)
        XCTAssertEqual(decoded.id, copiedRef.id)
        XCTAssertEqual(decoded.kind, .reviewReport)
        XCTAssertEqual(decoded.title, copiedRef.title)
        XCTAssertEqual(decoded.repoRootPath, copiedRef.repoRootPath)
        XCTAssertEqual(decoded.reportFilePath, reportURL.standardizedFileURL.path)
        XCTAssertEqual(decoded.reviewScope, "工作区未提交变更")
        XCTAssertEqual(decoded.reviewRevision, "main @ 1a2b3c4")
        XCTAssertEqual(decoded.reviewPromptName, "安全审查")
        XCTAssertEqual(decoded.reviewFileCount, 2)
        XCTAssertEqual(decoded.reviewHunkCount, 5)
        XCTAssertEqual(decoded.reviewChangedFiles, ["Sources/Auth.swift", "Sources/API.swift"])
        XCTAssertEqual(decoded.providerSessionID, "review-remote-1")
        let plainJSON = try XCTUnwrap(pb.string(forType: .string))
        XCTAssertTrue(plainJSON.contains("review_report"))
        XCTAssertTrue(plainJSON.contains(reportURL.standardizedFileURL.path))

        // Composer round-trip & prompt context expansion include report file path and reading guidance.
        let token = SessionReferenceCodec.encodeToken(decoded)
        let rawComposer = "请基于 \(token) 修复里面的严重问题"
        let tv = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        tv.isRichText = true
        tv.isEditable = true
        tv.setProgrammaticSerializedText(rawComposer)
        XCTAssertEqual(tv.serializedSessionText(), rawComposer)

        let extracted = AgentPromptContextEnvelope.extract(from: rawComposer)
        let fullPrompt = try XCTUnwrap(extracted.fullPrompt)
        XCTAssertTrue(fullPrompt.contains("[Referenced Sessions Metadata]"))
        XCTAssertTrue(fullPrompt.contains("review_report"))
        XCTAssertTrue(fullPrompt.contains(reportURL.standardizedFileURL.path))
        XCTAssertTrue(fullPrompt.contains("安全审查"))
        XCTAssertTrue(fullPrompt.contains("Sources/Auth.swift"))
        XCTAssertTrue(fullPrompt.contains("Read the Markdown report at `reportFilePath`"))
    }

    // MARK: - 5. Click Worktree Changes Badge -> Open & Navigate to Changes Page

    @MainActor
    func testOpenChangesNavigatesDirectlyToChangesPage() throws {
        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevAgentVisible = store.agentPaneVisible
        let prevLayout = store.settings.agentLayoutMode
        defer {
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.listVisible = prevListVisible
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayout
        }

        let wtURL = tempRoot.appendingPathComponent("wt-feature", isDirectory: true)
        try FileManager.default.createDirectory(at: wtURL, withIntermediateDirectories: true)
        let wt = Project(url: wtURL)
        wt.worktreeOf = UUID()
        let wtProject = wt
        wtProject.status.changes = [
            FileChange(path: "Sources/Foo.swift", kind: .modified),
            FileChange(path: "Sources/Bar.swift", kind: .added),
        ]
        wtProject.tab = .files
        wtProject.selectedChangeID = nil

        store.projects = [wtProject]
        store.selectedProjectID = nil
        store.listVisible = false
        store.settings.agentLayoutMode = .replaceViewer
        store.agentPaneVisible = true

        store.openChanges(for: wtProject)

        XCTAssertEqual(store.selectedProjectID, wtProject.id)
        XCTAssertTrue(store.listVisible)
        XCTAssertEqual(wtProject.tab, .changes)
        XCTAssertTrue(wtProject.hasUserChosenTab)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertEqual(wtProject.selectedChangeID, ChangeRow.fileID("Sources/Foo.swift"))
    }

    // MARK: - 6. Draft Worktree Mode & Base Branch Selection

    @MainActor
    func testDraftWorkspaceModePreservesWorktreeAndSelectsBaseBranch() throws {
        let storageURL = tempRoot.appendingPathComponent("draft-wt-mode.json", isDirectory: false)
        let storage = AgentDraftStorage(fileURL: storageURL)

        let rootID = UUID()
        let wtID = UUID()
        let rootPath = tempRoot.appendingPathComponent("MyDiffCode", isDirectory: true).path
        let wtPath = tempRoot.appendingPathComponent("MyDiffCode-feat", isDirectory: true).path

        let vm = AgentWorkspaceViewModel()
        vm.onDraftStateChanged = { state, _ in
            storage.saveImmediately(state)
        }
        vm.projectsSnapshot = [
            WorkspaceProjectItem(id: rootID, name: "MyDiffCode", branch: "main", path: rootPath),
            WorkspaceProjectItem(
                id: wtID,
                name: "feat",
                branch: "feature/t3-base",
                path: wtPath,
                isWorktree: true,
                parentID: rootID
            ),
        ]

        // Start a new draft in the linked worktree (Current Directory mode).
        vm.beginNewDraft(
            projectID: wtID,
            repoRootPath: rootPath,
            worktreePath: wtPath,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil
        )
        XCTAssertEqual(vm.activeDraft?.worktreePath, wtPath)
        XCTAssertFalse(vm.activeDraft?.createNewWorktree ?? true)
        XCTAssertNil(vm.activeDraft?.baseBranch)
        XCTAssertEqual(vm.branchLabel(forThread: nil), "feature/t3-base")

        // Switch the right-side mode option to New Worktree: worktreePath stays intact and baseBranch captures the selected worktree's branch.
        vm.updateActiveDraftWorkspaceMode(createNewWorktree: true)
        XCTAssertTrue(vm.activeDraft?.createNewWorktree ?? false)
        XCTAssertEqual(vm.activeDraft?.worktreePath, wtPath)
        XCTAssertEqual(vm.activeDraft?.baseBranch, "feature/t3-base")
        XCTAssertTrue((vm.branchLabel(forThread: nil) ?? "").contains("feature/t3-base"))

        // Changing base branch updates only draft.baseBranch without clearing worktreePath.
        vm.updateActiveDraftBaseBranch("release/2.0")
        vm.draftText = "Implement from release/2.0"
        vm.syncActiveDraftContent()
        vm.flushDraftPersistence()

        XCTAssertEqual(vm.activeDraft?.baseBranch, "release/2.0")
        XCTAssertEqual(vm.activeDraft?.worktreePath, wtPath)

        // Reload from disk and verify baseBranch survived persistence.
        let reloaded = AgentWorkspaceViewModel()
        reloaded.restorePersistedDraftState(AgentDraftStorage(fileURL: storageURL).load())
        XCTAssertEqual(reloaded.activeDraft?.createNewWorktree, true)
        XCTAssertEqual(reloaded.activeDraft?.worktreePath, wtPath)
        XCTAssertEqual(reloaded.activeDraft?.baseBranch, "release/2.0")

        // Switching back to Current Directory clears baseBranch while keeping the selected worktree.
        reloaded.updateActiveDraftWorkspaceMode(createNewWorktree: false)
        XCTAssertFalse(reloaded.activeDraft?.createNewWorktree ?? true)
        XCTAssertEqual(reloaded.activeDraft?.worktreePath, wtPath)
        XCTAssertNil(reloaded.activeDraft?.baseBranch)
    }

    func testDraftThreadDecodesLegacyPayloadWithoutBaseBranch() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "projectID": "22222222-2222-2222-2222-222222222222",
          "repoRootPath": "/tmp/repo",
          "worktreePath": "/tmp/repo-wt",
          "createNewWorktree": true,
          "draftText": "legacy draft",
          "pendingAttachments": [],
          "modelSelection": { "provider": "agy", "options": [] },
          "runtimeMode": "fullAccess",
          "interactionMode": "default",
          "createdAt": "2026-01-01T00:00:00Z",
          "updatedAt": "2026-01-01T00:00:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AgentDraftThread.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.createNewWorktree)
        XCTAssertEqual(decoded.worktreePath, "/tmp/repo-wt")
        XCTAssertNil(decoded.baseBranch)
    }

    func testAddWorktreeFromSelectedBranchCreatesFromBaseRefInsteadOfMainHead() async throws {
        let mainRepo = tempRoot.appendingPathComponent("main-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRepo, withIntermediateDirectories: true)
        try runGit(["init", "-b", "main"], in: mainRepo)
        try writeFile("README.md", "main v1\n", in: mainRepo)
        try runGit(["add", "."], in: mainRepo)
        try runGit(["commit", "-m", "main initial"], in: mainRepo)

        // Create a linked worktree on a separate branch with an extra commit.
        let sourceWorktree = tempRoot.appendingPathComponent("source-wt", isDirectory: true)
        try await Git.addWorktree(in: mainRepo, at: sourceWorktree, branch: "feature/selected-base", createBranch: true)
        try writeFile("FEATURE.txt", "from feature\n", in: sourceWorktree)
        try runGit(["add", "."], in: sourceWorktree)
        try runGit(["commit", "-m", "feature commit"], in: sourceWorktree)

        let mainHead = try await Git.runString(["rev-parse", "HEAD"], in: mainRepo)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let featureHead = try await Git.runString(["rev-parse", "HEAD"], in: sourceWorktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotEqual(mainHead, featureHead)

        // Create a new worktree based on `feature/selected-base` even though `feature/selected-base` is checked out in `sourceWorktree`.
        let newWorktree = tempRoot.appendingPathComponent("new-wt", isDirectory: true)
        try await Git.addWorktree(
            in: mainRepo,
            at: newWorktree,
            branch: "agent-wt-derived",
            createBranch: true,
            baseRef: "feature/selected-base"
        )

        let newHead = try await Git.runString(["rev-parse", "HEAD"], in: newWorktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(newHead, featureHead)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newWorktree.appendingPathComponent("FEATURE.txt").path))
    }

    // MARK: - Helpers

    private func writeFile(_ relPath: String, _ content: String, in dir: URL) throws {
        let url = dir.appendingPathComponent(relPath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func runGit(_ arguments: [String], in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = [
            "-c", "user.name=Dif Tests",
            "-c", "user.email=tests@example.invalid",
            "-c", "commit.gpgsign=false",
        ] + arguments
        process.currentDirectoryURL = dir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for condition")
    }

    @MainActor
    func testSettingsIncrementalSaveIconMigrationAndSecretStorage() throws {
        final class MockSecretBackend: SettingsSecretBackend, @unchecked Sendable {
            private let lock = NSLock()
            var secrets: [String: String] = [:]
            var allowWrites = true

            func readSecret(account: String) -> String? {
                lock.lock()
                defer { lock.unlock() }
                return secrets[account]
            }

            func writeSecret(_ secret: String, account: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard allowWrites else { return false }
                secrets[account] = secret
                return true
            }

            func deleteSecret(account: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                secrets.removeValue(forKey: account)
                return true
            }
        }

        let suiteName = "dif.settings.incremental.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let iconDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-icon-migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: iconDir) }

        let repoPath = "/tmp/fake-repo-\(UUID().uuidString)"
        let iconBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        defaults.set([repoPath: iconBytes.base64EncodedString()], forKey: "projectCustomIcons")

        var legacyRelay = RelayConfiguration(isEnabled: true)
        legacyRelay.environmentCredential = "legacy-relay-secret"
        let relayJSON = String(data: try JSONEncoder().encode(legacyRelay), encoding: .utf8)!
        defaults.set(relayJSON, forKey: "relayConfigJSON")

        let backend = MockSecretBackend()
        let settings = Settings(defaults: defaults, iconDirectory: iconDir, secretBackend: backend)

        // 1. Legacy base64 icon migrated out of UserDefaults onto disk.
        XCTAssertNil(defaults.object(forKey: "projectCustomIcons"))
        XCTAssertEqual(settings.projectCustomIconData(forRepoPath: repoPath), iconBytes)

        // 2. Legacy relay secret migrated to secret backend and stripped from UserDefaults plist.
        XCTAssertEqual(settings.relayConfiguration.environmentCredential, "legacy-relay-secret")
        XCTAssertFalse((defaults.string(forKey: "relayConfigJSON") ?? "").contains("legacy-relay-secret"))

        // 3. Unchanged save writes 0 keys; single property mutation writes only that key.
        settings.save()
        XCTAssertEqual(settings.lastSaveWrittenKeys, [])

        settings.vimMode.toggle()
        settings.save()
        XCTAssertEqual(settings.lastSaveWrittenKeys, ["vimMode"])

        // 4. Reload restores icon & secret transparently.
        let reloaded = Settings(defaults: defaults, iconDirectory: iconDir, secretBackend: backend)
        XCTAssertEqual(reloaded.projectCustomIconData(forRepoPath: repoPath), iconBytes)
        XCTAssertEqual(reloaded.relayConfiguration.environmentCredential, "legacy-relay-secret")

        // 5. LocalFileSecretBackend persists secrets in a private 0600 JSON file without Keychain.
        let secretFile = iconDir.appendingPathComponent("settings-secrets.json", isDirectory: false)
        let localBackend = LocalFileSecretBackend(fileURL: secretFile)
        XCTAssertTrue(localBackend.writeSecret("local-relay-secret", account: "relay.environmentCredential"))
        let localMode = ((try FileManager.default.attributesOfItem(atPath: secretFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(localMode, 0o600)
        let reloadedLocalBackend = LocalFileSecretBackend(fileURL: secretFile)
        XCTAssertEqual(reloadedLocalBackend.readSecret(account: "relay.environmentCredential"), "local-relay-secret")
        XCTAssertTrue(reloadedLocalBackend.deleteSecret(account: "relay.environmentCredential"))
        XCTAssertNil(reloadedLocalBackend.readSecret(account: "relay.environmentCredential"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretFile.path))
    }

    func testApplyDeltaDeduplicatesToolCallsAndSynthesizesMissingStarts() {
        var turn = AgentTurnRecord(userMessage: "test")
        AppStore.applyDelta(.thinkingDelta("hmm"), to: &turn)
        AppStore.applyDelta(.toolCallStarted(id: "t1", title: "run_cmd", kind: "bash", input: "ls", segmentKey: "s1"), to: &turn)
        AppStore.applyDelta(.toolCallStarted(id: "t1", title: "run_cmd_v2", kind: "bash", input: "ls -la", segmentKey: "s1"), to: &turn)

        let t1Items = turn.items.filter {
            if case .toolCall(let id, _, _, _, _, _, _, _) = $0.kind { return id == "t1" }
            return false
        }
        XCTAssertEqual(t1Items.count, 1)

        // Updating a tool call without a prior started delta synthesizes a card instead of dropping it.
        AppStore.applyDelta(.toolCallUpdated(id: "t2", title: "read_file", status: .outputAvailable, input: "a.swift", output: "ok"), to: &turn)
        let t2Items = turn.items.filter {
            if case .toolCall(let id, _, _, _, _, _, _, _) = $0.kind { return id == "t2" }
            return false
        }
        XCTAssertEqual(t2Items.count, 1)
    }

    @MainActor
    func testRestoreComposerDraftAfterRollbackRespectsSelectedThread() {
        let store = AppStore.shared
        let prevThreads = store.agentWorkspace.threads
        let prevSelected = store.agentWorkspace.selectedThreadID
        let prevDraftText = store.agentWorkspace.draftText
        let prevAttachments = store.agentWorkspace.pendingAttachments
        let prevUnsent = store.agentWorkspace.unsentComposerByThreadID
        let prevUnsentIDs = store.agentWorkspace.threadIDsWithUnsentInput
        defer {
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.selectedThreadID = prevSelected
            store.agentWorkspace.draftText = prevDraftText
            store.agentWorkspace.pendingAttachments = prevAttachments
            store.agentWorkspace.unsentComposerByThreadID = prevUnsent
            store.agentWorkspace.threadIDsWithUnsentInput = prevUnsentIDs
        }

        let threadA = UUID()
        let threadB = UUID()
        store.agentWorkspace.activeDraftID = nil
        store.agentWorkspace.selectedThreadID = threadB
        store.agentWorkspace.draftText = "keep-thread-B-input"
        store.agentWorkspace.pendingAttachments = []

        store.restoreComposerDraftAfterRollback((text: "rolled-back-A", attachments: []), threadID: threadA)
        // Must NOT overwrite active thread B's composer.
        XCTAssertEqual(store.agentWorkspace.draftText, "keep-thread-B-input")
        XCTAssertEqual(store.agentWorkspace.unsentComposerByThreadID[threadA]?.text, "rolled-back-A")
    }

    @MainActor
    func testTaskStepsBottomInsetStateTracksSameThreadTransitionsOnly() {
        let threadA = UUID()
        let threadB = UUID()
        let threadC = UUID()
        var state = AgentTaskStepsBottomInsetState()

        state.syncThread(threadA)
        XCTAssertEqual(state.animationToken, 0)

        // Task bar appears on threadA -> animated.
        state.updateHeight(34, threadID: threadA)
        XCTAssertEqual(state.height, 34)
        XCTAssertEqual(state.animationToken, 1)

        // Sub-threshold jitter (<= 0.5pt) is ignored without bumping token.
        state.updateHeight(34.4, threadID: threadA)
        XCTAssertEqual(state.height, 34)
        XCTAssertEqual(state.animationToken, 1)

        // Task bar expands on threadA -> animated.
        state.updateHeight(180, threadID: threadA)
        XCTAssertEqual(state.height, 180)
        XCTAssertEqual(state.animationToken, 2)

        // Real UI switch order: `syncThread(threadB)` fires before `updateHeight(0, threadID: threadB)`.
        // Must snap to 0 without triggering animation on threadB, while preserving threadA's token.
        state.syncThread(threadB)
        XCTAssertEqual(state.animationToken, 0)
        state.updateHeight(0, threadID: threadB)
        XCTAssertEqual(state.height, 0)
        XCTAssertEqual(state.animationToken, 0)

        // Switching from a 0-height threadB to threadC, then growing on threadC -> animates threadC.
        state.syncThread(threadC)
        state.updateHeight(42, threadID: threadC)
        XCTAssertEqual(state.height, 42)
        XCTAssertEqual(state.animationToken, 1)

        // Negative heights clamp cleanly to 0 on the same thread.
        state.updateHeight(-12, threadID: threadC)
        XCTAssertEqual(state.height, 0)
        XCTAssertEqual(state.animationToken, 2)

        // Switching back to threadA restores threadA's isolated token.
        state.syncThread(threadA)
        XCTAssertEqual(state.animationToken, 2)

        // Nil thread token stays isolated from UUID threads.
        state.updateHeight(50, threadID: nil)
        XCTAssertEqual(state.animationToken, 0)
        state.updateHeight(90, threadID: nil)
        XCTAssertEqual(state.animationToken, 1)
    }

    func testSessionFileAttributionReadOnlyToolClassification() {
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: "read", title: "read_file"))
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: "  READ  ", title: " read_file "))
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: "search", title: "grep_search"))
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "view_file"))
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "read_file Sources/A.swift"))
        XCTAssertTrue(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "grep_search: pattern"))
        // Safety priority & shell-operator rejections:
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: "read", title: "edit_file"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: "edit", title: "edit_file"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: "bash", title: "run_command"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "custom_mcp_tool"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "read_file_and_modify"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "ls -la > out.txt"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "grep -rl foo | xargs sed -i '' s/a/b/"))
        XCTAssertFalse(SessionFileAttribution.isKnownReadOnlyTool(kind: nil, title: "Read and edit Config.swift"))
    }

    func testSessionFileAttributionKeepsOpaqueCompletedSubagentWorkWhenMainEdited() {
        let repoRoot = URL(fileURLWithPath: "/tmp/repo-\(UUID().uuidString)", isDirectory: true)
        let childID = UUID()
        let subTurn = AgentTurnRecord(userMessage: "subtask", items: [
            AgentTurnItem(kind: .markdown(text: "Updated Sub.swift silently")),
        ], assistantMarkdown: "Updated Sub.swift silently", status: .completed)
        let childThread = AgentThreadRecord(
            id: childID,
            title: "Opaque Subagent",
            origin: .subagent,
            turns: [subTurn],
            isRunning: false
        )
        let mainItems: [AgentTurnItem] = [
            AgentTurnItem(kind: .toolCall(
                id: "m1",
                title: "edit_file",
                kind: "edit",
                input: "{\"TargetFile\":\"\(repoRoot.appendingPathComponent("Main.swift").path)\"}",
                output: "ok",
                status: .outputAvailable,
                segmentKey: "edit",
                durationMs: nil
            )),
            AgentTurnItem(kind: .subagent(
                id: "sub-1",
                title: "Opaque Subagent",
                role: "worker",
                agentType: "worker",
                modelID: nil,
                status: .completed,
                prompt: nil,
                resultText: "done",
                errorMessage: nil,
                childThreadID: childID,
                childSessionID: nil,
                usage: nil,
                durationMs: nil
            )),
        ]
        let attribution = SessionFileAttribution.analyze(
            items: mainItems,
            childThreads: [childThread],
            repoRoot: repoRoot
        )
        XCTAssertTrue(attribution.hasUnresolvedEditTools)
        let filtered = SessionFileAttribution.filterChangedFiles(
            [
                TurnChangedFile(path: "Main.swift", statusCode: "M"),
                TurnChangedFile(path: "Sub.swift", statusCode: "M"),
            ],
            selfAttribution: attribution,
            peerExcludedPaths: [],
            hasOverlappingPeerRuns: false
        )
        XCTAssertEqual(Set(filtered.map(\.path)), Set(["Main.swift", "Sub.swift"]))
    }

    func testOrchestrationEngineLiveChangedFilesAggregatesMainAndSubagentDuringActiveTurn() async throws {
        let repoDir = tempRoot.appendingPathComponent("live-changed-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("live-threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("live-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("Main.swift", "let m = 1\n", in: repoDir)
        try writeFile("Sub.swift", "let s = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let driver = LiveStreamingMockDriver(repoDir: repoDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? driver : nil }
        )

        let thread = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Live Changed Files",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        defer {
            driver.session?.releaseSubagentEdit()
            driver.session?.releaseCompletion()
        }

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "edit main and subagent",
            attachments: [],
            mode: .startImmediately
        ))

        // While the turn is STILL running, main agent edit appears in `changedFiles` with nil `toTreeOID`.
        try await waitUntil(timeoutSeconds: 3.0) {
            guard let current = await engine.thread(id: thread.id),
                  current.isRunning,
                  let files = current.turns.first?.changedFiles else { return false }
            return files.map(\.path) == ["Main.swift"] && files.first?.toTreeOID == nil
        }

        // Advance mock session to emit subagent edit while turn is STILL running.
        driver.session?.releaseSubagentEdit()
        try await waitUntil(timeoutSeconds: 3.0) {
            guard let current = await engine.thread(id: thread.id),
                  current.isRunning,
                  let files = current.turns.first?.changedFiles else { return false }
            return Set(files.map(\.path)) == Set(["Main.swift", "Sub.swift"])
                && files.allSatisfy { $0.toTreeOID == nil }
        }

        // Finish turn -> `toTreeOID` gets frozen cleanly.
        driver.session?.releaseCompletion()
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: thread.id)?.isRunning == false
        }
        let finished = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(Set(finished.turns[0].changedFiles.map(\.path)), Set(["Main.swift", "Sub.swift"]))
        XCTAssertTrue(finished.turns[0].changedFiles.allSatisfy { $0.toTreeOID != nil })
    }

    func testOrchestrationEngineLiveChangedFilesSkipsReadOnlyAndHandlesSnapshotAndTurnIsolation() async throws {
        let repoDir = tempRoot.appendingPathComponent("live-snapshot-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("live-snapshot-threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("live-snapshot-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("Turn1Sub.swift", "let t1 = 1\n", in: repoDir)
        try writeFile("Snap.swift", "let sn = 1\n", in: repoDir)
        try writeFile("Turn2Main.swift", "let t2 = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let driver = SnapshotAndMultiTurnMockDriver(repoDir: repoDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? driver : nil }
        )

        let thread = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Snapshot & Isolation",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        // Turn 1: non-terminal subagent snapshot with completed edit triggers live refresh,
        // while read-only tool alone does not pull in unedited files.
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "turn1",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: thread.id)?.isRunning == false
        }
        let afterTurn1 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(Set(afterTurn1.turns[0].changedFiles.map(\.path)), Set(["Turn1Sub.swift", "Snap.swift"]))

        // Touch Turn 1's subagent child thread updatedAt so Turn 2 would have picked it up under timestamp-only filtering.
        let allEntries = await store.indexEntries(includeArchived: true)
        for entry in allEntries where entry.origin == .subagent {
            _ = try? await store.mutate(id: entry.id) { rec in
                rec.title = "Renamed Turn 1 Subagent"
                rec.updatedAt = Date().addingTimeInterval(1)
            }
        }
        try await Task.sleep(for: .milliseconds(30))

        // Turn 2: edits only Turn2Main.swift; must not attribute Turn 1 subagent files if Turn 2 only edited Turn2Main.swift.
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "turn2",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil(timeoutSeconds: 3.0) {
            let t = await engine.thread(id: thread.id)
            return t?.turns.count == 2 && t?.isRunning == false
        }
        let afterTurn2 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(afterTurn2.turns[1].changedFiles.map(\.path), ["Turn2Main.swift"])
    }

    func testSessionFileAttributionExemptsReadOnlyControlShellCommands() {
        let repo = tempRoot.appendingPathComponent("attr-shell-control", isDirectory: true)
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(
            input: "dif session show 0D860091-45E4-431D-A5BE-4178D962992B"
        ))
        let sendWithHeredoc = """
        PROMPT=$(cat <<'EOF'
        请核实 `go.mod` 并执行 `git diff > /tmp/check` 测试
        EOF
        )
        dif session send 0D860091-45E4-431D-A5BE-4178D962992B --wait "$PROMPT"
        """
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(input: sendWithHeredoc))
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(
            input: "git -C /tmp/repo status -sb && git diff --stat && git log -n 3"
        ))
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(
            input: "git -c core.quotepath=false status"
        ))
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(
            input: "zsh -lc \"cd /tmp/repo && export FOO=bar && git diff --stat\""
        ))
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(
            input: "git \\\n diff \\\n --stat"
        ))

        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "go get example.com/pkg@v1.2.3"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "git diff --output=patch.diff"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "echo hi > out.txt"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "dif session show $(touch pwn)"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "git -c diff.external=evil diff"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "git grep -O vim foo"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "git diff --exec evil"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "./scripts/dif session show 123"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "./dif status"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "bash -c \"git status && bash -c 'git log'\""))

        let readOnlyTurn = SessionFileAttribution.analyze(
            items: [
                AgentTurnItem(kind: .toolCall(
                    id: "dif-send",
                    title: "发送消息",
                    kind: "execute",
                    input: sendWithHeredoc,
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "execute",
                    durationMs: 10
                )),
                AgentTurnItem(kind: .toolCall(
                    id: "git-diff",
                    title: "查看改动",
                    kind: "execute",
                    input: "git status -s && git diff --stat",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "execute",
                    durationMs: 10
                )),
            ],
            repoRoot: repo
        )
        XCTAssertFalse(readOnlyTurn.hasShellCommands)
        XCTAssertTrue(readOnlyTurn.editedPaths.isEmpty)

        // Pure-text CLI-spawned child session (zero tool calls) does NOT set `hasUnresolvedEditTools` on parent.
        let pureQAChild = AgentThreadRecord(
            id: UUID(),
            title: "CLI QA Child",
            origin: .chat,
            repoRootPath: repo.path,
            worktreePath: repo.path,
            turns: [AgentTurnRecord(id: UUID(), userMessage: "explain", assistantMarkdown: "done", status: .completed)],
            spawnedByThreadID: UUID()
        )
        let parentEditAttr = SessionFileAttribution.analyze(
            items: [
                AgentTurnItem(kind: .toolCall(
                    id: "parent-edit",
                    title: "edit_file",
                    kind: "edit",
                    input: "{\"TargetFile\":\"\(repo.appendingPathComponent("Main.swift").path)\"}",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "edit",
                    durationMs: 10
                )),
            ],
            childThreads: [pureQAChild],
            repoRoot: repo
        )
        XCTAssertFalse(parentEditAttr.hasUnresolvedEditTools)
        XCTAssertEqual(parentEditAttr.editedPaths, ["Main.swift"])

        let leftover = [TurnChangedFile(path: "go.mod", statusCode: "M", additions: 1, deletions: 1)]
        XCTAssertTrue(
            SessionFileAttribution.filterChangedFiles(
                leftover,
                selfAttribution: readOnlyTurn,
                peerExcludedPaths: ["Main.swift"],
                hasOverlappingPeerRuns: true
            ).isEmpty
        )
    }

    func testCrossSessionMessageDoesNotStealChangesAndSpawnedChildAggregatesToParent() async throws {
        let repoDir = tempRoot.appendingPathComponent("cross-session-repo", isDirectory: true)
        let otherRepoDir = tempRoot.appendingPathComponent("cross-session-other-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("cross-session-threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("cross-session-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherRepoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("Main.swift", "let m = 1\n", in: repoDir)
        try writeFile("go.mod", "module demo\n", in: repoDir)
        try writeFile("go.sum", "h1:old\n", in: repoDir)
        try writeFile("ChildEdit.swift", "let ce = 1\n", in: repoDir)
        try writeFile("ChildShell.swift", "let cs = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        try runGit(["init", "-q", "-b", "main"], in: otherRepoDir)
        try writeFile("OtherRepo.swift", "let o = 1\n", in: otherRepoDir)
        try runGit(["add", "-A"], in: otherRepoDir)
        try runGit(["commit", "-q", "-m", "init"], in: otherRepoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let reviewReadySignal = AsyncStream<Void>.makeStream()
        let coordinatorSignal = AsyncStream<Void>.makeStream()
        let parentReadySignal = AsyncStream<Void>.makeStream()
        let childDoneSignal = AsyncStream<Void>.makeStream()
        let driver = CrossSessionTestDriver { prompt, onDelta in
            if prompt.hasPrefix("review-wait") {
                onDelta(.toolCallStarted(
                    id: "rev-send",
                    title: "向目标会话发送审查问题并等待修复",
                    kind: "execute",
                    input: "PROMPT=$(cat <<'EOF'\n请修复\nEOF\n)\ndif session send target --wait \"$PROMPT\"",
                    segmentKey: "execute"
                ))
                reviewReadySignal.continuation.yield()
                for await _ in coordinatorSignal.stream { break }
                onDelta(.toolCallUpdated(id: "rev-send", title: nil, status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.toolCallStarted(
                    id: "rev-diff",
                    title: "查看最新改动",
                    kind: "execute",
                    input: "git status -s && git diff --stat",
                    segmentKey: "execute"
                ))
                onDelta(.toolCallUpdated(id: "rev-diff", title: nil, status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            } else if prompt == "fix-target" {
                let mainURL = repoDir.appendingPathComponent("Main.swift")
                let modURL = repoDir.appendingPathComponent("go.mod")
                let sumURL = repoDir.appendingPathComponent("go.sum")
                try Data("let m = 2\n".utf8).write(to: mainURL)
                try Data("module demo v2\n".utf8).write(to: modURL)
                try Data("h1:new\n".utf8).write(to: sumURL)
                onDelta(.toolCallStarted(
                    id: "target-edit",
                    title: "edit_file",
                    kind: "edit",
                    input: "{\"TargetFile\":\"\(mainURL.path)\"}",
                    segmentKey: "edit"
                ))
                onDelta(.toolCallUpdated(id: "target-edit", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.toolCallStarted(
                    id: "target-shell",
                    title: "升级依赖",
                    kind: "execute",
                    input: "go get example.com/splib@latest",
                    segmentKey: "execute"
                ))
                onDelta(.toolCallUpdated(id: "target-shell", title: "升级依赖", status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            } else if prompt == "parent-wait" {
                onDelta(.toolCallStarted(
                    id: "parent-spawn",
                    title: "创建并等待子会话",
                    kind: "execute",
                    input: "dif session spawn --wait",
                    segmentKey: "execute"
                ))
                parentReadySignal.continuation.yield()
                for await _ in childDoneSignal.stream { break }
                onDelta(.toolCallUpdated(id: "parent-spawn", title: nil, status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            } else if prompt == "child-work" {
                let ceURL = repoDir.appendingPathComponent("ChildEdit.swift")
                let csURL = repoDir.appendingPathComponent("ChildShell.swift")
                try Data("let ce = 2\n".utf8).write(to: ceURL)
                try Data("let cs = 2\n".utf8).write(to: csURL)
                onDelta(.toolCallStarted(
                    id: "child-edit",
                    title: "edit_file",
                    kind: "edit",
                    input: "{\"TargetFile\":\"\(ceURL.path)\"}",
                    segmentKey: "edit"
                ))
                onDelta(.toolCallUpdated(id: "child-edit", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.toolCallStarted(
                    id: "child-shell",
                    title: "生成代码",
                    kind: "execute",
                    input: "gofmt -w ChildShell.swift",
                    segmentKey: "execute"
                ))
                onDelta(.toolCallUpdated(id: "child-shell", title: "生成代码", status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            } else if prompt == "other-repo-child" {
                let otherURL = otherRepoDir.appendingPathComponent("OtherRepo.swift")
                try Data("let o = 2\n".utf8).write(to: otherURL)
                onDelta(.toolCallStarted(
                    id: "other-edit",
                    title: "edit_file",
                    kind: "edit",
                    input: "{\"TargetFile\":\"\(otherURL.path)\"}",
                    segmentKey: "edit"
                ))
                onDelta(.toolCallUpdated(id: "other-edit", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))
                onDelta(.turnCompleted(stopReason: "end_turn"))
            }
        }
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? driver : nil }
        )

        // Scenario 1: Review session messages an existing standalone chat session.
        let existingChat = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Existing Chat",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        let reviewSession = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Review Session",
            origin: .review,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(
            threadID: reviewSession.id,
            text: "review-wait",
            attachments: [],
            mode: .startImmediately
        ))
        for await _ in reviewReadySignal.stream { break }

        _ = try await engine.execute(.dispatchMessage(
            threadID: existingChat.id,
            text: "fix-target",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: existingChat.id)?.isRunning == false
        }
        coordinatorSignal.continuation.yield()
        coordinatorSignal.continuation.finish()
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: reviewSession.id)?.isRunning == false
        }

        let finalExisting = try XCTUnwrap(await engine.thread(id: existingChat.id))
        let finalReview = try XCTUnwrap(await engine.thread(id: reviewSession.id))
        XCTAssertEqual(
            Set(finalExisting.turns[0].changedFiles.map(\.path)),
            Set(["Main.swift", "go.mod", "go.sum"])
        )
        XCTAssertTrue(finalReview.turns[0].changedFiles.isEmpty)
        XCTAssertEqual(finalReview.turns[0].rawSnapshotChangedPaths, [])

        let commitCtx = await engine.hunkCommitPlanningContext(threadID: existingChat.id, repoURL: repoDir)
        XCTAssertFalse(commitCtx.peerThreads.contains(where: { $0.id == reviewSession.id }))

        // Scenario 1b: When a review session directly edits a file itself, that edit stays attributed to the review session.
        let selfEditedReview = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Self-Editing Review",
            origin: .review,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(
            threadID: selfEditedReview.id,
            text: "fix-target",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: selfEditedReview.id)?.isRunning == false
        }
        let finalSelfEditedReview = try XCTUnwrap(await engine.thread(id: selfEditedReview.id))
        XCTAssertEqual(
            Set(finalSelfEditedReview.turns[0].changedFiles.map(\.path)),
            Set(["Main.swift", "go.mod", "go.sum"])
        )

        // Scenario 2: Parent session creates a child session (`spawnedByThreadID`) plus a cross-repo child.
        let parentThread = try XCTUnwrap(await engine.execute(.createThread(
            id: nil,
            title: "Parent",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        let childThread = try await engine.createSpawnedChildThread(
            title: "Spawned Child",
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            spawnedByThreadID: parentThread.id
        )
        let crossRepoChild = try await engine.createSpawnedChildThread(
            title: "Cross-Repo Child",
            projectID: nil,
            repoRootPath: otherRepoDir.path,
            worktreePath: otherRepoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            spawnedByThreadID: parentThread.id
        )

        _ = try await engine.execute(.dispatchMessage(
            threadID: parentThread.id,
            text: "parent-wait",
            attachments: [],
            mode: .startImmediately
        ))
        for await _ in parentReadySignal.stream { break }

        _ = try await engine.execute(.dispatchMessage(
            threadID: childThread.id,
            text: "child-work",
            attachments: [],
            mode: .startImmediately
        ))
        _ = try await engine.execute(.dispatchMessage(
            threadID: crossRepoChild.id,
            text: "other-repo-child",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil(timeoutSeconds: 3.0) {
            let done1 = await engine.thread(id: childThread.id)?.isRunning == false
            let done2 = await engine.thread(id: crossRepoChild.id)?.isRunning == false
            return done1 && done2
        }
        childDoneSignal.continuation.yield()
        childDoneSignal.continuation.finish()
        try await waitUntil(timeoutSeconds: 3.0) {
            await engine.thread(id: parentThread.id)?.isRunning == false
        }

        let finalParent = try XCTUnwrap(await engine.thread(id: parentThread.id))
        let finalChild = try XCTUnwrap(await engine.thread(id: childThread.id))
        XCTAssertEqual(
            Set(finalChild.turns[0].changedFiles.map(\.path)),
            Set(["ChildEdit.swift", "ChildShell.swift"])
        )
        XCTAssertEqual(
            Set(finalParent.turns[0].changedFiles.map(\.path)),
            Set(["ChildEdit.swift", "ChildShell.swift"])
        )
        let parentCtx = await engine.hunkCommitPlanningContext(threadID: parentThread.id, repoURL: repoDir)
        XCTAssertTrue(parentCtx.childThreads.contains(where: { $0.id == childThread.id }))
        XCTAssertFalse(parentCtx.childThreads.contains(where: { $0.id == crossRepoChild.id }))
        XCTAssertFalse(parentCtx.peerThreads.contains(where: { $0.id == childThread.id }))
    }

    func testHunkCommitPlanningContextPreservesPeerChildrenAndReviewShellOrQuotaBoundaries() async throws {
        let repoDir = tempRoot.appendingPathComponent("peer-quota-repo", isDirectory: true)
        let otherRepoDir = tempRoot.appendingPathComponent("peer-other-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("peer-quota-threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("peer-quota-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherRepoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("Target.swift", "let t = 1\n", in: repoDir)
        try writeFile("PeerEdit.swift", "let p = 1\n", in: repoDir)
        try writeFile("OrphanChild.swift", "let oc = 1\n", in: repoDir)
        try writeFile("ReviewShell.swift", "let rs = 1\n", in: repoDir)
        try writeFile("GrandChild.swift", "let gc = 1\n", in: repoDir)
        try writeFile("StaleChildTurn.swift", "let sc = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { _ in nil }
        )

        let now = Date()
        let targetID = UUID()
        let targetThread = AgentThreadRecord(
            id: targetID,
            title: "Target",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "target",
                status: .completed,
                startedAt: now.addingTimeInterval(-20),
                finishedAt: now.addingTimeInterval(-10),
                changedFiles: [TurnChangedFile(path: "Target.swift", statusCode: "M", additions: 1, deletions: 1)]
            )],
            updatedAt: now
        )
        try await store.save(targetThread)

        // 26 newer no-edit `.review` threads must NOT exhaust the 24-peer quota.
        for i in 0..<26 {
            let emptyReview = AgentThreadRecord(
                id: UUID(),
                title: "Empty Review \(i)",
                origin: .review,
                repoRootPath: repoDir.path,
                worktreePath: repoDir.path,
                turns: [AgentTurnRecord(
                    id: UUID(),
                    userMessage: "review",
                    items: [AgentTurnItem(kind: .toolCall(
                        id: "r-\(i)",
                        title: "dif",
                        kind: "execute",
                        input: "dif session show \(targetID.uuidString)",
                        output: "ok",
                        status: .outputAvailable,
                        segmentKey: "execute",
                        durationMs: 5
                    ))],
                    status: .completed,
                    startedAt: now.addingTimeInterval(-18),
                    finishedAt: now.addingTimeInterval(-15)
                )],
                updatedAt: now.addingTimeInterval(Double(i + 1))
            )
            try await store.save(emptyReview)
        }

        // An older real `.chat` peer must still survive into `peerThreads`.
        let realChatPeer = AgentThreadRecord(
            id: UUID(),
            title: "Real Chat Peer",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "peer edit",
                status: .completed,
                startedAt: now.addingTimeInterval(-16),
                finishedAt: now.addingTimeInterval(-12),
                changedFiles: [TurnChangedFile(path: "PeerEdit.swift", statusCode: "M", additions: 1, deletions: 1)]
            )],
            updatedAt: now.addingTimeInterval(-5)
        )
        try await store.save(realChatPeer)

        // A `.review` thread that mutated files via shell (`sed -i`) MUST remain visible as a peer.
        let shellReviewPeer = AgentThreadRecord(
            id: UUID(),
            title: "Shell-Editing Review",
            origin: .review,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "sed fix",
                items: [AgentTurnItem(kind: .toolCall(
                    id: "rev-sed",
                    title: "sed",
                    kind: "execute",
                    input: "sed -i '' 's/1/2/' ReviewShell.swift",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "execute",
                    durationMs: 5
                ))],
                status: .completed,
                startedAt: now.addingTimeInterval(-16),
                finishedAt: now.addingTimeInterval(-12)
            )],
            updatedAt: now.addingTimeInterval(-4)
        )
        try await store.save(shellReviewPeer)

        // CLI child whose parent lives in `otherRepoDir` MUST remain an independent peer in `repoDir`.
        let crossRepoParent = AgentThreadRecord(
            id: UUID(),
            title: "Cross-Repo Parent",
            origin: .chat,
            repoRootPath: otherRepoDir.path,
            worktreePath: otherRepoDir.path,
            turns: [],
            updatedAt: now.addingTimeInterval(-3)
        )
        let sameRepoChildOfOtherParent = AgentThreadRecord(
            id: UUID(),
            title: "Orphaned CLI Child",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "edit orphan",
                status: .completed,
                startedAt: now.addingTimeInterval(-15),
                finishedAt: now.addingTimeInterval(-11),
                changedFiles: [TurnChangedFile(path: "OrphanChild.swift", statusCode: "M", additions: 1, deletions: 1)]
            )],
            updatedAt: now.addingTimeInterval(-2),
            spawnedByThreadID: crossRepoParent.id
        )
        try await store.save(crossRepoParent)
        try await store.save(sameRepoChildOfOtherParent)

        let ctx = await engine.hunkCommitPlanningContext(threadID: targetID, repoURL: repoDir)
        let peerIDs = Set(ctx.peerThreads.map(\.id))
        XCTAssertTrue(peerIDs.contains(realChatPeer.id))
        XCTAssertTrue(peerIDs.contains(shellReviewPeer.id))
        XCTAssertTrue(peerIDs.contains(sameRepoChildOfOtherParent.id))
        XCTAssertFalse(peerIDs.contains(crossRepoParent.id))

        // Multi-level `spawnedByThreadID` + turn-cropped `matchingChildThreads` + `SessionHunkCommitPlanner.plan`.
        try writeFile("GrandChild.swift", "let gc = 2\n", in: repoDir)
        let parentTurnStart = now.addingTimeInterval(-30)
        let parentTurnEnd = now.addingTimeInterval(-10)
        let multiParent = AgentThreadRecord(
            id: UUID(),
            title: "Multi Parent",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "delegate",
                status: .completed,
                startedAt: parentTurnStart,
                finishedAt: parentTurnEnd,
                changedFiles: [TurnChangedFile(path: "GrandChild.swift", statusCode: "M", additions: 1, deletions: 1)]
            )]
        )
        let level1Child = AgentThreadRecord(
            id: UUID(),
            title: "Level 1 CLI Child",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [
                // Earlier unrelated turn (must be cropped out)
                AgentTurnRecord(
                    id: UUID(),
                    userMessage: "old turn",
                    items: [AgentTurnItem(kind: .toolCall(
                        id: "stale-edit",
                        title: "edit_file",
                        kind: "edit",
                        input: "{\"TargetFile\":\"\(repoDir.appendingPathComponent("StaleChildTurn.swift").path)\"}",
                        output: "ok",
                        status: .outputAvailable,
                        segmentKey: "edit",
                        durationMs: 5
                    ))],
                    status: .completed,
                    startedAt: now.addingTimeInterval(-100),
                    finishedAt: now.addingTimeInterval(-90),
                    changedFiles: [TurnChangedFile(path: "StaleChildTurn.swift", statusCode: "M", additions: 1, deletions: 1)]
                ),
                // Overlapping turn
                AgentTurnRecord(
                    id: UUID(),
                    userMessage: "overlapping turn",
                    status: .completed,
                    startedAt: now.addingTimeInterval(-25),
                    finishedAt: now.addingTimeInterval(-15)
                ),
            ],
            spawnedByThreadID: multiParent.id
        )
        let level2GrandChild = AgentThreadRecord(
            id: UUID(),
            title: "Level 2 CLI Grandchild",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "edit grandchild",
                items: [AgentTurnItem(kind: .toolCall(
                    id: "gc-edit",
                    title: "edit_file",
                    kind: "edit",
                    input: "{\"TargetFile\":\"\(repoDir.appendingPathComponent("GrandChild.swift").path)\"}",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "edit",
                    durationMs: 5
                ))],
                status: .completed,
                startedAt: now.addingTimeInterval(-22),
                finishedAt: now.addingTimeInterval(-16)
            )],
            spawnedByThreadID: level1Child.id
        )

        let matched = SessionHunkCommitPlanner.matchingChildThreads(
            for: multiParent.turns[0],
            from: [level1Child, level2GrandChild]
        )
        XCTAssertEqual(Set(matched.map(\.id)), Set([level1Child.id, level2GrandChild.id]))
        let matchedL1 = try XCTUnwrap(matched.first(where: { $0.id == level1Child.id }))
        XCTAssertEqual(matchedL1.turns.count, 1)
        XCTAssertEqual(matchedL1.turns.first?.userMessage, "overlapping turn")

        let gitStatus = try await Git.status(in: repoDir)
        let plan = try await SessionHunkCommitPlanner.plan(
            thread: multiParent,
            childThreads: [level1Child, level2GrandChild],
            peerThreads: [],
            files: multiParent.turns[0].changedFiles,
            workingTreeChanges: gitStatus.changes,
            isInitial: gitStatus.isInitial,
            in: repoDir
        )
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.whole.map(\.path), ["GrandChild.swift"])
    }

    func testDirectQuotedHeredocDifSendAndLongEditPayloadFormatting() throws {
        let sendStdinHeredoc = """
        dif session send 5970B9D8-FC29-42B2-9409-4FAA8A90EF81 --wait --timeout 600 --stdin <<'EOF'
        请针对以下审查问题修复：
        1. `Viewer.swift` 聚焦时序修复
        EOF
        """
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(input: sendStdinHeredoc))
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(input: "ls -la Sources/Dif"))

        // Unsafe heredoc commands & comment/multiline-quote bypasses must remain non-exempt.
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "python3 - <<'EOF'\nprint(1)\nEOF"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "dif session send 5970B9D8-FC29-42B2-9409-4FAA8A90EF81 --stdin <<EOF\n$(touch pwn)\nEOF"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "dif session show 123 <<'EOF' > /tmp/out\nhi\nEOF"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: "ls # <<'EOF'\nrm -rf Sources\nEOF"))
        XCTAssertFalse(SessionFileAttribution.isNonMutatingControlShellCommand(input: """
        dif session send 5970B9D8-FC29-42B2-9409-4FAA8A90EF81 "hello
        foo <<'EOF'
        " && rm -rf Sources #
        EOF
        "
        """))
        // Comment apostrophe on an earlier line must not poison subsequent valid heredoc commands.
        XCTAssertTrue(SessionFileAttribution.isNonMutatingControlShellCommand(input: """
        git status # it's fine
        dif session send 5970B9D8-FC29-42B2-9409-4FAA8A90EF81 --wait --stdin <<'EOF'
        done
        EOF
        """))

        // Edit tools preserve >4000-char serialized payloads (including >400-char Replacement, >4 Edits,
        // `rawKind: nil` tool_call_update, and `formatProviderToolCall`).
        let longReplacement = String(repeating: "XCTAssertEqual(view.state, .ready)\n", count: 140)
        let largeEditsInput: JSONValue = .object([
            "Path": .string("/tmp/QuickOpenTests.swift"),
            "Edits": .array([
                .object(["Target": .string("old1"), "Replacement": .string(longReplacement)]),
                .object(["Target": .string("old2"), "Replacement": .string("new2")]),
                .object(["Target": .string("old3"), "Replacement": .string("new3")]),
                .object(["Target": .string("old4"), "Replacement": .string("new4")]),
                .object(["Target": .string("old5"), "Replacement": .string("new5")]),
            ]),
        ])
        let formattedEdit = CommandToolFormatter.format(
            rawTitle: "File Tests/DifTests/QuickOpenTests.swift",
            rawKind: nil,
            rawInput: largeEditsInput
        )
        let formattedEditInput = try XCTUnwrap(formattedEdit.input)
        XCTAssertGreaterThan(formattedEditInput.count, 4000)
        XCTAssertFalse(formattedEditInput.contains("truncated"))
        XCTAssertFalse(formattedEditInput.contains("more items]"))
        XCTAssertTrue(formattedEditInput.contains("new5"))
        let evidence = SessionHunkCommitPlanner.extractToolEditEvidence(
            items: [AgentTurnItem(kind: .toolCall(
                id: "edit-long",
                title: formattedEdit.title,
                kind: "edit",
                input: formattedEditInput,
                output: nil,
                status: .outputAvailable,
                segmentKey: "edit",
                durationMs: 1
            ))],
            targetPaths: ["QuickOpenTests.swift"],
            repoRoot: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertEqual(evidence.snippets.count, 5)
        XCTAssertEqual(evidence.snippets.first?.newLines.count, 140)

        let providerEdit = CommandToolFormatter.formatProviderToolCall(
            rawTitle: "edit",
            rawKind: "edit",
            rawInput: .object([
                "filePath": .string("/tmp/QuickOpenTests.swift"),
                "oldString": .string("old1"),
                "newString": .string(longReplacement),
            ])
        )
        let providerEditInput = try XCTUnwrap(providerEdit.input)
        XCTAssertGreaterThan(providerEditInput.count, 4000)
        XCTAssertFalse(providerEditInput.contains("truncated"))
    }

    func testSourceLinkedReviewWithNestedSubagentsAndCLIChildDoesNotLeakInContextOrIsolation() async throws {
        let repoDir = tempRoot.appendingPathComponent("review-nested-repo", isDirectory: true)
        let threadsDir = tempRoot.appendingPathComponent("review-nested-threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("review-nested-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        try runGit(["init", "-q", "-b", "main"], in: repoDir)
        try writeFile("Target.swift", "let t = 1\n", in: repoDir)
        try runGit(["add", "-A"], in: repoDir)
        try runGit(["commit", "-q", "-m", "init"], in: repoDir)

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { _ in nil }
        )

        let now = Date()
        let sourceID = UUID()
        let reviewID = UUID()
        let coordinatorID = UUID()
        let workerID = UUID()
        let cliChildID = UUID()

        let sourceThread = AgentThreadRecord(
            id: sourceID,
            title: "Source",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "fix",
                status: .completed,
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(8),
                changedFiles: [TurnChangedFile(path: "Target.swift", statusCode: "M", additions: 1, deletions: 1)]
            )],
            updatedAt: now.addingTimeInterval(8)
        )
        // Two-level nested read-only subagent (`review -> coordinator -> worker`) + CLI-spawned verification child.
        let workerSub = AgentThreadRecord(
            id: workerID,
            title: "Read-only Worker",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "inspect",
                items: [AgentTurnItem(kind: .toolCall(
                    id: "w-rg",
                    title: "rg",
                    kind: "execute",
                    input: "rg -n Target Target.swift",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "execute",
                    durationMs: 1
                ))],
                status: .completed,
                startedAt: now.addingTimeInterval(3),
                finishedAt: now.addingTimeInterval(6)
            )],
            updatedAt: now.addingTimeInterval(6),
            parentThreadID: coordinatorID
        )
        let coordinatorSub = AgentThreadRecord(
            id: coordinatorID,
            title: "Coordinator Subagent",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "coordinate",
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-worker",
                    title: "Read-only Worker",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: workerID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 3
                ))],
                status: .completed,
                startedAt: now.addingTimeInterval(2),
                finishedAt: now.addingTimeInterval(7)
            )],
            updatedAt: now.addingTimeInterval(7),
            parentThreadID: reviewID
        )
        let cliVerifyChild = AgentThreadRecord(
            id: cliChildID,
            title: "CLI Verify Child",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "build check",
                items: [AgentTurnItem(kind: .toolCall(
                    id: "cli-build",
                    title: "swift build",
                    kind: "execute",
                    input: "swift build --build-system native",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: "execute",
                    durationMs: 10
                ))],
                status: .completed,
                startedAt: now.addingTimeInterval(3),
                finishedAt: now.addingTimeInterval(9)
            )],
            updatedAt: now.addingTimeInterval(9),
            spawnedByThreadID: reviewID
        )
        let reviewThread = AgentThreadRecord(
            id: reviewID,
            title: "Auto Review",
            origin: .review,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "review",
                items: [AgentTurnItem(kind: .subagent(
                    id: "sub-coord",
                    title: "Coordinator Subagent",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .completed,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: coordinatorID,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: 5
                ))],
                status: .completed,
                startedAt: now,
                finishedAt: now.addingTimeInterval(12)
            )],
            updatedAt: now.addingTimeInterval(12),
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: "workingTree",
                sourceThreadID: sourceID,
                autoFixInSourceSession: true
            )
        )

        // Save children before review so `indexEntries` order exercises order-independent review exemption.
        try await store.save(workerSub)
        try await store.save(coordinatorSub)
        try await store.save(cliVerifyChild)
        try await store.save(reviewThread)
        try await store.save(sourceThread)

        XCTAssertTrue(SessionFileAttribution.isSourceLinkedReadOnlyReview(
            reviewThread,
            childThreads: [coordinatorSub, workerSub, cliVerifyChild],
            forSourceThreadID: sourceID,
            repoRoot: repoDir
        ))

        let ctx = await engine.hunkCommitPlanningContext(threadID: sourceID, repoURL: repoDir)
        XCTAssertFalse(ctx.peerThreads.contains(where: { [reviewID, coordinatorID, workerID, cliChildID].contains($0.id) }))
    }
}

private final class CrossSessionTestDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp
    let handler: @Sendable (String, @escaping @Sendable (ProviderStreamDelta) -> Void) async throws -> Void

    init(handler: @escaping @Sendable (String, @escaping @Sendable (ProviderStreamDelta) -> Void) async throws -> Void) {
        self.handler = handler
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        CrossSessionTestSession(handler: handler)
    }
}

private final class CrossSessionTestSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    let sessionID: String = UUID().uuidString
    let handler: @Sendable (String, @escaping @Sendable (ProviderStreamDelta) -> Void) async throws -> Void

    init(handler: @escaping @Sendable (String, @escaping @Sendable (ProviderStreamDelta) -> Void) async throws -> Void) {
        self.handler = handler
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await handler(prompt, onDelta)
    }

    func steer(_ prompt: String) async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func interrupt() async throws {}
    func close() async {}
}

private final class DualSessionMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp
    let repoDir: URL

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        []
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        DualSessionMockSession(repoDir: repoDir)
    }
}

private final class DualSessionMockSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    let sessionID: String = UUID().uuidString
    let repoDir: URL
    private let lock = NSLock()
    private var counter = 0

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let targetRel = prompt.contains("edit B") ? "B.swift" : "A.swift"
        let nextVal = lock.withLock { () -> Int in
            counter += 1
            return counter + 1
        }
        let targetURL = repoDir.appendingPathComponent(targetRel, isDirectory: false)
        try Data("let val = \(nextVal)\n".utf8).write(to: targetURL)
        onDelta(.toolCallStarted(
            id: "edit-\(nextVal)",
            title: "edit_file",
            kind: "edit",
            input: "{\"TargetFile\":\"\(targetURL.path)\"}",
            segmentKey: "edit"
        ))
        onDelta(.toolCallUpdated(id: "edit-\(nextVal)", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))
        onDelta(.messageDelta("Edited \(targetRel)"))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func interrupt() async throws {}
    func close() async {}
}

private final class LiveStreamingMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp
    let repoDir: URL
    private let lock = NSLock()
    private var _session: LiveStreamingMockSession?
    var session: LiveStreamingMockSession? { lock.withLock { _session } }

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        let s = LiveStreamingMockSession(repoDir: repoDir)
        lock.withLock { _session = s }
        return s
    }
}

private final class LiveStreamingMockSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    let sessionID: String = UUID().uuidString
    let repoDir: URL
    private let lock = NSLock()
    private var subagentReleased = false
    private var subagentWaiter: CheckedContinuation<Void, Never>?
    private var completeReleased = false
    private var completeWaiter: CheckedContinuation<Void, Never>?

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func releaseSubagentEdit() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            subagentReleased = true
            let w = subagentWaiter
            subagentWaiter = nil
            return w
        }
        waiter?.resume()
    }

    func releaseCompletion() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            completeReleased = true
            let w = completeWaiter
            completeWaiter = nil
            return w
        }
        waiter?.resume()
    }

    private func waitForSubagentRelease() async {
        await withCheckedContinuation { cont in
            let alreadyReleased = lock.withLock { () -> Bool in
                if subagentReleased { return true }
                subagentWaiter = cont
                return false
            }
            if alreadyReleased { cont.resume() }
        }
    }

    private func waitForCompletionRelease() async {
        await withCheckedContinuation { cont in
            let alreadyReleased = lock.withLock { () -> Bool in
                if completeReleased { return true }
                completeWaiter = cont
                return false
            }
            if alreadyReleased { cont.resume() }
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let mainURL = repoDir.appendingPathComponent("Main.swift", isDirectory: false)
        try Data("let m = 2\n".utf8).write(to: mainURL)
        onDelta(.toolCallStarted(
            id: "main-edit",
            title: "edit_file",
            kind: "edit",
            input: "{\"TargetFile\":\"\(mainURL.path)\"}",
            segmentKey: "edit"
        ))
        onDelta(.toolCallUpdated(id: "main-edit", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))

        await waitForSubagentRelease()

        let subURL = repoDir.appendingPathComponent("Sub.swift", isDirectory: false)
        try Data("let s = 2\n".utf8).write(to: subURL)
        onDelta(.subagentUpdated(SubagentUpdatePayload(
            subagentID: "sub-1",
            title: "Sub Worker",
            role: "子任务",
            agentType: "worker",
            status: .running
        )))
        onDelta(.subagentChildEvent(
            subagentID: "sub-1",
            childSessionID: "child-1",
            event: .toolCallStarted(
                id: "sub-edit",
                title: "edit_file",
                kind: "edit",
                input: "{\"TargetFile\":\"\(subURL.path)\"}",
                segmentKey: "edit"
            )
        ))
        onDelta(.subagentChildEvent(
            subagentID: "sub-1",
            childSessionID: "child-1",
            event: .toolCallUpdated(
                id: "sub-edit",
                title: "edit_file",
                status: .outputAvailable,
                input: nil,
                output: "ok"
            )
        ))

        await waitForCompletionRelease()

        onDelta(.subagentChildEvent(subagentID: "sub-1", childSessionID: "child-1", event: .turnCompleted(stopReason: "end_turn")))
        onDelta(.subagentUpdated(SubagentUpdatePayload(subagentID: "sub-1", status: .completed)))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func interrupt() async throws {
        releaseSubagentEdit()
        releaseCompletion()
    }
    func close() async {}
}

private final class SnapshotAndMultiTurnMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp
    let repoDir: URL

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        SnapshotAndMultiTurnMockSession(repoDir: repoDir)
    }
}

private final class SnapshotAndMultiTurnMockSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    let sessionID: String = UUID().uuidString
    let repoDir: URL

    init(repoDir: URL) {
        self.repoDir = repoDir
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        if prompt == "turn1" {
            let subURL = repoDir.appendingPathComponent("Turn1Sub.swift", isDirectory: false)
            let snapURL = repoDir.appendingPathComponent("Snap.swift", isDirectory: false)
            try Data("let t1 = 2\n".utf8).write(to: subURL)
            try Data("let sn = 2\n".utf8).write(to: snapURL)
            onDelta(.toolCallStarted(id: "ro-1", title: "read_file", kind: "read", input: "{}", segmentKey: "ro"))
            onDelta(.toolCallUpdated(id: "ro-1", title: "read_file", status: .outputAvailable, input: nil, output: "ok"))
            onDelta(.subagentUpdated(SubagentUpdatePayload(subagentID: "sub-t1", title: "T1 Sub", role: "worker", agentType: "worker", status: .running)))
            onDelta(.subagentChildEvent(
                subagentID: "sub-t1",
                childSessionID: "child-t1",
                event: .snapshot(SubagentChildSnapshot(
                    items: [
                        AgentTurnItem(kind: .toolCall(
                            id: "snap-edit-1",
                            title: "edit_file",
                            kind: "edit",
                            input: "{\"TargetFile\":\"\(snapURL.path)\"}",
                            output: "ok",
                            status: .outputAvailable,
                            segmentKey: "edit",
                            durationMs: nil
                        )),
                        AgentTurnItem(kind: .toolCall(
                            id: "snap-edit-2",
                            title: "edit_file",
                            kind: "edit",
                            input: "{\"TargetFile\":\"\(subURL.path)\"}",
                            output: "ok",
                            status: .outputAvailable,
                            segmentKey: "edit",
                            durationMs: nil
                        )),
                    ],
                    statusOverride: nil
                ))
            ))
            try await Task.sleep(for: .milliseconds(260))
            onDelta(.subagentChildEvent(subagentID: "sub-t1", childSessionID: "child-t1", event: .turnCompleted(stopReason: "end_turn")))
            onDelta(.subagentUpdated(SubagentUpdatePayload(subagentID: "sub-t1", status: .completed)))
            onDelta(.turnCompleted(stopReason: "end_turn"))
        } else {
            let t2URL = repoDir.appendingPathComponent("Turn2Main.swift", isDirectory: false)
            try Data("let t2 = 2\n".utf8).write(to: t2URL)
            onDelta(.toolCallStarted(
                id: "t2-edit",
                title: "edit_file",
                kind: "edit",
                input: "{\"TargetFile\":\"\(t2URL.path)\"}",
                segmentKey: "edit"
            ))
            onDelta(.toolCallUpdated(id: "t2-edit", title: "edit_file", status: .outputAvailable, input: nil, output: "ok"))
            onDelta(.turnCompleted(stopReason: "end_turn"))
        }
    }

    func steer(_ prompt: String) async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func interrupt() async throws {}
    func close() async {}
}
