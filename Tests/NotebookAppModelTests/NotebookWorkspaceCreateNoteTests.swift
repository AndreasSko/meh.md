import Foundation
@testable import NoteCore
import TestSupport
import XCTest

@testable import NotebookAppModel

@MainActor
final class NotebookWorkspaceCreateNoteTests: XCTestCase {
    #if os(macOS)
    func testRevokedGrantCannotWriteAfterCatalogWait() async throws {
        let workspace = makeWorkspace()
        let id = try await workspace.createNote(text: "Original", name: "Trip")
        let replica = try XCTUnwrap(workspace.replica)
        let mcp = NotebookMCP(workspace: workspace, port: 0)
        defer { mcp.setAccess(.off) }
        mcp.setAccess(.write)

        var release: CheckedContinuation<Void, Never>?
        replica.catalogWriteSuspension = {
            await withCheckedContinuation { release = $0 }
        }
        let lock = Task { try await replica.createFolder(name: "Inbox") }
        await waitUntil { release != nil }
        replica.catalogWriteSuspension = nil
        // Both pass the initial grant check and suspend behind the catalog write.
        let append = Task.immediate {
            try await mcp.execute(["tool": "append_to_note", "id": id.uuidString, "text": "oops"])
        }
        let create = Task.immediate {
            try await mcp.execute(["tool": "create_note", "name": "Unwanted", "text": "oops"])
        }
        mcp.setAccess(.off)
        mcp.setAccess(.write) // A fresh grant must not revive the old requests.
        release?.resume()
        _ = try await lock.value
        for request in [append, create] {
            do {
                _ = try await request.value
                XCTFail("Revoked request succeeded")
            } catch is CancellationError {}
        }
        let text = try await workspace.readNote(id)
        XCTAssertEqual(text, "Original")
        XCTAssertFalse(replica.linkNotes.contains { $0.name == "Unwanted.md" })
    }

