import NoteCore
import SwiftUI

/// A short note about Trash with one way back, at the bottom of the page.
struct NotebookTrashBar: View {
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey?
    let isEnabled: Bool
    let action: () -> Void
    @Environment(\.mehPalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Label(message, systemImage: "trash")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.glassProminent)
                    .tint(palette.highlighterColor)
                    .foregroundStyle(MehStyle.onHighlighterColor)
                    .disabled(!isEnabled)
                    .accessibilityIdentifier("notebook-trash-bar-action")
            }
        }
        .padding(.leading, 16).padding(.trailing, actionTitle == nil ? 16 : 6)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .frame(maxWidth: 360)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notebook-trash-bar")
    }
}

/// A short message at the bottom of the window, with Undo while it still
/// applies. It inverts the page's colors, so it reads as a message rather
/// than another glass control like the search bar.
struct NotebookToast<Message: View>: View {
    let identifier: String
    let canUndo: Bool
    let isEnabled: Bool
    let undo: () -> Void
    let dismiss: () -> Void
    @ViewBuilder let message: Message
    @Environment(\.mehPalette) private var palette

    #if os(macOS)
    private static var fill: Color { Color(nsColor: MehStyle.dynamic(
        light: (0.14, 0.14, 0.14, 1), dark: (0.93, 0.93, 0.92, 1))) }
    private static var text: Color { Color(nsColor: MehStyle.dynamic(
        light: (1, 1, 1, 1), dark: (0.11, 0.11, 0.12, 1))) }
    #else
    private static var fill: Color { Color(uiColor: MehStyle.dynamic(
        light: (0.14, 0.14, 0.14, 1), dark: (0.93, 0.93, 0.92, 1))) }
    private static var text: Color { Color(uiColor: MehStyle.dynamic(
        light: (1, 1, 1, 1), dark: (0.11, 0.11, 0.12, 1))) }
    #endif

    var body: some View {
        HStack(spacing: 12) {
            message.lineLimit(1)
            if canUndo {
                Button("Undo", action: undo)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(palette.highlighterColor)
                    .foregroundStyle(MehStyle.onHighlighterColor)
                    .disabled(!isEnabled)
                    .accessibilityIdentifier(identifier + "-action")
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Self.text)
        .padding(.leading, 18).padding(.trailing, canUndo ? 7 : 18)
        .frame(minHeight: 44)
        .background(Self.fill, in: .capsule)
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        // As wide as its message, up to a limit. The capsule comes first,
        // since a width limit fills all the width offered.
        .frame(maxWidth: 480)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .gesture(DragGesture(minimumDistance: 10).onEnded { drag in
            if drag.translation.height > 0 { dismiss() }
        })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Offers Undo for a few seconds after the open note went to Trash.
struct NotebookTrashUndoBar: View {
    let scene: NotebookSceneState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let trashed = scene.undoableTrashedNote {
                NotebookToast(identifier: "notebook-trash-bar",
                              canUndo: true, isEnabled: !scene.busy,
                              undo: scene.undoTrashingOpenNote,
                              dismiss: { scene.trashedOpenNote = nil }) {
                    message(for: trashed.noteID)
                        // A long title gives way; "moved to Trash" stays.
                        .truncationMode(.middle)
                }
                .transition(reduceMotion ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeInOut : .bouncy,
                   value: scene.undoableTrashedNote?.id)
    }

    /// Names the note, so it's clear which one Undo brings back.
    private func message(for noteID: UUID) -> Text {
        guard let placement = scene.replica.placements.first(where: { $0.item.id == noteID })
        else { return Text("Moved to Trash") }
        let title = NotebookNoteName.title(from: placement.displayName)
        return Text("“\(title)” moved to Trash")
    }
}

/// Says how many links a move or rename just updated. Undo puts the moved
/// notes back, and their links with them.
struct NotebookLinkUpdateBar: View {
    let scene: NotebookSceneState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // Trash Undo, which shows in the same place, comes first.
            if let notice = scene.linkUpdateNotice, scene.undoableTrashedNote == nil {
                NotebookToast(identifier: "notebook-link-update-bar",
                              canUndo: scene.canUndoLinkUpdate, isEnabled: !scene.busy,
                              undo: scene.undoLinkUpdate,
                              dismiss: { scene.linkUpdateNotice = nil }) {
                    Label(notice.message, systemImage: "link")
                }
                .transition(reduceMotion ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeInOut : .bouncy, value: scene.linkUpdateNotice?.id)
    }
}
