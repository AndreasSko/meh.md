import SwiftUI
import NoteCore
import TipKit

struct NotebookWindowValue: Codable, Hashable {
    let id: UUID
    let noteID: UUID?

    init(noteID: UUID? = nil) {
        id = UUID()
        self.noteID = noteID
    }
}

#if !SYNC_LAB
@main struct MyApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(NotebookAppDelegate.self)
    private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(NotebookAppDelegate.self)
    private var appDelegate
    #endif

    @State private var workspace = NotebookWorkspace.shared

    init() {
        #if os(iOS)
        MarkdownEditor.refusesDrop = NotebookNoteWindowDrag.isNote
        #endif
        #if DEBUG
        // UI tests see tips only when a test asks for them.
        let environment = ProcessInfo.processInfo.environment
        if environment["MEH_SHOW_TIPS"] == "1" {
            try? Tips.resetDatastore()
        } else if environment["MEH_NOTEBOOK_PREVIEW"] == "1" {
            Tips.hideAllTipsForTesting()
        }
        #endif
        try? Tips.configure()
    }

    var body: some Scene {
        WindowGroup("meh.md", id: "notebook", for: NotebookWindowValue.self) { value in
            #if DEBUG
            if let launch = CloudKitSmokeLaunch.current {
                CloudKitSmokeCheckView(launch: launch)
            } else {
                NotebookApplicationView(
                    workspace: workspace,
                    preferredNoteID: value.wrappedValue.noteID
                )
            }
            #else
            NotebookApplicationView(
                workspace: workspace,
                preferredNoteID: value.wrappedValue.noteID
            )
            #endif
        } defaultValue: {
            NotebookWindowValue()
        }
        .commands {
            NotebookMenuCommands()
            #if os(macOS)
            NotebookWindowCommands()
            NotebookFormatCommands()
            #endif
            NotebookSearchCommands()
            NotebookRecentCommands()
        }
        #if os(macOS)
        Settings {
            NotebookMacSettingsView(workspace: workspace)
        }
        #endif
    }
}
#endif

@MainActor @Observable final class NotebookMenuState {
    var newNoteRequest = 0
    var newFolderRequest = 0
    #if os(iOS)
    var newWindowRequest = 0
    var canOpenWindow = false
    #endif
    var importRequest = 0
    var exportRequest = 0
    var moveRequest = 0
    var trashRequest = 0
    var canManageSelection = false
    var canExport = false
    var isAvailable = false
    var lockRequest = 0
    /// An encrypted note is unlocked, so Lock Now has something to lock.
    var canLock = false
}

extension FocusedValues {
    @Entry var notebookMenu: NotebookMenuState?
}

struct NotebookMenuCommands: Commands {
    @FocusedValue(\.notebookMenu) private var menu
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { menu?.newNoteRequest += 1 }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(menu?.isAvailable != true)
            Button("New Folder") { menu?.newFolderRequest += 1 }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(menu?.isAvailable != true)
            #if os(macOS)
            // Opens without a focused notebook, so it works once the last
            // window is closed.
            Button("New Window") {
                openWindow(id: "notebook", value: NotebookWindowValue())
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
            #else
            Button("New Window") { menu?.newWindowRequest += 1 }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(menu?.isAvailable != true || menu?.canOpenWindow != true)
            #endif
            Divider()
            Button("Import…") { menu?.importRequest += 1 }
                .disabled(menu?.isAvailable != true)
            Button("Export All Notes…") { menu?.exportRequest += 1 }
                .disabled(menu?.isAvailable != true || menu?.canExport != true)
            Divider()
            Button("Lock Encrypted Notes") { menu?.lockRequest += 1 }
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(menu?.canLock != true)
        }
        #if os(macOS)
        // iPad has no keyboard focus on the Files list, and ⌘⌫ has to keep
        // deleting text in the note.
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Move Selected…") { menu?.moveRequest += 1 }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(menu?.canManageSelection != true)
            Button("Move Selected to Trash") { menu?.trashRequest += 1 }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(menu?.canManageSelection != true)
        }
        #endif
    }
}

#if os(macOS)
/// Brings back the notebook from the Window menu, also after its last
/// window was closed, like Notes' Window ▸ Notes.
struct NotebookWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .windowList) {
            Button("meh.md") { showNotebook() }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
        }
    }

    private func showNotebook() {
        // SwiftUI names a group's windows after its id, as "notebook-AppWindow-1".
        let notebooks = NSApp.windows.filter {
            $0.identifier?.rawValue.hasPrefix("notebook") == true
        }
        // Minimised windows aren't in the front-to-back order.
        let window = NSApp.orderedWindows.first { notebooks.contains($0) && $0.isVisible }
            ?? notebooks.first(where: \.isMiniaturized)
        guard let window else {
            openWindow(id: "notebook", value: NotebookWindowValue())
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}
#endif

extension FocusedValues {
    @Entry var notebookEditor: MarkdownEditorNavigation?
}

#if os(macOS)
/// Markdown styles with their shortcuts in the Mac's Format menu, in place
/// of the system's rich-text font commands. The editor handles the keys
/// itself; the menu shows them. iPad lists them from the editor's titled
/// key commands instead.
struct NotebookFormatCommands: Commands {
    @FocusedValue(\.notebookEditor) private var editor

    var body: some Commands {
        CommandGroup(replacing: .textFormatting) {
            item("Bold", .bold, "b")
            item("Italic", .italic, "i")
            item("Strikethrough", .strikethrough, "x", [.command, .shift])
            item("Highlight", .highlight, "e", [.command, .shift])
            item("Inline Code", .inlineCode, "c", [.command, .shift])
            item("Link", .link, "k")
            Divider()
            item("Heading", .heading, "h", [.command, .shift])
            item("Task", .taskList)
            item("Check or Uncheck Task", .toggleTask, "t", [.command, .shift])
            // ⌘' needs Shift on many layouts, so Quote has no shortcut.
            item("Quote", .quote)
            item("Code Block", .codeBlock)
            item("Table", .insertTable)
        }
    }

    private func item(
        _ title: String, _ command: MarkdownEditingCommand,
        _ key: KeyEquivalent? = nil, _ modifiers: EventModifiers = .command
    ) -> some View {
        Button(title) {
            // Only while the note has keyboard focus, never behind a sheet
            // or while the Files list or a title field has it.
            guard let editor, editor.captureHasEditingFocus?() == true else { return }
            editor.performCommand?(command)
        }
        .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: modifiers) })
        .disabled(editor == nil)
    }
}
#endif
