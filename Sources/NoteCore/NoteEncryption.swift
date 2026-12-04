import CommonCrypto
import CryptoKit
import Foundation

public enum NoteEncryptionError: Error, Equatable, Sendable {
    case wrongPassword
    case invalidKey
    case invalidSealedNote
    case unsupportedVersion
    case locked(UUID)
}

/// A password's public part, kept in the catalog. Anyone can read it; only
/// the password turns it into the key that opens this password's notes.
public struct NotePassword: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let hint: String
    let version: Int
    let salt: Data
    let rounds: UInt32
    /// An empty AES-GCM box sealed with the derived key. Opening it proves
    /// the password without opening a note.
    let check: Data

    /// OWASP's 2023 figure for PBKDF2-HMAC-SHA256. Deriving takes a few
    /// hundred milliseconds on a phone, once per unlock.
    static let defaultRounds: UInt32 = 600_000
    /// A damaged or forged record can't make one unlock run for minutes.
    static let maximumRounds: UInt32 = 10_000_000

    private enum CodingKeys: String, CodingKey {
        case id, hint, version = "v", salt, rounds, check
    }

    /// Creates a password with a new ID and returns it with its key, so the
    /// caller does not derive the key a second time.
    static func create(
        _ password: String, hint: String, rounds: UInt32 = defaultRounds
    ) throws -> (NotePassword, SymmetricKey) {
        let id = UUID()
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw NoteEncryptionError.invalidKey }
        let key = try Self.derive(password, salt: salt, rounds: rounds)
        let check = try AES.GCM.seal(
            Data(), using: key, authenticating: Self.checkContext(id)
        ).combined!
        return (
            NotePassword(
                id: id, hint: hint, version: 1, salt: salt, rounds: rounds, check: check),
            key
        )
    }

    /// Derives the key and checks it. Throws `wrongPassword` for any other
    /// password.
    func unlock(_ password: String) throws -> SymmetricKey {
        guard version == 1 else { throw NoteEncryptionError.unsupportedVersion }
        let key = try Self.derive(password, salt: salt, rounds: rounds)
        guard opens(with: key) else { throw NoteEncryptionError.wrongPassword }
        return key
    }

    func opens(with key: SymmetricKey) -> Bool {
        guard let box = try? AES.GCM.SealedBox(combined: check) else { return false }
        return (try? AES.GCM.open(box, using: key, authenticating: Self.checkContext(id)))
            != nil
    }

    private static func checkContext(_ id: UUID) -> Data {
        Data("meh-password-check/v1\n\(id.uuidString)".utf8)
    }

    static func derive(_ password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        guard (1...maximumRounds).contains(rounds), !salt.isEmpty else {
            throw NoteEncryptionError.invalidKey
        }
        let secret = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                secret.map { CChar(bitPattern: $0) }, secret.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                &derived, derived.count
            )
        }
        guard status == kCCSuccess else { throw NoteEncryptionError.invalidKey }
        defer { derived.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, 32, 0, 32) } }
        return SymmetricKey(data: derived)
    }
}

/// One way to reach a note generation's content key: sealed with a
/// password's key, or stored openly for a note whose encryption was removed.
/// Records are never edited; a password change adds a new generation, and a
/// generation can have records for several passwords.
struct NoteKeyRecord: Codable, Equatable, Sendable {
    let version: Int
    let generation: UUID
    /// `nil` for an open key: the note is no longer encrypted.
    let passwordID: UUID?
    let key: Data
    /// The encrypted folder the password came from. Taking back or removing
    /// that folder's encryption leaves notes with a password of their own.
    var folder: UUID? = nil

    private enum CodingKeys: String, CodingKey {
        case version = "v", generation = "gen", passwordID = "password", key, folder
    }

    var isOpen: Bool { passwordID == nil }

