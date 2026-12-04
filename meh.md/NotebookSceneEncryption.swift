import Foundation
import NoteCore
import SwiftUI

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

/// What the encrypt sheet works on.
enum NotebookEncryptTarget: Equatable {
    case note(UUID)
    case folder(UUID)
}

struct NotebookEncryptRequest: Identifiable, Equatable {
    let id = UUID()
    let target: NotebookEncryptTarget
}

/// An encryption change Undo can take back.
struct NotebookEncryptionUndo: Identifiable {
    let id = UUID()
    let message: String
    let undo: @MainActor () async throws -> Void
}

extension NotebookSceneState {
    var encryptionController: NotebookEncryptionController? { workspace?.encryption }

    // MARK: - Opening

    /// Opens a locked note with Face ID when its password is saved here,
    /// otherwise asks for the password.
    func viewLockedNote(_ id: UUID) {
        guard let passwordID = replica.encryption.passwordID(of: id) else { return }
        passwords.unlock(passwordID, noteID: id)
    }

    /// Runs an action that needs this password, asking for it first.
    func withPassword(_ passwordID: UUID, _ action: @escaping @MainActor () async throws -> Void) {
        passwords.withPassword(passwordID) { [self] in
            perform { try await action() }
        }
    }

    func lockNow() {
        #if os(iOS)
        // Back navigation shows a saved copy of the note's text.
        let routes = linkRoutes + [linkRootRoute].compactMap { $0 }
        for route in routes where replica.isEncrypted(route.noteID) {
            linkVisitPreviews[route.id] = nil
        }
        #endif
        Task { [self] in
            let unsaved = if let controller = encryptionController {
                await controller.lockNow(replica)
            } else {
                await replica.lockAll()
            }
            guard let id = unsaved.first else { return }
            errorMessage = String(
                localized: "“\(replica.itemTitle(id))” couldn’t be saved, so it stays open.")
        }
    }

    // MARK: - Encrypting

    func requestEncryption(_ target: NotebookEncryptTarget) {
        encryptRequest = NotebookEncryptRequest(target: target)
    }

    /// Encrypts with the chosen password, saves it here if asked to, and
    /// offers Undo.
    func encrypt(_ target: NotebookEncryptTarget, with choice: NotePasswordChoice,
                 saveOnDevice: Bool) {
        encryptRequest = nil
        let run: @MainActor () async throws -> Void = { [self] in
            switch target {
            case .note(let id):
                try await replica.encrypt(id, with: choice)
                finishEncrypting(replica.encryption.passwordID(of: id), save: saveOnDevice)
                offerUndo(String(localized: "“\(replica.itemTitle(id))” is encrypted")) { [self] in
                    try await replica.removeEncryption(id)
                }
            case .folder(let id):
                let change = try await replica.encryptFolder(id, with: choice)
                finishEncrypting(replica.encryption.folderPassword(id), save: saveOnDevice)
                offerUndo(String(localized: "“\(replica.itemTitle(id))” and its notes are encrypted")) {
                    [self] in try await replica.revertFolderEncryption(change)
                }
            }
        }
        if case .existing(let password) = choice, !replica.isUnlocked(password: password) {
            withPassword(password, run)
        } else {
            perform { try await run() }
        }
    }

    private func finishEncrypting(_ passwordID: UUID?, save: Bool) {
        guard let passwordID, let controller = encryptionController else { return }
        controller.lastUsedPasswordID = passwordID
        guard save else { return }
        do { try controller.save(passwordID, from: replica) } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeEncryption(note id: UUID) {
        guard let password = replica.encryption.passwordID(of: id) else { return }
        withPassword(password) { [self] in
            try await replica.removeEncryption(id)
            offerUndo(String(localized: "“\(replica.itemTitle(id))” is no longer encrypted")) { [self] in
                try await replica.encrypt(id, with: .existing(password))
            }
        }
    }

    func removeEncryption(folder id: UUID) {
        guard let password = replica.encryption.folderPassword(id) else { return }
        withPassword(password) { [self] in
            try await replica.removeFolderEncryption(id)
            offerUndo(String(localized: "“\(replica.itemTitle(id))” is no longer encrypted")) { [self] in
                try await replica.encryptFolder(id, with: .existing(password))
            }
        }
    }

    private func offerUndo(_ message: String, undo: @escaping @MainActor () async throws -> Void) {
        let offer = NotebookEncryptionUndo(message: message, undo: undo)
        encryptionUndo = offer
        AccessibilityNotification.Announcement("\(message). Undo available.").post()
        #if os(iOS)
        let isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
        #else
        let isVoiceOverRunning = NSWorkspace.shared.isVoiceOverEnabled
        #endif
        guard !isVoiceOverRunning else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.encryptionUndo?.id == offer.id { self?.encryptionUndo = nil }
        }
    }

    func undoEncryptionChange() {
        guard let offer = encryptionUndo else { return }
        encryptionUndo = nil
        perform { try await offer.undo() }
    }
}
