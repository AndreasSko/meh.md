import CryptoKit
import Foundation
import XCTest

@testable import NoteCore

final class NoteEncryptionTests: XCTestCase {
    private let generation = UUID()

    func testPasswordUnlocksOnlyWithItsPassword() throws {
        let (password, key) = try NotePassword.create("correct horse", hint: "horse", rounds: 1_000)
        XCTAssertEqual(password.hint, "horse")
        XCTAssertEqual(try password.unlock("correct horse"), key)
        XCTAssertThrowsError(try password.unlock("correct house")) {
            XCTAssertEqual($0 as? NoteEncryptionError, .wrongPassword)
        }
    }

    func testPasswordSurvivesTheCatalogEncoding() throws {
        let (password, key) = try NotePassword.create("pässwörd", hint: "", rounds: 1_000)
        let decoded = try JSONDecoder().decode(
            NotePassword.self, from: JSONEncoder().encode(password))
        XCTAssertEqual(decoded, password)
        // Composed and decomposed umlauts are the same password.
        XCTAssertEqual(try decoded.unlock("pa\u{308}sswo\u{308}rd"), key)
    }

    func testCheckValueIsBoundToThePasswordID() throws {
        let (first, _) = try NotePassword.create("same", hint: "", rounds: 1_000)
        let (second, _) = try NotePassword.create("same", hint: "", rounds: 1_000)
        let swapped = NotePassword(
            id: second.id, hint: "", version: 1, salt: first.salt, rounds: first.rounds,
            check: first.check)
        XCTAssertThrowsError(try swapped.unlock("same"))
    }

