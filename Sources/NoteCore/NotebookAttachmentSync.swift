import CryptoKit
import Foundation
import Observation

/// Uploads the files added on this device and downloads others when they
/// are opened, or ahead of time from a queue. It runs after a notebook
/// exchange, so files never hold up notes, and a failure here leaves note
/// sync alone.
///
/// Progress lives in a small file per storage and notebook, beside the
/// notebook's own sync state, so another backend or notebook starts over.
@MainActor
@Observable
public final class NotebookAttachmentSync {
    public private(set) var downloadingIDs: Set<UUID> = []
    public private(set) var uploadingID: UUID?
    /// Files this device couldn't upload, with why. They are tried again
    /// on the next launch; other files go on meanwhile.
    public private(set) var failedUploads: [UUID: String] = [:]
    /// Why the last pass stopped early, such as being offline.
    public private(set) var lastError: String?
    public private(set) var pendingUploadCount = 0

    private struct State: Codable {
        var scope: String
        var notebookID: UUID?
        var uploaded: Set<UUID> = []
        var deleted: Set<UUID> = []
    }

    @ObservationIgnored private let replica: NotebookReplica
    @ObservationIgnored private let transport: any NotebookAttachmentTransport
    @ObservationIgnored private let notebookID: UUID
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private var state: State
    @ObservationIgnored private var running = false
    @ObservationIgnored private var runsAgain = false
    /// What the latest request allows; a coalesced pass uses it, never an
    /// earlier caller's permission.
    @ObservationIgnored private var deletesAllowed = false
    @ObservationIgnored private var downloads: [UUID: Task<Void, any Error>] = [:]
    /// Waiting files from `queueHead` on, so taking the next is cheap.
    @ObservationIgnored private var queued: [NotebookAttachmentDescriptor] = []
    @ObservationIgnored private var queueHead = 0
    @ObservationIgnored private var queuedIDs: Set<UUID> = []
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    /// The queued file downloading now, and the files someone opened.
    @ObservationIgnored private var queueCurrentID: UUID?
    @ObservationIgnored private var openedIDs: [UUID: Int] = [:]
    /// Called when a failure that may pass empties the queue, so the
    /// caller fills it again even when nothing else changed.
    @ObservationIgnored public var onQueueStoppedEarly: (() -> Void)?
    @ObservationIgnored private var stopped = false

    static func progressURL(in directory: URL, scope: String) -> URL {
        let name = SHA256.hash(data: Data(scope.utf8)).prefix(8).lowercaseHex
        return directory.appending(path: "attachment-sync-\(name).json")
    }

    public init(
        replica: NotebookReplica, transport: any NotebookAttachmentTransport, scope: String
    ) throws {
        guard let notebookID = replica.catalogSnapshot?.notebookID else {
            throw NotebookReplicaError.notJoined
        }
        self.replica = replica
        self.transport = transport
        self.notebookID = notebookID
        stateURL = Self.progressURL(in: replica.directory, scope: scope)
        if let data = try? Data(contentsOf: stateURL),
           let saved = try? JSONDecoder().decode(State.self, from: data),
           saved.scope == scope, saved.notebookID == notebookID {
            state = saved
        } else {
            state = State(scope: scope, notebookID: notebookID)
        }
        updatePendingCount()
    }

    /// Stops between files. A transfer in flight finishes or fails on its own.
    public func stop() {
        stopped = true
        cancelQueuedDownloads()
        downloads.values.forEach { $0.cancel() }
    }

    /// Downloads files nobody opened yet, one at a time. With `first`, they
    /// go ahead of those already waiting, as for the note just opened. A
    /// failure that may pass, such as being offline, empties the queue: the
    /// caller queues again when things change.
    public func queueDownloads(_ files: [NotebookAttachmentDescriptor], first: Bool = false) {
        guard !stopped else { return }
        var seen: Set<UUID> = []
        let added = files.filter {
            seen.insert($0.id).inserted && (first || !queuedIDs.contains($0.id))
        }
        guard !added.isEmpty else { return }
        if first {
            // Already waiting further back: moved up front.
            let rest = queued[queueHead...].filter { !seen.contains($0.id) }
            queued = added + rest
        } else {
            queued = Array(queued[queueHead...]) + added
        }
        queueHead = 0
        queuedIDs.formUnion(added.map(\.id))
        guard queueTask == nil else { return }
        queueTask = Task { @MainActor [weak self] in await self?.drainQueue() }
    }

    /// Drops the files still waiting. With `current`, also stops the one
    /// downloading now, unless someone opened it.
    public func cancelQueuedDownloads(current: Bool = false) {
        queued.removeAll()
        queueHead = 0
        queuedIDs.removeAll()
        if current, let id = queueCurrentID, openedIDs[id] == nil {
            downloads[id]?.cancel()
        }
    }

    /// Returns once the queue is empty.
    public func waitForQueuedDownloads() async {
        await queueTask?.value
    }

