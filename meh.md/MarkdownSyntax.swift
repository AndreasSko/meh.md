import Foundation
import NoteCore

enum MarkdownStyleRole: Equatable {
    case heading(level: Int)
    case strong
    case emphasis
    case highlight
    case strikethrough
    case code
    /// A backtick run with no closing run on its line, up to the line end.
    /// It is literal text, as in CommonMark; the editor shows it as code
    /// only on the line being edited, where the closing run may follow.
    case unclosedCode
    /// The backtick run that opens or closes an inline code span. Live
    /// Preview hides it; the span's `.code` ranges cover it too.
    case codeMarker
    case link
    case listMarker
    case taskMarker(checked: Bool)
    case blockquote
    case blockquoteMarker
    /// A horizontal rule or a heading underline: one line of `---` or `===`.
    case rule
    /// The backslash before an escaped punctuation character.
    case escape
}

struct MarkdownStyleSpan: Equatable {
    let range: NSRange
    let role: MarkdownStyleRole
}

struct MarkdownFontTraits: OptionSet, Equatable {
    let rawValue: Int

    static let bold = MarkdownFontTraits(rawValue: 1 << 0)
    static let italic = MarkdownFontTraits(rawValue: 1 << 1)
    static let monospaced = MarkdownFontTraits(rawValue: 1 << 2)
}

struct MarkdownFontRun: Equatable {
    let range: NSRange
    let traits: MarkdownFontTraits
    let headingLevel: Int?
}

enum MarkdownParagraphKind: Hashable {
    case heading(level: Int)
    case list
    case indented
    case blockquote
    case codeBlock
}

struct MarkdownParagraphRun: Equatable {
    let range: NSRange
    let kind: MarkdownParagraphKind
    let contentColumn: Int
    /// A lazy quote line has no prefix of its own. It borrows the prefix of
    /// the quote line it continues, which then starts before `range`.
    let contentPrefixRange: NSRange

    var isLazyQuote: Bool {
        kind == .blockquote && contentPrefixRange.location < range.location
    }
}

enum MarkdownTableAlignment: Equatable {
    case left
    case center
    case right
}

struct MarkdownTableRow: Equatable {
    let range: NSRange
    /// Trimmed UTF-16 ranges into the original Markdown source.
    let cells: [NSRange]
}

struct MarkdownTable: Equatable {
    let range: NSRange
    let header: MarkdownTableRow
    let delimiterRange: NSRange
    let rows: [MarkdownTableRow]
    let alignments: [MarkdownTableAlignment]
}

struct MarkdownSyntaxResult: Equatable {
    let spans: [MarkdownStyleSpan]
    let fontRuns: [MarkdownFontRun]
    let paragraphRuns: [MarkdownParagraphRun]
    // Line boundaries with no open emphasis or fenced-code context. Unlike
    // visible spans, these account for unmatched delimiters as well.
    let restartOffsets: [Int]
    let canRestartAtEnd: Bool
    /// The link parser's block context at each restart offset, so a
    /// partial parse can resume inside a list.
    var restartContexts: [NotebookLinkParser.BlockContext] = []
    var tables: [MarkdownTable] = []
    var linkContextRanges: [NSRange] = []
    /// The link reference definitions. A reference anywhere in the note
    /// depends on them, so an edit that changes their labels parses it all.
    var definitions: [NotebookLinkOccurrence] = []
}

struct MarkdownSyntaxIncrementalResult: Equatable {
    let result: MarkdownSyntaxResult
    let invalidatedRange: NSRange
}

enum MarkdownSyntax {
    /// `timeSums` leaves out underline headings, so the time calculator can
    /// read `=` lines as sums and a `---` separator doesn't end a sum.
    /// `definitions` are the note's link reference definitions outside
    /// `text`, in its coordinates.
    static func parse(
        _ text: String, isDocumentStart: Bool = true, timeSums: Bool = false,
        blockContext: NotebookLinkParser.BlockContext = .init(),
        definitions: [NotebookLinkOccurrence] = []
    ) -> MarkdownSyntaxResult {
        let units = Array(text.utf16)
        let source = contiguousSource(units)
        let lines = lineRanges(in: units)
        let linkContext = NotebookLinkParser.incrementalContext(
            in: text, allowFrontmatter: isDocumentStart, context: blockContext
        )
        let fences = fencedCodeRanges(in: source, lines: lines, roles: linkContext.lineRoles)
        let fenced = fences.ranges
        // A definition's title is text, as for the link parser.
        let (inline, unclosed, codeMarkers) = inlineCodeRanges(
            in: source,
            excluding: (fenced + linkContext.definitions.map(\.range))
                .sorted { $0.location < $1.location },
            roles: linkContext.lineRoles
        )
        let codeRanges = (fenced + inline).sorted { left, right in
            if left.location == right.location {
                return left.length > right.length
            }
            return left.location < right.location
        }
        var spans = codeRanges.map {
            MarkdownStyleSpan(range: $0, role: .code)
        } + unclosed.map { MarkdownStyleSpan(range: $0, role: .unclosedCode) }
            + codeMarkers.map { MarkdownStyleSpan(range: $0, role: .codeMarker) }

        // A pipe line that continues a quote's paragraph is not a table.
        let lazyQuoteLines = Set(linkContext.lineRoles.lazy
            .filter { $0.role.isLazy && $0.role.quotes > 0 }.map(\.offset))
        let tables = tableRanges(
            in: source, lines: lines, fenced: fenced, lazyQuoteLines: lazyQuoteLines
        )
        let tableLines = tables.flatMap { table in
            [table.header.range, table.delimiterRange] + table.rows.map(\.range)
        }
        var paragraphRuns = codeBlockParagraphs(
            in: fences.blocks,
            lines: lines,
            source: source
        )
        let rules = appendRuleSpans(
            in: source, lines: lines, fenced: fenced, tableLines: tableLines,
            context: linkContext.ranges, definitions: linkContext.definitions,
            timeSums: timeSums, spans: &spans
        )
        let containerHeadings = appendLineSpans(
            in: source,
            lines: lines,
            excluding: codeRanges,
            blockCode: fenced,
            tableLines: tableLines,
            ruleLines: rules.lines,
            roles: linkContext.lineRoles,
            timeSums: timeSums,
            spans: &spans,
            paragraphRuns: &paragraphRuns
        )
        let links = appendLinkSpans(in: source, excluding: codeRanges, spans: &spans,
                                    blocks: linkContext,
                                    definitions: linkContext.definitions + definitions)
        // A definition stays as written: no escapes or paired markers.
        let definitionRanges = linkContext.definitions.map(\.range)
        let plainRanges = (codeRanges + definitionRanges).sorted { $0.location < $1.location }
        appendEscapeSpans(
            in: source,
            excluding: [codeRanges, linkContext.ranges, links.addresses, definitionRanges],
            spans: &spans
        )
        let emphasis = appendEmphasisSpans(
            in: source,
            units: units,
            excluding: codeRanges,
            links: links.emphasisLinks,
            blockBoundaries: emphasisBlockBoundaries(
                in: source, lines: lines, spans: spans, fenced: fenced,
                tableLines: tableLines, roles: linkContext.lineRoles,
                headings: containerHeadings
            ),
            spans: &spans
        )
        appendPairedSpans(
            in: source,
            units: units,
            marker: ASCII.equals,
            role: .highlight,
            excluding: plainRanges,
            spans: &spans
        )
        appendPairedSpans(
            in: source,
            units: units,
            marker: ASCII.tilde,
            role: .strikethrough,
            excluding: plainRanges,
            spans: &spans
        )
        // Parse inline syntax independently in each source cell. Global
        // matches can otherwise cross a pipe or style the delimiter row.
        spans.removeAll { span in
            tableLines.contains { overlaps(span.range, $0) }
        }
        let cellLabels = NotebookLinkParser.Labels(
            tables.isEmpty ? [] : linkContext.definitions + definitions)
        for table in tables {
            for row in [table.header] + table.rows {
                for cell in row.cells where cell.length > 0 {
                    let local = inlineSpans(in: source.substring(with: cell), labels: cellLabels)
                    spans.append(contentsOf: local.map { span in
                        MarkdownStyleSpan(
                            range: offset(span.range, by: cell.location),
                            role: span.role
                        )
                    })
                }
            }
        }
        spans.sort { left, right in
            if left.range.location == right.range.location {
                return left.range.length > right.range.length
            }
            return left.range.location < right.range.location
        }
        let pendingCode = linesAfterOpenBacktick(
            in: source, lines: lines, roles: linkContext.lineRoles,
            inline: (inline + unclosed).sorted { $0.location < $1.location }
        )
        let canRestartAtEnd = emphasis.atEnd && !fences.hasOpenFence
            && !linkContext.codeSpans.contains { NSMaxRange($0) == source.length }
            && linkContext.definitionBlocks.last.map { NSMaxRange($0) != source.length } ?? true
            && !linkContext.hasOpenComment && !pendingCode.atEnd
            && linkContext.lineContexts.last?.context.isInQuoteParagraph != true
        // Text above an underline belongs to its heading, so an incremental
        // parse must not restart inside one or at its first line.
        let setextHeadings = (rules.headings + containerHeadings).sorted { $0.location < $1.location }
        var setextIndex = setextHeadings.startIndex
        // The farthest end of the link parser's code spans that start
        // before the offset; the offsets come in order.
        var codeSpanIndex = 0
        var codeSpanEnd = -1
        // The first definition block that doesn't end before the offset.
        var definitionIndex = 0
        var restartOffsets = emphasis.offsets.filter { offset in
            let blocks = linkContext.definitionBlocks
            while definitionIndex < blocks.count, NSMaxRange(blocks[definitionIndex]) < offset {
                definitionIndex += 1
            }
            while codeSpanIndex < linkContext.codeSpans.count,
                  linkContext.codeSpans[codeSpanIndex].location < offset {
                codeSpanEnd = max(codeSpanEnd, NSMaxRange(linkContext.codeSpans[codeSpanIndex]))
                codeSpanIndex += 1
            }
            if pendingCode.lines.contains(offset)
                || pendingCode.atEnd && offset == source.length { return false }
            while setextIndex < setextHeadings.endIndex,
                  NSMaxRange(setextHeadings[setextIndex]) <= offset {
                setextIndex += 1
            }
            if setextIndex < setextHeadings.endIndex,
               setextHeadings[setextIndex].location <= offset {
                return false
            }
            return !(linkContext.hasOpenComment && offset == source.length)
                && !linkContext.ranges.contains { $0.location < offset && offset < NSMaxRange($0) }
                // The link parser can read backticks around a comment
                // differently from the styling, so its own code spans count.
                && offset > codeSpanEnd
                // Nor where an edit could change how far a definition goes.
                && !(definitionIndex < blocks.count && blocks[definitionIndex].location < offset)
        }
        if canRestartAtEnd, restartOffsets.last != source.length {
            restartOffsets.append(source.length)
        }
        // Restart offsets follow line feeds, so each one starts a line.
        // A line inside a fence can't restart: an edit there can move where
        // the fence ends, which the code before it would not see. Nor can a
        // line that may continue a quote: as a lazy line it borrows the
        // quote's prefix from the line above.
        var line = 0
        var restartContexts: [NotebookLinkParser.BlockContext] = []
        restartOffsets = restartOffsets.filter { offset in
            while linkContext.lineContexts[line].offset < offset { line += 1 }
            let context = linkContext.lineContexts[line].context
            guard !context.isInFence, !context.isInQuoteParagraph else { return false }
            restartContexts.append(context)
            return true
        }
        var result = MarkdownSyntaxResult(
            spans: spans,
            fontRuns: fontRuns(for: spans),
            paragraphRuns: paragraphRuns,
            restartOffsets: restartOffsets,
            canRestartAtEnd: canRestartAtEnd
        )
        result.tables = tables
        result.linkContextRanges = linkContext.ranges
        result.restartContexts = restartContexts
        result.definitions = linkContext.definitions
        return result
    }

