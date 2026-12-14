import Foundation
import MehWidgetData
import NoteCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// A folder shown as a place: on iPhone a screen in Files, beside Files the
/// big side of the window.
struct NotebookFolderRoute: Hashable {
    let id: UUID
}

struct NotebookFolderPage: View {
    let scene: NotebookSceneState
    let folderID: UUID
    /// A screen in iPhone's Files rather than the big side beside Files.
    let isCompact: Bool
    /// Picked in Select mode, or with ⌘- and ⇧-clicks outside it.
    @State private var selection = NotebookBrowserSelection()
    @State private var isSelecting = false

    private var folder: NotebookPlacement? {
        scene.replica.placements.first { $0.item.id == folderID }
    }

    /// Items on their way to Trash leave at once, in List and Cards alike.
    private var children: [NotebookPlacement] {
        let children = scene.replica.orderedChildren(parentID: folderID)
        let trashing = scene.trashingIDs
        return trashing.isEmpty ? children : children.filter { !trashing.contains($0.item.id) }
    }

    private var view: NotebookFolderView { scene.navigationState.folderView(folderID) }

    var body: some View {
        Group {
            if let folder {
                content(folder)
            } else {
                MehStyle.paperColor
            }
        }
        .background(MehStyle.paperColor.ignoresSafeArea())
        // Beside Files the page shows its own large title.
        .navigationTitle(isCompact ? folder?.displayName ?? "" : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, Binding(
            get: { isSelecting ? .active : .inactive },
            set: { isSelecting = $0.isEditing }
        ))
        #endif
        .toolbar { toolbar }
        #if os(iOS)
        // A move from this page reports here, above the Files screen.
        .overlay(alignment: .bottom) {
            if isCompact { NotebookLinkUpdateBar(scene: scene) }
        }
        #endif
        .onChange(of: children.map(\.item.id)) { _, ids in
            selection.prune(to: Set(ids))
        }
        .onChange(of: folderID) { _, _ in endSelecting() }
        .accessibilityIdentifier("notebook-folder-page")
    }

    @ViewBuilder
    private func content(_ folder: NotebookPlacement) -> some View {
        if view == .cards {
            NotebookFolderCards(
                scene: scene, folderID: folderID, isCompact: isCompact, children: children,
                header: header(folder), selection: $selection, isSelecting: isSelecting,
                open: open
            )
        } else {
            NotebookFolderList(
                scene: scene, folderID: folderID, isCompact: isCompact, children: children,
                header: header(folder), selection: $selection, isSelecting: isSelecting,
                open: open, select: beginSelecting
            )
        }
    }

    /// Where the title and the content start, in List and in Cards alike,
    /// so switching between the two moves nothing.
    static func margin(isCompact: Bool) -> CGFloat { isCompact ? 20 : 32 }

    private func header(_ folder: NotebookPlacement) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            NotebookPathLine(
                scene: scene, folderIDs: scene.folderChain(to: folder.parentID),
                isCompact: isCompact
            )
            Text(folder.displayName)
                .font(.largeTitle.weight(.bold))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("notebook-folder-page-title")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // A Mac list row would otherwise read its parts as one element.
        .accessibilityElement(children: .contain)
    }

    private func open(_ placement: NotebookPlacement) {
        guard !scene.busy, scene.editingID != placement.item.id else { return }
        let id = placement.item.id
        let isFolder = placement.item.kind == .folder
        if isFolder, scene.editingID == nil {
            scene.openFolderPage(id, fromPage: true)
            return
        }
        if placement.item.kind == .attachment {
            scene.perform { [scene] in
                try await scene.commitInlineNameIfNeeded()
            } onSuccess: { [scene] in
                scene.openAttachment(id)
            }
            return
        }
        // As in Files, a pending name is saved first; if that fails, its
        // field stays.
        scene.perform { [scene] in
            try await scene.commitInlineNameIfNeeded()
            if !isFolder { try await scene.selectNote(id) }
        } onSuccess: { [scene] in
            if isFolder { scene.openFolderPage(id, fromPage: true) }
        }
    }

    private func beginSelecting(_ id: UUID? = nil) {
        selection.clear()
        if let id { selection.toggle(id) }
        isSelecting = true
    }

    private func endSelecting() {
        isSelecting = false
        selection.clear()
    }

    /// As in Files, several items picked with the pointer get the same bar
    /// as Select mode, without its circles.
    private var showsSelectionControls: Bool {
        isSelecting || selection.count > 1
    }

    /// In the order shown: Cards put folders above notes.
    private var selectedIDs: [UUID] {
        let shown = view == .cards ? NotebookFolderCards<EmptyView>.displayOrder(children)
            : children.map(\.item.id)
        return selection.orderedIDs(in: shown)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if showsSelectionControls {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: endSelecting)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("notebook-folder-page-done")
            }
            #if os(iOS)
            ToolbarItem(placement: .bottomBar) { moveButton }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text("\(selection.count) selected").font(.headline)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { trashButton }
            #else
            ToolbarItemGroup {
                moveButton
                trashButton
            }
            #endif
        } else {
            ToolbarItem {
                Picker("View", selection: Binding(
                    get: { view },
                    set: { scene.navigationState.setFolderView($0, for: folderID) }
                )) {
                    Label("List", systemImage: "list.bullet")
                        .accessibilityLabel("List")
                        .tag(NotebookFolderView.list)
                    Label("Cards", systemImage: "square.grid.2x2")
                        .accessibilityLabel("Cards")
                        .tag(NotebookFolderView.cards)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("notebook-folder-view")
            }
            // The switch brings its own track; a shared glass capsule around
            // it would draw a second one.
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed)
            ToolbarItem { actionsMenu }
            if !isCompact { ToolbarItem { closeButton } }
            #if os(iOS)
            if isCompact {
                // The page shows its title, as a note does; the bar keeps it
                // only for the Back menu.
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
            if isCompact && NotebookLibraryNewNote.usesBottomBar {
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) { NotebookLibraryNewNote(scene: scene) }
                    .sharedBackgroundVisibility(.hidden)
            } else if isCompact || scene.columnVisibility == .detailOnly {
                ToolbarItem { NotebookLibraryNewNote(scene: scene) }
                    .sharedBackgroundVisibility(.hidden)
            }
            #endif
        }
    }

    private var closeButton: some View {
        Button {
            scene.closeFolderPage()
        } label: {
            Label("Close", systemImage: "xmark")
        }
        .keyboardShortcut(.cancelAction)
        .help("Close the folder and return to the note")
        .accessibilityIdentifier("notebook-folder-page-close")
    }

    private var actionsMenu: some View {
        Menu {
            Button("New Note", systemImage: "square.and.pencil") {
                scene.createItem(kind: .note, parentID: folderID)
            }
            Button("New Folder", systemImage: "folder.badge.plus") {
                scene.createItem(kind: .folder, parentID: folderID)
            }
            NotebookTemplateCreationButton(scene: scene)
            Divider()
            Button("Select", systemImage: "checkmark.circle") { beginSelecting() }
            .disabled(children.isEmpty)
            .accessibilityIdentifier("notebook-folder-page-select")
            NotebookSortMenu(scene: scene, parentID: folderID)
        } label: {
            Label("Folder Actions", systemImage: "ellipsis")
        }
        .disabled(scene.busy)
        .accessibilityIdentifier("notebook-folder-page-actions")
    }

    private var moveButton: some View {
        Button {
            scene.beginMoving(selectedIDs)
            endSelecting()
        } label: {
            Label("Move…", systemImage: "arrow.forward.folder")
        }
        .disabled(scene.busy || selection.isEmpty)
        .accessibilityIdentifier("notebook-folder-page-move")
    }

    private var trashButton: some View {
        Button(role: .destructive) {
            scene.trashItems(selectedIDs)
            endSelecting()
        } label: {
            Label("Trash", systemImage: "trash")
        }
        .labelStyle(.titleAndIcon)
        .disabled(scene.busy || selection.isEmpty)
        .accessibilityIdentifier("notebook-folder-page-trash")
    }
}

