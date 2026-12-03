import Foundation
import XCTest
import TestSupport

@testable import NoteCore

@MainActor
final class NotebookLinkMaintenanceTests: XCTestCase {
    func testImportedCatalogItemsKeepTheirRootScope() throws {
        let catalog = try NotebookCatalogDocument()
        let root = UUID()
        let child = UUID()
        let next = try catalog.forkAddingImportEntries([
            NotebookImportEntry(
                id: root, kind: .folder, name: "Imported", parentID: nil,
                text: nil),
            NotebookImportEntry(
                id: child, kind: .note, name: "Note.md", parentID: root,
                text: "")
        ])
        let items = try next.items()
        XCTAssertEqual(items.first { $0.id == root }?.importRootID, root)
        XCTAssertEqual(items.first { $0.id == child }?.importRootID, root)
        XCTAssertNil(try catalog.items().first?.importRootID)

        try next.move(child, to: nil)
        XCTAssertNil(try next.items().first { $0.id == child }?.importRootID)
    }

    func testTargetMoveRewritesMarkdownPathAndKeepsWikiName() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "# Heading")
        let source = try await replica.createNote(
            name: "Source.md",
            text: "[[Target#Heading]]\n[Target](./Target.md#Heading)")
        let folder = try await replica.createFolder(name: "Folder")
        let request = UUID()

        try await NotebookReplica.$linkUpdateRequest.withValue(request) {
            try await replica.move(target, to: folder)
        }
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        let updated = try XCTUnwrap(corpus.texts[source])
        // A wiki link finds the note by name wherever it is.
        XCTAssertEqual(updated, "[[Target#Heading]]\n[Target](./Folder/Target.md#Heading)")
        for occurrence in NotebookLinkParser.parse(updated) {
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                occurrence, sourceID: source, notes: corpus.notes),
                .resolved(noteID: target, fragment: "Heading"))
        }
        XCTAssertTrue(replica.isUpdatingLinks(for: request))
        XCTAssertEqual(replica.linkUpdate(for: request)?.links, 1)
        XCTAssertEqual(replica.linkUpdate(for: request)?.notes, 1)
    }

    func testUnrelatedRenameLeavesExistingLinkTextUnchanged() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let source = try await replica.createNote(
            name: "Source.md", text: "[[Target]] and [label](./Target.md)")
        let unrelated = try await replica.createNote(name: "Other.md", text: "other")
        let beforeCorpus = try await replica.linkCorpus()
        let before = try XCTUnwrap(beforeCorpus.texts[source])

        try await replica.rename(unrelated, to: "Renamed.md")
        await replica.linkUpdatesFinished()

        let afterCorpus = try await replica.linkCorpus()
        let after = try XCTUnwrap(afterCorpus.texts[source])
        XCTAssertEqual(after, before)
        XCTAssertEqual(target, try XCTUnwrap(afterCorpus.notes.first {
            $0.name == "Target.md"
        }?.id))
    }

    func testSourceEditDuringMoveIsPreserved() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let source = try await replica.createNote(name: "Source.md", text: "[[Target]]")
        let session = try await replica.openNote(source)
        let folder = try await replica.createFolder(name: "Folder")
        replica.catalogWriteSuspension = {
            try session.replaceAll(with: "[[Target]]\nnewer local text")
        }

        try await replica.move(target, to: folder)
        await replica.linkUpdatesFinished()

        XCTAssertEqual(session.text, "[[Target]]\nnewer local text")
        let corpus = try await replica.linkCorpus()
        XCTAssertEqual(corpus.texts[target], "body")
    }

    func testTargetRenameRewritesLinksAndKeepsLabels() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "# Heading")
        let source = try await replica.createNote(
            name: "Source.md",
            text: "[[Target#Heading]]\n[Target](./Target.md#Heading)")

        try await replica.rename(target, to: "Renamed.md")
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        let updated = try XCTUnwrap(corpus.texts[source])
        XCTAssertEqual(updated, "[[Renamed#Heading]]\n[Target](./Renamed.md#Heading)")
        for occurrence in NotebookLinkParser.parse(updated) {
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                occurrence, sourceID: source, notes: corpus.notes),
                .resolved(noteID: target, fragment: "Heading"))
        }
    }

    func testOverlappingRenamesCountTheirOwnLinks() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let alpha = try await replica.createNote(name: "Alpha.md")
        let beta = try await replica.createNote(name: "Beta.md")
        _ = try await replica.createNote(name: "One.md", text: "[[Alpha]] [[Alpha]] [[Beta]]")
        _ = try await replica.createNote(name: "Two.md", text: "[[Alpha]] [[Beta]]")
        let first = UUID(), second = UUID()

        try await NotebookReplica.$linkUpdateRequest.withValue(first) {
            try await replica.rename(alpha, to: "Gamma.md")
        }
        try await NotebookReplica.$linkUpdateRequest.withValue(second) {
            try await replica.rename(beta, to: "Delta.md")
        }
        await replica.linkUpdatesFinished()

        XCTAssertEqual(replica.linkUpdate(for: first)?.links, 3)
        XCTAssertEqual(replica.linkUpdate(for: first)?.notes, 2)
        XCTAssertEqual(replica.linkUpdate(for: second)?.links, 2)
        XCTAssertEqual(replica.linkUpdate(for: second)?.notes, 2)
    }

    /// A check that started before the second rename was saved must not
    /// mark its notes done.
    func testRenameRightAfterAnotherUpdatesOpenNotes() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let alpha = try await replica.createNote(name: "Alpha.md")
        let beta = try await replica.createNote(name: "Beta.md")
        var sessions: [NoteSession] = []
        for index in 0 ..< 8 {
            let id = try await replica.createNote(name: "Note \(index).md", text: "[[Beta]]")
            sessions.append(try await replica.openNote(id))
        }

        try await replica.rename(alpha, to: "Gamma.md")
        try await replica.rename(beta, to: "Delta.md")
        await replica.linkUpdatesFinished()

        for session in sessions { XCTAssertEqual(session.text, "[[Delta]]") }
    }

    func testRenameInFolderKeepsWikiLinkForm() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let folder = try await replica.createFolder(name: "Folder")
        let target = try await replica.createNote(name: "Target.md", parentID: folder)
        let source = try await replica.createNote(
            name: "Source.md", text: "[[Target]]\n[[Folder/Target]]")

        try await replica.rename(target, to: "Renamed.md")
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        XCTAssertEqual(corpus.texts[source], "[[Renamed]]\n[[Folder/Renamed]]")
    }

    func testSourceFolderMoveRewritesOutboundMarkdownPath() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let folder = try await replica.createFolder(name: "Folder")
        let source = try await replica.createNote(
            name: "Source.md", text: "[Target](../Target.md)",
            parentID: folder)

        let newParent = try await replica.createFolder(name: "Archive")
        try await replica.move(folder, to: newParent)
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        let updated = try XCTUnwrap(corpus.texts[source])
        XCTAssertEqual(updated, "[Target](../../Target.md)")
        let link = try XCTUnwrap(NotebookLinkParser.parse(updated).first)
        XCTAssertEqual(
            NotebookLinkResolver.resolveCurrent(link, sourceID: source, notes: corpus.notes),
            .resolved(noteID: target, fragment: nil))
    }

    func testMoveUndoKeepsABareFilename() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let source = try await replica.createNote(name: "Source.md", text: "[it](Target.md)")
        let folder = try await replica.createFolder(name: "Folder")

        let maybeUndo = try await replica.moveItems([target], to: folder)
        let undo = try XCTUnwrap(maybeUndo)
        await replica.linkUpdatesFinished()
        _ = try await replica.undoBrowserChange(undo)
        await replica.linkUpdatesFinished()

        let texts = try await replica.linkCorpus().texts
        XCTAssertEqual(texts[source], "[it](Target.md)")
    }

    func testMoveUndoRestoresOriginalPaths() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let folder = try await replica.createFolder(name: "Folder")
        let target = try await replica.createNote(
            name: "Target.md", text: "body", parentID: folder)
        let source = try await replica.createNote(
            name: "Source.md", text: "[Target](./Folder/Target.md)")
        let archive = try await replica.createFolder(name: "Archive")

        let maybeUndo = try await replica.moveItems([folder], to: archive)
        let undo = try XCTUnwrap(maybeUndo)
        await replica.linkUpdatesFinished()
        let movedCorpus = try await replica.linkCorpus()
        XCTAssertEqual(movedCorpus.texts[source], "[Target](./Archive/Folder/Target.md)")
        XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
            try XCTUnwrap(NotebookLinkParser.parse(movedCorpus.texts[source]!).first),
            sourceID: source, notes: movedCorpus.notes),
            .resolved(noteID: target, fragment: nil))
        _ = try await replica.undoBrowserChange(undo)
        await replica.linkUpdatesFinished()

        let restoredCorpus = try await replica.linkCorpus()
        XCTAssertEqual(restoredCorpus.texts[source], "[Target](./Folder/Target.md)")
        XCTAssertEqual(
            NotebookLinkResolver.resolveCurrent(
                try XCTUnwrap(NotebookLinkParser.parse(restoredCorpus.texts[source]!).first),
                sourceID: source, notes: restoredCorpus.notes),
            .resolved(noteID: target, fragment: nil))
    }

    func testImportedRootPathAndScopeAreExposedBySynchronousLinkNotes() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let importedRoot = UUID()
        let importedNote = UUID()
        try await replica.importMarkdown(NotebookImportPlan(
            id: UUID(),
            entries: [
                NotebookImportEntry(
                    id: importedRoot, kind: .folder, name: "Imported",
                    parentID: nil, text: nil),
                NotebookImportEntry(
                    id: importedNote, kind: .note, name: "Note.md",
                    parentID: importedRoot, text: "body")
            ],
            skippedPaths: []))

        let descriptor = try XCTUnwrap(replica.linkNotes.first { $0.id == importedNote })
        XCTAssertEqual(descriptor.rootID, importedRoot)
        XCTAssertEqual(descriptor.rootPath, "Imported")
        XCTAssertEqual(descriptor.path, "Imported")

        let newNote = try await replica.createNote(
            name: "New.md", text: "new", parentID: importedRoot)
        XCTAssertEqual(replica.linkNotes.first { $0.id == newNote }?.rootID, importedRoot)
        let nested = try await replica.createFolder(name: "Nested", parentID: importedRoot)
        let nestedNote = try await replica.createNote(
            name: "Nested note.md", text: "new", parentID: nested)
        XCTAssertEqual(replica.linkNotes.first { $0.id == nestedNote }?.rootID, importedRoot)
    }

    func testSelectedTopLevelMarkdownFilesCanLinkAcrossOneImportBatch() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let firstID = UUID()
        let secondID = UUID()
        try await replica.importMarkdown(NotebookImportPlan(
            id: UUID(),
            entries: [
                NotebookImportEntry(
                    id: firstID, kind: .note, name: "A.md", parentID: nil,
                    text: "[[B]]"),
                NotebookImportEntry(
                    id: secondID, kind: .note, name: "B.md", parentID: nil,
                    text: "target")
            ],
            skippedPaths: []))

        let corpus = try await replica.linkCorpus()
        XCTAssertNil(corpus.notes.first { $0.id == firstID }?.rootID)
        XCTAssertNil(corpus.notes.first { $0.id == secondID }?.rootID)
        let link = try XCTUnwrap(NotebookLinkParser.parse(corpus.texts[firstID]!).first)
        XCTAssertEqual(
            NotebookLinkResolver.resolve(link, sourceID: firstID, notes: corpus.notes),
            .resolved(noteID: secondID, fragment: nil))
    }

    func testUnavailableBodyIsNotPresentedAsEmptyAndNameCollisionsUseMaterializedNames() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let unavailable = try await replica.createNote(name: "Lost.md", text: "body")
        try FileManager.default.removeItem(at: replica.noteStorage(unavailable).currentURL)
        let firstCollision = try await replica.createNote(name: "Same.md", text: "one")
        let secondCollision = try await replica.createNote(name: "Same.md", text: "two")
        let source = try await replica.createNote(name: "Source.md", text: "")

        let corpus = try await replica.linkCorpus()
        XCTAssertNil(corpus.texts[unavailable])
        XCTAssertTrue(corpus.unavailableIDs.contains(unavailable))
        try await replica.rename(unavailable, to: "Renamed lost.md")
        let collisionNames = replica.linkNotes.filter {
            $0.id == firstCollision || $0.id == secondCollision
        }.map(\.name)
        XCTAssertEqual(Set(collisionNames).count, 2)
        let sourceNote = try XCTUnwrap(replica.linkNotes.first { $0.id == source })
        let targetNote = try XCTUnwrap(replica.linkNotes.first {
            ($0.id == firstCollision || $0.id == secondCollision) && $0.name != "Same.md"
        })
        let destination = try XCTUnwrap(NotebookLinkDestination.make(
            target: targetNote, source: sourceNote, kind: .markdown))
        let candidate = try XCTUnwrap(NotebookLinkParser.parse("[x](\(destination))").first)
        XCTAssertEqual(
            NotebookLinkResolver.resolve(
                candidate, sourceID: source, notes: replica.linkNotes),
            .resolved(noteID: targetNote.id, fragment: nil))
        XCTAssertNotEqual(firstCollision, secondCollision)
    }

    func testOpenNoteGetsRewrittenLinkThroughItsSession() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let source = try await replica.createNote(name: "Source.md", text: "See [it](./Target.md).")
        let session = try await replica.openNote(source)

        try await replica.rename(target, to: "Renamed.md")
        await replica.linkUpdatesFinished()

        XCTAssertEqual(session.text, "See [it](./Renamed.md).")
        // Saved by the time upkeep counts it as done.
        let saved = try NoteDocument(serializedData: Data(
            contentsOf: replica.noteStorage(source).currentURL))
        XCTAssertEqual(try saved.text, "See [it](./Renamed.md).")
    }

    func testRewriteKeepsModificationDate() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let document = try NoteDocument(
            text: "[a](./Old.md) and [[Old]]",
            metadata: NoteMetadata(createdAt: date, modifiedAt: date))
        let target = UUID()
        let text = try document.text
        XCTAssertTrue(try document.applyLinkRewrites([
            NotebookLinkRewrite(range: NSRange(location: 4, length: 8),
                                destination: "./New.md", targetID: target),
            NotebookLinkRewrite(range: NSRange(location: 20, length: 3),
                                destination: "New", targetID: target)
        ], expectedText: text))
        XCTAssertEqual(try document.text, "[a](./New.md) and [[New]]")
        XCTAssertEqual(try document.metadata.modifiedAt, date)
        XCTAssertFalse(try document.applyLinkRewrites([
            NotebookLinkRewrite(range: NSRange(location: 4, length: 8),
                                destination: "./Other.md", targetID: target)
        ], expectedText: text), "Ranges refer to the text they were made for")
    }

    /// Two devices rewrite the same links while offline, in every order a
    /// merge can put them, then each repairs on its own.
    /// Two devices rewrite the same links offline, then merge. `names` are
    /// what each wrote, the second one later. Returns the repaired text,
    /// after checking both devices got the same.
    private func mergeConcurrentRewrites(
        of originalText: String, source: UUID, target: UUID, names: (String, String)
    ) throws -> String {
        let original = try NoteDocument(noteID: source, text: originalText)
        let first = try original.fork(), second = try original.fork()
        let start = Date()
        for (document, name, offset) in [(first, names.0, 0.0), (second, names.1, 1.0)] {
            let text = try document.text
            let links = NotebookLinkParser.parse(text)
            XCTAssertTrue(try document.applyLinkRewrites([
                NotebookLinkRewrite(link: links[0],
                                    destination: name, targetID: target),
                NotebookLinkRewrite(link: links[1],
                                    destination: "./\(name).md#Plan", targetID: target),
                NotebookLinkRewrite(link: links[2],
                                    destination: "\(name)#Plan", targetID: target)
            ], expectedText: text, recording: true, at: start + offset))
        }
        let firstMerged = try first.fork(), secondMerged = try second.fork()
        try firstMerged.merge(second)
        try secondMerged.merge(first)
        XCTAssertEqual(try firstMerged.text, try secondMerged.text)
        for document in [firstMerged, secondMerged] {
            let text = try document.text
            let repairs = try document.mergedLinkRewriteRepairs(in: text)
            XCTAssertFalse(repairs.isEmpty, text)
            XCTAssertTrue(try document.applyLinkRewrites(repairs.map {
                NotebookLinkRewrite(range: $0, destination: "", targetID: source)
            }, expectedText: text))
        }
        try firstMerged.merge(secondMerged)
        let repaired = try firstMerged.text
        XCTAssertEqual(repaired, try secondMerged.text)
        XCTAssertTrue(try firstMerged.mergedLinkRewriteRepairs(in: repaired).isEmpty)
        return repaired
    }

    func testConcurrentRewritesOfOneLinkKeepTheLatestOnEveryDevice() throws {
        let original = "[[Old]] and [it](./Old.md#Plan) and [[Old#Plan|it]]"
        for _ in 0 ..< 8 {
            XCTAssertEqual(try mergeConcurrentRewrites(
                of: original, source: UUID(), target: UUID(), names: ("First", "Second")),
                "[[Second]] and [it](./Second.md#Plan) and [[Second#Plan|it]]")
        }
    }

    func testConcurrentIdenticalRewritesKeepOneCopy() throws {
        XCTAssertEqual(try mergeConcurrentRewrites(
            of: "[[Old]] and [it](./Old.md#Plan) and [[Old#Plan|it]]",
            source: UUID(), target: UUID(), names: ("New", "New")),
            "[[New]] and [it](./New.md#Plan) and [[New#Plan|it]]")
    }

    func testRepairIgnoresUserTextThatMatchesRewrites() throws {
        let source = UUID(), target = UUID()
        let document = try NoteDocument(noteID: source, text: "[[Old]] [[Old]] [[NewNew]]")
        let text = try document.text
        let links = NotebookLinkParser.parse(text)
        XCTAssertTrue(try document.applyLinkRewrites(links.prefix(2).map {
            NotebookLinkRewrite(link: $0, destination: "New", targetID: target)
        }, expectedText: text, recording: true))
        let rewritten = try document.text
        XCTAssertEqual(rewritten, "[[New]] [[New]] [[NewNew]]")
        XCTAssertEqual(document.linkRewriteRecords.count, 2)
        XCTAssertTrue(try document.mergedLinkRewriteRepairs(in: rewritten).isEmpty)
    }

    /// Each pair of devices repairs what it has seen; together they still
    /// keep the highest-ranked rewrite.
    func testThreeDevicesRepairingInPairsKeepTheHighestRewrite() throws {
        let source = UUID(), target = UUID()
        for _ in 0 ..< 8 {
            let original = try NoteDocument(noteID: source, text: "[[Old]]")
            let devices = try (0 ..< 3).map { _ in try original.fork() }
            let start = Date()
            for (document, (name, offset)) in zip(devices, [("X", 3.0), ("Y", 2.0), ("X", 1.0)]) {
                let text = try document.text
                XCTAssertTrue(try document.applyLinkRewrites([NotebookLinkRewrite(
                    link: NotebookLinkParser.parse(text)[0],
                    destination: name, targetID: target)],
                    expectedText: text, recording: true, at: start + offset))
            }
            var repaired: [NoteDocument] = []
            for (a, b) in [(0, 1), (1, 2), (0, 2)] {
                let pair = try devices[a].fork()
                try pair.merge(devices[b])
                let text = try pair.text
                let repairs = try pair.mergedLinkRewriteRepairs(in: text)
                _ = try pair.applyLinkRewrites(repairs.map {
                    NotebookLinkRewrite(range: $0, destination: "", targetID: source)
                }, expectedText: text)
                repaired.append(pair)
            }
            let all = repaired[0]
            try all.merge(repaired[1])
            try all.merge(repaired[2])
            var text = try all.text
            let repairs = try all.mergedLinkRewriteRepairs(in: text)
            _ = try all.applyLinkRewrites(repairs.map {
                NotebookLinkRewrite(range: $0, destination: "", targetID: source)
            }, expectedText: text)
            text = try all.text
            XCTAssertEqual(text, "[[X]]")
            XCTAssertEqual(all.linkRewriteRecords.map(\.at), [start + 3])
        }
    }

    /// Two rewritten links the user joined by hand are one new link, not a
    /// merge.
    func testRepairIgnoresRewritesTheUserJoined() throws {
        let document = try NoteDocument(noteID: UUID(), text: "[[Old]][[Old]]")
        let text = try document.text
        XCTAssertTrue(try document.applyLinkRewrites(NotebookLinkParser.parse(text).map {
            NotebookLinkRewrite(link: $0, destination: "New", targetID: UUID())
        }, expectedText: text, recording: true))
        try document.replaceUTF16(range: NSRange(location: 5, length: 4), with: "")
        let joined = try document.text
        XCTAssertEqual(joined, "[[NewNew]]")
        XCTAssertTrue(try document.mergedLinkRewriteRepairs(in: joined).isEmpty)
    }

    /// A rewrite the user changed since isn't upkeep's text any more.
    func testRepairIgnoresARewriteTheUserEdited() throws {
        let source = UUID(), target = UUID()
        let original = try NoteDocument(noteID: source, text: "[[Old]]")
        let first = try original.fork(), second = try original.fork()
        for (document, name) in [(first, "TeamK"), (second, "Other")] {
            let text = try document.text
            XCTAssertTrue(try document.applyLinkRewrites([NotebookLinkRewrite(
                link: NotebookLinkParser.parse(text)[0],
                destination: name, targetID: target)], expectedText: text, recording: true))
        }
        // The last letter of TeamK, deleted and typed again by the user.
        try first.replaceUTF16(range: NSRange(location: 6, length: 1), with: "")
        try first.replaceUTF16(range: NSRange(location: 6, length: 0), with: "K")
        XCTAssertEqual(try first.text, "[[TeamK]]")
        try first.merge(second)
        let merged = try first.text
        XCTAssertTrue(try first.mergedLinkRewriteRepairs(in: merged).isEmpty, merged)
    }

    /// A rewrite whose link is broken for a while keeps its record.
    func testRecordSurvivesWhileItsLinkIsBroken() throws {
        let source = UUID(), target = UUID(), other = UUID()
        let original = try NoteDocument(noteID: source, text: "[[Old]] [[X]]")
        let first = try original.fork(), second = try original.fork()
        let start = Date()
        var text = try first.text
        XCTAssertTrue(try first.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0],
            destination: "First", targetID: target)],
            expectedText: text, recording: true, at: start))
        try first.replaceUTF16(range: NSRange(location: 0, length: 2), with: "")
        text = try first.text
        XCTAssertTrue(try first.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0],
            destination: "Y", targetID: other)], expectedText: text, recording: true))
        try first.replaceUTF16(range: NSRange(location: 0, length: 0), with: "[[")
        text = try second.text
        XCTAssertTrue(try second.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0],
            destination: "Second", targetID: target)],
            expectedText: text, recording: true, at: start + 1))
        try first.merge(second)
        text = try first.text
        XCTAssertTrue(["[[FirstSecond]] [[Y]]", "[[SecondFirst]] [[Y]]"].contains(text), text)
        let repairs = try first.mergedLinkRewriteRepairs(in: text)
        XCTAssertTrue(try first.applyLinkRewrites(repairs.map {
            NotebookLinkRewrite(range: $0, destination: "", targetID: source)
        }, expectedText: text))
        XCTAssertEqual(try first.text, "[[Second]] [[Y]]")
    }

    func testMoveAfterAFinishedRenameCountsItsLinks() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Old.md")
        let source = try await replica.createNote(name: "Source.md", text: "[x](./Old.md)")
        let folder = try await replica.createFolder(name: "Folder")
        try await replica.rename(target, to: "New.md")
        await replica.linkUpdatesFinished()
        let request = UUID()

        try await NotebookReplica.$linkUpdateRequest.withValue(request) {
            try await replica.move(source, to: folder)
        }
        await replica.linkUpdatesFinished()

        let texts = try await replica.linkCorpus().texts
        XCTAssertEqual(texts[source], "[x](../New.md)")
        XCTAssertEqual(replica.linkUpdate(for: request)?.links, 1)
    }

    /// A name that would change how the note's other text reads keeps the
    /// old link, which still opens the note in the app.
    func testRenameToAnUnsafeNameKeepsTheLink() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Old.md")
        _ = try await replica.createNote(name: "Other.md")
        let text = "[[Old]] and [[Other]]"
        let source = try await replica.createNote(name: "Source.md", text: text)

        try await replica.rename(target, to: "Run<!--.md")
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        XCTAssertEqual(corpus.texts[source], text)
        XCTAssertEqual(NotebookLinkResolver.resolve(
            NotebookLinkParser.parse(text)[0], sourceID: source, notes: corpus.notes),
            .resolved(noteID: target, fragment: nil))
    }

    /// A space typed next to the destination on one device doesn't stop
    /// the merge from being repaired.
    func testRepairWorksWithASpaceAddedBesideTheDestination() throws {
        let source = UUID(), target = UUID()
        let original = try NoteDocument(noteID: source, text: "[x](./Old.md)")
        let first = try original.fork(), second = try original.fork()
        let start = Date()
        var text = try first.text
        XCTAssertTrue(try first.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0], destination: "./First.md", targetID: target)],
            expectedText: text, recording: true, at: start))
        try second.replaceUTF16(range: NSRange(location: 4, length: 0), with: " ")
        text = try second.text
        XCTAssertTrue(try second.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0], destination: "./Second.md", targetID: target)],
            expectedText: text, recording: true, at: start + 1))
        try first.merge(second)
        text = try first.text
        let repairs = try first.mergedLinkRewriteRepairs(in: text)
        XCTAssertTrue(try first.applyLinkRewrites(repairs.map {
            NotebookLinkRewrite(range: $0, destination: "", targetID: source)
        }, expectedText: text), text)
        XCTAssertEqual(try first.text, "[x]( ./Second.md)")
    }

    /// Each new name is fine alone, but two backticks together would make
    /// a code span; one link keeps its old destination.
    func testRewritesAreCheckedTogether() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Old.md")
        let source = try await replica.createNote(name: "Source.md", text: "[[Old]] and [[Old]]")

        try await replica.rename(target, to: "Tick`.md")
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        let links = NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source]))
        XCTAssertEqual(links.count, 2)
        for link in links {
            XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source, notes: corpus.notes),
                           .resolved(noteID: target, fragment: nil))
        }
    }

    /// Rewriting a link again replaces its earlier record, so only rewrites
    /// from different devices can be repaired against each other.
    func testRewritingALinkAgainReplacesItsRecord() throws {
        let document = try NoteDocument(noteID: UUID(), text: "[[Old]]")
        let target = UUID()
        var text = try document.text
        XCTAssertTrue(try document.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0], destination: "Prior", targetID: target)],
            expectedText: text, recording: true))
        // The user turns the written name into a label.
        try document.replaceUTF16(range: NSRange(location: 2, length: 0), with: "Alpha|")
        text = try document.text
        XCTAssertEqual(text, "[[Alpha|Prior]]")
        XCTAssertTrue(try document.applyLinkRewrites([NotebookLinkRewrite(
            link: NotebookLinkParser.parse(text)[0], destination: "Current", targetID: target)],
            expectedText: text, recording: true))
        XCTAssertEqual(document.linkRewriteRecords.map(\.to), ["Current"])
        try document.replaceUTF16(range: NSRange(location: 9, length: 1), with: " ")
        text = try document.text
        XCTAssertEqual(text, "[[Current Prior]]")
        XCTAssertTrue(try document.mergedLinkRewriteRepairs(in: text).isEmpty)
    }

    func testRepairLeavesTextUpkeepDidNotWriteAlone() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        _ = try await replica.createNote(name: "A.md", text: "# PlanA#Plan\n# Plan")
        _ = try await replica.createNote(name: "AA.md")
        let text = "[[A#PlanA#Plan]] [[AAA]] [[AA]] [x](./AA.md) [[Missing]]"
        let source = try await replica.createNote(name: "Source.md", text: text)
        let other = try await replica.createNote(name: "Other.md")

        try await replica.rename(other, to: "Renamed.md")
        await replica.linkUpdatesFinished()

        let texts = try await replica.linkCorpus().texts
        XCTAssertEqual(texts[source], text)
    }

    func testRewriteWaitsForANoteWhoseTextHasNotArrived() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "body")
        let source = try await first.createNote(name: "Source.md", text: "[it](./Target.md)")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()
        let sourceRecords = try await first.records().filter {
            $0.kind != .catalog && $0.snapshot.noteID == source
        }
        // The second device has the catalog but not yet the source's text.
        try FileManager.default.removeItem(at: second.noteStorage(source).currentURL)

        try await second.rename(target, to: "Renamed.md")
        await second.linkUpdatesFinished()
        let before = try await second.linkCorpus()
        XCTAssertTrue(before.unavailableIDs.contains(source))

        for record in sourceRecords { try await second.apply(record) }
        await second.linkUpdatesFinished()
        let after = try await second.linkCorpus()
        XCTAssertEqual(after.texts[source], "[it](./Renamed.md)")
    }

    func testRelaunchFinishesLinkUpkeep() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Target.md", text: "body")
        let source = try await replica.createNote(name: "Source.md", text: "[[Target]]")
        // Saved, then the app ends before the upkeep runs.
        replica.linkLocationFaultInjector = {
            if $0 == .catalogSaved { throw CancellationError() }
        }
        do {
            try await replica.rename(target, to: "Renamed.md")
            XCTFail("The injected stop must interrupt rename")
        } catch is CancellationError {}

        let reopened = NotebookReplica(directory: root)
        try await reopened.load()
        await reopened.linkUpdatesFinished()
        let corpus = try await reopened.linkCorpus()
        XCTAssertEqual(corpus.texts[source], "[[Renamed]]")
    }
}

extension NotebookLinkRewrite {
    /// A rewrite of `link`'s destination, as link upkeep makes it.
    init(link: NotebookLinkOccurrence, destination: String, targetID: UUID) {
        self.init(range: link.destinationRange, destination: destination,
                  targetID: targetID, linkLocation: link.range.location)
    }
}
