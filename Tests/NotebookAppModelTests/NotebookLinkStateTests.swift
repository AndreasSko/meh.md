import Foundation
import XCTest
import TestSupport
import NoteCore

@testable import NotebookAppModel

@MainActor
final class NotebookLinkStateTests: XCTestCase {
    func testSwitchingBacklinkTargetClearsRowsBeforeLoading() async throws {
        let directory = temporaryDirectory()
        let replica = NotebookReplica(directory: directory)
        try await replica.createLocalNotebook()
        let first = try await replica.createNote(name: "First.md", text: "First")
        let second = try await replica.createNote(name: "Second.md", text: "Second")
        let source = try await replica.createNote(name: "Meeting.md", text: "[[First]]")
        let state = NotebookLinkState()
        await state.refresh(replica: replica, targetID: first)
        XCTAssertEqual(state.backlinks.map(\.sourceID), [source])
        XCTAssertFalse(state.hasBacklinkScope(replica: replica, targetID: second))

        state.prepareBacklinks(replica: replica, targetID: second)
        XCTAssertTrue(state.backlinks.isEmpty)
        XCTAssertTrue(state.isLoading)
        XCTAssertNil(state.error)
        XCTAssertTrue(state.hasBacklinkScope(replica: replica, targetID: second))
        await state.refresh(replica: replica, targetID: second)
        XCTAssertTrue(state.backlinks.isEmpty)
        XCTAssertFalse(state.isLoading)
    }

    func testAuthoringRefreshDoesNotReplaceDisplayedBacklinks() async throws {
        let directory = temporaryDirectory()
        let replica = NotebookReplica(directory: directory)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Project.md", text: "Project")
        let source = try await replica.createNote(name: "Meeting.md", text: "[[Project]]")
        let state = NotebookLinkState()
        await state.refresh(replica: replica, targetID: target)
        await state.refresh(replica: replica)
        XCTAssertEqual(state.backlinks.map(\.sourceID), [source])
        XCTAssertTrue(state.hasBacklinkScope(replica: replica, targetID: target))
    }

    func testCompletionSupportsEmptyWikiOpenerAndExistingClosingBrackets() {
        let emptySource = "[[¦"
        let empty = detectCompletion(in: emptySource)
        XCTAssertEqual(empty?.query, "")
        XCTAssertEqual(empty?.range, NSRange(location: 0, length: 2))

        let source = "😀 [[Café¦]]"
        let completion = detectCompletion(in: source)
        let literal = removingCaret(from: source)
        XCTAssertEqual(completion?.query, "Café")
        XCTAssertEqual(completion?.range, (literal as NSString).range(of: "[[Café]]"))
    }

    func testCompletionRejectsEscapedAndNonProseWikiOpeners() {
        let examples = [
            #"\[[planet¦"#,
            "`[[planet¦`",
            "```\n[[planet¦\n```",
            "    [[planet¦]]",
            "<!-- [[planet¦]] -->",
            "---\ntitle: [[planet¦]]\n---\n",
        ]

        for example in examples {
            XCTAssertNil(detectCompletion(in: example), "Unexpected completion in: \(example)")
        }
    }

    func testMarkdownCompletionSearchesLabelUntilDestinationIsTyped() {
        let source = "What to bring is in [Packing list](¦"
        let completion = detectCompletion(in: source)
        XCTAssertEqual(completion?.kind, .markdown(label: "Packing list"))
        XCTAssertEqual(completion?.query, "")
        XCTAssertEqual(completion?.searchText, "Packing list")
        XCTAssertEqual(completion?.range,
                       (removingCaret(from: source) as NSString).range(of: "("))

        let typed = detectCompletion(in: "[Packing](pack li¦)")
        XCTAssertEqual(typed?.searchText, "pack li")
        XCTAssertEqual(typed?.range, NSRange(location: 9, length: 9))
    }

