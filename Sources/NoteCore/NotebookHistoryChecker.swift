import Automerge
import Foundation

/// Checks immutable, durable snapshots away from the UI's main actor.
/// No live documents or persistence operations enter this worker.
actor NotebookHistoryChecker {
    private struct Entry {
        let record: SyncRecord
        let history: Set<ChangeHash>
        let cost: Int
    }

    private let maximumEntries: Int
    private let maximumBytes: Int
    private var entries: [String: Entry] = [:]
    private var cachedBytes = 0
    private(set) var decodedSnapshotCount = 0

    init(maximumEntries: Int = 1_024, maximumBytes: Int = 32 * 1_024 * 1_024) {
        self.maximumEntries = max(0, maximumEntries)
        self.maximumBytes = max(0, maximumBytes)
    }

    func containsHistory(
        _ checkpoints: [String: Set<String>],
        records: [SyncRecord],
        deleted: Set<UUID>,
        sealedHistories: [String: Set<ChangeHash>] = [:],
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        let total = checkpoints.count
        let progressInterval = max(1, (total + 99) / 100)
        if let progress { await progress(0, total) }
        let indexed = Dictionary(uniqueKeysWithValues: records.map { ($0.documentKey, $0) })
        // Retain only members of this pass's active working set. A missing or
        // changed record must never inherit a previously decoded history.
        for key in Array(entries.keys) {
            guard checkpoints[key] != nil,
                !isDeletedNote(key, deleted: deleted),
                let record = indexed[key], entries[key]?.record == record
            else {
                remove(key)
                continue
            }
        }
        // A stable order keeps the same bounded subset resident when a
        // notebook has more checkpoints than the cache can hold.
        for (index, checkpoint) in checkpoints.sorted(by: { $0.key < $1.key }).enumerated() {
            try Task.checkCancellation()
            let (key, heads) = checkpoint
            let contains: Bool
            if isDeletedNote(key, deleted: deleted) {
                contains = true
            } else if let record = indexed[key], record.kind == .encryptedNote {
                // The history while unlocked; for a locked note, the heads of
                // its stored copies.
                contains = sealedHistories[key].map {
                    Self.changeHashes(heads)?.isSubset(of: $0) ?? false
                } ?? false
            } else if let record = indexed[key] {
                // Presence is checked even when history is cached: a lost file
                // must still cause replay.
                let history = try history(for: record)
                contains = Self.changeHashes(heads)?.isSubset(of: history) ?? false
            } else {
                contains = false
            }
            let completed = index + 1
            if let progress,
                completed == 1 || completed.isMultiple(of: progressInterval)
                    || completed == total || !contains
            {
                await progress(completed, total)
            }
            if !contains { return false }
        }
        return true
    }

    private func isDeletedNote(_ key: String, deleted: Set<UUID>) -> Bool {
        guard let separator = key.firstIndex(of: ":"),
              SyncDocumentKind(rawValue: String(key[..<separator]))?.isNoteBody == true
        else { return false }
        return UUID(uuidString: String(key[key.index(after: separator)...]))
            .map(deleted.contains) == true
    }

    /// Parses lowercase hex heads, the only form `ChangeHash` produces.
    /// Anything else cannot be in a history, so it is reported as missing.
    static func changeHashes(_ heads: Set<String>) -> Set<ChangeHash>? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(heads.count * 32)
        for head in heads {
            let digits = Array(head.utf8)
            guard digits.count == 64 else { return nil }
            for index in stride(from: 0, to: 64, by: 2) {
                guard let high = nibble(digits[index]),
                      let low = nibble(digits[index + 1]) else { return nil }
                bytes.append(high << 4 | low)
            }
        }
        return Data(bytes).heads()
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 48...57: digit - 48
        case 97...102: digit - 87
        default: nil
        }
    }

    private func history(for record: SyncRecord) throws -> Set<ChangeHash> {
        let key = record.documentKey
        // Compare bytes and claimed identity/heads, not just revision labels.
        // Corruption or a rollback must not reuse a previously validated entry.
        if let entry = entries[key], entry.record == record {
            return entry.history
        }
        remove(key)
        let history: Set<ChangeHash>
        if let catalog = record.catalogSnapshot {
            history = try NotebookCatalogDocument(snapshot: catalog).historyHashes
        } else {
            history = try NoteDocument(snapshot: record.snapshot).historyHashes
        }
        decodedSnapshotCount += 1

        // Bound retained payload plus a conservative allowance per hash.
        // Oversized documents are checked normally but not retained.
        let cost = record.snapshot.data.count + history.count * 128
        if entries.count < maximumEntries,
            cost <= maximumBytes - cachedBytes
        {
            entries[key] = Entry(record: record, history: history, cost: cost)
            cachedBytes += cost
        }
        return history
    }

    private func remove(_ key: String) {
        if let removed = entries.removeValue(forKey: key) { cachedBytes -= removed.cost }
    }
}
