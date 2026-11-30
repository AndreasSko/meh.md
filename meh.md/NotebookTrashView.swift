import NoteCore
import SwiftUI

private struct NotebookTrashRow: Identifiable {
    let placement: NotebookPlacement
    let depth: Int

    var id: UUID { placement.item.id }
}

struct NotebookTrashView: View {
    let replica: NotebookReplica
    let beforeMutation: () async throws -> Void
    let onMutation: () -> Void
    let onOpenNote: (UUID) -> Void
    /// Closes Trash where it isn't a sheet, as in the iPad sidebar.
    var onClose: (() -> Void)? = nil
    /// The note open beside Trash in the iPad sidebar, marked in the list.
    var openNoteID: UUID? = nil
    /// Runs after each change, failed or not. `beforeMutation` leaves the
    /// open note read-only, as the scene's own actions do.
    var afterMutation: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var expandedFolderIDs: Set<UUID> = []
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var movingID: UUID?
    @State private var destination: UUID?
    @State private var deletionSelection: NotebookDeletionSelection?
    @State private var deletingAll = false
    @State private var selectingItems = false
    @State private var selectedIDs: Set<UUID> = []

    var body: some View {
        Group {
            if trashRows.isEmpty {
                NotebookTrashEmptyState()
            } else {
                List(trashRows, selection: nativeSelection) { row in
                    NotebookTrashItemRow(
                        placement: row.placement,
                        depth: row.depth,
                        origin: row.depth == 0 ? origin(of: row.placement) : nil,
                        isExpanded: expandedFolderIDs.contains(row.id),
                        busy: busy,
                        selecting: usesNativeSelection,
                        toggleFolder: { toggleFolder(row.id) },
                        openNote: { onOpenNote(row.id) },
                        restore: { restore(row.placement) },
                        move: { beginMoving(row.placement) },
                        delete: { preparePermanentDeletion(rootID: row.id) }
                    )
                    .tag(row.id)
                    .listRowBackground(
                        NotebookRowHighlight(color: !selectingItems && row.id == openNoteID
                                             ? NotebookSidebarPalette.openNote : .clear)
                    )
                    .listSectionSeparator(.hidden, edges: .top)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .disabled(busy)
                #if os(iOS)
                .environment(\.editMode, Binding(
                    get: { selectingItems ? .active : .inactive },
                    set: { selectingItems = $0.isEditing }
                ))
                #else
                .contextMenu(forSelectionType: UUID.self) { ids in
                    Button("Restore") { restoreItems(Array(ids)) }
                        .disabled(busy || ids.isEmpty)
                    Button("Delete Permanently…", role: .destructive) {
                        prepareDeletion(ids: Array(ids))
                    }
                    .disabled(busy || ids.isEmpty)
                } primaryAction: { ids in
                    guard !busy, ids.count == 1, let id = ids.first,
                          let item = replica.placements.first(where: { $0.item.id == id })
                    else { return }
                    if item.item.kind == .folder { toggleFolder(id) }
                    else if item.item.kind == .note { onOpenNote(id) }
                }
                #endif
            }
        }
        .background(MehStyle.paperColor.ignoresSafeArea())
        .navigationTitle("Trash")
        .accessibilityIdentifier("notebook-trash-view")
        .interactiveDismissDisabled(busy)
        .onChange(of: replica.catalogSnapshot) { _, _ in
            selectedIDs.formIntersection(trashRows.map(\.id))
            if trashRows.isEmpty { selectingItems = false }
        }
        .toolbar {
            #if os(iOS)
            if let onClose, !selectingItems {
                sidebarToolbar(close: onClose)
            } else {
                sheetToolbar
            }
            #else
            sheetToolbar
            #endif
        }
        .sheet(
            isPresented: Binding(
                get: { movingID != nil },
                set: { if !$0 { movingID = nil } }
            )
        ) {
            NotebookTrashMoveView(
                destinations: moveDestinations,
                destination: $destination,
                busy: busy,
                cancel: { movingID = nil },
                move: confirmMove
            )
        }
        .alert(
            "Couldn’t complete the action",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(
            deletingAll ? "Empty Trash?" : "Delete permanently?",
            isPresented: Binding(
                get: { deletionSelection != nil },
                set: { if !$0 { deletionSelection = nil } }
            ),
            titleVisibility: .visible,
            presenting: deletionSelection
        ) { selection in
            Button("Delete Permanently", role: .destructive) {
                permanentlyDelete(selection)
            }
            Button("Cancel", role: .cancel) { deletionSelection = nil }
        } message: { selection in
            Text(deletionMessage(selection))
        }
    }

    private var usesNativeSelection: Bool {
        #if os(macOS)
        true
        #else
        selectingItems
        #endif
    }

    private var nativeSelection: Binding<Set<UUID>>? {
        usesNativeSelection ? $selectedIDs : nil
    }

    @ToolbarContentBuilder
    private var sheetToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
                if selectingItems {
                    selectingItems = false
                    selectedIDs.removeAll()
                } else if let onClose {
                    onClose()
                } else {
                    dismiss()
                }
            }
            .disabled(busy)
            .accessibilityIdentifier(selectingItems
                ? "notebook-trash-done-selection" : "notebook-trash-close")
        }
        ToolbarItem(placement: .cancellationAction) {
            if selectingItems {
                selectAllButton
            } else if !trashRows.isEmpty {
                Button("Empty Trash…", role: .destructive) {
                    preparePermanentDeletion(rootID: nil)
                }
                .disabled(busy || trashRows.isEmpty)
                .accessibilityIdentifier("notebook-empty-trash")
            }
        }
        #if os(iOS)
        if !selectingItems, !trashRows.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                Button("Select") { selectingItems = true }
                    .disabled(busy || trashRows.isEmpty)
                    .accessibilityIdentifier("notebook-trash-select")
            }
        }
        if selectingItems {
            ToolbarItemGroup(placement: .bottomBar) {
                restoreButton
                Spacer()
                deleteButton
            }
            ToolbarItem(placement: .status) { selectionCount }
                .sharedBackgroundVisibility(.hidden)
        }
        #else
        ToolbarItemGroup(placement: .automatic) {
            restoreButton
            deleteButton
        }
        ToolbarItem(placement: .status) { selectionCount }
            .sharedBackgroundVisibility(.hidden)
        #endif
    }

    #if os(iOS)
    /// In the iPad sidebar Trash replaces Files, so the way back leads,
    /// the title says where you are and the rest waits in a menu.
    @ToolbarContentBuilder
    private func sidebarToolbar(close: @escaping () -> Void) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: close) {
                Label("Files", systemImage: "chevron.backward")
            }
            .disabled(busy)
            .accessibilityIdentifier("notebook-trash-close")
        }
        if !trashRows.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Select", systemImage: "checkmark.circle") {
                        selectingItems = true
                    }
                    .accessibilityIdentifier("notebook-trash-select")
                    Divider()
                    Button("Empty Trash…", systemImage: "trash", role: .destructive) {
                        preparePermanentDeletion(rootID: nil)
                    }
                    .accessibilityIdentifier("notebook-empty-trash")
                } label: {
                    Label("Trash Actions", systemImage: "ellipsis")
                }
                .disabled(busy)
                .accessibilityIdentifier("notebook-trash-actions")
            }
        }
    }
    #endif

    private var selectAllButton: some View {
        Button("Select All") {
            selectedIDs = Set(trashRows.map(\.id))
        }
        .disabled(busy || trashRows.isEmpty)
        .accessibilityIdentifier("notebook-trash-select-all")
    }

    private var selectionCount: some View {
        Text("\(selectedIDs.count) Selected")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("notebook-trash-selection-count")
    }

    private var restoreButton: some View {
        Button("Restore") { restoreItems(Array(selectedIDs)) }
            .disabled(busy || selectedIDs.isEmpty)
            .accessibilityIdentifier("notebook-trash-restore-selected")
    }

    private var deleteButton: some View {
        Button("Delete", role: .destructive) { prepareSelectedDeletion() }
            .tint(.red)
            .disabled(busy || selectedIDs.isEmpty)
            .accessibilityIdentifier("notebook-trash-delete-selected")
    }

    private func restoreItems(_ selection: [UUID]) {
        let ids = selection.sorted { $0.uuidString < $1.uuidString }
        perform {
            try await beforeMutation()
            try await replica.restoreItems(ids)
            selectedIDs.subtract(ids)
            onMutation()
        }
    }

    private func prepareSelectedDeletion() {
        prepareDeletion(ids: Array(selectedIDs))
    }

    private func prepareDeletion(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        perform {
            try await beforeMutation()
            deletingAll = false
            deletionSelection = try replica.deletionSelection(rootIDs: ids)
        }
    }

    private var trashRows: [NotebookTrashRow] {
        flattenedRows(parentID: nil, depth: 0)
    }

    /// Where a trashed item came from, so restoring holds no surprise.
    private func origin(of placement: NotebookPlacement) -> String {
        guard let parentID = placement.item.parentID,
              let parent = replica.placements.first(where: { $0.item.id == parentID })
        else { return String(localized: "From Top Level") }
        return String(localized: "From \(parent.displayName)")
    }

    private func flattenedRows(parentID: UUID?, depth: Int) -> [NotebookTrashRow] {
        replica.orderedChildren(parentID: parentID, inTrash: true).flatMap { placement in
            var rows = [NotebookTrashRow(placement: placement, depth: depth)]
            if placement.item.kind == .folder,
               expandedFolderIDs.contains(placement.item.id) {
                rows += flattenedRows(parentID: placement.item.id, depth: depth + 1)
            }
            return rows
        }
    }

    private var moveDestinations: [NotebookTrashDestination] {
        let folders = replica.placements.filter {
            $0.item.kind == .folder && !$0.isInTrash
        }
        return folders.map {
            NotebookTrashDestination(id: $0.item.id, path: folderPath($0))
        }.sorted {
            let order = $0.path.localizedStandardCompare($1.path)
            return order == .orderedSame
                ? $0.id.uuidString < $1.id.uuidString
                : order == .orderedAscending
        }
    }

    private func folderPath(_ placement: NotebookPlacement) -> String {
        guard let parent = replica.placements.first(where: {
            $0.item.id == placement.parentID
        }) else { return placement.displayName }
        return folderPath(parent) + " / " + placement.displayName
    }

    private func toggleFolder(_ id: UUID) {
        if expandedFolderIDs.contains(id) {
            expandedFolderIDs.remove(id)
            selectedIDs.formIntersection(trashRows.map(\.id))
        } else {
            expandedFolderIDs.insert(id)
        }
    }

    private func restore(_ placement: NotebookPlacement) {
        guard placement.item.isTrashed else { return }
        perform {
            try await beforeMutation()
            try await replica.setTrashed(placement.item.id, false)
            onMutation()
        }
    }

    private func beginMoving(_ placement: NotebookPlacement) {
        destination = nil
        movingID = placement.item.id
    }

    private func confirmMove() {
        guard let id = movingID,
              let placement = replica.placements.first(where: { $0.item.id == id }),
              placement.isInTrash else {
            movingID = nil
            return
        }
        let target = destination
        movingID = nil
        perform {
            try await beforeMutation()
            try await replica.move(id, to: target)
            if placement.item.isTrashed {
                try await replica.setTrashed(id, false)
            }
            onMutation()
        }
    }

    private func preparePermanentDeletion(rootID: UUID?) {
        perform {
            try await beforeMutation()
            deletingAll = rootID == nil
            deletionSelection = try replica.deletionSelection(rootID: rootID)
        }
    }

    private func permanentlyDelete(_ selection: NotebookDeletionSelection) {
        deletionSelection = nil
        perform {
            try await beforeMutation()
            try await replica.permanentlyDelete(selection)
            expandedFolderIDs.subtract(selection.ids)
            selectedIDs.subtract(selection.ids)
            onMutation()
        }
    }

    private func deletionMessage(_ selection: NotebookDeletionSelection) -> String {
        let counts = NotebookFiles.deletionCounts(selection.items.map(\.kind))
        let names = selection.items.prefix(5).map(\.name).joined(separator: ", ")
        let remainder = selection.items.count > 5 ? ", …" : ""
        return "Delete \(counts): \(names)\(remainder)? "
            + "This cannot be undone. Other devices remove these items when they sync. "
            + "Original files you imported are kept."
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer {
                busy = false
                afterMutation()
            }
            do {
                try await operation()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct NotebookTrashItemRow: View {
    let placement: NotebookPlacement
    let depth: Int
    let origin: String?
    let isExpanded: Bool
    let busy: Bool
    let selecting: Bool
    let toggleFolder: () -> Void
    let openNote: () -> Void
    let restore: () -> Void
    let move: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Group {
                // A file in Trash opens once it is restored; its row only
                // offers the menu.
                if selecting || placement.item.kind == .attachment {
                    rowLabel
                } else {
                    Button(action: placement.item.kind == .folder ? toggleFolder : openNote) {
                        rowLabel
                    }
                    .buttonStyle(.plain)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier(itemIdentifier)
            .contextMenu {
                if !selecting {
                    if placement.item.isTrashed {
                        Button("Restore", systemImage: "arrow.uturn.backward", action: restore)
                    }
                    Button("Move…", systemImage: "folder", action: move)
                    Divider()
                    Button("Delete Permanently…", systemImage: "trash",
                           role: .destructive, action: delete)
                }
            }
            if selecting {
                if placement.item.kind == .folder {
                    Button(action: toggleFolder) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse folder" : "Expand folder")
                    .disabled(busy)
                }
            }
            if showsActions {
                Menu {
                    if placement.item.isTrashed {
                        Button("Restore", systemImage: "arrow.uturn.backward", action: restore)
                            .accessibilityIdentifier(
                                "notebook-trash-restore-" + placement.item.id.uuidString
                            )
                    } else {
                        Text("Restore the parent folder, or move this item out.")
                    }
                    Button("Move…", systemImage: "folder", action: move)
                    Divider()
                    Button("Delete Permanently…", systemImage: "trash",
                           role: .destructive, action: delete)
                } label: {
                    Label("Trash Actions", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .accessibilityIdentifier("notebook-trash-actions-" + placement.item.id.uuidString)
                .disabled(busy)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        #if os(iOS)
        .swipeActions(edge: .trailing) {
            if !selecting {
                Button("Delete", systemImage: "trash", role: .destructive, action: delete)
            }
        }
        .swipeActions(edge: .leading) {
            if !selecting, placement.item.isTrashed {
                Button("Restore", systemImage: "arrow.uturn.backward", action: restore)
                    .tint(.accentColor)
            }
        }
        #endif
    }

    private var showsActions: Bool {
        #if os(macOS)
        true
        #else
        !selecting
        #endif
    }

    private var rowLabel: some View {
        HStack(spacing: 8) {
            if !selecting, placement.item.kind == .folder {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption)
            }
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let origin {
                        Text(origin)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: placement.item.kind == .folder ? "folder"
                    : placement.item.kind == .attachment
                        ? NotebookFiles.symbol(for: placement.displayName) : "doc.text")
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var title: String {
        placement.item.kind == .note
            ? NotebookNoteName.title(from: placement.displayName)
            : placement.displayName
    }

    private var itemIdentifier: String {
        (placement.item.kind == .note
            ? "notebook-sidebar-note-" : "notebook-sidebar-folder-")
            + placement.item.id.uuidString
    }
}

private struct NotebookTrashEmptyState: View {
    var body: some View {
        VStack(spacing: 12) {
            MehFace(mood: .pleased)
            Text("Trash is empty")
                .font(.headline)
            Text("Items you move to Trash appear here until you restore or delete them.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("notebook-trash-empty")
    }
}

private struct NotebookTrashDestination: Identifiable {
    let id: UUID
    let path: String
}

private struct NotebookTrashMoveView: View {
    let destinations: [NotebookTrashDestination]
    @Binding var destination: UUID?
    let busy: Bool
    let cancel: () -> Void
    let move: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Picker("Destination", selection: $destination) {
                    Text("Top Level").tag(nil as UUID?)
                    ForEach(destinations) { destination in
                        Text(destination.path).tag(destination.id as UUID?)
                    }
                }
                .accessibilityIdentifier("notebook-move-destination")
            }
            .navigationTitle("Move Item")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move", action: move)
                        .disabled(busy)
                        .accessibilityIdentifier("notebook-confirm-move")
                }
            }
        }
        .frame(minWidth: 300, minHeight: 220)
        .interactiveDismissDisabled(busy)
    }
}
