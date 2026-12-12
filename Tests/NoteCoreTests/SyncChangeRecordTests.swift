import Automerge
import CloudKit
import Foundation
import SmithyRetriesAPI
import TestSupport
import XCTest

@testable import NoteCore
@testable import NoteCoreAWS

/// Records that hold only a note's changes since a version the storage
/// already has, instead of a full copy.
@MainActor
final class SyncChangeRecordTests: XCTestCase {
    // MARK: Records

    func testChangeRecordIdentityBindsItsBaseAndHeads() throws {
        let fixture = try LongNote(keystrokes: 50)
        let record = try fixture.changeRecord(typing: "abc")
        try record.validate()

        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(SyncRecord.self, from: data), record)
        let otherBase = SyncRecord(
            changes: record.snapshot, since: try fixture.later(typing: "z").heads,
            notebookID: fixture.notebookID)
        XCTAssertNotEqual(otherBase.id, record.id)
        let full = SyncRecord(snapshot: record.snapshot, notebookID: fixture.notebookID)
        XCTAssertNotEqual(full.id, record.id)
        XCTAssertThrowsError(try full.validate(), "changes alone aren't a note")
    }

    func testChangesReachingOtherHeadsAreRejected() async throws {
        let fixture = try LongNote(keystrokes: 50)
        let base = fixture.document.snapshot()
        let record = try fixture.changeRecord(typing: "abc")
        let claimingMore = SyncRecord(
            changes: NoteSnapshot(
                data: record.snapshot.data,
                heads: try fixture.later(typing: "abcd").heads,
                noteID: fixture.noteID),
            since: try XCTUnwrap(record.base), notebookID: fixture.notebookID)

        XCTAssertThrowsError(try NoteDocument.applying(changes: claimingMore, to: base))
    }

    func testChangesBringingOtherChangesAreRejected() throws {
        let fixture = try LongNote(keystrokes: 50)
        let base = fixture.document.snapshot()
        let branch = try fixture.document.fork()
        try branch.replaceUTF16(range: NSRange(location: 0, length: 0), with: "other ")
        let typed = try fixture.document.fork()
        try typed.replaceUTF16(range: NSRange(location: 0, length: 0), with: "typed ")
        let typedHeads = typed.heads
        try typed.merge(branch)
        // Claims only the typed branch, which it reaches, but carries both.
        let record = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: typed.snapshot(), since: base.heads)),
                heads: typedHeads, noteID: fixture.noteID),
            since: base.heads, notebookID: fixture.notebookID)

        XCTAssertThrowsError(try NoteDocument.applying(changes: record, to: base))
    }

    func testChangesArrivingBeforeTheirBaseWaitOnDisk() async throws {
        let left = NotebookReplica(directory: temporaryDirectory())
        try await left.createLocalNotebook()
        let notebookID = try XCTUnwrap(left.catalogSnapshot?.notebookID)
        let id = try await left.createNote(
            name: "Long.md", text: String(repeating: "Line of text.\n", count: 40))
        let first = try await storedSnapshot(left, id)
        let editor = try await left.openNote(id)
        try editor.replaceText(in: NSRange(location: 0, length: 0), with: "New ")
        try await editor.flush()
        let second = try await storedSnapshot(left, id)
        try editor.replaceText(in: NSRange(location: 0, length: 0), with: "Newer ")
        try await editor.flush()
        let third = try await storedSnapshot(left, id)
        func changes(_ to: NoteSnapshot, since: NoteSnapshot) throws -> SyncRecord {
            SyncRecord(
                changes: NoteSnapshot(
                    data: try XCTUnwrap(NoteDocument.changes(of: to, since: since.heads)),
                    heads: to.heads, noteID: id),
                since: since.heads, notebookID: notebookID)
        }
        let right = NotebookReplica(directory: temporaryDirectory())
        try await right.acceptSeed(SyncRecord(catalog: try XCTUnwrap(left.catalogSnapshot)))
        let held = right.directory.appending(path: "notes/\(id.uuidString)/changes")

        // Newest first: each waits for the one before.
        try await right.apply(try changes(third, since: second))
        try await right.apply(try changes(second, since: first))
        XCTAssertEqual(try heldFiles(held).count, 2)
        guard case .firstLaunch = await right.noteStorage(id).load() else {
            return XCTFail("Changes alone must not become a note file")
        }

        try await right.apply(SyncRecord(snapshot: first, notebookID: notebookID))

        XCTAssertEqual(try heldFiles(held), [])
        let received = try await storedSnapshot(right, id)
        XCTAssertEqual(received.heads, third.heads)
        XCTAssertEqual(try NoteDocument(snapshot: received).text, editor.text)
    }

    func testOpenNoteKeepsUnsavedTypingWhenChangesArrive() async throws {
        let (left, right, id, notebookID) = try await twoReplicas()
        let sender = try await left.openNote(id)
        let before = try await storedSnapshot(left, id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "remote ")
        try await sender.flush()
        let after = try await storedSnapshot(left, id)
        let record = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: after, since: before.heads)),
                heads: after.heads, noteID: id),
            since: before.heads, notebookID: notebookID)
        let editor = try await right.openNote(id)
        let end = (editor.text as NSString).length
        try editor.replaceText(in: NSRange(location: end, length: 0), with: " local")

        try await right.apply(record)

        XCTAssertTrue(editor.text.hasPrefix("remote "))
        XCTAssertTrue(editor.text.hasSuffix(" local"))
        let saved = try await storedSnapshot(right, id)
        XCTAssertEqual(try NoteDocument(snapshot: saved).text, editor.text)
    }

    func testInvalidChangesLeaveTheOpenNoteAsItWas() async throws {
        let (left, right, id, notebookID) = try await twoReplicas()
        let before = try await storedSnapshot(left, id)
        let sender = try await left.openNote(id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "one ")
        try await sender.flush()
        let one = try await storedSnapshot(left, id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "two ")
        try await sender.flush()
        let two = try await storedSnapshot(left, id)
        // Claims to reach only "one", but carries "two" as well.
        let record = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: two, since: before.heads)),
                heads: one.heads, noteID: id),
            since: before.heads, notebookID: notebookID)
        let editor = try await right.openNote(id)
        let text = editor.text

        do {
            try await right.apply(record)
            XCTFail("Applied changes that bring more than they claim")
        } catch {}

        XCTAssertEqual(editor.text, text)
        let stored = try await storedSnapshot(right, id)
        XCTAssertEqual(stored.heads, before.heads)
    }

    func testChangesHeldBackByAutomergeNeverReachAnOpenNote() async throws {
        try await assertHeldBackChangesStayOut(open: true)
    }

    func testChangesHeldBackByAutomergeNeverReachAStoredNote() async throws {
        try await assertHeldBackChangesStayOut(open: false)
    }

    /// Automerge keeps a change whose dependency is missing in a queue and
    /// applies it once the dependency arrives. A record must not slip one
    /// in that way.
    private func assertHeldBackChangesStayOut(open: Bool) async throws {
        let (left, right, id, notebookID) = try await twoReplicas()
        let sender = try await left.openNote(id)
        let before = try await storedSnapshot(left, id)
        var versions: [NoteSnapshot] = []
        for text in ["A ", "B ", "C "] {
            try sender.replaceText(in: NSRange(location: 0, length: 0), with: text)
            try await sender.flush()
            versions.append(try await storedSnapshot(left, id))
        }
        let (a, b, c) = (versions[0], versions[1], versions[2])
        func data(_ to: NoteSnapshot, since: NoteSnapshot) throws -> Data {
            try XCTUnwrap(NoteDocument.changes(of: to, since: since.heads))
        }
        // Claims to reach "A", and also carries "C", which needs "B".
        let smuggling = SyncRecord(
            changes: NoteSnapshot(
                data: try data(a, since: before) + data(c, since: b), heads: a.heads, noteID: id),
            since: before.heads, notebookID: notebookID)
        let next = SyncRecord(
            changes: NoteSnapshot(data: try data(b, since: a), heads: b.heads, noteID: id),
            since: a.heads, notebookID: notebookID)
        let editor = open ? try await right.openNote(id) : nil

        try await right.apply(smuggling)
        try await right.apply(next)

        try await editor?.flush()
        let stored = try await storedSnapshot(right, id)
        XCTAssertEqual(stored.heads, b.heads)
        XCTAssertEqual(try NoteDocument(snapshot: stored).text, "B A shared text")
        if let editor { XCTAssertEqual(editor.text, "B A shared text") }
    }

    func testChangesRewritingTheNoteItselfAreRefused() async throws {
        let rewrites: [(Document) throws -> Void] = [
            { try $0.put(obj: .ROOT, key: "schemaVersion", value: .Uint(99)) },
            // The editor would keep typing into the old text object.
            { _ = try $0.putObject(obj: .ROOT, key: "text", ty: .Text) },
        ]
        for rewrite in rewrites { for open in [true, false] {
            let (left, right, id, notebookID) = try await twoReplicas()
            let before = try await storedSnapshot(left, id)
            let raw = try Document(before.data)
            try rewrite(raw)
            let record = SyncRecord(
                changes: NoteSnapshot(
                    data: try raw.encodeChangesSince(
                        heads: try XCTUnwrap(NotebookHistoryChecker.changeHashes(before.heads))),
                    heads: Set(raw.heads().map(\.hex)), noteID: id),
                since: before.heads, notebookID: notebookID)
            try record.validate()
            let editor = open ? try await right.openNote(id) : nil

            do {
                try await right.apply(record)
                XCTFail("Applied changes that rewrite the note")
            } catch SyncError.invalidRecord {}

            if let editor {
                try editor.replaceText(in: NSRange(location: 0, length: 0), with: "still ")
                try await editor.flush()
                XCTAssertEqual(editor.text, "still shared text")
            }
            let stored = try await storedSnapshot(right, id)
            XCTAssertEqual(try NoteDocument(snapshot: stored).text, editor?.text ?? "shared text")
        } }
    }

    func testDamagedHeldChangesAreReceivedAgain() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        let right = try await FakeCloudKitDevice.open(root.appending(path: "right"), server: server)
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Note.md", text: "text")
        for device in [left, right] { await device.coordinator.synchronize() }
        let held = right.replica.directory.appending(path: "notes/\(id.uuidString)/changes")
        try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
        let damaged = held.appending(path: "damaged.json")
        try Data("{".utf8).write(to: damaged)
        let editor = try await left.replica.openNote(id)
        try editor.replaceText(in: NSRange(location: 0, length: 0), with: "more ")
        try await editor.flush()
        await left.coordinator.synchronize()

        await right.coordinator.synchronize()
        XCTAssertEqual(
            right.replica.damagedHeldChanges, ["notes/\(id.uuidString)/changes/damaged.json"])
        // Quitting before the next sync must not forget it.
        let restarted = try await right.restarted(server: server)
        await restarted.coordinator.synchronize()

        XCTAssertEqual(restarted.replica.damagedHeldChanges, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
        XCTAssertTrue(restarted.log.entries.contains { $0.event == "replay_missing_history" })
        assertExchanged(restarted.coordinator)
    }

    func testChangesForAnUnreadableNoteAreReceivedAgainLater() async throws {
        let (left, right, id, notebookID) = try await twoReplicas()
        let before = try await storedSnapshot(left, id)
        let sender = try await left.openNote(id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "new ")
        try await sender.flush()
        let after = try await storedSnapshot(left, id)
        let record = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: after, since: before.heads)),
                heads: after.heads, noteID: id),
            since: before.heads, notebookID: notebookID)
        let folder = right.directory.appending(path: "notes/\(id.uuidString)")
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path)
        where file.hasSuffix(".automerge") {
            try Data("damaged".utf8).write(to: folder.appending(path: file))
        }

        // Not held as if its base were missing: the coordinator skips the
        // note and replays once it's readable.
        do {
            try await right.apply(record)
            XCTFail("Applied changes to an unreadable note")
        } catch NotebookReplicaError.noteUnavailable(let unavailable) {
            XCTAssertEqual(unavailable, id)
        }
        XCTAssertEqual(try heldFiles(folder.appending(path: "changes")), [])
    }

    func testChangesForANoteOpenForRecoveryAreReceivedAgainLater() async throws {
        let (left, right, id, notebookID) = try await twoReplicas()
        let before = try await storedSnapshot(left, id)
        let sender = try await left.openNote(id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "new ")
        try await sender.flush()
        let after = try await storedSnapshot(left, id)
        let record = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: after, since: before.heads)),
                heads: after.heads, noteID: id),
            since: before.heads, notebookID: notebookID)
        // A local edit leaves a readable previous file behind a damaged
        // current one, so the note opens for recovery.
        let local = try await right.openNote(id)
        try local.replaceText(in: NSRange(location: 0, length: 0), with: "local ")
        try await local.flush()
        try Data("damaged".utf8).write(to: right.noteStorage(id).currentURL)
        let reopened = NotebookReplica(directory: right.directory)
        try await reopened.load()
        let recovering = try await reopened.openNote(id, allowingRecovery: true)
        guard case .recoveryRequired = recovering.status else {
            return XCTFail("Expected a recovery session")
        }

        do {
            try await reopened.apply(record)
            XCTFail("Held changes for a note that needs recovery")
        } catch NotebookReplicaError.noteUnavailable(let unavailable) {
            XCTAssertEqual(unavailable, id)
        }
        XCTAssertEqual(try heldFiles(right.directory.appending(
            path: "notes/\(id.uuidString)/changes")), [])
    }

    func testHeldChangesFromAReplacedNotebookAreDropped() async throws {
        let (left, right, id, _) = try await twoReplicas()
        let before = try await storedSnapshot(left, id)
        let sender = try await left.openNote(id)
        try sender.replaceText(in: NSRange(location: 0, length: 0), with: "replaced ")
        try await sender.flush()
        let after = try await storedSnapshot(left, id)
        let foreign = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: after, since: before.heads)),
                heads: after.heads, noteID: id),
            since: before.heads, notebookID: UUID())
        let held = right.directory.appending(path: "notes/\(id.uuidString)/changes")
        try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
        try JSONEncoder().encode(foreign).write(to: held.appending(path: "\(foreign.id).json"))

        try await right.apply(SyncRecord(snapshot: before, notebookID: try XCTUnwrap(
            right.catalogSnapshot?.notebookID)))

        XCTAssertEqual(try heldFiles(held), [])
        XCTAssertEqual(right.damagedHeldChanges, [])
        let stored = try await storedSnapshot(right, id)
        XCTAssertEqual(try NoteDocument(snapshot: stored).text, "shared text")
    }

    func testCloudKitRefusesAnEarlyChangeRecordWithoutBlockingSync() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let device = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        device.coordinator.sendsChangeRecords = false
        await device.coordinator.synchronize()
        let id = try await device.replica.createNote(name: "Note.md", text: "text")
        await device.coordinator.synchronize()
        let before = try await storedSnapshot(device.replica, id)
        let editor = try await device.replica.openNote(id)
        try editor.replaceText(in: NSRange(location: 0, length: 0), with: "more ")
        try await editor.flush()
        let after = try await storedSnapshot(device.replica, id)
        let early = SyncRecord(
            changes: NoteSnapshot(
                data: try XCTUnwrap(NoteDocument.changes(of: after, since: before.heads)),
                heads: after.heads, noteID: id),
            since: before.heads, notebookID: try XCTUnwrap(device.replica.catalogSnapshot?.notebookID))

        do {
            try await device.transport.publish(early)
            XCTFail("Published a change record below format 3")
        } catch SyncError.invalidRecord {}

        await device.coordinator.synchronize()
        assertExchanged(device.coordinator)
        XCTAssertEqual(changeRecords(server), [])
    }

    func testLegacyRecoveryAcceptsAChangeRecordThatIsStillStored() throws {
        let fixture = try LongNote(keystrokes: 50)
        let full = SyncRecord(snapshot: fixture.document.snapshot(), notebookID: fixture.notebookID)
        let changes = try fixture.changeRecord(typing: "abc")
        var proof = CloudKitSnapshotRecoveryProof(requiredRecords: [full, changes])

        // No full copy holds the changes yet; the change record stands for
        // itself, and still covers nothing else.
        XCTAssertEqual(Set(try proof.candidates(in: [full, changes]).map(\.id)),
                       [full.id, changes.id])
        try proof.confirm(changes)
        XCTAssertEqual(proof.uncovered.map(\.id), [full.id])
        try proof.confirm(full)
        XCTAssertTrue(proof.isComplete)
    }

    // MARK: Sync over CloudKit

    func testLongNoteSendsChangeRecordsOnceTheStorageAcceptsThem() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        let right = try await FakeCloudKitDevice.open(root.appending(path: "right"), server: server)
        left.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Long.md")
        try await addHistory(to: left.replica, id, keystrokes: 4_000)
        let editor = try await left.replica.openNote(id)

        // The first pass raises the format with the catalog; the note goes
        // as a full copy.
        await left.coordinator.synchronize()
        assertExchanged(left.coordinator)
        XCTAssertEqual(changeRecords(server).count, 0)
        XCTAssertEqual(try readerVersion(server), 3)
        XCTAssertEqual(try left.replica.catalogFormat, 3)

        try type("more", into: editor)
        try await editor.flush()
        await left.coordinator.synchronize()
        assertExchanged(left.coordinator)
        XCTAssertEqual(changeRecords(server).count, 1)
        let full = try await storedSnapshot(left.replica, id)
        let sent = try XCTUnwrap(changeRecords(server).first?["document"] as? CKAsset)
        let sentBytes = try Data(contentsOf: try XCTUnwrap(sent.fileURL)).count
        XCTAssertLessThan(sentBytes * 2, full.data.count)

        await right.coordinator.synchronize()
        assertExchanged(right.coordinator)
        let received = try await right.replica.openNote(id)
        XCTAssertEqual(received.text, editor.text)

        // Both sides settle without sending anything more.
        await left.coordinator.synchronize()
        await right.coordinator.synchronize()
        assertExchanged(left.coordinator)
        assertExchanged(right.coordinator)
        XCTAssertEqual(changeRecords(server).count, 1)
    }

    func testEditsOnBothSidesMergeThroughChangeRecords() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        let right = try await FakeCloudKitDevice.open(root.appending(path: "right"), server: server)
        left.coordinator.sendsChangeRecords = true
        right.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(
            name: "Long.md", text: String(repeating: "Line of text.\n", count: 20))
        try await addHistory(to: left.replica, id, keystrokes: 3_000)
        let leftEditor = try await left.replica.openNote(id)
        for device in [left, right, left] { await device.coordinator.synchronize() }
        let rightEditor = try await right.replica.openNote(id)

        try leftEditor.replaceText(in: NSRange(location: 0, length: 0), with: "left ")
        try rightEditor.replaceText(in: NSRange(location: 0, length: 0), with: "right ")
        try await leftEditor.flush()
        try await rightEditor.flush()
        for device in [left, right, left, right] { await device.coordinator.synchronize() }

        XCTAssertEqual(leftEditor.text, rightEditor.text)
        XCTAssertTrue(leftEditor.text.contains("left "))
        XCTAssertTrue(leftEditor.text.contains("right "))
        XCTAssertEqual(changeRecords(server).count, 2)
        assertExchanged(left.coordinator)
        assertExchanged(right.coordinator)
    }

    func testShortNotesStayFullCopies() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        left.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Short.md", text: "one")
        await left.coordinator.synchronize()
        let editor = try await left.replica.openNote(id)
        for word in [" two", " three"] {
            try type(word, into: editor)
            try await editor.flush()
            await left.coordinator.synchronize()
            assertExchanged(left.coordinator)
        }
        XCTAssertEqual(changeRecords(server).count, 0)
    }

    func testChangeRecordsStopForAFullCopyWellBeforeTheyOutgrowIt() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        left.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Long.md")
        try await addHistory(to: left.replica, id, keystrokes: 5_000)
        let editor = try await left.replica.openNote(id)
        await left.coordinator.synchronize()

        var sentChanges = 0
        for _ in 0..<12 {
            let before = changeRecords(server).count
            try type("abcdefghij", into: editor)
            try await editor.flush()
            await left.coordinator.synchronize()
            assertExchanged(left.coordinator)
            if changeRecords(server).count > before { sentChanges += 1 } else { break }
        }
        // About 1.5 KB of changes per round against a full copy of a few
        // KB: a full copy follows after a few rounds.
        XCTAssertGreaterThan(sentChanges, 0)
        XCTAssertLessThan(sentChanges, 12)
    }

    func testDeviceThatDoesNotSendChangeRecordsStillReadsThem() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        let right = try await FakeCloudKitDevice.open(root.appending(path: "right"), server: server)
        left.coordinator.sendsChangeRecords = true
        right.coordinator.sendsChangeRecords = false
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Long.md")
        try await addHistory(to: left.replica, id, keystrokes: 4_000)
        let editor = try await left.replica.openNote(id)
        await left.coordinator.synchronize()
        await right.coordinator.synchronize()
        let rightEditor = try await right.replica.openNote(id)

        try type(" from left", into: editor)
        try await editor.flush()
        await left.coordinator.synchronize()
        try rightEditor.replaceText(in: NSRange(location: 0, length: 0), with: "from right ")
        try await rightEditor.flush()
        for device in [right, left, right] { await device.coordinator.synchronize() }

        XCTAssertEqual(rightEditor.text, editor.text)
        XCTAssertTrue(editor.text.hasPrefix("from right "))
        XCTAssertTrue(editor.text.hasSuffix(" from left"))
        XCTAssertEqual(changeRecords(server).count, 1, "only the left device sends them")
    }

    func testNewDeviceJoinsANotebookWithChangeRecords() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        left.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Long.md")
        try await addHistory(to: left.replica, id, keystrokes: 4_000)
        let editor = try await left.replica.openNote(id)
        await left.coordinator.synchronize()
        for word in [" one", " two", " three"] {
            try type(word, into: editor)
            try await editor.flush()
            await left.coordinator.synchronize()
        }
        XCTAssertGreaterThanOrEqual(changeRecords(server).count, 2)

        let fresh = try await FakeCloudKitDevice.open(root.appending(path: "fresh"), server: server)
        await fresh.coordinator.synchronize()
        assertExchanged(fresh.coordinator)
        let received = try await fresh.replica.openNote(id)
        XCTAssertEqual(received.text, editor.text)
    }

    func testCleanupRemovesChangeRecordsOnlyOnceAFullCopyHoldsThem() async throws {
        let root = temporaryDirectory()
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let left = try await FakeCloudKitDevice.open(root.appending(path: "left"), server: server)
        left.coordinator.sendsChangeRecords = true
        await left.coordinator.synchronize()
        let id = try await left.replica.createNote(name: "Long.md")
        try await addHistory(to: left.replica, id, keystrokes: 4_000)
        let editor = try await left.replica.openNote(id)
        await left.coordinator.synchronize()
        for word in [" one", " two"] {
            try type(word, into: editor)
            try await editor.flush()
            await left.coordinator.synchronize()
        }
        XCTAssertEqual(changeRecords(server).count, 2)

        // No full copy holds them yet.
        _ = try await left.coordinator.cleanupSnapshots()
        XCTAssertEqual(changeRecords(server).count, 2)

        // More typing until a full copy goes, which holds all of them.
        var sent = changeRecords(server).count
        for _ in 0..<20 {
            try type(String(repeating: "x", count: 30), into: editor)
            try await editor.flush()
            await left.coordinator.synchronize()
            guard changeRecords(server).count > sent else { break }
            sent = changeRecords(server).count
        }
        XCTAssertEqual(changeRecords(server).count, sent)
        _ = try await left.coordinator.cleanupSnapshots()
        XCTAssertEqual(changeRecords(server).count, 0)
        XCTAssertEqual(noteRecords(server, id).count, 1)

        let fresh = try await FakeCloudKitDevice.open(root.appending(path: "fresh"), server: server)
        await fresh.coordinator.synchronize()
        assertExchanged(fresh.coordinator)
        let freshText = try await fresh.replica.openNote(id).text
        XCTAssertEqual(freshText, editor.text)
    }

    // MARK: Sync over S3

    func testS3RefusesChangeRecordsUntilItsFormatAllowsThem() async throws {
        let server = FakeS3Server()
        let transport = s3Transport(server, device: "left", root: temporaryDirectory())
        let catalog = try NotebookCatalogDocument()
        _ = try await transport.bootstrap(proposing: SyncRecord(catalog: catalog.snapshot()))
        let fixture = try LongNote(keystrokes: 50, notebookID: catalog.notebookID)
        try await transport.publish(SyncRecord(
            snapshot: fixture.document.snapshot(), notebookID: catalog.notebookID))
        let changes = try fixture.changeRecord(typing: "abc")
        let format = try await transport.changeRecordFormat()
        XCTAssertEqual(format, .needsFormat)

        do {
            try await transport.publish(changes)
            XCTFail("Published a change record into a format 1 folder")
        } catch {}
        XCTAssertEqual(
            server.keys(bucket: "notes", prefix: "meh/meh-notebook/records/"
                + fixture.noteID.uuidString.lowercased()).count, 1)

        try catalog.raiseSchemaVersion(to: 3)
        try await transport.publish(SyncRecord(catalog: catalog.snapshot()))
        let raised = try await transport.changeRecordFormat()
        XCTAssertEqual(raised, .accepted)
        try await transport.publish(changes)
    }

    func testS3DevicesSyncAndCleanUpChangeRecords() async throws {
        let server = FakeS3Server()
        let root = temporaryDirectory()
        let left = NotebookReplica(directory: root.appending(path: "left"))
        let right = NotebookReplica(directory: root.appending(path: "right"))
        let a = NotebookSyncCoordinator(
            replica: left, transport: s3Transport(server, device: "left", root: root))
        a.sendsChangeRecords = true
        let b = NotebookSyncCoordinator(
            replica: right, transport: s3Transport(server, device: "right", root: root))
        await a.synchronize()
        let id = try await left.createNote(name: "Long.md")
        try await addHistory(to: left, id, keystrokes: 4_000)
        let editor = try await left.openNote(id)
        await a.synchronize()
        for word in [" one", " two"] {
            try type(word, into: editor)
            try await editor.flush()
            await a.synchronize()
            assertExchanged(a)
        }
        let prefix = "meh/meh-notebook/records/" + id.uuidString.lowercased()
        func storedChanges() throws -> Int {
            try server.keys(bucket: "notes", prefix: prefix).filter { key in
                let data = try XCTUnwrap(server.object(bucket: "notes", key: key))
                return try JSONDecoder().decode(SyncRecord.self, from: data).isChanges
            }.count
        }
        XCTAssertEqual(try storedChanges(), 2)

        await b.synchronize()
        assertExchanged(b)
        var rightText = try await right.openNote(id).text
        XCTAssertEqual(rightText, editor.text)

        _ = try await a.cleanupSnapshots()
        XCTAssertEqual(try storedChanges(), 2, "no full copy holds them yet")
        var sent = try storedChanges()
        for _ in 0..<20 {
            try type(String(repeating: "x", count: 30), into: editor)
            try await editor.flush()
            await a.synchronize()
            guard try storedChanges() > sent else { break }
            sent = try storedChanges()
        }
        _ = try await a.cleanupSnapshots()
        XCTAssertEqual(try storedChanges(), 0)
        XCTAssertEqual(server.keys(bucket: "notes", prefix: prefix).count, 1)
        await b.synchronize()
        rightText = try await right.openNote(id).text
        XCTAssertEqual(rightText, editor.text)
    }

    func testS3UploadsAFullCopyAgainOnceItIsGone() async throws {
        let server = FakeS3Server()
        let root = temporaryDirectory()
        let left = NotebookReplica(directory: root.appending(path: "left"))
        let a = NotebookSyncCoordinator(
            replica: left,
            transport: s3Transport(server, device: "left", root: root, verificationInterval: 0))
        a.sendsChangeRecords = true
        await a.synchronize()
        let id = try await left.createNote(name: "Long.md")
        try await addHistory(to: left, id, keystrokes: 4_000)
        let editor = try await left.openNote(id)
        await a.synchronize()
        assertExchanged(a)

        let prefix = "meh/meh-notebook/records/" + id.uuidString.lowercased() + "/"
        let baseKey = try XCTUnwrap(server.keys(bucket: "notes", prefix: prefix).first)
        try type(" one", into: editor)
        try await editor.flush()
        await a.synchronize()
        assertExchanged(a)
        let deltaKey = try XCTUnwrap(
            server.keys(bucket: "notes", prefix: prefix).first { $0 != baseKey })
        let delta = try JSONDecoder().decode(SyncRecord.self, from: XCTUnwrap(
            server.object(bucket: "notes", key: deltaKey)))
        XCTAssertTrue(delta.isChanges)

        server.setObject(nil, bucket: "notes", key: baseKey)
        _ = try await a.cleanupSnapshots()
        try type(" two", into: editor)
        try await editor.flush()
        await a.synchronize()
        assertExchanged(a)

        let right = NotebookReplica(directory: root.appending(path: "right"))
        let b = NotebookSyncCoordinator(
            replica: right, transport: s3Transport(server, device: "right", root: root))
        await b.synchronize()
        assertExchanged(b)
        let received = try await right.openNote(id)
        XCTAssertEqual(received.text, editor.text)
        XCTAssertFalse(received.isWaitingForRemoteBody)
    }

    func testS3CleanupKeepsAFullCopyWhoseReplacementIsDamaged() async throws {
        let server = FakeS3Server()
        let root = temporaryDirectory()
        let left = NotebookReplica(directory: root.appending(path: "left"))
        let a = NotebookSyncCoordinator(
            replica: left, transport: s3Transport(server, device: "left", root: root))
        a.sendsChangeRecords = false
        await a.synchronize()
        let id = try await left.createNote(name: "Long.md")
        try await addHistory(to: left, id, keystrokes: 4_000)
        let editor = try await left.openNote(id)
        await a.synchronize()
        let prefix = "meh/meh-notebook/records/" + id.uuidString.lowercased() + "/"
        let base = try XCTUnwrap(server.keys(bucket: "notes", prefix: prefix).first)
        a.sendsChangeRecords = true
        try type(" one", into: editor)
        try await editor.flush()
        await a.synchronize() // Format upgrade pass still sends a full copy.
        let replacement = try XCTUnwrap(
            server.keys(bucket: "notes", prefix: prefix).first { $0 != base })
        try type(" two", into: editor)
        try await editor.flush()
        await a.synchronize()
        assertExchanged(a)
        XCTAssertEqual(server.keys(bucket: "notes", prefix: prefix).count, 3)

        let data = try XCTUnwrap(server.object(bucket: "notes", key: replacement))
        var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        invalid["protocolVersion"] = 1
        server.setObject(try JSONSerialization.data(withJSONObject: invalid),
                         bucket: "notes", key: replacement)
        _ = try await a.cleanupSnapshots()
        XCTAssertNotNil(server.object(bucket: "notes", key: base))
    }

    func testS3FormatLoweredByAnOlderWriterIsRaisedAgain() async throws {
        let server = FakeS3Server()
        let root = temporaryDirectory()
        let left = NotebookReplica(directory: root.appending(path: "left"))
        let transport = s3Transport(server, device: "left", root: root)
        let a = NotebookSyncCoordinator(replica: left, transport: transport)
        a.sendsChangeRecords = false
        await a.synchronize()
        let id = try await left.createNote(name: "Long.md")
        try await addHistory(to: left, id, keystrokes: 4_000)
        let editor = try await left.openNote(id)
        await a.synchronize()
        assertExchanged(a)

        let pause = PauseFormatPut()
        addTeardownBlock { await pause.resume() }
        let old = s3Transport(server, device: "old", root: root, pause: pause)
        let catalog = try NotebookCatalogDocument(snapshot: XCTUnwrap(left.catalogSnapshot))
        try catalog.raiseSchemaVersion(to: 2)
        let v2 = SyncRecord(catalog: catalog.snapshot())
        let oldWrite = await pause.start { try await old.publish(v2) }
        // The format read returned 1.
        guard await pause.waitUntilPaused() else {
            try await oldWrite.value
            return XCTFail("The write ended before its format write")
        }

        a.sendsChangeRecords = true
        await a.synchronize()
        assertExchanged(a)
        try type(" one", into: editor)
        try await editor.flush()
        await a.synchronize()
        assertExchanged(a)
        let prefix = "meh/meh-notebook/records/" + id.uuidString.lowercased() + "/"
        let records = try server.keys(bucket: "notes", prefix: prefix).map {
            try JSONDecoder().decode(SyncRecord.self, from: XCTUnwrap(
                server.object(bucket: "notes", key: $0)))
        }
        XCTAssertEqual(records.filter(\.isChanges).count, 1)
        let key = "meh/meh-notebook/format.json"
        let before = try XCTUnwrap(server.object(bucket: "notes", key: key))

        // The stale format-2 PUT finishes but the process never logs its catalog.
        server.failNextPuts(1, with: .init(status: 403, code: "AccessDenied"),
                            prefix: "meh/meh-notebook/log/")
        await pause.resume()
        do {
            try await oldWrite.value
            XCTFail("Expected the old writer's log PUT to fail")
        } catch { }
        await a.synchronize()
        assertExchanged(a)
        let after = try XCTUnwrap(server.object(bucket: "notes", key: key))
        func readerVersion(_ data: Data) throws -> Int? {
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["minimumReaderVersion"] as? Int
        }
        XCTAssertEqual(try readerVersion(before), 3)
        XCTAssertEqual(try readerVersion(after), 3)
        let format = try await transport.changeRecordFormat()
        XCTAssertEqual(format, .accepted)
    }

    func testS3DevicesRaisingTheFormatTogetherStayReadable() async throws {
        let server = FakeS3Server()
        let root = temporaryDirectory()
        let left = NotebookReplica(directory: root.appending(path: "left"))
        let a = NotebookSyncCoordinator(
            replica: left, transport: s3Transport(server, device: "left", root: root))
        a.sendsChangeRecords = false
        await a.synchronize()
        let id = try await left.createNote(name: "Long.md")
        try await addHistory(to: left, id, keystrokes: 4_000)
        let editor = try await left.openNote(id)
        await a.synchronize()

        let pause = PauseFormatPut()
        addTeardownBlock { await pause.resume() }
        let peer = s3Transport(server, device: "peer", root: root, pause: pause)
        let catalog = try NotebookCatalogDocument(snapshot: XCTUnwrap(left.catalogSnapshot))
        try catalog.raiseSchemaVersion(to: 3)
        let raised = SyncRecord(catalog: catalog.snapshot())
        let otherRaise = await pause.start { try await peer.publish(raised) }
        guard await pause.waitUntilPaused() else {
            try await otherRaise.value
            return XCTFail("The write ended before its format write")
        }
        a.sendsChangeRecords = true
        await a.synchronize()
        await pause.resume()
        try await otherRaise.value

        try type(" one", into: editor)
        try await editor.flush()
        await a.synchronize()
        assertExchanged(a)
        let prefix = "meh/meh-notebook/records/" + id.uuidString.lowercased() + "/"
        let records = try server.keys(bucket: "notes", prefix: prefix).map {
            try JSONDecoder().decode(SyncRecord.self, from: XCTUnwrap(
                server.object(bucket: "notes", key: $0)))
        }
        XCTAssertEqual(records.filter(\.isChanges).count, 1)
        let right = NotebookReplica(directory: root.appending(path: "right"))
        let b = NotebookSyncCoordinator(
            replica: right, transport: s3Transport(server, device: "right", root: root))
        await b.synchronize()
        assertExchanged(b)
        let received = try await right.openNote(id)
        XCTAssertEqual(received.text, editor.text)
    }

    // MARK: Helpers

    private struct LongNote {
        let notebookID: UUID
        let document: NoteDocument
        var noteID: UUID { document.noteID }

        init(keystrokes: Int, notebookID: UUID = UUID()) throws {
            self.notebookID = notebookID
            document = try NoteDocument(text: "")
            for index in 0..<keystrokes {
                try document.replaceUTF16(
                    range: NSRange(location: index, length: 0), with: "w")
            }
        }

        func later(typing text: String) throws -> NoteSnapshot {
            let copy = try document.fork()
            var length = (try copy.text as NSString).length
            for character in text {
                try copy.replaceUTF16(
                    range: NSRange(location: length, length: 0), with: String(character))
                length += 1
            }
            return copy.snapshot()
        }

        func changeRecord(typing text: String) throws -> SyncRecord {
            let base = document.snapshot()
            let next = try later(typing: text)
            return SyncRecord(
                changes: NoteSnapshot(
                    data: try XCTUnwrap(NoteDocument.changes(of: next, since: base.heads)),
                    heads: next.heads, noteID: noteID),
                since: base.heads, notebookID: notebookID)
        }
    }

    /// Two devices with the same note, as after a sync.
    private func twoReplicas() async throws -> (NotebookReplica, NotebookReplica, UUID, UUID) {
        let left = NotebookReplica(directory: temporaryDirectory())
        try await left.createLocalNotebook()
        let notebookID = try XCTUnwrap(left.catalogSnapshot?.notebookID)
        let id = try await left.createNote(name: "Note.md", text: "shared text")
        let right = NotebookReplica(directory: temporaryDirectory())
        try await right.acceptSeed(SyncRecord(catalog: try XCTUnwrap(left.catalogSnapshot)))
        try await right.apply(SyncRecord(snapshot: try await storedSnapshot(left, id), notebookID: notebookID))
        return (left, right, id, notebookID)
    }

    /// One change per keystroke, written straight to the stored note.
    private func addHistory(to replica: NotebookReplica, _ id: UUID, keystrokes: Int) async throws {
        let storage = replica.noteStorage(id)
        let document = try NoteDocument(snapshot: try await storedSnapshot(replica, id))
        var length = (try document.text as NSString).length
        for index in 0..<keystrokes {
            try document.replaceUTF16(
                range: NSRange(location: length, length: 0),
                with: index.isMultiple(of: 60) ? "\n" : "w")
            length += 1
        }
        try await storage.save(document.snapshot())
    }

    /// One edit per character, as the editor records typing.
    private func type(_ text: String, into editor: NoteSession) throws {
        for character in text {
            let length = (editor.text as NSString).length
            try editor.replaceText(
                in: NSRange(location: length, length: 0), with: String(character))
        }
    }

    private func storedSnapshot(_ replica: NotebookReplica, _ id: UUID) async throws -> NoteSnapshot {
        let loaded = await replica.noteStorage(id).load()
        guard case .current(let snapshot) = loaded else {
            XCTFail("note \(id) is not stored: \(loaded)")
            throw SyncError.invalidRecord
        }
        return snapshot
    }

    private func heldFiles(_ directory: URL) throws -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func changeRecords(_ server: FakeCloudKitServer) -> [CKRecord] {
        server.storedRecords.filter { $0["base"] != nil }
    }

    private func noteRecords(_ server: FakeCloudKitServer, _ id: UUID) -> [CKRecord] {
        server.storedRecords.filter {
            ($0["documentID"] as? String) == id.uuidString && ($0["kind"] as? String) == "note"
        }
    }

    private func readerVersion(_ server: FakeCloudKitServer) throws -> UInt64 {
        let canonical = try XCTUnwrap(server.storedRecords.first {
            $0.recordID.recordName == "canonical-notebook-v2"
        })
        return try CloudKitNotebookFormatGate.read(canonical).minimumReaderVersion
    }

    private func assertExchanged(
        _ coordinator: NotebookSyncCoordinator, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .exchanged = coordinator.status else {
            return XCTFail("Expected an exchange, got \(coordinator.status)", file: file, line: line)
        }
    }

    private func s3Transport(
        _ server: FakeS3Server, device: String, root: URL,
        verificationInterval: TimeInterval = 24 * 60 * 60, pause: PauseFormatPut? = nil
    ) -> S3SyncTransport {
        let configuration = S3SyncConfiguration(
            endpoint: server.endpoint, region: "us-east-1", bucket: "notes", prefix: "meh")
        let client = AWSS3Client(
            configuration: configuration,
            credentials: S3Credentials(
                accessKeyID: "AKIAIOSFODNN7EXAMPLE",
                secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
            session: server.session, timeout: 30,
            maxAttempts: AWSS3Client.maxAttempts, retryBackoff: NoBackoff())
        return S3SyncTransport(
            configuration: configuration,
            client: pause.map { PausedS3Client(client: client, pause: $0) } as (any S3Client)?
                ?? client,
            stateDirectory: root.appending(path: "s3-\(device)"),
            verificationInterval: verificationInterval)
    }
}

