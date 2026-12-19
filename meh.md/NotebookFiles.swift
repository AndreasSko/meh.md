import NoteCore
import SwiftUI
import UniformTypeIdentifiers

/// Files such as PDFs kept beside notes.
enum NotebookFiles {
    /// "PDF document · 2.4 MB", the second line of a file's row.
    static func summary(name: String, content: NotebookAttachmentContent) -> String {
        let size = ByteCountFormatter.string(fromByteCount: content.byteCount, countStyle: .file)
        guard let kind = UTType(filenameExtension: (name as NSString).pathExtension)?
            .localizedDescription else { return size }
        // Some system descriptions start lowercase, such as for CSV.
        return "\(kind.prefix(1).uppercased() + kind.dropFirst()) · \(size)"
    }

    static func deletionMessage(_ selection: NotebookDeletionSelection) -> String {
        let counts = deletionCounts(selection.items.map(\.kind))
        let names = selection.items.prefix(5).map(\.name).joined(separator: ", ")
        let remainder = selection.items.count > 5 ? ", …" : ""
        return String(localized: "This permanently deletes \(counts) (\(names)\(remainder)) from all synced devices.")
    }

    /// "2 notes, 1 file and 1 folder", for a deletion's confirmation.
    static func deletionCounts(_ kinds: [NotebookItemKind]) -> String {
        let parts: [(NotebookItemKind, String, String)] = [
            (.note, String(localized: "note"), String(localized: "notes")),
            (.attachment, String(localized: "file"), String(localized: "files")),
            (.folder, String(localized: "folder"), String(localized: "folders")),
        ]
        let counts = parts.compactMap { kind, one, many -> String? in
            let count = kinds.count { $0 == kind }
            return count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
        }
        guard let last = counts.last else { return "" }
        return counts.count == 1 ? last
            : counts.dropLast().joined(separator: ", ") + String(localized: " and ") + last
    }

    /// What a rename selects: the name without its extension, as Finder
    /// does, so typing keeps ".pdf".
    static func baseNameRange(in name: String) -> Range<String.Index> {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return name.startIndex..<name.endIndex
        }
        return name.startIndex..<dot
    }

    /// The symbol for a file in Files, from its extension.
    static func symbol(for name: String) -> String {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension)
        else { return "doc" }
        let symbols: [(UTType, String)] = [
            (.pdf, "doc.richtext"), (.image, "photo"), (.movie, "film"),
            (.audio, "waveform"), (.archive, "doc.zipper"),
            (.spreadsheet, "tablecells"), (.commaSeparatedText, "tablecells"),
            (.tabSeparatedText, "tablecells"),
            (.presentation, "rectangle.on.rectangle.angled"),
            (.sourceCode, "chevron.left.forwardslash.chevron.right"),
            (.text, "doc.plaintext"),
        ]
        return symbols.first { type.conforms(to: $0.0) }?.1 ?? "doc"
    }
}

