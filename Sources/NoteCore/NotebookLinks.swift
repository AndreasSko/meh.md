import Foundation

public enum NotebookLinkKind: String, Sendable, Equatable {
    /// `url` is a plain web address or a `<...>` autolink. It opens outside
    /// the app and never resolves to a note.
    case wiki, markdown, url
}

/// Where a Markdown link writes its destination.
public enum NotebookLinkForm: Sendable, Equatable {
    /// In the link itself, as in `[text](destination)`, and for every wiki
    /// link and address.
    case inline
    /// In a definition elsewhere in the note, as in `[text][label]`,
    /// `[label][]` or `[label]`. `destinationRange` is the definition's.
    case reference
    /// `[label]: destination` gives a label its destination; `label` is
    /// the label as written.
    case definition
}

public struct NotebookLinkOccurrence: Sendable, Equatable {
    public let range: NSRange
    public let destinationRange: NSRange
    public let destination: String
    public let label: String?
    public let kind: NotebookLinkKind
    public let isEmbed: Bool
    /// False for a paint-only Markdown link still being typed.
    public let isComplete: Bool
    public let form: NotebookLinkForm

    public init(range: NSRange, destinationRange: NSRange, destination: String,
                label: String?, kind: NotebookLinkKind, isEmbed: Bool,
                isComplete: Bool = true, form: NotebookLinkForm = .inline) {
        self.range = range
        self.destinationRange = destinationRange
        self.destination = destination
        self.label = label
        self.kind = kind
        self.isEmbed = isEmbed
        self.isComplete = isComplete
        self.form = form
    }

    /// The text that opens the link: all of it, or a definition's destination.
    public var openingRange: NSRange { form == .definition ? destinationRange : range }
}

/// A local, rebuildable interpretation of literal Markdown, using UTF-16 ranges.
/// Incomplete occurrences are opt-in for paint-only typing styles; consumers
/// resolving, indexing, or rewriting links must use the complete default.
public enum NotebookLinkParser {
    /// `definitions` adds definitions from outside `text`, in its
    /// coordinates, for references in `text`; the first one of a label wins.
    public static func parse(_ text: String, includingIncomplete: Bool = false,
                             allowFrontmatter: Bool = true,
                             context: BlockContext = BlockContext(),
                             readsBlocks: Bool = true,
                             definitions: [NotebookLinkOccurrence] = []) -> [NotebookLinkOccurrence] {
        parse(text, includingIncomplete: includingIncomplete,
              excluding: incrementalContext(in: text, allowFrontmatter: allowFrontmatter,
                                            context: context, readsBlocks: readsBlocks),
              definitions: definitions)
    }

    /// Parses with the code and comment units of an ``incrementalContext(in:allowFrontmatter:context:readsBlocks:)``
    /// for the same text, so the block pass runs once.
    public static func parse(_ text: String, includingIncomplete: Bool = false,
                             excluding context: IncrementalContext,
                             definitions: [NotebookLinkOccurrence] = []) -> [NotebookLinkOccurrence] {
        parse(text, includingIncomplete: includingIncomplete, excluding: context,
              labels: Labels(context.definitions + definitions))
    }

    /// Parses with `labels` built once for many texts, such as table cells.
    /// They must include the definitions in `text` itself.
    public static func parse(_ text: String, includingIncomplete: Bool = false,
                             excluding context: IncrementalContext,
                             labels: Labels) -> [NotebookLinkOccurrence] {
        parse(text, includingIncomplete: includingIncomplete, blocked: context.blocked,
              definitions: context.definitions, labels: labels.definitions)
    }

    /// The definition each normalized label stands for: the first one.
    public struct Labels {
        let definitions: [String: NotebookLinkOccurrence]

        public init(_ definitions: [NotebookLinkOccurrence]) {
            var labels: [String: NotebookLinkOccurrence] = [:]
            for definition in definitions.sorted(by: { $0.range.location < $1.range.location }) {
                if let label = definition.label {
                    labels[normalizedLabel(label)] = labels[normalizedLabel(label)] ?? definition
                }
            }
            self.definitions = labels
        }
    }

    /// HTML that can end a paragraph, after its `<`: a comment, `<?`,
    /// `<!`, or a block tag such as `<div`, as in CommonMark. Other tags,
    /// such as `<foo>`, can't, so a definition's `<foo>` stays a destination.
    static func startsInterruptingHTML<T: Collection>(_ rest: T) -> Bool where T.Element == UInt16 {
        guard let first = rest.first else { return false }
        if first == 63 { return true }
        if first == 33 {
            let next = Array(rest.dropFirst().prefix(7))
            return next.starts(with: [45, 45]) || next == Array("[CDATA[".utf16)
                || next.first.map { (65...90).contains($0) || (97...122).contains($0) } == true
        }
        let closing = first == 47
        let name = String(decoding: rest.dropFirst(closing ? 1 : 0).prefix { unit in
            (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit)
        }, as: UTF16.self).lowercased()
        let after = rest.dropFirst((closing ? 1 : 0) + name.count).first
        if !closing, ["pre", "script", "style", "textarea"].contains(name) {
            return after.map { $0 == 32 || $0 == 9 || $0 == 62 } ?? true
        }
        guard htmlBlockTags.contains(name) else { return false }
        guard let after else { return true }
        return after == 32 || after == 9 || after == 62
            || after == 47 && rest.dropFirst((closing ? 1 : 0) + name.count + 1).first == 62
    }