private struct NoBackoff: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval { 0 }
}

private actor PauseFormatPut {
    private var arrived = false
    private var ended = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    /// Runs a write that should reach the paused format PUT.
    func start(_ write: @escaping @Sendable () async throws -> Void) -> Task<Void, Error> {
        Task {
            defer { Task { await self.end() } }
            try await write()
        }
    }

    func pause() async {
        arrived = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { release = $0 }
    }

    /// False when the write ended without reaching the format PUT.
    func waitUntilPaused() async -> Bool {
        if !arrived && !ended { await withCheckedContinuation { arrival = $0 } }
        return arrived
    }

    private func end() {
        ended = true
        arrival?.resume()
        arrival = nil
    }

    func resume() {
        release?.resume()
        release = nil
    }
}

private struct PausedS3Client: S3Client {
    let client: AWSS3Client
    let pause: PauseFormatPut
    var busyReplyCount: Int { client.busyReplyCount }

    func get(_ key: String) async throws -> Data? { try await client.get(key) }
    func delete(_ key: String) async throws { try await client.delete(key) }

    func put(_ key: String, _ data: Data, ifNoneMatch: Bool) async throws -> S3PutResult {
        if key.hasSuffix("/format.json"), !ifNoneMatch { await pause.pause() }
        return try await client.put(key, data, ifNoneMatch: ifNoneMatch)
    }

    func listObjects(prefix: String, delimiter: String?, startAfter: String?,
                     continuationToken: String?, maxKeys: Int) async throws -> S3Listing {
        try await client.listObjects(prefix: prefix, delimiter: delimiter, startAfter: startAfter,
                                     continuationToken: continuationToken, maxKeys: maxKeys)
    }
}
