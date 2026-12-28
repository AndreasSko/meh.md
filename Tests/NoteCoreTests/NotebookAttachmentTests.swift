import Automerge
import CryptoKit
import Foundation
import XCTest

@testable import NoteCore

@MainActor
final class NotebookAttachmentTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func directory(_ name: String = "attachments") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "notebook-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func file(_ name: String, _ bytes: Data, in folder: URL? = nil) throws -> URL {
        let url = try (folder ?? directory("source")).appending(path: name)
        try bytes.write(to: url)
        return url
    }

    private func content(_ bytes: Data) throws -> NotebookAttachmentContent {
        try NotebookAttachmentContent(
            sha256: SHA256.hash(data: bytes).lowercaseHex, byteCount: Int64(bytes.count))
    }

    private func replica() async throws -> NotebookReplica {
        let replica = NotebookReplica(directory: try directory("replica"))
        try await replica.createLocalNotebook()
        return replica
    }

    private func importFiles(_ urls: [URL], into replica: NotebookReplica) async throws
        -> NotebookImportPlan {
        let plan = try await NotebookImportScanner(attachments: replica.attachments)
            .scan(urls: urls)
        try await replica.importMarkdown(plan)
        return plan
    }

    // MARK: Store

    func testStoreCopiesHashesAndClones() throws {
        let store = NotebookAttachmentStore(directory: try directory())
        let bytes = Data((0..<3_000_000).map { UInt8($0 % 251) })
        let id = UUID()
        let descriptor = try store.store(file("Plan.pdf", bytes), id: id)
        XCTAssertEqual(descriptor, NotebookAttachmentDescriptor(id: id, content: try content(bytes)))
        XCTAssertTrue(store.contains(descriptor))
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: descriptor)), bytes)
        XCTAssertNoThrow(try store.verify(descriptor))

        let clone = try directory().appending(path: "Plan.pdf")
        try store.clone(descriptor, to: clone)
        XCTAssertEqual(try Data(contentsOf: clone), bytes)
        XCTAssertThrowsError(try store.clone(descriptor, to: clone)) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .destinationExists)
        }

        try store.remove(id)
        XCTAssertFalse(store.contains(descriptor))
        XCTAssertThrowsError(try store.fileURL(for: descriptor)) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .missing(id))
        }
        XCTAssertNoThrow(try store.remove(id))
    }

    func testStoreRejectsWrongBytesAndLinks() throws {
        let store = NotebookAttachmentStore(directory: try directory())
        let source = try file("a.bin", Data("abc".utf8))
        XCTAssertThrowsError(try store.store(
            source, id: UUID(), expected: try content(Data("abd".utf8)))) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .checksumMismatch)
        }
        let link = source.deletingLastPathComponent().appending(path: "link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try store.store(link, id: UUID())) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .unsupportedSource)
        }
        // A file damaged after it was stored is found before it is sent.
        let descriptor = try store.store(source, id: UUID())
        try Data("xyz".utf8).write(to: store.url(for: descriptor.id))
        XCTAssertThrowsError(try store.verify(descriptor)) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .checksumMismatch)
        }
        // Nothing half-copied is left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(Set(names), [".staging", descriptor.id.uuidString])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: store.directory.appending(path: ".staging").path), [])
    }

    // MARK: Catalog format

    func testFirstAttachmentRaisesTheCatalogFormat() throws {
        let catalog = try NotebookCatalogDocument()
        try catalog.add(kind: .note, name: "Notes.md")
        let notesOnly = try Document(catalog.snapshot().data)
        XCTAssertEqual(try NotebookSyncFormat.version(of: notesOnly), 1)

        let bytes = try content(Data("pdf".utf8))
        let id = try catalog.add(kind: .attachment, name: "Plan.pdf", attachment: bytes)
        let reread = try NotebookCatalogDocument(snapshot: catalog.snapshot(), forSync: true)
        XCTAssertEqual(try NotebookSyncFormat.version(of: Document(catalog.snapshot().data)), 2)
        let item = try XCTUnwrap(reread.items().first { $0.id == id })
        XCTAssertEqual(item.kind, .attachment)
        XCTAssertEqual(item.attachment, bytes)
        XCTAssertNil(try reread.items().first { $0.kind == .note }?.attachment)

        XCTAssertThrowsError(try catalog.add(kind: .attachment, name: "x"))
        XCTAssertThrowsError(try catalog.add(kind: .note, name: "x.md", attachment: bytes))
    }

    /// The rule that keeps older versions safe: a catalog holding a file
    /// always says format 2, which they answer with Update Required.
    func testAttachmentInFormatOneCatalogIsRejected() throws {
        let catalog = try NotebookCatalogDocument()
        try catalog.add(kind: .attachment, name: "Plan.pdf", attachment: try content(Data()))
        let document = try Document(catalog.snapshot().data)
        try document.put(obj: .ROOT, key: "schemaVersion", value: .Uint(1))
        XCTAssertThrowsError(try NotebookCatalogDocument(serializedData: document.save()))
    }

    func testOfflineJoinRaisesTheCloudCatalogFormat() throws {
        let cloud = try NotebookCatalogDocument()
        let local = try NotebookCatalogDocument()
        try local.add(kind: .attachment, name: "Plan.pdf", attachment: try content(Data("a".utf8)))
        let joined = try cloud.forkJoiningOfflineNotebook(local)
        XCTAssertEqual(try NotebookSyncFormat.version(of: Document(joined.snapshot().data)), 2)
        XCTAssertEqual(try joined.items().first?.kind, .attachment)
    }

    func testCollidingFileKeepsItsExtension() throws {
        let catalog = try NotebookCatalogDocument()
        let bytes = try content(Data())
        let first = try catalog.add(kind: .attachment, name: "Plan.pdf", attachment: bytes)
        let second = try catalog.add(kind: .attachment, name: "plan.pdf", attachment: bytes)
        let note = try catalog.add(kind: .note, name: "Plan.pdf.md")
        let placements = try catalog.placements()
        let names = Dictionary(uniqueKeysWithValues: placements.map {
            ($0.item.id, $0.displayName)
        })
        // Either file may keep its name; the other gets its ID before ".pdf".
        let renamed = try XCTUnwrap(placements.first {
            [first, second].contains($0.item.id) && $0.issues.contains(.nameCollision)
        })
        XCTAssertEqual(
            renamed.displayName,
            "\(renamed.item.name.dropLast(4)) (\(renamed.item.id.uuidString.prefix(8))).pdf")
        XCTAssertEqual(names[note], "Plan.pdf.md")
        // Notes keep the name older versions show.
        XCTAssertEqual(
            NotebookName.collisionName("Report.v2", id: second),
            "Report.v2 (\(second.uuidString.prefix(8)))")
    }

    // MARK: Import

    func testImportKeepsFilesOnlyWithAStore() async throws {
        let folder = try directory("vault")
        _ = try file("Read me.md", Data("# Hi\n".utf8), in: folder)
        _ = try file("Diagram.pdf", Data("%PDF-1.4".utf8), in: folder)

        let markdownOnly = try await NotebookImportScanner().scan(urls: [folder])
        XCTAssertEqual(markdownOnly.entries.map(\.kind), [.folder, .note])

        let replica = try await replica()
        let plan = try await importFiles([folder], into: replica)
        XCTAssertEqual(plan.entries.map(\.kind), [.folder, .attachment, .note])
        let placement = try XCTUnwrap(replica.placements.first { $0.item.kind == .attachment })
        XCTAssertEqual(placement.displayName, "Diagram.pdf")
        XCTAssertNotNil(placement.parentID)
        XCTAssertTrue(replica.isAttachmentStored(placement.item.id))

        let preview = try await replica.attachmentPreviewURL(for: placement.item.id)
        XCTAssertEqual(preview.lastPathComponent, "Diagram.pdf")
        XCTAssertEqual(try Data(contentsOf: preview), Data("%PDF-1.4".utf8))
        // Files are not notes.
        await assertAttachmentThrows(try await replica.openNote(placement.item.id))
        XCTAssertFalse(replica.linkNotes.contains { $0.id == placement.item.id })
    }

    func testExportReservesAttachmentNameBeforeAddingMarkdownSuffix() throws {
        let catalog = try NotebookCatalogDocument()
        let noteID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let fileID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let note = try NoteDocument(noteID: noteID, text: "![File](Report.md)")
        let store = NotebookAttachmentStore(directory: try directory())
        let bytes = Data([0, 255])
        let descriptor = try store.store(file("Report.md", bytes), id: fileID)
        try catalog.add(id: noteID, kind: .note, name: "Report")
        try catalog.add(id: fileID, kind: .attachment, name: "Report.md",
                        attachment: descriptor.content)
        let wrapper = try NotebookMarkdownExport.makeWrapper(
            placements: catalog.placements(), notes: [note.snapshot()],
            selectedIDs: [noteID, fileID], attachments: store)
        let files = try XCTUnwrap(wrapper.fileWrappers)
        XCTAssertEqual(files["Report.md"]?.regularFileContents, bytes)
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.values.contains { $0.regularFileContents == Data("![File](Report.md)".utf8) })
    }

    func testExportKeepsFolderPathWhenNoteNeedsMarkdownSuffix() throws {
        let catalog = try NotebookCatalogDocument()
        let noteID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let folderID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let text = "![](Assets.md/Map.png)\n[Map](Old.png)"
        let note = try NoteDocument(noteID: noteID, text: text)
        let store = NotebookAttachmentStore(directory: try directory())
        let bytes = Data([1, 2, 3])
        let descriptor = try store.store(file("Map.png", bytes), id: UUID())
        try catalog.add(id: noteID, kind: .note, name: "Assets")
        try catalog.add(id: folderID, kind: .folder, name: "Assets.md")
        try catalog.add(id: descriptor.id, kind: .attachment, name: "Map.png",
                        parentID: folderID, attachment: descriptor.content)
        let wrapper = try NotebookMarkdownExport.makeWrapper(
            placements: catalog.placements(), notes: [note.snapshot()],
            selectedIDs: [noteID, folderID], originalLinkNotes: [
                NotebookLinkNote(id: noteID, name: "Assets", path: ""),
                NotebookLinkNote(id: descriptor.id, name: "Map.png", path: "Assets.md",
                                 formerLocations: [.init(name: "Old.png", path: "")], isFile: true)
            ], attachments: store)
        let files = try XCTUnwrap(wrapper.fileWrappers)
        let folder = try XCTUnwrap(files["Assets.md"]?.fileWrappers)
        XCTAssertEqual(folder["Map.png"]?.regularFileContents, bytes)
        let exportedNote = try XCTUnwrap(files.values.first { $0.isRegularFile })
        XCTAssertEqual(exportedNote.regularFileContents,
                       Data("![](Assets.md/Map.png)\n[Map](Assets.md/Map.png)".utf8))
        XCTAssertEqual(try note.text, text)
    }

    func testExportIncludesVerifiedFilesAndSkipsTrash() async throws {
        let replica = try await replica()
        let folder = try directory("trip")
        let bytes = Data([0, 255, 42])
        _ = try file("Map.png", bytes, in: folder)
        _ = try file("Trip.md", Data("![Map](Map.png)".utf8), in: folder)
        _ = try await importFiles([folder], into: replica)
        let notes = try await replica.persistedNoteSnapshots()
        let id = try XCTUnwrap(replica.attachmentDescriptors.first?.id)
        let selected = Set(replica.placements.map { $0.item.id })
        func export(includeAttachments: Bool = true) throws -> [String: FileWrapper] {
            let wrapper = try NotebookMarkdownExport.makeWrapper(
                placements: replica.placements, notes: notes, selectedIDs: selected,
                attachments: includeAttachments ? replica.attachments : nil)
            return try XCTUnwrap(wrapper.fileWrappers?.values.first?.fileWrappers)
        }

        let files = try export()
        XCTAssertEqual(files["Map.png"]?.regularFileContents, bytes)
        XCTAssertEqual(files["Trip.md"]?.regularFileContents, Data("![Map](Map.png)".utf8))
        try Data([1, 2, 3]).write(to: replica.attachments.url(for: id), options: .atomic)
        XCTAssertThrowsError(try export()) {
            XCTAssertEqual($0 as? NotebookAttachmentError, .checksumMismatch)
        }
        try replica.attachments.remove(id)
        XCTAssertThrowsError(try export())
        XCTAssertEqual(try export(includeAttachments: false).keys.sorted(), ["Trip.md"])
        try await replica.setTrashed(id, true)
        XCTAssertNil(try export()["Map.png"])
    }

    func testDiscardedPlanAndLaunchCleanup() async throws {
        let replica = try await replica()
        let scanner = NotebookImportScanner(attachments: replica.attachments)
        let plan = try await scanner.scan(urls: [file("Unused.zip", Data([1, 2, 3]))])
        let id = try XCTUnwrap(plan.entries.first?.attachment?.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replica.attachments.url(for: id).path))
        await scanner.discard(plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: replica.attachments.url(for: id).path))

        // Launch keeps complete files nothing uses, as a notebook that
        // replaced this one may still need them, but clears half copies.
        let kept = try await importFiles([file("Kept.png", Data([9]))], into: replica)
        let unused = try await scanner.scan(urls: [file("Unused.png", Data([8]))])
        let half = replica.attachments.directory.appending(path: ".staging/half")
        try Data([1]).write(to: half)
        let reopened = NotebookReplica(directory: replica.directory)
        try await reopened.load()
        XCTAssertTrue(reopened.isAttachmentStored(try XCTUnwrap(kept.entries.first?.id)))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: reopened.attachments.url(for: try XCTUnwrap(unused.entries.first?.id)).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: half.path))
    }

    func testRefusedImportRemovesItsCopiesButASavedOneKeepsThem() async throws {
        struct Stop: Error {}
        let replica = try await replica()
        let scanner = NotebookImportScanner(attachments: replica.attachments)
        func stored(_ plan: NotebookImportPlan) throws -> Bool {
            FileManager.default.fileExists(atPath: replica.attachments
                .url(for: try XCTUnwrap(plan.entries.first?.id)).path)
        }

        // Saved, then interrupted: resuming needs the copy.
        let saved = try await scanner.scan(urls: [file("Saved.pdf", Data([1]))])
        replica.importFaultInjector = { if $0 == .journalSaved { throw Stop() } }
        do {
            try await replica.importMarkdown(saved)
            XCTFail("Expected interruption")
        } catch is Stop {}
        replica.importFaultInjector = nil
        replica.discardUnsavedImport(saved)
        XCTAssertTrue(try stored(saved))

        // Refused before it was saved, as another import is pending.
        let refused = try await scanner.scan(urls: [file("Refused.pdf", Data([2]))])
        do {
            try await replica.importMarkdown(refused)
            XCTFail("Expected refusal")
        } catch NotebookImportError.pendingImportExists {}
        replica.discardUnsavedImport(refused)
        XCTAssertFalse(try stored(refused))
        XCTAssertTrue(try stored(saved))

        // A finished import's files are in use and stay.
        try await replica.resumePendingImport()
        replica.discardUnsavedImport(saved)
        XCTAssertTrue(try stored(saved))
    }

    func testStoringOverDifferentBytesFails() throws {
        let store = NotebookAttachmentStore(directory: try directory())
        let id = UUID()
        try store.store(file("a", Data("one".utf8)), id: id)
        XCTAssertThrowsError(try store.store(file("b", Data("two".utf8)), id: id))
        let incoming = Data("two".utf8)
        XCTAssertThrowsError(try store.store(
            file("shared", incoming), id: id, expected: content(incoming)))
        XCTAssertEqual(try Data(contentsOf: store.url(for: id)), Data("one".utf8))
        // The same bytes again, as after a retry, are fine.
        XCTAssertNoThrow(try store.store(file("c", Data("one".utf8)), id: id))
    }

    func testPermanentDeletionRemovesTheFile() async throws {
        let replica = try await replica()
        let plan = try await importFiles([file("Old.pdf", Data([1]))], into: replica)
        let id = try XCTUnwrap(plan.entries.first?.id)
        try await replica.setTrashed(id, true)
        XCTAssertTrue(replica.isAttachmentStored(id), "Trash keeps the file")
        try await replica.permanentlyDelete(try replica.deletionSelection())
        XCTAssertFalse(FileManager.default.fileExists(atPath: replica.attachments.url(for: id).path))
        XCTAssertEqual(replica.deletedAttachmentIDs, [id])
    }
}

@MainActor
func assertAttachmentThrows<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line,
    _ handler: (any Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}
