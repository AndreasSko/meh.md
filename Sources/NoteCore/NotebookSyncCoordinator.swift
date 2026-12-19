import Foundation
import Observation

struct NotebookSyncState: Codable, Equatable, Sendable {
    var version = 2
    let scope: String
    var notebookID: UUID?
    var cursor: String?
    var appliedHeads: [String: Set<String>] = [:]
    var acknowledgedHeads: [String: Set<String>] = [:]
    var deletedIDs: Set<UUID> = []
    /// Bytes of change records sent since each document's last full copy.
    var changeBytes: [String: Int]?
    /// Notes whose received versions could not be applied because the copy
    /// on this device was unreadable. Once readable, they are received again.
    var skippedNotes: Set<UUID>?
}

extension NotebookSyncState {
    /// S3 keeps its own progress next to iCloud's, so a notebook can move
    /// between them or sync with both without losing either binding.
    static func fileName(forScope scope: String) -> String {
        isS3(scope) ? "notebook-sync-state-s3.json" : "notebook-sync-state.json"
    }

    static func proposalFileName(forScope scope: String) -> String {
        isS3(scope) ? "notebook-proposal-s3.json" : "notebook-proposal.json"
    }

    static let fileNames = ["notebook-sync-state.json", "notebook-sync-state-s3.json"]

    private static func isS3(_ scope: String) -> Bool { scope.hasPrefix("s3://") }
}

/// The storage already holds a different notebook. Nothing was changed;
/// the user decides whether to combine the two or use the other one.
public struct NotebookStorageMismatch: Error, Equatable, LocalizedError {
    public let scope: String
    public let notebookID: UUID
    /// Notes outside Trash, or nil when the storage could not be read.
    public let noteCount: Int?

    public init(scope: String, notebookID: UUID, noteCount: Int?) {
        self.scope = scope
        self.notebookID = notebookID
        self.noteCount = noteCount
    }

    public var errorDescription: String? {
        String(localized: "This storage already holds a different notebook. Choose in Settings › Sync what to do with it.")
    }
}

/// Notes whose files on this device are damaged. Everything else synced.
public struct NotebookUnreadableNotes: Error, Equatable, LocalizedError {
    public let noteIDs: Set<UUID>
    /// Sorted names, where the catalog still lists the notes.
    public let names: [String]

    public init(noteIDs: Set<UUID>, names: [String]) {
        self.noteIDs = noteIDs
        self.names = names
    }

    public var errorDescription: String? {
        switch names.count {
        case 0: String(localized: "A note on this device can’t be read and was not synced.")
        case 1: String(localized: "“\(names[0])” can’t be read on this device and was not synced.")
        default:
            String(localized: "“\(names[0])” and \(names.count - 1) more can’t be read on this device and were not synced.")
        }
    }
}

/// Finite whole-notebook exchanges. Cloud scheduling can invoke this same
/// coordinator later; cursor progress always follows durable document writes.
@MainActor
@Observable
public final class NotebookSyncCoordinator {
    public enum Status: Equatable, Sendable {
        case idle
        case syncing
        case pending
        case exchanged(Date)
        case failed(String)
    }

    public private(set) var status: Status = .idle
    public private(set) var progress: NotebookSyncProgress?
    @ObservationIgnored public private(set) var lastError: (any Error)?
    @ObservationIgnored private let replica: NotebookReplica
    @ObservationIgnored private let transport: any SyncTransport
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private let proposalURL: URL
    @ObservationIgnored private let diagnosticLog: NotebookSyncEventLog?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var progressMeter = NotebookSyncProgressMeter()
    @ObservationIgnored private var skippedUploadCount = 0
    @ObservationIgnored private var phaseStartedAt = ContinuousClock.now
    @ObservationIgnored private var validatedProposalCache: ValidatedProposalCache?
    /// The state file's contents, as read or written by the running exchange.
    @ObservationIgnored private var savedInExchange: NotebookSyncState?
    /// A failed write can leave new bytes visible before they are durable,
    /// so the next exchange must not trust the file until a write succeeds.
    @ObservationIgnored private var stateWritePending = false
    /// See `NotebookSyncFormat.sendsChangeRecords`.
    @ObservationIgnored public var sendsChangeRecords = NotebookSyncFormat.sendsChangeRecords

    public init(
        replica: NotebookReplica,
        transport: any SyncTransport,
        diagnosticLog: NotebookSyncEventLog? = nil
    ) {
        self.replica = replica
        self.transport = transport
        self.diagnosticLog = diagnosticLog
        stateURL = replica.directory.appending(
            path: NotebookSyncState.fileName(forScope: transport.scope))
        proposalURL = replica.directory.appending(
            path: NotebookSyncState.proposalFileName(forScope: transport.scope))
    }

