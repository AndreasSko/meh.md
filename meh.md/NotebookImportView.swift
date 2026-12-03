import NoteCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension View {
    func notebookMarkdownImporter(
        isPresented: Binding<Bool>,
        choosingFolder: Bool = false,
        replica: NotebookReplica,
        onImport: @escaping (NotebookImportPlan?) async throws -> Void
    ) -> some View {
        modifier(NotebookMarkdownImporter(
            isPresented: isPresented, choosingFolder: choosingFolder,
            replica: replica, onImport: onImport
        ))
    }
}

private struct NotebookMarkdownImporter: ViewModifier {
    @Binding var isPresented: Bool
    let choosingFolder: Bool
    let replica: NotebookReplica
    let onImport: (NotebookImportPlan?) async throws -> Void
    @State private var working = false
    @State private var recovering = false
    #if os(iOS)
    @State private var picking = false
    #endif
    @State private var errorMessage: String?
    @State private var skippedCount: Int?

    func body(content: Content) -> some View {
        content
            .disabled(working)
            .interactiveDismissDisabled(working)
            .overlay {
                if working {
                    ProgressView("Importing…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityIdentifier("notebook-import-progress")
                }
            }
            #if os(iOS)
            .sheet(isPresented: $picking) {
                NotebookMarkdownDocumentPicker(choosingFolders: choosingFolder) { urls in
                    picking = false
                    importSelection(.success(urls))
                } onCancel: {
                    picking = false
                }
            }
            #endif
            .onChange(of: isPresented, initial: true) { _, presented in
                guard presented else { return }
                isPresented = false
                if replica.hasPendingImport {
                    recovering = true
                } else {
                    #if os(macOS)
                    chooseOnMac()
                    #else
                    picking = true
                    #endif
                }
            }
            .alert("Interrupted Import", isPresented: $recovering) {
                Button("Resume Import") { resume() }
                    .accessibilityIdentifier("notebook-resume-import")
                Button("Set Aside and Choose Again…") { setAsideAndChoose() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Resume the saved copy without selecting the source again. You can also set it aside for recovery and choose new files. Notes already imported keep their edits and placement. Importing the same files again may create duplicates.")
            }
            .alert("Couldn’t Import", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            // A finished import needs no alert: Files shows where it landed.
            // Only what was left out is worth stopping for.
            .alert("Some Items Weren’t Imported", isPresented: Binding(
                get: { skippedCount != nil },
                set: { if !$0 { skippedCount = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("\(skippedCount ?? 0) items were skipped. Hidden items, links and packages aren’t imported.")
            }
    }

    #if os(macOS)
    private func chooseOnMac() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import")
        panel.prompt = String(localized: "Import")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = [.item]
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { importSelection(.success(panel.urls)) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
    #endif

    private func importSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            let cocoaError = error as NSError
            if cocoaError.domain != NSCocoaErrorDomain
                || cocoaError.code != CocoaError.userCancelled.rawValue {
                errorMessage = error.localizedDescription
            }
        case .success(let urls):
            guard !urls.isEmpty, !working else { return }
            working = true
            Task { @MainActor in
                let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer {
                    scoped.forEach { $0.stopAccessingSecurityScopedResource() }
                    working = false
                }
                do {
                    let plan = try await NotebookImportScanner(attachments: replica.attachments)
                        .scan(urls: urls)
                    guard !plan.entries.isEmpty else {
                        errorMessage = String(localized: "Nothing could be imported. Hidden items, links and packages are skipped.")
                        return
                    }
                    do {
                        try await onImport(plan)
                    } catch {
                        replica.discardUnsavedImport(plan)
                        throw error
                    }
                    if !plan.skippedPaths.isEmpty { skippedCount = plan.skippedPaths.count }
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func resume() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                try await onImport(nil)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func setAsideAndChoose() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                _ = try await replica.setAsidePendingImport()
                isPresented = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

#if os(iOS)
/// Each presentation creates the native picker for the chosen source kind.
private struct NotebookMarkdownDocumentPicker: UIViewControllerRepresentable {
    let choosingFolders: Bool
    let onSelection: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: choosingFolders ? [.folder] : [.item],
            asCopy: false
        )
        picker.allowsMultipleSelection = !choosingFolders
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ picker: UIDocumentPickerViewController, context: Context
    ) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelection: onSelection, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelection: ([URL]) -> Void
        let onCancel: () -> Void

        init(onSelection: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onSelection = onSelection
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
        ) {
            // The native picker dismisses itself. SwiftUI's sheet onDismiss
            // can miss that transition, so deliver URLs after UIKit closes it.
            controller.dismiss(animated: true) {
                self.onSelection(urls)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
#endif
