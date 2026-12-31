import Foundation
import NoteCore
import Observation
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// One notebook window's interaction state and the actions shared by its
/// views. Views hold only a reference, which keeps each view value small.
@MainActor
@Observable
final class NotebookSceneState {
    let replica: NotebookReplica
    let workspace: NotebookWorkspace?
    let incomingImports: NotebookIncomingImportRequests?
    let preferredNoteID: UUID?
    let sceneID: UUID
    let navigationState: NotebookNavigationState
    let recentCommands: NotebookRecentCommandState
    let menu = NotebookMenuState()
    /// Whether the split view shows Files. The editor offers New Note
    /// itself while Files is hidden.
    var columnVisibility: NavigationSplitViewVisibility = .all

    // MARK: Scene

    var busy = false
    /// A large file in Low Data Mode waiting for a yes, asked in an alert.
    var pendingDownload: NotebookPendingDownload?
    var errorMessage: String? {
        didSet { if errorMessage == nil { errorTitle = nil } }
    }
    /// A title for `errorMessage` when the generic one says too little.
    var errorTitle: LocalizedStringResource?
    var restoredNavigation = false
    var editorNavigation = MarkdownEditorNavigation()
    var bodyFocusRequest = 0
    /// A note made from a template whose title is being named.
    @ObservationIgnored var newTemplateNoteID: UUID?
    var unrecordedEdit = false
    /// The open note that just went to Trash, which the Undo bar can bring
    /// back for a few seconds.
    var trashedOpenNote: NotebookTrashedNote?
    /// Items on their way to Trash. Their rows leave at once, as a swipe
    /// expects, rather than springing back until the move finishes.
    var trashingIDs = Set<UUID>()
    /// The links a move or rename in this window just updated, shown for a
    /// few seconds.
    var linkUpdateNotice: NotebookLinkUpdateNotice?
    /// Files Include File just added next to the open note, which Undo
    /// takes out again for a few seconds.
    var fileAddedNotice: NotebookFileAddedNotice?
    /// The link upkeep this window's moves and renames started, with each
    /// move's undo, if it was one.
    @ObservationIgnored var awaitedLinkUpdates: [(request: UUID, receipt: NotebookBrowserUndo?)] = []
    var recentActivityFailureIDs = Set<UUID>()
    /// Recents writes still running, which UI tests wait for.
    private(set) var recentActivityWrites = 0
    var preferredCompactColumn = NavigationSplitViewColumn.sidebar
    /// Mirrors the window's size class for actions; views read their own.
    var isCompact = false {
        didSet {
            // Only beside Files does a page cover the note.
            guard isCompact != oldValue, pageFolderID != nil else { return }
            if isCompact {
                uncoverEditor()
            } else if !coverEditor() {
                // Unfinished input keeps the note in view.
                pageFolderIDs = []
            }
        }
    }

    // MARK: Presentation

    var sharedImport: NotebookIncomingImport?
    var sharedImportID: UUID?
    var showingExport = false
    var showingImport = false
    var importingFolder = false
    var choosingImportSource = false
    /// A file shown in Quick Look, as a copy named for display.
    var quickLookURL: URL?
    /// A file being downloaded or prepared before Quick Look shows it.
    var openingFileID: UUID?
    var showingSettings = false
    /// Where Settings opens, such as Sync & Backups from the sync popover.
    var settingsRoute: NotebookSettingsRoute?
    var showingSyncDetails = false
    var showingTemplates = false
    var pendingPresentedItemID: UUID?
    var pendingPresentedItemIsNew = false
    var showingTrash = false
    /// iPad shows Trash in the sidebar, so a trashed note can open beside
    /// it. iPhone and the Mac show it as a sheet.
    var showsTrashInSidebar: Bool {
        #if os(iOS)
        !isCompact
        #else
        false
        #endif
    }
    var showingTextSize = false
    var sharedFile: NotebookSharedFile?
    var deletionSelection: NotebookDeletionSelection?
    let quickActionRequests = NotebookQuickActionRequests.shared
    var pendingTemplateQuickAction = false
    var awaitingQuickActionSheetDismissal = false

    // MARK: Search

    let search = NotebookSearchState()
    /// The search field's focus, lent by the view that owns it.
    @ObservationIgnored var searchFocus: FocusState<Bool>.Binding?
    var pendingSearchQuery: String?
    var searchDestinationID: UUID?
    var quickOpenDidNavigate = false
    var resumeEditorAfterQuickOpen = false
    var searchLandingPosition: MarkdownEditorPosition?

    // MARK: Links