    /// Called with exchanges and file transfers stopped, after making a backup.
    /// Forget receipts before lifting the halt. A crash in between can only
    /// cause redundant uploads, never skip a document in the new zone.
    public func restorePurgedZone() async throws {
        guard let cloud = transport as? CloudKitSyncTransport,
              await cloud.canRestorePurgedZone, try hasDurableBinding(),
              let notebookID = replica.catalogSnapshot?.notebookID else {
            throw SyncError.identityConflict
        }
        // A missing file never reaches the decoder, so unreadableNoteIDs
        // alone cannot prove that every catalog entry has a body.
        let bodies = Set(try await replica.persistedNoteSnapshots().map(\.noteID))
        guard let catalog = replica.catalogSnapshot, catalog.notebookID == notebookID else {
            throw SyncError.identityConflict
        }
        let deleted = try replica.deletedIDs
        let missing = try NotebookCatalogDocument(snapshot: catalog).items().filter {
            $0.kind == .note && !deleted.contains($0.id) && !bodies.contains($0.id)
        }
        guard missing.isEmpty else {
            throw NotebookUnreadableNotes(
                noteIDs: Set(missing.map(\.id)), names: missing.map(\.name).sorted()
            )
        }
        let files = replica.attachmentDescriptors
        let store = replica.attachments
        try await Task.detached {
            for file in files { try store.verify(file) }
        }.value
        let old = try loadState()
        try await Self.write(NotebookSyncState(
            scope: transport.scope, notebookID: notebookID, deletedIDs: old.deletedIDs
        ), to: stateURL)
        let receipts = NotebookAttachmentSync.progressURL(in: replica.directory, scope: transport.scope)
        do { try FileManager.default.removeItem(at: receipts) }
        catch CocoaError.fileNoSuchFile { }
        try await cloud.authorizeRestore(notebookID: notebookID)
    }

    /// A local catalog is remotely joined only after its canonical V2 seed
    /// identity has been saved with this transport scope.
    public func hasDurableBinding() throws -> Bool {
        let state = try loadState()
        guard let notebookID = state.notebookID else { return false }
        return replica.catalogSnapshot?.notebookID == notebookID
    }

    /// Whether the storage holds exactly this device's catalog. Files of
    /// items deleted in it may then be removed: every device that syncs
    /// sees the deletion before it could miss the bytes.
    public func isCatalogAcknowledged() -> Bool {
        guard let snapshot = replica.catalogSnapshot,
              let state = try? loadState() else { return false }
        return state.acknowledgedHeads["catalog:\(snapshot.notebookID.uuidString)"]
            == snapshot.heads
    }

