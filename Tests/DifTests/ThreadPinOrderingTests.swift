import Foundation
import XCTest
@testable import DifKit

final class ThreadPinOrderingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-pin-ordering-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testPinnedThreadsStayInStrictPinOrderRegardlessOfUpdates() async throws {
        let store = ThreadStore(directoryURL: tempDir)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let tA = AgentThreadRecord(title: "Thread A", createdAt: base, updatedAt: base.addingTimeInterval(10))
        let tB = AgentThreadRecord(title: "Thread B", createdAt: base, updatedAt: base.addingTimeInterval(20))
        let tC = AgentThreadRecord(title: "Thread C", createdAt: base, updatedAt: base.addingTimeInterval(30))
        let tD = AgentThreadRecord(title: "Thread D", createdAt: base, updatedAt: base.addingTimeInterval(40))

        for record in [tA, tB, tC, tD] {
            try await store.save(record)
        }

        // Pin B first, then A, then C — even back-to-back within the same millisecond.
        let pinnedB = try XCTUnwrap(try await store.pin(id: tB.id, pinned: true))
        let pinnedA = try XCTUnwrap(try await store.pin(id: tA.id, pinned: true))
        let pinnedC = try XCTUnwrap(try await store.pin(id: tC.id, pinned: true))

        XCTAssertTrue(pinnedB.isPinned)
        XCTAssertTrue(pinnedA.isPinned)
        XCTAssertTrue(pinnedC.isPinned)
        let pinTimeB = try XCTUnwrap(pinnedB.pinnedAt)
        let pinTimeA = try XCTUnwrap(pinnedA.pinnedAt)
        let pinTimeC = try XCTUnwrap(pinnedC.pinnedAt)
        XCTAssertLessThan(pinTimeB, pinTimeA)
        XCTAssertLessThan(pinTimeA, pinTimeC)

        // Pinning must not mutate updatedAt.
        XCTAssertEqual(pinnedB.updatedAt, tB.updatedAt)
        XCTAssertEqual(pinnedA.updatedAt, tA.updatedAt)

        // Repeated pin(true) on B is idempotent and preserves its original pinnedAt.
        let repinnedB = try XCTUnwrap(try await store.pin(id: tB.id, pinned: true))
        XCTAssertEqual(repinnedB.pinnedAt, pinTimeB)

        // Updating C and A with much newer activity must NOT reorder pinned threads.
        _ = try await store.mutate(id: tC.id) { record in
            record.updatedAt = base.addingTimeInterval(9_000)
        }
        _ = try await store.mutate(id: tA.id) { record in
            record.updatedAt = base.addingTimeInterval(8_000)
        }

        let orderedActive = await store.listActive()
        XCTAssertEqual(orderedActive.map(\.id), [tB.id, tA.id, tC.id, tD.id])

        // Reloading from disk (both index stubs and full records) must preserve exact pin order.
        let reloaded = ThreadStore(directoryURL: tempDir)
        let reloadedStubs = await reloaded.listThreadStubs()
        XCTAssertEqual(reloadedStubs.map(\.id), [tB.id, tA.id, tC.id, tD.id])
        let reloadedFull = await reloaded.listActive()
        XCTAssertEqual(reloadedFull.map(\.id), [tB.id, tA.id, tC.id, tD.id])

        // Unpinning B restores it to the unpinned section using its original updatedAt (behind D).
        let unpinnedB = try XCTUnwrap(try await reloaded.pin(id: tB.id, pinned: false))
        XCTAssertFalse(unpinnedB.isPinned)
        XCTAssertNil(unpinnedB.pinnedAt)
        XCTAssertEqual(unpinnedB.updatedAt, tB.updatedAt)

        let afterUnpin = await reloaded.listActive()
        XCTAssertEqual(afterUnpin.map(\.id), [tA.id, tC.id, tD.id, tB.id])

