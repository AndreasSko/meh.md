import Darwin
import Foundation

public enum NoteFileStorageError: Error, Equatable {
    case invalidIncomingDocument
    case invalidCurrentDocument
    case noteIdentityMismatch
    case disconnectedHistory
    case recoverySourceChanged
}

enum NoteFileWriteStage: CaseIterable {
    case temporarySynced
    case previousReplaced
    case currentReplaced
    case directorySynced
}

enum NoteRecoveryStage: Equatable {
    case sourceRetained
    case currentRestored
    case directorySynced
}

public actor NoteFileStorage: NoteStorage {
    /// Only this file can create proof that bytes were decoded successfully.
    struct ValidatedSnapshot: Sendable {
        let snapshot: NoteSnapshot

        fileprivate init(_ snapshot: NoteSnapshot) {
            self.snapshot = snapshot
        }
    }

    public nonisolated let currentURL: URL
    public nonisolated let previousURL: URL
    /// The bytes this storage last wrote and decoded. While the current file
    /// still holds exactly them, the next save does not decode it again.
    private var lastWritten: ValidatedSnapshot?
    /// Heads of the versions `lastWritten` replaced, oldest first. A write
    /// only replaces a version whose heads are in the new history, so all of
    /// these are in the history of `lastWritten`'s bytes.
    private var replacedHeads: [Set<String>] = []
    private static let replacedHeadsLimit = 256

    public init(directory: URL) {
        currentURL = directory.appendingPathComponent("note.automerge")
        previousURL = directory.appendingPathComponent(
            "note.previous.automerge"
        )
    }

    /// For callers that keep the URLs, which take long to build.
    init(currentURL: URL, previousURL: URL) {
        self.currentURL = currentURL
        self.previousURL = previousURL
    }

    public func load() -> NoteLoadResult {
        load(current: candidate(at: currentURL))
    }

    /// A scan still reads the file on every call. Reuse only decoding, never
    /// presence or file metadata, so external replacement cannot hide changes.
    func load(reusing previous: ValidatedSnapshot?) -> (
        result: NoteLoadResult, validated: ValidatedSnapshot?
    ) {
        let current = candidate(at: currentURL, reusing: previous)
        if case let .valid(snapshot) = current {
            return (.current(snapshot), ValidatedSnapshot(snapshot))
        }
        return (load(current: current), nil)
    }

    private func load(current: Candidate) -> NoteLoadResult {
        switch current {
        case let .valid(snapshot):
            return .current(snapshot)
        case .unsupportedSchemaVersion:
            return .blocked(
                NoteLoadFailure(
                    current: .unsupportedSchemaVersion,
                    previous: failure(at: previousURL)
                )
            )
        case .absent, .corrupt, .unreadable:
            break
        }

        let previous = candidate(at: previousURL)
        if case let .valid(snapshot) = previous {
            return .recoveryRequired(
                NoteRecovery(
                    previous: snapshot,
                    currentFailure: current.failure,
                    currentMarker: current.marker
                )
            )
        }
        if case .absent = current, case .absent = previous {
            return .firstLaunch
        }
        return .blocked(
            NoteLoadFailure(
                current: current.failure,
                previous: previous.failure
            )
        )
    }

    /// Whether these bytes' history holds every one of `heads`, when that
    /// is known without decoding them: they are the bytes this storage last
    /// wrote, and `heads` are theirs or those of versions they replaced.
    /// Nil means unknown, not missing.
    func knownHistory(of data: Data, contains heads: Set<String>) -> Bool? {
        guard let lastWritten, lastWritten.snapshot.data == data else { return nil }
        if heads.isSubset(of: lastWritten.snapshot.heads) { return true }
        var remaining = heads.subtracting(lastWritten.snapshot.heads)
        for replaced in replacedHeads.reversed() {
            remaining.subtract(replaced)
            if remaining.isEmpty { return true }
        }
        return nil
    }

    public func save(_ snapshot: NoteSnapshot) throws {
        try write(snapshot)
    }

    /// Merges a received snapshot into the stored note. Decoding and merging
    /// run on this actor, away from the caller.
    ///
    /// A damaged or missing current file is repaired from the received
    /// snapshot, merged with the previous file when that is still valid. The
    /// damaged bytes are kept beside the note. Returns false, and changes
    /// nothing, for a file that cannot be read at all or that a newer app
    /// version wrote: neither is known to be damaged.
    func merge(_ remote: NoteSnapshot) throws -> Bool {
        switch load() {
        case .firstLaunch:
            try write(remote)
        case .current(let local):
            let document = try NoteDocument(snapshot: local)
            try document.merge(NoteDocument(snapshot: remote))
            if document.heads != local.heads { try write(document.snapshot()) }
        case .recoveryRequired(let recovery):
            guard Self.isDamaged(recovery.currentFailure) else { return false }
            let document = try NoteDocument(snapshot: recovery.previous)
            try document.merge(NoteDocument(snapshot: remote))
            try setAside(current: recovery.currentFailure == .corrupt, previous: false)
            try write(document.snapshot())
        case .blocked(let failure):
            guard Self.isDamaged(failure.current), Self.isDamaged(failure.previous) else {
                return false
            }
            _ = try NoteDocument(snapshot: remote)
            try setAside(
                current: failure.current == .corrupt, previous: failure.previous == .corrupt)
            try write(remote)
        }
        return true
    }

    /// Applies a change record to the stored note. False, changing nothing,
    /// while the note has no body yet or lacks the changes the record
    /// builds on; nil when its file can't be read.
    func applyChanges(_ record: SyncRecord) throws -> Bool? {
        switch load() {
        case .current(let local):
            guard let result = try NoteDocument.applying(changes: record, to: local) else {
                return false
            }
            if result.heads != local.heads { try write(result) }
            return true
        case .firstLaunch:
            return false
        case .blocked(let failure) where failure.current == .absent && failure.previous == .absent:
            return false
        case .recoveryRequired, .blocked:
            return nil
        }
    }

    private static func isDamaged(_ failure: NoteFileFailure) -> Bool {
        failure == .corrupt || failure == .absent
    }

    private func setAside(current: Bool, previous: Bool) throws {
        let directory = currentURL.deletingLastPathComponent()
        for (url, moved) in [(currentURL, current), (previousURL, previous)] where moved {
            try DurableFileIO.renameReplacing(url, with: directory.appendingPathComponent(
                "note.quarantine-\(UUID().uuidString).automerge"))
        }
        try DurableFileIO.syncDirectory(directory)
    }

    public func recover(_ recovery: NoteRecovery) throws -> NoteSnapshot {
        try recover(recovery, afterStage: { _ in })
    }

    func recover(
        _ recovery: NoteRecovery,
        afterStage: (NoteRecoveryStage) throws -> Void
    ) throws -> NoteSnapshot {
        let source = candidate(at: previousURL)
        guard case let .valid(previous) = source,
              previous == recovery.previous else {
            throw NoteFileStorageError.recoverySourceChanged
        }
        guard let expectedMarker = recovery.currentMarker else {
            throw NoteFileStorageError.recoverySourceChanged
        }

        let fileManager = FileManager.default
        let directory = currentURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let observedCurrent = candidate(at: currentURL)
        let retainedURL = quarantineURL(
            matching: expectedMarker,
            in: directory
        )
        let sourceAlreadyRetained: Bool
        if observedCurrent.marker == expectedMarker {
            sourceAlreadyRetained = retainedURL != nil
        } else if case let .valid(current) = observedCurrent,
                  current == previous,
                  retainedURL != nil || expectedMarker == .absent {
            try DurableFileIO.syncDirectory(directory)
            return previous
        } else if case .absent = observedCurrent, retainedURL != nil {
            sourceAlreadyRetained = true
        } else {
            throw NoteFileStorageError.recoverySourceChanged
        }

        let temporary = temporaryURL(in: directory, prefix: "recovery")
        defer { try? fileManager.removeItem(at: temporary) }
        try DurableFileIO.writeAndSync(previous.data, to: temporary)

        if expectedMarker != .absent, !sourceAlreadyRetained {
            let quarantineURL = directory.appendingPathComponent(
                "note.quarantine-\(UUID().uuidString).automerge"
            )
            switch expectedMarker {
            case let .bytes(data):
                try DurableFileIO.writeAndSync(data, to: quarantineURL)
            case .unreadable:
                try DurableFileIO.renameReplacing(
                    currentURL,
                    with: quarantineURL
                )
            case .absent:
                break
            }
            try DurableFileIO.syncDirectory(directory)
            try afterStage(.sourceRetained)
        }

        try DurableFileIO.renameReplacing(temporary, with: currentURL)
        try afterStage(.currentRestored)
        try DurableFileIO.syncDirectory(directory)
        try afterStage(.directorySynced)
        return previous
    }

    private func quarantineURL(
        matching marker: NoteFileMarker,
        in directory: URL
    ) -> URL? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return nil }
        return urls.first { url in
            url.lastPathComponent.hasPrefix("note.quarantine-")
                && candidate(at: url).marker == marker
        }
    }

    func write(
        _ snapshot: NoteSnapshot,
        afterStage: (NoteFileWriteStage) throws -> Void = { _ in }
    ) throws {
        let incoming: NoteDocument
        do {
            incoming = try NoteDocument(snapshot: snapshot)
        } catch {
            throw NoteFileStorageError.invalidIncomingDocument
        }

        let fileManager = FileManager.default
        let directory = currentURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let temporary = temporaryURL(in: directory, prefix: "current")
        let previousTemporary = temporaryURL(
            in: directory,
            prefix: "previous"
        )
        defer {
            try? fileManager.removeItem(at: temporary)
            try? fileManager.removeItem(at: previousTemporary)
        }

        try DurableFileIO.writeAndSync(snapshot.data, to: temporary)
        try afterStage(.temporarySynced)

        var replaced: [Set<String>] = []
        switch candidate(at: currentURL, reusing: lastWritten) {
        case .absent:
            break
        case let .valid(currentSnapshot):
            // The candidate's identity and heads come from decoding its bytes.
            guard currentSnapshot.noteID == incoming.noteID else {
                throw NoteFileStorageError.noteIdentityMismatch
            }
            // Looks up each head instead of listing the whole history.
            guard incoming.contains(heads: currentSnapshot.heads) else {
                throw NoteFileStorageError.disconnectedHistory
            }
            if let lastWritten, lastWritten.snapshot.data == currentSnapshot.data {
                replaced = replacedHeads
            }
            replaced.append(currentSnapshot.heads)
            try DurableFileIO.writeAndSync(
                currentSnapshot.data,
                to: previousTemporary
            )
            try DurableFileIO.renameReplacing(
                previousTemporary,
                with: previousURL
            )
            try DurableFileIO.syncDirectory(directory)
            try afterStage(.previousReplaced)
        case .corrupt, .unreadable, .unsupportedSchemaVersion:
            throw NoteFileStorageError.invalidCurrentDocument
        }

        try DurableFileIO.renameReplacing(temporary, with: currentURL)
        replacedHeads = Array(replaced.suffix(Self.replacedHeadsLimit))
        lastWritten = ValidatedSnapshot(NoteSnapshot(
            data: snapshot.data, heads: incoming.heads, noteID: incoming.noteID
        ))
        try afterStage(.currentReplaced)
        try DurableFileIO.syncDirectory(directory)
        try afterStage(.directorySynced)
    }

    private enum Candidate {
        case absent
        case valid(NoteSnapshot)
        case corrupt(Data)
        case unreadable(String)
        case unsupportedSchemaVersion(Data)

        var failure: NoteFileFailure {
            switch self {
            case .absent:
                .absent
            case .valid:
                preconditionFailure("A valid file has no failure")
            case .corrupt:
                .corrupt
            case .unreadable:
                .unreadable
            case .unsupportedSchemaVersion:
                .unsupportedSchemaVersion
            }
        }

        var marker: NoteFileMarker {
            switch self {
            case .absent:
                .absent
            case let .valid(snapshot):
                .bytes(snapshot.data)
            case let .corrupt(data),
                 let .unsupportedSchemaVersion(data):
                .bytes(data)
            case let .unreadable(identity):
                .unreadable(identity)
            }
        }
    }

    private func candidate(
        at url: URL, reusing previous: ValidatedSnapshot? = nil
    ) -> Candidate {
        var information = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            lstat(path, &information)
        }
        guard status == 0 else {
            if errno == ENOENT { return .absent }
            return .unreadable("lookup:\(errno)")
        }
        guard let data = try? Data(contentsOf: url) else {
            return .unreadable(Self.identity(for: information))
        }
        if let previous, previous.snapshot.data == data {
            return .valid(previous.snapshot)
        }
        do {
            let document = try NoteDocument(serializedData: data)
            return .valid(
                NoteSnapshot(
                    data: data,
                    heads: document.heads,
                    noteID: document.noteID
                )
            )
        } catch NoteDocumentError.unsupportedSchemaVersion {
            return .unsupportedSchemaVersion(data)
        } catch {
            return .corrupt(data)
        }
    }

    private func failure(at url: URL) -> NoteFileFailure {
        let result = candidate(at: url)
        if case .valid = result {
            return .valid
        }
        return result.failure
    }

    private func temporaryURL(in directory: URL, prefix: String) -> URL {
        directory.appendingPathComponent(
            ".\(prefix)-\(UUID().uuidString).tmp"
        )
    }

    private static func identity(for information: stat) -> String {
        [
            String(information.st_dev),
            String(information.st_ino),
            String(information.st_mode),
            String(information.st_size),
            String(information.st_mtimespec.tv_sec),
            String(information.st_mtimespec.tv_nsec),
        ].joined(separator: ":")
    }
}