    static func create(
        noteID: UUID, generation: UUID = UUID(), key: SymmetricKey = SymmetricKey(size: .bits256),
        password: UUID, passwordKey: SymmetricKey, folder: UUID? = nil
    ) throws -> NoteKeyRecord {
        let sealed = try key.withUnsafeBytes { bytes in
            try AES.GCM.seal(
                Data(bytes), using: passwordKey,
                authenticating: context(noteID: noteID, generation: generation, password: password)
            ).combined!
        }
        return NoteKeyRecord(
            version: 1, generation: generation, passwordID: password, key: sealed, folder: folder)
    }

    static func open(generation: UUID = UUID(), key: SymmetricKey) -> NoteKeyRecord {
        NoteKeyRecord(
            version: 1, generation: generation, passwordID: nil,
            key: key.withUnsafeBytes { Data($0) })
    }

    /// The content key, given the password's key. An open record needs none.
    func contentKey(noteID: UUID, passwordKey: SymmetricKey?) throws -> SymmetricKey {
        guard version == 1 else { throw NoteEncryptionError.unsupportedVersion }
        guard let passwordID else {
            guard key.count == 32 else { throw NoteEncryptionError.invalidKey }
            return SymmetricKey(data: key)
        }
        guard let passwordKey else { throw NoteEncryptionError.locked(noteID) }
        do {
            let box = try AES.GCM.SealedBox(combined: key)
            let bytes = try AES.GCM.open(
                box, using: passwordKey,
                authenticating: Self.context(
                    noteID: noteID, generation: generation, password: passwordID))
            guard bytes.count == 32 else { throw NoteEncryptionError.invalidKey }
            return SymmetricKey(data: bytes)
        } catch let error as NoteEncryptionError {
            throw error
        } catch {
            throw NoteEncryptionError.invalidKey
        }
    }

    /// Bound to the note but not the notebook: joining or combining
    /// notebooks keeps note IDs, and must keep their notes readable.
    private static func context(noteID: UUID, generation: UUID, password: UUID) -> Data {
        Data(
            "meh-note-key/v1\n\(noteID.uuidString)\n\(generation.uuidString)\n\(password.uuidString)"
                .utf8)
    }
}

