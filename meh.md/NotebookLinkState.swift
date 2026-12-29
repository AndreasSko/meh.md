import Foundation
import NoteCore
import Observation

struct NotebookLinkCompletion: Equatable {
    enum Kind: Equatable {
        case wiki
        /// The `(destination` part of `[label](destination`.
        case markdown(label: String)
    }

    /// Wiki: the whole `[[…]]`. Markdown: from `(` to the caret, plus an
    /// existing `)` right after it.
    let range: NSRange
    let query: String
    var kind: Kind = .wiki
    /// After `!`, as in `![[` or `![label](`: only files can be included.
    var isEmbed = false

    /// What suggestions search for. Until something is typed after `(`,
    /// a Markdown link searches for its label.
    var searchText: String {
        if case .markdown(let label) = kind, query.isEmpty { return label }
        return query
    }

    var isMarkdown: Bool { kind != .wiki }

    static func detect(in text: String, selection: NSRange) -> Self? {
        detectWiki(in: text, selection: selection)
            ?? detectMarkdown(in: text, selection: selection)
    }

    private static func detectWiki(in text: String, selection: NSRange) -> Self? {
        let source = text as NSString
        guard selection.length == 0, selection.location >= 2,
              selection.location <= source.length else { return nil }
        let line = source.lineRange(for: NSRange(location: selection.location - 1, length: 0))
        let prefix = source.substring(with: NSRange(
            location: line.location, length: selection.location - line.location))
        guard let opening = prefix.range(of: "[[", options: .backwards) else { return nil }
        let query = String(prefix[opening.upperBound...])
        guard !query.contains("]"), !query.contains("|"),
              !query.contains("\n"), query.count < 160 else { return nil }
        let start = line.location + NSRange(opening, in: prefix).location
        // Do not offer authoring inside an existing link or code example.
        let probe = (text as NSString).replacingCharacters(
            in: NSRange(location: selection.location, length: 0), with: query.isEmpty ? "Note]]" : "]]")
        guard let link = NotebookLinkParser.parse(probe).first(where: {
            $0.kind == .wiki && NSMaxRange($0.range) > start && $0.range.location <= start
        }), link.destinationRange.location == start + 2 else { return nil }
        let suffix = source.substring(from: selection.location)
        let closingLength = suffix.hasPrefix("]]") ? 2 : 0
        return Self(range: NSRange(location: start,
            length: selection.location - start + closingLength), query: query,
            isEmbed: link.isEmbed)
    }

    private static func isEscaped(_ location: Int, in text: NSString) -> Bool {
        var cursor = location - 1
        while cursor >= 0, text.character(at: cursor) == 92 { cursor -= 1 }
        return (location - 1 - cursor) % 2 == 1
    }

    /// `[label](query` with the caret at the end. A destination that looks
    /// like a web or mail address is left alone.
    private static func detectMarkdown(in text: String, selection: NSRange) -> Self? {
        let source = text as NSString
        guard selection.length == 0, selection.location >= 4,
              selection.location <= source.length else { return nil }
        let line = source.lineRange(for: NSRange(location: selection.location - 1, length: 0))
        let prefix = source.substring(with: NSRange(
            location: line.location, length: selection.location - line.location)) as NSString
        let opening = prefix.range(of: "](", options: .backwards)
        guard opening.location != NSNotFound else { return nil }
        let query = prefix.substring(from: NSMaxRange(opening))
        guard query.count < 160, query.rangeOfCharacter(
                from: CharacterSet(charactersIn: "()[]<>\"\\:")) == nil,
              !["http", "www."].contains(where: query.lowercased().hasPrefix)
        else { return nil }
        // `\[` is label text, as in a wrapped selection that had brackets.
        var labelStart = prefix.range(of: "[", options: .backwards,
            range: NSRange(location: 0, length: opening.location))
        while labelStart.location != NSNotFound,
              isEscaped(labelStart.location, in: prefix) {
            labelStart = prefix.range(of: "[", options: .backwards,
                range: NSRange(location: 0, length: labelStart.location))
        }
        guard labelStart.location != NSNotFound else { return nil }
        let label = prefix.substring(with: NSRange(location: NSMaxRange(labelStart),
            length: opening.location - NSMaxRange(labelStart)))
            .replacingOccurrences(of: #"\\([\[\]\\])"#, with: "$1",
                                  options: .regularExpression)
        let isEmbed = labelStart.location > 0
            && prefix.character(at: labelStart.location - 1) == 0x21
        // An embed's label is optional; a link without one shows nothing.
        guard isEmbed || !label.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let start = line.location + labelStart.location
        let parenthesis = line.location + opening.location + 1
        // Probe the structure with a plain destination, since spaces end a
        // Markdown destination but are fine in a search.
        let suffix = source.substring(from: selection.location)
        let hasClosing = suffix.hasPrefix(")")
        // The caret is inside an existing destination or before its title:
        // a pick would leave the rest behind.
        if let next = suffix.unicodeScalars.first, !hasClosing,
           !CharacterSet.newlines.contains(next) {
            if !CharacterSet.whitespaces.contains(next) { return nil }
            let linkStart = start - (isEmbed ? 1 : 0)
            if NotebookLinkParser.parse(text).contains(where: { $0.range.location == linkStart }) {
                return nil
            }
        }
        let probe = source.replacingCharacters(
            in: NSRange(location: parenthesis + 1, length: selection.location - parenthesis - 1),
            with: hasClosing ? "x" : "x)")
        guard let link = NotebookLinkParser.parse(probe).first(where: {
            $0.kind == .markdown && NSMaxRange($0.range) > start && $0.range.location <= start
        }), link.range.location == start - (link.isEmbed ? 1 : 0) else { return nil }
        return Self(range: NSRange(location: parenthesis,
            length: selection.location - parenthesis + (hasClosing ? 1 : 0)),
            query: query, kind: .markdown(label: label), isEmbed: link.isEmbed)
    }
}

