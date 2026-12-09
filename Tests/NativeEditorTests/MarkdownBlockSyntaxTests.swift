import Foundation
import XCTest

@testable import NativeEditor

@MainActor
final class MarkdownBlockSyntaxTests: XCTestCase {
    func testUnderlineHeadingsStyleTheirParagraph() {
        let text = "Packing list\n============\n\nBefore we\nleave\n---\nBody"
        let result = MarkdownSyntax.parse(text)
        XCTAssertEqual(roles(in: text, result), [
            "heading(level: 1)=Packing list", "rule=============",
            "heading(level: 2)=Before we\nleave", "rule=---",
        ])
        XCTAssertEqual(result.paragraphRuns.map(\.kind), [
            .heading(level: 1), .heading(level: 2), .heading(level: 2),
        ])
        XCTAssertEqual(result.fontRuns.map(\.headingLevel), [1, 2])
        // Hashes that start an underline heading's text stay visible.
        let tag = "#hashtag\n---\nActive"
        XCTAssertEqual(hidden(in: tag, selection: (tag as NSString).range(of: "Active")), [])
    }

    func testRulesAndFrontmatter() {
        let text = "---\ntitle: Trip\ntags: [a]\n---\nIntro\n\n---\n\n* * *\n- item\n___\n```\n---\n```"
        XCTAssertEqual(roles(in: text, MarkdownSyntax.parse(text)), [
            "rule=---", "rule=* * *", "listMarker=-", "rule=___", "code=```\n---\n```",
        ])
        // Without its closing line, the opening `---` is an ordinary rule.
        XCTAssertEqual(roles(in: "---\ntitle", MarkdownSyntax.parse("---\ntitle")), ["rule=---"])
    }

    func testTimeCalculatorKeepsEqualsLinesAsText() {
        // Calculator notes have no underline headings; `---` stays a rule.
        let text = "Travel\n1h\n=\nNotes\n---\nDay\n==="
        XCTAssertEqual(roles(in: text, MarkdownSyntax.parse(text, timeSums: true)), ["rule=---"])
        let timesheet = "Mon 8h\nTue 7h\n---\n="
        XCTAssertEqual(MarkdownTimeCalculator.sums(
            in: timesheet, result: MarkdownSyntax.parse(timesheet, timeSums: true)
        ).map(\.seconds), [54_000])
        let sums = MarkdownTimeCalculator.sums(
            in: "1h\n30m\n=", result: MarkdownSyntax.parse("1h\n30m\n=", timeSums: true)
        )
        XCTAssertEqual(sums.map(\.seconds), [5_400])
        // Without underline headings, edits above a sum stay incremental.
        let block = "1h\n" + String(repeating: "30m\n", count: 2_000) + "="
        let edited = "2" + block.dropFirst()
        XCTAssertNotNil(MarkdownSyntax.incrementallyParse(
            edited, previousText: block, previousResult: MarkdownSyntax.parse(block, timeSums: true),
            editedRange: NSRange(location: 0, length: 1), changeInLength: 0, timeSums: true
        ))
    }

    func testParenthesisListsEscapesAndClosingHashes() {
        let text = "1) first\n\\*literal\\* `\\*code\\*` \\a\n## Title ##"
        XCTAssertEqual(roles(in: text, MarkdownSyntax.parse(text)), [
            "listMarker=1)", "escape=\\", "escape=\\", "code=`\\*code\\*`",
            "codeMarker=`", "codeMarker=`", "heading(level: 2)=## Title ##",
        ])
        let selection = NSRange(location: 0, length: 0)
        XCTAssertEqual(hidden(in: text, selection: selection), ["\\", "\\", "`", "`", "## ", " ##"])
        XCTAssertEqual(hidden(in: "# C#\n", selection: NSRange(location: 5, length: 0)), ["# "])
        // A backslash in an address is part of it.
        let address = "https://a.com/a\\_b <https://x.y/\\_z>\nActive"
        XCTAssertEqual(hidden(in: address, selection: (address as NSString).range(of: "Active")),
                       ["<", ">"])
    }

