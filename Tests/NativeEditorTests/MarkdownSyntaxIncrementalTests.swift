import Foundation
import XCTest

@testable import NativeEditor

@MainActor
final class MarkdownSyntaxIncrementalTests: XCTestCase {
    func testTypingOutsideLinkExclusionsStaysBounded() throws {
        for prefix in ["---\naliases: [Sky]\n---\n\n",
                       "<!-- Hidden [[Sky]]\ncontinued -->\n\n",
                       "Heading\n---\n\n", "Before\n\n---\n\n"] {
            let previous = prefix + String(repeating: "Ordinary paragraph.\n\n", count: 5_000)
                + "Last paragraph."
            let update = try check(previous: previous, target: "Last paragraph",
                                   replacement: "Last bright paragraph")
            XCTAssertLessThan(update.invalidatedRange.length, 256)
        }
    }

    func testLinkContextEditsMatchFullParse() throws {
        for (previous, target, replacement) in [
            ("Start\n<!-- hidden\n[[Sky]]\n-->\n[[Moon]]\nTail", "hidden", "visible"),
            ("Start\n<!-- hidden\n[[Sky]]\n-->\n[[Moon]]\nTail", "-->", ""),
            ("Start\n<!-- hidden\n[[Sky]]", "hidden", "bright"),
            ("Start\nwords\n[[Sky]]\nTail", "words", "<!-- words"),
            ("Start\n<!-- hidden\n[[Sky]]\nTail", "[[Sky]]", "--> [[Sky]]"),
            ("---\naliases: [Sky]\n---\n[[Moon]]\nTail", "aliases", "names"),
            ("---\naliases: [Sky]\n---\n[[Moon]]\nTail", "---\n[[Moon]]", "\n[[Moon]]"),
            ("Before\n\n---\n[[Sky]]\n---\nTail", "[[Sky]]", "[[Moon]]"),
            ("```\n<!-- example\n```\n[[Sky]]\nTail", "Tail", "Bright tail"),
        ] {
            _ = try check(previous: previous, target: target, replacement: replacement)
        }
    }

    func testTaskMarkersStayInLiteralMarkdown() {
        let text = "- [ ] Open\n1. [x] Done\n> + [X] Quoted\n"
            + "\\- [x] Escaped\n- \\[x] Escaped marker\n"
            + "```\n- [x] Code\n```\n| Task |\n| --- |\n| - [x] Cell |"
        let tasks = MarkdownSyntax.parse(text).spans.compactMap { span -> Bool? in
            if case let .taskMarker(checked) = span.role { return checked }
            return nil
        }
        XCTAssertEqual(tasks, [false, true, true])
        XCTAssertEqual((text as NSString).substring(with:
            MarkdownSyntax.parse(text).spans.first {
                $0.role == .taskMarker(checked: false)
            }!.range), "[ ]")
    }

    func testEmphasisSpansSoftBreaksButNotSeparateBlocks() {
        for marker in ["**", "__", "*", "_"] {
            for newline in ["\n", "\r\n"] {
                let text = "\(marker)first\(newline)second\(marker)"
                let emphasis = MarkdownSyntax.parse(text).spans.filter {
                    $0.role == .strong || $0.role == .emphasis
                }
                XCTAssertEqual(emphasis.map(\.range),
                               [NSRange(location: 0, length: text.utf16.count)])
            }
            for boundary in ["\n\n", "\n \t\n", "\r\n\r\n",
                             "\n# Heading\n", "\n```\ncode\n```\n", "\n- "] {
                let text = "\(marker)first\(boundary)second\(marker)"
                XCTAssertFalse(MarkdownSyntax.parse(text).spans.contains {
                    $0.role == .strong || $0.role == .emphasis
                }, text)
            }
        }
    }

