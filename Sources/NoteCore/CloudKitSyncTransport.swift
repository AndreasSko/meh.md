import CloudKit
import Darwin
import Foundation
import Synchronization

public enum CloudKitSyncTransportError: Error, Equatable, LocalizedError {
    /// No iCloud account is signed in. Other statuses, such as restricted or
    /// temporarily unavailable, are `accountUnavailable`.
    case signedOut
    case accountUnavailable
    case corruptState
    case unrecoverableRetryDelay
    case invalidRemoteRecord
    /// A record arrived, but its downloaded file could not be read on this
    /// device. Fetching it again can succeed.
    case assetUnavailable
    case unexpectedDeletion
    case uploadFailed(code: Int)
    case uploadNotAcknowledged
    case snapshotTooLarge(
        documentID: UUID, kind: SyncDocumentKind = .note,
        displayName: String? = nil
    )

    public var errorDescription: String? {
        switch self {
        case .signedOut: String(localized: "No iCloud account is signed in.")
        case .accountUnavailable: String(localized: "An iCloud account is required for sync.")
        case .corruptState: String(localized: "The saved CloudKit sync state is corrupt.")
        case .unrecoverableRetryDelay:
            String(localized: "The saved CloudKit retry delay cannot be recovered safely. Sync is paused to avoid bypassing server throttling.")
        case .invalidRemoteRecord: String(localized: "CloudKit returned an invalid snapshot.")
        case .assetUnavailable: String(localized: "A downloaded snapshot could not be read.")
        case .unexpectedDeletion:
            String(localized: "A remote snapshot was deleted. Sync is paused to preserve history.")
        case let .uploadFailed(code):
            String(localized: "CloudKit upload failed (CKError code \(code)).")
        case .uploadNotAcknowledged:
            String(localized: "CloudKit did not acknowledge the requested snapshot.")
        case let .snapshotTooLarge(documentID, _, displayName):
            String(localized: "The snapshot for \(displayName ?? documentID.uuidString) exceeds the app's 64 MiB iCloud sync limit.")
        }
    }
}

struct CloudKitTransportState: Codable, Equatable {
    var accountRecordName: String
    var zoneName: String
    var protocolVersion: Int
    var inboxGeneration: UUID
    var engineState: Data?
    /// Where the last direct read of the zone ended, independent of the
    /// engine's own position.
    var zoneChangeToken: Data?
    var canonicalSnapshotID: String?
    fileprivate var inboxSlots: [SyncRecord?]
    var outbox: [String: SyncRecord]
    var deletedNoteIDs: Set<UUID>
    var purgedRecordIDs: Set<String>
    var pendingRemoteDeletionIDs: Set<String>
    var pendingSnapshotCleanup: [String: CloudKitSnapshotCleanupPlan]
    var lastSuccessfulSnapshotCleanupAt: Date?
    var lastSnapshotCleanupInboxCount: Int?
    var scannedDeletedNoteIDs: Set<UUID>
    var unresolvedRemoteDeletionRecordIDs: Set<String>
    var remoteDeletedSnapshotIDs: Set<String>
    /// Cloud records this device could not understand. They are skipped
    /// and read again after a relaunch, when an update may understand them.
    var unreadableRecordIDs: Set<String> = []
    /// Records whose downloaded file could not be read. One that fails
    /// again on a later try is skipped like an unreadable record, so a file
    /// that never arrives can't stop sync.
    var unavailableAssetRecordIDs: Set<String> = []
    /// Set when damaged state was replaced. The inbox then starts empty
    /// although this device has joined, and must not re-create the zone.
    var rebuiltAfterJoining = false
    var hasUnexpectedDeletion: Bool
    var remoteDeletionHaltReason: CloudKitRemoteDeletionHaltReason?
    var completedSyncStateMigrations: Set<String>
    var retryNotBefore: Date?
    var recoveredInvalidRetryDeadline = false

    init(
        accountRecordName: String,
        zoneName: String,
        protocolVersion: Int = 1
    ) {
        self.accountRecordName = accountRecordName
        self.zoneName = zoneName
        self.protocolVersion = protocolVersion
        inboxGeneration = UUID()
        engineState = nil
        zoneChangeToken = nil
        canonicalSnapshotID = nil
        inboxSlots = []
        outbox = [:]
        deletedNoteIDs = []
        purgedRecordIDs = []
        pendingRemoteDeletionIDs = []
        pendingSnapshotCleanup = [:]
        scannedDeletedNoteIDs = []
        unresolvedRemoteDeletionRecordIDs = []
        remoteDeletedSnapshotIDs = []
        hasUnexpectedDeletion = false
        remoteDeletionHaltReason = nil
        completedSyncStateMigrations = [
            CloudKitSyncStateMigration.legacySnapshotDeletionHalt
        ]
        retryNotBefore = nil
    }

    private enum CodingKeys: String, CodingKey {
        case diskFormatVersion, recordValidationStamp, recordsFailedVerification
        case accountRecordName, zoneName, protocolVersion, inboxGeneration
        case engineState, zoneChangeToken, canonicalSnapshotID, inbox, outbox, deletedNoteIDs, purgedRecordIDs
        case pendingRemoteDeletionIDs, scannedDeletedNoteIDs
        case pendingSnapshotCleanup, lastSuccessfulSnapshotCleanupAt
        case lastSnapshotCleanupInboxCount
        case unresolvedRemoteDeletionRecordIDs
        case remoteDeletedSnapshotIDs
        case hasUnexpectedDeletion, retryNotBefore
        case remoteDeletionHaltReason, completedSyncStateMigrations
        case unreadableRecordIDs, unavailableAssetRecordIDs, rebuiltAfterJoining
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountRecordName = try values.decode(String.self, forKey: .accountRecordName)
        zoneName = try values.decode(String.self, forKey: .zoneName)
        protocolVersion = try values.decodeIfPresent(
            Int.self, forKey: .protocolVersion
        ) ?? 1
        inboxGeneration = try values.decode(UUID.self, forKey: .inboxGeneration)
        engineState = try values.decodeIfPresent(Data.self, forKey: .engineState)
        zoneChangeToken = try values.decodeIfPresent(
            Data.self, forKey: .zoneChangeToken
        )
        canonicalSnapshotID = try values.decodeIfPresent(
            String.self, forKey: .canonicalSnapshotID
        )
        if let disk = decoder.userInfo[CloudKitStateDiskStorage.contextKey]
            as? CloudKitStateDiskStorage {
            inboxSlots = try values.decode(
                [CloudKitStateDiskStorage.Reference?].self, forKey: .inbox
            ).map { try $0.map { try disk.record(for: $0) } }
            outbox = try values.decode(
                [String: CloudKitStateDiskStorage.Reference].self, forKey: .outbox
            ).mapValues { try disk.record(for: $0) }
        } else {
            inboxSlots = try values.decode([SyncRecord?].self, forKey: .inbox)
            outbox = try values.decode([String: SyncRecord].self, forKey: .outbox)
        }
        deletedNoteIDs = try values.decodeIfPresent(
            Set<UUID>.self, forKey: .deletedNoteIDs
        ) ?? []
        purgedRecordIDs = try values.decodeIfPresent(
            Set<String>.self, forKey: .purgedRecordIDs
        ) ?? []
        pendingRemoteDeletionIDs = try values.decodeIfPresent(
            Set<String>.self, forKey: .pendingRemoteDeletionIDs
        ) ?? purgedRecordIDs
        pendingSnapshotCleanup = try values.decodeIfPresent(
            [String: CloudKitSnapshotCleanupPlan].self,
            forKey: .pendingSnapshotCleanup
        ) ?? [:]
        lastSuccessfulSnapshotCleanupAt = try values.decodeIfPresent(
            Date.self, forKey: .lastSuccessfulSnapshotCleanupAt
        )
        lastSnapshotCleanupInboxCount = try values.decodeIfPresent(
            Int.self, forKey: .lastSnapshotCleanupInboxCount
        )
        scannedDeletedNoteIDs = try values.decodeIfPresent(
            Set<UUID>.self, forKey: .scannedDeletedNoteIDs
        ) ?? []
        unresolvedRemoteDeletionRecordIDs = try values.decodeIfPresent(
            Set<String>.self,
            forKey: .unresolvedRemoteDeletionRecordIDs
        ) ?? []
        hasUnexpectedDeletion = try values.decode(
            Bool.self, forKey: .hasUnexpectedDeletion
        )
        remoteDeletionHaltReason = try values.decodeIfPresent(
            CloudKitRemoteDeletionHaltReason.self, forKey: .remoteDeletionHaltReason
        )
        completedSyncStateMigrations = try values.decodeIfPresent(
            Set<String>.self, forKey: .completedSyncStateMigrations
        ) ?? []
        remoteDeletedSnapshotIDs = try values.decodeIfPresent(
            Set<String>.self, forKey: .remoteDeletedSnapshotIDs
        ) ?? []
        unreadableRecordIDs = try values.decodeIfPresent(
            Set<String>.self, forKey: .unreadableRecordIDs
        ) ?? []
        unavailableAssetRecordIDs = try values.decodeIfPresent(
            Set<String>.self, forKey: .unavailableAssetRecordIDs
        ) ?? []
        rebuiltAfterJoining = try values.decodeIfPresent(
            Bool.self, forKey: .rebuiltAfterJoining
        ) ?? false
        do {
            retryNotBefore = try values.decodeIfPresent(
                Date.self, forKey: .retryNotBefore
            )
        } catch is DecodingError {
            retryNotBefore = nil
            recoveredInvalidRetryDeadline = true
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(accountRecordName, forKey: .accountRecordName)
        try values.encode(zoneName, forKey: .zoneName)
        try values.encode(protocolVersion, forKey: .protocolVersion)
        try values.encode(inboxGeneration, forKey: .inboxGeneration)
        try values.encodeIfPresent(engineState, forKey: .engineState)
        try values.encodeIfPresent(zoneChangeToken, forKey: .zoneChangeToken)
        try values.encodeIfPresent(canonicalSnapshotID, forKey: .canonicalSnapshotID)
        if let disk = encoder.userInfo[CloudKitStateDiskStorage.contextKey]
            as? CloudKitStateDiskStorage {
            try values.encode(CloudKitStateDiskStorage.formatVersion, forKey: .diskFormatVersion)
            if disk.recordsVerified {
                try values.encodeIfPresent(
                    disk.recordValidationStamp, forKey: .recordValidationStamp
                )
            }
            if disk.recordsFailedVerification {
                try values.encode(true, forKey: .recordsFailedVerification)
            }
            try values.encode(
                inboxSlots.map { try $0.map { try disk.reference(for: $0) } },
                forKey: .inbox
            )
            try values.encode(
                outbox.mapValues { try disk.reference(for: $0) }, forKey: .outbox
            )
        } else {
            try values.encode(inboxSlots, forKey: .inbox)
            try values.encode(outbox, forKey: .outbox)
        }
        try values.encode(deletedNoteIDs, forKey: .deletedNoteIDs)
        try values.encode(purgedRecordIDs, forKey: .purgedRecordIDs)
        try values.encode(
            pendingRemoteDeletionIDs,
            forKey: .pendingRemoteDeletionIDs
        )
        try values.encode(pendingSnapshotCleanup, forKey: .pendingSnapshotCleanup)
        try values.encodeIfPresent(
            lastSuccessfulSnapshotCleanupAt, forKey: .lastSuccessfulSnapshotCleanupAt
        )
        try values.encodeIfPresent(
            lastSnapshotCleanupInboxCount, forKey: .lastSnapshotCleanupInboxCount
        )
        try values.encode(
            scannedDeletedNoteIDs, forKey: .scannedDeletedNoteIDs
        )
        try values.encode(
            unresolvedRemoteDeletionRecordIDs,
            forKey: .unresolvedRemoteDeletionRecordIDs
        )
        try values.encode(hasUnexpectedDeletion, forKey: .hasUnexpectedDeletion)
        try values.encodeIfPresent(remoteDeletionHaltReason, forKey: .remoteDeletionHaltReason)
        try values.encode(completedSyncStateMigrations, forKey: .completedSyncStateMigrations)
        try values.encode(remoteDeletedSnapshotIDs, forKey: .remoteDeletedSnapshotIDs)
        if !unreadableRecordIDs.isEmpty {
            try values.encode(unreadableRecordIDs, forKey: .unreadableRecordIDs)
        }
        if !unavailableAssetRecordIDs.isEmpty {
            try values.encode(
                unavailableAssetRecordIDs, forKey: .unavailableAssetRecordIDs
            )
        }
        if rebuiltAfterJoining {
            try values.encode(rebuiltAfterJoining, forKey: .rebuiltAfterJoining)
        }
        try values.encodeIfPresent(retryNotBefore, forKey: .retryNotBefore)
    }

    var inbox: [SyncRecord] { inboxSlots.compactMap { $0 } }
    var inboxPositionCount: Int { inboxSlots.count }

    mutating func appendToInbox(_ record: SyncRecord) throws {
        try CloudKitSnapshotSizeLimit.validate(record)
        try record.validate()
        try appendValidatedRecord(record)
    }

    mutating func appendToInbox(
        _ validated: CloudKitValidatedBootstrapRecord
    ) throws {
        guard validated.mode.protocolVersion == protocolVersion else {
            throw SyncError.invalidRecord
        }
        try CloudKitSnapshotSizeLimit.validate(validated.record)
        try appendValidatedRecord(validated.record)
        // The canonical payload's digest is not its reserved cloud record name.
        // Remember that provenance on every accepted bootstrap path, including
        // a conflict, and discard intentions created before it was known.
        canonicalSnapshotID = validated.record.id
        pendingSnapshotCleanup = pendingSnapshotCleanup.filter {
            $0.value.victimID != validated.record.id
                && $0.value.survivorID != validated.record.id
        }
    }

    private mutating func appendValidatedRecord(
        _ record: SyncRecord
    ) throws {
        guard record.protocolVersion == protocolVersion else {
            throw SyncError.invalidRecord
        }
        try CloudKitSnapshotSizeLimit.validate(record)
        unresolvedRemoteDeletionRecordIDs.remove(record.id)
        remoteDeletedSnapshotIDs.remove(record.id)
        unreadableRecordIDs.remove(record.id)
        unavailableAssetRecordIDs.remove(record.id)
        if purgedRecordIDs.contains(record.id) {
            if record.protocolVersion == 2, record.kind == .note,
               deletedNoteIDs.contains(record.snapshot.noteID) {
                pendingRemoteDeletionIDs.insert(record.id)
            }
            return
        }
        guard !inboxSlots.contains(where: { $0?.id == record.id }) else {
            return
        }
        if record.protocolVersion == 2, record.kind == .note,
           deletedNoteIDs.contains(record.snapshot.noteID) {
            inboxSlots.append(nil)
            purgedRecordIDs.insert(record.id)
            pendingRemoteDeletionIDs.insert(record.id)
        } else {
            inboxSlots.append(record)
        }
    }

    mutating func appendToInboxIfChanged(
        _ record: SyncRecord
    ) throws -> Bool {
        let priorInboxCount = inboxSlots.count
        let priorPendingDeletionIDs = pendingRemoteDeletionIDs
        let priorPurgedRecordIDs = purgedRecordIDs
        let priorUnresolvedDeletionIDs = unresolvedRemoteDeletionRecordIDs
        let priorRemoteDeletedIDs = remoteDeletedSnapshotIDs
        try appendToInbox(record)
        return inboxSlots.count != priorInboxCount
            || pendingRemoteDeletionIDs != priorPendingDeletionIDs
            || purgedRecordIDs != priorPurgedRecordIDs
            || unresolvedRemoteDeletionRecordIDs != priorUnresolvedDeletionIDs
            || remoteDeletedSnapshotIDs != priorRemoteDeletedIDs
    }

    /// Empties the records' slots, so cursors keep their positions. Their IDs
    /// stay in `remoteDeletedSnapshotIDs`, so the deletion isn't observed
    /// again; a record that reappears in iCloud is received as new.
    mutating func compactInbox(_ recordIDs: Set<String>) {
        for index in inboxSlots.indices {
            if let record = inboxSlots[index], recordIDs.contains(record.id) {
                inboxSlots[index] = nil
            }
        }
    }

    mutating func purgeDeletedNotes(
        _ noteIDs: Set<UUID>, notebookID: UUID
    ) throws -> Set<String> {
        guard protocolVersion == 2 else {
            throw SyncError.unavailable(
                String(localized: "Permanent body cleanup requires notebook sync.")
            )
        }
        guard inbox.contains(where: {
            $0.kind == .catalog && $0.notebookID == notebookID
        }) else { throw SyncError.invalidRecord }
        for record in inbox where record.notebookID != notebookID {
            throw SyncError.invalidRecord
        }
        for record in outbox.values where record.notebookID != notebookID {
            throw SyncError.invalidRecord
        }
        deletedNoteIDs.formUnion(noteIDs)
        for index in inboxSlots.indices {
            guard let record = inboxSlots[index], record.kind == .note,
                  deletedNoteIDs.contains(record.snapshot.noteID) else {
                continue
            }
            purgedRecordIDs.insert(record.id)
            pendingRemoteDeletionIDs.insert(record.id)
            inboxSlots[index] = nil
        }
        let outboxIDsToRemove = outbox.values.compactMap { record in
            record.kind == .note
                && deletedNoteIDs.contains(record.snapshot.noteID)
                ? record.id : nil
        }
        for id in outboxIDsToRemove {
            purgedRecordIDs.insert(id)
            pendingRemoteDeletionIDs.insert(id)
            outbox[id] = nil
        }
        return pendingRemoteDeletionIDs
    }

    @discardableResult
    mutating func observeRemoteDeletions(
        _ recordNames: Set<String>, bootstrapRecordName: String
    ) -> Int {
        let priorUnresolved = unresolvedRemoteDeletionRecordIDs
        let previouslyUnexpected = hasUnexpectedDeletion
        pendingRemoteDeletionIDs.subtract(recordNames)
        unreadableRecordIDs.subtract(recordNames)
        unavailableAssetRecordIDs.subtract(recordNames)
        if protocolVersion == 1 {
            hasUnexpectedDeletion = hasUnexpectedDeletion
                || !recordNames.isEmpty
            return !previouslyUnexpected && hasUnexpectedDeletion ? 1 : 0
        }
        let catalogRecordIDs = Set(inbox.lazy.filter {
            $0.kind == .catalog
        }.map(\.id))
        let knownNoteRecordIDs = Set(inbox.lazy.filter {
            $0.kind == .note
        }.map(\.id))
        let knownSnapshotIDs = catalogRecordIDs.union(knownNoteRecordIDs)
        remoteDeletedSnapshotIDs.formUnion(recordNames.intersection(knownSnapshotIDs))
        let unexpectedSnapshotIDs = recordNames
            .intersection(knownSnapshotIDs)
            .subtracting(purgedRecordIDs)
            .subtracting([bootstrapRecordName])
        unresolvedRemoteDeletionRecordIDs.formUnion(
            unexpectedSnapshotIDs
        )
        hasUnexpectedDeletion = hasUnexpectedDeletion
            || recordNames.contains(bootstrapRecordName)
        if recordNames.contains(bootstrapRecordName) {
            remoteDeletionHaltReason = .canonicalBootstrapDeleted
        }
        let newlyUnresolved = unresolvedRemoteDeletionRecordIDs
            .subtracting(priorUnresolved).count
        return newlyUnresolved
            + (!previouslyUnexpected && hasUnexpectedDeletion ? 1 : 0)
    }

    mutating func resolveRemoteNoteDeletions(
        permanentMarkers: (SyncRecord) throws -> Set<UUID> = catalogPermanentMarkers
    ) throws {
        unresolvedRemoteDeletionRecordIDs.subtract(purgedRecordIDs)
        let unresolvedNotes = inbox.filter {
            $0.kind == .note && unresolvedRemoteDeletionRecordIDs.contains($0.id)
        }
        guard !unresolvedNotes.isEmpty else { return }
        var permanentlyDeletedIDs = Set<UUID>()
        for record in inbox where record.kind == .catalog {
            try Task.checkCancellation()
            permanentlyDeletedIDs.formUnion(try permanentMarkers(record))
        }
        unresolvedRemoteDeletionRecordIDs.subtract(unresolvedNotes.lazy.filter {
            permanentlyDeletedIDs.contains($0.snapshot.noteID)
        }.map(\.id))
    }

    func validateRemoteDeletions() throws {
        guard !hasUnexpectedDeletion,
              unresolvedRemoteDeletionRecordIDs.isEmpty else {
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
    }

    func validate(expectedProtocolVersion: Int) throws {
        try validate(expectedProtocolVersion: expectedProtocolVersion, reusing: nil)
    }

    /// Here, only the store's last successfully persisted state may supply
    /// trust; `SyncRecord.validate()` also reuses exact records it validated
    /// earlier in this process. Exact record equality includes bytes, heads,
    /// and identity; IDs alone cannot establish that a record has already
    /// passed validation.
    fileprivate func validate(
        expectedProtocolVersion: Int,
        reusing previous: CloudKitTransportState?,
        progress: CloudKitStateValidationProgress? = nil
    ) throws {
        guard protocolVersion == expectedProtocolVersion else {
            throw SyncError.scopeChanged
        }
        guard hasUnexpectedDeletion || remoteDeletionHaltReason == nil else {
            throw SyncError.invalidRecord
        }
        var changed: [SyncRecord] = []
        for (index, slot) in inboxSlots.enumerated() {
            guard let record = slot else { continue }
            let unchanged = previous.map {
                $0.inboxSlots.indices.contains(index)
                    && $0.inboxSlots[index] == record
            } ?? false
            if !unchanged { changed.append(record) }
            guard record.protocolVersion == protocolVersion else {
                throw SyncError.invalidRecord
            }
        }
        for (id, record) in outbox {
            if previous?.outbox[id] != record { changed.append(record) }
            guard id == record.id,
                  record.protocolVersion == protocolVersion else {
                throw SyncError.invalidRecord
            }
        }
        try SyncRecord.validateAll(changed, progress: progress)
        guard purgedRecordIDs.allSatisfy({ id in
            id.count == 64 && id.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
            }
        }) else { throw SyncError.invalidRecord }
        guard pendingRemoteDeletionIDs.isSubset(of: purgedRecordIDs),
              scannedDeletedNoteIDs.isSubset(of: deletedNoteIDs) else {
            throw SyncError.invalidRecord
        }
        if let canonicalSnapshotID {
            try CloudKitRemoteRecordValidator.validateSnapshotID(canonicalSnapshotID)
            guard inbox.contains(where: {
                $0.id == canonicalSnapshotID
                    && (protocolVersion == 1 || $0.kind == .catalog)
            }) else { throw SyncError.invalidRecord }
        }
        try validateSnapshotCleanupPlans()
        try unresolvedRemoteDeletionRecordIDs.forEach {
            try CloudKitRemoteRecordValidator.validateSnapshotID($0)
        }
        try remoteDeletedSnapshotIDs.forEach {
            try CloudKitRemoteRecordValidator.validateSnapshotID($0)
        }
        guard !inbox.contains(where: {
            $0.kind == .note && deletedNoteIDs.contains($0.snapshot.noteID)
        }), !outbox.values.contains(where: {
            $0.kind == .note && deletedNoteIDs.contains($0.snapshot.noteID)
        }) else { throw SyncError.invalidRecord }
    }

