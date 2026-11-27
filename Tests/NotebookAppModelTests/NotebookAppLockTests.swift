import Foundation
@testable import NoteCore
import XCTest

@testable import NotebookAppModel

@MainActor
final class NotebookAppLockTests: XCTestCase {
    private var root: URL!
    private var replica: NotebookReplica!

    override func setUp() async throws {
        NotebookReplica.passwordRounds = 1_000
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-lock-\(UUID().uuidString)")
        replica = NotebookReplica(directory: root)
        try await replica.load()
        try await replica.createLocalNotebook()
        try await replica.setEncryptionEnabled(true)
    }

    override func tearDown() async throws {
        NotebookReplica.passwordRounds = NotePassword.defaultRounds
        try? FileManager.default.removeItem(at: root)
    }

    func testEveryWindowStaysCoveredUntilTheLockFinishes() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "app-lock-\(UUID().uuidString)"))
        let controller = NotebookEncryptionController(defaults: defaults)
        controller.relockDelay = .immediately
        let note = try await replica.createNote(name: "Journal.md", text: "fictional secret")
        try await replica.encrypt(note, with: .new(password: "pw", hint: ""))
        XCTAssertFalse(replica.unlockedPasswordIDs.isEmpty)

        controller.appEnteredBackground(replica)
        XCTAssertTrue(controller.isCovered)
        // Two windows come back before the lock has run.
        controller.appBecameActive(replica)
        controller.appBecameActive(replica)
        XCTAssertTrue(controller.isCovered)

        for _ in 0..<1_000 where controller.isCovered { await Task.yield() }
        XCTAssertFalse(controller.isCovered)
        XCTAssertTrue(replica.unlockedPasswordIDs.isEmpty)
        XCTAssertTrue(replica.isLocked(note))
    }
}
