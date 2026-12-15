import Foundation
import NoteCore
import notify

#if DEBUG
/// A per-run in-memory transport for the sync status UI fixture.
/// Delays expose real coordinator phases long enough for UI automation and
/// screen recordings to capture them. With `MEH_NOTEBOOK_SYNC_STEPS`, the
/// phases that status shows instead last until the UI test has checked
/// them, and the rest don't wait.
actor NotebookSyncStatusPreviewTransport: SyncTransport {
    nonisolated let scope: String
    private let base: InMemorySyncTransport
    private let phaseDelay: Duration
    private let steps = ProcessInfo.processInfo.environment[
        "MEH_NOTEBOOK_SYNC_STEPS"] == "1" ? NotebookSyncPreviewSteps() : nil
    private let retryDeadline: Date?
    private var receiveActivityHandler: SyncReceiveActivityHandler?

    init(
        runID: String,
        phaseDelay: Duration = .seconds(ProcessInfo.processInfo.environment[
            "MEH_NOTEBOOK_SYNC_PHASE_SECONDS"
        ].flatMap { Int($0) } ?? 5),
        retryNotBefore: Date? = nil
    ) {
        scope = "sync-status-preview-\(runID)"
        base = InMemorySyncTransport(
            scope: scope,
            store: InMemorySyncStore(),
            pageSize: 2
        )
        self.phaseDelay = phaseDelay
        retryDeadline = retryNotBefore
    }

    func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord {
        try await pause(shown: false)
        return try await base.bootstrap(proposing: record)
    }

    func publish(_ record: SyncRecord) async throws {
        try await pause()
        try await base.publish(record)
    }

    func publishBatch(_ records: [SyncRecord]) async throws -> SyncBatchResult {
        try await pause()
        return try await base.publishBatch(records)
    }

    func fetch(after cursor: String?) async throws -> SyncPage {
        try await pause()
        await receiveActivityHandler?(.checkingHistory)
        try await pause()
        return try await base.fetch(after: cursor)
    }

    func setReceiveActivityHandler(
        _ handler: SyncReceiveActivityHandler?
    ) async {
        receiveActivityHandler = handler
    }

    func purgeDeletedNotes(
        _ noteIDs: Set<UUID>, notebookID: UUID
    ) async throws {
        try await pause(shown: false)
        try await base.purgeDeletedNotes(noteIDs, notebookID: notebookID)
    }

    func cleanupRedundantSnapshots(
        notebookID: UUID
    ) async throws -> SyncSnapshotCleanupReport {
        try await pause(shown: false)
        return try await base.cleanupRedundantSnapshots(notebookID: notebookID)
    }

    func retryNotBefore() async -> Date? { retryDeadline }

    private func pause(shown: Bool = true) async throws {
        if let steps {
            if shown { await steps.next() }
        } else {
            try await Task.sleep(for: phaseDelay)
        }
    }
}

/// Ends phases on the UI test's Darwin notifications: each step ends one
/// phase, and release ends all that follow. The names carry the preview
/// run, so runs on other simulators can't end this one's phases.
actor NotebookSyncPreviewSteps {
    private var credits = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init() {
        let run = ProcessInfo.processInfo.environment["MEH_NOTEBOOK_PREVIEW_RUN"] ?? ""
        var token: Int32 = 0
        let step = notify_register_dispatch(
            "de.andreas-sk.meh-md.preview-sync.step.\(run)", &token, .main
        ) { [weak self] _ in
            Task { await self?.advance() }
        }
        let release = notify_register_dispatch(
            "de.andreas-sk.meh-md.preview-sync.release.\(run)", &token, .main
        ) { [weak self] _ in
            Task { await self?.releaseAll() }
        }
        // Without them, phases run on, and the test fails on the one it
        // missed instead of waiting until it times out.
        if step != NOTIFY_STATUS_OK || release != NOTIFY_STATUS_OK {
            print("Preview sync steps unavailable: \(step), \(release)")
            Task { await releaseAll() }
        }
    }

    func next() async {
        guard !released else { return }
        guard credits == 0 else {
            credits -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func advance() {
        if waiters.isEmpty {
            credits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func releaseAll() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
#endif
