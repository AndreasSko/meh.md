import Foundation
import NoteCore
import SwiftUI
import UniformTypeIdentifiers

extension View {
    func notebookMarkdownExporter(
        isPresented: Binding<Bool>,
        replica: NotebookReplica,
        workspace: NotebookWorkspace?,
        beforeExport: @escaping () async throws -> Void
    ) -> some View {
        modifier(NotebookMarkdownExporter(
            isPresented: isPresented,
            replica: replica,
            workspace: workspace,
            beforeExport: beforeExport
        ))
    }
}

private struct NotebookMarkdownExporter: ViewModifier {
    @Binding var isPresented: Bool
    let replica: NotebookReplica
    let workspace: NotebookWorkspace?
    let beforeExport: () async throws -> Void

    #if os(iOS)
    @State private var optionsHeight: CGFloat = 160
    #endif
    @State private var showingOptions = false
    @State private var includeAttachments = true
    @State private var confirmed = false
    @State private var attachmentFailure: String?
    @State private var pending: ExportSnapshot?
    private var isPreparing: Bool { preparationTask != nil }
    @State private var isSaving = false
    @State private var preparationTask: Task<Void, Never>?
    @State private var document: NotebookMarkdownExportDocument?
    @State private var alert: ExportAlert?

    func body(content: Content) -> some View {
        content
            .disabled(isPreparing || isSaving)
            .overlay {
                if isPreparing {
                    VStack(spacing: 12) {
                        ProgressView("Preparing Markdown…")
                        Button("Cancel", role: .cancel) { cancelExport() }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityIdentifier("notebook-export-progress")
                }
            }
            .sheet(isPresented: $showingOptions, onDismiss: {
                if confirmed, let pending {
                    prepareExport(pending, retrying: attachmentFailure != nil)
                    attachmentFailure = nil
                } else {
                    cancelExport()
                }
            }) {
                #if os(iOS)
                NavigationStack {
                    ScrollView {
                        options
                            .padding(24)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                optionsHeight = $0
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .navigationTitle("Export")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { cancelButton }
                        ToolbarItem(placement: .confirmationAction) { continueButton }
                    }
                }
                .presentationDetents([.height(optionsHeight + 72)])
                #else
                VStack(alignment: .leading, spacing: 16) {
                    Text(attachmentFailure == nil ? "Export All Notes" : "Couldn’t Export Notes").font(.headline)
                    options
                    HStack {
                        cancelButton
                        Spacer()
                        continueButton.buttonStyle(.borderedProminent)
                    }
                }
                .fittedSheet()
                #endif
            }
            .fileExporter(
                isPresented: $isSaving,
                document: document,
                contentTypes: [.folder],
                defaultFilename: "meh.md Export",
                onCompletion: { result in
                    document = nil
                    isPresented = false
                    switch result {
                    case .success:
                        alert = .success
                    case .failure(let error):
                        let cocoaError = error as NSError
                        guard cocoaError.domain != NSCocoaErrorDomain
                                || cocoaError.code != CocoaError.userCancelled.rawValue
                        else { return }
                        alert = .failure(error.localizedDescription)
                    }
                },
                onCancellation: {
                    document = nil
                    isPresented = false
                }
            )
            .onChange(of: isPresented, initial: true) { _, presented in
                if presented {
                    includeAttachments = true
                    confirmed = false
                    prepareExport()
                } else if isPreparing {
                    cancelExport()
                }
            }
            .onDisappear {
                if isPreparing || showingOptions { cancelExport() }
            }
            .alert(
                alert?.title ?? "Export",
                isPresented: Binding(
                    get: { alert != nil },
                    set: { if !$0 { alert = nil } }
                )
            ) {
                Button("OK", role: .cancel) { alert = nil }
            } message: {
                if case .success? = alert {
                    if confirmed && includeAttachments {
                        Text("All notes and attachments were exported.")
                    } else {
                        Text("All notes were exported as Markdown.")
                    }
                } else if case .failure(let message)? = alert {
                    Text(message)
                }
            }
    }

    private struct ExportSnapshot {
        let placements: [NotebookPlacement]
        let notes: [NoteSnapshot]
        let linkTargets: [NotebookLinkNote]
        let store: NotebookAttachmentStore
        let missing: [UUID]
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let attachmentFailure {
                #if os(iOS)
                Text("Couldn’t Export Notes").font(.headline)
                #endif
                Text(attachmentFailure).foregroundStyle(.secondary)
                Button("Export Notes Only") {
                    includeAttachments = false
                    confirmExport()
                }
            } else {
                Toggle("Include Attachments", isOn: $includeAttachments)
                if includeAttachments && pending?.missing.isEmpty == false {
                    Text("Attachments that aren’t on this device will download before export.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { showingOptions = false }
    }

    private var continueButton: some View {
        Button(attachmentFailure == nil ? "Continue" : "Retry", action: confirmExport)
            .keyboardShortcut(.defaultAction)
    }

    private func confirmExport() {
        confirmed = true
        showingOptions = false
    }

    private func cancelExport() {
        preparationTask?.cancel()
        preparationTask = nil
        pending = nil
        attachmentFailure = nil
        showingOptions = false
        isPresented = false
    }

    @MainActor
    private func prepareExport(_ selection: ExportSnapshot? = nil, retrying: Bool = false) {
        guard isPresented, !isPreparing, !isSaving else { return }
        preparationTask = Task { @MainActor in
            defer {
                // A cancelled download may finish after another export starts.
                if !Task.isCancelled { preparationTask = nil }
            }
            do {
                let snapshot: ExportSnapshot
                if let selection {
                    snapshot = selection
                } else {
                    try await beforeExport()
                    try Task.checkCancellation()
                    try await replica.flushOpenNotes()
                    try Task.checkCancellation()
                    let notes = try await replica.persistedNoteSnapshots()
                    try Task.checkCancellation()
                    let placements = replica.placements
                    let linkTargets = replica.linkTargets
                    let store = replica.attachments
                    let missing = try await NotebookMarkdownExport.downloadsNeeded(
                        placements, in: store, verifyingContents: false)
                    try Task.checkCancellation()
                    snapshot = ExportSnapshot(placements: placements, notes: notes,
                                              linkTargets: linkTargets, store: store, missing: missing)
                    if placements.contains(where: { !$0.isInTrash && $0.item.kind == .attachment }) {
                        pending = snapshot
                        showingOptions = true
                        return
                    }
                }

                if includeAttachments {
                    let downloads = retrying
                        ? try await NotebookMarkdownExport.downloadsNeeded(
                            snapshot.placements, in: snapshot.store, verifyingContents: true)
                        : snapshot.missing
                    for id in downloads {
                        try Task.checkCancellation()
                        try await workspace?.downloadAttachment(id, repairing: retrying)
                    }
                }
                try Task.checkCancellation()
                let wrapper = try await Self.buildExport(
                    placements: snapshot.placements, notes: snapshot.notes,
                    linkTargets: snapshot.linkTargets,
                    attachments: includeAttachments ? snapshot.store : nil
                )
                try Task.checkCancellation()
                pending = nil
                document = NotebookMarkdownExportDocument(wrapper: wrapper)
                isSaving = true
            } catch {
                guard !Task.isCancelled else { return }
                if selection != nil && includeAttachments {
                    switch error {
                    case is CancellationError:
                        attachmentFailure = String(localized: "The attachment download stopped.")
                    case NotebookAttachmentError.checksumMismatch:
                        attachmentFailure = String(localized:
                            "An attachment is damaged. Retry will try to download a new copy.")
                    default:
                        attachmentFailure = error.localizedDescription
                    }
                    confirmed = false
                    showingOptions = true
                } else {
                    pending = nil
                    isPresented = false
                    alert = .failure(error.localizedDescription)
                }
            }
        }
    }

    @concurrent nonisolated private static func buildExport(
        placements: [NotebookPlacement], notes: [NoteSnapshot],
        linkTargets: [NotebookLinkNote], attachments: NotebookAttachmentStore?
    ) async throws -> sending FileWrapper {
        try NotebookMarkdownExport.makeWrapper(
            placements: placements, notes: notes,
            selectedIDs: Set(placements.filter { !$0.isInTrash }.map { $0.item.id }),
            originalLinkNotes: linkTargets, attachments: attachments
        )
    }

    private enum ExportAlert {
        case success
        case failure(String)

        var title: LocalizedStringResource {
            switch self {
            case .success: "Export Complete"
            case .failure: "Couldn’t Export Notes"
            }
        }

    }
}

private struct NotebookMarkdownExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.folder] }

    let wrapper: FileWrapper

    init(wrapper: FileWrapper) {
        self.wrapper = wrapper
    }

    init(configuration: ReadConfiguration) throws {
        wrapper = configuration.file
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        wrapper
    }
}