/// "Top Level › Projects › Lisbon trip" above a folder's or note's title.
/// Each part opens that folder's page. Beside Files, the sidebar already is
/// Top Level, so the path starts at the first folder there.
struct NotebookPathLine: View {
    let scene: NotebookSceneState
    let folderIDs: [UUID]
    let isCompact: Bool

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: scene.replica.placements
            .filter { folderIDs.contains($0.item.id) }
            .map { ($0.item.id, $0.displayName) })
        let parts: [(id: UUID?, name: String)] = (isCompact ? [(nil, String(localized: "Top Level"))] : [])
            + folderIDs.map { (Optional($0), names[$0] ?? "") }
        if !parts.isEmpty {
            ViewThatFits(in: .horizontal) {
                line(parts)
                line(Array(parts.suffix(2)), hiding: Array(parts.dropLast(2)))
                line(Array(parts.suffix(1)), hiding: Array(parts.dropLast(1)), truncates: true)
            }
            .font(.subheadline)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Folder path")
            .accessibilityIdentifier("notebook-path-line")
        }
    }

    /// A path too long for the line shows its end; "…" lists the folders it
    /// hides, Top Level included. A last folder too long even on its own
    /// truncates, so it never widens the title below it.
    private func line(
        _ parts: [(id: UUID?, name: String)], hiding hidden: [(id: UUID?, name: String)] = [],
        truncates: Bool = false
    ) -> some View {
        HStack(spacing: 4) {
            if !hidden.isEmpty {
                Menu {
                    ForEach(Array(hidden.enumerated().reversed()), id: \.offset) { _, part in
                        Button(part.name) { open(part) }
                    }
                } label: {
                    Text("…").foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(scene.busy)
                .accessibilityLabel("Folders above")
                .accessibilityIdentifier("notebook-path-more")
                separator
            }
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 { separator }
                Button(part.name) { open(part) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: !truncates, vertical: true)
                .disabled(scene.busy)
                .accessibilityIdentifier("notebook-path-" + (part.id?.uuidString ?? "top-level"))
            }
        }
    }

    private func open(_ part: (id: UUID?, name: String)) {
        if let id = part.id { scene.openFolderPage(id) } else { scene.openTopLevel() }
    }

    private var separator: some View {
        Image(systemName: "chevron.forward")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

/// A folder's notes and folders as rows, notes with their first words.
private struct NotebookFolderList<Header: View>: View {
    #if os(iOS)
    @State private var drop: NotebookPageListDrop
    #endif
    let scene: NotebookSceneState
    let folderID: UUID
    let isCompact: Bool
    let children: [NotebookPlacement]
    let header: Header
    @Binding var selection: NotebookBrowserSelection
    let isSelecting: Bool
    let open: (NotebookPlacement) -> Void
    /// Starts Select mode with a row picked.
    let select: (UUID) -> Void
    #if os(iOS)
    @State private var clicks: NotebookBrowserScrollReference
    @Environment(\.mehPalette) private var palette
    #endif

    init(
        scene: NotebookSceneState, folderID: UUID, isCompact: Bool,
        children: [NotebookPlacement], header: Header,
        selection: Binding<NotebookBrowserSelection>, isSelecting: Bool,
        open: @escaping (NotebookPlacement) -> Void, select: @escaping (UUID) -> Void
    ) {
        self.scene = scene
        self.folderID = folderID
        self.isCompact = isCompact
        self.children = children
        self.header = header
        _selection = selection
        self.isSelecting = isSelecting
        self.open = open
        self.select = select
        #if os(iOS)
        _drop = State(initialValue: NotebookPageListDrop(scene: scene, folderID: folderID))
        _clicks = State(initialValue: NotebookBrowserScrollReference())
        #endif
    }

    var body: some View {
        List(selection: Binding(
            get: { selection.selectedIDs },
            set: { setSelection($0) }
        )) {
            header
                .listRowInsets(.vertical, 0)
                .listRowInsets(.horizontal, rowInset)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .selectionDisabled()
                .padding(.bottom, 8)
            if children.isEmpty {
                NotebookFolderEmpty()
                    #if os(iOS)
                    .background(NotebookBrowserUIKitSharedDropReader(coordinator: drop.reader))
                    #endif
                    .listRowInsets(.horizontal, rowInset)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            } else {
                ForEach(children, id: \.item.id) { placement in
                    NotebookFolderRow(
                        scene: scene, placement: placement, isCompact: isCompact,
                        isPicked: isPicked(placement.item.id))
                        #if os(iOS)
                        .background(NotebookBrowserUIKitSharedDropReader(coordinator: drop.reader))
                        // Any row on screen finds the List for the click
                        // reader. On the header it nudged the title off
                        // where Cards shows it.
                        .background(NotebookBrowserScrollReader(reference: clicks))
                        .notebookBrowserRowGeometry(
                            itemID: placement.item.id, state: drop.rows)
                        #endif
                        #if os(macOS)
                        // As in Files, a plain click opens; ⌘ and ⇧ select.
                        .simultaneousGesture(TapGesture().onEnded {
                            guard !isSelecting, NotebookPointerClick.current == .plain else { return }
                            selection.selectOnly(placement.item.id)
                            open(placement)
                        })
                        #endif
                        .notebookDragSource(enabled: scene.editingID == nil) {
                            scene.beginBrowserDrag(
                                placement.item.id,
                                selection: selection.orderedIDs(in: children.map(\.item.id)))
                        } preview: {
                            NotebookDragPreview(
                                scene: scene, id: placement.item.id,
                                count: selection.contains(placement.item.id)
                                    ? selection.count : 1)
                        }
                        .tag(placement.item.id)
                        .listRowInsets(.horizontal, rowInset)
                        .listRowSeparator(.hidden)
                        .listRowBackground(
                            rowBackground(placement.item.id)
                                .padding(.horizontal, highlightInset))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !isSelecting, scene.editingID == nil {
                                Button(role: .destructive) {
                                    scene.trashItems([placement.item.id])
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("Move to Trash")
                            }
                        }
                        #if os(iOS)
                        // As in Files, swiping right starts Select mode.
                        // Without it, the swipe ended as a tap that opened
                        // the row.
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if !showsSelectionControls, scene.editingID == nil {
                                Button {
                                    // An open swipe can outlive a pointer
                                    // selection.
                                    guard !showsSelectionControls else { return }
                                    select(placement.item.id)
                                } label: {
                                    Image(systemName: "checkmark.circle")
                                }
                                .tint(.accentColor)
                                .accessibilityLabel("Select")
                                .accessibilityIdentifier("notebook-folder-page-swipe-select")
                            }
                        }
                        #endif
                }
                NotebookLibraryFooter(
                    noteCount: noteCount,
                    fileCount: children.count { $0.item.kind == .attachment }) { _ in }
                    .listRowInsets(.horizontal, rowInset)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
        }
        .notebookPageListStyle(isCompact: isCompact)
        .scrollContentBackground(.hidden)
        .notebookPageEdgeEffect()
        .notebookPageDragSession(scene)
        #if os(iOS)
        .onChange(of: folderID, initial: true) { drop.folderID = folderID }
        .onDisappear { drop.reader.detach() }
        // A key press, such as Return, isn't the last click.
        .onKeyPress { _ in
            clicks.discardClick()
            return .ignored
        }
        #endif
        #if os(macOS)
        // As in Files, AppKit tracks the drag; the header is the first row.
        .overlay(NotebookPageDragReader(
            scene: scene, selection: $selection, order: children.map(\.item.id),
            source: { row in
                children.indices.contains(row - 1) ? children[row - 1].item.id : nil
            }))
        #endif
        .contextMenu(forSelectionType: UUID.self) { ids in
            if scene.editingID == nil, !isSelecting {
                if ids.count == 1, let id = ids.first,
                   let placement = children.first(where: { $0.item.id == id }) {
                    NotebookItemActions(scene: scene, placement: placement)
                } else if !ids.isEmpty {
                    Button("Move Selected…") { scene.beginMoving(Array(ids)) }
                    Button("Trash Selected", role: .destructive) {
                        scene.trashItems(Array(ids))
                    }
                }
            }
        } primaryAction: { ids in
            guard !isSelecting, clickKind == .plain,
                  ids.count == 1, let id = ids.first,
                  let placement = children.first(where: { $0.item.id == id }) else { return }
            selection.clear()
            open(placement)
        }
    }

    private var showsSelectionControls: Bool {
        isSelecting || selection.count > 1
    }

    /// The pointer click the List is reporting. iPadOS List also opens a
    /// ⌘- or ⇧-clicked row.
    private var clickKind: NotebookBrowserSelection.Click {
        #if os(iOS)
        clicks.recentClickKind ?? .plain
        #else
        NotebookPointerClick.current
        #endif
    }

    /// A plain tap opens its row; ⌘ and ⇧ pick rows in place, as in Files.
    /// The note the page covers isn't shown as open, so picking never
    /// starts from it.
    private func setSelection(_ ids: Set<UUID>) {
        if isSelecting {
            selection.selectAll(Array(ids))
            return
        }
        #if os(iOS)
        // iPadOS List replaces its selection on every click.
        if let click = clicks.takeClick(), click.kind != .plain,
           let id = drop.rows.rowID(at: click.location),
           selection.click(id, click.kind, proposed: ids, in: children.map(\.item.id)) {
            return
        }
        selection.clear()
        #else
        selection.selectAll(Array(ids))
        #endif
    }

    private var noteCount: Int {
        children.count { $0.item.kind == .note }
    }

    /// Rows start where Cards do. On iPhone rows take the whole margin as
    /// inset; beside Files the inset-grouped List keeps 20 points of its
    /// own, as the Mac's table keeps 8.
    private var rowInset: CGFloat {
        NotebookFolderPage.margin(isCompact: isCompact) - listMargin
    }

    /// iOS rows draw their highlight clear of the edges.
    private var highlightInset: CGFloat {
        #if os(iOS)
        isCompact ? 8 : 24 - listMargin
        #else
        0
        #endif
    }

    private var listMargin: CGFloat {
        #if os(iOS)
        isCompact ? 0 : 20
        #else
        8
        #endif
    }

    /// Picked with ⌘ or ⇧. Select mode shows its circles instead; the Mac
    /// List draws its own selection.
    private func isPicked(_ id: UUID) -> Bool {
        #if os(iOS)
        !isSelecting && selection.contains(id)
        #else
        false
        #endif
    }

    private func rowBackground(_ id: UUID) -> Color {
        if let target = scene.browserDrag.target, target.position == .into,
           target.rowID == id {
            return Color.accentColor.opacity(0.16)
        }
        #if os(iOS)
        // The custom background hides the List's own selected fill, so a
        // picked row is filled with the tint, as in Files.
        if isPicked(id) { return palette.accentColor ?? .accentColor }
        #endif
        return .clear
    }
}

private struct NotebookFolderRow: View {
    let scene: NotebookSceneState
    let placement: NotebookPlacement
    let isCompact: Bool
    /// On the tint, so the row's words turn white.
    var isPicked = false

    /// The icon starts the row.
    static let iconWidth: CGFloat = 28

    var body: some View {
        let id = placement.item.id
        let isFolder = placement.item.kind == .folder
        HStack(spacing: 12) {
            Group {
                if isFolder {
                    NotebookFolderIcon(
                        systemName: scene.replica.defaultNewNoteParentID == id ? "tray" : "folder")
                } else if placement.item.kind == .attachment {
                    NotebookFileIcon(name: placement.displayName).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                }
            }
            .frame(width: Self.iconWidth)
            VStack(alignment: .leading, spacing: 2) {
                NotebookFolderItemName(scene: scene, placement: placement, isCompact: isCompact)
                if let file = placement.item.attachment {
                    Text(NotebookFiles.summary(name: placement.displayName, content: file))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !isFolder {
                    Text(scene.filePreview(for: id) ?? " ")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("notebook-folder-page-preview-" + id.uuidString)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isFolder {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            } else if placement.item.kind == .attachment {
                NotebookFileState(scene: scene, id: id)
            }
        }
        .padding(.vertical, isFolder ? 6 : 4)
        .frame(minHeight: 44)
        .foregroundStyle(isPicked ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .contentShape(Rectangle())
        .onAppear { if placement.item.kind == .note { scene.pageRowAppeared(id) } }
        .onDisappear { scene.pageRowDisappeared(id) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(
            (isFolder ? "notebook-folder-page-folder-"
                : placement.item.kind == .attachment ? "notebook-folder-page-file-"
                : "notebook-folder-page-note-") + id.uuidString)
    }
}

/// A note's or folder's name, or the name field while it is renamed. Beside
/// Files the sidebar shows that field, so the page keeps the name.
private struct NotebookFolderItemName: View {
    let scene: NotebookSceneState
    let placement: NotebookPlacement
    let isCompact: Bool
    var font: Font = .body.weight(.medium)
    @FocusState private var focused: Bool

    var body: some View {
        if isCompact, scene.editingID == placement.item.id {
            TextField("Name", text: Bindable(scene).proposedName)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { scene.submitInlineName() }
                .onAppear { focused = true }
                .autocorrectionDisabled(placement.item.kind == .folder)
                .accessibilityIdentifier("notebook-folder-page-name")
        } else {
            Group {
                if placement.item.kind == .attachment {
                    NotebookFileName(name: placement.displayName)
                } else {
                    Text(placement.item.kind == .note
                        ? NotebookNoteName.title(from: placement.displayName)
                        : placement.displayName)
                        .lineLimit(1)
                }
            }
            .font(font)
        }
    }
}

/// A folder's notes as small sheets of paper that show their first lines,
/// with its folders as tiles on top.
private struct NotebookFolderCards<Header: View>: View {
    @State private var frames = NotebookCardFrames()
    let scene: NotebookSceneState
    let folderID: UUID
    let isCompact: Bool
    let children: [NotebookPlacement]
    let header: Header
    @Binding var selection: NotebookBrowserSelection
    let isSelecting: Bool
    let open: (NotebookPlacement) -> Void
    #if os(iOS)
    @State private var clicks = NotebookBrowserScrollReference()
    #endif

    private var displayOrder: [UUID] { Self.displayOrder(children) }

    /// Folders show above notes, and files below them, whatever their
    /// order in the folder.
    static func displayOrder(_ children: [NotebookPlacement]) -> [UUID] {
        [NotebookItemKind.folder, .note, .attachment].flatMap { kind in
            children.filter { $0.item.kind == kind }.map(\.item.id)
        }
    }

    var body: some View {
        let folders = children.filter { $0.item.kind == .folder }
        let files = children.filter { $0.item.kind == .attachment }
        let notes = children.filter { $0.item.kind == .note }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                    #if os(iOS)
                    .background(NotebookBrowserScrollReader(reference: clicks))
                    #endif
                if children.isEmpty {
                    NotebookFolderEmpty()
                }
                if !folders.isEmpty {
                    NotebookFlowLayout(spacing: 8) {
                        ForEach(folders, id: \.item.id) { folder in
                            NotebookFolderTile(
                                scene: scene, placement: folder, isCompact: isCompact,
                                isSelected: selection.contains(folder.item.id),
                                isSelecting: isSelecting
                            ) { tap(folder) }
                            .contextMenu { menu(for: folder) }
                            .notebookCardDragSource(folder.item.id, enabled: scene.editingID == nil)
                            .notebookPageDropTarget(
                                scene: scene, folderID: folder.item.id, isFolder: true)
                            .notebookCardFrame(folder.item.id, in: frames)
                        }
                    }
                }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: isCompact ? 150 : 190), spacing: 14)],
                    spacing: 14
                ) {
                    ForEach(notes, id: \.item.id) { note in
                        NotebookNoteCard(
                            scene: scene, placement: note, isCompact: isCompact,
                            isSelected: selection.contains(note.item.id),
                            isSelecting: isSelecting
                        ) { tap(note) }
                        .notebookCardDragSource(note.item.id, enabled: scene.editingID == nil)
                        .notebookCardFrame(note.item.id, in: frames)
                        .contextMenu { menu(for: note) }
                    }
                }
                if !files.isEmpty {
                    NotebookFlowLayout(spacing: 8) {
                        ForEach(files, id: \.item.id) { file in
                            NotebookFolderTile(
                                scene: scene, placement: file, isCompact: isCompact,
                                isSelected: selection.contains(file.item.id),
                                isSelecting: isSelecting
                            ) { tap(file) }
                            .contextMenu { menu(for: file) }
                            .notebookCardDragSource(file.item.id, enabled: scene.editingID == nil)
                            .notebookCardFrame(file.item.id, in: frames)
                        }
                    }
                }
                if !notes.isEmpty || !files.isEmpty {
                    NotebookLibraryFooter(noteCount: notes.count, fileCount: files.count) { _ in }
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, NotebookFolderPage.margin(isCompact: isCompact))
            .padding(.bottom, 24)
            #if os(iOS)
            // Selected cards lift together, as selected rows do in List.
            .dragContainer(for: NotebookPageDragItem.self) { (ids: [UUID]) -> [NotebookPageDragItem] in
                // A rejected begin leaves another drag's token in place.
                guard let first = ids.first,
                      scene.beginBrowserDrag(first, selection: ids)
                          .hasItemConformingToTypeIdentifier(UTType.mehNotebookItem.identifier),
                      let token = scene.browserDrag.drag?.token else { return [] }
                let link = scene.browserDrag.link
                return ids.map { NotebookPageDragItem(id: $0, token: token, link: link) }
            }
            .dragContainerSelection(selection.orderedIDs(in: displayOrder))
            // As in Files, no outside-app setting, so a single card's link
            // can open a new window.
            .dragConfiguration(DragConfiguration(
                operationsWithinApp: .init(allowMove: true)))
            #endif
        }
        .scrollContentBackground(.hidden)
        .notebookPageEdgeEffect()
        .notebookPageDragSession(scene)
        #if os(iOS)
        // A key press, such as Space on a card, isn't the last click.
        .onKeyPress { _ in
            clicks.discardClick()
            return .ignored
        }
        // Beside the folder tiles, the page takes drops into its own folder.
        // A tile that turns a drop down must not pass it on to the page.
        .coordinateSpace(.named(NotebookCardFrames.space))
        .onDrop(of: [.mehNotebookItem], delegate: NotebookPageDropDelegate(
            scene: scene, isTargeted: .constant(false), keepsItemsInPlace: true,
            target: { [frames] point in
                let overFolder = folders.contains {
                    frames.items[$0.item.id]?.contains(point) == true
                }
                return overFolder ? nil : scene.pageItselfDropTarget(folderID)
            }))
        #endif
        #if os(macOS)
        .overlay(NotebookPageDragReader(
            scene: scene, selection: $selection, order: displayOrder,
            source: { _ in nil },
            sourceAtPoint: { point in frames.items.first { $0.value.contains(point) }?.key }))
        #endif
    }

    /// Like a row: a tap opens, ⌘ and ⇧ pick in place.
    private func tap(_ placement: NotebookPlacement) {
        let id = placement.item.id
        #if os(iOS)
        // Taken, so a later keyboard activation isn't this click.
        let click = clicks.takeClick()
        #endif
        if isSelecting {
            selection.toggle(id)
            return
        }
        #if os(iOS)
        let kind = click?.kind ?? .plain
        #else
        let kind = NotebookPointerClick.current
        #endif
        if kind != .plain {
            selection.click(id, kind, proposed: [id], in: displayOrder)
            return
        }
        selection.clear()
        open(placement)
    }

    @ViewBuilder
    private func menu(for placement: NotebookPlacement) -> some View {
        if !isSelecting {
            if selection.count > 1, selection.contains(placement.item.id) {
                let ids = selection.orderedIDs(in: displayOrder)
                Button("Move Selected…") { scene.beginMoving(ids) }
                Button("Trash Selected", role: .destructive) { scene.trashItems(ids) }
            } else {
                NotebookItemActions(scene: scene, placement: placement)
            }
        }
    }
}

/// Where each card and folder tile is: in the window for Mac drags, on
/// iOS in the page, for drops beside the folder tiles.
private final class NotebookCardFrames {
    static let space = "notebook-cards-page"
    var items: [UUID: CGRect] = [:]
}

private struct NotebookFolderTile: View {
    let scene: NotebookSceneState
    let placement: NotebookPlacement
    let isCompact: Bool
    let isSelected: Bool
    let isSelecting: Bool
    let action: () -> Void

    var body: some View {
        let id = placement.item.id
        NotebookPageButton(
            isRenaming: isCompact && scene.editingID == id, action: action
        ) {
            HStack(spacing: 8) {
                // A picked tile shows its check outside Select mode too.
                if isSelecting || isSelected {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }
                if placement.item.kind == .attachment {
                    NotebookFileIcon(name: placement.displayName).foregroundStyle(.secondary)
                } else {
                    NotebookFolderIcon(
                        systemName: scene.replica.defaultNewNoteParentID == id ? "tray" : "folder")
                }
                NotebookFolderItemName(
                    scene: scene, placement: placement, isCompact: isCompact, font: .body)
                    .foregroundStyle(.primary)
                if placement.item.kind == .attachment {
                    NotebookFileState(scene: scene, id: id)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background {
                // Files sit on the same paper as note cards; folders keep
                // their own tile.
                if placement.item.kind == .attachment {
                    RoundedRectangle(cornerRadius: 12).fill(NotebookSidebarPalette.recents)
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08))
                } else {
                    RoundedRectangle(cornerRadius: 12).fill(.background.secondary)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2 : 0)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        // Off while renamed; it would replace the name field's own.
        .accessibilityIdentifier(
            (placement.item.kind == .attachment
                ? "notebook-folder-page-file-" : "notebook-folder-page-folder-") + id.uuidString,
            isEnabled: !(isCompact && scene.editingID == id))
    }
}

/// A note as a small sheet of paper with its first lines.
private struct NotebookNoteCard: View {
    let scene: NotebookSceneState
    let placement: NotebookPlacement
    let isCompact: Bool
    let isSelected: Bool
    let isSelecting: Bool
    let action: () -> Void
    @State private var preview: NotebookNotePreview?

    var body: some View {
        let id = placement.item.id
        NotebookPageButton(
            isRenaming: isCompact && scene.editingID == id, action: action
        ) {
            VStack(alignment: .leading, spacing: 6) {
                NotebookFolderItemName(
                    scene: scene, placement: placement, isCompact: isCompact,
                    font: .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.trailing, isSelecting || isSelected ? 22 : 0)
                    .layoutPriority(1)
                NotebookCardText(markdown: preview?.text ?? "")
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                           alignment: .topLeading)
                    .clipped()
                    .mask(LinearGradient(
                        stops: [.init(color: .black, location: 0.7),
                                .init(color: .clear, location: 1)],
                        startPoint: .top, endPoint: .bottom))
                if let date = preview?.modifiedAt {
                    Text(date, format: .dateTime.month(.abbreviated).day())
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .layoutPriority(1)
                }
            }
            .padding(12)
            .frame(height: 190, alignment: .top)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NotebookSidebarPalette.recents, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                        lineWidth: isSelected ? 2.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                // A picked card shows its check outside Select mode too.
                if isSelecting || isSelected {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .padding(8)
                }
            }
            .contentShape(.rect(cornerRadius: 14))
        }
        .task(id: NotebookCardSource(id, in: scene.replica.searchRevision)) {
            // A first load is immediate; refreshes wait until edits pause.
            if preview != nil {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            preview = try? await scene.replica.notePreview(for: id, characterLimit: 600)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        // Off while renamed; it would replace the name field's own.
        .accessibilityIdentifier(
            "notebook-folder-page-card-" + id.uuidString,
            isEnabled: !(isCompact && scene.editingID == id))
    }
}

/// The first lines of a note as they look in it: headings, list items and
/// tasks, without the Markdown signs.
private struct NotebookCardText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                switch line {
                case .heading(let text):
                    Text(text).font(.caption.weight(.semibold))
                case .task(let text, let done):
                    Label {
                        Text(text)
                    } icon: {
                        Image(systemName: done ? "checkmark.square.fill" : "square")
                    }
                    .labelStyle(NotebookCardLineLabelStyle())
                case .item(let text):
                    Label { Text(text) } icon: { Text("•") }
                        .labelStyle(NotebookCardLineLabelStyle())
                case .text(let text):
                    Text(text)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(3)
    }

    private enum Line {
        case heading(String)
        case task(String, done: Bool)
        case item(String)
        case text(String)
    }

    private var lines: [Line] {
        var result: [Line] = []
        var inFence = false
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle(); continue }
            if line.isEmpty || line.allSatisfy({ "-*_=|: ".contains($0) }) { continue }
            func plain(_ text: Substring) -> String {
                MarkdownExcerpt.plain(String(text)).text
            }
            if inFence {
                result.append(.text(line))
            } else if line.hasPrefix("#") {
                result.append(.heading(plain(line.drop { $0 == "#" || $0 == " " })))
            } else if let task = ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] "]
                .first(where: line.hasPrefix) {
                result.append(.task(plain(line.dropFirst(task.count)),
                                    done: task.contains("x") || task.contains("X")))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                result.append(.item(plain(line.dropFirst(2))))
            } else {
                result.append(.text(plain(Substring(line))))
            }
            if result.count == 9 { break }
        }
        return result
    }
}