    func page(after cursor: String?, limit: Int) throws -> SyncPage {
        let offset: Int
        if let cursor {
            let prefix = "v2:\(inboxGeneration.uuidString):"
            guard cursor.hasPrefix(prefix),
                  let parsed = Int(cursor.dropFirst(prefix.count)),
                  parsed >= 0, parsed <= inboxSlots.count else {
                throw SyncError.invalidCursor
            }
            offset = parsed
        } else {
            offset = 0
        }
        let end = min(offset + max(1, limit), inboxSlots.count)
        return SyncPage(
            records: inboxSlots[offset..<end].compactMap { $0 },
            cursor: "v2:\(inboxGeneration.uuidString):\(end)",
            hasMore: end < inboxSlots.count
        )
    }

    func bufferedPage(after cursor: String?, limit: Int) throws -> SyncPage? {
        let page = try page(after: cursor, limit: limit)
        guard !page.records.isEmpty || page.hasMore else { return nil }
        return SyncPage(
            records: page.records,
            cursor: page.cursor,
            hasMore: true
        )
    }
}

/// Reports records checked while opening saved sync state in full.
public typealias CloudKitStateValidationProgress =
    @Sendable (_ completed: Int, _ total: Int) -> Void

actor CloudKitTransportStateStore {
    private let fileURL: URL
    private let diskStorage: CloudKitStateDiskStorage
    private let protocolVersion: Int
    private var state: CloudKitTransportState
    private var isRetired = false
    private var markerCache = CloudKitRecordEvidenceCache<Set<UUID>>()
    private var lastMarkerInbox: [SyncRecord?]?
    private var lastMarkerUnresolved: Set<String>?
    private var lastMarkerPurged: Set<String>?
    private var runningVerification: Task<Void, any Error>?
    private var historyCache = CloudKitRecordEvidenceCache<Set<String>>(
        maximumEntries: 256, maximumPayloadBytes: 64 * 1_024 * 1_024
    )
    nonisolated let writeHealth = CloudKitWriteHealth()
    nonisolated let savedRecordsCheck = CloudKitSavedRecordsCheck()
    /// Damaged saved state was set aside and replaced when opening.
    nonisolated let rebuiltDamagedState: Bool
    private let writeState: @Sendable (Data, URL) throws -> Void

    /// State files whose deferred check failed in this process. Their next
    /// open checks every record even if saving that failure did not work.
    private static let failedVerification = Mutex<Set<String>>([])

    /// Decoding and validating the durable inbox can be substantial. Leave
    /// the caller's executor before opening it, including MainActor callers.
    @concurrent
    nonisolated static func open(
        directory: URL,
        accountRecordName: String,
        zoneName: String,
        protocolVersion: Int = 1,
        recordValidationStamp: String? = CloudKitStateDiskStorage.buildStamp,
        writeState: (@Sendable (Data, URL) throws -> Void)? = nil,
        defersRecordVerification: Bool = false,
        validationProgress: CloudKitStateValidationProgress? = nil
    ) async throws -> CloudKitTransportStateStore {
        try CloudKitTransportStateStore(
            directory: directory, accountRecordName: accountRecordName,
            zoneName: zoneName, protocolVersion: protocolVersion,
            recordValidationStamp: recordValidationStamp,
            writeState: writeState,
            defersRecordVerification: defersRecordVerification,
            validationProgress: validationProgress
        )
    }

    init(
        directory: URL,
        accountRecordName: String,
        zoneName: String,
        protocolVersion: Int = 1,
        recordValidationStamp: String? = CloudKitStateDiskStorage.buildStamp,
        writeState: (@Sendable (Data, URL) throws -> Void)? = nil,
        defersRecordVerification: Bool = false,
        validationProgress: CloudKitStateValidationProgress? = nil
    ) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        self.protocolVersion = protocolVersion
        let write = writeState ?? SyncFileIO.replace
        self.writeState = write
        let disk = CloudKitStateDiskStorage(
            directory: directory, recordValidationStamp: recordValidationStamp
        )
        diskStorage = disk
        let stateURL = directory.appendingPathComponent("cloudkit-sync-state.json")
        fileURL = stateURL
        let statePath = fileURL.standardizedFileURL.path
        // Kept until an open checks every record or replaces the state, so
        // an open that fails to read the file doesn't lose it.
        let failedEarlier = Self.failedVerification.withLock { $0.contains(statePath) }
        var rebuilt = false
        var loaded: CloudKitTransportState?
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch {
                // Unreadable is not damaged: the device may be locked.
                throw CloudKitSyncTransportError.corruptState
            }
            do {
                let decoded = try diskStorage.decode(data)
                // Every record this build writes passes full validation first,
                // and loading checked each payload against its digest. Only
                // the record decoding is skipped; every state invariant runs.
                // Only the slow full check reports progress.
                if decoded.validatedByThisBuild {
                    try decoded.state.validate(
                        expectedProtocolVersion: protocolVersion, reusing: decoded.state
                    )
                } else if defersRecordVerification, !decoded.legacy,
                          !decoded.failedVerification, !failedEarlier,
                          // Legacy recovery reads histories before sync starts.
                          !decoded.state.needsLegacySnapshotDeletionRecovery {
                    // Another build validated these records, and the digests
                    // prove they are unchanged. Records are validated again
                    // when applied or sent, so the check against this build's
                    // rules can wait for verifySavedRecords(), and sync can start.
                    // Record IDs select what deletions remove from iCloud, so
                    // they must match their contents now.
                    try decoded.state.validate(
                        expectedProtocolVersion: protocolVersion, reusing: decoded.state
                    )
                    try SyncRecord.validateAll(
                        decoded.state.inbox, check: { try $0.validateIdentity() }
                    )
                    // Pending uploads may be sent at once, before any later
                    // check, and are usually few.
                    try SyncRecord.validateAll(Array(decoded.state.outbox.values))
                    diskStorage.recordsVerified = false
                } else {
                    try decoded.state.validate(
                        expectedProtocolVersion: protocolVersion, reusing: nil,
                        progress: validationProgress
                    )
                }
                guard decoded.state.accountRecordName == accountRecordName,
                      decoded.state.zoneName == zoneName else {
                    throw SyncError.scopeChanged
                }
                loaded = decoded.state
                // Keep a recovered retry deadline on disk until initialize()
                // records that recovery.
                if !decoded.legacy, !decoded.validatedByThisBuild,
                   diskStorage.recordsVerified,
                   !decoded.state.recoveredInvalidRetryDeadline,
                   recordValidationStamp != nil {
                    // Records were already validated above, so a failed stamp
                    // write only means the next launch validates them again.
                    try? disk.locked { try write(disk.encode(decoded.state), stateURL) }
                }
            } catch {
                if error as? SyncError == .scopeChanged { throw error }
                guard Self.isDamage(error), !diskStorage.refusedState else {
                    throw CloudKitSyncTransportError.corruptState
                }
                // Everything here can be fetched or worked out again: the
                // inbox from iCloud, the outbox and deletions from the
                // notebook. Keep the damaged manifest for diagnosis.
                // A manifest that is still JSON names what was received.
                let manifest = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any]
                let joined = diskStorage.hasPayloads
                    || (manifest?["inbox"] as? [Any])?.isEmpty == false
                    || manifest?["canonicalSnapshotID"] != nil
                    || manifest?["rebuiltAfterJoining"] as? Bool == true
                for name in (try? FileManager.default.contentsOfDirectory(
                    atPath: directory.path)) ?? []
                where name.hasPrefix("cloudkit-sync-state.json.damaged-") {
                    try? FileManager.default.removeItem(
                        at: directory.appendingPathComponent(name))
                }
                try? FileManager.default.copyItem(
                    at: fileURL,
                    to: directory.appendingPathComponent(
                        "cloudkit-sync-state.json.damaged-\(UUID().uuidString)")
                )
                // The damaged manifest is replaced in one step, so a rebuild
                // that stops early runs again with the same evidence.
                try diskStorage.setAsidePayloads()
                var fresh = CloudKitTransportState(
                    accountRecordName: accountRecordName,
                    zoneName: zoneName,
                    protocolVersion: protocolVersion
                )
                fresh.rebuiltAfterJoining = joined
                try disk.locked { try write(disk.encode(fresh), stateURL) }
                loaded = fresh
                rebuilt = true
            }
        }
        diskStorage.removeSetAsidePayloads()
        if let loaded {
            state = loaded
        } else {
            let fresh = CloudKitTransportState(
                accountRecordName: accountRecordName,
                zoneName: zoneName,
                protocolVersion: protocolVersion
            )
            state = fresh
            try disk.locked { try write(disk.encode(fresh), stateURL) }
        }
        rebuiltDamagedState = rebuilt
        if failedEarlier, diskStorage.recordsVerified {
            Self.failedVerification.withLock { _ = $0.remove(statePath) }
        }
    }

    /// A file that is present but could not be read, as on a locked device,
    /// says nothing about its content.
    private static func isDamage(_ error: any Error) -> Bool {
        if error is DecodingError { return true }
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return false }
        if error.domain == NSCocoaErrorDomain {
            return ![
                CocoaError.fileReadNoPermission.rawValue,
                CocoaError.fileReadUnknown.rawValue,
            ].contains(error.code)
        }
        return true
    }

    func snapshot() -> CloudKitTransportState { state }

    /// Saved records that this build has not checked yet, or nil once every
    /// record has passed its validation. Pending uploads were checked when
    /// the state was opened.
    func recordsAwaitingVerification() -> [SyncRecord]? {
        guard !diskStorage.recordsVerified, !isRetired else { return nil }
        return state.inbox
    }

    /// Checks the saved records this build has not checked yet, at the
    /// caller's priority, and returns how many it checked. A failure is
    /// saved, latched in `savedRecordsCheck`, and retires this instance.
    /// Callers that arrive while a check runs wait for that one; cancelling a
    /// caller doesn't stop it, retiring this instance does.
    @discardableResult
    func verifyRecords() async throws -> Int {
        guard let records = recordsAwaitingVerification() else {
            if let failure = savedRecordsCheck.failure { throw failure }
            return 0
        }
        let check: Task<Void, any Error>
        if let running = runningVerification {
            check = running
        } else {
            check = Task { try await Self.validate(records) }
            runningVerification = check
        }
        do {
            try await check.value
        } catch is CancellationError {
            if runningVerification == check { runningVerification = nil }
            throw CancellationError()
        } catch {
            if runningVerification == check { runningVerification = nil }
            savedRecordsCheck.latch(
                CloudKitSavedRecordsFailedVerification(underlyingError: error))
            recordsFailedVerification()
            throw savedRecordsCheck.failure!
        }
        if runningVerification == check { runningVerification = nil }
        recordsPassedVerification()
        return records.count
    }

    /// A failed check, rather than the retirement it caused, explains why
    /// this instance refuses work.
    private var retiredError: any Error {
        savedRecordsCheck.failure ?? CloudKitRetiredTransportError()
    }

    @concurrent nonisolated private static func validate(_ records: [SyncRecord]) async throws {
        let cancelled = Atomic(false)
        try await withTaskCancellationHandler {
            try SyncRecord.validateAll(records, isCancelled: {
                cancelled.load(ordering: .relaxed)
            })
        } onCancel: {
            cancelled.store(true, ordering: .relaxed)
        }
    }

    /// The records from `recordsAwaitingVerification()` passed. Records saved
    /// since then passed the same check before they were saved, so the
    /// manifest may now carry this build's stamp.
    func recordsPassedVerification() {
        guard !diskStorage.recordsVerified, !isRetired,
              writeHealth.failure == nil else { return }
        diskStorage.recordsVerified = true
        // A failed write only means the next launch checks them again.
        try? diskStorage.locked { try writeState(diskStorage.encode(state), fileURL) }
    }

    /// Saves that a record failed, so the next open checks every record
    /// before using the state and sets it aside as damaged. This instance
    /// takes no more writes.
    func recordsFailedVerification() {
        guard !isRetired else { return }
        isRetired = true
        Self.failedVerification.withLock { _ = $0.insert(fileURL.standardizedFileURL.path) }
        diskStorage.recordsFailedVerification = true
        try? diskStorage.locked { try writeState(diskStorage.encode(state), fileURL) }
    }

    /// Revokes writes on this instance before a replacement opens the same
    /// state file. An update already executing in this actor finishes first.
    func retire() {
        isRetired = true
        runningVerification?.cancel()
        markerCache.removeAll()
        historyCache.removeAll()
        lastMarkerInbox = nil
        lastMarkerUnresolved = nil
        lastMarkerPurged = nil
    }

    // These read stored records, some without full validation, and decide
    // what is deleted, so they first need this build's check of them.

    func resolveRemoteNoteDeletions() async throws {
        try await verifyRecords()
        if let failure = writeHealth.failure { throw failure }
        guard !isRetired else { throw retiredError }
        if lastMarkerInbox == state.inboxSlots,
           lastMarkerUnresolved == state.unresolvedRemoteDeletionRecordIDs,
           lastMarkerPurged == state.purgedRecordIDs { return }
        var cache = markerCache
        cache.retain(recordIDs: Set(state.inbox.lazy.filter {
            $0.kind == .catalog
        }.map(\.id)))
        defer { markerCache = cache }
        try update { state in
            try state.resolveRemoteNoteDeletions { record in
                try cache.value(for: record, compute: catalogPermanentMarkers)
            }
        }
        lastMarkerInbox = state.inboxSlots
        lastMarkerUnresolved = state.unresolvedRemoteDeletionRecordIDs
        lastMarkerPurged = state.purgedRecordIDs
    }

    func retirementCandidates() async throws -> [SyncRecord] {
        try await verifyRecords()
        var cache = historyCache
        defer { historyCache = cache }
        return try state.retirementCandidates { record in
            try cache.value(for: record, compute: storedSnapshotHistoryChangeHashes)
        }
    }

    func resolveSnapshotRetirements(confirmedRecords: [SyncRecord]) async throws {
        try await verifyRecords()
        var cache = historyCache
        defer { historyCache = cache }
        try update { state in
            try state.resolveSnapshotRetirements(confirmedRecords: confirmedRecords) {
                try cache.value(for: $0, compute: storedSnapshotHistoryChangeHashes)
            }
        }
    }

    func snapshotMaintenanceStatus(notebookID: UUID) -> SyncSnapshotMaintenanceStatus {
        var counts: [String: Int] = [:]
        var groupBytes: [String: Int] = [:]
        var maximumBytes: [String: Int] = [:]
        for record in state.inbox where record.notebookID == notebookID {
            guard record.protocolVersion == 2,
                  record.id != state.canonicalSnapshotID,
                  !state.remoteDeletedSnapshotIDs.contains(record.id),
                  !state.unresolvedRemoteDeletionRecordIDs.contains(record.id),
                  !state.purgedRecordIDs.contains(record.id),
                  state.outbox[record.id] == nil else { continue }
            let key = record.kind.rawValue + record.snapshot.noteID.uuidString
            counts[key, default: 0] += 1
            groupBytes[key, default: 0] += record.snapshot.data.count
            maximumBytes[key] = max(maximumBytes[key] ?? 0, record.snapshot.data.count)
        }
        return SyncSnapshotMaintenanceStatus(
            lastSuccessfulCleanup: state.lastSuccessfulSnapshotCleanupAt,
            maximumSnapshotsPerDocument: counts.values.max() ?? 0,
            retainedSnapshotBytes: counts.keys.reduce(0) { total, key in
                total + (groupBytes[key]! - maximumBytes[key]!)
            },
            hasPendingCleanup: !state.pendingSnapshotCleanup.isEmpty
                || counts.values.contains { $0 > 1 }
                || state.hasCompactionCandidates,
            hasNewSnapshotsSinceLastCleanup: state.lastSnapshotCleanupInboxCount.map {
                state.inboxPositionCount > $0
            } ?? true,
            skippedRecordCount: state.unreadableRecordIDs.count
        )
    }

    func proposedSnapshotCleanupPlans() async throws -> [CloudKitSnapshotCleanupPlan] {
        try await verifyRecords()
        try Task.checkCancellation()
        return try state.proposedSnapshotCleanupPlans()
    }

    func snapshotCleanupRecords(for plans: [CloudKitSnapshotCleanupPlan]) async throws
        -> [String: (victim: SyncRecord, survivor: SyncRecord)] {
        try await verifyRecords()
        try Task.checkCancellation()
        return try state.snapshotCleanupRecords(for: plans)
    }


    /// Drops local copies that `compactableRecordIDs` selects, then deletes
    /// payload files no saved record uses. Returns the records dropped and
    /// the payload bytes removed.
    func compactInbox() async throws -> (records: Int, bytes: Int?, date: Date?) {
        try await verifyRecords()
        try Task.checkCancellation()
        var cache = historyCache
        defer { historyCache = cache }
        let dropped = try update { state in
            let ids = try state.compactableRecordIDs {
                try cache.value(for: $0, compute: storedSnapshotHistoryChangeHashes)
            }
            state.compactInbox(ids)
            return ids.count
        }
        cache.retain(recordIDs: Set(state.inbox.map(\.id)))
        let bytes = diskStorage.removeUnusedPayloads(of: state, manifestURL: fileURL)
        return (dropped, bytes, state.lastSuccessfulSnapshotCleanupAt)
    }

    // Fence old engine callbacks in the same actor turn as the reset.
    func resetPurgedZone(notebookID: UUID) throws {
        try update { state in
            guard state.hasUnexpectedDeletion, state.remoteDeletionHaltReason == .zonePurged,
                  state.inbox.contains(where: { $0.kind == .catalog && $0.notebookID == notebookID }),
                  state.inbox.allSatisfy({ $0.notebookID == notebookID }),
                  state.outbox.values.allSatisfy({ $0.notebookID == notebookID }) else {
                throw SyncError.identityConflict
            }
            state = CloudKitTransportState(accountRecordName: state.accountRecordName,
                                           zoneName: state.zoneName, protocolVersion: state.protocolVersion)
        }
        retire()
    }

    func update<Result: Sendable>(
        _ body: (inout CloudKitTransportState) throws -> Result
    ) throws -> Result {
        if let writeFailure = writeHealth.failure { throw writeFailure }
        guard !isRetired else { throw retiredError }
        var next = state
        let result = try body(&next)
        // The closure still validates incoming records, and retired/failed
        // writers were rejected above. Identical state is already durable.
        if next == state { return result }
        try next.validate(expectedProtocolVersion: protocolVersion, reusing: state)
        do {
            try diskStorage.locked { try writeState(diskStorage.encode(next), fileURL) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let failure = CloudKitStateWriteFailure(
                underlyingError: error
            )
            writeHealth.latch(failure)
            isRetired = true
            throw failure
        }
        state = next
        diskStorage.didCommit(next)
        return result
    }

}

actor CloudKitEventCommitter {
    private let store: CloudKitTransportStateStore
    private(set) var failure: Error?

    init(store: CloudKitTransportStateStore) { self.store = store }

    @discardableResult
    func commitFetched(
        _ records: [SyncRecord],
        deleting recordNames: Set<String> = [],
        unreadable: Set<String> = [],
        bootstrapRecordName: String = "",
        zoneChangeToken: Data? = nil,
        deletedBeforeRead: Set<String> = []
    ) async throws -> CloudKitFetchedCommit {
        guard failure == nil else { throw failure! }
        guard !records.isEmpty || !recordNames.isEmpty || !unreadable.isEmpty
            || zoneChangeToken != nil else {
            return CloudKitFetchedCommit()
        }
        do {
            return try await store.update { state in
                var result = CloudKitFetchedCommit()
                // The engine and direct reads each deliver a deletion once.
                // Observing it again would reopen a deletion that
                // retirement has already resolved.
                let recordNames = recordNames.subtracting(
                    state.remoteDeletedSnapshotIDs
                )
                var records = records
                if let zoneChangeToken {
                    // The engine may have delivered a deletion while the
                    // direct read was in flight; its copy is older. A
                    // record deleted before the read began and listed by it
                    // was saved again, so it is received.
                    records.removeAll {
                        state.remoteDeletedSnapshotIDs.contains($0.id)
                            && !deletedBeforeRead.contains($0.id)
                    }
                    state.zoneChangeToken = zoneChangeToken
                }
                result.deletionCount = state.observeRemoteDeletions(
                    recordNames,
                    bootstrapRecordName: bootstrapRecordName
                )
                if !unreadable.isEmpty {
                    let known = Set(state.inbox.map(\.id)).union(state.purgedRecordIDs)
                    let skipped = unreadable.subtracting(known)
                    result.unreadableCount = skipped
                        .subtracting(state.unreadableRecordIDs).count
                    state.unreadableRecordIDs.formUnion(skipped)
                }
                for record in records {
                    if try state.appendToInboxIfChanged(record) {
                        result.recordCount += 1
                    }
                }
                return result
            }
        } catch {
            failure = error
            throw error
        }
    }

    func finishFetch(allowUnresolvedSnapshots: Bool = false) async throws {
        guard failure == nil else { throw failure! }
        do {
            let current = await store.snapshot()
            if current.unresolvedRemoteDeletionRecordIDs.isEmpty {
                try current.validateRemoteDeletions()
                return
            }
            try await store.resolveRemoteNoteDeletions()
            try await store.update { state in
                if !allowUnresolvedSnapshots || state.hasUnexpectedDeletion {
                    try state.validateRemoteDeletions()
                }
            }
        } catch let error as CloudKitSyncTransportError
            where error == .unexpectedDeletion
        {
            // A note deletion can arrive before its permanent catalog marker.
            // Keep accepting later fetch events so that marker can resolve it.
            throw error
        } catch {
            failure = error
            throw error
        }
    }

    func commitEngineState(_ data: Data) async throws {
        guard failure == nil else { throw failure! }
        do {
            try await store.update { $0.engineState = data }
        } catch {
            failure = error
            throw error
        }
    }

    @discardableResult
    func commitSent(
        _ records: [CloudKitAcknowledgedRecord]
    ) async throws -> Int {
        guard failure == nil else { throw failure! }
        do {
            return try await store.update { state in
                var committedCount = 0
                for record in records {
                    if let value = state.outbox.removeValue(
                        forKey: record.id
                    ) {
                        committedCount += 1
                        try state.appendToInbox(value)
                    } else if try state.appendToInboxIfChanged(record.record) {
                        committedCount += 1
                    }
                }
                return committedCount
            }
        } catch {
            failure = error
            throw error
        }
    }
}

