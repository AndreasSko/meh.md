import Foundation

/// A link destination that has to change so the link still reaches its note.
public struct NotebookLinkRewrite: Sendable, Equatable {
    /// The UTF-16 range of the old destination.
    public let range: NSRange
    public let destination: String
    public let targetID: UUID

    public init(range: NSRange, destination: String, targetID: UUID) {
        self.range = range
        self.destination = destination
        self.targetID = targetID
    }
}

public enum NotebookLinkRewriter {
    /// Destinations in `text` that no longer reach the note they meant.
    /// `meant` says which note a link points to (nil to leave it alone),
    /// and `reaches` checks a new destination against where notes are now.
    /// Labels, fragments and the link's kind stay as they are, and a link
    /// with no destination that `reaches` accepts is left unchanged.
    static func rewrites(
        in text: String,
        source: NotebookLinkNote,
        meant: (NotebookLinkOccurrence) -> (id: UUID, fragment: String?)?,
        target: (UUID) -> NotebookLinkNote?,
        reaches: (NotebookLinkOccurrence, NotebookLinkResolution) -> Bool
    ) -> [NotebookLinkRewrite] {
        var rewrites: [NotebookLinkRewrite] = []
        for occurrence in NotebookLinkParser.parse(text) {
            guard let (targetID, fragment) = meant(occurrence),
                  let targetNote = target(targetID) else { continue }
            let expected = NotebookLinkResolution.resolved(noteID: targetID, fragment: fragment)
            func resolves(_ destination: String) -> Bool {
                reaches(NotebookLinkOccurrence(
                    range: occurrence.range, destinationRange: occurrence.destinationRange,
                    destination: destination, label: occurrence.label,
                    kind: occurrence.kind, isEmbed: occurrence.isEmbed), expected)
            }
            guard !resolves(occurrence.destination) else { continue }
            let parts = NotebookLinkParser.literalDestinationParts(occurrence.destination)
            let includeExtension = !(NotebookLinkResolver.path(of: occurrence) as NSString)
                .pathExtension.isEmpty
            var destination = NotebookLinkDestination.make(
                target: targetNote, source: source, kind: occurrence.kind,
                fragment: parts.fragment, includeExtension: includeExtension)
            if destination.map(resolves) != true, occurrence.kind == .wiki {
                // An explicit relative wiki path avoids suffix ambiguities.
                let relativeSource = NotebookLinkNote(
                    id: source.id, name: source.name, path: source.path, rootID: source.id)
                destination = NotebookLinkDestination.make(
                    target: targetNote, source: relativeSource, kind: .wiki,
                    fragment: parts.fragment, includeExtension: includeExtension)
            }
            guard let destination, resolves(destination) else { continue }
            rewrites.append(NotebookLinkRewrite(
                range: occurrence.destinationRange, destination: destination,
                targetID: targetID))
        }
        return rewrites
    }
}
