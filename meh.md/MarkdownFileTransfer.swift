import Foundation
import NoteCore
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Files dropped or pasted into a note. A file or image without real text
/// beside it becomes an attachment next to the note; real text pastes as
/// text. Finder and Safari add a file's own name or address as text, which
/// doesn't count.
enum MarkdownFileTransfer {
    /// Types that carry text someone means to paste. Files such as
    /// `Budget.csv` register their own type instead.
    static let textTypes: Set<String> = Set([
        UTType.plainText, .utf8PlainText, .utf16PlainText, .utf16ExternalPlainText,
        .rtf, .rtfd, .flatRTFD, .html,
    ].map(\.identifier))

    /// Whether text that came with files only names them.
    static func isOnlyAddress(_ text: String, names: [String]) -> Bool {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return true }
        return lines.allSatisfy { line in
            names.contains(line)
                || (line.hasPrefix("/") && names.contains((line as NSString).lastPathComponent))
                || (!line.contains(" ") && URL(string: line)?.scheme != nil)
        }
    }

    /// What goes into the note: one reference per line, on lines of
    /// their own so each shows as an image or card.
    static func snippet(_ parts: [String], replacing range: NSRange, in text: String) -> String {
        NotebookLinkDestination.ownLines(parts, replacing: range, in: text)
    }

    /// Apps may stop offering what they copied, such as Photos once it quits.
    struct UnreadableFile: LocalizedError {
        var errorDescription: String? {
            String(localized: "The file couldn’t be read. Copy or drag it again.")
        }
    }

    /// A folder of its own for each file, so two files of the same name
    /// can arrive together. The scene renames them before importing.
    nonisolated static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Included Files", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    nonisolated static func removeTemporary(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    static func fileName(suggested: String?, type: UTType?) -> String {
        let isImage = type?.conforms(to: .image) == true
        var name = suggested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        name = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name.hasPrefix(".") {
            name = isImage ? String(localized: "Pasted Image") : String(localized: "File")
        }
        if (name as NSString).pathExtension.isEmpty,
           let ext = type?.preferredFilenameExtension {
            name += "." + ext
        }
        return name
    }
}

extension MarkdownFileTransfer {
    /// The type to copy an item as, or nil when it is text.
    static func fileType(of provider: NSItemProvider) -> UTType? {
        provider.registeredContentTypes.first { type in
            !textTypes.contains(type.identifier) && !type.isDynamic
                && type != .url && type != .fileURL && type.conforms(to: .data)
        }
    }

    static func hasText(_ provider: NSItemProvider) -> Bool {
        provider.registeredTypeIdentifiers.contains(where: textTypes.contains)
    }

