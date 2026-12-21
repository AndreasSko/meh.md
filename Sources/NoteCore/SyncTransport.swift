import Automerge
import CryptoKit
import Foundation
import Synchronization

public enum SyncDocumentKind: String, Codable, Sendable {
    case note, catalog
}

/// Version 1 preserves the single-note wire format. Version 2 binds each
/// snapshot to a notebook and distinguishes note bodies from catalog metadata.
/// The legacy `snapshot.noteID` field is the document ID for either kind.
public struct SyncRecord: Codable, Equatable, Sendable {
    public let id: String
    public let snapshot: NoteSnapshot
    public let protocolVersion: Int
    public let kind: SyncDocumentKind
    public let notebookID: UUID?
    /// nil for a full copy. Otherwise `snapshot.data` holds only the note's
    /// changes since these heads, and `snapshot.heads` the heads they reach.
    /// Format 3 notebooks may hold such records; see `NotebookSyncFormat`.
    public let base: Set<String>?

    public init(snapshot: NoteSnapshot) {
        self.snapshot = snapshot
        protocolVersion = 1
        kind = .note
        notebookID = nil
        base = nil
        id = Self.digest(snapshot: snapshot, kind: .note, notebookID: nil, base: nil)
    }

    public init(snapshot: NoteSnapshot, notebookID: UUID) {
        self.snapshot = snapshot
        protocolVersion = 2
        kind = .note
        self.notebookID = notebookID
        base = nil
        id = Self.digest(snapshot: snapshot, kind: .note, notebookID: notebookID, base: nil)
    }

    /// A note's changes since `base`, from `encodeChangesSince`.
    public init(changes: NoteSnapshot, since base: Set<String>, notebookID: UUID) {
        snapshot = changes
        protocolVersion = 2
        kind = .note
        self.notebookID = notebookID
        self.base = base
        id = Self.digest(snapshot: changes, kind: .note, notebookID: notebookID, base: base)
    }

    public var isChanges: Bool { base != nil }

    public init(catalog: NotebookCatalogSnapshot) {
        snapshot = NoteSnapshot(
            data: catalog.data, heads: catalog.heads, noteID: catalog.notebookID)
        protocolVersion = 2
        kind = .catalog
        notebookID = catalog.notebookID
        base = nil
        id = Self.digest(snapshot: snapshot, kind: .catalog, notebookID: notebookID, base: nil)
    }

    public var catalogSnapshot: NotebookCatalogSnapshot? {
        guard protocolVersion == 2, kind == .catalog, let notebookID else { return nil }
        return NotebookCatalogSnapshot(
            data: snapshot.data, heads: snapshot.heads, notebookID: notebookID)
    }

    /// Records that passed validation. A record moves from the transport's
    /// inbox to the replica and is validated at each step, and reading a
    /// large catalog is slow. A hit needs the exact record, bytes and heads
    /// included, because the ID doesn't cover the heads or the protocol
    /// version. Only successes are kept, and only in memory, so a restart
    /// or app update validates again.
    private static let validated = Mutex(CloudKitRecordEvidenceCache<Void>(
        maximumEntries: 1_024, maximumPayloadBytes: 32 * 1_024 * 1_024))

    /// Benchmarks start a device as a fresh process would.
    static func forgetValidatedRecords() {
        validated.withLock { $0 = CloudKitRecordEvidenceCache<Void>(
            maximumEntries: 1_024, maximumPayloadBytes: 32 * 1_024 * 1_024) }
    }

    public func validate() throws {
        if Self.validated.withLock({ $0.cachedValue(for: self) }) != nil { return }
        _ = try validatedContents()
        Self.validated.withLock { $0.store((), for: self) }
    }

    /// Checks that the ID matches the record's contents and kind, without
    /// reading the document. Much faster than `validate()`.
    func validateIdentity() throws {
        guard id == Self.digest(
            snapshot: snapshot, kind: kind, notebookID: notebookID, base: base
        ) else {
            throw SyncError.invalidRecord
        }
        if let base {
            guard protocolVersion == 2, kind == .note, !base.isEmpty, !snapshot.heads.isEmpty,
                  NotebookHistoryChecker.changeHashes(base) != nil,
                  NotebookHistoryChecker.changeHashes(snapshot.heads) != nil
            else { throw SyncError.invalidRecord }
        }
        switch protocolVersion {
        case 1:
            guard kind == .note, notebookID == nil else { throw SyncError.invalidRecord }
        case 2:
            guard let notebookID,
                  kind == .note || snapshot.noteID == notebookID else {
                throw SyncError.invalidRecord
            }
        default:
            throw SyncError.invalidRecord
        }
    }