private struct NotebookCardLineLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            configuration.icon
            configuration.title
        }
    }
}

private struct NotebookFolderEmpty: View {
    var body: some View {
        VStack(spacing: 8) {
            MehFace(mood: .neutral)
            Text("Nothing in here.")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .accessibilityIdentifier("notebook-folder-page-empty")
    }
}

/// Places its views in rows, starting a new row when one is full.
private struct NotebookFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: bounds.minY + row.y),
                    proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
                x += min(size.width, bounds.width) + spacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let itemWidth = min(size.width, width)
            if !row.indices.isEmpty, row.width + spacing + itemWidth > width {
                rows.append(row)
                row = Row(y: row.y + row.height + spacing)
            }
            row.width += (row.indices.isEmpty ? 0 : spacing) + itemWidth
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

/// What a card's text was read from: an open note changes with its editor,
/// including edits sync applies to it, and a stored one with note bodies.
private enum NotebookCardSource: Equatable {
    case editor(Data)
    case stored(UInt64)

    init(_ id: UUID, in revision: NotebookSearchRevision) {
        self = revision.openNotes.first { $0.id == id }
            .map { .editor($0.revision) } ?? .stored(revision.bodyGeneration)
    }
}

private extension View {
    @ViewBuilder
    func notebookCardFrame(_ id: UUID, in frames: NotebookCardFrames) -> some View {
        #if os(macOS)
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            frames.items[id] = $0
        }
        .onDisappear { frames.items[id] = nil }
        #else
        onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(NotebookCardFrames.space))
        } action: {
            frames.items[id] = $0
        }
        .onDisappear { frames.items[id] = nil }
        #endif
    }
}

