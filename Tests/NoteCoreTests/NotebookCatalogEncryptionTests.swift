import CryptoKit
import Foundation
import XCTest

@testable import NoteCore

final class NotebookCatalogEncryptionTests: XCTestCase {
    private func encryptedNote(
        in catalog: NotebookCatalogDocument, name: String = "Gift ideas.md"
    ) throws -> (note: UUID, password: NotePassword, generation: UUID) {
        let note = try catalog.add(kind: .note, name: name)
        let (password, passwordKey) = try NotePassword.create("pw", hint: "cat", rounds: 1_000)
        try catalog.addPassword(password)
        let record = try NoteKeyRecord.create(
            noteID: note, password: password.id, passwordKey: passwordKey)
        try catalog.addKey(record, for: note)
        try catalog.setCurrentGeneration(record.generation, for: note)
        return (note, password, record.generation)
    }

    func testPlainCatalogStaysAtFormatOne() throws {
        let catalog = try NotebookCatalogDocument()
        _ = try catalog.add(kind: .note, name: "Plain.md")
        try catalog.setEncryptionLabs(true)
        XCTAssertEqual(catalog.schemaVersion, 1)
        XCTAssertTrue(try catalog.encryptionMetadata().labsEnabled)
    }

    func testFirstEncryptionRecordRaisesTheFormatAndRoundTrips() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, password, generation) = try encryptedNote(in: catalog)
        XCTAssertEqual(catalog.schemaVersion, 3)

        let reread = try NotebookCatalogDocument(snapshot: catalog.snapshot(), forSync: true)
        let metadata = try reread.encryptionMetadata()
        XCTAssertEqual(metadata.passwords[password.id], password)
        XCTAssertEqual(metadata.generation(of: note), generation)
        XCTAssertTrue(metadata.isEncrypted(note))
        XCTAssertEqual(metadata.passwordID(of: note), password.id)
        let record = SyncRecord(catalog: reread.snapshot())
        XCTAssertEqual(try NotebookSyncFormat.version(of: record), 3)
    }

    func testOpenKeyReadsAsNotEncrypted() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, _, _) = try encryptedNote(in: catalog)
        let open = NoteKeyRecord.open(key: SymmetricKey(size: .bits256))
        try catalog.addKey(open, for: note)
        try catalog.setCurrentGeneration(open.generation, for: note)
        let metadata = try catalog.encryptionMetadata()
        XCTAssertFalse(metadata.isEncrypted(note))
        XCTAssertNil(metadata.passwordID(of: note))
    }

    func testKeyNeedsAKnownPasswordAndAGenerationNeedsAKey() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "A.md")
        let (password, passwordKey) = try NotePassword.create("pw", hint: "", rounds: 1_000)
        let record = try NoteKeyRecord.create(
            noteID: note, password: password.id, passwordKey: passwordKey)
        XCTAssertThrowsError(try catalog.addKey(record, for: note))
        XCTAssertThrowsError(try catalog.setCurrentGeneration(UUID(), for: note))
        XCTAssertEqual(catalog.schemaVersion, 1)
    }

    func testConcurrentGenerationsAreBothKept() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, password, _) = try encryptedNote(in: catalog)
        let passwordKey = try password.unlock("pw")
        let phone = try catalog.fork()
        let tablet = try catalog.fork()
        let phoneKey = try NoteKeyRecord.create(
            noteID: note, password: password.id, passwordKey: passwordKey)
        try phone.addKey(phoneKey, for: note)
        try phone.setCurrentGeneration(phoneKey.generation, for: note)
        let tabletKey = try NoteKeyRecord.create(
            noteID: note, password: password.id, passwordKey: passwordKey)
        try tablet.addKey(tabletKey, for: note)
        try tablet.setCurrentGeneration(tabletKey.generation, for: note)

        try phone.merge(tablet)
        try tablet.merge(phone)
        let fromPhone = try phone.encryptionMetadata()
        let fromTablet = try tablet.encryptionMetadata()
        XCTAssertEqual(
            Set(fromPhone.currentGenerations[note] ?? []),
            [phoneKey.generation, tabletKey.generation])
        // Both devices prefer the same one.
        XCTAssertEqual(fromPhone.generation(of: note), fromTablet.generation(of: note))
        XCTAssertEqual(fromPhone.keys[note]?.count, 3)
    }

    func testRetiredGenerationsAndPlainBodiesAreListed() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, _, generation) = try encryptedNote(in: catalog)
        try catalog.retire(nil, of: note)
        try catalog.retire(generation, of: note)
        XCTAssertEqual(try catalog.encryptionMetadata().retired[note], [nil, generation])
    }

    #if DEBUG
    func testMalformedRecordMakesTheCatalogInvalid() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, _, _) = try encryptedNote(in: catalog)
        let forged = try NotebookCatalogDocument(snapshot: catalog.snapshot())
        // Not a key record.
        try forged.putRootForTesting(
            "encryption.key.\(note.uuidString).\(UUID().uuidString).open", .String("{}"))
        XCTAssertThrowsError(try forged.encryptionMetadata())
    }

    func testDamagedRecordNamesAndMissingKeysMakeTheCatalogInvalid() throws {
        let catalog = try NotebookCatalogDocument()
        let (note, _, _) = try encryptedNote(in: catalog)
        for name in ["encryption.", "encryption.note", "encryption..x", "encryption.note."] {
            let forged = try NotebookCatalogDocument(snapshot: catalog.snapshot())
            try forged.putRootForTesting(name, .String("{}"))
            XCTAssertThrowsError(try forged.encryptionMetadata(), name)
        }
        // A current generation with no key record.
        let forged = try NotebookCatalogDocument(snapshot: catalog.snapshot())
        try forged.putRootForTesting(
            "encryption.note.\(note.uuidString)",
            .String(#"{"v":1,"gen":"\#(UUID().uuidString)"}"#))
        XCTAssertThrowsError(try forged.encryptionMetadata())
    }
    #endif

    func testOfflineJoinKeepsTheCloudsLabsChoice() throws {
        let local = try NotebookCatalogDocument()
        try local.setEncryptionLabs(true)
        let remote = try NotebookCatalogDocument()
        try remote.setEncryptionLabs(false)
        let joined = try remote.forkJoiningOfflineNotebook(local)
        XCTAssertEqual(try joined.encryptionMetadata().labsEnabled, false)
    }

    #if DEBUG
    func testFormatFourIsRefused() throws {
        let catalog = try NotebookCatalogDocument()
        try catalog.putRootForTesting("schemaVersion", .Uint(4))
        XCTAssertThrowsError(
            try NotebookCatalogDocument(snapshot: catalog.snapshot())
        ) { XCTAssertEqual($0 as? NotebookCatalogError, .unsupportedSchemaVersion) }
    }
    #endif

    func testOfflineJoinKeepsEncryptionAndTheFormat() throws {
        let local = try NotebookCatalogDocument()
        let (note, password, generation) = try encryptedNote(in: local)
        let remote = try NotebookCatalogDocument()
        let joined = try remote.forkJoiningOfflineNotebook(local)
        XCTAssertEqual(joined.schemaVersion, 3)
        let metadata = try joined.encryptionMetadata()
        XCTAssertEqual(metadata.passwords[password.id], password)
        XCTAssertEqual(metadata.generation(of: note), generation)
    }

    func testCombineKeepsTheOtherKeysOfANoteBothNotebooksHave() throws {
        let stored = try NotebookCatalogDocument()
        let note = try stored.add(kind: .note, name: "Shared.md")
        let other = try stored.fork()
        func encrypt(_ catalog: NotebookCatalogDocument, _ text: String) throws -> UUID {
            let (password, key) = try NotePassword.create(text, hint: "", rounds: 1_000)
            try catalog.addPassword(password)
            let record = try NoteKeyRecord.create(noteID: note, password: password.id, passwordKey: key)
            try catalog.addKey(record, for: note)
            try catalog.setCurrentGeneration(record.generation, for: note)
            return record.generation
        }
        let mine = try encrypt(stored, "mine")
        let theirs = try encrypt(other, "theirs")
        let combined = try stored.forkCombining(other, intoFolderNamed: "Other")
        let metadata = try combined.encryptionMetadata()
        // The note stays as it is here, and the other copy can still open.
        XCTAssertEqual(metadata.generation(of: note), mine)
        XCTAssertNotNil(metadata.keys[note]?[theirs])
    }

    func testCombineBringsTheAddedNotesEncryption() throws {
        let other = try NotebookCatalogDocument()
        let (note, password, generation) = try encryptedNote(in: other)
        let stored = try NotebookCatalogDocument()
        let combined = try stored.forkCombining(other, intoFolderNamed: "Other")
        XCTAssertEqual(combined.schemaVersion, 3)
        let metadata = try combined.encryptionMetadata()
        XCTAssertEqual(metadata.passwords[password.id], password)
        XCTAssertEqual(metadata.generation(of: note), generation)
        XCTAssertNotNil(metadata.keys[note]?[generation])
    }
}
