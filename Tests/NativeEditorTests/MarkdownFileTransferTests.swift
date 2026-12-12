#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
import XCTest

@testable import NativeEditor

@MainActor
final class MarkdownFileTransferTests: XCTestCase {
    func testFileNamesAndAddressesAreNotRealText() {
        let names = ["/Users/a/Tram 28.jpg", "Tram 28.jpg"]
        XCTAssertTrue(MarkdownFileTransfer.isOnlyAddress("Tram 28.jpg", names: names))
        XCTAssertTrue(MarkdownFileTransfer.isOnlyAddress(" https://example.com/tram.jpg \n",
                                                         names: []))
        XCTAssertTrue(MarkdownFileTransfer.isOnlyAddress("", names: []))
        XCTAssertFalse(MarkdownFileTransfer.isOnlyAddress("Tram 28 climbs", names: names))
        XCTAssertTrue(MarkdownFileTransfer.isOnlyAddress("/private/x/Tram 28.jpg", names: names))
        XCTAssertFalse(MarkdownFileTransfer.isOnlyAddress("See /Users/a/Tram 28.jpg",
                                                          names: names))
        XCTAssertFalse(MarkdownFileTransfer.isOnlyAddress("see https://example.com", names: []))
    }

    func testReferencesGoOnLinesOfTheirOwn() {
        let text = "Before after\nNext"
        XCTAssertEqual(MarkdownFileTransfer.snippet(
            ["![](a.png)", "![](b.pdf)"], replacing: NSRange(location: 6, length: 0), in: text),
            "\n![](a.png)\n![](b.pdf)\n")
        XCTAssertEqual(MarkdownFileTransfer.snippet(
            ["![](a.png)"], replacing: NSRange(location: 13, length: 0), in: text),
            "![](a.png)\n")
        XCTAssertEqual(MarkdownFileTransfer.snippet(
            ["![](a.png)"], replacing: NSRange(location: 17, length: 0), in: text),
            "\n![](a.png)")
        XCTAssertEqual(MarkdownFileTransfer.snippet(
            ["![](a.png)"], replacing: NSRange(location: 0, length: 12), in: text),
            "![](a.png)")
    }

    func testFileNamesGetAnExtension() {
        XCTAssertEqual(MarkdownFileTransfer.fileName(suggested: "IMG_1234", type: .heic),
                       "IMG_1234.heic")
        XCTAssertEqual(MarkdownFileTransfer.fileName(suggested: "Budget.csv",
                                                     type: .commaSeparatedText), "Budget.csv")
        XCTAssertEqual(MarkdownFileTransfer.fileName(suggested: "a/b:c", type: nil), "a-b-c")
        XCTAssertEqual(MarkdownFileTransfer.fileName(suggested: nil, type: .png),
                       String(localized: "Pasted Image") + ".png")
    }

    #if os(macOS)
    func testPastedImagesKeepTheirFormat() {
        let pasteboard = NSPasteboard(name: .init("MarkdownFileTransferTests-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setData(Data([0xFF, 0xD8, 0xFF]), forType: .init(UTType.jpeg.identifier))
        guard case .image(let data, let type)? = MarkdownFileTransfer.sources(on: pasteboard)?.first
        else { return XCTFail("No image") }
        XCTAssertEqual(type, .jpeg)
        XCTAssertEqual(data, Data([0xFF, 0xD8, 0xFF]))

        pasteboard.clearContents()
        pasteboard.setString("Tram 28 climbs", forType: .string)
        XCTAssertNil(MarkdownFileTransfer.sources(on: pasteboard))
    }

    func testUndoPutsBackWhatAnInclusionReplaced() throws {
        let (view, window) = makeView("Stall: fresh figs")
        defer { window.orderOut(nil) }
        let selection = NSRange(location: 7, length: 10)
        let insertion = try XCTUnwrap(view.insertIncluded(
            ["![fresh figs](figs.jpeg)"], at: selection, expected: view.string))
        XCTAssertEqual(view.string, "Stall: \n![fresh figs](figs.jpeg)")

        // Typing after it leaves it where it was.
        view.insertText("\nSaturday", replacementRange: NSRange(location: (view.string as NSString).length, length: 0))
        XCTAssertTrue(view.revertIncluded(insertion))
        XCTAssertEqual(view.string, "Stall: fresh figs\nSaturday")
    }

    func testUndoLeavesAnEditedOrMovedInclusionAlone() throws {
        let (view, window) = makeView("Stall:")
        defer { window.orderOut(nil) }
        let insertion = try XCTUnwrap(view.insertIncluded(
            ["![](figs.jpeg)"], at: NSRange(location: 6, length: 0), expected: view.string))
        let edited = view.string.replacingOccurrences(of: "figs", with: "dates")
        view.string = edited
        XCTAssertFalse(view.revertIncluded(insertion))
        XCTAssertEqual(view.string, edited)

        // A copy elsewhere isn't the reference Undo is about.
        view.string = "Copy: ![](figs.jpeg)\n" + edited
        XCTAssertFalse(view.revertIncluded(insertion))
    }

    private func makeView(_ source: String) -> (MarkdownTextView, NSWindow) {
        _ = NSApplication.shared
        let view = MarkdownTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 360, height: 240)
        view.isEditable = true
        view.allowsUndo = true
        view.string = source
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        return (view, window)
    }
    #endif
}
