import CloudKit
import Foundation

/// One record per file, holding its bytes as a `CKAsset`, in a zone of its
/// own so the notebook's sync engine never downloads them. The record type
/// and zone match the schema already deployed to Production.
struct CloudKitAttachmentTransport: NotebookAttachmentTransport {
    static let zoneName = "meh-md-attachments-v1"
    static let recordType = "NotebookAttachmentV1"

    let database: any CloudKitDatabaseClient
    let zoneID: CKRecordZone.ID
    /// Runs right before every request: the notebook transport's own
    /// account check, which also fails once that transport is retired.
    /// CloudKit can't tie a request to an account, so this is best effort:
    /// a switch between the check and the request isn't caught.
    let checkAccount: @Sendable () async throws -> Void

    init(
        database: any CloudKitDatabaseClient, zoneName: String = Self.zoneName,
        checkAccount: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.database = database
        zoneID = CKRecordZone.ID(zoneName: zoneName)
        self.checkAccount = checkAccount
    }

    func recordID(_ id: UUID, notebookID: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(notebookID.uuidString)-\(id.uuidString)", zoneID: zoneID)
    }

    func upload(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID, from file: URL
    ) async throws {
        let record = CKRecord(
            recordType: Self.recordType, recordID: recordID(descriptor.id, notebookID: notebookID))
        record["notebookID"] = notebookID.uuidString
        record["attachmentID"] = descriptor.id.uuidString
        record["sha256"] = descriptor.content.sha256
        record["byteCount"] = descriptor.content.byteCount
        record["asset"] = CKAsset(fileURL: file)
        do {
            try await save(record)
        } catch let error as CKError where error.code == .zoneNotFound {
            try await checkAccount()
            _ = try await database.modifyRecordZones(
                saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            try await save(record)
        }
    }

    /// The same bytes under the same ID, so a repeat after a lost reply
    /// simply replaces the record.
    private func save(_ record: CKRecord) async throws {
        try await checkAccount()
        let results = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .allKeys, atomically: true
        ).saveResults
        guard let result = results[record.recordID] else {
            throw NotebookAttachmentTransferError.unexpectedResponse
        }
        _ = try result.get()
    }

    func download(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID,
        into accept: @Sendable (URL) async throws -> Void
    ) async throws {
        try await checkAccount()
        let record: CKRecord
        do {
            record = try await database.record(for: recordID(descriptor.id, notebookID: notebookID))
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            throw NotebookAttachmentTransferError.notUploaded
        }
        guard record["sha256"] as? String == descriptor.content.sha256,
              let asset = record["asset"] as? CKAsset, let url = asset.fileURL
        else { throw NotebookAttachmentTransferError.unexpectedResponse }
        // The asset's file lives as long as its record.
        defer { withExtendedLifetime(record) {} }
        try await accept(url)
    }

    func delete(_ ids: Set<UUID>, notebookID: UUID) async throws {
        let recordIDs = ids.sorted { $0.uuidString < $1.uuidString }
            .map { recordID($0, notebookID: notebookID) }
        for batch in stride(from: 0, to: recordIDs.count, by: 200).map({
            Array(recordIDs[$0..<min($0 + 200, recordIDs.count)])
        }) {
            let results: [CKRecord.ID: Result<Void, any Error>]
            try await checkAccount()
            do {
                results = try await database.modifyRecords(
                    saving: [], deleting: batch, savePolicy: .allKeys, atomically: false
                ).deleteResults
            } catch let error as CKError where error.code == .zoneNotFound {
                return
            }
            for result in results.values {
                do { try result.get() } catch let error as CKError where error.code == .unknownItem {}
            }
        }
    }
}

@available(macOS 14.0, iOS 17.0, *)
extension CloudKitSyncTransport: NotebookAttachmentSyncTransport {
    public func attachmentTransport() async throws -> any NotebookAttachmentTransport {
        guard isNotebookMode else {
            throw SyncError.unavailable(String(localized: "Files sync only with notebook sync."))
        }
        var zoneName = CloudKitAttachmentTransport.zoneName
        #if DEBUG
        if let labRunID {
            // A lab run's files stay apart from real ones, like its notes.
            zoneName = "meh-md-attachments-lab-v1-" + labRunID.uuidString.lowercased()
        }
        #endif
        return CloudKitAttachmentTransport(
            database: databaseClient, zoneName: zoneName,
            checkAccount: { [self] in try await verifyAccountForAttachments() })
    }
}