    let links = NotebookLinkState()
    let linkHistory = NotebookLinkNavigationHistory()
    var linkJourneyID = UUID()
    var showingBacklinks = false
    var backlinkDeparture: NotebookLinkNavigationHistory.Visit?
    var linkInsertion: NotebookLinkInsertionRequest?
    /// Include File's picker, for the note and selection it was asked from.
    var fileInsertion: NotebookLinkInsertionRequest?
    var linkChoices: [NotebookLinkNote] = []
    var linkChoiceFragment: String?
    var missingLink: NotebookLinkOccurrence?
    #if os(iOS)
    var linkRootRoute: NotebookLinkRoute?
    var linkRoutes: [NotebookLinkRoute] = []
    var activeLinkRouteID: UUID?
    var restoringLinkRouteID: UUID?
    var linkVisitPreviews: [UUID: NotebookLinkVisitPreview] = [:]
    #endif

    // MARK: Editor completion

    var variableCompletionSelection = NSRange(location: 0, length: 0)
    var variableSourceNoteIDs: Set<UUID> = []
    var variableCompletion: NotebookSnippetVariableCompletion?
    var linkCompletion: NotebookLinkCompletion?
    var linkCompletionText = ""
    var linkCompletionSelection = 0
    /// The link picker's New Note row was chosen with the arrow keys.
    var linkNewNoteChosen = false
    /// A just-closed `[label]` naming a note, offered as a one-tap link.
    var linkLabelCompletion: NotebookLinkLabelCompletion?

    // MARK: Reading Mode

    /// Locks the note against edits in this window, so a stray tap while
    /// reading or presenting doesn't bring up the keyboard. It lasts only
    /// as long as the window, so a note never stays locked by surprise.
    var isReading = false

    // MARK: Speaker Mode

    /// The talk timer in this window's toolbar while Speaker Mode is on.
    private(set) var speakerTimer: SpeakerTimer?
    private var readingEnabledBySpeaker = false

    func startSpeakerMode(lengthMinutes: Int?) {
        guard speakerTimer == nil else { return }
        speakerIsland = SpeakerIslandPlacement()
        speakerTimer = SpeakerTimer(lengthMinutes: lengthMinutes)
        if !isReading {
            setReading(true)
            readingEnabledBySpeaker = true
        }
    }

    func endSpeakerMode() {
        speakerTimer = nil
        if readingEnabledBySpeaker { setReading(false) }
    }

    var speakerIsland = SpeakerIslandPlacement()

    // MARK: History

    var historyBrowser: NoteHistoryBrowserState?
    var isLoadingHistory = false
    var historyLoadTask: Task<Void, Never>?
    var historyLoadID = UUID()

    // MARK: Library browser

    var browsingAllRecents = false
    /// The folder pages opened, in order; the last one shows. Beside Files
    /// it covers the open note. On iPhone each one is a screen in Files, so
    /// Back returns to the page or the Files screen it was opened from.
    var pageFolderIDs: [UUID] = []
    var pageFolderID: UUID? { pageFolderIDs.last }
    /// Whether the note had the keyboard when a page covered it.
    @ObservationIgnored var editorFocusedBeforePage = false
    var visibleRecentPreviewIDs: [UUID] = []
    /// Notes in Files on screen while it shows previews, in order of appearance.
    var visibleFilePreviewIDs: [UUID] = []
    /// Notes on a folder page on screen, which always show previews.
    var visiblePagePreviewIDs: [UUID] = []
    var editingID: UUID?
    var originalName = ""
    var proposedName = ""
    /// The inline name field's focus, lent by the view that owns it.
    @ObservationIgnored var nameFocus: FocusState<UUID?>.Binding?
    var movingIDs: [UUID] = []
    var movingFromTrash = false
    @ObservationIgnored var cachedLinkNames: (heads: Set<String>, names: Set<String>)?
    @ObservationIgnored var cachedEmbedCatalog: NotebookEmbedCatalog?
    /// What each file shows, until the catalog or a download changes.
    @ObservationIgnored var embedContents: [UUID: MarkdownEmbedContent?] = [:]
    /// Pixel sizes of embedded images by their bytes' digest, read once.
    @ObservationIgnored var embedImageSizes: [String: CGSize?] = [:]
    /// Files dropped or pasted one after another import in turn.
    @ObservationIgnored var fileInclusion: Task<Void, Never>?
    var movingNotebookID: UUID?
    var destination: UUID?
    var browserSelection = NotebookBrowserSelection()
    let browserDrag = NotebookBrowserDragState()
    /// Set while a dropped move lands, so Files animates only that change
    /// of the catalog.
    var browserMove: NotebookBrowserMove?
    var browserDropViewportFrame: CGRect = .zero
    var selectingItems = false
    /// Mirrors the Files list's focus, which its view owns.
    var browserFocused = false
    var browserUndo: NotebookBrowserUndo?
    var browserRedo: NotebookBrowserUndo?
    /// Offers the last move to ⌘Z and shaking.
    @ObservationIgnored let moveUndo = NotebookMoveUndo()
    var fileRevealRequest: NotebookFileReveal?
    var highlightedFileID: UUID?
    #if os(iOS)
    let browserScrollView = NotebookBrowserScrollReference()
    var browserViewport: NotebookBrowserViewport?
    var browserViewportHeight: CGFloat = 0
    var browserReturnViewport: NotebookBrowserViewport?
    #endif

