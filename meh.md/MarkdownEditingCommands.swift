import Foundation
import NoteCore

enum MarkdownEditingCommand: CaseIterable, Hashable {
    case continueLine
    case indent
    case outdent
    case bold
    case italic
    case strikethrough
    case highlight
    case heading
    case body
    case heading1
    case heading2
    case heading3
    case heading4
    case heading5
    case heading6
    case link
    /// Opens the file picker; the scene writes `![](file)`.
    case includeFile
    case inlineCode
    case codeBlock
    case taskList
    case quote
    case toggleTask
    case insertTable
    case tableRowAbove
    case tableRowBelow
    case tableColumnBefore
    case tableColumnAfter
    case tableDeleteRow
    case tableDeleteColumn
    case tableAlignLeft
    case tableAlignCenter
    case tableAlignRight
    case tableNextCell
    case tablePreviousCell
}

struct MarkdownEditingChange: Equatable {
    let range: NSRange
    let replacement: String
    let selection: NSRange
}

extension MarkdownEditingCommand {
    var headingLevel: Int? {
        switch self {
        case .body: 0
        case .heading1: 1
        case .heading2: 2
        case .heading3: 3
        case .heading4: 4
        case .heading5: 5
        case .heading6: 6
        default: nil
        }
    }
}

enum MarkdownEditingRules {
    static func tableSafeSelection(_ range: NSRange,
                                   in source: NSString) -> NSRange {
        safeSelection(range, in: source)
    }

    static func tableContentLine(containing location: Int,
                                 in source: NSString) -> NSRange {
        contentLine(containing: location, in: source)
    }

    static func change(
        for command: MarkdownEditingCommand,
        text: String,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult? = nil,
        tableColumn: Int? = nil
    ) -> MarkdownEditingChange? {
        let source = text as NSString
        let selection = safeSelection(selection, in: source)

        switch command {
        case .continueLine:
            return continueLine(in: source, selection: selection, syntaxResult: syntaxResult)
        case .indent:
            return changeIndent(
                in: source,
                selection: selection,
                outdent: false
            )
        case .outdent:
            return changeIndent(
                in: source,
                selection: selection,
                outdent: true
            )
        case .bold:
            return emphasisChange(
                strength: 2,
                in: source,
                selection: selection
            )
        case .italic:
            return emphasisChange(
                strength: 1,
                in: source,
                selection: selection
            )
        case .strikethrough:
            return pairedInlineChange(
                marker: "~~",
                in: source,
                selection: selection
            )
        case .highlight:
            return pairedInlineChange(
                marker: "==",
                in: source,
                selection: selection
            )
        case .heading:
            return headingChange(in: source, selection: selection)
        case .body, .heading1, .heading2, .heading3,
             .heading4, .heading5, .heading6:
            return headingChange(
                in: source, selection: selection,
                level: command.headingLevel, syntaxResult: syntaxResult
            )
        case .link:
            return linkChange(in: source, selection: selection)
        case .includeFile:
            return nil
        case .inlineCode:
            return inlineCodeChange(in: source, selection: selection)
        case .codeBlock:
            return codeBlockChange(in: source, selection: selection)
        case .taskList:
            return taskListChange(
                in: source, selection: selection, syntaxResult: syntaxResult
            )
        case .quote:
            return quoteChange(in: source, selection: selection, syntaxResult: syntaxResult)
        case .toggleTask:
            guard let change = toggleTask(
                text: text,
                at: selection.location,
                syntaxResult: syntaxResult
            )
            else { return nil }
            return MarkdownEditingChange(
                range: change.range,
                replacement: change.replacement,
                selection: selection
            )
        case .insertTable, .tableRowAbove, .tableRowBelow,
             .tableColumnBefore, .tableColumnAfter, .tableDeleteRow,
             .tableDeleteColumn, .tableAlignLeft, .tableAlignCenter,
             .tableAlignRight, .tableNextCell, .tablePreviousCell:
            return MarkdownTableEditing.change(
                for: command, text: text, selection: selection,
                column: tableColumn
            )
        }
    }