    func testLivePreviewHidesRules() {
        let text = "Title\n---\n\n***\n\nEnd"
        let source = text as NSString
        func transparent(at location: Int) -> [String] {
            MarkdownLivePreview.transparentRanges(
                in: text, result: MarkdownSyntax.parse(text),
                snapshot: MarkdownLivePreviewSnapshot(
                    mode: .livePreview, selection: NSRange(location: location, length: 0)
                )
            ).map(source.substring(with:))
        }
        XCTAssertEqual(transparent(at: source.length), ["---", "***"])
        // The caret's line shows its source.
        XCTAssertEqual(transparent(at: 7), ["***"])
        XCTAssertEqual(hidden(in: text, selection: NSRange(location: source.length, length: 0)), [])
    }

    func testLivePreviewHidesAutolinkBrackets() {
        let text = "x\nSee <https://example.com> or https://apple.com"
        let result = MarkdownSyntax.parse(text)
        XCTAssertEqual(
            result.spans.filter { $0.role == .link }.map { (text as NSString).substring(with: $0.range) },
            ["<https://example.com>", "https://apple.com"]
        )
        XCTAssertEqual(hidden(in: text, selection: NSRange(location: 1, length: 0)), ["<", ">"])
    }

    func testCodeInsideQuotesAndListsStaysLiteral() {
        func code(in text: String) -> [String] {
            let source = text as NSString
            return MarkdownSyntax.parse(text).spans.filter { $0.role == .code }
                .map { source.substring(with: $0.range) }
        }
        func hasEmphasis(_ text: String) -> Bool {
            MarkdownSyntax.parse(text).spans.contains { $0.role == .emphasis }
        }
        // In a quote, each line's code starts after its `>`, and the
        // lines keep their quote styling.
        let quoted = "> Before\n> ```\n> let *x* = 1\n> ```\n> After *y*"
        XCTAssertEqual(code(in: quoted), ["```", "let *x* = 1", "```"])
        let result = MarkdownSyntax.parse(quoted)
        XCTAssertEqual(result.paragraphRuns.filter { $0.kind == .blockquote }.count, 5)
        XCTAssertFalse(result.paragraphRuns.contains { $0.kind == .codeBlock })
        XCTAssertEqual(result.spans.filter { $0.role == .emphasis }.count, 1)

        // Deeper list items keep whole-line code blocks.
        let nested = "- a\n  - b\n    ```\n    *x*\n    ```\n"
        XCTAssertEqual(code(in: nested), ["    ```\n    *x*\n    ```"])
        XCTAssertFalse(hasEmphasis(nested))
        // A fence ends with its list item or quote.
        XCTAssertTrue(hasEmphasis("- a\n  ```\n  code\n- *b*"))
        XCTAssertTrue(hasEmphasis("> ```\n> code\n\n*b*"))
        // A backtick fence's info string can't hold backticks.
        XCTAssertTrue(hasEmphasis("``` `js`\n*b*"))
    }

    func testQuotesInListItemsHoldTheirCode() {
        let text = "- > ```\n  > *code*\n  > ```\n- *b*"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        let code = result.spans.filter { $0.role == .code }.map { source.substring(with: $0.range) }
        XCTAssertEqual(code, ["```", "*code*", "```"])
        XCTAssertEqual(result.spans.filter { $0.role == .emphasis }
            .map { source.substring(with: $0.range) }, ["*b*"])
        // A task inside quoted code stays literal text.
        XCTAssertFalse(MarkdownSyntax.parse("> ~~~\n> - [ ] literal\n> ~~~\n").spans.contains {
            if case .taskMarker = $0.role { return true } else { return false }
        })
        // A heading inside quoted code stays literal text.
        XCTAssertFalse(MarkdownSyntax.parse("> ~~~\n> # heading\n> ~~~").spans.contains {
            if case .heading = $0.role { return true } else { return false }
        })
        // A new quote or a blank quote line ends emphasis; one quote doesn't.
        for (text, matches) in [("- > *a\n> b*", false), ("> *a\n>\n> b*", false),
                                ("> *a\n> b*", true)] {
            XCTAssertEqual(MarkdownSyntax.parse(text).spans.contains { $0.role == .emphasis },
                           matches, text)
        }
        // Emphasis can't run from a list quote into the item after it.
        XCTAssertFalse(MarkdownSyntax.parse("- > *a\n- b*").spans.contains { $0.role == .emphasis })
    }

