import XCTest

@testable import NativeEditor

#if os(macOS)
import AppKit

@MainActor
final class MarkdownSelectionScrollTests: XCTestCase {
    private let start = NSPoint(x: 60, y: 30)

    func testWheelWhileHoldingScrollsAndExtendsSelection() throws {
        for units in [CGScrollEventUnit.line, .pixel] {
            let fixture = makeEditor()
            defer { fixture.window.orderOut(nil) }
            let view = fixture.view
            let anchor = view.characterIndexForInsertion(at: start)
            let wheel = try wheelEvent(
                units, vertical: units == .line ? -5 : -120, in: fixture
            )

            let held = try holdAndScroll(fixture, wheels: [wheel]) {
                $0.offset > 0 && $0.selection.length > 0
            }

            XCTAssertGreaterThan(held.offset, 0, "\(units)")
            XCTAssertEqual(held.selection.location, anchor, "\(units)")
            XCTAssertEqual(
                NSMaxRange(held.selection),
                view.characterIndexForInsertion(
                    at: NSPoint(x: start.x, y: start.y + held.offset)
                ),
                "\(units)"
            )
            XCTAssertEqual(view.selectedRange(), held.selection, "\(units)")
        }
    }

    func testWheelAfterDoubleClickWithoutMovingExtendsByWords() throws {
        let fixture = makeEditor()
        defer { fixture.window.orderOut(nil) }
        let anchor = fixture.view.characterIndexForInsertion(at: start)
        let wheel = try wheelEvent(.line, vertical: -5, in: fixture)

        let held = try holdAndScroll(fixture, clickCount: 2, wheels: [wheel]) {
            $0.offset > 0 && NSMaxRange($0.selection) > anchor + 10
        }

        XCTAssertGreaterThan(held.offset, 0)
        XCTAssertLessThan(held.selection.location, anchor)
        XCTAssertGreaterThan(NSMaxRange(held.selection), anchor + 10)
    }

    func testWheelsApplyInOrderAtTheTopEdge() throws {
        let fixture = makeEditor()
        defer { fixture.window.orderOut(nil) }
        let up = try wheelEvent(.line, vertical: 5, in: fixture)
        let down = try wheelEvent(.line, vertical: -5, in: fixture)

        let held = try holdAndScroll(fixture, wheels: [up, down]) {
            $0.offset > 0 && $0.selection.length > 0
        }

        XCTAssertGreaterThan(held.offset, 0)
    }

    func testOtherWheelsWaitForReleaseWithoutBlockingVerticalOnes() throws {
        let fixture = makeEditor()
        defer { fixture.window.orderOut(nil) }
        let sideways = try wheelEvent(.line, vertical: 0, horizontal: -5, in: fixture)
        let outside = try wheelEvent(
            .line, vertical: -5, in: fixture,
            at: NSPoint(x: fixture.scrollView.frame.maxX + 40, y: 100)
        )
        let shifted = try wheelEvent(.line, vertical: -5, in: fixture, flags: .maskShift)
        let vertical = try wheelEvent(.line, vertical: -5, in: fixture)

        let held = try holdAndScroll(
            fixture, wheels: [sideways, outside, shifted, vertical]
        ) { $0.offset > 0 && $0.selection.length > 0 }

        XCTAssertGreaterThan(held.offset, 0)
        XCTAssertGreaterThan(held.selection.length, 0)
        var returned: [NSEvent] = []
        while let wheel = NSApp.nextEvent(
            matching: .scrollWheel, until: .distantPast,
            inMode: .default, dequeue: true
        ) { returned.append(wheel) }
        XCTAssertEqual(returned.count, 3)
        guard returned.count == 3 else { return }
        XCTAssertNotEqual(returned[0].scrollingDeltaX, 0)
        XCTAssertEqual(returned[1].locationInWindow, outside.locationInWindow)
        XCTAssertTrue(returned[2].modifierFlags.contains(.shift))
    }

