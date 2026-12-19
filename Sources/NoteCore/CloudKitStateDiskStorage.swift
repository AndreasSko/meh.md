import CryptoKit
import Foundation
import MachO

/// Local disk representation only. Cloud records and exported SyncRecords keep
/// their existing inline Codable format. Payloads are committed before the
/// small manifest; an interrupted commit can only leave an unused payload.
final class CloudKitStateDiskStorage {
    static let contextKey = CodingUserInfoKey(rawValue: "cloudkitDiskStorage")!
    static let formatVersion = 1

    struct Reference: Codable, Equatable {
        let digest: String
        let recordID: String
    }

    private struct Header: Decodable {
        let diskFormatVersion: Int?
        let recordValidationStamp: String?
        let recordsFailedVerification: Bool?
    }

    private let directory: URL
    /// Identifies the build whose record validation every manifest written
    /// here has passed. Nil never matches, so such stores always revalidate.
    let recordValidationStamp: String?
    /// False while records saved by another build still wait for this
    /// build's check. Until then a saved manifest carries no stamp.
    var recordsVerified = true
    /// A deferred check found a record this build rejects. Saved, so the next
    /// open checks every record first and sets the state aside as damaged.
    var recordsFailedVerification = false
    private var cached: [String: (record: SyncRecord, reference: Reference)] = [:]
    /// Saved state from a newer app, or a payload path that is a link. Neither
    /// is damage, so such state is refused and never replaced.
    private(set) var refusedState = false

    init(directory: URL, recordValidationStamp: String? = nil) {
        self.directory = directory.appendingPathComponent("cloudkit-sync-payloads")
        self.recordValidationStamp = recordValidationStamp
    }

    /// `validatedByThisBuild` is true only for the payload format, where each
    /// record was read through its full-file digest, and only when this same
    /// build wrote the manifest. `failedVerification` is true when a deferred
    /// check of this state found a record it rejects.
    func decode(_ data: Data) throws -> (
        state: CloudKitTransportState, legacy: Bool, validatedByThisBuild: Bool,
        failedVerification: Bool
    ) {
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        let version = header.diskFormatVersion
        if let version {
            guard version == Self.formatVersion else {
                refusedState = true
                throw CloudKitSyncTransportError.corruptState
            }
            decoder.userInfo[Self.contextKey] = self
        }
        return (
            try decoder.decode(CloudKitTransportState.self, from: data),
            version == nil,
            version != nil && recordValidationStamp != nil
                && header.recordValidationStamp == recordValidationStamp,
            header.recordsFailedVerification == true
        )
    }

    func encode(_ state: CloudKitTransportState) throws -> Data {
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        encoder.userInfo[Self.contextKey] = self
        return try encoder.encode(state)
    }