    func testUnclosedBacktickIsLiteralText() {
        let text = "Use `draft *here*\n\n`a` and ``b\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        func ranges(_ role: MarkdownStyleRole) -> [String] {
            result.spans.filter { $0.role == role }.map { source.substring(with: $0.range) }
        }
        XCTAssertEqual(ranges(.code), ["`a`"])
        XCTAssertEqual(ranges(.unclosedCode), ["`draft *here*", "``b"])
        XCTAssertEqual(ranges(.emphasis), ["*here*"])
        let shown = MarkdownSyntax.showingUnclosedCode(
            [source.range(of: "`draft *here*")], in: result
        )
        XCTAssertEqual(shown.spans.filter { $0.role == .code }.map { source.substring(with: $0.range) },
                       ["`draft *here*", "`a`"])
        // Shown as code, the run's Markdown is literal.
        XCTAssertFalse(shown.spans.contains { $0.role == .emphasis })
        let decorated = "Use `~~gone~~ ==hi== [a](b)" as NSString
        let decoratedResult = MarkdownSyntax.parse(decorated as String)
        let run = try? XCTUnwrap(decoratedResult.spans.first { $0.role == .unclosedCode }?.range)
        XCTAssertEqual(MarkdownSyntax.showingUnclosedCode([run ?? NSRange()], in: decoratedResult)
            .spans.map(\.role), [.code])
    }

    func testListAndHeadingEdgeCasesFollowCommonMark() {
        let text = "- - foo\n- * * *\n\nfoo\n14. bar\n\n- Bar\n  ---\n\n> Foo\n> ===\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        func ranges(_ role: MarkdownStyleRole) -> [String] {
            result.spans.filter { $0.role == role }.map { source.substring(with: $0.range) }
        }
        XCTAssertEqual(ranges(.listMarker), ["-", "-", "-", "-"])
        XCTAssertEqual(ranges(.rule), ["* * *", "---", "==="])
        XCTAssertEqual(ranges(.heading(level: 2)), ["Bar"])
        XCTAssertEqual(ranges(.heading(level: 1)), ["Foo"])
    }

    func testListItemLinesWithoutMarkersStayInTheirItem() {
        let text = "- one\n  wrapped\n\n  two\n\n- a\n  - b\n\n    c\n\n  # Heading\nnext\n\n- x\ny\n\nafter\n  indented\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        let runs = result.paragraphRuns.map { run in
            (source.substring(with: run.range).trimmingCharacters(in: .newlines), run.kind)
        }
        let listLines = runs.filter { $0.1 == .list }.map(\.0)
        XCTAssertEqual(listLines, [
            "- one", "  wrapped", "  two", "- a", "  - b", "    c", "  # Heading", "- x", "y",
        ])
        XCTAssertEqual(runs.first { $0.0 == "  indented" }?.1, .indented)
        let continuation = result.paragraphRuns.first {
            source.substring(with: $0.range).hasPrefix("    c")
        }
        XCTAssertEqual(continuation?.contentColumn, 4)
        XCTAssertEqual(continuation?.contentPrefixRange.length, 4)
        XCTAssertEqual(
            result.spans.filter { $0.role == .heading(level: 1) }.map { source.substring(with: $0.range) },
            ["# Heading"]
        )
    }

    func testAHashInAnItemsParagraphStaysText() {
        let text = "- [x] item\n      # still text\n\n- a\n\n      # code\n\n- b\n\n    # Heading"
        let source = text as NSString
        let headings = MarkdownSyntax.parse(text).spans.filter {
            if case .heading = $0.role { return true } else { return false }
        }
        XCTAssertEqual(headings.map { source.substring(with: $0.range) }, ["# Heading"])
    }

    func testContainerIndentationDecidesRulesAndHeadings() {
        let text = ">     ---\n\n10. first\n    * * *\n\n> *first\n> second*\n> ===\n\n- Title\n  =\u{00A0}\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        func ranges(_ role: MarkdownStyleRole) -> [String] {
            result.spans.filter { $0.role == role }.map { source.substring(with: $0.range) }
        }
        XCTAssertEqual(ranges(.rule), ["* * *", "==="])
        XCTAssertEqual(ranges(.listMarker), ["10.", "-"])
        XCTAssertEqual(ranges(.heading(level: 1)), ["*first", "second*"])
        XCTAssertEqual(ranges(.emphasis), ["*first\n> second*"])
    }

    func testCodeSpanContinuesOnTheNextLineOfItsParagraph() {
        let text = "Use `first\nsecond` end\n\n> Quote `a\n> b` c\n\n`open\n\nclose`\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        func ranges(_ role: MarkdownStyleRole) -> [String] {
            result.spans.filter { $0.role == role }.map { source.substring(with: $0.range) }
        }
        XCTAssertEqual(ranges(.code), ["`first", "second`", "`a", "b`"])
        XCTAssertEqual(ranges(.unclosedCode), ["`open", "`"])
    }

    func testCodeSpanOverLinesKeepsItsMarkersAndLineStyles() {
        let text = "Use ``one\n`literal`` end\n\n> Start `a\nend`\n> ===\n"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        func ranges(_ role: MarkdownStyleRole) -> [String] {
            result.spans.filter { $0.role == role }.map { source.substring(with: $0.range) }
        }
        // The backtick that starts the second line is code, not a marker.
        XCTAssertEqual(ranges(.codeMarker), ["``", "``", "`", "`"])
        XCTAssertEqual(hidden(in: text, selection: NSRange(location: source.length, length: 0))
            .filter { $0.contains("`") }, ["``", "``", "`", "`"])
        XCTAssertEqual(result.spans.first { $0.role == .codeMarker && $0.range.location > 4 }?.range,
                       NSRange(location: source.range(of: "`` end").location, length: 2))
        // A line that a code span goes on to still reads as a quote heading.
        XCTAssertEqual(ranges(.heading(level: 1)), ["Start `a", "end`"])
        let end = source.range(of: "end`").location
        XCTAssertEqual(result.paragraphRuns.first { $0.range.location == end }?.kind, .blockquote)
    }

    func testBacktickRunsWithoutPartnersStayFast() {
        var text = ""
        for length in 1...256 { text += String(repeating: "`", count: length) + " x " }
        text += String(repeating: "word ", count: 65_536)
        func seconds(_ text: String) -> TimeInterval {
            let start = Date()
            _ = MarkdownSyntax.parse(text)
            return Date().timeIntervalSince(start)
        }
        XCTAssertEqual(MarkdownSyntax.parse(text).spans.filter { $0.role == .unclosedCode }.count, 1)
        // Searching the rest of the paragraph for each run length took 40
        // times as long as the same note without backticks; now it's 4.
        let plain = seconds(text.replacingOccurrences(of: "`", with: "'"))
        XCTAssertLessThan(seconds(text), plain * 20)
    }

    func testLazyLinesStayInTheirQuote() {
        let text = "> Quoted *a\ncontinued* here\n\nAfter"
        let source = text as NSString
        let result = MarkdownSyntax.parse(text)
        let quoteLines = result.paragraphRuns.filter { $0.kind == .blockquote }
            .map { source.substring(with: $0.range) }
        XCTAssertEqual(quoteLines, ["> Quoted *a\n", "continued* here\n"])
        let lazy = source.range(of: "continued").location
        let lazyRun = result.paragraphRuns.first { $0.range.location == lazy }
        XCTAssertEqual(lazyRun?.isLazyQuote, true)
        XCTAssertEqual(lazyRun.map { source.substring(with: $0.contentPrefixRange) }, "> ")
        // A quote in a list item lends its whole prefix.
        let nested = "- > Quoted\nmore" as NSString
        let nestedRun = MarkdownSyntax.parse(nested as String).paragraphRuns.last
        XCTAssertEqual(nestedRun?.isLazyQuote, true)
        XCTAssertEqual(nestedRun.map { nested.substring(with: $0.contentPrefixRange) }, "- > ")
        // A lazy line with only the outer `>` keeps the inner alignment.
        let inner = "> > a\n> b\nc" as NSString
        XCTAssertEqual(MarkdownSyntax.parse(inner as String).paragraphRuns.dropFirst()
            .map { inner.substring(with: $0.contentPrefixRange) }, ["> > ", "> > "])
        // Pipe lines that continue a quote stay in it; later ones are a table.
        let piped = "> quoted\nA | B\n--- | ---\n\nC | D\n--- | ---"
        let pipedResult = MarkdownSyntax.parse(piped)
        XCTAssertEqual(pipedResult.paragraphRuns.filter { $0.kind == .blockquote }.count, 3)
        XCTAssertEqual(pipedResult.tables.map { (piped as NSString).substring(with: $0.range) },
                       ["C | D\n--- | ---"])
        // U+2028 stays inside a line, so it can't close a fence.
        let separated = "~~~\nb\u{2028}~~~\n*x*\n~~~\nTail"
        XCTAssertEqual(MarkdownSyntax.parse(separated).spans.filter { $0.role == .emphasis }, [])
        XCTAssertEqual(result.spans.filter { $0.role == .emphasis }
            .map { source.substring(with: $0.range) }, ["*a\ncontinued*"])
        // Text that starts or ends a quote is a separate paragraph.
        for text in ["A *word\n> continues*", "> A *word\n\ncontinues*",
                     "> A *word\n- continues*"] {
            XCTAssertFalse(MarkdownSyntax.parse(text).spans.contains { $0.role == .emphasis },
                           text)
        }
    }

    func testIncrementalEditsMatchFullParse() {
        let edits: [(String, String, String)] = [
            ("Intro\n\nTitle\nTail", "Tail", "==="),
            ("Intro\n\nTitle\n===\nTail", "===", "x"),
            ("Intro\n\nTitle\n===\nTail", "Title", ""),
            ("Intro\n\nTitle\nmore\n===\n\nTail", "Title", "- Title"),
            ("Intro\n\n\nTitle\n===\n\nTail", "\n\n\nTitle", "\n\nAbove\nTitle"),
            ("- item\n\nTitle\n---\nTail", "\n\nTitle", "\nTitle"),
            ("- item\nTitle\n---\nTail", "- item", "item"),
            ("Para\n\n---\nTail", "\n\n---", "\n---"),
            ("Para\n\nnext\n---\nTail", "Para\n\n", "Para\n"),
            ("Para\nnext\n\n---\nTail", "next\n\n", "next\n"),
            ("Intro\n\n- a\n- b\n---\n\nTail", "- b", "- bb"),
            ("---\ntitle: x\n--\nBody\n---\n", "--\nBody", "---\nBody"),
            ("Text\n\\* one\nTail", "\\* one", "\\* two \\_"),
            ("> a\nlazy *b*\n\nTail", "> a", "a"),
            ("a\nlazy *b*\n\nTail", "a\n", "> a\n"),
            ("> ```\n> *code*\n> ```\nTail *x*", "> ```\n> *code*", "> ```\n*code*"),
            ("> ```\n> *code*\n\nTail *x*", "\n\nTail", "\n> Tail"),
            ("- a\n  ```\n  code\n- *b*", "- *b*", "  *b*"),
            ("> a\nlazy\nmore *b*\n\nTail", "> a", ">> a"),
            ("- > a\nlazy *b*\n\nTail", "- > a", "- a"),
            ("- > ```\n  > *c*\n  > ```\nTail *x*", "- > ```", "- ```"),
            ("- a\nTail *x*", "- a", "- > ```"),
            ("`open\ntail\n`end\n[Live](a.md)`", "tail", "> ~~~"),
            ("- a\n\n  b\n\nTail", "- a", "a"),
            ("a\n\n  b\n\n  c *x*", "a\n", "- a\n"),
            ("- a\n\n  b\n\n  c", "\n\n  c", "\n\nc"),
            ("- a\n  - b\n\n    c\nTail", "  - b", "  b"),
            ("[a]:\n  one.md\n\n[a] *x*", "one.md", "one.md 'T'"),
            ("[a]:\n  one.md\nTitle\n===\n", "  one.md", "  one.md \"t"),
            ("[a]: one.md\n\"title\"\nText *x*", "\"title\"", "\"title"),
            ("[a]:\n  one.md\n\n[a]", "[a]:\n", "[b]:\n"),
            ("Intro\n[a]:\n  one.md\n===\n", "Intro\n", "Intro\n\n"),
            ("[x]:\n```\n[s](u)\n```\n\n[x]", "[x]:", "[x]: a"),
            ("[x]: a.md\n## One\n## Two *x*\n", "## Two", "## Two!"),
            ("- a\n\n\u{2029}\r>", "\n\n\u{2029}", "\nA\n\u{2029}"),
        ]
        for (previous, target, replacement) in edits {
            let edit = (previous as NSString).range(of: target)
            XCTAssertNotEqual(edit.location, NSNotFound, target)
            let text = (previous as NSString).replacingCharacters(in: edit, with: replacement)
            guard let update = MarkdownSyntax.incrementallyParse(
                text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
                editedRange: NSRange(location: edit.location, length: replacement.utf16.count),
                changeInLength: replacement.utf16.count - edit.length
            ) else { continue }
            XCTAssertEqual(update.result, MarkdownSyntax.parse(text), "\(previous) → \(text)")
        }
    }

    func testEveryEditNearUnderlinesMatchesFullParse() {
        var incremental = 0
        for base in [
            "Intro *a\n\nTitle\nmore\n===\n- item\nlazy\n---\n\nPara\n\n***\n> q\n--\nEnd",
            "---\ntitle: x\n---\nOne\n--\n```\nTwo\n---\n```\nThree\n    four\n==\n",
            "# Head\nBody\n---\n1) a\n2) b\n\nx\\*y\n___\n| a |\n| - |\nz\n---",
        ] {
        let source = base as NSString
        for location in 0...source.length {
            for (deleted, inserted) in [(0, "="), (0, "-"), (0, "\n"), (0, "x"), (0, "- "),
                                        (1, ""), (1, "\n"), (2, "")]
            where location + deleted <= source.length {
                let edit = NSRange(location: location, length: deleted)
                let text = source.replacingCharacters(in: edit, with: inserted)
                guard let update = MarkdownSyntax.incrementallyParse(
                    text, previousText: base, previousResult: MarkdownSyntax.parse(base),
                    editedRange: NSRange(location: location, length: inserted.utf16.count),
                    changeInLength: inserted.utf16.count - deleted
                ) else { continue }
                incremental += 1
                XCTAssertEqual(update.result, MarkdownSyntax.parse(text),
                               "\(base.debugDescription) → \(text.debugDescription)")
            }
        }
        }
        XCTAssertGreaterThan(incremental, 300)
    }

    func testTypingFarFromHeadingsStaysIncremental() throws {
        let previous = "Title\n===\n\n" + String(repeating: "Ordinary paragraph.\n\n", count: 5_000)
            + "Last paragraph."
        let target = (previous as NSString).range(of: "Last paragraph")
        let text = (previous as NSString).replacingCharacters(in: target, with: "Last bright paragraph")
        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
            editedRange: NSRange(location: target.location, length: 21), changeInLength: 7
        ))
        XCTAssertLessThan(update.invalidatedRange.length, 256)
        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
    }

    private func roles(in text: String, _ result: MarkdownSyntaxResult) -> [String] {
        result.spans.map { "\($0.role)=\((text as NSString).substring(with: $0.range))" }
    }

    private func hidden(in text: String, selection: NSRange) -> [String] {
        MarkdownLivePreview.hiddenRanges(
            in: text, result: MarkdownSyntax.parse(text),
            snapshot: MarkdownLivePreviewSnapshot(mode: .livePreview, selection: selection)
        ).map { (text as NSString).substring(with: $0) }
    }
}
