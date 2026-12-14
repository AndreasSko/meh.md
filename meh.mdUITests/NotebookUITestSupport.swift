import XCTest
#if os(macOS)
import AppKit
#endif

/// Reads a value until it stays the same for a second, such as a position
/// once scrolling or an animation has stopped. The timeout only bounds a
/// failure.
func settledValue<T: Equatable>(
    timeout: TimeInterval = 10,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ read: () throws -> T
) rethrows -> T {
    try settledValue(timeout: timeout, file: file, line: line, read, same: ==)
}

/// A position found by text recognition varies by a fraction of a point
/// between screenshots of the same screen.
func settledFrame(
    timeout: TimeInterval = 10,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ read: () throws -> CGRect
) rethrows -> CGRect {
    try settledValue(timeout: timeout, file: file, line: line, read) {
        abs($0.minX - $1.minX) <= 1 && abs($0.minY - $1.minY) <= 1
    }
}

/// Compares each read with the first of the still run, so a slow drift
/// never counts as still.
func settledValue<T>(
    timeout: TimeInterval = 10,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ read: () throws -> T,
    same: (T, T) -> Bool
) rethrows -> T {
    var still = (value: try read(), since: Date())
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let current = try read()
        if !same(current, still.value) {
            still = (current, Date())
        } else if Date().timeIntervalSince(still.since) >= 1 {
            return current
        }
    }
    XCTFail("Kept changing for \(Int(timeout)) seconds: \(still.value)", file: file, line: line)
    return still.value
}

#if os(iOS)
extension XCUICoordinate {
    /// Long-presses, then moves to `end` over about three seconds. On a
    /// busy runner the item can lift partway through a quick move. Touches
    /// during the lift are lost, and a touch that then rests never tells
    /// the drop where it is, so the move has to go on after the lift. An
    /// item with a context menu opens the menu instead, as a touch this
    /// slow counts as resting.
    func slowDrag(to end: XCUICoordinate, press: TimeInterval = 1, hold: TimeInterval = 0.8) {
        let distance = hypot(end.screenPoint.x - screenPoint.x, end.screenPoint.y - screenPoint.y)
        self.press(
            forDuration: press, thenDragTo: end,
            withVelocity: XCUIGestureVelocity(max(distance / 3, 10)),
            thenHoldForDuration: hold)
    }
}
#endif

extension XCUIApplication {
    /// Waits until the notebook has no write, load or sync running, as the
    /// app reports in preview runs. A relaunch before that loses the write.
    func waitForNotebookIdle(
        timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard !descendants(matching: .any)["notebook-test-idle"].waitForExistence(timeout: timeout)
        else { return }
        // One snapshot, as the marker can turn idle between two reads.
        let busy = try? descendants(matching: .any)["notebook-test-busy"].firstMatch.snapshot()
        XCTFail("The notebook stayed busy: \(busy?.label ?? "no state shown")",
                file: file, line: line)
    }
}

/// Whether `condition` holds within `timeout`, checked as XCTest polls.
func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
    let met = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in condition() }, object: nil)
    return XCTWaiter.wait(for: [met], timeout: timeout) == .completed
}

func assertKeyboardFocus(on element: XCUIElement) {
    let focused = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "hasKeyboardFocus == true"),
        object: element
    )
    XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 10), .completed)
}

func nameNewNote(_ title: String, in app: XCUIApplication) {
    let field = app.textFields["title-field"]
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    assertKeyboardFocus(on: field)
    #if os(macOS)
    field.typeKey("a", modifierFlags: .command)
    field.typeText(title)
    field.typeKey(.return, modifierFlags: [])
    #else
    // New Note selects its generated title before focusing the body.
    field.typeText(title + "\n")
    #endif
}