#if os(macOS)
/// Drags a page's rows or cards onto a folder in Files, like Files' own
/// rows: a selected item takes the page's other selected items along.
private struct NotebookPageDragReader: View {
    let scene: NotebookSceneState
    @Binding var selection: NotebookBrowserSelection
    /// The page's items as shown, so a drag moves them in that order.
    let order: [UUID]
    let source: (Int) -> UUID?
    var sourceAtPoint: ((CGPoint) -> UUID?)?

    var body: some View {
        NotebookBrowserAppKitDragReader(
            state: scene.browserDrag,
            canBegin: { !scene.busy && scene.editingID == nil && !scene.search.isPresented },
            sourceAt: { sourceAtPoint?($0) },
            selectSource: { id in
                if !selection.contains(id) { selection.selectOnly(id) }
            },
            begin: { scene.beginBrowserDrag($0, selection: selection.orderedIDs(in: order)) },
            clickEmptySpace: { _ in },
            tracksOwnScrollView: true,
            sourceAtRow: sourceAtPoint == nil ? source : nil
        )
    }
}
#endif

#if os(macOS)
/// The modifier of the Mac click being handled: ⌘ and ⇧ pick items rather
/// than open one. The click's own flags count, not only keys held right now.
enum NotebookPointerClick {
    static var current: NotebookBrowserSelection.Click {
        let flags = (NSApp.currentEvent?.modifierFlags ?? []).union(NSEvent.modifierFlags)
        return flags.contains(.shift) ? .shift : flags.contains(.command) ? .command : .plain
    }
}
#endif

