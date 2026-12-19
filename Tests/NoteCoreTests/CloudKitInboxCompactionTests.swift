import Foundation
import Synchronization
@testable import NoteCore
import XCTest

final class CloudKitInboxCompactionTests: XCTestCase {
    private let notebookID = UUID()

    private func state(_ records: [SyncRecord]) throws -> CloudKitTransportState {
        var state = CloudKitTransportState(
            accountRecordName: "account", zoneName: "zone", protocolVersion: 2)
        for record in records { try state.appendToInbox(record) }
        return state
    }

    private func record(_ document: NoteDocument) -> SyncRecord {
        SyncRecord(snapshot: document.snapshot(), notebookID: notebookID)
    }

    /// Three full copies of one note, each holding the previous one.
    private func chain() throws -> [SyncRecord] {
        let note = try NoteDocument(noteID: UUID())
        var records = [record(note)]
        for text in ["fictional first", "fictional final"] {
            try note.replaceAll(with: text)
            records.append(record(note))
        }
        return records
    }

    /// The change hashes the inbox holds for each document.
    private func histories(_ state: CloudKitTransportState) throws -> [UUID: Set<String>] {
        var result: [UUID: Set<String>] = [:]
        for record in state.inbox where !record.isChanges {
            result[record.snapshot.noteID, default: []]
                .formUnion(try cleanupHistory(record))
        }
        return result
    }

    func testDropsCopiesICloudDeletedAndKeepsCursorPositions() throws {
        let records = try chain()
        var state = try state(records)
        let first = try state.page(after: nil, limit: 1)
        let plans = try state.proposedSnapshotCleanupPlans()
        try state.persistSnapshotCleanupPlans(plans)
        for plan in plans { state.completeSnapshotCleanup(plan) }
        let before = try histories(state)

        let ids = try state.compactableRecordIDs()
        XCTAssertEqual(ids, Set(records.prefix(2).map(\.id)))
        state.compactInbox(ids)
        XCTAssertNoThrow(try state.validate(expectedProtocolVersion: 2))

        XCTAssertEqual(state.inbox, [records[2]])
        XCTAssertEqual(state.inboxPositionCount, 3)
        XCTAssertEqual(try histories(state), before)
        XCTAssertEqual(try state.page(after: nil, limit: 10).records, [records[2]])
        // A cursor issued before compaction still names the same position.
        XCTAssertEqual(try state.page(after: first.cursor, limit: 10).records, [records[2]])
        XCTAssertFalse(state.hasCompactionCandidates)
        XCTAssertTrue(try state.compactableRecordIDs().isEmpty)
    }

    func testKeepsCopiesICloudStillHas() throws {
        let records = try chain()
        let state = try state(records)
        XCTAssertFalse(state.hasCompactionCandidates)
        XCTAssertTrue(try state.compactableRecordIDs().isEmpty)
    }

    func testKeepsDeletedCopyUntilAKeptCopyCoversIt() throws {
        let base = try NoteDocument(noteID: UUID())
        let left = try NoteDocument(snapshot: base.snapshot())
        let right = try NoteDocument(snapshot: base.snapshot())
        try left.replaceAll(with: "fictional left")
        try right.replaceAll(with: "fictional right")
        let branches = [record(left), record(right)]
        var state = try state(branches)
        state.remoteDeletedSnapshotIDs.formUnion(branches.map(\.id))
        // Neither branch holds the other, so both stay.
        XCTAssertTrue(state.hasCompactionCandidates)
        XCTAssertTrue(try state.compactableRecordIDs().isEmpty)

        try left.merge(right)
        let merged = record(left)
        try state.appendToInbox(merged)
        let before = try histories(state)
        let ids = try state.compactableRecordIDs()
        XCTAssertEqual(ids, Set(branches.map(\.id)))
        state.compactInbox(ids)
        XCTAssertEqual(state.inbox, [merged])
        XCTAssertEqual(try histories(state), before)
    }

    func testCoverIsNeverDroppedInTheSamePass() throws {
        let records = try chain()
        var state = try state(records)
        // Every copy is gone from iCloud; the newest still covers the others.
        state.remoteDeletedSnapshotIDs.formUnion(records.map(\.id))
        let ids = try state.compactableRecordIDs()
        XCTAssertEqual(ids, Set(records.prefix(2).map(\.id)))
    }

