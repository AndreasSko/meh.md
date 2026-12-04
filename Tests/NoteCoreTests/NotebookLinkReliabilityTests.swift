import Foundation
import XCTest
import TestSupport

@testable import NoteCore

@MainActor
final class NotebookLinkReliabilityTests: XCTestCase {
    /// Syncs the devices both ways until link upkeep has nothing left to do.
    private func settle(_ replicas: [NotebookReplica]) async throws {
        for _ in 0 ..< 4 {
            var records: [[SyncRecord]] = []
            for replica in replicas {
                await replica.linkUpdatesFinished()
                try await replica.flushOpenNotes()
                records.append(try await replica.records())
            }
            // Link upkeep runs while records arrive, as in a real sync.
            for (index, replica) in replicas.enumerated() {
                for (other, received) in records.enumerated() where other != index {
                    for record in received { try await replica.apply(record) }
                }
            }
        }
        for replica in replicas { await replica.linkUpdatesFinished() }
    }

    func testConcurrentOfflineRenamesConvergeOnTheWinningName() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "target")
        let literal = "[[Target]]\n[Target](./Target.md)"
        let source = try await first.createNote(name: "Source.md", text: literal)
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()

        try await first.rename(target, to: "First.md")
        try await second.rename(target, to: "Second.md")
        await first.linkUpdatesFinished()
        await second.linkUpdatesFinished()
        // Both devices replaced the same text. Merged, both replacements
        // would sit side by side; link upkeep must remove one of them.
        try await settle([first, second])

        let firstCorpus = try await first.linkCorpus()
        let secondCorpus = try await second.linkCorpus()
        let winner = try XCTUnwrap(firstCorpus.notes.first { $0.id == target }?.name)
        let name = (winner as NSString).deletingPathExtension
        XCTAssertEqual(firstCorpus.texts[source], "[[\(name)]]\n[Target](./\(winner))")
        XCTAssertEqual(secondCorpus.texts[source], firstCorpus.texts[source])
        for corpus in [firstCorpus, secondCorpus] {
            for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source])) {
                XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                    link, sourceID: source, notes: corpus.notes),
                    .resolved(noteID: target, fragment: nil))
            }
        }
    }

    /// A rename and move here, then a rename elsewhere: this device keeps
    /// the move, but the other device's name isn't its to update.
    func testChargeKeepsOnlyThePartsThisDeviceStillChanged() throws {
        let charge = NotebookLinkCharge(
            location: NotebookLinkLocation(name: "First.md", path: "Folder"),
            renamed: true, moved: true)
        let renamed = try XCTUnwrap(charge.kept(
            at: NotebookLinkLocation(name: "Second.md", path: "Folder")))
        XCTAssertFalse(renamed.renamed)
        XCTAssertTrue(renamed.moved)
        XCTAssertNil(renamed.kept(at: NotebookLinkLocation(name: "Second.md", path: "")))

        let moved = try XCTUnwrap(charge.kept(
            at: NotebookLinkLocation(name: "First.md", path: "")))
        XCTAssertTrue(moved.renamed)
        XCTAssertFalse(moved.moved)
    }

    /// A device that gets both rewritten bodies before either catalog
    /// still ends up with one working link.
    func testThirdDeviceRepairsMergedRewritesBeforeCatalogsArrive() async throws {
        let root = temporaryDirectory()
        let urls = ["first", "second", "third"].map { root.appending(path: $0) }
        let first = NotebookReplica(directory: urls[0])
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "target")
        let source = try await first.createNote(
            name: "Source.md", text: "[[Target]]\n[Target](./Target.md)")
        try FileManager.default.copyItem(at: urls[0], to: urls[1])
        try FileManager.default.copyItem(at: urls[0], to: urls[2])
        let second = NotebookReplica(directory: urls[1])
        let third = NotebookReplica(directory: urls[2])
        try await second.load()
        try await third.load()

        // Concurrent in the catalog, but First's rewrite is the earlier one.
        try await first.rename(target, to: "First.md")
        await first.linkUpdatesFinished()
        try await second.rename(target, to: "Second.md")
        await second.linkUpdatesFinished()
        let records = try await first.records() + second.records()
        for record in records where record.kind == .note { try await third.apply(record) }
        await third.linkUpdatesFinished()
        // The later rename wins the link, whatever the catalog says.
        let texts = try await third.linkCorpus().texts
        XCTAssertEqual(texts[source], "[[Second]]\n[Target](./Second.md)")

        for record in records where record.kind != .note { try await third.apply(record) }
        await third.linkUpdatesFinished()
        let corpus = try await third.linkCorpus()
        for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source])) {
            XCTAssertEqual(NotebookLinkResolver.resolve(
                link, sourceID: source, notes: corpus.notes),
                .resolved(noteID: target, fragment: nil))
        }
    }

    /// The source itself is new to the third device: its text arrives
    /// before any catalog lists it.
    func testThirdDeviceRepairsANoteItGetsBeforeItsCatalog() async throws {
        let root = temporaryDirectory()
        let urls = ["first", "second", "third"].map { root.appending(path: $0) }
        let first = NotebookReplica(directory: urls[0])
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "target")
        try FileManager.default.copyItem(at: urls[0], to: urls[2])
        let source = try await first.createNote(name: "Source.md", text: "[[Target]]")
        try FileManager.default.copyItem(at: urls[0], to: urls[1])
        let second = NotebookReplica(directory: urls[1])
        let third = NotebookReplica(directory: urls[2])
        try await second.load()
        try await third.load()

        // Concurrent in the catalog, but First's rewrite is the earlier one.
        try await first.rename(target, to: "First.md")
        await first.linkUpdatesFinished()
        try await second.rename(target, to: "Second.md")
        await second.linkUpdatesFinished()
        let records = try await first.records() + second.records()
        for record in records where record.kind == .note { try await third.apply(record) }
        await third.linkUpdatesFinished()
        for record in records where record.kind != .note { try await third.apply(record) }
        await third.linkUpdatesFinished()

        let texts = try await third.linkCorpus().texts
        XCTAssertEqual(texts[source], "[[Second]]")
    }

    /// A rename that fails to save doesn't end this device's charge of the
    /// rename before it.
    func testFailedRenameKeepsEarlierUpkeep() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Old.md")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()

        try await first.rename(target, to: "New.md")
        await first.linkUpdatesFinished()
        first.linkLocationFaultInjector = {
            if $0 == .beforeCatalogSave { throw SimulatedCrash.interrupted }
        }
        do {
            try await first.rename(target, to: "Newer.md")
            XCTFail("The injected failure must stop the rename")
        } catch SimulatedCrash.interrupted {}
        first.linkLocationFaultInjector = nil
        _ = try await first.createNote(name: "Unrelated.md")
        let offline = try await second.createNote(name: "Offline.md", text: "[[Old]]")
        for record in try await second.records() { try await first.apply(record) }
        await first.linkUpdatesFinished()

        let texts = try await first.linkCorpus().texts
        XCTAssertEqual(texts[offline], "[[New]]")
    }

    /// The device that repaired a merge kept the name that lost the rename;
    /// the device in charge rewrites it once it learns that name. Each
    /// device takes each role once, as the catalog decides which name wins.
    func testLosingNameKeptByARepairIsRewritten() async throws {
        for swapped in [false, true] {
            let root = temporaryDirectory()
            let urls = ["a", "b", "c"].map { root.appending(path: $0) }
            let original = NotebookReplica(directory: urls[0])
            try await original.createLocalNotebook()
            let target = try await original.createNote(name: "Old.md")
            let source = try await original.createNote(name: "Source.md", text: "[[Old]]")
            try FileManager.default.copyItem(at: urls[0], to: urls[1])
            try FileManager.default.copyItem(at: urls[0], to: urls[2])
            let other = NotebookReplica(directory: urls[1])
            let third = NotebookReplica(directory: urls[2])
            try await other.load()
            try await third.load()
            let (device, peer) = swapped ? (other, original) : (original, other)

            try await device.rename(target, to: "First.md")
            try await peer.rename(target, to: "Second.md")
            await device.linkUpdatesFinished()
            await peer.linkUpdatesFinished()
            let deviceRecords = try await device.records()
            let peerRecords = try await peer.records()
            for record in deviceRecords + peerRecords where record.kind == .note {
                try await third.apply(record)
            }
            await third.linkUpdatesFinished()
            for record in try await third.records() where record.kind == .note {
                try await device.apply(record)
            }
            await device.linkUpdatesFinished()
            for record in peerRecords where record.kind != .note { try await device.apply(record) }
            await device.linkUpdatesFinished()

            let corpus = try await device.linkCorpus()
            let text = try XCTUnwrap(corpus.texts[source])
            let link = try XCTUnwrap(NotebookLinkParser.parse(text).first)
            let name = try XCTUnwrap(corpus.notes.first { $0.id == target }?.name)
            XCTAssertEqual(link.destination, (name as NSString).deletingPathExtension, text)
        }
    }

    /// A rename on one device and a move on the other merge into a place
    /// neither chose; links still end up pointing there.
    func testConcurrentRenameAndMoveUpdateLinksToTheMergedPlace() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Old.md")
        let folder = try await first.createFolder(name: "Folder")
        let source = try await first.createNote(name: "Source.md", text: "[x](./Old.md)")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()

        try await first.rename(target, to: "New.md")
        try await second.move(target, to: folder)
        try await settle([first, second])

        for replica in [first, second] {
            let texts = try await replica.linkCorpus().texts
            XCTAssertEqual(texts[source], "[x](./Folder/New.md)")
        }
    }

    /// A device that renamed a note stops rewriting its links once another
    /// device renames it again.
    func testLaterRenameElsewhereTakesOverUpkeep() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Old.md")
        let source = try await first.createNote(name: "Source.md", text: "[[Old]]")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()

        try await first.rename(target, to: "Prior.md")
        try await settle([first, second])
        try await second.rename(target, to: "Current.md")
        await second.linkUpdatesFinished()
        let records = try await second.records()
        for record in records where record.kind != .note { try await first.apply(record) }
        await first.linkUpdatesFinished()
        let beforeBodies = try await first.linkCorpus().texts
        XCTAssertEqual(beforeBodies[source], "[[Prior]]", "Only the renaming device rewrites")

        try await settle([first, second])
        for replica in [first, second] {
            let texts = try await replica.linkCorpus().texts
            XCTAssertEqual(texts[source], "[[Current]]")
        }
    }

    /// Upkeep queued while a received catalog is being saved still writes
    /// notes that aren't open.
    func testRemoteSourceMoveRewritesClosedNoteOfRenamedTarget() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let folder = try await first.createFolder(name: "Folder")
        _ = try await first.createNote(name: "Target.md", text: "target")
        let source = try await first.createNote(
            name: "Source.md", text: "[t](../Target.md)", parentID: folder)
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()
        let target = try XCTUnwrap(first.linkNotes.first { $0.name == "Target.md" }?.id)

        try await first.rename(target, to: "Renamed.md")
        await first.linkUpdatesFinished()
        try await second.move(source, to: nil)
        for record in try await second.records() where record.kind != .note {
            try await first.apply(record)
        }
        await first.linkUpdatesFinished()

        let texts = try await first.linkCorpus().texts
        XCTAssertEqual(texts[source], "[t](./Renamed.md)")
    }

    private enum SimulatedCrash: Error { case interrupted }

    func testInterruptedCatalogSavePublishesStructureAndHistoryTogether() async throws {
        for stage in [NotebookLinkLocationStage.beforeCatalogSave, .catalogSaved] {
            let root = temporaryDirectory()
            let replica = NotebookReplica(directory: root)
            try await replica.createLocalNotebook()
            let target = try await replica.createNote(name: "Target.md", text: "target")
            let literal = "[[Target#Heading]]\n[Target](./Target.md#Heading)"
            let source = try await replica.createNote(name: "Source.md", text: literal)
            let originalBody = try Data(contentsOf: replica.noteStorage(source).currentURL)
            replica.linkLocationFaultInjector = {
                if $0 == stage { throw SimulatedCrash.interrupted }
            }
            do {
                try await replica.rename(target, to: "Renamed.md")
                XCTFail("The injected crash must interrupt rename")
            } catch SimulatedCrash.interrupted {}
            XCTAssertEqual(try Data(contentsOf: replica.noteStorage(source).currentURL),
                           originalBody, "Note bodies change only after the catalog")

            let reopened = NotebookReplica(directory: root)
            try await reopened.load()
            await reopened.linkUpdatesFinished()
            let corpus = try await reopened.linkCorpus()
            let descriptor = try XCTUnwrap(corpus.notes.first { $0.id == target })
            XCTAssertEqual(descriptor.name,
                           stage == .beforeCatalogSave ? "Target.md" : "Renamed.md")
            XCTAssertEqual(descriptor.formerLocations.isEmpty, stage == .beforeCatalogSave)
            let text = try XCTUnwrap(corpus.texts[source])
            if stage == .beforeCatalogSave {
                XCTAssertEqual(try Data(contentsOf: reopened.noteStorage(source).currentURL),
                               originalBody, "A failed rename must not touch note bodies")
            } else {
                XCTAssertEqual(text, "[[Renamed#Heading]]\n[Target](./Renamed.md#Heading)")
            }
            for link in NotebookLinkParser.parse(text) {
                XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                    link, sourceID: source, notes: corpus.notes),
                    .resolved(noteID: target, fragment: "Heading"))
            }
        }
    }

    func testRemoteRenameRewritesOfflineNewLinksAndKeepsRemoteText() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first")
        let secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "# Heading")
        let source = try await first.createNote(name: "Source.md", text: "[[Target]]")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()

        try await first.rename(target, to: "Renamed.md")
        let offline = try await second.createNote(
            name: "Offline.md", text: "[old path](./Target.md#Heading)")
        let edited = try await second.openNote(source)
        let userText = "[[Target]]\nRemote prose with an emoji 🌲 and [renamed label](./Target.md)"
        try edited.replaceAll(with: userText)
        try await edited.flush()
        try await settle([first, second])

        let firstCorpus = try await first.linkCorpus()
        for replica in [first, second] {
            let corpus = try await replica.linkCorpus()
            XCTAssertEqual(corpus.texts[source], firstCorpus.texts[source])
            XCTAssertTrue(try XCTUnwrap(corpus.texts[source])
                .contains("Remote prose with an emoji 🌲 and [renamed label]"))
            // Written on the device that didn't rename; the renaming device
            // rewrites it once it arrives.
            XCTAssertEqual(corpus.texts[offline], "[old path](./Renamed.md#Heading)")
            for sourceID in [source, offline] {
                for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[sourceID])) {
                    XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                        link, sourceID: sourceID, notes: corpus.notes),
                        .resolved(noteID: target,
                                  fragment: sourceID == offline ? "Heading" : nil))
                }
            }
            XCTAssertEqual(NotebookLinkIndex(texts: corpus.texts, notes: corpus.notes)
                .backlinks(to: target).count, 3)
        }
    }

    func testLinksFollowRenamedNoteWhenItsOldPathIsReused() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let original = try await replica.createNote(name: "Target.md", text: "old target")
        let source = try await replica.createNote(
            name: "Source.md", text: "[[Target]]\n[old](./Target.md)")
        try await replica.rename(original, to: "Renamed.md")
        await replica.linkUpdatesFinished()
        _ = try await replica.createNote(name: "Target.md", text: "new target")
        let corpus = try await replica.linkCorpus()
        XCTAssertEqual(corpus.texts[source], "[[Renamed]]\n[old](./Renamed.md)")
        for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source])) {
            XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source,
                                                       notes: corpus.notes),
                           .resolved(noteID: original, fragment: nil))
        }
    }

    func testReusedTargetPathProducesChooserForLinksWrittenElsewhere() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let original = try await replica.createNote(name: "Target.md", text: "old target")
        try await replica.rename(original, to: "Renamed.md")
        await replica.linkUpdatesFinished()
        let replacement = try await replica.createNote(name: "Target.md", text: "new target")
        // As if from a device that never saw the rename.
        let source = try await replica.createNote(
            name: "Source.md", text: "[[Target]]\n[old](./Target.md)")
        let corpus = try await replica.linkCorpus()
        for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source])) {
            XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source,
                                                       notes: corpus.notes),
                           .ambiguous([original, replacement].sorted {
                               $0.uuidString < $1.uuidString
                           }))
        }
        let index = NotebookLinkIndex(texts: corpus.texts, notes: corpus.notes)
        XCTAssertTrue(index.backlinks(to: original).isEmpty)
        XCTAssertTrue(index.backlinks(to: replacement).isEmpty)
    }

    func testMovingSourceAcrossImportedRootsDoesNotChooseSameNameTarget() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let firstRoot = UUID(), secondRoot = UUID()
        let firstTarget = UUID(), secondTarget = UUID(), source = UUID()
        try await replica.importMarkdown(NotebookImportPlan(id: UUID(), entries: [
            NotebookImportEntry(id: firstRoot, kind: .folder, name: "First", parentID: nil, text: nil),
            NotebookImportEntry(id: secondRoot, kind: .folder, name: "Second", parentID: nil, text: nil),
            NotebookImportEntry(id: firstTarget, kind: .note, name: "Target.md", parentID: firstRoot, text: "first target"),
            NotebookImportEntry(id: secondTarget, kind: .note, name: "Target.md", parentID: secondRoot, text: "second target"),
            NotebookImportEntry(id: source, kind: .note, name: "Source.md", parentID: firstRoot, text: "[[Target]]\n[old](./Target.md)")
        ], skippedPaths: []))
        let before = try await replica.linkCorpus()
        for link in NotebookLinkParser.parse(try XCTUnwrap(before.texts[source])) {
            XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source, notes: before.notes),
                           .resolved(noteID: firstTarget, fragment: nil))
        }

        try await replica.move(source, to: secondRoot)
        await replica.linkUpdatesFinished()

        let corpus = try await replica.linkCorpus()
        XCTAssertEqual(corpus.texts[source], "[[Target]]\n[old](./Target.md)")
        for link in NotebookLinkParser.parse(try XCTUnwrap(corpus.texts[source])) {
            XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source, notes: corpus.notes),
                           .ambiguous([firstTarget, secondTarget].sorted {
                               $0.uuidString < $1.uuidString
                           }))
        }
    }

    func testConcurrentSourceAndTargetMovesKeepRelativeRelationship() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first"), secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let from = try await first.createFolder(name: "From")
        let to = try await first.createFolder(name: "To")
        let target = try await first.createNote(name: "Target.md", text: "target")
        let source = try await first.createNote(name: "Source.md", text: "[target](../Target.md)", parentID: from)
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()
        try await first.move(source, to: to)
        try await second.move(target, to: from)
        try await settle([first, second])

        for replica in [first, second] {
            let corpus = try await replica.linkCorpus()
            XCTAssertEqual(corpus.texts[source], "[target](../From/Target.md)")
            XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                try XCTUnwrap(NotebookLinkParser.parse(corpus.texts[source]!).first),
                sourceID: source, notes: corpus.notes),
                .resolved(noteID: target, fragment: nil))
        }
    }

    func testHistoricalDottedWikiTitleStillResolvesAfterRename() async throws {
        let root = temporaryDirectory()
        let replica = NotebookReplica(directory: root)
        try await replica.createLocalNotebook()
        let target = try await replica.createNote(name: "Budget 2026.10", text: "budget")
        let source = try await replica.createNote(name: "Source.md", text: "[[Budget 2026.10]]")
        try await replica.rename(target, to: "Budget.md")
        await replica.linkUpdatesFinished()
        let corpus = try await replica.linkCorpus()
        let link = try XCTUnwrap(NotebookLinkParser.parse(corpus.texts[source]!).first)
        XCTAssertEqual(NotebookLinkResolver.resolve(link, sourceID: source, notes: corpus.notes),
                       .resolved(noteID: target, fragment: nil))
    }

    func testLinksAuthoredAtBothConcurrentNamesResolveAfterOneExchange() async throws {
        let root = temporaryDirectory()
        let firstURL = root.appending(path: "first"), secondURL = root.appending(path: "second")
        let first = NotebookReplica(directory: firstURL)
        try await first.createLocalNotebook()
        let target = try await first.createNote(name: "Target.md", text: "target")
        try FileManager.default.copyItem(at: firstURL, to: secondURL)
        let second = NotebookReplica(directory: secondURL)
        try await second.load()
        try await first.rename(target, to: "First.md")
        try await second.rename(target, to: "Second.md")
        let firstSource = try await first.createNote(name: "First source.md", text: "[[First]]")
        let secondSource = try await second.createNote(name: "Second source.md", text: "[[Second]]")
        try await settle([first, second])

        for replica in [first, second] {
            let corpus = try await replica.linkCorpus()
            for source in [firstSource, secondSource] {
                let link = try XCTUnwrap(NotebookLinkParser.parse(corpus.texts[source]!).first)
                XCTAssertEqual(NotebookLinkResolver.resolveCurrent(
                    link, sourceID: source, notes: corpus.notes),
                    .resolved(noteID: target, fragment: nil))
            }
        }
    }
}
