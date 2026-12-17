import CryptoKit
import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Notebook sync through any S3-compatible bucket, such as AWS S3 or MinIO.
///
/// Everything lives under `<prefix>/meh-notebook/`:
///
/// - `seed.json` is the canonical catalog, created with `If-None-Match: *` so
///   every device agrees on one notebook.
/// - `format.json` holds the minimum app format, for "Update required".
/// - `records/<document>/<record>.json` are immutable snapshots, named by
///   their content hash.
/// - `log/<device>/<sequence>.json` lists the records one device stored in
///   one batch. Each device writes its log strictly in order, so a cursor
///   that remembers the last entry read per device never skips a record.
/// - `purged/<note>` marks a permanently deleted note. Its bodies are
///   removed and never delivered or stored again.
///
/// There is no push: the app checks for changes on its own schedule.
public actor S3SyncTransport: SyncTransport {
    public nonisolated let scope: String
    /// Requests one operation keeps in flight at once.
    static let concurrency = 8

    private let client: any S3Client
    private let root: String
    private let stateURL: URL
    private let pageSize: Int
    /// How often the stored documents are compared with what was uploaded.
    private let verificationInterval: TimeInterval
    private var device: DeviceState?
    private var seed: SyncRecord?
    private var purged = Set<UUID>()
    private var publishedIDs = Set<String>()
    /// Records already counted for cleanup status, so replays don't inflate it.
    private var countedIDs = Set<String>()
    private var purgedInPass = 0
    private var formatChecked = false
    /// The version the folder's format record asks for, once read.
    private var formatVersion: UInt64 = 1
    /// Unreadable objects are read again once per launch: an app update may
    /// have taught this device to read them.
    private var retriedUnreadable = false
    /// Unreadable objects read again at this launch whose page the
    /// coordinator has not confirmed yet.
    private var recovered = Set<Manifest.Entry>()
    private var recoveredLogs = Set<String>()
    private var createdSeed = false
    private var restoredSeed = false
    private var pendingEvents: [String] = []
    private var isWriting = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    private var cleanupProgress: (@Sendable (SyncCleanupProgress) async -> Void)?
    private var diagnostics: (@Sendable (String, [String: Int]) async -> Void)?

    public init(
        configuration: S3SyncConfiguration,
        client: any S3Client,
        stateDirectory: URL,
        pageSize: Int = 200,
        verificationInterval: TimeInterval = 24 * 60 * 60
    ) {
        self.verificationInterval = verificationInterval
        scope = configuration.scope
        self.client = client
        let prefix = configuration.normalizedPrefix
        root = (prefix.isEmpty ? "" : prefix + "/") + "meh-notebook/"
        stateURL = stateDirectory.appending(path: "s3-device.json")
        self.pageSize = max(1, pageSize)
    }

    // MARK: - SyncTransport

    public func beginExchange() async throws {
        formatChecked = false
        try await checkFormat()
        try await checkSeed()
    }

    public func endExchange() async {
        formatChecked = false
    }

    public func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord {
        try Self.validate(record)
        guard record.kind == .catalog else { throw SyncError.invalidRecord }
        try await checkFormat()
        if let seed = try await loadSeed() {
            // A device that stored the seed may have failed before the
            // format record; writing it is conditional and safe to repeat.
            try await writeFormatIfMissing()
            return seed
        }
        let body = try JSONEncoder().encode(record)
        // A seed that already holds files raises the format first, as a
        // logged catalog does.
        try await raiseFormat(for: [record])
        for attempt in 0..<3 {
            do {
                if try await client.put(seedKey, body, ifNoneMatch: true)
                    == .conditionUnsupported, try await loadSeed() == nil {
                    // Without conditional writes two devices that set up at
                    // the same moment could both write. The read below
                    // returns whichever seed was stored last.
                    _ = try await client.put(seedKey, body)
                }
                createdSeed = true
                break
            } catch S3SyncTransportError.requestFailed(409, _) where attempt < 2 {
                // A concurrent conditional write is in progress; retry.
                try await Task.sleep(for: .milliseconds(200 * (attempt + 1)))
            }
        }
        try await writeFormatIfMissing()
        guard let seed = try await loadSeed() else {
            throw SyncError.unavailable(String(localized: "The S3 storage did not keep the notebook."))
        }
        return seed
    }

    public func publish(_ record: SyncRecord) async throws {
        let result = try await publishBatch([record])
        if let error = result.error { throw error }
    }

    public func publishBatch(_ records: [SyncRecord]) async throws -> SyncBatchResult {
        for record in records { try Self.validate(record) }
        try await checkFormat()
        // Stored before the log entry that lists them, so the folder must
        // already require a reader that understands them.
        guard formatVersion >= 3 || !records.contains(where: \.isChanges) else {
            throw SyncError.invalidRecord
        }
        let notebookID = try await requireNotebookID()
        guard records.allSatisfy({ $0.notebookID == notebookID }) else {
            throw SyncError.invalidRecord
        }
        await acquireWriteLock()
        defer { releaseWriteLock() }

        // A catalog stored earlier comes again when an older app's write
        // lowered the format since.
        try await raiseFormat(for: records.filter { publishedIDs.contains($0.id) })
        var acknowledged = Set<String>()
        var pending: [SyncRecord] = []
        for record in records {
            // Stored earlier in this session, or a body nobody may receive.
            if publishedIDs.contains(record.id)
                || (record.kind == .note && purged.contains(record.snapshot.noteID)) {
                acknowledged.insert(record.id)
            } else if !pending.contains(where: { $0.id == record.id }) {
                pending.append(record)
            }
        }
        guard !pending.isEmpty else {
            return SyncBatchResult(acknowledgedIDs: acknowledged, error: nil)
        }
        let client = client
        let keys = pending.map(recordKey)
        let outcomes = await concurrentMap(Array(zip(pending, keys))) { record, key in
            do {
                let body = try JSONEncoder().encode(record)
                _ = try await client.put(key, body)
                return Result<(SyncRecord, Int), any Error>.success((record, body.count))
            } catch {
                return .failure(error)
            }
        }
        let storedWithSizes = outcomes.compactMap { try? $0.get() }
        let stored = storedWithSizes.map(\.0)
        var failure = outcomes.lazy.compactMap { outcome -> (any Error)? in
            if case .failure(let error) = outcome { return error }
            return nil
        }.first
        if !stored.isEmpty {
            do {
                let manifest = Manifest(records: stored.map {
                    Manifest.Entry($0)
                })
                // The log entry is what makes records visible to others.
                // Another device may have raised the format since this
                // exchange began.
                formatChecked = false
                try await checkFormat()
                try await raiseFormat(for: stored)
                // An older app's write may have lowered it since the check
                // before the upload.
                guard formatVersion >= 3 || !stored.contains(where: \.isChanges) else {
                    throw SyncError.invalidRecord
                }
                try await writeLog(try JSONEncoder().encode(manifest))
                publishedIDs.formUnion(stored.map(\.id))
                acknowledged.formUnion(stored.map(\.id))
                for (record, size) in storedWithSizes { noteSnapshotSeen(record, bytes: size) }
                try saveDevice()
            } catch {
                failure = failure ?? error
            }
        }
        return SyncBatchResult(acknowledgedIDs: acknowledged, error: failure)
    }

    public func changeRecordFormat() async throws -> SyncChangeRecordFormat {
        try await checkFormat()
        return formatVersion >= 3 ? .accepted : .needsFormat
    }

    public func fetch(after cursorValue: String?) async throws -> SyncPage {
        try await checkFormat()
        // A replay from the start means this device lost history, such as
        // a damaged note, so its own uploads are needed again too.
        if cursorValue == nil { publishedIDs = [] }
        var cursor = try decodeCursor(cursorValue)
        var records: [SyncRecord] = []
        var delivered = Set<String>()
        if cursorValue == nil, let seed = try await loadSeed() {
            records.append(seed)
            delivered.insert(seed.id)
        }
        let notebookID = try await loadSeed()?.notebookID
        try await refreshPurged()
        let client = client
        var unreadable = try loadDevice().unreadable
        var unreadableLogs = try loadDevice().unreadableLogs
        // An object read again stays listed until the coordinator returns
        // with the cursor of the page that held it. It saves a cursor only
        // after applying that page, and the object's log position is
        // already behind it.
        for entry in cursor.recovered ?? [] {
            unreadable.remove(entry)
            recovered.remove(entry)
        }
        for key in cursor.recoveredLogs ?? [] {
            unreadableLogs.remove(key)
            recoveredLogs.remove(key)
        }
        cursor.recovered = nil
        cursor.recoveredLogs = nil
        var skipped = 0
        // A record that can't be understood is remembered and skipped: the
        // format was checked above, so it is damaged, not from a newer app.
        func deliver(_ entries: [Manifest.Entry], _ read: [Manifest.Entry: Data]) throws {
            for entry in entries {
                guard let data = read[entry] else {
                    // Removed by cleanup or a purge.
                    unreadable.remove(entry)
                    continue
                }
                let record: SyncRecord
                do {
                    record = try Self.decodeRecord(data, expected: entry)
                } catch let error as SyncError where error == .invalidRecord {
                    if unreadable.insert(entry).inserted { skipped += 1 }
                    continue
                }
                if unreadable.contains(entry), !(cursor.recovered ?? []).contains(entry) {
                    recovered.insert(entry)
                    cursor.recovered = (cursor.recovered ?? []) + [entry]
                }
                guard record.notebookID == notebookID else {
                    throw SyncError.invalidRecord
                }
                if delivered.insert(record.id).inserted {
                    records.append(record)
                    noteSnapshotSeen(record, bytes: data.count)
                }
            }
        }
        func wanted(_ entries: [Manifest.Entry]) -> [Manifest.Entry] {
            // Records this instance stored are already on this device.
            entries.filter {
                !delivered.contains($0.id) && !publishedIDs.contains($0.id)
                    && !($0.kind == .note && purged.contains($0.document))
            }
        }
        func manifest(_ key: String, _ data: Data?) -> Manifest? {
            guard let data else {
                unreadableLogs.remove(key)
                return nil
            }
            guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
                if unreadableLogs.insert(key).inserted { skipped += 1 }
                return nil
            }
            if unreadableLogs.contains(key), !(cursor.recoveredLogs ?? []).contains(key) {
                recoveredLogs.insert(key)
                cursor.recoveredLogs = (cursor.recoveredLogs ?? []) + [key]
            }
            return manifest
        }
        // Everything once per launch, then only what was read again but not
        // confirmed, for example because applying its page failed.
        let retryLogs = retriedUnreadable
            ? unreadableLogs.intersection(recoveredLogs) : unreadableLogs
        let retryEntries = retriedUnreadable ? unreadable.intersection(recovered) : unreadable
        for key in retryLogs.sorted() {
            if let manifest = manifest(key, try await client.get(key)) {
                let entries = wanted(manifest.records)
                try deliver(entries, try await read(entries))
            }
        }
        let entries = wanted(Array(retryEntries))
        try deliver(entries, try await read(entries))
        // Only now: a request that failed above is tried again next time.
        retriedUnreadable = true
        var hasMore = false
        devices: for device in try await listDevices() {
            let prefix = logPrefix(device)
            while true {
                let listing = try await client.list(
                    prefix: prefix,
                    startAfter: cursor.positions[device].map { prefix + $0 },
                    maxKeys: 20
                )
                let bodies = try await concurrentMap(listing.keys.map(\.key)) { key in
                    try await client.get(key)
                }
                for (key, body) in zip(listing.keys.map(\.key), bodies) {
                    if records.count >= pageSize {
                        hasMore = true
                        break devices
                    }
                    let entries = wanted(manifest(key, body)?.records ?? [])
                    try deliver(entries, try await read(entries))
                    cursor.positions[device] = String(key.dropFirst(prefix.count))
                }
                if !listing.isTruncated || listing.keys.isEmpty { break }
            }
        }
        // Saved onto the current state: a publish may have advanced the log
        // while this fetch was waiting.
        var state = try loadDevice()
        state.unreadable = unreadable
        state.unreadableLogs = unreadableLogs
        device = state
        try saveDevice()
        if skipped > 0 { await diagnostics?("s3_unreadable_skipped", ["objects": skipped]) }
        await reportPendingEvents()
        cursor.recovered = cursor.recovered.map { $0.sorted { $0.id < $1.id } }
        cursor.recoveredLogs = cursor.recoveredLogs?.sorted()
        return SyncPage(records: records, cursor: try encodeCursor(cursor), hasMore: hasMore)
    }

    private func read(_ entries: [Manifest.Entry]) async throws -> [Manifest.Entry: Data] {
        let client = client
        let root = root
        let fetched = try await concurrentMap(entries) { entry in
            try await client.get(Self.recordKey(root: root, entry)).map { (entry, $0) }
        }
        return Dictionary(fetched.compactMap { $0 }, uniquingKeysWith: { first, _ in first })
    }

    public func storedDocumentIDs(notebookID: UUID) async throws -> Set<UUID>? {
        guard try await requireNotebookID() == notebookID else { throw SyncError.invalidRecord }
        var state = try loadDevice()
        // One listing a day is enough to notice a wiped folder or an expiry
        // rule. A seed this device just had to store means the folder was
        // empty, so check at once.
        if !createdSeed, !restoredSeed, let last = state.lastVerified,
           abs(last.timeIntervalSinceNow) < verificationInterval { return nil }
        let prefix = root + "records/"
        // Change records alone can't rebuild a document, for example once
        // an expiry rule removed the older full copy they build on.
        var stored = Set(try await client.listAll(prefix: prefix).compactMap {
            $0.key.hasSuffix(Self.changesSuffix) ? nil
                : $0.key.dropFirst(prefix.count).split(separator: "/").first
                    .flatMap { UUID(uuidString: String($0)) }
        })
        // A seed this device just stored is the catalog it holds. A restored
        // seed is only the first version, so the current one is stored too.
        if createdSeed && !restoredSeed { stored.insert(notebookID) }
        createdSeed = false
        restoredSeed = false
        // What this instance stored earlier may be gone too, so a record
        // the coordinator offers again must really be written again.
        publishedIDs = []
        state.lastVerified = Date()
        device = state
        try saveDevice()
        return stored
    }

    public func purgeDeletedNotes(_ noteIDs: Set<UUID>, notebookID: UUID) async throws {
        guard try await requireNotebookID() == notebookID else { throw SyncError.invalidRecord }
        try await refreshPurged()
        // The coordinator passes every deleted note on every pass. Notes
        // marked by another device are its to sweep; bodies stored later go
        // in cleanup. Notes this device marked stay in `unswept` until their
        // bodies are gone, so a failed delete is retried on the next pass.
        let pending = noteIDs.subtracting(purged)
        var state = try loadDevice()
        let work = pending.union(state.unswept)
        guard !work.isEmpty else { return }
        state.unswept = work
        device = state
        try saveDevice()
        defer { try? saveDevice() }
        let client = client
        let root = root
        let busyBefore = client.busyReplyCount
        // A notebook moved from another storage can bring hundreds of deleted
        // notes with no bodies here; one listing then replaces one per note.
        let prefix = root + "records/"
        let bodies: [UUID?: [String]]? = work.count <= Self.concurrency ? nil
            : Dictionary(grouping: try await client.listAll(prefix: prefix).map(\.key)) {
                $0.dropFirst(prefix.count).split(separator: "/").first
                    .flatMap { UUID(uuidString: String($0)) }
            }
        purgedInPass = 0
        await cleanupProgress?(
            SyncCleanupProgress(stage: .deletion, completedCount: 0, totalCount: work.count)
        )
        // Each marker first, so no device stores that body again once it is gone.
        _ = try await concurrentMap(Array(work)) { [self] id in
            _ = try await client.put(root + "purged/" + id.uuidString.lowercased(), Data())
            let keys = if let bodies { bodies[id] ?? [] } else {
                try await client.listAll(prefix: Self.documentPrefix(root: root, id)).map(\.key)
            }
            for key in keys { try await client.delete(key) }
            await notePurged(id, of: work.count, busySince: busyBefore)
        }
        purged.formUnion(work)
        await diagnostics?("s3_purge", [
            "notes": work.count, "busy": client.busyReplyCount - busyBefore,
        ])
    }

    /// Progress for the sync indicator, and every 50 notes for the sync log,
    /// with how many replies asked for a retry so far.
    private func notePurged(_ id: UUID, of total: Int, busySince busyBefore: Int) async {
        device?.unswept.remove(id)
        purgedInPass += 1
        // Other notes finish while this one awaits its progress report.
        let done = purgedInPass
        await cleanupProgress?(
            SyncCleanupProgress(stage: .deletion, completedCount: purgedInPass, totalCount: total)
        )
        if done.isMultiple(of: 50), done < total {
            await diagnostics?("s3_purge_progress", [
                "done": done, "total": total,
                "busy": client.busyReplyCount - busyBefore,
            ])
        }
    }

    public func cleanupRedundantSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport {
        guard try await requireNotebookID() == notebookID else { throw SyncError.invalidRecord }
        try await refreshPurged()
        let client = client
        // A snapshot whose log entry was never written is invisible to
        // other devices, so only logged snapshots may replace older ones.
        let logged = try await loggedRecordIDs()
        let objects = try await client.listAll(prefix: root + "records/")
        let groups = Dictionary(grouping: objects) { object in
            object.key.dropFirst(root.count + "records/".count).split(separator: "/").first
                .flatMap { UUID(uuidString: String($0)) }
        }
        var report = SyncSnapshotCleanupReport()
        var counts: [String: Int] = [:]
        let candidates = groups.filter { $0.value.count > 1 || ($0.key.map(purged.contains) ?? false) }
        var completed = 0
        for (document, objects) in candidates {
            try Task.checkCancellation()
            guard let document else { continue }
            var victims: [(key: String, size: Int)] = []
            if purged.contains(document) {
                // A device that missed the purge stored this body later.
                victims = objects
            } else {
                let loaded = try await concurrentMap(objects) { object in
                    try await client.get(object.key).map { (object, $0) }
                }
                var records: [(object: (key: String, size: Int), record: SyncRecord,
                               history: Set<String>)] = []
                var unreadable = 0
                for case let (object, data)? in loaded {
                    // One damaged or foreign object must not stop cleanup.
                    // Checked like fetch does: a record other devices
                    // would skip must not replace another.
                    guard let record = try? JSONDecoder().decode(SyncRecord.self, from: data),
                          record.notebookID == notebookID,
                          Self.recordKey(root: root, Manifest.Entry(record)) == object.key,
                          (try? Self.validate(record)) != nil,
                          let history = try? cleanupHistory(record) else {
                        unreadable += 1
                        continue
                    }
                    records.append((object, record, history))
                }
                if unreadable > 0 {
                    await diagnostics?("s3_cleanup_unreadable", ["objects": unreadable])
                }
                // Same ranking as CloudKit: a strict order keeps plans from
                // two devices acyclic, so a survivor always remains.
                let ranked = records.sorted {
                    $0.history.count == $1.history.count
                        ? $0.record.id > $1.record.id : $0.history.count > $1.history.count
                }
                var removed = Set<String>()
                for victim in ranked where ranked.contains(where: {
                    !removed.contains($0.record.id) && $0.record.id != victim.record.id
                        && logged.contains($0.record.id)
                        && cleanupCovers(
                            victim: victim.record, history: victim.history,
                            survivor: $0.record, survivorHistory: $0.history)
                }) {
                    removed.insert(victim.record.id)
                    victims.append(victim.object)
                }
                counts[document.uuidString] = objects.count - victims.count
            }
            for victim in victims {
                try Task.checkCancellation()
                try await client.delete(victim.key)
                report.deletedSnapshotCount += 1
                report.deletedCompressedPayloadBytes += victim.size
            }
            completed += 1
            await cleanupProgress?(SyncCleanupProgress(
                stage: .deletion, completedCount: completed, totalCount: candidates.count,
                confirmedDeletionCount: report.deletedSnapshotCount
            ))
        }
        var state = try loadDevice()
        state.lastCleanup = Date()
        state.snapshotCounts = counts.filter { $0.value > 1 }
        state.retainedBytes = 0
        state.hasNewSnapshots = false
        device = state
        try saveDevice()
        await diagnostics?("s3_cleanup", [
            "deleted": report.deletedSnapshotCount,
            "bytes": report.deletedCompressedPayloadBytes,
        ])
        return report
    }

    public func snapshotMaintenanceStatus(
        notebookID: UUID
    ) async throws -> SyncSnapshotMaintenanceStatus? {
        let state = try loadDevice()
        let maximum = state.snapshotCounts.values.max() ?? 1
        return SyncSnapshotMaintenanceStatus(
            lastSuccessfulCleanup: state.lastCleanup,
            maximumSnapshotsPerDocument: maximum,
            retainedSnapshotBytes: state.retainedBytes,
            hasPendingCleanup: maximum > 1,
            hasNewSnapshotsSinceLastCleanup: state.hasNewSnapshots,
            skippedRecordCount: state.unreadable.count + state.unreadableLogs.count
        )
    }

    public func setCleanupProgressHandler(
        _ handler: (@Sendable (SyncCleanupProgress) async -> Void)?
    ) async {
        cleanupProgress = handler
    }

    public func setDiagnosticsHandler(
        _ handler: (@Sendable (String, [String: Int]) async -> Void)?
    ) async {
        diagnostics = handler
    }

    // MARK: - Connection check

    /// Confirms the bucket is reachable with these credentials by writing,
    /// reading, and deleting a small object, and reports whether the service
    /// rejects a second conditional write as notebook setup needs.
    public func checkConnection() async throws -> S3ConnectionReport {
        let key = root + "connection-checks/" + UUID().uuidString.lowercased()
        let body = Data("meh.md connection check".utf8)
        var first = try await client.put(key, body, ifNoneMatch: true)
        if first == .conditionUnsupported {
            _ = try await client.put(key, body)
        } else {
            first = .stored
        }
        defer { Task { [client] in try? await client.delete(key) } }
        guard try await client.get(key) == body else {
            throw S3SyncTransportError.invalidResponse
        }
        let second = first == .conditionUnsupported
            ? first : try await client.put(key, body, ifNoneMatch: true)
        let existing = try await loadSeed()
        return S3ConnectionReport(
            supportsConditionalWrites: second == .alreadyExists,
            existingNotebookID: existing?.notebookID,
            existingNoteCount: try await latestCatalog(seed: existing)
                .map(NotebookSyncCoordinator.activeNoteCount) ?? 0
        )
    }

    // MARK: - Layout

    private var seedKey: String { root + "seed.json" }
    private var formatKey: String { root + "format.json" }

    private func logPrefix(_ device: String) -> String { root + "log/" + device + "/" }

    private func recordKey(_ record: SyncRecord) -> String {
        Self.recordKey(root: root, Manifest.Entry(record))
    }

    private static func documentPrefix(root: String, _ document: UUID) -> String {
        root + "records/" + document.uuidString.lowercased() + "/"
    }

    private static func recordKey(root: String, _ entry: Manifest.Entry) -> String {
        documentPrefix(root: root, entry.document) + entry.id
            + (entry.changes == true ? changesSuffix : ".json")
    }

    /// Change records end in this, so a listing shows which documents still
    /// have a full copy.
    private static let changesSuffix = ".changes.json"

    private func reserveLogKey() throws -> String {
        var state = try loadDevice()
        let sequence = state.nextSequence
        // Saved before the upload: a crash leaves a gap, never a reused key
        // that a reader could already have passed.
        state.nextSequence += 1
        device = state
        try saveDevice()
        return logPrefix(state.deviceID) + String(format: "%020llu", sequence) + ".json"
    }

    /// A restored backup or a copied app container brings the same device
    /// ID to a second installation. A taken log key means that happened,
    /// so this installation continues under a new ID instead of
    /// overwriting the other one's entries.
    private func writeLog(_ body: Data) async throws {
        for _ in 0..<3 {
            let key = try reserveLogKey()
            switch try await client.put(key, body, ifNoneMatch: true) {
            case .stored:
                return
            case .conditionUnsupported:
                _ = try await client.put(key, body)
                return
            case .alreadyExists:
                // A retried write can find the entry its first try stored.
                if try await client.get(key) == body { return }
                var state = try loadDevice()
                state.deviceID = UUID().uuidString.lowercased()
                state.nextSequence = 1
                device = state
                try saveDevice()
                await diagnostics?("s3_device_id_renewed", [:])
            }
        }
        throw SyncError.unavailable(String(localized: "The S3 storage did not accept a new sync log entry."))
    }

    /// The stored catalog snapshots merged, for counting what a folder holds.
    private func latestCatalog(seed: SyncRecord?) async throws -> SyncRecord? {
        guard let seed, let notebookID = seed.notebookID, let snapshot = seed.catalogSnapshot
        else { return nil }
        let merged = try NotebookCatalogDocument(snapshot: snapshot, forSync: true)
        let client = client
        let objects = try await client.listAll(prefix: Self.documentPrefix(root: root, notebookID))
        let bodies = try await concurrentMap(objects.map(\.key)) { try await client.get($0) }
        for case let data? in bodies {
            guard let record = try? JSONDecoder().decode(SyncRecord.self, from: data),
                  let catalog = record.catalogSnapshot,
                  let document = try? NotebookCatalogDocument(snapshot: catalog, forSync: true)
            else { continue }
            try? merged.merge(document)
        }
        return SyncRecord(catalog: merged.snapshot())
    }

    private func loggedRecordIDs() async throws -> Set<String> {
        let client = client
        let keys = try await client.listAll(prefix: root + "log/").map(\.key)
        let manifests = try await concurrentMap(keys) { key in
            try await client.get(key).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
        }
        return Set(manifests.compactMap { $0 }.flatMap { $0.records.map(\.id) })
    }

    private func listDevices() async throws -> [String] {
        let prefix = root + "log/"
        var devices: [String] = []
        var token: String?
        repeat {
            let page = try await client.list(
                prefix: prefix, delimiter: "/", continuationToken: token
            )
            devices += page.commonPrefixes.map {
                String($0.dropFirst(prefix.count).dropLast())
            }
            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil
        return devices.filter { !$0.isEmpty && !$0.contains("/") }.sorted()
    }

    // MARK: - Remote state

    private func loadSeed() async throws -> SyncRecord? {
        if let seed { return seed }
        guard let data = try await client.get(seedKey) else { return nil }
        let record = try Self.decodeSeed(data)
        seed = record
        return record
    }

    /// The seed is kept for the whole launch, but the folder may have been
    /// wiped since, or set up again by another device.
    private func checkSeed() async throws {
        guard let seed else { return }
        var data = try await client.get(seedKey)
        if data == nil {
            // Otherwise the next device to join would start a different
            // notebook here.
            let body = try JSONEncoder().encode(seed)
            formatVersion = 1
            try await raiseFormat(for: [seed])
            if try await client.put(seedKey, body, ifNoneMatch: true) == .conditionUnsupported,
               try await client.get(seedKey) == nil {
                _ = try await client.put(seedKey, body)
            }
            try await writeFormatIfMissing()
            restoredSeed = true
            pendingEvents.append("s3_seed_restored")
            // Another device may have stored its own seed first.
            data = try await client.get(seedKey)
        }
        guard let data else {
            throw SyncError.unavailable(String(localized: "The S3 storage did not keep the notebook."))
        }
        guard try Self.decodeSeed(data).notebookID == seed.notebookID else {
            // Another notebook was set up here. Nothing more is written; the
            // next exchange reads its seed and reports the conflict.
            self.seed = nil
            throw SyncError.identityConflict
        }
    }

    private static func decodeSeed(_ data: Data) throws -> SyncRecord {
        let record: SyncRecord
        do {
            record = try JSONDecoder().decode(SyncRecord.self, from: data)
            try validate(record)
        } catch let error as SyncError {
            if case .updateRequired = error { throw error }
            throw SyncError.invalidRecord
        } catch { throw SyncError.invalidRecord }
        guard record.kind == .catalog else { throw SyncError.invalidRecord }
        return record
    }

    private func requireNotebookID() async throws -> UUID {
        guard let notebookID = try await loadSeed()?.notebookID else {
            throw SyncError.invalidRecord
        }
        return notebookID
    }

    private func refreshPurged() async throws {
        let prefix = root + "purged/"
        for object in try await client.listAll(prefix: prefix) {
            if let id = UUID(uuidString: String(object.key.dropFirst(prefix.count))) {
                purged.insert(id)
            }
        }
    }

    private func checkFormat() async throws {
        guard !formatChecked else { return }
        if let data = try await client.get(formatKey) {
            guard let format = try? JSONDecoder().decode(Format.self, from: data) else {
                // A record with another shape was written by a newer app.
                // Anything else is damage.
                guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
                    throw SyncError.invalidRecord
                }
                throw SyncError.updateRequired(
                    requiredVersion: NotebookSyncFormat.supportedVersion + 1)
            }
            try NotebookSyncFormat.requireSupported(format.minimumReaderVersion)
            try NotebookSyncFormat.requireSupported(format.minimumWriterVersion)
            formatVersion = max(format.minimumReaderVersion, format.minimumWriterVersion)
        } else {
            // A wiped folder has no record; whoever sets it up writes one.
            formatVersion = 1
        }
        formatChecked = true
    }

    /// A catalog in a newer format raises the folder's format record before
    /// any device can see it, so an older device stops at the record
    /// instead of first writing beside a catalog it can't read. The record
    /// only ever goes up.
    private func raiseFormat(for records: [SyncRecord]) async throws {
        let required = records.filter { $0.kind == .catalog }
            .compactMap { try? NotebookSyncFormat.version(of: $0) }.max() ?? 1
        guard required > formatVersion else { return }
        let body = try JSONEncoder().encode(
            Format(minimumReaderVersion: required, minimumWriterVersion: required))
        _ = try await client.put(formatKey, body)
        formatVersion = required
    }

    private func writeFormatIfMissing() async throws {
        // A service that ignores If-None-Match would overwrite the record and
        // raise the folder's minimum to this device's version.
        if try await client.get(formatKey) != nil { return }
        // Every version reads a notebook without files. A catalog with
        // files raises the record before it is stored; see `raiseFormat`.
        let current = Format(minimumReaderVersion: 1, minimumWriterVersion: 1)
        let body = try JSONEncoder().encode(current)
        if try await client.put(formatKey, body, ifNoneMatch: true) == .conditionUnsupported,
           try await client.get(formatKey) == nil {
            _ = try await client.put(formatKey, body)
        }
    }

    // MARK: - Local state

    private func loadDevice() throws -> DeviceState {
        if let device { return device }
        var state: DeviceState
        do {
            state = try JSONDecoder().decode(DeviceState.self, from: Data(contentsOf: stateURL))
            if state.scope != scope { state = DeviceState(scope: scope) }
        } catch CocoaError.fileReadNoSuchFile {
            state = DeviceState(scope: scope)
        } catch is DecodingError {
            // The file only holds this device's log position and statistics.
            // A new device ID starts a new log, as after a restored backup.
            state = DeviceState(scope: scope)
            pendingEvents.append("s3_device_state_renewed")
        }
        device = state
        try saveDevice()
        return state
    }

    private func saveDevice() throws {
        guard let device else { return }
        try SyncFileIO.replace(JSONEncoder().encode(device), at: stateURL)
    }

    private func reportPendingEvents() async {
        let events = pendingEvents
        pendingEvents = []
        for event in events { await diagnostics?(event, [:]) }
    }

    private func noteSnapshotSeen(_ record: SyncRecord, bytes: Int) {
        guard countedIDs.insert(record.id).inserted else { return }
        guard var state = try? loadDevice() else { return }
        let key = record.snapshot.noteID.uuidString
        let count = (state.snapshotCounts[key] ?? 0) + 1
        state.snapshotCounts[key] = count
        if count > 1 {
            state.retainedBytes += bytes
            state.hasNewSnapshots = true
        }
        device = state
    }

    private func acquireWriteLock() async {
        guard isWriting else {
            isWriting = true
            return
        }
        await withCheckedContinuation { writeWaiters.append($0) }
    }

    private func releaseWriteLock() {
        if writeWaiters.isEmpty {
            isWriting = false
        } else {
            writeWaiters.removeFirst().resume()
        }
    }

    // MARK: - Encoding

    private func decodeCursor(_ value: String?) throws -> Cursor {
        guard let value else { return Cursor(scope: scopeDigest, positions: [:]) }
        guard value.hasPrefix("s3v1."),
              let data = Data(base64Encoded: String(value.dropFirst(5))),
              let cursor = try? JSONDecoder().decode(Cursor.self, from: data),
              cursor.scope == scopeDigest else { throw SyncError.invalidCursor }
        return cursor
    }

    private func encodeCursor(_ cursor: Cursor) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return "s3v1." + (try encoder.encode(cursor)).base64EncodedString()
    }

    private var scopeDigest: String {
        String(SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }
            .joined().prefix(16))
    }

    private static func decodeRecord(_ data: Data, expected: Manifest.Entry) throws -> SyncRecord {
        do {
            let record = try JSONDecoder().decode(SyncRecord.self, from: data)
            guard record.id == expected.id, record.kind == expected.kind,
                  record.snapshot.noteID == expected.document,
                  record.isChanges == (expected.changes == true) else {
                throw SyncError.invalidRecord
            }
            try validate(record)
            return record
        } catch let error as SyncError {
            if case .updateRequired = error { throw error }
            throw SyncError.invalidRecord
        } catch { throw SyncError.invalidRecord }
    }

    private static func validate(_ record: SyncRecord) throws {
        do {
            guard record.protocolVersion == 2, record.notebookID != nil else {
                throw SyncError.invalidRecord
            }
            try record.validate()
        } catch let error as SyncError {
            if case .updateRequired = error { throw error }
            throw SyncError.invalidRecord
        } catch { throw SyncError.invalidRecord }
    }

    // MARK: - Stored formats

    private struct DeviceState: Codable {
        var version = 1
        var scope: String
        var deviceID = UUID().uuidString.lowercased()
        var nextSequence: UInt64 = 1
        var lastCleanup: Date?
        var snapshotCounts: [String: Int] = [:]
        var retainedBytes = 0
        var hasNewSnapshots = false
        /// Notes this device marked as purged whose bodies may remain.
        var unswept: Set<UUID> = []
        /// Records and log entries that could not be understood.
        var unreadable: Set<Manifest.Entry> = []
        var unreadableLogs: Set<String> = []
        /// When the stored documents were last compared with what this
        /// device uploaded.
        var lastVerified: Date?

        init(scope: String) { self.scope = scope }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = try values.decode(Int.self, forKey: .version)
            scope = try values.decode(String.self, forKey: .scope)
            deviceID = try values.decode(String.self, forKey: .deviceID)
            nextSequence = try values.decode(UInt64.self, forKey: .nextSequence)
            lastCleanup = try values.decodeIfPresent(Date.self, forKey: .lastCleanup)
            snapshotCounts = try values.decode([String: Int].self, forKey: .snapshotCounts)
            retainedBytes = try values.decode(Int.self, forKey: .retainedBytes)
            hasNewSnapshots = try values.decode(Bool.self, forKey: .hasNewSnapshots)
            // Saved by builds before it existed.
            unswept = try values.decodeIfPresent(Set<UUID>.self, forKey: .unswept) ?? []
            unreadable = try values.decodeIfPresent(
                Set<Manifest.Entry>.self, forKey: .unreadable) ?? []
            unreadableLogs = try values.decodeIfPresent(
                Set<String>.self, forKey: .unreadableLogs) ?? []
            lastVerified = try values.decodeIfPresent(Date.self, forKey: .lastVerified)
        }
    }

    private struct Manifest: Codable {
        struct Entry: Codable, Hashable, Sendable {
            let id: String
            let document: UUID
            let kind: SyncDocumentKind
            /// Set for a change record, stored under its own key ending.
            var changes: Bool? = nil

            init(_ record: SyncRecord) {
                self.init(id: record.id, document: record.snapshot.noteID, kind: record.kind,
                          changes: record.isChanges ? true : nil)
            }

            init(id: String, document: UUID, kind: SyncDocumentKind, changes: Bool? = nil) {
                self.id = id
                self.document = document
                self.kind = kind
                self.changes = changes
            }
        }

        var version = 1
        var records: [Entry]
    }

    private struct Format: Codable {
        let minimumReaderVersion: UInt64
        let minimumWriterVersion: UInt64
    }

    private struct Cursor: Codable {
        let scope: String
        var positions: [String: String]
        /// Unreadable objects read again for this page.
        var recovered: [Manifest.Entry]?
        var recoveredLogs: [String]?
    }
}

