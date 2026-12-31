#if os(macOS)
import AppKit
import MehMCP
import MehWidgetData
import NoteCore
import Security
import SwiftUI

@MainActor @Observable final class NotebookMCP {
    static let shared = NotebookMCP(workspace: .shared, rememberAccess: true)
    private let workspace: NotebookWorkspace
    private let port: Int
    private let persistent: Bool
    private var listener: Task<Void, Never>?
    private var generation = UUID()
    private var notebook: UUID?
    private(set) var token = ""
    private(set) var endpoint: String?
    private(set) var problem: String?
    private static let preference = "mcp.enabledNotebook"

    init(workspace: NotebookWorkspace, port: Int = 18432, rememberAccess: Bool = false) {
        self.persistent = rememberAccess && !workspace.isPreview
        self.workspace = workspace
        self.port = port
    }

    enum Access: String { case off, read, write }
    private(set) var access = Access.off

    func restore(for id: UUID?) {
        guard id != notebook else { return }
        stop()
        notebook = id
        guard let id, persistent,
              UserDefaults.standard.string(forKey: Self.preference) == id.uuidString,
              let saved = Access(rawValue: UserDefaults.standard.string(forKey: "mcp.access") ?? ""),
              saved != .off else { return }
        var item: CFTypeRef?
        var query = keychain
        query[kSecReturnData] = true
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            problem = "Couldn’t load the access token. Enable MCP again to replace it."
            return
        }
        token = key
        start(saved)
    }

    private var keychain: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: (Bundle.main.bundleIdentifier ?? "de.andreas-sk.meh-md") + ".mcp",
         kSecUseDataProtectionKeychain: true]
    }

    func setAccess(_ mode: Access) {
        let previousToken = notebook == workspace.replica?.catalogSnapshot?.notebookID ? token : ""
        stop()
        notebook = workspace.replica?.catalogSnapshot?.notebookID
        if persistent { UserDefaults.standard.removeObject(forKey: Self.preference) }
        guard mode != .off, let notebook else {
            if persistent { SecItemDelete(keychain as CFDictionary) }
            return
        }
        token = previousToken.isEmpty ? UUID().uuidString + UUID().uuidString : previousToken
        if persistent {
            var item = keychain
            item[kSecValueData] = Data(token.utf8)
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            SecItemDelete(keychain as CFDictionary)
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                token = ""
                problem = "Couldn’t save the MCP access token in Keychain."
                return
            }
            UserDefaults.standard.set(mode.rawValue, forKey: "mcp.access")
            UserDefaults.standard.set(notebook.uuidString, forKey: Self.preference)
        }
        start(mode)
    }

    private func stop() {
        generation = UUID()
        listener?.cancel()
        access = .off
        endpoint = nil
        token = ""
        problem = nil
    }

    private func start(_ mode: Access) {
        access = mode
        let previous = listener
        listener = Task { [weak self, port, generation, token] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await MehMCP.run(port: port, token: token, writable: mode == .write) { [weak self] port in
                    await self?.ready(port, generation: generation)
                } execute: { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return try await self.perform(request, generation: generation)
                }
            } catch { }
            if let self, self.generation == generation {
                self.setAccess(.off)
                self.problem = "Couldn’t run the local MCP server. Check that port \(port) is available."
            }
        }
    }

    private func ready(_ port: Int, generation: UUID) {
        if self.generation == generation { endpoint = "http://127.0.0.1:\(port)/mcp" }
    }

    private func perform(_ request: [String: String], generation: UUID) async throws -> String {
        try Task.checkCancellation()
        guard self.generation == generation else { throw CancellationError() }
        let result = try await execute(request)
        guard self.generation == generation, notebook == workspace.replica?.catalogSnapshot?.notebookID
        else { throw CancellationError() }
        return result
    }

    func execute(_ request: [String: String]) async throws -> String {
        guard access != .off, let notebook, let replica = workspace.replica,
              replica.catalogSnapshot?.notebookID == notebook, !workspace.isResetPending
        else { throw failure("Enable MCP in Settings for this notebook.") }

        func required(_ key: String) throws -> String {
            guard let value = request[key], !value.isEmpty else { throw failure("Missing " + key) }
            return value
        }
        func noteID() throws -> UUID {
            guard let id = UUID(uuidString: try required("id")),
                  replica.linkNotes.contains(where: { $0.id == id })
            else { throw failure("Unknown note.") }
            return id
        }
        func row(_ id: UUID, _ title: String, _ path: String) -> [String: String] {
            ["id": id.uuidString, "title": title, "folder": path,
             "url": MehWidgetLink.note(id).url.absoluteString]
        }
        func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }

        switch request["tool"] {
        case "list_notes":
            let notes = replica.linkNotes.filter {
                request["folder"] == nil || request["folder"] == $0.path
            }
            var start = 0
            if let after = request["after"] {
                guard let index = notes.firstIndex(where: { $0.id == UUID(uuidString: after) })
                else { throw failure("Invalid page cursor.") }
                start = index + 1
            }
            return try json(notes.dropFirst(start).prefix(100).map { row($0.id, $0.name, $0.path) })
        case "search_notes":
            let matches = try await workspace.findNotes(required("query"))
            return try json(matches.prefix(30).map {
                var result = row($0.id, $0.title, $0.path)
                result["excerpt"] = $0.excerpt
                return result
            })
        case "read_note":
            return try await workspace.readNote(noteID())
        case "backlinks":
            let id = try noteID()
            let source = try await replica.linkCorpus()
            let ids = try await Self.backlinkSources(to: id, in: source)
            try Task.checkCancellation()
            return try json(replica.linkNotes.filter { ids.contains($0.id) }
                .map { row($0.id, $0.name, $0.path) })
        case "create_note", "append_to_note":
            guard access == .write else { throw failure("MCP writes are disabled.") }
            // Revalidate after the workspace queue and replica waits, in the
            // same main-actor turn as the first mutation.
            let authorize: @MainActor (UUID) throws -> Void = { [self, generation] current in
                try Task.checkCancellation()
                guard self.generation == generation, access == .write, current == notebook,
                      workspace.replica === replica, !workspace.isResetPending
                else { throw CancellationError() }
            }
            let text = try required("text")
            let id: UUID
            if request["tool"] == "create_note" {
                id = try await workspace.createNote(
                    text: text, name: request["name"], authorize: authorize)
            } else {
                id = try noteID()
                try await workspace.appendNote(id, text: text, authorize: authorize)
            }
            #if !SWIFT_PACKAGE
            NotebookWidgetSnapshotWriter.shared.flush(replica)
            #endif
            return try json(["id": id.uuidString, "url": MehWidgetLink.note(id).url.absoluteString])
        default:
            throw failure("Unknown tool.")
        }
    }

    @concurrent nonisolated private static func backlinkSources(
        to id: UUID, in source: NotebookLinkCorpus
    ) async throws -> Set<UUID> {
        let index = try NotebookLinkIndex(
            texts: source.texts, notes: source.notes, checkCancellation: Task.checkCancellation)
        return Set(index.backlinks(to: id).map(\.sourceID))
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "meh.md", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
#endif