    func reference(for record: SyncRecord) throws -> Reference {
        // Another store on this directory may have removed the file since.
        if let entry = cached[record.id], entry.record == record,
           FileManager.default.fileExists(atPath: try payloadURL(entry.reference).path) {
            return entry.reference
        }
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)
        let digest = Self.digest(data)
        let reference = Reference(digest: digest, recordID: record.id)
        try Task.checkCancellation()
        let url = try payloadURL(reference)
        if FileManager.default.fileExists(atPath: url.path) {
            // A preexisting file may be an orphan from an earlier interrupted
            // commit. Never trust its name alone or overwrite corrupt bytes.
            guard try Data(contentsOf: url) == data else {
                throw CloudKitSyncTransportError.corruptState
            }
        } else {
            try SyncFileIO.replace(data, at: url)
        }
        cached[record.id] = (record, reference)
        return reference
    }

    func record(for reference: Reference) throws -> SyncRecord {
        if let entry = cached[reference.recordID], entry.reference == reference {
            return entry.record
        }
        let data = try Data(contentsOf: payloadURL(reference))
        guard Self.digest(data) == reference.digest else {
            throw CloudKitSyncTransportError.corruptState
        }
        let record = try JSONDecoder().decode(SyncRecord.self, from: data)
        guard record.id == reference.recordID else {
            throw CloudKitSyncTransportError.corruptState
        }
        cached[record.id] = (record, reference)
        return record
    }

    /// Includes payloads set aside by a rebuild that did not finish.
    var hasPayloads: Bool {
        ([directory] + setAsideDirectories).contains {
            !((try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []).isEmpty
        }
    }

    /// Only for replacing damaged state: every payload is a copy of a cloud
    /// record or of a note this device still holds. The folder is renamed,
    /// so the damaged manifest can stay until its replacement is saved.
    func setAsidePayloads() throws {
        cached = [:]
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.moveItem(
            at: directory,
            to: directory.deletingLastPathComponent().appendingPathComponent(
                directory.lastPathComponent + ".damaged-\(UUID().uuidString)")
        )
    }

    /// Only once a manifest that doesn't use them is saved.
    func removeSetAsidePayloads() {
        for url in setAsideDirectories { try? FileManager.default.removeItem(at: url) }
    }

    private var setAsideDirectories: [URL] {
        let parent = directory.deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
            .filter { $0.hasPrefix(directory.lastPathComponent + ".damaged-") }
            .map { parent.appendingPathComponent($0) }
    }

    /// Release in-memory evidence for retired records. Their payload files
    /// stay until `removeUnusedPayloads(of:)`.
    func didCommit(_ state: CloudKitTransportState) {
        let retained = Set(state.inbox.map(\.id)).union(state.outbox.keys)
        cached = cached.filter { retained.contains($0.key) }
    }

    /// Holds a lock on this directory, shared by every store that opens it,
    /// so payload files written for a manifest and that manifest's save
    /// can't interleave with another store's sweep.
    func locked<T>(_ body: () throws -> T) throws -> T {
        let url = directory.deletingLastPathComponent()
            .appendingPathComponent("cloudkit-sync-state.lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Deletes payload files that neither `state`, already saved, nor the
    /// manifest now at `manifestURL` uses: those of dropped and purged
    /// records, and any left by an interrupted save. Returns the bytes
    /// removed, or nil when the sweep could not complete.
    func removeUnusedPayloads(of state: CloudKitTransportState, manifestURL: URL) -> Int? {
        try? locked { () throws -> Int? in
            // The stored URL can cache resource values from a previous sweep.
            let manager = FileManager.default
            let attributes = try manager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
            var used = Set(try (state.inbox + Array(state.outbox.values)).map {
                try reference(for: $0).digest + ".json"
            })
            // Written by another store on this directory, if any.
            let manifest = try JSONSerialization.jsonObject(
                with: Data(contentsOf: manifestURL)) as? [String: Any]
            let inbox = manifest?["inbox"] as? [Any] ?? []
            let outbox = (manifest?["outbox"] as? [String: Any])?.values.map { $0 } ?? []
            for entry in inbox + outbox {
                if let digest = (entry as? [String: Any])?["digest"] as? String {
                    used.insert(digest + ".json")
                }
            }
            let names = try manager.contentsOfDirectory(atPath: directory.path)
            var removed = 0
            var complete = true
            for name in names where !used.contains(name) && name.hasSuffix(".json")
                && Self.isDigest(String(name.dropLast(".json".count))) {
                let url = directory.appendingPathComponent(name)
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard let regular = values?.isRegularFile else {
                    complete = false
                    continue
                }
                guard regular else { continue }
                guard let size = values?.fileSize, unlink(url.path) == 0 else {
                    complete = false
                    continue
                }
                removed += size
            }
            return complete ? removed : nil
        }
    }

    private func payloadURL(_ reference: Reference) throws -> URL {
        guard Self.isDigest(reference.digest), Self.isDigest(reference.recordID) else {
            throw CloudKitSyncTransportError.corruptState
        }
        let url = directory.appendingPathComponent(reference.digest + ".json")
        for candidate in [directory, url] {
            if (try? candidate.resourceValues(
                forKeys: [.isSymbolicLinkKey]
            ).isSymbolicLink) == true {
                refusedState = true
                throw CloudKitSyncTransportError.corruptState
            }
        }
        return url
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).lowercaseHex
    }

    /// The Mach-O UUID of the image containing this code. It changes with
    /// every build that changes the validation code, including app updates.
    static let buildStamp: String? = {
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var command = #dsohandle.advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.loadUnaligned(as: load_command.self)
            if load.cmd == LC_UUID {
                let uuid = command.loadUnaligned(as: uuid_command.self).uuid
                return UUID(uuid: uuid).uuidString
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }()
}
