import Foundation

/// The bytes of a file kept beside notes, named by their SHA-256 digest.
/// Neither the catalog nor an import journal holds the bytes themselves.
public struct NotebookAttachmentContent: Codable, Hashable, Sendable {
    /// Lowercase hex, 64 characters.
    public let sha256: String
    public let byteCount: Int64

    public init(sha256: String, byteCount: Int64) throws {
        guard byteCount >= 0, sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw NotebookAttachmentError.invalidMetadata }
        self.sha256 = sha256
        self.byteCount = byteCount
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sha256: values.decode(String.self, forKey: .sha256),
            byteCount: values.decode(Int64.self, forKey: .byteCount))
    }
}

/// One file item: its catalog ID and the bytes it holds. Two imports of the
/// same bytes are two items, so deleting one never touches the other.
public struct NotebookAttachmentDescriptor: Codable, Hashable, Sendable {
    public let id: UUID
    public let content: NotebookAttachmentContent

    public init(id: UUID, content: NotebookAttachmentContent) {
        self.id = id
        self.content = content
    }
}

public enum NotebookAttachmentError: Error, Equatable, Sendable, LocalizedError {
    case invalidMetadata
    case unsupportedSource
    case sourceChanged
    case missing(UUID)
    case checksumMismatch
    case destinationExists

    public var errorDescription: String? {
        switch self {
        case .invalidMetadata:
            String(localized: "The file’s checksum or size is invalid.")
        case .unsupportedSource:
            String(localized: "Choose a regular file. Folders, packages and links can’t be added as files.")
        case .sourceChanged:
            String(localized: "The file changed while it was being copied. Try again.")
        case .missing:
            String(localized: "This file isn’t on this device yet.")
        case .checksumMismatch:
            String(localized: "The file is damaged: its contents don’t match the notebook.")
        case .destinationExists:
            String(localized: "A file with this name already exists there.")
        }
    }
}
