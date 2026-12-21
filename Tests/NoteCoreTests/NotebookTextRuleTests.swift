import Automerge
import Foundation
import XCTest

@testable import NoteCore

@MainActor
final class NotebookTextRuleTests: XCTestCase {
    private func replica() async throws -> NotebookReplica {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let replica = NotebookReplica(directory: directory)
        try await replica.createLocalNotebook()
        return replica
    }

    func testImportCalculatorAndReloadExample() async throws {
        let replica = try await replica()
        let note = try await replica.createNote(name: "Travel.md")
        try await replica.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let rule = NotebookTextRule(source: .script(source: "script", example: example), appliesToAllNotes: false)
        try await replica.addTextRule(rule, importingTimeCalculator: true)
        let loaded = NotebookReplica(directory: replica.directory)
        try await loaded.load()
        XCTAssertEqual(loaded.textRules, [rule])
        XCTAssertEqual(loaded.textRuleNotes[rule.id], [note: true])
        XCTAssertEqual(loaded.timeCalculatorNoteIDs, [note])
        XCTAssertEqual(loaded.inheritedCalculatorNotes, [note])
        let disabled = NotebookTextRule(source: rule.source, isEnabled: false, appliesToAllNotes: true)
        try await loaded.addTextRule(disabled, importingTimeCalculator: true)
        try await loaded.setTextRule(disabled.id, note: note, enabled: true)
        XCTAssertEqual(loaded.textRuleNotes[rule.id], [note: true])
        XCTAssertEqual(loaded.textRuleNotes[disabled.id], [note: false])
        try await loaded.setTextRule(rule.id, note: note, enabled: false)
        XCTAssertEqual(loaded.textRuleNotes[rule.id], [note: false])
        try await loaded.deleteTextRule(rule.id)
        XCTAssertTrue(loaded.inheritedCalculatorNotes.isEmpty)
        XCTAssertFalse(loaded.usesCalculatorRule(in: note))
        try await loaded.updateTextRule(disabled.id) { $0.isEnabled = true }
        XCTAssertFalse(loaded.usesCalculatorRule(in: note))
        XCTAssertEqual(loaded.textRuleNotes[disabled.id], [note: false])
        XCTAssertEqual(loaded.timeCalculatorNoteIDs, [note])
        let replacement = NotebookTextRule(source: rule.source, appliesToAllNotes: false)
        try await loaded.addTextRule(replacement, importingTimeCalculator: true)
        XCTAssertEqual(loaded.textRuleNotes[replacement.id], [note: true])
        XCTAssertEqual(NotebookTextRule.Source.decode(#"{"script":{"source":"legacy"}}"#), .script(source: "legacy"))
    }

    func testRetirementPreservesHigherConflictingGeneration() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "Travel.md")
        try catalog.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let source = NotebookTextRule.Source.script(source: "script", example: example)
        func add(_ copy: NotebookCatalogDocument) throws -> UUID {
            let rule = NotebookTextRule(source: source, appliesToAllNotes: false)
            try copy.setTextRule(rule)
            try copy.inheritTimeCalculatorNotes(rule.id)
            return rule.id
        }
        let older = try catalog.fork()
        let first = try add(catalog)
        try catalog.deleteTextRule(first)
        let second = try add(catalog)
        try catalog.setTextRule(second, note: note, enabled: false)
        // Advance the offline actor's operation counter before its first import.
        for i in 0..<40 { try older.setTimeCalculator(note, enabled: i.isMultiple(of: 2)) }
        try older.setTimeCalculator(note, enabled: true)
        let winner = try add(older)
        try catalog.merge(older)
        XCTAssertEqual(try catalog.textRuleMetadata().calculatorOwners[note], winner)
        try catalog.deleteTextRule(winner)
        let replacement = try add(catalog)
        XCTAssertEqual(try catalog.textRuleMetadata().notes[replacement]?[note], true)
        try catalog.setTimeCalculator(note, enabled: false)
        XCTAssertEqual(try catalog.textRuleMetadata().notes[replacement]?[note], false)
        try catalog.setTextRule(replacement, note: note, enabled: true)
        XCTAssertEqual(try catalog.textRuleMetadata().notes[replacement]?[note], true)
    }

