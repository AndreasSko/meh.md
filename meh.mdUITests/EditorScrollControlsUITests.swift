import XCTest

#if os(iOS)
final class EditorScrollControlsUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testScrollingDownHidesNoteControlsUntilScrollingUp() {
        let app = launch()
        let editor = openLongNote(in: app)
        let actions = app.buttons["notebook-note-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        XCTAssertTrue(wait(for: actions, hittable: true))

        editor.swipeUp()
        XCTAssertTrue(wait(for: actions, hittable: false),
                      "Scrolling down should hide the note's controls")

        editor.swipeDown()
        XCTAssertTrue(wait(for: actions, hittable: true),
                      "Scrolling up should bring the note's controls back")
        let files = app.buttons["notebook-tree-toggle"]
        if UIDevice.current.userInterfaceIdiom == .phone {
            let back = app.buttons["BackButton"]
            XCTAssertTrue(wait(for: back, hittable: true),
                          "Scrolling up should show Back again")
            back.tap()
        }
        XCTAssertTrue(wait(for: files, hittable: true),
                      "The notebook should remain accessible")
    }

    func testControlsStayWhenTheSettingIsOff() {
        let app = launch()
        app.openNotebookSettings()
        let toggle = app.switches["notebook-appearance-hide-controls"]
        // A switch at the very bottom of the sheet counts as hittable, but a
        // tap there doesn't reach it. A swipe on a busy device can fling it
        // off the top, so move the list in short drags that don't coast.
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch
        for _ in 0..<5 {
            // A tap while the list still scrolls only stops the scroll.
            let frame = settledFrame { toggle.frame }
            if frame.maxY < window.frame.maxY - 120 { break }
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.1,
                       thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, "1")
        // On a busy device a quick synthesized tap leaves the switch as is.
        toggle.switches.firstMatch.press(forDuration: 0.3)
        XCTAssertTrue(waitUntil(timeout: 10) { toggle.value as? String == "0" })
        app.navigationBars["Settings"].buttons["Done"].tap()

        let editor = openLongNote(in: app)
        let actions = app.buttons["notebook-note-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        XCTAssertTrue(wait(for: actions, hittable: true))
        let title = app.buttons["note-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let top = title.frame.minY
        editor.swipeUp()
        XCTAssertLessThan(title.frame.minY, top - 100, "The note did not scroll")
        assertStaysShown(actions, "The note's controls should stay while scrolling")
    }

    func testHistoryKeepsItsControlsWhileScrolling() {
        let app = launch()
        _ = openLongNote(in: app)
        app.buttons["notebook-note-actions"].tap()
        let history = app.noteMenuAction("notebook-version-history", label: "History")
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.tap()
        let preview = app.textViews["note-history-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let done = app.buttons["note-history-done"]
        XCTAssertTrue(wait(for: done, hittable: true))
        preview.swipeUp()
        assertStaysShown(done, "History's Done button should stay while scrolling")
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = UUID().uuidString
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "long-note"
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchEnvironment["MEH_SYNC_CLOUDKIT"] = "0"
        app.launchArguments += ["-editor.mode", "livePreview"]
        app.launch()
        return app
    }

    private func openLongNote(in app: XCUIApplication) -> XCUIElement {
        let note = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "notebook-", "Island journal"
        )).firstMatch
        let editor = app.textViews["markdown-editor"]
        if !editor.waitForExistence(timeout: 5) || note.isHittable {
            if !note.exists { app.revealNotebookSidebar(timeout: 30) }
            XCTAssertTrue(note.waitForExistence(timeout: 15))
            note.tap()
        }
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        return editor
    }

    /// Watches a bar button while a scroll could minimize the bar, then
    /// checks it once more. A minimized bar and a bar laying out again both
    /// report their buttons as a point, and a hittability check on a button
    /// that moves can fail the test outright. So the watch only catches a
    /// button that goes away; the check afterwards, once the button has its
    /// full size, catches a bar that stays minimized.
    private func assertStaysShown(
        _ element: XCUIElement, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 3), .timedOut, message,
                       file: file, line: line)
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            element.exists && element.frame.width > 10
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, message,
                       file: file, line: line)
        XCTAssertTrue(element.isHittable, message, file: file, line: line)
    }

    private func wait(
        for element: XCUIElement, hittable: Bool, timeout: TimeInterval = 5
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == %@", NSNumber(value: hittable)),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
#endif
