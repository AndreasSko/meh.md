import Foundation
import XCTest

@testable import NoteCore

@MainActor
final class NotebookEncryptionSyncTests: XCTestCase {
    private var roots: [URL] = []
    private var store = InMemorySyncStore()
    private var replicas: [ObjectIdentifier: NotebookReplica] = [:]

    override func setUp() async throws {
        NotebookReplica.passwordRounds = 1_000
        store = InMemorySyncStore()
    }

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func device() -> (NotebookReplica, NotebookSyncCoordinator) {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "notebook-encryption-\(UUID())")
        roots.append(root)
        return reopen(root)
    }

    private func reopen(_ root: URL) -> (NotebookReplica, NotebookSyncCoordinator) {
        let replica = NotebookReplica(directory: root)
        let transport = InMemorySyncTransport(scope: "shared", store: store)
        let coordinator = NotebookSyncCoordinator(replica: replica, transport: transport)
        replicas[ObjectIdentifier(coordinator)] = replica
        return (replica, coordinator)
    }

    private func sync(_ coordinator: NotebookSyncCoordinator, file: StaticString = #filePath,
                      line: UInt = #line) async {
        await coordinator.synchronize()
        await replicas[ObjectIdentifier(coordinator)]?.waitForEncryptionUpkeep()
        guard case .exchanged = coordinator.status else {
            return XCTFail("\(coordinator.status)", file: file, line: line)
        }
    }

    private func remoteRecords() async throws -> [SyncRecord] {
        try await InMemorySyncTransport(scope: "shared", store: store).fetch(after: nil).records
    }

    private func text(_ replica: NotebookReplica, _ id: UUID) async throws -> String {
        try await replica.openNote(id).text
    }

    /// No file the device keeps holds these bytes.
    private func assertNotOnDisk(_ secret: String, in root: URL, file: StaticString = #filePath,
                                 line: UInt = #line) throws {
        let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in files
        where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            // A file that can't be read fails the check rather than passing it.
            let data = try Data(contentsOf: url)
            XCTAssertNil(data.range(of: Data(secret.utf8)), url.path, file: file, line: line)
        }
    }

    func testEncryptingASyncedNoteRemovesEveryPlainCopy() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "blue scarf")
        await sync(phoneSync)
        let awaited1 = try await remoteRecords()
        XCTAssertTrue(awaited1.contains { $0.kind == .note })

        try await phone.encrypt(note, with: .new(password: "pw", hint: "cat"))
        XCTAssertTrue(phone.isEncrypted(note))
        let awaited2 = try await text(phone, note)
        XCTAssertEqual(awaited2, "blue scarf")
        try assertNotOnDisk("blue scarf", in: phone.directory)
        // The sealed copy goes first; once it is stored, a catalog retires
        // the plain one, and the next pass removes it.
        await sync(phoneSync)
        await sync(phoneSync)
        let records = try await remoteRecords()
        XCTAssertFalse(records.contains { $0.kind == .note && $0.snapshot.noteID == note })
        XCTAssertTrue(records.contains { $0.kind == .encryptedNote && $0.bodyNoteID == note })
        for record in records {
            XCTAssertNil(record.snapshot.data.range(of: Data("blue scarf".utf8)))
        }
        let catalog = try XCTUnwrap(records.last { $0.kind == .catalog })
        XCTAssertEqual(try NotebookSyncFormat.version(of: catalog), 3)
    }

    func testAnotherDeviceNeedsThePasswordAndThenEditsSyncBack() async throws {
        let (phone, phoneSync) = device()
        let (tablet, tabletSync) = device()
        await sync(phoneSync)
        await sync(tabletSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "blue scarf")
        try await phone.encrypt(note, with: .new(password: "pw", hint: "cat"))
        await sync(phoneSync)
        await sync(tabletSync)

        XCTAssertTrue(tablet.isLocked(note))
        let locked = try await tablet.openNote(note)
        XCTAssertTrue(locked.isLocked)
        XCTAssertFalse(locked.isEditingEnabled)
        XCTAssertEqual(locked.text, "")
        try assertNotOnDisk("blue scarf", in: tablet.directory)

        let password = try XCTUnwrap(tablet.encryption.passwordID(of: note))
        do {
            try await tablet.unlock(password: password, with: "wrong")
            XCTFail("A wrong password must not unlock")
        } catch NoteEncryptionError.wrongPassword {}
        try await tablet.unlock(password: password, with: "pw")
        XCTAssertFalse(tablet.isLocked(note))
        await tablet.waitForEncryptionUpkeep()
        // The open locked session opened in place.
        XCTAssertFalse(locked.isLocked)
        let session = try await tablet.openNote(note)
        XCTAssertTrue(session === locked)
        XCTAssertEqual(session.text, "blue scarf")
        try session.replaceAll(with: "blue scarf, kettle")
        try await session.flush()
        await sync(tabletSync)
        await sync(phoneSync)
        let awaited3 = try await text(phone, note)
        XCTAssertEqual(awaited3, "blue scarf, kettle")
        try assertNotOnDisk("kettle", in: tablet.directory)
        try assertNotOnDisk("kettle", in: phone.directory)
    }

    func testOfflinePlainEditsOnAnotherDeviceAreKept() async throws {
        let (phone, phoneSync) = device()
        let (tablet, tabletSync) = device()
        await sync(phoneSync)
        await sync(tabletSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "one")
        await sync(phoneSync)
        await sync(tabletSync)

        // The tablet edits the plain note before it learns of the encryption.
        let session = try await tablet.openNote(note)
        try session.replaceAll(with: "one two")
        try await session.flush()
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        await sync(phoneSync)
        await sync(phoneSync)
        await sync(tabletSync)

        // Locked there: its plain edit waits, and it never uploads plain text.
        XCTAssertTrue(tablet.isLocked(note))
        await sync(phoneSync)
        let password = try XCTUnwrap(tablet.encryption.passwordID(of: note))
        try await tablet.unlock(password: password, with: "pw")
        await tablet.waitForEncryptionUpkeep()
        await sync(tabletSync)
        await sync(phoneSync)
        let awaited4 = try await text(phone, note)
        XCTAssertEqual(awaited4, "one two")
        let awaited5 = try await text(tablet, note)
        XCTAssertEqual(awaited5, "one two")
        try assertNotOnDisk("one two", in: tablet.directory)
        await sync(tabletSync)
        await sync(tabletSync)
        let finalRecords = try await remoteRecords()
        for record in finalRecords {
            XCTAssertNil(record.snapshot.data.range(of: Data("one two".utf8)))
        }
    }

    func testLockingClosesOpenEncryptedNotes() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "secret")
        let plain = try await phone.createNote(name: "Plain.md", text: "open")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let session = try await phone.openNote(note)
        XCTAssertEqual(session.text, "secret")

        await phone.lockAll()
        XCTAssertTrue(session.isLocked)
        XCTAssertEqual(session.text, "")
        XCTAssertTrue(phone.isLocked(note))
        XCTAssertFalse(phone.isLocked(plain))
        let awaited6 = try await text(phone, plain)
        XCTAssertEqual(awaited6, "open")
        let reopened = try await phone.openNote(note)
        XCTAssertTrue(reopened.isLocked)
    }

    func testLinkUpkeepWaitsForALockedNoteAndNeverWritesItPlain() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let target = try await phone.createNote(name: "Target.md", text: "body")
        let source = try await phone.createNote(
            name: "Source.md", text: "secret [Target](./Target.md)")
        let folder = try await phone.createFolder(name: "Folder")
        try await phone.encrypt(source, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.passwordID(of: source))
        let session = try await phone.openNote(source)
        await phone.lockAll()
        XCTAssertTrue(session.isLocked)

        try await phone.move(target, to: folder)
        await phone.linkUpdatesFinished()
        try assertNotOnDisk("secret", in: phone.directory)

        // Unlocking brings the open note's links up to date.
        try await phone.unlock(password: password, with: "pw")
        await phone.waitForEncryptionUpkeep()
        await phone.linkUpdatesFinished()
        XCTAssertEqual(session.text, "secret [Target](./Folder/Target.md)")
        try await session.flush()
        try assertNotOnDisk("secret", in: phone.directory)
    }

    func testLinkUpkeepReachesAnEncryptedNoteWhenItOpens() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let target = try await phone.createNote(name: "Target.md", text: "body")
        let source = try await phone.createNote(
            name: "Source.md", text: "secret [Target](./Target.md)")
        let folder = try await phone.createFolder(name: "Folder")
        try await phone.encrypt(source, with: .new(password: "pw", hint: ""))

        try await phone.move(target, to: folder)
        await phone.linkUpdatesFinished()
        try assertNotOnDisk("secret", in: phone.directory)

        let session = try await phone.openNote(source)
        await phone.linkUpdatesFinished()
        XCTAssertEqual(session.text, "secret [Target](./Folder/Target.md)")
    }

    func testDataSurvivesARestartAndStaysLocked() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "secret")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.passwordID(of: note))
        let saved = try XCTUnwrap(phone.passwordKey(password))
        try assertNotOnDisk("secret", in: phone.directory)

        let (reopened, _) = reopen(phone.directory)
        try await reopened.load()
        XCTAssertTrue(reopened.isLocked(note))
        XCTAssertTrue(reopened.unlock(password: password, savedKey: saved))
        let awaited7 = try await text(reopened, note)
        XCTAssertEqual(awaited7, "secret")
    }

    func testRemovingEncryptionNeedsNoPasswordElsewhere() async throws {
        let (phone, phoneSync) = device()
        let (tablet, tabletSync) = device()
        await sync(phoneSync)
        await sync(tabletSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "secret")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        await sync(phoneSync)
        await sync(tabletSync)
        XCTAssertTrue(tablet.isLocked(note))

        try await phone.removeEncryption(note)
        XCTAssertFalse(phone.isEncrypted(note))
        await sync(phoneSync)
        await sync(tabletSync)
        XCTAssertFalse(tablet.isEncrypted(note))
        XCTAssertFalse(tablet.isLocked(note))
        let awaited8 = try await text(tablet, note)
        XCTAssertEqual(awaited8, "secret")
    }

    func testChangingThePasswordLocksOutTheOldOne() async throws {
        let (phone, phoneSync) = device()
        let (tablet, tabletSync) = device()
        await sync(phoneSync)
        await sync(tabletSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "secret")
        try await phone.encrypt(note, with: .new(password: "old", hint: ""))
        let old = try XCTUnwrap(phone.encryption.passwordID(of: note))
        try await phone.changePassword(old, to: "new", hint: "")
        let new = try XCTUnwrap(phone.encryption.passwordID(of: note))
        XCTAssertNotEqual(old, new)
        await sync(phoneSync)
        await sync(tabletSync)

        try await tablet.unlock(password: old, with: "old")
        XCTAssertTrue(tablet.isLocked(note))
        try await tablet.unlock(password: new, with: "new")
        let awaited9 = try await text(tablet, note)
        XCTAssertEqual(awaited9, "secret")
    }

    func testEncryptedFolderEncryptsItsNotesAndNewOnes() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        let inside = try await phone.createNote(name: "Day.md", text: "inside", parentID: folder)
        let outside = try await phone.createNote(name: "Out.md", text: "outside")
        try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        XCTAssertTrue(phone.isEncrypted(inside))
        XCTAssertFalse(phone.isEncrypted(outside))

        let later = try await phone.createNote(name: "Later.md", text: "later", parentID: folder)
        await phone.waitForEncryptionUpkeep()
        XCTAssertTrue(phone.isEncrypted(later))
        XCTAssertEqual(phone.encryption.passwordID(of: later), phone.encryption.folderPassword(folder))
        try assertNotOnDisk("later", in: phone.directory)
        try await phone.move(outside, to: folder)
        await phone.waitForEncryptionUpkeep()
        XCTAssertTrue(phone.isEncrypted(outside))
    }

    func testPlainNotebookStaysAtFormatOne() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        try await phone.setEncryptionEnabled(true)
        _ = try await phone.createNote(name: "Plain.md", text: "plain")
        await sync(phoneSync)
        let remote = try await remoteRecords()
        let catalog = try XCTUnwrap(remote.last { $0.kind == .catalog })
        XCTAssertEqual(try NotebookSyncFormat.version(of: catalog), 1)
        XCTAssertTrue(phone.isEncryptionEnabled)
    }

    func testBackupsKeepEncryptedNotesSealedAndCopiesDropThem() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "blue scarf")
        _ = try await phone.createNote(name: "Plain.md", text: "plain text")
        let output = phone.directory.deletingLastPathComponent()
            .appending(path: "outputs-\(UUID())")
        roots.append(output)
        let publisher = NotebookMarkdownPublisher(directory: output.appending(path: "Copies"))
        try await publisher.publish(
            catalog: XCTUnwrap(phone.catalogSnapshot), placements: phone.placements,
            notes: phone.persistedNoteSnapshots())
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))

        try await publisher.publish(
            catalog: XCTUnwrap(phone.catalogSnapshot), placements: phone.placements,
            notes: phone.persistedNoteSnapshots(), excluding: phone.encryptedNoteIDs)
        try assertNotOnDisk("blue scarf", in: output)
        XCTAssertTrue(try String(contentsOf: output.appending(path: "Copies/Markdown/Plain.md"),
                                 encoding: .utf8).contains("plain text"))

        let store = NotebookMarkdownBackupStore(directory: output.appending(path: "Backups"))
        let backup = try await store.createBackup(
            catalog: XCTUnwrap(phone.catalogSnapshot), placements: phone.placements,
            notes: phone.persistedNoteSnapshots(),
            sealedNotes: phone.encryptedBackupFiles(), retentionCount: 3)
        try assertNotOnDisk("blue scarf", in: output)
        let sealedFile = try XCTUnwrap(FileManager.default.enumerator(
            at: backup.url, includingPropertiesForKeys: nil)?.allObjects
            .compactMap { $0 as? URL }.first { $0.pathExtension == "mehencrypted" })
        XCTAssertEqual(sealedFile.lastPathComponent, "Gifts.mehencrypted")
        let stored = try JSONDecoder().decode(
            NotebookEncryptedBackup.self, from: Data(contentsOf: sealedFile))
        XCTAssertThrowsError(try stored.open(with: "wrong"))
        XCTAssertEqual(try NoteDocument(snapshot: stored.open(with: "pw")).text, "blue scarf")
    }

    func testEditingAnEncryptedNoteKeepsSyncHealthyLockedOrNot() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "one")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        await sync(phoneSync)
        let session = try await phone.openNote(note)
        for text in ["one two", "one two three"] {
            try session.replaceAll(with: text)
            try await session.flush()
            await sync(phoneSync)
        }
        // A copy that moved past its checkpoint, read with and without the key.
        try session.replaceAll(with: "one two three four")
        try await session.flush()
        await sync(phoneSync)
        await phone.lockAll()
        await sync(phoneSync)
        await sync(phoneSync)
        let records = try await remoteRecords().filter { $0.bodyNoteID == note }
        XCTAssertFalse(records.isEmpty)
        XCTAssertTrue(records.allSatisfy { $0.kind == .encryptedNote })
    }

    func testFolderUndoAndRemovalLeaveNotesWithTheirOwnPassword() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        let plain = try await phone.createNote(name: "Plain.md", text: "p", parentID: folder)
        let own = try await phone.createNote(name: "Own.md", text: "o", parentID: folder)
        try await phone.encrypt(own, with: .new(password: "own", hint: ""))
        let ownPassword = try XCTUnwrap(phone.encryption.passwordID(of: own))

        let change = try await phone.encryptFolder(folder, with: .new(password: "folder", hint: ""))
        let folderPassword = try XCTUnwrap(phone.encryption.folderPassword(folder))
        XCTAssertEqual(phone.encryption.passwordID(of: plain), folderPassword)
        XCTAssertEqual(phone.encryption.passwordID(of: own), folderPassword)
        XCTAssertEqual(phone.items(using: folderPassword).folders, [folder])
        XCTAssertTrue(phone.items(using: folderPassword).notes.isEmpty)

        try await phone.revertFolderEncryption(change)
        XCTAssertNil(phone.encryption.folderPassword(folder))
        XCTAssertFalse(phone.isEncrypted(plain))
        XCTAssertEqual(phone.encryption.passwordID(of: own), ownPassword)
        XCTAssertTrue(phone.isEncrypted(own))

        // An encrypted folder inside keeps its own password when the outer
        // folder's encryption is removed.
        try await phone.encryptFolder(folder, with: .existing(folderPassword))
        let inner = try await phone.createFolder(name: "Private", parentID: folder)
        let secret = try await phone.createNote(name: "Secret.md", text: "s", parentID: inner)
        try await phone.encryptFolder(inner, with: .existing(ownPassword))
        await phone.waitForEncryptionUpkeep()
        XCTAssertEqual(phone.encryption.passwordID(of: secret), ownPassword)
        try await phone.removeFolderEncryption(folder)
        await phone.waitForEncryptionUpkeep()
        XCTAssertFalse(phone.isEncrypted(plain))
        XCTAssertEqual(phone.encryption.passwordID(of: secret), ownPassword)
        XCTAssertEqual(phone.encryption.folderPassword(inner), ownPassword)
    }

    func testACopyThatCannotMergeIsKept() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "one")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let generation = try XCTUnwrap(phone.encryption.generation(of: note))
        let key = try XCTUnwrap(phone.contentKey(note, generation: generation))
        // Same note ID, unrelated history.
        let stranger = try NoteDocument(noteID: note, text: "unrelated")
        let sealed = try SealedNote.seal(stranger.snapshot(), generation: generation, key: key)
        try await phone.sealedStorage(note).addPending(sealed)
        try await phone.withCatalogWrite { _ = try await phone.reconcileHoldingWrite(note) }
        let pending = await phone.sealedStorage(note).pending()
        XCTAssertEqual(pending, [sealed])
        let opened = try await text(phone, note)
        XCTAssertEqual(opened, "one")
    }

    /// Another device's iCloud cache must take removed plain and sealed
    /// copies as intended, not as an unexpected deletion.
    func testRemovedCopiesCountAsIntendedDeletions() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "blue scarf")
        await sync(phoneSync)
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let first = try XCTUnwrap(phone.encryption.generation(of: note))
        await sync(phoneSync)
        try await phone.changePassword(
            try XCTUnwrap(phone.encryption.passwordID(of: note)), to: "pw2", hint: "")
        let second = try XCTUnwrap(phone.encryption.generation(of: note))
        await sync(phoneSync)
        await sync(phoneSync)
        var records = try await remoteRecords()
        var catalog = try XCTUnwrap(records.last { $0.kind == .catalog })
        XCTAssertTrue(try catalogPermanentMarkers(catalog).isSuperset(of: [
            note, NoteGeneration.documentID(noteID: note, generation: first),
        ]))

        try await phone.setTrashed(note, true)
        try await phone.permanentlyDelete(try phone.deletionSelection())
        await sync(phoneSync)
        await sync(phoneSync)
        records = try await remoteRecords()
        catalog = try XCTUnwrap(records.last { $0.kind == .catalog })
        XCTAssertTrue(try catalogPermanentMarkers(catalog).contains(
            NoteGeneration.documentID(noteID: note, generation: second)))
        let left = try await remoteRecords()
        XCTAssertFalse(left.contains { $0.kind.isNoteBody && $0.bodyNoteID == note },
                       "Deleting an encrypted note removes its sealed copies")
    }

    func testNewNotesInAnEncryptedFolderAreSealedFromTheStart() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.folderPassword(folder))
        let note = try await phone.createNote(name: "Day.md", text: "first words", parentID: folder)
        // Encrypted in the same change, before any plain body existed.
        XCTAssertTrue(phone.isEncrypted(note))
        try assertNotOnDisk("first words", in: phone.directory)
        await sync(phoneSync)
        let records = try await remoteRecords()
        XCTAssertFalse(records.contains { $0.kind == .note && $0.snapshot.noteID == note })

        let outside = try await phone.createNote(name: "Out.md", text: "outside")
        await phone.lockAll()
        do {
            _ = try await phone.createNote(name: "Locked.md", text: "x", parentID: folder)
            XCTFail("A locked encrypted folder takes no plain note")
        } catch NotebookEncryptionError.passwordLocked(let id) { XCTAssertEqual(id, password) }
        do {
            try await phone.move(outside, to: folder)
            XCTFail("A plain note moves into a locked encrypted folder only once it is unlocked")
        } catch NotebookEncryptionError.passwordLocked(let id) { XCTAssertEqual(id, password) }
        try await phone.unlock(password: password, with: "pw")
        _ = try await phone.moveItems([outside], to: folder)
        await phone.waitForEncryptionUpkeep()
        XCTAssertTrue(phone.isEncrypted(outside))
    }

    func testFolderUndoKeepsANoteThatAlreadyHadThePassword() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        let own = try await phone.createNote(name: "Own.md", text: "o", parentID: folder)
        let plain = try await phone.createNote(name: "Plain.md", text: "p", parentID: folder)
        try await phone.encrypt(own, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.passwordID(of: own))
        let change = try await phone.encryptFolder(folder, with: .existing(password))
        let added = try await phone.createNote(name: "Added.md", text: "a", parentID: folder)
        XCTAssertTrue(phone.isEncrypted(plain))

        try await phone.revertFolderEncryption(change)
        XCTAssertTrue(phone.isEncrypted(own), "It had this password before the folder did")
        XCTAssertFalse(phone.isEncrypted(plain))
        XCTAssertFalse(phone.isEncrypted(added))

        try await phone.encryptFolder(folder, with: .existing(password))
        try await phone.removeFolderEncryption(folder)
        XCTAssertTrue(phone.isEncrypted(own))
        XCTAssertFalse(phone.isEncrypted(plain))
    }

    func testANoteEncryptedElsewhereLocksItsOpenEditorAndKeepsItsText() async throws {
        let (phone, phoneSync) = device()
        let (tablet, tabletSync) = device()
        await sync(phoneSync)
        await sync(tabletSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "scarf")
        await sync(phoneSync)
        await sync(tabletSync)
        let open = try await tablet.openNote(note)
        try open.replaceAll(with: "scarf, kettle")

        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        await sync(phoneSync)
        await sync(tabletSync)
        XCTAssertTrue(open.isLocked)
        XCTAssertEqual(open.text, "")
        let corpus = try await tablet.searchCorpus()
        XCTAssertTrue(corpus.search("kettle").isEmpty)

        try await tablet.unlock(password: try XCTUnwrap(tablet.encryption.passwordID(of: note)), with: "pw")
        await tablet.waitForEncryptionUpkeep()
        XCTAssertEqual(open.text, "scarf, kettle")
        await sync(tabletSync)
        await sync(phoneSync)
        let synced = try await text(phone, note)
        XCTAssertEqual(synced, "scarf, kettle")
    }

    func testLockNowSavesWhatWasJustTyped() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "scarf")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let session = try await phone.openNote(note)
        try session.replaceAll(with: "scarf, kettle")
        let unsaved = await phone.lockAll()
        XCTAssertTrue(unsaved.isEmpty)
        XCTAssertTrue(session.isLocked)
        try await phone.unlock(password: try XCTUnwrap(phone.encryption.passwordID(of: note)), with: "pw")
        await phone.waitForEncryptionUpkeep()
        let reopened = try await text(phone, note)
        XCTAssertEqual(reopened, "scarf, kettle")
    }

    func testEncryptingAgainLeavesNoCopyWithAnOpenKey() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gifts.md", text: "scarf")
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.passwordID(of: note))
        try await phone.removeEncryption(note)
        let session = try await phone.openNote(note)
        try session.replaceAll(with: "scarf, kettle")
        try await session.flush()
        try await phone.encrypt(note, with: .existing(password))

        let storage = phone.sealedStorage(note)
        let previous = await storage.previous()
        XCTAssertNil(previous, "The copy with an open key is gone")
        let stored = await storage.current()
        let current = try XCTUnwrap(stored)
        XCTAssertFalse(phone.encryption.keys[note]?[current.generation]?.contains(where: \.isOpen) ?? true)
        let backups = await phone.encryptedBackupFiles()
        XCTAssertNotNil(backups[note])
    }

    func testFolderNotesKeepTheirFolderThroughAPasswordChange() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        let note = try await phone.createNote(name: "Day.md", text: "d", parentID: folder)
        let other = try await phone.createNote(name: "Other.md", text: "o", parentID: folder)
        let change = try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        // Given a password of its own after the folder was encrypted.
        try await phone.encrypt(other, with: .new(password: "own", hint: ""))
        let own = try XCTUnwrap(phone.encryption.passwordID(of: other))
        try await phone.revertFolderEncryption(change)
        XCTAssertFalse(phone.isEncrypted(note))
        XCTAssertEqual(phone.encryption.passwordID(of: other), own)

        try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        let password = try XCTUnwrap(phone.encryption.folderPassword(folder))
        let changed = try await phone.changePassword(password, to: "pw2", hint: "")
        XCTAssertEqual(phone.encryption.folderPassword(folder), changed)
        try await phone.removeFolderEncryption(folder)
        // Encrypting the folder again gave every note in it its password.
        XCTAssertFalse(phone.isEncrypted(note), "The new key still came from the folder")
        XCTAssertFalse(phone.isEncrypted(other))
    }

    func testANotesOwnPasswordInAnEncryptedFolderStays() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        let note = try await phone.createNote(name: "Day.md", text: "d", parentID: folder)
        try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        try await phone.encrypt(note, with: .new(password: "own", hint: ""))
        let own = try XCTUnwrap(phone.encryption.passwordID(of: note))
        // A new note makes the folder check its notes again.
        _ = try await phone.createNote(name: "Later.md", text: "l", parentID: folder)
        await phone.waitForEncryptionUpkeep()
        XCTAssertEqual(phone.encryption.passwordID(of: note), own)
    }

    func testImportingIntoAnEncryptedFolderIsRefused() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let folder = try await phone.createFolder(name: "Journal")
        try await phone.encryptFolder(folder, with: .new(password: "pw", hint: ""))
        let plan = NotebookImportPlan(
            id: UUID(),
            entries: [NotebookImportEntry(
                id: UUID(), kind: .note, name: "Imported.md", parentID: nil,
                text: "fictional imported secret")],
            skippedPaths: [])
        do {
            try await phone.importMarkdown(plan, parentID: folder)
            XCTFail("Expected the import to be refused")
        } catch {
            XCTAssertEqual(error as? NotebookImportError, .encryptedDestination)
        }
        try assertNotOnDisk("fictional imported secret", in: phone.directory)
    }

    /// Older apps stop at the format 3 catalog, so it is stored before any
    /// sealed note they would otherwise skip without knowing why.
    func testTheFormatThreeCatalogGoesOutBeforeSealedNotes() async throws {
        let (phone, phoneSync) = device()
        await sync(phoneSync)
        let note = try await phone.createNote(name: "Gift ideas.md", text: "fictional gift")
        await sync(phoneSync)
        try await phone.encrypt(note, with: .new(password: "pw", hint: ""))
        await sync(phoneSync)

        let records = try await remoteRecords()
        let sealed = try XCTUnwrap(records.firstIndex { $0.kind == .encryptedNote })
        let catalog = try XCTUnwrap(records.firstIndex {
            $0.kind == .catalog && (try? NotebookSyncFormat.version(of: $0)) == 3
        })
        XCTAssertLessThan(catalog, sealed)
    }
}
