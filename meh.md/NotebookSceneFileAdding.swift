import Foundation
import NoteCore
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Files Include File just brought in from Photos or Files.
struct NotebookFileAddedNotice: Identifiable, Equatable {
    let id = UUID()
    let noteID: UUID
    let fileIDs: [UUID]
    let message: String
    let insertion: MarkdownIncludedInsertion
}

extension NotebookSceneState {
    /// Copies new files next to the note Include File was opened from and
    /// writes them where the caret was, as a drop there would.
    func addFiles(_ load: @escaping () async throws -> [URL],
                  request: NotebookLinkInsertionRequest) {
        fileInsertion = nil
        guard let notebookID = replica.catalogSnapshot?.notebookID else { return }
        Task { @MainActor [weak self] in
            let urls: [URL]
            do {
                urls = try await load()
            } catch {
                self?.errorMessage = MarkdownFileTransfer.UnreadableFile().localizedDescription
                return
            }
            defer { MarkdownFileTransfer.removeTemporary(urls) }
            guard let self, !urls.isEmpty else { return }
            let files = await includeFiles(
                urls, from: request.sourceID, notebookID: notebookID,
                label: urls.count == 1 ? request.label : "")
            guard !files.isEmpty else { return }
            guard selectedID == request.sourceID else {
                errorMessage = String(localized: "The files were added next to the note, which was closed before they could be included.")
                return
            }
            guard let insertion = editorNavigation.insertIncluded?(
                files.map(\.markdown), request.range, request.text)
            else {
                errorMessage = String(localized: "The files were added next to the note but couldn’t be included. Include them from Include File.")
                return
            }
            offerUndo(for: NotebookFileAddedNotice(
                noteID: request.sourceID, fileIDs: files.map(\.id),
                message: addedMessage(files),
                insertion: insertion))
        }
    }

    /// Names the folder the files landed in, which the note may have
    /// left while they were copied.
    private func addedMessage(_ files: [NotebookIncludedFile]) -> String {
        let parentID = files.first.flatMap { file in
            replica.placements.first { $0.item.id == file.id }?.parentID
        }
        let folder = parentID.flatMap { id in
            replica.placements.first { $0.item.id == id }?.displayName
        } ?? String(localized: "Top Level")
        if files.count == 1, let file = files.first {
            return String(localized: "Added “\(file.name)” to \(folder)")
        }
        return String(localized: "Added \(files.count) files to \(folder)")
    }

    /// As with Trash, VoiceOver users keep the notice until they move on.
    private func offerUndo(for notice: NotebookFileAddedNotice) {
        fileAddedNotice = notice
        AccessibilityNotification.Announcement(String(localized: "\(notice.message). Undo available.")).post()
        #if os(iOS)
        let isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
        #else
        let isVoiceOverRunning = NSWorkspace.shared.isVoiceOverEnabled
        #endif
        // UI tests on a slow runner can take longer than that to reach Undo.
        let keepsNotice = ProcessInfo.processInfo.environment["MEH_KEEP_NOTICES"] == "1"
        guard !isVoiceOverRunning, !keepsNotice else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.fileAddedNotice?.id == notice.id { self?.fileAddedNotice = nil }
        }
    }

    /// Takes the references out of the note and moves the files to Trash,
    /// where they can still be found if Undo was a mistake.
    func undoAddingFiles() {
        guard let notice = fileAddedNotice, selectedID == notice.noteID, !busy else { return }
        fileAddedNotice = nil
        // A reference edited since stays, and so do its files.
        guard editorNavigation.revertIncluded?(notice.insertion) == true else {
            errorMessage = String(localized: "The note changed after the files were added, so they stay.")
            return
        }
        // Only the files change; the note saves as typing does, and the
        // keyboard stays up.
        perform { [self] in
            _ = try await replica.trashItems(notice.fileIDs)
        }
    }
}

/// Names the files Include File just added and where they went.
struct NotebookFileAddedBar: View {
    let scene: NotebookSceneState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // Trash Undo and link updates, which show in the same place,
            // come first.
            if let notice = scene.fileAddedNotice, scene.undoableTrashedNote == nil,
               scene.linkUpdateNotice == nil {
                NotebookToast(identifier: "notebook-file-added-bar",
                              canUndo: true, isEnabled: !scene.busy,
                              undo: scene.undoAddingFiles,
                              dismiss: { scene.fileAddedNotice = nil }) {
                    Label(notice.message, systemImage: "paperclip")
                        .truncationMode(.middle)
                }
                .transition(reduceMotion ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeInOut : .bouncy, value: scene.fileAddedNotice?.id)
    }
}