extension XCUIElement {
    /// Types a shortcut into this text view until it shows `expected`. A
    /// busy iPad simulator sometimes drops a whole key chord before it
    /// reaches the app, so a chord that left the text unchanged is sent
    /// again. Any other change is left for the caller's check. Undo is
    /// never resent: a late first ⌘Z would then undo one step too many.
    func typeShortcut(
        _ key: String, modifierFlags: XCUIElement.KeyModifierFlags, until expected: String
    ) {
        let before = value as? String
        for _ in 0..<3 {
            typeKey(key, modifierFlags: modifierFlags)
            if waitUntil(timeout: 10, {
                (self.value as? String)?.utf8.elementsEqual(expected.utf8) == true
            }) || value as? String != before { return }
        }
    }

    /// The text a static text shows: its label on iOS, its value on the Mac.
    var text: String {
        label.isEmpty ? (value as? String ?? "") : label
    }
}

#if os(macOS)
extension XCUIApplication {
    /// Opens the window with this frame instead of the one macOS saved from
    /// an earlier run, so a test sees the same layout locally as on the CI
    /// runner, whose fresh account opens 900 × 450. `top` counts from the
    /// top of the screen.
    func openWindow(width: Int = 900, height: Int = 450, top: Int = 220) {
        // The primary display, whose origin is 0, 0 in screen coordinates.
        guard let screen = NSScreen.screens.first?.frame else { return }
        // The saved frame counts from the bottom of the screen.
        let bottom = Int(screen.height) - top - height
        launchArguments += [
            "-ApplePersistenceIgnoreState", "YES",
            "-NSWindow Frame notebook-AppWindow-1",
            "62 \(bottom) \(width) \(height) 0 0 "
                + "\(Int(screen.width)) \(Int(screen.height))",
        ]
    }
}
#endif

extension XCUIApplication {
    /// The New Note button. On the Mac it is a pop-up button whose inner
    /// button creates the note, as a tap on iPhone and iPad does.
    var newNoteButton: XCUIElement {
#if os(macOS)
        descendants(matching: .any)["notebook-new-item"].buttons.firstMatch
#else
        buttons["notebook-new-item"].firstMatch
#endif
    }

    func openSyncDetails(timeout: TimeInterval = 15) {
#if os(iOS)
        revealNotebookSidebar(timeout: timeout)
#endif
        let details = buttons["notebook-sync-details"]
        XCTAssertTrue(
            details.waitForExistence(timeout: timeout),
            "Expected the notebook sync details button"
        )
        let files = buttons["notebook-tree-toggle"]
        let newNote = newNoteButton
        XCTAssertTrue(newNote.waitForExistence(timeout: timeout))
#if os(iOS)
        XCTAssertTrue(buttons["notebook-app-menu"].waitForExistence(timeout: timeout))
#else
        let settings = buttons["notebook-settings"]
        let trash = buttons["notebook-trash-toggle"]
        XCTAssertTrue(settings.waitForExistence(timeout: timeout))
        XCTAssertTrue(trash.waitForExistence(timeout: timeout))
        XCTAssertGreaterThan(settings.frame.minY, files.frame.maxY)
        XCTAssertEqual(settings.frame.midY, trash.frame.midY, accuracy: 4)
        XCTAssertLessThan(settings.frame.midX, trash.frame.midX)
#endif
#if os(macOS)
        XCTAssertEqual(details.frame.midY, newNote.frame.midY, accuracy: 4)
#endif
        let recents = buttons["notebook-recents-toggle"]
        if files.exists, recents.exists, textViews["markdown-editor"].exists {
            XCTAssertEqual(files.frame.minX, recents.frame.minX, accuracy: 4)
            XCTAssertEqual(files.frame.maxX, recents.frame.maxX, accuracy: 4)
        }
        activate(details)
        XCTAssertTrue(
            descendants(matching: .any)
                .matching(identifier: "note-sync-status")
                .firstMatch.waitForExistence(timeout: timeout),
            "Expected the sync status view to open"
        )
    }