/// The sync identity of one generation of an encrypted note. Every
/// generation syncs as a document of its own, so the existing permanent
/// deletion can remove an old one completely without touching the newer one,
/// and a stale copy of it can never come back.
enum NoteGeneration {
    static func documentID(noteID: UUID, generation: UUID) -> UUID {
        var hasher = SHA256()
        hasher.update(data: Data("meh-note-generation/v1\n".utf8))
        hasher.update(data: Data(noteID.uuidString.utf8))
        hasher.update(data: Data("\n".utf8))
        hasher.update(data: Data(generation.uuidString.utf8))
        var bytes = Array(hasher.finalize().prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x80  // RFC 9562 version 8: custom
        bytes[8] = bytes[8] & 0x3f | 0x80  // RFC 9562 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// A folder whose notes are encrypted with one password.
struct EncryptedFolder: Codable, Equatable, Sendable {
    let version: Int
    let passwordID: UUID

    private enum CodingKeys: String, CodingKey {
        case version = "v", passwordID = "password"
    }
}

/// A note's Automerge document, sealed with the note's content key.
///
/// The bytes start with `MEHENC1\n`, a 4-byte big-endian header length and a
/// JSON header naming the note, its generation and the document's heads. The header
/// is authenticated together with the AES-GCM box that follows, so nobody can
/// move a body to another note, or change its heads, unnoticed. Sync reads
/// the heads from the header without the key.
struct SealedNote: Equatable, Sendable {
    struct Header: Codable, Equatable, Sendable {
        let version: Int
        let noteID: UUID
        let generation: UUID
        let heads: [String]

        private enum CodingKeys: String, CodingKey {
            case version = "v", noteID = "note", generation = "gen", heads
        }
    }

    static let magic = Data("MEHENC1\n".utf8)
    /// Larger headers come from damage or another writer; refuse them early.
    private static let maximumHeaderLength = 1 << 20

    let data: Data
    let header: Header

    var noteID: UUID { header.noteID }
    var generation: UUID { header.generation }
    var documentID: UUID {
        NoteGeneration.documentID(noteID: header.noteID, generation: header.generation)
    }
    var heads: Set<String> { Set(header.heads) }

    static func isSealed(_ data: Data) -> Bool { data.starts(with: magic) }

    init(data: Data) throws {
        guard data.starts(with: Self.magic), data.count >= Self.magic.count + 4 else {
            throw NoteEncryptionError.invalidSealedNote
        }
        let lengthStart = data.startIndex + Self.magic.count
        let length = data[lengthStart..<lengthStart + 4].reduce(0) { $0 << 8 | Int($1) }
        let headerStart = lengthStart + 4
        // The body is an AES-GCM box: a 12-byte nonce, the text and a
        // 16-byte tag.
        guard length > 0, length <= Self.maximumHeaderLength,
              data.endIndex - headerStart - length > 28 else {
            throw NoteEncryptionError.invalidSealedNote
        }
        let header: Header
        do {
            header = try JSONDecoder().decode(
                Header.self, from: data[headerStart..<headerStart + length])
        } catch {
            throw NoteEncryptionError.invalidSealedNote
        }
        guard header.version == 1 else { throw NoteEncryptionError.unsupportedVersion }
        guard header.heads == header.heads.sorted(), Set(header.heads).count == header.heads.count,
              !header.heads.isEmpty else {
            throw NoteEncryptionError.invalidSealedNote
        }
        self.data = data
        self.header = header
    }

    /// Seals a validated snapshot. Every call uses a fresh random nonce.
    static func seal(_ snapshot: NoteSnapshot, generation: UUID, key: SymmetricKey) throws
        -> SealedNote
    {
        let header = Header(
            version: 1, noteID: snapshot.noteID, generation: generation,
            heads: snapshot.heads.sorted())
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let headerBytes = try encoder.encode(header)
        var prefix = magic
        let length = UInt32(headerBytes.count)
        prefix.append(contentsOf: [
            UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff),
            UInt8(length & 0xff),
        ])
        prefix.append(headerBytes)
        let box = try AES.GCM.seal(snapshot.data, using: key, authenticating: prefix)
        return try SealedNote(data: prefix + box.combined!)
    }

    /// Opens the body and checks it against its header: the Automerge
    /// document must have the header's note ID and heads.
    func open(key: SymmetricKey) throws -> NoteSnapshot {
        let length = data[data.startIndex + Self.magic.count..<data.startIndex + Self.magic.count + 4]
            .reduce(0) { $0 << 8 | Int($1) }
        let split = data.startIndex + Self.magic.count + 4 + length
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: data[split...])
            plain = try AES.GCM.open(box, using: key, authenticating: data[..<split])
        } catch {
            throw NoteEncryptionError.invalidKey
        }
        let snapshot = NoteSnapshot(data: plain, heads: heads, noteID: noteID)
        do {
            _ = try NoteDocument(snapshot: snapshot)
        } catch {
            throw NoteEncryptionError.invalidSealedNote
        }
        return snapshot
    }
}

/// The encryption records of one catalog.
public struct NotebookEncryptionMetadata: Equatable, Sendable {
    var passwords: [UUID: NotePassword] = [:]
    /// A note's current generations, the preferred one first. Two devices
    /// that change a note at once both leave theirs until one is retired.
    var currentGenerations: [UUID: [UUID]] = [:]
    /// Every key record by note and generation.
    var keys: [UUID: [UUID: [NoteKeyRecord]]] = [:]
    /// Generations, and plain bodies (`nil`), whose copies are being removed.
    var retired: [UUID: Set<UUID?>] = [:]
    /// Folder ID to the password its notes use.
    var folders: [UUID: UUID] = [:]
    public internal(set) var labsEnabled = false

    public init() {}

    func generation(of noteID: UUID) -> UUID? { currentGenerations[noteID]?.first }