        // Re-pinning B appends it AFTER existing pinned threads A and C.
        let rePinnedB = try XCTUnwrap(try await reloaded.pin(id: tB.id, pinned: true))
        XCTAssertGreaterThan(try XCTUnwrap(rePinnedB.pinnedAt), pinTimeC)
        let afterRePin = await reloaded.listActive()
        XCTAssertEqual(afterRePin.map(\.id), [tA.id, tC.id, tB.id, tD.id])
    }

    @MainActor
    func testSidebarForkTreeAndViewModelRespectPinOrderOverRecency() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let pinnedFirst = AgentThreadRecord(
            title: "Pinned First",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(100),
            createdAt: base,
            updatedAt: base.addingTimeInterval(10)
        )
        let pinnedSecond = AgentThreadRecord(
            title: "Pinned Second (Newer Activity)",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(200),
            createdAt: base,
            updatedAt: base.addingTimeInterval(5_000)
        )
        let unpinnedNewer = AgentThreadRecord(
            title: "Unpinned Newer",
            isPinned: false,
            createdAt: base,
            updatedAt: base.addingTimeInterval(9_000)
        )
        let unpinnedOlder = AgentThreadRecord(
            title: "Unpinned Older",
            isPinned: false,
            createdAt: base,
            updatedAt: base.addingTimeInterval(1_000)
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [unpinnedOlder, pinnedSecond, unpinnedNewer, pinnedFirst]

        XCTAssertEqual(
            vm.visibleThreads.map(\.id),
            [pinnedFirst.id, pinnedSecond.id, unpinnedNewer.id, unpinnedOlder.id]
        )
        XCTAssertEqual(
            vm.sidebarActiveThreads.map(\.id),
            [pinnedFirst.id, pinnedSecond.id, unpinnedNewer.id, unpinnedOlder.id]
        )

        let forkNodes = SidebarForkTree.buildNodes(from: vm.sidebarActiveThreads)
        XCTAssertEqual(
            forkNodes.map(\.thread.id),
            [pinnedFirst.id, pinnedSecond.id, unpinnedNewer.id, unpinnedOlder.id]
        )

        // Forked child pin ordering & family promotion by earliestPin
        let familyParent = AgentThreadRecord(
            title: "Family Parent",
            createdAt: base,
            updatedAt: base.addingTimeInterval(100)
        )
        let forkUnpinnedEarly = AgentThreadRecord(
            title: "Fork Unpinned Early",
            createdAt: base.addingTimeInterval(10),
            updatedAt: base.addingTimeInterval(500),
            forkedFromThreadID: familyParent.id
        )
        let forkUnpinnedLate = AgentThreadRecord(
            title: "Fork Unpinned Late",
            createdAt: base.addingTimeInterval(20),
            updatedAt: base.addingTimeInterval(900),
            forkedFromThreadID: familyParent.id
        )
        let forkPinnedFirst = AgentThreadRecord(
            title: "Fork Pinned First",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(150),
            createdAt: base.addingTimeInterval(40),
            updatedAt: base.addingTimeInterval(40),
            forkedFromThreadID: familyParent.id
        )
        let forkPinnedSecond = AgentThreadRecord(
            title: "Fork Pinned Second",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(300),
            createdAt: base.addingTimeInterval(30),
            updatedAt: base.addingTimeInterval(9_000),
            forkedFromThreadID: familyParent.id
        )
        let laterPinnedRoot = AgentThreadRecord(
            title: "Later Pinned Root",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(250),
            createdAt: base,
            updatedAt: base.addingTimeInterval(9_500)
        )
        let mixedSummaries = [
            laterPinnedRoot,
            familyParent,
            forkUnpinnedLate,
            forkPinnedSecond,
            forkUnpinnedEarly,
            forkPinnedFirst,
        ].map { SidebarThreadSummary(from: $0) }
        let mixedNodes = SidebarForkTree.buildNodes(from: mixedSummaries)
        XCTAssertEqual(
            mixedNodes.map(\.thread.id),
            [
                familyParent.id,
                forkPinnedFirst.id,
                forkPinnedSecond.id,
                forkUnpinnedEarly.id,
                forkUnpinnedLate.id,
                laterPinnedRoot.id,
            ]
        )
    }

    func testLegacyPinnedThreadFreezesPinnedAtOnMutateSaveAndRepeatedPin() async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let legacyMutated = AgentThreadRecord(
            title: "Legacy Pinned Mutated",
            isPinned: true,
            pinnedAt: nil,
            createdAt: base,
            updatedAt: base.addingTimeInterval(100)
        )
        let legacyRepinned = AgentThreadRecord(
            title: "Legacy Pinned Repinned",
            isPinned: true,
            pinnedAt: nil,
            createdAt: base,
            updatedAt: base.addingTimeInterval(150)
        )
        let newerPinned = AgentThreadRecord(
            title: "Newer Pinned",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(500),
            createdAt: base,
            updatedAt: base.addingTimeInterval(500)
        )

        // Write genuine pre-upgrade legacy JSON payloads directly (isPinned == true, pinnedAt == nil).
        let encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true)
        for rec in [legacyMutated, legacyRepinned, newerPinned] {
            let data = try encoder.encode(rec)
            try data.write(to: tempDir.appendingPathComponent("\(rec.id.uuidString).json"), options: .atomic)
        }

        let store = ThreadStore(directoryURL: tempDir)
        let initialOrder = await store.listActive()
        XCTAssertEqual(initialOrder.map(\.id), [legacyMutated.id, legacyRepinned.id, newerPinned.id])

        // 1) Mutating updatedAt on a legacy pinned record must freeze pinnedAt to its prior updatedAt
        //    so it stays ahead of newerPinned.
        let mutated = try XCTUnwrap(try await store.mutate(id: legacyMutated.id) { record in
            record.title = "Legacy Pinned Mutated (Updated)"
            record.updatedAt = base.addingTimeInterval(9_000)
        })
        XCTAssertEqual(mutated.pinnedAt, base.addingTimeInterval(100))

        // 2) Calling pin(true) again on a legacy pinned record must backfill its original timestamp
        //    and keep its position instead of appending it after newerPinned.
        let repinned = try XCTUnwrap(try await store.pin(id: legacyRepinned.id, pinned: true))
        XCTAssertEqual(repinned.pinnedAt, base.addingTimeInterval(150))

        let orderAfter = await store.listActive()
        XCTAssertEqual(orderAfter.map(\.id), [legacyMutated.id, legacyRepinned.id, newerPinned.id])

        // 3) Calling save(_:) with nil pinnedAt on an already-pinned thread preserves previousEntry.pinnedAt.
        var saveCopy = mutated
        saveCopy.pinnedAt = nil
        saveCopy.updatedAt = base.addingTimeInterval(9_500)
        try await store.save(saveCopy)
        let reloaded = ThreadStore(directoryURL: tempDir)
        let savedRecord = try XCTUnwrap(await reloaded.thread(id: legacyMutated.id))
        XCTAssertEqual(savedRecord.pinnedAt, base.addingTimeInterval(100))
        XCTAssertEqual(await reloaded.listActive().map(\.id), [legacyMutated.id, legacyRepinned.id, newerPinned.id])
    }

    func testEmptyQueryThreadSearchPreservesPinOrder() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let first = AgentThreadRecord(
            title: "First Pinned",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(10),
            createdAt: base,
            updatedAt: base.addingTimeInterval(5)
        )
        let second = AgentThreadRecord(
            title: "Second Pinned",
            isPinned: true,
            pinnedAt: base.addingTimeInterval(20),
            createdAt: base,
            updatedAt: base.addingTimeInterval(9_999)
        )
        let unpinned = AgentThreadRecord(
            title: "Unpinned Latest",
            isPinned: false,
            createdAt: base,
            updatedAt: base.addingTimeInterval(10_000)
        )

        let inputs = [unpinned, second, first].map { rec in
            ThreadSearchInput(entry: ThreadIndexEntry(record: rec), document: ThreadSearchDocument.make(from: rec))
        }
        let candidates = ThreadSearchEngine.search(query: "", in: inputs)
        XCTAssertEqual(candidates.map(\.threadID), [first.id, second.id, unpinned.id])
    }
}