/// A just-closed `[label]` whose label names a note: the chip offers to
/// finish it as a Markdown link.
struct NotebookLinkLabelCompletion: Equatable {
    /// Where `(destination)` goes: right after `]`.
    let location: Int
    let label: String

    static func detect(in text: String, selection: NSRange) -> Self? {
        let source = text as NSString
        guard selection.length == 0, selection.location >= 3,
              selection.location <= source.length,
              source.character(at: selection.location - 1) == 93 else { return nil }
        if selection.location < source.length {
            let next = source.character(at: selection.location)
            // `(`, `[` and `:` already continue the brackets as a link,
            // reference or definition.
            if [UInt16(40), 91, 58].contains(next) { return nil }
        }
        let line = source.lineRange(for: NSRange(location: selection.location - 1, length: 0))
        let prefix = source.substring(with: NSRange(
            location: line.location, length: selection.location - 1 - line.location)) as NSString
        let opening = prefix.range(of: "[", options: .backwards)
        guard opening.location != NSNotFound else { return nil }
        let label = prefix.substring(from: NSMaxRange(opening))
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        // Task boxes and footnotes use brackets too.
        guard !trimmed.isEmpty, !label.contains("]"), !trimmed.hasPrefix("^") else { return nil }
        let lead = prefix.substring(to: opening.location)
        if ["x", "X"].contains(trimmed),
           lead.range(of: #"^\s*([-*+]|\d+[.)])\s+$"#, options: .regularExpression) != nil {
            return nil
        }
        let start = line.location + opening.location
        // `[[Plan]¦]` is a Wikilink being edited, not a label.
        if start > 0, source.character(at: start - 1) == 91 { return nil }
        if selection.location < source.length, source.character(at: selection.location) == 93 {
            return nil
        }
        // A shortcut reference already points somewhere.
        let definition = "(?im)^ {0,3}\\[" + NSRegularExpression.escapedPattern(for: label) + "\\]:"
        if text.range(of: definition, options: .regularExpression) != nil { return nil }
        let probe = source.replacingCharacters(
            in: NSRange(location: selection.location, length: 0), with: "(x)")
        guard NotebookLinkParser.parse(probe).contains(where: {
            $0.kind == .markdown && !$0.isEmbed && $0.range.location == start
        }) else { return nil }
        return Self(location: selection.location, label: trimmed)
    }
}

@MainActor
@Observable
final class NotebookLinkState {
    private struct BacklinkScope: Equatable {
        let replicaID: ObjectIdentifier
        let notebookID: UUID?
        let targetID: UUID
    }

    private(set) var notes: [NotebookLinkNote] = []
    /// Files a link or embed can reach. The Insert Link picker lists notes
    /// only; completions list both.
    private(set) var files: [NotebookLinkNote] = []
    private(set) var backlinks: [NotebookBacklink] = []
    private(set) var unavailableCount = 0
    private(set) var headingNames: [UUID: [String]] = [:]
    private(set) var isLoading = false
    private(set) var error: String?
    private var backlinkScope: BacklinkScope?
    @ObservationIgnored private var revision: NotebookSearchRevision?
    @ObservationIgnored private var corpus: NotebookLinkCorpus?
    @ObservationIgnored private var corpusReplicaID: ObjectIdentifier?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var noteAliases: [UUID: [String]] = [:]
    @ObservationIgnored private var suggestionCache: (key: SuggestionKey, notes: [NotebookLinkNote])?