    func testProtectedRecordsStay() throws {
        let records = try chain()
        let victim = records[0].id
        var base = try state(records)
        base.remoteDeletedSnapshotIDs.insert(victim)
        XCTAssertEqual(try base.compactableRecordIDs(), [victim])

        var unresolved = base
        unresolved.unresolvedRemoteDeletionRecordIDs.insert(victim)
        XCTAssertTrue(try unresolved.compactableRecordIDs().isEmpty)

        var halted = base
        halted.hasUnexpectedDeletion = true
        XCTAssertFalse(halted.hasCompactionCandidates)
        XCTAssertTrue(try halted.compactableRecordIDs().isEmpty)

        var canonical = base
        canonical.canonicalSnapshotID = victim
        XCTAssertTrue(try canonical.compactableRecordIDs().isEmpty)

        var outbox = base
        outbox.outbox[victim] = records[0]
        XCTAssertTrue(try outbox.compactableRecordIDs().isEmpty)

        var plannedVictim = base
        plannedVictim.pendingSnapshotCleanup[victim] = .init(
            victimID: victim, survivorID: records[2].id)
        XCTAssertTrue(try plannedVictim.compactableRecordIDs().isEmpty)

        var plannedSurvivor = base
        plannedSurvivor.pendingSnapshotCleanup[records[1].id] = .init(
            victimID: records[1].id, survivorID: victim)
        XCTAssertTrue(try plannedSurvivor.compactableRecordIDs().isEmpty)
    }

