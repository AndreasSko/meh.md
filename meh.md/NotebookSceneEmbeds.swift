import Foundation
import NoteCore
import UniformTypeIdentifiers

/// What the catalog says about files, for the embeds of the open note.
/// Built once per catalog change; typing asks for it on every keystroke.
struct NotebookEmbedCatalog {
    let heads: Set<String>
    let lookup: NotebookLinkResolver.Lookup
    let files: [UUID: NotebookLinkNote]
    let trashedNames: Set<String>
}

extension NotebookSceneState {
    func configureEmbeds() {
        editorNavigation.embedContent = { [weak self] occurrence in
            self?.embedContent(for: occurrence)
        }
        // An editor may already show a note.
        editorNavigation.refreshEmbeds()
    }

    private var embedCatalog: NotebookEmbedCatalog {
        let heads = replica.searchRevision.catalogHeads
        if let cached = cachedEmbedCatalog, cached.heads == heads { return cached }
        embedContents = [:]
        let targets = replica.linkTargets
        let catalog = NotebookEmbedCatalog(
            heads: heads,
            lookup: NotebookLinkResolver.Lookup(notes: targets),
            files: Dictionary(uniqueKeysWithValues: targets.filter(\.isFile).map { ($0.id, $0) }),
            trashedNames: Set(replica.placements.filter {
                $0.item.kind == .attachment && $0.isInTrash && !$0.item.isPermanentlyDeleted
            }.map { $0.displayName.precomposedStringWithCanonicalMapping }))
        cachedEmbedCatalog = catalog
        return catalog
    }

    func embedContent(for occurrence: NotebookLinkOccurrence) -> MarkdownEmbedContent? {
        guard let sourceID = selectedID else { return nil }
        let catalog = embedCatalog
        let written = NotebookLinkResolver.path(of: occurrence)
        let writtenName = (written as NSString).lastPathComponent
        switch catalog.lookup.resolve(occurrence, sourceID: sourceID) {
        case .resolved(let id, _):
            guard let file = catalog.files[id] else { return nil }
            if let cached = embedContents[id] { return cached }
            let content = content(for: file)
            embedContents[id] = content
            return content
        case .ambiguous:
            return .missing(name: writtenName,
                            reason: String(localized: "Several files match. Use its folder."))
        case .external:
            return nil
        case .missing, .unsupported:
            guard URL(string: occurrence.destination)?.scheme == nil,
                  !writtenName.isEmpty else { return nil }
            let inTrash = catalog.trashedNames.contains(
                writtenName.precomposedStringWithCanonicalMapping)
            return .missing(name: writtenName, reason: inTrash
                            ? String(localized: "In Trash")
                            : String(localized: "File not found"))
        }
    }

    /// A download finished or started: what a file shows may change.
    func embedFilesChanged() {
        embedContents = [:]
        editorNavigation.refreshEmbeds()
    }

    private func content(for file: NotebookLinkNote) -> MarkdownEmbedContent? {
        guard let descriptor = replica.attachmentDescriptor(for: file.id) else { return nil }
        let stored = replica.attachments.contains(descriptor)
        let isImage = UTType(filenameExtension: (file.name as NSString).pathExtension)?
            .conforms(to: .image) == true
        if stored, isImage, let url = try? replica.attachments.fileURL(for: descriptor) {
            let size: CGSize?
            if let cached = embedImageSizes[descriptor.content.sha256] {
                size = cached
            } else {
                size = MarkdownEmbeds.pixelSize(of: url)
                embedImageSizes[descriptor.content.sha256] = size
            }
            if let size { return .image(url: url, pixelSize: size, name: file.name) }
        }
        var detail = NotebookFiles.summary(name: file.name, content: descriptor.content)
        if !stored { detail += " · " + String(localized: "Downloads when you open it") }
        return .file(name: file.name, detail: detail,
                     symbol: NotebookFiles.symbol(for: file.name))
    }
}