    private static func continueLine(
        in source: NSString,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange {
        guard selection.length == 0,
              !isInCode(selection, source: source) else {
            return insertion("\n", replacing: selection)
        }

        let line = contentLine(containing: selection.location, in: source)
        let prefix = syntaxPrefix(in: source, line: line)
        guard !prefix.containers.isEmpty || !prefix.indentation.isEmpty else {
            return insertion("\n", replacing: selection)
        }
        if selection.location < prefix.contentStart {
            // A split can leave spaces after the new list marker and caret.
            let rest = selection.location..<NSMaxRange(line)
            guard prefix.containers.last?.isList == true,
                  rest.allSatisfy({ isHorizontalWhitespace(source.character(at: $0)) }) else {
                return insertion("\n", replacing: selection)
            }
        }

        let content = NSRange(
            location: prefix.contentStart,
            length: NSMaxRange(line) - prefix.contentStart
        )
        if source.substring(with: content)
            .trimmingCharacters(in: .whitespaces).isEmpty,
           let innermost = prefix.containers.last {
            var indentation = prefix.indentation
            if innermost.isQuote,
               endsQuoteText(above: line, prefixEnd: prefix.contentStart, in: source,
                             syntaxResult: syntaxResult) {
                // Without its `>` the next line would continue the quote's
                // text. A bare `>` ends the quote's paragraph first.
                var markers = source.substring(with: NSRange(
                    location: line.location, length: prefix.contentStart - line.location
                ))
                while markers.last == " " || markers.last == "\t" { markers.removeLast() }
                let next = indentation + prefix.containers.dropLast().map(\.source).joined()
                return MarkdownEditingChange(
                    range: line,
                    replacement: markers + "\n" + next,
                    selection: NSRange(
                        location: line.location + markers.utf16.count + 1 + next.utf16.count,
                        length: 0
                    )
                )
            }
            let remaining: String
            if innermost.isTask {
                remaining = prefix.containers.dropLast(2)
                    .map(\.source).joined()
            } else if innermost.isList, !indentation.isEmpty {
                indentation = removingIndentLevel(from: indentation)
                remaining = prefix.containers.map(\.source).joined()
            } else {
                remaining = prefix.containers.dropLast()
                    .map(\.source).joined()
            }
            let replacement = indentation + remaining
            return MarkdownEditingChange(
                range: line,
                replacement: replacement,
                selection: NSRange(
                    location: line.location + replacement.utf16.count,
                    length: 0
                )
            )
        }

        let continuation = prefix.indentation
            + prefix.containers.map(\.continuation).joined()
        return insertion("\n" + continuation, replacing: selection)
    }

    /// Whether the line above is quote text, written with `>` or lazily,
    /// that a line without `>` would continue. A line that starts a list
    /// item opens a new quote, so it has nothing to end.
    private static func endsQuoteText(
        above line: NSRange, prefixEnd: Int, in source: NSString,
        syntaxResult: MarkdownSyntaxResult?
    ) -> Bool {
        guard line.location > 0 else { return false }
        let markers = source.substring(with: NSRange(
            location: line.location, length: prefixEnd - line.location
        ))
        guard markers.allSatisfy({ $0 == ">" || $0 == " " || $0 == "\t" }) else { return false }
        let above = source.lineRange(for: NSRange(location: line.location - 1, length: 0))
        let text = contentLine(containing: above.location, in: source)
        guard !source.substring(with: text)
            .trimmingCharacters(in: CharacterSet(charactersIn: "> \t")).isEmpty else { return false }
        let result = syntaxResult ?? MarkdownSyntax.parse(source as String)
        guard let run = result.paragraphRuns.last(where: {
            NSLocationInRange(above.location, $0.range)
        }) else { return false }
        // A line with more `>` than that text opens a deeper quote that
        // holds nothing yet.
        let depth = source.substring(with: run.contentPrefixRange).filter { $0 == ">" }.count
        guard markers.filter({ $0 == ">" }).count <= depth else { return false }
        return run.kind == .blockquote || (run.kind == .list && depth > 0)
    }

    private static func insertion(
        _ replacement: String,
        replacing range: NSRange
    ) -> MarkdownEditingChange {
        MarkdownEditingChange(
            range: range,
            replacement: replacement,
            selection: NSRange(
                location: range.location + replacement.utf16.count,
                length: 0
            )
        )
    }

    /// Where the note's own writing starts: after a closed frontmatter
    /// block, or else at the very start. UTF-16 offset into `text`.
    static func bodyStartOffset(in text: String) -> Int {
        let source = text as NSString
        let first = source.lineRange(for: NSRange(location: 0, length: 0))
        guard source.substring(with: first)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "---" else { return 0 }
        var location = NSMaxRange(first)
        while location < source.length {
            let line = source.lineRange(for: NSRange(location: location, length: 0))
            let trimmed = source.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---" || trimmed == "..." { return NSMaxRange(line) }
            location = NSMaxRange(line)
        }
        return 0
    }

    /// Where the caret goes after inserting a snippet: at the first place
    /// left to fill in, such as after `Squats:` or in an empty `- [ ] `, or
    /// else after the snippet. UTF-16 offset into `snippet`.
    static func firstBlankOffset(in snippet: String) -> Int {
        let source = snippet as NSString
        var location = 0
        while location < source.length {
            let line = contentLine(containing: location, in: source)
            let text = source.substring(with: line)
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let isEmptyItem = ["-", "*", "+", "- [ ]", "* [ ]", "+ [ ]"].contains(trimmed)
                && text.hasSuffix(" ")
            if trimmed.hasSuffix(":") || isEmptyItem {
                return NSMaxRange(line)
            }
            location = NSMaxRange(line) + 1
        }
        return source.length
    }

    static func toggleTask(
        text: String,
        at location: Int,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange? {
        let source = text as NSString
        guard location >= 0, location <= source.length else { return nil }
        let line = contentLine(containing: location, in: source)
        let spans = syntaxResult?.spans ?? MarkdownSyntax.parse(text).spans
        guard let span = spans.first(where: {
            if case .taskMarker = $0.role {
                return NSLocationInRange($0.range.location, line)
            }
            return false
        }) else { return nil }
        let checked: Bool
        if case let .taskMarker(value) = span.role {
            checked = value
        } else { return nil }
        return MarkdownEditingChange(
            range: span.range,
            replacement: checked ? "[ ]" : "[x]",
            selection: NSRange(location: NSMaxRange(span.range), length: 0)
        )
    }

    static func hasOpenTask(
        in text: String,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> Bool {
        let spans = syntaxResult?.spans ?? MarkdownSyntax.parse(text).spans
        return spans.contains {
            if case .taskMarker(false) = $0.role { return true }
            return false
        }
    }

    /// Whether the line at `location` starts a list item that
    /// `listItemIndentChange` can move.
    static func startsListItem(
        text: String, at location: Int, syntaxResult: MarkdownSyntaxResult,
        parsedOnly: Bool = false
    ) -> Bool {
        let source = text as NSString
        guard location >= 0, location <= source.length else { return false }
        let line = contentLine(containing: location, in: source)
        var marker = line.location
        while marker < NSMaxRange(line), isHorizontalWhitespace(source.character(at: marker)) {
            marker += 1
        }
        guard !syntaxResult.tables.contains(where: { NSLocationInRange(line.location, $0.range) })
        else { return false }
        if syntaxResult.spans.contains(where: {
            $0.role == .listMarker && $0.range.location == marker
        }) { return true }
        // An item indented too far reads as text, but it should still
        // swipe back out.
        return !parsedOnly && marker > line.location
            && containerPrefix(in: source, line: line).containers.first?.isList == true
            && isUnderParsedListItem(line, text: text, syntaxResult: syntaxResult)
            && !isInCode(
                NSRange(location: marker, length: 0), source: source,
                syntaxResult: syntaxResult
            )
    }

    /// Whether the nearest list item above `line`, past blank and indented
    /// lines, is one the parser reads as an item and has its text at or
    /// before this line's indent.
    private static func isUnderParsedListItem(
        _ line: NSRange, text: String, syntaxResult: MarkdownSyntaxResult
    ) -> Bool {
        let source = text as NSString
        let indent = indentColumn(of: line, source: source)
        var location = line.location
        while location > 0 {
            let previous = contentLine(containing: location - 1, in: source)
            location = previous.location
            guard !source.substring(with: previous)
                .trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let prefix = containerPrefix(in: source, line: previous)
            if let list = prefix.containers.first, list.isList, startsListItem(
                text: text, at: previous.location, syntaxResult: syntaxResult,
                parsedOnly: true
            ) {
                let content = previous.location + prefix.indentation.utf16.count
                    + list.source.utf16.count
                return indent >= indentColumn(
                    of: NSRange(location: previous.location, length: content - previous.location),
                    source: source, all: true
                )
            }
            if indentColumn(of: previous, source: source) == 0 { return false }
        }
        return false
    }

    /// Indents or outdents the list item on the line at `location` like
    /// Tab and Shift-Tab do, as a swipe across it does. When that line is
    /// part of the selection, all selected lines move; otherwise only that
    /// line does and the selection stays put.
    static func listItemIndentChange(
        text: String,
        at location: Int,
        selection: NSRange,
        outdent: Bool,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange? {
        let source = text as NSString
        let parsed = syntaxResult ?? MarkdownSyntax.parse(text)
        guard startsListItem(text: text, at: location, syntaxResult: parsed) else { return nil }
        let selection = safeSelection(selection, in: source)
        let line = affectedLines(for: NSRange(location: location, length: 0), in: source)
        // Indenting past the item above turns an item into text, so the
        // swipe stops before any moved item would.
        func keepsItem(_ change: MarkdownEditingChange?) -> MarkdownEditingChange? {
            guard let change, !outdent else { return change }
            let result = source.replacingCharacters(in: change.range, with: change.replacement)
            let after = MarkdownSyntax.parse(result)
            let oldStarts = lineStarts(text), newStarts = lineStarts(result)
            let firstRow = source.substring(to: change.range.location)
                .utf16.filter { $0 == 10 }.count
            let rows = source.substring(with: change.range)
                .utf16.filter { $0 == 10 }.count
            let swiped = source.substring(to: line.location).utf16.filter { $0 == 10 }.count
            for row in firstRow...(firstRow + rows) where row < oldStarts.count {
                guard row == swiped || startsListItem(
                    text: text, at: oldStarts[row], syntaxResult: parsed, parsedOnly: true
                ) else { continue }
                guard row < newStarts.count, startsListItem(
                    text: result, at: newStarts[row], syntaxResult: after, parsedOnly: true
                ) else { return nil }
            }
            return change
        }
        if selection.length > 0,
           NSIntersectionRange(affectedLines(for: selection, in: source), line).length > 0 {
            return keepsItem(changeIndent(in: source, selection: selection, outdent: outdent))
        }
        guard let change = keepsItem(changeIndent(
            in: source, selection: selection, outdent: outdent,
            line: NSRange(location: line.location, length: 0)
        )) else { return nil }
        // A selection that ends where the indent goes in leaves it out.
        guard selection.length > 0, NSMaxRange(selection) == line.location else {
            return change
        }
        return MarkdownEditingChange(
            range: change.range, replacement: change.replacement,
            selection: selection
        )
    }

    private static func lineStarts(_ text: String) -> [Int] {
        var starts = [0]
        for (offset, unit) in text.utf16.enumerated() where unit == 10 {
            starts.append(offset + 1)
        }
        return starts
    }

    private static func changeIndent(
        in source: NSString,
        selection: NSRange,
        outdent: Bool,
        line target: NSRange? = nil
    ) -> MarkdownEditingChange? {
        guard !isInCode(target ?? selection, source: source) else { return nil }
        let affected = affectedLines(for: target ?? selection, in: source)
        let lines = lines(in: affected, source: source)
        var edits: [SourceEdit] = []

        for line in lines {
            if outdent {
                let removal = indentationRemoval(at: line.location, in: source)
                if removal > 0 {
                    edits.append(
                        SourceEdit(
                            range: NSRange(location: line.location, length: removal),
                            replacement: ""
                        )
                    )
                }
            } else {
                let contentLine = contentLine(containing: line.location, in: source)
                let prefix = containerPrefix(in: source, line: contentLine)
                let content = NSRange(
                    location: prefix.contentStart,
                    length: NSMaxRange(contentLine) - prefix.contentStart
                )
                let isEmptyQuotedList = prefix.containers.contains(where: \.isList)
                    && prefix.containers.contains(where: \.isQuote)
                    && source.substring(with: content)
                        .trimmingCharacters(in: .whitespaces).isEmpty
                if isEmptyQuotedList {
                    let replacement = "  " + prefix.indentation
                        + prefix.containers
                            .filter { !$0.isQuote }
                            .map(\.source).joined()
                    edits.append(
                        SourceEdit(
                            range: NSRange(
                                location: contentLine.location,
                                length: prefix.contentStart - contentLine.location
                            ),
                            replacement: replacement
                        )
                    )
                } else {
                    edits.append(
                        SourceEdit(
                            range: NSRange(location: line.location, length: 0),
                            replacement: "  "
                        )
                    )
                }
            }
        }
        guard !edits.isEmpty else { return nil }
        return applying(edits, to: affected, selection: selection, source: source)
    }

    private static func headingChange(
        in source: NSString,
        selection: NSRange,
        level: Int? = nil,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source, syntaxResult: syntaxResult)
        else { return nil }
        if level != nil {
            let tables = (syntaxResult ?? MarkdownSyntax.parse(source as String)).tables
            guard !tables.contains(where: {
                NSLocationInRange(selection.location, $0.range)
                    || NSIntersectionRange(selection, $0.range).length > 0
            }) else { return nil }
        }
        let affected = affectedLines(for: selection, in: source)
        let candidates = lines(in: affected, source: source).compactMap { line in
            headingCandidate(
                in: line,
                source: source,
                allowEmpty: selection.length == 0
            )
        }
        guard !candidates.isEmpty else { return nil }
        // The shortcut keeps its H2 toggle; menu choices set an explicit style.
        let target = level ?? (candidates.allSatisfy { $0.level == 2 } ? 0 : 2)
        let edits = candidates.compactMap { candidate -> SourceEdit? in
            guard (candidate.level ?? 0) != target else { return nil }
            let marker = target == 0 ? "" : String(repeating: "#", count: target) + " "
            return SourceEdit(range: candidate.markerRange, replacement: marker)
        }
        guard !edits.isEmpty else { return nil }
        return applying(edits, to: affected, selection: selection, source: source)
    }

    /// Zero means Body; nil means the selected paragraphs have mixed styles.
    static func headingLevel(text: String, selection: NSRange) -> Int? {
        let source = text as NSString
        let selection = safeSelection(selection, in: source)
        let affected = affectedLines(for: selection, in: source)
        let levels = lines(in: affected, source: source).compactMap {
            headingCandidate(in: $0, source: source, allowEmpty: selection.length == 0)
                .map { $0.level ?? 0 }
        }
        guard let first = levels.first, levels.allSatisfy({ $0 == first })
        else { return nil }
        return first
    }

    static func headingCommandsAvailable(
        text: String, selection: NSRange, syntax: MarkdownSyntaxResult
    ) -> Bool {
        !isInCode(selection, source: text as NSString, syntaxResult: syntax)
            && !syntax.tables.contains(where: {
                NSLocationInRange(selection.location, $0.range)
                    || NSIntersectionRange(selection, $0.range).length > 0
            })
    }

    private static func pairedInlineChange(
        marker: String,
        in source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source) else { return nil }
        let markerLength = marker.utf16.count
        if selection.length == 0 {
            return MarkdownEditingChange(
                range: selection,
                replacement: marker + marker,
                selection: NSRange(
                    location: selection.location + markerLength,
                    length: 0
                )
            )
        }

        if let wrapped = wrappedSelection(
            selection,
            marker: marker,
            source: source
        ) {
            return unwrapping(wrapped, markerLength: markerLength, source: source)
        }
        let selected = source.substring(with: selection)
        if containsLineBreak(selected) {
            let replacement = transformLines(in: selected) { line in
                guard !line.isEmpty else { return line }
                if hasExactWrapper(line, marker: marker) {
                    return String(
                        line.dropFirst(marker.count).dropLast(marker.count)
                    )
                }
                return marker + line + marker
            }
            return MarkdownEditingChange(
                range: selection,
                replacement: replacement,
                selection: NSRange(
                    location: selection.location,
                    length: replacement.utf16.count
                )
            )
        }

        if hasExactWrapper(selected, marker: marker) {
            let inner = String(
                selected.dropFirst(marker.count).dropLast(marker.count)
            )
            return MarkdownEditingChange(
                range: selection,
                replacement: inner,
                selection: NSRange(
                    location: selection.location,
                    length: inner.utf16.count
                )
            )
        }

        let replacement = marker + selected + marker
        return MarkdownEditingChange(
            range: selection,
            replacement: replacement,
            selection: NSRange(
                location: selection.location + markerLength,
                length: selection.length
            )
        )
    }

    private static func emphasisChange(
        strength: Int,
        in source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source) else { return nil }
        if selection.length == 0 {
            let marker = String(repeating: "*", count: strength)
            return MarkdownEditingChange(
                range: selection,
                replacement: marker + marker,
                selection: NSRange(
                    location: selection.location + strength,
                    length: 0
                )
            )
        }

        if let change = emphasisChangeForSurroundingRun(
            strength: strength,
            source: source,
            selection: selection
        ) {
            return change
        }
        if let change = emphasisChangeForSelectedRun(
            strength: strength,
            source: source,
            selection: selection
        ) {
            return change
        }

        let marker = String(repeating: "*", count: strength)
        let selected = source.substring(with: selection)
        if containsLineBreak(selected) {
            let replacement = transformLines(in: selected) { line in
                line.isEmpty ? line : marker + line + marker
            }
            return MarkdownEditingChange(
                range: selection,
                replacement: replacement,
                selection: NSRange(
                    location: selection.location,
                    length: replacement.utf16.count
                )
            )
        }
        return MarkdownEditingChange(
            range: selection,
            replacement: marker + selected + marker,
            selection: NSRange(
                location: selection.location + strength,
                length: selection.length
            )
        )
    }

    private static func inlineCodeChange(
        in source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        if selection.length > 0,
           let span = inlineCodeSpan(containing: selection, in: source),
           let content = inlineCodeContent(in: span, source: source) {
            return MarkdownEditingChange(
                range: span,
                replacement: content,
                selection: NSRange(
                    location: span.location,
                    length: content.utf16.count
                )
            )
        }
        if selection.length == 0 {
            guard !isInCode(selection, source: source) else { return nil }
        } else {
            let containedInCode = MarkdownSyntax.spans(in: source as String)
                .contains { span in
                    guard span.role == .code || span.role == .unclosedCode,
                          selection.location >= span.range.location,
                          NSMaxRange(selection) <= NSMaxRange(span.range) else {
                        return false
                    }
                    return !isEntireUnclosedInlineSelection(
                        selection,
                        span: span.range,
                        source: source
                    )
                }
            guard !containedInCode else { return nil }
        }
        if selection.length == 0 {
            return MarkdownEditingChange(
                range: selection,
                replacement: "``",
                selection: NSRange(location: selection.location + 1, length: 0)
            )
        }

        let selected = source.substring(with: selection)
        if containsLineBreak(selected) {
            let replacement = transformLines(in: selected) { line in
                line.isEmpty ? line : inlineCodeWrapping(line)
            }
            return MarkdownEditingChange(
                range: selection,
                replacement: replacement,
                selection: NSRange(
                    location: selection.location,
                    length: replacement.utf16.count
                )
            )
        }
        let replacement = inlineCodeWrapping(selected)
        let markerLength = max(1, longestRun(of: 96, in: selected as NSString) + 1)
        let padding = needsCodePadding(selected) ? 1 : 0
        return MarkdownEditingChange(
            range: selection,
            replacement: replacement,
            selection: NSRange(
                location: selection.location + markerLength + padding,
                length: selection.length
            )
        )
    }

    private static func linkChange(
        in source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source) else { return nil }
        if let link = containingLink(selection, in: source) {
            return MarkdownEditingChange(
                range: NSRange(location: selection.location, length: 0),
                replacement: "",
                selection: link.destination
            )
        }
        guard !containsLineBreak(source.substring(with: selection)) else {
            return nil
        }
        let label = escapedLinkLabel(
            source.substring(with: selection),
            definitions: NotebookLinkParser.incrementalContext(in: source as String).definitions)
        let replacement = "[\(label)](https://)"
        return MarkdownEditingChange(
            range: selection,
            replacement: replacement,
            selection: NSRange(
                location: selection.location + label.utf16.count + 3,
                length: 8
            )
        )
    }