/// A card or tile's tap. On the Mac a Button would track the mouse itself,
/// and the drag onto a folder in Files would never start. While it is
/// renamed, the name field stands on its own.
private struct NotebookPageButton<Label: View>: View {
    var isRenaming = false
    let action: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        if isRenaming {
            label
        } else {
            button
        }
    }

    @ViewBuilder
    private var button: some View {
        #if os(macOS)
        label
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            // Like a button, reachable with Tab when keyboard navigation
            // is on, and Space or Return opens it.
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.space, .return]) { _ in
                action()
                return .handled
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
        #else
        Button(action: action) { label }
            .buttonStyle(.plain)
        #endif
    }
}

private extension View {
    @ViewBuilder
    func notebookPageListStyle(isCompact: Bool) -> some View {
        #if os(iOS)
        if isCompact {
            listStyle(.plain)
        } else {
            // Beside Files a plain List reaches under the sidebar, and a
            // swipe slid its row past the sidebar's width (FB19785883). An
            // inset-grouped one keeps its rows beside the sidebar; its side
            // margins must stay for that.
            listStyle(.insetGrouped)
                .contentMargins(.top, 0, for: .scrollContent)
        }
        #else
        listStyle(.plain)
        #endif
    }

    /// The hard edge effect lays a white strip under the bottom bar, as in
    /// Files.
    func notebookPageEdgeEffect() -> some View {
        scrollEdgeEffectStyle(.soft, for: .all)
    }

