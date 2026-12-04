import Foundation
import XCTest
import NoteCore
import TestSupport
@testable import NotebookAppModel

@MainActor
final class NotebookIncomingImportTests: XCTestCase {
    func testFileHandoffCopiesContentBeforeChoosingDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Shared.md")
        let bytes = Data("# Shared note 👋\r\n".utf8)
        try bytes.write(to: file)
        let requests = NotebookIncomingImportRequests()
        requests.receive(file)
        try await waitForReading(requests)
        let request = try XCTUnwrap(requests.requests.first)
        XCTAssertEqual(request.plan.entries.first?.name, "Shared.md")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(Data(try XCTUnwrap(request.plan.entries.first?.text).utf8), bytes)
        requests.finish(request)
        XCTAssertTrue(requests.requests.isEmpty)
    }

    func testOtherFilesWaitInStagingUntilFinished() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Boarding pass.pdf")
        try Data("%PDF-1.4 fictional".utf8).write(to: file)
        let requests = NotebookIncomingImportRequests(
            staging: NotebookAttachmentStore(directory: root.appending(path: "staging")))
        requests.receive(file)
        try await waitForReading(requests)
        let request = try XCTUnwrap(requests.requests.first)
        let entry = try XCTUnwrap(request.plan.entries.first)
        XCTAssertEqual(entry.kind, .attachment)
        XCTAssertEqual(entry.name, "Boarding pass.pdf")
        let descriptor = try XCTUnwrap(entry.attachment)
        XCTAssertTrue(requests.staging.contains(descriptor))
        requests.finish(request)
        XCTAssertFalse(requests.staging.contains(descriptor))
    }

    func testUnsupportedHandoffReportsErrorWithoutARequest() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: ".\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("hidden".utf8).write(to: file)
        let requests = NotebookIncomingImportRequests()
        requests.receive(file)
        try await waitForReading(requests)
        XCTAssertTrue(requests.requests.isEmpty)
        XCTAssertNotNil(requests.errorMessage)
    }

    private func waitForReading(_ requests: NotebookIncomingImportRequests) async throws {
        try await waitUntil { requests.readingCount == 0 }
    }
}