    /// Runs `check` (by default, full validation) on every core, as each
    /// record is read on its own. Throws the first failure; once one fails or
    /// `isCancelled` returns true, the others stop. Progress counts checked
    /// records, in order.
    static func validateAll(
        _ records: [SyncRecord],
        check: @Sendable (SyncRecord) throws -> Void = { try $0.validate() },
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws {
        let total = records.count
        let interval = max(1, total / 100)
        progress?(0, total)
        guard total > 0 else { return }
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var completed = 0
            var failure: (any Error)?
        }
        let shared = Shared()
        let workers = min(total, ProcessInfo.processInfo.activeProcessorCount)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: total, by: workers) {
                let failure: (any Error)?
                if isCancelled() {
                    failure = CancellationError()
                } else {
                    do {
                        try check(records[index])
                        failure = nil
                    } catch { failure = error }
                }
                let stop = shared.lock.withLock {
                    if let failure, shared.failure == nil { shared.failure = failure }
                    guard shared.failure == nil else { return true }
                    shared.completed += 1
                    if shared.completed == total || shared.completed.isMultiple(of: interval) {
                        progress?(shared.completed, total)
                    }
                    return false
                }
                if stop { return }
            }
        }
        if let failure = shared.failure { throw failure }
        if isCancelled() { throw CancellationError() }
    }

    /// Validates a catalog record and returns the catalog it read, so the
    /// caller doesn't read it again. The caller owns the returned catalog.
    func validatedCatalog() throws -> NotebookCatalogDocument {
        guard kind == .catalog, let catalogSnapshot else { throw SyncError.invalidRecord }
        if Self.validated.withLock({ $0.cachedValue(for: self) }) != nil {
            return try NotebookCatalogDocument(snapshot: catalogSnapshot)
        }
        guard let catalog = try validatedContents() else { throw SyncError.invalidRecord }
        Self.validated.withLock { $0.store((), for: self) }
        return catalog
    }

    /// Returns the catalog read while validating a catalog record.
    private func validatedContents() throws -> NotebookCatalogDocument? {
        try validateIdentity()
        switch kind {
        case .note where isChanges:
            // Without the changes they build on, these can only be parsed;
            // applying them checks that they reach their heads.
            try Document().applyEncodedChanges(encoded: snapshot.data)
            return nil
        case .note:
            _ = try NoteDocument(snapshot: snapshot)
            return nil
        case .catalog:
            guard let catalogSnapshot else { throw SyncError.invalidRecord }
            return try NotebookCatalogDocument(snapshot: catalogSnapshot, forSync: true)
        }
    }

    private static func digest(
        snapshot: NoteSnapshot, kind: SyncDocumentKind, notebookID: UUID?, base: Set<String>?
    ) -> String {
        var hasher = SHA256()
        if let notebookID {
            hasher.update(data: Data(
                "meh-notebook-v2\n\(kind.rawValue)\n\(notebookID.uuidString)\n\(snapshot.noteID.uuidString)\n"
                    .utf8))
        }
        if let base {
            // Binds the base and heads, which full copies carry in their bytes.
            hasher.update(data: Data(
                "changes\n\(base.sorted().joined(separator: ","))\n\(snapshot.heads.sorted().joined(separator: ","))\n"
                    .utf8))
        }
        hasher.update(data: snapshot.data)
        return hasher.finalize().lowercaseHex
    }

    private enum CodingKeys: String, CodingKey {
        case id, snapshot, protocolVersion, kind, notebookID, base
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        snapshot = try values.decode(NoteSnapshot.self, forKey: .snapshot)
        protocolVersion = try values.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? 1
        kind =
            protocolVersion == 2
            ? try values.decode(SyncDocumentKind.self, forKey: .kind)
            : try values.decodeIfPresent(SyncDocumentKind.self, forKey: .kind) ?? .note
        notebookID = try values.decodeIfPresent(UUID.self, forKey: .notebookID)
        base = try values.decodeIfPresent(Set<String>.self, forKey: .base)
        if protocolVersion == 2 && !values.contains(.kind) { throw SyncError.invalidRecord }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(snapshot, forKey: .snapshot)
        if protocolVersion != 1 {
            try values.encode(protocolVersion, forKey: .protocolVersion)
            try values.encode(kind, forKey: .kind)
            try values.encodeIfPresent(notebookID, forKey: .notebookID)
            try values.encodeIfPresent(base, forKey: .base)
        }
    }
}

public struct SyncPage: Codable, Equatable, Sendable {
    public let records: [SyncRecord]
    public let cursor: String
    public let hasMore: Bool

    public init(records: [SyncRecord], cursor: String, hasMore: Bool) {
        self.records = records
        self.cursor = cursor
        self.hasMore = hasMore
    }
}