    @ViewBuilder
    func notebookCardDragSource(_ id: UUID, enabled: Bool) -> some View {
        #if os(iOS)
        if enabled { draggable(containerItemID: id) } else { self }
        #else
        self
        #endif
    }

    @ViewBuilder
    func notebookPageDropTarget(
        scene: NotebookSceneState, folderID: UUID, isFolder: Bool
    ) -> some View {
        #if os(iOS)
        if isFolder {
            modifier(NotebookPageDropTarget(scene: scene, folderID: folderID))
        } else { self }
        #else
        self
        #endif
    }

    /// As in Files, a drag that ends without a drop leaves nothing behind.
    func notebookPageDragSession(_ scene: NotebookSceneState) -> some View {
        #if os(iOS)
        onDragSessionUpdated { scene.browserDrag.sessionUpdated($0) }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// A card in a drag carries only the drag's token, as rows do.
private struct NotebookPageDragItem: Transferable, Identifiable {
    let id: UUID
    let token: UUID
    /// A single note's link, as in Files.
    let link: URL?

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .mehNotebookItem) {
            Data($0.token.uuidString.utf8)
        }
        .visibility(.ownProcess)
        // SwiftUI also asks for the proxy of items it won't export.
        ProxyRepresentation { (item: Self) in item.link ?? MehWidgetLink.note(item.id).url }
            .exportingCondition { $0.link != nil }
    }
}

