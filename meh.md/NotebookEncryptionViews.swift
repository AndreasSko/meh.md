import LocalAuthentication
import NoteCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Names

extension NotebookReplica {
    /// The name a note or folder shows in messages.
    func itemTitle(_ id: UUID) -> String {
        guard let placement = placements.first(where: { $0.item.id == id }) else { return "" }
        return placement.item.kind == .note
            ? NotebookNoteName.title(from: placement.displayName) : placement.displayName
    }

    /// Names what a password opens, the way people know it: “Gift ideas
    /// and Journal”. Notes in an encrypted folder go by the folder's name.
    func passwordName(_ passwordID: UUID) -> String {
        let items = items(using: passwordID)
        let names = (items.folders + items.notes).map(itemTitle)
            .filter { !$0.isEmpty }.sorted()
        switch names.count {
        case 0: return String(localized: "Not used yet")
        case 1, 2: return names.formatted(.list(type: .and))
        default: return String(localized: "\(names[0]) and \(names.count - 1) more")
        }
    }
}

// MARK: - Password prompts

/// A password to enter before something can happen.
struct NotebookPasswordPrompt: Identifiable {
    let id = UUID()
    let passwordID: UUID
    /// The note that is opened, for messages.
    let noteID: UUID?
    let then: (@MainActor () -> Void)?
    var failed = false
}

/// Asks for a password, or uses Face ID when it is saved here, before an
/// action that needs it. Windows and Settings each have one.
@MainActor
@Observable
final class NotebookPasswordActions {
    let replica: NotebookReplica
    let controller: NotebookEncryptionController?
    var prompt: NotebookPasswordPrompt?
    var promptText = ""
    var forgottenPasswordID: UUID?
    /// The note the forgotten password was asked for, to name it.
    var forgottenNoteID: UUID?
    var errorMessage: String?

    init(replica: NotebookReplica, controller: NotebookEncryptionController?) {
        self.replica = replica
        self.controller = controller
    }

    /// Unlocks a password to open a note.
    func unlock(_ passwordID: UUID, noteID: UUID?) {
        request(passwordID, noteID: noteID, then: nil)
    }

    /// Runs `action` once the password is unlocked here.
    func withPassword(_ passwordID: UUID, _ action: @escaping @MainActor () -> Void) {
        if replica.isUnlocked(password: passwordID) {
            action()
        } else {
            request(passwordID, noteID: nil, then: action)
        }
    }

    private func request(_ passwordID: UUID, noteID: UUID?, then: (@MainActor () -> Void)?) {
        Task { @MainActor in
            if let controller,
               (try? await controller.unlockWithSavedKey(passwordID, replica: replica)) == true {
                await replica.waitForEncryptionUpkeep()
                then?()
            } else {
                promptText = ""
                prompt = NotebookPasswordPrompt(passwordID: passwordID, noteID: noteID, then: then)
            }
        }
    }

