import XCTest

#if os(iOS)
/// A picture opens in its own viewer, which closes when swiped down, as
/// in Photos; other files still open in Quick Look.
@MainActor
final class PictureViewerUITests: XCTestCase {
    func testSwipingAPictureDownClosesIt() throws {
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        app.revealNotebookSidebar(timeout: 30)
        expandFolder(named: "Lisbon in May", in: app)

        let picture = fileRow(named: "Tram 28.png", in: app)
        let viewer = app.otherElements["notebook-picture-viewer"]
        let close = app.buttons["Close"]
        picture.tap()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share"].exists)
        XCTAssertTrue(app.images["Tram 28.png"].waitForExistence(timeout: 5))

        // A tap hides the buttons and another brings them back.
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        middle.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        middle.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))

        // A short pull springs back and keeps the picture open.
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 40)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertFalse(viewer.waitForNonExistence(timeout: 2))

        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 300)),
                     withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5))
        XCTAssertTrue(picture.waitForExistence(timeout: 5))

        // A zoomed-in picture moves instead, and the close button closes it.
        picture.tap()
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.images["Tram 28.png"].waitForExistence(timeout: 5))
        middle.doubleTap()
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 300)),
                     withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertFalse(viewer.waitForNonExistence(timeout: 2))
        if !close.waitForExistence(timeout: 1) { middle.tap() }
        close.tap()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5))

        // A PDF still opens in Quick Look.
        fileRow(named: "Boarding pass.pdf", in: app).tap()
        let quickLook = app.otherElements["QLPreviewControllerView"]
        XCTAssertTrue(quickLook.waitForExistence(timeout: 10))
        XCTAssertFalse(viewer.exists)
        let done = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Done", "close", "Close"]
        )).firstMatch
        if !done.waitForExistence(timeout: 2) { middle.tap() }
        done.tap()
        XCTAssertTrue(quickLook.waitForNonExistence(timeout: 5))
    }

    func testSwipingAPictureInANoteDownClosesIt() throws {
        continueAfterFailure = false
        let app = makeApp()
        app.launch()
        app.revealNotebookSidebar(timeout: 30)
        expandFolder(named: "Lisbon in May", in: app)
        fileRow(named: "Trip notes", in: app).tap()

        let picture = app.buttons["Tram 28 at Graça"]
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        picture.tap()
        let viewer = app.otherElements["notebook-picture-viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.images["Tram 28.png"].waitForExistence(timeout: 5))

        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 300)),
                     withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5))
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textViews["markdown-editor"].exists)
    }

    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] =
            "picture-viewer-\(UUID().uuidString)"
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "attachments"
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchArguments += ["-AppleLanguages", "(en)"]
        return app
    }

    private func expandFolder(named name: String, in app: XCUIApplication) {
        let title = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label == %@ OR value == %@)",
            "notebook-sidebar-title-", name, name
        )).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "\(name) missing in Files")
        let id = title.identifier.replacingOccurrences(of: "notebook-sidebar-title-", with: "")
        let control = app.descendants(matching: .any)["notebook-disclosure-" + id]
        XCTAssertTrue(control.waitForExistence(timeout: 5))
        if control.value as? String != "Expanded" { control.tap() }
    }

    private func fileRow(named name: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@",
            "notebook-sidebar-title-", name
        )).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(name) missing in Files")
        return row
    }
}
#endif