    /// Every password record, in a stable order.
    public var allPasswords: [NotePassword] {
        passwords.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public func password(_ id: UUID) -> NotePassword? { passwords[id] }

    /// The password a folder's notes use, if the folder is encrypted.
    public func folderPassword(_ folderID: UUID) -> UUID? { folders[folderID] }

    /// Notes encrypted with this password.
    public func notes(using password: UUID) -> Set<UUID> {
        Set(currentGenerations.keys.filter { passwordID(of: $0) == password })
    }

    /// Folders whose notes use this password.
    public func folders(using password: UUID) -> Set<UUID> {
        Set(folders.filter { $0.value == password }.keys)
    }

    /// A note with an open current key reads like a plain note.
    public func isEncrypted(_ noteID: UUID) -> Bool {
        guard let generation = generation(of: noteID) else { return false }
        return !(keys[noteID]?[generation]?.contains(where: \.isOpen) ?? false)
    }

    /// The encrypted folder a note's current password came from.
    func sourceFolder(of noteID: UUID) -> UUID? {
        guard let generation = generation(of: noteID) else { return nil }
        return keys[noteID]?[generation]?.lazy.compactMap(\.folder).first
    }

    public func passwordID(of noteID: UUID) -> UUID? {
        guard let generation = generation(of: noteID) else { return nil }
        return keys[noteID]?[generation]?.compactMap(\.passwordID).sorted { $0.uuidString < $1.uuidString }.first
    }

    /// Sync documents to remove for good: what encryption retired, and every
    /// sealed copy of the given permanently deleted notes. A plain body is
    /// the note's own ID; a sealed one is its generation's document ID.
    func purgedBodyIDs(deleted: Set<UUID>) -> Set<UUID> {
        var ids = Set<UUID>()
        for id in deleted {
            for generation in keys[id]?.keys ?? [:].keys {
                ids.insert(NoteGeneration.documentID(noteID: id, generation: generation))
            }
        }
        for (id, retired) in retired {
            let current = Set(currentGenerations[id] ?? [])
            for generation in retired {
                if let generation {
                    if !current.contains(generation) {
                        ids.insert(NoteGeneration.documentID(noteID: id, generation: generation))
                    }
                } else if !current.isEmpty {
                    ids.insert(id)
                }
            }
        }
        return ids
    }
}

/// Which generation a note is at, the catalog's `encryption.note.<id>`.
struct NoteGenerationIntent: Codable, Equatable, Sendable {
    let version: Int
    let generation: UUID

    private enum CodingKeys: String, CodingKey {
        case version = "v", generation = "gen"
    }
}

/// An encrypted note in a dated backup: its sealed body with the key and
/// password records that open it, so it can be read later with the password
/// even without the notebook. The text inside stays encrypted.
struct NotebookEncryptedBackup: Codable, Sendable {
    static let fileExtension = "mehencrypted"

    let format: String
    let noteID: UUID
    let passwords: [NotePassword]
    let keys: [NoteKeyRecord]
    let sealed: Data

    init(noteID: UUID, passwords: [NotePassword], keys: [NoteKeyRecord], sealed: Data) {
        format = "meh-encrypted-note/1"
        self.noteID = noteID
        self.passwords = passwords
        self.keys = keys
        self.sealed = sealed
    }

    /// Opens the note with one of its passwords.
    func open(with password: String) throws -> NoteSnapshot {
        let note = try SealedNote(data: sealed)
        for record in keys where record.generation == note.generation {
            guard let passwordID = record.passwordID,
                  let stored = passwords.first(where: { $0.id == passwordID }),
                  let passwordKey = try? stored.unlock(password) else { continue }
            return try note.open(key: record.contentKey(noteID: noteID, passwordKey: passwordKey))
        }
        throw NoteEncryptionError.wrongPassword
    }
}

/// What encrypting a folder changed, so Undo can give each note back its
/// earlier password, or no encryption.
public struct NotebookFolderEncryptionChange: Equatable, Sendable {
    public let folderID: UUID
    /// Each changed note's earlier password; `nil` when it wasn't encrypted.
    let previous: [UUID: UUID?]
}