    func submit() {
        guard let current = prompt else { return }
        let text = promptText
        prompt = nil
        promptText = ""
        Task { @MainActor in
            do {
                try await replica.unlock(password: current.passwordID, with: text)
                await replica.waitForEncryptionUpkeep()
                current.then?()
            } catch NoteEncryptionError.wrongPassword {
                var retry = NotebookPasswordPrompt(
                    passwordID: current.passwordID, noteID: current.noteID, then: current.then)
                retry.failed = true
                prompt = retry
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func forgot() {
        forgottenPasswordID = prompt?.passwordID
        forgottenNoteID = prompt?.noteID
        prompt = nil
        promptText = ""
    }

    func run(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in
            do { try await operation() } catch { errorMessage = error.localizedDescription }
        }
    }
}

extension View {
    /// The password alert, and what follows a forgotten password.
    func notebookPasswordPrompts(_ actions: NotebookPasswordActions) -> some View {
        modifier(NotebookPasswordPromptModifier(actions: actions))
    }
}

private struct NotebookPasswordPromptModifier: ViewModifier {
    @Bindable var actions: NotebookPasswordActions

    func body(content: Content) -> some View {
        content
            .alert(
                "Enter Password",
                isPresented: Binding(
                    get: { actions.prompt != nil },
                    set: { if !$0, actions.prompt != nil { actions.prompt = nil } }
                ),
                presenting: actions.prompt
            ) { _ in
                SecureField("Password", text: $actions.promptText)
                    .accessibilityIdentifier("encryption-password-field")
                Button("OK") { actions.submit() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("encryption-password-ok")
                Button("Forgot Password?") { actions.forgot() }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in
                Text(message(for: prompt))
            }
            .alert(
                "Forgot Your Password?",
                isPresented: Binding(
                    get: { actions.forgottenPasswordID != nil },
                    set: { if !$0 { actions.forgottenPasswordID = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                let replica = actions.replica
                let name = actions.forgottenNoteID.map(replica.itemTitle)
                    ?? actions.forgottenPasswordID.map(replica.passwordName) ?? ""
                Text("“\(name)” is encrypted with its password. Without it, it can’t be decrypted. If you remember the password later, it opens as usual.")
            }
            .alert(
                "Couldn’t Complete the Action",
                isPresented: Binding(
                    get: { actions.errorMessage != nil },
                    set: { if !$0 { actions.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actions.errorMessage ?? "")
            }
    }

    private func message(for prompt: NotebookPasswordPrompt) -> String {
        let replica = actions.replica
        let name = prompt.noteID.map(replica.itemTitle) ?? replica.passwordName(prompt.passwordID)
        var lines = [prompt.failed
            ? String(localized: "That password isn’t right. Try again.")
            : String(localized: "For “\(name)”.")]
        if let hint = replica.encryption.password(prompt.passwordID)?.hint, !hint.isEmpty {
            lines.append(String(localized: "Hint: \(hint)"))
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Locked note

/// What an encrypted note shows while it is locked: its name, and a way to
/// open it.
struct NotebookLockedNoteView: View {
    let scene: NotebookSceneState
    let noteID: UUID
    /// The note's name, which stays visible while it is locked.
    var title: AnyView? = nil

    private var usesFaceID: Bool {
        guard let password = scene.replica.encryption.passwordID(of: noteID) else { return false }
        return scene.encryptionController?.isSaved(password) ?? false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let title {
                    title.padding(.horizontal, 20).padding(.top, 8)
                }
                lockedContent
                    .containerRelativeFrame(.vertical) { height, _ in height * 0.7 }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("encryption-locked-note")
    }

    private var lockedContent: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock")
                .font(.title)
                .frame(width: 64, height: 64)
                .background(.quaternary, in: .circle)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text("This note is encrypted.")
                .font(.headline)
            Text(usesFaceID ? "Use \(Self.biometryName) to see it." : "Enter its password to see it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                scene.viewLockedNote(noteID)
            } label: {
                Label("View Note", systemImage: usesFaceID ? Self.biometryIcon : "key")
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .padding(.top, 10)
            .accessibilityIdentifier("encryption-view-note")
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What this device checks: Face ID, Touch ID or Optic ID, or the
    /// passcode when it has none set up.
    private static let biometryType: LABiometryType = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType
    }()

    static let biometryName: String = switch biometryType {
    case .faceID: String(localized: "Face ID")
    case .touchID: String(localized: "Touch ID")
    case .opticID: String(localized: "Optic ID")
    default: String(localized: "your passcode")
    }

    static let biometryIcon: String = switch biometryType {
    case .faceID: "faceid"
    case .touchID: "touchid"
    case .opticID: "opticid"
    default: "lock"
    }
}

// MARK: - Menu actions

/// Encrypt, Remove Encryption and Change Password in a note's or a
/// folder's menu. Hidden until the Labs setting is on, unless the item is
/// already encrypted.
struct NotebookEncryptionActions: View {
    let scene: NotebookSceneState
    let placement: NotebookPlacement

    var body: some View {
        let replica = scene.replica
        let id = placement.item.id
        if placement.item.kind == .folder {
            if replica.encryption.folderPassword(id) != nil {
                Button("Remove Encryption", systemImage: "lock.open") {
                    scene.removeEncryption(folder: id)
                }
                .disabled(scene.busy)
                .accessibilityIdentifier("encryption-remove-folder")
            } else if replica.isEncryptionEnabled {
                Button("Encrypt Folder…", systemImage: "lock") {
                    scene.requestEncryption(.folder(id))
                }
                .disabled(scene.busy)
                .accessibilityIdentifier("encryption-encrypt-folder")
            }
        } else if replica.isEncrypted(id) {
            if let folder = replica.encryptingFolder(of: id) {
                Text("Encrypted with “\(replica.itemTitle(folder))”")
            } else {
                Button("Remove Encryption", systemImage: "lock.open") {
                    scene.removeEncryption(note: id)
                }
                .disabled(scene.busy)
                .accessibilityIdentifier("encryption-remove-note")
            }
            // Change Password lives in Settings › Encrypted Notes, so Move
            // to Trash stays in view in the note's menu on iPhone.
        } else if placement.item.kind == .note, replica.isEncryptionEnabled {
            Button("Encrypt Note…", systemImage: "lock") {
                scene.requestEncryption(.note(id))
            }
            .disabled(scene.busy)
            .accessibilityIdentifier("encryption-encrypt-note")
        }
    }
}

// MARK: - Encrypt sheet

/// Chooses a password to encrypt a note or a folder with.
struct NotebookEncryptSheet: View {
    let scene: NotebookSceneState
    let request: NotebookEncryptRequest
    @State private var choice: UUID?
    @State private var password = ""
    @State private var verify = ""
    @State private var hint = ""
    @State private var saveOnDevice = true
    @Environment(\.dismiss) private var dismiss

    private var replica: NotebookReplica { scene.replica }
    private var passwords: [NotePassword] { replica.passwordsInUse }
    /// A new password is typed in; otherwise an existing one is used.
    private var typesNewPassword: Bool { passwords.isEmpty || choice == nil }

    private var title: LocalizedStringKey {
        switch request.target {
        case .note: "Encrypt Note"
        case .folder: "Encrypt Folder"
        }
    }

    private var explanation: String {
        switch request.target {
        case .note:
            String(localized: "The note is encrypted on all your devices. Its name stays visible.")
        case .folder(let id):
            String(localized: "Every note in “\(replica.itemTitle(id))” is encrypted, including new ones. Names stay visible.")
        }
    }

    private var warning: String {
        switch request.target {
        case .note:
            String(localized: "The note is encrypted with this password. Without it, it can’t be decrypted.")
        case .folder:
            String(localized: "The notes are encrypted with this password. Without it, they can’t be decrypted. Files such as PDFs in the folder aren’t encrypted.")
        }
    }

    private var canSubmit: Bool {
        guard typesNewPassword else { return true }
        return !password.isEmpty && password == verify
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "lock")
                            .font(.title2)
                            .frame(width: 56, height: 56)
                            .background(.background, in: .circle)
                            .accessibilityHidden(true)
                        Text(explanation)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                if !passwords.isEmpty {
                    Section("Password") {
                        ForEach(passwords) { stored in
                            choiceRow(
                                title: String(localized: "Same as \(replica.passwordName(stored.id))"),
                                subtitle: stored.hint.isEmpty ? nil
                                    : String(localized: "Hint: \(stored.hint)"),
                                selected: choice == stored.id
                            ) { choice = stored.id }
                        }
                        choiceRow(
                            title: String(localized: "New Password"),
                            subtitle: isFolder ? String(localized: "Only for this folder")
                                : String(localized: "Only for this note"),
                            selected: choice == nil
                        ) { choice = nil }
                    }
                }
                if typesNewPassword {
                    Section {
                        SecureField("Password", text: $password)
                            .textContentType(.newPassword)
                            .accessibilityIdentifier("encryption-new-password")
                        SecureField("Verify", text: $verify)
                            .textContentType(.newPassword)
                            .accessibilityIdentifier("encryption-verify-password")
                        TextField("Hint (Optional)", text: $hint)
                            .accessibilityIdentifier("encryption-password-hint")
                    } footer: {
                        if !verify.isEmpty, password != verify {
                            Text("The passwords don’t match.")
                        } else if !password.isEmpty, NotebookPasswordStrength.isWeak(password) {
                            Text("This password is easy to guess. A longer one, or a few words, is much harder to crack.")
                        }
                    }
                    Section {
                        Toggle(isOn: $saveOnDevice) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.saveTitle)
                                Text("Open it with \(NotebookLockedNoteView.biometryName) instead of typing it")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("encryption-save-on-device")
                    } footer: {
                        Label(warning, systemImage: "exclamationmark.triangle")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Encrypt") { submit() }
                        .disabled(!canSubmit)
                        .accessibilityIdentifier("encryption-submit")
                }
            }
        }
        .onAppear {
            // The password used last comes first, so encrypting another
            // note the same way takes one tap.
            let last = scene.encryptionController?.lastUsedPasswordID
            choice = passwords.first { $0.id == last }?.id ?? passwords.first?.id
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 460)
        #endif
    }

    private var isFolder: Bool {
        if case .folder = request.target { return true }
        return false
    }

    private func choiceRow(
        title: String, subtitle: String?, selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func submit() {
        let selected: NotePasswordChoice = typesNewPassword
            ? .new(password: password, hint: hint) : .existing(choice!)
        let save = typesNewPassword && saveOnDevice
        dismiss()
        scene.encrypt(request.target, with: selected, saveOnDevice: save)
    }

    static var saveTitle: String { String(localized: "Save on \(NotebookDevice.this)") }
}

/// “This iPhone”, “This iPad” or “This Mac”, for saved passwords.
enum NotebookDevice {
    @MainActor static var this: String {
        #if os(macOS)
        String(localized: "This Mac")
        #else
        UIDevice.current.userInterfaceIdiom == .pad
            ? String(localized: "This iPad") : String(localized: "This iPhone")
        #endif
    }
}

/// A rough check for passwords that are easy to guess. Sync data lets
/// whoever holds it try passwords offline, so short ones get a warning.
enum NotebookPasswordStrength {
    static func isWeak(_ password: String) -> Bool {
        let characters = Set(password)
        return password.count < 10 || characters.count < 6
    }
}

// MARK: - Undo bar

/// Offers Undo for a few seconds after a note or folder was encrypted or
/// decrypted, like the bar after moving the open note to Trash.
struct NotebookEncryptionUndoBar: View {
    let scene: NotebookSceneState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let offer = scene.encryptionUndo {
                NotebookToast(identifier: "encryption-undo-bar",
                              canUndo: true, isEnabled: !scene.busy,
                              undo: scene.undoEncryptionChange,
                              dismiss: { scene.encryptionUndo = nil }) {
                    Label(offer.message, systemImage: "lock")
                        .truncationMode(.middle)
                }
                .transition(reduceMotion ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeInOut : .bouncy, value: scene.encryptionUndo?.id)
    }
}

// MARK: - App lock

/// Covers the notebook while Face ID when opening meh.md is on and the app
/// waits for it.
struct NotebookAppLockView: View {
    let controller: NotebookEncryptionController
    let replica: NotebookReplica

    var body: some View {
        VStack(spacing: 12) {
            Text(verbatim: "-_-")
                .font(.system(size: 52, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("meh.md is locked")
                .font(.title3.weight(.semibold))
            Button {
                Task { await controller.unlockApp(replica) }
            } label: {
                Label("Unlock", systemImage: NotebookLockedNoteView.biometryIcon)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .padding(.top, 14)
            .accessibilityIdentifier("encryption-unlock-app")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MehStyle.paperColor.ignoresSafeArea())
        .task { await controller.unlockApp(replica) }
        .accessibilityIdentifier("encryption-app-lock")
    }
}

// MARK: - Settings

/// Settings › Encrypted Notes: passwords, when Face ID is asked for, and
/// when unlocked notes lock again.
struct NotebookEncryptedNotesSettingsView: View {
    let replica: NotebookReplica
    @Bindable var controller: NotebookEncryptionController

    var body: some View {
        Form {
            Section {
                if replica.passwordsInUse.isEmpty {
                    Text("Encrypt a note or a folder from its menu. Its password shows up here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(replica.passwordsInUse) { password in
                    NavigationLink {
                        NotebookPasswordDetailView(
                            replica: replica, controller: controller, passwordID: password.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(replica.passwordName(password.id))
                            Text(controller.isSaved(password.id)
                                 ? NotebookEncryptSheet.savedLabel : "Not saved")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Passwords")
            } footer: {
                Text("Each password opens what is encrypted with it.")
            }
            Section {
                Picker("Ask for \(NotebookLockedNoteView.biometryName)", selection: $controller.faceIDMoment) {
                    Text("When Opening meh.md").tag(NotebookFaceIDMoment.openingApp)
                    Text("When Opening a Locked Note").tag(NotebookFaceIDMoment.openingNote)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Ask for \(NotebookLockedNoteView.biometryName)")
            } footer: {
                Text(controller.faceIDMoment == .openingApp
                     ? "Opening meh.md unlocks every note whose password is saved here. The device passcode also works when \(NotebookLockedNoteView.biometryName) doesn’t."
                     : "Each locked note asks when you open it. The device passcode also works when \(NotebookLockedNoteView.biometryName) doesn’t.")
            }
            Section {
                Picker("Lock Again", selection: $controller.relockDelay) {
                    ForEach(NotebookRelockDelay.allCases) { delay in
                        Text(delay.title).tag(delay)
                    }
                }
            } footer: {
                Text("Unlocked notes lock again on this device.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Encrypted Notes")
    }
}

extension NotebookEncryptSheet {
    @MainActor static var savedLabel: String { String(localized: "Saved on \(NotebookDevice.this)") }
}

/// One password: what it opens, whether it is saved here, and changing or
/// removing it.
struct NotebookPasswordDetailView: View {
    let replica: NotebookReplica
    let controller: NotebookEncryptionController
    let passwordID: UUID
    @State private var actions: NotebookPasswordActions
    @State private var changing = false
    @State private var newPassword = ""
    @State private var verify = ""
    @State private var hint = ""
    @State private var confirmingRemoval = false
    @Environment(\.dismiss) private var dismiss

    init(replica: NotebookReplica, controller: NotebookEncryptionController, passwordID: UUID) {
        self.replica = replica
        self.controller = controller
        self.passwordID = passwordID
        _actions = State(initialValue: NotebookPasswordActions(
            replica: replica, controller: controller))
    }

    private var opens: [(id: UUID, isFolder: Bool)] {
        let items = replica.items(using: passwordID)
        return (items.folders.map { ($0, true) } + items.notes.map { ($0, false) })
            .sorted { replica.itemTitle($0.0) < replica.itemTitle($1.0) }
            .map { (id: $0.0, isFolder: $0.1) }
    }

    var body: some View {
        Form {
            Section("Opens") {
                ForEach(opens, id: \.id) { item in
                    Label(replica.itemTitle(item.id),
                          systemImage: item.isFolder ? "folder" : "doc.text")
                }
            }
            if let hint = replica.encryption.password(passwordID)?.hint, !hint.isEmpty {
                Section { LabeledContent("Hint", value: hint) }
            }
            Section {
                let saved = controller.isSaved(passwordID)
                LabeledContent {
                    Text(saved ? "Opens with \(NotebookLockedNoteView.biometryName)" : "Typed every time")
                } label: {
                    Text(saved ? NotebookEncryptSheet.savedLabel : "Not saved here")
                }
                if saved {
                    Button(Self.removeTitle, role: .destructive) {
                        controller.removeSaved(passwordID)
                    }
                    .accessibilityIdentifier("encryption-remove-saved")
                } else {
                    Button(Self.saveTitle) {
                        actions.withPassword(passwordID) { [actions, controller, replica, passwordID] in
                            actions.run { try controller.save(passwordID, from: replica) }
                        }
                    }
                    .accessibilityIdentifier("encryption-save-saved")
                }
            } footer: {
                Text("A saved password stays on this device and is never synced. Removing it deletes it from here; what it opens stays encrypted.")
            }
            Section {
                Button("Change Password…") { changing = true }
                Button("Remove Encryption", role: .destructive) { confirmingRemoval = true }
            } footer: {
                Text("Remove Encryption decrypts \(replica.passwordName(passwordID)). It won’t need a password anymore.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Password")
        .notebookPasswordPrompts(actions)
        .confirmationDialog(
            "Remove encryption from \(replica.passwordName(passwordID))?",
            isPresented: $confirmingRemoval, titleVisibility: .visible
        ) {
            Button("Remove Encryption", role: .destructive) { removeEncryption() }
        } message: {
            Text("Anyone with access to your notes can read it again.")
        }
        .sheet(isPresented: $changing) { changeSheet }
    }

    private var changeSheet: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("New Password", text: $newPassword)
                        .textContentType(.newPassword)
                    SecureField("Verify", text: $verify)
                        .textContentType(.newPassword)
                    TextField("Hint (Optional)", text: $hint)
                } footer: {
                    if !verify.isEmpty, newPassword != verify {
                        Text("The passwords don’t match.")
                    } else if !newPassword.isEmpty, NotebookPasswordStrength.isWeak(newPassword) {
                        Text("This password is easy to guess. A longer one, or a few words, is much harder to crack.")
                    } else {
                        Text("For \(replica.passwordName(passwordID)), on all your devices. Older copies in your backups still need the old password.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Change Password")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { changing = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Change") { change() }
                        .disabled(newPassword.isEmpty || newPassword != verify)
                }
            }
        }
    }

    /// Asks for the password if needed, runs the change, and only then
    /// leaves the page, so the password alert stays on screen.
    private func change() {
        changing = false
        let password = newPassword, hint = hint
        let wasSaved = controller.isSaved(passwordID)
        actions.withPassword(passwordID) { [actions, replica, controller, passwordID, dismiss] in
            actions.run {
                let replacement = try await replica.changePassword(
                    passwordID, to: password, hint: hint)
                controller.removeSaved(passwordID)
                if wasSaved { try controller.save(replacement, from: replica) }
                dismiss()
            }
        }
    }

    private func removeEncryption() {
        actions.withPassword(passwordID) { [actions, replica, controller, passwordID, dismiss] in
            actions.run {
                for folder in replica.encryption.folders(using: passwordID) {
                    try await replica.removeFolderEncryption(folder)
                }
                for note in replica.encryption.notes(using: passwordID)
                where replica.isEncrypted(note) {
                    try await replica.removeEncryption(note)
                }
                controller.removeSaved(passwordID)
                dismiss()
            }
        }
    }

    static var saveTitle: String { String(localized: "Save on \(NotebookDevice.this)…") }
    static var removeTitle: String { String(localized: "Remove from \(NotebookDevice.this)") }
}
