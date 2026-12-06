import Foundation
import XCTest

@testable import NoteCore

@MainActor
final class NotebookFileLinkTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func directory(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "notebook-file-links-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func resolve(_ text: String, from source: NotebookLinkNote,
                         in notes: [NotebookLinkNote]) -> [NotebookLinkResolution] {
        NotebookLinkParser.parse(text).map {
            NotebookLinkResolver.resolve($0, sourceID: source.id, notes: notes)
        }
    }

    // MARK: Resolving

    func testLinksAndEmbedsReachFiles() {
        let source = NotebookLinkNote(id: UUID(), name: "Trip.md", path: "Lisbon")
        let photo = NotebookLinkNote(id: UUID(), name: "Tram 28.jpg", path: "Lisbon",
                                     isFile: true)
        let notes = [source, photo]
        let reached = NotebookLinkResolution.resolved(noteID: photo.id, fragment: nil)
        XCTAssertEqual(resolve("""
            ![](Tram%2028.jpg)
            [Tram](./Tram%2028.jpg)
            ![[Tram 28.jpg]]
            [[Lisbon/Tram 28.jpg|Tram]]
            ![Tram](</Lisbon/Tram 28.jpg>)
            """, from: source, in: notes), Array(repeating: reached, count: 5))
    }

    func testOnlyFilesCanBeEmbedded() {
        let source = NotebookLinkNote(id: UUID(), name: "Trip.md", path: "")
        let note = NotebookLinkNote(id: UUID(), name: "Packing.md", path: "")
        XCTAssertEqual(resolve("![[Packing]] ![](Packing.md) ![](#Heading)",
                               from: source, in: [source, note]),
                       [.unsupported, .unsupported, .unsupported])
        XCTAssertEqual(resolve("![](missing.png) ![[missing.png]]",
                               from: source, in: [source, note]),
                       [.unsupported, .unsupported])
    }

    func testMarkdownPathWithAnotherExtensionReachesOnlyFiles() {
        let source = NotebookLinkNote(id: UUID(), name: "Trip.md", path: "")
        let dotted = NotebookLinkNote(id: UUID(), name: "Report.pdf.md", path: "")
        XCTAssertEqual(resolve("[a](Report.pdf)", from: source, in: [source, dotted]),
                       [.unsupported])
        // Dotted wiki titles keep reaching notes.
        XCTAssertEqual(resolve("[[Report.pdf]]", from: source, in: [source, dotted]),
                       [.resolved(noteID: dotted.id, fragment: nil)])
        let file = NotebookLinkNote(id: UUID(), name: "Report.pdf", path: "", isFile: true)
        XCTAssertEqual(resolve("[a](Report.pdf)", from: source, in: [source, dotted, file]),
                       [.resolved(noteID: file.id, fragment: nil)])
    }

    func testNoteWinsOverFileWithoutExtension() {
        let source = NotebookLinkNote(id: UUID(), name: "Trip.md", path: "")
        let note = NotebookLinkNote(id: UUID(), name: "Plan.md", path: "")
        let file = NotebookLinkNote(id: UUID(), name: "Plan", path: "", isFile: true)
        XCTAssertEqual(resolve("[[Plan]] [a](Plan)", from: source, in: [source, note, file]),
                       Array(repeating: .resolved(noteID: note.id, fragment: nil), count: 2))
        XCTAssertEqual(resolve("![[Plan]]", from: source, in: [source, note, file]),
                       [.resolved(noteID: file.id, fragment: nil)])
    }

    func testFilesAreReachedThroughFormerLocations() {
        let source = NotebookLinkNote(id: UUID(), name: "Trip.md", path: "")
        let file = NotebookLinkNote(
            id: UUID(), name: "tram.jpg", path: "Photos",
            formerLocations: [NotebookLinkLocation(name: "IMG_1.jpg", path: "")],
            isFile: true)
        let notes = [source, file]
        XCTAssertEqual(resolve("![](IMG_1.jpg) [a](IMG_1.jpg)", from: source, in: notes),
                       Array(repeating: .resolved(noteID: file.id, fragment: nil), count: 2))
        let occurrence = NotebookLinkParser.parse("![](IMG_1.jpg)")[0]
        XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
            occurrence, sourceID: source.id, notes: notes), .unsupported)
    }

    func testAvailableNameKeepsTheExtension() async throws {
        let replica = try await replica()
        let folder = try await replica.createFolder(name: "Photos")
        _ = try await importFile("IMG_1.jpg", into: replica, parentID: folder)
        XCTAssertEqual(replica.availableName(for: "img_1.JPG", in: folder), "img_1 (2).JPG")
        XCTAssertEqual(replica.availableName(for: "IMG_1.jpg", in: folder,
                                             alsoTaken: ["IMG_1 (2).jpg"]), "IMG_1 (3).jpg")
        XCTAssertEqual(replica.availableName(for: "IMG_1.jpg", in: nil), "IMG_1.jpg")
    }

    // MARK: Link upkeep

    private func replica() async throws -> NotebookReplica {
        let replica = NotebookReplica(directory: try directory("replica"))
        try await replica.createLocalNotebook()
        return replica
    }

    private func importFile(_ name: String, into replica: NotebookReplica,
                            parentID: UUID? = nil) async throws -> UUID {
        let url = try directory("source").appending(path: name)
        try Data(name.utf8).write(to: url)
        let plan = try await NotebookImportScanner(attachments: replica.attachments)
            .scan(urls: [url])
        try await replica.importMarkdown(plan, parentID: parentID)
        return try XCTUnwrap(plan.entries.first { $0.kind == .attachment }?.id)
    }

    private func text(_ id: UUID, in replica: NotebookReplica) async throws -> String {
        let corpus = try await replica.linkCorpus()
        return try XCTUnwrap(corpus.texts[id])
    }

    func testFilesAreLinkTargetsButNotLinkNotes() async throws {
        let replica = try await replica()
        let note = try await replica.createNote(name: "Trip.md", text: "")
        let file = try await importFile("tram.jpg", into: replica)
        XCTAssertEqual(replica.linkNotes.map(\.id), [note])
        XCTAssertEqual(Set(replica.linkTargets.map(\.id)), [note, file])
        XCTAssertEqual(replica.linkTargets.first { $0.id == file }?.isFile, true)
        let corpus = try await replica.linkCorpus()
        XCTAssertNil(corpus.texts[file])
        XCTAssertFalse(corpus.unavailableIDs.contains(file))
    }

    func testRenamingAFileRewritesLinksToIt() async throws {
        let replica = try await replica()
        let file = try await importFile("IMG_1.jpg", into: replica)
        let source = try await replica.createNote(
            name: "Trip.md",
            text: "![Tram](IMG_1.jpg)\n[photo](./IMG_1.jpg)\n![[IMG_1.jpg|300]]")

        try await replica.rename(file, to: "Tram 28.jpg")
        await replica.linkUpdatesFinished()

        let updated = try await text(source, in: replica)
        XCTAssertEqual(updated,
                       "![Tram](Tram%2028.jpg)\n[photo](./Tram%2028.jpg)\n![[Tram 28.jpg|300]]")
        for occurrence in NotebookLinkParser.parse(updated) {
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                occurrence, sourceID: source, notes: replica.linkTargets),
                .resolved(noteID: file, fragment: nil))
        }
    }

    func testRenamingALinkedImageRewritesTheImage() async throws {
        let replica = try await replica()
        let file = try await importFile("IMG_1.jpg", into: replica)
        let guide = try await replica.createNote(name: "Guide.md", text: "")
        let source = try await replica.createNote(
            name: "Trip.md", text: "[![](IMG_1.jpg)](Guide.md)\n[![](IMG_1.jpg)](https://x.test)")

        try await replica.rename(file, to: "Tram.jpg")
        try await replica.rename(guide, to: "Lisbon.md")
        await replica.linkUpdatesFinished()

        let updated = try await text(source, in: replica)
        XCTAssertEqual(updated, "[![](Tram.jpg)](Lisbon.md)\n[![](Tram.jpg)](https://x.test)")
    }

    func testMovingAFileRewritesRelativePaths() async throws {
        let replica = try await replica()
        let folder = try await replica.createFolder(name: "Photos")
        let file = try await importFile("tram.jpg", into: replica)
        let source = try await replica.createNote(name: "Trip.md", text: "![](tram.jpg)")

        try await replica.move(file, to: folder)
        await replica.linkUpdatesFinished()

        let updated = try await text(source, in: replica)
        XCTAssertEqual(updated, "![](Photos/tram.jpg)")
    }

    func testMovingANoteRewritesItsLinksToFiles() async throws {
        let replica = try await replica()
        let folder = try await replica.createFolder(name: "Lisbon")
        let file = try await importFile("tram.jpg", into: replica)
        let source = try await replica.createNote(
            name: "Trip.md", text: "![](./tram.jpg) and [ticket](./tram.jpg)\n![](tram.jpg)")

        try await replica.move(source, to: folder)
        await replica.linkUpdatesFinished()

        let updated = try await text(source, in: replica)
        // A path without "./" also reaches the file from the notebook's top.
        XCTAssertEqual(updated, "![](../tram.jpg) and [ticket](../tram.jpg)\n![](tram.jpg)")
        for occurrence in NotebookLinkParser.parse(updated) {
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                occurrence, sourceID: source, notes: replica.linkTargets),
                .resolved(noteID: file, fragment: nil))
        }
    }
}