    func closeSyncDetails(timeout: TimeInterval = 5) {
        let status = descendants(matching: .any)
            .matching(identifier: "note-sync-status").firstMatch
        guard status.exists else { return }
#if os(iOS)
        coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).tap()
#else
        typeKey(.escape, modifierFlags: [])
#endif
        let closed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: status
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [closed], timeout: timeout),
            .completed,
            "Expected notebook sync details to close"
        )
#if os(iOS)
        restoreNotebookEditorFromSidebar(timeout: timeout)
#endif
    }

    /// Opens Settings. On the Mac it is a window with tabs, and `macTab`
    /// names the tab to show; iPhone and iPad show everything on one screen.
    func openNotebookSettings(macTab: String = "General", timeout: TimeInterval = 15) {
#if os(iOS)
        revealNotebookSidebar(timeout: timeout)
#endif
        guard let settings = notebookMenuAction(
            identifier: "notebook-settings", timeout: timeout
        ) else { return }
#if os(iOS)
        withoutIdleWait { settings.tap() }
        XCTAssertTrue(
            navigationBars["Settings"].waitForExistence(timeout: timeout),
            "Expected notebook Settings to open"
        )
#else
        settings.click()
        let tab = toolbars.buttons[macTab]
        XCTAssertTrue(
            tab.waitForExistence(timeout: timeout),
            "Expected the Settings window to open"
        )
        tab.click()
#endif
    }

    /// Opens Settings › Sync & Backups.
    func openSyncBackupsSettings(timeout: TimeInterval = 15) {
        openNotebookSettings(macTab: "Sync & Backups", timeout: timeout)
#if os(iOS)
        let card = buttons["notebook-sync-backups-settings"]
        XCTAssertTrue(card.waitForExistence(timeout: timeout))
        card.tap()
        XCTAssertTrue(navigationBars["Sync & Backups"].waitForExistence(timeout: timeout))
#endif
    }

#if os(macOS)
    /// Closes the Settings window, as ⌘W does.
    func closeNotebookSettings() {
        let window = windows.containing(.toolbar, identifier: nil)
            .matching(NSPredicate(format: "title IN %@",
                                  ["General", "Appearance", "Sync & Backups", "Labs"]))
            .firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        window.buttons[XCUIIdentifierCloseWindow].click()
    }
