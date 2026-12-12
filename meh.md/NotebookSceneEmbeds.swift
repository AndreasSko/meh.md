import Foundation
import NoteCore
import UniformTypeIdentifiers

/// A file copied next to a note, and what the note writes for it.
struct NotebookIncludedFile {
    let id: UUID
    let name: String
    let markdown: String
}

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
        let navigation = editorNavigation
        navigation.embedContent = { [weak self] occurrence in
            self?.embedContent(for: occurrence)
        }
        // Captures the note when the drop or paste starts: by the time the
        // files are read, another note may be open.
        navigation.prepareFileInclusion = { [weak self] in
            guard let self, let sourceID = selectedID,
                  let notebookID = replica.catalogSnapshot?.notebookID else { return nil }
            return { [weak self] urls in
                await self?.includeFiles(urls, from: sourceID, notebookID: notebookID)
                    .map(\.markdown) ?? []
            }
        }
        navigation.includeDraggedFiles = { [weak self] in
            self?.includeDraggedFiles()
        }
        navigation.reportError = { [weak self] error in
            self?.errorMessage = error.localizedDescription
        }
        // An editor may already show a note.
        navigation.refreshEmbeds()
    }

    /// What Include File writes: `![](tram.jpg)` for a file, a link for a
    /// note. `tram.jpg` rather than `./tram.jpg` for a file next to the
    /// note, as people write it by hand, unless that would reach another.
    func includeMarkdown(for id: UUID, label: String = "", from sourceID: UUID? = nil) -> String? {
        guard let sourceID = sourceID ?? selectedID,
              let source = replica.linkNotes.first(where: { $0.id == sourceID }),
              let target = replica.linkTargets.first(where: { $0.id == id }),
              let destination = NotebookLinkDestination.make(
                target: target, source: source, kind: .markdown) else { return nil }
        var written = destination
        // Former locations count too: a file once called `tram.jpg` would
        // make the short path reach two files.
        let reached = NotebookLinkResolution.resolved(noteID: target.id, fragment: nil)
        let targets = replica.linkTargets
        if destination.hasPrefix("./"),
           let probe = NotebookLinkParser.parse("![](\(destination.dropFirst(2)))").first,
           NotebookLinkResolver.resolveCurrent(probe, sourceID: source.id, notes: targets) == reached,
           NotebookLinkResolver.resolve(probe, sourceID: source.id, notes: targets) == reached {
            written = String(destination.dropFirst(2))
        }
        var label = label.contains("\n") ? "" : label
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        guard target.isFile else {
            if label.isEmpty { label = (target.name as NSString).deletingPathExtension }
            return "[\(label)](\(written))"
        }
        return "![\(label)](\(written))"
    }

    /// Files dragged from the notebook's own list into the open note.
    /// They stay where they are; the note only points at them.
    func includeDraggedFiles() -> [String]? {
        guard let drag = browserDrag.drag,
              drag.notebookID == replica.catalogSnapshot?.notebookID else { return nil }
        let files = drag.itemIDs.compactMap { id in
            replica.placements.first { $0.item.id == id && !$0.isInTrash }
        }
        guard files.count == drag.itemIDs.count,
              files.allSatisfy({ $0.item.kind == .attachment }) else { return nil }
        let references = files.compactMap { includeMarkdown(for: $0.item.id) }
        return references.isEmpty ? nil : references
    }

    /// Files from another app: copied next to the open note under a name
    /// nothing there uses yet, then referenced. One drop or paste at a
    /// time, since an import holds the notebook.
    func includeFiles(
        _ urls: [URL], from sourceID: UUID, notebookID: UUID, label: String = ""
    ) async -> [NotebookIncludedFile] {
        let previous = fileInclusion
        let task = Task { @MainActor [weak self] () -> [NotebookIncludedFile] in
            await previous?.value
            return await self?.importIncluded(urls, from: sourceID, notebookID: notebookID,
                                              label: label) ?? []
        }
        fileInclusion = Task { _ = await task.value }
        return await task.value
    }

    private func importIncluded(
        _ urls: [URL], from sourceID: UUID, notebookID: UUID, label: String
    ) async -> [NotebookIncludedFile] {
        guard replica.catalogSnapshot?.notebookID == notebookID,
              let note = replica.placements.first(where: {
                  $0.item.id == sourceID && !$0.isInTrash
              }) else { return [] }
        let parentID = note.parentID
        var names: [String] = []
        var named: [URL] = []
        for url in urls where !url.hasDirectoryPath {
            let name = replica.availableName(for: url.lastPathComponent, in: parentID,
                                             alsoTaken: names)
            let target = url.deletingLastPathComponent().appending(path: name)
            if target != url {
                do { try FileManager.default.moveItem(at: url, to: target) } catch {
                    errorMessage = error.localizedDescription
                    return []
                }
            }
            names.append(name)
            named.append(target)
        }
        guard !named.isEmpty else { return [] }
        var plan: NotebookImportPlan?
        do {
            let scanned = try await NotebookImportScanner(attachments: replica.attachments)
                .scan(urls: named)
            plan = scanned
            if !scanned.skippedPaths.isEmpty {
                errorMessage = scanned.entries.isEmpty
                    ? String(localized: "Nothing could be added. Hidden items, links and packages are skipped.")
                    : String(localized: "\(scanned.skippedPaths.count) items were skipped: hidden items, links and packages aren’t added.")
            }
            guard !scanned.entries.isEmpty else { return [] }
            // Unlike Import, this leaves the editor alone: the note isn't
            // part of the import, and the keyboard stays up.
            guard !busy else { throw NotebookReplicaError.busy }
            busy = true
            defer { busy = false }
            try await replica.importMarkdown(scanned, parentID: parentID)
            workspace?.contentDidSave(trigger: "files included")
            // The files are in place either way; only the open note gets
            // the references.
            guard selectedID == sourceID else {
                errorMessage = String(localized: "The files were added next to the note, which was closed before they could be included.")
                return []
            }
            return names.compactMap { name in
                guard let entry = scanned.entries.first(where: {
                    $0.parentID == nil && $0.name == name
                }), let markdown = includeMarkdown(for: entry.id, label: label, from: sourceID)
                else { return nil }
                return NotebookIncludedFile(id: entry.id, name: name, markdown: markdown)
            }
        } catch {
            if let plan { replica.discardUnsavedImport(plan) }
            errorMessage = error.localizedDescription
            return []
        }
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

    /// Tells the workspace which files the open note embeds, whether or
    /// not they show as images or cards, as in Source mode.
    func updateShownFiles() {
        guard let workspace else { return }
        guard let sourceID = selectedID, let text = session?.text,
              MarkdownEmbeds.hasMarker(in: text) else {
            workspace.showFiles([], inScene: sceneID)
            return
        }
        let catalog = embedCatalog
        var ids: Set<UUID> = []
        for occurrence in NotebookLinkParser.parse(text) where occurrence.isEmbed {
            if case .resolved(let id, _) = catalog.lookup.resolve(occurrence, sourceID: sourceID),
               catalog.files[id] != nil {
                ids.insert(id)
            }
        }
        workspace.showFiles(ids, inScene: sceneID)
    }

    private func downloadState(of id: UUID) -> String {
        guard let workspace else { return String(localized: "Downloads when you open it") }
        if workspace.attachmentSync?.downloadingIDs.contains(id) == true {
            return String(localized: "Downloading…")
        }
        if workspace.fileDownloads != .whenOpened, workspace.network.isConstrained {
            return String(localized: "Paused in Low Data Mode")
        }
        return String(localized: "Downloads when you open it")
    }

    /// What a file card says about its download.
    struct EmbedDownloadState: Equatable {
        let downloading: Set<UUID>?
        let lowDataMode: Bool?
        let setting: NotebookFileDownloads?
    }

    var embedDownloadState: EmbedDownloadState {
        EmbedDownloadState(
            downloading: workspace?.attachmentSync?.downloadingIDs,
            lowDataMode: workspace?.network.isConstrained,
            setting: workspace?.fileDownloads)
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
        if !stored {
            // An embed typed since the note opened.
            workspace?.showFiles([file.id], inScene: sceneID, adding: true)
            detail += " · " + downloadState(of: file.id)
        }
        return .file(name: file.name, detail: detail,
                     symbol: NotebookFiles.symbol(for: file.name))
    }
}
