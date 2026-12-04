import CryptoKit
import Foundation

/// The files of an encrypted note: its current sealed copy, the one before
/// it, and sealed copies received while the note was locked or sealed with a
/// key this device doesn't know yet. Nothing here is ever plain text.
///
/// It lives in the note's own folder next to the plain files it replaces,
/// so permanent deletion removes both.
actor SealedNoteStorage {
    nonisolated let currentURL: URL
    nonisolated let previousURL: URL
    nonisolated let pendingURL: URL

    init(directory: URL) {
        currentURL = directory.appending(path: "note.sealed")
        previousURL = directory.appending(path: "note.previous.sealed")
        pendingURL = directory.appending(path: "pending")
    }

    /// The current copy, or the previous one when the current file is
    /// damaged. `nil` when neither can be read.
    func current() -> SealedNote? {
        for url in [currentURL, previousURL] {
            if let data = try? Data(contentsOf: url), let sealed = try? SealedNote(data: data) {
                return sealed
            }
        }
        return nil
    }

    /// The copy before the current one, if it can be read.
    func previous() -> SealedNote? {
        (try? Data(contentsOf: previousURL)).flatMap { try? SealedNote(data: $0) }
    }

    /// Writes a new current copy and keeps the one it replaces as previous.
    /// Each step is synced, so a crash leaves one of the two readable.
    /// Without `keepsPrevious`, no earlier copy is left once the new one is
    /// stored, for when the earlier ones had a key anyone could read.
    func write(_ sealed: SealedNote, keepsPrevious: Bool = true) throws {
        let directory = currentURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".sealed-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try DurableFileIO.writeAndSync(sealed.data, to: temporary)
        guard keepsPrevious else {
            try DurableFileIO.renameReplacing(temporary, with: currentURL)
            try DurableFileIO.syncDirectory(directory)
            try removePrevious()
            return
        }
        if let data = try? Data(contentsOf: currentURL), (try? SealedNote(data: data)) != nil {
            let previous = directory.appending(path: ".previous-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: previous) }
            try DurableFileIO.writeAndSync(data, to: previous)
            try DurableFileIO.renameReplacing(previous, with: previousURL)
        }
        try DurableFileIO.renameReplacing(temporary, with: currentURL)
        try DurableFileIO.syncDirectory(directory)
    }

    func removePrevious() throws {
        guard FileManager.default.fileExists(atPath: previousURL.path) else { return }
        try FileManager.default.removeItem(at: previousURL)
        try DurableFileIO.syncDirectory(previousURL.deletingLastPathComponent())
    }

    /// Sealed copies waiting to be merged, in a stable order.
    func pending() -> [SealedNote] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: pendingURL, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "sealed" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                (try? Data(contentsOf: url)).flatMap { try? SealedNote(data: $0) }
            }
    }

    /// Keeps a received copy until it can be merged. The same bytes are
    /// stored once.
    func addPending(_ sealed: SealedNote) throws {
        try FileManager.default.createDirectory(at: pendingURL, withIntermediateDirectories: true)
        let url = pendingURL.appending(path: Self.name(for: sealed))
        // A file damaged in place is replaced when its bytes arrive again.
        if (try? Data(contentsOf: url)) == sealed.data { return }
        let temporary = pendingURL.appending(path: ".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try DurableFileIO.writeAndSync(sealed.data, to: temporary)
        try DurableFileIO.renameReplacing(temporary, with: url)
        try DurableFileIO.syncDirectory(pendingURL)
    }

    func removePending(_ copies: [SealedNote]) throws {
        var failure: Error?
        for sealed in copies {
            do {
                try FileManager.default.removeItem(at: pendingURL.appending(path: Self.name(for: sealed)))
            } catch CocoaError.fileNoSuchFile {
            } catch {
                failure = failure ?? error
            }
        }
        if FileManager.default.fileExists(atPath: pendingURL.path) {
            try DurableFileIO.syncDirectory(pendingURL)
        }
        if let failure { throw failure }
    }

    private static func name(for sealed: SealedNote) -> String {
        SHA256.hash(data: sealed.data).map { String(format: "%02x", $0) }.joined() + ".sealed"
    }
}

/// The storage an open editor uses for an encrypted note: it reads and
/// writes the current generation's sealed copy with its content key.
struct SealedSessionStorage: NoteStorage {
    let noteID: UUID
    let generation: UUID
    let key: SymmetricKey
    let base: SealedNoteStorage

    func load() async -> NoteLoadResult {
        // The previous copy opens the note when the current one is damaged.
        let copies = [await base.current(), await base.previous()].compactMap { $0 }
        guard !copies.isEmpty else {
            return .blocked(NoteLoadFailure(current: .absent, previous: .absent))
        }
        for sealed in copies where sealed.noteID == noteID && sealed.generation == generation {
            if let snapshot = try? sealed.open(key: key) { return .current(snapshot) }
        }
        return .blocked(NoteLoadFailure(current: .corrupt, previous: .absent))
    }

    func save(_ snapshot: NoteSnapshot) async throws {
        guard snapshot.noteID == noteID else { throw NoteFileStorageError.noteIdentityMismatch }
        try await base.write(SealedNote.seal(snapshot, generation: generation, key: key))
    }

    func recover(_ recovery: NoteRecovery) async throws -> NoteSnapshot {
        throw NoteFileStorageError.recoverySourceChanged
    }
}
