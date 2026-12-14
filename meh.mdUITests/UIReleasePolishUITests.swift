import XCTest
#if os(iOS)
import UIKit

@MainActor
final class UIReleasePolishUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] =
            "release-polish-\(UUID().uuidString)"
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchArguments += ["-editor.mode", "source"]
    }

    override func tearDownWithError() throws {
        if app.state == .runningForeground { app.terminate() }
    }

    func testEmptyLibraryCanCreateAndEditItsFirstNote() throws {
        app.launch()
        let startWriting = app.buttons["notebook-start-writing"]
        XCTAssertTrue(startWriting.waitForExistence(timeout: 20),
                      "The empty library should lead with Start Writing")
        XCTAssertTrue(app.buttons["notebook-empty-import"].isHittable)
        capture("Empty library")

        startWriting.tap()
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["title-field"].exists,
                       "Start Writing should open the body without a title prompt")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5),
                      "Start Writing should focus the new note for immediate typing")
        editor.typeText("A first note written in an isolated preview.")

        XCTAssertTrue(app.buttons["note-title"].waitForExistence(timeout: 5))
        XCTAssertTrue((editor.value as? String)?.contains("isolated preview") == true)
        capture("First note is created and edited")
    }

    func testReturnFromTitleContinuesAtStartOfBody() throws {
        app.launch()
        let plus = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 20))
        plus.tap()
        let title = app.textFields["title-field"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.typeText("Fictional travel log\n")
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.typeText("Harbor observations")

        let noteTitle = app.buttons["note-title"]
        XCTAssertTrue(noteTitle.waitForExistence(timeout: 5))
        noteTitle.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.typeText("\n")
        XCTAssertTrue(noteTitle.waitForExistence(timeout: 5))
        editor.typeText("Day one. ")

        XCTAssertEqual(editor.value as? String, "Day one. Harbor observations",
                       "Return from the title should continue at the body's start")
    }

    func testEmptyLibraryImportOpensPickerAndCanCancel() throws {
        app.launch()
        let importButton = app.buttons["notebook-empty-import"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 20))
        importButton.tap()

        let files = app.buttons["notebook-import-files"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["notebook-import-folder"].firstMatch.exists)
        capture("Empty library import choices")
        files.tap()

        filesPickerCancel().tap()
        XCTAssertTrue(importButton.waitForExistence(timeout: 10),
                      "Cancel should return to the empty library")
    }

    func testBrowserActionsOfferImport() throws {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "writing"
        app.launch()
        app.revealNotebookSidebar(timeout: 30)
        let importMenu = try XCTUnwrap(
            app.notebookMenuAction(identifier: "notebook-import-browser", timeout: 15))
        importMenu.tap()
        XCTAssertTrue(app.buttons["Import Files…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Import Folder…"].exists)
        capture("Import file and folder actions")
        app.buttons["Import Files…"].tap()
        let cancel = filesPickerCancel()
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 10))
    }

    func testFormattingCommandChangesTheNoteSource() throws {
        app.launch()
        let plus = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 20))
        plus.tap()
        let title = app.textFields["title-field"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.typeText("Fictional formatting sample\n")
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.typeText("Harbor observations")
        editor.doubleTap()
        let bold = app.buttons["editor-command-bold"]
        XCTAssertTrue(bold.waitForExistence(timeout: 5))
        XCTAssertTrue(bold.isHittable)
        bold.tap()

        XCTAssertTrue((editor.value as? String)?.contains("**") == true,
                      "Bold should be written as literal Markdown in the note")
        capture("Formatting command updates literal Markdown")
    }

    func testLongNoteTitleRemainsAccessibleInTheToolbar() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "This toolbar acceptance check targets iPad."
        )
        app.launch()
        let plus = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 20))
        plus.tap()
        let titleField = app.textFields["title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 10))
        let longTitle = String(repeating: "Fictional voyage ", count: 4)
        titleField.typeText(longTitle + "\n")
        let title = app.buttons["note-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, longTitle)
        XCTAssertTrue(title.isHittable)
        capture("IPad note title in the editor toolbar")
    }

    func testNoteContextActionCreatesFolderBesideTheNote() throws {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "writing"
        app.launch()
        let tree = app.buttons["notebook-tree-toggle"]
        XCTAssertTrue(tree.waitForExistence(timeout: 20))
        if tree.value as? String == "Collapsed" { tree.tap() }
        let recents = app.buttons["notebook-recents-toggle"]
        if recents.value as? String == "Expanded" { recents.tap() }

        let note = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", "Fictional field notes"
        )).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        app.withoutIdleWait {
            note.press(forDuration: 1)
            // Creating beside a note lives in its New submenu.
            // Context menus may drop a submenu's identifier, so match its
            // label too.
            let newMenu = app.buttons.matching(NSPredicate(
                format: "identifier == %@ OR label == %@", "notebook-menu-new", "New"
            )).firstMatch
            XCTAssertTrue(newMenu.waitForExistence(timeout: 5))
            newMenu.tap()
            let newFolder = app.buttons.matching(NSPredicate(
                format: "identifier == %@ OR label == %@",
                "notebook-menu-new-folder", "New Folder"
            )).firstMatch
            XCTAssertTrue(newFolder.waitForExistence(timeout: 5))
            capture("Note context actions")
            newFolder.tap()
        }

        let folderName = app.textFields["Name"]
        XCTAssertTrue(folderName.waitForExistence(timeout: 5))
        folderName.typeText("Fictional folder\n")
        let folder = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", "Fictional folder"
        )).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        capture("Folder created beside the selected note")
    }

    func testNoteMenusExposeTemplatesAndEditorDisplay() throws {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "writing"
        // An argument-domain override would keep winning over menu changes.
        // This test switches modes through the UI in its fresh fixture suite.
        app.launchArguments = []
        app.launch()
        let tree = app.buttons["notebook-tree-toggle"]
        XCTAssertTrue(tree.waitForExistence(timeout: 20))
        if tree.value as? String == "Collapsed" { tree.tap() }
        let recents = app.buttons["notebook-recents-toggle"]
        if recents.value as? String == "Expanded" { recents.tap() }

        let note = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", "Fictional field notes"
        )).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        app.withoutIdleWait {
            note.press(forDuration: 1)
            let templates = app.buttons["Templates & Snippets"]
            XCTAssertTrue(templates.waitForExistence(timeout: 10))
            capture("Templates and Snippets submenu is reachable")
            templates.tap()
            let useAsTemplate = app.buttons["Use as Template"]
            XCTAssertTrue(useAsTemplate.waitForExistence(timeout: 5))
            useAsTemplate.tap()
        }

        note.tap()
        let noteActions = app.buttons["notebook-note-actions"]
        XCTAssertTrue(noteActions.waitForExistence(timeout: 10))
        noteActions.tap()
        let editorDisplay = app.buttons["Editor Display"]
        XCTAssertTrue(editorDisplay.waitForExistence(timeout: 5))
        editorDisplay.tap()
        let livePreview = app.buttons["Live Preview"]
        XCTAssertTrue(livePreview.waitForExistence(timeout: 5))
        app.buttons["Markdown Source"].tap()
        noteActions.tap()
        editorDisplay.tap()
        XCTAssertTrue(livePreview.waitForExistence(timeout: 5))
        capture("Editor Display choices are reachable")
        livePreview.tap()
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue((editor.value as? String)?.contains("Fictional") == true)
        capture("Live preview keeps the note source available")
        noteActions.tap()
        editorDisplay.tap()
        XCTAssertTrue(livePreview.waitForExistence(timeout: 5))
        let modeValue = livePreview.value
        capture("Live Preview remains checked when reopened")
        XCTAssertTrue(livePreview.isSelected
                      || (modeValue as? NSNumber)?.boolValue == true
                      || modeValue as? String == "1",
                      "Live Preview should remain checked: \(livePreview.debugDescription), "
                      + "value: \(String(describing: modeValue))")
        livePreview.tap()
        editor.tap()
        capture("Live Preview renders outside the active paragraph")
    }

    func testPlusContextActionOffersImport() throws {
        app.launch()
        let plus = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 20))
        plus.press(forDuration: 1)
        // Menus may drop a submenu's identifier, so match its label too.
        let importMenu = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "notebook-menu-import", "Import"
        )).firstMatch
        XCTAssertTrue(importMenu.waitForExistence(timeout: 5))
        capture("Plus context actions with Import")
        importMenu.tap()
        let files = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@",
            "notebook-menu-import-files", "Import Files…"
        )).firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@",
            "notebook-menu-import-folder", "Import Folder…"
        )).firstMatch.exists)
        capture("Plus Import submenu")
        // No Files-or-Folder dialog in between: the picker opens directly.
        files.tap()
        _ = filesPickerCancel()
        XCTAssertFalse(app.buttons["notebook-import-files"].exists)
    }

    func testPlusContextActionCreatesFolder() throws {
        app.launch()
        let plus = app.buttons["notebook-new-item"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 20))
        plus.press(forDuration: 1)
        let newFolder = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@",
            "notebook-menu-new-folder", "New Folder"
        )).firstMatch
        XCTAssertTrue(newFolder.waitForExistence(timeout: 5))
        newFolder.tap()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.typeText("Fictional quick folder\n")
        let folder = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", "Fictional quick folder"
        )).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        capture("Plus context action creates a folder")
    }

    func testRetryCountdownMatchesTheDisabledRetryWindow() throws {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "sync-status"
        app.launchEnvironment["MEH_NOTEBOOK_RETRY_TEST"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_RETRY_SECONDS"] = "12"
        app.launch()

        let details = app.buttons["notebook-sync-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 30))
        details.tap()
        let statusTitle = app.staticTexts["note-sync-status"]
        XCTAssertTrue(statusTitle.waitForExistence(timeout: 15))

        let failureTitle = statusTitle.label
        XCTAssertEqual(failureTitle, "Can't reach iCloud")
        let countdown = app.staticTexts["sync-retry-countdown"]
        XCTAssertTrue(countdown.waitForExistence(timeout: 10))
        XCTAssertTrue(countdown.label.contains("You can try again in"))
        let retry = app.buttons["sync-now"]
        XCTAssertFalse(retry.exists,
                       "The countdown replaces Try Again until retry is allowed")
        capture("Retry countdown")

        XCTAssertTrue(retry.waitForExistence(timeout: 20))
        XCTAssertTrue(retry.isEnabled)
        XCTAssertFalse(countdown.exists,
                       "The countdown should disappear as retry becomes available")
        XCTAssertEqual(statusTitle.label, failureTitle,
                       "The sync headline should remain stable after the cooldown")
        capture("Retry becomes available when countdown ends")
    }

    func testOfflineSyncStatusIsShortAndRetriesAutomatically() throws {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "sync-status"
        app.launchEnvironment["MEH_NOTEBOOK_RETRY_TEST"] = "offline"
        app.launchEnvironment["MEH_NOTEBOOK_RETRY_SECONDS"] = "30"
        app.launch()

        let details = app.buttons["notebook-sync-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 30))
        details.tap()
        let statusTitle = app.staticTexts["note-sync-status"]
        XCTAssertTrue(statusTitle.waitForExistence(timeout: 15))
        XCTAssertEqual(statusTitle.label, "You're offline")
        XCTAssertEqual(app.staticTexts["sync-failure-explanation"].label,
                       "Notes sync again once you're back online.")
        let countdown = app.staticTexts["sync-retry-countdown"]
        XCTAssertTrue(countdown.waitForExistence(timeout: 10))
        XCTAssertTrue(countdown.label.contains("Trying again in"))
        XCTAssertFalse(app.buttons["sync-now"].exists)
        capture("Offline sync status")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The system's Files picker runs in a process of its own, which a busy
    /// runner can take half a minute to start.
    private func filesPickerCancel() -> XCUIElement {
        let cancel = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Cancel", "Abbrechen"]
        )).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 60),
                      "The native Files picker should expose Cancel")
        return cancel
    }
}
#endif
