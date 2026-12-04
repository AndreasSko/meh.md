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
    #endif
}
