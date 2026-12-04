import CryptoKit
import Foundation

public enum NotebookEncryptionError: Error, Equatable, LocalizedError {
    /// The password has to be unlocked on this device first.
    case passwordLocked(UUID)
    case emptyPassword
    case unknownPassword

    public var errorDescription: String? {
        switch self {
        case .passwordLocked: "Enter the password first."
        case .emptyPassword: "Enter a password."
        case .unknownPassword: "This password no longer exists."
        }
    }
}

/// The password to encrypt with: one the notebook already has, or a new one.
public enum NotePasswordChoice: Sendable, Equatable {
    case existing(UUID)
    case new(password: String, hint: String)
}

extension NotebookReplica {
    /// Rounds for new passwords. Tests lower it; deriving takes most of a
    /// second on a phone at the default.
    nonisolated(unsafe) static var passwordRounds = NotePassword.defaultRounds

    // MARK: - State

    public var isEncryptionEnabled: Bool { encryption.labsEnabled }

    public func setEncryptionEnabled(_ enabled: Bool) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setEncryptionLabs(enabled)
            try await self.persistCatalog(next)
        }
    }

    public func isEncrypted(_ id: UUID) -> Bool { encryption.isEncrypted(id) }

    /// An encrypted note whose password isn't unlocked on this device.
    public func isLocked(_ id: UUID) -> Bool {
        guard let generation = encryption.generation(of: id) else { return false }
        return contentKey(id, generation: generation) == nil
    }

    /// Encrypted notes this device can't open right now.
    public var lockedNoteIDs: Set<UUID> {
        Set(encryption.currentGenerations.keys.filter(isLocked))
    }

    func contentKey(_ id: UUID, generation: UUID) -> SymmetricKey? {
        for record in encryption.keys[id]?[generation] ?? [] {
            let passwordKey = record.passwordID.flatMap { passwordKeys[$0] }
            guard record.isOpen || passwordKey != nil else { continue }
            if let key = try? record.contentKey(noteID: id, passwordKey: passwordKey) {
                return key
            }
        }
        return nil
    }

    func sealedStorage(_ id: UUID) -> SealedNoteStorage {
        if let store = sealedStores[id] { return store }
        let store = SealedNoteStorage(directory: directory.appending(path: "notes/\(id.uuidString)"))
        sealedStores[id] = store
        return store
    }

    func installEncryption(_ metadata: NotebookEncryptionMetadata) {
        let previous = encryption
        // A note created or moved into an encrypted folder changes only the
        // placements; the upkeep finds it.
        if !metadata.folders.isEmpty { scheduleEncryptionUpkeep([]) }
        guard metadata != previous else { return }
        encryption = metadata
        // Notes whose generation changed bring their files along, and notes
        // added to an encrypted folder elsewhere are encrypted here.
        let changed = Set(metadata.currentGenerations.keys).union(previous.currentGenerations.keys)
            .filter { metadata.currentGenerations[$0] != previous.currentGenerations[$0] }
        scheduleEncryptionUpkeep(changed)
    }

    // MARK: - Passwords

    public func createPassword(_ password: String, hint: String) async throws -> UUID {
        guard !password.isEmpty else { throw NotebookEncryptionError.emptyPassword }
        let rounds = Self.passwordRounds
        let (record, key) = try await Task.detached(priority: .userInitiated) {
            try NotePassword.create(password, hint: hint, rounds: rounds)
        }.value
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.addPassword(record)
            try await self.persistCatalog(next)
        }
        remember(key, for: record.id)
        return record.id
    }

    /// Unlocks every note that uses this password until it locks again.
    public func unlock(password id: UUID, with password: String) async throws {
        guard let record = encryption.passwords[id] else {
            throw NotebookEncryptionError.unknownPassword
        }
        let locks = lockCount
        let key = try await Task.detached(priority: .userInitiated) {
            try record.unlock(password)
        }.value
        // Lock Now while the key was derived wins.
        guard lockCount == locks else { return }
        remember(key, for: id)
    }

    /// Unlocks with a key saved on this device. Returns false when the key no
    /// longer opens the password, for example after it was replaced.
    @discardableResult
    public func unlock(password id: UUID, savedKey: Data) -> Bool {
        guard let record = encryption.passwords[id] else { return false }
        let key = SymmetricKey(data: savedKey)
        guard record.opens(with: key) else { return false }
        remember(key, for: id)
        return true
    }

    /// The unlocked key, to save on this device behind Face ID.
    public func passwordKey(_ id: UUID) -> Data? {
        passwordKeys[id].map { key in key.withUnsafeBytes { Data($0) } }
    }

    public func isUnlocked(password id: UUID) -> Bool { passwordKeys[id] != nil }

    private func remember(_ key: SymmetricKey, for id: UUID) {
        passwordKeys[id] = key
        unlockedPasswordIDs.insert(id)
        searchBodyGeneration &+= 1
        let notes = encryption.keys.filter { _, generations in
            generations.values.contains { $0.contains { $0.passwordID == id } }
        }.keys
        scheduleEncryptionUpkeep(Set(notes))
    }

    /// Locks every encrypted note again. Open editors of encrypted notes save
    /// what they have and then show nothing of the note.
    /// Returns the notes that stay open because what was typed in them
    /// couldn't be saved.
    @discardableResult
    public func lockAll() async -> Set<UUID> {
        lockCount &+= 1
        passwordKeys = [:]
        unlockedPasswordIDs = []
        var unsaved = Set<UUID>()
        for (id, session) in sessions where encryption.isEncrypted(id) {
            if await !session.lock() { unsaved.insert(id) }
        }
        searchBodyGeneration &+= 1
        return unsaved
    }

    // MARK: - Notes

    /// Encrypts a note, or gives an encrypted note another password. The
    /// note keeps its ID; it gets a new content key.
    public func encrypt(_ id: UUID, with choice: NotePasswordChoice) async throws {
        let password = try await resolve(choice)
        let record = try NoteKeyRecord.create(
            noteID: id, password: password, passwordKey: passwordKeys[password]!)
        try await changeGeneration(of: [id], to: [id: record])
    }

    /// The note stays sealed in storage, but with a key the catalog holds in
    /// the open: anyone with the notebook can read it, as before encrypting.
    public func removeEncryption(_ id: UUID) async throws {
        guard encryption.isEncrypted(id) else { return }
        try await changeGeneration(
            of: [id], to: [id: NoteKeyRecord.open(key: SymmetricKey(size: .bits256))])
    }

    /// Every note that uses this password gets a new one, with a new key, so
    /// the old password opens nothing written from now on.
    /// Returns the new password's ID.
    @discardableResult
    public func changePassword(_ id: UUID, to password: String, hint: String) async throws -> UUID {
        guard passwordKeys[id] != nil else { throw NotebookEncryptionError.passwordLocked(id) }
        let replacement = try await createPassword(password, hint: hint)
        guard let key = passwordKeys[replacement] else {
            throw NotebookEncryptionError.passwordLocked(replacement)
        }
        // Notes and folders are chosen after the slow derivation. One that
        // took the old password while the catalog write waited is caught by
        // the next pass.
        while true {
            let notes = encryption.notes(using: id)
            let folders = encryption.folders(using: id)
            if notes.isEmpty && folders.isEmpty { break }
            var records: [UUID: NoteKeyRecord] = [:]
            for note in notes {
                records[note] = try NoteKeyRecord.create(
                    noteID: note, password: replacement, passwordKey: key,
                    folder: encryption.sourceFolder(of: note))
            }
            try await changeGeneration(of: notes, to: records, folders: Dictionary(
                uniqueKeysWithValues: folders.map { ($0, Optional(replacement)) }))
        }
        return replacement
    }

    // MARK: - Folders

    /// Encrypts a folder: every note in it, and every note added later,
    /// uses this password. Notes in an encrypted folder inside it keep that
    /// folder's password. Returns what each note had, for Undo.
    @discardableResult
    public func encryptFolder(
        _ folderID: UUID, with choice: NotePasswordChoice
    ) async throws -> NotebookFolderEncryptionChange {
        let password = try await resolve(choice)
        let key = passwordKeys[password]!
        var records: [UUID: NoteKeyRecord] = [:]
        var previous: [UUID: UUID?] = [:]
        for note in try members(of: folderID) where encryption.passwordID(of: note) != password {
            previous[note] = encryption.isEncrypted(note) ? encryption.passwordID(of: note) : nil
            records[note] = try NoteKeyRecord.create(
                noteID: note, password: password, passwordKey: key, folder: folderID)
        }
        try await changeGeneration(
            of: Set(records.keys), to: records, folders: [folderID: password])
        return NotebookFolderEncryptionChange(folderID: folderID, previous: previous)
    }

    /// Takes back `encryptFolder`: the folder is no longer encrypted, and
    /// each note gets back what it had.
    public func revertFolderEncryption(_ change: NotebookFolderEncryptionChange) async throws {
        var records: [UUID: NoteKeyRecord] = [:]
        // A note given another password since keeps it.
        for (note, password) in change.previous where encryption.sourceFolder(of: note) == change.folderID {
            if let password {
                guard let key = passwordKeys[password] else {
                    throw NotebookEncryptionError.passwordLocked(password)
                }
                records[note] = try NoteKeyRecord.create(
                    noteID: note, password: password, passwordKey: key)
            } else {
                records[note] = .open(key: SymmetricKey(size: .bits256))
            }
        }
        // Notes added since get the folder's encryption removed too. A note
        // that already had this password keeps it.
        for note in try members(of: change.folderID)
        where records[note] == nil && encryption.sourceFolder(of: note) == change.folderID {
            records[note] = .open(key: SymmetricKey(size: .bits256))
        }
        try await changeGeneration(
            of: Set(records.keys), to: records, folders: [change.folderID: nil])
    }

    /// Decrypts the notes that got their password from this folder. Notes
    /// with a password of their own, or in an encrypted folder inside, stay.
    public func removeFolderEncryption(_ folderID: UUID) async throws {
        guard let password = encryption.folderPassword(folderID) else { return }
        let notes = try members(of: folderID).filter {
            encryption.passwordID(of: $0) == password && encryption.sourceFolder(of: $0) == folderID
        }
        var records: [UUID: NoteKeyRecord] = [:]
        for note in notes { records[note] = .open(key: SymmetricKey(size: .bits256)) }
        try await changeGeneration(of: notes, to: records, folders: [folderID: nil])
    }

    /// Writes a new note's first body. In an encrypted folder it is sealed
    /// with the folder's password in the same catalog change, so no plain
    /// copy is ever written; the password has to be unlocked here.
    func saveNewNote(_ note: NoteDocument, parentID: UUID?, in next: NotebookCatalogDocument) async throws {
        guard let folder = encryptedFolder(containing: parentID),
              let password = encryption.folderPassword(folder) else {
            try await noteStorage(note.noteID).save(note.snapshot())
            return
        }
        guard let passwordKey = passwordKeys[password] else {
            throw NotebookEncryptionError.passwordLocked(password)
        }
        let record = try NoteKeyRecord.create(
            noteID: note.noteID, password: password, passwordKey: passwordKey, folder: folder)
        try next.addKey(record, for: note.noteID)
        try next.setCurrentGeneration(record.generation, for: note.noteID)
        let key = try record.contentKey(noteID: note.noteID, passwordKey: passwordKey)
        try await sealedStorage(note.noteID).write(
            SealedNote.seal(note.snapshot(), generation: record.generation, key: key))
    }

    /// Moving plain notes into an encrypted folder needs its password here,
    /// so they are encrypted right away instead of staying plain inside it.
    func requireFolderPassword(movingInto parentID: UUID?, _ ids: [UUID]) throws {
        guard let password = folderPassword(containing: parentID),
              passwordKeys[password] == nil else { return }
        var children: [UUID?: [UUID]] = [:]
        for placement in placements { children[placement.parentID, default: []].append(placement.item.id) }
        var pending = ids
        var seen = Set<UUID>()
        while let id = pending.popLast() {
            guard seen.insert(id).inserted else { continue }
            if !encryption.isEncrypted(id),
               placements.contains(where: { $0.item.id == id && $0.item.kind == .note }) {
                throw NotebookEncryptionError.passwordLocked(password)
            }
            pending += children[id] ?? []
        }
    }

    /// The password a note placed in this folder needs, if any.
    public func folderPassword(containing parentID: UUID?) -> UUID? {
        encryptedFolder(containing: parentID).flatMap(encryption.folderPassword)
    }

    /// The closest encrypted folder at or above this one.
    public func encryptedFolder(containing parentID: UUID?) -> UUID? {
        var current = parentID
        var seen = Set<UUID>()
        while let id = current, seen.insert(id).inserted {
            if encryption.folderPassword(id) != nil { return id }
            current = placements.first { $0.item.id == id }?.parentID
        }
        return nil
    }

    /// The encrypted folder a note's password comes from, if any.
    public func encryptingFolder(of noteID: UUID) -> UUID? {
        let parent = placements.first { $0.item.id == noteID }?.parentID
        guard let folder = encryptedFolder(containing: parent),
              encryption.folderPassword(folder) == encryption.passwordID(of: noteID) else {
            return nil
        }
        return folder
    }

    /// What a password opens, as people see it: its encrypted folders, and
    /// notes that use it outside them.
    public func items(using passwordID: UUID) -> (folders: [UUID], notes: [UUID]) {
        let folders = encryption.folders(using: passwordID)
        let notes = encryption.notes(using: passwordID).filter {
            encryption.isEncrypted($0) && encryptingFolder(of: $0) == nil
        }
        return (folders.sorted { $0.uuidString < $1.uuidString },
                notes.sorted { $0.uuidString < $1.uuidString })
    }

    /// Passwords that still open something, for choosing and Settings.
    public var passwordsInUse: [NotePassword] {
        encryption.allPasswords.filter {
            let items = items(using: $0.id)
            return !items.folders.isEmpty || !items.notes.isEmpty
        }
    }

    /// Notes whose closest encrypted folder is this one, or would be once
    /// it is encrypted.
    private func members(of folderID: UUID) throws -> Set<UUID> {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        let placements = try catalog.placements()
        let parents = Dictionary(placements.map { ($0.item.id, $0.parentID) }) { first, _ in first }
        func closestEncryptedFolder(above id: UUID) -> UUID? {
            var current = parents[id] ?? nil
            var seen = Set<UUID>()
            while let parent = current, seen.insert(parent).inserted {
                if parent == folderID || encryption.folderPassword(parent) != nil { return parent }
                current = parents[parent] ?? nil
            }
            return nil
        }
        return Set(placements.filter {
            $0.item.kind == .note && !$0.item.isPermanentlyDeleted
                && closestEncryptedFolder(above: $0.item.id) == folderID
        }.map(\.item.id))
    }

    private func resolve(_ choice: NotePasswordChoice) async throws -> UUID {
        switch choice {
        case .existing(let id):
            guard encryption.passwords[id] != nil else {
                throw NotebookEncryptionError.unknownPassword
            }
            guard passwordKeys[id] != nil else { throw NotebookEncryptionError.passwordLocked(id) }
            return id
        case .new(let password, let hint):
            return try await createPassword(password, hint: hint)
        }
    }

    /// Records new generations in one catalog change, then moves each note's
    /// files. A note must be open on this device first, so nothing it holds
    /// is left behind under a key nobody here knows.
    private func changeGeneration(
        of ids: Set<UUID>, to records: [UUID: NoteKeyRecord],
        folders: [UUID: UUID?] = [:]
    ) async throws {
        for id in ids where isLocked(id) { throw NotebookReplicaError.noteLocked(id) }
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            for id in ids { try self.ensureAlive(id) }
            let next = try catalog.fork()
            for (folder, password) in folders { try next.setFolderPassword(password, for: folder) }
            for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard let record = records[id] else { continue }
                try next.addKey(record, for: id)
                try next.setCurrentGeneration(record.generation, for: id)
            }
            try await self.persistCatalog(next)
            for id in ids {
                do { _ = try await self.reconcileHoldingWrite(id) } catch {
                    self.reconcileFailures.insert(id)
                    throw error
                }
            }
        }
    }

    // MARK: - Moving files to the current generation

    /// Runs after encryption changed: encrypts notes that are now in an
    /// encrypted folder, then brings each changed note's files along.
    func scheduleEncryptionUpkeep(_ ids: Set<UUID>) {
        reconcileQueue.formUnion(ids.union(reconcileFailures))
        reconcileFailures = []
        folderScanPending = true
        guard reconcileTask == nil else { return }
        // It is often scheduled during a catalog write, and must not inherit
        // that write's ownership, or each of its own writes would count as
        // nested and fail.
        reconcileTask = Self.$holdsCatalogWrite.withValue(false) {
            Task { [weak self] in await self?.performEncryptionUpkeep() }
        }
    }

    /// Waits for queued encryption work, for callers that need it finished.
    public func waitForEncryptionUpkeep() async {
        while let task = reconcileTask { await task.value }
    }

    private func performEncryptionUpkeep() async {
        defer { reconcileTask = nil }
        await Task.yield()
        // More work can be queued while this runs; it is all done before
        // the task ends.
        while folderScanPending || !reconcileQueue.isEmpty {
            if folderScanPending {
                folderScanPending = false
                do { try await encryptFolderMembers() } catch {}
            }
            while let id = reconcileQueue.popFirst() {
                do {
                    _ = try await withCatalogWrite { try await self.reconcileHoldingWrite(id) }
                } catch {
                    reconcileFailures.insert(id)
                }
            }
            for (id, session) in sessions where session.isLocked {
                await unlockSessionIfPossible(id)
            }
        }
    }

    /// An open locked note opens once its password is known here.
    func unlockSessionIfPossible(_ id: UUID) async {
        guard let session = sessions[id], session.isLocked,
              let generation = encryption.generation(of: id),
              let key = contentKey(id, generation: generation) else { return }
        do {
            try await withCatalogWrite { try await self.reconcileHoldingWrite(id) }
        } catch { return }
        // Locked again, or changed, while that ran.
        guard session.isLocked, encryption.generation(of: id) == generation,
              contentKey(id, generation: generation) != nil else { return }
        await session.unlock(with: SealedSessionStorage(
            noteID: id, generation: generation, key: key, base: sealedStorage(id)))
        if !session.isLocked { checkLinksIfPending(id) }
    }

    /// A note created or moved into an encrypted folder, here or on another
    /// device, takes the folder's password once it is unlocked here.
    private func encryptFolderMembers() async throws {
        guard !encryption.folders.isEmpty, let catalog else { return }
        var records: [UUID: NoteKeyRecord] = [:]
        for placement in try catalog.placements()
        where placement.item.kind == .note && !placement.item.isPermanentlyDeleted {
            let id = placement.item.id
            guard let folder = encryptedFolder(containing: placement.parentID),
                  let password = encryption.folderPassword(folder),
                  encryption.passwordID(of: id) != password, !isLocked(id),
                  // A note's own password stays; a folder's gives way.
                  !encryption.isEncrypted(id) || encryption.sourceFolder(of: id) != nil,
                  let key = passwordKeys[password] else { continue }
            records[id] = try NoteKeyRecord.create(
                noteID: id, password: password, passwordKey: key, folder: folder)
        }
        guard !records.isEmpty else { return }
        try await changeGeneration(of: Set(records.keys), to: records)
    }

    /// Brings a note's local files to its current generation: merges the
    /// plain document and every sealed copy this device can open, seals the
    /// result with the current key, and then removes what it merged. Copies
    /// it can't open stay sealed for later. Returns false while locked.
    ///
    /// The caller holds the catalog write, which also serializes received
    /// updates of unopened notes.
    @discardableResult
    func reconcileHoldingWrite(_ id: UUID, plain extra: NoteSnapshot? = nil) async throws -> Bool {
        guard let generation = encryption.generation(of: id) else { return true }
        guard let key = contentKey(id, generation: generation) else {
            // Encrypted elsewhere while open here: what the editor holds is
            // saved where it was, and it locks until the password is known.
            if let session = sessions[id], !session.isLocked { await session.lock() }
            return false
        }
        let sealedStore = sealedStorage(id)
        let plainStore = noteStorage(id)
        if let load = sessionLoads[id] { await load.value }
        let session = sessions[id].flatMap { $0.isEditingEnabled ? $0 : nil }
        if let session {
            // What the editor holds is saved where it was; from now on it
            // saves to the current generation.
            try await session.flush()
            await session.switchStorage(to: SealedSessionStorage(
                noteID: id, generation: generation, key: key, base: sealedStore))
        }

        // Every copy this device holds, each with where it came from, so
        // only copies that really merged are removed afterwards.
        enum Source { case editor, received, plain, sealed(SealedNote) }
        var copies: [(document: NoteDocument, source: Source)] = []
        if let snapshot = session?.currentSnapshot {
            copies.append((try NoteDocument(snapshot: snapshot), .editor))
        }
        let current = await sealedStore.current()
        // The previous copy can hold the only readable edit when the
        // current one is damaged.
        let previous = await sealedStore.previous().flatMap { $0 == current ? nil : $0 }
        for sealed in [current, previous].compactMap({ $0 }) + (await sealedStore.pending())
        where sealed.noteID == id {
            guard let sealedKey = contentKey(id, generation: sealed.generation),
                  let snapshot = try? sealed.open(key: sealedKey),
                  let document = try? NoteDocument(snapshot: snapshot) else { continue }
            copies.append((document, .sealed(sealed)))
        }
        switch await plainStore.load() {
        case .current(let snapshot):
            copies.append((try NoteDocument(snapshot: snapshot), .plain))
        case .recoveryRequired(let recovery):
            copies.append((try NoteDocument(snapshot: recovery.previous), .plain))
        default:
            break
        }
        if let extra { copies.append((try NoteDocument(snapshot: extra), .received)) }
        guard let merged = try copies.first?.document.fork() else { return true }
        var mergedSealed: [SealedNote] = []
        var mergedPlain = false
        for (index, copy) in copies.enumerated() {
            if index > 0 {
                // A copy with no shared history can't be the same note: it
                // stays where it is, and nothing of it is deleted.
                guard (try? merged.merge(copy.document)) != nil else {
                    // A received plain copy is kept nowhere else.
                    if case .received = copy.source { throw SyncError.identityConflict }
                    continue
                }
            }
            switch copy.source {
            case .sealed(let sealed): mergedSealed.append(sealed)
            case .plain: mergedPlain = true
            case .editor, .received: break
            }
        }
        let snapshot = merged.snapshot()
        // Copies sealed with an open key, from before the note was encrypted
        // again, aren't kept beside a protected one.
        func isOpen(_ copy: SealedNote?) -> Bool {
            copy.map { encryption.keys[id]?[$0.generation]?.contains(where: \.isOpen) ?? false } ?? false
        }
        let dropsOpenCopies = encryption.isEncrypted(id) && (isOpen(current) || isOpen(previous))
        // Only a current copy that opened here counts as up to date.
        if current?.generation != generation || current?.heads != snapshot.heads
            || !(current.map(mergedSealed.contains) ?? false) {
            // Copies that didn't merge here move aside first.
            for copy in [current, previous].compactMap({ $0 }) where !mergedSealed.contains(copy) {
                try await sealedStore.addPending(copy)
            }
            try await sealedStore.write(
                SealedNote.seal(snapshot, generation: generation, key: key),
                keepsPrevious: !dropsOpenCopies)
        } else if dropsOpenCopies, previous.map(mergedSealed.contains) ?? true {
            // Left from a write that stopped before removing it.
            try await sealedStore.removePrevious()
        }
        if let session {
            try session.mergeRemote(snapshot)
            try await session.flush()
        } else if let waiting = sessions[id], waiting.isWaitingForRemoteBody {
            // The editor opened before the first copy arrived.
            await waiting.load()
        }
        try await sealedStore.removePending(mergedSealed)
        if mergedPlain { try await plainStore.removePlainFiles() }
        searchBodyGeneration &+= 1
        return true
    }

    // MARK: - Reading encrypted notes

    /// The stored body this device may read: a plain note's file, or an
    /// encrypted note's current copy while it is unlocked. A plain file left
    /// from before a note was encrypted is never read.
    func readableStoredSnapshot(_ id: UUID) async -> NoteSnapshot? {
        if encryption.generation(of: id) != nil { return await openEncryptedSnapshot(id) }
        guard case .current(let snapshot) = await noteStorage(id).load(), snapshot.noteID == id
        else { return nil }
        return snapshot
    }

    /// Placements for export: encrypted notes are left out, even while
    /// unlocked.
    public var plainOutputPlacements: [NotebookPlacement] {
        placements.filter { !($0.item.kind == .note && encryption.isEncrypted($0.item.id)) }
    }

    /// Notes that are encrypted now. Plain-text outputs leave them out.
    public var encryptedNoteIDs: Set<UUID> {
        Set(encryption.currentGenerations.keys.filter(encryption.isEncrypted))
    }

    /// Each encrypted note as one sealed file for a dated backup, with what
    /// opens it. Nothing in it is plain text.
    public func encryptedBackupFiles() async -> [UUID: Data] {
        var files: [UUID: Data] = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        for id in encryptedNoteIDs {
            // A copy from before the note was encrypted again would be
            // readable by anyone; the backup leaves it out. A note never
            // opened here has only a received copy.
            let store = sealedStorage(id)
            let copies = [await store.current()].compactMap { $0 } + (await store.pending())
            let protected = copies.filter { copy in
                let keys = encryption.keys[id]?[copy.generation] ?? []
                return copy.noteID == id && !keys.isEmpty && !keys.contains(where: \.isOpen)
            }
            guard let sealed = protected.first(where: { $0.generation == encryption.generation(of: id) })
                ?? protected.first else { continue }
            let keys = encryption.keys[id]?[sealed.generation] ?? []
            let passwords = keys.compactMap(\.passwordID).compactMap { encryption.passwords[$0] }
            let backup = NotebookEncryptedBackup(
                noteID: id, passwords: passwords, keys: keys, sealed: sealed.data)
            files[id] = try? encoder.encode(backup)
        }
        return files
    }

    /// The text of an encrypted note this device can open, or `nil`.
    func openEncryptedSnapshot(_ id: UUID) async -> NoteSnapshot? {
        guard let generation = encryption.generation(of: id),
              let key = contentKey(id, generation: generation) else { return nil }
        if let session = sessions[id], session.isEditingEnabled, let snapshot = session.currentSnapshot {
            return snapshot
        }
        guard let sealed = await sealedStorage(id).current(),
              sealed.generation == generation,
              // Locked while the file was read.
              contentKey(id, generation: generation) != nil else { return nil }
        return try? sealed.open(key: key)
    }

    // MARK: - Sync

    /// Receives a sealed copy: kept sealed, and merged when this device can
    /// open it.
    func applySealed(_ record: SyncRecord) async throws {
        guard let sealed = record.sealedNote, let catalog else { throw SyncError.invalidRecord }
        let id = sealed.noteID
        if try catalog.items().contains(where: { $0.id == id && $0.kind != .note }) {
            throw SyncError.identityConflict
        }
        if try deletedIDs.contains(id) { return }
        if encryption.retired[id]?.contains(sealed.generation) == true,
           contentKey(id, generation: sealed.generation) == nil {
            // Every change in it is in a newer copy already.
            return
        }
        try await withCatalogWrite {
            // Deleted while this waited for the write.
            if try self.deletedIDs.contains(id) { return }
            try await self.sealedStorage(id).addPending(sealed)
            try await self.reconcileHoldingWrite(id)
        }
    }

    /// Receives a plain copy of a note that is encrypted now, written before
    /// its device learned about it. Merged while unlocked; otherwise the
    /// coordinator receives it again after unlocking.
    func applyPlainToEncrypted(_ record: SyncRecord) async throws {
        let id = record.snapshot.noteID
        guard !isLocked(id) else { throw NotebookReplicaError.noteLocked(id) }
        try await withCatalogWrite {
            // Locked while this waited: received again after unlocking.
            guard try await self.reconcileHoldingWrite(id, plain: record.snapshot) else {
                throw NotebookReplicaError.noteLocked(id)
            }
        }
    }

    /// Records for upload: the current sealed copy of each encrypted note.
    /// A plain copy of an encrypted note is never offered.
    func sealedRecords(for ids: [UUID], notebookID: UUID) async -> [SyncRecord] {
        var records: [SyncRecord] = []
        for id in ids {
            if let sealed = await sealedStorage(id).current(), sealed.noteID == id {
                records.append(SyncRecord(sealed: sealed, notebookID: notebookID))
            }
        }
        return records
    }

    /// Bodies that newer copies replace: the plain body of an encrypted note
    /// and its older generations. Sync history checks skip them.
    var supersededBodyIDs: Set<UUID> {
        var ids = Set<UUID>()
        for (id, generations) in encryption.keys {
            ids.insert(id)
            let current = Set(encryption.currentGenerations[id] ?? [])
            for generation in generations.keys where !current.contains(generation) {
                ids.insert(NoteGeneration.documentID(noteID: id, generation: generation))
            }
        }
        return ids
    }

    /// Sealed and retired bodies an acknowledged catalog removes from sync
    /// storage, next to the notes it deleted permanently.
    func encryptedBodyIDsToPurge(in snapshot: NotebookCatalogSnapshot, deleted: Set<UUID>) throws -> Set<UUID> {
        try NotebookCatalogDocument(snapshot: snapshot).encryptionMetadata().purgedBodyIDs(deleted: deleted)
    }

    /// Retires what each uploaded current copy covers: the plain body and
    /// older generations, once this device's sealed copy is acknowledged and
    /// nothing it holds is left unmerged. Other devices that still hold
    /// unmerged edits keep them and merge them when they can.
    @discardableResult
    func retireCoveredBodies(acknowledged: [String: Set<String>]) async throws -> Bool {
        var retire: [(UUID, UUID?)] = []
        for (id, generations) in encryption.currentGenerations {
            guard let generation = generations.first,
                  contentKey(id, generation: generation) != nil,
                  let current = await sealedStorage(id).current(),
                  current.generation == generation,
                  acknowledged["\(SyncDocumentKind.encryptedNote.rawValue):"
                      + current.documentID.uuidString] == current.heads,
                  await sealedStorage(id).pending().isEmpty,
                  case .firstLaunch = await noteStorage(id).load() else { continue }
            let retired = encryption.retired[id] ?? []
            if !retired.contains(nil) { retire.append((id, nil)) }
            for older in Array(encryption.keys[id]?.keys ?? [:].keys)
            where !generations.contains(older) && !retired.contains(older) {
                retire.append((id, older))
            }
        }
        guard !retire.isEmpty else { return false }
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            var changed = false
            for (id, generation) in retire {
                // A copy received since the check above keeps what it covers.
                guard await self.sealedStorage(id).pending().isEmpty,
                      case .firstLaunch = await self.noteStorage(id).load() else { continue }
                try next.retire(generation, of: id)
                changed = true
            }
            if changed { try await self.persistCatalog(next) }
        }
        return true
    }
}
