import XCTest

#if os(iOS)
final class MarkdownListSwipeUITests: XCTestCase {
    func testSwipingAListItemIndentsAndOutdentsIt() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = UUID().uuidString
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchArguments += ["-editor.mode", "livePreview"]
        app.launch()

        let newNote = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(newNote.waitForExistence(timeout: 15))
        newNote.tap()
        let title = app.textFields["title-field"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeText("\n")

        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("- Tent\nStove\n[ ] Star chart")
        XCTAssertEqual(editor.value as? String, "- Tent\n- Stove\n- [ ] Star chart")

        let noteTitle = app.buttons["note-title"]
        XCTAssertTrue(noteTitle.waitForExistence(timeout: 5))
        func swipe(line: Int, by distance: CGFloat) {
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(
                    dx: editor.frame.minX + 120,
                    dy: noteTitle.frame.maxY + [27, 49, 73][line]
                ))
            start.press(
                forDuration: 0.1,
                thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                withVelocity: .fast,
                thenHoldForDuration: 0.05
            )
        }

        // A short press near the caret used to start dragging it before
        // the swipe could indent the item.
        swipe(line: 2, by: 120)
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n- Stove\n  - [ ] Star chart"
        }, "Swipe at the caret left source as \(editor.value ?? "nil")")
        swipe(line: 2, by: -90)
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n- Stove\n- [ ] Star chart"
        })

        swipe(line: 1, by: 120)
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n  - Stove\n- [ ] Star chart"
        }, "Swipe right left source as \(editor.value ?? "nil")")
        swipe(line: 2, by: 120)
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n  - Stove\n  - [ ] Star chart"
        }, "Swipe right on a task left source as \(editor.value ?? "nil")")
        swipe(line: 1, by: -120)
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n- Stove\n  - [ ] Star chart"
        }, "Swipe left left source as \(editor.value ?? "nil")")
        swipe(line: 0, by: -120)
        XCTAssertEqual(editor.value as? String, "- Tent\n- Stove\n  - [ ] Star chart")

        editor.typeText("s")
        XCTAssertTrue(waitForSource(editor) {
            $0 == "- Tent\n- Stove\n  - [ ] Star charts"
        }, "Swipes moved the caret")
    }

    private func waitForSource(
        _ editor: XCUIElement,
        where predicate: (String) -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let source = editor.value as? String, predicate(source) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }
}
#endif
