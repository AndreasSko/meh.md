import Foundation
import XCTest

@testable import NativeEditor

@MainActor
final class MarkdownEditingCommandsTests: XCTestCase {
    func testCommandCasesAreStable() {
        XCTAssertEqual(
            MarkdownEditingCommand.allCases,
            [
                .continueLine, .indent, .outdent, .bold, .italic,
                .strikethrough, .highlight, .heading, .body,
                .heading1, .heading2, .heading3, .heading4, .heading5, .heading6, .link,
                .includeFile,
                .inlineCode, .codeBlock, .taskList, .quote, .toggleTask, .insertTable,
                .tableRowAbove, .tableRowBelow,
                .tableColumnBefore, .tableColumnAfter,
                .tableDeleteRow, .tableDeleteColumn,
                .tableAlignLeft, .tableAlignCenter, .tableAlignRight,
                .tableNextCell, .tablePreviousCell,
            ]
        )
    }

    func testTaskContinuationExitAndToggle() throws {
        try assertChange(
            .taskList,
            text: "Bring a map",
            selection: NSRange(location: 0, length: 11),
            equals: "- [ ] Bring a map",
            selected: NSRange(location: 6, length: 11)
        )
        let checked = "- [x] Done"
        try assertChange(
            .continueLine,
            text: checked,
            selection: caret(atEndOf: checked),
            equals: checked + "\n- [ ] ",
            selected: NSRange(location: 17, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "1. [ ] ",
            selection: caret(atEndOf: "1. [ ] "),
            equals: "",
            selected: NSRange(location: 0, length: 0)
        )
        let toggle = MarkdownEditingRules.toggleTask(text: checked, at: 3)
        XCTAssertEqual(toggle?.range, NSRange(location: 2, length: 3))
        XCTAssertEqual(toggle?.replacement, "[ ]")
        let caret = NSRange(location: (checked as NSString).length, length: 0)
        try assertChange(
            .toggleTask, text: checked, selection: caret,
            equals: "- [ ] Done", selected: caret
        )
        XCTAssertNil(MarkdownEditingRules.toggleTask(text: "`- [x]`", at: 4))
    }

    func testSwipeIndentsTheListItemItStartsOn() {
        func swipe(
            _ text: String, on word: String, outdent: Bool = false,
            selection: NSRange? = nil
        ) -> String? {
            let source = text as NSString
            let caret = selection ?? NSRange(location: source.length, length: 0)
            return MarkdownEditingRules.listItemIndentChange(
                text: text, at: source.range(of: word).location,
                selection: caret, outdent: outdent
            ).map { source.replacingCharacters(in: $0.range, with: $0.replacement) }
        }

        let text = "- Milk\n- Eggs\n- [ ] Bread\nTotal"
        XCTAssertEqual(swipe(text, on: "Eggs"), "- Milk\n  - Eggs\n- [ ] Bread\nTotal")
        let indented = "- Milk\n- Eggs\n  - [ ] Bread\nTotal"
        XCTAssertEqual(swipe(text, on: "Bread"), indented)
        XCTAssertEqual(swipe(indented, on: "Bread", outdent: true), text)
        XCTAssertNil(swipe(text, on: "Eggs", outdent: true))
        XCTAssertNil(swipe(text, on: "Total"))
        XCTAssertEqual(
            swipe("1. Parent\n2. Child", on: "Child"), "1. Parent\n  2. Child"
        )
        XCTAssertEqual(
            swipe("- A\n- Use `example()`", on: "example"), "- A\n  - Use `example()`"
        )
        XCTAssertNil(swipe("> - A\n> - Quoted", on: "Quoted"))
        XCTAssertNil(swipe("```\n- A\n- code\n```", on: "code"))
        XCTAssertNil(swipe("| A | B |\n  - | -\n| 1 | 2 |", on: "-"))

        let nested = "- test\n  - testdd\n- test"
        XCTAssertEqual(swipe(nested, on: "testdd"), "- test\n    - testdd\n- test")
        XCTAssertNil(
            swipe("- test\n    - testdd\n- test", on: "testdd"),
            "A swipe never indents an item so far that it turns into text"
        )
        let tooDeep = "- test\n      - testdd\n- test"
        XCTAssertEqual(
            swipe(tooDeep, on: "testdd", outdent: true), "- test\n    - testdd\n- test",
            "An item that already reads as text still swipes back out"
        )
        XCTAssertNil(swipe(tooDeep, on: "testdd"))
        XCTAssertNil(swipe("foo\n  2. next", on: "next", outdent: true))
        XCTAssertNil(swipe("foo\n  2. previous\n      2. next", on: "next", outdent: true))
        let ordered = "  2. A\n  2. B\n    2. C" as NSString
        XCTAssertNil(
            swipe(ordered as String, on: "B", selection: ordered.range(of: "2. B\n    2. C")),
            "A swipe stops when any selected item would turn into text"
        )

        let list = "- One\n- Two\n- Three" as NSString
        let selected = NSRange(location: 6, length: 11)
        XCTAssertEqual(
            swipe(list as String, on: "Three", selection: selected),
            "- One\n  - Two\n  - Three",
            "A swipe on a selected line moves every selected line"
        )
        let first = NSRange(location: 0, length: 6)
        XCTAssertEqual(
            swipe(list as String, on: "Two", selection: first), "- One\n  - Two\n- Three"
        )
        XCTAssertEqual(MarkdownEditingRules.listItemIndentChange(
            text: list as String, at: 8, selection: first, outdent: false
        )?.selection, first, "The new indent stays out of the selection")
        let caret = NSRange(location: list.length, length: 0)
        XCTAssertEqual(MarkdownEditingRules.listItemIndentChange(
            text: list as String, at: 8, selection: caret, outdent: false
        )?.selection, NSRange(location: caret.location + 2, length: 0))
    }

    func testCommandsReadListMarkersLikeTheParser() throws {
        // `2.` under prose continues the paragraph, so Return adds a line.
        let prose = "foo\n2. next"
        try assertChange(
            .continueLine, text: prose, selection: caret(atEndOf: prose),
            equals: prose + "\n", selected: caret(atEndOf: prose + "\n")
        )
        let list = "1. foo\n2. next"
        try assertChange(
            .continueLine, text: list, selection: caret(atEndOf: list),
            equals: list + "\n3. ", selected: caret(atEndOf: list + "\n3. ")
        )
        // `- - [x] Eggs` is a task in a nested item, so Task List removes it.
        try assertChange(
            .taskList, text: "- - [x] Eggs", selection: caret(atEndOf: "- - [x] Eggs"),
            equals: "- - Eggs", selected: caret(atEndOf: "- - Eggs")
        )
    }

    func testInlineCodeRemovesASpanOverTwoLines() throws {
        let text = "Use ``one\n`literal`` end"
        try assertChange(
            .inlineCode, text: text,
            selection: (text as NSString).range(of: "literal"),
            equals: "Use one\n`literal end",
            selected: NSRange(location: 4, length: 12)
        )
    }

    func testTaskListConvertsListItemsInPlace() throws {
        try assertChange(
            .taskList,
            text: "* Milk\n  * Eggs",
            selection: caret(atEndOf: "* Milk\n  * Eggs"),
            equals: "* Milk\n  * [ ] Eggs",
            selected: caret(atEndOf: "* Milk\n  * [ ] Eggs")
        )
        try assertChange(
            .taskList,
            text: "1. Call\n2. Write",
            selection: NSRange(location: 0, length: 16),
            equals: "1. [ ] Call\n2. [ ] Write",
            selected: NSRange(location: 0, length: 24)
        )
        try assertChange(
            .taskList,
            text: "> Read\n  Write",
            selection: NSRange(location: 0, length: 14),
            equals: "> - [ ] Read\n  - [ ] Write",
            selected: NSRange(location: 0, length: 26)
        )
        try assertChange(
            .taskList,
            text: "",
            selection: NSRange(location: 0, length: 0),
            equals: "- [ ] ",
            selected: NSRange(location: 6, length: 0)
        )
        // When every line already is a task, the list items stay.
        try assertChange(
            .taskList,
            text: "  * [x] Eggs",
            selection: caret(atEndOf: "  * [x] Eggs"),
            equals: "  * Eggs",
            selected: caret(atEndOf: "  * Eggs")
        )
        try assertChange(
            .taskList,
            text: "- [ ] Milk\n- Eggs",
            selection: NSRange(location: 0, length: 17),
            equals: "- [ ] Milk\n- [ ] Eggs",
            selected: NSRange(location: 0, length: 21)
        )
        // A list marker right after another one opens a nested item, as
        // the parser reads it, so the task goes after the second marker.
        let nested = try XCTUnwrap(MarkdownEditingRules.change(
            for: .taskList, text: "- - Eggs",
            selection: caret(atEndOf: "- - Eggs")
        ))
        XCTAssertEqual(nested.replacement, "- - [ ] Eggs")
        XCTAssertTrue(MarkdownEditingRules.hasOpenTask(in: nested.replacement))
        XCTAssertNotNil(MarkdownEditingRules.toggleTask(
            text: nested.replacement, at: 5
        ))
        let long = try XCTUnwrap(MarkdownEditingRules.change(
            for: .taskList, text: "1234567890. Eggs",
            selection: caret(atEndOf: "1234567890. Eggs")
        ))
        XCTAssertEqual(long.replacement, "- [ ] 1234567890. Eggs")
        XCTAssertTrue(MarkdownEditingRules.hasOpenTask(in: long.replacement))
        // Whitespace-only lines between tasks neither block removal nor
        // become items.
        let spaced = "- [ ] A\n  \n- [ ] B"
        try assertChange(
            .taskList,
            text: spaced,
            selection: NSRange(location: 0, length: (spaced as NSString).length),
            equals: "- A\n  \n- B",
            selected: NSRange(location: 0, length: 10)
        )
        try assertChange(
            .taskList,
            text: "A\n  \nB",
            selection: NSRange(location: 0, length: 6),
            equals: "- [ ] A\n  \n- [ ] B",
            selected: NSRange(location: 6, length: 12)
        )
        XCTAssertNil(MarkdownEditingRules.change(
            for: .taskList, text: "```\ncode\n```",
            selection: caret(atEndOf: "```\ncode\n```")
        ))
        XCTAssertNil(MarkdownEditingRules.change(
            for: .taskList, text: "```\ncode\n```",
            selection: NSRange(location: 5, length: 0)
        ))
    }

    func testQuoteTogglesSelectedLines() throws {
        try assertChange(
            .quote,
            text: "Slow down",
            selection: NSRange(location: 4, length: 0),
            equals: "> Slow down",
            selected: NSRange(location: 6, length: 0)
        )
        try assertChange(
            .quote,
            text: "> Slow down",
            selection: NSRange(location: 6, length: 0),
            equals: "Slow down",
            selected: NSRange(location: 4, length: 0)
        )
        // Mixed lines become one quote, blank lines between them included.
        let text = "One\n\n> Two"
        try assertChange(
            .quote,
            text: text,
            selection: NSRange(location: 0, length: (text as NSString).length),
            equals: "> One\n>\n> Two",
            selected: NSRange(location: 2, length: 11)
        )
        let quoted = "> One\n>\n> Two"
        try assertChange(
            .quote,
            text: quoted,
            selection: NSRange(location: 0, length: (quoted as NSString).length),
            equals: "One\n\nTwo",
            selected: NSRange(location: 0, length: 8)
        )
        // Pasted text with several and whitespace-only blank lines; blank
        // lines before the first and after the last text line stay blank.
        let pasted = "\nLong text\n\nwith multiple\n  \n\nlines\n"
        try assertChange(
            .quote,
            text: pasted,
            selection: NSRange(location: 0, length: (pasted as NSString).length),
            equals: "\n> Long text\n>\n> with multiple\n>\n>\n> lines\n",
            selected: NSRange(location: 0, length: 43)
        )
        let pastedQuoted = "\n> Long text\n>\n> with multiple\n>\n>\n> lines\n"
        try assertChange(
            .quote,
            text: pastedQuoted,
            selection: NSRange(location: 0, length: (pastedQuoted as NSString).length),
            equals: "\nLong text\n\nwith multiple\n\n\nlines\n",
            selected: NSRange(location: 0, length: 34)
        )
        try assertChange(
            .quote,
            text: "One\n\nTwo",
            selection: NSRange(location: 4, length: 0),
            equals: "One\n> \nTwo",
            selected: NSRange(location: 6, length: 0)
        )
        XCTAssertNil(MarkdownEditingRules.change(
            for: .quote, text: "```\ncode\n```", selection: NSRange(location: 5, length: 0)
        ))
    }

    func testQuoteGoesAfterListMarkers() throws {
        try assertChange(
            .quote,
            text: "* Eggs",
            selection: NSRange(location: 4, length: 0),
            equals: "* > Eggs",
            selected: NSRange(location: 6, length: 0)
        )
        try assertChange(
            .quote,
            text: "* > Eggs",
            selection: NSRange(location: 6, length: 0),
            equals: "* Eggs",
            selected: NSRange(location: 4, length: 0)
        )
        try assertChange(
            .quote,
            text: "  12. Eggs",
            selection: NSRange(location: 7, length: 0),
            equals: "  12. > Eggs",
            selected: NSRange(location: 9, length: 0)
        )
        try assertChange(
            .quote,
            text: "-",
            selection: NSRange(location: 1, length: 0),
            equals: "- > ",
            selected: NSRange(location: 4, length: 0)
        )
        // Each item gets its own quote; the blank line keeps the list going.
        let list = "- One\n\n- Two"
        try assertChange(
            .quote,
            text: list,
            selection: NSRange(location: 0, length: (list as NSString).length),
            equals: "- > One\n\n- > Two",
            selected: NSRange(location: 0, length: 16)
        )
        // A quote around the list is removed where it is.
        try assertChange(
            .quote,
            text: "> - Eggs",
            selection: NSRange(location: 6, length: 0),
            equals: "- Eggs",
            selected: NSRange(location: 4, length: 0)
        )
        // An item's continuation lines stay in the item.
        let item = "- Parent\n  continuation\n  - Child"
        try assertChange(
            .quote,
            text: item,
            selection: NSRange(location: 0, length: (item as NSString).length),
            equals: "- > Parent\n  > continuation\n  - > Child",
            selected: NSRange(location: 0, length: 39)
        )
        try assertChange(
            .quote,
            text: item,
            selection: NSRange(location: 15, length: 0),
            equals: "- Parent\n  > continuation\n  - Child",
            selected: NSRange(location: 17, length: 0)
        )
        // Deep and tab-indented continuations toggle in place.
        let deep = "- Parent\n  - Child\n    continuation"
        try assertChange(
            .quote,
            text: deep,
            selection: NSRange(location: 25, length: 0),
            equals: "- Parent\n  - Child\n    > continuation",
            selected: NSRange(location: 27, length: 0)
        )
        let deepQuoted = "- Parent\n  - Child\n    > continuation"
        try assertChange(
            .quote,
            text: deepQuoted,
            selection: NSRange(location: 27, length: 0),
            equals: deep,
            selected: NSRange(location: 25, length: 0)
        )
        try assertChange(
            .quote,
            text: "1. Parent\n\tcontinuation",
            selection: NSRange(location: 11, length: 0),
            equals: "1. Parent\n\t> continuation",
            selected: NSRange(location: 13, length: 0)
        )
        // Prose around a list still becomes one quote.
        let mixed = "Intro\n\nMore\n\n- Item"
        try assertChange(
            .quote,
            text: mixed,
            selection: NSRange(location: 0, length: (mixed as NSString).length),
            equals: "> Intro\n>\n> More\n\n- > Item",
            selected: NSRange(location: 2, length: 24)
        )
        // Text the parser doesn't read as a marker must not turn into one.
        for text in ["1234567890. Eggs", "- - [ ] Eggs", "- - Eggs"] {
            try assertChange(
                .quote,
                text: text,
                selection: NSRange(location: 0, length: 0),
                equals: "> " + text,
                selected: NSRange(location: 2, length: 0)
            )
        }
        // A task keeps its checkbox right after the marker.
        try assertChange(
            .quote,
            text: "- [ ] Eggs",
            selection: NSRange(location: 8, length: 0),
            equals: "> - [ ] Eggs",
            selected: NSRange(location: 10, length: 0)
        )
    }

    func testSnippetCaretGoesToFirstBlank() {
        let legs = "11/10 – Legs\n- Squats: \n- Lunges: \n"
        XCTAssertEqual(MarkdownEditingRules.firstBlankOffset(in: legs), 23)
        XCTAssertEqual(MarkdownEditingRules.firstBlankOffset(in: "Done\n- [ ] \n"), 11)
        let plain = "No blanks here.\n"
        XCTAssertEqual(MarkdownEditingRules.firstBlankOffset(in: plain), 16)
    }

    func testBodyStartsAfterClosedFrontmatter() {
        XCTAssertEqual(MarkdownEditingRules.bodyStartOffset(in: "Plain note\n"), 0)
        XCTAssertEqual(MarkdownEditingRules.bodyStartOffset(in: ""), 0)
        let note = "---\ntags: travel\n---\nHarbor"
        XCTAssertEqual(MarkdownEditingRules.bodyStartOffset(in: note), 21)
        XCTAssertEqual(MarkdownEditingRules.bodyStartOffset(in: "---\na: b\n..."), 12)
        XCTAssertEqual(MarkdownEditingRules.bodyStartOffset(in: "---\nNot closed"), 0)
    }

    func testOpenTasksIgnoreCheckedTasksAndCode() {
        XCTAssertTrue(MarkdownEditingRules.hasOpenTask(in: "- [x] Paint\n- [ ] Dry"))
        XCTAssertFalse(MarkdownEditingRules.hasOpenTask(in: "- [x] Paint\n- [X] Dry"))
        XCTAssertFalse(MarkdownEditingRules.hasOpenTask(in: "`- [ ]` is a task"))
        XCTAssertFalse(MarkdownEditingRules.hasOpenTask(in: "No tasks here."))
    }

    func testReturnContinuesIndentBulletsQuotesAndOrderedNumbers() throws {
        try assertChange(
            .continueLine,
            text: "- * * *",
            selection: caret(atEndOf: "- * * *"),
            equals: "- * * *\n- ",
            selected: NSRange(location: 10, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "  + Europa",
            selection: caret(atEndOf: "  + Europa"),
            equals: "  + Europa\n  + ",
            selected: NSRange(location: 15, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "  * > > Europa",
            selection: caret(atEndOf: "  * > > Europa"),
            equals: "  * > > Europa\n  * > > ",
            selected: NSRange(location: 23, length: 0)
        )
        let huge = "999999999999999999999999999999999999. Europa"
        try assertChange(
            .continueLine,
            text: huge,
            selection: caret(atEndOf: huge),
            equals: huge + "\n1000000000000000000000000000000000000. ",
            selected: NSRange(location: 84, length: 0)
        )
    }

    func testReturnExitsOnlyTheInnermostEmptyContainer() throws {
        try assertChange(
            .continueLine,
            text: "* Moon\n* ",
            selection: caret(atEndOf: "* Moon\n* "),
            equals: "* Moon\n",
            selected: NSRange(location: 7, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "> > ",
            selection: caret(atEndOf: "> > "),
            equals: "> ",
            selected: NSRange(location: 2, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "* > ",
            selection: caret(atEndOf: "* > "),
            equals: "* ",
            selected: NSRange(location: 2, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "  - ",
            selection: caret(atEndOf: "  - "),
            equals: "- ",
            selected: NSRange(location: 2, length: 0)
        )
    }

    func testReturnOnAnEmptyQuoteLineAfterQuoteTextKeepsItsMarker() throws {
        // Without the `>`, text typed on the next line would continue the
        // quote as a lazy line.
        try assertChange(
            .continueLine,
            text: "> Bla\n> ",
            selection: caret(atEndOf: "> Bla\n> "),
            equals: "> Bla\n>\n",
            selected: NSRange(location: 8, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "> > Bla\n> > ",
            selection: caret(atEndOf: "> > Bla\n> > "),
            equals: "> > Bla\n> >\n> ",
            selected: NSRange(location: 14, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "* > Bla\n  > ",
            selection: caret(atEndOf: "* > Bla\n  > "),
            equals: "* > Bla\n  >\n  ",
            selected: NSRange(location: 14, length: 0)
        )
        // A lazy line continues the quote, and CRLF is one line break.
        try assertChange(
            .continueLine,
            text: "> Bla\nlazy\n> ",
            selection: caret(atEndOf: "> Bla\nlazy\n> "),
            equals: "> Bla\nlazy\n>\n",
            selected: NSRange(location: 13, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "> 🪐\r\n> ",
            selection: caret(atEndOf: "> 🪐\r\n> "),
            equals: "> 🪐\r\n>\n",
            selected: NSRange(location: 8, length: 0)
        )
        // A new list item starts its own quote: Return leaves the quote and
        // keeps the item.
        try assertChange(
            .continueLine,
            text: "- > First\n- > ",
            selection: caret(atEndOf: "- > First\n- > "),
            equals: "- > First\n- ",
            selected: NSRange(location: 12, length: 0)
        )
        // A deeper quote that holds nothing yet only goes back one level.
        try assertChange(
            .continueLine,
            text: "> Bla\n> > ",
            selection: caret(atEndOf: "> Bla\n> > "),
            equals: "> Bla\n> ",
            selected: NSRange(location: 8, length: 0)
        )
        // After an empty `>` line the quote's text has already ended.
        try assertChange(
            .continueLine,
            text: "> Bla\n>\n> ",
            selection: caret(atEndOf: "> Bla\n>\n> "),
            equals: "> Bla\n>\n",
            selected: NSRange(location: 8, length: 0)
        )
    }

    func testReturnBeforeTrailingSpaceStillLetsTheNextReturnExit() throws {
        let item = "* Travel"
        let split = try XCTUnwrap(MarkdownEditingRules.change(
            for: .continueLine, text: item + " ", selection: caret(atEndOf: item)
        ))
        try assertChange(
            .continueLine, text: applying(split, to: item + " "), selection: split.selection,
            equals: item + "\n", selected: caret(atEndOf: item + "\n")
        )
    }

    func testRepeatedReturnOutdentsThenExitsNestedLists() throws {
        try assertChange(
            .continueLine,
            text: "    * ",
            selection: caret(atEndOf: "    * "),
            equals: "  * ",
            selected: NSRange(location: 4, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "  4. ",
            selection: caret(atEndOf: "  4. "),
            equals: "4. ",
            selected: NSRange(location: 3, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "\t\t* ",
            selection: caret(atEndOf: "\t\t* "),
            equals: "\t* ",
            selected: NSRange(location: 3, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "      - ",
            selection: caret(atEndOf: "      - "),
            equals: "    - ",
            selected: NSRange(location: 6, length: 0)
        )
        try assertChange(
            .continueLine,
            text: "* ",
            selection: caret(atEndOf: "* "),
            equals: "",
            selected: NSRange(location: 0, length: 0)
        )
    }

    func testIndentingEmptyQuotedListContinuationRemovesQuote() throws {
        try assertChange(
            .indent,
            text: "* > ",
            selection: caret(atEndOf: "* > "),
            equals: "  * ",
            selected: NSRange(location: 4, length: 0)
        )
        try assertChange(
            .indent,
            text: "  2. > > ",
            selection: caret(atEndOf: "  2. > > "),
            equals: "    2. ",
            selected: NSRange(location: 7, length: 0)
        )
        try assertChange(
            .indent,
            text: "\t3. > ",
            selection: caret(atEndOf: "\t3. > "),
            equals: "  \t3. ",
            selected: NSRange(location: 6, length: 0)
        )
        try assertChange(
            .indent,
            text: "* > quoted",
            selection: caret(atEndOf: "* > quoted"),
            equals: "  * > quoted",
            selected: NSRange(location: 12, length: 0)
        )
    }

    func testReturnDoesNotInterpretMarkersInCode() throws {
        let fenced = "```\n* literal"
        try assertChange(
            .continueLine,
            text: fenced,
            selection: caret(atEndOf: fenced),
            equals: fenced + "\n",
            selected: NSRange(location: 14, length: 0)
        )
        let inline = "`* literal`"
        try assertChange(
            .continueLine,
            text: inline,
            selection: NSRange(location: 5, length: 0),
            equals: "`* li\nteral`",
            selected: NSRange(location: 6, length: 0)
        )
        let closed = "* `literal`"
        try assertChange(
            .continueLine,
            text: closed,
            selection: caret(atEndOf: closed),
            equals: closed + "\n* ",
            selected: NSRange(location: 14, length: 0)
        )
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: "`unfinished",
                selection: caret(atEndOf: "`unfinished")
            )
        )
        let closedFence = "```\nliteral\n```"
        XCTAssertNotNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: closedFence,
                selection: caret(atEndOf: closedFence)
            )
        )
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: "```\nliteral",
                selection: caret(atEndOf: "```\nliteral")
            )
        )
    }

    func testReturnInsideContainerPrefixDoesNotDuplicateItsRemainder() throws {
        try assertChange(
            .continueLine,
            text: "* > Europa",
            selection: NSRange(location: 1, length: 0),
            equals: "*\n > Europa",
            selected: NSRange(location: 2, length: 0)
        )
    }

    func testIndentUsesWholeLinesAndExcludesTerminalBoundary() throws {
        try assertChange(
            .indent,
            text: "*\nnext",
            selection: NSRange(location: 0, length: 2),
            equals: "  *\nnext",
            selected: NSRange(location: 2, length: 2)
        )
        try assertChange(
            .indent,
            text: "one\ntwo\nthree",
            selection: NSRange(location: 1, length: 6),
            equals: "  one\n  two\nthree",
            selected: NSRange(location: 3, length: 8)
        )
    }

    func testOutdentRemovesAtMostOneTwoSpaceOrTabLevel() throws {
        try assertChange(
            .outdent,
            text: "    one\n\ttwo\n three",
            selection: NSRange(location: 0, length: 19),
            equals: "  one\ntwo\nthree",
            selected: NSRange(location: 0, length: 15)
        )
    }

    func testIndentAndOutdentDoNotInterpretCodeLines() {
        let text = "```\n* literal\n```"
        let literal = (text as NSString).range(of: "* literal")
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .indent,
                text: text,
                selection: literal
            )
        )
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .outdent,
                text: text,
                selection: literal
            )
        )
    }

    func testInlineCommandsWrapAndUnwrapSelectedUnicode() throws {
        let text = "Orbit 👩🏽‍💻 map"
        let source = text as NSString
        let emoji = source.range(of: "👩🏽‍💻")
        let wrapped = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .bold,
                text: text,
                selection: emoji
            )
        )
        let result = applying(wrapped, to: text)
        XCTAssertEqual(result, "Orbit **👩🏽‍💻** map")
        XCTAssertEqual(
            (result as NSString).substring(with: wrapped.selection),
            "👩🏽‍💻"
        )

        try assertChange(
            .bold,
            text: result,
            selection: wrapped.selection,
            equals: text,
            selected: emoji
        )
        try assertChange(
            .italic,
            text: "Moon",
            selection: NSRange(location: 2, length: 0),
            equals: "Mo**on",
            selected: NSRange(location: 3, length: 0)
        )
    }