#endif

    /// A Trash toolbar action. In the iPad sidebar Select and Empty Trash
    /// wait in the Trash Actions menu; the sheet shows them directly.
    func trashAction(_ identifier: String, timeout: TimeInterval = 5) -> XCUIElement {
        let action = buttons[identifier]
#if os(iOS)
        let menu = buttons["notebook-trash-actions"].firstMatch
        if !action.exists, menu.waitForExistence(timeout: 1) {
            menu.tap()
        }
#endif
        XCTAssertTrue(action.waitForExistence(timeout: timeout),
                      "Expected the Trash action \(identifier)")
        return action
    }

    func openTrash(timeout: TimeInterval = 15) {
#if os(iOS)
        // An empty library has no sidebar to reveal; its menu opens Trash.
        if !buttons["notebook-start-writing"].exists {
            revealNotebookSidebar(timeout: timeout)
        }
#endif
        guard let trash = notebookMenuAction(
            identifier: "notebook-trash-toggle", timeout: timeout
        ) else { return }
        XCTAssertFalse(
            ["Expanded", "Collapsed"].contains(trash.value as? String ?? ""),
            "Trash opens a separate view instead of expanding inline"
        )
        activate(trash)
        let trashView = descendants(matching: .any)
            .matching(identifier: "notebook-trash-view").firstMatch
        XCTAssertTrue(
            trashView.waitForExistence(timeout: timeout),
            "Expected the dedicated Trash view"
        )
    }

    func closeTrash(timeout: TimeInterval = 5) {
        let close = buttons["notebook-trash-close"]
        if close.exists {
            activate(close)
        } else {
#if os(iOS)
            let back = navigationBars["Trash"].buttons.firstMatch
            XCTAssertTrue(
                back.waitForExistence(timeout: timeout),
                "Expected native Back navigation from Trash"
            )
            back.tap()
#else
            XCTFail("Expected the Trash sheet to provide Done")
#endif
        }
#if os(iOS)
        XCTAssertTrue(
            buttons["notebook-app-menu"].waitForExistence(timeout: timeout),
            "Expected to return to the notebook browser"
        )
#else
        XCTAssertTrue(
            buttons["notebook-trash-toggle"].waitForExistence(timeout: timeout),
            "Expected to return to the notebook browser"
        )
#endif
        XCTAssertFalse(
            descendants(matching: .any)
                .matching(identifier: "notebook-trash-view").firstMatch.exists
        )
    }

    @discardableResult
    func flushCurrentEditorBySwitchingNotes(
        timeout: TimeInterval = 15
    ) -> XCUIElement {
        let editor = textViews["markdown-editor"]
        XCTAssertTrue(
            editor.waitForExistence(timeout: timeout),
            "Expected an editor before flushing through note navigation"
        )
        let title = buttons["note-title"].label
        revealNotebookSidebar(timeout: timeout)

        let currentRecent = buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@", "notebook-recent-"
            )
        ).firstMatch
        let currentSidebarNote = buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@",
                "notebook-sidebar-note-", title
            )
        ).firstMatch
        let original = currentRecent.exists ? currentRecent : currentSidebarNote
        XCTAssertTrue(
            original.waitForExistence(timeout: timeout),
            "Expected the current note in the sidebar or Recents"
        )
        let originalIdentifier = original.identifier
        let alternateOriginalIdentifier: String
        if originalIdentifier.hasPrefix("notebook-recent-") {
            alternateOriginalIdentifier = originalIdentifier.replacingOccurrences(
                of: "notebook-recent-", with: "notebook-sidebar-note-"
            )
        } else {
            alternateOriginalIdentifier = originalIdentifier.replacingOccurrences(
                of: "notebook-sidebar-note-", with: "notebook-recent-"
            )
        }
        let other = buttons.matching(
            NSPredicate(
                format: "(identifier BEGINSWITH %@ OR identifier BEGINSWITH %@)"
                    + " AND identifier != %@ AND identifier != %@",
                "notebook-sidebar-note-", "notebook-recent-",
                originalIdentifier, alternateOriginalIdentifier
            )
        ).firstMatch
        if other.exists {
            activate(other)
        } else {
            let newNote = newNoteButton
            XCTAssertTrue(newNote.waitForExistence(timeout: timeout))
            activate(newNote)
            let titleField = textFields["title-field"]
            XCTAssertTrue(titleField.waitForExistence(timeout: timeout))
#if os(macOS)
            titleField.typeKey(.return, modifierFlags: [])
#else
            titleField.tap()
            titleField.typeText("\n")
#endif
        }

#if os(iOS)
        revealNotebookSidebar(timeout: timeout)