    func refresh(replica: NotebookReplica, targetID: UUID? = nil) async {
        if let targetID { prepareBacklinks(replica: replica, targetID: targetID) }
        generation += 1
        let request = generation
        let expected = replica.searchRevision
        isLoading = true
        error = nil
        // Note names and paths are already in the catalog. Authoring should
        // not wait for every body to be read for aliases, headings, or backlinks.
        let targets = replica.linkTargets
        notes = targets.filter { !$0.isFile }
        files = targets.filter(\.isFile)
        suggestionCache = nil
        defer { if request == generation { isLoading = false } }
        do {
            let source: NotebookLinkCorpus
            if corpusReplicaID == ObjectIdentifier(replica), expected == revision,
               let corpus { source = corpus }
            else { source = try await replica.linkCorpus() }
            try Task.checkCancellation()
            guard request == generation,
                  canPublish(expected, current: replica.searchRevision, targetID: targetID) else { return }
            let derived = await Task.detached(priority: .userInitiated) {
                let backlinks = targetID.map {
                    NotebookLinkIndex(texts: source.texts, notes: source.notes).backlinks(to: $0)
                } ?? []
                return (backlinks,
                        source.texts.mapValues { NotebookLinkParser.aliases(in: $0) },
                        source.texts.mapValues { NotebookLinkParser.headings(in: $0) })
            }.value
            guard request == generation,
                  canPublish(expected, current: replica.searchRevision, targetID: targetID) else { return }
            corpus = source
            corpusReplicaID = ObjectIdentifier(replica)
            revision = expected == replica.searchRevision ? expected : nil
            notes = source.notes.filter { !$0.isFile }
            files = source.notes.filter(\.isFile)
            noteAliases = derived.1
            suggestionCache = nil
            headingNames = derived.2
            if targetID != nil {
                backlinks = derived.0
                unavailableCount = source.unavailableIDs.count
            }
            error = nil
        } catch is CancellationError { }
        catch { if request == generation { self.error = error.localizedDescription } }
    }

    /// Clear a previous note's rows synchronously, before sheet presentation
    /// or any corpus-loading suspension. Cached corpus data remains reusable.
    func prepareBacklinks(replica: NotebookReplica, targetID: UUID) {
        let scope = BacklinkScope(replicaID: ObjectIdentifier(replica),
            notebookID: replica.searchRevision.notebookID, targetID: targetID)
        if backlinkScope != scope {
            generation += 1
            backlinks = []
            unavailableCount = 0
            error = nil
            backlinkScope = scope
        }
        isLoading = true
    }

    func hasBacklinkScope(replica: NotebookReplica, targetID: UUID) -> Bool {
        backlinkScope == BacklinkScope(replicaID: ObjectIdentifier(replica),
            notebookID: replica.searchRevision.notebookID, targetID: targetID)
    }

    private func canPublish(_ expected: NotebookSearchRevision,
                            current: NotebookSearchRevision, targetID: UUID?) -> Bool {
        if targetID != nil { return expected == current }
        // Title suggestions can publish during typing. Their paths only depend
        // on catalog heads; a stale body snapshot is never cached as current.
        return expected.notebookID == current.notebookID
            && expected.catalogHeads == current.catalogHeads
    }

    /// Notes for a link query, best first. With no query, the recent notes
    /// come first. Otherwise a better match always wins: title start, then a
    /// word start, then anywhere in the title or an alias, then only the
    /// folder path. Recency only orders notes within the same group, so the
    /// list doesn't reshuffle under the caret. The note being edited is left
    /// out, since linking a note to itself only makes sense with a heading.
    ///
    /// With `thenRecent`, the recent notes follow the matches, as for an
    /// empty query.
    func suggestions(for query: String, excluding excludedID: UUID? = nil,
                     recents: [NotebookRecentNote] = [], thenRecent: Bool = false,
                     targets: SuggestionTargets = .notes) -> [NotebookLinkNote] {
        // Rendering and arrow keys ask for the same list on every keystroke.
        // Read before the cache, so a view drawing a cached list still
        // redraws when a refresh changes it.
        let notes = targets == .files ? [] : notes
        let files = targets == .notes ? [] : files
        let key = SuggestionKey(query: query, excludedID: excludedID, recents: recents,
                                thenRecent: thenRecent, targets: targets)
        if let cached = suggestionCache, cached.key == key { return cached.notes }
        let candidates = switch targets {
        case .notes: notes
        case .files: files
        case .all: notes + files
        }
        var recency: [UUID: Int] = [:]
        for (index, note) in recents.enumerated() { recency[note.id] = index }
        var result = rankedSuggestions(for: query, in: candidates, excluding: excludedID,
                                       recency: recency)
        if thenRecent, !query.isEmpty {
            let matched = Set(result.map(\.id))
            result += rankedSuggestions(for: "", in: candidates, excluding: excludedID,
                                        recency: recency)
                .filter { !matched.contains($0.id) }
        }
        suggestionCache = (key, result)
        return result
    }