    func testKeyRecordOpensOnlyForItsNoteAndGeneration() throws {
        let (password, passwordKey) = try NotePassword.create("pw", hint: "", rounds: 1_000)
        let noteID = UUID()
        let key = SymmetricKey(size: .bits256)
        let record = try NoteKeyRecord.create(
            noteID: noteID, key: key, password: password.id, passwordKey: passwordKey)
        let decoded = try JSONDecoder().decode(
            NoteKeyRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(try decoded.contentKey(noteID: noteID, passwordKey: passwordKey), key)
        XCTAssertThrowsError(try record.contentKey(noteID: UUID(), passwordKey: passwordKey))
        XCTAssertThrowsError(
            try record.contentKey(noteID: noteID, passwordKey: SymmetricKey(size: .bits256)))
        XCTAssertThrowsError(try record.contentKey(noteID: noteID, passwordKey: nil)) {
            XCTAssertEqual($0 as? NoteEncryptionError, .locked(noteID))
        }
        let moved = NoteKeyRecord(
            version: 1, generation: UUID(), passwordID: password.id, key: record.key)
        XCTAssertThrowsError(try moved.contentKey(noteID: noteID, passwordKey: passwordKey))
    }

    func testOpenKeyRecordNeedsNoPassword() throws {
        let key = SymmetricKey(size: .bits256)
        let record = NoteKeyRecord.open(key: key)
        XCTAssertTrue(record.isOpen)
        XCTAssertEqual(try record.contentKey(noteID: UUID(), passwordKey: nil), key)
    }

    func testGenerationDocumentIDsAreStableAndDistinct() {
        let note = UUID()
        let first = UUID()
        XCTAssertEqual(
            NoteGeneration.documentID(noteID: note, generation: first),
            NoteGeneration.documentID(noteID: note, generation: first))
        XCTAssertNotEqual(
            NoteGeneration.documentID(noteID: note, generation: first),
            NoteGeneration.documentID(noteID: note, generation: UUID()))
        XCTAssertNotEqual(NoteGeneration.documentID(noteID: note, generation: first), note)
    }

    func testSealedNoteRoundTripsAndExposesOnlyItsHeader() throws {
        let document = try NoteDocument(text: "Mum: the blue scarf")
        let snapshot = document.snapshot()
        let key = SymmetricKey(size: .bits256)
        let sealed = try SealedNote.seal(snapshot, generation: generation, key: key)

        XCTAssertTrue(SealedNote.isSealed(sealed.data))
        XCTAssertNil(sealed.data.range(of: Data("blue scarf".utf8)))
        let reread = try SealedNote(data: sealed.data)
        XCTAssertEqual(reread.noteID, snapshot.noteID)
        XCTAssertEqual(reread.generation, generation)
        XCTAssertEqual(
            reread.documentID,
            NoteGeneration.documentID(noteID: snapshot.noteID, generation: generation))
        XCTAssertEqual(reread.heads, snapshot.heads)
        XCTAssertEqual(try reread.open(key: key), snapshot)
    }

    func testEverySealUsesANewNonce() throws {
        let snapshot = try NoteDocument(text: "same").snapshot()
        let key = SymmetricKey(size: .bits256)
        let first = try SealedNote.seal(snapshot, generation: generation, key: key)
        let second = try SealedNote.seal(snapshot, generation: generation, key: key)
        XCTAssertNotEqual(first.data, second.data)
    }

    func testTamperedHeaderOrBodyDoesNotOpen() throws {
        let snapshot = try NoteDocument(text: "secret").snapshot()
        let key = SymmetricKey(size: .bits256)
        let sealed = try SealedNote.seal(snapshot, generation: generation, key: key)

        // Another note's ID in an otherwise valid header.
        let otherID = UUID()
        let moved = sealed.data.replacing(
            Data(snapshot.noteID.uuidString.utf8), with: Data(otherID.uuidString.utf8))
        XCTAssertEqual(try SealedNote(data: moved).noteID, otherID)
        XCTAssertThrowsError(try SealedNote(data: moved).open(key: key))

        var flipped = sealed.data
        flipped[flipped.count - 1] ^= 0x01
        XCTAssertThrowsError(try SealedNote(data: flipped).open(key: key))
        XCTAssertThrowsError(try sealed.open(key: SymmetricKey(size: .bits256)))
    }

    func testMalformedBytesAreRejectedBeforeDecrypting() {
        for bytes in [
            Data(), Data("MEHENC1\n".utf8), Data("MEHENC1\n\u{0}\u{0}\u{0}\u{0}".utf8),
            Data("MEHENC1\n\u{7f}\u{ff}\u{ff}\u{ff}{}".utf8), Data("not sealed".utf8),
        ] {
            XCTAssertThrowsError(try SealedNote(data: bytes))
        }
    }

    func testCleanupOnlyTreatsExactDuplicateSealedCopiesAsCovered() throws {
        let notebookID = UUID()
        let key = SymmetricKey(size: .bits256)
        let document = try NoteDocument(text: "one")
        let first = SyncRecord(
            sealed: try SealedNote.seal(document.snapshot(), generation: generation, key: key),
            notebookID: notebookID)
        let duplicate = SyncRecord(
            sealed: try SealedNote.seal(document.snapshot(), generation: generation, key: key),
            notebookID: notebookID)
        try document.replaceAll(with: "one two")
        let newer = SyncRecord(
            sealed: try SealedNote.seal(document.snapshot(), generation: generation, key: key),
            notebookID: notebookID)
        for record in [first, duplicate, newer] { try record.validate() }

        let histories = try [first, duplicate, newer].map(cleanupHistory)
        XCTAssertEqual(histories[0], first.snapshot.heads)
        // Same heads: one of the two goes, decided by the record ID alone.
        XCTAssertNotEqual(
            cleanupCovers(victim: first, history: histories[0],
                          survivor: duplicate, survivorHistory: histories[1]),
            cleanupCovers(victim: duplicate, history: histories[1],
                          survivor: first, survivorHistory: histories[0]))
        // An older sealed copy isn't provably covered without its key.
        XCTAssertFalse(cleanupCovers(
            victim: first, history: histories[0], survivor: newer, survivorHistory: histories[2]))
    }
}
