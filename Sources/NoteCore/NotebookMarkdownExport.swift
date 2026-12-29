import Foundation

/// A portable Markdown tree. Selection includes descendants and keeps ancestors,
/// except a single imported root whose contents form the exported root. Resolved
/// links are translated only when their exported destinations change.
public enum NotebookMarkdownExport {
    /// The initial notice needs only a size check. On retry, identify
    /// damaged copies too, even when their size still matches.
    @concurrent public static func downloadsNeeded(
        _ placements: [NotebookPlacement], in store: NotebookAttachmentStore,
        verifyingContents: Bool
    ) async throws -> [UUID] {
        try placements.compactMap { placement in
            try Task.checkCancellation()
            guard !placement.isInTrash, let content = placement.item.attachment else { return nil }
            let descriptor = NotebookAttachmentDescriptor(id: placement.item.id, content: content)
            guard store.contains(descriptor) else { return descriptor.id }
            if verifyingContents {
                do {
                    try store.verify(descriptor)
                } catch NotebookAttachmentError.checksumMismatch, NotebookAttachmentError.missing {
                    return descriptor.id
                }
            }
            return nil
        }
    }

    /// Supply live link descriptors to include historical location resolution.
    /// Pass an attachment store to include the selected files.
    /// Backups set `preserveSource` to retain the exact source text and tree.
    public static func makeWrapper(
        placements: [NotebookPlacement], notes: [NoteSnapshot],
        selectedIDs: Set<UUID>, originalLinkNotes: [NotebookLinkNote]? = nil,
        attachments: NotebookAttachmentStore? = nil, preserveSource: Bool = false
    ) throws -> FileWrapper {
        let active = placements.filter { !$0.isInTrash }
        var children = Dictionary(grouping: active, by: \.parentID)
        for parent in children.keys {
            children[parent]!.sort { lhs, rhs in
                // Keep attachment paths intact when adding .md to a note
                // would take a file's name. Note links can be rewritten.
                if (lhs.item.kind == .attachment) != (rhs.item.kind == .attachment) {
                    return lhs.item.kind == .attachment
                }
                if attachments != nil, lhs.item.kind != rhs.item.kind {
                    return lhs.item.kind == .folder
                }
                return lhs.item.id.uuidString < rhs.item.id.uuidString
            }
        }
        let snapshots = Dictionary(grouping: notes, by: \.noteID)
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.item.id, $0) })
        func folderPath(_ parent: UUID?) -> String {
            guard let parent, let placement = byID[parent] else { return "" }
            let ancestor = folderPath(placement.parentID)
            return ancestor.isEmpty ? placement.displayName
                : ancestor + "/" + placement.displayName
        }
        let originalNotes = originalLinkNotes ?? active.filter {
            $0.item.kind == .note || (attachments != nil && $0.item.kind == .attachment)
        }.map { placement in
            let rootID = placement.item.importRootID
            return NotebookLinkNote(
                id: placement.item.id, name: placement.displayName,
                path: folderPath(placement.parentID), rootID: rootID,
                rootPath: rootID.map { folderPath($0) }, isFile: placement.item.kind == .attachment)
        }
        // An imported vault can be exported as a standalone Markdown tree.
        // Other selections keep ancestors, as in the existing export contract.
        let selectedRoot = !preserveSource && selectedIDs.count == 1 ? selectedIDs.first.flatMap { byID[$0] } : nil
        let exportRoot = selectedRoot.flatMap { placement in
            placement.item.kind == .folder && placement.item.importRootID == placement.item.id
                ? placement.item.id : nil
        }
        var exportedTargets: [NotebookLinkNote] = []
        var exportedFiles: [UUID: FileWrapper] = [:]
        var exportedTexts: [UUID: String] = [:]
        func build(_ parent: UUID?, inherited: Bool) throws -> FileWrapper {
            var files: [String: FileWrapper] = [:]
            var used = Set<String>()
            for placement in children[parent] ?? [] {
                let id = placement.item.id
                let selected = inherited || selectedIDs.contains(id)
                let wrapper: FileWrapper
                var name = placement.displayName
                if placement.item.kind == .folder {
                    wrapper = try build(id, inherited: selected)
                    guard selected || !(wrapper.fileWrappers ?? [:]).isEmpty else { continue }
                } else if placement.item.kind == .attachment {
                    guard selected, let attachments else { continue }
                    guard let content = placement.item.attachment else {
                        throw NotebookAttachmentError.missing(id)
                    }
                    try Task.checkCancellation()
                    let descriptor = NotebookAttachmentDescriptor(id: id, content: content)
                    try attachments.verify(descriptor)
                    // Stored files are immutable. Map them to avoid buffering the
                    // entire notebook's attachments in memory at once.
                    let url = try attachments.fileURL(for: descriptor)
                    wrapper = FileWrapper(regularFileWithContents:
                        try Data(contentsOf: url, options: .alwaysMapped))
                } else {
                    guard selected else { continue }
                    guard let matches = snapshots[id], matches.count == 1 else {
                        throw NotebookMarkdownPublisherError.missingNote(id)
                    }
                    let document = try NoteDocument(snapshot: matches[0])
                    let text = try document.text
                    wrapper = FileWrapper(regularFileWithContents: Data(text.utf8))
                    exportedTexts[id] = text
                    if !name.lowercased().hasSuffix(".md") && !name.lowercased().hasSuffix(".markdown") {
                        name += ".md"
                    }
                }
                if wrapper.isRegularFile { exportedFiles[id] = wrapper }
                let original = name
                var attempt = 0
                while used.contains(NotebookName.collisionKey(name)) || name.utf8.count > 255 {
                    attempt += 1
                    name = NotebookName.collisionName(original, id: id, attempt: attempt)
                }
                try NotebookName.validate(name)
                used.insert(NotebookName.collisionKey(name))
                files[name] = wrapper
            }
            return FileWrapper(directoryWithFileWrappers: files)
        }
        let result = try build(exportRoot, inherited: exportRoot != nil)
        guard !preserveSource else { return result }
        let fileIDs = Dictionary(uniqueKeysWithValues: exportedFiles.map { (ObjectIdentifier($0.value), $0.key) })
        func collect(_ wrapper: FileWrapper, path: String) {
            for (name, child) in wrapper.fileWrappers ?? [:] {
                if child.isDirectory {
                    collect(child, path: path.isEmpty ? name : path + "/" + name)
                } else if let id = fileIDs[ObjectIdentifier(child)] {
                    exportedTargets.append(NotebookLinkNote(
                        id: id, name: name, path: path, isFile: byID[id]?.item.kind == .attachment))
                }
            }
        }
        collect(result, path: "")
        let exportedByID = Dictionary(uniqueKeysWithValues: exportedTargets.map { ($0.id, $0) })
        let originalLookup = NotebookLinkResolver.Lookup(notes: originalNotes)
        let exportedLookup = NotebookLinkResolver.Lookup(notes: exportedTargets)
        var rewrittenTexts: [UUID: String] = [:]
        for source in exportedTargets {
            guard let text = exportedTexts[source.id] else { continue }
            let edits = NotebookLinkRewriter.rewrites(
                in: text, source: source,
                meant: { occurrence in
                    guard case .resolved(let id, let fragment) = originalLookup.resolve(
                        occurrence, sourceID: source.id) else { return nil }
                    return (id, fragment)
                },
                target: { exportedByID[$0] },
                reaches: { exportedLookup.resolve($0, sourceID: source.id) == $1 }
            ).map { ($0.range, $0.destination) }
            let rewritten = NSMutableString(string: text)
            for (range, destination) in edits.sorted(by: { $0.0.location > $1.0.location }) {
                rewritten.replaceCharacters(in: range, with: destination)
            }
            if !edits.isEmpty {
                // Replace only the exported copy; snapshots remain untouched.
                rewrittenTexts[source.id] = rewritten as String
            }
        }
        func rewrittenWrapper(_ wrapper: FileWrapper) -> FileWrapper {
            if let id = fileIDs[ObjectIdentifier(wrapper)], let text = rewrittenTexts[id] {
                return FileWrapper(regularFileWithContents: Data(text.utf8))
            }
            guard wrapper.isDirectory else { return wrapper }
            return FileWrapper(directoryWithFileWrappers:
                (wrapper.fileWrappers ?? [:]).mapValues(rewrittenWrapper))
        }
        return rewrittenWrapper(result)
    }
}
