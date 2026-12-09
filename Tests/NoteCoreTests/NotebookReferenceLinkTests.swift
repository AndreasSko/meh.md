import Foundation
import XCTest
import TestSupport

@testable import NoteCore

@MainActor
final class NotebookReferenceLinkTests: XCTestCase {
    private func shown(_ text: String) -> [String] {
        NotebookLinkParser.parse(text).map {
            "\($0.form) \((text as NSString).substring(with: $0.range)) -> \($0.destination)"
        }
    }

    func testReferencesTakeTheirDefinitionsDestination() {
        let text = """
        See [the plan][Plan], [plan][] and [PLAN], or ![a map][map].

        [plan]: Projects/Plan.md "The plan"
        [map]: <Maps/City map.png>
        """
        XCTAssertEqual(shown(text), [
            "reference [the plan][Plan] -> Projects/Plan.md",
            "reference [plan][] -> Projects/Plan.md",
            "reference [PLAN] -> Projects/Plan.md",
            "reference ![a map][map] -> Maps/City map.png",
            #"definition [plan]: Projects/Plan.md "The plan" -> Projects/Plan.md"#,
            "definition [map]: <Maps/City map.png> -> Maps/City map.png",
        ])
        let links = NotebookLinkParser.parse(text)
        XCTAssertEqual(links[0].destinationRange, links[4].destinationRange)
        XCTAssertEqual(links[0].label, "the plan")
        XCTAssertTrue(links[3].isEmbed)
    }

    func testOnlyDefinedLabelsAreReferences() {
        XCTAssertEqual(shown("[missing] and [text][missing]\n\n[x]: a.md"), [
            "definition [x]: a.md -> a.md",
        ])
        // The first definition of a label wins; labels match without case
        // and with runs of spaces as one.
        XCTAssertEqual(shown("[Big   Plan]\n\n[big plan]: one.md\n[BIG PLAN]: two.md"), [
            "reference [Big   Plan] -> one.md",
            "definition [big plan]: one.md -> one.md",
            "definition [BIG PLAN]: two.md -> two.md",
        ])
    }

    func testDefinitionsNeedAParagraphStartAndNothingAfterThem() {
        XCTAssertEqual(shown("text\n[a]: one.md\n\n[b]: two.md tail\n[c]: three.md 'title' tail"), [])
        // Definitions follow each other, and in lists and quotes.
        XCTAssertEqual(shown("[a]: one.md\n[b]: two.md\n- [c]: three.md\n> [d]: four.md"), [
            "definition [a]: one.md -> one.md",
            "definition [b]: two.md -> two.md",
            "definition [c]: three.md -> three.md",
            "definition [d]: four.md -> four.md",
        ])
    }

    func testDefinitionsGoOnOverLines() {
        let text = "[a]:\n  one.md\n  \"Title\nmore\"\n[b\nlabel]: two.md\n'Not a title' tail\n[c]: three.md\n\n[a] [b label] [c]"
        XCTAssertEqual(shown(text), [
            "definition [a]:\n  one.md\n  \"Title\nmore\" -> one.md",
            "definition [b\nlabel]: two.md -> two.md",
            "reference [a] -> one.md",
            "reference [b label] -> two.md",
        ])
        // A title with text after it isn't part of the definition. It
        // starts a paragraph, so `[c]: three.md` is text and `[c]` too.
        XCTAssertEqual(NotebookLinkParser.headings(in: "[a]:\n  one.md\nTitle\n===\n\nNext\n---"), ["Title", "Next", "Title#Next"])
        XCTAssertEqual(NotebookLinkParser.headings(in: "[a]:\n  one.md\n===\n\nNext\n---"), ["Next"])
    }