    // MARK: Detail title

    var detailEditingID: UUID?
    var detailOriginalName = ""
    var detailProposedTitle = ""
    var detailTitleHeight: CGFloat = 32
    var detailTitleFocusRequest: NotebookTitleFocusRequest?

    init(
        replica: NotebookReplica,
        workspace: NotebookWorkspace?,
        incomingImports: NotebookIncomingImportRequests?,
        sceneID: UUID,
        preferredNoteID: UUID?
    ) {
        self.replica = replica
        self.workspace = workspace
        self.incomingImports = incomingImports
        self.preferredNoteID = preferredNoteID
        self.sceneID = sceneID
        navigationState = NotebookNavigationState(replica: replica, sceneID: sceneID)
        recentCommands = NotebookRecentCommandState(replica: replica)
    }

    var selectedID: UUID? { navigationState.selectedID }
    var session: NoteSession? { navigationState.selectedSession }
    var expandedIDs: Set<UUID> {
        get { navigationState.expandedFolderIDs }
        set { navigationState.expandedFolderIDs = newValue }
    }

    var selectedPlacement: NotebookPlacement? {
        replica.placements.first { $0.item.id == selectedID }
    }

    var isLibraryEmpty: Bool {
        !replica.placements.contains {
            !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }
    }

    var menuAvailable: Bool {
        !busy && !search.showingQuickOpen && !showingSettings && !showingTemplates
            && !showingTrash && !showingImport && !showingExport
            && !choosingImportSource && !showingTextSize
            && movingIDs.isEmpty && deletionSelection == nil
            && errorMessage == nil && sharedImportID == nil
            && !showingBacklinks && linkInsertion == nil && fileInsertion == nil
            && linkChoices.isEmpty && missingLink == nil
            && workspace?.isResetPending != true
    }

    #if os(macOS)
    var canManageMenuSelection: Bool {
        menuAvailable && browserFocused && editingID == nil
            && detailEditingID == nil && !search.isPresented
            && !browserSelection.isEmpty
    }
    #endif

    // MARK: Scene lifecycle

    func restoreNavigation() async {
        guard !restoredNavigation else { return }
        restoredNavigation = true
        if replica.hasPendingImport { showingImport = true }
        guard !busy else { return }
        busy = true
        await navigationState.restoreLastSelection(preferredNoteID: preferredNoteID)
        resetLinkJourney()
        if selectedID != nil { preferredCompactColumn = .detail }
        busy = false
        NotebookWidgetSnapshotWriter.shared.schedule(replica, delay: .zero)
        handlePendingQuickAction()
    }

    func catalogSnapshotChanged(
        from previous: NotebookCatalogSnapshot?, to current: NotebookCatalogSnapshot?
    ) {
        workspace?.contentDidSave(trigger: "catalog snapshot changed")
        navigationState.refreshAvailability()
        pruneFolderPage()
        NotebookWidgetSnapshotWriter.shared.schedule(replica)
        if previous?.notebookID != current?.notebookID {
            browserDrag.reset()
            search.clear()
            links.clear()
            resetLinkJourney()
            dismissEditorCompletion()
            showingBacklinks = false
            linkInsertion = nil
            searchLandingPosition = nil
            pendingSearchQuery = nil
            searchDestinationID = nil
            browserSelection.clear()
            selectingItems = false
            movingIDs = []
            browserUndo = nil
            browserRedo = nil
        } else {
            browserSelection.prune(to: activeBrowserIDs)
        }
    }

    func selectedNoteChanged(to id: UUID?) {
        if id == nil { workspace?.showFiles([], inScene: sceneID) }
        if id != nil { trashedOpenNote = nil }
        if id != fileAddedNotice?.noteID { fileAddedNotice = nil }
        historyLoadTask?.cancel()
        dismissEditorCompletion()
        updateSnippetMenu()
        if historyBrowser != nil { closeHistory() }
        recentCommands.selectedNoteID = id
        workspace?.editingDidFinish(trigger: "note switched")
    }