/// List owns drops on its rows, so a page's list takes them as Files does:
/// a folder row takes the drop, and anywhere else the page's own folder.
@MainActor
private final class NotebookPageListDrop {
    /// Finds rows from their cells, which UIKit can move without the rows
    /// noticing, as in Files. Kept apart from Files' own rows, which show
    /// the same folders beside the page on iPad.
    let rows = NotebookBrowserDragState()
    /// The page can show another folder without a new list.
    var folderID: UUID
    private(set) var reader: NotebookBrowserUIKitDropReader.Coordinator!

    init(scene: NotebookSceneState, folderID: UUID) {
        self.folderID = folderID
        let rows = rows
        reader = NotebookBrowserUIKitDropReader.Coordinator(
            interaction: NotebookBrowserDropInteraction(
                state: scene.browserDrag,
                resolve: { [weak self] point in
                    guard let self else { return nil }
                    if let id = rows.cellRowID(at: point),
                       scene.replica.placements.first(where: { $0.item.id == id })?
                           .item.kind == .folder {
                        return scene.pageDropTarget(id)
                    }
                    return scene.pageItselfDropTarget(self.folderID)
                },
                expand: { _ in },
                // Items already in the target folder stay where they are,
                // as in Files. This doesn't depend on the page's folder,
                // which can change before the drop's data arrives.
                commit: { drag, target in
                    scene.commitBrowserDrop(drag, to: target, keepsItemsInPlace: true)
                },
                showsTarget: { [weak self] in $0.rowID != self?.folderID },
                landingIDs: { drag, target in
                    drag.movingSources(to: target, keepsItemsInPlace: true).map(\.itemID)
                },
                landing: { [weak self] _, target, point in
                    // A folder row takes the preview into its icon. Rows
                    // dropped on the page show up by themselves, so the
                    // preview fades where it was let go.
                    guard let self else { return nil }
                    let frame = target.rowID == self.folderID
                        ? nil : target.rowID.flatMap(rows.rowFrame)
                    return NotebookBrowserLanding(
                        icon: frame.map {
                            CGPoint(x: $0.minX + NotebookFolderRow.iconWidth / 2, y: $0.midY)
                        } ?? point,
                        isRow: false)
                }),
            tapEmptySpace: { _ in })
    }
}