#endif
        let persistedNote = buttons[originalIdentifier]
        XCTAssertTrue(
            persistedNote.waitForExistence(timeout: timeout),
            "Expected the original note after crossing a save boundary"
        )
        activate(persistedNote)
        XCTAssertTrue(
            editor.waitForExistence(timeout: timeout),
            "Expected the original note to reopen after flushing"
        )
        return editor
    }

    func openOrCreateNotebookEditor(timeout: TimeInterval = 30) throws -> XCUIElement {
        let editor = textViews["markdown-editor"]
        if editor.waitForExistence(timeout: 1) { return editor }

        let sidebar = newNoteButton
        XCTAssertTrue(
            sidebar.waitForExistence(timeout: timeout),
            "Expected the notebook sidebar to finish loading"
        )

        let notebookNote = buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "notebook-sidebar-note-"
            )
        ).firstMatch
        // The toolbar can appear before asynchronous placements finish loading.
        _ = notebookNote.waitForExistence(timeout: timeout)
        if notebookNote.exists {
            activate(notebookNote)
        } else {
            activate(sidebar)
        }

        XCTAssertTrue(
            editor.waitForExistence(timeout: timeout),
            "Expected a selected notebook note to open its editor"
        )
        return editor
    }

    func openNotebookNote(withText expected: String) -> XCUIElement? {
        revealNotebookSidebar(timeout: 15)
        let files = buttons["notebook-tree-toggle"]
        if files.value as? String == "Collapsed" { activate(files) }
        // Native sidebar rows can be exposed as Other on iPad.
        let notes = descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "notebook-sidebar-note-"
            )
        )
        _ = notes.firstMatch.waitForExistence(timeout: 10)
        let identifiers = notes.allElementsBoundByIndex.map(\.identifier)
        for identifier in identifiers {
            revealNotebookSidebar(timeout: 15)
            let note = descendants(matching: .any)
                .matching(identifier: identifier).firstMatch
            guard note.waitForExistence(timeout: 5) else { continue }
            activate(note)
            let editor = textViews["markdown-editor"]
            guard editor.waitForExistence(timeout: 5) else { continue }
            let match = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", expected),
                object: editor
            )
            if XCTWaiter.wait(for: [match], timeout: 2) == .completed {
                return editor
            }
        }
        return nil
    }

    /// History's timeline has no step buttons. A tap left of its handle
    /// selects the nearest older version, a tap at its right end the newest.
    func tapHistoryTimeline(older: Bool) {
        let timeline = descendants(matching: .any)
            .matching(identifier: "note-history-timeline").firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 10))
        let point = timeline.coordinate(
            withNormalizedOffset: CGVector(dx: older ? 0.35 : 0.95, dy: 0.3)
        )
#if os(macOS)
        point.click()
#else
        point.tap()
#endif
    }

    func waitForHistoryIndex(timeout: TimeInterval) {
        let loading = descendants(matching: .any)
            .matching(identifier: "note-history-index-loading").firstMatch
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: loading
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed)
    }

    func revealNotebookSidebar(timeout: TimeInterval = 15) {
#if os(iOS)
        let files = buttons["notebook-tree-toggle"]
        guard !files.isHittable else { return }
        let back = navigationBars.buttons.firstMatch
        let editor = textViews["markdown-editor"]
        let hittable = NSPredicate(format: "hittable == true")
        // A note hides its bar while scrolled down; scrolling up a little
        // brings it back.
        for _ in 0..<3 where editor.exists && !back.isHittable {
            let start = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 120)))
            _ = XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: hittable, object: back)],
                timeout: 2
            )
        }
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: hittable, object: back)],
                timeout: timeout
            ),
            .completed,
            "Expected a navigation control that reveals the sidebar"
        )
        back.tap()
        XCTAssertTrue(
            files.waitForExistence(timeout: timeout),
            "Expected the notebook sidebar to become visible"
        )
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == true"),
            object: files
        )
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: timeout), .completed)
#endif
    }

    private func restoreNotebookEditorFromSidebar(timeout: TimeInterval) {
#if os(iOS)
        guard !textViews["markdown-editor"].exists else { return }
        let recent = buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@", "notebook-recent-"
            )
        ).firstMatch
        let note = buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@", "notebook-sidebar-note-"
            )
        ).firstMatch
        let destination = recent.exists ? recent : note
        XCTAssertTrue(
            destination.waitForExistence(timeout: timeout),
            "Expected a note to restore the compact editor"
        )
        destination.tap()
        XCTAssertTrue(
            textViews["markdown-editor"].waitForExistence(timeout: timeout),
            "Expected the editor after closing sync details"
        )
