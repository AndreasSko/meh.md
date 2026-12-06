import Foundation
import NoteCore
import Observation

struct NotebookIncomingImport: Identifiable, Equatable {
    let plan: NotebookImportPlan
    var id: UUID { plan.id }
}

/// Read a document handoff while its security-scoped URL is still available.
/// The destination sheet works with the copied plan, never the original file.
/// Files other than Markdown wait in `staging` until a notebook takes them.
@MainActor
@Observable
final class NotebookIncomingImportRequests {
    private(set) var requests: [NotebookIncomingImport] = []
    private(set) var readingCount = 0
    var errorMessage: String?
    @ObservationIgnored let staging: NotebookAttachmentStore

    private static var removedLeftovers = false

    init(staging: NotebookAttachmentStore = NotebookAttachmentStore(
        directory: FileManager.default.temporaryDirectory
            .appending(path: "Shared Files", directoryHint: .isDirectory))) {
        self.staging = staging
        // Requests live only in memory, so files staged before this launch
        // belong to none. Each window makes its own requests; only the
        // first may clear.
        if !Self.removedLeftovers {
            Self.removedLeftovers = true
            try? FileManager.default.removeItem(at: staging.directory)
        }
    }

    func receive(_ url: URL) {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        readingCount += 1
        Task { @MainActor in
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
                readingCount -= 1
            }
            do {
                let plan = try await NotebookImportScanner(attachments: staging)
                    .scan(urls: [url])
                guard !plan.entries.isEmpty else {
                    errorMessage = String(localized: "Nothing could be imported. Hidden items, links and packages are skipped.")
                    return
                }
                requests.append(NotebookIncomingImport(plan: plan))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func finish(_ request: NotebookIncomingImport) {
        requests.removeAll { $0.id == request.id }
        for entry in request.plan.entries where entry.kind == .attachment {
            try? staging.remove(entry.id)
        }
    }
}
