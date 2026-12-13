import Foundation
import MehWidgetData
import NoteCore
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
    import UIKit.UIGestureRecognizerSubclass
#elseif os(macOS)
    import AppKit
#endif

struct NotebookFileReveal: Equatable {
    let id: UUID
    var highlights = true
    let token = UUID()
}

struct NotebookTrashedNote: Equatable {
    let noteID: UUID
    let receipt: NotebookBrowserUndo
    let id = UUID()
}

struct NotebookLinkUpdateNotice: Equatable {
    let id: UUID
    let links: Int
    let notes: Int
    let receipt: NotebookBrowserUndo?

    var message: String {
        let links = links == 1 ? String(localized: "Updated 1 link")
            : String(localized: "Updated \(links) links")
        return notes > 1 ? String(localized: "\(links) in \(notes) notes") : links
    }
}

struct NotebookSidebarRow: Identifiable {
    let id: UUID
    let parentID: UUID?
    let depth: Int

    init(placement: NotebookPlacement, depth: Int) {
        id = placement.item.id
        parentID = placement.parentID
        self.depth = depth
    }
}

#if os(iOS)
struct NotebookBrowserViewport: Equatable {
    let offset: CGFloat
    let bottomInset: CGFloat
    let size: CGSize
}

final class NotebookBrowserScrollReference: NSObject {
    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusUpdated(_:)),
            name: UIFocusSystem.didUpdateNotification, object: nil)
    }

    weak var value: UIScrollView? {
        didSet {
            guard value !== oldValue else { return }
            releaseQuietCell()
            clickRecorder.view?.removeGestureRecognizer(clickRecorder)
            value?.addGestureRecognizer(clickRecorder)
        }
    }
    /// The latest click on the list, in window coordinates. The list
    /// reports its selection when the click ends, so an older one belongs
    /// to a click that selected nothing, such as on a disclosure button.
    private var click: (kind: NotebookBrowserSelection.Click, location: CGPoint,
                        endedAt: ContinuousClock.Instant?)?
    private var taken: (kind: NotebookBrowserSelection.Click, endedAt: ContinuousClock.Instant?)?
    /// The row last clicked or tapped, which shows no focus ring.
    private var quietCell: (cell: UICollectionViewCell, effect: UIFocusEffect?)?
    private lazy var clickRecorder = NotebookBrowserClickRecorder(
        began: { [weak self] modifiers, location, cell in
            // With a keyboard attached, a click or tap focuses the row and
            // selects it in UIKit before the List passes the selection on.
            // The row's own background hides that fill, so only the focus
            // ring would flash. The cell gets its ring back once it loses
            // focus.
            if let cell, cell !== self?.quietCell?.cell {
                self?.quietCell.map { $0.cell.focusEffect = $0.effect }
                self?.quietCell = (cell, cell.focusEffect)
                cell.focusEffect = nil
            }
            let kind: NotebookBrowserSelection.Click = modifiers.contains(.shift) ? .shift
                : modifiers.contains(.command) ? .command : .plain
            self?.click = (kind, location, nil)
            self?.taken = nil
        },
        moved: { [weak self] in self?.releaseQuietCell() },
        ended: { [weak self] cancelled in
            guard let self else { return }
            if cancelled {
                releaseQuietCell()
                click = nil
                taken = nil
                return
            }
            click?.endedAt = .now
            if taken?.endedAt == nil { taken?.endedAt = .now }
        }
    )

    @objc private func focusUpdated(_ notification: Notification) {
        // Focus can reach the tapped row a few updates after the tap, so
        // only focus leaving the row gives its ring back.
        let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
            as? UIFocusUpdateContext
        guard let quietCell, context?.previouslyFocusedItem === quietCell.cell else { return }
        quietCell.cell.focusEffect = quietCell.effect
        self.quietCell = nil
    }

    /// Gives the ring back to a row that a touch didn't focus, such as one
    /// that turned into a scroll, so keyboard focus can show it later.
    private func releaseQuietCell() {
        guard let quietCell, !quietCell.cell.isFocused else { return }
        quietCell.cell.focusEffect = quietCell.effect
        self.quietCell = nil
    }

    /// The current click, or one that ended within the last half second.
    var pendingClick: (kind: NotebookBrowserSelection.Click, location: CGPoint)? {
        guard let click else { return nil }
        if let endedAt = click.endedAt, endedAt.duration(to: .now) > .milliseconds(500) {
            return nil
        }
        return (click.kind, click.location)
    }

    func takeClick() -> (kind: NotebookBrowserSelection.Click, location: CGPoint)? {
        defer {
            if let click { taken = (click.kind, click.endedAt) }
            click = nil
        }
        return pendingClick
    }

    /// The kind of the latest click, even once its selection was applied.
    /// Opening a row must not depend on whether the List reports the
    /// selection or the open action first.
    var recentClickKind: NotebookBrowserSelection.Click? {
        if let pendingClick { return pendingClick.kind }
        guard let taken else { return nil }
        if let endedAt = taken.endedAt, endedAt.duration(to: .now) > .milliseconds(500) {
            return nil
        }
        return taken.kind
    }

    /// A key press, such as an arrow, changes the selection on its own.
    func discardClick() {
        click = nil
    }

    func creationPosition(relativeTo id: UUID) -> NotebookCreationPosition {
        guard let list = value as? UICollectionView,
              let interaction = list.interactions.compactMap({
                  $0 as? UIContextMenuInteraction
              }).first,
              interaction.menuAppearance != .unknown else { return .after(id) }
        let point = interaction.location(in: list)
        guard list.bounds.contains(point),
              let indexPath = list.indexPathForItem(at: point),
              let attributes = list.layoutAttributesForItem(at: indexPath),
              attributes.frame.contains(point) else { return .after(id) }
        return point.y < attributes.frame.midY ? .before(id) : .after(id)
    }
}