extension NotebookSceneState {
    /// Shows a file in Quick Look, downloading it first if it isn't here.
    /// Opened from a note, a large download in Low Data Mode asks first:
    /// beside its card or link when that is on screen, else in an alert.
    func openAttachment(_ id: UUID, fromNote: Bool = false,
                        near occurrence: NotebookLinkOccurrence? = nil) {
        guard openingFileID == nil else { return }
        if fromNote, workspace?.asksBeforeDownloading(id) == true,
           let descriptor = replica.attachmentDescriptor(for: id),
           let name = replica.placements.first(where: { $0.item.id == id })?.displayName {
            let pending = NotebookPendingDownload(
                id: id, name: name, byteCount: descriptor.content.byteCount)
            let presented = occurrence.flatMap { occurrence in
                editorNavigation.presentNearLink?(occurrence) { close in
                    AnyView(NotebookDownloadConfirmation(download: pending, close: close) {
                        [weak self] in self?.openAttachment(id)
                    })
                }
            } ?? false
            if !presented { pendingDownload = pending }
            return
        }
        openingFileID = id
        Task { @MainActor in
            defer { openingFileID = nil }
            do {
                try await workspace?.downloadAttachment(id)
                quickLookURL = try await replica.attachmentPreviewURL(for: id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    #if os(iOS)
    /// The share sheet with a copy named like the file.
    func shareAttachment(_ id: UUID) {
        guard openingFileID == nil else { return }
        openingFileID = id
        Task { @MainActor in
            defer { openingFileID = nil }
            do {
                try await workspace?.downloadAttachment(id)
                let preview = try await replica.attachmentPreviewURL(for: id)
                // A copy of its own: opening the file again replaces the
                // preview while a share extension may still read it.
                let shareID = UUID()
                let folder = FileManager.default.temporaryDirectory
                    .appending(path: "meh.md-shares/\(shareID.uuidString)")
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true)
                let url = folder.appending(path: preview.lastPathComponent)
                try FileManager.default.copyItem(at: preview, to: url)
                sharedFile = NotebookSharedFile(id: shareID, url: url)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
    #endif

    func isDownloadingFile(_ id: UUID) -> Bool {
        openingFileID == id || workspace?.attachmentSync?.downloadingIDs.contains(id) == true
    }

    /// Why the sync storage refused this file, if it did.
    func uploadFailure(_ id: UUID) -> String? {
        workspace?.attachmentSync?.failedUploads[id]
    }
}

/// A file's icon in Files, Trash and folder pages.
struct NotebookFileIcon: View {
    let name: String

    var body: some View {
        // As wide as a note's icon, so names line up and a wide symbol
        // such as a photo doesn't stand out.
        Image(systemName: NotebookFiles.symbol(for: name))
            .symbolRenderingMode(.hierarchical)
            .frame(width: 22)
    }
}

/// After a file's name: a spinner while it downloads, a warning when the
/// sync storage refused it, and a quiet arrow while it is only in the sync
/// storage.
struct NotebookFileState: View {
    let scene: NotebookSceneState
    let id: UUID

    var body: some View {
        if scene.isDownloadingFile(id) {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Downloading")
        } else if let reason = scene.uploadFailure(id) {
            // Its menu and the sync details say why.
            Image(systemName: "exclamationmark.triangle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Couldn’t upload")
                .accessibilityValue(reason)
                .help("Couldn’t upload: \(reason)")
                .accessibilityIdentifier("notebook-file-upload-failed")
        } else if !scene.replica.isAttachmentStored(id) {
            // The mark iOS Files shows for a file only in iCloud; a status,
            // not a button.
            Image(systemName: scene.workspace?.syncStorage == .s3
                ? "arrow.down.circle" : "icloud.and.arrow.down")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Not downloaded")
                .accessibilityHint("Downloads when you open it")
                .help("Downloads when you open it")
        }
    }
}

/// A file's name that shortens before its extension, as Finder does:
/// "Boarding pa….pdf" still says what kind of file it is.
struct NotebookFileName: View {
    let name: String

    var body: some View {
        let ext = (name as NSString).pathExtension
        if ext.isEmpty || ext.count + 1 >= name.count {
            Text(name).lineLimit(1)
        } else {
            HStack(spacing: 0) {
                Text(name.dropLast(ext.count + 1)).lineLimit(1).truncationMode(.tail)
                Text("." + ext).lineLimit(1).fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
        }
    }
}

/// Files still to upload, or that couldn't be, in the sync details. Note
/// sync can be done while a large file still uploads, so this says so.
struct NotebookFileSyncStatusView: View {
    let workspace: NotebookWorkspace

    var body: some View {
        let files = workspace.attachmentSync
        let failed = (files?.failedUploads ?? [:]).sorted { name($0.key) < name($1.key) }
        let waiting = max(0, (files?.pendingUploadCount ?? 0) - failed.count)
        let error = workspace.attachmentSyncError ?? files?.lastError
        if files?.uploadingID != nil || waiting > 0 || !failed.isEmpty || error != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let id = files?.uploadingID {
                    HStack(spacing: 6) {
                        Text("Uploading “\(name(id))”…")
                        ProgressView().controlSize(.mini)
                    }
                    if waiting > 1 {
                        Text("\(waiting - 1) more files waiting to upload")
                    }
                } else if waiting > 0 {
                    Text(waiting == 1 ? String(localized: "1 file waiting to upload")
                         : String(localized: "\(waiting) files waiting to upload"))
                }
                if !failed.isEmpty {
                    Label(failed.count == 1 ? String(localized: "1 file couldn’t upload")
                          : String(localized: "\(failed.count) files couldn’t upload"),
                          systemImage: "exclamationmark.triangle")
                    ForEach(failed, id: \.key) { id, reason in
                        Text(verbatim: "\(name(id)) · \(reason)")
                            .font(.caption)
                    }
                }
                if let error {
                    Label("Files paused: \(error)", systemImage: "exclamationmark.triangle")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("notebook-sync-file-status")
        }
    }

    private func name(_ id: UUID) -> String {
        workspace.replica?.placements.first { $0.item.id == id }?.displayName
            ?? String(localized: "File")
    }
}

/// A large file waiting for a yes before it downloads in Low Data Mode.
struct NotebookPendingDownload: Identifiable, Equatable {
    let id: UUID
    let name: String
    let byteCount: Int64

    var message: String {
        String(localized: "\(name) is \(storageBytes(byteCount)).")
    }
}

/// Asks before a large download in Low Data Mode, in a popover beside the
/// file's card or link.
struct NotebookDownloadConfirmation: View {
    let download: NotebookPendingDownload
    let close: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Download in Low Data Mode?")
                .font(.headline)
            Text(download.message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.bottom, 8)
            HStack {
                Button {
                    close()
                } label: {
                    Text("Not Now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button {
                    close()
                    confirm()
                } label: {
                    Text("Download").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("notebook-download-confirm")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 260)
        .padding(16)
    }
}

/// The same question as an alert, when the link isn't on screen to point
/// at, as after choosing between files of the same name.
struct NotebookDownloadConfirmationAlert: ViewModifier {
    let scene: NotebookSceneState

    func body(content: Content) -> some View {
        content.alert(
            "Download in Low Data Mode?",
            isPresented: Binding(
                get: { scene.pendingDownload != nil },
                set: { if !$0 { scene.pendingDownload = nil } }
            ),
            presenting: scene.pendingDownload
        ) { download in
            Button("Not Now", role: .cancel) {}
            Button("Download") { scene.openAttachment(download.id) }
        } message: { download in
            Text(download.message)
        }
    }
}
