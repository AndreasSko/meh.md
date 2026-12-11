import Foundation

/// What one round of link upkeep changed. `request` names the local move or
/// rename it finished, if any.
public struct NotebookLinkUpdate: Sendable, Equatable {
    public let id = UUID()
    public let request: UUID?
    public let links: Int
    public let noteIDs: Set<UUID>
    public var notes: Int { noteIDs.count }
}

/// This device's share of link upkeep. Only the device that moved or renamed
/// a note rewrites links to it (and the links inside it), so other devices
/// don't make the same edit at the same time. Another device moving the note
/// again takes over. `pending` lists notes still to check, including notes
/// whose text hasn't downloaded yet, so upkeep resumes after a relaunch.
/// The journal is local and expendable: without it, old links still open
/// the right note in the app.
struct NotebookLinkUpdateJournal: Codable, Equatable {
    var notebookID: UUID
    /// The place this device moved each note to, and what it changed.
    var inCharge: [UUID: NotebookLinkCharge] = [:]
    /// Moves recorded before their catalog save. Once the catalog shows
    /// them they join `inCharge`; a failed save drops them, and leaves
    /// `inCharge` as it was.
    var moving: [UUID: NotebookLinkCharge] = [:]
    var pending: Set<UUID> = []
}

struct NotebookLinkCharge: Codable, Equatable {
    var location: NotebookLinkLocation
    var renamed: Bool
    var moved: Bool

    /// Where the note is now, with the parts of it this device changed that
    /// are still there. A rename here and a move elsewhere at the same time
    /// merge into a place neither device chose; both stay in charge, and
    /// their rewrites merge and get repaired like any others. A later
    /// rename or move elsewhere replaces this device's change, and a name
    /// or folder another device chose never becomes this device's.
    func kept(at current: NotebookLinkLocation) -> NotebookLinkCharge? {
        let renamed = renamed && current.name == location.name
        let moved = moved && current.path == location.path
            && current.rootID == location.rootID && current.rootPath == location.rootPath
        guard renamed || moved else { return nil }
        return NotebookLinkCharge(location: current, renamed: renamed, moved: moved)
    }
}

final class NotebookLinkUpdateStorage {
    private struct File: Codable {
        let schemaVersion: UInt64
        let journal: NotebookLinkUpdateJournal
    }

    let directory: URL
    /// The journal this storage last read or wrote. Link upkeep saves after
    /// every received note, mostly without a change.
    private var saved: NotebookLinkUpdateJournal?

    init(directory: URL) {
        self.directory = directory
    }

    var url: URL { directory.appending(path: "link-updates.json") }

    func load(notebookID: UUID) -> NotebookLinkUpdateJournal {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.schemaVersion == 1, file.journal.notebookID == notebookID
        else {
            saved = nil
            return NotebookLinkUpdateJournal(notebookID: notebookID)
        }
        saved = file.journal
        return file.journal
    }

    func save(_ journal: NotebookLinkUpdateJournal) throws {
        if journal == saved, FileManager.default.fileExists(atPath: url.path) { return }
        saved = nil
        let data = try JSONEncoder().encode(File(schemaVersion: 1, journal: journal))
        try data.write(to: url, options: .atomic)
        saved = journal
    }
}

extension NoteDocument {
    /// Repairs links two devices rewrote at once, then rewrites stale links
    /// this device is in charge of. Returns the note each rewritten link
    /// reaches.
    func updateLinks(
        noteID: UUID, notes: [UUID: NotebookLinkNote],
        lookup: NotebookLinkResolver.Lookup, inCharge: Set<UUID>
    ) throws -> (changed: Bool, targets: [UUID]) {
        var text = try self.text
        let repairs = try mergedLinkRewriteRepairs(in: text)
        let repaired = try applyLinkRewrites(repairs.map {
            NotebookLinkRewrite(range: $0, destination: "", targetID: noteID)
        }, expectedText: text)
        guard !inCharge.isEmpty else { return (repaired, []) }
        if repaired { text = try self.text }
        let rewrites = NotebookLinkRewriter.staleRewrites(
            in: text, sourceID: noteID, notes: notes, lookup: lookup, inCharge: inCharge)
        let rewrote = try applyLinkRewrites(rewrites, expectedText: text, recording: true)
        return (repaired || rewrote, rewrote ? rewrites.map(\.targetID) : [])
    }
}
