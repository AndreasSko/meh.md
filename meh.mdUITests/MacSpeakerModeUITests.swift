import XCTest

#if os(macOS)
final class MacSpeakerModeUITests: XCTestCase {
    /// The island starts in the toolbar, which narrows the search field.
    /// Dragged over the note it gives that space back, docks again when
    /// dragged up, and its × turns Speaker Mode off.
    @MainActor
    func testIslandMovesBetweenToolbarAndNote() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = UUID().uuidString
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "long-note"
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchEnvironment["MEH_SYNC_CLOUDKIT"] = "0"
        app.launchArguments += [
            "-labs.speakerMode", "YES", "-speaker.lengthMinutes", "15",
            "-AppleLanguages", "(en)",
        ]
        app.openWindow()
        app.launch()
        defer { app.terminate() }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let note = window.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label == %@ OR value == %@)",
            "notebook-sidebar-title-", "Island journal", "Island journal"
        )).firstMatch
        let showSidebar = window.buttons["Show Sidebar"]
        if showSidebar.exists { showSidebar.click() }
        XCTAssertTrue(note.waitForExistence(timeout: 15))
        note.click()

        let search = window.searchFields.firstMatch
        let actions = window.menuButtons["notebook-note-actions"]
        let island = window.buttons["speaker-island"]
        let close = window.buttons["speaker-close"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        // Speaker Mode turns Reading Mode on, whose Edit button is wider
        // than the Aa it replaces. Measure the search field with it on.
        toggle("notebook-reading-mode", label: "Reading Mode", in: app, actions: actions)
        XCTAssertTrue(window.buttons["notebook-reading-edit"].waitForExistence(timeout: 5))
        let searchWidth = settledValue { search.frame.width }

        toggle("notebook-speaker-mode", label: "Speaker Mode", in: app, actions: actions)
        XCTAssertTrue(island.waitForExistence(timeout: 5))
        XCTAssertLessThan(island.frame.midY, window.frame.minY + 60, "Starts in the toolbar")
        XCTAssertTrue(close.isHittable)
        let dockedFrame = island.frame
        attachScreenshot(of: window, named: "speaker-docked")

        drag(island, to: window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)))
        XCTAssertTrue(close.waitForExistence(timeout: 5), "Over the note the island shows a ×")
        XCTAssertGreaterThan(island.frame.midY, window.frame.minY + 200)
        XCTAssertEqual(search.frame.width, searchWidth, accuracy: 1,
                       "Out of the toolbar, the search field gets its space back")
        attachScreenshot(of: window, named: "speaker-floating")

        let startPause = window.buttons["speaker-island-start-pause"]
        startPause.click()
        XCTAssertEqual(startPause.label, "Pause Timer", "The island starts the timer itself")
        island.click()
        XCTAssertTrue(window.buttons["speaker-start-pause"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])

        drag(island, to: window.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0))
            .withOffset(CGVector(dx: 0, dy: 20)))
        XCTAssertTrue(island.wait(for: \.frame, toEqual: dockedFrame, timeout: 5),
                      "Dragged back up, the island docks in the toolbar")
        XCTAssertLessThan(island.frame.midY, window.frame.minY + 60)

        drag(island, to: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.6)))
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.click()
        XCTAssertTrue(island.waitForNonExistence(timeout: 5), "× turns Speaker Mode off")
    }

    @MainActor
    private func drag(_ island: XCUIElement, to target: XCUICoordinate) {
        island.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.1, thenDragTo: target, withVelocity: .slow,
                   thenHoldForDuration: 0.1)
    }

    @MainActor
    private func toggle(
        _ identifier: String, label: String, in app: XCUIApplication, actions: XCUIElement
    ) {
        actions.click()
        let item = app.menuItems.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", identifier, label
        )).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
    }

    @MainActor
    private func attachScreenshot(of window: XCUIElement, named name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
