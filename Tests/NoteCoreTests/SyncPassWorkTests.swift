import Foundation
import XCTest

@testable import NoteCore

/// Work a sync pass skips or moves off the main thread, and the results
/// that must not change because of it.
@MainActor
final class SyncPassWorkTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    // MARK: Merging into an open note

    func testBackgroundMergeKeepsUnsavedTypingAndAddsRemoteChanges() async throws {
        let storage = NoteFileStorage(directory: directory())
        let base = try NoteDocument(text: "shared\n")
        try await storage.save(base.snapshot())
        let session = NoteSession(storage: storage)
        await session.load()
        let remote = try base.fork()
        try remote.replaceUTF16(range: NSRange(location: 0, length: 0), with: "remote ")

        try session.replaceText(in: NSRange(location: 7, length: 0), with: "local")
        try await session.mergeRemoteInBackground(remote.snapshot())

        let expected = try base.fork()
        try expected.replaceUTF16(range: NSRange(location: 7, length: 0), with: "local")
        try expected.merge(remote)
        XCTAssertEqual(session.text, try expected.text)
        try await session.flush()
        guard case .current(let saved) = await storage.load() else {
            return XCTFail("Expected the merged note on disk")
        }
        XCTAssertEqual(try NoteDocument(snapshot: saved).text, try expected.text)
    }

    func testBackgroundMergeKeepsTypingThatArrivesWhileItRuns() async throws {
        let storage = NoteFileStorage(directory: directory())
        let base = try NoteDocument(text: "shared\n")
        try await storage.save(base.snapshot())
        let session = NoteSession(storage: storage)
        await session.load()
        let remote = try base.fork()
        try remote.replaceUTF16(range: NSRange(location: 0, length: 0), with: "remote ")

        let merge = Task { try await session.mergeRemoteInBackground(remote.snapshot()) }
        await Task.yield()
        try session.replaceText(
            in: NSRange(location: (session.text as NSString).length, length: 0), with: "typed")
        try await merge.value

        XCTAssertTrue(session.text.hasPrefix("remote shared"))
        XCTAssertTrue(session.text.hasSuffix("typed"))
    }

    func testBackgroundMergeRejectsUnrelatedHistory() async throws {
        let storage = NoteFileStorage(directory: directory())
        let local = try NoteDocument(text: "local")
        try await storage.save(local.snapshot())
        let session = NoteSession(storage: storage)
        await session.load()
        let unrelated = try NoteDocument(noteID: local.noteID, text: "other")

        do {
            try await session.mergeRemoteInBackground(unrelated.snapshot())
            XCTFail("Unrelated histories must not merge")
        } catch {
            XCTAssertEqual(error as? SyncError, .disconnectedHistory)
        }
        XCTAssertEqual(session.text, "local")
    }

    func testMergeOfConcurrentEditsStillFindsSharedHistory() throws {
        let base = try NoteDocument(text: "shared")
        let left = try base.fork()
        let right = try base.fork()
        try left.replaceUTF16(range: NSRange(location: 0, length: 0), with: "left ")
        try right.replaceUTF16(range: NSRange(location: 6, length: 0), with: " right")

        // Neither side has the other's latest change.
        XCTAssertFalse(left.contains(heads: right.heads))
        XCTAssertFalse(right.contains(heads: left.heads))
        try left.merge(right)
        XCTAssertEqual(try left.text, "left shared right")
    }

    // MARK: Knowing a saved note's history

    func testStorageKnowsHistoryOfVersionsItReplaced() async throws {
        let storage = NoteFileStorage(directory: directory())
        let document = try NoteDocument(text: "one")
        let first = document.snapshot()
        try await storage.save(first)
        try document.replaceAll(with: "two")
        let second = document.snapshot()
        try await storage.save(second)
        try document.replaceAll(with: "three")
        let third = document.snapshot()
        try await storage.save(third)

        var known = await storage.knownHistory(of: third.data, contains: first.heads)
        XCTAssertEqual(known, true)
        known = await storage.knownHistory(of: third.data, contains: second.heads)
        XCTAssertEqual(known, true)
        known = await storage.knownHistory(of: third.data, contains: third.heads)
        XCTAssertEqual(known, true)
        // Unknown is not the same as missing: the caller decodes instead.
        let other = try NoteDocument(noteID: document.noteID, text: "other")
        known = await storage.knownHistory(of: third.data, contains: other.heads)
        XCTAssertNil(known)
        known = await storage.knownHistory(of: second.data, contains: first.heads)
        XCTAssertNil(known)
    }

    func testStorageForgetsReplacedVersionsAfterOutsideChange() async throws {
        let storage = NoteFileStorage(directory: directory())
        let document = try NoteDocument(text: "one")
        let first = document.snapshot()
        try await storage.save(first)
        try document.replaceAll(with: "two")
        let second = document.snapshot()
        try await storage.save(second)

        // Another writer puts the first version back; this storage did not
        // see the second version being replaced.
        try first.data.write(to: storage.currentURL, options: .atomic)
        try document.replaceAll(with: "three")
        let third = document.snapshot()
        try await storage.save(third)

        var known = await storage.knownHistory(of: third.data, contains: first.heads)
        XCTAssertEqual(known, true)
        known = await storage.knownHistory(of: third.data, contains: second.heads)
        XCTAssertNil(known)
    }

    // MARK: Sync passes

    func testUnchangedPassDoesNotRewriteSyncState() async throws {
        let store = InMemorySyncStore()
        let transport = InMemorySyncTransport(scope: "unchanged", store: store)
        let root = directory()
        let replica = NotebookReplica(directory: root)
        let coordinator = NotebookSyncCoordinator(replica: replica, transport: transport)
        await coordinator.synchronize()
        _ = try await replica.createNote(name: "note.md", text: "one")
        await coordinator.synchronize()
        await coordinator.synchronize()
        assertExchanged(coordinator.status)
        let stateURL = root.appending(path: "notebook-sync-state.json")
        let before = try fileNumber(stateURL)

        await coordinator.synchronize()

        assertExchanged(coordinator.status)
        XCTAssertEqual(try fileNumber(stateURL), before)
    }

    func testEditSavedDuringPassIsUploadedByTheNextPass() async throws {
        let store = InMemorySyncStore()
        let base = InMemorySyncTransport(scope: "edit-during-pass", store: store)
        let left = NotebookReplica(directory: directory())
        let right = NotebookReplica(directory: directory())
        let leftSync = NotebookSyncCoordinator(replica: left, transport: base)
        await leftSync.synchronize()
        let noteID = try await left.createNote(name: "note.md", text: "one")
        await leftSync.synchronize()
        let editor = try await left.openNote(noteID)

        // Saved after the pass scanned the notes, before it compares them.
        let editing = EditingTransport(base: base) {
            try editor.replaceAll(with: "two")
            try await editor.flush()
        }
        let pass = NotebookSyncCoordinator(replica: left, transport: editing)
        await pass.synchronize()
        XCTAssertEqual(pass.status, .pending)
        await pass.synchronize()
        assertExchanged(pass.status)

        await NotebookSyncCoordinator(replica: right, transport: base).synchronize()
        let received = try await right.openNote(noteID)
        XCTAssertEqual(received.text, "two")
    }

    func testOwnUploadsComingBackLeaveNotesAsTheyWere() async throws {
        let store = InMemorySyncStore()
        let base = InMemorySyncTransport(scope: "echo", store: store)
        let root = directory()
        let replica = NotebookReplica(directory: root)
        let log = NotebookSyncEventLog(directory: root)
        let coordinator = NotebookSyncCoordinator(
            replica: replica, transport: base, diagnosticLog: log)
        await coordinator.synchronize()
        let noteID = try await replica.createNote(name: "note.md", text: "one")
        let editor = try await replica.openNote(noteID)
        try editor.replaceAll(with: "two")
        try await editor.flush()
        await coordinator.synchronize()
        assertExchanged(coordinator.status)
        let since = Date()

        // The next pass receives what this device just uploaded.
        await coordinator.synchronize()

        assertExchanged(coordinator.status)
        XCTAssertEqual(editor.text, "two")
        let received = log.entries.filter { $0.timestamp >= since && $0.event == "page_received" }
        XCTAssertGreaterThan(received.reduce(0) { $0 + ($1.counts["records"] ?? 0) }, 0)
        await coordinator.synchronize()
        assertExchanged(coordinator.status)
    }

    func testStateFileRemovedDuringPassIsWrittenAgain() async throws {
        let store = InMemorySyncStore()
        let base = InMemorySyncTransport(scope: "removed-state", store: store)
        let root = directory()
        let replica = NotebookReplica(directory: root)
        await NotebookSyncCoordinator(replica: replica, transport: base).synchronize()
        _ = try await replica.createNote(name: "note.md", text: "one")
        // The second pass receives this device's uploads; the next has
        // nothing to change.
        for _ in 0..<2 {
            await NotebookSyncCoordinator(replica: replica, transport: base).synchronize()
        }
        let stateURL = root.appending(path: "notebook-sync-state.json")

        let removing = EditingTransport(base: base) {
            try FileManager.default.removeItem(at: stateURL)
        }
        let coordinator = NotebookSyncCoordinator(replica: replica, transport: removing)
        await coordinator.synchronize()

        assertExchanged(coordinator.status)
        XCTAssertTrue(try coordinator.hasDurableBinding())
    }

    func testNoteStorageIsSharedOnlyWhileHeld() async throws {
        let replica = NotebookReplica(directory: directory())
        try await replica.createLocalNotebook()
        let noteID = try await replica.createNote(name: "note.md", text: "one")
        let session = try await replica.openNote(noteID)
        let held = replica.noteStorage(noteID)
        XCTAssertTrue(replica.noteStorage(noteID) === held)

        let otherID = try await replica.createNote(name: "other.md", text: "two")
        weak var released = replica.noteStorage(otherID)
        XCTAssertNil(released)
        XCTAssertEqual(session.text, "one")
    }

    // MARK: Link upkeep

    func testLinkJournalIsWrittenOnlyWhenItChanges() throws {
        let root = directory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = NotebookLinkUpdateStorage(directory: root)
        var journal = NotebookLinkUpdateJournal(notebookID: UUID())
        try storage.save(journal)
        let first = try fileNumber(storage.url)

        try storage.save(journal)
        XCTAssertEqual(try fileNumber(storage.url), first)

        journal.pending.insert(UUID())
        try storage.save(journal)
        XCTAssertNotEqual(try fileNumber(storage.url), first)

        try FileManager.default.removeItem(at: storage.url)
        try storage.save(journal)
        XCTAssertEqual(storage.load(notebookID: journal.notebookID), journal)
    }

    // MARK: Helpers

    private func fileNumber(_ url: URL) throws -> Int {
        try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(
            path: "SyncPassWorkTests-\(UUID().uuidString)")
        roots.append(url)
        return url
    }

    private func assertExchanged(
        _ status: NotebookSyncCoordinator.Status,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .exchanged = status else {
            return XCTFail("Expected exchanged, got \(status)", file: file, line: line)
        }
    }
}

/// Runs `edit` on the main actor during the first fetch of a pass.
private actor EditingTransport: SyncTransport {
    nonisolated let scope: String
    private let base: InMemorySyncTransport
    private var edit: (@MainActor () async throws -> Void)?

    init(base: InMemorySyncTransport, edit: @escaping @MainActor () async throws -> Void) {
        self.base = base
        self.edit = edit
        scope = base.scope
    }

    func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord {
        try await base.bootstrap(proposing: record)
    }

    func publish(_ record: SyncRecord) async throws {
        try await base.publish(record)
    }

    func fetch(after cursor: String?) async throws -> SyncPage {
        if let edit {
            self.edit = nil
            try await edit()
        }
        return try await base.fetch(after: cursor)
    }
}