    /// Pasting a URL over selected text links that text, like a pasted link
    /// in Notion or VS Code, instead of replacing it with the bare URL.
    static func pastedLinkChange(
        text: String,
        selection: NSRange,
        pasted: String,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange? {
        guard let url = linkDestination(pasted) else { return nil }
        return labelChange(text: text, selection: selection,
                           syntaxResult: syntaxResult, destination: "(\(url))")
    }

    /// Typing `[` over selected text wraps it as a link label and leaves the
    /// caret after `]`, so `(` goes on to the destination.
    static func bracketChange(
        text: String,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> MarkdownEditingChange? {
        labelChange(text: text, selection: selection,
                    syntaxResult: syntaxResult, destination: "")
    }

    /// Writes the selection as `[label]` plus `destination`, with the caret
    /// after it. The selection must be plain text on one line, and the
    /// result must read back as a link there; that rules out code blocks,
    /// existing links and anything the label's text would break.
    private static func labelChange(
        text: String,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult?,
        destination: String
    ) -> MarkdownEditingChange? {
        let source = text as NSString
        guard selection.length > 0, NSMaxRange(selection) <= source.length,
              safeSelection(selection, in: source) == selection,
              !isInCode(selection, source: source, syntaxResult: syntaxResult)
        else { return nil }
        let label = source.substring(with: selection)
        guard !containsLineBreak(label),
              !label.trimmingCharacters(in: .whitespaces).isEmpty,
              linkDestination(label) == nil,
              // An image may become the label, as in `[![](tram.jpg)](…)`.
              !NotebookLinkParser.parse(text).contains(where: {
                  NSIntersectionRange($0.range, selection).length > 0
                      && !($0.isEmbed && NSUnionRange($0.range, selection) == selection)
              }) else { return nil }
        let replacement = "[\(escapedLinkLabel(label, definitions: NotebookLinkParser.incrementalContext(in: text).definitions))]\(destination)"
        let link = NSRange(location: selection.location,
                           length: replacement.utf16.count)
        let probe = source.replacingCharacters(
            in: selection, with: destination.isEmpty ? replacement + "(x)" : replacement)
        guard NotebookLinkParser.parse(probe).contains(where: {
            $0.kind == .markdown && !$0.isEmbed && $0.range.location == link.location
                && (destination.isEmpty || $0.range.length == link.length)
        }) else { return nil }
        return MarkdownEditingChange(
            range: selection,
            replacement: replacement,
            selection: NSRange(location: NSMaxRange(link), length: 0)
        )
    }

    /// The pasted text as a link destination, when it is one URL with a
    /// scheme. Unbalanced parentheses would end the destination early, so
    /// those URLs go in angle brackets.
    static func linkDestination(_ pasted: String) -> String? {
        let candidate = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(
                  from: .whitespacesAndNewlines.union(.controlCharacters)
                      .union(CharacterSet(charactersIn: "<>\\"))
              ) == nil,
              let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              candidate.lowercased().hasPrefix(scheme + ":") else { return nil }
        let hasHost = candidate.dropFirst(scheme.count + 1).hasPrefix("//")
            && !(url.host ?? "").isEmpty
        guard hasHost || ["mailto", "tel", "sms"].contains(scheme)
              && candidate.count > scheme.count + 1 else { return nil }
        var depth = 0
        for character in candidate {
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth < 0 { break }
        }
        return depth == 0 ? candidate : "<\(candidate)>"
    }

    private static func codeBlockChange(
        in source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange {
        if let block = fencedBlock(containing: selection, in: source) {
            let content = source.substring(with: block.content)
            return MarkdownEditingChange(
                range: block.whole,
                replacement: content,
                selection: NSRange(
                    location: block.whole.location,
                    length: content.utf16.count
                )
            )
        }
        if selection.length == 0 {
            return MarkdownEditingChange(
                range: selection,
                replacement: "```\n\n```",
                selection: NSRange(location: selection.location + 4, length: 0)
            )
        }

        let selected = source.substring(with: selection)
        let fenceLength = max(
            3,
            longestRun(of: 96, in: selected as NSString) + 1
        )
        let fence = String(repeating: "`", count: fenceLength)
        let replacement = fence + "\n" + selected + "\n" + fence
        return MarkdownEditingChange(
            range: selection,
            replacement: replacement,
            selection: NSRange(
                location: selection.location + fenceLength + 1,
                length: selection.length
            )
        )
    }
}

private extension MarkdownEditingRules {
    struct SourceEdit {
        let range: NSRange
        let replacement: String
    }

    /// Quotes the selected lines, or unquotes them when all are quoted.
    static func quoteChange(
        in source: NSString,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult?
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source, syntaxResult: syntaxResult)
        else { return nil }
        let affected = affectedLines(for: selection, in: source)
        let contents = lines(in: affected, source: source).map {
            contentLine(containing: $0.location, in: source)
        }
        let slots = contents.map { quoteSlot(in: $0, source: source) }
        let markers = slots.map(\.marker)
        let blank = contents.map {
            source.substring(with: $0).trimmingCharacters(in: .whitespaces).isEmpty
        }
        let written = zip(markers, blank).filter { !$0.1 }
        let removing = !written.isEmpty && written.allSatisfy { $0.0 != nil }
        // Blank lines between two written lines get a bare `>` so the
        // selection becomes one quote; those around it stay blank. Next to a
        // list item they stay blank too, or the list would end there.
        let inList = zip(contents, slots).map { $0.location != $1.location }
        let joined = blank.indices.map { index in
            let above = blank[..<index].lastIndex(of: false)
            let below = blank[(index + 1)...].firstIndex(of: false)
            guard let above, let below else { return false }
            return !inList[above] && !inList[below]
        }
        var edits: [SourceEdit] = []
        for (index, (line, slot)) in zip(contents, slots).enumerated() {
            let marker = slot.marker
            if removing {
                if let marker { edits.append(SourceEdit(range: marker, replacement: "")) }
            } else if marker == nil, !blank[index] || contents.count == 1 {
                edits.append(SourceEdit(
                    range: NSRange(location: slot.location, length: 0),
                    replacement: slot.needsSpace ? " > " : "> "
                ))
            } else if marker == nil, joined[index] {
                edits.append(SourceEdit(range: line, replacement: ">"))
            }
        }
        guard !edits.isEmpty else { return nil }
        return applying(edits, to: affected, selection: selection, source: source)
    }

    /// Turns the selected lines into tasks in place: a list item keeps its
    /// indent and marker and gains `[ ] `, any other line gains `- [ ] `
    /// after its indent and quote markers. When every line already is a
    /// task, the task markers go and the list items stay.
    static func taskListChange(
        in source: NSString,
        selection: NSRange,
        syntaxResult: MarkdownSyntaxResult?
    ) -> MarkdownEditingChange? {
        guard !isInCode(selection, source: source, syntaxResult: syntaxResult)
        else { return nil }
        let affected = affectedLines(for: selection, in: source)
        let contents = lines(in: affected, source: source).map {
            contentLine(containing: $0.location, in: source)
        }
        // The caret may sit just past a closing fence, but the marker would
        // go at the start of that fence's line.
        let fences = (syntaxResult?.spans ?? MarkdownSyntax.spans(in: source as String))
            .filter { $0.role == .code }
            .compactMap { parseFencedBlock($0.range, in: source)?.whole }
        guard !contents.contains(where: { line in
            fences.contains { NSLocationInRange(line.location, $0) }
        }) else { return nil }
        let prefixes = contents.map { taskPrefix(in: source, line: $0) }
        // Blank lines between items stay as they are, unless the caret is
        // on one alone.
        let written = zip(contents, prefixes).filter {
            contents.count == 1 || !source.substring(with: $0.0)
                .trimmingCharacters(in: .whitespaces).isEmpty
        }
        let removing = !written.isEmpty
            && written.allSatisfy { $0.1.containers.last?.isTask == true }
        var edits: [SourceEdit] = []
        for (_, prefix) in written {
            let innermost = prefix.containers.last
            if removing {
                guard let task = innermost, task.isTask else { continue }
                let length = task.source.utf16.count
                edits.append(SourceEdit(
                    range: NSRange(
                        location: prefix.contentStart - length, length: length
                    ),
                    replacement: ""
                ))
            } else if innermost?.isTask != true {
                let marker: String
                if let innermost, innermost.isList {
                    marker = innermost.source.last?.isWhitespace == true
                        ? "[ ] " : " [ ] "
                } else {
                    marker = "- [ ] "
                }
                edits.append(SourceEdit(
                    range: NSRange(location: prefix.contentStart, length: 0),
                    replacement: marker
                ))
            }
        }
        guard !edits.isEmpty else { return nil }
        return applying(edits, to: affected, selection: selection, source: source)
    }

    /// The containers that can hold a task, as the syntax parser reads them:
    /// a number of ten or more digits is text. A list marker right after
    /// another one opens a nested item, so `- - [x] Eggs` holds a task.
    static func taskPrefix(in source: NSString, line: NSRange) -> ParsedPrefix {
        let prefix = containerPrefix(in: source, line: line)
        var containers: [Container] = []
        for container in prefix.containers {
            if case let .ordered(number, _, _) = container.kind,
               number.utf16.count > 9 { break }
            containers.append(container)
        }
        guard containers.count < prefix.containers.count else { return prefix }
        let length = prefix.indentation.utf16.count
            + containers.reduce(0) { $0 + $1.source.utf16.count }
        return ParsedPrefix(
            indentation: prefix.indentation,
            containers: containers,
            contentStart: line.location + length
        )
    }

    /// Where the quote toolbar's `>` goes on a line, and the `>` already
    /// there. In a list item it goes after the list marker, so `* Eggs`
    /// becomes `* > Eggs` and stays in the list, and on an item's indented
    /// continuation line it goes after the indent. A task keeps it at the
    /// start: after the checkbox, other Markdown apps show `>` as text.
    static func quoteSlot(
        in line: NSRange, source: NSString
    ) -> (location: Int, marker: NSRange?, needsSpace: Bool) {
        if let marker = quoteMarker(in: line, source: source) {
            return (line.location, marker, false)
        }
        let prefix = containerPrefix(in: source, line: line)
        let indent = prefix.indentation.utf16.count
        guard let list = prefix.containers.first, list.isList else {
            guard isListContinuation(line, source: source) else {
                return (line.location, nil, false)
            }
            // Past three spaces `quoteMarker(in: line)` can't see this `>`.
            let location = line.location + indent
            let rest = NSRange(location: location, length: NSMaxRange(line) - location)
            return (location, quoteMarker(in: rest, source: source), false)
        }
        // A second marker or a long number is text to the syntax parser,
        // but it would become a marker after `>`.
        if case let .ordered(number, _, _) = list.kind, number.utf16.count > 9 {
            return (line.location, nil, false)
        }
        if let next = prefix.containers.dropFirst().first, next.isList || next.isTask {
            return (line.location, nil, false)
        }
        let location = line.location + indent + list.source.utf16.count
        let rest = NSRange(location: location, length: NSMaxRange(line) - location)
        return (
            location,
            quoteMarker(in: rest, source: source),
            list.source.last?.isWhitespace != true
        )
    }

    /// Whether an indented line continues a list item above it: the nearest
    /// list item, past blank and indented lines, has its text at or before
    /// this line's indent.
    static func isListContinuation(_ line: NSRange, source: NSString) -> Bool {
        let indent = indentColumn(of: line, source: source)
        guard indent > 0 else { return false }
        var location = line.location
        while location > 0 {
            let previous = contentLine(containing: location - 1, in: source)
            location = previous.location
            guard !source.substring(with: previous)
                .trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let prefix = containerPrefix(in: source, line: previous)
            let previousIndent = indentColumn(of: previous, source: source)
            if let list = prefix.containers.first, list.isList {
                let text = previous.location + prefix.indentation.utf16.count
                    + list.source.utf16.count
                let column = indentColumn(
                    of: NSRange(location: previous.location, length: text - previous.location),
                    source: source, all: true
                )
                if indent >= column { return true }
            }
            if previousIndent == 0 { return false }
        }
        return false
    }

    /// The visual column of a line's leading whitespace, or of the whole
    /// range with `all`, counting a tab up to the next multiple of four.
    static func indentColumn(of range: NSRange, source: NSString, all: Bool = false) -> Int {
        var column = 0
        for location in range.location..<NSMaxRange(range) {
            let character = source.character(at: location)
            if character == 9 {
                column += 4 - column % 4
            } else if all || character == 32 {
                column += 1
            } else {
                break
            }
        }
        return column
    }

    /// The `>` and its space at the start of a line, after up to three spaces.
    static func quoteMarker(in line: NSRange, source: NSString) -> NSRange? {
        var index = line.location
        let end = NSMaxRange(line)
        while index < end, index - line.location < 3, source.character(at: index) == 32 {
            index += 1
        }
        guard index < end, source.character(at: index) == 62 else { return nil }
        let length = index + 1 < end && source.character(at: index + 1) == 32 ? 2 : 1
        return NSRange(location: index, length: length)
    }

    struct Container {
        enum Kind {
            case bullet
            case ordered(number: String, delimiter: String, spacing: String)
            case quote
            case task
        }

        let kind: Kind
        let source: String

        var isList: Bool {
            switch kind {
            case .bullet, .ordered:
                return true
            case .quote, .task:
                return false
            }
        }

        var isQuote: Bool {
            if case .quote = kind { return true }
            return false
        }

        var isTask: Bool {
            if case .task = kind { return true }
            return false
        }

        var continuation: String {
            switch kind {
            case .bullet, .quote:
                return source
            case .task:
                return "[ ] "
            case let .ordered(number, delimiter, spacing):
                return incrementDecimal(number) + delimiter + spacing
            }
        }
    }

    struct ParsedPrefix {
        let indentation: String
        let containers: [Container]
        let contentStart: Int
    }

    struct HeadingCandidate {
        let markerRange: NSRange
        let level: Int?
    }

    struct LinkRange {
        let whole: NSRange
        let destination: NSRange
    }

    struct FencedBlock {
        let whole: NSRange
        let content: NSRange
    }

    static func safeSelection(_ range: NSRange, in source: NSString) -> NSRange {
        let rawStart = min(range.location, source.length)
        let available = source.length - rawStart
        let rawLength = min(range.length, available)
        let start = composedBoundary(
            at: rawStart,
            forward: false,
            in: source
        )
        guard rawLength > 0 else {
            return NSRange(location: start, length: 0)
        }
        let rawEnd = rawStart + rawLength
        let end = composedBoundary(at: rawEnd, forward: true, in: source)
        return NSRange(location: start, length: end - start)
    }

    static func composedBoundary(
        at location: Int,
        forward: Bool,
        in source: NSString
    ) -> Int {
        guard location > 0 else { return 0 }
        guard location < source.length else { return source.length }
        let composed = source.rangeOfComposedCharacterSequence(at: location)
        guard composed.location != location else { return location }
        return forward ? NSMaxRange(composed) : composed.location
    }

    static func contentLine(containing location: Int, in source: NSString) -> NSRange {
        var start = min(location, source.length)
        while start > 0, !isNewline(source.character(at: start - 1)) {
            start -= 1
        }
        var end = min(location, source.length)
        while end < source.length, !isNewline(source.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: end - start)
    }

    static func affectedLines(for selection: NSRange, in source: NSString) -> NSRange {
        let first = contentLine(containing: selection.location, in: source)
        let selectionEnd = NSMaxRange(selection)
        let lastLocation: Int
        if selection.length > 0, selectionEnd > selection.location {
            lastLocation = selectionEnd - 1
        } else {
            lastLocation = selection.location
        }
        let last = contentLine(containing: lastLocation, in: source)
        let end = lineBreakEnd(after: NSMaxRange(last), in: source)
        return NSRange(location: first.location, length: end - first.location)
    }

    static func lines(in range: NSRange, source: NSString) -> [NSRange] {
        if range.length == 0 {
            return [range]
        }
        var result: [NSRange] = []
        var location = range.location
        let end = NSMaxRange(range)
        while location < end {
            let content = contentLine(containing: location, in: source)
            let fullEnd = min(lineBreakEnd(after: NSMaxRange(content), in: source), end)
            result.append(
                NSRange(location: content.location, length: fullEnd - content.location)
            )
            location = fullEnd
        }
        return result
    }

    static func lineBreakEnd(after contentEnd: Int, in source: NSString) -> Int {
        guard contentEnd < source.length else { return contentEnd }
        let character = source.character(at: contentEnd)
        if character == 13, contentEnd + 1 < source.length,
           source.character(at: contentEnd + 1) == 10 {
            return contentEnd + 2
        }
        return isNewline(character) ? contentEnd + 1 : contentEnd
    }

    /// The containers the syntax parser reads on `line`. A list marker that
    /// continues the paragraph above is text, as in `2. next` under a line
    /// of prose: an ordered list that doesn't start at 1 can't interrupt a
    /// paragraph. The parser reads from the paragraph's first line, or from
    /// at most 256 lines up.
    static func syntaxPrefix(in source: NSString, line: NSRange) -> ParsedPrefix {
        let prefix = containerPrefix(in: source, line: line)
        guard prefix.containers.contains(where: { $0.isList }) else { return prefix }
        var start = line.location
        for _ in 0..<256 {
            guard start > 0 else { break }
            let previous = contentLine(containing: start - 1, in: source)
            if source.substring(with: previous).trimmingCharacters(in: .whitespaces).isEmpty {
                break
            }
            start = previous.location
        }
        let region = NSRange(location: start, length: NSMaxRange(line) - start)
        let parsed = MarkdownSyntax.parse(source.substring(with: region), isDocumentStart: start == 0)
        let markers = Set(parsed.spans
            .compactMap { span -> Int? in
                switch span.role {
                case .listMarker, .taskMarker: return start + span.range.location
                default: return nil
                }
            })
        var location = line.location + prefix.indentation.utf16.count
        var containers: [Container] = []
        for container in prefix.containers {
            // A number of ten or more digits is text to the parser, but
            // Return still counts it up.
            let isLongNumber: Bool
            if case let .ordered(number, _, _) = container.kind {
                isLongNumber = number.utf16.count > 9
            } else {
                isLongNumber = false
            }
            if !container.isQuote, !isLongNumber, !markers.contains(location) { break }
            containers.append(container)
            location += container.source.utf16.count
        }
        guard containers.count < prefix.containers.count else { return prefix }
        return ParsedPrefix(
            indentation: prefix.indentation, containers: containers, contentStart: location
        )
    }

    static func containerPrefix(in source: NSString, line: NSRange) -> ParsedPrefix {
        let end = NSMaxRange(line)
        var location = line.location
        while location < end, isHorizontalWhitespace(source.character(at: location)) {
            location += 1
        }
        let indentation = source.substring(
            with: NSRange(location: line.location, length: location - line.location)
        )
        var containers: [Container] = []

        while location < end {
            let markerStart = location
            if containers.last?.isList == true,
               location + 3 <= end,
               source.character(at: location) == 91,
               source.character(at: location + 2) == 93,
               [32, 88, 120].contains(source.character(at: location + 1)),
               (location + 3 == end
                   || isHorizontalWhitespace(source.character(at: location + 3))) {
                location += 3
                while location < end,
                      isHorizontalWhitespace(source.character(at: location)) {
                    location += 1
                }
                containers.append(Container(
                    kind: .task,
                    source: source.substring(with: NSRange(
                        location: markerStart,
                        length: location - markerStart
                    ))
                ))
                break
            }
            if source.character(at: location) == 62 {
                location += 1
                while location < end,
                      isHorizontalWhitespace(source.character(at: location)) {
                    location += 1
                }
                containers.append(
                    Container(
                        kind: .quote,
                        source: source.substring(
                            with: NSRange(
                                location: markerStart,
                                length: location - markerStart
                            )
                        )
                    )
                )
                continue
            }

            // A divider such as `* * *` after a marker is content, not more
            // list markers, so Return after `- * * *` keeps it.
            if MarkdownSetextHeadings.isThematicBreak(
                NSRange(location: location, length: end - location), in: source
            ) { break }
            let marker = source.character(at: location)
            if marker == 42 || marker == 45 || marker == 43,
               location + 1 == end
                || isHorizontalWhitespace(source.character(at: location + 1)) {
                location += 1
                while location < end,
                      isHorizontalWhitespace(source.character(at: location)) {
                    location += 1
                }
                containers.append(
                    Container(
                        kind: .bullet,
                        source: source.substring(
                            with: NSRange(
                                location: markerStart,
                                length: location - markerStart
                            )
                        )
                    )
                )
                continue
            }

            var numberEnd = location
            while numberEnd < end, isDigit(source.character(at: numberEnd)) {
                numberEnd += 1
            }
            if numberEnd > location, numberEnd < end,
               source.character(at: numberEnd) == 46
                || source.character(at: numberEnd) == 41 {
                let delimiterEnd = numberEnd + 1
                if delimiterEnd == end
                    || isHorizontalWhitespace(source.character(at: delimiterEnd)) {
                    location = delimiterEnd
                    while location < end,
                          isHorizontalWhitespace(source.character(at: location)) {
                        location += 1
                    }
                    let number = source.substring(
                        with: NSRange(
                            location: markerStart,
                            length: numberEnd - markerStart
                        )
                    )
                    let delimiter = source.substring(
                        with: NSRange(location: numberEnd, length: 1)
                    )
                    let spacing = source.substring(
                        with: NSRange(
                            location: delimiterEnd,
                            length: location - delimiterEnd
                        )
                    )
                    containers.append(
                        Container(
                            kind: .ordered(
                                number: number,
                                delimiter: delimiter,
                                spacing: spacing
                            ),
                            source: source.substring(
                                with: NSRange(
                                    location: markerStart,
                                    length: location - markerStart
                                )
                            )
                        )
                    )
                    continue
                }
            }
            break
        }
        return ParsedPrefix(
            indentation: indentation,
            containers: containers,
            contentStart: location
        )
    }

    static func headingCandidate(
        in fullLine: NSRange,
        source: NSString,
        allowEmpty: Bool
    ) -> HeadingCandidate? {
        let line = contentLine(containing: fullLine.location, in: source)
        let prefix = containerPrefix(in: source, line: line)
        guard prefix.contentStart < NSMaxRange(line) else {
            guard allowEmpty else { return nil }
            return HeadingCandidate(
                markerRange: NSRange(location: prefix.contentStart, length: 0),
                level: nil
            )
        }
        var markerEnd = prefix.contentStart
        while markerEnd < NSMaxRange(line),
              source.character(at: markerEnd) == 35,
              markerEnd - prefix.contentStart < 6 {
            markerEnd += 1
        }
        let level = markerEnd - prefix.contentStart
        if level > 0,
           markerEnd == NSMaxRange(line)
            || isHorizontalWhitespace(source.character(at: markerEnd)) {
            var end = markerEnd
            if end < NSMaxRange(line), isHorizontalWhitespace(source.character(at: end)) {
                end += 1
            }
            return HeadingCandidate(
                markerRange: NSRange(
                    location: prefix.contentStart,
                    length: end - prefix.contentStart
                ),
                level: level
            )
        }
        return HeadingCandidate(
            markerRange: NSRange(location: prefix.contentStart, length: 0),
            level: nil
        )
    }

    static func emphasisChangeForSurroundingRun(
        strength: Int,
        source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        let before = repeatedLengthBackward(
            of: 42,
            before: selection.location,
            in: source
        )
        let after = repeatedLength(
            of: 42,
            at: NSMaxRange(selection),
            in: source
        )
        guard before > 0, before == after else { return nil }
        let next = toggledEmphasisRun(before, strength: strength)
        let selected = source.substring(with: selection)
        let markers = String(repeating: "*", count: next)
        let whole = NSRange(
            location: selection.location - before,
            length: before + selection.length + after
        )
        return MarkdownEditingChange(
            range: whole,
            replacement: markers + selected + markers,
            selection: NSRange(
                location: whole.location + next,
                length: selection.length
            )
        )
    }

    static func emphasisChangeForSelectedRun(
        strength: Int,
        source: NSString,
        selection: NSRange
    ) -> MarkdownEditingChange? {
        let selected = source.substring(with: selection) as NSString
        let opening = repeatedLength(of: 42, at: 0, in: selected)
        guard opening > 0 else { return nil }
        let closing = repeatedLengthBackward(
            of: 42,
            before: selected.length,
            in: selected
        )
        guard opening == closing, opening * 2 <= selected.length else {
            return nil
        }
        let contentRange = NSRange(
            location: opening,
            length: selected.length - opening - closing
        )
        let content = selected.substring(with: contentRange)
        let next = toggledEmphasisRun(opening, strength: strength)
        let markers = String(repeating: "*", count: next)
        return MarkdownEditingChange(
            range: selection,
            replacement: markers + content + markers,
            selection: NSRange(
                location: selection.location + next,
                length: content.utf16.count
            )
        )
    }

    static func toggledEmphasisRun(_ count: Int, strength: Int) -> Int {
        if strength == 1 {
            return count == 2 ? 3 : max(0, count - 1)
        }
        return count == 1 ? 3 : max(0, count - 2)
    }

    static func wrappedSelection(
        _ selection: NSRange,
        marker: String,
        source: NSString
    ) -> NSRange? {
        let length = marker.utf16.count
        guard selection.location >= length,
              NSMaxRange(selection) + length <= source.length else {
            return nil
        }
        let opening = NSRange(location: selection.location - length, length: length)
        let closing = NSRange(location: NSMaxRange(selection), length: length)
        guard source.substring(with: opening) == marker,
              source.substring(with: closing) == marker,
              isExactDelimiter(opening, marker: marker, source: source),
              isExactDelimiter(closing, marker: marker, source: source) else {
            return nil
        }
        return NSRange(
            location: opening.location,
            length: NSMaxRange(closing) - opening.location
        )
    }

    static func unwrapping(
        _ range: NSRange,
        markerLength: Int,
        source: NSString
    ) -> MarkdownEditingChange {
        let inner = NSRange(
            location: range.location + markerLength,
            length: range.length - markerLength * 2
        )
        let replacement = source.substring(with: inner)
        return MarkdownEditingChange(
            range: range,
            replacement: replacement,
            selection: NSRange(
                location: range.location,
                length: replacement.utf16.count
            )
        )
    }

    static func hasExactWrapper(_ text: String, marker: String) -> Bool {
        guard text.utf16.count >= marker.utf16.count * 2,
              text.hasPrefix(marker), text.hasSuffix(marker) else {
            return false
        }
        if marker == "*" {
            return !text.hasPrefix("**") && !text.hasSuffix("**")
        }
        return true
    }

    static func isExactDelimiter(
        _ range: NSRange,
        marker: String,
        source: NSString
    ) -> Bool {
        guard marker.allSatisfy({ $0 == marker.first }) else { return true }
        guard let character = marker.utf16.first else { return true }
        let before = range.location - 1
        let after = NSMaxRange(range)
        if before >= 0, source.character(at: before) == character { return false }
        if after < source.length, source.character(at: after) == character { return false }
        return true
    }

    static func containingLink(_ selection: NSRange, in source: NSString) -> LinkRange? {
        let line = contentLine(containing: selection.location, in: source)
        var opening = line.location
        while opening < NSMaxRange(line) {
            guard source.character(at: opening) == 91,
                  !isEscaped(opening, in: source),
                  let labelEnd = findClosingBracket(
                      after: opening,
                      in: line,
                      source: source
                  ),
                  labelEnd + 1 < NSMaxRange(line),
                  source.character(at: labelEnd + 1) == 40,
                  let destinationEnd = findClosingParenthesis(
                      after: labelEnd + 1,
                      in: line,
                      source: source
                  ) else {
                opening += 1
                continue
            }
            let whole = NSRange(
                location: opening,
                length: destinationEnd + 1 - opening
            )
            let startsInside = selection.location >= whole.location
                && (selection.location < NSMaxRange(whole)
                    || selection.length > 0
                        && selection.location == NSMaxRange(whole))
            if startsInside, NSMaxRange(selection) <= NSMaxRange(whole) {
                return LinkRange(
                    whole: whole,
                    destination: NSRange(
                        location: labelEnd + 2,
                        length: destinationEnd - labelEnd - 2
                    )
                )
            }
            opening = destinationEnd + 1
        }
        return nil
    }

    static func findClosingBracket(
        after opening: Int,
        in line: NSRange,
        source: NSString
    ) -> Int? {
        var depth = 1
        var location = opening + 1
        while location < NSMaxRange(line) {
            if !isEscaped(location, in: source) {
                if source.character(at: location) == 91 {
                    depth += 1
                } else if source.character(at: location) == 93 {
                    depth -= 1
                    if depth == 0 { return location }
                }
            }
            location += 1
        }
        return nil
    }

    /// The inline code span around `selection`, from its opening run to its
    /// closing run, which can be on a later line of the paragraph.
    static func inlineCodeSpan(
        containing selection: NSRange,
        in source: NSString
    ) -> NSRange? {
        // Spans don't overlap, so their markers alternate opening, closing.
        let markers = MarkdownSyntax.spans(in: source as String)
            .filter { $0.role == .codeMarker }.map(\.range)
        return stride(from: 0, to: markers.count - 1, by: 2).lazy.map { index in
            NSRange(location: markers[index].location,
                    length: NSMaxRange(markers[index + 1]) - markers[index].location)
        }.first { span in
            selection.location >= span.location && NSMaxRange(selection) <= NSMaxRange(span)
        }
    }

    static func inlineCodeContent(
        in range: NSRange,
        source: NSString
    ) -> String? {
        let raw = source.substring(with: range) as NSString
        guard raw.length > 1, raw.character(at: 0) == 96 else { return nil }
        let markerLength = repeatedLength(of: 96, at: 0, in: raw)
        guard raw.length >= markerLength * 2 else { return nil }
        let closing = NSRange(
            location: raw.length - markerLength,
            length: markerLength
        )
        let marker = String(repeating: "`", count: markerLength)
        guard raw.substring(with: closing) == marker else { return nil }
        var content = raw.substring(
            with: NSRange(
                location: markerLength,
                length: raw.length - markerLength * 2
            )
        )
        if content.hasPrefix(" "), content.hasSuffix(" "),
           !content.allSatisfy({ $0 == " " }) {
            content.removeFirst()
            content.removeLast()
        }
        return content
    }

    static func isEntireUnclosedInlineSelection(
        _ selection: NSRange,
        span: NSRange,
        source: NSString
    ) -> Bool {
        guard selection == span,
              !containsLineBreak(source.substring(with: span)),
              source.character(at: span.location) == 96 else {
            return false
        }
        let markerLength = repeatedLength(
            of: 96,
            at: span.location,
            in: source
        )
        return markerLength < 3
            && inlineCodeContent(in: span, source: source) == nil
    }

    static func inlineCodeWrapping(_ content: String) -> String {
        let markerLength = max(
            1,
            longestRun(of: 96, in: content as NSString) + 1
        )
        let marker = String(repeating: "`", count: markerLength)
        let padding = needsCodePadding(content) ? " " : ""
        return marker + padding + content + padding + marker
    }

    static func needsCodePadding(_ content: String) -> Bool {
        guard let first = content.first, let last = content.last else {
            return false
        }
        return first == "`" || last == "`"
            || first.isWhitespace || last.isWhitespace
    }

    static func fencedBlock(
        containing selection: NSRange,
        in source: NSString
    ) -> FencedBlock? {
        for span in MarkdownSyntax.spans(in: source as String)
        where span.role == .code {
            let startsInside = selection.location >= span.range.location
                && (selection.location < NSMaxRange(span.range)
                    || selection.length > 0
                        && selection.location == NSMaxRange(span.range))
            guard startsInside,
                  NSMaxRange(selection) <= NSMaxRange(span.range),
                  let block = parseFencedBlock(span.range, in: source) else {
                continue
            }
            return block
        }
        return nil
    }

    static func parseFencedBlock(
        _ range: NSRange,
        in source: NSString
    ) -> FencedBlock? {
        let openingLine = contentLine(containing: range.location, in: source)
        var markerStart = openingLine.location
        while markerStart < NSMaxRange(openingLine),
              markerStart - openingLine.location < 4,
              source.character(at: markerStart) == 32 {
            markerStart += 1
        }
        guard markerStart < NSMaxRange(openingLine) else { return nil }
        let marker = source.character(at: markerStart)
        guard marker == 96 || marker == 126 else { return nil }
        let markerLength = repeatedLength(
            of: marker,
            at: markerStart,
            in: source
        )
        guard markerLength >= 3 else { return nil }

        let contentStart = lineBreakEnd(after: NSMaxRange(openingLine), in: source)
        var location = contentStart
        while location < NSMaxRange(range) {
            let line = contentLine(containing: location, in: source)
            if isClosingFence(
                line: line,
                marker: marker,
                minimumLength: markerLength,
                source: source
            ) {
                var contentEnd = line.location
                if contentEnd > contentStart,
                   source.character(at: contentEnd - 1) == 10 {
                    contentEnd -= 1
                    if contentEnd > contentStart,
                       source.character(at: contentEnd - 1) == 13 {
                        contentEnd -= 1
                    }
                } else if contentEnd > contentStart,
                          source.character(at: contentEnd - 1) == 13 {
                    contentEnd -= 1
                }
                return FencedBlock(
                    whole: NSRange(
                        location: range.location,
                        length: NSMaxRange(line) - range.location
                    ),
                    content: NSRange(
                        location: contentStart,
                        length: contentEnd - contentStart
                    )
                )
            }
            let next = lineBreakEnd(after: NSMaxRange(line), in: source)
            guard next > location else { break }
            location = next
        }
        return nil
    }

    static func findClosingParenthesis(
        after opening: Int,
        in line: NSRange,
        source: NSString
    ) -> Int? {
        var depth = 1
        var location = opening + 1
        while location < NSMaxRange(line) {
            if !isEscaped(location, in: source) {
                if source.character(at: location) == 40 {
                    depth += 1
                } else if source.character(at: location) == 41 {
                    depth -= 1
                    if depth == 0 { return location }
                }
            }
            location += 1
        }
        return nil
    }

    static func isInCode(
        _ selection: NSRange, source: NSString,
        syntaxResult: MarkdownSyntaxResult? = nil
    ) -> Bool {
        // The caret's line shows an unclosed backtick run as code too.
        let spans = (syntaxResult?.spans ?? MarkdownSyntax.spans(in: source as String)).filter {
            $0.role == .code || $0.role == .unclosedCode
        }
        if selection.length == 0 {
            return spans.contains {
                guard selection.location >= $0.range.location else {
                    return false
                }
                if let block = parseFencedBlock($0.range, in: source),
                   selection.location >= NSMaxRange(block.whole) {
                    return false
                }
                return selection.location < NSMaxRange($0.range)
                    || selection.location == NSMaxRange($0.range)
                        && isOpenEndedCode($0.range, in: source)
            }
        }
        return spans.contains {
            NSIntersectionRange(selection, $0.range).length > 0
        }
    }

    static func isOpenEndedCode(_ range: NSRange, in source: NSString) -> Bool {
        guard range.length > 0 else { return false }
        let firstLine = contentLine(containing: range.location, in: source)
        var markerStart = firstLine.location
        while markerStart < NSMaxRange(firstLine),
              markerStart - firstLine.location < 4,
              source.character(at: markerStart) == 32 {
            markerStart += 1
        }
        if markerStart < NSMaxRange(firstLine) {
            let marker = source.character(at: markerStart)
            let openingLength = repeatedLength(
                of: marker,
                at: markerStart,
                in: source
            )
            if (marker == 96 || marker == 126), openingLength >= 3 {
                return parseFencedBlock(range, in: source) == nil
            }
        }

        let text = source.substring(with: range) as NSString
        let marker = text.character(at: 0)
        guard marker == 96 else { return false }
        let markerLength = repeatedLength(of: marker, at: 0, in: text)
        guard text.length >= markerLength * 2 else { return true }
        let closing = NSRange(
            location: text.length - markerLength,
            length: markerLength
        )
        return text.substring(with: closing)
            != String(repeating: "`", count: markerLength)
    }

    static func isClosingFence(
        line: NSRange,
        marker: unichar,
        minimumLength: Int,
        source: NSString
    ) -> Bool {
        var location = line.location
        while location < NSMaxRange(line),
              location - line.location < 4,
              source.character(at: location) == 32 {
            location += 1
        }
        let markerLength = repeatedLength(
            of: marker,
            at: location,
            in: source
        )
        guard markerLength >= minimumLength else { return false }
        location += markerLength
        while location < NSMaxRange(line),
              isHorizontalWhitespace(source.character(at: location)) {
            location += 1
        }
        return location == NSMaxRange(line)
    }

    static func repeatedLength(
        of character: unichar,
        at location: Int,
        in source: NSString
    ) -> Int {
        var end = location
        while end < source.length, source.character(at: end) == character {
            end += 1
        }
        return end - location
    }

    static func repeatedLengthBackward(
        of character: unichar,
        before location: Int,
        in source: NSString
    ) -> Int {
        var start = location
        while start > 0, source.character(at: start - 1) == character {
            start -= 1
        }
        return location - start
    }

    static func longestRun(of character: unichar, in source: NSString) -> Int {
        var longest = 0
        var location = 0
        while location < source.length {
            guard source.character(at: location) == character else {
                location += 1
                continue
            }
            let length = repeatedLength(of: character, at: location, in: source)
            longest = max(longest, length)
            location += length
        }
        return longest
    }

    static func applying(
        _ edits: [SourceEdit],
        to range: NSRange,
        selection: NSRange,
        source: NSString
    ) -> MarkdownEditingChange {
        let edits = edits.sorted { $0.range.location < $1.range.location }
        let replacement = NSMutableString()
        var location = range.location
        for edit in edits {
            if edit.range.location > location {
                replacement.append(
                    source.substring(
                        with: NSRange(
                            location: location,
                            length: edit.range.location - location
                        )
                    )
                )
            }
            replacement.append(edit.replacement)
            location = NSMaxRange(edit.range)
        }
        if location < NSMaxRange(range) {
            replacement.append(
                source.substring(
                    with: NSRange(
                        location: location,
                        length: NSMaxRange(range) - location
                    )
                )
            )
        }
        let mappedStart = mapped(selection.location, through: edits)
        let mappedEnd = mapped(NSMaxRange(selection), through: edits)
        return MarkdownEditingChange(
            range: range,
            replacement: replacement as String,
            selection: NSRange(
                location: mappedStart,
                length: max(0, mappedEnd - mappedStart)
            )
        )
    }

    static func mapped(_ original: Int, through edits: [SourceEdit]) -> Int {
        var delta = 0
        for edit in edits {
            guard original >= edit.range.location else { break }
            let replacementLength = edit.replacement.utf16.count
            if original <= NSMaxRange(edit.range) {
                return edit.range.location + delta + replacementLength
            }
            delta += replacementLength - edit.range.length
        }
        return original + delta
    }

    static func indentationRemoval(at location: Int, in source: NSString) -> Int {
        guard location < source.length else { return 0 }
        if source.character(at: location) == 9 { return 1 }
        var count = 0
        while count < 2, location + count < source.length,
              source.character(at: location + count) == 32 {
            count += 1
        }
        return count
    }

    static func removingIndentLevel(from indentation: String) -> String {
        if indentation.hasSuffix("\t") {
            return String(indentation.dropLast())
        }
        if indentation.hasSuffix("  ") {
            return String(indentation.dropLast(2))
        }
        if indentation.hasSuffix(" ") {
            return String(indentation.dropLast())
        }
        return indentation
    }

    static func incrementDecimal(_ number: String) -> String {
        var digits = Array(number.utf8)
        var carry: UInt8 = 1
        var index = digits.count
        while index > 0, carry > 0 {
            index -= 1
            let value = digits[index] - 48 + carry
            digits[index] = 48 + value % 10
            carry = value / 10
        }
        if carry > 0 { digits.insert(49, at: 0) }
        return String(decoding: digits, as: UTF8.self)
    }

    static func transformLines(
        in text: String,
        transform: (String) -> String
    ) -> String {
        let source = text as NSString
        var result = ""
        var start = 0
        var location = 0
        while location < source.length {
            guard isNewline(source.character(at: location)) else {
                location += 1
                continue
            }
            result += transform(
                source.substring(
                    with: NSRange(location: start, length: location - start)
                )
            )
            if source.character(at: location) == 13,
               location + 1 < source.length,
               source.character(at: location + 1) == 10 {
                result += "\r\n"
                location += 2
            } else {
                result += source.substring(
                    with: NSRange(location: location, length: 1)
                )
                location += 1
            }
            start = location
        }
        result += transform(
            source.substring(
                with: NSRange(location: start, length: source.length - start)
            )
        )
        return result
    }

    static func containsLineBreak(_ text: String) -> Bool {
        text.utf16.contains(10) || text.utf16.contains(13)
    }

    static func isEscaped(_ location: Int, in source: NSString) -> Bool {
        var precedingBackslashes = 0
        var cursor = location
        while cursor > 0, source.character(at: cursor - 1) == 92 {
            precedingBackslashes += 1
            cursor -= 1
        }
        return precedingBackslashes % 2 == 1
    }

    static func isHorizontalWhitespace(_ character: unichar) -> Bool {
        character == 32 || character == 9
    }

    static func isDigit(_ character: unichar) -> Bool {
        character >= 48 && character <= 57
    }

    static func isNewline(_ character: unichar) -> Bool {
        character == 10 || character == 13
    }
}

extension MarkdownEditingRules {
    /// Escapes brackets so the label stays one, but keeps images such as
    /// `![](tram.jpg)` as they are, since a link may show an image.
    /// `definitions` are the note's, for images like `![map][image]`.
    static func escapedLinkLabel(_ label: String,
                                 definitions: [NotebookLinkOccurrence] = []) -> String {
        let source = label as NSString
        let embeds = NotebookLinkParser.parse(label, allowFrontmatter: false, readsBlocks: false,
                                              definitions: definitions).filter(\.isEmbed).map(\.range)
            // An image may hold another one; the outer one stays whole.
            .reduce(into: [NSRange]()) { outer, range in
                if outer.last.map({ range.location >= NSMaxRange($0) }) ?? true { outer.append(range) }
            }
        var result = ""
        var location = 0
        for embed in embeds + [NSRange(location: source.length, length: 0)] {
            for character in source.substring(with: NSRange(
                location: location, length: embed.location - location)) {
                if character == "\\" || character == "[" || character == "]" {
                    result.append("\\")
                }
                result.append(character)
            }
            result += source.substring(with: embed)
            location = NSMaxRange(embed)
        }
        return result
    }
}