public struct SyncBatchResult: Sendable {
    public let acknowledgedIDs: Set<String>
    public let error: (any Error)?

    public init(acknowledgedIDs: Set<String>, error: (any Error)?) {
        self.acknowledgedIDs = acknowledgedIDs
        self.error = error
    }
}

/// Compressed snapshot bytes removed by maintenance, not provider quota usage.
public struct SyncSnapshotCleanupReport: Sendable, Equatable {
    public var deletedSnapshotCount: Int
    public var deletedCompressedPayloadBytes: Int

    /// Pair local bytes with the saved cleanup date even if the caller is
    /// cancelled before it can read the next maintenance status.
    public struct LocalCleanup: Sendable, Equatable {
        public let date: Date
        public let bytes: Int

        public init(date: Date, bytes: Int) {
            self.date = date
            self.bytes = bytes
        }
    }

    public var localCleanup: LocalCleanup?

    public init(
        deletedSnapshotCount: Int = 0,
        deletedCompressedPayloadBytes: Int = 0
    ) {
        self.deletedSnapshotCount = deletedSnapshotCount
        self.deletedCompressedPayloadBytes = deletedCompressedPayloadBytes
    }
}

/// Cheap local maintenance information, scoped to the transport's account.
/// Bytes estimate redundant compressed copies, not provider quota usage.
public struct SyncSnapshotMaintenanceStatus: Sendable, Equatable {
    public var lastSuccessfulCleanup: Date?
    public let maximumSnapshotsPerDocument: Int
    public let retainedSnapshotBytes: Int
    public let hasPendingCleanup: Bool
    public let hasNewSnapshotsSinceLastCleanup: Bool
    /// Stored records this device skipped because it couldn't read them.
    /// The rest of the notebook syncs; this shows that it happened.
    public let skippedRecordCount: Int

    public init(
        lastSuccessfulCleanup: Date? = nil,
        maximumSnapshotsPerDocument: Int = 0,
        retainedSnapshotBytes: Int = 0,
        hasPendingCleanup: Bool = false,
        hasNewSnapshotsSinceLastCleanup: Bool = true,
        skippedRecordCount: Int = 0
    ) {
        self.lastSuccessfulCleanup = lastSuccessfulCleanup
        self.maximumSnapshotsPerDocument = maximumSnapshotsPerDocument
        self.retainedSnapshotBytes = retainedSnapshotBytes
        self.hasPendingCleanup = hasPendingCleanup
        self.hasNewSnapshotsSinceLastCleanup = hasNewSnapshotsSinceLastCleanup
        self.skippedRecordCount = skippedRecordCount
    }
}

public enum SyncChangeRecordFormat: Sendable, Equatable {
    /// The backend stores only full copies.
    case unsupported
    /// The storage may be read by a device that doesn't understand change
    /// records. Publishing a format 3 catalog raises its requirement.
    case needsFormat
    /// Every device that reads the storage understands change records.
    case accepted
}

/// Distinguishes local receive verification from awaiting a cloud response.
public enum SyncReceiveActivity: Equatable, Sendable {
    case checkingHistory, waitingForCloud
}

/// Counts from work already planned by the transport; never a remote estimate.
public struct SyncCleanupProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case survivorVerification
        case deletion
    }

    public let stage: Stage
    public let completedCount: Int
    public let totalCount: Int
    public let confirmedDeletionCount: Int

    public init(
        stage: Stage, completedCount: Int, totalCount: Int,
        confirmedDeletionCount: Int = 0
    ) {
        self.stage = stage
        self.completedCount = completedCount
        self.totalCount = totalCount
        self.confirmedDeletionCount = confirmedDeletionCount
    }
}

/// Keep the callback's isolation consistent across clients that enable
/// NonisolatedNonsendingByDefault and the core transport protocol.
public typealias SyncReceiveActivityHandler = @Sendable (SyncReceiveActivity) async -> Void

