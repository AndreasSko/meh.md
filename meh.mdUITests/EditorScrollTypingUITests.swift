import XCTest

#if os(iOS)
import UIKit
import Vision

final class EditorScrollTypingUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        XCUIDevice.shared.orientation = .portrait
    }

    func testSourceColdFocusAndReturnKeepInsertionVisible() throws {
        try checkReopeningKeyboardNearEnd(mode: "source", checkEndReturn: true)
    }

    func testPreviewColdFocusTypesIntoTappedParagraph() throws {
        try checkReopeningKeyboardNearEnd(mode: "livePreview")
    }

    func testPreviewTypingAndListReturnKeepInsertionVisible() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = makeApp(mode: "livePreview")
        defer { app.terminate() }
        app.launch()
        let editor = try createEditor(in: app)
        let fixture = (1...40).map {
            "Fictional prose line \($0) for Cedar journal."
        }.joined(separator: "\n") + "\n- TARGET 12345"
        try paste(fixture, into: editor, in: app)
        try alignEndMarker(in: app, editor: editor)
        var expected = fixture
        for letter in "test" { expected += tapLetter(String(letter), in: app) }
        try assertVisibleInsertion(expected, in: app, editor: editor, marker: "TARGET")
        let completedListSource = expected
        tapReturn(in: app)
        expected += "\n- "
        XCTAssertEqual(editor.value as? String, expected)
        try requireVisibleInsertionParagraph("TARGET", in: app, editor: editor)
        // Empty-item Return exits the list; typing then remains literal prose.
        tapReturn(in: app)
        expected = completedListSource + "\n"
        XCTAssertEqual(editor.value as? String, expected)
        for letter in "clear" { expected += tapLetter(String(letter), in: app) }
        try assertVisibleInsertion(expected, in: app, editor: editor, marker: "clear")
        tapReturn(in: app)
        expected += "\n"
        for letter in "next" { expected += tapLetter(String(letter), in: app) }
        try assertVisibleInsertion(expected, in: app, editor: editor, marker: "next")
        capture(app, name: "Preview writing stays visible after list and plain Return")
    }

    func testSwitchingAppsKeepsTextInPlace() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = makeApp(mode: "livePreview")
        defer { app.terminate() }
        app.launch()
        let editor = try createEditor(in: app)
        let keyboard = app.keyboards.firstMatch
        let fixture = (1...40).map {
            "Fictional prose line \($0) for Cedar journal."
        }.joined(separator: "\n") + "\n- TARGET 12345"
        try paste(fixture, into: editor, in: app)
        try alignEndMarker(in: app, editor: editor)
        // Lift the last line well above the keyboard, into the space below
        // the note, like a writer who scrolled a little past the end.
        let visible = unobscuredEditor(editor, in: app, keyboard: keyboard)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(
            dx: visible.maxX - 30, dy: visible.minY + visible.height * 0.7
        ))
        let end = origin.withOffset(CGVector(
            dx: visible.maxX - 30, dy: visible.minY + visible.height * 0.4
        ))
        start.press(forDuration: 0.05, thenDragTo: end,
                    withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertTrue(keyboard.exists)
        let before = try requireText("TARGET", in: app, editor: editor, last: true)
        XCTAssertLessThan(
            before.maxY, visible.maxY - 3 * before.height,
            "The last line must start well above the keyboard"
        )
        capture(app, name: "Before switching apps")

        for round in 1...2 {
            XCUIDevice.shared.press(.home)
            // The app may suspend right away, skipping .runningBackground.
            let left = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "state != %d",
                                       XCUIApplication.State.runningForeground.rawValue),
                object: app
            )
            XCTAssertEqual(XCTWaiter.wait(for: [left], timeout: 10), .completed)
            Thread.sleep(forTimeInterval: 1)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            // The keyboard slides back in; measure once the note stops moving.
            // Only the height counts: text recognition can start the line
            // at its "-" or after it, and a busy runner reads only a few
            // screenshots before the timeout.
            let after = try settledValue({
                try requireText("TARGET", in: app, editor: editor, last: true).midY
            }, same: { abs($0 - $1) <= 1 })
            capture(app, name: "After switching apps \(round)")
            XCTAssertEqual(after, before.midY, accuracy: 4,
                           "Switching apps must not move the note (round \(round))")
        }

        var expected = fixture
        for letter in "ok" { expected += tapLetter(String(letter), in: app) }
        try assertVisibleInsertion(expected, in: app, editor: editor, marker: "TARGET")
    }

    private func makeApp(mode: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW"] = "1"
        app.launchEnvironment["MEH_NOTEBOOK_PREVIEW_RUN"] = UUID().uuidString
        app.launchEnvironment["MEH_SYNC_AUTOMATIC"] = "0"
        app.launchEnvironment["MEH_SYNC_CLOUDKIT"] = "0"
        app.launchArguments += ["-editor.mode", mode]
        return app
    }

    private func createEditor(in app: XCUIApplication) throws -> XCUIElement {
        let newItem = app.buttons["notebook-new-item"]
        XCTAssertTrue(newItem.waitForExistence(timeout: 20))
        newItem.tap()
        let title = app.textFields["title-field"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.typeText("\n")
        let editor = app.textViews["markdown-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        return editor
    }

    @discardableResult
    private func waitForReturnKey(in app: XCUIApplication) -> XCUIElement {
        let key = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Return", "return"]
        )).firstMatch
        // After a hardware key press the keyboard slides back in, and its
        // Return key sits below the screen for a moment.
        let onScreen = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                key.exists && app.frame.contains(key.frame)
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [onScreen], timeout: 5), .completed,
                       "Expected the keyboard's Return key on screen")
        return key
    }

    private func tapReturn(in app: XCUIApplication) {
        waitForReturnKey(in: app).tap()
    }

    private func assertVisibleInsertion(
        _ expected: String, in app: XCUIApplication,
        editor: XCUIElement, marker: String
    ) throws {
        XCTAssertEqual(editor.value as? String, expected)
        let line = try requireText(marker, in: app, editor: editor, last: true)
        let visible = unobscuredEditor(editor, in: app, keyboard: app.keyboards.firstMatch)
        XCTAssertTrue(visible.contains(CGPoint(x: line.midX, y: line.midY)),
                      "The insertion line must remain visible above the keyboard")
    }

    private func checkReopeningKeyboardNearEnd(
        mode: String, checkEndReturn: Bool = false
    ) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = makeApp(mode: mode)
        defer { app.terminate() }
        app.launch()
        let editor = try createEditor(in: app)
        let keyboard = app.keyboards.firstMatch

        var lines = ["# Fictional Cedar journal", ""]
        for week in 1...100 {
            lines += [
                "## Week \(week) — Cedar workshop", "",
                "- Review the fictional agenda with Morgan and prepare the room.",
                "- Check the sample notes before the next community meeting.", "",
            ]
        }
        lines += [
            "## Final discussion", "", "- TARGET Cedar meeting 12345 67890",
            "- Follow up with Morgan.", "- Review the draft agenda.", "",
            "## Remaining items", "", "- Pack the sample folders.",
            "- Check the room booking.", "Close the fictional journal.",
        ]
        let fixture = lines.joined(separator: "\n")
        try paste(fixture, into: editor, in: app)
        let start = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let end = keyboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        start.press(forDuration: 0.05, thenDragTo: end)
        let hidden = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: keyboard
        )
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)

        // Real scrolling leaves TextKit estimating offscreen paragraphs.
        // Do not query caret geometry or materialize document layout here.
        // Ten swipes move about 30 weeks (150 lines, five screens) away from
        // TARGET, far outside the laid-out viewport. Each swipe and its way
        // back costs about six seconds, so go no further than needed.
        for _ in 0..<10 { editor.swipeDown() }
        let closedViewport = editor.frame.intersection(app.frame)
        let minimumY = closedViewport.minY + closedViewport.height * 0.65
        let maximumY = closedViewport.minY + closedViewport.height * 0.9
        let lowerBand = minimumY...maximumY
        let preferredY = closedViewport.minY + closedViewport.height * 0.8
        let dragX = closedViewport.maxX - closedViewport.width * 0.08
        let dragY = closedViewport.midY
        // A swipe's distance depends on simulator timing, so the swipes
        // down and the swipes back up rarely cover the same distance. Swipe
        // until TARGET shows or the note's last line does: TARGET sits just
        // above it. The count only stops a runaway loop.
        var target: CGRect?
        for _ in 0..<40 {
            let lines = try recognizedLines(in: app, editor: editor)
            target = lines.first { $0.text.localizedCaseInsensitiveContains("TARGET") }?.frame
            if target != nil || lines.contains(where: { $0.text.contains("Close the fictional") }) {
                break
            }
            // Each check takes a screenshot. Two swipes cannot pass TARGET:
            // the note ends eight lines below it, and the editor stops there
            // with TARGET still on screen.
            editor.swipeUp()
            editor.swipeUp()
        }
        if target == nil {
            capture(app, name: "\(mode)-cold-focus-target-missing")
        }
        for _ in 0..<4 {
            guard let current = target else { break }
            if lowerBand.contains(current.midY) { break }
            let displacement = min(260, max(-260, preferredY - current.midY))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: dragX, dy: dragY)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: dragX, dy: dragY + displacement)),
                withVelocity: XCUIGestureVelocity(rawValue: 100),
                thenHoldForDuration: 0.7
            )
            target = try textRects("TARGET", in: app, editor: editor).first
        }
        let closedTarget = try XCTUnwrap(target, "Scrolling never brought TARGET on screen")
        XCTAssertTrue(lowerBand.contains(closedTarget.midY))
        XCTAssertFalse(keyboard.exists)
        capture(app, name: "\(mode)-cold-focus-before-tap")
        // Use the numeric suffix: tapping a spellchecked word can select it
        // legitimately, which does not produce an insertion caret.
        app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: closedTarget.maxX - closedTarget.width * 0.08,
                     dy: closedTarget.midY)
        ).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        try requireVisibleInsertionParagraph("TARGET", in: app, editor: editor)
        capture(app, name: "\(mode)-cold-focus-keyboard-open")

        let inserted = tapLetter("q", in: app)
        capture(app, name: "\(mode)-cold-focus-first-character")
        // Exact bytes identify the insertion position; the tapped paragraph
        // must remain visible above the keyboard after the first character.
        try requireVisibleInsertionParagraph("TARGET", in: app, editor: editor)
        let changed = try XCTUnwrap(editor.value as? String)
        let before = Array(fixture.utf16), after = Array(changed.utf16)
        let location = zip(before, after).prefix { $0.0 == $0.1 }.count
        let tappedParagraph = (fixture as NSString).paragraphRange(for:
            (fixture as NSString).range(of: "- TARGET Cedar meeting")
        )
        XCTAssertTrue(
            NSLocationInRange(location, tappedParagraph),
            "Typing must start in the tapped paragraph, not a nearby line"
        )
        let expected = (fixture as NSString).replacingCharacters(
            in: NSRange(location: location, length: 0), with: inserted
        )
        XCTAssertEqual(changed, expected)
        let insertionLine = (fixture as NSString).substring(to: location)
            .components(separatedBy: "\n").count
        print("Cold focus \(mode): inserted \(inserted) on source line \(insertionLine)")
        if checkEndReturn {
            // The simulator can drop the first hardware key while it
            // switches keyboards. Moving to the end twice is harmless.
            editor.typeKey(.downArrow, modifierFlags: .command)
            waitForReturnKey(in: app)
            editor.typeKey(.downArrow, modifierFlags: .command)
            tapReturn(in: app)
            var suffix = "\n"
            for letter in "finish" { suffix += tapLetter(String(letter), in: app) }
            try assertVisibleInsertion(expected + suffix, in: app,
                                       editor: editor, marker: "finish")
        }
    }

    private func requireVisibleInsertionParagraph(
        _ marker: String, in app: XCUIApplication, editor: XCUIElement
    ) throws {
        _ = try requireText(marker, in: app, editor: editor, last: true)
    }

    private func paste(
        _ text: String, into editor: XCUIElement, in app: XCUIApplication
    ) throws {
        UIPasteboard.general.string = text
        defer { UIPasteboard.general.string = nil }
        // A word valid in German and English avoids the spelling-correction
        // popup when selecting it; native Paste must replace the whole word.
        editor.typeText("Test")
        let placeholder = try requireText("Test", in: app, editor: editor)
        app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: placeholder.midX, dy: placeholder.midY)
        ).doubleTap()
        capture(app, name: "Native Paste placeholder selection")
        let labels = ["Paste", "Einsetzen"]
        let menuItem = app.menuItems.matching(
            NSPredicate(format: "label IN %@", labels)
        ).firstMatch
        if menuItem.waitForExistence(timeout: 2) {
            UIPasteboard.general.string = text
            menuItem.tap()
        } else {
            let button = app.buttons.matching(
                NSPredicate(format: "label IN %@", labels)
            ).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 3))
            UIPasteboard.general.string = text
            button.tap()
        }
        let allow = app.alerts.buttons["Allow Paste"].firstMatch
        if allow.waitForExistence(timeout: 1) { allow.tap() }
        let pasted = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", text),
            object: editor
        )
        XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 5), .completed)
    }

    private func alignEndMarker(
        in app: XCUIApplication, editor: XCUIElement
    ) throws {
        let keyboard = app.keyboards.firstMatch
        for _ in 0..<5 {
            let visible = unobscuredEditor(editor, in: app, keyboard: keyboard)
            let marker = try textRects("TARGET", in: app, editor: editor).last
            let delta = marker.map { visible.midY - $0.midY }
                ?? -visible.height * 0.5
            if let marker,
               visible.contains(CGPoint(x: marker.midX, y: marker.midY)) {
                return
            }
            let movement = max(-visible.height * 0.5,
                               min(visible.height * 0.35, delta))
            let startY = movement < 0
                ? visible.minY + visible.height * 0.8
                : visible.minY + visible.height * 0.3
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(
                dx: visible.maxX - 30, dy: startY
            ))
            let end = origin.withOffset(CGVector(
                dx: visible.maxX - 30, dy: startY + movement
            ))
            start.press(forDuration: 0.05, thenDragTo: end,
                        withVelocity: .slow, thenHoldForDuration: 0)
            XCTAssertTrue(keyboard.exists)
        }
        XCTFail("Could not reveal the final paragraph above the keyboard")
    }

    private func tapLetter(_ letter: String, in app: XCUIApplication) -> String {
        let key = app.keys.matching(NSPredicate(
            format: "label == %@ OR label == %@", letter, letter.uppercased()
        )).firstMatch
        XCTAssertTrue(key.exists)
        let inserted = key.label
        key.tap()
        return inserted
    }

    private func unobscuredEditor(
        _ editor: XCUIElement, in app: XCUIApplication, keyboard: XCUIElement
    ) -> CGRect {
        let frame = editor.frame
        let keyboardTop = keyboard.exists ? keyboard.frame.minY : frame.maxY
        let toolbar = app.otherElements["editor-keyboard-toolbar"]
        let bold = app.buttons["editor-command-bold"]
        let accessoryTop = toolbar.exists ? toolbar.frame.minY
            : bold.exists ? bold.frame.minY : keyboardTop
        let bottom = min(frame.maxY, min(keyboardTop, accessoryTop))
        return CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                      height: max(0, bottom - frame.minY))
    }

    private func requireText(
        _ text: String, in app: XCUIApplication, editor: XCUIElement,
        last: Bool = false
    ) throws -> CGRect {
        var observed: CGRect?
        var observationError: Error?
        let visibleText = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                do {
                    let visible = self.unobscuredEditor(
                        editor, in: app, keyboard: app.keyboards.firstMatch
                    )
                    let matches = try self.textRects(text, in: app, editor: editor)
                        .filter { visible.contains(CGPoint(x: $0.midX, y: $0.midY)) }
                    observed = last ? matches.last : matches.first
                    return observed != nil
                } catch {
                    observationError = error
                    return false
                }
            }, object: editor
        )
        let result = XCTWaiter.wait(for: [visibleText], timeout: 15)
        if result != .completed {
            capture(app, name: "Missing visible text: \(text)")
        }
        XCTAssertEqual(result, .completed,
                       "Expected the paragraph above the keyboard: \(text)")
        if let observationError, observed == nil { throw observationError }
        return try XCTUnwrap(observed, "Visible text missing: \(text)")
    }

    private func textRects(
        _ text: String, in app: XCUIApplication, editor: XCUIElement
    ) throws -> [CGRect] {
        try recognizedLines(in: app, editor: editor)
            .filter { $0.text.localizedCaseInsensitiveContains(text) }
            .map { $0.frame }
    }

    private func recognizedLines(
        in app: XCUIApplication, editor: XCUIElement
    ) throws -> [(text: String, frame: CGRect)] {
        let screenshot = app.screenshot()
        let image = try XCTUnwrap(UIImage(data: screenshot.pngRepresentation))
        let cgImage = try XCTUnwrap(image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        // Each frame read is an accessibility query; read them once per
        // screenshot rather than once per recognized line.
        let screen = app.frame.size
        let editorFrame = editor.frame
        return (request.results ?? []).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox
            let frame = CGRect(
                x: box.minX * screen.width,
                y: (1 - box.maxY) * screen.height,
                width: box.width * screen.width,
                height: box.height * screen.height
            )
            return editorFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
                ? (text, frame) : nil
        }.sorted { $0.frame.midY < $1.frame.midY }
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
#endif