    func testWheelAfterReleaseIsLeftToTheScrollView() throws {
        let fixture = makeEditor()
        defer { fixture.window.orderOut(nil) }
        let wheel = try wheelEvent(.line, vertical: -5, in: fixture)
        let held = try holdAndScroll(fixture, wheels: [wheel]) {
            $0.offset > 0 && $0.selection.length > 0
        }

        NSApp.postEvent(try wheelEvent(.line, vertical: -5, in: fixture), atStart: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertNotNil(NSApp.nextEvent(
            matching: .scrollWheel, until: .distantPast,
            inMode: .default, dequeue: true
        ))
        XCTAssertEqual(fixture.view.selectedRange(), held.selection)
        XCTAssertEqual(fixture.scrollView.contentView.bounds.minY, held.offset)
    }

    private struct Held {
        var selection: NSRange
        var offset: CGFloat
    }

    private struct Fixture {
        var view: MarkdownTextView
        var scrollView: NSScrollView
        var window: NSWindow
    }

    /// Presses at `start`, sends `wheels` while the button is down and
    /// releases once `done` holds or the timeout passes. Returns the state
    /// from just before the release, so AppKit's own update on mouse-up
    /// can't hide a selection that didn't follow the scroll.
    private func holdAndScroll(
        _ fixture: Fixture, clickCount: Int = 1, wheels: [NSEvent],
        timeout: TimeInterval = 2, until done: @escaping @MainActor (Held) -> Bool
    ) throws -> Held {
        let location = fixture.view.convert(start, to: nil)
        let hold = Hold(
            view: fixture.view, clipView: fixture.scrollView.contentView,
            release: try mouse(.leftMouseUp, at: location, in: fixture.window),
            deadline: Date().addingTimeInterval(timeout), done: done
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            for wheel in wheels { NSApp.postEvent(wheel, atStart: false) }
        }
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated { hold.check() }
        }
        RunLoop.current.add(timer, forMode: .common)
        defer { timer.invalidate() }

        fixture.view.mouseDown(with: try mouse(
            .leftMouseDown, at: location, in: fixture.window, clickCount: clickCount
        ))
        return try XCTUnwrap(hold.held)
    }

    @MainActor private final class Hold {
        let view: NSTextView
        let clipView: NSClipView
        let release: NSEvent
        let deadline: Date
        let done: (Held) -> Bool
        var held: Held?

        init(
            view: NSTextView, clipView: NSClipView, release: NSEvent,
            deadline: Date, done: @escaping (Held) -> Bool
        ) {
            self.view = view
            self.clipView = clipView
            self.release = release
            self.deadline = deadline
            self.done = done
        }

        func check() {
            guard held == nil else { return }
            let now = Held(selection: view.selectedRange(), offset: clipView.bounds.minY)
            guard done(now) || Date() > deadline else { return }
            held = now
            NSApp.postEvent(release, atStart: false)
        }
    }

    private func makeEditor() -> Fixture {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 360, height: 240)
        let scrollView = MarkdownEditorScrollView(frame: frame)
        let view = MarkdownTextView(usingTextLayoutManager: true)
        view.frame = frame
        view.isEditable = true
        view.isVerticallyResizable = true
        view.autoresizingMask = .width
        view.textContainer?.widthTracksTextView = true
        view.string = (1...200).map { "Line \($0)" }.joined(separator: "\n")
        scrollView.documentView = view
        scrollView.hasVerticalScroller = true
        // Room beside the editor, like the sidebar in the app.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        window.contentView?.addSubview(scrollView)
        window.makeFirstResponder(view)
        if let layoutManager = view.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
        }
        view.sizeToFit()
        return Fixture(view: view, scrollView: scrollView, window: window)
    }

    private func wheelEvent(
        _ units: CGScrollEventUnit, vertical: Int32, horizontal: Int32 = 0,
        in fixture: Fixture, at point: NSPoint? = nil, flags: CGEventFlags = []
    ) throws -> NSEvent {
        let wheel = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
            wheel1: vertical, wheel2: horizontal, wheel3: 0
        ))
        wheel.flags = flags
        let location = point ?? fixture.view.convert(start, to: nil)
        // Quartz measures from the top of the main screen.
        let screen = fixture.window.convertPoint(toScreen: location)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        wheel.location = CGPoint(x: screen.x, y: top - screen.y)
        return try XCTUnwrap(NSEvent(cgEvent: wheel))
    }

    private func mouse(
        _ type: NSEvent.EventType, at location: NSPoint, in window: NSWindow,
        clickCount: Int = 1
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: clickCount, pressure: 1
        ))
    }
}
#endif
