import Foundation

/// The full history a snapshot carries. Cleanup on every backend deletes a
/// snapshot only when another one for the same document covers it.
func cleanupHistory(_ record: SyncRecord) throws -> Set<String> {
    if record.isChanges { return changeRecordWitness(record) }
    if let catalog = record.catalogSnapshot {
        return try NotebookCatalogDocument(snapshot: catalog).historyHeads
    }
    return try NoteDocument(snapshot: record.snapshot).historyHeads
}

/// Stands in for a change record's history in coverage checks. Its changes
/// all lead from its base to its heads, so a full copy whose history holds
/// both holds every one of them. A change record covers nothing itself: it
/// lacks the changes it builds on.
func changeRecordWitness(_ record: SyncRecord) -> Set<String> {
    record.snapshot.heads.union(record.base ?? [])
}

func cleanupCovers(
    victim: SyncRecord, history: Set<String>,
    survivor: SyncRecord, survivorHistory: Set<String>
) -> Bool {
    !survivor.isChanges
        && history.isSubset(of: survivorHistory)
        && (history.count < survivorHistory.count
            || (history.count == survivorHistory.count && victim.id < survivor.id))
}