    func testInheritedCalculatorHonorsOlderClientChoice() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "Travel.md")
        try catalog.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let rule = NotebookTextRule(source: .script(source: "script", example: example), appliesToAllNotes: false)
        try catalog.setTextRule(rule)
        try catalog.inheritTimeCalculatorNotes(rule.id)
        try catalog.setTextRule(rule.id, note: note, enabled: true)

        let older = try Document(catalog.snapshot().data)
        let key = "textRuleNote.\(rule.id.uuidString).\(note.uuidString)"
        try older.put(obj: .ROOT, key: key, value: .Boolean(false))
        try catalog.merge(NotebookCatalogDocument(serializedData: older.save()))
        XCTAssertEqual(try catalog.textRuleMetadata().notes[rule.id]?[note], false)
        try catalog.setTextRule(rule.id, note: note, enabled: true)
        XCTAssertEqual(try catalog.textRuleMetadata().notes[rule.id]?[note], true)
        XCTAssertEqual(try Document(catalog.snapshot().data).get(obj: .ROOT, key: key), .Scalar(.Boolean(true)))
    }

    func testConcurrentCalculatorAddsShareOneInheritance() throws {
        let base = try NotebookCatalogDocument()
        let note = try base.add(kind: .note, name: "Travel.md")
        try base.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let source = NotebookTextRule.Source.script(source: "script", example: example)
        let original = NotebookTextRule(source: source, appliesToAllNotes: false)
        try base.setTextRule(original)
        try base.inheritTimeCalculatorNotes(original.id)
        let stale = try base.fork()
        try base.deleteTextRule(original.id)
        let left = try base.fork()
        let right = try base.fork()
        let a = NotebookTextRule(source: source, appliesToAllNotes: false)
        let b = NotebookTextRule(source: source, appliesToAllNotes: false)
        for (catalog, rule) in [(left, a), (right, b)] {
            try catalog.setTextRule(rule)
            try catalog.inheritTimeCalculatorNotes(rule.id)
        }
        // Determine the losing copy before editing it on its offline device.
        let preview = try left.fork()
        try preview.merge(right)
        let elected = try XCTUnwrap(preview.textRuleMetadata().calculatorOwners[note])
        let (offline, losing) = elected == a.id ? (right, b) : (left, a)
        try offline.setTextRule(losing.id, note: note, enabled: true)
        let synced = try preview.fork()
        try synced.merge(offline)
        func running() throws -> [UUID] {
            let metadata = try synced.textRuleMetadata()
            return metadata.rules.filter { $0.isEnabled && $0.runs(in: note, notes: metadata.notes[$0.id]) }.map(\.id)
        }
        XCTAssertEqual(try running(), [elected])
        try synced.setTextRule(elected, note: note, enabled: false)
        XCTAssertEqual(try running(), [])
        let deleted = try synced.fork()
        try deleted.deleteTextRule(elected)
        let reopened = try NotebookCatalogDocument(snapshot: deleted.snapshot())
        XCTAssertEqual(try reopened.textRuleMetadata().notes[losing.id]?[note], false)
        try reopened.setTextRule(losing.id, note: note, enabled: true)
        XCTAssertEqual(try reopened.textRuleMetadata().notes[losing.id]?[note], true)

        try synced.setTextRule(losing.id, note: note, enabled: true)
        XCTAssertEqual(try running(), [losing.id])
        try synced.setTextRule(elected, note: note, enabled: true)
        XCTAssertEqual(try running(), [elected])

        try offline.setTextRule(losing.id, note: note, enabled: false)
        try stale.setTextRule(original.id, note: note, enabled: true)
        try left.merge(stale)
        try left.merge(right)
        try right.merge(left)
        let winner = try XCTUnwrap(left.textRuleMetadata().calculatorOwners[note])
        for catalog in [left, right] {
            let metadata = try catalog.textRuleMetadata()
            XCTAssertEqual(metadata.calculatorOwners, [note: winner])
            XCTAssertEqual(winner, elected)
            XCTAssertEqual(metadata.notes, [winner: [note: false], losing.id: [note: false]])
            XCTAssertEqual(try catalog.timeCalculatorNoteIDs(), [note])
        }
        let combined = try NotebookCatalogDocument().forkCombining(left, intoFolderNamed: "Travel")
        XCTAssertEqual(try combined.textRuleMetadata().notes[winner]?[note], false)
        try left.deleteTextRule(winner)
        let replacement = NotebookTextRule(source: source, appliesToAllNotes: false)
        try left.setTextRule(replacement)
        try left.inheritTimeCalculatorNotes(replacement.id)
        XCTAssertEqual(try left.textRuleMetadata().notes[replacement.id]?[note], true)
    }

    func testReplacementAfterSwitchingBackStartsWithLegacySelection() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "Travel.md")
        try catalog.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        func add() throws -> UUID {
            let rule = NotebookTextRule(source: .script(source: "script", example: example), appliesToAllNotes: false)
            try catalog.setTextRule(rule)
            try catalog.inheritTimeCalculatorNotes(rule.id)
            return rule.id
        }
        let first = try add()
        let second = try add()
        try catalog.setTextRule(second, note: note, enabled: true)
        try catalog.setTextRule(second, note: note, enabled: false)
        let stale = try catalog.fork()
        try catalog.setTextRule(first, note: note, enabled: true)
        try catalog.deleteTextRule(first)
        let replacement = try add()
        XCTAssertEqual(try catalog.textRuleMetadata().notes[replacement]?[note], true)
        try stale.setTextRule(second, note: note, enabled: false)
        try catalog.merge(stale)
        XCTAssertEqual(try catalog.textRuleMetadata().notes[replacement]?[note], true)
    }

    func testUnseenImportSurvivesConcurrentCalculatorDeletion() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "Travel.md")
        try catalog.setTimeCalculator(note, enabled: true)
        let offline = try catalog.fork()
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let source = NotebookTextRule.Source.script(source: "script", example: example)
        let first = NotebookTextRule(source: source, appliesToAllNotes: false)
        let second = NotebookTextRule(source: source, appliesToAllNotes: false)
        try catalog.setTextRule(first)
        try catalog.inheritTimeCalculatorNotes(first.id)
        try catalog.setTextRule(first.id, note: note, enabled: false)
        try catalog.deleteTextRule(first.id)
        try offline.setTextRule(second)
        try offline.inheritTimeCalculatorNotes(second.id)
        try catalog.merge(offline)
        try offline.merge(catalog)
        for copy in [catalog, offline] {
            let metadata = try copy.textRuleMetadata()
            XCTAssertEqual(metadata.calculatorOwners[note], second.id)
            XCTAssertEqual(metadata.notes[second.id]?[note], true)
            XCTAssertFalse(metadata.retiredCalculatorNotes.contains(note))
        }
    }

    func testLateCalculatorOffDoesNotDisableReplacement() throws {
        let catalog = try NotebookCatalogDocument()
        let note = try catalog.add(kind: .note, name: "Travel.md")
        try catalog.setTimeCalculator(note, enabled: true)
        let example = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let source = NotebookTextRule.Source.script(source: "script", example: example)
        let original = NotebookTextRule(source: source)
        try catalog.setTextRule(original)
        try catalog.inheritTimeCalculatorNotes(original.id)
        let offline = try catalog.fork()
        try catalog.deleteTextRule(original.id)
        let replacement = NotebookTextRule(source: source, appliesToAllNotes: false)
        try catalog.setTextRule(replacement)
        try catalog.inheritTimeCalculatorNotes(replacement.id)
        try offline.setTextRule(original.id, note: note, enabled: false)
        let key = "textRuleNote.\(original.id.uuidString).\(note.uuidString)"
        XCTAssertEqual(try Document(offline.snapshot().data).get(obj: .ROOT, key: key), .Scalar(.Boolean(false)))
        try catalog.merge(offline)
        try offline.merge(catalog)
        for copy in [catalog, offline] {
            XCTAssertEqual(try copy.textRuleMetadata().notes, [replacement.id: [note: true]])
        }
    }

    func testIncomingCalculatorOnlyInheritsIncomingNotes() throws {
        let destination = try NotebookCatalogDocument()
        let mine = try destination.add(kind: .note, name: "Mine.md")
        try destination.setTimeCalculator(mine, enabled: true)
        let other = try NotebookCatalogDocument()
        let theirs = try other.add(kind: .note, name: "Theirs.md")
        try other.setTimeCalculator(theirs, enabled: true)
        let origin = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let rule = NotebookTextRule(source: .script(source: "edited", example: origin), appliesToAllNotes: false)
        try other.setTextRule(rule)
        try other.inheritTimeCalculatorNotes(rule.id)
        let combined = try destination.forkCombining(other, intoFolderNamed: "Other")
        let metadata = try combined.textRuleMetadata()
        XCTAssertEqual(metadata.calculatorOwners, [theirs: rule.id])
        XCTAssertEqual(metadata.notes, [rule.id: [theirs: true]])
        XCTAssertEqual(try combined.timeCalculatorNoteIDs(), [mine, theirs])
    }

    func testNewCalculatorAndLateLegacySelectionDoNotOverlap() async throws {
        let replica = try await replica()
        let note = try await replica.createNote(name: "Travel.md")
        let origin = NotebookTextRule.Example(id: "time-sums", version: 1, fingerprint: "abc")
        let rule = NotebookTextRule(source: .script(source: "script", example: origin), appliesToAllNotes: false)
        try await replica.addTextRule(rule, importingTimeCalculator: true)
        try await replica.setTextRule(rule.id, note: note, enabled: true)
        try await replica.setTimeCalculator(note, enabled: true)
        XCTAssertTrue(replica.usesCalculatorRule(in: note))
        try await replica.setTextRule(rule.id, note: note, enabled: false)
        XCTAssertTrue(replica.usesCalculatorRule(in: note))
        try await replica.deleteTextRule(rule.id)
        XCTAssertFalse(replica.usesCalculatorRule(in: note))
    }

    func testScriptRevisionUsesExactUTF8() async throws {
        let replica = try await replica()
        let original = NotebookTextRule(source: .script(source: "é"))
        let edit = NotebookTextRule.Source.script(source: "e\u{301}")
        XCTAssertNotEqual(original.source, edit)
        try await replica.addTextRule(original)
        try await replica.updateTextRule(original.id) { $0.source = edit }
        XCTAssertEqual(replica.textRules.first?.source, edit)
    }

    func testOldSourceWriterPreservesExample() throws {
        let catalog = try NotebookCatalogDocument()
        let example = NotebookTextRule.Example(id: "issue-links", version: 1, fingerprint: "abc")
        let rule = NotebookTextRule(source: .script(source: "original", example: example))
        try catalog.setTextRule(rule)
        let raw = try Document(catalog.snapshot().data)
        let key = "textRule.\(rule.id.uuidString).source"
        XCTAssertEqual(try raw.get(obj: .ROOT, key: key), .Scalar(.String(#"{"script":{"source":"original"}}"#)))
        try raw.put(obj: .ROOT, key: key, value: .String(#"{"script":{"source":"edited"}}"#))
        let reopened = try NotebookCatalogDocument(serializedData: raw.save())
        XCTAssertEqual(try reopened.textRuleMetadata().rules.first?.source, .script(source: "edited", example: example))
    }

    func testRulesSurviveReloadInListOrder() async throws {
        let replica = try await replica()
        let bible = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"), order: 1,
                                     options: ["open": .text("web")])
        let script = NotebookTextRule(source: .script(source: "rule({ block() {} })"),
                                      isEnabled: false, appliesToAllNotes: false, order: 0)
        let link = NotebookTextRule(source: .link(rule: NotebookTextLinkRule(
            name: "Tickets", find: "[A-Z]+-\\d+", isRegularExpression: true,
            url: "https://tracker.example.com/$0")), order: 2)
        for rule in [bible, script, link] { try await replica.saveTextRule(rule) }
        XCTAssertEqual(replica.textRules, [script, bible, link])

        let loaded = NotebookReplica(directory: replica.directory)
        try await loaded.load()
        XCTAssertEqual(loaded.textRules, [script, bible, link])

        try await loaded.reorderTextRules([link.id, bible.id])
        XCTAssertEqual(loaded.textRules.map(\.id), [link.id, bible.id, script.id])
        try await loaded.deleteTextRule(bible.id)
        XCTAssertEqual(loaded.textRules.map(\.id), [link.id, script.id])
    }

    func testNoteChoicesFollowTheRuleAndTheNote() async throws {
        let replica = try await replica()
        let note = try await replica.createNote(name: "Study.md")
        let other = try await replica.createNote(name: "Other.md")
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Times\" })"), appliesToAllNotes: false)
        try await replica.saveTextRule(rule)
        try await replica.setTextRule(rule.id, note: note, enabled: true)
        try await replica.setTextRule(rule.id, note: other, enabled: true)
        try await replica.setTextRule(rule.id, note: other, enabled: false)
        XCTAssertEqual(replica.textRuleNotes, [rule.id: [note: true, other: false]])
        let notes = replica.textRuleNotes[rule.id]
        XCTAssertTrue(rule.runs(in: note, notes: notes))
        XCTAssertFalse(rule.runs(in: other, notes: notes))
        XCTAssertFalse(rule.runs(in: UUID(), notes: notes))
        var everywhere = rule
        everywhere.appliesToAllNotes = true
        XCTAssertFalse(everywhere.runs(in: other, notes: notes), "Turned off in this note")
        XCTAssertTrue(everywhere.runs(in: UUID(), notes: notes))

        do {
            try await replica.setTextRule(rule.id, note: UUID(), enabled: true)
            XCTFail("Only notes can turn a rule on")
        } catch {
            XCTAssertEqual(error as? NotebookCatalogError, .itemNotFound)
        }

        try await replica.rememberDeletions([note])
        XCTAssertEqual(replica.textRuleNotes[rule.id], [other: false])
        try await replica.deleteTextRule(rule.id)
        XCTAssertTrue(replica.textRuleNotes.isEmpty)
    }

    func testAnUpdateChangesOnlyItsField() async throws {
        let replica = try await replica()
        let rule = NotebookTextRule(source: .script(source: "rule({ block() {} })"))
        try await replica.saveTextRule(rule)
        var edited = rule
        edited.source = .script(source: "rule({ name: 'New', block() {} })")
        try await replica.saveTextRule(edited)
        // A toggle made from the old copy keeps the newer script.
        try await replica.updateTextRule(rule.id) { $0.isEnabled = false }
        XCTAssertEqual(replica.textRules.first?.source, edited.source)
        XCTAssertEqual(replica.textRules.first?.isEnabled, false)
    }

    func testUpdatingADeletedRuleFailsWithoutBringingItBack() async throws {
        let replica = try await replica()
        let rule = NotebookTextRule(source: .script(source: "rule({ block() {} })"))
        try await replica.saveTextRule(rule)
        try await replica.deleteTextRule(rule.id)
        do {
            try await replica.updateTextRule(rule.id) { $0.source = .script(source: "edited") }
            XCTFail("A deleted rule can't be edited")
        } catch {
            XCTAssertEqual(error as? NotebookCatalogError, .itemNotFound)
        }
        XCTAssertTrue(replica.textRules.isEmpty)
    }

    func testEditsOnTwoDevicesMergeFieldByField() throws {
        let base = try NotebookCatalogDocument()
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"))
        try base.setTextRule(rule)
        let left = try base.fork()
        let right = try base.fork()
        var disabled = rule
        disabled.isEnabled = false
        try left.setTextRule(disabled)
        var changed = rule
        changed.options = ["open": .text("web")]
        try right.setTextRule(changed)
        try left.merge(right)

        let reloaded = try NotebookCatalogDocument(snapshot: left.snapshot())
        let merged = try XCTUnwrap(reloaded.textRuleMetadata().rules.first)
        XCTAssertFalse(merged.isEnabled)
        XCTAssertEqual(merged.options, ["open": .text("web")])
    }

    func testARuleDeletedWhileEditedElsewhereStaysDeleted() throws {
        let base = try NotebookCatalogDocument()
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"))
        try base.setTextRule(rule)
        let left = try base.fork()
        let right = try base.fork()
        try left.deleteTextRule(rule.id)
        var disabled = rule
        disabled.isEnabled = false
        try right.setTextRule(disabled)
        try left.merge(right)
        XCTAssertTrue(try left.textRuleMetadata().rules.isEmpty)
    }

    func testASourceEditedWhileDeletedElsewhereStaysDeleted() throws {
        let base = try NotebookCatalogDocument()
        let rule = NotebookTextRule(source: .script(source: "rule({ block() {} })"),
                                    isEnabled: false, appliesToAllNotes: false)
        try base.setTextRule(rule)
        let left = try base.fork()
        let right = try base.fork()
        try left.deleteTextRule(rule.id)
        var edited = rule
        edited.source = .script(source: "rule({ name: 'New', block() {} })")
        try right.setTextRule(edited)
        try left.merge(right)
        XCTAssertTrue(try left.textRuleMetadata().rules.isEmpty)
    }

    func testAFullEditElsewhereDoesNotBringBackADeletedRule() throws {
        let base = try NotebookCatalogDocument()
        let rule = NotebookTextRule(source: .script(source: "rule({ block() {} })"),
                                    isEnabled: false, appliesToAllNotes: false)
        try base.setTextRule(rule)
        let left = try base.fork()
        let right = try base.fork()
        try left.deleteTextRule(rule.id)
        var edited = rule
        edited.source = .script(source: "rule({ name: 'New', block() {} })")
        edited.isEnabled = true
        edited.appliesToAllNotes = true
        try right.setTextRule(edited)
        try left.merge(right)
        XCTAssertTrue(try left.textRuleMetadata().rules.isEmpty)
    }

    func testValuesInUnknownFormsAreSkippedNotFatal() throws {
        let catalog = try NotebookCatalogDocument()
        let valid = NotebookTextRule(source: .script(source: "rule({ name: \"Valid\" })"))
        let yes = NotebookTextRule(source: .script(source: "rule({ name: \"Yes\" })"))
        let scoped = NotebookTextRule(source: .script(source: "rule({ name: \"Scoped\" })"))
        for rule in [valid, yes, scoped] { try catalog.setTextRule(rule) }
        let raw = try Document(catalog.snapshot().data)
        let future = UUID().uuidString
        try raw.put(obj: .ROOT, key: "textRule.\(future).source",
                    value: .String(#"{"plugin":{"url":"x"}}"#))
        try raw.put(obj: .ROOT, key: "textRule.\(future).enabled", value: .Boolean(true))
        try raw.put(obj: .ROOT, key: "textRule.\(future).scope", value: .String("all"))
        try raw.put(obj: .ROOT, key: "textRule.not-an-id.source", value: .Boolean(true))
        try raw.put(obj: .ROOT, key: "textRule.\(yes.id.uuidString).enabled", value: .String("yes"))
        try raw.put(obj: .ROOT, key: "textRule.\(scoped.id.uuidString).scope", value: .String("folder"))
        try raw.put(obj: .ROOT, key: "textRuleNote.\(valid.id.uuidString).x", value: .Boolean(true))
        let reopened = try NotebookCatalogDocument(serializedData: raw.save())
        XCTAssertEqual(try reopened.textRuleMetadata().rules, [valid])
        XCTAssertEqual(try reopened.textRuleMetadata().notes, [:])
    }

    func testOptionsThisVersionCannotReadSurviveOtherEdits() throws {
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"))
        let original = try NotebookCatalogDocument()
        try original.setTextRule(rule)
        let raw = try Document(original.snapshot().data)
        let key = "textRule.\(rule.id.uuidString).options"
        let stored = #"{"future":3,"open":"web"}"#
        try raw.put(obj: .ROOT, key: key, value: .String(stored))
        let catalog = try NotebookCatalogDocument(serializedData: raw.save())
        func storedOptions() throws -> Value? {
            try Document(catalog.snapshot().data).get(obj: .ROOT, key: key)
        }

        var read = try XCTUnwrap(catalog.textRuleMetadata().rules.first)
        XCTAssertEqual(read.options, ["open": .text("web")])
        read.isEnabled = false
        try catalog.setTextRule(read)
        XCTAssertEqual(try storedOptions(), .Scalar(.String(stored)))

        read.options["open"] = .text("app")
        try catalog.setTextRule(read)
        XCTAssertEqual(try catalog.textRuleMetadata().rules.first?.options, ["open": .text("app")])
    }

    func testCombiningNotebooksKeepsTheirRules() throws {
        let catalog = try NotebookCatalogDocument()
        let mine = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"))
        try catalog.setTextRule(mine)
        let other = try NotebookCatalogDocument()
        let note = try other.add(kind: .note, name: "Talk.md")
        let theirs = NotebookTextRule(source: .script(source: "rule({ name: \"Times\" })"),
                                      appliesToAllNotes: false, order: 1)
        try other.setTextRule(theirs)
        try other.setTextRule(theirs.id, note: note, enabled: true)

        let combined = try catalog.forkCombining(other, intoFolderNamed: "Other")
        let metadata = try combined.textRuleMetadata()
        XCTAssertEqual(metadata.rules, [mine, theirs])
        XCTAssertEqual(metadata.notes, [theirs.id: [note: true]])
    }

    func testCombiningKeepsARuleTheOtherNotebookDeleted() throws {
        let catalog = try NotebookCatalogDocument()
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Bible\" })"))
        try catalog.setTextRule(rule)
        let other = try catalog.fork()
        try other.deleteTextRule(rule.id)

        let combined = try catalog.forkCombining(other, intoFolderNamed: "Other")
        XCTAssertEqual(try combined.textRuleMetadata().rules, [rule])
    }

    func testCombiningLeavesNotesBothHaveAsTheyWere() throws {
        let catalog = try NotebookCatalogDocument()
        let shared = try catalog.add(kind: .note, name: "Welcome.md")
        let other = try catalog.fork()
        let rule = NotebookTextRule(source: .script(source: "rule({ name: \"Times\" })"),
                                    appliesToAllNotes: false)
        try other.setTextRule(rule)
        try other.setTextRule(rule.id, note: shared, enabled: true)

        let combined = try catalog.forkCombining(other, intoFolderNamed: "Other")
        XCTAssertEqual(try combined.textRuleMetadata().rules, [rule])
        XCTAssertEqual(try combined.textRuleMetadata().notes, [:])
    }
}