    /// The link parser lets a code span run on until a blank line, and the
    /// styling lets one run on while lines continue its paragraph, which a
    /// list item or quote can end sooner. A line after a backtick run that
    /// is open by either rule can't restart, since a backtick typed below
    /// could close that span. Only lines with an inline code range can open
    /// one, which keeps notes without backticks from scanning every character.
    private static func linesAfterOpenBacktick(
        in source: NSString, lines: [NSRange],
        roles: [(offset: Int, role: NotebookLinkParser.BlockLineRole)], inline: [NSRange]
    ) -> (lines: Set<Int>, atEnd: Bool) {
        var result = Set<Int>()
        // The length of an unclosed backtick run, which a run of the same
        // length closes on a later line: up to a blank line for the link
        // parser, within the paragraph for the styling.
        var linkOpener: Int?
        var styleOpener: Int?
        var nextInline = inline.startIndex
        var nextRole = roles.startIndex
        for line in lines {
            while nextInline < inline.endIndex, inline[nextInline].location < line.location {
                nextInline += 1
            }
            while nextRole < roles.endIndex, roles[nextRole].offset < line.location {
                nextRole += 1
            }
            let role = nextRole < roles.endIndex && roles[nextRole].offset == line.location
                ? roles[nextRole].role : nil
            let hasInline = nextInline < inline.endIndex
                && inline[nextInline].location < NSMaxRange(line)
            guard linkOpener != nil || styleOpener != nil || hasInline else { continue }
            // Text here could close the run, even on a blank line or one an
            // edit could join to the paragraph above.
            if linkOpener != nil || styleOpener != nil { result.insert(line.location) }
            let end = contentEnd(for: line, in: source)
            if role?.isCode == true
                || skipHorizontalWhitespace(from: line.location, before: end, in: source) == end {
                linkOpener = nil
                styleOpener = nil
                continue
            }
            if role?.continuesParagraph != true { styleOpener = nil }
            var location = line.location
            while location < end {
                guard source.character(at: location) == ASCII.backtick else {
                    location += 1
                    continue
                }
                let run = repeatedLength(of: ASCII.backtick, at: location, in: source)
                // An escaped backtick is literal; the rest of its run can open.
                let opening = isEscaped(location, in: source) ? run - 1 : run
                for index in 0..<2 {
                    let opener = index == 0 ? linkOpener : styleOpener
                    let next: Int?
                    if let opener {
                        next = run == opener ? nil : opener
                    } else {
                        next = opening > 0 ? opening : nil
                    }
                    if index == 0 { linkOpener = next } else { styleOpener = next }
                }
                location += run
            }
        }
        return (result, linkOpener != nil || styleOpener != nil)
    }