/// What a connection check learned about a bucket.
public struct S3ConnectionReport: Equatable, Sendable {
    /// False for services that ignore or reject `If-None-Match`. Two devices
    /// that set up sync at the same moment could then disagree.
    public let supportsConditionalWrites: Bool
    /// The notebook already stored under this prefix, if any.
    public let existingNotebookID: UUID?
    /// Notes outside Trash in that notebook.
    public let existingNoteCount: Int
}

/// Runs `body` for every item with a few requests in flight, keeping order.
private func concurrentMap<Item: Sendable, Output: Sendable>(
    _ items: [Item], limit: Int = S3SyncTransport.concurrency,
    _ body: @escaping @Sendable (Item) async throws -> Output
) async rethrows -> [Output] {
    guard !items.isEmpty else { return [] }
    return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
        var results = [Output?](repeating: nil, count: items.count)
        var next = 0
        for _ in 0..<min(limit, items.count) {
            let index = next
            group.addTask { (index, try await body(items[index])) }
            next += 1
        }
        while let (index, output) = try await group.next() {
            results[index] = output
            if next < items.count {
                let index = next
                group.addTask { (index, try await body(items[index])) }
                next += 1
            }
        }
        return results.map { $0! }
    }
}

extension S3SyncTransport: NotebookAttachmentSyncTransport {
    public func attachmentTransport() async throws -> any NotebookAttachmentTransport {
        S3AttachmentTransport(client: client, prefix: root + "attachments/")
    }
}

/// One object per file under the notebook's folder. Large files go
/// straight between disk and the bucket.
struct S3AttachmentTransport: NotebookAttachmentTransport {
    let client: any S3Client
    let prefix: String

    private func key(_ id: UUID, _ notebookID: UUID) -> String {
        prefix + notebookID.uuidString.lowercased() + "/" + id.uuidString.lowercased()
    }

    func upload(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID, from file: URL
    ) async throws {
        try await client.putFile(
            key(descriptor.id, notebookID), from: file, sha256: descriptor.content.sha256)
    }

    func download(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID,
        into accept: @Sendable (URL) async throws -> Void
    ) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        guard try await client.getFile(key(descriptor.id, notebookID), to: url) else {
            throw NotebookAttachmentTransferError.notUploaded
        }
        try await accept(url)
    }

    func delete(_ ids: Set<UUID>, notebookID: UUID) async throws {
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            try await client.delete(key(id, notebookID))
        }
    }
}
