import NoteCore
import XCTest

@testable import NativeEditor

@MainActor
final class MarkdownEmbedsTests: XCTestCase {
    private func lineTexts(_ text: String) -> [String] {
        MarkdownEmbeds.lines(in: text).map { (text as NSString).substring(with: $0.line) }
    }

    func testOnlyEmbedsAloneOnTheirLineBecomeBlocks() {
        let text = """
            ![](tram.jpg)
               ![[map.png|300]]  \r
            See ![](inline.png) here.
            - ![](list.png)
            > ![](quote.png)
                ![](code.png)
            [not an embed](file.pdf)
            ![](last.png)
            """
        XCTAssertEqual(lineTexts(text),
                       ["![](tram.jpg)", "   ![[map.png|300]]  ", "![](last.png)"])
    }

    func testALinkedImageAloneOnItsLineBecomesABlockThatOpensTheLink() {
        let text = "[![](tram.jpg)](https://example.test)\nSee [![](inline.png)](https://a.test)\n[x ![](b.png)](https://b.test)"
        let lines = MarkdownEmbeds.lines(in: text)
        XCTAssertEqual(lines.map { (text as NSString).substring(with: $0.line) },
                       ["[![](tram.jpg)](https://example.test)"])
        XCTAssertEqual(lines.first?.occurrence.destination, "tram.jpg")
        XCTAssertEqual(lines.first?.link?.destination, "https://example.test")
    }

    func testEmbedsAcrossALineBreakStayText() {
        for separator in ["\r", "\u{2028}", "\u{85}"] {
            let text = "![](tram\(separator).jpg) after\n![](ok.png)"
            XCTAssertEqual(lineTexts(text), ["![](ok.png)"], "Separator \(separator.unicodeScalars.first!.value)")
        }
    }

    func testRequestedWidthReadsObsidianSizes() {
        let widths = NotebookLinkParser.parse("""
            ![[tram.jpg|300]] ![[tram.jpg|120x80]] ![Tram|250](tram.jpg)
            ![[tram.jpg|Tram]] ![Tram](tram.jpg) ![](tram.jpg) ![[tram.jpg|0]]
            """).map(MarkdownEmbeds.requestedWidth(of:))
        XCTAssertEqual(widths, [300, 120, 250, nil, nil, nil, nil])
    }

    func testImagesKeepTheirSizeWithinTheText() {
        func size(_ pixels: CGSize, width: CGFloat? = nil) -> CGSize {
            MarkdownEmbeds.imageSize(pixels: pixels, scale: 2, requestedWidth: width,
                                     available: 300, maxHeight: 400)
        }
        XCTAssertEqual(size(CGSize(width: 320, height: 160)), CGSize(width: 160, height: 80))
        XCTAssertEqual(size(CGSize(width: 1200, height: 600)), CGSize(width: 300, height: 150))
        XCTAssertEqual(size(CGSize(width: 1200, height: 600), width: 100),
                       CGSize(width: 100, height: 50))
        XCTAssertEqual(size(CGSize(width: 1200, height: 600), width: 900),
                       CGSize(width: 300, height: 150))
        XCTAssertEqual(size(CGSize(width: 400, height: 4000)), CGSize(width: 40, height: 400))
    }
}