    func testEmphasisFollowsCommonMarkDelimiterRules() {
        let cases: [(String, [String])] = [
            // Punctuation inside the run's neighbours decides who can open.
            ("a*\"foo\"*", []),
            ("*€*charlie", []),
            ("*(*foo*)*", ["em *(*foo*)*", "em *foo*"]),
            ("snake_case_name", []),
            // Leftover markers stay literal, and the inner ones match.
            ("**foo*", ["em *foo*"]),
            ("*foo**", ["em *foo*"]),
            ("***foo***", ["em ***foo***", "strong **foo**"]),
            ("***foo** bar*", ["em ***foo** bar*", "strong **foo**"]),
            ("foo***bar***baz", ["em ***bar***", "strong **bar**"]),
            // The "rule of 3": runs of 1 and 2 that can both open and close.
            ("*foo**bar**baz*", ["em *foo**bar**baz*", "strong **bar**"]),
            ("a**b****c", []),
            // A closer drops the openers between it and its match.
            ("*foo _bar* baz_", ["em *foo _bar*"]),
            // Links: the label is parsed alone, the destination not at all.
            ("*[foo*](/u)", []),
            ("*foo [*bar*](/u)*", ["em *foo [*bar*](/u)*", "em *bar*"]),
            ("[a *b](c*)", []),
            ("*see https://example.com/a*b*", ["em *see https://example.com/a*b*"]),
            // A title right after `<…>` makes the link invalid.
            ("*[x*](<u>\"t\")", ["em *[x*"]),
            // CommonMark whitespace leaves out the vertical tab.
            ("T *\u{000B}a*", ["em *\u{000B}a*"]),
            // Deep nesting stays exact.
            (String(repeating: "*", count: 40) + "x" + String(repeating: "*", count: 40),
             (0..<20).map { depth in
                 "strong " + String(repeating: "*", count: 40 - 2 * depth) + "x"
                     + String(repeating: "*", count: 40 - 2 * depth)
             }),
        ]
        for (text, expected) in cases {
            let source = text as NSString
            let spans = MarkdownSyntax.parse(text).spans.compactMap { span -> String? in
                switch span.role {
                case .emphasis: return "em " + source.substring(with: span.range)
                case .strong: return "strong " + source.substring(with: span.range)
                default: return nil
                }
            }
            XCTAssertEqual(spans.sorted(), expected.sorted(), text)
        }
    }

    func testUnclosedBoldInLargeNoteStopsAtParagraphBoundary() throws {
        let previous = "Intro\n\nfirst\nsecond\n\n"
            + String(repeating: "Unrelated paragraph.\n\n", count: 24_000)
        let update = try check(previous: previous, target: "first",
                               replacement: "**first")
        XCTAssertLessThan(update.invalidatedRange.length, 256)
        XCTAssertFalse(update.result.spans.contains { $0.role == .strong })
    }

    func testParagraphBoundaryEditsUpdateMultilineBold() throws {
        for (previous, target, replacement) in [
            ("**first\n\nsecond**\n\nTail", "\n\n", "\n"),
            ("**first\nsecond**\n\nTail", "\n", "\n\n"),
            ("**first\n \t\nsecond**\n\nTail", " \t", "middle"),
            ("**first\n# Heading\nsecond**\n\nTail", "# ", ""),
        ] {
            _ = try check(previous: previous, target: target, replacement: replacement)
        }
    }