    /// Notes and files for a `[[` or `](` completion, and only files after
    /// `!`. Right after `](`, the ones the label names come first and the
    /// recent ones follow, so the list opens before anything is typed.
    func suggestions(for completion: NotebookLinkCompletion, excluding excludedID: UUID? = nil,
                     recents: [NotebookRecentNote] = []) -> [NotebookLinkNote] {
        suggestions(for: completion.searchText, excluding: excludedID, recents: recents,
                    thenRecent: completion.isMarkdown && completion.query.isEmpty,
                    targets: completion.isEmbed ? .files : .all)
    }

    enum SuggestionTargets: Equatable { case notes, files, all }

    private struct SuggestionKey: Equatable {
        let query: String
        let excludedID: UUID?
        let recents: [NotebookRecentNote]
        let thenRecent: Bool
        let targets: SuggestionTargets
    }

    private func rankedSuggestions(for query: String, in candidates: [NotebookLinkNote],
                                   excluding excludedID: UUID?,
                                   recency: [UUID: Int]) -> [NotebookLinkNote] {
        let name = (query.components(separatedBy: "#").first ?? query)
            .trimmingCharacters(in: .whitespaces)
        let ranked: [(note: NotebookLinkNote, tier: Int, title: String)] = candidates.compactMap { note in
            guard note.id != excludedID else { return nil }
            let title = NotebookNoteName.title(from: note.name)
            guard let tier = Self.matchTier(name, title: title, path: note.fullPath,
                                            aliases: noteAliases[note.id] ?? []) else { return nil }
            return (note, tier, title)
        }
        return ranked.sorted { left, right in
            if left.tier != right.tier { return left.tier < right.tier }
            let leftRecency = recency[left.note.id] ?? .max
            let rightRecency = recency[right.note.id] ?? .max
            if leftRecency != rightRecency { return leftRecency < rightRecency }
            let order = left.title.localizedStandardCompare(right.title)
            if order != .orderedSame { return order == .orderedAscending }
            if left.note.path != right.note.path { return left.note.path < right.note.path }
            return left.note.id.uuidString < right.note.id.uuidString
        }.map(\.note)
    }

    /// 0 title start, 1 word start, 2 title or alias, 3 path; nil no match.
    static func matchTier(_ query: String, title: String, path: String,
                          aliases: [String]) -> Int? {
        if query.isEmpty { return 0 }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var searchRange = title.startIndex..<title.endIndex
        var best: Int?
        while let match = title.range(of: query, options: options, range: searchRange) {
            if match.lowerBound == title.startIndex { return 0 }
            let previous = title[title.index(before: match.lowerBound)]
            if !previous.isLetter && !previous.isNumber { best = 1; break }
            best = best ?? 2
            searchRange = title.index(after: match.lowerBound)..<title.endIndex
        }
        if let best { return best }
        if aliases.contains(where: { $0.range(of: query, options: options) != nil }) { return 2 }
        if path.range(of: query, options: options) != nil { return 3 }
        return nil
    }

    func alias(for query: String, noteID: UUID) -> String? {
        guard !query.isEmpty, !query.contains("#"),
              let note = notes.first(where: { $0.id == noteID }),
              !NotebookNoteName.title(from: note.name).localizedCaseInsensitiveContains(query)
        else { return nil }
        return noteAliases[noteID]?.first { $0.localizedCaseInsensitiveContains(query) }
    }

    func clear() {
        generation += 1
        notes = []; files = []; backlinks = []; corpus = nil; revision = nil; noteAliases = [:]
        suggestionCache = nil
        backlinkScope = nil; corpusReplicaID = nil
        unavailableCount = 0; headingNames = [:]; isLoading = false; error = nil
    }
}
