import Foundation

/// A link destination that has to change so the link still reaches its note.
public struct NotebookLinkRewrite: Sendable, Equatable {
    /// The UTF-16 range of the old destination.
    public let range: NSRange
    public let destination: String
    public let targetID: UUID
    /// Where the whole link starts, such as its first `[`.
    public let linkLocation: Int?

    public init(range: NSRange, destination: String, targetID: UUID, linkLocation: Int? = nil) {
        self.range = range
        self.destination = destination
        self.targetID = targetID
        self.linkLocation = linkLocation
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
        let occurrences = NotebookLinkParser.parse(text)
        // A reference changes with its definition.
        for occurrence in occurrences where occurrence.form != .reference {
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
            var destination: String?
            if occurrence.kind == .wiki, !parts.path.contains("/") {
                // A bare name stays a bare name while it still reaches the note.
                let named = NotebookLinkNote(id: targetID, name: targetNote.name, path: "")
                destination = NotebookLinkDestination.make(
                    target: named, source: NotebookLinkNote(id: source.id, name: source.name, path: ""),
                    kind: .wiki, fragment: parts.fragment, includeExtension: includeExtension)
            }
            if destination.map(resolves) != true {
                destination = NotebookLinkDestination.make(
                    target: targetNote, source: source, kind: occurrence.kind,
                    fragment: parts.fragment, includeExtension: includeExtension)
            }
            if destination.map(resolves) != true, occurrence.kind == .wiki {
                // An explicit relative wiki path avoids suffix ambiguities.
                let relativeSource = NotebookLinkNote(
                    id: source.id, name: source.name, path: source.path, rootID: source.id)
                destination = NotebookLinkDestination.make(
                    target: targetNote, source: relativeSource, kind: .wiki,
                    fragment: parts.fragment, includeExtension: includeExtension)
            }
            guard var destination, resolves(destination) else { continue }
            let written = NotebookLinkResolver.path(of: occurrence)
            if occurrence.kind == .markdown, !written.hasPrefix("."), !written.hasPrefix("/"),
               destination.hasPrefix("./"), resolves(String(destination.dropFirst(2))) {
                // `Target.md` stays without `./`, as written.
                destination.removeFirst(2)
            }
            // An image that uses the same definition reaches a file, which
            // may not have moved with the note: it must reach it still.
            if occurrence.form == .definition {
                let images = occurrences.filter {
                    $0.form == .reference && $0.isEmbed
                        && $0.destinationRange.location == occurrence.destinationRange.location
                }
                guard images.allSatisfy({ image in
                    guard let (id, fragment) = meant(image) else { return false }
                    return reaches(NotebookLinkOccurrence(
                        range: image.range, destinationRange: image.destinationRange,
                        destination: destination, label: image.label,
                        kind: image.kind, isEmbed: true), .resolved(noteID: id, fragment: fragment))
                }) else { continue }
            }
            rewrites.append(NotebookLinkRewrite(
                range: occurrence.destinationRange, destination: destination,
                targetID: targetID, linkLocation: occurrence.range.location))
        }
        if keepsLinks(text, occurrences, rewrites) { return rewrites }
        // Some new destinations change how the note reads, alone or together,
        // such as two names with a backtick making a code span. Keep the
        // others; those links keep their old destination, which still
        // opens the note here.
        var kept: [NotebookLinkRewrite] = []
        for rewrite in rewrites where keepsLinks(text, occurrences, kept + [rewrite]) {
            kept.append(rewrite)
        }
        return kept
    }

    /// Whether the text still has the same links after the rewrites: a
    /// name such as `Run<!--` or one with a backtick can turn the rest of
    /// the note into a comment or code.
    private static func keepsLinks(
        _ text: String, _ occurrences: [NotebookLinkOccurrence],
        _ rewrites: [NotebookLinkRewrite]
    ) -> Bool {
        guard !rewrites.isEmpty else { return true }
        let next = NSMutableString(string: text)
        // By place, since an image's link comes before the image in a
        // linked image but its destination comes after.
        for rewrite in rewrites.sorted(by: { $0.range.location > $1.range.location }) {
            next.replaceCharacters(in: rewrite.range, with: rewrite.destination)
        }
        let after = NotebookLinkParser.parse(next as String)
        guard after.count == occurrences.count else { return false }
        let old = text as NSString
        // By the old destination's place, which a definition shares with
        // its references.
        let written = Dictionary(uniqueKeysWithValues: rewrites.map {
            ($0.range.location, $0.destination)
        })
        // A linked image's new destination sits inside its link's label.
        func label(of link: NotebookLinkOccurrence) -> String? {
            guard let label = link.label, link.kind == .markdown else { return link.label }
            let range = NSRange(location: link.range.location + (link.isEmbed ? 2 : 1),
                                length: label.utf16.count)
            let edited = NSMutableString(string: label)
            for rewrite in rewrites.sorted(by: { $0.range.location > $1.range.location })
            where NSIntersectionRange(rewrite.range, range) == rewrite.range {
                edited.replaceCharacters(in: NSRange(location: rewrite.range.location - range.location,
                                                     length: rewrite.range.length),
                                         with: rewrite.destination)
            }
            return edited as String
        }
        for (before, now) in zip(occurrences, after) {
            let expected = written[before.destinationRange.location]
                ?? old.substring(with: before.destinationRange)
            guard now.kind == before.kind, now.form == before.form, now.label == label(of: before),
                  now.isEmbed == before.isEmbed,
                  next.substring(with: now.destinationRange) == expected else { return false }
        }
        return true
    }

    /// Links that only reach their note through a place it was moved or
    /// renamed from, when this device is in charge of that note or of the
    /// note that holds the link. The new destination must reach the note
    /// both with and without the earlier places, so it never opens the
    /// chooser.
    public static func staleRewrites(
        in text: String, sourceID: UUID,
        notes: [UUID: NotebookLinkNote], lookup: NotebookLinkResolver.Lookup,
        inCharge: Set<UUID>
    ) -> [NotebookLinkRewrite] {
        guard let source = notes[sourceID] else { return [] }
        let sourceInCharge = inCharge.contains(sourceID)
        return rewrites(
            in: text, source: source,
            meant: { occurrence in
                guard case .resolved(let id, let fragment) = lookup.resolve(
                    occurrence, sourceID: sourceID),
                    sourceInCharge || inCharge.contains(id) else { return nil }
                return (id, fragment)
            },
            target: { notes[$0] },
            reaches: { candidate, expected in
                lookup.resolveCurrent(candidate, sourceID: sourceID) == expected
                    && lookup.resolve(candidate, sourceID: sourceID) == expected
            })
    }
}

/// A link destination that link upkeep wrote, kept in the note so a merge of
/// two devices' rewrites can be recognized as such. Automerge cursors name
/// characters the same way on every device; the record names the written
/// characters and the link they were written into by theirs.
struct NotebookLinkRewriteRecord: Codable, Equatable, Sendable {
    /// Unique per record; breaks ties between records of the same time.
    var id: String
    var target: UUID
    var to: String
    var at: Date
    /// The cursor of the first character written.
    var insertion: String
    /// A hash of the cursors of all characters written, so a piece the
    /// user edited since doesn't count as written by upkeep.
    var fingerprint: String
    /// The cursor of the link's first character, such as its first `[`:
    /// the same for every device that rewrote this link.
    var anchor: String

    /// The later record wins; every device orders them the same way.
    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.at, lhs.id) < (rhs.at, rhs.id)
    }
}