    func testOrdinaryUnicodeEditMatchesFullParseAndShiftsLaterSyntax() throws {
        let previous = "# Before\n\nA café paragraph.\n\n[After](url)\n"
        let edit = (previous as NSString).range(of: "café")
        let replacement = "bright 🪐"
        let text = (previous as NSString).replacingCharacters(
            in: edit,
            with: replacement
        )
        let editedRange = NSRange(
            location: edit.location,
            length: (replacement as NSString).length
        )

        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text,
            previousText: previous,
            previousResult: MarkdownSyntax.parse(previous),
            editedRange: editedRange,
            changeInLength: editedRange.length - edit.length
        ))

        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
        XCTAssertEqual(
            update.invalidatedRange,
            (text as NSString).lineRange(for: editedRange)
        )
        XCTAssertLessThan(update.invalidatedRange.length, (text as NSString).length)
    }

    func testDeletionMatchesFullParseWithParagraphMetadataOnBothSides() throws {
        let previous = "# Heading\n  Indented ordinary words\n> Quote\n"
        let edit = (previous as NSString).range(of: " ordinary")
        let text = (previous as NSString).replacingCharacters(
            in: edit,
            with: ""
        )
        let editedRange = NSRange(location: edit.location, length: 0)

        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text,
            previousText: previous,
            previousResult: MarkdownSyntax.parse(previous),
            editedRange: editedRange,
            changeInLength: -edit.length
        ))

        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
    }

    func testLineLocalHeadingAndLinkEditMatchesFullParse() throws {
        let previous = "Intro\n[old](url)\nTail"
        let edit = (previous as NSString).range(of: "[old](url)")
        let replacement = "## [new](other)"
        let text = (previous as NSString).replacingCharacters(
            in: edit,
            with: replacement
        )
        let editedRange = NSRange(
            location: edit.location,
            length: (replacement as NSString).length
        )

        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text,
            previousText: previous,
            previousResult: MarkdownSyntax.parse(previous),
            editedRange: editedRange,
            changeInLength: editedRange.length - edit.length
        ))

        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
    }

    func testUnicodeSeparatorUsesTheFullParserLineBoundary() throws {
        let previous = "first\u{2028}ordinary text\n# After"
        let edit = (previous as NSString).range(of: "ordinary")
        let replacement = "changed"
        let text = (previous as NSString).replacingCharacters(
            in: edit,
            with: replacement
        )
        let editedRange = NSRange(
            location: edit.location,
            length: (replacement as NSString).length
        )

        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text,
            previousText: previous,
            previousResult: MarkdownSyntax.parse(previous),
            editedRange: editedRange,
            changeInLength: editedRange.length - edit.length
        ))

        XCTAssertEqual(update.invalidatedRange.location, 0)
        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
    }

    func testFormattingAndNewlinesReuseUnaffectedSuffix() throws {
        for (previous, target, replacement) in [
            ("Intro\nordinary words\nTail", " ", "\n"),
            ("Intro\n**bold words**\nTail", "words", "bright 🪐 words"),
            ("Intro\n`code` and ~~old~~\nTail", "old", "new"),
            ("Intro\nplain words\nTail", "words", "**words**"),
            ("Intro\nfirst\nsecond\nTail", "first\nsecond", "joined"),
            ("Intro\n*opening\nmiddle words\nclosing*\nTail", "words", "paragraph"),
            ("Intro\n```\ncode\n```\nTail", "code", "other code"),
        ] {
            let update = try check(previous: previous, target: target,
                                   replacement: replacement)
            XCTAssertLessThan(NSMaxRange(update.invalidatedRange),
                              (previous as NSString).length
                                + (replacement as NSString).length
                                - (target as NSString).length)
        }
    }

    func testChangedContextExtendsPastTheEditedLine() throws {
        let update = try check(
            previous: "Intro\n**opening**\nmiddle\nclosing**\nTail",
            target: "**opening**", replacement: "**opening"
        )
        XCTAssertGreaterThan(update.invalidatedRange.length, "**opening\n".utf16.count)
        // A blank line terminates unmatched inline context.
        _ = try check(previous: "*open\n\nplain\nTail", target: "plain",
                      replacement: "plain*")
        _ = try check(previous: "Intro\n```\ncode\n```\nTail", target: "code\n```",
                      replacement: "code")
    }

    func testLongUnclosedContextKeepsFullParseFallback() {
        let previous = "Intro\nplain\n" + String(repeating: "ordinary line\n", count: 6000)
        let edit = (previous as NSString).range(of: "plain")
        let replacement = "```\nplain"
        let text = (previous as NSString).replacingCharacters(in: edit, with: replacement)
        XCTAssertNil(MarkdownSyntax.incrementallyParse(
            text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
            editedRange: NSRange(location: edit.location, length: replacement.utf16.count),
            changeInLength: replacement.utf16.count - edit.length
        ))
    }

    func testBoundaryEditsMatchFullParserIncludingCachedContext() throws {
        let samples = [
            "# Head\n**bold** and _word_\nTail\n",
            "*open\n\nmiddle\nclose*\nTail",
            "```\ncode\n```\n`inline`\nTail",
            "~~~\ncode\n~~~\n~~strike~~\nTail",
            "\\*literal* e\u{0301} 🪐\n==mark==\nTail",
            "unmatched *opener\ntext\n",
            "**first\n \t\nsecond**\n\nTail",
            "**first\n# Heading\nsecond**\n\nTail",
            "**first\n- second**\n\nTail",
            "`a`\n```\nb\n```\n`c`",
            "a*\"foo\"* (*x*)\n***foo** bar*\nTail",
            "*foo _bar* baz_\n*[a*](/u) [b](/*c*)\nTail",
            "before `\n*![x*](/u) end\nTail",
            "before `\n\n*[x*](/u) end\nTail",
            "a `\nb` *[x*](/u)\n*[y*](/v)\nTail",
            "before `\n",
            "a \\```\n*[x*](/u) b\nTail",
            "> *q\nlazy* x\n> ```\n> *c*\n> ```\nTail",
            "- a\n  ```\n  *c*\n- *b*\n> - d\n>   e*\nTail",
            "- > *q\nlazy* x\n  > ```\n  > *c*\n- > *d*\nTail",
            "`open\ntail\n`end\n[Live](a.md)`",
            "`<!--\n\n~~~\n*x*\n~~~\nTail",
            "> > *a\n> b\nc* d\n- > *e\n> f*\nTail",
            "> q\nA | B\n--- | ---\nC | D\n\nA | B\n--- | ---\nTail",
            "~~~\nb\u{2028}~~~\n*x*\n~~~\nTail",
            "Use `draft *a*\n`b` ``c\nTail",
            "- - foo\n- * * *\nfoo\n14. bar\n- Bar\n  ---\n> Foo\n> ===\nTail",
            "- Title\n  \u{00A0}\n10. a\n    * * *\n>     ---\nTail",
            "Use `first\nsecond` *x*\n> *a\n> b*\n> ===\nTail",
        ]
        for previous in samples {
            let previousResult = MarkdownSyntax.parse(previous)
            var offsets = [0]
            for scalar in previous.unicodeScalars {
                offsets.append(offsets.last! + scalar.utf16.count)
            }
            for index in offsets.indices {
                for replacement in ["x", " ", "\n", "**", "`", "", "\n~~~\n", "_", "\"", "> ", "```"] {
                    let end = offsets[min(index + 1, offsets.count - 1)]
                    let edit = NSRange(location: offsets[index], length: end - offsets[index])
                    let text = (previous as NSString).replacingCharacters(in: edit, with: replacement)
                    let incremental = MarkdownSyntax.incrementallyParse(
                        text, previousText: previous, previousResult: previousResult,
                        editedRange: NSRange(location: edit.location, length: replacement.utf16.count),
                        changeInLength: replacement.utf16.count - edit.length
                    )
                    // An edit that underlines the line above it or reaches a
                    // table reparses fully.
                    if incremental == nil {
                        let full = MarkdownSyntax.parse(text)
                        if full.spans.contains(where: { $0.role == .rule })
                            || !full.tables.isEmpty || !previousResult.tables.isEmpty { continue }
                    }
                    let message = "source=\(previous.debugDescription), edit=\(edit), replacement=\(replacement.debugDescription)"
                    let update = try XCTUnwrap(incremental, message)
                    XCTAssertEqual(update.result, MarkdownSyntax.parse(text), message)
                }
            }
        }
    }

    func testBacktickEditsFollowTheParagraphOfTheirCodeSpan() throws {
        // `a` can't pair with `b`: the list item ends its paragraph, so the
        // span runs from `b` to `c`.
        try check(previous: "a`\n- b`\nc`", target: "a", replacement: "aa")
        // A backtick in one item of a long list reparses only that item.
        let list = String(repeating: "- ordinary item text with a little more prose.\n", count: 2_000)
        let location = (list as NSString).length / 2 + 10
        let text = (list as NSString).replacingCharacters(
            in: NSRange(location: location, length: 0), with: "`n` "
        )
        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text, previousText: list, previousResult: MarkdownSyntax.parse(list),
            editedRange: NSRange(location: location, length: 4), changeInLength: 4
        ))
        XCTAssertLessThan(update.invalidatedRange.length, 256)
        XCTAssertEqual(update.result, MarkdownSyntax.parse(text))
    }

    func testUnderlineBelowParagraphContinuationsReparsesTheHeading() throws {
        // `2.` can't interrupt a paragraph, and a backtick fence can't have
        // a backtick after it, so both lines continue the paragraph above.
        for previous in ["Title\n2. more\n\n---", "Title\n```a`b\n\n==="] {
            let edit = (previous as NSString).range(of: "\n\n")
            let text = (previous as NSString).replacingCharacters(in: edit, with: "\n")
            let update = MarkdownSyntax.incrementallyParse(
                text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
                editedRange: NSRange(location: edit.location, length: 1), changeInLength: -1
            )
            if let update { XCTAssertEqual(update.result, MarkdownSyntax.parse(text), previous) }
        }
    }

    @discardableResult
    func testBackticksAroundACommentFollowTheLinkParser() throws {
        // The link parser skips the comment, so its backticks pair with
        // runs on the next line, which the styling pairs differently.
        for (previous, location, length, replacement) in [
            ("]<!--`-->`\n<!--`", 1, 1, ""),
            ("<!--`-->`[](\n`", 5, 0, ""),
            ("<!--``-->``\n```", 13, 0, "\""),
            ("<!--```-->```\n\n", 14, 1, ""),
            ("<!--`-->`\n\n", 10, 0, "\""),
        ] {
            let text = (previous as NSString).replacingCharacters(
                in: NSRange(location: location, length: length), with: replacement)
            let update = MarkdownSyntax.incrementallyParse(
                text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
                editedRange: NSRange(location: location, length: replacement.utf16.count),
                changeInLength: replacement.utf16.count - length)
            if let update { XCTAssertEqual(update.result, MarkdownSyntax.parse(text), previous) }
        }
        // Past the paragraph that holds them, typing stays local.
        let note = "<!--`-->`x`\n\n" + String(repeating: "Ordinary paragraph.\n\n", count: 40) + "Tail"
        let update = try check(previous: note, target: "Tail", replacement: "Tails")
        XCTAssertLessThan(update.invalidatedRange.length, 64)
    }

    func testDefinitionEditsRestyleReferencesElsewhere() throws {
        let filler = String(repeating: "Ordinary paragraph.\n\n", count: 400)
        let note = "See [plan] and [map][].\n\n" + filler + "[plan]: Plan.md\n"
        // Adding, removing or renaming a definition changes references far
        // away, so those edits parse the whole note.
        for (target, replacement) in [("[plan]: Plan.md", "[plans]: Plan.md"),
                                      ("[plan]: Plan.md", "[plan] Plan.md"),
                                      ("Plan.md\n", "Plan.md\n[map]: Map.png\n"),
                                      ("Ordinary paragraph.\n\n[plan]", "Ordinary paragraph.\n[plan]")] {
            let edit = (note as NSString).range(of: target)
            let text = (note as NSString).replacingCharacters(in: edit, with: replacement)
            let update = MarkdownSyntax.incrementallyParse(
                text, previousText: note, previousResult: MarkdownSyntax.parse(note),
                editedRange: NSRange(location: edit.location, length: replacement.utf16.count),
                changeInLength: replacement.utf16.count - edit.length)
            XCTAssertNil(update, replacement)
        }
        // Other edits stay local and see definitions outside what they parse.
        let update = try check(previous: note, target: "See [plan]", replacement: "See [Plan]")
        XCTAssertLessThan(update.invalidatedRange.length, 256)
        _ = try check(previous: note, target: "[plan]: Plan.md", replacement: "[plan]: Plans.md")
        _ = try check(previous: note, target: "and [map][]", replacement: "and [plan][]")
    }

    private func check(
        previous: String, target: String, replacement: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> MarkdownSyntaxIncrementalResult {
        let edit = (previous as NSString).range(of: target)
        let text = (previous as NSString).replacingCharacters(in: edit, with: replacement)
        let update = try XCTUnwrap(MarkdownSyntax.incrementallyParse(
            text, previousText: previous, previousResult: MarkdownSyntax.parse(previous),
            editedRange: NSRange(location: edit.location, length: replacement.utf16.count),
            changeInLength: replacement.utf16.count - edit.length
        ), file: file, line: line)
        XCTAssertEqual(update.result, MarkdownSyntax.parse(text), file: file, line: line)
        return update
    }
}