    func testChangeRecordsGoOnlyOnceAFullCopyHoldsThem() throws {
        let note = try NoteDocument(noteID: UUID())
        try note.replaceAll(with: "fictional start")
        let full = record(note)
        let base = note.snapshot()
        try note.replaceAll(with: "fictional start, then more")
        let next = note.snapshot()
        let changes = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: next, since: base.heads)),
                heads: next.heads, noteID: note.noteID),
            since: base.heads, notebookID: notebookID)
        var state = try state([full, changes])
        state.remoteDeletedSnapshotIDs.formUnion([full.id, changes.id])
        // The change record lacks the changes it builds on, so it can't
        // cover the full copy, and no full copy holds its changes yet.
        XCTAssertTrue(try state.compactableRecordIDs().isEmpty)

        try note.replaceAll(with: "fictional start, then more, and the end")
        let later = record(note)
        try state.appendToInbox(later)
        let ids = try state.compactableRecordIDs()
        XCTAssertEqual(ids, [full.id, changes.id])
        state.compactInbox(ids)
        XCTAssertEqual(state.inbox, [later])
    }

    func testDeletionAndRedeliveryAfterCompaction() throws {
        let records = try chain()
        var state = try state(records)
        state.remoteDeletedSnapshotIDs.insert(records[0].id)
        state.compactInbox(try state.compactableRecordIDs())
        XCTAssertEqual(state.inbox, Array(records.suffix(2)))

        // The engine may report the same deletion again.
        XCTAssertEqual(state.observeRemoteDeletions(
            [records[0].id], bootstrapRecordName: "bootstrap"), 0)
        XCTAssertTrue(state.unresolvedRemoteDeletionRecordIDs.isEmpty)

        // A record that is back in iCloud is received like any new one.
        XCTAssertTrue(try state.appendToInboxIfChanged(records[0]))
        XCTAssertEqual(state.inboxPositionCount, 4)
        XCTAssertFalse(state.remoteDeletedSnapshotIDs.contains(records[0].id))
        XCTAssertNoThrow(try state.validate(expectedProtocolVersion: 2))
    }

    func testUnavailableSweepIsDistinctFromZeroBytesRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "InboxSweep-\(UUID())")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let payloads = root.appending(path: "cloudkit-sync-payloads")
        try manager.createDirectory(at: payloads, withIntermediateDirectories: true)
        let manifest = root.appending(path: "cloudkit-sync-state.json")
        let storage = CloudKitStateDiskStorage(directory: root)
        let empty = try state([])
        XCTAssertNil(storage.removeUnusedPayloads(of: empty, manifestURL: manifest))
        try Data(#"{"inbox":[],"outbox":{}}"#.utf8).write(to: manifest)
        XCTAssertEqual(storage.removeUnusedPayloads(of: empty, manifestURL: manifest), 0)
        let target = root.appending(path: "target")
        try manager.moveItem(at: payloads, to: target)
        let protected = target.appending(path: String(repeating: "a", count: 64) + ".json")
        try Data("kept".utf8).write(to: protected)
        try manager.createSymbolicLink(at: payloads, withDestinationURL: target)
        XCTAssertNil(storage.removeUnusedPayloads(of: empty, manifestURL: manifest))
        XCTAssertTrue(manager.fileExists(atPath: protected.path))
    }

    func testStoreDeletesPayloadFilesNoSavedRecordUses() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "InboxCompaction-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let records = try chain()
        let store = try CloudKitTransportStateStore(
            directory: root, accountRecordName: "account", zoneName: "zone",
            protocolVersion: 2)
        try await store.update { state in
            for record in records { try state.appendToInbox(record) }
            state.remoteDeletedSnapshotIDs.formUnion(records.prefix(2).map(\.id))
        }
        let payloads = root.appending(path: "cloudkit-sync-payloads")
        func names() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: payloads.path))
        }
        XCTAssertEqual(try names().count, 3)
        // Left by an interrupted save, and a file that isn't a payload.
        let orphan = String(repeating: "a", count: 64) + ".json"
        try Data("{}".utf8).write(to: payloads.appending(path: orphan))
        try Data("note".utf8).write(to: payloads.appending(path: "readme.txt"))

        let result = try await store.compactInbox()
        XCTAssertEqual(result.records, 2)
        XCTAssertGreaterThan(try XCTUnwrap(result.bytes), 0)
        let remaining = try names()
        XCTAssertEqual(remaining.count, 2)
        XCTAssertTrue(remaining.contains("readme.txt"))
        XCTAssertFalse(remaining.contains(orphan))

        // Not a file, so never removed, whatever its name.
        let folder = payloads.appending(path: String(repeating: "b", count: 64) + ".json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: folder.appending(path: "inside"))
        _ = try await store.compactInbox()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "inside").path))

        await store.retire()
        let reopened = try CloudKitTransportStateStore(
            directory: root, accountRecordName: "account", zoneName: "zone",
            protocolVersion: 2, recordValidationStamp: nil)
        let saved = await reopened.snapshot()
        XCTAssertEqual(saved.inbox, [records[2]])
        XCTAssertEqual(saved.inboxPositionCount, 3)
    }

    func testStaleStoreKeepsPayloadsTheCurrentManifestUses() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "InboxCompaction-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let records = try chain()
        func open() throws -> CloudKitTransportStateStore {
            try CloudKitTransportStateStore(
                directory: root, accountRecordName: "account", zoneName: "zone",
                protocolVersion: 2)
        }
        let stale = try open()
        let current = try open()
        try await current.update { state in
            try state.appendToInbox(records[0])
            state.outbox[records[1].id] = records[1]
        }
        _ = try await stale.compactInbox()
        await current.retire()
        let reopened = try CloudKitTransportStateStore(
            directory: root, accountRecordName: "account", zoneName: "zone",
            protocolVersion: 2, recordValidationStamp: nil)
        let saved = await reopened.snapshot()
        XCTAssertEqual(saved.inbox, [records[0]])
        XCTAssertEqual(saved.outbox[records[1].id], records[1])
    }

    func testFailedManifestWriteKeepsEveryPayload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "InboxCompaction-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let records = try chain()
        let failing = Mutex(false)
        let store = try CloudKitTransportStateStore(
            directory: root, accountRecordName: "account", zoneName: "zone",
            protocolVersion: 2,
            writeState: { data, url in
                if failing.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try SyncFileIO.replace(data, at: url)
            })
        try await store.update { state in
            for record in records { try state.appendToInbox(record) }
            state.remoteDeletedSnapshotIDs.formUnion(records.prefix(2).map(\.id))
        }
        failing.withLock { $0 = true }
        do {
            _ = try await store.compactInbox()
            XCTFail("compaction saved state although writing failed")
        } catch {}
        let reopened = try CloudKitTransportStateStore(
            directory: root, accountRecordName: "account", zoneName: "zone",
            protocolVersion: 2, recordValidationStamp: nil)
        let saved = await reopened.snapshot()
        XCTAssertEqual(saved.inbox, records)
    }
}
