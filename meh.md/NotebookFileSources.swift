import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// New files for Include File, from Photos or Files. Each lands in a
/// temporary folder of its own, as with paste and drop, so the scene can
/// name and import it next to the note.
enum NotebookFileSources {
    /// Photos arrive as JPEG, which browsers and other Markdown apps show;
    /// many can't show HEIC.
    static func loadPhotos(_ results: [PHPickerResult]) async throws -> [URL] {
        var urls: [URL] = []
        do {
            for result in results {
                let provider = result.itemProvider
                guard let type = photoType(of: provider) else {
                    throw MarkdownFileTransfer.UnreadableFile()
                }
                let url = try await MarkdownFileTransfer.load(provider, as: type)
                urls.append(url)
                if type.conforms(to: .heic) || type.conforms(to: .heif) {
                    urls[urls.count - 1] = try convertToJPEG(url)
                }
            }
        } catch {
            MarkdownFileTransfer.removeTemporary(urls)
            throw error
        }
        return urls
    }

    private static func photoType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredContentTypes
        return types.first { $0.conforms(to: .jpeg) }
            ?? MarkdownFileTransfer.fileType(of: provider)
    }

    /// The picker's compatible mode should already hand over JPEG; this
    /// covers a photo it passes on as HEIC.
    static func convertToJPEG(_ url: URL) throws -> URL {
        let target = url.deletingPathExtension().appendingPathExtension("jpeg")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let destination = CGImageDestinationCreateWithURL(
                target as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw MarkdownFileTransfer.UnreadableFile() }
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw MarkdownFileTransfer.UnreadableFile()
        }
        try? FileManager.default.removeItem(at: url)
        return target
    }

    /// Copies files picked in Files. They stay as they are.
    nonisolated static func copyFiles(_ picked: [URL]) throws -> [URL] {
        var urls: [URL] = []
        do {
            for url in picked where !url.hasDirectoryPath {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let target = try MarkdownFileTransfer.temporaryFolder()
                    .appending(path: url.lastPathComponent)
                // Listed first, so a failed copy still takes its folder along.
                urls.append(target)
                try FileManager.default.copyItem(at: url, to: target)
            }
        } catch {
            MarkdownFileTransfer.removeTemporary(urls)
            throw error
        }
        return urls
    }

    static var photoConfiguration: PHPickerConfiguration {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .compatible
        return configuration
    }

    #if os(macOS)
    /// The Open panel, as a sheet on the window that asked.
    @MainActor
    static func chooseFiles(_ completion: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.item]
        panel.prompt = String(localized: "Include")
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { completion(panel.urls) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }
    #endif
}

#if os(iOS)
struct NotebookPhotoPicker: UIViewControllerRepresentable {
    let onSelection: ([PHPickerResult]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        let picker = PHPickerViewController(configuration: NotebookFileSources.photoConfiguration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onSelection: ([PHPickerResult]) -> Void
        init(onSelection: @escaping ([PHPickerResult]) -> Void) { self.onSelection = onSelection }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onSelection(results)
        }
    }
}

struct NotebookDocumentPicker: UIViewControllerRepresentable {
    let onSelection: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelection: ([URL]) -> Void
        init(onSelection: @escaping ([URL]) -> Void) { self.onSelection = onSelection }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onSelection(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onSelection([])
        }
    }
}
#else
struct NotebookPhotoPicker: NSViewControllerRepresentable {
    let onSelection: ([PHPickerResult]) -> Void

    func makeNSViewController(context: Context) -> PHPickerViewController {
        let picker = PHPickerViewController(configuration: NotebookFileSources.photoConfiguration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateNSViewController(_ picker: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onSelection: ([PHPickerResult]) -> Void
        init(onSelection: @escaping ([PHPickerResult]) -> Void) { self.onSelection = onSelection }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onSelection(results)
        }
    }
}
#endif