/// A remote record store, not a peer-to-peer stream. All methods may be
/// retried after an uncertain result. Cursors are scoped to one backend.
public protocol SyncTransport: Sendable {
    /// Stable account + container + workspace scope; never a credential.
    var scope: String { get }
    /// Share account and read-format checks only within one explicit exchange.
    /// Publication must still fence the current remote format independently.
    func beginExchange() async throws
    func endExchange() async
    /// Atomically create the canonical seed if absent, otherwise return it.
    /// The canonical seed must also be discoverable through fetch.
    func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord
    /// A successful return acknowledges durable remote storage of this ID.
    func publish(_ record: SyncRecord) async throws
    /// Publish records together when the backend supports it. The result keeps
    /// partial acknowledgements if a later record fails.
    func publishBatch(_ records: [SyncRecord]) async throws -> SyncBatchResult
    /// nil starts a complete replay. Cleanup may leave stable cursor tombstones.
    func fetch(after cursor: String?) async throws -> SyncPage
    /// Durably suppress and remove version 2 note-body snapshots for confirmed
    /// deleted identities. Catalog snapshots and deletion markers remain.
    func purgeDeletedNotes(
        _ noteIDs: Set<UUID>, notebookID: UUID
    ) async throws
    func cleanupRedundantSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport
    func snapshotMaintenanceStatus(
        notebookID: UUID
    ) async throws -> SyncSnapshotMaintenanceStatus?
    /// The documents the storage holds at least one snapshot of, when the
    /// backend cannot rule out that stored snapshots were removed behind
    /// its back. nil means no check is due. An acknowledged document that
    /// is missing here is uploaded again.
    func storedDocumentIDs(notebookID: UUID) async throws -> Set<UUID>?
    func setReceiveActivityHandler(
        _ handler: SyncReceiveActivityHandler?
    ) async
    func setCleanupProgressHandler(
        _ handler: (@Sendable (SyncCleanupProgress) async -> Void)?
    ) async
    func setDiagnosticsHandler(
        _ handler: (@Sendable (String, [String: Int]) async -> Void)?
    ) async
    /// Whether change records (`SyncRecord.base`) may be published.
    func changeRecordFormat() async throws -> SyncChangeRecordFormat
    /// The earliest useful retry time known by the transport.
    func retryNotBefore() async -> Date?
    /// Repairs made while opening saved transport state, for the event log.
    func recoveryEvents() async -> [String]
}

extension SyncTransport {
    public func beginExchange() async throws {}
    public func endExchange() async {}

    public func snapshotMaintenanceStatus(
        notebookID: UUID
    ) async throws -> SyncSnapshotMaintenanceStatus? { nil }
    public func publishBatch(
        _ records: [SyncRecord]
    ) async throws -> SyncBatchResult {
        var acknowledgedIDs = Set<String>()
        for record in records {
            do {
                try await publish(record)
                acknowledgedIDs.insert(record.id)
            } catch {
                return SyncBatchResult(
                    acknowledgedIDs: acknowledgedIDs,
                    error: error
                )
            }
        }
        return SyncBatchResult(
            acknowledgedIDs: acknowledgedIDs,
            error: nil
        )
    }

    public func cleanupRedundantSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport {
        SyncSnapshotCleanupReport()
    }

    public func setReceiveActivityHandler(
        _ handler: SyncReceiveActivityHandler?
    ) async {}

    public func setCleanupProgressHandler(
        _ handler: (@Sendable (SyncCleanupProgress) async -> Void)?
    ) async {}

    public func setDiagnosticsHandler(
        _ handler: (@Sendable (String, [String: Int]) async -> Void)?
    ) async {}

    public func retryNotBefore() async -> Date? { nil }

    public func changeRecordFormat() async throws -> SyncChangeRecordFormat { .unsupported }

    public func storedDocumentIDs(notebookID: UUID) async throws -> Set<UUID>? { nil }

    public func recoveryEvents() async -> [String] { [] }

    public func purgeDeletedNotes(
        _ noteIDs: Set<UUID>, notebookID: UUID
    ) async throws {
        throw SyncError.unavailable(
            String(localized: "This sync transport does not support permanent body cleanup.")
        )
    }
}

/// A failed durable note write, distinct from waiting for a local save.
public struct LocalNoteSaveFailure: Error, LocalizedError {
    public let underlyingError: any Error

    public init(underlyingError: any Error) {
        self.underlyingError = underlyingError
    }

    public var errorDescription: String? {
        if let localized = underlyingError as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return String(describing: underlyingError)
    }
}

public enum SyncError: Error, Equatable, LocalizedError {
    case invalidRecord
    case identityConflict
    case disconnectedHistory
    case scopeChanged
    case invalidCursor
    case localSaveRequired
    case updateRequired(requiredVersion: UInt64)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRecord: String(localized: "The received note failed validation.")
        case .identityConflict:
            String(localized: "This device and the sync workspace contain different notes. Both have been preserved.")
        case .disconnectedHistory:
            String(localized: "The received note does not share this note's history.")
        case .scopeChanged:
            String(localized: "The sync account or workspace changed. Sync is paused to protect the local note.")
        case .invalidCursor: String(localized: "The sync cursor is invalid. A full replay is required.")
        case .localSaveRequired: String(localized: "Save this note locally before synchronizing.")
        case .updateRequired:
            String(localized: "Update meh.md to resume sync. You can keep editing your notes on this device.")
        case .unavailable(let message): message
        }
    }
}