    func testMarkdownCompletionReadsEscapedBracketsAsLabelText() {
        let completion = detectCompletion(in: #"See [Moon \[draft\]](¦"#)
        XCTAssertEqual(completion?.kind, .markdown(label: "Moon [draft]"))
        XCTAssertEqual(completion?.searchText, "Moon [draft]")
    }

    func testMarkdownCompletionLeavesAddressesImagesAndCodeAlone() {
        let examples = [
            "[Site](https¦",
            "[Site](https:¦",
            "[Site](www.¦",
            "[Mail](mailto:¦",
            "`[Code](¦`",
            "```\n[Code](¦\n```",
            "[](¦",
            "(Paren ¦",
        ]
        for example in examples {
            let completion = detectCompletion(in: example)
            XCTAssertTrue(completion == nil || completion?.kind == .wiki,
                          "Unexpected completion in: \(example)")
        }
    }

    func testEmbedsSuggestFiles() {
        for example in ["![Photo](¦", "![](¦", "See ![](Tr¦", "![[Tr¦"] {
            XCTAssertEqual(detectCompletion(in: example)?.isEmbed, true,
                           "Expected a file completion in: \(example)")
        }
        XCTAssertEqual(detectCompletion(in: "[Photo](¦")?.isEmbed, false)
    }

    func testMarkdownCompletionStaysOutOfExistingDestinations() {
        for example in ["[Read](No¦te.md)", "[Mail](¦https://example.com)",
                        #"[Read](Plan.md¦ "Title")"#, #"![Photo](Tr¦ "Title")"#] {
            XCTAssertNil(detectCompletion(in: example), "Unexpected completion in: \(example)")
        }
        XCTAssertEqual(detectCompletion(in: "See [x](¦ and more")?.kind, .markdown(label: "x"))
        XCTAssertEqual(detectCompletion(in: "[x](pl¦)")?.query, "pl")
    }

    func testLabelCompletionNeedsAClosedLabel() {
        XCTAssertEqual(detectLabel(in: "See [Packing list]¦ today")?.label, "Packing list")
        XCTAssertEqual(detectLabel(in: "See [Packing list]¦")?.location, 18)
        XCTAssertEqual(detectLabel(in: "See [A]¦")?.label, "A")
        XCTAssertEqual(detectLabel(in: "1. [x]¦ Done"), nil)
        for example in ["- [x]¦ Done", "- [ ]¦", "[^1]¦", "[Note]¦(x)", "[[Note]]¦",
                        "![Photo]¦", "`[Note]¦`", "[Note]¦: https://x", "Note]¦",
                        "[[Plan]¦]", "See [Plan]¦\n\n[plan]: https://example.com"] {
            XCTAssertNil(detectLabel(in: example), "Unexpected label in: \(example)")
        }
    }

    func testMatchTiersPreferTitleStartThenWordStart() {
        func tier(_ query: String, _ title: String, path: String = "", aliases: [String] = []) -> Int? {
            NotebookLinkState.matchTier(query, title: title, path: path, aliases: aliases)
        }
        XCTAssertEqual(tier("pa", "Packing list"), 0)
        XCTAssertEqual(tier("pä", "Packing list"), 0)
        XCTAssertEqual(tier("pa", "Lisbon parking"), 1)
        XCTAssertEqual(tier("ark", "Lisbon parking"), 2)
        XCTAssertEqual(tier("trip", "Lisbon", aliases: ["Portugal trip"]), 2)
        XCTAssertEqual(tier("pa", "Taxes", path: "Projects/Paperwork/Taxes.md"), 3)
        XCTAssertNil(tier("zz", "Taxes", path: "Inbox/Taxes.md"))
        XCTAssertEqual(tier("", "Anything"), 0)
    }

    func testSuggestionsRankMatchBeforeRecencyAndRecencyBeforeName() async throws {
        let directory = temporaryDirectory()
        let replica = NotebookReplica(directory: directory)
        try await replica.createLocalNotebook()
        let parking = try await replica.createNote(name: "Lisbon parking.md", text: "")
        let winter = try await replica.createNote(name: "Packing list winter.md", text: "")
        let packing = try await replica.createNote(name: "Packing list.md", text: "")
        let groceries = try await replica.createNote(name: "Groceries.md", text: "")
        let source = try await replica.createNote(name: "Lisbon in May.md", text: "")
        let state = NotebookLinkState()
        await state.refresh(replica: replica)

        try await replica.setHiddenFromRecents(true, for: groceries)
        try await replica.setHiddenFromRecents(true, for: packing)
        try await replica.recordRecentActivity(for: winter)
        try await replica.recordRecentActivity(for: parking)
        try await replica.recordRecentActivity(for: source)
        let recents = replica.allRecentNotes
        XCTAssertEqual(state.suggestions(for: "pa", excluding: source, recents: recents).map(\.id),
                       [winter, packing, parking])
        XCTAssertEqual(state.suggestions(for: "", excluding: source, recents: recents).map(\.id),
                       [parking, winter, groceries, packing])
        try await replica.setPinnedInRecents(true, for: winter)
        XCTAssertEqual(state.suggestions(for: "", excluding: source, recents: replica.allRecentNotes)
            .map(\.id), [winter, parking, groceries, packing])

        // Right after `](`, the label's matches lead and recent notes follow.
        let markdown = NotebookLinkCompletion(range: NSRange(location: 6, length: 1), query: "",
                                              kind: .markdown(label: "pa"))
        XCTAssertEqual(state.suggestions(for: markdown, excluding: source, recents: recents)
            .map(\.id), [winter, packing, parking, groceries])
        let unmatched = NotebookLinkCompletion(range: NSRange(location: 6, length: 1), query: "",
                                               kind: .markdown(label: "zz"))
        XCTAssertEqual(state.suggestions(for: unmatched, excluding: source, recents: recents)
            .map(\.id), [parking, winter, groceries, packing])
    }

    private func detectCompletion(in sourceWithCaret: String) -> NotebookLinkCompletion? {
        let caret = (sourceWithCaret as NSString).range(of: "¦")
        guard caret.location != NSNotFound else { return nil }
        let source = removingCaret(from: sourceWithCaret)
        return NotebookLinkCompletion.detect(
            in: source,
            selection: NSRange(location: caret.location, length: 0)
        )
    }

    private func detectLabel(in sourceWithCaret: String) -> NotebookLinkLabelCompletion? {
        let caret = (sourceWithCaret as NSString).range(of: "¦")
        return NotebookLinkLabelCompletion.detect(
            in: removingCaret(from: sourceWithCaret),
            selection: NSRange(location: caret.location, length: 0)
        )
    }

    private func removingCaret(from source: String) -> String {
        source.replacingOccurrences(of: "¦", with: "")
    }
}
