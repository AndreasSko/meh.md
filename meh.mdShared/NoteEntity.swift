import AppIntents
import MehWidgetData

nonisolated struct NoteEntity: AppEntity {
    let id: UUID
    let title: String
    let folders: [String]

    init(_ note: MehWidgetSnapshot.Note) {
        id = note.id
        title = note.title
        folders = note.folders
    }

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Note"
    static let defaultQuery = NoteEntityQuery()

    var displayRepresentation: DisplayRepresentation {
        if folders.isEmpty { return DisplayRepresentation(title: "\(title)") }
        return DisplayRepresentation(
            title: "\(title)", subtitle: "\(folders.joined(separator: " › "))"
        )
    }
}

/// The picker lists pins and recent notes first; search finds the rest.
nonisolated struct NoteEntityQuery: EntityStringQuery {
    private var notes: [MehWidgetSnapshot.Note] {
        MehWidgetStore()?.load()?.notesForPicker ?? []
    }

    func entities(for identifiers: [UUID]) async throws -> [NoteEntity] {
        let wanted = Set(identifiers)
        return notes.filter { wanted.contains($0.id) }.map(NoteEntity.init)
    }

    func entities(matching string: String) async throws -> [NoteEntity] {
        notes.filter {
            $0.title.localizedStandardContains(string)
                || $0.folders.contains { $0.localizedStandardContains(string) }
        }.map(NoteEntity.init)
    }

    func suggestedEntities() async throws -> [NoteEntity] {
        notes.map(NoteEntity.init)
    }
}
