import CryptoKit
import Darwin
import Foundation

/// Keeps the bytes of a notebook's files at `attachments/<UUID>`, beside the
/// note folders. A file appears there only complete and checked: it is
/// copied into `.staging`, hashed while copying, synced and then renamed
/// into place. Stored files never change, so reading one needs no hash.
///
/// Every method blocks on file I/O. Call them away from the main actor.
public struct NotebookAttachmentStore: Sendable {
    public let directory: URL
    private static let chunkSize = 1 << 20

    public init(directory: URL) {
        self.directory = directory
    }

    private var staging: URL { directory.appending(path: ".staging", directoryHint: .isDirectory) }

    func url(for id: UUID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .notDirectory)
    }

    /// Copies a file in. With `expected`, the copy must match those bytes;
    /// without, the source mustn't change while it is read.
    @discardableResult
    public func store(
        _ source: URL, id: UUID, expected: NotebookAttachmentContent? = nil
    ) throws -> NotebookAttachmentDescriptor {
        try store(source, id: id, expected: expected, replacingDamaged: false)
    }

    /// Only the replica can authorize a replacement after checking the
    /// descriptor against the current catalog. Imports must keep occupied IDs.
    func storeDownload(_ source: URL, for descriptor: NotebookAttachmentDescriptor) throws {
        _ = try store(source, id: descriptor.id, expected: descriptor.content, replacingDamaged: true)
    }

    private func store(
        _ source: URL, id: UUID, expected: NotebookAttachmentContent?, replacingDamaged: Bool
    ) throws -> NotebookAttachmentDescriptor {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stage = staging.appending(path: UUID().uuidString)
        defer { unlink(stage.path) }
        let content = try Self.copy(source, to: stage, checksSource: expected == nil)
        if let expected, expected != content { throw NotebookAttachmentError.checksumMismatch }
        let target = url(for: id)
        do {
            try Self.renameExclusive(stage, to: target)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain
            && error.code == Int(EEXIST) {
            if try Self.hash(target) != content {
                guard replacingDamaged else { throw NotebookAttachmentError.checksumMismatch }
                try DurableFileIO.renameReplacing(stage, with: target)
            }
        }
        try DurableFileIO.syncDirectory(directory)
        return NotebookAttachmentDescriptor(id: id, content: content)
    }

    public func contains(_ descriptor: NotebookAttachmentDescriptor) -> Bool {
        (try? Self.size(of: url(for: descriptor.id))) == descriptor.content.byteCount
    }

    /// The stored file, for reading only. Its size is checked; its bytes
    /// were checked when it was stored.
    public func fileURL(for descriptor: NotebookAttachmentDescriptor) throws -> URL {
        let url = url(for: descriptor.id)
        guard let size = try? Self.size(of: url) else {
            throw NotebookAttachmentError.missing(descriptor.id)
        }
        guard size == descriptor.content.byteCount else {
            throw NotebookAttachmentError.checksumMismatch
        }
        return url
    }

    /// Reads the whole stored file, for a check before it leaves the device.
    public func verify(_ descriptor: NotebookAttachmentDescriptor) throws {
        guard try Self.hash(fileURL(for: descriptor)) == descriptor.content else {
            throw NotebookAttachmentError.checksumMismatch
        }
    }

    /// An APFS clone shares the stored blocks, so it costs no space until
    /// one side changes. Other volumes get a copy. Never replaces a file.
    public func clone(_ descriptor: NotebookAttachmentDescriptor, to destination: URL) throws {
        let source = try fileURL(for: descriptor)
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                copyfile(from, to, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_EXCL))
            }
        }
        guard result == 0 else {
            if errno == EEXIST { throw NotebookAttachmentError.destinationExists }
            throw DurableFileIO.posixError()
        }
    }

    public func remove(_ id: UUID) throws {
        guard unlink(url(for: id).path) == 0 || errno == ENOENT else {
            throw DurableFileIO.posixError()
        }
    }

    /// Removes copies a crash left half done. Complete files stay, even
    /// those no item uses: a notebook that replaced this one, or an import
    /// set aside, may still need them.
    public func removeStaging() {
        try? FileManager.default.removeItem(at: staging)
    }

    // MARK: Files

    /// The bytes and size of a file, read in chunks.
    static func hash(_ url: URL) throws -> NotebookAttachmentContent {
        let input = try openRegularFile(url)
        defer { close(input) }
        var hasher = SHA256()
        var count: Int64 = 0
        try readChunks(input) { chunk in
            hasher.update(bufferPointer: chunk)
            count += Int64(chunk.count)
        }
        return try NotebookAttachmentContent(
            sha256: hasher.finalize().lowercaseHex, byteCount: count)
    }

    private static func copy(
        _ source: URL, to destination: URL, checksSource: Bool
    ) throws -> NotebookAttachmentContent {
        let input = try openRegularFile(source)
        defer { close(input) }
        var before = stat()
        guard fstat(input, &before) == 0 else { throw DurableFileIO.posixError() }
        let output = open(
            destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR)
        guard output >= 0 else { throw DurableFileIO.posixError() }
        defer { close(output) }
        var hasher = SHA256()
        var count: Int64 = 0
        try readChunks(input) { chunk in
            hasher.update(bufferPointer: chunk)
            count += Int64(chunk.count)
            var written = 0
            while written < chunk.count {
                let result = Darwin.write(
                    output, chunk.baseAddress!.advanced(by: written), chunk.count - written)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw DurableFileIO.posixError() }
                written += result
            }
        }
        if checksSource {
            var after = stat()
            guard fstat(input, &after) == 0 else { throw DurableFileIO.posixError() }
            guard after.st_size == before.st_size, Int64(after.st_size) == count,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
            else { throw NotebookAttachmentError.sourceChanged }
        }
        guard fsync(output) == 0 else { throw DurableFileIO.posixError() }
        return try NotebookAttachmentContent(
            sha256: hasher.finalize().lowercaseHex, byteCount: count)
    }

    private static func readChunks(
        _ input: Int32, _ body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            try Task.checkCancellation()
            let count = read(input, buffer.baseAddress, chunkSize)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw DurableFileIO.posixError() }
            if count == 0 { return }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        }
    }

    /// Links and anything but a regular file are refused. `O_NONBLOCK`
    /// keeps a FIFO from hanging the open.
    private static func openRegularFile(_ url: URL) throws -> Int32 {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw NotebookAttachmentError.unsupportedSource }
            throw DurableFileIO.posixError()
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw NotebookAttachmentError.unsupportedSource
        }
        return descriptor
    }

    private static func size(of url: URL) throws -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw DurableFileIO.posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw NotebookAttachmentError.unsupportedSource
        }
        return Int64(info.st_size)
    }

    private static func renameExclusive(_ source: URL, to destination: URL) throws {
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else { throw DurableFileIO.posixError() }
    }
}