/// iPadOS List replaces its selection on Command- and Shift-clicks instead
/// of extending it. Notes each touch's modifiers without taking part in it.
private final class NotebookBrowserClickRecorder: UIGestureRecognizer,
    UIGestureRecognizerDelegate {
    private let began: (UIKeyModifierFlags, CGPoint, UICollectionViewCell?) -> Void
    private let moved: () -> Void
    private let ended: (_ cancelled: Bool) -> Void
    private var start: CGPoint?

    init(began: @escaping (UIKeyModifierFlags, CGPoint, _ cell: UICollectionViewCell?) -> Void,
         moved: @escaping () -> Void,
         ended: @escaping (_ cancelled: Bool) -> Void) {
        self.began = began
        self.moved = moved
        self.ended = ended
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // Only a single touch is a click; a second finger makes it a gesture.
        guard event.allTouches?.count == 1, let touch = touches.first else {
            ended(true)
            state = .failed
            return
        }
        var cell = touch.view
        while let view = cell, !(view is UICollectionViewCell) { cell = view.superview }
        start = touch.location(in: nil)
        began(event.modifierFlags, touch.location(in: nil), cell as? UICollectionViewCell)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let location = touches.first?.location(in: nil),
              hypot(location.x - start.x, location.y - start.y) > 10 else { return }
        self.start = nil
        moved()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        ended(false)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        ended(true)
        state = .failed
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
#endif

/// Files, Recents, and their item actions.
extension NotebookSceneState {
    var activeNoteCount: Int {
        replica.placements.count { !$0.isInTrash && $0.item.kind == .note }
    }

    var activeFileCount: Int {
        replica.placements.count { !$0.isInTrash && $0.item.kind == .attachment }
    }

    var recentPlacements: [NotebookPlacement] {
        navigationState.recentNoteIDs.compactMap { id in
            replica.placements.first { $0.item.id == id }
        }
    }

    var hasMoreRecents: Bool {
        replica.allRecentNotes.count > recentPlacements.count
    }

    #if os(macOS)
    var allRecentPlacements: [NotebookPlacement] {
        let placements = Dictionary(uniqueKeysWithValues:
            replica.placements.map { ($0.item.id, $0) })
        return replica.allRecentNotes.compactMap { placements[$0.id] }
    }
    #endif

    /// The compact Recents rows, then the rows of a folder page, expanded
    /// Recents and Files on screen. Files rows count only while they show
    /// previews.
    func previewIDs(includingFiles: Bool) -> [UUID] {
        navigationState.recentNoteIDs + visiblePagePreviewIDs + visibleRecentPreviewIDs
            + (includingFiles ? visibleFilePreviewIDs : [])
    }

    /// Reads the cached excerpt, so rows don't redraw on every keystroke.
    func recentPreview(for id: UUID) -> String {
        let cached = navigationState.previewText[id]
        guard let recent = navigationState.recentSessions[id] else {
            return cached ?? "Preview unavailable"
        }
        if workspace?.isResetPending == true { return "Restart to finish reset" }
        guard recent.isEditingEnabled else { return "Note unavailable" }
        var preview = cached ?? NotebookRecentPreview.rowText(from: recent.text)
        // A new note's cached excerpt is empty until typing pauses. Read its
        // first words live meanwhile; once the cache has text, rows stop
        // observing the editor again, so typing doesn't redraw Recents.
        if preview.isEmpty, cached != nil {
            preview = NotebookRecentPreview.rowText(from: recent.text)
        }
        return preview.isEmpty ? "Empty note" : preview
    }

    /// A note's first words under its name in Files, once loaded.
    func filePreview(for id: UUID) -> String? {
        navigationState.previewText[id].map { $0.isEmpty ? "Empty note" : $0 }
    }

    func fileRowAppeared(_ id: UUID) {
        if !visibleFilePreviewIDs.contains(id) { visibleFilePreviewIDs.append(id) }
    }

    func fileRowDisappeared(_ id: UUID) {
        visibleFilePreviewIDs.removeAll { $0 == id }
    }

    func pageRowAppeared(_ id: UUID) {
        if !visiblePagePreviewIDs.contains(id) { visiblePagePreviewIDs.append(id) }
    }

    func pageRowDisappeared(_ id: UUID) {
        visiblePagePreviewIDs.removeAll { $0 == id }
    }

    func setRecentPinned(_ pinned: Bool, for id: UUID) {
        Task { @MainActor in
            do {
                try await replica.setPinnedInRecents(pinned, for: id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func setRecentHidden(
        _ hidden: Bool, for id: UUID,
        onCompletion: @escaping (Bool) -> Void = { _ in }
    ) {
        perform({ [self] in
            try await replica.setHiddenFromRecents(hidden, for: id)
        }, onCompletion: onCompletion)
    }

    // MARK: Folder pages

    /// The folders from Top Level down to `id`.
    func folderChain(to id: UUID?) -> [UUID] {
        NotebookFolderSearch.chain(to: id, in: replica.placements)
    }

    /// Shows a folder's page. Beside Files the open note waits underneath,
    /// read-only, so Close brings it back as it was. A folder opened from a
    /// page goes on top of it; one opened from Files or a path replaces the
    /// pages, unless it is one of them, which goes back to it.
    func openFolderPage(_ id: UUID, fromPage: Bool = false) {
        guard !busy, !folderChain(to: id).isEmpty else { return }
        if search.isPresented { search.clear() }
        if isCompact {
            #if os(iOS)
            if preferredCompactColumn == .detail {
                // A note's path leads back to Files, with the page on top.
                if !linkRoutes.isEmpty { resetLinkJourney() }
                setPreferredCompactColumn(.sidebar, isCompact: true)
                guard preferredCompactColumn == .sidebar else { return }
            }
            #endif
        } else if pageFolderID == nil {
            guard coverEditor() else { return }
            // The click in Files that opened the note left it selected, or
            // at least as the anchor of a ⇧-click range.
            if browserSelection.isEmpty
                || selectedID.map({ browserSelection.selectedIDs == [$0] }) == true {
                browserSelection.clear()
            }
        }
        if let index = pageFolderIDs.firstIndex(of: id) {
            pageFolderIDs.removeSubrange((index + 1)...)
        } else {
            pageFolderIDs = fromPage ? pageFolderIDs + [id] : [id]
        }
    }

    /// Commits the note's text and hides its editor under a page. False
    /// when unfinished input must stay where it is.
    @discardableResult
    func coverEditor() -> Bool {
        // The tap in Files that opens a page moves focus to the list. On a
        // busy device that can happen just before this runs.
        let lostFocusJustNow = editorNavigation.editingFocusEndedAt.map {
            ProcessInfo.processInfo.systemUptime - $0 < 0.5
        } ?? false
        editorFocusedBeforePage = editorNavigation.captureHasEditingFocus?() == true
            || lostFocusJustNow
        if session?.isEditingEnabled == true {
            guard editorNavigation.prepareToLeave?() != false, !unrecordedEdit else {
                errorMessage = NotebookNavigationError.unrecordedEdit.localizedDescription
                return false
            }
        }
        editorNavigation.setCovered?(true)
        return true
    }

    /// Shows the note again; it gets the keyboard back if it had it.
    func uncoverEditor() {
        editorNavigation.setCovered?(false)
        if session?.isEditingEnabled == true { editorNavigation.resumeEditing?() }
        if editorFocusedBeforePage { editorNavigation.focusEditor?() }
        editorFocusedBeforePage = false
    }

    /// Goes back to Files' first screen: on iPhone from a page or a note.
    /// Beside Files, it closes the page.
    func openTopLevel() {
        #if os(iOS)
        if isCompact, preferredCompactColumn == .detail {
            if !linkRoutes.isEmpty { resetLinkJourney() }
            setPreferredCompactColumn(.sidebar, isCompact: true)
            guard preferredCompactColumn == .sidebar else { return }
        }
        #endif
        closeFolderPage()
    }

    /// Returns to the note the page covered, or on iPhone to Top Level.
    func closeFolderPage() {
        guard !pageFolderIDs.isEmpty else { return }
        pageFolderIDs = []
        if !isCompact { uncoverEditor() }
    }

    /// Pages whose folder is gone close; a page whose folder moved follows
    /// it.
    func pruneFolderPage() {
        let kept = pageFolderIDs.filter { !folderChain(to: $0).isEmpty }
        guard kept != pageFolderIDs else { return }
        if kept.isEmpty { closeFolderPage() } else { pageFolderIDs = kept }
    }

    // MARK: Files

    var visibleActiveRows: [NotebookSidebarRow] {
        navigationState.isTreeExpanded ? flattenedRows(inTrash: false) : []
    }

    var activeBrowserIDs: Set<UUID> {
        Set(replica.placements.filter { !$0.isInTrash }.map(\.item.id))
    }

    var activeBrowserOrder: [UUID] {
        func descendants(_ parentID: UUID?) -> [UUID] {
            replica.orderedChildren(parentID: parentID).flatMap { placement in
                [placement.item.id] + (placement.item.kind == .folder
                    ? descendants(placement.item.id) : [])
            }
        }
        return descendants(nil)
    }

    var selectedBrowserIDs: [UUID] {
        browserSelection.orderedIDs(in: activeBrowserOrder)
    }

    var showsSelectionControls: Bool {
        selectingItems || browserSelection.count > 1
    }

    private func flattenedRows(
        inTrash: Bool,
        parentID: UUID? = nil,
        initialDepth: Int = 0
    ) -> [NotebookSidebarRow] {
        var result: [NotebookSidebarRow] = []
        for placement in replica.orderedChildren(
            parentID: parentID,
            inTrash: inTrash
        ) where inTrash || !trashingIDs.contains(placement.item.id) {
            result.append(NotebookSidebarRow(
                placement: placement,
                depth: initialDepth
            ))
            if placement.item.kind == .folder, expandedIDs.contains(placement.item.id) {
                result.append(
                    contentsOf: flattenedRows(
                        inTrash: inTrash,
                        parentID: placement.item.id,
                        initialDepth: initialDepth + 1
                    ))
            }
        }
        return result
    }

    func beginSelectingItems(startingWith id: UUID? = nil) {
        #if os(iOS)
        // On iPad the note stays beside the sidebar, and its keyboard would
        // cover the selection's Move and Trash buttons.
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
        )
        #endif
        selectingItems = true
        navigationState.isTreeExpanded = true
        browserSelection.clear()
        if let id { browserSelection.toggle(id) }
    }

    func endSelectingItems() {
        selectingItems = false
        browserSelection.clear()
    }

    func setNativeBrowserSelection(_ ids: Set<UUID>) {
        #if os(iOS)
        if let click = browserScrollView.takeClick(), !selectingItems,
           let id = visibleActiveRows.first(where: { row in
               guard let frame = browserDrag.rowFrame(for: row.id) else { return false }
               return (frame.minY..<frame.maxY).contains(click.location.y)
           })?.id,
           browserSelection.click(id, click.kind, proposed: ids,
                                  in: visibleActiveRows.map(\.id), openNoteID: shownNoteID) {
            return
        }
        #elseif os(macOS)
        // The Mac List extends its own selection, but with nothing selected
        // it can't know that the open note's row looks selected.
        if browserSelection.isEmpty, !selectingItems, ids.count == 1, let id = ids.first,
           let event = NSApp.currentEvent,
           [.leftMouseDown, .leftMouseUp].contains(event.type),
           let kind: NotebookBrowserSelection.Click = event.modifierFlags.contains(.shift)
               ? .shift : event.modifierFlags.contains(.command) ? .command : nil,
           browserSelection.click(id, kind, proposed: ids, in: visibleActiveRows.map(\.id),
                                  openNoteID: shownNoteID) {
            return
        }
        #endif
        let hidden = browserSelection.selectedIDs.subtracting(visibleActiveRows.map(\.id))
        browserSelection.selectAll(Array(ids.union(hidden)))
    }

    /// Whether a window point falls in Files below its header, but not on a
    /// row or the footer face.
    func isBrowserEmptySpace(_ point: CGPoint) -> Bool {
        let header = browserDrag.filesHeaderFrame
        guard browserDropViewportFrame.contains(point), !header.isEmpty,
              point.y > header.maxY, !browserDrag.faceFrame.contains(point)
        else { return false }
        return !visibleActiveRows.contains {
            browserDrag.rowFrame(for: $0.id)?.contains(point) == true
        }
    }

    /// The platform readers call this before the List deselects natively.
    func clickBrowserEmptySpace(at point: CGPoint) {
        guard isBrowserEmptySpace(point) else { return }
        clickBrowserEmptySpace()
    }

    /// Works like Finder: a click on empty space first drops a selection of
    /// other rows. Once only the current row is left, it closes what the big
    /// side shows: a folder's page, back to the note under it, or the note.
    func clickBrowserEmptySpace() {
        guard !busy, !isCompact, !selectingItems, editingID == nil,
              !search.isPresented, !browserDrag.isSessionActive else { return }
        guard browserSelection.clickEmptySpace(currentID: currentSidebarID) else { return }
        if pageFolderID != nil {
            closeFolderPage()
            return
        }
        perform { [self] in
            try await flushEditor()
            closeSelectedNote()
        }
    }

    func activateSidebarRow(_ placement: NotebookPlacement) {
        guard !busy, !selectingItems, editingID != placement.item.id else { return }
        #if os(iOS)
        // With nothing selected, iPadOS List also opens a Shift-clicked row.
        // The selection callback that follows applies the click instead.
        if let click = browserScrollView.pendingClick, click.kind != .plain { return }
        #endif
        browserSelection.activate(placement.item.id)
        navigationState.keepRevealedFolders()
        let id = placement.item.id
        if placement.item.kind == .folder, editingID == nil {
            openFolderPage(id)
            return
        }
        if placement.item.kind == .attachment {
            // The open note stays; the file shows in Quick Look over it.
            perform { [self] in
                try await commitInlineNameIfNeeded()
            } onSuccess: { [self] in
                openAttachment(id)
            }
            return
        }
        perform { [self] in
            // A tap outside the naming row finishes its pending name before
            // navigating. Otherwise an unsubmitted folder traps all Files taps.
            try await commitInlineNameIfNeeded()
            if placement.item.kind == .note { try await selectNote(id) }
        } onSuccess: { [self] in
            if placement.item.kind == .folder { openFolderPage(id) }
        }
    }

    /// The row Files marks as what the big side shows: a folder's page, or
    /// else the open note. On a compact screen Files and the note are never
    /// on screen together, so nothing is marked there.
    var currentSidebarID: UUID? {
        isCompact ? nil : pageFolderID ?? selectedID
    }

    /// The open note while it's on screen beside Files. A note that a page
    /// covers, or one left open behind Files on a compact screen, isn't
    /// marked anywhere, so ⌘ and ⇧ clicks don't start from it either.
    var shownNoteID: UUID? {
        isCompact || pageFolderID != nil ? nil : selectedID
    }

    func toggleFolder(_ id: UUID) {
        navigationState.keepRevealedFolders()
        withAnimation(.notebookBrowserRows) {
            if expandedIDs.contains(id) {
                expandedIDs.remove(id)
            } else {
                expandedIDs.insert(id)
            }
        }
    }

    #if os(iOS)
    func compactChanged(to compact: Bool) {
        // Unfolding iPhone Duo on Files shows the open note next to it,
        // so folding again keeps that note. Its link journey ended when
        // Files opened, so drop the old visits.
        guard !compact, preferredCompactColumn == .sidebar, selectedID != nil else { return }
        resetLinkJourney()
        preferredCompactColumn = .detail
    }
    #endif

    /// Leaving or reaching Files in one column ends the open note's visit.
    func preferredCompactColumnChanged(to column: NavigationSplitViewColumn,
                                       isCompact: Bool) {
        #if os(iOS)
        if isCompact {
            if column == .detail {
                browserReturnViewport = browserViewport
            } else if column == .sidebar {
                restoreBrowserViewportIfReady()
            }
        }
        if isCompact, column == .sidebar {
            rememberEditorPosition()
            navigationState.recordClosed()
            linkJourneyID = UUID()
            linkHistory.clear()
            // Keep the outgoing screen's identity/content through the
            // Files transition. Direct selection starts a fresh journey.
        }
        #endif
        if isCompact, column == .sidebar, !selectingItems {
            browserSelection.clear()
        }
    }

    #if os(iOS)
    func browserViewportChanged(to viewport: NotebookBrowserViewport) {
        browserViewport = viewport
        // Rendering must depend only on size. Reading the full viewport
        // for the margin would rebuild the list on every scroll offset.
        if browserViewportHeight != viewport.size.height {
            browserViewportHeight = viewport.size.height
        }
        restoreBrowserViewportIfReady()
    }

    func browserScrollBegan() {
        browserReturnViewport = nil
    }

    private func restoreBrowserViewportIfReady() {
        guard let saved = browserReturnViewport, let viewport = browserViewport else { return }
        guard viewport.size == saved.size, fileRevealRequest == nil else {
            browserReturnViewport = nil
            return
        }
        guard preferredCompactColumn == .sidebar,
              viewport.bottomInset >= saved.bottomInset - 0.5,
              let scrollView = browserScrollView.value else { return }
        // The list may have become shorter while the note was open.
        let maxOffset = max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
                - scrollView.bounds.height
        )
        let offset = min(saved.offset, maxOffset)
        guard abs(viewport.offset - offset) > 0.5 else { return }
        // An open note can clamp the offscreen list's offset, also without
        // hiding the bottom toolbar first. Restore only once its search
        // toolbar has returned to the safe area.
        // Keep the snapshot through cancelled swipe-back transitions until
        // the list scrolls again or a note opening establishes a new position.
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: offset), animated: false
        )
    }
    #endif

    // MARK: Dragging

    func browserAfterEndID(in rows: [NotebookSidebarRow]) -> UUID? {
        guard let target = browserDrag.target, target.position == .after,
              let id = target.rowID,
              let start = rows.firstIndex(where: { $0.id == id })
        else { return nil }
        let depth = rows[start].depth
        return rows.dropFirst(start + 1).prefix { $0.depth > depth }.last?.id ?? id
    }

    /// Drags the row, or every selected row with it. A folder page passes
    /// its own selection.
    func beginBrowserDrag(_ id: UUID, selection: [UUID]? = nil) -> NSItemProvider {
        guard !busy, editingID == nil, !search.isPresented,
              let notebookID = replica.catalogSnapshot?.notebookID else {
            return NSItemProvider()
        }
        let ids: [UUID]
        if let selection {
            ids = selection.contains(id) ? selection : [id]
        } else {
            ids = browserSelection.contains(id) && browserSelection.count > 1
                ? selectedBrowserIDs : [id]
        }
        let rootsByID = Dictionary(uniqueKeysWithValues:
            effectiveSelectionRoots(ids).map { ($0.item.id, $0) })
        let roots = ids.compactMap { rootsByID[$0] }
        guard !roots.isEmpty, roots.allSatisfy({ !$0.isInTrash }) else {
            return NSItemProvider()
        }
        return browserDrag.begin(NotebookBrowserDrag(
            notebookID: notebookID,
            sources: roots.map {
                NotebookBrowserPlacementExpectation(
                    itemID: $0.item.id, parentID: $0.item.parentID
                )
            }
        ), link: windowLink(for: roots))
    }

    /// A single note can be dragged into a window of its own.
    private func windowLink(for roots: [NotebookPlacement]) -> URL? {
        #if os(iOS)
        guard UIApplication.shared.supportsMultipleScenes, roots.count == 1,
              let note = roots.first, note.item.kind == .note else { return nil }
        return MehWidgetLink.note(note.item.id).url
        #else
        return nil
        #endif
    }

    /// The row and edge under a point in Files, before checking that the
    /// drag may land there.
    private func browserDropSpot(
        at point: CGPoint
    ) -> (rowID: UUID?, position: NotebookBrowserDropTarget.Position)? {
        guard !busy, editingID == nil, let drag = browserDrag.drag,
              drag.notebookID == replica.catalogSnapshot?.notebookID else { return nil }
        let viewport = browserDropViewportFrame
        guard !viewport.isEmpty, viewport.contains(point) else { return nil }
        let header = browserDrag.filesHeaderFrame
        guard !header.isEmpty, point.y >= header.minY else { return nil }
        let rows = visibleActiveRows.compactMap { row -> (NotebookSidebarRow, CGRect)? in
            guard let frame = browserDrag.rowFrame(for: row.id), !frame.isEmpty,
                  frame.intersects(viewport) else { return nil }
            return (row, frame)
        }
        guard visibleActiveRows.isEmpty || !rows.isEmpty else { return nil }
        let id: UUID?
        let position: NotebookBrowserDropTarget.Position
        if header.contains(point) || rows.isEmpty
            || point.y > (rows.map { $0.1.maxY }.max() ?? header.maxY) {
            id = nil
            position = .root
        } else if let (row, frame) = rows.min(by: {
            abs($0.1.midY - point.y) < abs($1.1.midY - point.y)
        }) {
            id = row.id
            let isFolder = replica.placements.first { $0.item.id == id }?.item.kind == .folder
            let fraction = (point.y - frame.minY) / frame.height
            if isFolder, fraction > 0.25, fraction < 0.75 { position = .into }
            else { position = fraction < 0.5 ? .before : .after }
        } else { return nil }
        return (id, position)
    }

    func browserDropInteraction() -> NotebookBrowserDropInteraction {
        NotebookBrowserDropInteraction(
            state: browserDrag,
            resolve: { [self] point in
                guard let drag = browserDrag.drag, let spot = browserDropSpot(at: point)
                else { return nil }
                return NotebookBrowserDragPlacement.target(
                    rowID: spot.rowID, position: spot.position,
                    drag: drag, placements: replica.placements)
            },
            expand: { [self] id in
                withAnimation(.notebookBrowserRows) {
                    if let id { expandedIDs.insert(id) }
                    else { navigationState.isTreeExpanded = true }
                }
            },
            commit: { [self] drag, target in commitBrowserDrop(drag, to: target) },
            canExpand: { [self] id in
                guard let id else { return !navigationState.isTreeExpanded }
                return !expandedIDs.contains(id)
            },
            isInPlace: { [self] drag, target in
                NotebookBrowserDragPlacement.movesNothing(
                    drag, to: target, placements: replica.placements)
            },
            isOverSource: { [self] point in
                guard let drag = browserDrag.drag,
                      let id = browserDropSpot(at: point)?.rowID else { return false }
                return drag.itemIDs.contains(id)
            },
            landing: { [self] drag, target, _ in browserDropLanding(drag, target) }
        )
    }

    /// Where the first dropped row will sit after the move. Rows that leave
    /// from above the drop pull everything below them up. Without the frames
    /// that decide it, the preview keeps its plain landing.
    private func browserDropLanding(
        _ drag: NotebookBrowserDrag, _ target: NotebookBrowserDropTarget
    ) -> NotebookBrowserLanding? {
        #if os(iOS)
        let rows = visibleActiveRows
        let frames = rows.map { browserDrag.rowFrame(for: $0.id) }
        /// The last row of a row's open subtree.
        func subtreeEnd(_ index: Int) -> Int {
            rows.indices.dropFirst(index + 1).prefix { rows[$0].depth > rows[index].depth }.last
                ?? index
        }
        // The edge the dropped rows land below.
        let lineY: CGFloat
        let rowHeight: CGFloat?
        let depth: Int
        let leadingX: CGFloat
        if let id = target.rowID {
            guard let index = rows.firstIndex(where: { $0.id == id }),
                  let frame = frames[index] else { return nil }
            leadingX = frame.minX
            switch target.position {
            case .into where !expandedIDs.contains(id):
                // A closed folder takes the preview into its icon.
                lineY = frame.minY
                rowHeight = frame.height
                depth = rows[index].depth
            case .before:
                lineY = frame.minY
                rowHeight = nil
                depth = rows[index].depth
            case .into, .after, .root:
                // An open folder takes the drop as its last row.
                guard let end = frames[subtreeEnd(index)] else { return nil }
                lineY = end.maxY
                rowHeight = nil
                depth = rows[index].depth + (target.position == .into ? 1 : 0)
            }
        } else {
            guard let last = rows.indices.last, let frame = frames[last] else { return nil }
            leadingX = frame.minX
            lineY = frame.maxY
            rowHeight = nil
            depth = 0
        }

        guard let first = drag.itemIDs.first,
              let firstIndex = rows.firstIndex(where: { $0.id == first }),
              let movedHeight = frames[firstIndex]?.height else { return nil }
        let moving = Set(drag.itemIDs)
        var leavingDepth: Int?
        var leavingHeight: CGFloat = 0
        for (row, frame) in zip(rows, frames) {
            if let depth = leavingDepth, row.depth <= depth { leavingDepth = nil }
            if leavingDepth == nil, moving.contains(row.id) { leavingDepth = row.depth }
            guard leavingDepth != nil else { continue }
            guard let frame else { return nil }
            if frame.maxY <= lineY + 0.5 { leavingHeight += frame.height }
        }
        let icon = CGPoint(
            x: leadingX + NotebookFileRow.iconCenter(depth: depth),
            y: lineY - leavingHeight + (rowHeight ?? movedHeight) / 2)
        // A row that lands out of sight would take the preview off the list.
        guard browserDropViewportFrame.contains(icon) else { return nil }
        return NotebookBrowserLanding(icon: icon, isRow: rowHeight == nil)
        #else
        return nil
        #endif
    }

    /// A drop on a folder page itself leaves the items already in its
    /// folder where they are, so a mixed selection doesn't reorder them.
    func commitBrowserDrop(
        _ drag: NotebookBrowserDrag, to target: NotebookBrowserDropTarget,
        keepsItemsInPlace: Bool = false
    ) {
        let sources = drag.movingSources(to: target, keepsItemsInPlace: keepsItemsInPlace)
        let itemIDs = sources.map(\.itemID)
        guard !itemIDs.isEmpty else {
            browserDrag.endLanding(drag.token)
            return
        }
        guard !busy else {
            errorMessage = String(localized:
                "Another action is still finishing. Try moving the files again.")
            browserDrag.endLanding(drag.token)
            return
        }
        perform({ [self] in
            guard workspace == nil || workspace?.replica === replica else { return }
            try await flushEditor()
            guard workspace == nil || workspace?.replica === replica else { return }
            let oldHeads = replica.catalogSnapshot?.heads
            // Files clears it once it draws the move.
            browserMove = NotebookBrowserMove(
                token: drag.token, itemIDs: itemIDs, target: target)
            let undo = try await replica.placeItems(
                itemIDs, to: target.parentID, before: target.beforeID,
                expecting: sources, notebookID: drag.notebookID
            )
            if replica.catalogSnapshot?.heads != oldHeads {
                browserUndo = undo
                browserRedo = nil
            }
            // A drop between rows can also land in another folder.
            if target.position == .into
                || sources.contains(where: { $0.parentID != target.parentID }) {
                navigationState.recordMoveDestination(target.parentID)
            }
            withAnimation(.notebookBrowserRows) {
                if let parentID = target.parentID { expandedIDs.insert(parentID) }
                for id in itemIDs { reveal(id) }
                browserDrag.moveShown(drag.token)
            }
        }, onCompletion: { [self] succeeded in
            // The hidden rows show once they've slid into place. A move that
            // failed or changed nothing stops animating the catalog there.
            if !succeeded, browserMove?.token == drag.token { browserMove = nil }
            Task { @MainActor [self] in
                try? await Task.sleep(for: .milliseconds(300))
                browserDrag.landingStepDone(drag.token)
                if browserMove?.token == drag.token { browserMove = nil }
            }
        })
    }

    /// Where a drag lands when it is dropped on a folder of a folder page.
    func pageDropTarget(_ folderID: UUID) -> NotebookBrowserDropTarget? {
        guard !busy, editingID == nil, let drag = browserDrag.drag,
              drag.notebookID == replica.catalogSnapshot?.notebookID else { return nil }
        return NotebookBrowserDragPlacement.target(
            rowID: folderID, position: .into, drag: drag, placements: replica.placements)
    }

    /// Where a drag lands when it is dropped on a folder page itself, beside
    /// its folders. Items already in the page's folder would not move, and
    /// a drag within the page isn't meant as one.
    func pageItselfDropTarget(_ folderID: UUID) -> NotebookBrowserDropTarget? {
        guard let drag = browserDrag.drag,
              drag.sources.contains(where: { $0.parentID != folderID }) else { return nil }
        return pageDropTarget(folderID)
    }

    /// Moves the drag to a target on a folder page once every item of the
    /// gesture has shown it carries the drag's token.
    func dropOnPage(
        _ target: NotebookBrowserDropTarget?, keepsItemsInPlace: Bool = false,
        providers: [NSItemProvider]
    ) -> Bool {
        guard let drag = browserDrag.drag, let target, !providers.isEmpty else { return false }
        browserDrag.reset()
        Task { @MainActor [self] in
            for provider in providers {
                let data = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(
                        forTypeIdentifier: UTType.mehNotebookItem.identifier
                    ) { data, _ in continuation.resume(returning: data) }
                }
                guard data.flatMap({ String(data: $0, encoding: .utf8) })
                        == drag.token.uuidString else { return }
            }
            guard browserDrag.latestToken == drag.token, browserDrag.drag == nil else { return }
            commitBrowserDrop(drag, to: target, keepsItemsInPlace: keepsItemsInPlace)
        }
        return true
    }

    // MARK: Creating and renaming

    func contextualCreationPosition(
        for placement: NotebookPlacement
    ) -> NotebookCreationPosition {
        if placement.item.kind == .folder { return .first }
        #if os(iOS)
        return browserScrollView.creationPosition(relativeTo: placement.item.id)
        #else
        return .after(placement.item.id)
        #endif
    }

    /// Selects a new note's title, so typing names it right away.
    func beginNamingNewNote(_ id: UUID, name: String) {
        isReading = false
        detailEditingID = id
        detailOriginalName = name
        detailProposedTitle = NotebookNoteName.title(from: name)
        detailTitleHeight = 32
        detailTitleFocusRequest = NotebookTitleFocusRequest(noteID: id, selectsAll: true)
    }

    func creationParent(for placement: NotebookPlacement) -> UUID? {
        placement.item.kind == .folder ? placement.item.id : placement.item.parentID
    }

    func createItem(
        kind: NotebookItemKind, parentID: UUID?,
        position: NotebookCreationPosition = .append,
        usesDefaultDestination: Bool = false, startsWriting: Bool = false
    ) {
        var createdFolderID: UUID?
        perform { [self] in
            try await flushEditor()
            let destinationID = usesDefaultDestination
                ? replica.defaultNewNoteParentID : parentID
            if let destinationID { expandedIDs.insert(destinationID) }
            switch kind {
            case .note:
                let siblingNames = replica.placements.compactMap { placement in
                    placement.parentID == destinationID && !placement.isInTrash
                        ? placement.item.name : nil
                }
                let name = NotebookNoteName.defaultFilename(
                    existingNames: siblingNames
                )
                let id = try await (usesDefaultDestination
                    ? replica.createNoteInDefaultFolder(name: name)
                    : replica.createNote(
                        name: name, parentID: parentID, position: position))
                reveal(id)
                try await selectNote(id)
                // A new note is for writing.
                isReading = false
                if !startsWriting { beginNamingNewNote(id, name: name) }
            case .folder:
                createdFolderID = try await replica.createFolder(
                    name: "Untitled Folder", parentID: parentID,
                    position: position)
            case .attachment:
                // Files arrive by import; there is no empty one to create.
                break
            }
        } onSuccess: { [self] in
            if startsWriting {
                // This explicit visit owns focus, rather than the ordinary
                // position-restoration task that also waits for attachment.
                let incoming = editorNavigation
                let noteID = selectedID
                incoming.hasExplicitVisitDestination = true
                incoming.whenAttached { [weak self, weak incoming] in
                    guard let self, let incoming, incoming === editorNavigation,
                          selectedID == noteID else { return }
                    incoming.focusEditor?()
                }
            }
            guard let id = createdFolderID else { return }
            navigationState.isTreeExpanded = true
            reveal(id)
            beginRenaming(id: id, name: "Untitled Folder")
            fileRevealRequest = NotebookFileReveal(id: id, highlights: false)
        }
    }

    /// In a folder's page, the note goes into that folder.
    func createDefaultNote() {
        if let pageFolderID {
            createItem(kind: .note, parentID: pageFolderID)
        } else {
            createItem(kind: .note, parentID: nil, usesDefaultDestination: true)
        }
    }

    func startWriting() {
        createItem(kind: .note, parentID: nil,
                   usesDefaultDestination: true, startsWriting: true)
    }

    func setDefaultNewNoteParentID(_ id: UUID?) {
        perform { [self] in
            try await replica.setDefaultNewNoteParentID(id)
        }
    }

    func beginRenaming(_ placement: NotebookPlacement) {
        perform { [self] in
            try await flushEditor()
            reveal(placement.item.id)
            beginRenaming(id: placement.item.id, name: placement.item.name)
        }
    }

    private func beginRenaming(id: UUID, name: String) {
        if isCompact { preferredCompactColumn = .sidebar }
        editingID = id
        originalName = name
        proposedName = name
        #if os(iOS)
        Task { @MainActor in
            nameFocus?.wrappedValue = id
        }
        #endif
    }

    func submitInlineName() {
        perform { [self] in try await commitInlineNameIfNeeded() }
    }

    func commitInlineNameIfNeeded() async throws {
        guard let id = editingID else { return }
        let placement = replica.placements.first { $0.item.id == id }
        let name =
            placement?.item.kind == .note
            ? NotebookNoteName.filename(
                for: proposedName, preservingExtensionFrom: originalName
            ) : proposedName
        if placement?.item.name != name {
            try await replica.rename(id, to: name)
        }
        editingID = nil
        nameFocus?.wrappedValue = nil
        originalName = ""
        proposedName = ""
        if placement?.item.kind == .note, selectedID == id {
            // Inline rename reopens this note without selecting it again.
            // Replace the retained Files-transition path before pushing it.
            if isCompact, preferredCompactColumn != .detail {
                resetLinkJourney()
            }
            preferredCompactColumn = .detail
        }
    }

    func cancelInlineName() {
        proposedName = originalName
        editingID = nil
        nameFocus?.wrappedValue = nil
        originalName = ""
    }

    // MARK: Trash and deletion

    func changeTrash(_ placement: NotebookPlacement, trashed: Bool) {
        if trashed {
            trashItems([placement.item.id])
            return
        }
        perform { [self] in
            try await flushEditor()
            try await replica.setTrashed(placement.item.id, trashed)
            reveal(placement.item.id)
        }
    }

    /// Trashing the open note closes it, like leaving it, and offers Undo.
    /// On iPhone the note stays selected after going back to Files, but it
    /// only counts as open while it's on screen.
    func trashItems(
        _ ids: [UUID], onCompletion: @escaping (Bool) -> Void = { _ in }
    ) {
        let isShowingNote = !isCompact || preferredCompactColumn == .detail
        let openNoteID = isShowingNote && containsOpenNote(ids) ? selectedID : nil
        // A Trash refused while another change runs mustn't bring back the
        // rows that change is still hiding.
        guard !busy else {
            onCompletion(false)
            return
        }
        withAnimation { trashingIDs.formUnion(ids) }
        perform({ [self] in
            try await flushEditor()
            let receipt = try await replica.trashItems(ids)
            browserUndo = receipt
            browserRedo = nil
            browserSelection.clear()
            selectingItems = false
            if let openNoteID {
                offerUndo(for: NotebookTrashedNote(noteID: openNoteID, receipt: receipt))
                closeSelectedNote()
            }
        }, onCompletion: { [self] succeeded in
            // Once trashed the rows are gone anyway; if trashing failed they
            // return.
            withAnimation { trashingIDs.subtract(ids) }
            onCompletion(succeeded)
        })
    }

    /// VoiceOver users keep the Undo bar until they move on, since six
    /// seconds is rarely enough to reach it.
    private func offerUndo(for trashed: NotebookTrashedNote) {
        trashedOpenNote = trashed
        AccessibilityNotification.Announcement("Moved to Trash. Undo available.").post()
        #if os(iOS)
        let isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
        #else
        let isVoiceOverRunning = NSWorkspace.shared.isVoiceOverEnabled
        #endif
        guard !isVoiceOverRunning else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.trashedOpenNote?.id == trashed.id { self?.trashedOpenNote = nil }
        }
    }

    /// Restores the note trashed while it was open and opens it again.
    func undoTrashingOpenNote() {
        guard let trashed = undoableTrashedNote else { return }
        trashedOpenNote = nil
        perform { [self] in
            guard browserUndo == trashed.receipt else { return }
            try await applyBrowserUndo(redo: false)
            try await selectNote(trashed.noteID)
        }
    }

    /// The trashed note while its Trash change is still the one Undo reverts.
    var undoableTrashedNote: NotebookTrashedNote? {
        trashedOpenNote.flatMap { $0.receipt == browserUndo ? $0 : nil }
    }

    private func closeSelectedNote() {
        navigationState.clearSelection()
        resetLinkJourney()
        unrecordedEdit = false
        preferredCompactColumn = .sidebar
    }

    /// Whether trashing `ids` takes the open note with it, directly or
    /// inside a folder.
    private func containsOpenNote(_ ids: [UUID]) -> Bool {
        guard let selectedID else { return false }
        let parents = Dictionary(uniqueKeysWithValues: replica.placements.map {
            ($0.item.id, $0.parentID)
        })
        var current: UUID? = selectedID
        while let id = current {
            if ids.contains(id) { return true }
            current = parents[id] ?? nil
        }
        return false
    }

    func trashDidChange() {
        browserUndo = nil
        browserRedo = nil
        if let selectedID,
           !replica.placements.contains(where: { $0.item.id == selectedID }) {
            closeSelectedNote()
        }
        workspace?.contentDidSave(trigger: "trash changed")
    }

    func openNoteFromTrash(_ id: UUID) {
        // Trash offers no open action for files.
        guard replica.placements.first(where: { $0.item.id == id })?.item.kind == .note
        else { return }
        if !showsTrashInSidebar { showingTrash = false }
        perform { [self] in try await selectNote(id) }
    }

    func prepareDeletion(rootID: UUID?) {
        perform { [self] in
            try await flushEditor()
            deletionSelection = try replica.deletionSelection(rootID: rootID)
        }
    }

    func deletionMessage(_ selection: NotebookDeletionSelection) -> String {
        let counts = NotebookFiles.deletionCounts(selection.items.map(\.kind))
        let names = selection.items.prefix(5).map(\.name).joined(separator: ", ")
        let remainder = selection.items.count > 5 ? ", …" : ""
        return "Delete \(counts): \(names)\(remainder)? "
            + "This cannot be undone. Other devices remove these items when they sync. "
            + "Original files you imported are kept."
    }

    func deletePermanently(_ selection: NotebookDeletionSelection) {
        deletionSelection = nil
        perform { [self] in
            try await flushEditor()
            try await replica.permanentlyDelete(selection)
            if let receipt = browserUndo,
               !selection.ids.isDisjoint(with: receipt.itemIDs) {
                browserUndo = nil
            }
            if let receipt = browserRedo,
               !selection.ids.isDisjoint(with: receipt.itemIDs) {
                browserRedo = nil
            }
            if let selectedID, selection.ids.contains(selectedID) {
                closeSelectedNote()
            }
            expandedIDs.subtract(selection.ids)
            workspace?.contentDidSave(trigger: "permanent deletion")
        }
    }

    // MARK: Revealing

    func reveal(_ id: UUID) {
        navigationState.keepRevealedFolders()
        expandedIDs.formUnion(ancestors(of: id))
    }

    private func ancestors(of id: UUID) -> [UUID] {
        var result: [UUID] = []
        var next = replica.placements.first { $0.item.id == id }
        while let parentID = next?.parentID {
            result.append(parentID)
            next = replica.placements.first { $0.item.id == parentID }
        }
        return result
    }

    /// Opens a note picked in Recents. Beside the editor, Files also shows
    /// where it lives, folding back what the previous pick opened.
    func openFromRecents(_ id: UUID) {
        // Picking the open note again still selects it, which also ends a
        // search visit, but leaves Files as it is.
        let isReselection = !isCompact && id == selectedID
        perform { [self] in
            try await selectNote(id)
            guard !isCompact, !isReselection, selectedID == id else { return }
            navigationState.isTreeExpanded = true
            navigationState.revealFromRecents(ancestors: ancestors(of: id))
        }
    }

    func revealSelection() {
        navigationState.isTreeExpanded = true
        for id in browserSelection.selectedIDs { reveal(id) }
    }

    func showInFiles(_ id: UUID) {
        search.isPresented = false
        navigationState.isTreeExpanded = true
        reveal(id)
        if isCompact {
            // A folder page would stay on top of the tree.
            closeFolderPage()
            preferredCompactColumn = .sidebar
        }
        fileRevealRequest = NotebookFileReveal(id: id)
    }

    func revealLinkedNoteInFiles(_ id: UUID) {
        navigationState.isTreeExpanded = true
        reveal(id)
        #if os(macOS)
        // Keep deliberate batch selections intact. Otherwise the native Files
        // selection should track the note reached through links or history.
        // On iOS a sidebar List selection resets the note column's stack,
        // which would discard the link visits.
        if !selectingItems, browserSelection.count <= 1 {
            browserSelection.selectOnly(id)
        }
        #endif
        fileRevealRequest = NotebookFileReveal(id: id, highlights: false)
    }

    // MARK: Moving and sorting

    func beginMoving(_ ids: [UUID], fromTrash: Bool = false) {
        guard !busy, !ids.isEmpty else { return }
        let sources = effectiveSelectionRoots(ids)
        let parents = Set(sources.map(\.parentID))
        destination = parents.count == 1 ? sources.first?.parentID : nil
        movingNotebookID = replica.catalogSnapshot?.notebookID
        movingFromTrash = fromTrash
        movingIDs = ids
    }

    func commitMove(to parentID: UUID?) async throws {
        guard !busy else { throw NotebookReplicaError.busy }
        let ids = movingIDs
        let notebookID = movingNotebookID
        let fromTrash = movingFromTrash
        let linkRequest = UUID()
        let undo = browserUndo
        busy = true
        defer {
            editorNavigation.resumeEditing?()
            busy = false
        }
        try await flushEditor()
        guard notebookID == replica.catalogSnapshot?.notebookID else {
            throw NotebookBrowserChangeError.invalidSelection
        }
        guard ids == movingIDs, canMoveSelection(into: parentID) else {
            throw NotebookBrowserChangeError.invalidSelection
        }
        if fromTrash {
            guard ids.count == 1, let id = ids.first,
                  replica.placements.first(where: { $0.item.id == id })?.isInTrash == true
            else { throw NotebookBrowserChangeError.invalidSelection }
            try await NotebookReplica.$linkUpdateRequest.withValue(linkRequest) {
                try await replica.move(id, to: parentID)
            }
            browserUndo = nil
            browserRedo = nil
        } else if !selectionAlreadyAtDestination(ids, parentID: parentID) {
            let previousHeads = replica.catalogSnapshot?.heads
            let receipt = try await NotebookReplica.$linkUpdateRequest.withValue(linkRequest) {
                try await replica.moveItems(ids, to: parentID)
            }
            if replica.catalogSnapshot?.heads != previousHeads {
                browserUndo = receipt
                browserRedo = nil
            }
        }
        navigationState.recordMoveDestination(parentID)
        if let parentID { expandedIDs.insert(parentID) }
        for id in ids { reveal(id) }
        browserSelection.clear()
        selectingItems = false
        movingIDs = []
        awaitLinkUpdate(linkRequest, undoBefore: undo)
    }

    // MARK: Settling conflicts

    /// Writes the chosen name once, which replaces the names that two
    /// devices gave it at the same time.
    func keepName(_ name: String, for id: UUID) {
        perform { [self] in
            try await flushEditor()
            try await replica.rename(id, to: name)
        }
    }

    /// Places the item in the chosen folder. A flagged item never counts as
    /// already there, so this always writes and settles the conflict.
    func keepParent(_ parentID: UUID?, for id: UUID) {
        perform { [self] in
            try await flushEditor()
            let previousHeads = replica.catalogSnapshot?.heads
            let receipt = try await replica.moveItems([id], to: parentID)
            if replica.catalogSnapshot?.heads != previousHeads {
                browserUndo = receipt
                browserRedo = nil
            }
            if let parentID { expandedIDs.insert(parentID) }
            reveal(id)
        }
    }

    private func effectiveSelectionRoots(_ ids: [UUID]) -> [NotebookPlacement] {
        let selected = Set(ids)
        return replica.placements.filter { placement in
            guard selected.contains(placement.item.id) else { return false }
            var ancestor = placement.parentID
            var visited = Set<UUID>()
            while let id = ancestor, visited.insert(id).inserted {
                if selected.contains(id) { return false }
                ancestor = replica.placements.first { $0.item.id == id }?.parentID
            }
            return true
        }
    }

    func selectionAlreadyAtDestination(_ ids: [UUID], parentID: UUID?) -> Bool {
        let roots = effectiveSelectionRoots(ids)
        return !roots.isEmpty && roots.allSatisfy {
            $0.parentID == parentID && $0.item.parentID == parentID && $0.issues.isEmpty
        }
    }

    func canMoveSelection(into parentID: UUID?) -> Bool {
        guard !movingIDs.isEmpty,
              movingNotebookID == replica.catalogSnapshot?.notebookID,
              movingIDs.allSatisfy({ id in
                  replica.placements.contains {
                      $0.item.id == id && !$0.item.isPermanentlyDeleted
                          && ($0.isInTrash == movingFromTrash)
                  }
              }) else { return false }
        let byID = Dictionary(uniqueKeysWithValues:
            replica.placements.map { ($0.item.id, $0) })
        return NotebookBrowserDragPlacement.allowsDestination(
            parentID, excluding: Set(movingIDs), byID: byID)
    }

    func undoBrowserChange(
        redo: Bool, onCompletion: @escaping (Bool) -> Void = { _ in }
    ) {
        guard (redo ? browserRedo : browserUndo) != nil else {
            onCompletion(false)
            return
        }
        // Its links change back quietly.
        perform({ [self] in try await applyBrowserUndo(redo: redo) },
                reportsLinkUpdates: false, onCompletion: onCompletion)
    }

    private func applyBrowserUndo(redo: Bool) async throws {
        guard let receipt = redo ? browserRedo : browserUndo else { return }
        try await flushEditor()
        let inverse: NotebookBrowserUndo
        do {
            inverse = try await replica.undoBrowserChange(receipt)
        } catch let error as NotebookBrowserChangeError {
            if error == .staleUndo || error == .notebookIdentityMismatch {
                if redo { browserRedo = nil } else { browserUndo = nil }
            }
            throw error
        }
        if redo {
            browserRedo = nil
            browserUndo = inverse
        } else {
            browserUndo = nil
            browserRedo = inverse
        }
        for id in receipt.itemIDs { reveal(id) }
    }

    // MARK: Link upkeep

    /// After a change in this window: if it moved or renamed notes, the
    /// links it updates are reported here when the upkeep finishes.
    func awaitLinkUpdate(_ request: UUID, undoBefore: NotebookBrowserUndo?) {
        guard replica.isUpdatingLinks(for: request) else { return }
        let receipt = browserUndo != undoBefore && browserUndo?.action == .move
            ? browserUndo : nil
        // The replica keeps the last 20 results; older ones never come.
        awaitedLinkUpdates = awaitedLinkUpdates.suffix(19) + [(request, receipt)]
        // The upkeep may have finished while the change was still busy.
        showLinkUpdate()
    }

    func linkUpdateChanged(_ update: NotebookLinkUpdate?) {
        guard update != nil else { return }
        // Notes that aren't open changed on disk, not through an editor.
        workspace?.contentDidSave(trigger: "links updated")
        showLinkUpdate()
    }

    /// Requests that finish together, such as after a retry, share one
    /// notice; Undo reverts the latest move, as ⌘Z would.
    private func showLinkUpdate() {
        var finished: [(update: NotebookLinkUpdate, receipt: NotebookBrowserUndo?)] = []
        awaitedLinkUpdates.removeAll { awaited in
            guard let update = replica.linkUpdate(for: awaited.request) else { return false }
            finished.append((update, awaited.receipt))
            return true
        }
        let links = finished.reduce(0) { $0 + $1.update.links }
        guard let last = finished.last, links > 0 else { return }
        let notes = finished.reduce(into: Set<UUID>()) { $0.formUnion($1.update.noteIDs) }
        let notice = NotebookLinkUpdateNotice(
            id: last.update.id, links: links, notes: notes.count, receipt: last.receipt)
        linkUpdateNotice = notice
        AccessibilityNotification.Announcement(canUndoLinkUpdate
            ? "\(notice.message). Undo available." : "\(notice.message).").post()
        // As with Trash, VoiceOver users keep it until they move on.
        #if os(iOS)
        let isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
        #else
        let isVoiceOverRunning = NSWorkspace.shared.isVoiceOverEnabled
        #endif
        guard !isVoiceOverRunning else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.linkUpdateNotice?.id == notice.id { self?.linkUpdateNotice = nil }
        }
    }

    /// While the move is still the one Undo reverts.
    var canUndoLinkUpdate: Bool {
        guard let receipt = linkUpdateNotice?.receipt else { return false }
        return receipt == browserUndo
    }

    /// Undoes the move through the window's undo, so ⌘Z and ⋯ stay in step.
    func undoLinkUpdate() {
        guard canUndoLinkUpdate else { return }
        linkUpdateNotice = nil
        moveUndo.perform(redo: false)
    }

    func sort(_ parentID: UUID?, by order: NotebookSortOrder) {
        perform { [self] in
            try await flushEditor()
            try await replica.sortChildren(parentID: parentID, by: order)
        }
    }
}
