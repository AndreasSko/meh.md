import XCTest

final class ReadmeScreenshotUITests: XCTestCase {
    /// Attaches the README and App Store screenshots to the test result.
    /// `Tools/AppStore/capture.sh` runs it on an iPhone and an
    /// iPad simulator and on the Mac; see docs/screenshots.md.
    func testReadmeScreens() throws {
        let app = try launch()
        func recent(_ title: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                "notebook-recent-", title
            )).firstMatch
        }
        let lisbon = recent("Lisbon in May")
        let review = recent("Weekly review 2026-10-24")

#if os(iOS)
        let device = app.frame.width >= 600 ? "ipad" : "iphone"
        XCTAssertTrue(lisbon.waitForExistence(timeout: 15))
        let editor = app.textViews["markdown-editor"]
        if device == "iphone" {
            shot("iphone-library") { XCUIScreen.main.screenshot() }
        }
        // The same note on every device, for the sync screenshots. The iPad
        // shows the library next to it.
        review.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        shot(device == "ipad" ? "ipad-library" : "iphone-review") {
            XCUIScreen.main.screenshot()
        }
        app.revealNotebookSidebar()
        lisbon.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        if device == "iphone" {
            shot("iphone-note") { XCUIScreen.main.screenshot() }
        }

        app.buttons["notebook-note-actions"].tap()
        let history = app.noteMenuAction("notebook-version-history", label: "History")
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.tap()
        showHistory(at: "8:50", in: app)
        shot("\(device)-history") { XCUIScreen.main.screenshot() }

        // Then the note on its own, without the library.
        if device == "ipad" {
            app.buttons["note-history-done"].tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 15))
            app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Sidebar"))
                .firstMatch.tap()
            shot("ipad-note") { XCUIScreen.main.screenshot() }
        }
#else
        XCTAssertTrue(lisbon.waitForExistence(timeout: 30))
        let window = app.windows.firstMatch
        review.click()
        XCTAssertTrue(app.textViews["markdown-editor"].waitForExistence(timeout: 15))
        shot("mac-library") { window.screenshot() }

        lisbon.click()
        XCTAssertTrue(app.textViews["markdown-editor"].waitForExistence(timeout: 15))
        shot("mac-note") { window.screenshot() }

        app.descendants(matching: .any)["notebook-note-actions"].firstMatch.click()
        let history = app.noteMenuAction("notebook-version-history", label: "History")
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.click()
        showHistory(at: "8:50", in: app)
        shot("mac-history") { window.screenshot() }