    private static func contiguousSource(_ units: [UInt16]) -> NSString {
        // Full parsing repeatedly indexes UTF-16 offsets. A Swift-bridged
        // NSString can traverse Unicode storage for those accesses; copy the
        // literal code units once into Foundation's contiguous representation.
        return units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return NSString(string: "") }
            return NSString(characters: base, length: buffer.count)
        }
    }

    private static func inlineSpans(
        in text: String, labels: NotebookLinkParser.Labels = .init([])
    ) -> [MarkdownStyleSpan] {
        let units = Array(text.utf16)
        let source = contiguousSource(units)
        let (code, unclosed, markers) = inlineCodeRanges(in: source, excluding: [])
        var spans = code.map { MarkdownStyleSpan(range: $0, role: .code) }
            + unclosed.map { MarkdownStyleSpan(range: $0, role: .unclosedCode) }
            + markers.map { MarkdownStyleSpan(range: $0, role: .codeMarker) }
        let links = appendLinkSpans(in: source, excluding: code, spans: &spans,
                                    allowFrontmatter: false, readsBlocks: false,
                                    labels: labels)
        _ = appendEmphasisSpans(
            in: source, units: units, excluding: code,
            links: links.emphasisLinks, blockBoundaries: [],
            spans: &spans
        )
        appendPairedSpans(
            in: source, units: units, marker: ASCII.equals, role: .highlight,
            excluding: code, spans: &spans
        )
        appendPairedSpans(
            in: source, units: units, marker: ASCII.tilde, role: .strikethrough,
            excluding: code, spans: &spans
        )
        return spans
    }

    static func spans(in text: String) -> [MarkdownStyleSpan] {
        parse(text).spans
    }

    /// Reparse from a cached neutral line boundary until the outgoing context
    /// is neutral again. Unchanged suffix syntax can then be reused exactly.
    /// Edits use post-edit UTF-16 coordinates, including coalesced edits.
    /// A large region without a safe boundary retains the full-parse fallback.
    static func incrementallyParse(
        _ text: String,
        previousText: String,
        previousResult: MarkdownSyntaxResult,
        editedRange: NSRange,
        changeInLength: Int,
        timeSums: Bool = false
    ) -> MarkdownSyntaxIncrementalResult? {
        let source = text as NSString
        let previousSource = previousText as NSString
        let previousEditedLength = editedRange.length - changeInLength
        guard editedRange.location >= 0,
              editedRange.length >= 0,
              previousEditedLength >= 0,
              previousSource.length + changeInLength == source.length,
              NSMaxRange(editedRange) <= source.length,
              editedRange.location + previousEditedLength
                <= previousSource.length else { return nil }

        let beginsWithFrontmatter = source.substring(
            with: source.lineRange(for: NSRange(location: 0, length: 0))
        ).trimmingCharacters(in: .whitespacesAndNewlines) == "---"
        let previousEditedRange = NSRange(
            location: editedRange.location,
            length: previousEditedLength
        )
        // An unchanged opening rule can become frontmatter when typing a
        // closing delimiter later in the document. That changes earlier links
        // too, so a local splice is not sufficient for this transition.
        let firstLine = previousSource.lineRange(for: NSRange(location: 0, length: 0))
        if previousSource.substring(with: firstLine)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "---",
           previousResult.linkContextRanges.first?.location != 0 {
            let changedLines = [source.substring(with: syntaxLineRange(
                containing: editedRange, in: source)),
                previousSource.substring(with: syntaxLineRange(
                    containing: previousEditedRange, in: previousSource))]
            if changedLines.contains(where: { lines in
                lines.components(separatedBy: .newlines).contains {
                    let value = $0.trimmingCharacters(in: .whitespaces)
                    return value == "---" || value == "..."
                }
            }) { return nil }
        }
        // A new table can form when an edit changes either of two neighboring
        // lines, so inspect the edit and one line on each side in both versions.
        if hasNearbyPipe(around: editedRange, in: source)
            || hasNearbyPipe(around: previousEditedRange, in: previousSource) {
            return nil
        }
        let oldAffected = syntaxLineRange(
            containing: previousEditedRange, in: previousSource
        )
        guard previousResult.restartContexts.count == previousResult.restartOffsets.count
        else { return nil }
        let affectedStart = oldAffected.location
        let affectedEnd = NSMaxRange(oldAffected)
        let startIndex = previousResult.restartOffsets.lastIndex(where: {
            $0 <= affectedStart
        })
        let start = startIndex.map { previousResult.restartOffsets[$0] } ?? 0
        let startContext = startIndex.map { previousResult.restartContexts[$0] } ?? .init()
        let ends = previousResult.restartOffsets.filter {
            $0 >= NSMaxRange(oldAffected) && $0 > start
        }
        // EOF is also a valid stopping point even when delimiters remain open:
        // there is then no unchanged suffix whose interpretation could differ.
        var candidates = ends
        if candidates.last != previousSource.length {
            candidates.append(previousSource.length)
        }
        var replacement: (old: NSRange, new: NSRange, syntax: MarkdownSyntaxResult)?
        var minimumEnd = max(start, affectedEnd)
        for oldEnd in candidates {
            guard oldEnd >= minimumEnd || oldEnd == previousSource.length else {
                continue
            }
            let newEnd = oldEnd + changeInLength
            guard newEnd >= start, newEnd <= source.length else { return nil }
            // Bound speculative work for edits affecting long-range context.
            // A full parse remains the correctness fallback for those cases.
            guard newEnd - start <= 65_536 else { return nil }
            let region = NSRange(location: start, length: newEnd - start)
            let outside = previousResult.definitions.compactMap { definition in
                definition.range.location < start ? offset(definition, by: -start)
                    : definition.range.location >= oldEnd
                    ? offset(definition, by: changeInLength - start) : nil
            }
            let local = parse(source.substring(with: region), isDocumentStart: start == 0,
                              timeSums: timeSums, blockContext: startContext,
                              definitions: outside)
            // A distant fence edit can expose a table within this region.
            // Tables are not spliced into incremental results yet.
            guard local.tables.isEmpty else { return nil }
            // A frontmatter opener is recognized only once its closing line
            // is known. Do not commit a short prefix while a later closing
            // line could still reinterpret it as metadata.
            let unresolvedFrontmatter = start == 0
                && beginsWithFrontmatter
                && local.linkContextRanges.first?.location != 0
            // The unchanged suffix must resume in the same list context.
            if (local.canRestartAtEnd && !unresolvedFrontmatter
                && resumesAlike(local.restartContexts.last, oldEnd, in: previousResult,
                                at: newEnd, source: source))
                || oldEnd == previousSource.length {
                replacement = (
                    NSRange(location: start, length: oldEnd - start),
                    region, local
                )
                break
            }
            // Grow geometrically instead of reparsing every larger prefix.
            minimumEnd = start + max(128, 2 * (oldEnd - start))
        }
        guard let replacement,
              timeSums || !mayChangeUnderlineHeadings(around: replacement.new, in: source)
        else { return nil }
        let previousLine = replacement.old
        let line = replacement.new
        let local = replacement.syntax
        let delta = changeInLength
        let definitions = previousResult.definitions.compactMap { definition in
            definition.range.location < previousLine.location ? definition
                : definition.range.location >= NSMaxRange(previousLine)
                ? offset(definition, by: delta) : nil
        } + local.definitions.map { offset($0, by: line.location) }
        // A reference outside the region can gain or lose its definition.
        func labels(_ definitions: [NotebookLinkOccurrence]) -> Set<String> {
            Set(definitions.compactMap { $0.label.map(NotebookLinkParser.normalizedLabel) })
        }
        guard labels(definitions) == labels(previousResult.definitions) else { return nil }
        // A blank line after a pipe-free body row is a table boundary. Treat
        // touching either edge like overlap so edits can grow or shrink it.
        guard !previousResult.tables.contains(where: { table in
            table.range.location <= NSMaxRange(previousLine)
                && NSMaxRange(table.range) >= previousLine.location
        }) else { return nil }
        let tables = previousResult.tables.map { table in
            table.range.location > NSMaxRange(previousLine)
                ? offset(table, by: delta) : table
        }
        var spans = previousResult.spans.compactMap { span in
            splice(
                span,
                replacing: previousLine,
                delta: delta
            )
        }
        spans.append(contentsOf: local.spans.map {
            MarkdownStyleSpan(
                range: offset($0.range, by: line.location),
                role: $0.role
            )
        })
        spans.sort(by: spanOrdering)

        // Adjacent equal font runs may cross an otherwise neutral boundary.
        // Rebuild from cached spans so clipping never loses their other half.
        let fontRuns = fontRuns(for: spans)

        var paragraphs = previousResult.paragraphRuns.compactMap { paragraph in
            splice(
                paragraph,
                replacing: previousLine,
                delta: delta
            )
        }
        paragraphs.append(contentsOf: local.paragraphRuns.map {
            MarkdownParagraphRun(
                range: offset($0.range, by: line.location),
                kind: $0.kind,
                contentColumn: $0.contentColumn,
                contentPrefixRange: offset(
                    $0.contentPrefixRange,
                    by: line.location
                )
            )
        })
        paragraphs.sort(by: paragraphOrdering)

        var result = MarkdownSyntaxResult(
                spans: spans,
                fontRuns: fontRuns,
                paragraphRuns: paragraphs,
                restartOffsets: previousResult.restartOffsets.filter { $0 < start }
                    + local.restartOffsets.map { $0 + start }
                    + previousResult.restartOffsets.filter {
                        $0 > NSMaxRange(previousLine)
                    }.map { $0 + delta },
                canRestartAtEnd: NSMaxRange(previousLine) == previousSource.length
                    ? local.canRestartAtEnd : previousResult.canRestartAtEnd
            )
        result.restartContexts = zip(previousResult.restartOffsets, previousResult.restartContexts)
            .filter { $0.0 < start }.map(\.1)
            + local.restartContexts
            + zip(previousResult.restartOffsets, previousResult.restartContexts)
                .filter { $0.0 > NSMaxRange(previousLine) }.map(\.1)
        result.tables = tables
        result.linkContextRanges = previousResult.linkContextRanges.compactMap { range in
            if NSIntersectionRange(range, previousLine).length > 0 { return nil }
            return range.location >= NSMaxRange(previousLine) ? offset(range, by: delta) : range
        } + local.linkContextRanges.map { offset($0, by: start) }
        result.linkContextRanges.sort { $0.location < $1.location }
        result.definitions = definitions.sorted { $0.range.location < $1.range.location }
        return MarkdownSyntaxIncrementalResult(
            result: result,
            invalidatedRange: line
        )
    }

    private static func resumesAlike(
        _ context: NotebookLinkParser.BlockContext?, _ oldEnd: Int,
        in previousResult: MarkdownSyntaxResult, at newEnd: Int, source: NSString
    ) -> Bool {
        guard let context, let previous = restartContext(at: oldEnd, in: previousResult)
        else { return false }
        // Lines end only at LF or CR, as for the block pass; NSString
        // would also end one at U+2028 or U+2029.
        var contentsEnd = newEnd
        while contentsEnd < source.length,
              source.character(at: contentsEnd) != ASCII.lineFeed,
              source.character(at: contentsEnd) != ASCII.carriageReturn {
            contentsEnd += 1
        }
        let line = source.substring(with: NSRange(location: newEnd, length: contentsEnd - newEnd))
        return context.resumes(like: previous, before: line)
    }

    private static func restartContext(
        at offset: Int, in result: MarkdownSyntaxResult
    ) -> NotebookLinkParser.BlockContext? {
        var low = 0
        var high = result.restartOffsets.count
        while low < high {
            let middle = (low + high) / 2
            if result.restartOffsets[middle] < offset { low = middle + 1 } else { high = middle }
        }
        guard low < result.restartOffsets.count, result.restartOffsets[low] == offset else { return nil }
        return result.restartContexts[low]
    }

    /// An underline heading reaches across lines: a reparsed region next to
    /// text that ends in an underline could change how that text reads.
    private static func mayChangeUnderlineHeadings(
        around region: NSRange, in source: NSString
    ) -> Bool {
        func isBlankLine(containing location: Int) -> Bool {
            let line = syntaxLineRange(
                containing: NSRange(location: location, length: 0), in: source
            )
            let end = contentEndOfLine(containing: line.location, in: source)
            return skipHorizontalWhitespace(from: line.location, before: end, in: source) == end
        }
        if region.location > 0, !isBlankLine(containing: region.location - 1),
           MarkdownSetextHeadings.paragraphReachesUnderline(
               from: region.location, in: source
           ) {
            return true
        }
        // The region's last line decides whether the text below continues a
        // paragraph or a list, even when it is blank.
        let end = NSMaxRange(region)
        return end < source.length
            && MarkdownSetextHeadings.paragraphReachesUnderline(from: end, in: source)
    }

    /// Matches ``lineRanges(in:)`` exactly. `NSString.lineRange(for:)` also
    /// recognizes Unicode separators that this Markdown parser treats as
    /// ordinary content, so it cannot define the incremental boundary.
    private static func syntaxLineRange(
        containing range: NSRange,
        in source: NSString
    ) -> NSRange {
        var start = range.location
        while start > 0, source.character(at: start - 1) != ASCII.lineFeed {
            start -= 1
        }
        var end = NSMaxRange(range)
        while end < source.length,
              source.character(at: end) != ASCII.lineFeed {
            end += 1
        }
        if end < source.length { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func hasNearbyPipe(
        around range: NSRange,
        in source: NSString
    ) -> Bool {
        let affected = syntaxLineRange(containing: range, in: source)
        var start = affected.location
        var end = NSMaxRange(affected)
        if start > 0 {
            start = syntaxLineRange(
                containing: NSRange(location: start - 1, length: 0),
                in: source
            ).location
        }
        if end < source.length {
            end = NSMaxRange(syntaxLineRange(
                containing: NSRange(location: end, length: 0),
                in: source
            ))
        }
        return source.substring(with: NSRange(
            location: start, length: end - start
        )).contains("|")
    }

    private static func overlaps(_ left: NSRange, _ right: NSRange) -> Bool {
        left.location < NSMaxRange(right)
            && right.location < NSMaxRange(left)
    }

    private static func offset(_ range: NSRange, by delta: Int) -> NSRange {
        NSRange(location: range.location + delta, length: range.length)
    }

    private static func offset(
        _ row: MarkdownTableRow,
        by delta: Int
    ) -> MarkdownTableRow {
        MarkdownTableRow(
            range: offset(row.range, by: delta),
            cells: row.cells.map { offset($0, by: delta) }
        )
    }

    private static func offset(
        _ link: NotebookLinkOccurrence, by delta: Int
    ) -> NotebookLinkOccurrence {
        NotebookLinkOccurrence(
            range: offset(link.range, by: delta),
            destinationRange: offset(link.destinationRange, by: delta),
            destination: link.destination, label: link.label, kind: link.kind,
            isEmbed: link.isEmbed, isComplete: link.isComplete, form: link.form)
    }

    private static func offset(
        _ table: MarkdownTable,
        by delta: Int
    ) -> MarkdownTable {
        MarkdownTable(
            range: offset(table.range, by: delta),
            header: offset(table.header, by: delta),
            delimiterRange: offset(table.delimiterRange, by: delta),
            rows: table.rows.map { offset($0, by: delta) },
            alignments: table.alignments
        )
    }

    private static func splice(
        _ span: MarkdownStyleSpan,
        replacing replacedRange: NSRange,
        delta: Int
    ) -> MarkdownStyleSpan? {
        guard !overlaps(span.range, replacedRange) else { return nil }
        guard span.range.location >= NSMaxRange(replacedRange) else {
            return span
        }
        return MarkdownStyleSpan(
            range: offset(span.range, by: delta),
            role: span.role
        )
    }

    private static func splice(
        _ paragraph: MarkdownParagraphRun,
        replacing replacedRange: NSRange,
        delta: Int
    ) -> MarkdownParagraphRun? {
        guard !overlaps(paragraph.range, replacedRange) else { return nil }
        guard paragraph.range.location >= NSMaxRange(replacedRange) else {
            return paragraph
        }
        return MarkdownParagraphRun(
            range: offset(paragraph.range, by: delta),
            kind: paragraph.kind,
            contentColumn: paragraph.contentColumn,
            contentPrefixRange: offset(paragraph.contentPrefixRange, by: delta)
        )
    }

    private static func spanOrdering(
        _ left: MarkdownStyleSpan,
        _ right: MarkdownStyleSpan
    ) -> Bool {
        if left.range.location == right.range.location {
            return left.range.length > right.range.length
        }
        return left.range.location < right.range.location
    }

    private static func paragraphOrdering(
        _ left: MarkdownParagraphRun,
        _ right: MarkdownParagraphRun
    ) -> Bool {
        let leftIsCode = left.kind == .codeBlock
        let rightIsCode = right.kind == .codeBlock
        if leftIsCode != rightIsCode { return leftIsCode }
        return left.range.location < right.range.location
    }

    /// Fenced code as the link parser's block context reads it, so both
    /// agree on fences in list items and quotes. A fence outside quotes
    /// covers whole lines, `blocks` lists those. Inside a quote, each line's
    /// code starts after its `>` markers.
    private static func fencedCodeRanges(
        in source: NSString,
        lines: [NSRange],
        roles: [(offset: Int, role: NotebookLinkParser.BlockLineRole)]
    ) -> (ranges: [NSRange], blocks: [NSRange], hasOpenFence: Bool) {
        var ranges: [NSRange] = []
        var blocks: [NSRange] = []
        var openStart: Int?
        var lastEnd = 0
        func close() {
            guard let start = openStart else { return }
            let range = NSRange(location: start, length: lastEnd - start)
            ranges.append(range)
            blocks.append(range)
            openStart = nil
        }
        var roleIndex = roles.startIndex
        for line in lines {
            while roleIndex < roles.endIndex, roles[roleIndex].offset < line.location {
                roleIndex += 1
            }
            let role = roleIndex < roles.endIndex && roles[roleIndex].offset == line.location
                ? roles[roleIndex].role : NotebookLinkParser.BlockLineRole()
            if role.kind == .openingFence || !role.isFenced { close() }
            guard role.isFenced else { continue }
            if role.quotes > 0 {
                var start = min(line.location + role.contentOffset, NSMaxRange(line))
                let end = contentEnd(for: line, in: source)
                // A fence that opens a quote, as in `- > ```, starts after
                // markers that `contentOffset` doesn't cover.
                if role.kind == .openingFence {
                    while start < end, source.character(at: start) != ASCII.backtick,
                          source.character(at: start) != ASCII.tilde {
                        start += 1
                    }
                }
                if end > start { ranges.append(NSRange(location: start, length: end - start)) }
                continue
            }
            if openStart == nil { openStart = line.location }
            lastEnd = NSMaxRange(line)
            if role.kind == .closingFence { close() }
        }
        let hasOpenFence = openStart != nil
            || roles.last.map { $0.role.isFenced && $0.role.kind != .closingFence } ?? false
        if openStart != nil { lastEnd = source.length }
        close()
        return (ranges, blocks, hasOpenFence)
    }

    /// Code spans pair backtick runs of the same length. A span can go on
    /// to the next lines of its paragraph, which `roles` tells; without
    /// roles it stays on one line. A span over several lines is split into
    /// one range per line, after each line's container markers. `markers`
    /// holds each span's opening and closing run, since the pieces of a
    /// span over several lines don't show where it starts or ends.
    private static func inlineCodeRanges(
        in source: NSString,
        excluding excluded: [NSRange],
        roles: [(offset: Int, role: NotebookLinkParser.BlockLineRole)] = []
    ) -> (closed: [NSRange], unclosed: [NSRange], markers: [NSRange]) {
        var ranges: [NSRange] = []
        var unclosed: [NSRange] = []
        var markers: [NSRange] = []
        func continuation(after end: Int) -> NSRange? {
            guard !roles.isEmpty, end < source.length else { return nil }
            var next = end + 1
            if source.character(at: end) == ASCII.carriageReturn,
               next < source.length, source.character(at: next) == ASCII.lineFeed {
                next += 1
            }
            var low = 0
            var high = roles.count
            while low < high {
                let middle = (low + high) / 2
                if roles[middle].offset < next { low = middle + 1 } else { high = middle }
            }
            guard low < roles.count, roles[low].offset == next,
                  roles[low].role.continuesParagraph, !roles[low].role.isCode else { return nil }
            let contentEnd = contentEndOfLine(containing: next, in: source)
            let start = skipHorizontalWhitespace(
                from: min(next + roles[low].role.contentOffset, contentEnd),
                before: contentEnd, in: source
            )
            return NSRange(location: start, length: contentEnd - start)
        }
        // The pieces of the paragraph around the current opener and the
        // start of each backtick run in them by length. Each paragraph is
        // read once, however many runs in it look for a closing run.
        var pieces: [NSRange] = []
        var runs: [Int: [Int]] = [:]
        func pieceIndex(containing location: Int) -> Int? {
            var low = 0
            var high = pieces.count
            while low < high {
                let middle = (low + high) / 2
                if NSMaxRange(pieces[middle]) <= location { low = middle + 1 } else { high = middle }
            }
            return low < pieces.count && pieces[low].location <= location ? low : nil
        }
        func readParagraph(from start: Int) {
            pieces = []
            runs = [:]
            let end = contentEndOfLine(containing: start, in: source)
            var piece: NSRange? = NSRange(location: start, length: end - start)
            while let current = piece {
                pieces.append(current)
                var location = current.location
                while location < NSMaxRange(current) {
                    guard source.character(at: location) == ASCII.backtick else {
                        location += 1
                        continue
                    }
                    let length = min(
                        repeatedLength(of: ASCII.backtick, at: location, in: source),
                        NSMaxRange(current) - location
                    )
                    runs[length, default: []].append(location)
                    location += length
                }
                piece = continuation(after: NSMaxRange(current))
            }
        }
        var location = 0
        while location < source.length {
            if let range = containingRange(location, in: excluded) {
                location = NSMaxRange(range)
                continue
            }
            guard source.character(at: location) == ASCII.backtick,
                  !isEscaped(location, in: source) else {
                location += 1
                continue
            }
            let markerLength = repeatedLength(of: ASCII.backtick, at: location, in: source)
            if pieceIndex(containing: location) == nil { readParagraph(from: location) }
            guard let first = pieceIndex(containing: location) else {
                location += markerLength
                continue
            }
            // The first run of the same length after this one closes it.
            let candidates = runs[markerLength] ?? []
            var low = 0
            var high = candidates.count
            while low < high {
                let middle = (low + high) / 2
                if candidates[middle] < location + markerLength {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            guard low < candidates.count,
                  let last = pieceIndex(containing: candidates[low]) else {
                // A later run can still close; the first one covers the line.
                let lineEnd = NSMaxRange(pieces[first])
                if unclosed.last.map({ NSMaxRange($0) != lineEnd }) ?? true {
                    unclosed.append(NSRange(location: location, length: lineEnd - location))
                }
                location += markerLength
                continue
            }
            let end = candidates[low] + markerLength
            var pieceStart = location
            for index in first..<last {
                ranges.append(NSRange(
                    location: pieceStart, length: NSMaxRange(pieces[index]) - pieceStart
                ))
                pieceStart = pieces[index + 1].location
            }
            ranges.append(NSRange(location: pieceStart, length: end - pieceStart))
            markers.append(NSRange(location: location, length: markerLength))
            markers.append(NSRange(location: candidates[low], length: markerLength))
            location = end
        }
        return (ranges, unclosed, markers)
    }

    private static func appendLineSpans(
        in source: NSString,
        lines: [NSRange],
        excluding codeRanges: [NSRange],
        blockCode: [NSRange],
        tableLines: [NSRange],
        ruleLines: [Int: MarkdownParagraphRun?],
        roles: [(offset: Int, role: NotebookLinkParser.BlockLineRole)] = [],
        timeSums: Bool = false,
        spans: inout [MarkdownStyleSpan],
        paragraphRuns: inout [MarkdownParagraphRun]
    ) -> [NSRange] {
        var roleIndex = roles.startIndex
        // The prefix and content column of the quote line just above.
        var quote: (prefix: NSRange, column: Int)?
        // The text of the open paragraph's lines, after their containers'
        // markers, which an underline turns into a heading.
        var paragraph: [(line: NSRange, content: NSRange)] = []
        var headings: [NSRange] = []
        for line in lines {
            while roleIndex < roles.endIndex, roles[roleIndex].offset < line.location {
                roleIndex += 1
            }
            let role = roleIndex < roles.endIndex && roles[roleIndex].offset == line.location
                ? roles[roleIndex].role : nil
            let lazyQuotes = role?.isLazy == true ? role?.quotes ?? 0 : 0
            let quoteAbove = quote
            quote = nil
            // Top-level underline headings are found with the rules; these
            // are the ones inside lists and quotes.
            let underline = timeSums ? nil : role?.underline
            if let level = underline, let first = paragraph.first {
                for part in paragraph {
                    spans.append(MarkdownStyleSpan(range: part.content, role: .heading(level: level)))
                }
                headings.append(NSRange(
                    location: first.line.location, length: NSMaxRange(line) - first.line.location
                ))
            }
            if role?.continuesParagraph != true { paragraph = [] }
            if let run = ruleLines[line.location] {
                if let run { paragraphRuns.append(run) }
                continue
            }
            if tableLines.contains(where: { $0.location == line.location }) {
                continue
            }
            let contentEnd = contentEnd(for: line, in: source)
            // A line inside a code block keeps its text as is. An inline
            // code span that goes on from the line above doesn't, so the
            // line still reads its quote markers and heading.
            guard !isContained(line.location, in: blockCode) else {
                continue
            }
            var location = skipHorizontalWhitespace(
                from: line.location,
                before: contentEnd,
                in: source
            )
            guard location < contentEnd else { continue }
            let initialContentLocation = location
            let directIndentColumn = visualColumn(
                from: line.location,
                to: location,
                in: source
            )

            var listContentStart: Int?
            var quoteMarkers: [NSRange] = []
            // A list marker on a line that continues a paragraph is text.
            // A lazy quote line still reads its own list markers, so a list can
            // follow a quote without a blank line.
            let readsListMarkers = role.map { !$0.continuesParagraph || $0.isLazy } ?? true
            while location < contentEnd {
                // Code in a quote starts after its `>`; the rest is literal.
                if !quoteMarkers.isEmpty, isContained(location, in: codeRanges) { break }
                // A divider inside a container, as in `- * * *`, is a rule.
                // The block pass decides, since the container's indentation
                // can make it code instead.
                if role?.isRule == true,
                   MarkdownSetextHeadings.isThematicBreak(
                       NSRange(location: location, length: contentEnd - location), in: source
                   ) {
                    var end = contentEnd
                    while end > location, isHorizontalWhitespace(source.character(at: end - 1)) {
                        end -= 1
                    }
                    spans.append(MarkdownStyleSpan(
                        range: NSRange(location: location, length: end - location), role: .rule
                    ))
                    break
                }
                if readsListMarkers,
                   let marker = listMarker(
                       at: location,
                       lineEnd: contentEnd,
                       in: source
                   ) {
                    spans.append(
                        MarkdownStyleSpan(range: marker, role: .listMarker)
                    )
                    location = skipHorizontalWhitespace(
                        from: NSMaxRange(marker),
                        before: contentEnd,
                        in: source
                    )
                    listContentStart = location
                    if location + 3 <= contentEnd,
                       source.character(at: location) == 91,
                       source.character(at: location + 2) == 93,
                       (location + 3 == contentEnd
                           || isWhitespace(source.character(at: location + 3))) {
                        let state = source.character(at: location + 1)
                        if state == 32 || state == 120 || state == 88 {
                            spans.append(MarkdownStyleSpan(
                                range: NSRange(location: location, length: 3),
                                role: .taskMarker(checked: state != 32)
                            ))
                            location = skipHorizontalWhitespace(
                                from: location + 3,
                                before: contentEnd,
                                in: source
                            )
                            listContentStart = location
                        }
                    }
                    continue
                }
                guard source.character(at: location) == ASCII.greaterThan,
                      !isEscaped(location, in: source) else { break }
                quoteMarkers.append(
                    NSRange(location: location, length: 1)
                )
                location = skipHorizontalWhitespace(
                    from: location + 1,
                    before: contentEnd,
                    in: source
                )
            }
            // The marker loop already styled a divider such as `> ---`.
            if underline != nil, location < contentEnd,
               spans.last.map({ $0.role != .rule || !NSLocationInRange($0.range.location, line) })
                ?? true {
                var end = contentEnd
                while end > location, isHorizontalWhitespace(source.character(at: end - 1)) {
                    end -= 1
                }
                spans.append(MarkdownStyleSpan(
                    range: NSRange(location: location, length: end - location), role: .rule
                ))
            } else if underline == nil, location < contentEnd {
                paragraph.append((line, NSRange(location: location, length: contentEnd - location)))
            }

            let paragraphRange = paragraphRange(for: line, in: source)
            var hasParagraphRole = false
            if !quoteMarkers.isEmpty {
                spans.append(
                    MarkdownStyleSpan(
                        range: NSRange(
                            location: line.location,
                            length: contentEnd - line.location
                        ),
                        role: .blockquote
                    )
                )
                for marker in quoteMarkers {
                    spans.append(
                        MarkdownStyleSpan(
                            range: marker,
                            role: .blockquoteMarker
                        )
                    )
                }
                // A lazy line with fewer `>` than its quotes keeps the
                // inner quote's alignment.
                let run = if quoteMarkers.count < lazyQuotes, let quoteAbove {
                    MarkdownParagraphRun(
                        range: paragraphRange, kind: .blockquote,
                        contentColumn: quoteAbove.column, contentPrefixRange: quoteAbove.prefix
                    )
                } else {
                    MarkdownParagraphRun(
                        range: paragraphRange,
                        kind: .blockquote,
                        contentColumn: visualColumn(
                            from: line.location,
                            to: location,
                            in: source
                        ),
                        contentPrefixRange: NSRange(
                            location: line.location,
                            length: location - line.location
                        )
                    )
                }
                paragraphRuns.append(run)
                quote = (run.contentPrefixRange, run.contentColumn)
                hasParagraphRole = true
            } else if listContentStart == nil, lazyQuotes > 0, let quoteAbove {
                // A lazy line continues the quote above it without a `>`
                // and lines up with its text.
                spans.append(MarkdownStyleSpan(
                    range: NSRange(location: line.location, length: contentEnd - line.location),
                    role: .blockquote
                ))
                paragraphRuns.append(MarkdownParagraphRun(
                    range: paragraphRange,
                    kind: .blockquote,
                    contentColumn: quoteAbove.column,
                    contentPrefixRange: quoteAbove.prefix
                ))
                quote = quoteAbove
                hasParagraphRole = true
            } else if let listContentStart {
                paragraphRuns.append(
                    MarkdownParagraphRun(
                        range: paragraphRange,
                        kind: .list,
                        contentColumn: visualColumn(
                            from: line.location,
                            to: listContentStart,
                            in: source
                        ),
                        contentPrefixRange: NSRange(
                            location: line.location,
                            length: listContentStart - line.location
                        )
                    )
                )
                hasParagraphRole = true
            } else if let role, role.items > 0 {
                // A line inside a list item without a marker of its own,
                // as after a blank line, is still part of the item.
                paragraphRuns.append(MarkdownParagraphRun(
                    range: paragraphRange,
                    kind: .list,
                    contentColumn: directIndentColumn,
                    contentPrefixRange: NSRange(
                        location: line.location, length: initialContentLocation - line.location
                    )
                ))
                hasParagraphRole = true
            }

            // A line in an item counts its indentation from the item's
            // text, which the block pass already did for a block start.
            let startsBlockInItem = role.map {
                $0.items > 0 && !$0.continuesParagraph && !$0.isCode
            } ?? false
            let hasContainerPrefix = !quoteMarkers.isEmpty
                || listContentStart != nil || startsBlockInItem
            if location < contentEnd,
               (hasContainerPrefix || directIndentColumn <= 3),
               source.character(at: location) == ASCII.hash,
               !isContained(location, in: codeRanges) {
                let markerLength = repeatedLength(
                    of: ASCII.hash,
                    at: location,
                    in: source
                )
                let markerEnd = location + markerLength
                if markerLength <= 6,
                   markerEnd == contentEnd
                    || isWhitespace(source.character(at: markerEnd)) {
                    spans.append(
                        MarkdownStyleSpan(
                            range: NSRange(
                                location: location,
                                length: contentEnd - location
                            ),
                            role: .heading(level: markerLength)
                        )
                    )
                    if !hasContainerPrefix {
                        paragraphRuns.append(
                            MarkdownParagraphRun(
                                range: paragraphRange,
                                kind: .heading(level: markerLength),
                                contentColumn: 0,
                                contentPrefixRange: NSRange(
                                    location: line.location,
                                    length: 0
                                )
                            )
                        )
                        hasParagraphRole = true
                    }
                }
            }

            if !hasParagraphRole, directIndentColumn > 0 {
                paragraphRuns.append(
                    MarkdownParagraphRun(
                        range: paragraphRange,
                        kind: .indented,
                        contentColumn: directIndentColumn,
                        contentPrefixRange: NSRange(
                            location: line.location,
                            length: initialContentLocation - line.location
                        )
                    )
                )
            }
        }
        return headings
    }

    /// Horizontal rules and underline headings, which are whole top-level
    /// lines. Returns each heading's range, from its text to its underline,
    /// and every line these blocks own, with a heading line's paragraph run.
    private static func appendRuleSpans(
        in source: NSString,
        lines: [NSRange],
        fenced: [NSRange],
        tableLines: [NSRange],
        context: [NSRange],
        definitions: [NotebookLinkOccurrence] = [],
        timeSums: Bool,
        spans: inout [MarkdownStyleSpan]
    ) -> (headings: [NSRange], lines: [Int: MarkdownParagraphRun?]) {
        let content = lines.map {
            NSRange(location: $0.location, length: contentEnd(for: $0, in: source) - $0.location)
        }
        // A definition leaves no paragraph text for an underline.
        let excludedStarts = Set(tableLines.map(\.location))
            .union(NotebookLinkParser.lineStarts(of: definitions, in: source))
        func isExcluded(_ index: Int) -> Bool {
            let location = lines[index].location
            return excludedStarts.contains(location) || isContained(location, in: fenced)
                || isContained(location, in: context)
        }
        func marker(_ line: NSRange) -> NSRange {
            let start = skipHorizontalWhitespace(
                from: line.location, before: NSMaxRange(line), in: source
            )
            var end = NSMaxRange(line)
            while end > start, isHorizontalWhitespace(source.character(at: end - 1)) {
                end -= 1
            }
            return NSRange(location: start, length: end - start)
        }
        let headings = MarkdownSetextHeadings.find(
            in: source, lines: content, timeSums: timeSums,
            isExcluded: isExcluded
        )
        var underlines = Set<Int>()
        var owned: [Int: MarkdownParagraphRun?] = [:]
        var ranges: [NSRange] = []
        for heading in headings {
            let first = marker(content[heading.paragraph.lowerBound])
            let last = content[heading.paragraph.upperBound - 1]
            spans.append(MarkdownStyleSpan(
                range: NSRange(location: first.location,
                               length: NSMaxRange(last) - first.location),
                role: .heading(level: heading.level)
            ))
            for index in heading.paragraph {
                owned[lines[index].location] = MarkdownParagraphRun(
                    range: paragraphRange(for: content[index], in: source),
                    kind: .heading(level: heading.level),
                    contentColumn: 0,
                    contentPrefixRange: NSRange(location: lines[index].location, length: 0)
                )
            }
            underlines.insert(heading.underline)
            ranges.append(NSRange(
                location: lines[heading.paragraph.lowerBound].location,
                length: NSMaxRange(lines[heading.underline])
                    - lines[heading.paragraph.lowerBound].location
            ))
        }
        for index in lines.indices where !isExcluded(index) {
            guard underlines.contains(index)
                    || MarkdownSetextHeadings.isThematicBreak(content[index], in: source)
            else { continue }
            spans.append(MarkdownStyleSpan(range: marker(content[index]), role: .rule))
            owned[lines[index].location] = .some(nil)
        }
        return (ranges, owned)
    }

    /// Each list in `excluded` is sorted and free of overlaps.
    private static func appendEscapeSpans(
        in source: NSString,
        excluding excluded: [[NSRange]],
        spans: inout [MarkdownStyleSpan]
    ) {
        var location = 0
        while location + 1 < source.length {
            let found = source.range(
                of: "\\",
                options: .literal,
                range: NSRange(location: location, length: source.length - 1 - location)
            )
            guard found.location != NSNotFound else { break }
            location = found.location
            let next = source.character(at: location + 1)
            if isASCIIPunctuation(next), !isEscaped(location, in: source),
               !excluded.contains(where: { isContained(location, in: $0) }) {
                spans.append(MarkdownStyleSpan(
                    range: NSRange(location: location, length: 1), role: .escape
                ))
                location += 2
            } else {
                location += 1
            }
        }
    }

    private static func isASCIIPunctuation(_ character: unichar) -> Bool {
        (33...47).contains(character) || (58...64).contains(character)
            || (91...96).contains(character) || (123...126).contains(character)
    }

    private static func appendPairedSpans(
        in source: NSString,
        units: [UInt16],
        marker: unichar,
        role: MarkdownStyleRole,
        excluding codeRanges: [NSRange],
        spans: inout [MarkdownStyleSpan]
    ) {
        var location = 0
        while location + 1 < units.count {
            guard isExactPair(of: marker, at: location, in: units) else {
                location += 1
                continue
            }
            if let range = containingRange(location, in: codeRanges) {
                location = NSMaxRange(range)
                continue
            }
            guard !isEscaped(location, in: source),
                  location + 2 < units.count,
                  !isWhitespace(units[location + 2]) else {
                location += 1
                continue
            }

            let lineEnd = contentEndOfLine(containing: location, in: source)
            var closing = location + 2
            var match: Int?
            while closing + 1 < lineEnd {
                if let range = containingRange(closing, in: codeRanges) {
                    closing = NSMaxRange(range)
                    continue
                }
                guard isExactPair(of: marker, at: closing, in: units) else {
                    closing += 1
                    continue
                }
                if !isEscaped(closing, in: source),
                   !isWhitespace(units[closing - 1]) {
                    match = closing
                    break
                }
                closing += 1
            }
            guard let match else {
                location += 2
                continue
            }
            let end = match + 2
            spans.append(
                MarkdownStyleSpan(
                    range: NSRange(location: location, length: end - location),
                    role: role
                )
            )
            location = end
        }
    }

    /// Where emphasis can't reach into a link. A Markdown link or image
    /// parses its label on its own, and its destination and plain web
    /// addresses take no emphasis at all.
    private struct EmphasisLink {
        let start: Int
        /// The label's content, or nil for an address.
        let label: NSRange?
        let end: Int
    }

    /// Returns the plain addresses, whose backslashes stay literal.
    private static func appendLinkSpans(
        in source: NSString,
        excluding codeRanges: [NSRange],
        spans: inout [MarkdownStyleSpan],
        allowFrontmatter: Bool = true,
        context: NotebookLinkParser.BlockContext = .init(),
        readsBlocks: Bool = true,
        blocks: NotebookLinkParser.IncrementalContext? = nil,
        definitions: [NotebookLinkOccurrence] = [],
        labels: NotebookLinkParser.Labels? = nil
    ) -> (addresses: [NSRange], emphasisLinks: [EmphasisLink]) {
        var addresses: [NSRange] = []
        var emphasisLinks: [EmphasisLink] = []
        let blocks = blocks ?? NotebookLinkParser.incrementalContext(
            in: source as String, allowFrontmatter: allowFrontmatter, context: context,
            readsBlocks: readsBlocks)
        let links = labels.map {
            NotebookLinkParser.parse(source as String, includingIncomplete: true, excluding: blocks,
                                     labels: $0)
        } ?? NotebookLinkParser.parse(source as String, includingIncomplete: true, excluding: blocks,
                                      definitions: definitions)
        for link in links {
            guard !isContained(link.range.location, in: codeRanges) else { continue }
            switch link.form {
            case .definition:
                // The label and title stay plain text; the destination opens.
                emphasisLinks.append(EmphasisLink(
                    start: link.range.location, label: nil, end: NSMaxRange(link.range)
                ))
                spans.append(MarkdownStyleSpan(range: link.destinationRange, role: .link))
                continue
            case .reference:
                let label = NSRange(location: link.range.location + (link.isEmbed ? 2 : 1),
                                    length: ((link.label ?? "") as NSString).length)
                emphasisLinks.append(EmphasisLink(
                    start: link.range.location, label: label, end: NSMaxRange(link.range)
                ))
                if !link.isEmbed {
                    spans.append(MarkdownStyleSpan(range: link.range, role: .link))
                }
                continue
            case .inline:
                break
            }
            switch link.kind {
            case .url:
                emphasisLinks.append(EmphasisLink(
                    start: link.range.location, label: nil, end: NSMaxRange(link.range)
                ))
            case .markdown where link.isComplete:
                if let label = markdownLabel(of: link, in: source) {
                    emphasisLinks.append(EmphasisLink(
                        start: link.range.location, label: label,
                        end: NSMaxRange(link.range)
                    ))
                }
            default:
                break
            }
            guard !link.isEmbed else { continue }
            spans.append(MarkdownStyleSpan(range: link.range, role: .link))
            if link.kind == .url { addresses.append(link.range) }
        }
        emphasisLinks.sort { $0.start < $1.start }
        return (addresses, emphasisLinks)
    }

    /// The text between `[` and `](` of a complete inline link or image.
    private static func markdownLabel(
        of link: NotebookLinkOccurrence, in source: NSString
    ) -> NSRange? {
        var cursor = link.destinationRange.location
        if cursor > 0, source.character(at: cursor - 1) == ASCII.lessThan { cursor -= 1 }
        while cursor > 0, isHorizontalWhitespace(source.character(at: cursor - 1)) {
            cursor -= 1
        }
        let start = link.range.location + (link.isEmbed ? 2 : 1)
        guard cursor >= start + 2,
              source.character(at: cursor - 1) == ASCII.openingParenthesis,
              source.character(at: cursor - 2) == ASCII.closingBracket else { return nil }
        return NSRange(location: start, length: cursor - 2 - start)
    }

    private struct EmphasisDelimiter {
        let marker: unichar
        /// The unused part of the run starts here. Openers give up their
        /// rightmost characters first.
        let location: Int
        var remaining: Int
        let runLength: Int
        let canClose: Bool
        let serial: Int
    }

    /// Inline emphasis may cross a soft line break, but cannot match a
    /// delimiter in another paragraph or a separate supported block.
    private static func emphasisBlockBoundaries(
        in source: NSString,
        lines: [NSRange],
        spans: [MarkdownStyleSpan],
        fenced: [NSRange],
        tableLines: [NSRange],
        roles: [(offset: Int, role: NotebookLinkParser.BlockLineRole)] = [],
        headings: [NSRange] = []
    ) -> Set<Int> {
        var boundaries = Set(fenced.flatMap { [$0.location, NSMaxRange($0)] })
        // Entering or leaving a block quote ends the paragraph. A lazy line
        // keeps its quotes, so emphasis may continue onto it.
        var quotes = roles.first?.role.quotes ?? 0
        for (offset, role) in roles
        where role.quotes != quotes || role.opensQuote || role.isBlank {
            boundaries.insert(offset)
            quotes = role.quotes
        }
        for line in tableLines {
            boundaries.insert(line.location)
            boundaries.insert(NSMaxRange(line))
        }
        for line in lines {
            let end = contentEnd(for: line, in: source)
            if skipHorizontalWhitespace(from: line.location, before: end,
                                        in: source) == end {
                boundaries.insert(line.location)
            }
        }
        for span in spans {
            switch span.role {
            case .heading, .listMarker, .rule:
                let line = syntaxLineRange(containing: span.range, in: source)
                boundaries.insert(line.location)
                if span.role != .listMarker {
                    // Reset before consuming the newline, so it becomes a
                    // neutral restart even if the heading has an open marker.
                    let end = NSMaxRange(line)
                    boundaries.insert(end > 0 && source.character(at: end - 1) == ASCII.lineFeed
                                      ? end - 1 : end)
                }
            default:
                break
            }
        }
        // An underline heading in a list or quote is one paragraph, so its
        // lines share emphasis. Only its start and the underline end it.
        for heading in headings {
            let underline = syntaxLineRange(
                containing: NSRange(location: NSMaxRange(heading) - 1, length: 0), in: source
            ).location
            var location = heading.location
            while location < underline - 1 {
                if source.character(at: location) == ASCII.lineFeed {
                    boundaries.remove(location)
                    boundaries.remove(location + 1)
                }
                location += 1
            }
        }
        return boundaries
    }

    /// CommonMark's delimiter run algorithm, in one left-to-right pass:
    /// each closer looks back for the nearest usable opener. The stack holds
    /// only runs that can still open, and `bottoms` remembers where a
    /// failed search ended, so no search repeats a scan.
    private static func appendEmphasisSpans(
        in source: NSString,
        units: [UInt16],
        excluding codeRanges: [NSRange],
        links: [EmphasisLink] = [],
        blockBoundaries: Set<Int>,
        spans: inout [MarkdownStyleSpan]
    ) -> (offsets: [Int], atEnd: Bool) {
        var restartOffsets = [0]
        var stack: [EmphasisDelimiter] = []
        var serial = 0
        // A link label is its own scope: its runs only match each other.
        // Each scope keeps the bottoms its own searches found.
        var scopes: [(labelEnd: Int, end: Int, floor: Int, bottoms: [Int])] = []
        var floor = -1
        var bottoms = Array(repeating: -1, count: 12)
        var nextLink = links.startIndex
        var location = 0
        while location < units.count {
            if let scope = scopes.last, location >= scope.labelEnd {
                while let last = stack.last, last.serial > floor { stack.removeLast() }
                scopes.removeLast()
                floor = scope.floor
                bottoms = scope.bottoms
                location = scope.end
                continue
            }
            if blockBoundaries.contains(location) {
                stack.removeAll(keepingCapacity: true)
                bottoms = Array(repeating: floor, count: 12)
            }
            if let range = containingRange(location, in: codeRanges) {
                location = NSMaxRange(range)
                if stack.isEmpty, location < units.count, location > 0,
                   units[location - 1] == ASCII.lineFeed {
                    restartOffsets.append(location)
                }
                continue
            }
            while nextLink < links.endIndex, links[nextLink].start < location {
                nextLink += 1
            }
            if nextLink < links.endIndex, links[nextLink].start == location {
                let link = links[nextLink]
                nextLink += 1
                if let label = link.label {
                    scopes.append((NSMaxRange(label), link.end, floor, bottoms))
                    floor = serial
                    bottoms = Array(repeating: serial, count: 12)
                    location = label.location
                } else {
                    location = link.end
                }
                continue
            }
            let marker = units[location]
            if marker == ASCII.lineFeed, stack.isEmpty {
                restartOffsets.append(location + 1)
            }
            guard marker == ASCII.asterisk || marker == ASCII.underscore,
                  !isEscaped(location, in: source) else {
                location += 1
                continue
            }

            let runLength = repeatedLength(of: marker, at: location, in: source)
            let next = location + runLength
            let before = flankingClass(before: location, in: source)
            let after = flankingClass(at: next, in: source)
            let leftFlanking = after != .whitespace
                && (after != .punctuation || before != .other)
            let rightFlanking = before != .whitespace
                && (before != .punctuation || after != .other)
            let canOpen: Bool
            let canClose: Bool
            if marker == ASCII.asterisk {
                canOpen = leftFlanking
                canClose = rightFlanking
            } else {
                canOpen = leftFlanking && (!rightFlanking || before == .punctuation)
                canClose = rightFlanking && (!leftFlanking || after == .punctuation)
            }
            var remaining = runLength

            if canClose {
                let key = (marker == ASCII.asterisk ? 0 : 6) + (canOpen ? 3 : 0)
                    + runLength % 3
                while remaining > 0 {
                    var index = stack.endIndex - 1
                    var found: Int?
                    while index >= 0, stack[index].serial > bottoms[key] {
                        let opener = stack[index]
                        // The "rule of 3" from the spec.
                        let sum = opener.runLength + runLength
                        if opener.marker == marker,
                           !((canOpen || opener.canClose) && sum % 3 == 0
                             && !(opener.runLength % 3 == 0 && runLength % 3 == 0)) {
                            found = index
                            break
                        }
                        index -= 1
                    }
                    guard let openerIndex = found else {
                        bottoms[key] = serial
                        break
                    }
                    let opener = stack[openerIndex]
                    let used = opener.remaining >= 2 && remaining >= 2 ? 2 : 1
                    let closerStart = next - remaining
                    spans.append(MarkdownStyleSpan(
                        range: NSRange(
                            location: opener.location + opener.remaining - used,
                            length: closerStart + used
                                - (opener.location + opener.remaining - used)
                        ),
                        role: used == 2 ? .strong : .emphasis
                    ))
                    remaining -= used
                    stack.removeSubrange((openerIndex + 1)...)
                    if opener.remaining == used {
                        stack.removeLast()
                    } else {
                        stack[openerIndex].remaining -= used
                    }
                }
            }

            if canOpen && remaining > 0 {
                serial += 1
                stack.append(EmphasisDelimiter(
                    marker: marker, location: next - remaining, remaining: remaining,
                    runLength: runLength, canClose: canClose, serial: serial
                ))
            }
            location = next
        }
        if blockBoundaries.contains(units.count) { stack.removeAll() }
        return (restartOffsets, stack.isEmpty)
    }

    private enum FlankingClass { case whitespace, punctuation, other }

    /// CommonMark classes for the characters around a delimiter run. The
    /// start and end of the text count as whitespace.
    private static func flankingClass(before location: Int, in source: NSString) -> FlankingClass {
        guard location > 0 else { return .whitespace }
        let unit = source.character(at: location - 1)
        if UTF16.isTrailSurrogate(unit), location > 1 {
            let lead = source.character(at: location - 2)
            if UTF16.isLeadSurrogate(lead) {
                return flankingClass(of: UTF16.decode(UTF16.EncodedScalar([lead, unit])))
            }
        }
        return flankingClass(of: Unicode.Scalar(unit))
    }

    private static func flankingClass(at location: Int, in source: NSString) -> FlankingClass {
        guard location < source.length else { return .whitespace }
        let unit = source.character(at: location)
        if UTF16.isLeadSurrogate(unit), location + 1 < source.length {
            let trail = source.character(at: location + 1)
            if UTF16.isTrailSurrogate(trail) {
                return flankingClass(of: UTF16.decode(UTF16.EncodedScalar([unit, trail])))
            }
        }
        return flankingClass(of: Unicode.Scalar(unit))
    }

    private static func flankingClass(of scalar: Unicode.Scalar?) -> FlankingClass {
        guard let scalar else { return .other }
        if scalar.isASCII {
            let value = UInt16(scalar.value)
            // CommonMark whitespace: no vertical tab.
            if value == 32 || value == 9 || value == 10 || value == 12 || value == 13 {
                return .whitespace
            }
            return isASCIIPunctuation(value) ? .punctuation : .other
        }
        switch scalar.properties.generalCategory {
        case .spaceSeparator:
            return .whitespace
        case .connectorPunctuation, .dashPunctuation, .openPunctuation,
             .closePunctuation, .initialPunctuation, .finalPunctuation,
             .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol,
             .otherSymbol:
            return .punctuation
        default:
            return .other
        }
    }

    /// `result` with these unclosed backtick runs shown as code, for the
    /// line being edited.
    static func showingUnclosedCode(
        _ ranges: [NSRange], in result: MarkdownSyntaxResult
    ) -> MarkdownSyntaxResult {
        guard !ranges.isEmpty else { return result }
        let shown = Set(ranges.map { [$0.location, $0.length] })
        let spans = result.spans.compactMap { span -> MarkdownStyleSpan? in
            if span.role == .unclosedCode {
                return shown.contains([span.range.location, span.range.length])
                    ? MarkdownStyleSpan(range: span.range, role: .code) : span
            }
            // Inside the code shown, Markdown is literal, as in a closed span.
            switch span.role {
            case .strong, .emphasis, .highlight, .strikethrough, .link, .escape:
                return ranges.contains {
                    $0.location <= span.range.location && NSMaxRange(span.range) <= NSMaxRange($0)
                } ? nil : span
            default:
                return span
            }
        }
        var shownResult = MarkdownSyntaxResult(
            spans: spans, fontRuns: fontRuns(for: spans),
            paragraphRuns: result.paragraphRuns, restartOffsets: result.restartOffsets,
            canRestartAtEnd: result.canRestartAtEnd
        )
        shownResult.restartContexts = result.restartContexts
        shownResult.tables = result.tables
        shownResult.linkContextRanges = result.linkContextRanges
        return shownResult
    }

    private static func fontRuns(
        for spans: [MarkdownStyleSpan]
    ) -> [MarkdownFontRun] {
        let fontSpans = spans.filter { span in
            switch span.role {
            case .heading, .strong, .emphasis, .code:
                return true
            case .highlight, .strikethrough, .link, .listMarker, .taskMarker,
                    .blockquote, .blockquoteMarker, .rule, .escape, .unclosedCode, .codeMarker:
                return false
            }
        }
        // Syntax inside a code span keeps the code's font.
        let codeRanges = fontSpans.filter { $0.role == .code }.map(\.range)
            .sorted { $0.location < $1.location }
        // Count open spans per kind instead of rescanning the open spans at
        // each boundary, so deeply nested emphasis stays linear.
        var events: [(location: Int, delta: Int, kind: Int)] = []
        for span in fontSpans {
            let kind: Int
            switch span.role {
            case .strong: kind = 0
            case .emphasis: kind = 1
            case .code: kind = 2
            case let .heading(level): kind = 2 + min(max(level, 1), 6)
            default: continue
            }
            if span.role != .code,
               let code = containingRange(span.range.location, in: codeRanges),
               code != span.range, NSMaxRange(span.range) <= NSMaxRange(code) {
                continue
            }
            events.append((span.range.location, 1, kind))
            events.append((NSMaxRange(span.range), -1, kind))
        }
        events.sort { $0.location < $1.location }

        var runs: [MarkdownFontRun] = []
        var open = Array(repeating: 0, count: 9)
        var index = events.startIndex
        while index < events.endIndex {
            let start = events[index].location
            while index < events.endIndex, events[index].location == start {
                open[events[index].kind] += events[index].delta
                index += 1
            }
            guard index < events.endIndex else { break }
            let end = events[index].location
            let range = NSRange(location: start, length: end - start)
            var traits: MarkdownFontTraits = []
            if open[0] > 0 { traits.insert(.bold) }
            if open[1] > 0 { traits.insert(.italic) }
            if open[2] > 0 { traits.insert(.monospaced) }
            let headingLevel = (1...6).first { open[2 + $0] > 0 }
            if headingLevel != nil { traits.insert(.bold) }
            let style = (traits: traits, headingLevel: headingLevel)
            guard !style.traits.isEmpty || style.headingLevel != nil else {
                continue
            }
            let run = MarkdownFontRun(
                range: range,
                traits: style.traits,
                headingLevel: style.headingLevel
            )

            if let previous = runs.last,
               previous.traits == run.traits,
               previous.headingLevel == run.headingLevel,
               NSMaxRange(previous.range) == run.range.location {
                runs[runs.count - 1] = MarkdownFontRun(
                    range: NSRange(
                        location: previous.range.location,
                        length: NSMaxRange(run.range) - previous.range.location
                    ),
                    traits: run.traits,
                    headingLevel: run.headingLevel
                )
            } else {
                runs.append(run)
            }
        }
        return runs
    }

    private static func codeBlockParagraphs(
        in fencedRanges: [NSRange],
        lines: [NSRange],
        source: NSString
    ) -> [MarkdownParagraphRun] {
        var paragraphs: [MarkdownParagraphRun] = []
        var fenceIndex = fencedRanges.startIndex
        for line in lines {
            while fenceIndex < fencedRanges.endIndex,
                  NSMaxRange(fencedRanges[fenceIndex]) <= line.location {
                fenceIndex += 1
            }
            guard fenceIndex < fencedRanges.endIndex else { break }
            let fence = fencedRanges[fenceIndex]
            guard line.location >= fence.location,
                  line.location < NSMaxRange(fence) else { continue }
            paragraphs.append(MarkdownParagraphRun(
                range: paragraphRange(for: line, in: source),
                kind: .codeBlock,
                contentColumn: 0,
                contentPrefixRange: NSRange(
                    location: line.location,
                    length: 0
                )
            ))
        }
        return paragraphs
    }

    /// Recognizes top-level pipe tables. Container-nested tables remain raw
    /// Markdown until the editor has a container-aware block parser.
    private static func tableRanges(
        in source: NSString,
        lines: [NSRange],
        fenced: [NSRange],
        lazyQuoteLines: Set<Int>
    ) -> [MarkdownTable] {
        guard lines.count >= 2 else { return [] }
        var tables: [MarkdownTable] = []
        var index = 0
        while index + 1 < lines.count {
            let headerLine = lines[index]
            let delimiterLine = lines[index + 1]
            guard isTopLevelTableLine(headerLine, in: source),
                  !lazyQuoteLines.contains(headerLine.location),
                  !isNestedListContinuation(
                      at: index, lines: lines, source: source
                  ),
                  tableContentStart(delimiterLine, in: source) != nil,
                  !isContained(headerLine.location, in: fenced),
                  !isContained(delimiterLine.location, in: fenced),
                  let headerCells = tableCells(in: headerLine, source: source),
                  let delimiterCells = tableCells(
                      in: delimiterLine, source: source
                  ),
                  headerCells.cells.count == delimiterCells.cells.count,
                  headerCells.hasPipe || delimiterCells.hasPipe,
                  let alignments = delimiterAlignments(
                      delimiterCells.cells, in: source
                  ) else {
                index += 1
                continue
            }

            let header = MarkdownTableRow(
                range: completeLineRange(headerLine, in: source),
                cells: headerCells.cells
            )
            let delimiterRange = completeLineRange(delimiterLine, in: source)
            var rows: [MarkdownTableRow] = []
            index += 2
            while index < lines.count {
                let line = lines[index]
                guard isTopLevelTableLine(line, in: source),
                      !isContained(line.location, in: fenced),
                      let body = tableCells(in: line, source: source),
                      !body.cells.isEmpty else {
                    break
                }
                rows.append(MarkdownTableRow(
                    range: completeLineRange(line, in: source),
                    cells: body.cells
                ))
                index += 1
            }
            let end = rows.last.map { NSMaxRange($0.range) }
                ?? NSMaxRange(delimiterRange)
            tables.append(MarkdownTable(
                range: NSRange(
                    location: header.range.location,
                    length: end - header.range.location
                ),
                header: header,
                delimiterRange: delimiterRange,
                rows: rows,
                alignments: alignments
            ))
        }
        return tables
    }

    private static func isTopLevelTableLine(
        _ line: NSRange,
        in source: NSString
    ) -> Bool {
        let end = contentEnd(for: line, in: source)
        guard let location = tableContentStart(line, in: source),
              source.character(at: location) != ASCII.greaterThan,
              listMarker(at: location, lineEnd: end, in: source) == nil,
              !isHeadingLine(line, in: source),
              !isThematicBreakLine(line, in: source) else {
            return false
        }
        return true
    }

    private static func tableContentStart(
        _ line: NSRange, in source: NSString
    ) -> Int? {
        let end = contentEnd(for: line, in: source)
        var location = line.location
        while location < end, source.character(at: location) == ASCII.space {
            location += 1
        }
        guard location - line.location <= 3, location < end,
              source.character(at: location) != ASCII.tab else { return nil }
        return location
    }

    private static func isHeadingLine(
        _ line: NSRange,
        in source: NSString
    ) -> Bool {
        let end = contentEnd(for: line, in: source)
        let location = skipHorizontalWhitespace(
            from: line.location, before: end, in: source
        )
        guard location < end,
              source.character(at: location) == ASCII.hash else {
            return false
        }
        let count = repeatedLength(of: ASCII.hash, at: location, in: source)
        let after = location + count
        return count <= 6 && (after == end
            || isHorizontalWhitespace(source.character(at: after)))
    }

    private static func isThematicBreakLine(
        _ line: NSRange,
        in source: NSString
    ) -> Bool {
        let end = contentEnd(for: line, in: source)
        let start = skipHorizontalWhitespace(
            from: line.location, before: end, in: source
        )
        guard start < end else { return false }
        let marker = source.character(at: start)
        guard marker == ASCII.hyphen || marker == ASCII.asterisk
                || marker == ASCII.underscore else {
            return false
        }
        var count = 0
        for location in start..<end {
            let character = source.character(at: location)
            if character == marker {
                count += 1
            } else if !isHorizontalWhitespace(character) {
                return false
            }
        }
        return count >= 3
    }

    private static func isNestedListContinuation(
        at index: Int,
        lines: [NSRange],
        source: NSString
    ) -> Bool {
        let candidate = lines[index]
        let candidateIndent = skipHorizontalWhitespace(
            from: candidate.location,
            before: contentEnd(for: candidate, in: source),
            in: source
        ) - candidate.location
        guard candidateIndent > 0, index > 0 else { return false }
        for priorIndex in stride(from: index - 1, through: 0, by: -1) {
            let prior = lines[priorIndex]
            let end = contentEnd(for: prior, in: source)
            let content = skipHorizontalWhitespace(
                from: prior.location, before: end, in: source
            )
            if content == end { return false }
            let indent = content - prior.location
            if indent < candidateIndent {
                return listMarker(
                    at: content, lineEnd: end, in: source
                ) != nil
            }
        }
        return false
    }

    private static func tableCells(
        in line: NSRange,
        source: NSString
    ) -> (cells: [NSRange], hasPipe: Bool)? {
        let end = contentEnd(for: line, in: source)
        var start = skipHorizontalWhitespace(
            from: line.location, before: end, in: source
        )
        var contentEnd = end
        while contentEnd > start,
              isHorizontalWhitespace(source.character(at: contentEnd - 1)) {
            contentEnd -= 1
        }
        guard start < contentEnd else { return nil }

        var separators: [Int] = []
        for location in start..<contentEnd
        where source.character(at: location) == 124
            && !isEscaped(location, in: source) {
            separators.append(location)
        }
        let hasPipe = !separators.isEmpty
        if separators.first == start {
            start += 1
            separators.removeFirst()
        }
        if separators.last == contentEnd - 1 {
            contentEnd -= 1
            separators.removeLast()
        }
        var cells: [NSRange] = []
        var cellStart = start
        for separator in separators + [contentEnd] {
            var left = cellStart
            var right = separator
            while left < right,
                  isHorizontalWhitespace(source.character(at: left)) {
                left += 1
            }
            while right > left,
                  isHorizontalWhitespace(source.character(at: right - 1)) {
                right -= 1
            }
            cells.append(NSRange(location: left, length: right - left))
            cellStart = separator + 1
        }
        return (cells, hasPipe)
    }

    private static func delimiterAlignments(
        _ cells: [NSRange],
        in source: NSString
    ) -> [MarkdownTableAlignment]? {
        var result: [MarkdownTableAlignment] = []
        for cell in cells {
            let value = source.substring(with: cell)
            let left = value.hasPrefix(":")
            let right = value.hasSuffix(":")
            let dashes = value.trimmingCharacters(in: CharacterSet(
                charactersIn: ":"
            ))
            guard !dashes.isEmpty,
                  dashes.allSatisfy({ $0 == "-" }),
                  value.filter({ $0 == ":" }).count ==
                    (left ? 1 : 0) + (right ? 1 : 0) else {
                return nil
            }
            result.append(left && right ? .center : right ? .right : .left)
        }
        return result
    }

    private static func completeLineRange(
        _ line: NSRange,
        in source: NSString
    ) -> NSRange {
        let end = NSMaxRange(line)
        return NSRange(
            location: line.location,
            length: line.length + (end < source.length ? 1 : 0)
        )
    }

    private static func isHorizontalWhitespace(_ character: unichar) -> Bool {
        character == ASCII.space || character == ASCII.tab
    }

    private static func lineRanges(in units: [UInt16]) -> [NSRange] {
        var ranges: [NSRange] = []
        var start = 0
        for (end, unit) in units.enumerated() where unit == ASCII.lineFeed {
            ranges.append(NSRange(location: start, length: end - start))
            start = end + 1
        }
        if start < units.count {
            ranges.append(NSRange(location: start, length: units.count - start))
        }
        return ranges
    }

    private static func openingFence(
        in source: NSString,
        line: NSRange
    ) -> (marker: unichar, length: Int)? {
        let end = contentEnd(for: line, in: source)
        var location = line.location
        while location < end,
              source.character(at: location) == ASCII.space,
              location - line.location < 4 {
            location += 1
        }
        guard location - line.location <= 3, location < end else { return nil }
        let marker = source.character(at: location)
        guard marker == ASCII.backtick || marker == ASCII.tilde else {
            return nil
        }
        let length = repeatedLength(of: marker, at: location, in: source)
        guard length >= 3 else { return nil }
        return (marker, length)
    }

    private static func isClosingFence(
        in source: NSString,
        line: NSRange,
        marker: unichar,
        minimumLength: Int
    ) -> Bool {
        let end = contentEnd(for: line, in: source)
        var location = line.location
        while location < end,
              source.character(at: location) == ASCII.space,
              location - line.location < 4 {
            location += 1
        }
        let length = repeatedLength(of: marker, at: location, in: source)
        guard location - line.location <= 3, length >= minimumLength else {
            return false
        }
        location += length
        while location < end,
              isWhitespace(source.character(at: location)) {
            location += 1
        }
        return location == end
    }

    private static func listMarker(
        at location: Int,
        lineEnd: Int,
        in source: NSString
    ) -> NSRange? {
        let character = source.character(at: location)
        if character == ASCII.hyphen || character == ASCII.plus
            || character == ASCII.asterisk {
            let end = location + 1
            guard end == lineEnd
                    || isWhitespace(source.character(at: end)) else {
                return nil
            }
            return NSRange(location: location, length: 1)
        }

        var end = location
        while end < lineEnd,
              source.character(at: end) >= ASCII.zero,
              source.character(at: end) <= ASCII.nine,
              end - location < 9 {
            end += 1
        }
        guard end > location, end < lineEnd,
              source.character(at: end) == ASCII.period
                || source.character(at: end) == ASCII.closingParenthesis
        else { return nil }
        let markerEnd = end + 1
        guard markerEnd == lineEnd
                || isWhitespace(source.character(at: markerEnd)) else {
            return nil
        }
        return NSRange(location: location, length: markerEnd - location)
    }

    private static func repeatedLength(
        of character: unichar,
        at location: Int,
        in source: NSString
    ) -> Int {
        guard location < source.length,
              source.character(at: location) == character else { return 0 }
        var end = location + 1
        while end < source.length, source.character(at: end) == character {
            end += 1
        }
        return end - location
    }

    private static func isExactPair(
        of marker: unichar,
        at location: Int,
        in units: [UInt16]
    ) -> Bool {
        // Only an isolated run of two markers qualifies. Inspect its fixed
        // boundaries instead of recounting every suffix of a long marker run.
        units[location] == marker && units[location + 1] == marker
            && (location == 0 || units[location - 1] != marker)
            && (location + 2 == units.count || units[location + 2] != marker)
    }

    private static func containingRange(
        _ location: Int,
        in ranges: [NSRange]
    ) -> NSRange? {
        var low = ranges.startIndex
        var high = ranges.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            let range = ranges[middle]
            if location < range.location {
                high = middle
            } else if location >= NSMaxRange(range) {
                low = middle + 1
            } else {
                return range
            }
        }
        return nil
    }

    private static func isContained(
        _ location: Int,
        in ranges: [NSRange]
    ) -> Bool {
        containingRange(location, in: ranges) != nil
    }

    private static func isEscaped(
        _ location: Int,
        in source: NSString
    ) -> Bool {
        var slashCount = 0
        var cursor = location
        while cursor > 0,
              source.character(at: cursor - 1) == ASCII.backslash {
            slashCount += 1
            cursor -= 1
        }
        return !slashCount.isMultiple(of: 2)
    }

    private static func isWhitespace(_ character: unichar) -> Bool {
        guard let scalar = UnicodeScalar(character) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func skipHorizontalWhitespace(
        from start: Int,
        before end: Int,
        in source: NSString
    ) -> Int {
        var location = start
        while location < end {
            let character = source.character(at: location)
            guard character == ASCII.space || character == ASCII.tab else {
                break
            }
            location += 1
        }
        return location
    }

    private static func paragraphRange(
        for line: NSRange,
        in source: NSString
    ) -> NSRange {
        let end = NSMaxRange(line)
        let includesLineFeed = end < source.length
            && source.character(at: end) == ASCII.lineFeed
        return NSRange(
            location: line.location,
            length: line.length + (includesLineFeed ? 1 : 0)
        )
    }

    private static func visualColumn(
        from start: Int,
        to end: Int,
        in source: NSString
    ) -> Int {
        var column = 0
        for location in start..<end {
            if source.character(at: location) == ASCII.tab {
                column += 4 - column % 4
            } else {
                column += 1
            }
        }
        return column
    }

    private static func contentEnd(for line: NSRange, in source: NSString) -> Int {
        var end = NSMaxRange(line)
        if end > line.location,
           source.character(at: end - 1) == ASCII.carriageReturn {
            end -= 1
        }
        return end
    }

    private static func contentEndOfLine(
        containing location: Int,
        in source: NSString
    ) -> Int {
        let length = source.length
        let newline = source.range(of: "\n", options: .literal,
                                   range: NSRange(location: location, length: length - location))
        let end = newline.location == NSNotFound ? length : newline.location
        if end > location,
           source.character(at: end - 1) == ASCII.carriageReturn {
            return end - 1
        }
        return end
    }

}

private enum ASCII {
    static let tab: unichar = 9
    static let lineFeed: unichar = 10
    static let carriageReturn: unichar = 13
    static let space: unichar = 32
    static let hash: unichar = 35
    static let asterisk: unichar = 42
    static let plus: unichar = 43
    static let hyphen: unichar = 45
    static let period: unichar = 46
    static let openingParenthesis: unichar = 40
    static let closingParenthesis: unichar = 41
    static let lessThan: unichar = 60
    static let greaterThan: unichar = 62
    static let equals: unichar = 61
    static let zero: unichar = 48
    static let nine: unichar = 57
    static let backslash: unichar = 92
    static let closingBracket: unichar = 93
    static let underscore: unichar = 95
    static let backtick: unichar = 96
    static let tilde: unichar = 126
}

extension String {
    func clampedSelection(_ selection: NSRange) -> NSRange {
        let utf16Length = (self as NSString).length
        guard selection.location != NSNotFound else {
            return NSRange(location: utf16Length, length: 0)
        }

        let location = min(max(0, selection.location), utf16Length)
        guard location < utf16Length else {
            return NSRange(location: utf16Length, length: 0)
        }
        guard selection.length > 0 else {
            let composedRange = (self as NSString)
                .rangeOfComposedCharacterSequence(at: location)
            return NSRange(location: composedRange.location, length: 0)
        }

        let (rawEnd, overflowed) = selection.location.addingReportingOverflow(
            selection.length
        )
        let end = min(max(location, overflowed ? utf16Length : rawEnd),
                      utf16Length)
        let rawRange = NSRange(location: location, length: end - location)
        return (self as NSString)
            .rangeOfComposedCharacterSequences(for: rawRange)
    }
}