    /// Reads an existing local binding without account discovery or network work.
    /// A provisional state without an accepted notebook has no bound scope.
    /// `likeScope` picks the backend whose binding to read; iCloud by default.
    public static func boundScope(
        for replica: NotebookReplica, likeScope: String = ""
    ) throws -> String? {
        let url = replica.directory.appending(
            path: NotebookSyncState.fileName(forScope: likeScope))
        let state: NotebookSyncState
        do {
            state = try JSONDecoder().decode(
                NotebookSyncState.self, from: Data(contentsOf: url)
            )
        } catch CocoaError.fileReadNoSuchFile { return nil }
        guard state.version == 2,
              !state.scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SyncError.invalidRecord }
        guard let notebookID = state.notebookID else { return nil }
        guard replica.catalogSnapshot?.notebookID == notebookID else {
            throw SyncError.identityConflict
        }
        return state.scope
    }

    public func synchronize() async {
        guard !inFlight else { return }
        let startedAt = Date()
        inFlight = true
        progressMeter = NotebookSyncProgressMeter()
        skippedUploadCount = 0
        progress = nil
        status = .syncing
        lastError = nil
        diagnosticLog?.record("pass_start")
        updateProgress(
            phase: .checking,
            receivedRecords: 0,
            completedNotes: 0,
            totalNotes: 0
        )
        defer {
            inFlight = false
            if let previous = progress {
                progress = NotebookSyncProgress(
                    phase: previous.phase,
                    receivedRecords: previous.receivedRecords,
                    completedNotes: previous.completedNotes,
                    totalNotes: previous.totalNotes,
                    lastProgressAt: previous.lastProgressAt,
                    overallFraction: previous.overallFraction,
                    completedUnits: previous.completedUnits,
                    totalUnits: previous.totalUnits
                )
            }
        }
        await transport.setReceiveActivityHandler { [weak self] activity in
            await self?.updateReceiveActivity(activity)
        }
        await transport.setCleanupProgressHandler { [weak self] work in
            await self?.updateCleanupProgress(work)
        }
        // Stays attached after the pass: CKSyncEngine also delivers changes
        // on its own schedule, and those must show up in the log too.
        await transport.setDiagnosticsHandler { [weak diagnosticLog] event, counts in
            await diagnosticLog?.record(event, counts: counts)
        }
        do {
            try await exchange()
            let isPending = status == .pending
            diagnosticLog?.record(
                "pass_end",
                counts: [
                    "durationMilliseconds": Self.durationMilliseconds(since: startedAt),
                    "pending": isPending ? 1 : 0,
                    "receivedRecords": progress?.receivedRecords ?? 0,
                    "uploadedNotes": progress?.completedNotes ?? 0,
                ]
            )
            if isPending { diagnosticLog?.record("pass_pending") }
            progress = nil
        } catch {
            let failure = namedOversizedError(error)
            lastError = failure
            diagnosticLog?.record(
                "pass_error:" + NotebookSyncEventLog.errorCode(failure),
                counts: [
                    "durationMilliseconds": Self.durationMilliseconds(since: startedAt)
                ]
            )
            status = .failed(failure.localizedDescription)
        }
        await transport.endExchange()
        await transport.setReceiveActivityHandler(nil)
        await transport.setCleanupProgressHandler(nil)
        await diagnosticLog?.flush()
    }

    /// Reads only local transport metadata; it never discovers cleanup plans.
    public func snapshotMaintenanceStatus() async throws -> SyncSnapshotMaintenanceStatus? {
        guard let notebookID = try loadState().notebookID else { return nil }
        return try await transport.snapshotMaintenanceStatus(notebookID: notebookID)
    }

    /// Optional maintenance owns no sync progress or successful-exchange state.
    /// The workspace cancels and awaits this task before starting another sync.
    public func cleanupSnapshots() async throws -> SyncSnapshotCleanupReport {
        guard !inFlight, case .exchanged = status,
              let notebookID = try loadState().notebookID else {
            throw SyncError.unavailable(String(localized: "Sync notes before cleaning up extra sync copies."))
        }
        try Task.checkCancellation()
        inFlight = true
        defer { inFlight = false }
        await transport.setDiagnosticsHandler { [weak diagnosticLog] event, counts in
            await diagnosticLog?.record(event, counts: counts)
        }
        diagnosticLog?.record("snapshot_maintenance_start")
        do {
            let report = try await transport.cleanupRedundantSnapshots(notebookID: notebookID)
            diagnosticLog?.record("snapshot_maintenance_end", counts: [
                "deleted": report.deletedSnapshotCount,
                "compressedBytes": report.deletedCompressedPayloadBytes,
            ])
            await diagnosticLog?.flush()
            return report
        } catch {
            diagnosticLog?.record("snapshot_maintenance_error:" + NotebookSyncEventLog.errorCode(error))
            await diagnosticLog?.flush()
            throw error
        }
    }

    /// Reads every catalog snapshot the storage holds and merges them onto
    /// the seed. Note bodies are skipped; the normal exchange applies them.
    /// A count may come from a partial read. Joining needs every catalog
    /// change, or items deleted there could be added back, so it fails
    /// instead when a page or record can't be used.
    private func latestRemoteCatalog(
        seed: SyncRecord, requireComplete: Bool = false
    ) async throws -> SyncRecord {
        guard let seedSnapshot = seed.catalogSnapshot else { throw SyncError.invalidRecord }
        let merged = try NotebookCatalogDocument(snapshot: seedSnapshot, forSync: true)
        let incomplete = SyncError.unavailable(
            String(localized: "The notebook in this storage couldn’t be read completely. Try again."))
        try await transport.beginExchange()
        var cursor: String?
        var complete = false
        for _ in 0..<1_000 {
            try Task.checkCancellation()
            let page = try await transport.fetch(after: cursor)
            for record in page.records where record.kind == .catalog
                && record.notebookID == seed.notebookID {
                do {
                    guard let snapshot = record.catalogSnapshot else { throw SyncError.invalidRecord }
                    try merged.merge(NotebookCatalogDocument(snapshot: snapshot, forSync: true))
                } catch {
                    if requireComplete { throw incomplete }
                }
            }
            if !page.hasMore { complete = true; break }
            if page.cursor == cursor { break }
            cursor = page.cursor
        }
        if requireComplete && !complete { throw incomplete }
        return SyncRecord(catalog: merged.snapshot())
    }

    nonisolated static func activeNoteCount(in record: SyncRecord) -> Int {
        guard let snapshot = record.catalogSnapshot,
              let catalog = try? NotebookCatalogDocument(snapshot: snapshot, forSync: true),
              let placements = try? catalog.placements() else { return 0 }
        return placements.count { $0.item.kind == .note && !$0.isInTrash }
    }

    private func namedOversizedError(_ error: any Error) -> any Error {
        guard let documentID = SyncBackends.oversizedDocumentID(in: error) else {
            return error
        }
        var displayName: String?
        if let snapshot = replica.catalogSnapshot,
           let catalog = try? NotebookCatalogDocument(snapshot: snapshot) {
            if documentID == snapshot.notebookID {
                displayName = "Notebook catalog"
            } else if let items = try? catalog.items() {
                displayName = items.first { $0.id == documentID }?.name
            }
        }
        return SyncBackends.naming(error, displayName: displayName)
    }

    private func exchange() async throws {
        try await replica.load()
        var state = try loadState()
        // A missing file is written even when the state is still empty.
        savedInExchange = !stateWritePending
            && FileManager.default.fileExists(atPath: stateURL.path) ? state : nil
        defer { savedInExchange = nil }
        try replica.validateOfflineJoinScope(transport.scope)
        diagnosticLog?.record(
            "checkpoints_loaded",
            counts: [
                "acknowledgedDocuments": state.acknowledgedHeads.count,
                "appliedDocuments": state.appliedHeads.count,
                "cursorPresent": state.cursor == nil ? 0 : 1,
            ]
        )
        // Bind before any network mutation. Deletions survive a catalog
        // rollback and are reapplied before old files can be republished.
        try await replica.rememberDeletions(state.deletedIDs)
        state.deletedIDs.formUnion(try replica.deletedIDs)
        try await save(state)
        let proposal = try durableProposal()
        let bootstrapRecord =
            replica.catalogSnapshot.map { SyncRecord(catalog: $0) } ?? proposal.record
        if let expected = state.notebookID, expected != bootstrapRecord.notebookID {
            throw SyncError.identityConflict
        }
        updateProgress(phase: .checking, waiting: true)
        diagnosticLog?.record("bootstrap_start")
        let seed = try await transport.bootstrap(proposing: bootstrapRecord)
        diagnosticLog?.record("bootstrap_end")
        updateProgress(phase: .checking)
        guard seed.protocolVersion == 2, seed.kind == .catalog,
            let notebookID = seed.notebookID
        else { throw SyncError.invalidRecord }
        if let expected = state.notebookID, expected != notebookID {
            throw SyncError.identityConflict
        }
        // A notebook joined elsewhere, such as in iCloud, cannot take over
        // another notebook's storage. Fail before changing anything.
        if state.notebookID == nil, let current = replica.catalogSnapshot,
           current.notebookID != notebookID,
           try !replica.mayJoinAnotherNotebook(in: transport.scope, notebookID: notebookID) {
            let latest = try? await latestRemoteCatalog(seed: seed)
            throw NotebookStorageMismatch(
                scope: transport.scope, notebookID: notebookID,
                noteCount: latest.map(Self.activeNoteCount)
            )
        }
        // Acceptance validates the record or reuses an exact, durable match.
        if state.notebookID == nil {
            // A chosen notebook is joined in its current state, so shared
            // items are not added twice and this device's deletions only
            // skip what it really holds. The seed is just the first version.
            let current = replica.catalogSnapshot
            let chosen = try current.map { $0.notebookID != notebookID } ?? false
                && replica.hasOtherNotebookChoice(for: transport.scope)
            let incoming = chosen
                ? try await latestRemoteCatalog(seed: seed, requireComplete: true) : seed
            try await replica.acceptFirstSyncSeed(
                seed, latest: incoming, scope: transport.scope)
            if current?.notebookID != notebookID {
                // Deletions remembered for the old notebook must not be
                // replayed onto the one it joined; the join carried over
                // those that apply.
                state.deletedIDs = try replica.deletedIDs
            }
        } else {
            let before = replica.catalogSnapshot?.heads
            try await replica.acceptSeed(seed)
            recordCatalogAcceptance(seed, before: before)
        }
        state.notebookID = notebookID
        try await save(state)
        try replica.completeFirstSyncJoin(scope: transport.scope, notebookID: notebookID)
        let remembered = state.deletedIDs.union(try replica.deletedIDs)
        let checkpoints = state.appliedHeads.merging(state.acknowledgedHeads) { $0.union($1) }
        diagnosticLog?.record("history_check_start", counts: ["checkpoints": checkpoints.count])
        let (hasHistory, historyScan) = try await replica.checkHistory(
            checkpoints, deleted: remembered,
            scanProgress: { [weak self] completed, total in
                self?.updateProgress(
                    phase: .checking, phaseFraction: 0.5 * Self.fraction(completed, total),
                    completedUnits: completed, totalUnits: total
                )
            },
            progress: { [weak self] completed, total in
                self?.updateProgress(
                    phase: .checking, phaseFraction: 0.5 + 0.5 * Self.fraction(completed, total),
                    completedUnits: completed, totalUnits: total
                )
            }
        )
        diagnosticLog?.record("history_check_end", counts: ["matched": hasHistory ? 1 : 0])
        // A note that was unreadable when its newer versions arrived is
        // readable again, for example after the user restored it.
        let readableAgain = (state.skippedNotes ?? []).subtracting(replica.unreadableNoteIDs)
        if !readableAgain.isEmpty {
            diagnosticLog?.record("replay_recovered_notes", counts: ["notes": readableAgain.count])
            state.skippedNotes?.subtract(readableAgain)
        }
        // Held change records damaged on disk are received again, too.
        let damagedHeldChanges = replica.damagedHeldChanges
        if !hasHistory || !readableAgain.isEmpty || !damagedHeldChanges.isEmpty {
            diagnosticLog?.record("replay_missing_history")
            state.cursor = nil
            state.appliedHeads = [:]
            state.acknowledgedHeads = [:]
            state.changeBytes = nil
            try await save(state)
            try replica.removeDamagedHeldChanges(damagedHeldChanges)
        }

        // The latest scan of every stored note. Only received records that
        // change a file need a new one; the outgoing records come from it
        // too. Edits saved since still show in the final scan, which marks
        // the pass pending.
        var latestScan = historyScan
        try await transport.beginExchange()
        var replayedInvalidCursor = false
        var pages = 0
        updateProgress(phase: .receiving, waiting: true)
        while true {
            try Task.checkCancellation()
            let page: SyncPage
            updateProgress(phase: .receiving, waiting: true, clearUnits: true)
            diagnosticLog?.record("page_fetch_start", counts: ["page": pages + 1])
            do { page = try await transport.fetch(after: state.cursor) } catch SyncError
                .invalidCursor where !replayedInvalidCursor
            {
                diagnosticLog?.record("replay_invalid_cursor")
                state.cursor = nil
                try await save(state)
                replayedInvalidCursor = true
                continue
            }
            diagnosticLog?.record("page_fetch_returned", counts: [
                "page": pages + 1, "records": page.records.count,
                "hasMore": page.hasMore ? 1 : 0,
            ])
            updateProgress(phase: .receiving, completedUnits: 0, totalUnits: page.records.count)
            var applied = 0
            for record in page.records {
                updateProgress(
                    phase: .receiving,
                    activeNoteIDs: record.kind == .note ? [record.snapshot.noteID] : []
                )
                let before = replica.catalogSnapshot?.heads
                do {
                    try await replica.apply(record)
                } catch NotebookReplicaError.noteUnavailable(let id)
                    where record.kind == .note && id == record.snapshot.noteID {
                    // One damaged note must not stop the others. Saved with
                    // this page's cursor, so the version is received again.
                    state.skippedNotes = (state.skippedNotes ?? []).union([id])
                    diagnosticLog?.record("note_unreadable_skipped")
                } catch SyncError.invalidRecord where record.isChanges {
                    // Its changes only show as damaged once applied. Like
                    // any damaged record, it must not stop sync.
                    diagnosticLog?.record("change_record_skipped")
                }
                if record.kind == .catalog { recordCatalogAcceptance(record, before: before) }
                applied += 1
                updateProgress(
                    phase: .receiving,
                    receivedRecords: (progress?.receivedRecords ?? 0) + 1,
                    // Only the final page has a known remaining denominator.
                    // Leave room for the durable page checkpoint below.
                    phaseFraction: page.hasMore ? nil
                        : 0.9 * Self.fraction(applied, page.records.count),
                    completedUnits: applied, totalUnits: page.records.count
                )
            }
            diagnosticLog?.record("page_applied")
            if page.hasMore && page.cursor == state.cursor { throw SyncError.invalidCursor }
            // Records the files already held, such as this device's own
            // uploads coming back, leave them as they were.
            let scannedHeads = Dictionary(uniqueKeysWithValues: latestScan.all.map {
                ($0.documentKey, $0.snapshot.heads)
            })
            if page.records.contains(where: {
                scannedHeads[$0.documentKey] != $0.snapshot.heads
            }) {
                latestScan = try await replica.scanRecords(includeUnlisted: true)
            }
            let persisted = latestScan.all
            let persistedByKey = Dictionary(
                uniqueKeysWithValues: persisted.map { ($0.documentKey, $0) })
            var exactAcknowledgements = 0
            for record in page.records
            where persistedByKey[record.documentKey]?.snapshot.heads == record.snapshot.heads {
                state.acknowledgedHeads[record.documentKey] = record.snapshot.heads
                exactAcknowledgements += 1
            }
            state.appliedHeads = Dictionary(
                uniqueKeysWithValues: persisted.map { ($0.documentKey, $0.snapshot.heads) })
            state.deletedIDs.formUnion(try replica.deletedIDs)
            state.cursor = page.cursor
            try await save(state)
            diagnosticLog?.record(
                "page_received",
                counts: [
                    "catalogs": page.records.count { $0.kind == .catalog },
                    "exactAcknowledgements": exactAcknowledgements,
                    "notes": page.records.count { $0.kind == .note },
                    "records": page.records.count,
                ]
            )
            pages += 1
            if !page.hasMore {
                updateProgress(phase: .receiving, phaseFraction: 1)
                break
            }
            if pages >= 1_000 {
                throw SyncError.unavailable(
                    String(localized: "Notebook sync paused after too many pages. Retry to continue."))
            }
        }

        if let stored = try await transport.storedDocumentIDs(notebookID: notebookID) {
            // The storage lost every copy of these documents. Forgetting
            // their acknowledgement uploads them again below.
            let lost = state.acknowledgedHeads.keys.filter { key in
                key.split(separator: ":").last.flatMap { UUID(uuidString: String($0)) }
                    .map { !stored.contains($0) } ?? false
            }
            if !lost.isEmpty {
                diagnosticLog?.record("storage_missing_documents", counts: ["documents": lost.count])
                for key in lost { state.acknowledgedHeads[key] = nil }
                try await save(state)
            }
        }
        let changeFormat = sendsChangeRecords
            ? try await transport.changeRecordFormat() : .unsupported
        if changeFormat == .needsFormat {
            // The catalog is published below, which raises the storage's
            // format. Change records follow from the next pass on.
            if try replica.catalogFormat < 3 {
                try await replica.raiseCatalogFormat(to: 3)
                diagnosticLog?.record("catalog_format_raised", counts: ["format": 3])
                latestScan = try await replica.scanRecords(includeUnlisted: true)
            } else if let catalog = latestScan.listed.first(where: { $0.kind == .catalog }) {
                // An older app's write lowered the format again after this
                // catalog went out, so send it once more.
                diagnosticLog?.record("catalog_format_restored")
                state.acknowledgedHeads[catalog.documentKey] = nil
            }
        }
        updateProgress(phase: .comparing)
        diagnosticLog?.record("outgoing_scan_start")
        let outgoing = latestScan.listed
        diagnosticLog?.record("outgoing_scan_end", counts: ["records": outgoing.count])
        let catalogNotes = try await replica.catalogNoteCounts()
        diagnosticLog?.record("catalog_notes", counts: [
            "listed": catalogNotes.listed,
            "withoutBody": catalogNotes.withoutBody,
        ])
        let pendingNotes = outgoing.filter {
            $0.kind == .note
                && state.acknowledgedHeads[$0.documentKey] != $0.snapshot.heads
        }
        let pendingCatalog = outgoing.first {
            $0.kind == .catalog
                && state.acknowledgedHeads[$0.documentKey] != $0.snapshot.heads
        }
        let notes = outgoing.filter { $0.kind == .note }
        let noAcknowledgement = notes.filter {
            state.acknowledgedHeads[$0.documentKey] == nil
        }.count
        let changedSinceAcknowledgement = notes.filter {
            guard let acknowledged = state.acknowledgedHeads[$0.documentKey] else {
                return false
            }
            return acknowledged != $0.snapshot.heads
        }.count
        let matchingAppliedWithoutAcknowledgement = notes.filter {
            state.acknowledgedHeads[$0.documentKey] == nil
                && state.appliedHeads[$0.documentKey] == $0.snapshot.heads
        }.count
        diagnosticLog?.record(
            "pending_notes",
            counts: [
                "changedSinceAcknowledgement": changedSinceAcknowledgement,
                "matchingAppliedWithoutAcknowledgement":
                    matchingAppliedWithoutAcknowledgement,
                "noAcknowledgement": noAcknowledgement,
                "total": pendingNotes.count,
            ]
        )
        updateProgress(
            phase: .uploadingNotes,
            completedNotes: 0,
            totalNotes: pendingNotes.count,
            phaseFraction: pendingNotes.isEmpty ? 1 : 0,
            completedUnits: 0, totalUnits: pendingNotes.count
        )
        var oversizedError: (any Error)?
        for start in stride(from: 0, to: pendingNotes.count, by: 50) {
            try Task.checkCancellation()
            let end = min(start + 50, pendingNotes.count)
            let capturedBatch = Array(pendingNotes[start..<end])
            let deleted = try replica.deletedIDs
            var batch: [SyncRecord] = []
            for record in capturedBatch where !deleted.contains(record.snapshot.noteID) {
                batch.append(changeFormat == .accepted
                    ? await changeRecord(for: record, state: state) : record)
            }
            let skipped = capturedBatch.count - batch.count
            if skipped > 0 {
                skippedUploadCount += skipped
                state.deletedIDs.formUnion(deleted)
                try await save(state)
                updateProgress(
                    phase: .uploadingNotes,
                    totalNotes: max(0, (progress?.totalNotes ?? 0) - skipped),
                    phaseFraction: Self.fraction(
                        (progress?.completedNotes ?? 0) + skippedUploadCount, pendingNotes.count
                    ),
                    completedUnits: (progress?.completedNotes ?? 0) + skippedUploadCount
                )
            }
            guard !batch.isEmpty else { continue }
            do {
                updateProgress(
                    phase: .uploadingNotes,
                    activeNoteIDs: batch.map { $0.snapshot.noteID }
                )
                try await publish(
                    batch,
                    state: &state,
                    completedNoteCount: batch.count
                )
            } catch let error where SyncBackends.oversizedDocumentID(in: error) != nil {
                oversizedError = oversizedError ?? error
            }
        }
        if let pendingCatalog {
            updateProgress(phase: .uploadingCatalog)
            try await publish([pendingCatalog], state: &state, completedNoteCount: 0)
        }
        updateProgress(phase: .uploadingCatalog, phaseFraction: 1)
        state.deletedIDs.formUnion(try replica.deletedIDs)
        try await save(state)
        // Purge only identities represented by a remotely acknowledged catalog.
        // A deletion made during an upload remains pending until its own marker
        // has been published; removing its body earlier could strand a peer.
        if let publishedCatalog = outgoing.first(where: { $0.kind == .catalog }),
            state.acknowledgedHeads[publishedCatalog.documentKey]
                == publishedCatalog.snapshot.heads,
            let snapshot = publishedCatalog.catalogSnapshot
        {
            let deleted = try await replica.permanentlyDeletedIDs(in: snapshot)
            if !deleted.isEmpty {
                updateProgress(phase: .cleaningUp, cleanupItemCount: deleted.count)
                diagnosticLog?.record("deletion_cleanup_start", counts: ["items": deleted.count])
                // Every change is stored by now; bodies of deleted notes are
                // never delivered again and only take space. A temporary
                // cleanup failure therefore doesn't fail sync, and the next
                // pass retries it. Anything else still needs attention.
                do {
                    try await transport.purgeDeletedNotes(deleted, notebookID: notebookID)
                    diagnosticLog?.record("deletion_cleanup_end", counts: ["items": deleted.count])
                } catch where Task.isCancelled || !NotebookSyncRetryPolicy.isTransient(error) {
                    throw error
                } catch {
                    diagnosticLog?.record(
                        "deletion_cleanup_error:" + NotebookSyncEventLog.errorCode(error),
                        counts: ["items": deleted.count]
                    )
                }
            }
        }
        if let oversizedError { throw oversizedError }
        updateProgress(phase: .finalizing)
        diagnosticLog?.record("final_scan_start")
        let current = try await replica.records(progress: { [weak self] completed, total in
            self?.updateProgress(
                phase: .finalizing, phaseFraction: Self.fraction(completed, total),
                completedUnits: completed, totalUnits: total
            )
        })
        diagnosticLog?.record("final_scan_end", counts: ["records": current.count])
        let unreadable = replica.unreadableNoteIDs
        if !unreadable.isEmpty {
            diagnosticLog?.record("notes_unreadable", counts: ["notes": unreadable.count])
            let items = (try? replica.catalogSnapshot.map {
                try NotebookCatalogDocument(snapshot: $0).items()
            }) ?? []
            throw NotebookUnreadableNotes(
                noteIDs: unreadable,
                names: items.filter { unreadable.contains($0.id) }.map(\.name).sorted()
            )
        }
        status =
            current.allSatisfy { state.acknowledgedHeads[$0.documentKey] == $0.snapshot.heads }
            ? .exchanged(Date()) : .pending
        if case .exchanged = status { progressMeter.finish() }
    }

    private func publish(
        _ records: [SyncRecord],
        state: inout NotebookSyncState,
        completedNoteCount: Int
    ) async throws {
        let expectedIDs = Set(records.map(\.id))
        guard expectedIDs.count == records.count else { throw SyncError.invalidRecord }
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let startEvent = completedNoteCount > 0 ? "note_batch_start" : "catalog_batch_start"
        let resultEvent = completedNoteCount > 0 ? "note_batch_result" : "catalog_batch_result"
        diagnosticLog?.record(startEvent, counts: ["requested": records.count])
        let result: SyncBatchResult
        do {
            result = try await transport.publishBatch(records)
        } catch {
            diagnosticLog?.record(
                resultEvent,
                counts: ["acknowledged": 0, "error": 1, "requested": records.count]
            )
            throw error
        }
        diagnosticLog?.record(
            resultEvent,
            counts: [
                "acknowledged": result.acknowledgedIDs.count,
                "error": result.error == nil ? 0 : 1,
                "requested": records.count,
            ]
        )
        guard result.acknowledgedIDs.isSubset(of: expectedIDs) else {
            throw SyncError.invalidRecord
        }
        for id in result.acknowledgedIDs {
            guard let record = byID[id] else { throw SyncError.invalidRecord }
            state.acknowledgedHeads[record.documentKey] = record.snapshot.heads
            if record.isChanges {
                state.changeBytes = state.changeBytes ?? [:]
                state.changeBytes?[record.documentKey, default: 0] += record.snapshot.data.count
            } else {
                state.changeBytes?[record.documentKey] = nil
                if state.changeBytes?.isEmpty == true { state.changeBytes = nil }
            }
        }
        if !result.acknowledgedIDs.isEmpty {
            state.deletedIDs.formUnion(try replica.deletedIDs)
            try await save(state)
            diagnosticLog?.record("batch_checkpoint_saved", counts: [
                "acknowledged": result.acknowledgedIDs.count
            ])
            if completedNoteCount > 0 {
                updateProgress(
                    phase: .uploadingNotes,
                    completedNotes: (progress?.completedNotes ?? 0)
                        + result.acknowledgedIDs.count,
                    phaseFraction: Self.fraction(
                        (progress?.completedNotes ?? 0) + result.acknowledgedIDs.count
                            + skippedUploadCount,
                        progress?.totalUnits ?? progress?.totalNotes ?? 0
                    ),
                    completedUnits: (progress?.completedNotes ?? 0)
                        + result.acknowledgedIDs.count + skippedUploadCount
                )
            }
        }
        if let error = result.error { throw error }
        guard result.acknowledgedIDs == expectedIDs else {
            throw SyncError.unavailable(String(localized: "The sync service did not acknowledge every record."))
        }
    }

    /// The note's changes since the version the storage already holds, while
    /// those and earlier change records stay well below a full copy. Then a
    /// full copy, which cleanup needs before it can remove change records.
    /// Anything unexpected sends the full copy too.
    private func changeRecord(for record: SyncRecord, state: NotebookSyncState) async -> SyncRecord {
        guard record.kind == .note, let notebookID = record.notebookID,
              let base = state.acknowledgedHeads[record.documentKey], !base.isEmpty,
              base != record.snapshot.heads,
              let changes = try? await Self.changes(of: record.snapshot, since: base)
        else { return record }
        let sent = state.changeBytes?[record.documentKey] ?? 0
        guard (sent + changes.count) * 2 < record.snapshot.data.count else { return record }
        return SyncRecord(
            changes: NoteSnapshot(
                data: changes, heads: record.snapshot.heads, noteID: record.snapshot.noteID),
            since: base, notebookID: notebookID)
    }

    @concurrent nonisolated private static func changes(
        of snapshot: NoteSnapshot, since base: Set<String>
    ) async throws -> Data? {
        try NoteDocument.changes(of: snapshot, since: base)
    }

    /// `known`: this device already had exactly this catalog version, so
    /// accepting it could have been skipped. `changed`: accepting it changed
    /// the installed catalog.
    private func recordCatalogAcceptance(_ record: SyncRecord, before: Set<String>?) {
        diagnosticLog?.record("catalog_accepted", counts: [
            "known": record.snapshot.heads == before ? 1 : 0,
            "changed": replica.catalogSnapshot?.heads == before ? 0 : 1,
        ])
    }

    private func updateProgress(
        phase: NotebookSyncProgress.Phase,
        receivedRecords: Int? = nil,
        completedNotes: Int? = nil,
        totalNotes: Int? = nil,
        activeNoteIDs: [UUID] = [],
        cleanupItemCount: Int? = nil,
        phaseFraction: Double? = nil,
        completedUnits: Int? = nil,
        totalUnits: Int? = nil,
        waiting: Bool = false,
        clearUnits: Bool = false
    ) {
        let previous = progress
        let phaseChanged = previous?.phase != phase
        if phaseChanged {
            if let previous {
                let elapsed = phaseStartedAt.duration(to: .now).components
                diagnosticLog?.record("phase_end:" + previous.phase.rawValue, counts: [
                    "duration_ms": Int(elapsed.seconds * 1_000
                        + elapsed.attoseconds / 1_000_000_000_000_000)
                ])
            }
            phaseStartedAt = .now
            diagnosticLog?.record("phase_start:" + phase.rawValue)
        }
        progress = NotebookSyncProgress(
            phase: phase,
            receivedRecords: receivedRecords ?? progress?.receivedRecords ?? 0,
            completedNotes: completedNotes ?? progress?.completedNotes ?? 0,
            totalNotes: totalNotes ?? progress?.totalNotes ?? 0,
            lastProgressAt: Date(),
            activeNoteIDs: activeNoteIDs,
            cleanupItemCount: cleanupItemCount ?? (phaseChanged ? 0 : previous?.cleanupItemCount ?? 0),
            overallFraction: progressMeter.advance(phase: phase, completion: phaseFraction),
            completedUnits: completedUnits ?? (phaseChanged || clearUnits ? nil : previous?.completedUnits),
            totalUnits: totalUnits ?? (phaseChanged || clearUnits ? nil : previous?.totalUnits),
            waitingSince: waiting ? previous?.waitingSince ?? Date() : nil
        )
    }

    private func updateReceiveActivity(_ activity: SyncReceiveActivity) {
        guard inFlight, let phase = progress?.phase,
              phase == .receiving || phase == .checkingRemoteHistory else { return }
        updateProgress(
            phase: .checkingRemoteHistory,
            waiting: activity == .waitingForCloud, clearUnits: true
        )
    }

    private func updateCleanupProgress(_ work: SyncCleanupProgress) {
        guard inFlight, let phase = progress?.phase,
              phase == .cleaningUp || phase == .cleaningUpSnapshots else { return }
        let completion = Self.fraction(work.completedCount, work.totalCount)
        let phaseFraction = phase == .cleaningUp ? completion
            : work.stage == .survivorVerification ? completion * 0.5 : 0.5 + completion * 0.5
        updateProgress(phase: phase, phaseFraction: phaseFraction,
                       completedUnits: work.completedCount, totalUnits: work.totalCount)
    }

    private static func fraction(_ completed: Int, _ total: Int) -> Double {
        total > 0 ? min(1, max(0, Double(completed) / Double(total))) : 1
    }

    private static func durationMilliseconds(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1_000))
    }

    /// Unknown keys are ignored, so proposals written by builds that still
    /// migrated the single-note app decode without their obsolete fields.
    private struct Proposal: Codable {
        let scope: String
        let record: SyncRecord
    }

    private struct ValidatedProposalCache {
        let serialized: Data
        let proposal: Proposal
    }

    /// Fields of the retired single-note migration. They can hold a note
    /// body, so they are scrubbed rather than left on disk.
    private static let legacyProposalKeys = ["legacyNote", "retiredLegacyNoteID"]

    private static func containsLegacyFields(_ data: Data) throws -> Bool {
        guard let object = try JSONSerialization.jsonObject(with: data)
            as? [String: Any] else { throw SyncError.invalidRecord }
        return legacyProposalKeys.contains { object[$0] != nil }
    }

    /// Remove a single-note body left in the proposal by an older build,
    /// e.g. after permanent deletion, even when cloud setup is unavailable.
    static func removeLegacyProposalBody(in directory: URL) throws {
        let url = directory.appending(path: NotebookSyncState.proposalFileName(forScope: ""))
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return }
        guard try containsLegacyFields(data) else { return }
        let proposal = try JSONDecoder().decode(Proposal.self, from: data)
        try proposal.record.validate()
        try SyncFileIO.replace(JSONEncoder().encode(proposal), at: url)
    }

    private func durableProposal() throws -> Proposal {
        var serialized: Data
        let proposal: Proposal
        do {
            serialized = try Data(contentsOf: proposalURL)
            if let cached = validatedProposalCache,
                cached.serialized == serialized
            {
                proposal = cached.proposal
            } else {
                validatedProposalCache = nil
                let stored = try JSONDecoder().decode(
                    Proposal.self, from: serialized)
                guard stored.scope == transport.scope else {
                    throw SyncError.scopeChanged
                }
                guard stored.record.protocolVersion == 2,
                    stored.record.kind == .catalog
                else { throw SyncError.invalidRecord }
                try stored.record.validate()
                if try Self.containsLegacyFields(serialized) {
                    serialized = try JSONEncoder().encode(stored)
                    try SyncFileIO.replace(serialized, at: proposalURL)
                }
                proposal = stored
            }
        } catch CocoaError.fileReadNoSuchFile {
            validatedProposalCache = nil
            let snapshot: NotebookCatalogSnapshot
            if let existing = replica.catalogSnapshot {
                snapshot = existing
            } else {
                snapshot = try NotebookCatalogDocument().snapshot()
            }
            proposal = Proposal(
                scope: transport.scope,
                record: SyncRecord(catalog: snapshot)
            )
            try proposal.record.validate()
            serialized = try JSONEncoder().encode(proposal)
            try SyncFileIO.replace(serialized, at: proposalURL)
        }
        guard proposal.scope == transport.scope else { throw SyncError.scopeChanged }
        guard proposal.record.protocolVersion == 2, proposal.record.kind == .catalog else {
            throw SyncError.invalidRecord
        }
        // Count both the freshly read JSON and the decoded snapshot retained
        // by the proposal. Oversized catalogs are validated on every pass.
        let retainedBytes = serialized.count + proposal.record.snapshot.data.count
            + proposal.record.snapshot.heads.count * 128
        if retainedBytes <= 16 * 1_024 * 1_024 {
            validatedProposalCache = ValidatedProposalCache(
                serialized: serialized,
                proposal: proposal
            )
        } else {
            validatedProposalCache = nil
        }
        return proposal
    }

    private func loadState() throws -> NotebookSyncState {
        let state: NotebookSyncState
        do {
            state = try JSONDecoder().decode(
                NotebookSyncState.self, from: Data(contentsOf: stateURL))
        } catch CocoaError.fileReadNoSuchFile {
            return NotebookSyncState(scope: transport.scope)
        } catch is DecodingError {
            // Only sync progress lives here, and all of it can be worked
            // out again: the next exchange receives everything once more
            // and uploads what the storage does not hold.
            try FileManager.default.moveItem(at: stateURL, to: stateURL.deletingLastPathComponent()
                .appending(path: stateURL.lastPathComponent + ".damaged-\(UUID().uuidString)"))
            diagnosticLog?.record("sync_state_rebuilt")
            return NotebookSyncState(scope: transport.scope)
        }
        guard state.version == 2 else { throw SyncError.invalidRecord }
        guard state.scope == transport.scope else { throw SyncError.scopeChanged }
        if let current = replica.catalogSnapshot, let expected = state.notebookID,
            current.notebookID != expected
        {
            throw SyncError.identityConflict
        }
        return state
    }

    /// Writes are awaited in order, so progress still follows durable
    /// document writes; only the encoding and disk work leave the main
    /// thread. A state the exchange already wrote is not written again,
    /// unless its file is gone.
    private func save(_ state: NotebookSyncState) async throws {
        if let savedInExchange, savedInExchange == state,
           FileManager.default.fileExists(atPath: stateURL.path) {
            return
        }
        savedInExchange = nil
        stateWritePending = true
        try await Self.write(state, to: stateURL)
        stateWritePending = false
        savedInExchange = state
    }

    @concurrent nonisolated private static func write(
        _ state: NotebookSyncState, to url: URL
    ) async throws {
        try SyncFileIO.replace(JSONEncoder().encode(state), at: url)
    }
}
