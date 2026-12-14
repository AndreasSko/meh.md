import XCTest
#if os(iOS)
import Vision
#endif

final class RecentNotesUITests: XCTestCase {
    func testCollapsedSectionsSurviveRelaunchAndRecentsOpenNotes() throws {
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        var titles: [String] = []
        for index in 0..<2 {
            let newNote = app.newNoteButton
            XCTAssertTrue(newNote.waitForExistence(timeout: 15))
            waitUntilEnabled(newNote)
            activate(newNote)
            commitDefaultTitle(in: app)
            let editor = app.textViews["markdown-editor"]
            XCTAssertTrue(editor.waitForExistence(timeout: 10))
            editor.typeText("Fictional observatory entry \(index)")
            titles.append(app.buttons["note-title"].label)
        }
        showSidebar(app)
        let tree = app.buttons["notebook-tree-toggle"]
        let recentToggle = app.buttons["notebook-recents-toggle"]
        if tree.value as? String == "Expanded" { activate(tree) }
        if recentToggle.value as? String == "Expanded" { activate(recentToggle) }
        XCTAssertEqual(tree.value as? String, "Collapsed")
        XCTAssertEqual(recentToggle.value as? String, "Collapsed")
        app.waitForNotebookIdle()
        app.terminate()
        app.launch()
        let editor = app.textViews["markdown-editor"]
        #if os(macOS)
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, "Fictional observatory entry 1")
        XCTAssertEqual(app.buttons["note-title"].label, titles[1])
        #endif
        showSidebar(app)
        XCTAssertEqual(tree.value as? String, "Collapsed")
        XCTAssertEqual(recentToggle.value as? String, "Collapsed")
        activate(recentToggle)
        let recents = recentButtons(app)
        XCTAssertTrue(recents.element(boundBy: 1).waitForExistence(timeout: 5))
        XCTAssertTrue(recents.element(boundBy: 0).label.contains("entry 1"))
        activate(recents.element(boundBy: 1))
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, "Fictional observatory entry 0")
        // Reading a note leaves the most recently edited note first.
        showSidebar(app)
        XCTAssertTrue(recents.element(boundBy: 0).label.contains("entry 1"))
        XCTAssertTrue(recents.element(boundBy: 1).label.contains("entry 0"))
        capture(app, name: "Recent notes with current fictional previews")
    }

    #if os(iOS)
    func testRecentOpenKeepsFolderCollapsedUntilShowInFiles() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom != .phone,
            "This test verifies compact sidebar navigation."
        )
        continueAfterFailure = false
        let app = makeApp()
        app.launch()

        let appMenu = app.buttons["notebook-app-menu"]
        XCTAssertTrue(appMenu.waitForExistence(timeout: 15))
        appMenu.tap()
        app.buttons["New Folder"].tap()
        let folderName = app.textFields["Name"]
        XCTAssertTrue(folderName.waitForExistence(timeout: 5))
        folderName.typeText("\n")

        let folder = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "notebook-sidebar-folder-")
        ).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        let folderID = folder.identifier.replacingOccurrences(
            of: "notebook-sidebar-folder-", with: ""
        )
        let disclosure = app.descendants(matching: .any)[
            "notebook-disclosure-" + folderID
        ]
        app.chooseRowAction(
            "New Note", on: app.staticTexts["notebook-sidebar-title-" + folderID]
        )
        commitDefaultTitle(in: app)
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        activate(editor)
        editor.typeText("Fictional observatory in the folder")

        showSidebar(app)
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        disclosure.tap()
        XCTAssertEqual(disclosure.value as? String, "Collapsed")
        let note = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "notebook-sidebar-note-")
        ).firstMatch
        XCTAssertFalse(note.exists)

        let recent = recentButtons(app).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        recent.tap()
        XCTAssertTrue(waitUntilHittable(editor))
        showSidebar(app)
        XCTAssertEqual(disclosure.value as? String, "Collapsed")
        XCTAssertFalse(note.exists)

        recent.tap()
        XCTAssertTrue(waitUntilHittable(editor))
        app.buttons["notebook-note-actions"].tap()
        app.buttons["Show in Files"].tap()
        // The highlight fades after about three seconds, so check it first.
        let highlighted = XCTNSPredicateExpectation(
            // The revealed note is also the open one, so its value names both.
            predicate: NSPredicate(format: "value CONTAINS %@", "Revealed in Files"),
            object: note
        )
        XCTAssertEqual(XCTWaiter.wait(for: [highlighted], timeout: 5), .completed)
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        capture(app, name: "Revealed fictional note highlighted in Files")
    }

    func testIPhoneLeadingSwipePinsAndUnpinsWithoutOpeningRecent() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom != .phone,
            "This test verifies the iPhone-only leading swipe interaction."
        )
        continueAfterFailure = false
        let app = makeApp()
        app.launch()

        let firstSource = "Fictional pin target"
        let secondSource = "Fictional active note"
        createRecentNote(in: app, source: firstSource)
        createRecentNote(in: app, source: secondSource)

        showSidebar(app)
        let recents = recentButtons(app)
        let recentsToggle = app.buttons["notebook-recents-toggle"]
        let pinTarget = waitForRecent(
            in: recents, at: 1, containing: firstSource, pinned: false
        )
        pinTarget.swipeRight(velocity: .slow)
        let pinAction = app.buttons["Pin in Recents"]
        XCTAssertTrue(pinAction.waitForExistence(timeout: 5))
        XCTAssertTrue(recentsToggle.isHittable)
        pinAction.tap()
        XCTAssertTrue(pinAction.waitForNonExistence(timeout: 5))
        let pinnedRecent = waitForRecent(
            in: recents, at: 0, containing: firstSource, pinned: true
        )
        XCTAssertTrue(recentsToggle.isHittable)

        pinnedRecent.swipeRight(velocity: .slow)
        let unpinAction = app.buttons["Unpin from Recents"]
        XCTAssertTrue(unpinAction.waitForExistence(timeout: 5))
        unpinAction.tap()
        XCTAssertTrue(unpinAction.waitForNonExistence(timeout: 5))
        let unpinnedRecent = waitForRecent(
            in: recents, at: 1, containing: firstSource, pinned: false
        )
        XCTAssertTrue(recentsToggle.isHittable)

        fullSwipeRight(unpinnedRecent)
        let fullSwipePinned = waitForRecent(
            in: recents, at: 0, containing: firstSource, pinned: true
        )
        waitForRecent(in: recents, at: 1, containing: secondSource, pinned: false)

        fullSwipeRight(fullSwipePinned)
        let fullSwipeUnpinned = waitForRecent(
            in: recents, at: 1, containing: firstSource, pinned: false
        )
        waitForRecent(in: recents, at: 0, containing: secondSource, pinned: false)

        fullSwipeUnpinned.tap()
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(waitUntilHittable(editor))
        XCTAssertEqual(editor.value as? String, firstSource)
    }

    func testIPadContextMenuPinsWithoutOpeningRecent() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom != .pad,
            "This test verifies the iPad context-menu interaction."
        )
        continueAfterFailure = false
        let app = makeApp()
        app.launch()

        let firstSource = "Fictional iPad pin target"
        let secondSource = "Fictional iPad active note"
        createRecentNote(in: app, source: firstSource)
        createRecentNote(in: app, source: secondSource)

        showSidebar(app)
        let recents = recentButtons(app)
        let pinTarget = recents.element(boundBy: 1)
        XCTAssertTrue(pinTarget.waitForExistence(timeout: 5))
        let pinTargetIdentifier = pinTarget.identifier
        app.withoutIdleWait {
            pinTarget.press(forDuration: 1.0)
            let pinAction = app.buttons["Pin in Recents"]
            XCTAssertTrue(pinAction.waitForExistence(timeout: 5))
            XCTAssertEqual(app.textViews["markdown-editor"].value as? String,
                           secondSource)

            pinAction.tap()
        }
        let pinnedRecent = recents.element(boundBy: 0)
        XCTAssertTrue(pinnedRecent.waitForExistence(timeout: 5))
        XCTAssertEqual(pinnedRecent.identifier, pinTargetIdentifier)
        let editor = app.textViews["markdown-editor"]
        XCTAssertEqual(editor.value as? String, secondSource)
        app.typeText(" suffix")
        XCTAssertEqual(editor.value as? String, secondSource + " suffix")
    }

    func testIPadDroppingRecentOnTheOpenNotePastesNothing() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        let recent = recentBesideOpenNote(in: app)
        let editor = app.textViews["markdown-editor"]
        app.withoutIdleWait {
            recent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.5, thenDragTo: editor.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                       withVelocity: .slow, thenHoldForDuration: 1)
        }
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "Fictional open note",
                       "The drag carries the note's link, which the note must not paste")

        // Nor may the title being renamed take it into the note's name.
        let title = app.buttons["note-title"]
        let name = title.label
        title.tap()
        let field = app.textFields["title-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.withoutIdleWait {
            recent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.5, thenDragTo: field.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                       withVelocity: .slow, thenHoldForDuration: 1)
        }
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, name)
    }

    /// The window a drop at the screen's edge opens outlives the app, so
    /// it would change the layout of every test after it. Run by hand.
    func testIPadDraggingRecentToEdgeOpensWindow() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MEH_WINDOW_DRAG_TESTS"] == "1",
            "Set MEH_WINDOW_DRAG_TESTS=1 on a fresh iPad simulator"
        )
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        let recent = recentBesideOpenNote(in: app)
        let windows = app.windows.count
        // The screen's right edge, where the system offers a new window.
        let edge = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.45))
        app.withoutIdleWait {
            recent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.5, thenDragTo: edge, withVelocity: .slow,
                       thenHoldForDuration: 4)
        }
        let noteWindow = app.windows.containing(NSPredicate(
            format: "identifier == %@ AND value == %@",
            "markdown-editor", "Fictional dragged note"
        )).firstMatch
        XCTAssertTrue(noteWindow.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.windows.count, windows)
        // The note opens in a window of its own; the first one keeps its note.
        let sourceWindow = app.windows.containing(NSPredicate(
            format: "identifier == %@ AND value == %@",
            "markdown-editor", "Fictional open note"
        )).firstMatch
        XCTAssertTrue(sourceWindow.exists, "The window with Recents must keep its note")
    }

    /// The Recents row of "Fictional dragged note", while "Fictional open
    /// note" is open beside it.
    private func recentBesideOpenNote(in app: XCUIApplication) -> XCUIElement {
        createRecentNote(in: app, source: "Fictional dragged note")
        createRecentNote(in: app, source: "Fictional open note")
        showSidebar(app)
        let recent = recentButtons(app).matching(NSPredicate(
            format: "label CONTAINS %@", "Fictional dragged note"
        )).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntilHittable(recent))
        XCTAssertEqual(app.textViews["markdown-editor"].value as? String,
                       "Fictional open note")
        return recent
    }

    @discardableResult
    private func waitForRecent(
        in recents: XCUIElementQuery, at index: Int,
        containing source: String, pinned: Bool
    ) -> XCUIElement {
        let row = recents.element(boundBy: index)
        let format = pinned
            ? "label CONTAINS %@ AND value CONTAINS 'Pinned'"
            : "label CONTAINS %@ AND NOT (value CONTAINS 'Pinned')"
        let match = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: format, source), object: row
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [match], timeout: 5), .completed,
            "Expected \(pinned ? "pinned" : "unpinned") '\(source)' at \(index)"
        )
        return row
    }

    private func fullSwipeRight(_ row: XCUIElement) {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    func testLeavingNoteRestoresBrowserUntilNoteIsOpenedAgain() throws {
        try XCTSkipIf(
            UIDevice.current.userInterfaceIdiom != .phone,
            "Requires a compact navigation layout"
        )
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        let newNote = app.newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: 15))
        waitUntilEnabled(newNote)
        newNote.tap()
        commitDefaultTitle(in: app)
        let editor = app.textViews["markdown-editor"]
        editor.tap()
        editor.typeText("Fictional moon journal")
        showSidebar(app)
        XCTAssertFalse(editor.isHittable)

        // Closing the app backgrounds it first, which saves its window.
        app.waitForNotebookIdle()
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        let recentsToggle = app.buttons["notebook-recents-toggle"]
        XCTAssertTrue(recentsToggle.waitForExistence(timeout: 15))
        XCTAssertTrue(recentsToggle.isHittable)
        XCTAssertFalse(editor.isHittable)
        capture(app, name: "Browser after leaving a note and relaunching")

        if recentsToggle.value as? String == "Collapsed" { recentsToggle.tap() }
        let recent = recentButtons(app).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        recent.tap()
        XCTAssertTrue(waitUntilHittable(editor))
        XCTAssertEqual(editor.value as? String, "Fictional moon journal")
        app.waitForNotebookIdle()
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        XCTAssertTrue(waitUntilHittable(editor, timeout: 15))
        XCTAssertEqual(editor.value as? String, "Fictional moon journal")
        capture(app, name: "Explicitly reopened note restored after relaunch")
    }

    func testReadingPositionSurvivesBackgroundAndRelaunch() throws {
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        let newNote = app.newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: 15))
        waitUntilEnabled(newNote)
        newNote.tap()
        commitDefaultTitle(in: app)
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let source = (1...45).map { "Moon log \($0)" }
            .joined(separator: "\n")
        editor.typeText(source)
        // Establish a reading viewport away from the caret.
        editor.swipeDown()
        editor.swipeDown()
        editor.swipeDown()
        editor.swipeUp()
        // XCTest can finish a swipe while the native scroll view decelerates.
        _ = try settledValue {
            try readingLines(in: app.screenshot(), app: app, editor: editor).map(\.text)
        }
        let beforeScreenshot = app.screenshot()
        capture(beforeScreenshot, name: "Reading viewport before background")
        // The navigation controls can cover the top lines after relaunch,
        // and the keyboard can still cover the bottom before backgrounding.
        let anchorY = app.frame.height / 3
        let before = try XCTUnwrap(
            readingLines(in: beforeScreenshot, app: app, editor: editor).min {
                abs($0.y - anchorY) < abs($1.y - anchorY)
            },
            "Expected a visible Moon log entry before backgrounding"
        )
        app.waitForNotebookIdle()
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        // A busy device can show the note before it scrolls back.
        _ = waitUntil(timeout: 10) {
            (try? self.readingLines(in: app.screenshot(), app: app, editor: editor))?
                .contains { $0.text == before.text && abs($0.y - before.y) <= 8 } == true
        }
        let afterScreenshot = app.screenshot()
        capture(afterScreenshot, name: "Restored reading viewport after relaunch")
        let after = try XCTUnwrap(
            readingLines(in: afterScreenshot, app: app, editor: editor).first {
                $0.text == before.text
            },
            "Expected \(before.text) to remain visible after relaunch"
        )
        XCTAssertEqual(after.y, before.y, accuracy: 8, "\(before.text) moved after relaunch")
    }

    private func readingLines(
        in screenshot: XCUIScreenshot, app: XCUIApplication, editor: XCUIElement
    ) throws -> [(text: String, y: CGFloat)] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        // Compare places on screen. While a busy device relaunches, the
        // editor's frame can change between the screenshot and this read.
        let column = editor.frame
        let screen = app.frame
        return (request.results ?? []).compactMap { observation
            -> (text: String, y: CGFloat)? in
            guard let text = observation.topCandidates(1).first?.string,
                  text.hasPrefix("Moon log ") else { return nil }
            let box = observation.boundingBox
            let center = CGPoint(
                x: screen.minX + box.midX * screen.width,
                y: screen.minY + (1 - box.midY) * screen.height
            )
            guard center.x >= column.minX, center.x <= column.maxX else { return nil }
            return (text, center.y)
        }
    }
    #endif

    #if os(macOS)
    func testCaretRestoresAcrossNoteSwitchAndRelaunch() throws {
        continueAfterFailure = false
        let app = makeApp()
        // Restoring the open note relies on macOS keeping windows on quit,
        // which a user setting can turn off.
        app.launchArguments += ["-NSQuitAlwaysKeepsWindows", "YES"]
        app.launch()
        let newNote = app.newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: 15))
        waitUntilEnabled(newNote)
        newNote.click()
        commitDefaultTitle(in: app)
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.typeText("Moon star")
        let originalTitle = app.buttons["note-title"].label
        for _ in 0..<4 { editor.typeKey(.leftArrow, modifierFlags: []) }
        waitUntilEnabled(newNote)
        newNote.click()
        commitDefaultTitle(in: app)
        editor.typeText("A second fictional note")
        let recentToggle = app.buttons["notebook-recents-toggle"]
        if recentToggle.value as? String == "Collapsed" { recentToggle.click() }
        let firstNote = recentButtons(app).element(boundBy: 1)
        firstNote.click()
        let opened = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Moon star"), object: editor
        )
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
        app.typeKey(.tab, modifierFlags: [])
        editor.typeText("bright ")
        XCTAssertEqual(editor.value as? String, "Moon bright star")
        // A normal quit captures the current caret without selecting a note.
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons["note-title"].label, originalTitle)
        app.typeKey(.tab, modifierFlags: [])
        editor.typeText("little ")
        XCTAssertEqual(editor.value as? String, "Moon bright little star")
        capture(app, name: "Caret restored in the last fictional note")
    }
    #endif

    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = UUID().uuidString
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchArguments += ["-editor.mode", "source"]
        return app
    }

    private func recentButtons(_ app: XCUIApplication) -> XCUIElementQuery {
        // The Mac also gives each row's disabled inner button the same id.
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT identifier BEGINSWITH %@ "
                + "AND NOT identifier BEGINSWITH %@ AND enabled == true",
            "notebook-recent-", "notebook-recent-pin-", "notebook-recent-swipe-"
        ))
    }

    private func createRecentNote(in app: XCUIApplication, source: String) {
        let newNote = app.newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: 15))
        waitUntilEnabled(newNote)
        activate(newNote)
        commitDefaultTitle(in: app)
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        activate(editor)
        editor.typeText(source)
        showSidebar(app)
    }

    private func showSidebar(_ app: XCUIApplication) {
        #if os(iOS)
        if !app.buttons["notebook-recents-toggle"].isHittable {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        #endif
        XCTAssertTrue(app.buttons["notebook-recents-toggle"].waitForExistence(timeout: 5))
    }

    private func activate(_ element: XCUIElement) {
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    private func waitUntilEnabled(_ element: XCUIElement) {
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: element
        )
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed)
    }

    private func waitUntilHittable(
        _ element: XCUIElement, timeout: TimeInterval = 10
    ) -> Bool {
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == true"), object: element
        )
        return XCTWaiter.wait(for: [visible], timeout: timeout) == .completed
    }

    private func commitDefaultTitle(in app: XCUIApplication) {
        let titleField = app.textFields["title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 10))
        activate(titleField)
        #if os(macOS)
        titleField.typeKey(.return, modifierFlags: [])
        #else
        titleField.typeText("\n")
        #endif
        XCTAssertTrue(app.textViews["markdown-editor"].waitForExistence(timeout: 5))
    }

    private func capture(_ app: XCUIApplication, name: String) {
        #if os(macOS)
        capture(app.windows.firstMatch.screenshot(), name: name)
        #else
        capture(app.screenshot(), name: name)
        #endif
    }

    private func capture(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