    func testADefinitionEndsWhereABlockInterruptsIt() {
        // The fence is code, not the definition's destination.
        XCTAssertEqual(shown("[x]:\n```\n[s](u.md)\n```\n\n[x]"), [])
        XCTAssertEqual(NotebookLinkParser.headings(in: "[x]:\n---\n"), ["[x]:"])
        XCTAssertEqual(shown("[x]:\n# a.md\n\n[x]\n\n[y]:\n> b.md\n\n[y]\n\n[z]:\n- c.md\n\n[z]"), [])
        // A block tag ends the paragraph; another tag is a destination, and
        // so are backticks that can't open a fence.
        XCTAssertEqual(shown("[x]:\n<div>\n\n[x]"), [])
        XCTAssertEqual(shown("[x]:\n<foo>\n\n[x]"), ["definition [x]:\n<foo> -> foo", "reference [x] -> foo"])
        XCTAssertEqual(shown("[x]:\n```a`b\n\n[x]"), ["definition [x]:\n```a`b -> ```a`b", "reference [x] -> ```a`b"])
        // An angle destination can't go on over lines, even after `\`.
        XCTAssertEqual(shown("[x]: <a\\\nb>\n\n[x]"), [])
    }

    func testDeeplyNestedLinksStayFast() {
        let depth = 4_000
        let text = String(repeating: "[a ", count: depth) + "x" + String(repeating: "](u)", count: depth)
        let start = Date()
        XCTAssertEqual(NotebookLinkParser.parse(text).count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        let angles = String(repeating: "[a", count: depth) + String(repeating: "<b>", count: depth)
            + "x" + String(repeating: "]", count: depth) + "(u)"
        let angleStart = Date()
        _ = NotebookLinkParser.parse(angles)
        XCTAssertLessThan(Date().timeIntervalSince(angleStart), 1)
    }

    func testAnInnerLinkWins() {
        XCTAssertEqual(shown("[a [b](in.md) c](out.md) and ![x [y](in.md)](pic.png)"), [
            "inline [b](in.md) -> in.md",
            "inline ![x [y](in.md)](pic.png) -> pic.png",
            "inline [y](in.md) -> in.md",
        ])
        XCTAssertEqual(shown("[a [b] c][b]\n\n[b]: ref.md"), [
            "reference [b] -> ref.md",
            "reference [b] -> ref.md",
            "definition [b]: ref.md -> ref.md",
        ])
        XCTAssertEqual(shown("[a <https://x.example> b](out.md)"), [
            "inline [a <https://x.example> b](out.md) -> out.md",
        ])
        // A space in a bare destination works only in this editor, so that
        // link doesn't win over a CommonMark one around it.
        XCTAssertEqual(shown("[outer [b](one(two three))](out.md)"), [
            "inline [outer [b](one(two three))](out.md) -> out.md",
        ])
        XCTAssertEqual(shown("[outer [b](<one two>)](out.md)"), [
            "inline [b](<one two>) -> one two",
        ])
    }

    func testFootnotesCodeAndInlineLinksAreNotReferences() {
        let text = """
        A note[^1], `[a]` and [a](inline.md).

        ```
        [b]: fenced.md
        ```
        [^1]: A footnote.

        [a]: defined.md
        """
        XCTAssertEqual(shown(text), [
            "inline [a](inline.md) -> inline.md",
            "definition [a]: defined.md -> defined.md",
        ])
    }

    func testADefinitionsTitleIsText() {
        // `<!--` and a backtick there start no comment or code span.
        XCTAssertEqual(shown("[a]: one.md \"<!-- `\"\n\n[a] and [[Wiki]] `code`"), [
            #"definition [a]: one.md "<!-- `" -> one.md"#,
            "reference [a] -> one.md",
            "inline [[Wiki]] -> Wiki",
        ])
    }

    func testTaskBoxesStayTasks() {
        XCTAssertEqual(shown("- [x] Done\n- [ ] Open\n> 1. [X] Quoted\n- [x][] Link\n\n[x]: x.md\n[ ]: y.md"), [
            "reference [x][] -> x.md",
            "definition [x]: x.md -> x.md",
        ])
    }

    func testHeadingsLeaveOutDefinitions() {
        // As in the editor, an underline below a definition is text.
        XCTAssertEqual(NotebookLinkParser.headings(in: "[a]: one.md\n===\n\nTitle\n---"), ["Title"])
    }

    func testLabelsFoldCaseLikeUnicode() {
        // Dotless `ı` folds to itself, not to `i`; `ẞ` folds to `ss`.
        XCTAssertEqual(shown("[I] [SS]\n\n[ı]: Wrong.md\n[i]: Right.md\n[ẞ]: Sharp.md").prefix(2), [
            "reference [I] -> Right.md",
            "reference [SS] -> Sharp.md",
        ])
    }

    func testALabelHoldsBackticks() {
        XCTAssertEqual(shown("[Read][label `tag`]\n\n[label `tag`]: Target.md").first,
                       "reference [Read][label `tag`] -> Target.md")
        // Like link text, a label ends with its line.
        XCTAssertEqual(shown("[Read][a\n# b]\n\n[a # b]: Target.md"),
                       ["definition [a # b]: Target.md -> Target.md"])
        XCTAssertEqual(shown("[Read][a\\\n# b]\n\n[a\\ # b]: Target.md"),
                       ["definition [a\\ # b]: Target.md -> Target.md"])
    }

    func testABackslashDoesNotEscapeASpaceInADestination() {
        XCTAssertEqual(shown("[Read][r]\n\n[r]: Bad\\ Name.md\n\n[r]: Target.md"), [
            "reference [Read][r] -> Target.md",
            // The line is text, so its `[r]` is a reference too.
            "reference [r] -> Target.md",
            "definition [r]: Target.md -> Target.md",
        ])
    }

    func testHeadingsReadTheirReferences() {
        let text = "# [Road][r]\n\n[r]: Target.md"
        XCTAssertEqual(NotebookLinkParser.headings(in: text), ["Road"])
        XCTAssertEqual(NotebookLinkParser.targetRange(for: "road", in: text)?.location, 0)
        // A heading's text is never a definition.
        XCTAssertEqual(NotebookLinkParser.headings(in: "# [API]: Overview"), ["[API]: Overview"])
        XCTAssertEqual(NotebookLinkParser.targetRange(for: "api-overview", in: "# [API]: Overview")?.location, 0)
    }

    func testCommentsHideDefinitions() {
        XCTAssertEqual(shown("Intro <!--\n\n[r]: Wrong.md\n-->\n\n[r]\n\n[r]: Right.md"), [
            "reference [r] -> Right.md",
            "definition [r]: Right.md -> Right.md",
        ])
        // The comment ends in what looked like a title; the rest is prose.
        XCTAssertEqual(shown("Intro <!--\n\n[r]: Wrong.md \"--> [Visible](Target.md)\""),
                       ["inline [Visible](Target.md) -> Target.md"])
    }

    func testADefinitionAnImageUsesFollowsOnlyIfTheImageStillWorks() {
        let note = UUID()
        let file = UUID()
        func rewrites(_ text: String) -> [NotebookLinkRewrite] {
            NotebookLinkRewriter.rewrites(
                in: text, source: NotebookLinkNote(id: UUID(), name: "Source.md", path: ""),
                meant: { ($0.isEmbed ? file : note, nil) },
                target: { $0 == note ? NotebookLinkNote(id: note, name: "Guide.md", path: "Moved") : nil },
                // The note moved; the file named `Guide` didn't.
                reaches: { link, expected in
                    link.isEmbed
                        ? link.destination == "Guide" && expected == .resolved(noteID: file, fragment: nil)
                        : link.destination != "Guide" && expected == .resolved(noteID: note, fragment: nil)
                })
        }
        XCTAssertEqual(rewrites("[guide][g]\n\n[g]: Guide").count, 1)
        XCTAssertEqual(rewrites("[guide][g] and ![guide][g]\n\n[g]: Guide"), [])
    }

    func testMovingTheTargetRewritesTheDefinitionOnce() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "# Heading")
        let source = try await replica.createNote(
            name: "Source.md",
            text: "[one][t], [two][t] and [t].\n\n[t]: Target.md#Heading")
        let folder = try await replica.createFolder(name: "Folder")
        let request = UUID()

        try await NotebookReplica.$linkUpdateRequest.withValue(request) {
            try await replica.move(target, to: folder)
        }
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        let updated = try XCTUnwrap(corpus.texts[source])
        XCTAssertEqual(updated, "[one][t], [two][t] and [t].\n\n[t]: Folder/Target.md#Heading")
        for occurrence in NotebookLinkParser.parse(updated) {
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                occurrence, sourceID: source, notes: corpus.notes),
                .resolved(noteID: target, fragment: "Heading"))
        }
        // Backlinks list each reference, not the definition.
        let index = NotebookLinkIndex(texts: corpus.texts, notes: corpus.notes)
        XCTAssertEqual(index.backlinks(to: target).map(\.occurrence.form),
                       [.reference, .reference, .reference])
    }
}
