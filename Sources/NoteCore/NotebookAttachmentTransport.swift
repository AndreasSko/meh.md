import Foundation

/// Moves the bytes of a notebook's files. Names, folders and Trash sync with
/// the catalog; a backend stores only the bytes, one object per file ID.
/// Files never change, so storing one again with the same bytes is fine.
public protocol NotebookAttachmentTransport: Sendable {
    func upload(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID, from file: URL
    ) async throws
    /// Hands the downloaded file to `accept` while it still exists. Throws
    /// `NotebookAttachmentTransferError.notUploaded` for a file no device has
    /// stored yet.
    func download(
        _ descriptor: NotebookAttachmentDescriptor, notebookID: UUID,
        into accept: @Sendable (URL) async throws -> Void
    ) async throws
    /// Succeeds for files that are already gone.
    func delete(_ ids: Set<UUID>, notebookID: UUID) async throws
}

/// A notebook backend that can also move files.
public protocol NotebookAttachmentSyncTransport: SyncTransport {
    func attachmentTransport() async throws -> any NotebookAttachmentTransport
}

public enum NotebookAttachmentTransferError: Error, Equatable, Sendable, LocalizedError {
    /// The device that added the file hasn't uploaded it yet.
    case notUploaded
    /// The storage refuses this file for good, such as one over its size
    /// limit. Other files still go.
    case tooLarge
    case unexpectedResponse

    public var errorDescription: String? {
        switch self {
        case .notUploaded:
            String(localized: "This file hasn’t been uploaded from the device that added it yet.")
        case .tooLarge:
            String(localized: "Too large for the sync storage.")
        case .unexpectedResponse:
            String(localized: "The sync storage sent an unexpected reply for this file.")
        }
    }
}