#endif
    }

    /// Opens the notebook's ⋯ menu on iOS and returns one of its actions.
    func notebookMenuAction(
        identifier: String, timeout: TimeInterval
    ) -> XCUIElement? {
        func waitUntilHittable(_ element: XCUIElement) -> Bool {
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND hittable == true"),
                object: element
            )
            return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
        }

        let action = buttons[identifier]
#if os(iOS)
        let menu = buttons["notebook-app-menu"]
        guard waitUntilHittable(menu) else {
            XCTFail("Expected a hittable notebook app menu")
            return nil
        }
        // XCUITest can miss the menu's animations, so wait for the action.
        withoutIdleWait { menu.tap() }
        guard waitUntilHittable(action) else {
            XCTFail("Expected a hittable \(identifier) in the notebook app menu")
            return nil
        }
        return action
#else
        if waitUntilHittable(action) { return action }
        XCTFail("Expected a hittable \(identifier)")
        return nil
#endif
    }

    private func activate(_ element: XCUIElement) {
#if os(macOS)
        element.click()
#else
        element.tap()
#endif
    }
}

extension XCUIApplication {
    /// Runs `body` without XCUITest's wait for the app to go idle.
    ///
    /// While a context menu is open on a draggable sidebar row, UIKit keeps
    /// a paused drag-lift animation attached until the menu closes. The app
    /// is idle, but XCUITest never hears "animations complete" and waits 60
    /// seconds before and after every event. Callers wait for the next
    /// element explicitly instead.
    ///
    /// XCUITest has no public switch for this, so this calls its private
    /// interaction options (skip pre- and post-event waits). If they go
    /// away, `body` runs normally and is only slow again.
    func withoutIdleWait(_ body: () -> Void) {
        typealias Perform = @convention(c) (
            AnyObject, Selector, UInt, @convention(block) () -> Void
        ) -> Void
        let selector = NSSelectorFromString("_performWithInteractionOptions:block:")
        guard responds(to: selector) else { return body() }
        let skipPreAndPostEventWaits: UInt = 0b11
        withoutActuallyEscaping(body) { body in
            unsafeBitCast(method(for: selector), to: Perform.self)(
                self, selector, skipPreAndPostEventWaits, body
            )
        }
    }

    /// Long-presses a sidebar row and taps one of its menu actions without
    /// XCTest's idle waits, which stall while the row menu is open.
    func chooseRowAction(
        _ label: String, on row: XCUIElement, at verticalOffset: CGFloat = 0.5,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        withoutIdleWait {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: verticalOffset))
                .press(forDuration: 1)
            // Notes group creation under New; folders offer it directly.
            if label == "New Note" || label == "New Folder" {
                let submenu = buttons.matching(NSPredicate(
                    format: "identifier == %@ OR label == %@", "notebook-menu-new", "New"
                )).firstMatch
                if submenu.waitForExistence(timeout: 2) { submenu.tap() }
            }
            // The toolbar New Note button shares the "New Note" label.
            let action = buttons.matching(NSPredicate(
                format: "label == %@ AND identifier != %@",
                label, "notebook-new-item"
            )).firstMatch
            guard action.waitForExistence(timeout: 5) else {
                return XCTFail("Row action \(label) missing", file: file, line: line)
            }
            action.tap()
        }
    }
}

extension XCUIApplication {
    /// A note menu action. On iPhone and iPad, Share, Find and History sit in
    /// the menu's row of icons, which drops accessibility identifiers.
    func noteMenuAction(_ identifier: String, label: String) -> XCUIElement {
        descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR (elementType == %d AND label == %@)",
            identifier, XCUIElement.ElementType.button.rawValue, label
        )).firstMatch
    }
}

extension XCUIApplication {
    /// The open note's title. A note made from a template opens with its
    /// title selected for naming, so it may be a text field then.
    var openNoteTitle: String {
        let field = textFields["title-field"]
        if field.waitForExistence(timeout: 2), let value = field.value as? String {
            return value
        }
        return buttons["note-title"].label
    }
}