    func testMultilineInlineCommandsTransformEachNonemptyLine() throws {
        let text = "one\n\n二"
        try assertChange(
            .highlight,
            text: text,
            selection: NSRange(location: 0, length: text.utf16.count),
            equals: "==one==\n\n==二==",
            selected: NSRange(location: 0, length: 14)
        )
        let mixed = "~~done~~\nnext"
        try assertChange(
            .strikethrough,
            text: mixed,
            selection: NSRange(location: 0, length: mixed.utf16.count),
            equals: "done\n~~next~~",
            selected: NSRange(location: 0, length: 13)
        )
    }

    func testInlineFormattingIsUnavailableInsideCodeButCodeCanToggle() throws {
        let text = "`literal`"
        let literal = (text as NSString).range(of: "literal")
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: text,
                selection: literal
            )
        )
        try assertChange(
            .inlineCode,
            text: text,
            selection: literal,
            equals: "literal",
            selected: NSRange(location: 0, length: 7)
        )

        let fenced = "```\n**literal**\n```"
        XCTAssertNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: fenced,
                selection: (fenced as NSString).range(of: "literal")
            )
        )
        let closed = "`literal`"
        let after = caret(atEndOf: closed)
        XCTAssertNotNil(
            MarkdownEditingRules.change(
                for: .bold,
                text: closed,
                selection: after
            )
        )
    }

    func testCombinedEmphasisTogglesOnlyTheRequestedStyle() throws {
        let combined = "***orbit***"
        let orbit = (combined as NSString).range(of: "orbit")
        try assertChange(
            .bold,
            text: combined,
            selection: orbit,
            equals: "*orbit*",
            selected: NSRange(location: 1, length: 5)
        )
        try assertChange(
            .italic,
            text: combined,
            selection: orbit,
            equals: "**orbit**",
            selected: NSRange(location: 2, length: 5)
        )
        try assertChange(
            .bold,
            text: "*orbit*",
            selection: NSRange(location: 1, length: 5),
            equals: combined,
            selected: orbit
        )
        try assertChange(
            .italic,
            text: "**orbit**",
            selection: NSRange(location: 2, length: 5),
            equals: combined,
            selected: orbit
        )
    }

    func testInlineCodeChoosesSafeDelimiterAndCommonMarkPadding() throws {
        let withBacktick = "a`b"
        try assertChange(
            .inlineCode,
            text: withBacktick,
            selection: NSRange(location: 0, length: withBacktick.utf16.count),
            equals: "``a`b``",
            selected: NSRange(location: 2, length: 3)
        )

        let edged = "`edge"
        let wrapped = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .inlineCode,
                text: edged,
                selection: NSRange(location: 0, length: edged.utf16.count)
            )
        )
        let wrappedText = applying(wrapped, to: edged)
        XCTAssertEqual(wrappedText, "`` `edge ``")
        XCTAssertEqual(
            (wrappedText as NSString).substring(with: wrapped.selection),
            edged
        )

        try assertChange(
            .inlineCode,
            text: wrappedText,
            selection: wrapped.selection,
            equals: edged,
            selected: NSRange(location: 0, length: edged.utf16.count)
        )

        let spaced = " code "
        try assertChange(
            .inlineCode,
            text: spaced,
            selection: NSRange(location: 0, length: spaced.utf16.count),
            equals: "`  code  `",
            selected: NSRange(location: 2, length: 6)
        )
    }

    func testHeadingTogglesH2AndNormalizesOtherATXLevels() throws {
        let text = "one\n# two\n\n* > three"
        let change = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .heading,
                text: text,
                selection: NSRange(location: 0, length: text.utf16.count)
            )
        )
        let result = applying(change, to: text)
        XCTAssertEqual(result, "## one\n## two\n\n* > ## three")

        try assertChange(
            .heading,
            text: result,
            selection: NSRange(location: 0, length: result.utf16.count),
            equals: text.replacingOccurrences(of: "# two", with: "two"),
            selected: NSRange(location: 0, length: 18)
        )
        try assertChange(
            .heading,
            text: "",
            selection: NSRange(location: 0, length: 0),
            equals: "## ",
            selected: NSRange(location: 3, length: 0)
        )
    }

    func testExplicitHeadingLevelsPreserveUnicodeAndCaret() throws {
        for (level, command) in [MarkdownEditingCommand.heading1, .heading2,
                                  .heading3, .heading4, .heading5, .heading6].enumerated() {
            let text = "Before\r\n🪐 café\r\nAfter"
            let selection = (text as NSString).range(of: "café")
            let change = try XCTUnwrap(MarkdownEditingRules.change(
                for: command, text: text, selection: selection
            ))
            let result = applying(change, to: text)
            XCTAssertEqual(result, "Before\r\n" + String(repeating: "#", count: level + 1)
                + " 🪐 café\r\nAfter")
            XCTAssertEqual((result as NSString).substring(with: change.selection), "café")
            XCTAssertNil(MarkdownEditingRules.change(
                for: command, text: result, selection: change.selection
            ))
        }
    }

    func testHeadingMenuNormalizesMixedLevelsAndBodyPreservesContainers() throws {
        let text = "# Moon\n### Stars\n\n* > ## Orbit"
        let selection = NSRange(location: 0, length: text.utf16.count)
        XCTAssertNil(MarkdownEditingRules.headingLevel(text: text, selection: selection))
        let change = try XCTUnwrap(MarkdownEditingRules.change(
            for: .heading3, text: text, selection: selection
        ))
        let result = applying(change, to: text)
        XCTAssertEqual(result, "### Moon\n### Stars\n\n* > ### Orbit")
        XCTAssertEqual(MarkdownEditingRules.headingLevel(
            text: result, selection: change.selection
        ), 3)
        let body = try XCTUnwrap(MarkdownEditingRules.change(
            for: .body, text: result, selection: change.selection
        ))
        let plain = applying(body, to: result)
        XCTAssertEqual(plain, "Moon\nStars\n\n* > Orbit")
        XCTAssertEqual(MarkdownEditingRules.headingLevel(
            text: plain, selection: body.selection
        ), 0)
        XCTAssertNil(MarkdownEditingRules.change(
            for: .body, text: plain, selection: body.selection
        ))
    }

    func testHeadingMenuHandlesEmptyLineAndExcludesNextParagraph() throws {
        try assertChange(.heading1, text: "", selection: NSRange(location: 0, length: 0),
                         equals: "# ", selected: NSRange(location: 2, length: 0))
        try assertChange(.body, text: "### ", selection: NSRange(location: 4, length: 0),
                         equals: "", selected: NSRange(location: 0, length: 0))
        try assertChange(.heading2, text: "Moon\nStars",
                         selection: NSRange(location: 0, length: 5),
                         equals: "## Moon\nStars", selected: NSRange(location: 3, length: 5))
    }

    func testHeadingMenuRejectsCodeAndTables() {
        for text in ["```\nMoon\n```", "`Moon`",
                     "| Moon | Stars |\n| --- | --- |\n| a | b |"] {
            let selection = (text as NSString).range(of: "Moon")
            let syntax = MarkdownSyntax.parse(text)
            XCTAssertFalse(MarkdownEditingRules.headingCommandsAvailable(
                text: text, selection: selection, syntax: syntax
            ))
            for command in [MarkdownEditingCommand.body, .heading1, .heading6] {
                XCTAssertNil(MarkdownEditingRules.change(
                    for: command, text: text, selection: selection, syntaxResult: syntax
                ))
            }
        }
    }

    func testLinkCreatesDestinationSelectionAndRevealsExistingURL() throws {
        try assertChange(
            .link,
            text: "Moon map",
            selection: NSRange(location: 0, length: 4),
            equals: "[Moon](https://) map",
            selected: NSRange(location: 7, length: 8)
        )

        let existing = "See [Moon](https://example.test/orbit) soon"
        let label = (existing as NSString).range(of: "Moon")
        let change = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .link,
                text: existing,
                selection: label
            )
        )
        XCTAssertEqual(applying(change, to: existing), existing)
        XCTAssertEqual(
            (existing as NSString).substring(with: change.selection),
            "https://example.test/orbit"
        )

        let unsafeLabel = "a]b\\c"
        let escaped = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .link,
                text: unsafeLabel,
                selection: NSRange(location: 0, length: unsafeLabel.utf16.count)
            )
        )
        let escapedText = applying(escaped, to: unsafeLabel)
        XCTAssertEqual(escapedText, "[a\\]b\\\\c](https://)")
        XCTAssertEqual(
            (escapedText as NSString).substring(with: escaped.selection),
            "https://"
        )

        let nested = "[outer [inner]](https://example.test/nested)"
        let nestedChange = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .link,
                text: nested,
                selection: (nested as NSString).range(of: "inner")
            )
        )
        XCTAssertEqual(
            (nested as NSString).substring(with: nestedChange.selection),
            "https://example.test/nested"
        )

        let linkOnly = "[Moon](https://example.test/orbit)"
        let afterLink = caret(atEndOf: linkOnly)
        let afterChange = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .link,
                text: linkOnly,
                selection: afterLink
            )
        )
        XCTAssertEqual(applying(afterChange, to: linkOnly), linkOnly + "[](https://)")
    }

    func testPastedURLLinksSelectedText() throws {
        let text = "Read the moon guide today"
        let label = (text as NSString).range(of: "moon guide")
        let change = try XCTUnwrap(MarkdownEditingRules.pastedLinkChange(
            text: text, selection: label, pasted: " https://example.test/moon\n"
        ))
        let linked = applying(change, to: text)
        XCTAssertEqual(linked, "Read the [moon guide](https://example.test/moon) today")
        XCTAssertEqual(change.selection, NSRange(
            location: (linked as NSString).range(of: ") today").location + 1, length: 0))

        let escaped = try XCTUnwrap(MarkdownEditingRules.pastedLinkChange(
            text: "a]b", selection: NSRange(location: 0, length: 3),
            pasted: "https://example.test/Moon_(disambiguation"
        ))
        XCTAssertEqual(applying(escaped, to: "a]b"),
                       "[a\\]b](<https://example.test/Moon_(disambiguation>)")
        XCTAssertEqual(MarkdownEditingRules.linkDestination(
            "https://en.wikipedia.org/wiki/Moon_(disambiguation)"),
            "https://en.wikipedia.org/wiki/Moon_(disambiguation)")
        XCTAssertEqual(MarkdownEditingRules.linkDestination("mailto:luna@example.test"),
                       "mailto:luna@example.test")
    }

    func testPasteOverSelectionStaysPlainWhenItShouldNotLink() {
        let text = "moon guide"
        let all = NSRange(location: 0, length: text.utf16.count)
        for pasted in ["just words", "example.test/moon", "https://", "two https://a.test",
                       "https://a.test\nhttps://b.test", "Note: see", "http:/x"] {
            XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
                text: text, selection: all, pasted: pasted), pasted)
        }
        XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
            text: text, selection: NSRange(location: 4, length: 0),
            pasted: "https://example.test"))
        let url = "https://old.test/moon"
        XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
            text: url, selection: NSRange(location: 0, length: url.utf16.count),
            pasted: "https://new.test/moon"))
        let code = "Run `moon guide` now"
        XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
            text: code, selection: (code as NSString).range(of: "moon"),
            pasted: "https://example.test"))
        let link = "[moon guide](https://old.test)"
        XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
            text: link, selection: (link as NSString).range(of: "https://old.test"),
            pasted: "https://new.test"))
        for (text, selected) in [("[[moon guide]]", "moon"), ("see <https://a.test> now", "a.test> now"),
                                 ("    indented moon code", "moon"), ("[a](<https://a.test/(>) b", "a](")] {
            XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
                text: text, selection: (text as NSString).range(of: selected),
                pasted: "https://example.test"), text)
            XCTAssertNil(MarkdownEditingRules.bracketChange(
                text: text, selection: (text as NSString).range(of: selected)), text)
        }
        XCTAssertNil(MarkdownEditingRules.linkDestination("https://example.test/path\\"))
        let lines = "moon\nguide"
        XCTAssertNil(MarkdownEditingRules.pastedLinkChange(
            text: lines, selection: NSRange(location: 0, length: lines.utf16.count),
            pasted: "https://example.test"))
    }

    func testLinkingAnImageKeepsItAnImage() throws {
        let image = "![](tram.jpg)"
        let all = NSRange(location: 0, length: image.utf16.count)
        let command = try XCTUnwrap(MarkdownEditingRules.change(
            for: .link, text: image, selection: all))
        XCTAssertEqual(applying(command, to: image), "[![](tram.jpg)](https://)")
        let pasted = try XCTUnwrap(MarkdownEditingRules.pastedLinkChange(
            text: image, selection: all, pasted: "https://example.test"))
        XCTAssertEqual(applying(pasted, to: image), "[![](tram.jpg)](https://example.test)")
        let mixed = "a] ![x](y.png) [b"
        let mixedChange = try XCTUnwrap(MarkdownEditingRules.change(
            for: .link, text: mixed, selection: NSRange(location: 0, length: mixed.utf16.count)))
        XCTAssertEqual(applying(mixedChange, to: mixed), "[a\\] ![x](y.png) \\[b](https://)")
        // An indented image line continues a paragraph; it stays an image.
        let indented = "Intro\n    ![](tram.jpg)"
        let line = NSRange(location: 6, length: indented.utf16.count - 6)
        let wrapped = try XCTUnwrap(MarkdownEditingRules.pastedLinkChange(
            text: indented, selection: line, pasted: "https://example.test"))
        XCTAssertEqual(applying(wrapped, to: indented), "Intro\n[    ![](tram.jpg)](https://example.test)")
        // Add Link writes the label it is given the same way.
        XCTAssertEqual(MarkdownEditingRules.escapedLinkLabel("![](tram.jpg) [x]"),
                       "![](tram.jpg) \\[x\\]")
        // An image inside another one is part of it.
        XCTAssertEqual(MarkdownEditingRules.escapedLinkLabel("![a ![b](b.png)](a.png) [x]"),
                       "![a ![b](b.png)](a.png) \\[x\\]")
    }

    func testBracketWrapsSelectionAsLinkLabel() throws {
        let text = "Read the moon guide 🪐 today"
        let label = (text as NSString).range(of: "moon guide 🪐")
        let change = try XCTUnwrap(MarkdownEditingRules.bracketChange(
            text: text, selection: label))
        let wrapped = applying(change, to: text)
        XCTAssertEqual(wrapped, "Read the [moon guide 🪐] today")
        XCTAssertEqual(change.selection, NSRange(
            location: (wrapped as NSString).range(of: "]").location + 1, length: 0))

        XCTAssertNil(MarkdownEditingRules.bracketChange(
            text: text, selection: NSRange(location: 3, length: 0)))
        XCTAssertNil(MarkdownEditingRules.bracketChange(
            text: "a\nb", selection: NSRange(location: 0, length: 3)))
        let code = "Run `moon` now"
        XCTAssertNil(MarkdownEditingRules.bracketChange(
            text: code, selection: (code as NSString).range(of: "moon")))
        // Half a surrogate pair would split the planet.
        XCTAssertNil(MarkdownEditingRules.bracketChange(
            text: "🪐", selection: NSRange(location: 0, length: 1)))
    }

    func testCodeBlockWrapsAndUnwrapsWithoutTouchingOutsideText() throws {
        let text = "before\nalpha\nbeta\nafter"
        let selected = (text as NSString).range(of: "alpha\nbeta")
        let change = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .codeBlock,
                text: text,
                selection: selected
            )
        )
        let wrapped = applying(change, to: text)
        XCTAssertEqual(wrapped, "before\n```\nalpha\nbeta\n```\nafter")
        XCTAssertEqual(
            (wrapped as NSString).substring(with: change.selection),
            "alpha\nbeta"
        )

        try assertChange(
            .codeBlock,
            text: wrapped,
            selection: change.selection,
            equals: text,
            selected: selected
        )

        let nestedFence = "alpha\n```\nomega"
        let longer = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .codeBlock,
                text: nestedFence,
                selection: NSRange(
                    location: 0,
                    length: nestedFence.utf16.count
                )
            )
        )
        XCTAssertEqual(
            applying(longer, to: nestedFence),
            "````\nalpha\n```\nomega\n````"
        )

        let informed = "```swift\nlet orbit = 1\n```\nafter"
        let infoChange = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .codeBlock,
                text: informed,
                selection: (informed as NSString).range(of: "let orbit = 1")
            )
        )
        XCTAssertEqual(applying(infoChange, to: informed), "let orbit = 1\nafter")
    }

    func testInvalidUTF16SelectionExpandsToComposedCharacterBoundaries() throws {
        let text = "A👩🏽‍💻B"
        let emoji = (text as NSString).range(of: "👩🏽‍💻")
        let invalid = NSRange(location: emoji.location + 1, length: 1)
        let change = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: .bold,
                text: text,
                selection: invalid
            )
        )
        let result = applying(change, to: text)
        XCTAssertEqual(result, "A**👩🏽‍💻**B")
        XCTAssertEqual(
            (result as NSString).substring(with: change.selection),
            "👩🏽‍💻"
        )

        try assertChange(
            .italic,
            text: text,
            selection: NSRange(location: NSNotFound, length: 20),
            equals: text + "**",
            selected: NSRange(location: text.utf16.count + 1, length: 0)
        )
    }

    private func assertChange(
        _ command: MarkdownEditingCommand,
        text: String,
        selection: NSRange,
        equals expectedText: String,
        selected expectedSelection: NSRange,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let change = try XCTUnwrap(
            MarkdownEditingRules.change(
                for: command,
                text: text,
                selection: selection
            ),
            file: file,
            line: line
        )
        XCTAssertEqual(
            applying(change, to: text),
            expectedText,
            file: file,
            line: line
        )
        XCTAssertEqual(change.selection, expectedSelection, file: file, line: line)
    }

    private func applying(_ change: MarkdownEditingChange, to text: String) -> String {
        (text as NSString).replacingCharacters(
            in: change.range,
            with: change.replacement
        )
    }

    private func caret(atEndOf text: String) -> NSRange {
        NSRange(location: text.utf16.count, length: 0)
    }
}