    /// Restores the reading position once a newly attached editor is ready.
    func restoreEditorPosition(noteID selectedID: UUID, session: NoteSession) {
        updateShownFiles()
        guard session.isEditingEnabled, historyBrowser == nil else { return }
        let incomingNavigation = editorNavigation
        guard !incomingNavigation.hasExplicitVisitDestination else { return }
        let state = navigationState
        let position = state.position(for: selectedID).flatMap {
            try? JSONDecoder().decode(MarkdownEditorPosition.self, from: $0)
        }
        incomingNavigation.whenAttached { [weak self, weak incomingNavigation, weak state] in
            guard let self, let incomingNavigation,
                  !incomingNavigation.hasExplicitVisitDestination,
                  state?.selectedID == selectedID else { return }
            if searchDestinationID == selectedID {
                revealSearchDestination(in: incomingNavigation)
            } else if let position {
                incomingNavigation.restorePosition?(position)
            }
        }
    }

    func setPreferredCompactColumn(_ column: NavigationSplitViewColumn, isCompact: Bool) {
        #if os(iOS)
        if column == .sidebar, preferredCompactColumn == .detail, isCompact {
            // A collapsed split view also reports Files while it pops a
            // link visit inside the note column; the path update follows.
            // Only leaving the first visit returns to Files.
            guard linkRoutes.isEmpty, !busy else { return }
            // Commit composition synchronously while its editor
            // is still attached; the note session remains open.
            guard editorNavigation.prepareToLeave?() != false, !unrecordedEdit else {
                errorMessage = NotebookNavigationError.unrecordedEdit.localizedDescription
                editorNavigation.resumeEditing?()
                return
            }
            rememberEditorPosition()
            workspace?.editingDidFinish(trigger: "note closed")
            if detailEditingID != nil {
                // Files shows the note's name, so a title still being
                // typed is saved. The split view goes back regardless, so
                // one that can't be saved brings the note back, with its
                // error, to correct it.
                preferredCompactColumn = column
                perform { [self] in
                    try await commitDetailTitleIfNeeded()
                } onSuccess: { [self] in
                    newTemplateNoteID = nil
                } onCompletion: { [self] saved in
                    if !saved, detailEditingID != nil { preferredCompactColumn = .detail }
                }
                return
            }
        }
        #endif
        preferredCompactColumn = column
    }

    func recordLocalEdit(in selectedID: UUID) {
        searchDestinationID = nil
        searchLandingPosition = nil
        if !replica.isLatestRecentActivity(selectedID) {
            recentActivityWrites += 1
            Task { @MainActor in
                defer { recentActivityWrites -= 1 }
                do {
                    try await replica.recordRecentActivity(for: selectedID)
                    recentActivityFailureIDs.remove(selectedID)
                } catch {
                    guard recentActivityFailureIDs.insert(selectedID).inserted
                    else { return }
                    errorMessage = error.localizedDescription
                }
            }
        }
        workspace?.noteDidEdit()
        NotebookWidgetSnapshotWriter.shared.schedule(replica, editedID: selectedID)
    }

    // MARK: Presentation

    func handlePendingQuickAction() {
        guard restoredNavigation, !busy else { return }
        if pendingTemplateQuickAction {
            presentPendingTemplateQuickAction()
            return
        }
        guard let action = quickActionRequests.takeNextAction(for: sceneID) else { return }
        switch action {
        case .newNote: createDefaultNote()
        case .newFromTemplate:
            pendingTemplateQuickAction = true
            presentPendingTemplateQuickAction()
        case .openNote(let id):
            openFromOutside(id)
        }
    }