/// A folder on a page takes notes and folders dragged onto it.
private struct NotebookPageDropTarget: ViewModifier {
    let scene: NotebookSceneState
    let folderID: UUID
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        // Over the tile: its own fill hid a highlight behind it, so a drop
        // landed without warning.
        content
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.accentColor.opacity(isTargeted ? 0.16 : 0))
                    .strokeBorder(Color.accentColor.opacity(isTargeted ? 1 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .scaleEffect(isTargeted ? 1.06 : 1)
            .animation(.snappy(duration: 0.2), value: isTargeted)
            .onDrop(of: [.mehNotebookItem], delegate: NotebookPageDropDelegate(
                scene: scene, isTargeted: $isTargeted,
                target: { [scene, folderID] _ in scene.pageDropTarget(folderID) }))
    }
}

/// Takes notes and folders dragged onto a folder, or onto a page into its
/// own folder.
private struct NotebookPageDropDelegate: DropDelegate {
    let scene: NotebookSceneState
    @Binding var isTargeted: Bool
    var keepsItemsInPlace = false
    /// The target at a point in the drop view.
    let target: (CGPoint) -> NotebookBrowserDropTarget?

    func validateDrop(info: DropInfo) -> Bool {
        target(info.location) != nil
    }

    func dropEntered(info: DropInfo) { isTargeted = true }

    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        return scene.dropOnPage(
            target(info.location), keepsItemsInPlace: keepsItemsInPlace,
            providers: info.itemProviders(for: [.mehNotebookItem]))
    }
}
#endif