#endif
    }

    /// The snippet menu over a workout log, one snippet per workout.
    func testSnippetScreens() throws {
        let app = try launch("training")
        if draft { openRecent("Training Log 2026", in: app) }
        else { openNote("Training log", inFolder: "Areas", in: app) }
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
#if os(iOS)
        let device = app.frame.width >= 600 ? "ipad" : "iphone"
        // Below the text puts the cursor on the empty last line.
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        let menu = app.buttons["editor-snippet-menu"]
        let toolbar = app.collectionViews["editor-keyboard-toolbar"]
        XCTAssertTrue(toolbar.waitForExistence(timeout: 5))
        for _ in 0 ..< 5 where !menu.isHittable { toolbar.swipeLeft() }
        menu.tap()
        XCTAssertTrue(app.buttons["Pull"].firstMatch.waitForExistence(timeout: 5))
        shot("\(device)-snippets") { XCUIScreen.main.screenshot() }
        if draft {
            app.buttons["Push"].firstMatch.tap()
            let inserted = XCTNSPredicateExpectation(predicate: NSPredicate(
                format: "value CONTAINS %@", "Straight Bar Dips"), object: editor)
            wait(for: [inserted], timeout: 10)
            shot(device + "-inserted") { XCUIScreen.main.screenshot() }
        }
#else
        // Focus the editor, so the sidebar selection turns grey, and put
        // the cursor on the empty last line.
        editor.click()
        editor.typeKey(.downArrow, modifierFlags: .command)
        app.buttons["editor-formatting"].click()
        let menu = app.descendants(matching: .any)["editor-snippet-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        // The menu sits past the end of the formatting row. The row itself
        // is covered by its buttons, so scroll at a point instead.
        let row = app.descendants(matching: .any)["editor-formatting-commands"].firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0 ..< 3 where !menu.isHittable {
            row.scroll(byDeltaX: -150, deltaY: 0)
            pause(0.5)
        }
        menu.click()
        XCTAssertTrue(app.menuItems["Pull"].firstMatch.waitForExistence(timeout: 5))
        // Menus are separate windows, so crop the whole screen to the window.
        pause(1.5)
        let frame = app.windows.firstMatch.frame
        let screen = XCUIScreen.main.screenshot().image
        var bounds = CGRect(origin: .zero, size: screen.size)
        let image = try XCTUnwrap(screen.cgImage(
            forProposedRect: &bounds, context: nil, hints: nil))
        // XCUIScreen.main is the primary display, the one with the menu bar.
        let primary = try XCTUnwrap(NSScreen.screens.first)
        let scale = CGFloat(image.width) / primary.frame.width
        let crop = try XCTUnwrap(image.cropping(to: CGRect(
            x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale)))
        let attachment = XCTAttachment(image: NSImage(cgImage: crop, size: frame.size))
        attachment.name = "mac-snippets"
        attachment.lifetime = .keepAlways
        add(attachment)
        if draft {
            app.menuItems["Push"].firstMatch.click()
            let inserted = XCTNSPredicateExpectation(predicate: NSPredicate(
                format: "value CONTAINS %@", "Straight Bar Dips"), object: editor)
            wait(for: [inserted], timeout: 10)
            shot("mac-inserted") { app.windows.firstMatch.screenshot() }
        }
#endif
    }

    private var draft: Bool {
        ProcessInfo.processInfo.environment["MEH_STORE_DRAFT"] == "1"
    }

    private func openRecent(_ title: String, in app: XCUIApplication) {
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "notebook-recent-", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        activate(row)
        XCTAssertTrue(app.textViews["markdown-editor"].waitForExistence(timeout: 15))
    }

    func testStoreContact() throws {
        try XCTSkipUnless(draft)
        let app = try launch("contact")
        openRecent("Project Staying in Touch", in: app)
#if os(macOS)
        let window = app.windows.firstMatch
        shot("mac-contact-narrow") { window.screenshot() }
        // The iPhone sync slide shows a wider Mac behind the phone.
        resize(window, to: CGSize(width: 1440, height: 900))
        shot("mac-contact") { window.screenshot() }
#else
        shot(app.frame.width >= 600 ? "ipad-contact" : "iphone-contact") { XCUIScreen.main.screenshot() }
#endif
    }

    private func storeShot(_ suffix: String, in app: XCUIApplication) {
#if os(macOS)
        shot("mac-" + suffix) { app.windows.firstMatch.screenshot() }
#else
        shot((app.frame.width >= 600 ? "ipad-" : "iphone-") + suffix) { XCUIScreen.main.screenshot() }
#endif
    }

    func testStoreWide() throws {
        try XCTSkipUnless(draft)
        let app = try launch()
        openRecent("meh.md", in: app)
        storeShot("intro", in: app)
#if os(iOS)
        app.revealNotebookSidebar()
#endif
        openRecent("Mission Statement", in: app)
        activate(app.descendants(matching: .any)["notebook-note-actions"].firstMatch)
        let history = app.noteMenuAction("notebook-version-history", label: "History")
        XCTAssertTrue(history.waitForExistence(timeout: 8))
        activate(history)
        showHistory(at: "8:50", in: app)
        let preview = app.descendants(matching: .any)["note-history-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
#if os(macOS)
        let next = app.buttons["Next change"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10))
        next.click()
#else
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.68))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.47))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
#endif
        storeShot("versions", in: app)
    }

    func testStoreShopping() throws {
        try XCTSkipUnless(draft)
        let app = try launch("milk")
        openRecent("Shopping", in: app)
        storeShot("shopping", in: app)
    }

    func testStoreFolders() throws {
        try XCTSkipUnless(draft)
        let app = try launch("library")
        let folder = app.staticTexts.matching(NSPredicate(
            format: "label == %@ OR value == %@", "2 - Areas", "2 - Areas")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 20))
        let id = folder.identifier.replacingOccurrences(of: "notebook-sidebar-title-", with: "")
        activate(app.descendants(matching: .any)["notebook-disclosure-" + id].firstMatch)
        openRecent("Training Log 2026", in: app)
        storeShot("files", in: app)
    }

    func testStoreLabs() throws {
        try XCTSkipUnless(draft)
        let app = try launch("labs")
        openRecent("Rule examples", in: app)
        storeShot("rules", in: app)
#if os(iOS)
        app.revealNotebookSidebar()
#endif
        openRecent("Communication", in: app)
        activate(app.descendants(matching: .any)["notebook-note-actions"].firstMatch)
        let speaker = app.noteMenuAction("notebook-speaker-mode", label: "Speaker Mode")
        XCTAssertTrue(speaker.waitForExistence(timeout: 5))
        activate(speaker)
        let start = app.buttons["speaker-island-start-pause"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        activate(start)
        let island = app.buttons["speaker-island"]
#if os(macOS)
        let target = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.15))
        island.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.1, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.1)
