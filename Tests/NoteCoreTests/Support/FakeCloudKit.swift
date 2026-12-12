import CloudKit
import Foundation

@testable import NoteCore

/// Thrown when a fault simulates the app process dying mid-operation. The
/// caller must discard the transport and reopen it from disk.
struct FakeCloudKitCrash: Error {}

/// An in-process CloudKit private database for one account, shared by all
/// simulated devices. It follows the documented behaviour the transport
/// depends on: saving a new record over an existing one fails with
/// `serverRecordChanged` and carries the server copy, missing zones fail with
/// `zoneNotFound`, and fetches return each record's latest state since a
/// change token.
final class FakeCloudKitServer: @unchecked Sendable, CloudKitAccountClient,
    CloudKitDatabaseClient
{
    enum Fault: Sendable {
        /// Every request fails with `networkUnavailable`.
        case offline
        /// The next save of a matching record fails with this code.
        case failSave(CKError.Code, matching: @Sendable (CKRecord.ID) -> Bool)
        /// The next direct record read fails with `networkFailure`.
        case failDelete(CKError.Code, matching: @Sendable (CKRecord.ID) -> Bool)
        case omitDeleteResult(matching: @Sendable (CKRecord.ID) -> Bool)
        case crashAfterServerDelete
        case failNextRead
        /// The next batched read that asks for this record fails with
        /// `networkFailure`.
        case failBatchRead(containing: String)
        /// The next batched read of this record returns this error for it
        /// alone, as CloudKit reports per-record failures.
        case failBatchRecord(String, CKError)
        /// Fail the next zone result rather than the enclosing request.
        case failNextZoneResult(CKError.Code, retryAfter: TimeInterval)
        /// Remove a record after fetched events, just before a direct read.
        case deleteBeforeNextRead(String)
        /// A competing client wins its control CAS after this device reads
        /// the old tag but before its atomic publication is validated.
        /// Version one simulates an ordinary compatible publication.
        case advanceCanonicalBeforeSave(requiredVersion: UInt64)
        /// A peer finishes deleting a body after this client's cleanup scan.
        case deleteBeforeModify(recordName: String)
        /// The next engine send stores its batch, then the app dies before
        /// the sent-changes event is delivered.
        case crashAfterServerSave
        /// The next engine fetch delivers one chunk of changes, then the app
        /// dies before the engine state is updated.
        case crashAfterFetchedChanges
        /// The next direct zone read fails with this error.
        case failNextZoneChanges(CKError.Code)
        /// The zone is deleted right before the next direct zone read.
        case deleteZoneBeforeNextZoneChanges
    }

    private struct Change {
        let sequence: Int
        let recordID: CKRecord.ID
    }

    let containerIdentifier = "iCloud.test.fake"
    let zoneID = CKRecordZone.ID(zoneName: "meh-md-notebook-v2")
    private let lock = NSLock()
    private let assetDirectory: URL
    private var user = CKRecord.ID(recordName: "_fake-user")
    private var accountAvailability: CKAccountStatus = .available
    private var zoneExists = false
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var changes: [Change] = []
    private var zoneDeletedAt: Int?
    private var sequence = 0
    private var faults: [Fault] = []
    private var isOffline = false
    private var engines: [FakeSyncEngine] = []
    private var deletedNames: [String] = []
    private var fetchedCount = 0
    private var fetchedBytes = 0
    private var directReads: [String] = []
    private var batchReads: [[String]] = []
    private var lostAssetNames = Set<String>()
    private var damagedAssetNames = Set<String>()
    private var zoneChangeReads = 0
    private var pushesLost = false
    private var zoneChangesPage: Int?
    private var cloudMutationCount = 0
    private var acceptedAtomicSaveBatches: [[String]] = []
    private var savedNoteBytes = 0
    private let changeTagKey = "fakeServerChangeTag"

    init(directory: URL) throws {
        assetDirectory = directory.appending(path: "fake-cloudkit-assets")
        try FileManager.default.createDirectory(
            at: assetDirectory, withIntermediateDirectories: true
        )
    }

    var scope: String {
        "\(containerIdentifier)/private/\(locked { user.recordName })/"
            + zoneID.zoneName
    }

    var services: CloudKitServices {
        CloudKitServices(account: self, database: self) {
            state, transport, _ in
            let engine = try FakeSyncEngine(
                server: self, transport: transport, state: state
            )
            self.locked { self.engines.append(engine) }
            return engine
        }
    }

    /// The most recently created engine, i.e. the one of the newest transport.
    var latestEngine: FakeSyncEngine? { locked { engines.last } }

    /// Accepted atomic requests, so tests can verify CloudKit batch boundaries.
    var atomicSaveBatches: [[String]] {
        locked { acceptedAtomicSaveBatches }
    }

    func setOffline(_ offline: Bool) { locked { isOffline = offline } }
    func setAccountStatus(_ status: CKAccountStatus) {
        locked { accountAvailability = status }
    }

    var offline: Bool { locked { isOffline } }

    /// Like CKSyncEngine whose push notification was lost: explicit engine
    /// fetches return without reading anything from the server.
    var losesPushes: Bool {
        get { locked { pushesLost } }
        set { locked { pushesLost = newValue } }
    }

    /// Changes per direct zone read; nil returns everything at once.
    var zoneChangesPageSize: Int? {
        get { locked { zoneChangesPage } }
        set { locked { zoneChangesPage = newValue } }
    }

    /// Direct zone reads that bypass the engine.
    var zoneChangeReadCount: Int { locked { zoneChangeReads } }

    func inject(_ fault: Fault) { locked { faults.append(fault) } }

    /// Hands out this record with an asset whose file is missing, as when
    /// CloudKit purged its staged download, until restored.
    func setAssetLost(_ lost: Bool, ofRecordNamed name: String) {
        locked {
            if lost { lostAssetNames.insert(name) } else { lostAssetNames.remove(name) }
        }
    }

    /// Hands out this record with unreadable content, without a change a
    /// fetch would report, until restored. A device sees it as damaged.
    func setAssetDamaged(_ damaged: Bool, ofRecordNamed name: String) {
        locked {
            if damaged { damagedAssetNames.insert(name) } else { damagedAssetNames.remove(name) }
        }
    }

    func clearFaults() { locked { faults = [] } }

    func switchAccount() {
        locked { user = CKRecord.ID(recordName: "_other-\(UUID())") }
    }

    /// Simulates the user deleting the app's iCloud data.
    func deleteZone() {
        locked {
            sequence += 1
            zoneExists = false
            records = [:]
            zoneDeletedAt = sequence
        }
    }

    /// Simulates another client or a server cleanup removing one record.
    func deleteRecord(named name: String) {
        locked {
            let id = CKRecord.ID(recordName: name, zoneID: zoneID)
            guard records.removeValue(forKey: id) != nil else { return }
            sequence += 1
            changes.append(Change(sequence: sequence, recordID: id))
        }
    }

    var recordNames: Set<String> {
        locked { Set(records.keys.map(\.recordName)) }
    }

    var deletedRecordNames: [String] { locked { deletedNames } }
    var directRecordReads: [String] { locked { directReads } }
    /// The record names of each batched read, in order.
    var batchRecordReads: [[String]] { locked { batchReads } }
    var mutationCount: Int { locked { cloudMutationCount } }

    var fetchMeasurements: (records: Int, assetBytes: Int) {
        locked { (fetchedCount, fetchedBytes) }
    }

    func resetFetchMeasurements() {
        locked { fetchedCount = 0; fetchedBytes = 0 }
    }

    var storedRecords: [CKRecord] { locked { Array(records.values) } }

    /// Asset bytes of every note record saved so far, as uploaded.
    var uploadedNoteBytes: Int { locked { savedNoteBytes } }

    var storedAssetBytes: Int {
        locked { records.values.reduce(0) { $0 + assetBytes(of: $1) } }
    }

    private func assetBytes(of record: CKRecord) -> Int {
        record.allKeys().reduce(0) { sum, key in
            guard let url = (record[key] as? CKAsset)?.fileURL else { return sum }
            return sum + ((try? Data(contentsOf: url).count) ?? 0)
        }
    }

    // MARK: CloudKitAccountClient

    func accountStatus() async throws -> CKAccountStatus {
        try checkReachable()
        return locked { accountAvailability }
    }

    func userRecordID() async throws -> CKRecord.ID {
        try checkReachable()
        return locked { user }
    }

    // MARK: CloudKitDatabaseClient

    func record(for recordID: CKRecord.ID) async throws -> CKRecord {
        locked { directReads.append(recordID.recordName) }
        try checkReachable()
        if case let .deleteBeforeNextRead(name)? = takeFault(where: {
            if case .deleteBeforeNextRead = $0 { return true }
            return false
        }) {
            deleteRecord(named: name)
        }
        if takeFault(where: {
            if case .failNextRead = $0 { return true }
            return false
        }) != nil {
            throw CKError(.networkFailure)
        }
        return try locked {
            guard zoneExists else { throw CKError(.zoneNotFound) }
            guard let record = records[recordID] else {
                throw CKError(.unknownItem)
            }
            return try serverCopy(of: record)
        }
    }

    func records(
        for ids: [CKRecord.ID]
    ) async throws -> [CKRecord.ID: Result<CKRecord, any Error>] {
        let names = ids.map(\.recordName)
        locked { batchReads.append(names) }
        try checkReachable()
        if takeFault(where: {
            if case let .failBatchRead(name) = $0 { return names.contains(name) }
            return false
        }) != nil {
            throw CKError(.networkFailure)
        }
        return try locked {
            guard zoneExists else { throw CKError(.zoneNotFound) }
            var results: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
            for id in ids {
                if let index = faults.firstIndex(where: {
                    if case let .failBatchRecord(name, _) = $0 { return name == id.recordName }
                    return false
                }), case let .failBatchRecord(_, error) = faults.remove(at: index) {
                    results[id] = .failure(error)
                    continue
                }
                results[id] = records[id].map { record in
                    Result { try serverCopy(of: record) }
                } ?? .failure(CKError(.unknownItem))
            }
            return results
        }
    }

    func save(_ record: CKRecord) async throws -> CKRecord {
        try checkReachable()
        switch try store(record) {
        case let .success(saved): return saved
        case let .failure(error): throw error
        }
    }

    func modifyRecords(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> (
        saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
        deleteResults: [CKRecord.ID: Result<Void, any Error>]
    ) {
        locked { cloudMutationCount += 1 + recordsToSave.count }
        try checkReachable()
        let advance = takeFault { item in
            if case .advanceCanonicalBeforeSave = item { return true }
            return false
        }
        let fault = takeFault { item in
            guard case let .failSave(_, matching) = item else { return false }
            return recordsToSave.contains { matching($0.recordID) }
        }
        let deletion = takeFault { item in
            guard case let .deleteBeforeModify(name) = item else { return false }
            return recordIDsToDelete.contains { $0.recordName == name }
        }
        let deleteFailures = Dictionary(uniqueKeysWithValues:
            recordIDsToDelete.compactMap { id -> (CKRecord.ID, CKError)? in
                guard case let .failDelete(code, _)? = takeFault(where: {
                    if case let .failDelete(_, matching) = $0 {
                        return matching(id)
                    }
                    return false
                }) else { return nil }
                let info: [String: Any] = code == .requestRateLimited
                    ? [CKErrorRetryAfterKey: 0.001] : [:]
                return (id, CKError(code, userInfo: info))
            }
        )
        var results = try locked {
            if case let .deleteBeforeModify(name)? = deletion {
                let id = CKRecord.ID(recordName: name, zoneID: zoneID)
                if records.removeValue(forKey: id) != nil {
                    sequence += 1
                    changes.append(Change(sequence: sequence, recordID: id))
                }
            }
            if case let .advanceCanonicalBeforeSave(version)? = advance {
                let canonicalID = CKRecord.ID(
                    recordName: CloudKitTransportMode.notebook.bootstrapName,
                    zoneID: zoneID
                )
                if let existing = records[canonicalID] {
                    let advanced = existing.copy() as! CKRecord
                    advanced[CloudKitNotebookFormatGate.readerKey] =
                        NSNumber(value: version)
                    advanced[CloudKitNotebookFormatGate.writerKey] =
                        NSNumber(value: version)
                    advanced[CloudKitNotebookFormatGate.catalogKey] =
                        NSNumber(value: version)
                    if version > (try CloudKitNotebookFormatGate.read(existing)
                        .catalogFormatVersion) {
                        advanced[CloudKitNotebookFormatGate.migrationKey] =
                            String(repeating: "d", count: 64)
                    }
                    advanced[CloudKitNotebookFormatGate.publicationKey] =
                        UUID().uuidString
                    advanced[changeTagKey] = UUID().uuidString
                    records[canonicalID] = advanced
                    sequence += 1
                    changes.append(Change(
                        sequence: sequence, recordID: canonicalID
                    ))
                }
            }
            var failures: [CKRecord.ID: CKError] = deleteFailures
            for record in recordsToSave {
                if case let .failSave(code, matching)? = fault,
                   matching(record.recordID) {
                    failures[record.recordID] = CKError(code)
                } else if !zoneExists || record.recordID.zoneID != zoneID {
                    failures[record.recordID] = CKError(.zoneNotFound)
                } else if let existing = records[record.recordID],
                          savePolicy == .ifServerRecordUnchanged,
                          (record[changeTagKey] as? String) !=
                            (existing[changeTagKey] as? String) {
                    failures[record.recordID] = CKError(
                        .serverRecordChanged,
                        userInfo: [CKRecordChangedErrorServerRecordKey:
                            try serverCopy(of: existing)]
                    )
                }
            }
            for id in recordIDsToDelete where records[id] == nil
                && failures[id] == nil {
                failures[id] = CKError(.unknownItem)
            }
            if atomically && !failures.isEmpty {
                let saves = Dictionary(uniqueKeysWithValues:
                    recordsToSave.map { record in
                        (record.recordID, Result<CKRecord, any Error>.failure(
                            failures[record.recordID] ?? CKError(.batchRequestFailed)
                        ))
                    })
                let deletes = Dictionary(uniqueKeysWithValues:
                    recordIDsToDelete.map { id in
                        (id, Result<Void, any Error>.failure(
                            failures[id] ?? CKError(.batchRequestFailed)
                        ))
                    })
                return (saveResults: saves, deleteResults: deletes)
            }
            if atomically {
                acceptedAtomicSaveBatches.append(recordsToSave.map {
                    $0.recordID.recordName
                })
            }
            var saves: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
            for record in recordsToSave {
                if let error = failures[record.recordID] {
                    saves[record.recordID] = .failure(error)
                    continue
                }
                let stored = try retainAssets(of: record)
                if (record["kind"] as? String) == "note" { savedNoteBytes += assetBytes(of: stored) }
                stored[changeTagKey] = UUID().uuidString
                records[record.recordID] = stored
                sequence += 1
                changes.append(Change(
                    sequence: sequence, recordID: record.recordID
                ))
                saves[record.recordID] = .success(try serverCopy(of: stored))
            }
            var deletes: [CKRecord.ID: Result<Void, any Error>] = [:]
            for id in recordIDsToDelete {
                if let error = failures[id] {
                    deletes[id] = .failure(error)
                } else {
                    records.removeValue(forKey: id)
                    deletedNames.append(id.recordName)
                    sequence += 1
                    changes.append(Change(sequence: sequence, recordID: id))
                    deletes[id] = .success(())
                }
            }
            return (saveResults: saves, deleteResults: deletes)
        }
        for id in recordIDsToDelete {
            if takeFault(where: {
                if case let .omitDeleteResult(matching) = $0 {
                    return matching(id)
                }
                return false
            }) != nil {
                results.deleteResults.removeValue(forKey: id)
            }
        }
        if !recordIDsToDelete.isEmpty, takeFault(where: {
            if case .crashAfterServerDelete = $0 { return true }
            return false
        }) != nil { throw FakeCloudKitCrash() }
        return results
    }

    func recordZones(
        for ids: [CKRecordZone.ID]
    ) async throws -> [CKRecordZone.ID: Result<CKRecordZone, any Error>] {
        try checkReachable()
        if case let .failNextZoneResult(code, retryAfter)? = takeFault(where: {
            if case .failNextZoneResult = $0 { return true }
            return false
        }) {
            let error = CKError(code, userInfo: [CKErrorRetryAfterKey: retryAfter])
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(error)) })
        }
        return locked {
            Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, id == zoneID && zoneExists
                    ? .success(CKRecordZone(zoneID: id))
                    : .failure(CKError(.zoneNotFound)))
            })
        }
    }

    func modifyRecordZones(
        saving recordZonesToSave: [CKRecordZone],
        deleting recordZoneIDsToDelete: [CKRecordZone.ID]
    ) async throws -> (
        saveResults: [CKRecordZone.ID: Result<CKRecordZone, any Error>],
        deleteResults: [CKRecordZone.ID: Result<Void, any Error>]
    ) {
        locked { cloudMutationCount += 1 }
        try checkReachable()
        return locked {
            var saved: [CKRecordZone.ID: Result<CKRecordZone, any Error>] = [:]
            for zone in recordZonesToSave where zone.zoneID == zoneID {
                zoneExists = true
                saved[zone.zoneID] = .success(zone)
            }
            return (saved, [:])
        }
    }

    func zoneChanges(
        in zoneID: CKRecordZone.ID, since token: Data?, withFields: Bool
    ) async throws -> CloudKitZoneChanges {
        try checkReachable()
        locked { zoneChangeReads += 1 }
        if takeFault(where: {
            if case .deleteZoneBeforeNextZoneChanges = $0 { return true }
            return false
        }) != nil {
            deleteZone()
        }
        guard locked({ zoneExists }) else { throw CKError(.zoneNotFound) }
        let after = try token.map {
            try JSONDecoder().decode(Int.self, from: $0)
        } ?? 0
        if case let .failNextZoneChanges(code)? = takeFault(where: {
            if case .failNextZoneChanges = $0 { return true }
            return false
        }) {
            throw CKError(code)
        }
        if token != nil, locked({ zoneDeletedAt.map { $0 > after } ?? false }) {
            throw CKError(.changeTokenExpired)
        }
        let pending = locked {
            changes.map(\.sequence).filter { $0 > after }.sorted()
        }
        let pageEnd = zoneChangesPageSize.flatMap {
            pending.count > $0 ? pending[$0 - 1] : nil
        }
        let changes = try changes(
            after: after, upTo: pageEnd, measured: withFields
        )
        return CloudKitZoneChanges(
            modifications: withFields ? changes.modifications
                : changes.modifications.map {
                    CKRecord(recordType: $0.recordType, recordID: $0.recordID)
                },
            // A full read lists what exists, not what was deleted before.
            deletions: token == nil ? [] : changes.deletions,
            token: try JSONEncoder().encode(changes.token),
            moreComing: pageEnd != nil
        )
    }

    // MARK: Engine support

    /// Benchmarks only: every server request blocks this long, standing in
    /// for a network round trip.
    var requestLatency: TimeInterval {
        get { locked { latency } }
        set { locked { latency = newValue } }
    }
    private var latency: TimeInterval = 0
    private var requests = 0
    var requestCount: Int { locked { requests } }

    func checkReachable() throws {
        let delay = try locked {
            if isOffline { throw CKError(.networkUnavailable) }
            requests += 1
            return latency
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }

    func takeFault(where matches: (Fault) -> Bool) -> Fault? {
        locked {
            guard let index = faults.firstIndex(where: matches) else {
                return nil
            }
            return faults.remove(at: index)
        }
    }

    func store(_ record: CKRecord) throws -> Result<CKRecord, CKError> {
        locked { cloudMutationCount += 1 }
        if case let .failSave(code, _)? = takeFault(where: {
            if case let .failSave(_, matching) = $0 {
                return matching(record.recordID)
            }
            return false
        }) {
            return .failure(CKError(code))
        }
        return try locked {
            guard zoneExists, record.recordID.zoneID == zoneID else {
                return .failure(CKError(.zoneNotFound))
            }
            if let existing = records[record.recordID],
               (record[changeTagKey] as? String) !=
                (existing[changeTagKey] as? String) {
                return .failure(CKError(
                    .serverRecordChanged,
                    userInfo: [
                        CKRecordChangedErrorServerRecordKey:
                            try serverCopy(of: existing)
                    ]
                ))
            }
            let stored = try retainAssets(of: record)
            if (record["kind"] as? String) == "note" { savedNoteBytes += assetBytes(of: stored) }
            stored[changeTagKey] = UUID().uuidString
            records[record.recordID] = stored
            sequence += 1
            changes.append(Change(sequence: sequence, recordID: record.recordID))
            return .success(try serverCopy(of: stored))
        }
    }

    /// Latest state of every record changed after `token`, in change order.
    func changes(
        after token: Int, upTo end: Int? = nil, measured: Bool = true
    ) throws -> (
        zoneDeleted: Bool,
        modifications: [CKRecord],
        deletions: [CKRecord.ID],
        token: Int
    ) {
        try locked {
            let zoneDeleted = zoneDeletedAt.map { $0 > token } ?? false
            var seen = Set<CKRecord.ID>()
            var modifications: [CKRecord] = []
            var deletions: [CKRecord.ID] = []
            for change in changes.reversed() where change.sequence > token
                && change.sequence <= end ?? sequence {
                guard seen.insert(change.recordID).inserted else { continue }
                if let record = records[change.recordID] {
                    if measured {
                        fetchedCount += 1
                        fetchedBytes += assetBytes(of: record)
                    }
                    modifications.append(try serverCopy(of: record))
                } else if !zoneDeleted {
                    deletions.append(change.recordID)
                }
            }
            return (
                zoneDeleted, modifications.reversed(), deletions.reversed(),
                end ?? sequence
            )
        }
    }

    private func retainAssets(of record: CKRecord) throws -> CKRecord {
        let stored = record.copy() as! CKRecord
        for key in stored.allKeys() {
            guard let asset = stored[key] as? CKAsset,
                  let source = asset.fileURL else { continue }
            let target = assetDirectory.appending(path: UUID().uuidString)
            try FileManager.default.copyItem(at: source, to: target)
            stored[key] = CKAsset(fileURL: target)
        }
        return stored
    }

    /// CloudKit hands out fresh objects whose assets are temporary files.
    private func serverCopy(of record: CKRecord) throws -> CKRecord {
        let copy = try retainAssets(of: record)
        let name = record.recordID.recordName
        if lostAssetNames.contains(name) || damagedAssetNames.contains(name) {
            for key in copy.allKeys() where copy[key] is CKAsset {
                let file = assetDirectory.appending(path: "replaced-\(UUID().uuidString)")
                if damagedAssetNames.contains(name) {
                    try Data("not an Automerge document".utf8).write(to: file)
                }
                copy[key] = CKAsset(fileURL: file)
            }
        }
        return copy
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// Stands in for `CKSyncEngine` with `automaticallySync` off. It keeps
/// pending changes and a fetch token in its serialized state, drives the
/// transport's batch provider, removes changes that saved or failed with a
/// non-transient error, and delivers events in the documented order.
final class FakeSyncEngine: @unchecked Sendable, CloudKitSyncEngineClient {
    private struct State: Codable {
        var pendingSaves: [String] = []
        var fetchToken = 0
    }

    /// Errors CKSyncEngine documents as retried automatically.
    static let transientCodes: Set<CKError.Code> = [
        .notAuthenticated, .accountTemporarilyUnavailable, .networkFailure,
        .networkUnavailable, .requestRateLimited, .serviceUnavailable,
        .zoneBusy,
    ]

    let fetchChunkSize = 3
    private let server: FakeCloudKitServer
    private weak var transport: CloudKitSyncTransport?
    private let lock = NSLock()
    private var state: State
    private var stateChanged = false
    private var stopsAfterFailedBatch = false
    private var throwsPartialFailureAfterFailedBatch = false
    private var sendCount = 0

    var stopAfterFailedBatch: Bool {
        get { locked { stopsAfterFailedBatch } }
        set { locked { stopsAfterFailedBatch = newValue } }
    }

    var sendChangesCount: Int { locked { sendCount } }

    var throwPartialFailureAfterFailedBatch: Bool {
        get { locked { throwsPartialFailureAfterFailedBatch } }
        set { locked { throwsPartialFailureAfterFailedBatch = newValue } }
    }

    init(
        server: FakeCloudKitServer,
        transport: CloudKitSyncTransport,
        state data: Data?
    ) throws {
        self.server = server
        self.transport = transport
        state = try data.map {
            try JSONDecoder().decode(State.self, from: $0)
        } ?? State()
    }

    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] {
        locked {
            state.pendingSaves.map {
                .saveRecord(CKRecord.ID(recordName: $0, zoneID: server.zoneID))
            }
        }
    }

    func add(
        pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]
    ) {
        locked {
            for case let .saveRecord(id) in changes
            where !state.pendingSaves.contains(id.recordName) {
                state.pendingSaves.append(id.recordName)
                stateChanged = true
            }
        }
    }

    func remove(
        pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]
    ) {
        locked {
            let names = Set(changes.compactMap { change -> String? in
                guard case let .saveRecord(id) = change else { return nil }
                return id.recordName
            })
            let before = state.pendingSaves.count
            state.pendingSaves.removeAll { names.contains($0) }
            stateChanged = stateChanged || before != state.pendingSaves.count
        }
    }

    var sendsAreScheduled = false
    var failedBatchAggregateCode: CKError.Code = .partialFailure

    func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws {
        locked { sendCount += 1 }
        guard let transport else { return }
        try server.checkReachable()
        await deliverStateUpdate(to: transport)
        var transientError: CKError?
        var partialFailure: CKError?
        for _ in 0..<100 {
            let pending = pendingRecordZoneChanges.filter {
                options.scope.contains($0)
            }
            guard !pending.isEmpty,
                  let batch = await transport.nextRecordZoneChangeBatch(
                    pending: pending, from: self
                  ),
                  !batch.recordsToSave.isEmpty else { break }
            let allowed = Set(pending.compactMap { change ->
                CKRecord.ID? in
                guard case let .saveRecord(id) = change else {
                    return nil
                }
                return id
            })
            guard batch.recordsToSave.allSatisfy({
                allowed.contains($0.recordID)
            }), batch.recordIDsToDelete.allSatisfy({
                allowed.contains($0)
            }) else { throw SyncError.invalidRecord }
            let crashes = server.takeFault {
                if case .crashAfterServerSave = $0 { return true }
                return false
            } != nil
            let results = try await server.modifyRecords(
                saving: batch.recordsToSave,
                deleting: batch.recordIDsToDelete,
                savePolicy: .ifServerRecordUnchanged,
                atomically: batch.atomicByZone
            )
            var saved: [CKRecord] = []
            var failed: [CloudKitFailedRecordSave] = []
            for record in batch.recordsToSave {
                guard let result = results.saveResults[record.recordID] else {
                    throw CKError(.internalError)
                }
                switch result {
                case let .success(serverRecord):
                    saved.append(serverRecord)
                    remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
                case let .failure(error):
                    guard let cloudError = error as? CKError else { throw error }
                    failed.append(.init(record: record, error: cloudError))
                    if Self.transientCodes.contains(cloudError.code) {
                        transientError = transientError ?? cloudError
                    } else if cloudError.code != .batchRequestFailed {
                        remove(pendingRecordZoneChanges: [
                            .saveRecord(record.recordID)
                        ])
                    }
                }
            }
            if crashes { throw FakeCloudKitCrash() }
            await transport.handle(
                .sentRecordZoneChanges(saved: saved, failed: failed), from: self
            )
            await deliverStateUpdate(to: transport)
            if !failed.isEmpty && stopAfterFailedBatch
                && throwPartialFailureAfterFailedBatch {
                partialFailure = CKError(failedBatchAggregateCode, userInfo: [
                    CKPartialErrorsByItemIDKey: Dictionary(uniqueKeysWithValues:
                        failed.map { ($0.record.recordID, $0.error) })
                ])
            }
            if transientError != nil || (!failed.isEmpty && stopAfterFailedBatch) {
                break
            }
        }
        await transport.handle(
            .didSendChanges(scheduled: sendsAreScheduled), from: self
        )
        if let transientError { throw transientError }
        if let partialFailure { throw partialFailure }
    }

    func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws {
        guard let transport else { return }
        try server.checkReachable()
        await transport.handle(.willFetchChanges(scheduled: false), from: self)
        if server.losesPushes {
            await transport.handle(.didFetchChanges(scheduled: false), from: self)
            return
        }
        let changes = try server.changes(after: locked { state.fetchToken })
        if changes.zoneDeleted {
            await transport.handle(
                .fetchedDatabaseChanges(deletedZoneIDs: [server.zoneID]),
                from: self
            )
        }
        let crashes = server.takeFault {
            if case .crashAfterFetchedChanges = $0 { return true }
            return false
        } != nil
        var modifications = changes.modifications[...]
        var deletions = changes.deletions[...]
        repeat {
            let chunk = Array(modifications.prefix(fetchChunkSize))
            modifications = modifications.dropFirst(chunk.count)
            let removed = modifications.isEmpty ? Array(deletions) : []
            deletions = modifications.isEmpty ? [] : deletions
            if !chunk.isEmpty || !removed.isEmpty {
                await transport.handle(
                    .fetchedRecordZoneChanges(
                        modifications: chunk, deletions: removed
                    ),
                    from: self
                )
                if crashes { throw FakeCloudKitCrash() }
            }
        } while !modifications.isEmpty
        locked {
            if state.fetchToken != changes.token {
                state.fetchToken = changes.token
                stateChanged = true
            }
        }
        await deliverStateUpdate(to: transport)
        await transport.handle(
            .didFetchRecordZoneChanges(zoneID: server.zoneID, error: nil),
            from: self
        )
        await transport.handle(.didFetchChanges(scheduled: false), from: self)
    }

    func cancelOperations() async {}

    /// Delivers an arbitrary event, e.g. an account change.
    func deliver(_ event: CloudKitEngineEvent) async {
        await transport?.handle(event, from: self)
    }

    private func deliverStateUpdate(to transport: CloudKitSyncTransport) async {
        let data: Data? = locked {
            guard stateChanged else { return nil }
            stateChanged = false
            return try? JSONEncoder().encode(state)
        }
        guard let data else { return }
        await transport.handle(.stateUpdate(.success(data)), from: self)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
