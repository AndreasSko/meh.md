import XCTest

#if os(iOS)
/// Include File can bring in a new photo, which lands next to the note as
/// a JPEG and shows in the note at once. Undo takes it out again.
@MainActor
final class IncludeNewFileUITests: XCTestCase {
    func testAddingAPhotoFromIncludeFile() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = "include-\(UUID().uuidString)"
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchEnvironment["MEH_KEEP_NOTICES"] = "1"
        app.launchArguments += ["-editor.mode", "livePreview", "-AppleLanguages", "(en)"]
        app.launch()

        let newNote = app.newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: 20))
        newNote.tap()
        nameNewNote("Market day", in: app)
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        assertKeyboardFocus(on: editor)
        editor.typeText("Stall by the fountain:\n")
        pause()

        toolbarButton("editor-command-include-file", in: app).tap()
        // An empty notebook points at the new menu instead of a dead end.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "Add one with +"
        )).firstMatch.waitForExistence(timeout: 10))
        pause()
        app.buttons["file-include-add"].tap()
        XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 5))
        let photos = app.buttons["Photo Library"]
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        pause()
        photos.tap()

        // The picker runs out of process, in the simulator's own language.
        // On a busy runner it starts slowly, and one look at its grid can
        // take ten seconds.
        let photo = app.images.matching(NSPredicate(
            format: "label BEGINSWITH 'Photo' OR label BEGINSWITH 'Foto'"
        )).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        pause()
        photo.tap()
        let done = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Done", "Add", "Fertig", "Hinzufügen"]
        )).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        XCTAssertTrue(waitForValue(of: editor) {
            $0.contains("![](") && ($0.contains(".jpeg)") || $0.contains(".jpg)"))
        },
                      "Expected the photo as a JPEG in the note")
        let toast = app.otherElements["notebook-file-added-bar"]
        XCTAssertTrue(toast.waitForExistence(timeout: 5))
        XCTAssertTrue(toast.staticTexts.matching(NSPredicate(
            format: "label ENDSWITH %@", "to Top Level"
        )).firstMatch.exists)
        pause(2)

        app.buttons["notebook-file-added-bar-action"].tap()
        XCTAssertTrue(waitForValue(of: editor) { $0 == "Stall by the fountain:\n" },
                      "Expected Undo to take the photo out of the note")
        XCTAssertTrue(toast.waitForNonExistence(timeout: 5))
        assertKeyboardFocus(on: editor)
        pause()

        // The photo went to Trash, so the notebook has no files again.
        toolbarButton("editor-command-include-file", in: app).tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "no files yet"
        )).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
    }

    private func toolbarButton(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        let command = app.buttons[identifier].firstMatch
        let toolbar = app.collectionViews["editor-keyboard-toolbar"]
        XCTAssertTrue(toolbar.waitForExistence(timeout: 5))
        for _ in 0..<8 where !command.isHittable { toolbar.swipeLeft() }
        XCTAssertTrue(command.isHittable, "Could not reveal \(identifier)")
        return command
    }

    private func waitForValue(
        of element: XCUIElement, matching condition: @escaping (String) -> Bool
    ) -> Bool {
        let predicate = NSPredicate { object, _ in
            condition((object as? XCUIElement)?.value as? String ?? "")
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            // While a new photo first draws, one read of the editor took
            // 19 s on a busy runner.
            timeout: 60) == .completed
    }

    /// Slows the test down for a screen recording of it.
    private func pause(_ seconds: TimeInterval = 1) {
        guard ProcessInfo.processInfo.environment["MEH_UI_RECORDING"] == "1" else { return }
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