#else
        let spot = app.frame.width >= 600 ? CGVector(dx: 0.81, dy: 0.14) : CGVector(dx: 0.73, dy: 0.17)
        let target = app.coordinate(withNormalizedOffset: spot)
        island.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.1)
#endif
        XCTAssertTrue(app.buttons["speaker-close"].waitForExistence(timeout: 5))
        XCTAssertEqual(start.label, "Pause Timer")
        storeShot("speaker", in: app)
    }

#if os(iOS)
    func testStoreScreens() throws {
        try XCTSkipUnless(draft)
        let app = try launch()
        openRecent("meh.md", in: app)
        shot("iphone-intro") { XCUIScreen.main.screenshot() }
        app.revealNotebookSidebar()
        openRecent("Mission Statement", in: app)
        app.buttons["notebook-note-actions"].tap()
        let history = app.noteMenuAction("notebook-version-history", label: "History")
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.tap()
        showHistory(at: "8:50", in: app)
        let preview = app.descendants(matching: .any)["note-history-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        // Keep the closing paragraph above the outline. Stop before lifting
        // so momentum cannot carry the preview to the end of the document.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.73))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.28))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        shot("iphone-versions") { XCUIScreen.main.screenshot() }
    }

    func testStoreTablet() throws {
        try XCTSkipUnless(draft)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try launch("milk")
        openRecent("Shopping", in: app)
        let sidebar = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Sidebar")).firstMatch
        if sidebar.isHittable && app.buttons["notebook-tree-toggle"].isHittable {
            sidebar.tap()
            XCTAssertTrue(app.buttons["notebook-tree-toggle"].waitForNonExistence(timeout: 8))
        }
        shot("ipad-milk") { XCUIScreen.main.screenshot() }
    }

    func testStoreLists() throws {
        try XCTSkipUnless(draft)
        for version in ["milk", "oats", "merged"] {
            let app = try launch(version)
            openRecent("Shopping", in: app)
            shot("iphone-" + version) { XCUIScreen.main.screenshot() }
            app.terminate()
        }
    }

    func testStoreLibrary() throws {
        try XCTSkipUnless(draft)
        let app = try launch("library")
        let folder = app.staticTexts["2 - Areas"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        let id = folder.identifier.replacingOccurrences(of: "notebook-sidebar-title-", with: "")
        app.descendants(matching: .any)["notebook-disclosure-" + id].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Training Log 2026"].firstMatch.waitForExistence(timeout: 8))
        shot("iphone-files") { XCUIScreen.main.screenshot() }
    }

    /// The widgets on the Home Screen: Recents, and notes picked on their own.
    func testWidgetScreens() throws {
        let app = try launch("library")
        let device = app.frame.width >= 600 ? "ipad" : "iphone"
        // The app writes the widgets' copy of the notebook shortly after launch.
        pause(4)
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))

        // Gallery sizes count from 1, the small widget. The widgets fill the
        // top of the page and push the apps further down. In reading order,
        // each shows one note, or Recents for nil.
        let (sizes, notes): ([Int], [String?]) = device == "ipad"
            ? ([3, 3, 4], draft ? [nil, "Today's Goals", "Training Log 2026"] : [nil, "Weekly review 2026-10-24", "Training log"])
            : draft ? ([2, 2, 2], ["Scratchpad", "Today's Goals", nil]) : ([3, 2], ["Packing list", nil])
        for size in sizes { addWidget(size: size, on: springboard) }

        let widgets = springboard.icons.matching(NSPredicate(
            format: "identifier == %@ AND value BEGINSWITH %@", "meh.md", "Widget"
        )).allElementsBoundByIndex.map { $0.frame }
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        XCTAssertEqual(widgets.count, sizes.count)
        for (frame, note) in zip(widgets, notes) {
            if let note { pick(note, forWidgetAt: frame, on: springboard) }
        }

        let done = springboard.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        // The app adds a picked note's text the next time it runs.
        pause(2)
        app.activate()
        pause(4)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))
        shot("\(device)-widgets") { XCUIScreen.main.screenshot() }
    }

    /// Switches the widget at `frame` to show one note, while editing the
    /// Home Screen.
    private func pick(_ note: String, forWidgetAt frame: CGRect, on springboard: XCUIApplication) {
        springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        let show = springboard.buttons["Recents"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.tap()
        let oneNote = springboard.buttons["One Note"].firstMatch
        XCTAssertTrue(oneNote.waitForExistence(timeout: 5))
        oneNote.tap()
        let choose = springboard.buttons["Choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        // The picker comes before the Home Screen, whose widgets show titles too.
        let row = springboard.staticTexts[note].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let picked = springboard.buttons[note]
        XCTAssertTrue(picked.waitForExistence(timeout: 5))
        // A tap below the settings closes them.
        point(0.5, 0.9, on: springboard).tap()
        XCTAssertTrue(picked.waitForNonExistence(timeout: 5))
        pause(1)
    }

    /// Adds the Notes widget in the gallery's `size`-th size, 1 being small.
    private func addWidget(size: Int, on springboard: XCUIApplication) {
        let edit = springboard.buttons["Edit"]
        let menuItem = springboard.buttons["Add Widget"]
        let meh = springboard.cells["meh.md"]
        // Right after an install the gallery can miss the app for a while.
        for _ in 0 ..< 12 {
            for _ in 0 ..< 3 where !menuItem.exists {
                if !edit.waitForExistence(timeout: 2) {
                    // The dock's empty end starts editing, even on a full page.
                    point(0.88, springboard.frame.width >= 600 ? 0.85 : 0.92, on: springboard).press(forDuration: 1.5)
                    _ = edit.waitForExistence(timeout: 3)
                }
                if edit.exists { edit.tap() }
                _ = menuItem.waitForExistence(timeout: 3)
            }
            menuItem.tap()
            let search = springboard.searchFields["Search Widgets"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.tap()
            search.typeText("meh")
            if meh.waitForExistence(timeout: 3) { break }
            springboard.buttons["Close"].tap()
            pause(5)
        }
        XCTAssertTrue(meh.exists, "Expected meh.md in the widget gallery")
        pause(1)
        meh.tap()
        // The gallery's button has an icon in front of its label.
        let add = springboard.buttons
            .matching(NSPredicate(format: "label ENDSWITH %@", "Add Widget")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        let preview = springboard.buttons["meh.md, Notes"].firstMatch
        for _ in 1 ..< size {
            preview.swipeLeft()
            pause(1)
        }
        add.tap()
        pause(2)
    }

    private func point(_ x: CGFloat, _ y: CGFloat, on app: XCUIApplication) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
#endif

    /// Launches the sample notebook. On the Mac, the window gets the App
    /// Mac drafts use a narrower window to keep the note close to the sidebar.
    private func launch(_ variant: String = "default") throws -> XCUIApplication {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MEH_README_SCREENS"] == "1",
            "Set MEH_README_SCREENS=1 to capture screenshots"
        )
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] =
            "readme-ui-\(UUID().uuidString)"
        app.launchEnvironment["MEH_NOTEBOOK_TEST_FIXTURE"] = "readme"
        if draft {
            app.launchEnvironment["MEH_STORE_DRAFT"] = variant
            if variant == "labs" {
                app.launchArguments += ["-labs.speakerMode", "YES", "-speaker.lengthMinutes", "2",
                                        "-labs.textRules", "YES"]
            }
            if variant == "training" { app.launchArguments += ["-editor.fontFamily", "monospaced"] }
        }
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        // Sync with an in-memory stand-in, so the toolbar shows a synced notebook.
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_SYNC"] = "1"
        app.launchArguments += [
            "-editor.mode", "livePreview",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
#if os(macOS)
        if draft { app.launchArguments += ["-editor.fontSize", "17"] }
        // A restored session can come back without any notebook window.
        app.launchArguments += [
            "-ApplePersistenceIgnoreState", "YES",
            // Light, like the iPhone and iPad screenshots.
            "-NSRequiresAquaSystemAppearance", "YES",
        ]
#endif
        app.launch()
#if os(macOS)
        app.activate()
        // The sidebar remembers being hidden in an earlier run.
        let showSidebar = app.buttons["Show Sidebar"]
        if showSidebar.waitForExistence(timeout: 5) { showSidebar.click() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        // Move the window to the top left first, so it has room to grow.
        let frame = window.frame
        let titleBar = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.width / 2, dy: 4))
        titleBar.click(forDuration: 0.2, thenDragTo: titleBar
            .withOffset(CGVector(dx: 8 - frame.minX, dy: 40 - frame.minY)))
        resize(window, to: draft ? CGSize(width: 1100, height: 800) : CGSize(width: 1440, height: 900))
        // A synced notebook settles shortly after launch.
        pause(2)
#else
        app.revealNotebookSidebar(timeout: 30)
#endif
        return app
    }

#if os(macOS)
    private func resize(_ window: XCUIElement, to size: CGSize) {
        window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -3, dy: -3))
            .click(forDuration: 0.2, thenDragTo: window
                .coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: size.width - 3, dy: size.height - 3)))
    }