    /// Text beside a file counts only when it says more than the file's
    /// name or address.
    static func hasRealText(_ provider: NSItemProvider) async -> Bool {
        guard hasText(provider), provider.canLoadObject(ofClass: NSString.self) else { return false }
        let text: String? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                continuation.resume(returning: (object as? NSString).map(String.init))
            }
        }
        guard let text else { return false }
        return !isOnlyAddress(text, names: [provider.suggestedName].compactMap { $0 })
    }

    static func load(_ provider: NSItemProvider, as type: UTType) async throws -> URL {
        let folder = try temporaryFolder()
        let name = fileName(suggested: provider.suggestedName, type: type)
        do {
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                    guard let url else {
                        continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                        return
                    }
                    do {
                        let target = folder.appending(path: name)
                        try FileManager.default.copyItem(at: url, to: target)
                        continuation.resume(returning: target)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

#if os(macOS)
extension MarkdownFileTransfer {
    enum Source {
        case file(URL)
        case image(Data, type: UTType)
    }

    /// Files and images on a pasteboard, or nil when it holds real text.
    static func sources(on pasteboard: NSPasteboard) -> [Source]? {
        let urls = (pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []).filter { !$0.hasDirectoryPath }
        if let text = pasteboard.string(forType: .string),
           !isOnlyAddress(text, names: urls.flatMap { [$0.path, $0.absoluteString,
                                                          $0.lastPathComponent] }) {
            return nil
        }
        if !urls.isEmpty { return urls.map(Source.file) }
        // In the order the app offers them, so a JPEG stays a JPEG.
        for type in pasteboard.types ?? [] {
            guard let uti = UTType(type.rawValue), !uti.isDynamic, uti.conforms(to: .image),
                  let data = pasteboard.data(forType: type) else { continue }
            guard uti == .tiff else { return [.image(data, type: uti)] }
            if let png = NSBitmapImageRep(data: data)?
                .representation(using: .png, properties: [:]) {
                return [.image(png, type: .png)]
            }
        }
        return nil
    }

    static var imageTypes: [NSPasteboard.PasteboardType] {
        NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }
    }

    static func write(_ sources: [Source]) throws -> [URL] {
        var written: [URL] = []
        do {
            for source in sources {
                let folder = try temporaryFolder()
                switch source {
                case .file(let url):
                    let target = folder.appending(path: url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: target)
                    written.append(target)
                case .image(let data, let type):
                    let target = folder.appending(path: fileName(suggested: nil, type: type))
                    try data.write(to: target)
                    written.append(target)
                }
            }
        } catch {
            removeTemporary(written)
            throw error
        }
        return written
    }
}
#endif

extension MarkdownTextView {
    /// Adds files to the notebook, then writes their references where the
    /// drop or paste happened, or after the selection if the text moved on.
    func includeFiles(_ load: @escaping () async throws -> [URL], at range: NSRange) -> Bool {
        guard isEditable, let navigation = markdownLinkNavigation,
              let include = navigation.prepareFileInclusion?() else { return false }
        #if os(macOS)
        let expected = string
        #else
        let expected = text ?? ""
        #endif
        Task { @MainActor [weak self] in
            let urls: [URL]
            do {
                urls = try await load()
            } catch {
                navigation.reportError?(MarkdownFileTransfer.UnreadableFile())
                return
            }
            defer { MarkdownFileTransfer.removeTemporary(urls) }
            let parts = await include(urls)
            guard let self, !parts.isEmpty else { return }
            self.insertIncluded(parts, at: range, expected: expected)
        }
        return true
    }

    @discardableResult
    func insertIncluded(
        _ parts: [String], at range: NSRange, expected: String
    ) -> MarkdownIncludedInsertion? {
        #if os(macOS)
        let current = string
        let selection = selectedRange()
        #else
        let current = text ?? ""
        let selection = selectedRange
        #endif
        // Edits made meanwhile could have moved the spot or selected text
        // that isn't the user's to lose.
        let target = current.literallyEquals(expected) ? range
            : NSRange(location: NSMaxRange(selection), length: 0)
        let replacement = MarkdownFileTransfer.snippet(parts, replacing: target, in: current)
        let change = MarkdownEditingChange(
            range: target, replacement: replacement,
            selection: NSRange(location: target.location + replacement.utf16.count, length: 0))
        guard insertNoteLink(change, expected: current) else { return nil }
        return MarkdownIncludedInsertion(
            location: target.location, inserted: replacement,
            replaced: (current as NSString).substring(with: target))
    }

    /// Puts back what an inclusion replaced, if its text is still where it
    /// was written. Leaves the note alone otherwise: a search could find a
    /// copy of it instead.
    func revertIncluded(_ insertion: MarkdownIncludedInsertion) -> Bool {
        #if os(macOS)
        let current = string
        #else
        let current = text ?? ""
        #endif
        let text = current as NSString
        let range = NSRange(location: insertion.location, length: insertion.inserted.utf16.count)
        guard NSMaxRange(range) <= text.length,
              text.substring(with: range) == insertion.inserted else { return false }
        let change = MarkdownEditingChange(
            range: range, replacement: insertion.replaced,
            selection: NSRange(location: range.location + insertion.replaced.utf16.count,
                               length: 0))
        return insertNoteLink(change, expected: current)
    }
}

/// Text an inclusion wrote, and the text it replaced, so Undo can swap
/// them back.
struct MarkdownIncludedInsertion: Equatable {
    let location: Int
    let inserted: String
    let replaced: String
}