    private static let htmlBlockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption",
        "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2",
        "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe", "legend", "li",
        "link", "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option",
        "p", "param", "search", "section", "summary", "table", "tbody", "td", "tfoot", "th",
        "thead", "title", "tr", "track", "ul",
    ]

    /// The starts of the lines that `definitions` take up.
    public static func lineStarts(of definitions: [NotebookLinkOccurrence],
                                  in source: NSString) -> Set<Int> {
        var starts = Set<Int>()
        for definition in definitions {
            starts.insert(source.lineRange(for: NSRange(location: definition.range.location, length: 0)).location)
            for offset in definition.range.location..<NSMaxRange(definition.range) {
                let unit = source.character(at: offset)
                if unit == 10 || unit == 13 && (offset + 1 == source.length || source.character(at: offset + 1) != 10) {
                    starts.insert(offset + 1)
                }
            }
        }
        return starts
    }

    /// How CommonMark matches a reference to its definition: without case,
    /// with runs of whitespace as one space.
    public static func normalizedLabel(_ label: String) -> String {
        label.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .joined(separator: " ").folding(options: .caseInsensitive, locale: nil)
    }

    private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (33...47).contains(unit) || (58...64).contains(unit)
            || (91...96).contains(unit) || (123...126).contains(unit)
    }

    /// A link label: up to 999 characters, not blank, with no unescaped
    /// brackets. `[^1]` is a footnote, not a label.
    private static func isLabel(_ units: ArraySlice<UInt16>) -> Bool {
        guard units.count <= 999, units.first != 94,
              units.contains(where: { ![UInt16(32), 9, 10, 13].contains($0) }) else { return false }
        var escaped = false
        for unit in units {
            if !escaped, unit == 91 || unit == 93 { return false }
            escaped = !escaped && unit == 92
        }
        return true
    }

    private static func parse(_ text: String, includingIncomplete: Bool,
                              blocked: [Bool], definitions: [NotebookLinkOccurrence],
                              labels: [String: NotebookLinkOccurrence]) -> [NotebookLinkOccurrence] {
        let source = text as NSString
        let units = Array(text.utf16)
        var result: [NotebookLinkOccurrence] = []
        var i = 0
        var nextDefinition = 0
        // The labels being read, innermost last; `end` is a label's closing
        // bracket. A label may hold images, as in `[![](tram.jpg)](https://…)`,
        // and an image's label links. A link in a link's label wins over
        // it, at any depth, as in CommonMark: the outer one is then text.
        var scopes: [(index: Int, end: Int, upper: Int, embed: Bool)] = []
        var dropped = Set<Int>()
        func fits(_ upper: Int) -> Bool { scopes.last.map { upper <= $0.end } ?? true }
        func escaped(_ offset: Int) -> Bool {
            var cursor = offset - 1
            var count = 0
            while cursor >= 0 && units[cursor] == 92 { count += 1; cursor -= 1 }
            return count % 2 == 1
        }
        func available(_ offset: Int) -> Bool {
            offset < units.count && !blocked[offset]
        }
        // Each `[` with the `]` that closes it on its line, and each `<`,
        // found once so nested labels don't read their text again.
        var closings: [Int: Int] = [:]
        var angles: [Int] = []
        var openings: [Int] = []
        for offset in units.indices {
            switch units[offset] {
            case 10: openings.removeAll(keepingCapacity: true)
            case 91 where !blocked[offset] && !escaped(offset): openings.append(offset)
            case 93 where !blocked[offset] && !escaped(offset):
                if let opening = openings.popLast() { closings[opening] = offset }
            case 60 where !blocked[offset] && !escaped(offset): angles.append(offset)
            default: break
            }
        }
        /// The destination and end of `(destination "title")` after the
        /// label's closing bracket, and whether its `)` is there yet.
        func inline(after closing: Int) -> (destination: NSRange, upper: Int, complete: Bool)? {
            guard available(closing + 1), units[closing + 1] == 40 else { return nil }
            var cursor = closing + 2
            while available(cursor), units[cursor] == 32 || units[cursor] == 9 { cursor += 1 }
            let angled = available(cursor) && units[cursor] == 60
            if angled { cursor += 1 }
            let destinationStart = cursor
            var parentheses = 0
            while available(cursor), units[cursor] != 10 {
                let unit = units[cursor]
                if !escaped(cursor) {
                    if angled && unit == 62 { break }
                    if !angled {
                        if unit == 40 { parentheses += 1 }
                        if unit == 41 { if parentheses == 0 { break }; parentheses -= 1 }
                        if parentheses == 0 && (unit == 32 || unit == 9) { break }
                    }
                }
                cursor += 1
            }
            let destinationEnd = cursor
            if angled {
                guard available(cursor), units[cursor] == 62 else { return nil }
                cursor += 1
            }
            let afterDestination = cursor
            while available(cursor), units[cursor] == 32 || units[cursor] == 9 { cursor += 1 }
            if available(cursor), [UInt16(34), 39, 40].contains(units[cursor]) {
                // A title needs a space after an angle-bracket destination.
                guard !angled || cursor > afterDestination else { return nil }
                let quote = units[cursor] == 40 ? UInt16(41) : units[cursor]
                cursor += 1
                while available(cursor), units[cursor] != 10 {
                    if units[cursor] == quote && !escaped(cursor) { break }
                    cursor += 1
                }
                guard available(cursor), units[cursor] == quote else { return nil }
                cursor += 1
                while available(cursor), units[cursor] == 32 || units[cursor] == 9 { cursor += 1 }
            }
            let complete = available(cursor) && units[cursor] == 41
            let atLineEnd = cursor == units.count || (cursor < units.count && units[cursor] == 10)
            guard complete || (includingIncomplete && atLineEnd) else { return nil }
            return (NSRange(location: destinationStart, length: destinationEnd - destinationStart),
                    complete ? cursor + 1 : cursor, complete)
        }
        /// The definition and end of `[label]`, `[]` or nothing after the
        /// text's closing bracket, as a full, collapsed or shortcut reference.
        /// `[ ]` or `[x]` after a list marker, then a space: a task's box.
        func isTaskBox(at opening: Int, closing: Int) -> Bool {
            guard closing - opening == 2, [UInt16(32), 120, 88].contains(units[opening + 1]),
                  closing + 1 == units.count || [UInt16(32), 9, 10, 13].contains(units[closing + 1])
            else { return false }
            var start = opening
            while start > 0, units[start - 1] != 10, units[start - 1] != 13 { start -= 1 }
            return source.substring(with: NSRange(location: start, length: opening - start))
                .range(of: #"^(?:[ \t]*(?:>[ \t]?|(?:[-+*]|\d{1,9}[.)])[ \t]+))*(?:[-+*]|\d{1,9}[.)])[ \t]+$"#,
                       options: .regularExpression) != nil
        }
        func reference(at opening: Int, closing: Int) -> (definition: NotebookLinkOccurrence, upper: Int)? {
            var key = opening + 1..<closing
            var upper = closing + 1
            if available(closing + 1), units[closing + 1] == 91 {
                // A label is plain text: backticks in it start no code span.
                // Like link text, it ends with its line.
                var end = closing + 2
                while end < units.count, units[end] != 93, units[end] != 91,
                      units[end] != 10, units[end] != 13 {
                    // A backslash escapes the next character, not a line break.
                    let next = end + 1 < units.count ? units[end + 1] : 10
                    end += units[end] == 92 && next != 10 && next != 13 ? 2 : 1
                }
                if end < units.count, !blocked[end], units[end] == 93 {
                    if end > closing + 2 { key = closing + 2..<end }
                    upper = end + 1
                }
            }
            guard isLabel(units[key]), !isTaskBox(at: opening, closing: closing),
                  let definition = labels[normalizedLabel(source.substring(
                      with: NSRange(location: key.lowerBound, length: key.count)))]
            else { return nil }
            return (definition, upper)
        }
        while i < units.count {
            if let scope = scopes.last, i >= scope.end {
                scopes.removeLast()
                i = dropped.contains(scope.index) ? scope.end + 1 : scope.upper
                continue
            }
            while nextDefinition < definitions.count,
                  definitions[nextDefinition].range.location < i { nextDefinition += 1 }
            if nextDefinition < definitions.count, definitions[nextDefinition].range.location == i {
                result.append(definitions[nextDefinition])
                i = NSMaxRange(definitions[nextDefinition].range)
                continue
            }
            if available(i), !escaped(i), scopes.isEmpty || units[i] == 60,
               let link = autolink(at: i, in: source, units: units, available: available) {
                // Inside a label, `<https://…>` is still one address, so
                // an image written in it is part of the address.
                if scopes.isEmpty { result.append(link) }
                i = NSMaxRange(link.range)
                continue
            }
            guard available(i), units[i] == 91, !escaped(i) else { i += 1; continue }
            let embed = i > 0 && units[i - 1] == 33 && !escaped(i - 1)
            let start = embed ? i - 1 : i
            if embed || scopes.isEmpty, available(i + 1), units[i + 1] == 91 {
                var end = i + 2
                var pipe: Int?
                while end < units.count, units[end] != 10 {
                    if !blocked[end] && !escaped(end) {
                        if units[end] == 124 && pipe == nil { pipe = end }
                        if units[end] == 93, available(end + 1), units[end + 1] == 93 { break }
                    }
                    end += 1
                }
                if available(end + 1), units[end] == 93, units[end + 1] == 93 {
                    let destinationRange = NSRange(location: i + 2, length: (pipe ?? end) - i - 2)
                    let destination = source.substring(with: destinationRange)
                    if !destination.trimmingCharacters(in: .whitespaces).isEmpty, fits(end + 2) {
                        result.append(.init(
                            range: NSRange(location: start, length: end + 2 - start),
                            destinationRange: destinationRange, destination: destination,
                            label: pipe.map { source.substring(with: NSRange(location: $0 + 1, length: end - $0 - 1)) },
                            kind: .wiki, isEmbed: embed
                        ))
                    }
                    i = end + 2
                    continue
                }
            }
            // Inline Markdown links: nested label brackets and destination parentheses.
            guard let closing = closings[i] else { i += 1; continue }
            // An autolink that starts in the text and ends after it wins.
            // It holds no `<`, so only the last one in the text can start it.
            var low = 0
            var high = angles.count
            while low < high {
                let middle = (low + high) / 2
                if angles[middle] < closing { low = middle + 1 } else { high = middle }
            }
            guard low == 0 || angles[low - 1] <= i
                    || autolink(at: angles[low - 1], in: source, units: units, available: available)
                        .map({ NSMaxRange($0.range) > closing + 1 }) != true
            else { i += 1; continue }
            let text = source.substring(with: NSRange(location: i + 1, length: closing - i - 1))
            let link: NotebookLinkOccurrence
            if let (destinationRange, upper, complete) = inline(after: closing) {
                link = .init(
                    range: NSRange(location: start, length: upper - start),
                    destinationRange: destinationRange,
                    destination: source.substring(with: destinationRange),
                    label: text, kind: .markdown, isEmbed: embed, isComplete: complete)
            } else if !labels.isEmpty, let (definition, upper) = reference(at: i, closing: closing) {
                link = .init(
                    range: NSRange(location: start, length: upper - start),
                    destinationRange: definition.destinationRange,
                    destination: definition.destination,
                    label: text, kind: .markdown, isEmbed: embed, form: .reference)
            } else {
                i += 1
                continue
            }
            let upper = NSMaxRange(link.range)
            guard fits(upper) else { i += 1; continue }
            // A space in a bare destination is this editor's leniency, so
            // such a link doesn't win over a CommonMark link around it.
            if !embed, !scopes.isEmpty, link.form != .reference,
               link.destinationRange.location > 0, units[link.destinationRange.location - 1] != 60,
               units[link.destinationRange.location..<NSMaxRange(link.destinationRange)]
                .contains(where: { $0 == 32 || $0 == 9 }) {
                i += 1
                continue
            }
            result.append(link)
            if link.isComplete {
                // The scopes around a dropped one are dropped already.
                if !embed {
                    for scope in scopes.reversed() where !scope.embed {
                        guard dropped.insert(scope.index).inserted else { break }
                    }
                }
                scopes.append((result.count - 1, closing, upper, embed))
                i += 1
            } else {
                i = upper
            }
        }
        if dropped.isEmpty { return result }
        return result.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
    }

    /// A `[label]: destination "title"` definition after the line's
    /// container markers from `start`, ending before `end`. Its range ends
    /// after the title or destination; only spaces may follow on that line.
    /// With `end` past the line, the label and title may go on over lines,
    /// and one line break may come before the destination and the title.
    private static func definition(
        in source: NSString, units: [UInt16], from start: Int, to end: Int
    ) -> NotebookLinkOccurrence? {
        func spaces(_ cursor: inout Int) {
            while cursor < end, units[cursor] == 32 || units[cursor] == 9 { cursor += 1 }
        }
        var opening = start
        // List markers and quote markers this line opens.
        while true {
            spaces(&opening)
            guard opening < end else { return nil }
            if units[opening] == 62 { opening += 1; continue }
            var marker = opening
            if [UInt16(45), 42, 43].contains(units[marker]) {
                marker += 1
            } else {
                while marker < end, marker - opening < 9, (48...57).contains(units[marker]) { marker += 1 }
                guard marker > opening, marker < end, units[marker] == 46 || units[marker] == 41 else { break }
                marker += 1
            }
            guard marker < end, units[marker] == 32 || units[marker] == 9 else { break }
            opening = marker
        }
        guard units[opening] == 91 else { return nil }
        func endsLine(_ cursor: Int) -> Bool {
            cursor >= end || units[cursor] == 10 || units[cursor] == 13
        }
        /// Spaces, and at most one line break with the next line's spaces.
        func whitespace(_ cursor: inout Int) {
            spaces(&cursor)
            guard cursor < end, units[cursor] == 10 || units[cursor] == 13 else { return }
            cursor += units[cursor] == 13 && cursor + 1 < end && units[cursor + 1] == 10 ? 2 : 1
            spaces(&cursor)
        }
        var closing = opening + 1
        while closing < end, units[closing] != 93, units[closing] != 91 {
            closing += units[closing] == 92 ? 2 : 1
        }
        guard closing + 1 < end, units[closing] == 93, units[closing + 1] == 58,
              isLabel(units[opening + 1..<closing]) else { return nil }
        var cursor = closing + 2
        whitespace(&cursor)
        guard !endsLine(cursor) else { return nil }
        let destinationStart: Int
        let destinationEnd: Int
        if units[cursor] == 60 {
            cursor += 1
            destinationStart = cursor
            while !endsLine(cursor), units[cursor] != 62, units[cursor] != 60 {
                cursor += units[cursor] == 92 && !endsLine(cursor + 1) ? 2 : 1
            }
            guard cursor < end, units[cursor] == 62 else { return nil }
            destinationEnd = cursor
            cursor += 1
        } else {
            destinationStart = cursor
            var parentheses = 0
            while cursor < end, units[cursor] > 32, units[cursor] != 127 {
                // A backslash escapes punctuation only, never a space.
                if units[cursor] == 92, cursor + 1 < end, isASCIIPunctuation(units[cursor + 1]) {
                    cursor += 2; continue
                }
                if units[cursor] == 40 { parentheses += 1 }
                if units[cursor] == 41 { if parentheses == 0 { break }; parentheses -= 1 }
                cursor += 1
            }
            cursor = min(cursor, end)
            guard cursor > destinationStart, parentheses == 0 else { return nil }
            destinationEnd = cursor
        }
        var upper = cursor
        var rest = cursor
        spaces(&rest)
        // Without a title, the destination must end its line.
        let endsWithDestination = endsLine(rest)
        var title = cursor
        whitespace(&title)
        if title > cursor, title < end, [UInt16(34), 39, 40].contains(units[title]) {
            let quote = units[title] == 40 ? UInt16(41) : units[title]
            title += 1
            while title < end, units[title] != quote {
                if quote == 41, units[title] == 40 { title = end; break }
                title += units[title] == 92 ? 2 : 1
            }
            if title < end {
                title += 1
                var after = title
                spaces(&after)
                if endsLine(after) { upper = title }
            }
        }
        guard upper > cursor || endsWithDestination else { return nil }
        let destination = NSRange(location: destinationStart, length: destinationEnd - destinationStart)
        return .init(range: NSRange(location: opening, length: upper - opening),
                     destinationRange: destination, destination: source.substring(with: destination),
                     label: source.substring(with: NSRange(location: opening + 1, length: closing - opening - 1)),
                     kind: .markdown, isEmbed: false, form: .definition)
    }

    /// A CommonMark `<scheme:...>` or `<name@example.com>` autolink, or a
    /// GitHub-style plain `http://`, `https://`, or `www.` address.
    private static func autolink(at start: Int, in source: NSString, units: [UInt16],
                                 available: (Int) -> Bool) -> NotebookLinkOccurrence? {
        func occurrence(_ range: NSRange, _ destination: NSRange) -> NotebookLinkOccurrence {
            .init(range: range, destinationRange: destination,
                  destination: source.substring(with: destination),
                  label: nil, kind: .url, isEmbed: false)
        }
        if units[start] == 60 {
            var end = start + 1
            while available(end), units[end] > 32, units[end] != 60, units[end] != 62 { end += 1 }
            guard available(end), units[end] == 62, end > start + 1 else { return nil }
            let destination = NSRange(location: start + 1, length: end - start - 1)
            let content = source.substring(with: destination)
            let isURI = content.range(of: #"^[A-Za-z][A-Za-z0-9+.-]{1,31}:"#,
                                      options: .regularExpression) != nil
            let isEmail = content.range(
                of: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+$"#,
                options: .regularExpression) != nil
            guard isURI || isEmail else { return nil }
            return occurrence(NSRange(location: start, length: end + 1 - start), destination)
        }
        guard [UInt16(104), 72, 119, 87].contains(units[start]) else { return nil }
        // Like GitHub, a plain address starts a word or follows `*`, `_`, `~`, or `(`.
        if start > 0 {
            let previous = units[start - 1]
            guard [UInt16(32), 9, 10, 13, 42, 95, 126, 40].contains(previous) else { return nil }
        }
        func hasPrefix(_ prefix: [UInt16]) -> Bool {
            guard start + prefix.count <= units.count else { return false }
            // ASCII letters compare without case; other characters must match.
            return prefix.indices.allSatisfy { offset in
                let unit = units[start + offset]
                return unit == prefix[offset]
                    || (65...90).contains(unit) && unit + 32 == prefix[offset]
            }
        }
        guard let prefix = autolinkPrefixes.first(where: hasPrefix) else { return nil }
        // A link right after the address, as in `(https://a.b)[[Note]]`, stays a link.
        var end = start
        while available(end), units[end] > 32, units[end] != 60, units[end] != 91 { end += 1 }
        // Trailing punctuation belongs to the sentence, and so does a closing
        // parenthesis without a matching opening one inside the address.
        var opening = 0, closing = 0
        for unit in units[start..<end] where unit == 40 || unit == 41 {
            if unit == 40 { opening += 1 } else { closing += 1 }
        }
        while end > start {
            let last = units[end - 1]
            if [UInt16(63), 33, 46, 44, 58, 42, 95, 126, 39, 34].contains(last) { end -= 1; continue }
            if last == 41, opening < closing {
                end -= 1
                closing -= 1
                continue
            }
            break
        }
        guard end > start + prefix.count else { return nil }
        let range = NSRange(location: start, length: end - start)
        return occurrence(range, range)
    }

    private static let autolinkPrefixes = ["https://", "http://", "www."].map { Array($0.utf16) }

    /// The address a `url` link opens; `www.` and email addresses get a scheme.
    public static func url(of occurrence: NotebookLinkOccurrence) -> URL? {
        let destination = occurrence.destination
        if destination.lowercased().hasPrefix("www.") { return URL(string: "https://" + destination) }
        if !destination.contains(":"), destination.contains("@") {
            // A `#` or `?` is part of the address, not a fragment or query.
            var components = URLComponents()
            components.scheme = "mailto"
            components.path = destination
            return components.url
        }
        return URL(string: destination)
    }

    /// Split on a literal fragment separator; escaped hashes belong to paths.
    public static func literalDestinationParts(_ destination: String) -> (path: String, fragment: String?) {
        var escaped = false
        for index in destination.indices {
            let character = destination[index]
            if character == "#" && !escaped {
                return (String(destination[..<index]), String(destination[destination.index(after: index)...]))
            }
            if character == "\\" { escaped.toggle() } else { escaped = false }
        }
        return (destination, nil)
    }

    /// Locate an existing heading or block without changing the source text.
    public static func targetRange(for fragment: String, in text: String) -> NSRange? {
        let entries = headingEntries(in: text)
        func exactHeading(_ title: String) -> NSRange? {
            entries.first {
                plainHeading($0.title).compare(title,
                    options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }?.range
        }
        // Resolver fragments are already decoded. Prefer their literal title
        // before decoding direct encoded-fragment callers a second time.
        if !fragment.hasPrefix("^"), let range = exactHeading(fragment) { return range }
        let fragment = fragment.removingPercentEncoding ?? fragment
        let wanted = fragment.hasPrefix("#") ? String(fragment.dropFirst()) : fragment
        let source = text as NSString
        let blocked = excludedUnits(text)
        var lines: [(String, NSRange)] = []
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: .byLines) { line, range, _, _ in
            lines.append((line ?? "", range))
        }
        if wanted.hasPrefix("^") {
            let marker = wanted
            return lines.first { line, range in
                guard range.location < blocked.count, !blocked[range.location] else { return false }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed == marker || trimmed.hasSuffix(" " + marker)
            }?.1
        }
        // A literal hash can belong to a heading title. Only interpret it as
        // a hierarchy separator when no complete title matches.
        if let range = exactHeading(wanted) { return range }
        let parts = wanted.split(separator: "#").map(String.init)
        var hierarchy: [(level: Int, title: String)] = []
        for entry in entries {
            let title = entry.title
            let level = entry.level
            let range = entry.range
            hierarchy.removeAll { $0.level >= level }
            hierarchy.append((level, title))
            if parts.count == 1, headingMatches(title, parts[0]) { return range }
            if parts.count <= hierarchy.count {
                let suffix = hierarchy.suffix(parts.count)
                if zip(suffix, parts).allSatisfy({ headingMatches($0.0.title, $0.1) }) { return range }
            }
        }
        return nil
    }

    /// Heading completion uses the same exclusions and hierarchy as navigation.
    /// Include short titles and nested paths so duplicate headings can be chosen.
    public static func headings(in text: String) -> [String] {
        var hierarchy: [(level: Int, title: String)] = []
        var result: [String] = []
        for entry in headingEntries(in: text) {
            let title = plainHeading(entry.title)
            guard !title.isEmpty else { continue }
            hierarchy.removeAll { $0.level >= entry.level }
            hierarchy.append((entry.level, title))
            if !result.contains(title) { result.append(title) }
            let path = hierarchy.map(\.title).joined(separator: "#")
            if hierarchy.count > 1, !result.contains(path) { result.append(path) }
        }
        return result
    }

    /// Read simple Obsidian aliases from YAML frontmatter. This intentionally
    /// supports string block lists, single-line flow lists, and string scalars;
    /// YAML anchors, tags, multiline scalars, and nested properties are ignored.
    public static func aliases(in text: String) -> [String] {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: {
                  let line = $0.trimmingCharacters(in: .whitespaces)
                  return line == "---" || line == "..."
              }) else { return [] }
        var result: [String] = []
        var collecting = false
        for line in lines[1..<end] {
            if line.hasPrefix("aliases:") {
                let value = stripYAMLComment(String(line.dropFirst(8))).trimmingCharacters(in: .whitespaces)
                collecting = value.isEmpty
                if value.hasPrefix("["), value.hasSuffix("]") {
                    let content = String(value.dropFirst().dropLast())
                    result.append(contentsOf: splitYAMLFlow(content).compactMap(aliasScalar))
                } else if !value.isEmpty, let alias = aliasScalar(value) { result.append(alias) }
            } else if collecting {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if trimmed.hasPrefix("- "), let alias = aliasScalar(String(trimmed.dropFirst(2))) {
                    result.append(alias)
                } else { collecting = false }
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    private static func splitYAMLFlow(_ text: String) -> [String] {
        var quote: Character?
        var escaped = false
        var current = ""
        var result: [String] = []
        for character in text {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\", quote == "\"" { current.append(character); escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" { quote = character }
            else if character == "," { result.append(current); current = ""; continue }
            current.append(character)
        }
        guard quote == nil else { return [] }
        result.append(current)
        return result
    }

    private static func stripYAMLComment(_ text: String) -> String {
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\", quote == "\"" { escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" { quote = character }
            else if character == "#", index == text.startIndex || text[text.index(before: index)].isWhitespace {
                return String(text[..<index])
            }
        }
        return text
    }

    private static func aliasScalar(_ value: String) -> String? {
        let value = stripYAMLComment(value).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
            let decoded = value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
            return decoded.isEmpty ? nil : decoded
        }
        if value.hasPrefix("\""), value.hasSuffix("\""),
           let data = value.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String {
            return decoded.isEmpty ? nil : decoded
        }
        guard !["null", "~", "true", "false"].contains(value.lowercased()),
              !"&*!|>{[\"'".contains(value.first!), !value.contains(": ") else { return nil }
        return value
    }

    private static func headingEntries(in text: String) -> [(title: String, level: Int, range: NSRange)] {
        let source = text as NSString
        let context = incrementalContext(in: text)
        let blocked = context.blocked
        /// A title reads its references with the note's definitions.
        func referencesAsText(_ title: String) -> String {
            context.definitions.isEmpty ? title : plainLinks(title, definitions: context.definitions)
        }
        var lines: [(String, NSRange)] = []
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: .byLines) { line, range, _, _ in
            lines.append((line ?? "", range))
        }
        // A definition leaves no paragraph text for an underline, as in
        // the editor.
        let definitionLines = lineStarts(of: context.definitions, in: source)
        func isExcluded(_ index: Int) -> Bool {
            let location = lines[index].1.location
            return location < blocked.count && blocked[location]
        }
        func endsParagraph(_ index: Int) -> Bool {
            isExcluded(index) || definitionLines.contains(lines[index].1.location)
        }
        let setext = Dictionary(
            MarkdownSetextHeadings.find(in: source, lines: lines.map(\.1),
                                        isExcluded: endsParagraph)
                .map { ($0.paragraph.lowerBound, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var result: [(title: String, level: Int, range: NSRange)] = []
        for (index, entry) in lines.enumerated() {
            let (line, range) = entry
            guard !isExcluded(index) else { continue }
            if let heading = setext[index] {
                let paragraph = lines[heading.paragraph]
                let title = paragraph.map { $0.0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " ")
                let end = NSMaxRange(paragraph.last!.1)
                result.append((referencesAsText(title), heading.level,
                               NSRange(location: range.location, length: end - range.location)))
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#"), indentation(of: line) <= 3 else { continue }
            let prefix = trimmed.prefix(while: { $0 == "#" })
            guard prefix.count <= 6,
                  trimmed.dropFirst(prefix.count).first?.isWhitespace == true else { continue }
            let title = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression)
            result.append((referencesAsText(title), prefix.count, range))
        }
        return result
    }

    private static func plainHeading(_ title: String) -> String {
        var plain = plainLinks(title)
        for pattern in [#"\*\*(.+?)\*\*"#, #"__(.+?)__"#, #"\*(.+?)\*"#, #"(?<!\w)_(.+?)_(?!\w)"#, #"`+(.+?)`+"#] {
            plain = plain.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression)
        }
        return plain.trimmingCharacters(in: .whitespaces)
    }

    /// Links as their labels. An image in a link's label sits inside the
    /// link, so only the outer link is replaced, by its own plain label.
    private static func plainLinks(_ text: String,
                                   definitions: [NotebookLinkOccurrence] = []) -> String {
        let source = NSMutableString(string: text)
        var outer: [NotebookLinkOccurrence] = []
        // Its text is inline content: `[API]: Overview` is not a definition.
        for link in parse(text, allowFrontmatter: false, readsBlocks: false,
                          definitions: definitions) where outer.last.map({ NSMaxRange(link.range) > NSMaxRange($0.range) }) ?? true {
            outer.append(link)
        }
        for link in outer.reversed() {
            let label = link.label.map {
                link.kind == .markdown ? plainLinks($0, definitions: definitions) : $0
            }
            source.replaceCharacters(in: link.range, with: label ?? link.destination)
        }
        return source as String
    }

    private static func headingMatches(_ title: String, _ destination: String) -> Bool {
        let plain = plainHeading(title)
        if plain.compare(destination, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame { return true }
        let slug = plain.lowercased().replacingOccurrences(of: #"[^\p{L}\p{N}\s_-]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
        return slug == destination.lowercased()
    }

    /// Neutral boundaries for incremental editor parsing. A substring must
    /// never restart inside frontmatter or a multiline HTML comment. A
    /// substring that starts at a line resumes from that line's context.
    public static func incrementalContext(
        in text: String, allowFrontmatter: Bool = true, context: BlockContext = BlockContext(),
        readsBlocks: Bool = true
    ) -> IncrementalContext {
        var result = IncrementalContext()
        result.blocked = excludedUnits(
            text, allowFrontmatter: allowFrontmatter, context: context, readsBlocks: readsBlocks,
            contextRanges: &result.ranges, hasOpenComment: &result.hasOpenComment,
            lineContexts: &result.lineContexts, lineRoles: &result.lineRoles,
            definitions: &result.definitions, codeSpans: &result.codeSpans,
            definitionBlocks: &result.definitionBlocks
        )
        return result
    }

    public struct IncrementalContext {
        public internal(set) var ranges: [NSRange] = []
        public internal(set) var hasOpenComment = false
        public internal(set) var lineContexts: [(offset: Int, context: BlockContext)] = []
        public internal(set) var lineRoles: [(offset: Int, role: BlockLineRole)] = []
        /// The link reference definitions, in order.
        public internal(set) var definitions: [NotebookLinkOccurrence] = []
        /// Code spans over more than one line, and how far a backtick run
        /// that nothing closes yet could reach. An edit can't restart in
        /// either: a backtick typed below may close or open them.
        public internal(set) var codeSpans: [NSRange] = []
        /// Paragraphs outside lists and quotes that start with `[`: a
        /// definition in one may go on over its lines, so an edit in it
        /// or on the line after it can't restart there. In order and
        /// apart from each other.
        public internal(set) var definitionBlocks: [NSRange] = []
        /// UTF-16 units that hold no links: code, comments, frontmatter.
        var blocked: [Bool] = []
    }

    /// The open blocks at a line start that decide whether an indented
    /// line is code: block quotes, list items, a paragraph, or a fence.
    public struct BlockContext: Equatable, Sendable {
        struct Fence: Equatable, Sendable {
            let marker: Character
            let run: Int
            /// The containers that hold the fence; it ends with any of them.
            let depth: Int
        }

        enum Container: Equatable, Sendable {
            case quote
            /// A list item and how far its content starts past the
            /// enclosing container's content.
            case item(Int)
        }

        var fence: Fence?
        var paragraph = false
        /// The open block quotes and list items, outermost first.
        private(set) var containers: [Container] = []
        /// The quotes in `containers`, kept so deep nesting stays linear.
        private(set) var quoteDepth = 0
        /// The innermost item has no content yet, so a blank line ends it.
        var emptyItem = false
        /// The containers that hold an open HTML comment; it ends with any
        /// of them.
        var comment: Int?

        public init() {}

        public var isInFence: Bool { fence != nil }
        /// The next line can continue a quoted paragraph, lazily or not.
        public var isInQuoteParagraph: Bool { paragraph && quoteDepth > 0 }

        private mutating func push(_ container: Container) {
            containers.append(container)
            if container == .quote { quoteDepth += 1 }
        }

        private mutating func close(from index: Int) {
            for container in containers[index...] where container == .quote { quoteDepth -= 1 }
            containers.removeSubrange(index...)
        }

        /// Whether `line`, without its line break, and the text after it
        /// read the same after this context as after `other`. A blank line
        /// ends any paragraph, so then only the open blocks matter.
        public func resumes(like other: BlockContext, before line: String) -> Bool {
            self == other || paragraph != other.paragraph && emptyItem == other.emptyItem
                && fence == other.fence && comment == other.comment
                && containers == other.containers
                && line.trimmingCharacters(in: .whitespaces).isEmpty
        }

        /// Moves past `value`, one line without its line break, and returns
        /// how it reads. Containers match in order, as in CommonMark: a quote
        /// needs its `>`, a list item enough indentation. A line that only
        /// continues an open paragraph keeps the containers it misses.
        /// `trimmed` is `value` without surrounding whitespace.
        mutating func read(_ value: String, trimmed: String) -> BlockLineRole {
            var role = BlockLineRole()
            var prefix = Prefix(value, trimmed: trimmed)
            var matched = 0
            var base = 0
            matching: for container in containers {
                switch container {
                case .quote:
                    guard prefix.consumeQuoteMarker(base: base) else { break matching }
                    base = prefix.column
                    role.quotes += 1
                case .item(let width):
                    guard prefix.isBlank || prefix.indentation - base >= width else { break matching }
                    base += width
                    role.items += 1
                }
                matched += 1
            }
            role.contentOffset = prefix.offset

            if let open = fence {
                if matched >= open.depth {
                    let line = prefix.line
                    if line.indentation - base <= 3, line.marker == open.marker,
                       line.run >= open.run, line.isBareRun {
                        fence = nil
                        role.kind = .closingFence
                    } else {
                        role.kind = .fencedCode
                    }
                    return role
                }
                fence = nil
            }
            if let depth = comment {
                if matched >= depth {
                    if prefix.rest.contains("-->") { comment = nil }
                    return role
                }
                comment = nil
            }
            let all = containers.count
            var line = prefix.line
            guard line.marker != nil else {
                role.isBlank = true
                close(from: matched)
                paragraph = false
                // The empty item may already be gone with its containers.
                if emptyItem, matched == all, case .item = containers.last {
                    close(from: containers.count - 1)
                }
                emptyItem = false
                return role
            }
            emptyItem = false
            var block = line.block
            var startsQuote = prefix.startsQuote(base: base)
            // A marker too indented to start a block continues the paragraph.
            if paragraph, block != nil || startsQuote, line.indentation - base > 3 {
                block = nil
                startsQuote = false
            }
            if paragraph, matched == all {
                if case .listItem(_, false, _) = block { block = nil }
                // An underline ends the paragraph as a heading.
                if (line.marker == "=" || line.marker == "-"), line.isBareRun,
                   (0...3).contains(line.indentation - base) {
                    paragraph = false
                    // A single `-` reads as a list item while typing.
                    if line.marker == "=" || line.run > 1 {
                        role.underline = line.marker == "=" ? 1 : 2
                    }
                    return role
                }
            }
            // A plain line right after paragraph text continues it, even
            // without the markers or indentation of its containers.
            if paragraph, matched < all, block == nil, !startsQuote {
                role.isLazy = true
                role.continuesParagraph = true
                role.quotes = quoteDepth
                role.items = containers.count - quoteDepth
                return role
            }
            if paragraph, matched == all, block == nil, !startsQuote {
                role.continuesParagraph = true
            }
            if matched < all {
                close(from: matched)
                paragraph = false
            }
            if startsQuote {
                paragraph = false
                while prefix.consumeQuoteMarker(base: base) {
                    push(.quote)
                    role.opensQuote = true
                    role.quotes += 1
                    base = prefix.column
                }
                role.contentOffset = prefix.offset
                line = prefix.line
                guard line.marker != nil else { return role }
                block = line.block
            }
            // Indented code needs four columns past the enclosing container's
            // content and cannot interrupt a paragraph.
            if !paragraph, line.indentation - base >= 4 {
                role.kind = .indentedCode
                return role
            }
            guard line.indentation - base <= 3 else { paragraph = true; return role }
            let depth = quoteDepth
            var innermost = block
            while true {
                if case .listItem(_, _, let content) = innermost { innermost = content; continue }
                if case .quote(_, let content) = innermost { innermost = content; continue }
                break
            }
            if case .rule = innermost { role.isRule = true }
            role.kind = enter(block, at: line.indentation, base: base)
            // A list item can open a quote, as in `- > text`.
            if quoteDepth > depth { role.opensQuote = true }
            role.quotes = quoteDepth
            return role
        }

        private mutating func enter(
            _ block: BlockStart?, at column: Int, base: Int
        ) -> BlockLineRole.Kind {
            switch block {
            case nil:
                paragraph = true
            case .blank:
                paragraph = false
                emptyItem = true
            case .headingOrRule, .rule:
                paragraph = false
            case .htmlComment(let isClosed):
                paragraph = false
                comment = isClosed ? nil : containers.count
            case .indentedCode:
                paragraph = false
                return .indentedCode
            case .fence(let marker, let run):
                fence = Fence(marker: marker, run: run, depth: containers.count)
                paragraph = false
                return .openingFence
            case .listItem(let width, _, let content):
                push(.item(column + width - base))
                return enter(content, at: column + width, base: column + width)
            case .quote(let width, let content):
                push(.quote)
                paragraph = false
                if case .blank = content { return .text }
                // As when matching, the quote's content counts from one
                // column past `>`, not from where its first block starts.
                return enter(content, at: column + width, base: column + min(width, 2))
            }
            return .text
        }
    }

    /// How one line reads in its block context.
    public struct BlockLineRole: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case text
            case openingFence
            case fencedCode
            case closingFence
            case indentedCode
        }

        public internal(set) var kind = Kind.text
        /// The block quotes that hold the line. A lazy line keeps the
        /// quotes of the paragraph it continues.
        public internal(set) var quotes = 0
        /// The UTF-16 offset in the line after its quote markers.
        public internal(set) var contentOffset = 0
        /// The line continues a paragraph without its containers' markers.
        public internal(set) var isLazy = false
        /// The line starts a quote, which ends any paragraph before it.
        public internal(set) var opensQuote = false
        /// Nothing follows the line's container markers.
        public internal(set) var isBlank = false
        /// The line continues the paragraph above it, so a list marker on it
        /// is text, as in `foo` then `14. bar`.
        public internal(set) var continuesParagraph = false
        /// The heading level when the line underlines the paragraph above
        /// it with `=` (1) or `--` (2), in any container.
        public internal(set) var underline: Int?
        /// The line's innermost block is a thematic break, as in `- * * *`.
        public internal(set) var isRule = false
        /// The list items that hold the line, not counting any it opens.
        /// A lazy line keeps the items of the paragraph it continues.
        public internal(set) var items = 0

        public init() {}

        public var isCode: Bool { kind != .text }
        public var isFenced: Bool {
            kind == .openingFence || kind == .fencedCode || kind == .closingFence
        }
    }

    /// The part of a line before its content, read one container at a time.
    struct Prefix {
        let value: String
        /// `value` trimmed, while nothing is consumed yet.
        private let trimmed: String
        private(set) var index: String.Index
        /// Visual column of `index`, with tabs to multiples of four.
        private(set) var column = 0
        private(set) var offset = 0

        init(_ value: String, trimmed: String) {
            self.value = value
            self.trimmed = trimmed
            index = value.startIndex
        }

        var rest: Substring { value[index...] }
        var isBlank: Bool {
            index == value.startIndex ? trimmed.isEmpty
                : rest.allSatisfy { $0 == " " || $0 == "\t" }
        }

        var indentation: Int {
            var column = self.column
            for character in rest {
                if character == " " { column += 1 }
                else if character == "\t" { column += 4 - column % 4 }
                else { break }
            }
            return column
        }

        var line: BlockLine {
            index == value.startIndex
                ? BlockLine(value[...], column: 0, trimmed: trimmed)
                : BlockLine(rest, column: column, trimmed: rest.trimmingCharacters(in: .whitespaces))
        }

        /// A `>` at most three columns past `base`.
        func startsQuote(base: Int) -> Bool {
            if index == value.startIndex, trimmed.first != ">" { return false }
            var copy = self
            return copy.consumeQuoteMarker(base: base)
        }

        /// Consumes a `>` at most three columns past `base` and one space
        /// after it.
        mutating func consumeQuoteMarker(base: Int) -> Bool {
            var cursor = index
            var column = self.column
            var offset = self.offset
            while cursor < value.endIndex, value[cursor] == " " || value[cursor] == "\t" {
                column += value[cursor] == "\t" ? 4 - column % 4 : 1
                offset += 1
                cursor = value.index(after: cursor)
            }
            guard column - base <= 3, cursor < value.endIndex, value[cursor] == ">" else {
                return false
            }
            cursor = value.index(after: cursor)
            column += 1
            offset += 1
            // One column after `>` belongs to it. A wider tab keeps its other
            // columns as indentation, so the tab stays unconsumed.
            if cursor < value.endIndex, value[cursor] == " " || value[cursor] == "\t" {
                if value[cursor] == "\t", 4 - column % 4 > 1 {
                    column += 1
                } else {
                    column += 1
                    offset += 1
                    cursor = value.index(after: cursor)
                }
            }
            index = cursor
            self.column = column
            self.offset = offset
            return true
        }
    }

    struct BlockLine {
        let indentation: Int
        let marker: Character?
        let run: Int
        let isBareRun: Bool
        let block: BlockStart?

        /// `value` starts at visual column `column` of its line.
        init(_ value: Substring, column: Int, trimmed: String) {
            var indentation = column
            for character in value {
                if character == " " { indentation += 1 }
                else if character == "\t" { indentation += 4 - indentation % 4 }
                else { break }
            }
            let marker = trimmed.first
            self.indentation = indentation
            self.marker = marker
            switch marker {
            case "`", "~", "=", "-":
                run = trimmed.prefix(while: { $0 == marker }).count
                // Only spaces and tabs may follow the run.
                let afterIndentation = value.drop(while: { $0 == " " || $0 == "\t" })
                isBareRun = (run >= 3 || marker == "=" || marker == "-")
                    && afterIndentation.first == marker
                    && afterIndentation.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
            default:
                run = 0
                isBareRun = false
            }
            block = NotebookLinkParser.blockStart(trimmed, at: indentation)
        }
    }

    static func indentation(of line: String) -> Int {
        var column = 0
        for character in line {
            if character == " " { column += 1 }
            else if character == "\t" { column += 4 - column % 4 }
            else { break }
        }
        return column
    }

    indirect enum BlockStart {
        case blank
        case fence(Character, Int)
        case headingOrRule
        case rule
        case htmlComment(isClosed: Bool)
        case indentedCode
        /// `width` reaches the item's content. Only a nonempty bullet or
        /// a list starting at 1 can interrupt a paragraph.
        case listItem(width: Int, canInterrupt: Bool, content: BlockStart?)
        /// `width` reaches the quote's content.
        case quote(width: Int, content: BlockStart?)
    }

    /// Lines that end a paragraph. `trimmed` has no surrounding whitespace
    /// and starts at `column`.
    private static func blockStart<S: StringProtocol>(
        _ trimmed: S, at column: Int, depth: Int = 0
    ) -> BlockStart? {
        guard let marker = trimmed.first,
              "`~#-*_+<>".contains(marker) || marker.isASCII && marker.isNumber else { return nil }
        if marker == ">" {
            let rest = trimmed.dropFirst()
            var contentColumn = column + 1
            var index = rest.startIndex
            while index < rest.endIndex, rest[index] == " " || rest[index] == "\t" {
                contentColumn += rest[index] == "\t" ? 4 - contentColumn % 4 : 1
                index = rest.index(after: index)
            }
            if index == rest.endIndex { return .quote(width: 2, content: .blank) }
            // One space belongs to the marker; four more start indented code.
            if contentColumn - column - 2 >= 4 { return .quote(width: 2, content: .indentedCode) }
            let content = depth < 8
                ? blockStart(rest[index...], at: contentColumn, depth: depth + 1) : nil
            return .quote(width: contentColumn - column, content: content)
        }
        // HTML blocks are not parsed here, but they also end a paragraph.
        // Autolinks such as <https://example.com> are inline text.
        if marker == "<" {
            let rest = trimmed.dropFirst()
            if rest.hasPrefix("!--") { return .htmlComment(isClosed: rest.dropFirst(3).contains("-->")) }
            if rest.first == "!" || rest.first == "?" { return .headingOrRule }
            let name = rest.first == "/" ? rest.dropFirst() : rest
            guard let first = name.first, first.isASCII, first.isLetter else { return nil }
            let after = name.drop(while: { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            guard after.first.map({ " \t>/".contains($0) }) ?? true else { return nil }
            return .headingOrRule
        }
        let run = trimmed.prefix(while: { $0 == marker }).count
        if (marker == "`" || marker == "~"), run >= 3 {
            // A backtick fence's info string cannot contain backticks.
            if marker == "`", trimmed.dropFirst(run).contains("`") { return nil }
            return .fence(marker, run)
        }
        if marker == "#", run <= 6, trimmed.dropFirst(run).first?.isWhitespace ?? true { return .headingOrRule }
        if "-*_".contains(marker), trimmed.allSatisfy({ $0 == marker || $0 == " " || $0 == "\t" }),
           trimmed.filter({ $0 == marker }).count >= 3 { return .rule }
        let width: Int
        let startsAtOne: Bool
        if "-*+".contains(marker) {
            width = 1
            startsAtOne = true
        } else {
            let digits = trimmed.prefix(while: { $0.isASCII && $0.isNumber })
            guard (1...9).contains(digits.count), let delimiter = trimmed.dropFirst(digits.count).first,
                  delimiter == "." || delimiter == ")" else { return nil }
            width = digits.count + 1
            startsAtOne = Int(digits) == 1
        }
        let rest = trimmed.dropFirst(width)
        var index = rest.startIndex
        var contentColumn = column + width
        while index < rest.endIndex, rest[index] == " " || rest[index] == "\t" {
            contentColumn += rest[index] == "\t" ? 4 - contentColumn % 4 : 1
            index = rest.index(after: index)
        }
        let spaces = contentColumn - column - width
        if index == rest.endIndex { return .listItem(width: width + 1, canInterrupt: false, content: .blank) }
        guard spaces > 0 else { return nil }
        // Five or more spaces start indented code inside the item.
        if spaces >= 5 { return .listItem(width: width + 1, canInterrupt: startsAtOne, content: .indentedCode) }
        // Bound the nesting on one line so long marker runs stay linear.
        let content = depth < 8 ? blockStart(rest[index...], at: contentColumn, depth: depth + 1) : nil
        return .listItem(width: width + spaces, canInterrupt: startsAtOne, content: content)
    }

    private static func excludedUnits(
        _ text: String, allowFrontmatter: Bool = true, context: BlockContext = BlockContext(),
        readsBlocks: Bool = true
    ) -> [Bool] {
        var ranges: [NSRange] = []
        var open = false
        var lines: [(offset: Int, context: BlockContext)] = []
        var roles: [(offset: Int, role: BlockLineRole)] = []
        var definitions: [NotebookLinkOccurrence] = []
        var codeSpans: [NSRange] = []
        var blocks: [NSRange] = []
        return excludedUnits(text, allowFrontmatter: allowFrontmatter, context: context,
                             readsBlocks: readsBlocks, contextRanges: &ranges,
                             hasOpenComment: &open, lineContexts: &lines, lineRoles: &roles,
                             definitions: &definitions, codeSpans: &codeSpans,
                             definitionBlocks: &blocks)
    }

    /// Calls `body` with each line and its range including the line break.
    /// Lines end only at LF, CRLF or CR, as in CommonMark, so U+2028 stays
    /// inside a line just as in the editor.
    private static func forEachLine(
        in source: NSString, units: [UInt16], _ body: (String, NSRange) -> Void
    ) {
        var start = 0
        var end = 0
        while start < units.count {
            while end < units.count, units[end] != 10, units[end] != 13 { end += 1 }
            var next = min(end + 1, units.count)
            if end < units.count, units[end] == 13, next < units.count, units[next] == 10 { next += 1 }
            body(source.substring(with: NSRange(location: start, length: end - start)),
                 NSRange(location: start, length: next - start))
            start = next
            end = next
        }
    }

    private static func excludedUnits(
        _ text: String, allowFrontmatter: Bool, context: BlockContext, readsBlocks: Bool = true,
        contextRanges: inout [NSRange], hasOpenComment: inout Bool,
        lineContexts: inout [(offset: Int, context: BlockContext)],
        lineRoles: inout [(offset: Int, role: BlockLineRole)],
        definitions: inout [NotebookLinkOccurrence],
        codeSpans: inout [NSRange],
        definitionBlocks: inout [NSRange]
    ) -> [Bool] {
        var roles: [(offset: Int, role: BlockLineRole)] = []
        defer { lineRoles = roles }
        let source = text as NSString
        let units = Array(text.utf16)
        var blocked = Array(repeating: false, count: units.count)
        func mark(_ range: NSRange) {
            for offset in range.location..<min(NSMaxRange(range), blocked.count) { blocked[offset] = true }
        }
        var state = context
        var frontmatter = false
        var firstLine = true
        var frontmatterEnd = 0
        let firstLineEnd = source.lineRange(for: NSRange(location: 0, length: 0)).length
        let startsFrontmatter = allowFrontmatter && source.substring(to: firstLineEnd)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "---"
        let remainder = startsFrontmatter && source.length > firstLineEnd
            ? source.substring(from: firstLineEnd) : ""
        let hasFrontmatterEnd = remainder.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line == "---" || line == "..."
        }
        var lines: [(offset: Int, context: BlockContext)] = []
        /// Whether the line from `start` ends the paragraph above it, as a
        /// fence, heading, divider, underline, quote or list item does.
        func interrupts(at start: Int) -> Bool {
            var cursor = start
            while cursor < units.count, cursor - start < 4, units[cursor] == 32 { cursor += 1 }
            guard cursor - start < 4, cursor < units.count else { return false }
            let marker = units[cursor]
            var end = cursor
            while end < units.count, units[end] != 10, units[end] != 13 { end += 1 }
            let line = units[cursor..<end]
            let run = line.prefix { $0 == marker }.count
            let rest = line.dropFirst(run)
            func isBlank<T: Collection>(_ part: T) -> Bool where T.Element == UInt16 {
                part.allSatisfy { $0 == 32 || $0 == 9 }
            }
            switch marker {
            case 60: return startsInterruptingHTML(line.dropFirst())
            case 62: return true
            case 35: return run <= 6 && (rest.isEmpty || rest.first == 32 || rest.first == 9)
            // A backtick fence's info string cannot hold a backtick.
            case 96: return run >= 3 && !rest.contains(96)
            case 126: return run >= 3
            case 61: return isBlank(rest)
            case 45, 42, 95:
                if marker != 95, run == 1, rest.first == 32 || rest.first == 9, !isBlank(rest) { return true }
                if marker == 45, isBlank(rest) { return true }
                return line.filter { $0 != 32 && $0 != 9 }.allSatisfy { $0 == marker }
                    && line.filter { $0 == marker }.count >= 3
            case 43: return run == 1 && (rest.first == 32 || rest.first == 9) && !isBlank(rest)
            case 49:
                guard let next = rest.first, next == 46 || next == 41, run == 1 else { return false }
                let content = rest.dropFirst()
                return (content.first == 32 || content.first == 9) && !isBlank(content)
            default: return false
            }
        }
        /// Where the paragraph that goes on at `start` ends: the start of
        /// the next blank line or of a line that interrupts it, or the end
        /// of the text.
        func paragraphEnd(after start: Int) -> Int {
            var cursor = start
            while cursor < units.count {
                var next = cursor
                while next < units.count, units[next] == 32 || units[next] == 9 { next += 1 }
                if next == units.count || units[next] == 10 || units[next] == 13 { return cursor }
                if interrupts(at: cursor) { return cursor }
                while next < units.count, units[next] != 10, units[next] != 13 { next += 1 }
                if next < units.count, units[next] == 13, next + 1 < units.count, units[next + 1] == 10 {
                    next += 1
                }
                cursor = next + 1
            }
            return units.count
        }
        var blockEnd = 0
        var definitionEnd = 0
        forEachLine(in: source, units: units) { value, enclosing in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            lines.append((enclosing.location, state))
            if allowFrontmatter && firstLine && trimmed == "---" && hasFrontmatterEnd { frontmatter = true; mark(enclosing); firstLine = false; return }
            firstLine = false
            if frontmatter {
                mark(enclosing)
                if trimmed == "---" || trimmed == "..." {
                    frontmatter = false
                    frontmatterEnd = NSMaxRange(enclosing)
                }
                return
            }
            // Table cells hold inline text only.
            guard readsBlocks else { return }
            // The rest of a definition that went on over lines.
            if enclosing.location < definitionEnd {
                var role = BlockLineRole()
                role.items = state.containers.count - state.quoteDepth
                roles.append((enclosing.location, role))
                return
            }
            let role = state.read(value, trimmed: trimmed)
            roles.append((enclosing.location, role))
            if role.isCode { mark(enclosing) }
            // A definition starts a paragraph and ends it: the next line
            // can be another definition but not an underline. Outside
            // lists and quotes it may go on until a blank line, so typing
            // must not restart in that paragraph.
            guard state.paragraph, !role.isCode, !role.continuesParagraph, !role.isLazy,
                  trimmed.hasPrefix("[") || role.quotes > 0 || !state.containers.isEmpty
            else { return }
            let lineEnd = enclosing.location + (value as NSString).length
            var end = lineEnd
            if role.quotes == 0, state.containers.isEmpty {
                if enclosing.location >= blockEnd {
                    blockEnd = paragraphEnd(after: NSMaxRange(enclosing))
                    definitionBlocks.append(NSRange(location: enclosing.location,
                                                    length: blockEnd - enclosing.location))
                }
                end = blockEnd
            }
            guard let definition = definition(
                in: source, units: units, from: enclosing.location + role.contentOffset, to: end)
            else { return }
            definitions.append(definition)
            state.paragraph = false
            var last = NSMaxRange(definition.range)
            while last < units.count, units[last] != 10, units[last] != 13 { last += 1 }
            if last > lineEnd { definitionEnd = last }
        }
        lines.append((source.length, state))
        lineContexts = lines
        if frontmatterEnd > 0 {
            contextRanges.append(NSRange(location: 0, length: frontmatterEnd))
        }
        // Scan inline code and comments together: comment examples in code
        // cannot hide subsequent prose, and backticks in comments are literal.
        func escaped(_ offset: Int) -> Bool {
            var previous = offset - 1
            var count = 0
            while previous >= 0 && units[previous] == 92 { count += 1; previous -= 1 }
            return count % 2 == 1
        }
        let blockLevel = blocked
        let contextCount = contextRanges.count
        while true {
            blocked = blockLevel
            contextRanges.removeSubrange(contextCount...)
            codeSpans = []
            hasOpenComment = false
            // A definition's title is text: `<!--` or a backtick there starts nothing.
            for definition in definitions { mark(definition.range) }
            var cursor = 0
            var comments: [NSRange] = []
            while cursor < units.count {
                guard !blocked[cursor], !escaped(cursor) else { cursor += 1; continue }
                if cursor + 3 < units.count, units[cursor] == 60,
                   units[cursor + 1] == 33, units[cursor + 2] == 45, units[cursor + 3] == 45 {
                    let end = source.range(of: "-->", range: NSRange(location: cursor + 4, length: source.length - cursor - 4))
                    let upper = end.location == NSNotFound ? source.length : NSMaxRange(end)
                    let range = NSRange(location: cursor, length: upper - cursor)
                    contextRanges.append(range)
                    comments.append(range)
                    hasOpenComment = end.location == NSNotFound
                    mark(range); cursor = upper
                    continue
                }
                guard units[cursor] == 96 else { cursor += 1; continue }
                var run = 1
                while cursor + run < units.count && units[cursor + run] == 96 { run += 1 }
                var end = cursor + run
                var found: Int?
                var breaksLine = false
                while end < units.count && !blocked[end] {
                    if units[end] == 10 || units[end] == 13 { breaksLine = true }
                    // A code span cannot bridge separate paragraphs.
                    if units[end] == 10 {
                        var next = end + 1
                        while next < units.count && [UInt16(32), 9, 13].contains(units[next]) { next += 1 }
                        if next < units.count && units[next] == 10 { break }
                    }
                    if units[end] == 96 {
                        var closingRun = 1
                        while end + closingRun < units.count && units[end + closingRun] == 96 { closingRun += 1 }
                        if closingRun == run { found = end + run; break }
                        end += closingRun
                    } else { end += 1 }
                }
                // An open run reaches the line that ends it too: text typed
                // on that blank line may close it.
                let reach = found ?? min(end + 1, units.count)
                if found == nil, end < units.count, units[end] == 10 || units[end] == 13 { breaksLine = true }
                if breaksLine || reach == units.count {
                    codeSpans.append(NSRange(location: cursor, length: reach - cursor))
                }
                if let found { mark(NSRange(location: cursor, length: found - cursor)); cursor = found }
                else { cursor += run }
            }
            // A comment that runs across lines hides the definitions in it.
            // Their titles are then no longer text, so scan again without them.
            let count = definitions.count
            definitions.removeAll { definition in
                comments.contains { $0.location < definition.range.location
                    && definition.range.location < NSMaxRange($0) }
            }
            if definitions.count == count { break }
        }
        return blocked
    }
}

/// An observed earlier location of the same stable note identity. These
/// metadata aliases do not change Markdown or take priority over current paths.
public struct NotebookLinkLocation: Sendable, Equatable, Codable {
    public let name: String
    public let path: String
    public let rootID: UUID?
    public let rootPath: String?

    public init(name: String, path: String, rootID: UUID? = nil,
                rootPath: String? = nil) {
        self.name = name; self.path = path
        self.rootID = rootID; self.rootPath = rootPath
    }
}

/// A note or file that links can reach.
public struct NotebookLinkNote: Sendable, Equatable {
    public let id: UUID
    public let name: String
    /// Notebook-relative containing folder path, without the filename.
    public let path: String
    public let rootID: UUID?
    public let rootPath: String?

    public let formerLocations: [NotebookLinkLocation]
    /// An attachment rather than a note. Only files can be embedded, and a
    /// Markdown link with an extension other than `.md` reaches only files.
    public let isFile: Bool

    public init(id: UUID, name: String, path: String, rootID: UUID? = nil,
                rootPath: String? = nil,
                formerLocations: [NotebookLinkLocation] = [], isFile: Bool = false) {
        self.id = id; self.name = name; self.path = path
        self.rootID = rootID; self.rootPath = rootPath
        self.formerLocations = formerLocations
        self.isFile = isFile
    }

    var location: NotebookLinkLocation {
        NotebookLinkLocation(name: name, path: path, rootID: rootID,
                             rootPath: rootPath)
    }

    public var fullPath: String { path.isEmpty ? name : path + "/" + name }
}

/// Generates a local destination for a resolved note identity. Callers should
/// resolve the result against their corpus before applying it. `fragment` is
/// literal source text after the first `#`, so existing escaping is preserved.
public enum NotebookLinkDestination {
    /// References to write at `range`, one per line and on lines of their
    /// own, so each embed shows as an image or card.
    public static func ownLines(
        _ references: [String], replacing range: NSRange, in text: String
    ) -> String {
        let source = text as NSString
        var result = references.joined(separator: "\n")
        if range.location > 0, source.character(at: range.location - 1) != 10 {
            result = "\n" + result
        }
        if NSMaxRange(range) < source.length, source.character(at: NSMaxRange(range)) != 10 {
            result += "\n"
        }
        return result
    }

    public static func make(
        target: NotebookLinkNote,
        source: NotebookLinkNote,
        kind: NotebookLinkKind,
        fragment: String? = nil,
        includeExtension: Bool = true
    ) -> String? {
        let filename: String
        if includeExtension {
            filename = target.name
        } else {
            let name = target.name
            filename = name.lowercased().hasSuffix(".markdown")
                ? String(name.dropLast(9))
                : name.lowercased().hasSuffix(".md") ? String(name.dropLast(3)) : name
        }
        let sourceFolders = components(source.path)
        let targetFolders = components(target.path)
        let path: String
        if kind == .wiki {
            if source.rootID != nil, source.rootID == target.rootID,
               let rootPath = target.rootPath,
               rootPath.isEmpty || target.fullPath.hasPrefix(rootPath + "/") {
                let rooted = Array(targetFolders.dropFirst(components(rootPath).count))
                path = rooted.isEmpty ? filename : (rooted + [filename]).joined(separator: "/")
            } else if source.rootID == nil, target.rootID == nil {
                path = (targetFolders + [filename]).joined(separator: "/")
            } else {
                // Dot paths explicitly select source-relative resolution across
                // imported scopes and avoid colliding notebook-root suffixes.
                path = relativePath(sourceFolders, targetFolders, filename)
            }
        } else {
            path = relativePath(sourceFolders, targetFolders, filename)
        }
        let escaped = kind == .markdown ? encodePath(path) : escapeWikiPath(path)
        let suffix = fragment.map { kind == .markdown ? encodeFragment($0) : $0 }
        return escaped + (suffix.map { "#\($0)" } ?? "")
    }

    /// Encode freshly selected heading text for a wiki destination. Existing
    /// literal fragments (including exports) should be passed to `make` intact.
    public static func wikiHeadingFragment(_ heading: String) -> String {
        escapeWikiPath(heading)
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    private static func relativePath(
        _ sourceFolders: [String], _ targetFolders: [String], _ filename: String
    ) -> String {
        var common = 0
        while common < sourceFolders.count && common < targetFolders.count
            && sourceFolders[common] == targetFolders[common] { common += 1 }
        let relative = Array(repeating: "..", count: sourceFolders.count - common)
            + Array(targetFolders.dropFirst(common)) + [filename]
        let joined = relative.joined(separator: "/")
        return joined.hasPrefix("../") ? joined : "./" + joined
    }

    private static func encodePath(_ path: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: safe) ?? String($0) }
            .joined(separator: "/")
    }

    private static func escapeWikiPath(_ path: String) -> String {
        var result = ""
        for character in path {
            if character == "%" { result += "%25" }
            else if "\\#|[]".contains(character) { result.append("\\"); result.append(character) }
            else { result.append(character) }
        }
        return result
    }

    /// Keep existing percent escapes and escaped punctuation intact, while
    /// making newly typed heading spaces and delimiters safe in Markdown.
    private static func encodeFragment(_ fragment: String) -> String {
        var result = ""
        var escaped = false
        for character in fragment {
            if escaped { result.append(character); escaped = false; continue }
            if character == "\\" { result.append(character); escaped = true; continue }
            if character.isWhitespace || "()<>".contains(character) {
                result += String(character).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? String(character)
            } else { result.append(character) }
        }
        return result
    }
}

public enum NotebookLinkResolution: Sendable, Equatable {
    /// `noteID` names a note, or a file for embeds and links to files.
    case resolved(noteID: UUID, fragment: String?)
    case missing(destination: String)
    case ambiguous([UUID])
    case external(URL)
    case unsupported
}

public enum NotebookLinkResolver {
    public static func path(of occurrence: NotebookLinkOccurrence) -> String {
        let literal = occurrence.destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = unescaped(NotebookLinkParser.literalDestinationParts(literal).path)
        return path.removingPercentEncoding ?? path
    }

    public static func fragment(of occurrence: NotebookLinkOccurrence) -> String? {
        let literal = occurrence.destination.trimmingCharacters(in: .whitespacesAndNewlines)
        return NotebookLinkParser.literalDestinationParts(literal).fragment
            .map { unescaped($0) }.map { $0.removingPercentEncoding ?? $0 }
    }

    public static func resolve(_ occurrence: NotebookLinkOccurrence, sourceID: UUID,
                               notes: [NotebookLinkNote]) -> NotebookLinkResolution {
        Lookup(notes: notes).resolve(occurrence, sourceID: sourceID)
    }

    /// Resolve only current locations when validating a newly authored
    /// destination. Navigation and indexing should use `resolve` so earlier
    /// relationships cannot be silently redirected by a reused path.
    public static func resolveCurrent(_ occurrence: NotebookLinkOccurrence, sourceID: UUID,
                                      notes: [NotebookLinkNote]) -> NotebookLinkResolution {
        Lookup(notes: notes).resolveCurrent(occurrence, sourceID: sourceID)
    }

    /// A frozen catalog lookup for resolving many occurrences. Paths and
    /// scope-relative wiki suffixes are normalized once, rather than once
    /// per link. Historical source variants retain the same conservative
    /// ambiguity rules as one-off navigation.
    public struct Lookup: Sendable {
        private struct Scope: Hashable, Sendable {
            let rootID: UUID?
            let rootPath: String?
        }

        private struct Location: Sendable {
            let value: NotebookLinkLocation
            let fullPath: String
            let normalizedFullPath: String?
            let scope: Scope
            let ownWikiPath: String?

            init(_ value: NotebookLinkLocation) {
                self.value = value
                fullPath = value.path.isEmpty ? value.name : value.path + "/" + value.name
                normalizedFullPath = NotebookLinkResolver.normalized(fullPath)
                scope = Scope(rootID: value.rootID,
                              rootPath: value.rootPath.flatMap { $0.isEmpty ? nil : $0 })
                if let rootPath = scope.rootPath {
                    ownWikiPath = fullPath.hasPrefix(rootPath + "/")
                        ? NotebookLinkResolver.normalized(String(fullPath.dropFirst(rootPath.count + 1)))
                        : nil
                } else {
                    ownWikiPath = normalizedFullPath
                }
            }
        }

        private struct Source: Sendable {
            let current: Location
            let variants: [Location]
        }

        private struct Entry: Sendable {
            let id: UUID
            let location: Location
        }

        private struct Destination {
            let raw: String
            let path: String
            let fragment: String?
            let ext: String
            var isMarkdownFile: Bool { ext == "md" || ext == "markdown" }
            let usesRelativePaths: Bool
            let wantedWikiPath: String?

            init(_ occurrence: NotebookLinkOccurrence) {
                let literal = occurrence.destination.trimmingCharacters(in: .whitespacesAndNewlines)
                raw = NotebookLinkResolver.unescaped(literal)
                path = NotebookLinkResolver.path(of: occurrence)
                fragment = NotebookLinkResolver.fragment(of: occurrence)
                ext = (path as NSString).pathExtension.lowercased()
                usesRelativePaths = occurrence.kind == .markdown
                    || path.hasPrefix("./") || path.hasPrefix("../")
                wantedWikiPath = usesRelativePaths ? nil : NotebookLinkResolver.normalized(
                    path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            }
        }

        private let sources: [UUID: Source]
        private let currentPaths: [String: Set<UUID>]
        private let historicalPaths: [String: Set<UUID>]
        private let currentWiki: [Scope: [String: Set<UUID>]]
        private let historicalWiki: [Scope: [String: Set<UUID>]]
        private let hasHistory: Bool
        private let files: Set<UUID>

        public init(notes: [NotebookLinkNote]) {
            var sources: [UUID: Source] = [:]
            var currentEntries: [Entry] = []
            var historicalEntries: [Entry] = []
            for note in notes {
                let current = Location(note.location)
                let variants = [current] + note.formerLocations.map(Location.init)
                // One-off resolution has always used the first source with
                // this identity, while target matching deduplicates IDs.
                if sources[note.id] == nil {
                    sources[note.id] = Source(current: current, variants: variants)
                }
                currentEntries.append(Entry(id: note.id, location: current))
                historicalEntries += variants.map { Entry(id: note.id, location: $0) }
            }
            self.sources = sources
            files = Set(notes.filter(\.isFile).map(\.id))
            hasHistory = notes.contains { !$0.formerLocations.isEmpty }
            currentPaths = Self.pathLookup(currentEntries)
            currentWiki = Self.wikiLookup(currentEntries,
                scopes: Set(currentEntries.map { $0.location.scope }))
            if hasHistory {
                historicalPaths = Self.pathLookup(historicalEntries)
                historicalWiki = Self.wikiLookup(historicalEntries,
                    scopes: Set(historicalEntries.map { $0.location.scope }))
            } else {
                historicalPaths = [:]
                historicalWiki = [:]
            }
        }

        public func resolve(_ occurrence: NotebookLinkOccurrence,
                            sourceID: UUID) -> NotebookLinkResolution {
            resolve(occurrence, sourceID: sourceID, includeHistory: true)
        }

        public func resolveCurrent(_ occurrence: NotebookLinkOccurrence,
                                   sourceID: UUID) -> NotebookLinkResolution {
            resolve(occurrence, sourceID: sourceID, includeHistory: false)
        }

        private func resolve(_ occurrence: NotebookLinkOccurrence, sourceID: UUID,
                             includeHistory: Bool) -> NotebookLinkResolution {
            let result = resolveTarget(occurrence, sourceID: sourceID,
                                       includeHistory: includeHistory)
            // Only files can be embedded; `![[Note]]` stays unsupported.
            guard occurrence.isEmbed else { return result }
            switch result {
            case .resolved(let id, _) where files.contains(id): return result
            case .ambiguous(let ids) where ids.allSatisfy(files.contains): return result
            default: return .unsupported
            }
        }

        private func resolveTarget(_ occurrence: NotebookLinkOccurrence, sourceID: UUID,
                                   includeHistory: Bool) -> NotebookLinkResolution {
            if occurrence.kind == .url {
                return NotebookLinkParser.url(of: occurrence).map { .external($0) } ?? .unsupported
            }
            let destination = Destination(occurrence)
            let externalURL = URL(string: destination.raw).flatMap {
                $0.scheme == nil ? nil : $0
            }
            // Explicit Markdown URLs keep their external meaning. A wiki
            // destination may instead be a valid colon-containing note name.
            if occurrence.kind == .markdown, let url = externalURL {
                return .external(url)
            }
            func finish(_ result: NotebookLinkResolution) -> NotebookLinkResolution {
                guard occurrence.kind == .wiki, let url = externalURL,
                      let scheme = url.scheme?.lowercased(),
                      ["http", "https", "mailto"].contains(scheme) else { return result }
                switch result {
                case .resolved, .ambiguous: return result
                default: return .external(url)
                }
            }
            guard let source = sources[sourceID] else { return finish(.unsupported) }
            if destination.path.isEmpty {
                return .resolved(noteID: sourceID, fragment: destination.fragment)
            }
            let embed = occurrence.isEmbed
            let currentIDs = targets(candidates(destination, source: source.current,
                                                paths: currentPaths, wiki: currentWiki),
                                     destination, kind: occurrence.kind, embed: embed)
            let current = resolution(currentIDs, destination: destination)
            // Dotted wiki titles remain valid historical note names. A miss
            // with a non-Markdown extension must still consult history.
            if !includeHistory || !hasHistory {
                return finish(current)
            }
            var ids = Set<UUID>()
            for variant in source.variants {
                var candidates = candidates(destination, source: variant,
                                            paths: historicalPaths, wiki: historicalWiki)
                // Historical resolution excludes all source aliases, then
                // admits only this selected source location for self links.
                candidates.remove(sourceID)
                if matchesSelf(destination, source: variant) { candidates.insert(sourceID) }
                ids.formUnion(targets(candidates, destination, kind: occurrence.kind,
                                      embed: embed))
            }
            return finish(ids.isEmpty ? current : resolution(ids, destination: destination))
        }

        /// Which candidates a destination can mean. Embeds reach files only,
        /// and a Markdown path with another extension than `.md` too, as it
        /// always did. Where a note and a file share a path without an
        /// extension, the note wins.
        private func targets(_ ids: Set<UUID>, _ destination: Destination,
                             kind: NotebookLinkKind, embed: Bool) -> Set<UUID> {
            let found = ids.intersection(files)
            if embed { return found }
            if destination.isMarkdownFile || destination.ext.isEmpty {
                let notes = ids.subtracting(found)
                return notes.isEmpty ? ids : notes
            }
            return kind == .markdown ? found : ids
        }

        private func candidates(_ destination: Destination, source: Location,
                                paths: [String: Set<UUID>],
                                wiki: [Scope: [String: Set<UUID>]]) -> Set<UUID> {
            if destination.usesRelativePaths {
                return relativeDestinations(destination.path, source: source)
                    .reduce(into: Set<UUID>()) { result, path in
                        result.formUnion(paths[path] ?? [])
                    }
            }
            guard let wanted = destination.wantedWikiPath else { return [] }
            return wiki[source.scope]?[wanted] ?? []
        }

        private func matchesSelf(_ destination: Destination, source: Location) -> Bool {
            if destination.usesRelativePaths {
                return source.normalizedFullPath.map {
                    relativeDestinations(destination.path, source: source).contains($0)
                } ?? false
            }
            guard let wanted = destination.wantedWikiPath,
                  let ownPath = source.ownWikiPath else { return false }
            return ownPath == wanted || ownPath.hasSuffix("/" + wanted)
        }

        private func relativeDestinations(_ path: String, source: Location) -> Set<String> {
            let explicitRelative = path.hasPrefix("./") || path.hasPrefix("../")
            let relative = source.value.path.isEmpty ? path : source.value.path + "/" + path
            let rootRelative = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let root = source.scope.rootPath.map { $0 + "/" + rootRelative } ?? rootRelative
            var destinations = Set<String>()
            if !path.hasPrefix("/"), let relative = NotebookLinkResolver.normalized(relative) {
                destinations.insert(relative)
            }
            if !explicitRelative, let root = NotebookLinkResolver.normalized(root) {
                destinations.insert(root)
            }
            return destinations
        }

        private func resolution(_ ids: Set<UUID>, destination: Destination)
            -> NotebookLinkResolution {
            if ids.count == 1, let id = ids.first {
                return .resolved(noteID: id, fragment: destination.fragment)
            }
            if ids.count > 1 {
                return .ambiguous(ids.sorted { $0.uuidString < $1.uuidString })
            }
            if !destination.usesRelativePaths && destination.wantedWikiPath == nil {
                return .missing(destination: destination.raw)
            }
            if !destination.ext.isEmpty, destination.ext != "md", destination.ext != "markdown" {
                return .unsupported
            }
            return .missing(destination: destination.raw)
        }

        private static func pathLookup(_ entries: [Entry]) -> [String: Set<UUID>] {
            var result: [String: Set<UUID>] = [:]
            for entry in entries {
                if let path = entry.location.normalizedFullPath {
                    result[path, default: []].insert(entry.id)
                }
            }
            return result
        }

        private static func wikiLookup(_ entries: [Entry], scopes: Set<Scope>)
            -> [Scope: [String: Set<UUID>]] {
            let scopesByRoot = Dictionary(grouping: scopes, by: \.rootID)
            var result: [Scope: [String: Set<UUID>]] = [:]
            for entry in entries {
                for scope in scopesByRoot[entry.location.scope.rootID] ?? [] {
                    let path: String?
                    if let rootPath = scope.rootPath {
                        guard entry.location.fullPath.hasPrefix(rootPath + "/") else { continue }
                        path = NotebookLinkResolver.normalized(String(
                            entry.location.fullPath.dropFirst(rootPath.count + 1)))
                    } else {
                        path = entry.location.normalizedFullPath
                    }
                    guard let path else { continue }
                    result[scope, default: [:]][path, default: []].insert(entry.id)
                    for slash in path.indices where path[slash] == "/" {
                        let suffix = String(path[path.index(after: slash)...])
                        result[scope, default: [:]][suffix, default: []].insert(entry.id)
                    }
                }
            }
            return result
        }
    }

    private static func normalized(_ path: String) -> String? {
        var parts: [String] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { guard !parts.isEmpty else { return nil }; parts.removeLast() }
            else { parts.append(String(part).precomposedStringWithCanonicalMapping) }
        }
        guard !parts.isEmpty else { return "" }
        let ext = (parts[parts.count - 1] as NSString).pathExtension.lowercased()
        if ext == "md" || ext == "markdown" { parts[parts.count - 1] = (parts[parts.count - 1] as NSString).deletingPathExtension }
        return parts.joined(separator: "/")
    }

    private static func unescaped(_ value: String) -> String {
        value.replacingOccurrences(of: ##"\\([!\"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~])"##, with: "$1", options: .regularExpression)
    }
}

public struct NotebookBacklink: Sendable, Equatable {
    public let sourceID: UUID
    public let occurrence: NotebookLinkOccurrence
    public let snippet: String

    public init(sourceID: UUID, occurrence: NotebookLinkOccurrence, snippet: String) {
        self.sourceID = sourceID; self.occurrence = occurrence; self.snippet = snippet
    }
}

public struct NotebookLinkIndex: Sendable {
    private let incoming: [UUID: [NotebookBacklink]]

    public init(texts: [UUID: String], notes: [NotebookLinkNote]) {
        self.init(texts: texts, notes: notes, checkCancellation: {})
    }

    /// A cancelled scan must never publish a partial index.
    public init(texts: [UUID: String], notes: [NotebookLinkNote],
                checkCancellation: () throws -> Void) rethrows {
        try checkCancellation()
        var incoming: [UUID: [NotebookBacklink]] = [:]
        let lookup = NotebookLinkResolver.Lookup(notes: notes)
        for sourceID in texts.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            try checkCancellation()
            guard let text = texts[sourceID] else { continue }
            // A definition links through its references, if any.
            for occurrence in NotebookLinkParser.parse(text) where occurrence.form != .definition {
                try checkCancellation()
                guard case .resolved(let destinationID, _) = lookup.resolve(occurrence, sourceID: sourceID), destinationID != sourceID else { continue }
                let source = text as NSString
                let lineRange = source.lineRange(for: occurrence.range)
                let line = source.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
                incoming[destinationID, default: []].append(.init(sourceID: sourceID, occurrence: occurrence, snippet: String(line.prefix(200))))
            }
        }
        self.incoming = incoming
    }

    public func backlinks(to noteID: UUID) -> [NotebookBacklink] { incoming[noteID] ?? [] }
}
