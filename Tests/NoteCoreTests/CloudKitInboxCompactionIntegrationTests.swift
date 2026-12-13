import CloudKit
import Foundation
@testable import NoteCore
import XCTest

@MainActor
final class CloudKitInboxCompactionIntegrationTests: XCTestCase {
    private var root: URL!
    private var server: FakeCloudKitServer!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "InboxCompaction-\(UUID())")
        server = try FakeCloudKitServer(directory: root.appending(path: "server"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testReplayAfterCompactionRebuildsFullHistory() async throws {
        let left = try await device("left")
        let id = try await editedNote(on: left, syncs: 12)
        let before = try savedInbox(left)
        let expected = try await storedDocument(left.replica, id)

        let report = try await left.coordinator.cleanupSnapshots()
        XCTAssertGreaterThan(report.deletedSnapshotCount, 0)
        let after = try savedInbox(left)
        XCTAssertEqual(after.positions, before.positions)
        XCTAssertLessThan(after.records, before.records)
        XCTAssertLessThan(after.payloadFiles, before.payloadFiles)

        // A replica with no history reads this device's inbox from the start.
        let replay = NotebookReplica(directory: root.appending(path: "replay"))
        let coordinator = NotebookSyncCoordinator(replica: replay, transport: left.transport)
        await coordinator.synchronize()
        assertExchanged(coordinator)
        let rebuilt = try await storedDocument(replay, id)
        XCTAssertEqual(try rebuilt.text, try expected.text)
        XCTAssertEqual(rebuilt.historyHeads, expected.historyHeads)
        XCTAssertEqual(
            try rebuilt.historyVersions(detailed: true),
            try expected.historyVersions(detailed: true))
    }

    func testDeletionAfterCompactionResolvesFromANewerCopy() async throws {
        let left = try await device("left")
        let id = try await editedNote(on: left, syncs: 4)
        _ = try await left.coordinator.cleanupSnapshots()
        let kept = noteRecordNames(id)
        XCTAssertEqual(kept.count, 1)

        // Another device edits the note and cleans up iCloud, deleting the
        // copy the first device kept. Only a full copy can replace it.
        let right = try await device("right")
        right.coordinator.sendsChangeRecords = false
        await right.coordinator.synchronize()
        assertExchanged(right.coordinator)
        let editor = try await right.replica.openNote(id)
        try editor.replaceText(in: NSRange(location: 0, length: 0), with: "Fictional ")
        try await editor.flush()
        await right.coordinator.synchronize()
        assertExchanged(right.coordinator)
        _ = try await right.coordinator.cleanupSnapshots()
        XCTAssertTrue(noteRecordNames(id).isDisjoint(with: kept))

        await left.coordinator.synchronize()
        assertExchanged(left.coordinator)
        let text = try await left.replica.openNote(id).text
        XCTAssertEqual(text, editor.text)
        _ = try await left.coordinator.cleanupSnapshots()
        await left.coordinator.synchronize()
        assertExchanged(left.coordinator)
    }

    func testDeletionWithoutCoverAfterCompactionStillPauses() async throws {
        let left = try await device("left")
        let id = try await editedNote(on: left, syncs: 4)
        _ = try await left.coordinator.cleanupSnapshots()
        let kept = try XCTUnwrap(noteRecordNames(id).first)

        server.deleteRecord(named: kept)
        await left.coordinator.synchronize()
        XCTAssertEqual(
            left.coordinator.lastError as? CloudKitSyncTransportError, .unexpectedDeletion)
    }

    func testLostLocalHistoryReplaysFromCompactedInbox() async throws {
        let left = try await device("left")
        let id = try await editedNote(on: left, syncs: 8)
        let expected = try await storedDocument(left.replica, id)
        _ = try await left.coordinator.cleanupSnapshots()

        // The device loses its note files; its saved cursor is past every
        // record, so only a replay from the start brings the note back.
        let files = NotebookReplica(directory: left.directory.appending(path: "notebook"))
        try FileManager.default.removeItem(at: left.directory.appending(path: "notebook/notes"))
        let coordinator = NotebookSyncCoordinator(replica: files, transport: left.transport)
        await coordinator.synchronize()
        assertExchanged(coordinator)
        let rebuilt = try await storedDocument(files, id)
        XCTAssertEqual(rebuilt.historyHeads, expected.historyHeads)
        XCTAssertEqual(try rebuilt.text, try expected.text)
    }

    func testDirectReadReceivesARecordSavedAgainAfterCompaction() async throws {
        let left = try await device("left")
        let id = try await editedNote(on: left, syncs: 4)
        let all = try await drain(left.transport).filter { $0.snapshot.noteID == id }
        _ = try await left.coordinator.cleanupSnapshots()
        let dropped = try XCTUnwrap(all.first { !noteRecordNames(id).contains($0.id) })
        let compacted = try await drain(left.transport)
        XCTAssertFalse(compacted.contains(dropped))

        // Another device saves the same record again, and only a direct
        // read of the zone tells this device.
        let right = try await device("right")
        await right.coordinator.synchronize()
        assertExchanged(right.coordinator)
        let result = try await right.transport.publishBatch([dropped])
        XCTAssertNil(result.error)
        XCTAssertTrue(noteRecordNames(id).contains(dropped.id))
        server.losesPushes = true
        await left.transport.requestServerCheck()
        await left.coordinator.synchronize()
        assertExchanged(left.coordinator)
        let received = try await drain(left.transport)
        XCTAssertTrue(received.contains(dropped))
    }

    /// Prints the numbers recorded in docs/sync-performance.md: a note with
    /// 20,000 keystrokes of history, typed into and synced 100 times. Run
    /// with MEH_INBOX_COMPACTION_BENCHMARK=1 and `-c release`.
    func testCompactionShrinksSavedStateAndItsFullCheck() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MEH_INBOX_COMPACTION_BENCHMARK"] == "1",
            "Set MEH_INBOX_COMPACTION_BENCHMARK=1 to measure inbox compaction.")
        let left = try await device("left")
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Journal.md", text: "")
        let document = try await storedDocument(left.replica, id)
        for index in 0..<20_000 {
            try document.replaceUTF16(
                range: NSRange(location: index, length: 0),
                with: index.isMultiple(of: 60) ? "\n" : "w")
        }
        try await left.replica.noteStorage(id).save(document.snapshot())
        let editor = try await left.replica.openNote(id)
        for index in 0..<100 {
            let length = (editor.text as NSString).length
            try editor.replaceText(
                in: NSRange(location: length, length: 0), with: " invented word \(index)")
            try await editor.flush()
            await left.coordinator.synchronize()
            assertExchanged(left.coordinator)
        }
        let before = try savedInbox(left)
        let beforeCheck = try await fullCheckDuration(left)

        _ = try await left.coordinator.cleanupSnapshots()
        let after = try savedInbox(left)
        let afterCheck = try await fullCheckDuration(left)
        XCTAssertLessThan(after.payloadBytes, before.payloadBytes / 2)
        print("Inbox compaction: records \(before.records) -> \(after.records), payload bytes \(before.payloadBytes) -> \(after.payloadBytes), full check \(beforeCheck) -> \(afterCheck)")
    }

    // MARK: Helpers

    private func device(_ name: String) async throws -> FakeCloudKitDevice {
        try await FakeCloudKitDevice.open(root.appending(path: name), server: server)
    }

    /// A note edited and synced `syncs` times, so iCloud holds that many
    /// full copies until cleanup.
    private func editedNote(
        on device: FakeCloudKitDevice, syncs: Int, paragraphs: Int = 3
    ) async throws -> UUID {
        await device.coordinator.synchronize()
        let id = try await device.replica.createNote(name: "Journal.md", text: "Fictional journal\n")
        let editor = try await device.replica.openNote(id)
        for index in 0..<syncs {
            let length = (editor.text as NSString).length
            let paragraph = String(repeating: "Invented observation \(index). ", count: paragraphs)
            try editor.replaceText(in: NSRange(location: length, length: 0), with: paragraph + "\n")
            try await editor.flush()
            await device.coordinator.synchronize()
            assertExchanged(device.coordinator)
        }
        return id
    }

    private func drain(_ transport: CloudKitSyncTransport) async throws -> [SyncRecord] {
        var cursor: String?
        var records: [SyncRecord] = []
        for _ in 0..<100 {
            let page = try await transport.fetch(after: cursor)
            records += page.records
            cursor = page.cursor
            if !page.hasMore { return records }
        }
        throw SyncError.unavailable("Fetch exceeded page bound")
    }

    private func storedDocument(_ replica: NotebookReplica, _ id: UUID) async throws -> NoteDocument {
        guard case .current(let snapshot) = await replica.noteStorage(id).load() else {
            XCTFail("note \(id) is not stored")
            throw SyncError.invalidRecord
        }
        return try NoteDocument(snapshot: snapshot)
    }

    private func noteRecordNames(_ id: UUID) -> Set<String> {
        Set(server.storedRecords.filter {
            $0["documentID"] as? String == id.uuidString
        }.map(\.recordID.recordName))
    }

    private struct SavedInbox {
        let positions: Int
        let records: Int
        let payloadFiles: Int
        let payloadBytes: Int
    }

    private func savedInbox(_ device: FakeCloudKitDevice) throws -> SavedInbox {
        let directory = device.directory.appending(path: "cloudkit")
        let manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appending(path: "cloudkit-sync-state.json"))
        ) as? [String: Any]
        let inbox = try XCTUnwrap(manifest?["inbox"] as? [Any])
        let payloads = directory.appending(path: "cloudkit-sync-payloads")
        let names = try FileManager.default.contentsOfDirectory(atPath: payloads.path)
        let bytes = try names.reduce(0) {
            $0 + (try payloads.appending(path: $1)
                .resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        return SavedInbox(
            positions: inbox.count, records: inbox.count { !($0 is NSNull) },
            payloadFiles: names.count, payloadBytes: bytes)
    }

    /// Opening state saved by another build checks every record.
    private func fullCheckDuration(_ device: FakeCloudKitDevice) async throws -> Duration {
        let directory = device.directory.appending(path: "cloudkit")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appending(path: "cloudkit-sync-state.json"))
        ) as? [String: Any])
        let clock = ContinuousClock()
        let start = clock.now
        let store = try await CloudKitTransportStateStore.open(
            directory: directory,
            accountRecordName: try XCTUnwrap(manifest["accountRecordName"] as? String),
            zoneName: try XCTUnwrap(manifest["zoneName"] as? String),
            protocolVersion: 2, recordValidationStamp: nil)
        let elapsed = start.duration(to: clock.now)
        await store.retire()
        return elapsed
    }

    private func assertExchanged(
        _ coordinator: NotebookSyncCoordinator, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .exchanged = coordinator.status else {
            return XCTFail("sync did not finish: \(coordinator.status)", file: file, line: line)
        }
    }
}