/// One batched read: the records that arrived, the names iCloud no longer
/// has, and the names whose read failed and needs another try.
struct CloudKitRecordRead {
    var records: [CKRecord] = []
    var missing = Set<String>()
    var failed = Set<String>()
}

struct CloudKitAcknowledgedRecord: Sendable {
    let id: String
    let record: SyncRecord
}

enum CloudKitRemoteRecordValidator {
    static let maximumAssetSize = CloudKitSnapshotSizeLimit.maximumBytes

    static func validateSnapshotID(_ id: String) throws {
        guard id.count == 64,
              id.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
              }) else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
    }
}

enum CloudKitSnapshotSizeLimit {
    static let maximumBytes = 64 * 1024 * 1024

    static func validate(
        _ record: SyncRecord, limit: Int? = nil
    ) throws {
        guard let maximum = maximumBytes(
            for: record.protocolVersion
        ) else {
            throw SyncError.invalidRecord
        }
        guard record.snapshot.data.count <= min(limit ?? maximum, maximum) else {
            throw CloudKitSyncTransportError.snapshotTooLarge(
                documentID: record.snapshot.noteID, kind: record.kind
            )
        }
    }

    static func validateAssetSize(
        _ bytes: UInt64, protocolVersion: Int
    ) throws {
        guard let maximum = maximumBytes(for: protocolVersion),
              bytes <= UInt64(maximum) else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
    }

    static func partition(
        _ records: [SyncRecord], limit: Int? = nil
    ) throws -> (admitted: [SyncRecord], rejected: [SyncRecord]) {
        var admitted: [SyncRecord] = []
        var rejected: [SyncRecord] = []
        for record in records {
            do {
                try validate(record, limit: limit)
                admitted.append(record)
            } catch let error as CloudKitSyncTransportError {
                guard case .snapshotTooLarge = error else { throw error }
                rejected.append(record)
            }
        }
        return (admitted, rejected)
    }

    static func partitionPendingSaves(
        _ pending: [CKSyncEngine.PendingRecordZoneChange],
        outbox: [String: SyncRecord], zoneID: CKRecordZone.ID,
        limit: Int? = nil
    ) throws -> (
        admitted: [CKSyncEngine.PendingRecordZoneChange],
        rejected: [CKSyncEngine.PendingRecordZoneChange]
    ) {
        var admitted: [CKSyncEngine.PendingRecordZoneChange] = []
        var rejected: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in pending {
            if case let .saveRecord(id) = change,
               id.zoneID == zoneID,
               let record = outbox[id.recordName] {
                do {
                    try validate(record, limit: limit)
                } catch let error as CloudKitSyncTransportError {
                    guard case .snapshotTooLarge = error else { throw error }
                    rejected.append(change)
                    continue
                }
            }
            admitted.append(change)
        }
        return (admitted, rejected)
    }

    private static func maximumBytes(for protocolVersion: Int) -> Int? {
        switch protocolVersion {
        case 1, 2: maximumBytes
        default: nil
        }
    }
}

enum CloudKitTransportMode: Equatable, Sendable {
    case legacy
    case notebook

    var protocolVersion: Int { self == .legacy ? 1 : 2 }
    var zoneName: String {
        self == .legacy ? "meh-md-sync-v1" : "meh-md-notebook-v2"
    }
    var recordType: String {
        self == .legacy
            ? "AutomergeSnapshotV1"
            : "AutomergeNotebookSnapshotV2"
    }
    var bootstrapName: String {
        self == .legacy ? "canonical-seed-v1" : "canonical-notebook-v2"
    }

    func validate(zoneName: String) throws {
        switch self {
        case .legacy:
            guard zoneName != CloudKitTransportMode.notebook.zoneName else {
                throw SyncError.scopeChanged
            }
        case .notebook:
            guard zoneName == self.zoneName else {
                throw SyncError.scopeChanged
            }
        }
    }

    func validate(_ record: SyncRecord, bootstrap: Bool = false) throws {
        try CloudKitSnapshotSizeLimit.validate(record)
        try record.validate()
        guard record.protocolVersion == protocolVersion else {
            throw SyncError.invalidRecord
        }
        if self == .notebook, bootstrap, record.kind != .catalog {
            throw SyncError.invalidRecord
        }
    }
}

/// A token can only be created by the bootstrap validation cache after a full
/// validation or an exact match with a retained, previously validated value.
struct CloudKitValidatedBootstrapRecord: Sendable {
    let record: SyncRecord
    let mode: CloudKitTransportMode

    fileprivate init(
        validating record: SyncRecord,
        mode: CloudKitTransportMode
    ) throws {
        try mode.validate(record, bootstrap: true)
        self.record = record
        self.mode = mode
    }
}

/// Retains at most the proposal and canonical bootstrap values. Equality is
/// full SyncRecord equality, including snapshot bytes, heads, and identity.
struct CloudKitBootstrapValidationCache {
    private struct Entry {
        let validated: CloudKitValidatedBootstrapRecord
        let retainedBytes: Int
    }

    private static let maximumEntries = 2
    private static let defaultMaximumRetainedBytes = 16 * 1024 * 1024
    private let maximumRetainedBytes: Int
    private var entries: [Entry] = []
    private var retainedBytes = 0

    init(
        maximumRetainedBytes: Int = Self.defaultMaximumRetainedBytes
    ) {
        self.maximumRetainedBytes = max(0, maximumRetainedBytes)
    }

    var cachedRecordCount: Int { entries.count }
    var retainedPayloadByteCount: Int { retainedBytes }

    mutating func validate(
        _ record: SyncRecord,
        mode: CloudKitTransportMode
    ) throws -> CloudKitValidatedBootstrapRecord {
        if let index = entries.firstIndex(where: {
            $0.validated.mode == mode && $0.validated.record == record
        }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.validated
        }

        let token = try CloudKitValidatedBootstrapRecord(
            validating: record, mode: mode
        )
        let payloadBytes = Self.payloadBytes(for: record)
        guard payloadBytes <= maximumRetainedBytes else { return token }
        while entries.count >= Self.maximumEntries
            || retainedBytes > maximumRetainedBytes - payloadBytes
        {
            let removed = entries.removeFirst()
            retainedBytes -= removed.retainedBytes
        }
        entries.append(Entry(
            validated: token, retainedBytes: payloadBytes
        ))
        retainedBytes += payloadBytes
        return token
    }

    private static func payloadBytes(for record: SyncRecord) -> Int {
        let headBytes = record.snapshot.heads.reduce(into: 0) { total, head in
            total += head.utf8.count + 128
        }
        let metadataBytes = record.id.utf8.count + 256
        let (withHeads, firstOverflow) = record.snapshot.data.count
            .addingReportingOverflow(headBytes)
        let (total, secondOverflow) = withHeads
            .addingReportingOverflow(metadataBytes)
        guard !firstOverflow, !secondOverflow else {
            return Int.max
        }
        return total
    }
}

/// A separate CloudKit zone and local state for one fictional sync lab run.
/// The caller supplies an identity, never an arbitrary CloudKit zone name.
enum CloudKitNotebookLabScope {
    private static let zonePrefix = "meh-md-notebook-lab-v2-"
    private static let directoryPrefix = "notebook-lab-"

    static func zoneName(runID: UUID) -> String {
        zonePrefix + runID.uuidString.lowercased()
    }

    static func stateDirectory(base: URL, runID: UUID) -> URL {
        base.appendingPathComponent(
            directoryPrefix + runID.uuidString.lowercased(),
            isDirectory: true
        )
    }

    static func validate(zoneName: String, runID: UUID) throws {
        guard zoneName == self.zoneName(runID: runID),
            zoneName != CloudKitTransportMode.notebook.zoneName
        else { throw SyncError.scopeChanged }
    }
}

private extension CKError {
    var missingZone: Bool { code == .zoneNotFound || code == .userDeletedZone }
}

/// An existing zone needs only its canonical record read. Resolve a zone
/// exactly when CloudKit says it is missing, then retry that operation once.
enum CloudKitBootstrapZoneRetry {
    static func perform<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T,
        ensureZone: (CKError.Code) async throws -> Void
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as CKError where error.missingZone {
            try await ensureZone(error.code)
            return try await operation()
        }
    }
}

struct CloudKitRecordCodec: @unchecked Sendable {
    let mode: CloudKitTransportMode
    let zoneID: CKRecordZone.ID

    func encode(
        _ value: SyncRecord,
        id: CKRecord.ID,
        assetURL: URL
    ) throws -> CKRecord {
        try mode.validate(
            value,
            bootstrap: id.recordName == mode.bootstrapName
        )
        guard id.zoneID == zoneID,
              id.recordName == value.id
                || id.recordName == mode.bootstrapName else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        let record = CKRecord(recordType: mode.recordType, recordID: id)
        record["snapshotID"] = value.id
        if mode == .legacy {
            record["noteID"] = value.snapshot.noteID.uuidString
        } else {
            record["protocolVersion"] = NSNumber(value: value.protocolVersion)
            record["kind"] = value.kind.rawValue
            record["notebookID"] = value.notebookID?.uuidString
            record["documentID"] = value.snapshot.noteID.uuidString
        }
        record["heads"] = try JSONEncoder().encode(value.snapshot.heads)
        if let base = value.base {
            guard mode == .notebook else { throw CloudKitSyncTransportError.invalidRemoteRecord }
            record["base"] = try JSONEncoder().encode(base)
        }
        record["document"] = CKAsset(fileURL: assetURL)
        return record
    }

    func decode(_ record: CKRecord) throws -> SyncRecord {
        do {
            return try decodeRemoteRecord(record)
        } catch CloudKitSyncTransportError.assetUnavailable {
            throw CloudKitSyncTransportError.assetUnavailable
        } catch let error as SyncError {
            if case .updateRequired = error { throw error }
            throw CloudKitSyncTransportError.invalidRemoteRecord
        } catch {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
    }

    func decodeBootstrap(
        _ record: CKRecord,
        using cache: inout CloudKitBootstrapValidationCache
    ) throws -> CloudKitValidatedBootstrapRecord {
        do {
            guard record.recordID.recordName == mode.bootstrapName else {
                throw CloudKitSyncTransportError.invalidRemoteRecord
            }
            let value = try decodeRemoteRecord(
                record, validateSnapshot: false
            )
            return try cache.validate(value, mode: mode)
        } catch CloudKitSyncTransportError.assetUnavailable {
            throw CloudKitSyncTransportError.assetUnavailable
        } catch let error as SyncError {
            if case .updateRequired = error { throw error }
            throw CloudKitSyncTransportError.invalidRemoteRecord
        } catch {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
    }

    private func decodeRemoteRecord(
        _ record: CKRecord,
        validateSnapshot: Bool = true
    ) throws -> SyncRecord {
        guard record.recordType == mode.recordType,
              record.recordID.zoneID == zoneID,
              let id: String = record["snapshotID"],
              let headsData: Data = record["heads"],
              let asset: CKAsset = record["document"] else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        // The record is complete, but its file did not reach this device.
        guard let source = asset.fileURL else {
            throw CloudKitSyncTransportError.assetUnavailable
        }
        try CloudKitRemoteRecordValidator.validateSnapshotID(id)
        guard record.recordID.recordName == id
                || record.recordID.recordName == mode.bootstrapName else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        let documentID: UUID
        let version: Int
        let kind: SyncDocumentKind
        let notebookID: UUID?
        switch mode {
        case .legacy:
            guard record["protocolVersion"] == nil,
                  record["kind"] == nil,
                  record["notebookID"] == nil,
                  record["documentID"] == nil,
                  let noteIDString: String = record["noteID"],
                  let noteID = UUID(uuidString: noteIDString) else {
                throw CloudKitSyncTransportError.invalidRemoteRecord
            }
            documentID = noteID
            version = 1
            kind = .note
            notebookID = nil
        case .notebook:
            guard record["noteID"] == nil,
                  let number: NSNumber = record["protocolVersion"],
                  number.intValue == 2,
                  number.doubleValue == 2,
                  let kindValue: String = record["kind"],
                  let decodedKind = SyncDocumentKind(rawValue: kindValue),
                  let notebookIDString: String = record["notebookID"],
                  let decodedNotebookID = UUID(uuidString: notebookIDString),
                  let documentIDString: String = record["documentID"],
                  let decodedDocumentID = UUID(uuidString: documentIDString)
            else { throw CloudKitSyncTransportError.invalidRemoteRecord }
            documentID = decodedDocumentID
            version = number.intValue
            kind = decodedKind
            notebookID = decodedNotebookID
        }
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: source.path
            )
            guard let size = attributes[.size] as? NSNumber
            else { throw CloudKitSyncTransportError.assetUnavailable }
            try CloudKitSnapshotSizeLimit.validateAssetSize(
                size.uint64Value, protocolVersion: version
            )
            data = try Data(contentsOf: source)
        } catch let error as CloudKitSyncTransportError {
            throw error
        } catch {
            throw CloudKitSyncTransportError.assetUnavailable
        }
        try CloudKitSnapshotSizeLimit.validateAssetSize(
            UInt64(data.count), protocolVersion: version
        )
        let snapshot = NoteSnapshot(
            data: data,
            heads: try JSONDecoder().decode(Set<String>.self, from: headsData),
            noteID: documentID
        )
        let base: Set<String>?
        if let baseData = record["base"] {
            guard version == 2, kind == .note, let baseData = baseData as? Data,
                  let decoded = try? JSONDecoder().decode(Set<String>.self, from: baseData)
            else { throw CloudKitSyncTransportError.invalidRemoteRecord }
            base = decoded
        } else {
            base = nil
        }
        let value: SyncRecord
        if version == 1 {
            value = SyncRecord(snapshot: snapshot)
        } else if kind == .note, let notebookID, let base {
            value = SyncRecord(changes: snapshot, since: base, notebookID: notebookID)
        } else if kind == .note, let notebookID {
            value = SyncRecord(snapshot: snapshot, notebookID: notebookID)
        } else if kind == .catalog, let notebookID,
                  snapshot.noteID == notebookID {
            value = SyncRecord(catalog: NotebookCatalogSnapshot(
                data: snapshot.data,
                heads: snapshot.heads,
                notebookID: notebookID
            ))
        } else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        guard value.id == id else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        if validateSnapshot {
            do {
                try mode.validate(
                    value,
                    bootstrap: record.recordID.recordName == mode.bootstrapName
                )
            } catch let error as SyncError {
                if case .updateRequired = error { throw error }
                throw CloudKitSyncTransportError.invalidRemoteRecord
            } catch {
                throw CloudKitSyncTransportError.invalidRemoteRecord
            }
        }
        return value
    }
}

struct CloudKitAssetStaging {
    let directory: URL
    private var users: [URL: Int] = [:]
    private var completedUploads = Set<URL>()

    mutating func retain(_ record: SyncRecord) throws -> URL {
        try CloudKitSnapshotSizeLimit.validate(record)
        let url = directory.appendingPathComponent(record.id)
        do {
            try record.snapshot.data.write(to: url, options: .atomic)
        } catch {
            throw CloudKitStateWriteFailure(underlyingError: error)
        }
        users[url, default: 0] += 1
        return url
    }

    mutating func release(_ url: URL, uploadCompleted: Bool) {
        guard let count = users[url] else { return }
        if uploadCompleted { completedUploads.insert(url) }
        if count > 1 {
            users[url] = count - 1
            return
        }
        users[url] = nil
        guard completedUploads.remove(url) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }

    mutating func purge(recordIDs: Set<String>) throws {
        for id in recordIDs {
            let url = directory.appendingPathComponent(id)
            guard users[url] == nil else {
                throw SyncError.unavailable(
                    String(localized: "A snapshot is still being staged for upload.")
                )
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                continue
            }
            try FileManager.default.removeItem(at: url)
            completedUploads.remove(url)
        }
    }

    mutating func discardAcknowledgedAssets(recordIDs: Set<String>) {
        for id in recordIDs {
            let url = directory.appendingPathComponent(id)
            guard users[url] == nil else { continue }
            try? FileManager.default.removeItem(at: url)
            completedUploads.remove(url)
        }
    }
}

enum CloudKitBootIdentity {
    static func current() -> String? {
        // KERN_BOOTTIME is a public boot marker on both iOS and macOS.
        // Calendar steps can change it, which conservatively restarts the
        // delay once. Do not infer boot identity from Date minus uptime.
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        let result = sysctlbyname(
            "kern.boottime", &bootTime, &size, nil, 0
        )
        guard result == 0, size == MemoryLayout<timeval>.size,
              bootTime.tv_sec > 0, bootTime.tv_usec >= 0,
              bootTime.tv_usec < 1_000_000 else { return nil }
        return "boottime:\(bootTime.tv_sec):\(bootTime.tv_usec)"
    }
}

struct CloudKitRetryThrottle {
    struct Anchor: Codable {
        var duration: TimeInterval
        var uptime: TimeInterval
        var bootID: String? = nil
    }

    private let bootID: String?
    private(set) var anchor: Anchor?

    init(
        anchor: Anchor? = nil,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        bootID: String? = CloudKitBootIdentity.current()
    ) {
        self.bootID = bootID?.isEmpty == false ? bootID : nil
        if let anchor, anchor.duration.isFinite, anchor.duration > 0,
           anchor.uptime.isFinite, anchor.uptime >= 0 {
            if let currentBootID = self.bootID,
               anchor.bootID == currentBootID, anchor.uptime <= uptime {
                // Relaunches during this boot share the same monotonic clock.
                self.anchor = anchor
            } else {
                // Unknown or changed boot identity cannot establish elapsed
                // time, even when the new uptime exceeds the saved value.
                self.anchor = Anchor(
                    duration: anchor.duration, uptime: uptime,
                    bootID: self.bootID
                )
            }
        }
    }

    var notBefore: Date? { deadline(at: Date()) }