    func testEmbeddedMCP() async throws {
        let workspace = makeWorkspace()
        await workspace.start()
        let mcp = NotebookMCP(workspace: workspace, port: 0)
        defer { mcp.setAccess(.off) }
        mcp.setAccess(.read)
        await waitUntil { mcp.endpoint != nil }
        let key = mcp.token
        func post(_ body: String, token: String, origin: String? = nil,
                  status: Int = 200) async throws -> String {
            let url = try XCTUnwrap(mcp.endpoint.flatMap(URL.init(string:)))
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.httpBody = Data(body.utf8)
            let (data, reply) = try await URLSession.shared.data(for: request)
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, status, text)
            return text
        }
        let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        _ = try await post(list, token: "wrong", status: 401)
        _ = try await post(list, token: key, origin: "https://example.com", status: 403)
        let hello = try await post("""
            {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25",
            "capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
            """, token: key)
        XCTAssertTrue(hello.contains("serverInfo"), hello)
        let tools = try await post(list, token: key)
        XCTAssertTrue(tools.contains("search_notes"), tools)
        XCTAssertFalse(tools.contains("create_note"))
        mcp.setAccess(.write)
        await waitUntil { mcp.endpoint != nil }
        let write = try await post("""
            {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{
            "name":"create_note","arguments":{"name":"Trip","text":"Trekking"}}}
            """, token: key)
        XCTAssertTrue(write.contains("url"), write)
        let hits = try await workspace.findNotes("Trekking")
        XCTAssertEqual(hits.count, 1)
        mcp.setAccess(.off)
        mcp.setAccess(.read)
        await waitUntil { mcp.endpoint != nil }
        _ = try await post(list, token: key, status: 401)
    }

    func testMCPAccessAndTools() async throws {
        let workspace = makeWorkspace()
        await workspace.start()
        let mcp = NotebookMCP(workspace: workspace, port: 0)
        defer { mcp.setAccess(.off) }
        let list = ["tool": "list_notes"]
        let create = ["tool": "create_note", "name": "Hiking", "text": "Weekend"]
        do {
            _ = try await mcp.execute(list)
            XCTFail("Read without access")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Enable MCP")) }
        mcp.setAccess(.read)
        do {
            _ = try await mcp.execute(create)
            XCTFail("Created in read-only mode")
        } catch { XCTAssertTrue(error.localizedDescription.contains("disabled")) }

        mcp.setAccess(.write)
        let result = try await mcp.execute(create)
        let row = try JSONDecoder().decode([String: String].self, from: Data(result.utf8))
        let id = try XCTUnwrap(row["id"])
        let append = ["tool": "append_to_note", "id": id, "text": "\nCompass"]
        _ = try await mcp.execute(append)
        _ = try await mcp.execute(["tool": "create_note", "name": "Packing", "text": "[[Hiking]]"])
        mcp.setAccess(.read)
        do {
            _ = try await mcp.execute(append)
            XCTFail("Appended in read-only mode")
        } catch { XCTAssertTrue(error.localizedDescription.contains("disabled")) }
        let text = try await mcp.execute(["tool": "read_note", "id": id])
        XCTAssertEqual(text, "Weekend\nCompass")
        let notes = try await mcp.execute(list)
        XCTAssertTrue(notes.contains(id))
        let hits = try await mcp.execute(["tool": "search_notes", "query": "Compass"])
        XCTAssertTrue(hits.contains(id))
        let links = try await mcp.execute(["tool": "backlinks", "id": id])
        XCTAssertTrue(links.contains("Packing"))
    }
    #endif

    func testAutomationUsesLiveTextAndExcludesTrash() async throws {
        let workspace = makeWorkspace()
        let id = try await workspace.createNote(text: "Draft", name: "Trip")
        let replica = try XCTUnwrap(workspace.replica)
        let session = try await replica.openNote(id)
        try session.replaceAll(with: "Café 🏕️")
        try await workspace.appendNote(id, text: "\nBring a tent")
        XCTAssertEqual(session.text, "Café 🏕️\nBring a tent")
        let read = try await workspace.readNote(id)
        XCTAssertEqual(read, session.text)
        let matches = try await workspace.findNotes("tent")
        XCTAssertEqual(matches.map(\.id), [id])
        let notebook = try XCTUnwrap(replica.catalogSnapshot?.notebookID)
        XCTAssertTrue(workspace.activeResults(matches, notebook: UUID()).isEmpty)
        _ = try await replica.trashItems([id])
        XCTAssertTrue(workspace.activeResults(matches, notebook: notebook).isEmpty)
        do {
            try await workspace.appendNote(id, text: "oops")
            XCTFail("Appended to trash")
        } catch NotebookReplicaError.noteUnavailable {}
        do {
            _ = try await workspace.readNote(id)
            XCTFail("Read trash")
        } catch NotebookReplicaError.noteUnavailable {}
    }

    func testOpensTheNotebookWhenTheAppStartedForTheShortcut() async throws {
        let workspace = makeWorkspace()
        XCTAssertNil(workspace.replica)

        async let first = workspace.createNote(text: "Milk\nEggs", name: nil)
        async let second = workspace.createNote(text: "Call Sam", name: nil)
        let ids = try await [first, second]
        await finishStarting(workspace)

        let replica = try XCTUnwrap(workspace.replica)
        let milk = try await replica.openNote(ids[0])
        XCTAssertEqual(milk.text, "Milk\nEggs")
        let today = Date.now.formatted(
            Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        XCTAssertEqual(
            Set(ids.compactMap { name(of: $0, in: replica) }),
            [today + ".md", today + " 2.md"],
            "Two runs at once must not pick the same name"
        )
    }

    func testSyncsTheNoteWithoutAnActiveWindowAfterReturning() async throws {
        let transport = StallingTransport(scope: "create-note")
        let remote = NotebookReplica(directory: temporaryDirectory())
        let remoteSync = NotebookSyncCoordinator(replica: remote, transport: transport)
        await remoteSync.synchronize()
        let workspace = makeWorkspace(transport: transport, mode: nil)
        await workspace.start()
        await finishStarting(workspace)

        // Sync hangs, as on a slow network. The action must still return,
        // within its time limit, and sync once the network answers.
        await transport.stall()
        let id = try await workspace.createNote(text: "From the Lock Screen", name: "Idea")
        await transport.open()
        await waitUntil {
            await remoteSync.synchronize()
            return remote.placements.contains { $0.item.id == id }
        }
        XCTAssertEqual(
            remote.placements.first { $0.item.id == id }?.item.name, "Idea.md")
    }

    func testUsesTheNewNoteFolderAndNumbersRepeatedNames() async throws {
        let workspace = makeWorkspace()
        await workspace.start()
        let replica = try XCTUnwrap(workspace.replica)
        let inbox = try await replica.createFolder(name: "Inbox")
        try await replica.setDefaultNewNoteParentID(inbox)

        let first = try await workspace.createNote(text: "a", name: "Idea.md")
        let second = try await workspace.createNote(text: "b", name: " idea ")

        XCTAssertEqual(name(of: first, in: replica), "Idea.md")
        XCTAssertEqual(name(of: second, in: replica), "idea 2.md")
        for id in [first, second] {
            XCTAssertEqual(
                replica.placements.first { $0.item.id == id }?.parentID, inbox)
        }
    }

    func testReportsWhyTheNotebookCouldNotOpen() async throws {
        let workspace = makeWorkspace(mode: .invalid)
        do {
            _ = try await workspace.createNote(text: "Lost", name: nil)
            XCTFail("Expected an error without a notebook")
        } catch let error as NotebookUnavailableError {
            XCTAssertEqual(
                error.errorDescription, "Set a valid isolated test workspace.")
        }
    }

    private func name(of id: UUID, in replica: NotebookReplica) -> String? {
        replica.placements.first { $0.item.id == id }?.item.name
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out")
    }

    private func finishStarting(_ workspace: NotebookWorkspace) async {
        while workspace.isLoading { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func makeWorkspace(
        transport: (any SyncTransport)? = nil,
        mode: NotebookWorkspace.Mode? = .local
    ) -> NotebookWorkspace {
        let root = temporaryDirectory()
        return NotebookWorkspace(
            directory: root.appending(path: "Notebook"),
            documentsDirectory: root.appending(path: "Documents"),
            transport: transport, automaticSync: true, mode: mode
        )
    }
}

/// Holds every exchange until `open()`, like a network that doesn't answer.
private actor StallingTransport: SyncTransport {
    nonisolated let scope: String
    private let base: InMemorySyncTransport
    private var isOpen = true
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(scope: String) {
        self.scope = scope
        base = InMemorySyncTransport(scope: scope)
    }

    func stall() { isOpen = false }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func beginExchange() async throws {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        try await base.beginExchange()
    }

    func endExchange() async { await base.endExchange() }

    func bootstrap(proposing record: SyncRecord) async throws -> SyncRecord {
        try await base.bootstrap(proposing: record)
    }

    func publish(_ record: SyncRecord) async throws {
        try await base.publish(record)
    }

    func fetch(after cursor: String?) async throws -> SyncPage {
        try await base.fetch(after: cursor)
    }
}