    /// Opens a note picked outside the window, such as in a widget. Sheets
    /// close first, so the note isn't hidden behind them.
    private func openFromOutside(_ id: UUID) {
        showingSettings = false
        showingTrash = false
        showingTemplates = false
        showingBacklinks = false
        search.showingQuickOpen = false
        if browsingAllRecents { browsingAllRecents = false }
        if search.isPresented { search.clear() }
        perform { [self] in
            guard replica.placements.contains(where: {
                $0.item.id == id && $0.item.kind == .note
                    && !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookReplicaError.noteUnavailable(id) }
            try await selectNote(id)
        }
    }

    private func presentPendingTemplateQuickAction() {
        guard pendingTemplateQuickAction, !busy, !awaitingQuickActionSheetDismissal,
              deletionSelection == nil else { return }
        if showingTemplates {
            pendingTemplateQuickAction = false
            return
        }
        if showingSettings || showingTrash {
            // Present only after SwiftUI has completed the existing dismissal.
            awaitingQuickActionSheetDismissal = true
            showingSettings = false
            showingTrash = false
            return
        }
        pendingTemplateQuickAction = false
        showTemplates()
    }

    func finishTemplatePresentation() {
        openPendingPresentedItem()
        awaitingQuickActionSheetDismissal = false
        handlePendingQuickAction()
        presentSharedImport()
    }

    private func openPendingPresentedItem() {
        guard let id = pendingPresentedItemID else { return }
        pendingPresentedItemID = nil
        let isNew = pendingPresentedItemIsNew
        pendingPresentedItemIsNew = false
        perform { [self] in
            guard let placement = replica.placements.first(where: {
                $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookReplicaError.noteUnavailable(id) }
            if placement.item.kind == .folder {
                try await flushEditor()
                guard replica.placements.contains(where: {
                    $0.item.id == id && $0.item.kind == .folder
                        && !$0.isInTrash && !$0.item.isPermanentlyDeleted
                }) else { throw NotebookReplicaError.noteUnavailable(id) }
                expandedIDs.insert(id)
                showInFiles(id)
            } else if placement.item.kind == .attachment {
                // A window shows notes; a file dragged out is shown in Files.
                showInFiles(id)
            } else {
                reveal(id)
                try await selectNote(id)
                if isNew { nameNewNote(id) }
            }
        }
    }

    func incomingImportRequested() {
        guard incomingImports?.requests.first != nil else { return }
        if showingSettings { showingSettings = false }
        else if showingTrash { showingTrash = false }
        else if showingTemplates, !busy { showingTemplates = false }
        else { presentSharedImport() }
    }

    func presentSharedImport() {
        guard sharedFile == nil, sharedImportID == nil, !busy,
              !showingSettings, !showingTemplates, !showingTrash,
              !showingImport, movingIDs.isEmpty, !replica.hasPendingImport,
              let request = incomingImports?.requests.first else { return }
        sharedImportID = request.id
        sharedImport = request
    }

    func finishSharedImport() {
        if let request = incomingImports?.requests.first(where: { $0.id == sharedImportID }) {
            incomingImports?.finish(request)
        }
        sharedImportID = nil
        presentSharedImport()
    }

    /// Moves a shared file from staging into this notebook's store first,
    /// since the plan was read before a notebook took it.
    func importShared(_ request: NotebookIncomingImport, parentID: UUID?) async throws {
        let plan = request.plan
        if let staging = incomingImports?.staging {
            let store = replica.attachments
            do {
                try await Task.detached {
                    for entry in plan.entries where entry.kind == .attachment {
                        guard let descriptor = entry.attachment else { continue }
                        try store.store(staging.fileURL(for: descriptor), id: entry.id,
                                        expected: descriptor.content)
                    }
                }.value
            } catch {
                replica.discardUnsavedImport(plan)
                throw error
            }
        }
        do {
            try await importMarkdown(plan, parentID: parentID)
        } catch {
            replica.discardUnsavedImport(plan)
            throw error
        }
    }

    func importMarkdown(_ plan: NotebookImportPlan?) async throws {
        try await importMarkdown(plan, parentID: nil)
    }

    func importMarkdown(
        _ plan: NotebookImportPlan?, parentID: UUID?
    ) async throws {
        guard !busy else { throw NotebookReplicaError.busy }
        busy = true
        defer {
            editorNavigation.resumeEditing?()
            busy = false
        }
        try await flushEditor()
        if let plan {
            try await replica.importMarkdown(plan, parentID: parentID)
            expandedIDs.formUnion(plan.entries.filter { $0.kind == .folder }.map(\.id))
            var ancestor = parentID
            var visited = Set<UUID>()
            while let id = ancestor, visited.insert(id).inserted,
                  let placement = replica.placements.first(where: { $0.item.id == id }) {
                expandedIDs.insert(id)
                ancestor = placement.parentID
            }
        } else {
            try await replica.resumePendingImport()
        }
        workspace?.contentDidSave(trigger: "import completed")
        // Show where the import landed instead of confirming it.
        if let first = plan?.entries.first(where: { $0.parentID == nil }) {
            showInFiles(first.id)
        } else if isCompact {
            preferredCompactColumn = .sidebar
        }
    }

    func requestImport() {
        #if os(iOS)
        guard !busy else { return }
        choosingImportSource = true
        #else
        showImport(choosingFolder: false)
        #endif
    }

    func showImport(choosingFolder: Bool) {
        perform { [self] in
            try await flushEditor()
            importingFolder = choosingFolder
            showingImport = true
        }
    }

    func openTrash() {
        perform { [self] in
            try await flushEditor()
            showingTrash = true
        }
    }

    func openSettings(_ route: NotebookSettingsRoute? = nil) {
        showingSyncDetails = false
        guard !showingSettings, !showingTrash, !showingImport,
              !search.showingQuickOpen, movingIDs.isEmpty else { return }
        perform { [self] in
            try await flushEditor()
            settingsRoute = route
            showingSettings = true
        }
    }

    func shareMarkdown() {
        guard sharedFile == nil, let session, let noteID = selectedID else { return }
        perform { [self] in
            try await flushEditor()
            guard selectedID == noteID, session.isEditingEnabled,
                  let placement = selectedPlacement else { return }
            sharedFile = try NotebookSharedFile.markdown(
                text: session.text, filename: placement.displayName
            )
        }
    }

    // MARK: Search

    var searchTaskID: NotebookSearchTaskID? {
        let active = search.isPresented || search.showingQuickOpen
        guard active || !search.hasPreparedCorpus else { return nil }
        return NotebookSearchTaskID(revision: replica.searchRevision, query: search.activeQuery,
                                    active: active, quick: search.showingQuickOpen,
                                    recents: navigationState.recentNoteIDs)
    }

    func refreshSearch() async {
        // Warm once in the background; don't rescan on every editor
        // keystroke while search is closed.
        guard search.isPresented || search.showingQuickOpen
                || !search.hasPreparedCorpus else { return }
        await search.refresh(replica: replica, recentIDs: navigationState.recentNoteIDs)
    }

    func searchScopeChanged() {
        search.clear()
        searchLandingPosition = nil
        pendingSearchQuery = nil
        searchDestinationID = nil
    }

    func quickOpenDismissed() {
        editorNavigation.resumeEditing?()
        if !quickOpenDidNavigate {
            if resumeEditorAfterQuickOpen { editorNavigation.focusEditor?() }
            else if search.isPresented { searchFocus?.wrappedValue = true }
        }
    }

    func showFind() {
        guard !busy, !search.showingQuickOpen else { return }
        searchFocus?.wrappedValue = false
        editorNavigation.showFind?()
    }

    func showQuickOpen() {
        guard !busy, !search.showingQuickOpen, !showingSettings, !showingTemplates,
              !showingTrash, !showingImport else { return }
        resumeEditorAfterQuickOpen = editorNavigation.captureHasEditingFocus?() == true
        // Commit native marked-text safely before moving focus to the picker.
        guard editorNavigation.prepareToLeave?() != false, !unrecordedEdit else {
            errorMessage = NotebookNavigationError.unrecordedEdit.localizedDescription
            editorNavigation.resumeEditing?()
            return
        }
        searchFocus?.wrappedValue = false
        quickOpenDidNavigate = false
        search.beginQuickOpen()
    }

    func openSearchResult(
        _ result: NotebookSearchResult, query: String, fromQuickOpen: Bool = false
    ) {
        perform { [self] in
            guard replica.placements.contains(where: {
                $0.item.id == result.id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { return }
            // Save ordinary position before marking this visit as a search jump.
            rememberEditorPosition()
            searchFocus?.wrappedValue = false
            let scope = workspace?.searchScopeGeneration
            let notebookID = replica.catalogSnapshot?.notebookID
            try await selectNote(result.id, searchVisit: true)
            guard selectedID == result.id, scope == workspace?.searchScopeGeneration,
                  notebookID == replica.catalogSnapshot?.notebookID,
                  replica.placements.contains(where: {
                      $0.item.id == result.id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
                  }) else { return }
            searchDestinationID = result.id
            pendingSearchQuery = query.isEmpty ? nil : query
            if fromQuickOpen {
                quickOpenDidNavigate = true
                search.showingQuickOpen = false
            }
            let incoming = editorNavigation
            incoming.whenAttached { [weak self, weak incoming] in
                guard let self, let incoming, selectedID == result.id else { return }
                revealSearchDestination(in: incoming)
            }
        }
    }

    private func revealSearchDestination(in navigation: MarkdownEditorNavigation) {
        guard let text = session?.text else { return }
        var match = NSRange(location: 0, length: 0)
        if let query = pendingSearchQuery, !query.isEmpty {
            if let found = text.range(of: query, options: .caseInsensitive,
                                      locale: Locale(identifier: "en_US_POSIX")) {
                match = NSRange(found, in: text)
            }
        }
        navigation.revealSearchMatch?(match)
        searchLandingPosition = navigation.capturePosition?()
    }

    // MARK: Navigation

    func flushEditor() async throws {
        try Task.checkCancellation()
        try await commitInlineNameIfNeeded()
        try Task.checkCancellation()
        try await commitDetailTitleIfNeeded()
        try Task.checkCancellation()
        // Unavailable notes have no editable buffer to flush. They must not
        // trap navigation while the user chooses whether to recover them.
        guard session?.isEditingEnabled == true else { return }
        guard editorNavigation.prepareToLeave?() != false, !unrecordedEdit else {
            throw NotebookNavigationError.unrecordedEdit
        }
        try await session?.flush()
        rememberEditorPosition()
    }

    func rememberEditorPosition() {
        guard let selectedID,
              let position = editorNavigation.capturePosition?(),
              let data = try? JSONEncoder().encode(position) else { return }
        if searchDestinationID == selectedID {
            // A passive search jump preserves the ordinary position. Once the
            // reader moves elsewhere, that new position belongs to them.
            guard let landing = editorNavigation.searchLandingPosition
                    ?? searchLandingPosition,
                  position.selection != landing.selection
                    || position.scrollAnchor != landing.scrollAnchor
                    || abs(position.scrollAnchorOffset - landing.scrollAnchorOffset) > 2
            else { return }
            searchDestinationID = nil
            searchLandingPosition = nil
        }
        navigationState.setPosition(data, for: selectedID)
    }

    func selectNote(
        _ id: UUID, revealDetail: Bool = true, searchVisit: Bool = false,
        linkVisit: Bool = false
    ) async throws {
        if id != selectedID {
            try await flushEditor()
            searchDestinationID = nil
            pendingSearchQuery = nil
            let notebookID = replica.catalogSnapshot?.notebookID
            let openedSession = try await replica.openNote(id, allowingRecovery: true)
            if searchVisit || linkVisit {
                guard replica.catalogSnapshot?.notebookID == notebookID,
                      replica.placements.contains(where: {
                          $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
                      }) else { return }
            }
            if navigationState.installSelection(id, session: openedSession, recordActivity: true) {
                editorNavigation.invalidate()
                editorNavigation = MarkdownEditorNavigation()
                dropStaleBrowserSelection(openingNote: id, linkVisit: linkVisit)
            }
        } else {
            if editingID != nil || detailEditingID != nil { try await flushEditor() }
            if !searchVisit, searchDestinationID == id {
                rememberEditorPosition()
                searchDestinationID = nil
                searchLandingPosition = nil
                if let data = navigationState.position(for: id),
                   let position = try? JSONDecoder().decode(MarkdownEditorPosition.self, from: data) {
                    editorNavigation.restorePosition?(position)
                }
            }
            navigationState.recordOpened(id)
        }
        if selectedID == id, !linkVisit { resetLinkJourney() }
        if revealDetail, !isCompact { closeFolderPage() }
        if revealDetail, preferredCompactColumn != .detail {
            preferredCompactColumn = .detail
        }
    }

    private func dropStaleBrowserSelection(openingNote id: UUID, linkVisit: Bool) {
        guard !selectingItems else { return }
        #if os(iOS)
        // Changing the sidebar List selection resets the note column's link
        // stack. Compact Files clears its selection on return anyway.
        guard !linkVisit, !isCompact else { return }
        #endif
        browserSelection.noteOpened(id)
    }

    /// `reportsLinkUpdates` shows the links a move or rename in `operation`
    /// updated; Undo changes them back quietly.
    func perform(
        _ operation: @escaping @MainActor () async throws -> Void,
        reportsLinkUpdates: Bool = true,
        onSuccess: @escaping @MainActor () -> Void = {},
        onCompletion: @escaping (Bool) -> Void = { _ in }
    ) {
        guard !busy else {
            onCompletion(false)
            return
        }
        busy = true
        let linkRequest = UUID()
        let undo = browserUndo
        Task { @MainActor in
            var succeeded = false
            do {
                try await NotebookReplica.$linkUpdateRequest.withValue(linkRequest) {
                    try await operation()
                }
                succeeded = true
                if reportsLinkUpdates { awaitLinkUpdate(linkRequest, undoBefore: undo) }
            } catch {
                errorMessage = error.localizedDescription
                if let editingID {
                    Task { @MainActor in nameFocus?.wrappedValue = editingID }
                } else if let detailEditingID {
                    detailTitleFocusRequest = NotebookTitleFocusRequest(
                        noteID: detailEditingID, selectsAll: false
                    )
                }
            }
            editorNavigation.resumeEditing?()
            busy = false
            if succeeded { onSuccess() }
            onCompletion(succeeded)
        }
    }

    // MARK: Reading Mode

    func setReading(_ isOn: Bool) {
        // The title is part of the note, so a rename in progress ends too.
        if isOn, detailEditingID != nil { submitDetailTitle(focusBody: false) }
        // An explicit choice during the talk takes precedence on exit.
        readingEnabledBySpeaker = false
        isReading = isOn
    }

    // MARK: Detail title

    func beginDetailRenaming(_ placement: NotebookPlacement) {
        perform { [self] in
            try await flushEditor()
            detailEditingID = placement.item.id
            detailOriginalName = placement.item.name
            detailProposedTitle = NotebookNoteName.title(from: placement.item.name)
            detailTitleFocusRequest = NotebookTitleFocusRequest(
                noteID: placement.item.id, selectsAll: false
            )
        }
    }

    func submitDetailTitle(focusBody: Bool = true) {
        guard detailEditingID != nil else { return }
        perform { [self] in
            try await commitDetailTitleIfNeeded()
        } onSuccess: { [self] in
            guard focusBody else {
                newTemplateNoteID = nil
                return
            }
            // The title reads as the document's first line, so leaving it
            // continues at the start of the body. A note just made from a
            // template continues at its first blank instead.
            if let text = session?.text {
                let isNewTemplate = newTemplateNoteID != nil && newTemplateNoteID == selectedID
                editorNavigation.focusCaretLocation = isNewTemplate
                    ? MarkdownEditingRules.firstBlankOffset(in: text)
                    : MarkdownEditingRules.bodyStartOffset(in: text)
            }
            newTemplateNoteID = nil
            bodyFocusRequest &+= 1
        }
    }

    /// The title field's text. Return submits the title instead of adding
    /// a line.
    func setDetailProposedTitle(_ value: String) {
        if value.contains(where: { $0.isNewline }) {
            // Return can replace a fully selected title
            // with only a newline. Keep the title when
            // that newline is a submit action.
            if !(value.allSatisfy(\.isNewline)
                && !detailProposedTitle.isEmpty) {
                detailProposedTitle = value.filter {
                    !$0.isNewline
                }
            }
            submitDetailTitle()
        } else {
            detailProposedTitle = value
        }
    }

    private func commitDetailTitleIfNeeded() async throws {
        guard let id = detailEditingID else { return }
        // A note deleted elsewhere meanwhile has nothing left to rename.
        if replica.placements.contains(where: { $0.item.id == id }),
           let filename = changedDetailFilename(),
           replica.placements.first(where: { $0.item.id == id })?.item.name != filename {
            try await replica.rename(id, to: filename)
        }
        detailEditingID = nil
        detailTitleFocusRequest = nil
        detailOriginalName = ""
        detailProposedTitle = ""
    }

    /// The filename for the title being typed, or nil when it's untouched.
    /// An untouched title mustn't undo a rename synced meanwhile, and some
    /// names, like "..md", don't survive the trip to a title and back.
    private func changedDetailFilename() -> String? {
        guard detailProposedTitle != NotebookNoteName.title(from: detailOriginalName) else {
            return nil
        }
        let filename = NotebookNoteName.filename(
            for: detailProposedTitle,
            preservingExtensionFrom: detailOriginalName
        )
        return filename == detailOriginalName ? nil : filename
    }

    /// Saves a title still being typed but keeps it in its field, for
    /// when the app goes away and the system may end it.
    func saveDetailTitleDraft() {
        guard let id = detailEditingID, !busy, let filename = changedDetailFilename() else { return }
        #if os(iOS)
        // Keeps the app running until the rename is written.
        var lease = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard lease != .invalid else { return }
            UIApplication.shared.endBackgroundTask(lease)
            lease = .invalid
        }
        lease = UIApplication.shared.beginBackgroundTask(
            withName: "Save note title", expirationHandler: end)
        #else
        let end = {}
        #endif
        perform { [self] in
            guard detailEditingID == id else { return }
            try await replica.rename(id, to: filename)
            detailOriginalName = filename
        } onCompletion: { _ in end() }
    }

    func cancelDetailTitle() {
        newTemplateNoteID = nil
        detailEditingID = nil
        detailTitleFocusRequest = nil
        detailOriginalName = ""
        detailProposedTitle = ""
        editorNavigation.resumeEditing?()
    }
}

struct NotebookSearchTaskID: Hashable {
    let revision: NotebookSearchRevision
    let query: String
    let active: Bool
    let quick: Bool
    let recents: [UUID]
}

enum NotebookNavigationError: LocalizedError {
    case unrecordedEdit
    case unavailableHistory
    case changedDuringHistoryLoad
    var errorDescription: String? {
        switch self {
        case .unrecordedEdit:
            String(localized: "Finish composing your text and resolve any edit error before leaving this note.")
        case .unavailableHistory:
            String(localized: "Version History is unavailable until this note finishes opening.")
        case .changedDuringHistoryLoad:
            String(localized: "This note changed while History was loading. Open History again to review the latest text.")
        }
    }
}
