import XCTest

/// Opt-in, on two disposable iPhones and the local sync server. The first
/// seeds a notebook with files and uploads them; the second, which has
/// none of the files, runs the other phases in order.
final class FileDownloadUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let workspace = environment["MEH_FILE_DOWNLOAD_TEST_WORKSPACE"] ?? ""
        let port = Int(environment["MEH_FILE_DOWNLOAD_TEST_PORT"] ?? "") ?? 0
        try XCTSkipUnless(
            !workspace.isEmpty && (1...65_535).contains(port),
            "Needs the local sync server and two simulators."
        )
        app = XCUIApplication()
        app.launchEnvironment["MEH_SYNC_TEST_TRANSPORT"] = "loopback"
        app.launchEnvironment["MEH_SYNC_URL"] = "http://127.0.0.1:\(port)"
        app.launchEnvironment["MEH_SYNC_WORKSPACE"] = workspace
        // Automatic sync: a notebook that only holds folders has no note
        // to open, which the sync details helpers need.
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "1"
    }

    override func tearDownWithError() throws {
        app?.terminate()
    }

    func test01SeedFilesOnFirstDevice() {
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "attachments"
        app.launch()
        waitForNotebook()
        // Automatic sync sends the notes, then the files.
        sleep(15)
    }

    func test02LowDataModeWaitsAndAsks() {
        app.launchEnvironment["MEH_LOW_DATA_MODE"] = "1"
        app.launchEnvironment["MEH_DOWNLOAD_ASK_BYTES"] = "1000"
        app.launch()
        waitForNotebook()
        openNote("Trip notes", inFolder: "Lisbon in May")
        let card = embed(containing: "Boarding pass.pdf")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.label.contains("Paused in Low Data Mode"), card.label)
        card.tap()
        let download = app.buttons["notebook-download-confirm"]
        XCTAssertTrue(download.waitForExistence(timeout: 5))
        capture("low-data-mode-popover")
        pause()
        download.tap()
        // Quick Look shows the file once it is here.
        let close = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Done", "Close", "close"])).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        close.tap()
        XCTAssertTrue(embed(containing: "Tram 28.png").label
            .contains("Paused in Low Data Mode"))
    }

    func test03WithTheNoteDownloadsItsFiles() {
        app.launch()
        waitForNotebook()
        app.openSyncBackupsSettings()
        let picker = app.buttons["notebook-file-downloads"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.label.contains("With the Note"), picker.label)
        // The menu opens from the value at the row's end.
        picker.staticTexts["With the Note"].tap()
        func item(_ title: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(
                format: "label BEGINSWITH %@ AND identifier != %@",
                title, "notebook-file-downloads"
            )).firstMatch
        }
        XCTAssertTrue(item("Always").waitForExistence(timeout: 5))
        capture("file-downloads-menu")
        pause()
        item("With the Note").tap()
        app.navigationBars["Sync & Backups"].buttons.firstMatch.tap()
        let done = app.navigationBars["Settings"].buttons.element(boundBy: 0)
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        openNote("Trip notes", inFolder: "Lisbon in May")
        // Until the image is here, its card is labeled with the file name.
        let image = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@", "Tram 28 at Graça")).firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 20), "The note's image downloads")
        capture("note-files-downloaded")
        pause()
    }

    /// Holds a moment, so a screen recording shows it.
    private func pause() {
        Thread.sleep(forTimeInterval: 1.5)
    }

    private func embed(containing name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", name + ",")).firstMatch
    }

    private func waitForNotebook() {
        app.revealNotebookSidebar()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", "Lisbon in May"
        )).firstMatch.waitForExistence(timeout: 30))
    }

    private func openNote(_ title: String, inFolder folder: String) {
        func row(_ title: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@",
                "notebook-sidebar-title-", title
            )).firstMatch
        }
        let parent = row(folder)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        let id = parent.identifier.replacingOccurrences(of: "notebook-sidebar-title-", with: "")
        let disclosure = app.descendants(matching: .any)["notebook-disclosure-" + id]
        if disclosure.value as? String == "Collapsed" { disclosure.tap() }
        let note = row(title)
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        note.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
