import XCTest
@testable import DifKit

final class ThreadSearchAndCompactionTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "ThreadSearchCompaction") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeThread(
        id: UUID = UUID(),
        title: String,
        settled: Bool = false,
        userMessage: String = "Hello user prompt",
        assistantMarkdown: String = "Assistant reply body",
        attachmentPath: String? = nil,
        worktreePath: String? = "/tmp/repo-wt",
        repoRootPath: String? = "/tmp/repo",
        branch: String? = "feat/search"
    ) -> AgentThreadRecord {
        let now = Date()
        var attachments: [ChatAttachment] = []
        if let attachmentPath {
            attachments.append(ChatAttachment(
                kind: .image,
                name: (attachmentPath as NSString).lastPathComponent,
                path: attachmentPath,
                mimeType: "image/png",
                byteSize: 128
            ))
        }
        let turn = AgentTurnRecord(
            userMessage: userMessage,
            attachments: attachments,
            items: [
                AgentTurnItem(createdAt: now, kind: .markdown(text: assistantMarkdown))
            ],
            assistantMarkdown: assistantMarkdown,
            status: .completed,
            startedAt: now,
            finishedAt: now
        )
        return AgentThreadRecord(
            id: id,
            title: title,
            origin: .chat,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath,
            branch: branch,
            turns: [turn],
            isRunning: false,
            latestTurnStatus: .completed,
            createdAt: now,
            updatedAt: now,
            settledOverride: settled ? .settled : .active,
            settledAt: settled ? now : nil
        )
    }

    func testSettledCompressionIsMutuallyExclusiveAcrossReopenAndResettle() async throws {
        let dir = try makeTempDir()
        let store = ThreadStore(directoryURL: dir)
        let fm = FileManager.default

        let threadID = UUID()
        let plainURL = dir.appendingPathComponent("\(threadID.uuidString).json")
        let compressedURL = dir.appendingPathComponent("\(threadID.uuidString)\(ThreadStore.compressedThreadSuffix)")

        // 1. Save active thread → plaintext only.
        var record = makeThread(id: threadID, title: "Active Cycle Test", settled: false)
        try await store.save(record)
        XCTAssertTrue(fm.fileExists(atPath: plainURL.path))
        XCTAssertFalse(fm.fileExists(atPath: compressedURL.path))

        // 2. Settle → compressed only, plaintext removed.
        record.settledOverride = .settled
        record.settledAt = Date()
        try await store.save(record)
        XCTAssertFalse(fm.fileExists(atPath: plainURL.path))
        XCTAssertTrue(fm.fileExists(atPath: compressedURL.path))

        // 3. Reload into fresh store and click-to-view (temporary in-memory decompression) → disk stays compressed.
        let readStore = ThreadStore(directoryURL: dir)
        let viewed = await readStore.thread(id: threadID)
        XCTAssertEqual(viewed?.title, "Active Cycle Test")
        XCTAssertEqual(viewed?.turns.first?.userMessage, "Hello user prompt")
        XCTAssertFalse(fm.fileExists(atPath: plainURL.path))
        XCTAssertTrue(fm.fileExists(atPath: compressedURL.path))

        // 4. Reopen as active → plaintext restored, compressed file removed.
        record.settledOverride = .active
        record.unsettledAt = Date()
        record.updatedAt = Date()
        try await store.save(record)
        XCTAssertTrue(fm.fileExists(atPath: plainURL.path))
        XCTAssertFalse(fm.fileExists(atPath: compressedURL.path))

        // 5. Re-settle → single compressed file only, never two files.
        record.settledOverride = .settled
        record.settledAt = Date()
        record.updatedAt = Date()
        try await store.save(record)
        XCTAssertFalse(fm.fileExists(atPath: plainURL.path))
        XCTAssertTrue(fm.fileExists(atPath: compressedURL.path))

        let matchingFiles = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(threadID.uuidString) }
        XCTAssertEqual(matchingFiles, ["\(threadID.uuidString)\(ThreadStore.compressedThreadSuffix)"])
    }

    func testLegacySettledMigrationRunsOnceAndPreservesAttachmentGC() async throws {
        let rootDir = try makeTempDir()
        let threadsDir = rootDir.appendingPathComponent("threads", isDirectory: true)
        let attachmentsDir = rootDir.appendingPathComponent("agent-attachments", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: threadsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)

        let attFile = attachmentsDir.appendingPathComponent("sha256-sample123.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: attFile)

        // Write a legacy uncompressed settled thread JSON + v2 index.json directly.
        let threadID = UUID()
        let legacyRecord = makeThread(
            id: threadID,
            title: "Legacy Settled Thread",
            settled: true,
            userMessage: "Please optimize settled storage",
            assistantMarkdown: "We compressed the JSON payload cleanly.",
            attachmentPath: attFile.path
        )
        let encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true, outputFormatting: [.sortedKeys])
        let legacyJSON = try encoder.encode(legacyRecord)
        let plainURL = threadsDir.appendingPathComponent("\(threadID.uuidString).json")
        try legacyJSON.write(to: plainURL, options: .atomic)

        var legacyEntry = ThreadIndexEntry(record: legacyRecord, intermediateFilesCleaned: true, isBodyCompressed: false)
        legacyEntry.schemaVersion = 2
        legacyEntry.attachmentRelativePaths = nil
        struct V2Envelope: Codable {
            var version: Int = 2
            var entries: [ThreadIndexEntry]
        }
        let v2IndexData = try encoder.encode(V2Envelope(entries: [legacyEntry]))
        try v2IndexData.write(to: threadsDir.appendingPathComponent("index.json"), options: .atomic)

        let store = ThreadStore(directoryURL: threadsDir)
        let firstPass = await store.compactPendingSettledThreads()
        XCTAssertEqual(firstPass.compressedCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: plainURL.path))
        XCTAssertTrue(fm.fileExists(atPath: threadsDir.appendingPathComponent("\(threadID.uuidString)\(ThreadStore.compressedThreadSuffix)").path))
        XCTAssertTrue(fm.fileExists(atPath: threadsDir.appendingPathComponent(ThreadStore.searchIndexFileName).path))

        // Second pass on a fresh store must short-circuit with zero full decodes.
        let secondStore = ThreadStore(directoryURL: threadsDir)
        let secondPass = await secondStore.compactPendingSettledThreads()
        let decodeCount = await secondStore.fullRecordDecodeCount
        XCTAssertEqual(secondPass.compressedCount, 0)
        XCTAssertEqual(secondPass.migratedCount, 0)
        XCTAssertEqual(decodeCount, 0)

        // Orphan attachment scanner must still detect the attachment referenced by the compressed settled thread.
        let draftFile = rootDir.appendingPathComponent("agent-drafts.json")
        let scanned = await AppStore.scanPersistedAttachmentPathsOffMain(
            threadsDirectory: threadsDir,
            draftFileURL: draftFile,
            attachmentsDirectory: attachmentsDir
        )
        XCTAssertNotNil(scanned)
        XCTAssertTrue(scanned?.contains(attFile.standardizedFileURL.path) == true)
    }

    func testAntigravityConversationArchiveAndRestorePreservesActiveAndAvoidsDuplicates() throws {
        let appDataDir = try makeTempDir(prefix: "AgyArchive")
        let convDir = appDataDir.appendingPathComponent("conversations", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: convDir, withIntermediateDirectories: true)

        let settledSID = "conv-settled-001"
        let activeSID = "conv-active-002"

        let dbData = Data(repeating: 0x41, count: 4096)
        let walData = Data("wal-payload-content".utf8)
        let shmData = Data("shm-payload".utf8)
        let activeDBData = Data("active-db".utf8)

        try dbData.write(to: convDir.appendingPathComponent("\(settledSID).db"))
        try walData.write(to: convDir.appendingPathComponent("\(settledSID).db-wal"))
        try shmData.write(to: convDir.appendingPathComponent("\(settledSID).db-shm"))
        try activeDBData.write(to: convDir.appendingPathComponent("\(activeSID).db"))

        // Archive settled session while protecting active session.
        let archivedCount = AntigravityDriver.archiveSettledConversations(
            in: appDataDir,
            sessionIDs: [settledSID, activeSID],
            excludingSessionIDs: [activeSID]
        )
        XCTAssertEqual(archivedCount, 1)

        let archiveURL = convDir.appendingPathComponent("\(settledSID)\(AntigravityDriver.archivedConversationSuffix)")
        XCTAssertTrue(fm.fileExists(atPath: archiveURL.path))
        XCTAssertFalse(fm.fileExists(atPath: convDir.appendingPathComponent("\(settledSID).db").path))
        XCTAssertFalse(fm.fileExists(atPath: convDir.appendingPathComponent("\(settledSID).db-wal").path))
        XCTAssertFalse(fm.fileExists(atPath: convDir.appendingPathComponent("\(settledSID).db-shm").path))
        // Protected active session untouched.
        XCTAssertTrue(fm.fileExists(atPath: convDir.appendingPathComponent("\(activeSID).db").path))

        // Restore before resume → byte-identical restoration and archive removed.
        let restoredCount = AntigravityDriver.restoreArchivedConversationsIfNeeded(
            in: appDataDir,
            sessionIDs: [settledSID]
        )
        XCTAssertEqual(restoredCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: archiveURL.path))
        XCTAssertEqual(try Data(contentsOf: convDir.appendingPathComponent("\(settledSID).db")), dbData)
        XCTAssertEqual(try Data(contentsOf: convDir.appendingPathComponent("\(settledSID).db-wal")), walData)
        XCTAssertEqual(try Data(contentsOf: convDir.appendingPathComponent("\(settledSID).db-shm")), shmData)

        // Re-archive → still only one archive file.
        let rearchivedCount = AntigravityDriver.archiveSettledConversations(
            in: appDataDir,
            sessionIDs: [settledSID]
        )
        XCTAssertEqual(rearchivedCount, 1)
        let settledFiles = try fm.contentsOfDirectory(atPath: convDir.path).filter { $0.hasPrefix(settledSID) }
        XCTAssertEqual(settledFiles, ["\(settledSID)\(AntigravityDriver.archivedConversationSuffix)"])
    }

    func testContextualSnippetEllipsisAndTieredThreadSearchRanking() {
        let prefixText = String(repeating: "前面一段很长的上下文内容用来测试截取效果", count: 3)
        let suffixText = String(repeating: "后面也有非常长的一段文字说明需要被截断并加上省略号", count: 3)
        let longPrompt = "\(prefixText) 关键排查点SQLiteWAL压缩 \(suffixText)"

        let built = ThreadSearchEngine.buildContextualSnippet(
            from: longPrompt,
            fullQuery: "SQLiteWAL",
            tokens: ["SQLiteWAL"]
        )
        XCTAssertNotNil(built)
        XCTAssertTrue(built!.snippet.hasPrefix("…"))
        XCTAssertTrue(built!.snippet.hasSuffix("…"))
        XCTAssertFalse(built!.highlights.isEmpty)

        // Verify UTF-16 highlight span slices back to the exact matched keyword.
        let nsSnippet = built!.snippet as NSString
        let firstSpan = built!.highlights[0]
        let highlighted = nsSnippet.substring(with: NSRange(location: firstSpan.location, length: firstSpan.length))
        XCTAssertEqual(highlighted.lowercased(), "sqlitewal")

        // Verify ranking priority: Title > User Prompt > Assistant Reply.
        let tTitle = makeThread(title: "Fix SQLiteWAL crash", settled: true, userMessage: "unrelated", assistantMarkdown: "unrelated")
        let tUser = makeThread(title: "General Refactor", settled: true, userMessage: longPrompt, assistantMarkdown: "unrelated")
        let tAssistant = makeThread(title: "Another Thread", settled: false, userMessage: "unrelated", assistantMarkdown: "\(prefixText) SQLiteWAL fixed \(suffixText)")

        let inputs: [ThreadSearchInput] = [tAssistant, tUser, tTitle].map { rec in
            ThreadSearchInput(
                entry: ThreadIndexEntry(record: rec),
                document: ThreadSearchDocument.make(from: rec),
                projectDisplayName: "DiffCode",
                worktreeDisplayName: "repo-wt",
                resolvedBranch: "feat/search"
            )
        }

        let results = ThreadSearchEngine.search(query: "SQLiteWAL", in: inputs, limit: 10)
        XCTAssertEqual(results.map(\.threadID), [tTitle.id, tUser.id, tAssistant.id])
        XCTAssertEqual(results[1].matchSource, .userMessage)
        XCTAssertTrue(results[1].snippetText.hasPrefix("…"))
        XCTAssertEqual(results[2].matchSource, .assistantReply)
        XCTAssertTrue(results[2].snippetText.hasPrefix("…"))
    }
}