    private func drainQueue() async {
        defer { queueTask = nil }
        while !stopped, queueHead < queued.count {
            let descriptor = queued[queueHead]
            queueHead += 1
            queuedIDs.remove(descriptor.id)
            if queueHead == queued.count {
                queued.removeAll()
                queueHead = 0
            }
            guard !replica.attachments.contains(descriptor) else { continue }
            queueCurrentID = descriptor.id
            defer { queueCurrentID = nil }
            do {
                try await fetch(descriptor.id)
            } catch is CancellationError {
                // Stopped because Low Data Mode began; the queue is empty.
                continue
            } catch where NotebookSyncRetryPolicy.isTransient(error) {
                cancelQueuedDownloads()
                onQueueStoppedEarly?()
                break
            } catch {
                // Deleted meanwhile, or missing from the storage: the files
                // after it still come.
                continue
            }
        }
    }

    /// Uploads new files. With `deletes`, also removes the bytes of files
    /// deleted from the notebook; the caller passes it only once the
    /// storage holds the catalog with those deletions.
    public func synchronize(deletes: Bool) async {
        guard !stopped else { return }
        deletesAllowed = deletes
        guard !running else {
            runsAgain = true
            return
        }
        running = true
        defer { running = false }
        repeat {
            runsAgain = false
            lastError = nil
            updatePendingCount()
            do {
                try await pass(deletes: deletesAllowed)
            } catch is CancellationError {
                return
            } catch {
                lastError = error.localizedDescription
                return
            }
        } while runsAgain && !stopped
    }

    /// Downloads a file someone opened. Concurrent requests for one file
    /// share a download.
    public func download(_ id: UUID, repairing: Bool = false) async throws {
        openedIDs[id, default: 0] += 1
        defer {
            openedIDs[id]! -= 1
            if openedIDs[id] == 0 { openedIDs[id] = nil }
        }
        try await fetch(id, repairing: repairing)
    }

    private func fetch(_ id: UUID, repairing: Bool = false) async throws {
        try Task.checkCancellation()
        if !repairing && replica.isAttachmentStored(id) { return }
        if let running = downloads[id] { return try await running.value }
        guard !stopped, let descriptor = replica.attachmentDescriptor(for: id),
              replica.catalogSnapshot?.notebookID == notebookID else {
            throw NotebookReplicaError.noteUnavailable(id)
        }
        let task = Task { @MainActor [replica, transport, notebookID] in
            try await transport.download(descriptor, notebookID: notebookID) { url in
                try await replica.acceptAttachment(at: url, descriptor: descriptor)
            }
        }
        downloads[id] = task
        downloadingIDs.insert(id)
        defer {
            downloads[id] = nil
            downloadingIDs.remove(id)
        }
        try await task.value
        // The file is in the storage; this device never needs to send it.
        state.uploaded.insert(id)
        failedUploads[id] = nil
        try? save()
    }

    private func pass(deletes: Bool) async throws {
        guard replica.catalogSnapshot?.notebookID == notebookID else { return }
        if deletes {
            let deleted = replica.deletedAttachmentIDs.subtracting(state.deleted)
            if !deleted.isEmpty {
                try await transport.delete(deleted, notebookID: notebookID)
                state.deleted.formUnion(deleted)
                state.uploaded.subtract(deleted)
                try save()
            }
        }
        while !stopped, let descriptor = nextUpload() {
            try Task.checkCancellation()
            uploadingID = descriptor.id
            defer { uploadingID = nil }
            do {
                try await upload(descriptor)
            } catch where !NotebookSyncRetryPolicy.isTransient(error)
                && !(error is CancellationError) {
                // A damaged copy or a file the storage refuses, such as one
                // over its size limit, mustn't hold up the files after it.
                // A concurrent repair may have completed during the upload.
                if !state.uploaded.contains(descriptor.id) {
                    failedUploads[descriptor.id] = error.localizedDescription
                }
                continue
            }
            state.uploaded.insert(descriptor.id)
            failedUploads[descriptor.id] = nil
            try save()
        }
    }

    private func nextUpload() -> NotebookAttachmentDescriptor? {
        replica.attachmentDescriptors.first {
            !state.uploaded.contains($0.id) && failedUploads[$0.id] == nil
                && replica.attachments.contains($0)
        }
    }

    /// Sends a clone, so deleting the file meanwhile can't change what is
    /// read. Its bytes are checked first: a damaged file stays here.
    private func upload(_ descriptor: NotebookAttachmentDescriptor) async throws {
        let store = replica.attachments
        let folder = replica.attachmentTransferDirectory
        let clone = folder.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: clone) }
        try await NotebookReplica.runBlocking {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try store.verify(descriptor)
            try store.clone(descriptor, to: clone)
        }
        // Deleted while it was prepared: nothing to send.
        guard replica.attachmentDescriptor(for: descriptor.id) == descriptor else { return }
        try await transport.upload(descriptor, notebookID: notebookID, from: clone)
        // Deleted while it was sent: this device removes the bytes again
        // once the deletion is acknowledged, as `state.deleted` lacks it.
    }

    private func save() throws {
        guard !stopped else { return }
        try SyncFileIO.replace(JSONEncoder().encode(state), at: stateURL)
        updatePendingCount()
    }

    private func updatePendingCount() {
        pendingUploadCount = replica.attachmentDescriptors.count {
            !state.uploaded.contains($0.id) && replica.attachments.contains($0)
        }
    }
}