    func deadline(
        at now: Date,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Date? {
        remaining(at: now, uptime: uptime).map { now.addingTimeInterval($0) }
    }

    mutating func observe(
        retryAfter seconds: Double?, now: Date,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard let seconds, seconds.isFinite, seconds > 0,
              seconds > (remaining(at: now, uptime: uptime) ?? 0) else {
            return false
        }
        anchor = Anchor(duration: seconds, uptime: uptime, bootID: bootID)
        return true
    }

    func remaining(
        at now: Date,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval? {
        guard let anchor else { return nil }
        let elapsed = max(0, uptime - anchor.uptime)
        let interval = anchor.duration - elapsed
        return interval > 0 ? interval : nil
    }
}

struct CloudKitUploadBatch {
    let ids: Set<String>
    let recordIDs: [CKRecord.ID]

    init(records: [SyncRecord], zoneID: CKRecordZone.ID) {
        ids = Set(records.map(\.id))
        recordIDs = ids.map {
            CKRecord.ID(recordName: $0, zoneID: zoneID)
        }
    }
}

enum CloudKitBatchResultResolver {
    static func resolve(
        records: [SyncRecord],
        acknowledgedIDs: Set<String>,
        failures: [String: Error],
        delegateFailure: Error?,
        sendError: Error?
    ) -> SyncBatchResult {
        let requestedIDs = Set(records.map(\.id))
        let durableAcknowledgements = acknowledgedIDs.intersection(requestedIDs)
        let unacknowledgedIDs = requestedIDs.subtracting(
            durableAcknowledgements
        )
        var failureCandidates = records.flatMap { record -> [Error] in
            guard unacknowledgedIDs.contains(record.id),
                  let failure = failures[record.id]
            else { return [] }
            return resolvedErrors(
                failure,
                unacknowledgedIDs: unacknowledgedIDs,
                appliesToRecord: true
            )
        }
        if let delegateFailure {
            failureCandidates += resolvedErrors(
                delegateFailure,
                unacknowledgedIDs: unacknowledgedIDs
            )
        }
        if !unacknowledgedIDs.isEmpty, let sendError {
            failureCandidates += resolvedErrors(
                sendError, unacknowledgedIDs: unacknowledgedIDs
            )
        }
        var error = preferred(failureCandidates)
        if error == nil, durableAcknowledgements != requestedIDs {
            error = CloudKitSyncTransportError.uploadNotAcknowledged
        }
        return SyncBatchResult(
            acknowledgedIDs: durableAcknowledgements,
            error: error
        )
    }

    private static func resolvedErrors(
        _ error: Error,
        unacknowledgedIDs: Set<String>,
        appliesToRecord: Bool = false
    ) -> [Error] {
        guard let cloudError = error as? CKError,
              cloudError.code == .partialFailure
        else { return [error] }
        let matchingErrors = leafFailures(
            in: cloudError,
            unacknowledgedIDs: unacknowledgedIDs,
            appliesToRecord: appliesToRecord,
            remainingDepth: 8
        )
        if !matchingErrors.isEmpty { return matchingErrors }
        return [partialFailureFallback]
    }

    private static func leafFailures(
        in error: Error,
        unacknowledgedIDs: Set<String>,
        appliesToRecord: Bool,
        remainingDepth: Int
    ) -> [Error] {
        guard remainingDepth > 0 else {
            return appliesToRecord ? [partialFailureFallback] : []
        }
        guard let cloudError = error as? CKError else {
            return appliesToRecord ? [error] : []
        }
        guard cloudError.code == .partialFailure else {
            return appliesToRecord
                ? [CloudKitSyncTransportError.uploadFailed(
                    code: cloudError.code.rawValue
                )]
                : []
        }
        guard let partialErrors = cloudError.partialErrorsByItemID,
              !partialErrors.isEmpty
        else {
            return appliesToRecord ? [partialFailureFallback] : []
        }
        return partialErrors.flatMap { key, child in
            let childApplies = appliesToRecord
                || recordName(for: key).map(unacknowledgedIDs.contains)
                == true
            return leafFailures(
                in: child,
                unacknowledgedIDs: unacknowledgedIDs,
                appliesToRecord: childApplies,
                remainingDepth: remainingDepth - 1
            )
        }
    }

    private static var partialFailureFallback: Error {
        CloudKitSyncTransportError.uploadFailed(
            code: CKError.partialFailure.rawValue
        )
    }

    private static func preferred(_ errors: [Error]) -> Error? {
        if let scope = errors.first(where: {
            $0 as? SyncError == .scopeChanged
        }) { return scope }
        if let update = errors.first(where: {
            guard let sync = $0 as? SyncError else { return false }
            if case .updateRequired = sync { return true }
            return false
        }) { return update }
        return errors.first(where: {
            !NotebookSyncRetryPolicy.isTransient($0)
        })
            ?? errors.first
    }

    private static func recordName(for key: AnyHashable) -> String? {
        if let recordID = key.base as? CKRecord.ID {
            return recordID.recordName
        }
        return key.base as? String
    }
}

enum CloudKitRetryMetadata {
    static let fallbackSeconds = 30.0

    static func seconds(in error: Error) -> Double? {
        guard let cloudError = error as? CKError else { return nil }
        var delays: [Double] = []
        if let value = cloudError.retryAfterSeconds,
           value.isFinite, value > 0 {
            delays.append(value)
        }
        if let partialErrors = cloudError.partialErrorsByItemID {
            delays += partialErrors.values.compactMap(seconds)
        }
        if delays.isEmpty,
           cloudError.code == .requestRateLimited
            || cloudError.code == .serviceUnavailable {
            return fallbackSeconds
        }
        return delays.max()
    }
}

struct CloudKitAvailabilityCooldownStore {
    private struct State: Codable {
        var retryNotBefore: Date?
        var anchor: CloudKitRetryThrottle.Anchor?
        var completed: Bool?
        var recoveredInvalidRetryDeadline = false

        private enum CodingKeys: String, CodingKey {
            case retryNotBefore, anchor, completed
        }

        init(
            retryNotBefore: Date?, anchor: CloudKitRetryThrottle.Anchor?,
            completed: Bool?
        ) {
            self.retryNotBefore = retryNotBefore
            self.anchor = anchor
            self.completed = completed
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            anchor = try values.decodeIfPresent(
                CloudKitRetryThrottle.Anchor.self, forKey: .anchor
            )
            completed = try values.decodeIfPresent(Bool.self, forKey: .completed)
            do {
                retryNotBefore = try values.decodeIfPresent(
                    Date.self, forKey: .retryNotBefore
                )
            } catch let error as DecodingError {
                // The anchor independently preserves the server's wait.
                // Its validity is checked before using or persisting it.
                guard anchor != nil else { throw error }
                retryNotBefore = nil
                recoveredInvalidRetryDeadline = true
            }
        }
    }

    private let fileURL: URL
    private let bootID: String?
    private(set) var throttle: CloudKitRetryThrottle
    private(set) var completed = false
    private(set) var recoveredRetryMetadata = false

    // The old file was atomically renamed shortly after the retry was
    // observed. Its modification time therefore preserves the old clock's
    // era, even if the device calendar has since been corrected.
    private static let legacyWriteMargin: TimeInterval = 60
    private static let maximumLegacyDelay: TimeInterval = 7 * 24 * 60 * 60

    init(
        directory: URL, now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        persistOnLoad: Bool = true,
        bootIDProvider: () -> String? = CloudKitBootIdentity.current
    ) throws {
        bootID = bootIDProvider()
        fileURL = directory.appendingPathComponent(
            "cloudkit-availability-retry.json"
        )
        var needsPersistence = false
        do {
            let state = try JSONDecoder().decode(
                State.self, from: Data(contentsOf: fileURL)
            )
            if let anchor = state.anchor,
               !anchor.duration.isFinite || anchor.duration <= 0
                || !anchor.uptime.isFinite || anchor.uptime < 0 {
                throw CloudKitSyncTransportError.unrecoverableRetryDelay
            }
            if state.completed == true,
               state.anchor != nil || state.retryNotBefore != nil {
                throw CloudKitSyncTransportError.corruptState
            }
            let recoveredAnchor: CloudKitRetryThrottle.Anchor?
            if state.anchor == nil, let deadline = state.retryNotBefore {
                let attributes = try? FileManager.default.attributesOfItem(
                    atPath: fileURL.path
                )
                recoveredAnchor = try Self.recoverLegacyAnchor(
                    deadline: deadline,
                    writeDate: attributes?[.modificationDate] as? Date,
                    uptime: uptime
                )
            } else {
                recoveredAnchor = state.anchor
            }
            throttle = CloudKitRetryThrottle(
                anchor: recoveredAnchor, uptime: uptime, bootID: bootID
            )
            completed = state.completed == true
            recoveredRetryMetadata = state.recoveredInvalidRetryDeadline
            needsPersistence = !completed && persistOnLoad
        } catch CocoaError.fileReadNoSuchFile {
            throttle = CloudKitRetryThrottle(bootID: bootID)
        } catch is DecodingError {
            throttle = CloudKitRetryThrottle(bootID: bootID)
            completed = true
            recoveredRetryMetadata = true
            needsPersistence = persistOnLoad
        } catch is CloudKitSyncTransportError {
            // This file contains only retry metadata. Recover it without
            // discarding any of the account-bound transport state.
            throttle = CloudKitRetryThrottle(bootID: bootID)
            completed = true
            recoveredRetryMetadata = true
            needsPersistence = persistOnLoad
        } catch {
            throw CloudKitSyncTransportError.corruptState
        }
        if needsPersistence { try persist(now: now, uptime: uptime) }
    }

    static func recoverLegacyAnchor(
        deadline: Date, writeDate: Date?, uptime: TimeInterval
    ) throws -> CloudKitRetryThrottle.Anchor {
        guard let writeDate else {
            throw CloudKitSyncTransportError.unrecoverableRetryDelay
        }
        let elapsed = deadline.timeIntervalSince(writeDate)
        guard elapsed.isFinite, elapsed > 0,
              uptime.isFinite, uptime >= 0,
              elapsed <= maximumLegacyDelay else {
            throw CloudKitSyncTransportError.unrecoverableRetryDelay
        }
        return .init(duration: elapsed + legacyWriteMargin, uptime: uptime)
    }

    var notBefore: Date? { throttle.notBefore }

    mutating func reconciledDeadline(
        saved: Date?, now: Date,
        uptime: TimeInterval
    ) throws -> Date? {
        if throttle.anchor == nil, saved != nil, !completed {
            // Mark recovery durably before clearing the duplicate deadline.
            // If that second write fails, a relaunch can finish the repair.
            try SyncFileIO.replace(
                JSONEncoder().encode(State(
                    retryNotBefore: nil, anchor: nil, completed: true
                )),
                at: fileURL
            )
            completed = true
            recoveredRetryMetadata = true
        }
        return throttle.deadline(at: now, uptime: uptime)
    }

    mutating func wait() async throws {
        try await wait(
            now: { Date() },
            uptime: { ProcessInfo.processInfo.systemUptime },
            sleep: { try await Task.sleep(for: .seconds($0)) }
        )
    }

    mutating func wait(
        now: () -> Date,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) async throws -> Void
    ) async throws {
        while let remaining = throttle.remaining(
            at: now(), uptime: uptime()
        ) {
            try await sleep(remaining)
        }
        try completeIfElapsed(now: now(), uptime: uptime())
    }

    mutating func completeIfElapsed(
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws {
        guard throttle.anchor != nil,
              throttle.remaining(at: now, uptime: uptime) == nil else {
            return
        }
        try SyncFileIO.replace(
            JSONEncoder().encode(State(
                retryNotBefore: nil, anchor: nil, completed: true
            )),
            at: fileURL
        )
        throttle = CloudKitRetryThrottle(bootID: bootID)
        completed = true
    }

    mutating func observe(_ error: Error, now: Date = Date()) throws {
        try merge(
            retryAfter: CloudKitRetryMetadata.seconds(in: error), now: now
        )
    }

    mutating func merge(
        retryAfter: Double?, now: Date,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws {
        guard throttle.observe(
            retryAfter: retryAfter, now: now, uptime: uptime
        ) else { return }
        completed = false
        try persist(now: now, uptime: uptime)
    }

    private func persist(
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws {
        try SyncFileIO.replace(
            JSONEncoder().encode(State(
                retryNotBefore: throttle.deadline(at: now, uptime: uptime),
                anchor: throttle.anchor, completed: completed
            )),
            at: fileURL
        )
    }
}

@available(macOS 14.0, iOS 17.0, *)
public final actor CloudKitSyncTransport: HaltableSyncTransport, ActiveSyncTransport {
    public nonisolated let scope: String
    public nonisolated let activity: AsyncStream<SyncActivity>
    public private(set) var recoveredRetryMetadata = false
    public private(set) var recoveredLegacySnapshotDeletionHalt = false

    /// Posted when the device's iCloud account changes.
    public static let accountChangedNotification = Notification.Name.CKAccountChanged

    public func recoveryEvents() -> [String] {
        (recoveredRetryMetadata ? ["cloud retry metadata recovered"] : [])
            + (recoveredLegacySnapshotDeletionHalt
                ? ["legacy snapshot deletion halt recovered"] : [])
            + (rebuiltDamagedState ? ["damaged cloud sync state rebuilt"] : [])
            + (rebuiltEngineState ? ["damaged cloud engine state rebuilt"] : [])
    }

    private static let pageSize = 100

    private let account: any CloudKitAccountClient
    private let database: any CloudKitDatabaseClient
    var databaseClient: any CloudKitDatabaseClient { database }
    var isNotebookMode: Bool { mode == .notebook }
    private let engineFactory: CloudKitSyncEngineFactory
    private let expectedUserRecordID: CKRecord.ID
    private let zoneID: CKRecordZone.ID
    private let mode: CloudKitTransportMode
    private let codec: CloudKitRecordCodec
    private let store: CloudKitTransportStateStore
    private let eventCommitter: CloudKitEventCommitter
    private let assetDirectory: URL
    private let automaticallySync: Bool
    private let readOnlyRecovery: Bool
    #if DEBUG
    let labRunID: UUID?
    #endif
    private var assetStaging: CloudKitAssetStaging
    private var engineAssetLeases: [String: [URL]] = [:]
    private var batchStagingFailure: Error?
    private var availabilityCooldown: CloudKitAvailabilityCooldownStore
    private var engine: (any CloudKitSyncEngineClient)!
    private var retiredEngineID: ObjectIdentifier?
    private var awaitedUploadIDs = Set<String>()
    private var acknowledgedIDs = Set<String>()
    private var failedUploads: [String: Error] = [:]
    private var compatiblePublicationRolledBack = false
    private var publicationNeedsAnotherExchange = false
    static let maximumCanonicalPublicationAttempts = 5
    private var delegateFailure: Error?
    private var lastReportedFailure: Error?
    private var isRetired = false
    private var joiningOnFirstFetch = false
    private var unexpectedDeletionObserved = false
    /// CKSyncEngine only fetches after a push told it about changes, and
    /// pushes can be lost. A new transport, as at app launch, checks too.
    private var serverCheckRequested = true
    private var retriedUnreadableRecords = false
    /// Skipped records already read again at this launch, so a retry that
    /// stopped part-way continues where it stopped.
    private var retriedUnreadableIDs = Set<String>()
    public private(set) var rebuiltDamagedState = false
    public private(set) var rebuiltEngineState = false
    private var retryThrottle = CloudKitRetryThrottle()
    private var cleanupProgressHandler:
        (@Sendable (SyncCleanupProgress) async -> Void)?
    private var receiveActivityHandler: SyncReceiveActivityHandler?
    private var diagnosticsHandler:
        (@Sendable (String, [String: Int]) async -> Void)?
    private var publishInProgress = false
    private var publishWaiters: [CheckedContinuation<Void, Never>] = []
    private let activityChannel: CloudKitSyncActivityChannel
    private var activityTracker = CloudKitSyncActivityTracker()
    private var bootstrapValidationCache = CloudKitBootstrapValidationCache()
    private var exchangeActive = false
    private var exchangeAccountVerified = false
    private var exchangeNotebookGate: CloudKitNotebookFormatGate?
    #if DEBUG
    private var labRequestTimingSamples: [String: [Double]]?
    #endif

    public static func persistedRetryNotBefore(
        stateDirectory: URL
    ) throws -> Date? {
        try CloudKitAvailabilityCooldownStore(
            directory: stateDirectory, persistOnLoad: false
        ).notBefore
    }

    public static func make(
        containerIdentifier: String,
        stateDirectory: URL,
        zoneName: String = "meh-md-sync-v1"
    ) async throws -> CloudKitSyncTransport {
        try await make(
            containerIdentifier: containerIdentifier,
            stateDirectory: stateDirectory,
            zoneName: zoneName,
            mode: .legacy,
            automaticallySync: false
        )
    }

    public static func makeNotebook(
        containerIdentifier: String,
        stateDirectory: URL,
        automaticallySync: Bool = false,
        expectedScope: String? = nil,
        expectedNotebookID: UUID? = nil,
        validationProgress: CloudKitStateValidationProgress? = nil
    ) async throws -> CloudKitSyncTransport {
        try await make(
            containerIdentifier: containerIdentifier,
            stateDirectory: stateDirectory,
            zoneName: CloudKitTransportMode.notebook.zoneName,
            mode: .notebook,
            automaticallySync: automaticallySync,
            expectedScope: expectedScope,
            expectedNotebookID: expectedNotebookID,
            validationProgress: validationProgress
        )
    }

    #if DEBUG
    /// Opt-in, fictional-data CloudKit lab. The signed caller must be verified
    /// as using the Development environment before invoking this factory.
    /// Lab state is nested below the supplied base directory and never shares
    /// the canonical notebook's CloudKit state file.
    @_spi(SyncLab)
    public static func makeIsolatedNotebookLab(
        containerIdentifier: String,
        stateDirectory: URL,
        runID: UUID,
        automaticallySync: Bool = false,
        expectedScope: String? = nil,
        expectedNotebookID: UUID? = nil
    ) async throws -> CloudKitSyncTransport {
        try await make(
            containerIdentifier: containerIdentifier,
            stateDirectory: CloudKitNotebookLabScope.stateDirectory(
                base: stateDirectory, runID: runID
            ),
            zoneName: CloudKitNotebookLabScope.zoneName(runID: runID),
            mode: .notebook,
            automaticallySync: automaticallySync,
            expectedScope: expectedScope,
            expectedNotebookID: expectedNotebookID,
            labRunID: runID
        )
    }
    #endif

    /// Notebook transport over substitute CloudKit services, for tests.
    static func makeNotebook(
        services: CloudKitServices,
        containerIdentifier: String,
        stateDirectory: URL,
        expectedScope: String? = nil,
        writeState: (@Sendable (Data, URL) throws -> Void)? = nil
    ) async throws -> CloudKitSyncTransport {
        try await make(
            containerIdentifier: containerIdentifier,
            stateDirectory: stateDirectory,
            zoneName: CloudKitTransportMode.notebook.zoneName,
            mode: .notebook,
            automaticallySync: false,
            expectedScope: expectedScope,
            services: services,
            writeState: writeState
        )
    }

    private static func make(
        containerIdentifier: String,
        stateDirectory: URL,
        zoneName: String,
        mode: CloudKitTransportMode,
        automaticallySync: Bool,
        expectedScope: String? = nil,
        expectedNotebookID: UUID? = nil,
        labRunID: UUID? = nil,
        services: CloudKitServices? = nil,
        writeState: (@Sendable (Data, URL) throws -> Void)? = nil,
        validationProgress: CloudKitStateValidationProgress? = nil
    ) async throws -> CloudKitSyncTransport {
        if let labRunID {
            guard mode == .notebook else { throw SyncError.scopeChanged }
            try CloudKitNotebookLabScope.validate(
                zoneName: zoneName, runID: labRunID
            )
        } else {
            try mode.validate(zoneName: zoneName)
        }
        var availabilityCooldown = try CloudKitAvailabilityCooldownStore(
            directory: stateDirectory
        )
        try await availabilityCooldown.wait()
        let services = services
            ?? .system(containerIdentifier: containerIdentifier)
        let accountStatus: CKAccountStatus
        do {
            accountStatus = try await services.account.accountStatus()
        } catch {
            try availabilityCooldown.observe(error)
            throw error
        }
        guard accountStatus == .available else {
            throw accountStatus == .noAccount
                ? CloudKitSyncTransportError.signedOut
                : CloudKitSyncTransportError.accountUnavailable
        }
        let userRecordID: CKRecord.ID
        do {
            userRecordID = try await services.account.userRecordID()
        } catch {
            try availabilityCooldown.observe(error)
            throw error
        }
        if let expectedScope {
            let actualScope = "\(containerIdentifier)/private/"
                + "\(userRecordID.recordName)/\(zoneName)"
            guard actualScope == expectedScope else {
                throw SyncError.scopeChanged
            }
            let stateURL = stateDirectory.appendingPathComponent(
                "cloudkit-sync-state.json"
            )
            guard FileManager.default.fileExists(atPath: stateURL.path) else {
                throw CloudKitSyncTransportError.corruptState
            }
        }
        let store = try await CloudKitTransportStateStore.open(
            directory: stateDirectory,
            accountRecordName: userRecordID.recordName,
            zoneName: zoneName,
            protocolVersion: mode.protocolVersion,
            writeState: writeState,
            defersRecordVerification: true,
            validationProgress: validationProgress
        )
        if let expectedNotebookID {
            let state = await store.snapshot()
            guard state.inbox.allSatisfy({
                $0.notebookID == expectedNotebookID
            }), state.outbox.values.allSatisfy({
                $0.notebookID == expectedNotebookID
            }) else {
                throw SyncError.scopeChanged
            }
        }
        let transport = CloudKitSyncTransport(
            containerIdentifier: containerIdentifier,
            services: services,
            userRecordID: userRecordID,
            zoneName: zoneName,
            stateDirectory: stateDirectory,
            store: store,
            availabilityCooldown: availabilityCooldown,
            mode: mode,
            automaticallySync: automaticallySync,
            labRunID: labRunID
        )
        try await transport.prepareSyncStateMigrations(
            containerIdentifier: containerIdentifier,
            services: services, stateDirectory: stateDirectory,
            labRunID: labRunID
        )
        try await transport.initialize()
        #if DEBUG
        if labRunID != nil { await transport.enableLabRequestTimings() }
        #endif
        return transport
    }

    #if DEBUG
    private func enableLabRequestTimings() {
        labRequestTimingSamples = [:]
    }

    /// Elapsed milliseconds per lab request. Each sample includes any retry
    /// cooldown wait, the CloudKit call, and error cooldown persistence. A
    /// failed request is recorded too. Requests not explicitly named use
    /// `other`; no account identity or record contents are retained.
    @_spi(SyncLab)
    public func labRequestTimings() -> [String: [Double]] {
        labRequestTimingSamples ?? [:]
    }
    #endif

    private init(
        containerIdentifier: String,
        services: CloudKitServices,
        userRecordID: CKRecord.ID,
        zoneName: String,
        stateDirectory: URL,
        store: CloudKitTransportStateStore,
        availabilityCooldown: CloudKitAvailabilityCooldownStore,
        mode: CloudKitTransportMode,
        automaticallySync: Bool,
        labRunID: UUID? = nil,
        readOnlyRecovery: Bool = false
    ) {
        account = services.account
        database = services.database
        engineFactory = services.makeEngine
        expectedUserRecordID = userRecordID
        let zoneID = CKRecordZone.ID(zoneName: zoneName)
        self.zoneID = zoneID
        self.mode = mode
        codec = CloudKitRecordCodec(mode: mode, zoneID: zoneID)
        self.store = store
        eventCommitter = CloudKitEventCommitter(store: store)
        let activityChannel = CloudKitSyncActivityChannel()
        self.activityChannel = activityChannel
        activity = activityChannel.stream
        assetDirectory = stateDirectory.appendingPathComponent("assets")
            .appendingPathComponent(UUID().uuidString)
        assetStaging = CloudKitAssetStaging(directory: assetDirectory)
        self.availabilityCooldown = availabilityCooldown
        self.automaticallySync = automaticallySync
        self.readOnlyRecovery = readOnlyRecovery
        #if DEBUG
        self.labRunID = labRunID
        #endif
        scope = "\(containerIdentifier)/private/\(userRecordID.recordName)/\(zoneName)"
    }

    /// Run named state migrations before the normal engine can offer uploads
    /// or receive automatic events. Legacy verification owns an empty outbox,
    /// a fresh fetch token and a disposable store; the original stays halted.
    private func prepareSyncStateMigrations(
        containerIdentifier: String, services: CloudKitServices,
        stateDirectory: URL, labRunID: UUID?
    ) async throws {
        guard mode == .notebook else { return }
        let migration = CloudKitSyncStateMigration.legacySnapshotDeletionHalt
        let original = await store.snapshot()
        guard !original.completedSyncStateMigrations.contains(migration),
              original.remoteDeletionHaltReason == nil else { return }
        guard original.hasUnexpectedDeletion else {
            // Healthy legacy state requires no cloud inspection.
            _ = try await store.update { $0.completedSyncStateMigrations.insert(migration) }
            return
        }
        let notebookID = try original.legacyRecoveryNotebookID()
        // Old transport-only deadlines must also constrain recovery reads.
        var recoveryCooldown = availabilityCooldown
        _ = try recoveryCooldown.reconciledDeadline(
            saved: original.retryNotBefore, now: Date(),
            uptime: ProcessInfo.processInfo.systemUptime
        )
        try await recoveryCooldown.wait()
        availabilityCooldown = recoveryCooldown
        let recoveryRoot = stateDirectory.appending(path: "legacy-recovery-v1")
        CloudKitAssetGenerationCleanup.prunePreviousProcessGenerations(in: recoveryRoot)
        let directory = recoveryRoot.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let verificationStore = try await CloudKitTransportStateStore.open(
            directory: directory, accountRecordName: expectedUserRecordID.recordName,
            zoneName: zoneID.zoneName, protocolVersion: mode.protocolVersion
        )
        let verification = CloudKitSyncTransport(
            containerIdentifier: containerIdentifier, services: services,
            userRecordID: expectedUserRecordID, zoneName: zoneID.zoneName,
            stateDirectory: directory, store: verificationStore,
            availabilityCooldown: availabilityCooldown, mode: mode,
            automaticallySync: false, labRunID: labRunID, readOnlyRecovery: true
        )
        do {
            try await verification.initialize()
            let evidence = try await verification.verifyLegacyDeletionRecovery(
                original: original, notebookID: notebookID
            )
            try Task.checkCancellation()
            // Preserve the complete old transport state, including outbox
            // bytes and replay slots, before the single durable transition.
            let backup = stateDirectory.appending(
                path: "cloudkit-sync-state.before-legacy-recovery-v1.json"
            )
            if !FileManager.default.fileExists(atPath: backup.path) {
                try SyncFileIO.replace(JSONEncoder().encode(original), at: backup)
            }
            try await store.update { state in
                try Task.checkCancellation()
                guard state == original, state.needsLegacySnapshotDeletionRecovery else {
                    throw CloudKitSyncTransportError.unexpectedDeletion
                }
                try state.appendToInbox(evidence.canonical)
                for record in evidence.received.inbox {
                    try state.appendToInbox(record)
                }
                state.remoteDeletedSnapshotIDs.formUnion(
                    evidence.received.remoteDeletedSnapshotIDs
                )
                state.unresolvedRemoteDeletionRecordIDs.removeAll()
                state.hasUnexpectedDeletion = false
                state.completedSyncStateMigrations.insert(migration)
            }
            recoveredLegacySnapshotDeletionHalt = true
            await verification.retire()
        } catch {
            await verification.retire()
            throw error
        }
    }

    /// No bootstrap creation, publication, cleanup or original engine state
    /// is allowed in this verifier. A fresh fetch discovers survivors unknown
    /// to the offline device; direct reads then prove current cloud existence.
    private func verifyLegacyDeletionRecovery(
        original: CloudKitTransportState, notebookID: UUID
    ) async throws -> (
        canonical: CloudKitValidatedBootstrapRecord,
        received: CloudKitTransportState
    ) {
        try await verifyAccount()
        let zones = try await cloudRequest {
            try await database.recordZones(for: [zoneID])
        }
        guard let zone = zones[zoneID] else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        do {
            _ = try zone.get()
        } catch {
            // Per-zone failures are returned inside Result, outside the
            // request wrapper. Keep their server cooldown durable too.
            await observeRetryAfter(error)
            if let cloudError = error as? CKError,
               cloudError.missingZone || cloudError.code == .unknownItem {
                throw CloudKitSyncTransportError.unexpectedDeletion
            }
            throw error
        }
        let canonicalID = CKRecord.ID(recordName: mode.bootstrapName, zoneID: zoneID)
        let cloudCanonical: CKRecord
        do {
            cloudCanonical = try await cloudRequest {
                try await database.record(for: canonicalID)
            }
        } catch let error as CKError
            where error.code == .unknownItem || error.missingZone {
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        let canonical = try codec.decodeBootstrap(
            cloudCanonical, using: &bootstrapValidationCache
        )
        guard canonical.record.notebookID == notebookID else { throw SyncError.scopeChanged }
        try await store.update { try $0.appendToInbox(canonical) }
        try await cloudRequest {
            try await engine.fetchChanges(.init(scope: .zoneIDs([zoneID])))
        }
        var confirmed = [canonical.record.id: canonical.record]
        // Re-fetch after confirmation to observe deletion races. A covering
        // successor can be verified in the next round without clearing a halt
        // from stale evidence. Bound churn; transient contention stays retryable.
        for _ in 0..<3 {
            try Task.checkCancellation()
            try await assertHealthy()
            let received = await store.snapshot()
            guard received.inbox.allSatisfy({ $0.notebookID == notebookID }) else {
                throw SyncError.scopeChanged
            }
            var proof = CloudKitSnapshotRecoveryProof(
                requiredRecords: original.inbox + received.inbox
            )
            for record in confirmed.values where
                !received.remoteDeletedSnapshotIDs.contains(record.id) {
                try proof.confirm(record)
            }
            let candidates = try proof.candidates(in: received.inbox.filter {
                !received.remoteDeletedSnapshotIDs.contains($0.id)
            })
            for candidate in candidates {
                if proof.isComplete { break }
                guard try proof.needs(candidate) else { continue }
                let name = candidate.id == received.canonicalSnapshotID
                    ? mode.bootstrapName : candidate.id
                let id = CKRecord.ID(recordName: name, zoneID: zoneID)
                do {
                    let cloudRecord = try await cloudRequest {
                        try await database.record(for: id)
                    }
                    let record = try decode(cloudRecord)
                    guard record == candidate else {
                        throw CloudKitSyncTransportError.invalidRemoteRecord
                    }
                    confirmed[record.id] = record
                    try proof.confirm(record)
                } catch let error as CKError where error.code == .unknownItem {
                    let bootstrapName = mode.bootstrapName
                    _ = try await store.update {
                        $0.observeRemoteDeletions([name], bootstrapRecordName: bootstrapName)
                    }
                } catch let error as CKError where error.missingZone {
                    throw CloudKitSyncTransportError.unexpectedDeletion
                }
            }
            try await cloudRequest {
                try await engine.fetchChanges(.init(scope: .zoneIDs([zoneID])))
            }
            try await assertHealthy()
            let latest = await store.snapshot()
            guard latest.inbox.allSatisfy({ $0.notebookID == notebookID }) else {
                throw SyncError.scopeChanged
            }
            var finalProof = CloudKitSnapshotRecoveryProof(
                requiredRecords: original.inbox + latest.inbox
            )
            for record in confirmed.values where
                !latest.remoteDeletedSnapshotIDs.contains(record.id) {
                try finalProof.confirm(record)
            }
            if finalProof.isComplete {
                try await verifyAccount()
                return (canonical, latest)
            }
            guard latest.inbox != received.inbox
                    || latest.remoteDeletedSnapshotIDs != received.remoteDeletedSnapshotIDs else {
                throw CloudKitSyncTransportError.unexpectedDeletion
            }
        }
        throw SyncError.unavailable(String(localized: "Cloud snapshots changed during recovery. Try again later."))
    }

    private func initialize() async throws {
        let assetRoot = assetDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: assetRoot, withIntermediateDirectories: true
        )
        CloudKitAssetGenerationCleanup.prunePreviousProcessGenerations(
            in: assetRoot
        )
        try FileManager.default.createDirectory(
            at: assetDirectory, withIntermediateDirectories: true
        )
        // Older builds latched even a pre-join deletion. Keep every other halt.
        let initial = await store.snapshot()
        if initial.remoteDeletionHaltReason == .zoneDeleted && initial.canCreateZone {
            try await store.update { state in
                state.hasUnexpectedDeletion = false
                state.remoteDeletionHaltReason = nil
            }
        }
        let saved = await store.snapshot()
        joiningOnFirstFetch = saved.canCreateZone
        unexpectedDeletionObserved = saved.hasUnexpectedDeletion
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        retryThrottle = availabilityCooldown.throttle
        let deadline = try availabilityCooldown.reconciledDeadline(
            saved: saved.retryNotBefore, now: now, uptime: uptime
        )
        recoveredRetryMetadata = availabilityCooldown.recoveredRetryMetadata
            || saved.recoveredInvalidRetryDeadline
        if saved.retryNotBefore != deadline || saved.recoveredInvalidRetryDeadline {
            try await store.update {
                $0.retryNotBefore = deadline
                $0.recoveredInvalidRetryDeadline = false
            }
        }
        rebuiltDamagedState = store.rebuiltDamagedState
        do {
            engine = try engineFactory(
                saved.engineState, self, automaticallySync
            )
        } catch where saved.engineState != nil {
            // The engine state only holds its position and queue. A new
            // engine fetches the zone again, and the uploads still owed
            // are queued from the outbox below.
            try await store.update { $0.engineState = nil }
            engine = try engineFactory(nil, self, automaticallySync)
            rebuiltEngineState = true
        }
        let oversizedOutbox = try CloudKitSnapshotSizeLimit.partition(
            Array(saved.outbox.values)
        ).rejected
        let oversizedIDs = Set(oversizedOutbox.map(\.id))
        if !oversizedIDs.isEmpty {
            // Preserve the durable records: an older build may have staged
            // unique history. Only retire their CK save requests so they
            // cannot block smaller records after this transport restarts.
            let queuedOversizedSaves = engine.pendingRecordZoneChanges
                .filter { change in
                    guard case let .saveRecord(id) = change else {
                        return false
                    }
                    return oversizedIDs.contains(id.recordName)
                }
            engine.remove(
                pendingRecordZoneChanges: queuedOversizedSaves
            )
            if let record = oversizedOutbox.first {
                let error = CloudKitSyncTransportError.snapshotTooLarge(
                    documentID: record.snapshot.noteID, kind: record.kind
                )
                lastReportedFailure = error
                activityChannel.yield([.failed(error.localizedDescription)])
            }
        }
        let queuedSaves = Set(
            engine.pendingRecordZoneChanges.compactMap { change in
                if case let .saveRecord(id) = change {
                    return id.recordName
                }
                return nil
            }
        )
        let missingSaves = saved.outbox.keys.filter {
            !queuedSaves.contains($0) && !oversizedIDs.contains($0)
        }.map { name in
            CKSyncEngine.PendingRecordZoneChange.saveRecord(
                CKRecord.ID(recordName: name, zoneID: zoneID)
            )
        }
        if !missingSaves.isEmpty {
            engine.add(pendingRecordZoneChanges: missingSaves)
        }
        if mode == .notebook, !saved.outbox.isEmpty {
            engine.add(pendingRecordZoneChanges: [
                .saveRecord(CKRecord.ID(
                    recordName: mode.bootstrapName, zoneID: zoneID
                ))
            ])
        }
    }

    public func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord {
        try assertWritable()
        try await assertHealthy()
        let proposal = try bootstrapValidationCache.validate(
            record, mode: mode
        )
        try await verifyAccount()
        let recordID = CKRecord.ID(
            recordName: mode.bootstrapName, zoneID: zoneID
        )
        do {
            let existing = try await CloudKitBootstrapZoneRetry.perform {
                try await cloudRequest(labLabel: "bootstrap.readCanonical") {
                    try await database.record(for: recordID)
                }
            } ensureZone: { code in
                try await ensureZone(after: code)
            }
            if mode == .notebook {
                do {
                    try CloudKitNotebookFormatGate.read(existing)
                        .requireSupported()
                } catch let error as SyncError {
                    latchFailure(error)
                    throw error
                }
            }
            let canonical = try codec.decodeBootstrap(
                existing, using: &bootstrapValidationCache
            )
            try await store.update { try $0.appendToInbox(canonical) }
            return canonical.record
        } catch let error as CKError where error.code == .unknownItem {
            let assetURL = try assetStaging.retain(proposal.record)
            var uploadCompleted = false
            defer {
                assetStaging.release(
                    assetURL,
                    uploadCompleted: uploadCompleted || isRetired
                )
            }
            let cloudRecord = try makeCloudRecord(
                proposal.record, id: recordID, assetURL: assetURL
            )
            if mode == .notebook {
                try CloudKitNotebookFormatGate(
                    minimumReaderVersion: 1,
                    minimumWriterVersion: 1,
                    catalogFormatVersion: 1,
                    migrationSnapshotID: nil
                ).publish(on: cloudRecord, catalogVersion: nil,
                          snapshotID: nil)
            }
            do {
                _ = try await CloudKitBootstrapZoneRetry.perform {
                    try await cloudRequest(labLabel: "bootstrap.saveCanonical") {
                        try await database.save(cloudRecord)
                    }
                } ensureZone: { code in
                    try await ensureZone(after: code)
                }
                try await store.update { try $0.appendToInbox(proposal) }
                uploadCompleted = true
                return proposal.record
            } catch let conflict as CKError
                where conflict.code == .serverRecordChanged {
                await observeRetryAfter(conflict)
                let server = try await cloudRequest(labLabel: "bootstrap.readCanonical") {
                    try await database.record(for: recordID)
                }
                if mode == .notebook {
                    do {
                        try CloudKitNotebookFormatGate.read(server)
                            .requireSupported()
                    } catch let error as SyncError {
                        latchFailure(error)
                        throw error
                    }
                }
                let canonical = try codec.decodeBootstrap(
                    server, using: &bootstrapValidationCache
                )
                try await store.update { try $0.appendToInbox(canonical) }
                uploadCompleted = true
                return canonical.record
            }
        }
    }

    public func publish(_ record: SyncRecord) async throws {
        let result = try await publishBatch([record])
        if let error = result.error { throw error }
        guard result.acknowledgedIDs == [record.id] else {
            throw CloudKitSyncTransportError.uploadNotAcknowledged
        }
    }

    public func publishBatch(
        _ records: [SyncRecord]
    ) async throws -> SyncBatchResult {
        try assertWritable()
        guard !records.isEmpty else {
            return SyncBatchResult(acknowledgedIDs: [], error: nil)
        }
        await acquirePublishLease()
        defer { releasePublishLease() }
        try await assertHealthy()
        for record in records {
            try record.validate()
            guard record.protocolVersion == mode.protocolVersion else {
                throw SyncError.invalidRecord
            }
        }
        try await verifyAccount()
        // Refused before the outbox, so an early change record isn't queued
        // and can't fail later publications. The fenced batch checks again.
        if records.contains(where: \.isChanges), try await changeRecordFormat() != .accepted {
            throw SyncError.invalidRecord
        }
        let deletedNoteIDs = await store.snapshot().deletedNoteIDs
        let suppressedIDs = Set(records.compactMap { record in
            record.kind == .note
                && deletedNoteIDs.contains(record.snapshot.noteID)
                ? record.id : nil
        })
        let activeRecords = records.filter {
            !suppressedIDs.contains($0.id)
        }
        let partition = try CloudKitSnapshotSizeLimit.partition(activeRecords)
        let records = partition.admitted
        let oversizedError = partition.rejected.first.map {
            CloudKitSyncTransportError.snapshotTooLarge(
                documentID: $0.snapshot.noteID, kind: $0.kind
            )
        }
        guard !records.isEmpty else {
            return SyncBatchResult(
                acknowledgedIDs: suppressedIDs, error: oversizedError
            )
        }
        try await store.update { state in
            for record in records { state.outbox[record.id] = record }
        }
        try assertActive()

        var stagedAssets: [String: URL] = [:]
        var completedIDs = Set<String>()
        defer {
            for (id, assetURL) in stagedAssets {
                assetStaging.release(
                    assetURL,
                    uploadCompleted: completedIDs.contains(id)
                        || isRetired
                )
            }
        }
        for record in records {
            if stagedAssets[record.id] == nil {
                try assertActive()
                stagedAssets[record.id] = try assetStaging.retain(record)
            }
        }

        try assertActive()
        let batch = CloudKitUploadBatch(records: records, zoneID: zoneID)
        let ids = batch.ids
        let recordIDs = batch.recordIDs
        acknowledgedIDs.subtract(ids)
        for id in ids { failedUploads[id] = nil }
        awaitedUploadIDs.formUnion(ids)
        defer {
            awaitedUploadIDs.subtract(ids)
            acknowledgedIDs.subtract(ids)
            for id in ids { failedUploads[id] = nil }
        }
        engine.add(
            pendingRecordZoneChanges: recordIDs.map { .saveRecord($0) }
        )
        let scopedRecordIDs: [CKRecord.ID]
        if mode == .notebook {
            let canonicalID = CKRecord.ID(
                recordName: mode.bootstrapName, zoneID: zoneID
            )
            engine.add(pendingRecordZoneChanges: [
                .saveRecord(canonicalID)
            ])
            scopedRecordIDs = recordIDs + [canonicalID]
        } else {
            scopedRecordIDs = recordIDs
        }
        var sendError: Error?
        for attempt in 0..<Self.maximumCanonicalPublicationAttempts {
            compatiblePublicationRolledBack = false
            do {
                try await cloudRequest(labLabel: "publish.engineSend") {
                    try await engine.sendChanges(
                        .init(scope: .recordIDs(scopedRecordIDs))
                    )
                }
                sendError = nil
            } catch {
                sendError = error
            }
            // An atomic CAS rollback can end this engine send. Only retry
            // that compatible race; actual failures retain normal policy.
            guard compatiblePublicationRolledBack,
                  sendError == nil
                    || (sendError as? CKError)?.code == .partialFailure
                    || (sendError as? CKError)?.code == .batchRequestFailed,
                  delegateFailure == nil,
                  ids.contains(where: { !acknowledgedIDs.contains($0) }),
                  !ids.contains(where: { failedUploads[$0] != nil }),
                  retryThrottle.remaining(at: Date()) == nil else { break }
            // CKSyncEngine may wrap this already-verified atomic rollback
            // as either a partial failure or a batch-request failure.
            // At the attempt limit report unacknowledged durable work.
            sendError = nil
            if attempt + 1 < Self.maximumCanonicalPublicationAttempts {
                let ceiling = min(0.25 * pow(2.0, Double(attempt)), 2.0)
                let delay = Double.random(in: (ceiling / 2)...ceiling)
                try await Task.sleep(for: .seconds(delay))
            }
        }
        let result = CloudKitBatchResultResolver.resolve(
            records: records,
            acknowledgedIDs: acknowledgedIDs,
            failures: failedUploads,
            delegateFailure: delegateFailure,
            sendError: sendError
        )
        completedIDs = result.acknowledgedIDs
        return SyncBatchResult(
            acknowledgedIDs: result.acknowledgedIDs.union(suppressedIDs),
            error: result.error ?? oversizedError
        )
    }

    public func beginExchange() async throws {
        exchangeActive = false
        exchangeAccountVerified = false
        exchangeNotebookGate = nil
        try await assertHealthy()
        exchangeActive = true
        do {
            try await verifyAccount()
            if mode == .notebook { _ = try await currentNotebookGate() }
        } catch {
            await endExchange()
            throw error
        }
    }

    public func changeRecordFormat() async throws -> SyncChangeRecordFormat {
        guard mode == .notebook else { return .unsupported }
        try assertActive()
        return try await currentNotebookGate().minimumReaderVersion >= 3
            ? .accepted : .needsFormat
    }

    public func endExchange() async {
        exchangeActive = false
        exchangeAccountVerified = false
        exchangeNotebookGate = nil
    }

    public func snapshotMaintenanceStatus(notebookID: UUID) async throws
        -> SyncSnapshotMaintenanceStatus? {
        guard mode == .notebook else { return nil }
        try assertActive()
        return await store.snapshotMaintenanceStatus(notebookID: notebookID)
    }

    public func fetch(after cursor: String?) async throws -> SyncPage {
        try await assertHealthy()
        try await verifyAccount()
        if mode == .notebook {
            _ = try await currentNotebookGate()
        }
        let current = await store.snapshot()
        if current.unresolvedRemoteDeletionRecordIDs.isEmpty {
            if let buffered = try current.bufferedPage(
                after: cursor,
                limit: Self.pageSize
            ) {
                return buffered
            }
        }
        try await cloudRequest(labLabel: "fetch.engineFetch") {
            try await engine.fetchChanges(.init(scope: .zoneIDs([zoneID])))
        }
        if let delegateFailure {
            throw delegateFailure
        }
        if serverCheckRequested {
            serverCheckRequested = false
            do {
                try await fetchZoneChangesDirectly()
            } catch {
                serverCheckRequested = true
                // The committer now rejects every later commit. Halt so the
                // workspace sees it and can rebuild the transport.
                if !isRetired, let failure = await eventCommitter.failure {
                    latchFailure(failure)
                }
                throw error
            }
        }
        if !retriedUnreadableRecords {
            try await retryUnreadableRecords()
        }
        try await resolveRemoteSnapshotDeletions()
        let state = await store.snapshot()
        try assertActive()
        try state.validateRemoteDeletions()
        return try state.page(after: cursor, limit: Self.pageSize)
    }

    /// Reads skipped records again, once per launch: an app update may have
    /// taught this device to understand them. After a format change there
    /// can be thousands, so each batch is saved on its own, and a failed
    /// request leaves the rest for the next exchange instead of failing
    /// this one.
    private func retryUnreadableRecords() async throws {
        let names = await store.snapshot().unreadableRecordIDs
            .subtracting(retriedUnreadableIDs).sorted()
        var finished = true
        for batch in Self.recordReadBatches(names) {
            let read: CloudKitRecordRead
            do {
                read = try await readRecords(
                    named: batch, labLabel: "fetch.unreadableRecords"
                )
            } catch let error as CKError
                where delegateFailure == nil && NotebookSyncRetryPolicy.isTransient(error) {
                await diagnose(
                    "unreadable_records_retry_failed:"
                        + NotebookSyncEventLog.errorCode(error),
                    counts: ["remaining": names.count
                        - retriedUnreadableIDs.intersection(names).count]
                )
                return
            }
            // Never known to this device, so their removal needs no proof.
            if !read.missing.isEmpty {
                try await store.update {
                    $0.unreadableRecordIDs.subtract(read.missing)
                    $0.unavailableAssetRecordIDs.subtract(read.missing)
                }
            }
            _ = try await commitFetchedChanges(
                read.records, deletions: [], event: "unreadable_records_retried"
            )
            retriedUnreadableIDs.formUnion(batch)
            retriedUnreadableIDs.subtract(read.failed)
            finished = finished && read.failed.isEmpty
        }
        if finished { retriedUnreadableRecords = true }
    }

    static let recordReadBatchSize = 100

    static func recordReadBatches(_ names: [String]) -> [[String]] {
        stride(from: 0, to: names.count, by: recordReadBatchSize).map {
            Array(names[$0..<min($0 + recordReadBatchSize, names.count)])
        }
    }

    /// Reads one batch of records by name.
    private func readRecords(
        named names: [String], labLabel: String
    ) async throws -> CloudKitRecordRead {
        let ids = names.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        let results = try await cloudRequest(labLabel: labLabel) {
            try await database.records(for: ids)
        }
        var read = CloudKitRecordRead()
        for id in ids {
            switch results[id] {
            case let .success(record)?:
                read.records.append(record)
            case let .failure(error as CKError)? where error.code == .unknownItem:
                read.missing.insert(id.recordName)
            case let .failure(error)? where NotebookSyncRetryPolicy.isTransient(error):
                // A batch that returns per-record failures doesn't throw, so
                // their retry delay must reach the throttle here.
                await observeRetryAfter(error)
                read.failed.insert(id.recordName)
            case let .failure(error)?:
                // The record stays skipped; reading it again this launch
                // would fail the same way.
                await diagnose(
                    "unreadable_record_retry_failed:"
                        + NotebookSyncEventLog.errorCode(error)
                )
            case nil:
                read.failed.insert(id.recordName)
            }
        }
        return read
    }

    /// Makes the next fetch also read the zone directly from iCloud, so it
    /// finds changes whose push notification never arrived.
    public func requestServerCheck() {
        serverCheckRequested = true
    }

    private func fetchZoneChangesDirectly() async throws {
        var token = await store.snapshot().zoneChangeToken
        var moreComing = true
        while moreComing {
            let changes: CloudKitZoneChanges
            let since = token
            let deletedBeforeRead = await store.snapshot().remoteDeletedSnapshotIDs
            // A full read lists IDs only: most records are already in the
            // inbox, and downloading them all again would be costly.
            let withFields = token != nil
            do {
                // A missing zone halts sync once this device has joined.
                changes = try await CloudKitBootstrapZoneRetry.perform {
                    try await cloudRequest(labLabel: "fetch.serverCheck") {
                        try await database.zoneChanges(
                            in: zoneID, since: since, withFields: withFields
                        )
                    }
                } ensureZone: { code in
                    try await ensureZone(after: code)
                }
            } catch let error as CKError
                where error.code == .changeTokenExpired && token != nil {
                token = nil
                continue
            }
            try assertActive()
            let modifications = withFields ? changes.modifications
                : try await missingRecords(changes.modifications.map(\.recordID))
            _ = try await commitFetchedChanges(
                modifications,
                deletions: changes.deletions,
                zoneChangeToken: changes.token,
                deletedBeforeRead: deletedBeforeRead,
                event: "server_check_fetched"
            )
            token = changes.token
            moreComing = changes.moreComing
        }
    }

    /// Downloads the listed records the inbox does not have yet.
    private func missingRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
        let state = await store.snapshot()
        let known = Set(state.inbox.map(\.id))
            .union(state.purgedRecordIDs)
            .union(state.unreadableRecordIDs)
            .union([mode.bootstrapName])
        var records: [CKRecord] = []
        for id in ids where !known.contains(id.recordName) {
            do {
                records.append(try await cloudRequest(
                    labLabel: "fetch.serverCheckRecord"
                ) { try await database.record(for: id) })
            } catch let error as CKError where error.code == .unknownItem {
                // Deleted since it was listed; a later read reports that.
            }
        }
        return records
    }

    /// Adds fetched records and deletions in this zone to the inbox.
    private func commitFetchedChanges(
        _ modifications: [CKRecord],
        deletions: [CKRecord.ID],
        zoneChangeToken: Data? = nil,
        deletedBeforeRead: Set<String> = [],
        event: String
    ) async throws -> CloudKitFetchedCommit {
        if mode == .notebook {
            for canonical in modifications where
                canonical.recordID.zoneID == zoneID &&
                canonical.recordID.recordName == mode.bootstrapName {
                try CloudKitNotebookFormatGate.read(canonical)
                    .requireSupported()
            }
        }
        let recordNames = Set(deletions.filter {
            $0.zoneID == zoneID
        }.map(\.recordName))
        var records: [SyncRecord] = []
        var unreadable = Set<String>()
        var unavailableAssets = Set<String>()
        for modification in modifications where modification.recordID.zoneID == zoneID {
            do {
                records.append(try decode(modification))
            } catch CloudKitSyncTransportError.invalidRemoteRecord
                where modification.recordID.recordName != mode.bootstrapName {
                // One record this device cannot understand must not stop
                // the rest. Each exchange checks the notebook's format
                // first, so "Update required" still takes precedence when
                // a newer app wrote it.
                unreadable.insert(modification.recordID.recordName)
            } catch CloudKitSyncTransportError.assetUnavailable
                where modification.recordID.recordName != mode.bootstrapName {
                unavailableAssets.insert(modification.recordID.recordName)
            }
        }
        if !unavailableAssets.isEmpty {
            // A file that didn't arrive is usually a short glitch, so the
            // fetch fails and is tried again. A record whose file was
            // already missing on an earlier try, or that was already
            // skipped, is skipped like damage and read again after the next
            // launch.
            let state = await store.snapshot()
            let skipped = unavailableAssets.filter {
                state.unreadableRecordIDs.contains($0)
                    || state.unavailableAssetRecordIDs.contains($0)
            }
            let retried = unavailableAssets.subtracting(skipped)
            if !retried.isEmpty {
                try await store.update {
                    $0.unavailableAssetRecordIDs.formUnion(retried)
                }
                throw CloudKitSyncTransportError.assetUnavailable
            }
            let newlySkipped = skipped.subtracting(state.unreadableRecordIDs)
            if !newlySkipped.isEmpty {
                await diagnose("unavailable_assets_skipped", counts: [
                    "records": newlySkipped.count
                ])
            }
            unreadable.formUnion(skipped)
        }
        if zoneChangeToken != nil, mode == .notebook,
           let notebookID = await store.snapshot().inbox.first(where: {
               $0.kind == .catalog
           })?.notebookID,
           records.contains(where: {
               $0.notebookID.map { $0 != notebookID } ?? false
           }) {
            // Another notebook in this zone means the iCloud data was
            // deleted and seeded again. The engine reports that as a zone
            // deletion, but only when it fetches.
            try await haltForDeletedZone()
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        let committed = try await eventCommitter.commitFetched(
            records,
            deleting: recordNames,
            unreadable: unreadable,
            bootstrapRecordName: mode.bootstrapName,
            zoneChangeToken: zoneChangeToken,
            deletedBeforeRead: deletedBeforeRead
        )
        if committed.unreadableCount > 0 {
            await diagnose("unreadable_records_skipped", counts: [
                "records": committed.unreadableCount
            ])
        }
        // The newest server timestamp shows how current a delivery
        // is, which counts alone cannot tell.
        let newest = modifications.compactMap(\.modificationDate).max()
        await diagnose(event, counts: [
            "notes": records.count { $0.kind == .note },
            "catalogs": records.count { $0.kind == .catalog },
            "deletions": recordNames.count,
            "newInbox": committed.recordCount,
            "newestAgeSeconds": newest.map {
                max(0, Int(Date().timeIntervalSince($0)))
            } ?? -1,
        ])
        return committed
    }

    /// Confirm surviving immutable records outside CKSyncEngine callbacks.
    /// The inbox retains deleted payloads for replay, so membership there is
    /// not evidence that iCloud still holds a replacement. No record is
    /// removed locally or remotely by this compatibility check.
    private func resolveRemoteSnapshotDeletions() async throws {
        let initial = await store.snapshot()
        guard !initial.unresolvedRemoteDeletionRecordIDs.isEmpty else { return }
        guard !initial.hasUnexpectedDeletion else {
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        await reportReceiveActivity(.checkingHistory)
        await diagnose("retirement_plan_start", counts: [
            "unresolved": initial.unresolvedRemoteDeletionRecordIDs.count
        ])
        try await ensureCanonicalSnapshotIdentity()
        let noteDeletionStart = ContinuousClock.now
        try await store.resolveRemoteNoteDeletions()
        let pending = await store.snapshot()
        try assertActive()
        await diagnose("retirement_note_deletions_checked", counts: [
            "duration_ms": elapsedMilliseconds(since: noteDeletionStart),
            "unresolved": pending.unresolvedRemoteDeletionRecordIDs.count
        ])
        guard !pending.hasUnexpectedDeletion else {
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        await diagnose("retirement_scan_start")
        let scanStart = ContinuousClock.now
        let candidates = try await store.retirementCandidates()
        await diagnose("retirement_scan_end", counts: [
            "duration_ms": elapsedMilliseconds(since: scanStart),
            "candidates": candidates.count
        ])
        for candidate in candidates {
            try Task.checkCancellation()
            let current = await store.snapshot()
            if current.unresolvedRemoteDeletionRecordIDs.isEmpty { break }
            guard !current.remoteDeletedSnapshotIDs.contains(candidate.id) else {
                continue
            }
            let name = candidate.id == current.canonicalSnapshotID
                ? mode.bootstrapName : candidate.id
            let id = CKRecord.ID(recordName: name, zoneID: zoneID)
            do {
                await reportReceiveActivity(.waitingForCloud)
                let cloudRecord = try await cloudRequest(
                    labLabel: "retirement.readSurvivor"
                ) {
                    try await database.record(for: id)
                }
                await reportReceiveActivity(.checkingHistory)
                let decodeStart = ContinuousClock.now
                let confirmed = try decode(cloudRecord)
                let decodeMilliseconds = elapsedMilliseconds(since: decodeStart)
                let checkpointStart = ContinuousClock.now
                try await store.resolveSnapshotRetirements(
                    confirmedRecords: [confirmed]
                )
                let remaining = await store.snapshot()
                await diagnose("retirement_survivor_checked", counts: [
                    "decode_ms": decodeMilliseconds,
                    "checkpoint_ms": elapsedMilliseconds(since: checkpointStart),
                    "unresolved": remaining.unresolvedRemoteDeletionRecordIDs.count
                ])
            } catch let error as CKError where error.code == .unknownItem {
                await reportReceiveActivity(.checkingHistory)
                // A cached replacement may itself have been retired while
                // this device was offline. Preserve that obligation too.
                let bootstrapRecordName = mode.bootstrapName
                try await store.update {
                    _ = $0.observeRemoteDeletions(
                        [name], bootstrapRecordName: bootstrapRecordName
                    )
                }
            } catch let error as CKError where error.missingZone {
                try await haltForDeletedZone(purged: error.code == .userDeletedZone)
                throw CloudKitSyncTransportError.unexpectedDeletion
            }
        }
        let resolved = await store.snapshot()
        try assertActive()
        try resolved.validateRemoteDeletions()
        await diagnose("retirement_plan_end", counts: ["unresolved": 0])
    }

    public func purgeDeletedNotes(
        _ noteIDs: Set<UUID>, notebookID: UUID
    ) async throws {
        try assertWritable()
        guard mode == .notebook else {
            throw SyncError.unavailable(
                String(localized: "Permanent body cleanup requires notebook sync.")
            )
        }
        await acquirePublishLease()
        defer { releasePublishLease() }
        try await assertHealthy()
        var state = await store.snapshot()
        if noteIDs.isSubset(of: state.deletedNoteIDs),
           noteIDs.isSubset(of: state.scannedDeletedNoteIDs),
           state.pendingRemoteDeletionIDs.isEmpty,
           state.unresolvedRemoteDeletionRecordIDs.isEmpty { return }
        _ = try await currentNotebookGate()
        guard state.inbox.contains(where: {
            $0.kind == .catalog && $0.notebookID == notebookID
        }) else { throw SyncError.identityConflict }
        if !noteIDs.isSubset(of: state.deletedNoteIDs) {
            // Removes saved records and queues their cloud deletion.
            try await verifySavedRecords()
            try await store.update { state in
                _ = try state.purgeDeletedNotes(
                    noteIDs, notebookID: notebookID
                )
            }
            state = await store.snapshot()
        }
        let requiresScan = !noteIDs.isSubset(
            of: state.scannedDeletedNoteIDs
        )
        let requiresFetch = requiresScan
            || !state.unresolvedRemoteDeletionRecordIDs.isEmpty
        if state.pendingRemoteDeletionIDs.isEmpty && !requiresFetch {
            return
        }

        try await verifyAccount()
        try await ensureZone()
        if requiresFetch {
            try await cloudRequest(labLabel: "purge.engineFetch") {
                try await engine.fetchChanges(
                    .init(scope: .zoneIDs([zoneID]))
                )
            }
            if let delegateFailure { throw delegateFailure }
            try await resolveRemoteSnapshotDeletions()
            if requiresScan {
                try await store.update {
                    $0.scannedDeletedNoteIDs.formUnion(noteIDs)
                }
            }
            state = await store.snapshot()
            try state.validateRemoteDeletions()
        }

        let pendingIDs = state.pendingRemoteDeletionIDs
        let changes = pendingIDs.map {
            CKSyncEngine.PendingRecordZoneChange.saveRecord(
                CKRecord.ID(recordName: $0, zoneID: zoneID)
            )
        }
        try assertActive()
        engine.remove(pendingRecordZoneChanges: changes)
        try assetStaging.purge(recordIDs: pendingIDs)

        let sortedPendingIDs = pendingIDs.sorted()
        var completedDeletionCount = 0
        await reportCleanup(.init(
            stage: .deletion, completedCount: 0,
            totalCount: sortedPendingIDs.count
        ))
        for start in stride(
            from: 0, to: sortedPendingIDs.count, by: 200
        ) {
            let batch = sortedPendingIDs[
                start..<min(start + 200, sortedPendingIDs.count)
            ]
            let ids = batch.map {
                CKRecord.ID(recordName: $0, zoneID: zoneID)
            }
            let completed = try await deleteBatchWithFence(ids)
            if !completed.isEmpty {
                try await store.update {
                    $0.pendingRemoteDeletionIDs.subtract(completed)
                }
            }
            completedDeletionCount += completed.count
            await reportCleanup(.init(
                stage: .deletion, completedCount: completedDeletionCount,
                totalCount: sortedPendingIDs.count
            ))
        }
    }

    /// Deletes redundant snapshots in iCloud, then this device's copies of
    /// the snapshots iCloud no longer has.
    public func cleanupRedundantSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport {
        var report = try await cleanupRemoteSnapshots(notebookID: notebookID)
        try Task.checkCancellation()
        try assertWritable()
        try await assertHealthy()
        let compacted = try await store.compactInbox()
        if let date = compacted.date, let bytes = compacted.bytes {
            report.localCleanup = .init(date: date, bytes: bytes)
        }
        var counts = ["records": compacted.records]
        counts["payloadBytes"] = compacted.bytes
        await diagnose("inbox_compaction", counts: counts)
        return report
    }

    private func cleanupRemoteSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport {
        try assertWritable()
        guard mode == .notebook else { return SyncSnapshotCleanupReport() }
        await acquirePublishLease()
        defer { releasePublishLease() }
        try Task.checkCancellation()
        try await assertHealthy()
        try await ensureCanonicalSnapshotIdentity(notebookID: notebookID)
        let initial = await store.snapshot()
        try initial.validateRemoteDeletions()
        guard initial.inbox.contains(where: {
            $0.kind == .catalog && $0.notebookID == notebookID
        }) else { throw SyncError.identityConflict }
        try Task.checkCancellation()
        let proposals = try await store.proposedSnapshotCleanupPlans()
        if proposals.isEmpty && initial.pendingSnapshotCleanup.isEmpty {
            try await store.update {
                $0.lastSuccessfulSnapshotCleanupAt = Date()
                $0.lastSnapshotCleanupInboxCount = initial.inboxPositionCount
            }
            return SyncSnapshotCleanupReport()
        }
        try await store.update { try $0.persistSnapshotCleanupPlans(proposals) }
        let planned = await store.snapshot()
        let plans = Array(planned.pendingSnapshotCleanup.values.sorted {
            $0.victimID < $1.victimID
        }.prefix(100))
        try Task.checkCancellation()
        let proofs = try await store.snapshotCleanupRecords(for: plans)
        guard !proofs.isEmpty else {
            try await store.update { state in
                for plan in plans { state.dropSnapshotCleanup(plan) }
                state.lastSuccessfulSnapshotCleanupAt = Date()
                state.lastSnapshotCleanupInboxCount = initial.inboxPositionCount
            }
            return SyncSnapshotCleanupReport()
        }
        try await verifyAccount()
        try await ensureZone()
        var confirmedSurvivors: [String: SyncRecord] = [:]
        let survivorIDs = Set(proofs.values.map { $0.survivor.id })
        await diagnose("snapshot_cleanup_work_start", counts: [
            "planned_victims": plans.count, "survivors": survivorIDs.count
        ])
        var verifiedCount = 0
        await reportCleanup(.init(
            stage: .survivorVerification, completedCount: 0,
            totalCount: survivorIDs.count
        ))
        for survivorID in survivorIDs.sorted() {
            try Task.checkCancellation()
            let id = CKRecord.ID(recordName: survivorID, zoneID: zoneID)
            do {
                let cloudRecord = try await cloudRequest(
                    labLabel: "snapshotCleanup.readSurvivor"
                ) { try await database.record(for: id) }
                confirmedSurvivors[survivorID] = try decode(cloudRecord)
            } catch let error as CKError where error.code == .unknownItem {
                // A direct missing-record response is durable absence evidence,
                // not merely a stale cleanup plan. Retained local payloads must
                // never make this snapshot eligible as a survivor again.
                let bootstrapRecordName = mode.bootstrapName
                try await store.update {
                    _ = $0.observeRemoteDeletions(
                        [survivorID], bootstrapRecordName: bootstrapRecordName
                    )
                }
            }
            verifiedCount += 1
            await reportCleanup(.init(
                stage: .survivorVerification, completedCount: verifiedCount,
                totalCount: survivorIDs.count
            ))
        }
        await reportCleanup(.init(
            stage: .deletion, completedCount: 0, totalCount: plans.count
        ))
        // Verify another remotely stored snapshot covers any newly discovered
        // absence. An unresolved deletion stops this pass before any DELETE.
        try await resolveRemoteSnapshotDeletions()
        // Recheck the current durable state after throttling and all survivor
        // reads, then dispatch one bounded batch without another suspension.
        let deletion = try await cloudRequest(
            labLabel: "snapshotCleanup.deleteVictims"
        ) {
            try Task.checkCancellation()
            let latest = await store.snapshot()
            try latest.validateRemoteDeletions()
            var admitted: [CloudKitSnapshotCleanupPlan] = []
            for plan in plans {
                guard let proof = proofs[plan.victimID],
                      confirmedSurvivors[plan.survivorID] == proof.survivor,
                      latest.snapshotCleanupRecords(
                        for: plan, reusing: proof
                      ) != nil else { continue }
                guard proof.victim.notebookID == notebookID,
                      proof.survivor.notebookID == notebookID,
                      plan.victimID != mode.bootstrapName,
                      plan.survivorID != mode.bootstrapName else {
                    throw SyncError.identityConflict
                }
                admitted.append(plan)
            }
            try assertActive()
            if let delegateFailure { throw delegateFailure }
            let ids = admitted.map {
                CKRecord.ID(recordName: $0.victimID, zoneID: zoneID)
            }
            if ids.isEmpty {
                return (admitted, [CKRecord.ID: Result<Void, Error>]())
            }
            let results = try await database.modifyRecords(
                saving: [], deleting: ids,
                savePolicy: .ifServerRecordUnchanged, atomically: false
            ).deleteResults
            return (admitted, results)
        }
        let (admitted, results) = deletion
        let admittedIDs = Set(admitted.map(\.victimID))
        var completed: [CloudKitSnapshotCleanupPlan] = []
        var failures: [any Error] = []
        var report = SyncSnapshotCleanupReport()
        for plan in admitted {
            let id = CKRecord.ID(recordName: plan.victimID, zoneID: zoneID)
            guard let result = results[id] else {
                failures.append(CloudKitSyncTransportError.uploadNotAcknowledged)
                continue
            }
            switch result {
            case .success:
                completed.append(plan)
                report.deletedSnapshotCount += 1
                report.deletedCompressedPayloadBytes +=
                    proofs[plan.victimID]!.victim.snapshot.data.count
            case .failure(let error as CKError) where error.code == .unknownItem:
                completed.append(plan)
            case .failure(let error):
                failures.append(error)
            }
        }
        // Persist every successful result before observing failures/retry waits.
        try await store.update { state in
            for plan in completed { state.completeSnapshotCleanup(plan) }
            for plan in plans where !admittedIDs.contains(plan.victimID) {
                state.dropSnapshotCleanup(plan)
            }
        }
        await reportCleanup(.init(
            stage: .deletion, completedCount: completed.count,
            totalCount: admitted.count,
            confirmedDeletionCount: report.deletedSnapshotCount
        ))
        await diagnose("snapshot_cleanup_work_end", counts: [
            "admitted": admitted.count, "resolved": completed.count,
            "deleted": report.deletedSnapshotCount,
            "rejected": plans.count - admitted.count,
            "failures": failures.count
        ])
        for error in failures { await observeRetryAfter(error) }
        if let failure = failures.first { throw failure }
        try Task.checkCancellation()
        try await store.update {
            $0.lastSuccessfulSnapshotCleanupAt = Date()
            $0.lastSnapshotCleanupInboxCount = initial.inboxPositionCount
        }
        return report
    }

    /// Older state cannot distinguish the bootstrap digest from a snapshot
    /// record name. Backfill it from the authoritative reserved record before
    /// cleanup or retirement checks; accepting that exact payload also clears
    /// only its false digest-absence evidence, leaving real deletions intact.
    private func ensureCanonicalSnapshotIdentity(notebookID: UUID? = nil) async throws {
        guard mode == .notebook,
              await store.snapshot().canonicalSnapshotID == nil else { return }
        await reportReceiveActivity(.waitingForCloud)
        try await verifyAccount()
        try await ensureZone()
        let id = CKRecord.ID(recordName: mode.bootstrapName, zoneID: zoneID)
        let cloudRecord: CKRecord
        do {
            cloudRecord = try await cloudRequest(labLabel: "bootstrap.backfillIdentity") {
                try await database.record(for: id)
            }
        } catch let error as CKError where error.code == .unknownItem {
            let bootstrapName = mode.bootstrapName
            try await store.update {
                _ = $0.observeRemoteDeletions(
                    [bootstrapName], bootstrapRecordName: bootstrapName
                )
            }
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        let canonical = try codec.decodeBootstrap(
            cloudRecord, using: &bootstrapValidationCache
        )
        if let notebookID, canonical.record.notebookID != notebookID {
            throw SyncError.identityConflict
        }
        try await store.update { try $0.appendToInbox(canonical) }
        await reportReceiveActivity(.checkingHistory)
    }

    public func setCleanupProgressHandler(
        _ handler: (@Sendable (SyncCleanupProgress) async -> Void)?
    ) async {
        cleanupProgressHandler = handler
    }

    public func setDiagnosticsHandler(
        _ handler: (@Sendable (String, [String: Int]) async -> Void)?
    ) async {
        diagnosticsHandler = handler
    }

    public func setReceiveActivityHandler(
        _ handler: SyncReceiveActivityHandler?
    ) async {
        receiveActivityHandler = handler
    }

    private func reportReceiveActivity(_ activity: SyncReceiveActivity) async {
        await receiveActivityHandler?(activity)
    }

    private func reportCleanup(_ progress: SyncCleanupProgress) async {
        await cleanupProgressHandler?(progress)
    }

    private func diagnose(
        _ event: String, counts: [String: Int] = [:]
    ) async {
        await diagnosticsHandler?(event, counts)
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now).components
        return max(0, Int(Double(duration.seconds) * 1_000
            + Double(duration.attoseconds) / 1_000_000_000_000_000))
    }

    public func retryNotBefore() async -> Date? {
        retryThrottle.notBefore
    }

    /// Checks saved records that an earlier build validated against this
    /// build's rules. Opening leaves this out so sync can start at once, and
    /// each record is still validated when it is applied or sent. Runs at the
    /// caller's priority. A record that fails halts this transport, and the
    /// next one sets the saved state aside as damaged when it opens.
    public func verifySavedRecords() async throws {
        guard !isRetired else { return }
        let checked: Int
        do {
            checked = try await store.verifyRecords()
        } catch let failure as CloudKitSavedRecordsFailedVerification {
            latchFailure(failure)
            await diagnose("saved_records_check_failed")
            throw failure
        }
        if checked > 0 { await diagnose("saved_records_check_end", counts: ["records": checked]) }
    }

    public func haltStatus() async -> SyncHaltStatus? {
        if let failure = store.writeHealth.failure { latchFailure(failure) }
        if let failure = store.savedRecordsCheck.failure { latchFailure(failure) }
        if let delegateFailure {
            return SyncHaltStatus(cloudKitError: delegateFailure)
        }
        if isRetired {
            return SyncHaltStatus(
                reason: .retired,
                underlyingError: CloudKitRetiredTransportError(),
                isRecoverable: false
            )
        }
        let hasUnexpectedDeletion = await store.snapshot().hasUnexpectedDeletion
        if let failure = store.writeHealth.failure { latchFailure(failure) }
        if let delegateFailure {
            return SyncHaltStatus(cloudKitError: delegateFailure)
        }
        if hasUnexpectedDeletion {
            return SyncHaltStatus(
                cloudKitError: CloudKitSyncTransportError.unexpectedDeletion
            )
        }
        return nil
    }

    public func lastFailure() -> (any Error)? {
        lastReportedFailure
    }

    /// The durable write fence is installed before a new instance may open
    /// this state directory. Cancellation is advisory: CK may still deliver
    /// callbacks, all of which are ignored by this retired instance.
    public func retire() async {
        exchangeActive = false
        exchangeAccountVerified = false
        exchangeNotebookGate = nil
        guard !isRetired else {
            await store.retire()
            return
        }
        let oldEngine = engine
        retiredEngineID = oldEngine.map(ObjectIdentifier.init)
        isRetired = true
        await store.retire()
        engine = nil
        activityChannel.finish()
        let waiters = publishWaiters
        publishWaiters.removeAll()
        publishInProgress = false
        for waiter in waiters { waiter.resume() }
        if let oldEngine {
            Task.detached { await oldEngine.cancelOperations() }
        }
    }

    private func acquirePublishLease() async {
        if !publishInProgress {
            publishInProgress = true
            return
        }
        let started = ContinuousClock.now
        // Log after entering the queue so telemetry cannot change lease order.
        await withCheckedContinuation { continuation in
            publishWaiters.append(continuation)
        }
        await diagnose("publish_lease_wait_end", counts: [
            "wait_ms": elapsedMilliseconds(since: started),
            "remaining_waiters": publishWaiters.count
        ])
    }

    private func releasePublishLease() {
        guard !publishWaiters.isEmpty else {
            publishInProgress = false
            return
        }
        publishWaiters.removeFirst().resume()
    }

    /// The same check as for notes, asked anew each time: file transfers
    /// run beside an exchange, whose result is cached for its own requests.
    func verifyAccountForAttachments() async throws {
        try await verifyAccount(reusingExchangeCheck: false)
    }

    private func verifyAccount(reusingExchangeCheck: Bool = true) async throws {
        try assertActive()
        if reusingExchangeCheck && exchangeActive && exchangeAccountVerified { return }
        let status = try await cloudRequest(labLabel: "verifyAccount.accountStatus") {
            try await account.accountStatus()
        }
        switch status {
        case .available:
            break
        case .noAccount:
            // Halts like an account change, so signing in again needs the
            // same account check, but shows as signed out.
            latchFailure(CloudKitSyncTransportError.signedOut)
            throw CloudKitSyncTransportError.signedOut
        default:
            throw CloudKitSyncTransportError.accountUnavailable
        }
        let currentUser = try await cloudRequest(labLabel: "verifyAccount.userRecordID") {
            try await account.userRecordID()
        }
        guard currentUser == expectedUserRecordID else {
            latchFailure(SyncError.scopeChanged)
            throw SyncError.scopeChanged
        }
        if exchangeActive { exchangeAccountVerified = true }
    }

    private func cloudRequest<T>(
        labLabel: String = "other",
        _ operation: () async throws -> T
    ) async throws -> T {
        #if DEBUG
        let started = labRequestTimingSamples == nil ? nil : ContinuousClock.now
        defer {
            if let started, labRequestTimingSamples != nil {
                let duration = started.duration(to: .now).components
                let milliseconds = Double(duration.seconds) * 1_000
                    + Double(duration.attoseconds) / 1_000_000_000_000_000
                labRequestTimingSamples?[labLabel, default: []].append(
                    milliseconds
                )
            }
        }
        #endif
        try assertActive()
        if let delegateFailure { throw delegateFailure }
        let cooldownStart = ContinuousClock.now
        let remainingCooldown = retryThrottle.remaining(at: Date())
        if let remainingCooldown, remainingCooldown > 0 {
            await diagnose("cooldown_wait_start:" + labLabel, counts: [
                "remaining_ms": Int(min(
                    remainingCooldown * 1_000, Double(Int.max / 2)
                ))
            ])
            try assertActive()
            if let delegateFailure { throw delegateFailure }
        }
        try await waitForRetryWindow()
        if let remainingCooldown, remainingCooldown > 0 {
            await diagnose("cooldown_wait_end:" + labLabel, counts: [
                "wait_ms": elapsedMilliseconds(since: cooldownStart)
            ])
        }
        await diagnose("request_start:" + labLabel, counts: [
            "cooldown_ms": elapsedMilliseconds(since: cooldownStart)
        ])
        // Telemetry can suspend while another event extends the cooldown.
        // Keep this final wait adjacent to dispatch, without another callback.
        try await waitForRetryWindow()
        let totalCooldownMilliseconds = elapsedMilliseconds(since: cooldownStart)
        // Actor state can change while a cooldown suspends this request.
        try assertActive()
        if let delegateFailure { throw delegateFailure }
        let operationStart = ContinuousClock.now
        do {
            let result = try await operation()
            try assertActive()
            if let delegateFailure { throw delegateFailure }
            await diagnose("request_end:" + labLabel, counts: [
                "operation_ms": elapsedMilliseconds(since: operationStart),
                "cooldown_ms": totalCooldownMilliseconds
            ])
            try assertActive()
            if let delegateFailure { throw delegateFailure }
            return result
        } catch {
            await diagnose("request_error:" + labLabel, counts: [
                "operation_ms": elapsedMilliseconds(since: operationStart),
                "cooldown_ms": totalCooldownMilliseconds,
                "error_code": (error as NSError).code
            ])
            try assertActive()
            if let delegateFailure { throw delegateFailure }
            await observeRetryAfter(error)
            throw error
        }
    }

    private func waitForRetryWindow() async throws {
        while let remaining = retryThrottle.remaining(at: Date()) {
            try await Task.sleep(for: .seconds(remaining))
        }
        try availabilityCooldown.completeIfElapsed()
        retryThrottle = availabilityCooldown.throttle
    }

    private func observeRetryAfter(_ error: Error) async {
        guard !isRetired else { return }
        let delay = CloudKitRetryMetadata.seconds(in: error)
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        guard retryThrottle.observe(
            retryAfter: delay, now: now, uptime: uptime
        ) else {
            return
        }
        let deadline = retryThrottle.deadline(at: now, uptime: uptime)
        do {
            do {
                try availabilityCooldown.merge(
                    retryAfter: delay, now: now, uptime: uptime
                )
            } catch {
                throw CloudKitStateWriteFailure(underlyingError: error)
            }
            try await store.update { $0.retryNotBefore = deadline }
        } catch {
            // Do not continue advancing CKSyncEngine state if the cooldown
            // cannot be made durable for a restart.
            latchFailure(error)
        }
    }

    private func assertHealthy() async throws {
        try assertActive()
        if let delegateFailure { throw delegateFailure }
        let hasUnexpectedDeletion = await store.snapshot().hasUnexpectedDeletion
        try assertActive()
        if let delegateFailure { throw delegateFailure }
        guard !hasUnexpectedDeletion else {
            let error = CloudKitSyncTransportError.unexpectedDeletion
            latchFailure(error)
            throw error
        }
    }

    private func assertWritable() throws {
        guard !readOnlyRecovery else {
            throw SyncError.unavailable(String(localized: "Recovery cannot publish or delete cloud data."))
        }
    }

    private func assertActive() throws {
        guard !isRetired else { throw CloudKitRetiredTransportError() }
        if let failure = store.writeHealth.failure {
            latchFailure(failure)
            throw failure
        }
        if let failure = store.savedRecordsCheck.failure {
            latchFailure(failure)
            throw failure
        }
    }

    private func latchFailure(_ error: any Error) {
        exchangeActive = false
        exchangeAccountVerified = false
        exchangeNotebookGate = nil
        // Account transitions replace other failures, and a sign-out never
        // hides a switch to another account.
        if error as? SyncError == .scopeChanged
            || (error as? CloudKitSyncTransportError == .signedOut
                && delegateFailure as? SyncError != .scopeChanged) {
            delegateFailure = error
        } else if error is CloudKitSavedRecordsFailedVerification,
                  delegateFailure is CloudKitRetiredTransportError {
            // The store retired itself because of this failure.
            delegateFailure = error
        } else if delegateFailure == nil {
            delegateFailure = error
        } else {
            return
        }
        lastReportedFailure = error
        if let engine {
            Task.detached { await engine.cancelOperations() }
        }
    }

    public var canRestorePurgedZone: Bool {
        get async {
            let state = await store.snapshot()
            return !isRetired && mode == .notebook && state.hasUnexpectedDeletion
                && state.remoteDeletionHaltReason == .zonePurged
                && (delegateFailure == nil || delegateFailure as? CloudKitSyncTransportError == .unexpectedDeletion)
        }
    }

    // Normal requests are fenced by the deletion halt. These read-only
    // checks are the only exception, after explicit user confirmation.
    func authorizeRestore(notebookID: UUID) async throws {
        try assertWritable()
        try assertActive()
        guard await canRestorePurgedZone else { throw SyncError.identityConflict }
        do {
            try await waitForRetryWindow()
            guard try await account.userRecordID() == expectedUserRecordID else {
                throw SyncError.scopeChanged
            }
            let zones = try await database.recordZones(for: [zoneID])
            guard let zone = zones[zoneID] else {
                throw CloudKitSyncTransportError.invalidRemoteRecord
            }
            do {
                _ = try zone.get()
                throw SyncError.unavailable(
                    String(localized: "The iCloud notebook may already have been restored. No notes were uploaded.")
                )
            } catch let error as CKError where error.missingZone || error.code == .unknownItem {
                // Only a missing zone permits this device to seed it again.
            }
            guard try await account.userRecordID() == expectedUserRecordID,
                  await canRestorePurgedZone else { throw SyncError.scopeChanged }
        } catch {
            await observeRetryAfter(error)
            throw error
        }
        try await store.resetPurgedZone(notebookID: notebookID)
        await retire()
        // The store hop can admit a last account notification before retirement.
        if let delegateFailure,
           delegateFailure as? CloudKitSyncTransportError != .unexpectedDeletion {
            throw delegateFailure
        }
    }

    // A new engine can report a deletion older than its first bootstrap.
    // Once joined, only a live read of the very same seed can disprove it.
    private func isPreJoinDeletion() async -> Bool {
        let saved = await store.snapshot()
        if saved.canCreateZone { return true }
        guard joiningOnFirstFetch, let seed = saved.canonicalSnapshotID else { return false }
        let id = CKRecord.ID(recordName: mode.bootstrapName, zoneID: zoneID)
        do {
            let current = try await cloudRequest(labLabel: "verifyInitialDeletion") {
                try await database.record(for: id)
            }
            return try codec.decodeBootstrap(current, using: &bootstrapValidationCache).record.id == seed
        } catch {
            return false
        }
    }

    private func haltForDeletedZone(purged: Bool = false) async throws {
        unexpectedDeletionObserved = true
        latchFailure(CloudKitSyncTransportError.unexpectedDeletion)
        try await store.update {
            $0.hasUnexpectedDeletion = true
            if $0.remoteDeletionHaltReason == nil || $0.remoteDeletionHaltReason == .zoneDeleted {
                $0.remoteDeletionHaltReason = purged ? .zonePurged : .zoneDeleted
            }
        }
        lastReportedFailure = CloudKitSyncTransportError.unexpectedDeletion
    }

    private func ensureZone(after code: CKError.Code? = nil) async throws {
        let result = try await cloudRequest(labLabel: "ensureZone.recordZones") {
            try await database.recordZones(for: [zoneID])
        }
        guard let zoneResult = result[zoneID] else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        let purged: Bool
        switch zoneResult {
        case .success:
            return
        case let .failure(error):
            purged = code == .userDeletedZone || (error as? CKError)?.code == .userDeletedZone
            await observeRetryAfter(error)
            guard let cloudError = error as? CKError,
                  cloudError.code == .unknownItem
                    || cloudError.missingZone else {
                throw error
            }
        }
        // Only a first join may create the zone. Once this device has joined,
        // a missing zone means the cloud data was deleted; re-creating it
        // would silently re-seed iCloud before anyone decided to.
        let joined = await store.snapshot()
        guard joined.canCreateZone else {
            try await haltForDeletedZone(purged: purged)
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        try assertWritable()
        let saved = try await cloudRequest(labLabel: "ensureZone.createZone") {
            try await database.modifyRecordZones(
                saving: [CKRecordZone(zoneID: zoneID)], deleting: []
            )
        }.saveResults[zoneID]
        guard let saved else {
            throw CloudKitSyncTransportError.invalidRemoteRecord
        }
        do {
            _ = try saved.get()
        } catch {
            await observeRetryAfter(error)
            throw error
        }
    }

    private func makeCloudRecord(
        _ value: SyncRecord, id: CKRecord.ID, assetURL: URL
    ) throws -> CKRecord {
        try codec.encode(value, id: id, assetURL: assetURL)
    }

    private func decode(_ record: CKRecord) throws -> SyncRecord {
        try codec.decode(record)
    }

    private func currentNotebookGate() async throws ->
        CloudKitNotebookFormatGate {
        if exchangeActive, let gate = exchangeNotebookGate { return gate }
        let id = CKRecord.ID(
            recordName: mode.bootstrapName, zoneID: zoneID
        )
        let record: CKRecord
        do {
            record = try await cloudRequest(
                labLabel: "format.readCanonical"
            ) { try await database.record(for: id) }
        } catch let error as CKError where
            error.code == .unknownItem || error.missingZone {
            try await haltForDeletedZone(purged: error.code == .userDeletedZone)
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        do {
            let gate = try CloudKitNotebookFormatGate.read(record)
            try gate.requireSupported()
            if exchangeActive { exchangeNotebookGate = gate }
            return gate
        } catch {
            latchFailure(error)
            throw error
        }
    }

    /// Fetches the live canonical record for each notebook publication. Its
    /// server change tag is submitted with the snapshots in one atomic zone
    /// batch, so a competing format migration invalidates this publication.
    private func fencedNotebookBatch(
        _ records: [CKRecord], outbox: [String: SyncRecord]
    ) async throws -> CKSyncEngine.RecordZoneChangeBatch {
        let canonicalID = CKRecord.ID(
            recordName: mode.bootstrapName, zoneID: zoneID
        )
        try await verifyAccount()
        let canonical: CKRecord
        do {
            canonical = try await cloudRequest(
                labLabel: "publication.readCanonical"
            ) {
                try await database.record(for: canonicalID)
            }
        } catch let error as CKError where
            error.code == .unknownItem || error.missingZone {
            try await haltForDeletedZone(purged: error.code == .userDeletedZone)
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        let gate = try CloudKitNotebookFormatGate.read(canonical)
        try gate.requireSupported()
        // Retain the seed CKAsset before CloudKit reclaims its temporary URL.
        let seed = try codec.decode(canonical)
        let seedURL = try assetStaging.retain(seed)
        do {
            canonical["document"] = CKAsset(fileURL: seedURL)
            let candidate = try records.compactMap { cloud ->
                (version: UInt64, id: String)? in
                guard let value = outbox[cloud.recordID.recordName],
                      value.kind == .catalog else { return nil }
                return (try NotebookSyncFormat.version(of: value), value.id)
            }.max { $0.version < $1.version }
            // Change records need a format that every reader of this zone
            // understands, raised by an earlier publication.
            if records.contains(where: { outbox[$0.recordID.recordName]?.isChanges == true }),
               gate.minimumReaderVersion < 3 {
                throw SyncError.invalidRecord
            }
            try gate.publish(
                on: canonical,
                catalogVersion: candidate?.version,
                snapshotID: candidate?.id
            )
            try await verifyAccount()
            engineAssetLeases[canonicalID.recordName, default: []]
                .append(seedURL)
            return CKSyncEngine.RecordZoneChangeBatch(
                recordsToSave: records + [canonical],
                recordIDsToDelete: [], atomicByZone: true
            )
        } catch {
            assetStaging.release(seedURL, uploadCompleted: true)
            throw error
        }
    }

    private func deleteBatchWithFence(
        _ ids: [CKRecord.ID]
    ) async throws -> Set<String> {
        var remaining = ids
        var completed = Set<String>()
        for _ in 0..<3 {
            guard !remaining.isEmpty else { return completed }
            let control = try await fencedNotebookBatch([], outbox: [:])
            defer {
                releaseEngineAssetLease(
                    for: mode.bootstrapName, uploadCompleted: true
                )
            }
            let results = try await cloudRequest(
                labLabel: "purge.atomicDelete"
            ) {
                try await database.modifyRecords(
                    saving: control.recordsToSave,
                    deleting: remaining,
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: true
                )
            }
            let canonicalID = control.recordsToSave[0].recordID
            if case let .failure(error)? =
                results.saveResults[canonicalID] {
                if let cloud = error as? CKError,
                   cloud.code == .serverRecordChanged,
                   let server = cloud.serverRecord {
                    do {
                        try CloudKitNotebookFormatGate.read(server)
                            .requireSupported()
                    } catch {
                        latchFailure(error)
                        throw error
                    }
                } else if let cloud = error as? CKError,
                          cloud.code == .batchRequestFailed {
                    // An already-deleted record can fail the atomic batch.
                    // Inspect the deletion results and retry the rest.
                } else {
                    throw error
                }
            }
            var retry: [CKRecord.ID] = []
            var firstFailure: Error?
            for id in remaining {
                switch results.deleteResults[id] {
                case .success(_)? :
                    completed.insert(id.recordName)
                case .failure(let error as CKError)?
                    where error.code == .unknownItem:
                    completed.insert(id.recordName)
                case .failure(let error)? :
                    retry.append(id)
                    if let cloud = error as? CKError,
                       cloud.code == .batchRequestFailed {
                        continue
                    }
                    firstFailure = firstFailure ?? error
                case nil:
                    retry.append(id)
                    firstFailure = firstFailure ??
                        CloudKitSyncTransportError.uploadNotAcknowledged
                }
            }
            if let firstFailure { throw firstFailure }
            remaining = retry
        }
        throw CloudKitSyncTransportError.uploadNotAcknowledged
    }

    private func yieldAfterDelegateReturns(
        _ activities: [SyncActivity]
    ) {
        guard !activities.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            activityChannel.yield(activities)
        }
    }

    private func outgoingRecords(
        pending: [CKSyncEngine.PendingRecordZoneChange],
        outbox: [String: SyncRecord]
    ) throws -> [String: SyncRecord] {
        try assertActive()
        if let delegateFailure { throw delegateFailure }
        guard !unexpectedDeletionObserved else {
            throw CloudKitSyncTransportError.unexpectedDeletion
        }
        let partition = try CloudKitSnapshotSizeLimit.partitionPendingSaves(
            pending, outbox: outbox, zoneID: zoneID
        )
        if !partition.rejected.isEmpty {
            // Recheck every batch: CK may restore a save request after startup.
            // Retire only the request, keeping its unique durable history.
            engine.remove(pendingRecordZoneChanges: partition.rejected)
            if case let .saveRecord(id) = partition.rejected[0],
               let value = outbox[id.recordName] {
                let error = CloudKitSyncTransportError.snapshotTooLarge(
                    documentID: value.snapshot.noteID, kind: value.kind
                )
                lastReportedFailure = error
                yieldAfterDelegateReturns([.failed(error.localizedDescription)])
            }
        }
        var records: [String: SyncRecord] = [:]
        for change in partition.admitted {
            guard case let .saveRecord(recordID) = change,
                  recordID.zoneID == zoneID,
                  let value = outbox[recordID.recordName] else {
                continue
            }
            records[recordID.recordName] = value
        }
        return records
    }

    /// Stages one record the batch includes. The batch provider cannot
    /// throw, so the first failure is kept and reported once it is built.
    private func stageEngineRecord(
        _ value: SyncRecord, id: CKRecord.ID
    ) -> CKRecord? {
        guard batchStagingFailure == nil else { return nil }
        do {
            let assetURL = try assetStaging.retain(value)
            do {
                let record = try codec.encode(value, id: id, assetURL: assetURL)
                engineAssetLeases[id.recordName, default: []].append(assetURL)
                return record
            } catch {
                assetStaging.release(assetURL, uploadCompleted: false)
                throw error
            }
        } catch {
            batchStagingFailure = error
            return nil
        }
    }

    private func releaseEngineAssetLease(
        for id: String,
        uploadCompleted: Bool
    ) {
        guard var leases = engineAssetLeases[id], !leases.isEmpty else {
            return
        }
        let assetURL = leases.removeFirst()
        engineAssetLeases[id] = leases.isEmpty ? nil : leases
        assetStaging.release(
            assetURL,
            uploadCompleted: uploadCompleted
        )
    }
}

@available(macOS 14.0, iOS 17.0, *)
extension CloudKitSyncTransport: CKSyncEngineDelegate {
    /// Automatic engine requests otherwise include every zone in the
    /// database: the attachments zone, whose assets would all download
    /// with the notes, and in Development other runs' lab zones.
    public func syncEngine(
        _ syncEngine: CKSyncEngine,
        fetchChangesOptions context: CKSyncEngine.FetchChangesContext
    ) async -> CKSyncEngine.FetchChangesOptions {
        Self.fetchOptions(context.options, zoneID: zoneID)
    }

    static func fetchOptions(
        _ original: CKSyncEngine.FetchChangesOptions, zoneID: CKRecordZone.ID
    ) -> CKSyncEngine.FetchChangesOptions {
        var options = original
        options.scope = .zoneIDs([zoneID])
        return options
    }

    public func handleEvent(
        _ event: CKSyncEngine.Event, syncEngine: CKSyncEngine
    ) async {
        await handle(CloudKitEngineEvent(event), from: syncEngine)
    }

    public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter {
            context.options.scope.contains($0)
        }
        return await nextRecordZoneChangeBatch(
            pending: pending, from: syncEngine
        )
    }
}

extension CloudKitSyncTransport {
    func handle(
        _ event: CloudKitEngineEvent,
        from syncEngine: any CloudKitSyncEngineClient
    ) async {
        if isRetired {
            if retiredEngineID == ObjectIdentifier(syncEngine),
               let sent = event.sentRecordIDs {
                // CK may report a completed operation after cancellation.
                // Its asset paths belong only to this transport generation.
                for id in sent.saved + sent.failed {
                    releaseEngineAssetLease(for: id, uploadCompleted: true)
                }
            }
            return
        }
        guard syncEngine === engine else { return }
        if delegateFailure != nil {
            if case .accountChange = event {
                // Account transitions remain authoritative after a storage
                // failure and may make reconstruction unsafe.
            } else if case let .fetchedDatabaseChanges(deleted, purged) = event,
                      deleted.contains(zoneID), purged.contains(zoneID),
                      delegateFailure as? CloudKitSyncTransportError == .unexpectedDeletion {
                // The first missing-zone read may have paused sync before
                // the engine could explain why the zone disappeared.
                do {
                    let upgraded = try await store.update { state in
                        guard state.remoteDeletionHaltReason == .zoneDeleted else { return false }
                        state.remoteDeletionHaltReason = .zonePurged
                        return true
                    }
                    if upgraded {
                        yieldAfterDelegateReturns([.failed(
                            CloudKitSyncTransportError.unexpectedDeletion.localizedDescription
                        )])
                    }
                } catch { latchFailure(error) }
                return
            } else if case .sentRecordZoneChanges = event,
                  delegateFailure as? SyncError != .scopeChanged,
                  await eventCommitter.failure == nil,
                  !(await store.snapshot().hasUnexpectedDeletion),
                  delegateFailure as? CloudKitSyncTransportError != .signedOut,
                  !isRetired, syncEngine === engine {
                // An upload completed before the failure may still be
                // acknowledged if the committer remains healthy.
            } else {
                if let sent = event.sentRecordIDs {
                    for id in sent.saved + sent.failed {
                        releaseEngineAssetLease(
                            for: id, uploadCompleted: true
                        )
                    }
                }
                return
            }
        }
        var activities: [SyncActivity] = []
        defer { yieldAfterDelegateReturns(activities) }
        do {
            switch event {
            case let .stateUpdate(update):
                guard delegateFailure == nil else { return }
                let data = try update.get()
                try await eventCommitter.commitEngineState(data)
            case let .fetchedRecordZoneChanges(modifications, deletions):
                let committed = try await commitFetchedChanges(
                    modifications, deletions: deletions,
                    event: "engine_fetched"
                )
                activityTracker.recordFetch(
                    // A skipped record still starts an exchange, which
                    // checks whether an update is required.
                    recordCount: committed.recordCount + committed.unreadableCount,
                    deletionCount: committed.deletionCount
                )
            case let .sentRecordZoneChanges(savedCloudRecords, failedSaves):
                let savedIDs = Set(savedCloudRecords.map {
                    $0.recordID.recordName
                })
                let failedIDs = Set(failedSaves.map {
                    $0.record.recordID.recordName
                })
                var durablyCommittedIDs = Set<String>()
                if mode == .notebook,
                   savedIDs.contains(mode.bootstrapName) {
                    durablyCommittedIDs.insert(mode.bootstrapName)
                }
                defer {
                    for id in savedIDs {
                        releaseEngineAssetLease(
                            for: id,
                            uploadCompleted: id == mode.bootstrapName
                                || isRetired
                                || delegateFailure != nil
                                || durablyCommittedIDs.contains(id)
                        )
                    }
                    for id in failedIDs {
                        releaseEngineAssetLease(
                            for: id,
                            uploadCompleted: id == mode.bootstrapName
                                || isRetired
                                || delegateFailure != nil
                                || durablyCommittedIDs.contains(id)
                        )
                    }
                }
                if mode == .notebook, savedCloudRecords.isEmpty,
                   let control = failedSaves.first(where: {
                       $0.record.recordID.zoneID == zoneID &&
                       $0.record.recordID.recordName == mode.bootstrapName
                   }),
                   control.error.code == .serverRecordChanged,
                   let server = control.error.serverRecord,
                   failedSaves.allSatisfy({ failure in
                       failure.record.recordID.zoneID == zoneID &&
                       (failure.record.recordID == control.record.recordID
                            || failure.error.code == .batchRequestFailed)
                   }) {
                    try CloudKitNotebookFormatGate.read(server).requireSupported()
                    for failure in failedSaves {
                        await observeRetryAfter(failure.error)
                        syncEngine.add(pendingRecordZoneChanges: [
                            .saveRecord(failure.record.recordID)
                        ])
                    }
                    compatiblePublicationRolledBack = true
                    publicationNeedsAnotherExchange = true
                    break
                }
                let savedRecords = try savedCloudRecords.filter { record in
                    mode != .notebook ||
                        record.recordID.recordName != mode.bootstrapName
                }.map { record in
                    let id = record.recordID.recordName
                    let saved = try decode(record)
                    guard saved.id == id else {
                        throw CloudKitSyncTransportError.invalidRemoteRecord
                    }
                    return CloudKitAcknowledgedRecord(
                        id: id,
                        record: saved
                    )
                }
                if !savedRecords.isEmpty {
                    let committedCount = try await eventCommitter.commitSent(
                        savedRecords
                    )
                    durablyCommittedIDs.formUnion(savedRecords.map(\.id))
                    acknowledgedIDs.formUnion(
                        Set(savedRecords.map(\.id))
                            .intersection(awaitedUploadIDs)
                    )
                    assetStaging.discardAcknowledgedAssets(
                        recordIDs: Set(savedRecords.map(\.id))
                    )
                    activityTracker.recordAcknowledgements(
                        committedCount
                    )
                }
                if mode == .notebook,
                   savedIDs.contains(mode.bootstrapName),
                   !(await store.snapshot().outbox.isEmpty) {
                    syncEngine.add(pendingRecordZoneChanges: [
                        .saveRecord(CKRecord.ID(
                            recordName: mode.bootstrapName, zoneID: zoneID
                        ))
                    ])
                }
                if !failedSaves.isEmpty {
                    publicationNeedsAnotherExchange = false
                }
                for failure in failedSaves {
                    await observeRetryAfter(failure.error)
                    if let delegateFailure { throw delegateFailure }
                    let id = failure.record.recordID.recordName
                    if mode == .notebook && id == mode.bootstrapName {
                        if failure.error.code == .serverRecordChanged,
                           let server = failure.error.serverRecord {
                            let gate = try CloudKitNotebookFormatGate
                                .read(server)
                            try gate.requireSupported()
                            // An ordinary competing publication is benign.
                            // Keep the durable outbox for a fresh CAS batch.
                            syncEngine.add(pendingRecordZoneChanges: [
                                .saveRecord(failure.record.recordID)
                            ])
                            for other in failedSaves where
                                other.record.recordID.recordName != id {
                                syncEngine.add(pendingRecordZoneChanges: [
                                    .saveRecord(other.record.recordID)
                                ])
                            }
                        } else if failure.error.missingZone {
                            try await haltForDeletedZone(purged: failure.error.code == .userDeletedZone)
                        } else {
                            lastReportedFailure = failure.error
                        }
                        continue
                    }
                    if failure.error.code == .serverRecordChanged {
                        do {
                            // CloudKit attaches the conflicting record; never
                            // make a request from inside an engine callback.
                            guard let server = failure.error.serverRecord else {
                                throw CloudKitSyncTransportError
                                    .invalidRemoteRecord
                            }
                            let value = try decode(server)
                            guard value.id == id else {
                                throw CloudKitSyncTransportError
                                    .invalidRemoteRecord
                            }
                            let committed = try await store.update { state in
                                let pending = state.outbox.removeValue(
                                    forKey: id
                                )
                                let changed = try state.appendToInboxIfChanged(
                                    pending ?? value
                                )
                                return pending != nil || changed
                            }
                            durablyCommittedIDs.insert(id)
                            syncEngine.remove(
                                pendingRecordZoneChanges: [
                                    .saveRecord(failure.record.recordID)
                                ]
                            )
                            if awaitedUploadIDs.contains(id) {
                                acknowledgedIDs.insert(id)
                            }
                            assetStaging.discardAcknowledgedAssets(
                                recordIDs: [id]
                            )
                            if committed {
                                activityTracker.recordAcknowledgements(1)
                            }
                        } catch {
                            lastReportedFailure = error
                            if awaitedUploadIDs.contains(id) {
                                failedUploads[id] = error
                            }
                            activities.append(.failed(
                                error.localizedDescription
                            ))
                        }
                    } else if failure.error.missingZone {
                        // Uploads only follow a join, so the zone was
                        // deleted remotely. Never re-create it here.
                        try await haltForDeletedZone(purged: failure.error.code == .userDeletedZone)
                        if awaitedUploadIDs.contains(id) {
                            failedUploads[id] =
                                CloudKitSyncTransportError.unexpectedDeletion
                        }
                        activities.append(.failed(
                            CloudKitSyncTransportError.unexpectedDeletion
                                .localizedDescription
                        ))
                    } else {
                        let error = CloudKitSyncTransportError
                            .uploadFailed(code: failure.error.code.rawValue)
                        if awaitedUploadIDs.contains(id) {
                            failedUploads[id] = error
                        }
                        lastReportedFailure = failure.error
                        activities.append(.failed(
                            error.localizedDescription
                        ))
                    }
                }
            case let .accountChange(change):
                exchangeActive = false
                exchangeAccountVerified = false
                exchangeNotebookGate = nil
                switch change {
                case let .signIn(currentUser)
                    where currentUser == expectedUserRecordID:
                    break
                case .signOut:
                    latchFailure(CloudKitSyncTransportError.signedOut)
                case .signIn, .switchAccounts:
                    latchFailure(SyncError.scopeChanged)
                }
                activities.append(.accountChanged)
            case let .fetchedDatabaseChanges(deletedZoneIDs, purged):
                if deletedZoneIDs.contains(zoneID), !(await isPreJoinDeletion()) {
                    try await haltForDeletedZone(purged: purged.contains(zoneID))
                    activities.append(.failed(
                        CloudKitSyncTransportError.unexpectedDeletion
                            .localizedDescription
                    ))
                }
            case let .didFetchRecordZoneChanges(completedZoneID, error):
                if completedZoneID == zoneID, let error {
                    await diagnose(
                        "engine_zone_fetch_error:"
                            + NotebookSyncEventLog.errorCode(error)
                    )
                    await observeRetryAfter(error)
                    if let delegateFailure { throw delegateFailure }
                    lastReportedFailure = error
                    activities.append(.failed(error.localizedDescription))
                }
            case let .willFetchChanges(scheduled):
                await diagnose("engine_fetch_start", counts: [
                    "scheduled": scheduled ? 1 : 0
                ])
            case let .didFetchChanges(scheduled):
                joiningOnFirstFetch = false
                await diagnose("engine_fetch_end", counts: [
                    "scheduled": scheduled ? 1 : 0
                ])
                do {
                    // This callback reports durable receipt, not sync success.
                    // Normal fetch/purge confirms retirement coverage after
                    // the engine returns, without nested cloud requests here.
                    try await eventCommitter.finishFetch(
                        allowUnresolvedSnapshots: true
                    )
                    let reason: SyncActivity.Reason =
                        scheduled ? .scheduled : .manual
                    if let activity = activityTracker.finishFetch(
                        reason: reason
                    ) {
                        activities.append(activity)
                    }
                } catch let error as CloudKitSyncTransportError
                    where error == .unexpectedDeletion
                {
                    // A peer's permanent marker may arrive in a later fetch.
                    // Surface this pass without poisoning future delegate work.
                    lastReportedFailure = error
                    activities.append(.failed(error.localizedDescription))
                }
            case let .didSendChanges(scheduled):
                let needsExchange = publicationNeedsAnotherExchange
                publicationNeedsAnotherExchange = false
                if scheduled, needsExchange, awaitedUploadIDs.isEmpty,
                   !readOnlyRecovery,
                   await canOfferOutgoingBatch(syncEngine),
                   !(await store.snapshot().outbox.isEmpty) {
                    activities.append(.publicationPending)
                }
                if let activity = activityTracker.finishSend(
                    wasScheduled: scheduled
                ) {
                    activities.append(activity)
                }
            case .other:
                break
            }
        } catch {
            guard !isRetired else { return }
            latchFailure(error)
            lastReportedFailure = error
            activities.append(.failed(error.localizedDescription))
            if let sent = event.sentRecordIDs {
                for id in sent.saved where awaitedUploadIDs.contains(id) {
                    failedUploads[id] = error
                }
            }
        }
    }

    func nextRecordZoneChangeBatch(
        pending: [CKSyncEngine.PendingRecordZoneChange],
        from syncEngine: any CloudKitSyncEngineClient
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard !readOnlyRecovery else { return nil }
        do {
            if mode == .notebook {
                let canonicalID = CKRecord.ID(
                    recordName: mode.bootstrapName, zoneID: zoneID
                )
                guard pending.contains(where: { change in
                    if case let .saveRecord(id) = change { return id == canonicalID }
                    return false
                }) else {
                    // A scoped engine retry may omit the control record.
                    // Request a new cycle that can offer the complete fence.
                    if !pending.isEmpty {
                        publicationNeedsAnotherExchange = true
                        syncEngine.add(pendingRecordZoneChanges: [
                            .saveRecord(canonicalID)
                        ])
                    }
                    return nil
                }
            }
            let prepared = try await CloudKitOutgoingBatchPreparer.assemble(
                allowed: { await self.canOfferOutgoingBatch(syncEngine) },
                readOutbox: { await self.store.snapshot().outbox },
                stage: { outbox in
                    guard await self.canOfferOutgoingBatch(syncEngine)
                        else { return [:] }
                    return try await self.outgoingRecords(
                        pending: pending,
                        outbox: outbox
                    )
                },
                construct: { (records: [String: SyncRecord]) in
                    // The batch asks only for the records that fit in one
                    // request, so only those are written to disk.
                    await CKSyncEngine.RecordZoneChangeBatch(
                        pendingChanges: pending
                    ) { recordID in
                        guard let value = records[recordID.recordName] else {
                            return nil
                        }
                        return await self.stageEngineRecord(value, id: recordID)
                    }
                },
                leased: { batch in
                    Set(batch.recordsToSave.map { $0.recordID.recordName })
                },
                release: { ids in
                    await self.releaseOutgoingBatchLeases(ids)
                }
            )
            let stagingFailure = batchStagingFailure
            batchStagingFailure = nil
            guard let prepared else {
                if let stagingFailure { throw stagingFailure }
                if mode == .notebook,
                   !pending.contains(where: { change in
                       if case let .saveRecord(id) = change {
                           return id.recordName != mode.bootstrapName
                       }
                       return false
                   }) {
                    syncEngine.remove(pendingRecordZoneChanges: [
                        .saveRecord(CKRecord.ID(
                            recordName: mode.bootstrapName, zoneID: zoneID
                        ))
                    ])
                }
                return nil
            }
            if let stagingFailure {
                releaseOutgoingBatchLeases(prepared.leasedIDs)
                throw stagingFailure
            }
            guard !isRetired, delegateFailure == nil,
                  store.writeHealth.failure == nil,
                  !unexpectedDeletionObserved,
                  syncEngine === engine else {
                releaseOutgoingBatchLeases(prepared.leasedIDs)
                return nil
            }
            guard mode == .notebook,
                  !prepared.batch.recordsToSave.isEmpty else {
                if mode == .notebook {
                    syncEngine.remove(pendingRecordZoneChanges: [
                        .saveRecord(CKRecord.ID(
                            recordName: mode.bootstrapName, zoneID: zoneID
                        ))
                    ])
                }
                return prepared.batch
            }
            do {
                // CKSyncEngine allows at most 250 changes in one batch.
                // Reserve one slot for the canonical control record.
                let snapshots = Array(
                    prepared.batch.recordsToSave.prefix(249)
                )
                let selected = Set(snapshots.map {
                    $0.recordID.recordName
                })
                releaseOutgoingBatchLeases(
                    prepared.leasedIDs.subtracting(selected)
                )
                let batch = try await fencedNotebookBatch(
                    snapshots,
                    outbox: await store.snapshot().outbox
                )
                guard await canOfferOutgoingBatch(syncEngine) else {
                    releaseOutgoingBatchLeases(selected)
                    releaseEngineAssetLease(
                        for: mode.bootstrapName, uploadCompleted: true
                    )
                    return nil
                }
                return batch
            } catch {
                releaseOutgoingBatchLeases(prepared.leasedIDs)
                throw error
            }
        } catch {
            guard !isRetired else { return nil }
            if error is CancellationError { return nil }
            if let cloud = error as? CKError,
               Self.transientCloudCodes.contains(cloud.code) {
                await observeRetryAfter(cloud)
                lastReportedFailure = cloud
                yieldAfterDelegateReturns([
                    .failed(cloud.localizedDescription)
                ])
                return nil
            }
            latchFailure(error)
            lastReportedFailure = error
            yieldAfterDelegateReturns([.failed(error.localizedDescription)])
            return nil
        }
    }

    private func canOfferOutgoingBatch(
        _ syncEngine: any CloudKitSyncEngineClient
    ) async -> Bool
    {
        if let failure = store.writeHealth.failure { latchFailure(failure) }
        guard !isRetired, delegateFailure == nil,
              !unexpectedDeletionObserved,
              syncEngine === engine else { return false }
        let unexpectedDeletion = await store.snapshot().hasUnexpectedDeletion
        if let failure = store.writeHealth.failure { latchFailure(failure) }
        guard !isRetired, delegateFailure == nil,
              !unexpectedDeletionObserved,
              syncEngine === engine else { return false }
        if unexpectedDeletion {
            latchFailure(CloudKitSyncTransportError.unexpectedDeletion)
            return false
        }
        return true
    }

    private static let transientCloudCodes: Set<CKError.Code> = [
        .notAuthenticated, .accountTemporarilyUnavailable,
        .networkFailure, .networkUnavailable, .requestRateLimited,
        .serverResponseLost, .serviceUnavailable, .zoneBusy
    ]

    private func releaseOutgoingBatchLeases(_ ids: Set<String>) {
        for id in ids {
            releaseEngineAssetLease(for: id, uploadCompleted: false)
        }
    }
}