#endif

    private func shot(_ name: String, of screenshot: () -> XCUIScreenshot) {
        pause(1.5)
        let attachment = XCTAttachment(screenshot: screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opens a note from a top-level folder in Files.
    private func openNote(_ title: String, inFolder folder: String, in app: XCUIApplication) {
        // The Mac exposes the title as the value, iOS as the label.
        func row(_ title: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND (label == %@ OR value == %@)",
                "notebook-sidebar-title-", title, title
            )).firstMatch
        }
        let parent = row(folder)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        let id = parent.identifier
            .replacingOccurrences(of: "notebook-sidebar-title-", with: "")
        activate(app.descendants(matching: .any)["notebook-disclosure-" + id])
        let note = row(title)
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        activate(note)
    }

    private func activate(_ element: XCUIElement) {
#if os(macOS)
        element.click()
#else
        element.tap()
#endif
    }

    /// Steps back from the current text until History shows the version
    /// saved at `time`. Times use a narrow space before AM or PM, so match
    /// only the digits.
    private func showHistory(at time: String, in app: XCUIApplication) {
        app.waitForHistoryIndex(timeout: 30)
        let timeline = app.descendants(matching: .any)
            .matching(identifier: "note-history-timeline").firstMatch
        let status = app.staticTexts["note-history-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        // The Mac exposes the text as the value, iOS as the label.
        var shown: String { status.label + (status.value as? String ?? "") }
        for _ in 0 ..< 30 where !shown.contains(time) {
#if os(macOS)
            timeline.typeKey(.leftArrow, modifierFlags: [])
            pause(0.5)
#else
            // A tap picks the nearest tick. Moving out from the handle in
            // small steps reaches the previous tick before any other.
            let before = shown
            for offset in stride(from: 6, through: 70, by: 8) where shown == before {
                timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                    .withOffset(CGVector(dx: -offset, dy: 0)).tap()
                pause(0.5)
            }
#endif
        }
        XCTAssertTrue(shown.contains(time), "Expected History at \(time)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
