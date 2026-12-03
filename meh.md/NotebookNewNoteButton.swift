#if os(iOS)
import SwiftUI
import UIKit

/// Keeps the primary tap and secondary menu gesture on the same native control.
/// It's the one button drawn in highlighter, because it's the main action.
struct NotebookNewNoteButton: UIViewRepresentable {
    let isEnabled: Bool
    let highlighter: UIColor
    let hasTemplates: Bool
    let onNewNote: () -> Void
    let onNewFromTemplate: () -> Void
    let onNewFolder: () -> Void
    let onImport: (_ choosingFolder: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        var configuration = UIButton.Configuration.prominentGlass()
        configuration.cornerStyle = .capsule
        // Prominent glass picks a white glyph for some tints. Ink stays
        // readable on every highlighter.
        configuration.image = UIImage(systemName: "plus")?
            .withTintColor(MehStyle.onHighlighter, renderingMode: .alwaysOriginal)
        configuration.preferredSymbolConfigurationForImage =
            UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        configuration.indicator = .automatic
        configuration.buttonSize = .small
        configuration.contentInsets = .zero
        let button = UIButton(configuration: configuration)
        button.showsMenuAsPrimaryAction = false
        button.preferredMenuElementOrder = .fixed
        button.accessibilityLabel = String(localized: "New Note")
        button.accessibilityHint = String(
            localized: "Touch and hold for note, folder and import options."
        )
        button.accessibilityIdentifier = "notebook-new-item"
        button.addTarget(context.coordinator, action: #selector(Coordinator.createNote),
                         for: .primaryActionTriggered)
        button.addTarget(context.coordinator, action: #selector(Coordinator.prepareFeedback),
                         for: .touchDown)
        button.addTarget(context.coordinator, action: #selector(Coordinator.menuWillPresent),
                         for: .menuActionTriggered)
        context.coordinator.feedback = UIImpactFeedbackGenerator(
            style: .medium, view: button
        )
        configure(button, coordinator: context.coordinator)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        configure(button, coordinator: context.coordinator)
    }

    private func configure(_ button: UIButton, coordinator: Coordinator) {
        coordinator.isEnabled = isEnabled
        coordinator.canCreateFromTemplate = isEnabled && hasTemplates
        coordinator.onNewNote = onNewNote
        coordinator.onNewFromTemplate = onNewFromTemplate
        coordinator.onNewFolder = onNewFolder
        coordinator.onImport = onImport
        // Stay enabled while busy: a disabled prominent glass turns gray,
        // which flickers every time a note opens. The coordinator ignores
        // taps until it's enabled again.
        button.tintColor = highlighter
        if isEnabled {
            button.accessibilityTraits.remove(.notEnabled)
        } else {
            button.accessibilityTraits.insert(.notEnabled)
        }
        let attributes: UIMenuElement.Attributes = isEnabled ? [] : .disabled
        button.menu = UIMenu(children: [
            UIAction(title: String(localized: "New Note"),
                     image: UIImage(systemName: "plus"),
                     identifier: UIAction.Identifier("notebook-menu-new-note"),
                     attributes: attributes) { [weak coordinator] _ in
                coordinator?.createNote()
            },
            UIAction(title: String(localized: "New from Template…"),
                     image: UIImage(systemName: "doc.on.doc"),
                     identifier: UIAction.Identifier("notebook-new-from-template"),
                     attributes: coordinator.canCreateFromTemplate ? [] : .disabled) { [weak coordinator] _ in
                coordinator?.createFromTemplate()
            },
            UIAction(title: String(localized: "New Folder"),
                     image: UIImage(systemName: "folder.badge.plus"),
                     identifier: UIAction.Identifier("notebook-menu-new-folder"),
                     attributes: attributes) { [weak coordinator] _ in
                coordinator?.createFolder()
            },
            // Its own section: it brings in what exists instead of making
            // something new. A submenu, as in the app menu, because the iOS
            // pickers need files or a folder chosen up front.
            UIMenu(options: .displayInline, children: [
                UIMenu(title: String(localized: "Import"),
                       image: UIImage(systemName: "square.and.arrow.down"),
                       identifier: UIMenu.Identifier("notebook-menu-import"),
                       children: [
                    UIAction(title: String(localized: "Import Files…"),
                             identifier: UIAction.Identifier("notebook-menu-import-files"),
                             attributes: attributes) { [weak coordinator] _ in
                        coordinator?.importItems(choosingFolder: false)
                    },
                    UIAction(title: String(localized: "Import Folder…"),
                             identifier: UIAction.Identifier("notebook-menu-import-folder"),
                             attributes: attributes) { [weak coordinator] _ in
                        coordinator?.importItems(choosingFolder: true)
                    },
                ]),
            ]),
        ])
        button.accessibilityCustomActions = [
            UIAccessibilityCustomAction(
                name: String(localized: "New from Template…")
            ) { [weak coordinator] _ in
                guard let coordinator, coordinator.canCreateFromTemplate else { return false }
                coordinator.createFromTemplate()
                return true
            },
        ].filter { _ in coordinator.canCreateFromTemplate }
        button.accessibilityCustomActions?.append(UIAccessibilityCustomAction(
            name: String(localized: "New Folder")
        ) { [weak coordinator] _ in
            guard let coordinator, coordinator.isEnabled else { return false }
            coordinator.createFolder()
            return true
        })
        for (name, choosingFolder) in [
            (String(localized: "Import Files…"), false),
            (String(localized: "Import Folder…"), true),
        ] {
            button.accessibilityCustomActions?.append(UIAccessibilityCustomAction(
                name: name
            ) { [weak coordinator] _ in
                guard let coordinator, coordinator.isEnabled else { return false }
                coordinator.importItems(choosingFolder: choosingFolder)
                return true
            })
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var isEnabled = true
        var canCreateFromTemplate = false
        var onNewNote: (() -> Void)?
        var onNewFromTemplate: (() -> Void)?
        var onNewFolder: (() -> Void)?
        var onImport: ((Bool) -> Void)?
        var feedback: UIImpactFeedbackGenerator?

        @objc func createNote() {
            guard isEnabled else { return }
            onNewNote?()
        }

        func createFromTemplate() {
            guard canCreateFromTemplate else { return }
            onNewFromTemplate?()
        }

        func createFolder() {
            guard isEnabled else { return }
            onNewFolder?()
        }

        func importItems(choosingFolder: Bool) {
            guard isEnabled else { return }
            onImport?(choosingFolder)
        }

        @objc func prepareFeedback() { feedback?.prepare() }

        @objc func menuWillPresent() {
            guard isEnabled else { return }
            // UIKit sends this event once the menu gesture succeeds, before
            // presenting the menu. Ordinary taps never request feedback.
            feedback?.impactOccurred()
        }
    }
}
#endif
