import Automerge
import CloudKit
import CryptoKit
import Foundation
import XCTest

@testable import NoteCore
@testable import NoteCoreAWS

@MainActor
final class NotebookAttachmentSyncTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func directory(_ name: String = "attachments") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "notebook-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func file(_ name: String, _ bytes: Data, in folder: URL? = nil) throws -> URL {
        let url = try (folder ?? directory("source")).appending(path: name)
        try bytes.write(to: url)
        return url
    }

    private func content(_ bytes: Data) throws -> NotebookAttachmentContent {
        try NotebookAttachmentContent(
            sha256: SHA256.hash(data: bytes).lowercaseHex, byteCount: Int64(bytes.count))
    }

    private func replica() async throws -> NotebookReplica {
        let replica = NotebookReplica(directory: try directory("replica"))
        try await replica.createLocalNotebook()
        return replica
    }

    private func importFiles(_ urls: [URL], into replica: NotebookReplica) async throws
        -> NotebookImportPlan {
        let plan = try await NotebookImportScanner(attachments: replica.attachments)
            .scan(urls: urls)
        try await replica.importMarkdown(plan)
        return plan
    }

    // MARK: Sync

    func testFilesTravelBetweenDevicesOnDemand() async throws {
        let store = InMemorySyncStore()
        let transport = InMemorySyncTransport(scope: "test", store: store)
        let left = NotebookReplica(directory: try directory("left"))
        let right = NotebookReplica(directory: try directory("right"))
        let leftSync = NotebookSyncCoordinator(replica: left, transport: transport)
        let rightSync = NotebookSyncCoordinator(replica: right, transport: transport)
        await leftSync.synchronize()
        await rightSync.synchronize()

        let bytes = Data((0..<200_000).map { UInt8($0 % 7) })
        let plan = try await importFiles([file("Scan.pdf", bytes)], into: left)
        let id = try XCTUnwrap(plan.entries.first?.id)
        let leftFiles = try NotebookAttachmentSync(
            replica: left, transport: try await transport.attachmentTransport(), scope: "test")
        XCTAssertEqual(leftFiles.pendingUploadCount, 1)
        await leftSync.synchronize()
        await leftFiles.synchronize(deletes: leftSync.isCatalogAcknowledged())
        XCTAssertNil(leftFiles.lastError)
        XCTAssertEqual(leftFiles.pendingUploadCount, 0)

        await rightSync.synchronize()
        XCTAssertEqual(right.placements.first { $0.item.id == id }?.displayName, "Scan.pdf")
        XCTAssertFalse(right.isAttachmentStored(id), "Files download only when opened")
        let rightFiles = try NotebookAttachmentSync(
            replica: right, transport: try await transport.attachmentTransport(), scope: "test")
        try await rightFiles.download(id)
        let url = try await right.attachmentPreviewURL(for: id)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        await rightFiles.synchronize(deletes: rightSync.isCatalogAcknowledged())
        XCTAssertEqual(rightFiles.pendingUploadCount, 0, "A downloaded file isn't sent back")

        // A damaged download still passes the cheap size check. Retry
        // must find it, fetch verified bytes and restore the export.
        let local = right.attachments.url(for: id)
        let damaged = Data(repeating: 255, count: bytes.count)
        try damaged.write(to: local, options: .atomic)
        XCTAssertTrue(right.isAttachmentStored(id))
        let descriptor = try XCTUnwrap(right.attachmentDescriptor(for: id))
        let badSource = try file("Bad.pdf", damaged)
        XCTAssertThrowsError(try right.attachments.store(
            badSource, id: id, expected: descriptor.content))
        XCTAssertEqual(try Data(contentsOf: local), damaged)
        let retry = try await NotebookMarkdownExport.downloadsNeeded(
            right.placements, in: right.attachments, verifyingContents: true)
        XCTAssertEqual(retry, [id])
        for fileID in retry {
            try await rightFiles.download(fileID, repairing: true)
        }
        let export = try NotebookMarkdownExport.makeWrapper(
            placements: right.placements, notes: [], selectedIDs: [id],
            attachments: right.attachments)
        XCTAssertEqual(export.fileWrappers?["Scan.pdf"]?.regularFileContents, bytes)

        try await right.setTrashed(id, true)
        try await right.permanentlyDelete(try right.deletionSelection())
        // Until the storage holds the deletion, others may still open it.
        XCTAssertFalse(rightSync.isCatalogAcknowledged())
        await rightFiles.synchronize(deletes: rightSync.isCatalogAcknowledged())
        let kept = await store.attachmentKeys
        XCTAssertEqual(kept.count, 1)
        await rightSync.synchronize()
        XCTAssertTrue(rightSync.isCatalogAcknowledged())
        await rightFiles.synchronize(deletes: rightSync.isCatalogAcknowledged())
        let remaining = await store.attachmentKeys
        XCTAssertTrue(remaining.isEmpty)
        await leftSync.synchronize()
        XCTAssertFalse(left.isAttachmentStored(id))
    }

    func testQueuedDownloadsSkipAFileTheStorageLacks() async throws {
        let store = InMemorySyncStore()
        let transport = InMemorySyncTransport(scope: "test", store: store)
        let left = NotebookReplica(directory: try directory("left"))
        let right = NotebookReplica(directory: try directory("right"))
        let leftSync = NotebookSyncCoordinator(replica: left, transport: transport)
        let rightSync = NotebookSyncCoordinator(replica: right, transport: transport)
        await leftSync.synchronize()
        await rightSync.synchronize()

        let uploaded = try await importFiles(
            [file("Tram.png", Data(repeating: 1, count: 3_000)),
             file("Map.pdf", Data(repeating: 2, count: 4_000))], into: left)
        let leftFiles = try NotebookAttachmentSync(
            replica: left, transport: try await transport.attachmentTransport(), scope: "test")
        await leftSync.synchronize()
        await leftFiles.synchronize(deletes: false)
        // Imported after the upload pass: the catalog knows it, the storage doesn't.
        let lacking = try await importFiles(
            [file("Budget.csv", Data(repeating: 3, count: 500))], into: left)
        await leftSync.synchronize()
        await rightSync.synchronize()

        let ids = uploaded.entries.map(\.id)
        let lackingID = try XCTUnwrap(lacking.entries.first?.id)
        let rightFiles = try NotebookAttachmentSync(
            replica: right, transport: try await transport.attachmentTransport(), scope: "test")
        let descriptors = try ([ids[0], lackingID, ids[1]]).map {
            try XCTUnwrap(right.attachmentDescriptor(for: $0))
        }
        // The file the storage lacks comes first; the others still follow.
        var stoppedEarly = false
        rightFiles.onQueueStoppedEarly = { stoppedEarly = true }
        rightFiles.queueDownloads(Array(descriptors[2...]))
        rightFiles.queueDownloads(Array(descriptors[..<2]).reversed(), first: true)
        await rightFiles.waitForQueuedDownloads()
        for id in ids { XCTAssertTrue(right.isAttachmentStored(id)) }
        XCTAssertFalse(right.isAttachmentStored(lackingID))
        XCTAssertFalse(stoppedEarly, "A missing file isn't worth a retry")
        XCTAssertTrue(rightFiles.downloadingIDs.isEmpty)
    }

    func testStoppedQueueDownloadsNothing() async throws {
        let store = InMemorySyncStore()
        let transport = InMemorySyncTransport(scope: "test", store: store)
        let left = NotebookReplica(directory: try directory("left"))
        let right = NotebookReplica(directory: try directory("right"))
        let leftSync = NotebookSyncCoordinator(replica: left, transport: transport)
        let rightSync = NotebookSyncCoordinator(replica: right, transport: transport)
        await leftSync.synchronize()
        await rightSync.synchronize()
        let plan = try await importFiles(
            [file("Tram.png", Data(repeating: 1, count: 3_000))], into: left)
        let leftFiles = try NotebookAttachmentSync(
            replica: left, transport: try await transport.attachmentTransport(), scope: "test")
        await leftSync.synchronize()
        await leftFiles.synchronize(deletes: false)
        await rightSync.synchronize()

        let id = try XCTUnwrap(plan.entries.first?.id)
        let descriptor = try XCTUnwrap(right.attachmentDescriptor(for: id))
        let rightFiles = try NotebookAttachmentSync(
            replica: right, transport: try await transport.attachmentTransport(), scope: "test")
        rightFiles.queueDownloads([descriptor])
        rightFiles.cancelQueuedDownloads(current: true)
        await rightFiles.waitForQueuedDownloads()
        XCTAssertFalse(right.isAttachmentStored(id))
        rightFiles.stop()
        rightFiles.queueDownloads([descriptor])
        await rightFiles.waitForQueuedDownloads()
        XCTAssertFalse(right.isAttachmentStored(id))
    }

    func testDamagedLocalFileIsNotUploaded() async throws {
        let store = InMemorySyncStore()
        let transport = InMemorySyncTransport(scope: "test", store: store)
        let replica = try await replica()
        let plan = try await importFiles([file("A.txt", Data("aaa".utf8))], into: replica)
        try Data("bbb".utf8).write(to: replica.attachments.url(for: plan.entries[0].id))
        let files = try NotebookAttachmentSync(
            replica: replica, transport: try await transport.attachmentTransport(), scope: "test")
        _ = try await importFiles([file("B.txt", Data("ok".utf8))], into: replica)
        await files.synchronize(deletes: false)
        // The damaged file is held back; the next one still goes.
        XCTAssertEqual(Array(files.failedUploads.keys), [plan.entries[0].id])
        let keys = await store.attachmentKeys
        XCTAssertEqual(keys.count, 1)

        let descriptor = try XCTUnwrap(plan.entries.first?.attachment)
        let notebookID = try XCTUnwrap(replica.catalogSnapshot?.notebookID)
        let remote = try await transport.attachmentTransport()
        try await remote.upload(descriptor, notebookID: notebookID,
                                from: file("Original.txt", Data("aaa".utf8)))
        let cancelled = Task { @MainActor in
            try await files.download(descriptor.id, repairing: true)
        }
        cancelled.cancel()
        await assertAttachmentThrows(try await cancelled.value) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertNotNil(files.failedUploads[descriptor.id])
        XCTAssertEqual(try Data(contentsOf: replica.attachments.url(for: descriptor.id)),
                       Data("bbb".utf8))

        try await files.download(descriptor.id, repairing: true)
        XCTAssertNil(files.failedUploads[descriptor.id])
        XCTAssertEqual(files.pendingUploadCount, 0)
    }

    /// A download that finishes after its item was permanently deleted
    /// leaves no bytes behind.
    func testDownloadRacingPermanentDeletionLeavesNothing() async throws {
        let replica = try await replica()
        let plan = try await importFiles([file("Late.pdf", Data("late".utf8))], into: replica)
        let descriptor = try XCTUnwrap(plan.entries.first?.attachment)
        let source = try file("copy", Data("late".utf8))
        try replica.attachments.remove(descriptor.id)
        let gate = AsyncGate()
        let deletion = Task { @MainActor in
            await gate.wait()
            try await replica.setTrashed(descriptor.id, true)
            try await replica.permanentlyDelete(try replica.deletionSelection())
        }
        let accept = Task { @MainActor in
            try await replica.acceptAttachment(at: source, descriptor: descriptor, afterCopy: {
                await gate.open()
                try await deletion.value
            })
        }
        await assertAttachmentThrows(try await accept.value)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: replica.attachments.url(for: descriptor.id).path))
    }

    func testFailedRepairAfterPermanentDeletionRemovesLateCopy() async throws {
        let replica = try await replica()
        let source = try file("Late.pdf", Data("late".utf8))
        let plan = try await importFiles([source], into: replica)
        let descriptor = try XCTUnwrap(plan.entries.first?.attachment)
        let target = replica.attachments.url(for: descriptor.id)
        try Data("bad!".utf8).write(to: target)

        await assertAttachmentThrows(try await replica.acceptAttachment(
            at: source, descriptor: descriptor, afterCopy: {
                try await replica.setTrashed(descriptor.id, true)
                try await replica.permanentlyDelete(try replica.deletionSelection())
                // Simulate the repair rename landing after deletion cleanup,
                // followed by a failure to sync the directory.
                try FileManager.default.copyItem(at: source, to: target)
                throw POSIXError(.EIO)
            }
        )) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testMissingRemoteFileSaysSo() async throws {
        let transport = try await InMemorySyncTransport(scope: "t").attachmentTransport()
        let descriptor = NotebookAttachmentDescriptor(id: UUID(), content: try content(Data()))
        await assertAttachmentThrows(
            try await transport.download(descriptor, notebookID: UUID()) { _ in }
        ) {
            XCTAssertEqual($0 as? NotebookAttachmentTransferError, .notUploaded)
        }
    }

    // MARK: Backends

    func testCloudKitTransportRoundTrip() async throws {
        let server = try FakeCloudKitServer(directory: directory("cloudkit"))
        // The fake serves one zone; the first upload creates it.
        let transport = CloudKitAttachmentTransport(
            database: server, zoneName: server.zoneID.zoneName)
        try await roundTrip(transport)
    }

    /// A file request checks the account itself, even while a note
    /// exchange that already checked it is still running.
    func testCloudKitFilesStopAfterAnAccountSwitchDuringAnExchange() async throws {
        let root = try directory("cloudkit-account")
        let server = try FakeCloudKitServer(directory: root)
        let notebook = try await CloudKitSyncTransport.makeNotebook(
            services: server.services, containerIdentifier: server.containerIdentifier,
            stateDirectory: root.appending(path: "state"))
        let files = try await notebook.attachmentTransport()
        _ = try await notebook.bootstrap(
            proposing: SyncRecord(catalog: try NotebookCatalogDocument().snapshot()))
        try await notebook.beginExchange()
        server.switchAccount()
        let bytes = Data("private".utf8)
        let descriptor = NotebookAttachmentDescriptor(id: UUID(), content: try content(bytes))
        await assertAttachmentThrows(
            try await files.upload(descriptor, notebookID: UUID(), from: file("p.bin", bytes))
        ) {
            XCTAssertEqual($0 as? SyncError, .scopeChanged, "\($0)")
        }
        await notebook.endExchange()
    }

    /// Runs against MinIO or another S3 service when `MEH_S3_TEST_*` is set.
    func testS3TransportRoundTrip() async throws {
        guard let service = S3TestService.fromEnvironment() else {
            throw XCTSkip("Set MEH_S3_TEST_ENDPOINT and friends to test a real S3 service.")
        }
        let s3 = service.transport(
            prefix: "test-\(UUID().uuidString.lowercased())", stateDirectory: try directory("s3"))
        let transport = try await s3.attachmentTransport()
        try await roundTrip(transport, size: 24 * 1_024 * 1_024)

        // The service checks the signed digest, so changed bytes never land.
        let bytes = Data("real".utf8)
        let wrong = NotebookAttachmentDescriptor(
            id: UUID(), content: try content(Data("fake".utf8)))
        await assertAttachmentThrows(
            try await transport.upload(wrong, notebookID: UUID(), from: file("w.bin", bytes)))
    }

    private func roundTrip(
        _ transport: any NotebookAttachmentTransport, size: Int = 300_000
    ) async throws {
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let notebookID = UUID()
        let descriptor = NotebookAttachmentDescriptor(id: UUID(), content: try content(bytes))
        let source = try file("big.bin", bytes)
        try await transport.upload(descriptor, notebookID: notebookID, from: source)
        // Repeating an upload, as after a lost reply, is fine.
        try await transport.upload(descriptor, notebookID: notebookID, from: source)
        let target = try directory("target").appending(path: "copy")
        try await transport.download(descriptor, notebookID: notebookID) { url in
            try FileManager.default.copyItem(at: url, to: target)
        }
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        try await transport.delete([descriptor.id, UUID()], notebookID: notebookID)
        await assertAttachmentThrows(
            try await transport.download(descriptor, notebookID: notebookID) { _ in }
        ) {
            XCTAssertEqual($0 as? NotebookAttachmentTransferError, .notUploaded)
        }
    }
}

/// Lets one task wait until another reaches a point.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
