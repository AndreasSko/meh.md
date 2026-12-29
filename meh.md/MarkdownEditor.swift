import SwiftUI
import NoteCore
import UniformTypeIdentifiers

enum MarkdownEditorScrollPadding {
    static func bottom(for viewportHeight: CGFloat) -> CGFloat {
        max(0, viewportHeight / 2)
    }
}

@Observable
@MainActor
final class MarkdownEditorFindPresentation {
    var isVisible = false
}

/// Where the caret is on screen, for suggestions that float under its line.
@Observable
@MainActor
final class MarkdownCaretAnchor {
    /// The caret in the editor's own coordinates, top-left origin.
    var caret: CGRect?
    /// The part of the editor that bars and the keyboard don't cover.
    var visibleTop: CGFloat = 0
    var visibleBottom: CGFloat = .infinity

    func update(caret: CGRect?, visibleTop: CGFloat, visibleBottom: CGFloat) {
        let caret = caret.flatMap { $0.isNull || $0.isInfinite ? nil : $0.integral }
        if self.caret != caret { self.caret = caret }
        if self.visibleTop != visibleTop { self.visibleTop = visibleTop }
        if self.visibleBottom != visibleBottom { self.visibleBottom = visibleBottom }
    }
}

/// Synchronously commits the native buffer and freezes input before an
/// asynchronous navigation/save operation can replace the editor.
@MainActor
final class MarkdownEditorNavigation {
    var prepareToLeave: (() -> Bool)?
    var resumeEditing: (() -> Void)?
    /// Hides the text from sight and VoiceOver while something covers it,
    /// such as a folder's page, keeping its selection and scroll position.
    var setCovered: ((Bool) -> Void)?
    var focusEditor: (() -> Void)?
    var captureHasEditingFocus: (() -> Bool)?
    /// When the note last lost the keyboard, in system uptime.
    var editingFocusEndedAt: TimeInterval?
    var performCommand: ((MarkdownEditingCommand) -> Void)?
    var prepareCommand: ((MarkdownEditingCommand) -> (() -> Void)?)?
    let snippetMenu = EditorSnippetMenuState()
    var insertSnippet: ((UUID) -> Void)?
    var editSnippet: ((UUID) -> Void)?
    let tableCommands = MarkdownTableCommandState()
    let headingCommands = MarkdownHeadingCommandState()
    let findPresentation = MarkdownEditorFindPresentation()
    var showFind: (() -> Void)?
    /// Where the next focus request puts the caret, such as a new note's
    /// first blank. Nil keeps the current selection.
    var focusCaretLocation: Int?
    var openLink: ((NotebookLinkOccurrence) -> Void)? {
        didSet { linkActivationChanged?() }
    }
    /// Shows a small popover pointing at a link or its card; false when
    /// the link isn't on screen.
    var presentNearLink: ((NotebookLinkOccurrence, (@escaping () -> Void) -> AnyView) -> Bool)?
    /// Opens a link a text rule shows, which isn't part of the note.
    var openURL: ((URL) -> Void)?
    var linkActivationChanged: (() -> Void)?
    var requestLink: ((String, NSRange) -> Void)?
    /// Include File: the picker of the notebook's files.
    var requestFile: ((String, NSRange) -> Void)?
    /// What an embed alone on its line shows in Live Preview; nil leaves
    /// it as text.
    var embedContent: ((NotebookLinkOccurrence) -> MarkdownEmbedContent?)?
    /// Called when a drop or paste starts. The result copies the files next
    /// to that note and returns what to write for each, or nothing once
    /// another note is open.
    var prepareFileInclusion: (() -> (([URL]) async -> [String])?)?
    /// References to the files dragged from the notebook's own list, or nil
    /// when the drag holds anything else.
    var includeDraggedFiles: (() -> [String]?)?
    var reportError: ((Error) -> Void)?
    var selectionChanged: ((String, NSRange, Bool) -> Void)?
    var insertLink: ((MarkdownEditingChange, String) -> Bool)?
    /// Writes references to files just added, at the range in the given
    /// text, or after the selection if the text moved on.
    var insertIncluded: (([String], NSRange, String) -> MarkdownIncludedInsertion?)?
    var revertIncluded: ((MarkdownIncludedInsertion) -> Bool)?
    fileprivate var linkInsertionViews: [MarkdownLinkInsertionView] = []
    var hasLinkCompletion = false
    /// The text and selection `hasLinkCompletion` was worked out for.
    var linkCompletionSource: (text: String, selection: NSRange)?
    let caretAnchor = MarkdownCaretAnchor()
    var completionCommand: ((String) -> Bool)?
    var revealSearchMatch: ((NSRange) -> Void)?
    /// Removes the mark a search result left on the matched text.
    var clearSearchMark: (() -> Void)?
    var searchLandingPosition: MarkdownEditorPosition?
    var capturePosition: (() -> MarkdownEditorPosition?)?
    /// The displayed editor revision paired with `capturePosition`.
    var capturePositionRevision: (() -> Data?)?
    var restorePosition: ((MarkdownEditorPosition) -> Void)?
    /// Calls back exactly once: when the selection is in place, or when a
    /// newer restore, search reveal, or edit takes over first.
    var restorePositionAndNotify: ((MarkdownEditorPosition, @escaping () -> Void) -> Void)?
    /// History's preview reports the text on screen as it scrolls.
    var visibleRangeChanged: ((NSRange) -> Void)?
    /// Floating controls cover the bottom of History's preview, which still
    /// scrolls under them; text there does not count as visible.
    var coveredBottomHeight: CGFloat = 0
    /// History's preview reports a tap on a removal ring, with the ring's
    /// area in the editor's own coordinates.
    var removalTapped: ((NoteHistoryChanges.Removal, CGRect) -> Void)?
    #if os(iOS)
    // Present editor controls in the document window, never the keyboard window.
    weak var editorPresentationView: UIView?
    var captureViewportInsets: (() -> UIEdgeInsets?)?
    var captureViewportOriginY: (() -> CGFloat?)?
    #endif
    // A link/history visit overrides the ordinary saved position for this
    // attachment, even if SwiftUI's restoration task runs after navigation.
    var hasExplicitVisitDestination = false

    private var isAttached = false
    fileprivate(set) var isValid = true
    private var pendingAttachmentAction: (@MainActor @Sendable () -> Void)?

    /// Whether Return and the arrows go to the completion list. Typing
    /// and caret moves reach the list a run loop turn later, so keys that
    /// arrive in one burst can find it still set up for an older state;
    /// they then act as plain keys rather than accept a stale suggestion.
    func hasLinkCompletion(for text: String, selection: NSRange) -> Bool {
        guard hasLinkCompletion, let source = linkCompletionSource else { return false }
        return source.selection == selection && source.text.literallyEquals(text)
    }

    func whenAttached(_ action: @escaping @MainActor @Sendable () -> Void) {
        guard isValid else { return }
        pendingAttachmentAction = action
        if isAttached { dispatchAttachmentAction() }
    }

    func didAttach() {
        guard isValid else { return }
        isAttached = true
        dispatchAttachmentAction()
    }

    func invalidate() {
        isValid = false
        pendingAttachmentAction = nil
    }

    private func dispatchAttachmentAction() {
        guard let action = pendingAttachmentAction else { return }
        pendingAttachmentAction = nil
        // Run after representable construction has completed.
        DispatchQueue.main.async { [weak self] in
            guard self?.isValid == true else { return }
            action()
        }
    }
}

extension MarkdownEditorNavigation {
    /// Shows embeds again after a file arrived, moved or was renamed.
    func refreshEmbeds() {
        for view in linkInsertionViews.compactMap(\.view) {
            let cache = view.markdownSyntaxCache
            guard let refresh = cache.presentationRefresh,
                  let storage = view.textStorage as NSTextStorage?,
                  !cache.embedBlocks.isEmpty ||
                    MarkdownEmbeds.hasMarker(in: cache.textSnapshot(in: storage))
            else { continue }
            refresh()
        }
    }
}

fileprivate struct MarkdownLinkInsertionView {
    weak var view: MarkdownTextView?
    let revision: () -> Data?
}

extension MarkdownEditorNavigation {
    /// Going Back can briefly attach both native editors to this navigation.
    /// Keep the live editors available so an outgoing view cannot replace
    /// the editor that receives a link or snippet.
    func addLinkInsertion(_ view: MarkdownTextView, revision: @escaping () -> Data?) {
        linkInsertionViews.removeAll { $0.view == nil || $0.view === view }
        linkInsertionViews.append(MarkdownLinkInsertionView(view: view, revision: revision))
        insertLink = { [weak self] change, expected in
            self?.editableInsertionView()?.insertNoteLink(change, expected: expected) == true
        }
        insertIncluded = { [weak self] parts, range, expected in
            self?.editableInsertionView()?.insertIncluded(parts, at: range, expected: expected)
        }
        revertIncluded = { [weak self] insertion in
            self?.editableInsertionView()?.revertIncluded(insertion) == true
        }
    }

    private func editableInsertionView(revision: Data? = nil) -> MarkdownTextView? {
        let views = linkInsertionViews.compactMap { attachment -> MarkdownTextView? in
            guard let view = attachment.view, view.markdownLinkNavigation === self,
                  view.window != nil, view.isEditable,
                  revision == nil || attachment.revision() == revision else { return nil }
            return view
        }
        return views.last(where: \.isEditingFocus) ?? views.last
    }

    func prepareSnippetInsertion(revision: Data?, selection: NSRange?) -> ((String) -> Bool)? {
        editableInsertionView(revision: revision)?.preparedSnippetInsertion(at: selection)
    }
}

extension MarkdownTextView {
    var isEditingFocus: Bool {
        #if os(macOS)
        window?.firstResponder === self
        #else
        isFirstResponder
        #endif
    }

    /// Capture before loading a snippet so an async result cannot edit a new
    /// note or a selection the user has moved in the meantime.
    func preparedSnippetInsertion(at restoredSelection: NSRange? = nil) -> ((String) -> Bool)? {
        #if os(macOS)
        guard isEditable, !hasMarkedText(),
              !markdownCellController.isActive else { return nil }
        let source = string
        let selection = selectedRange()
        #else
        guard isEditable, markedTextRange == nil,
              !markdownState.isApplyingCommand,
              !markdownCellController.isActive else { return nil }
        let source = text ?? ""
        let selection = selectedRange
        #endif
        let insertion = source.clampedSelection(restoredSelection ?? selection)
        let navigation = markdownLinkNavigation
        let hadNavigation = navigation != nil
        return { [weak self, weak navigation] snippet in
            guard let self, (!hadNavigation || navigation != nil),
                  self.markdownLinkNavigation === navigation,
                  navigation?.isValid != false,
                  !self.markdownCellController.isActive else { return false }
            #if os(macOS)
            guard self.string.utf8.elementsEqual(source.utf8),
                  self.selectedRange() == selection else { return false }
            #else
            guard (self.text ?? "").utf8.elementsEqual(source.utf8),
                  self.selectedRange == selection,
                  !self.markdownState.isApplyingCommand else { return false }
            #endif
            let change = MarkdownEditingChange(
                range: insertion, replacement: snippet,
                selection: NSRange(
                    location: insertion.location
                        + MarkdownEditingRules.firstBlankOffset(in: snippet),
                    length: 0
                )
            )
            return self.insertNoteLink(change, expected: source)
        }
    }
}

/// A device-local editing selection and reading position in UTF-16 offsets.
struct MarkdownEditorPosition: Codable, Equatable, Sendable {
    let selection: NSRange
    let scrollAnchor: Int
    let scrollAnchorOffset: Double

    init(
        selection: NSRange,
        scrollAnchor: Int,
        scrollAnchorOffset: Double
    ) {
        self.selection = selection
        self.scrollAnchor = scrollAnchor
        self.scrollAnchorOffset = scrollAnchorOffset
    }
}

/// Acknowledges text already committed to the backing model by `commitEdit`.
/// The revision identifies that exact model state; it must change when the
/// model text changes. The editor does not write this text through its binding.
struct MarkdownEditorCommit {
    let text: String
    let revision: Data

    init(text: String, revision: Data) {
        self.text = text
        self.revision = revision
    }
}

private enum MarkdownEditorDestinationHighlight {
    static func textRange(
        for range: NSRange,
        in layoutManager: NSTextLayoutManager
    ) -> NSTextRange? {
        guard let contentManager = layoutManager.textContentManager,
              let start = contentManager.location(
                contentManager.documentRange.location,
                offsetBy: range.location
              ), let end = contentManager.location(
                start, offsetBy: range.length
              ) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    static func nsRange(
        for range: NSTextRange,
        in layoutManager: NSTextLayoutManager
    ) -> NSRange? {
        guard let contentManager = layoutManager.textContentManager else {
            return nil
        }
        let documentStart = contentManager.documentRange.location
        let location = contentManager.offset(
            from: documentStart, to: range.location
        )
        let end = contentManager.offset(
            from: documentStart, to: range.endLocation
        )
        return NSRange(location: location, length: max(0, end - location))
    }

    static func invalidate(
        _ range: NSRange,
        in textView: MarkdownTextView?
    ) {
        guard range.length > 0, let textView,
              let layoutManager = textView.textLayoutManager,
              let textRange = textRange(for: range, in: layoutManager)
        else { return }
        MarkdownPresentation.invalidateRenderingAttributes(
            for: textRange, in: layoutManager, syntaxCache: textView.markdownSyntaxCache
        )
    }
}

private enum MarkdownEditorSelection {
    static func map(
        _ selection: NSRange,
        from oldText: String,
        to newText: String
    ) -> NSRange {
        let oldLength = (oldText as NSString).length
        let newLength = (newText as NSString).length
        let span = changedSpan(from: oldText, to: newText)
        let start = min(max(0, selection.location), oldLength)
        let rawEnd = selection.location.addingReportingOverflow(selection.length)
        let oldEnd = rawEnd.overflow
            ? oldLength
            : min(max(start, rawEnd.partialValue), oldLength)

        let mappedStart = mapOffset(
            start,
            oldRange: span.old,
            newRange: span.new
        )
        let mappedEnd = mapOffset(
            oldEnd,
            oldRange: span.old,
            newRange: span.new
        )
        let result = NSRange(
            location: min(mappedStart, newLength),
            length: max(0, min(mappedEnd, newLength) - mappedStart)
        )
        return newText.clampedSelection(result)
    }

    private static func changedSpan(
        from oldText: String,
        to newText: String
    ) -> (old: NSRange, new: NSRange) {
        let old = oldText as NSString
        let new = newText as NSString
        var prefix = 0
        while prefix < old.length, prefix < new.length,
              old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        prefix = scalarBoundary(at: prefix, in: old)
        prefix = min(prefix, scalarBoundary(at: prefix, in: new))

        var suffix = 0
        while suffix < old.length - prefix,
              suffix < new.length - prefix,
              old.character(at: old.length - suffix - 1)
                == new.character(at: new.length - suffix - 1) {
            suffix += 1
        }

        let oldEnd = scalarBoundary(at: old.length - suffix, in: old)
        let newEnd = scalarBoundary(at: new.length - suffix, in: new)
        return (
            NSRange(location: prefix, length: oldEnd - prefix),
            NSRange(location: prefix, length: newEnd - prefix)
        )
    }

    private static func scalarBoundary(
        at offset: Int,
        in text: NSString
    ) -> Int {
        guard offset > 0, offset < text.length else { return offset }
        let previous = text.character(at: offset - 1)
        let next = text.character(at: offset)
        let splitsSurrogatePair = (0xD800...0xDBFF).contains(previous)
            && (0xDC00...0xDFFF).contains(next)
        return splitsSurrogatePair ? offset - 1 : offset
    }

    private static func mapOffset(
        _ offset: Int,
        oldRange: NSRange,
        newRange: NSRange
    ) -> Int {
        let oldEnd = NSMaxRange(oldRange)
        let newEnd = NSMaxRange(newRange)
        if oldRange.length == 0 {
            return offset < oldRange.location
                ? offset
                : offset + newRange.length
        }
        if offset <= oldRange.location { return offset }
        if offset >= oldEnd { return newEnd + offset - oldEnd }
        return newEnd
    }
}

#if os(macOS)
import AppKit

final class MarkdownEditorScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let textView = documentView as? MarkdownTextView else { return }
        textView.updateScrollPastEndPadding(
            viewportHeight: contentView.bounds.height
        )
        textView.layoutMarkdownTitle()
        textView.updateMarkdownTableScrollOverlays()
        textView.updateMarkdownEmbedOverlays()
        textView.markdownDidLayout?()
    }
}

final class MarkdownTextView: NSTextView {
    let markdownSyntaxCache = MarkdownSyntaxCache()
    var markdownDidBeginEditing: (() -> Void)?
    var markdownDidEndEditing: (() -> Void)?
    var markdownDidToggleTask: (() -> Void)?
    var markdownDidLayout: (() -> Void)?
    /// History's preview marks the lines this version changed.
    var markdownHistoryChanges = NoteHistoryChanges.none {
        didSet {
            guard markdownHistoryChanges != oldValue,
                  let layoutManager = textLayoutManager else { return }
            // Marks widen each fragment's drawing surface, not only its pixels.
            layoutManager.invalidateLayout(for: layoutManager.documentRange)
            redrawMarkdownDecorations()
        }
    }
    fileprivate var markdownLayoutDelegate: MarkdownLayoutManagerDelegate?
    fileprivate var markdownViewportDelegate: MarkdownViewportLayoutDelegate?
    /// Reading Mode: Live Preview keeps every line rendered, even the
    /// one holding the selection.
    var markdownIsReading = false
    /// Whether this note shows time calculator results.
    var markdownTimeCalculator = false {
        didSet {
            guard markdownTimeCalculator != oldValue else { return }
            markdownSyntaxCache.legacyTimeSums = markdownTimeCalculator
            MarkdownTimeCalculator.update(self)
        }
    }
    var markdownTimeSums: [MarkdownTimeSum] = []
    private let markdownTopInset: CGFloat = 20
    private var markdownTitleHeight: CGFloat = 0
    private var markdownTitleHost: NSHostingView<AnyView>?
    private var markdownTitle: AnyView?
    private var markdownTitleWidth: CGFloat = 0
    /// The editor sets this to center its text; until then the insets
    /// stay as configured.
    var markdownMaxTextWidth: CGFloat? {
        didSet {
            let wasManaged = managesHorizontalInset
            managesHorizontalInset = true
            guard markdownMaxTextWidth != oldValue || !wasManaged else { return }
            updateHorizontalInset(width: frame.width)
            layoutMarkdownTitle()
        }
    }
    private var managesHorizontalInset = false
    private var isApplyingHorizontalInset = false
    private var isDragSelecting = false
    private var heldWheels: [NSEvent] = []

    private var markdownTitleExtent: CGFloat {
        markdownTitleHost == nil ? 0 : markdownTitleHeight + 12
    }

    private var markdownMargin: CGFloat {
        textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
    }

    private func updateHorizontalInset(width: CGFloat) {
        guard managesHorizontalInset else { return }
        let inset = EditorTextMargin.horizontal(
            width: width, maxTextWidth: markdownMaxTextWidth, isCompact: false
        ) - (textContainer?.lineFragmentPadding ?? 0)
        guard textContainerInset.width != inset else { return }
        // AppKit answers an inset change with a nested resize to the old
        // frame size, which must not recompute the inset from that width.
        isApplyingHorizontalInset = true
        defer { isApplyingHorizontalInset = false }
        textContainerInset.width = inset
        // A setting change keeps the frame, so resize the text right away.
        if let container = textContainer, container.widthTracksTextView {
            container.size.width = max(0, width - 2 * textContainerInset.width)
        }
    }

    func updateMarkdownTitle(_ title: AnyView?, height: CGFloat) {
        markdownTitle = title
        if let title {
            if let markdownTitleHost {
                markdownTitleHost.rootView = AnyView(
                    title.frame(width: max(0, bounds.width - 2 * markdownMargin))
                )
            } else {
                let host = NSHostingView(rootView: AnyView(
                    title.frame(width: max(0, bounds.width - 2 * markdownMargin))
                ))
                addSubview(host)
                markdownTitleHost = host
            }
        } else {
            markdownTitleHost?.removeFromSuperview()
            markdownTitleHost = nil
        }
        markdownTitleWidth = max(0, bounds.width - 2 * markdownMargin)
        markdownTitleHeight = max(0, height)
        layoutMarkdownTitle()
        updateScrollPastEndPadding(
            viewportHeight: enclosingScrollView?.contentView.bounds.height ?? 0
        )
    }

    func layoutMarkdownTitle() {
        guard let markdownTitleHost, let markdownTitle else { return }
        let width = max(0, bounds.width - 2 * markdownMargin)
        if abs(markdownTitleWidth - width) > 0.5 {
            markdownTitleWidth = width
            markdownTitleHost.rootView = AnyView(
                markdownTitle.frame(width: width)
            )
        }
        markdownTitleHost.frame = NSRect(
            x: markdownMargin, y: markdownTopInset,
            width: width, height: markdownTitleHeight
        )
        guard width > 0 else { return }
        let measured = markdownTitleHost.fittingSize.height
        if measured.isFinite, measured > 0,
           abs(markdownTitleHeight - measured) > 0.5 {
            markdownTitleHeight = measured
            markdownTitleHost.frame.size.height = measured
            updateScrollPastEndPadding(
                viewportHeight: enclosingScrollView?.contentView.bounds.height ?? 0
            )
        }
    }

    override var textContainerOrigin: NSPoint {
        // NSTextView sizes with symmetric insets. Keep the text at its normal
        // top position so the additional sizing space stays below the note.
        var origin = super.textContainerOrigin
        origin.y = markdownTopInset + markdownTitleExtent
        return origin
    }

    func updateScrollPastEndPadding(viewportHeight: CGFloat) {
        let bottom = MarkdownEditorScrollPadding.bottom(
            for: viewportHeight
        )
        let verticalInset = max(markdownTopInset, bottom / 2)
            + markdownTitleExtent / 2
        guard textContainerInset.height != verticalInset else { return }
        let heightChange = 2 * (verticalInset - textContainerInset.height)
        textContainerInset.height = verticalInset
        // An inset change alone does not immediately resize a TextKit 2 view.
        setFrameSize(NSSize(
            width: frame.width,
            height: max(0, frame.height + heightChange)
        ))
    }

    override func setFrameSize(_ newSize: NSSize) {
        if !isApplyingHorizontalInset {
            updateHorizontalInset(width: newSize.width)
        }
        super.setFrameSize(newSize)
        if let container = textContainer {
            markdownSyntaxCache.refreshTablesAfterResize(
                width: container.size.width - 2 * container.lineFragmentPadding
            )
        }
    }

    override func becomeFirstResponder() -> Bool {
        if !markdownCellController.forwarding,
           undoManager?.isUndoing != true, undoManager?.isRedoing != true {
            markdownCellController.end()
        }
        let accepted = super.becomeFirstResponder()
        if accepted { markdownDidBeginEditing?() }
        return accepted
    }

    private var reportedWindowAttachment = false

    var markdownDidAttachToWindow: (() -> Void)? {
        didSet { reportWindowAttachmentIfNeeded() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportWindowAttachmentIfNeeded()
    }

    private func reportWindowAttachmentIfNeeded() {
        guard window != nil, !reportedWindowAttachment,
              let markdownDidAttachToWindow else { return }
        reportedWindowAttachment = true
        markdownDidAttachToWindow()
    }

    var markdownLinkNavigation: MarkdownEditorNavigation? {
        didSet {
            oldValue?.linkActivationChanged = nil
            markdownLinkNavigation?.linkActivationChanged = { [weak self] in
                self?.refreshNoteLinkCursorRegions()
                if let self { self.window?.invalidateCursorRects(for: self) }
            }
            refreshNoteLinkCursorRegions()
            window?.invalidateCursorRects(for: self)
            // The first presentation runs before the editor has a
            // navigation, so it couldn't show embeds yet.
            if markdownLinkNavigation !== oldValue { markdownSyntaxCache.presentationRefresh?() }
        }
    }

    private var noteLinkTrackingArea: NSTrackingArea?
    private var renderedLinkCursorRects: [NSRect] = []
    private var sourceLinkCursorRects: [NSRect] = []
    private var noteLinks: [NotebookLinkOccurrence] {
        guard let textStorage else { return [] }
        return markdownSyntaxCache.noteLinks(in: textStorage)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let noteLinkTrackingArea { removeTrackingArea(noteLinkTrackingArea) }
        let area = NSTrackingArea(rect: .zero,
            options: [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        noteLinkTrackingArea = area
        refreshNoteLinkCursorRegions()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        refreshNoteLinkCursorRegions()
    }

    private func refreshNoteLinkCursorRegions() {
        renderedLinkCursorRects = noteLinkCursorRects(modifiers: [])
        sourceLinkCursorRects = noteLinkCursorRects(modifiers: .command)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !updatePointer(at: convert(event.locationInWindow, from: nil),
            modifiers: event.modifierFlags) {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updatePointer(at: convert(event.locationInWindow, from: nil),
            modifiers: event.modifierFlags)
    }

    @discardableResult
    private func updatePointer(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
        // Title buttons and table overlays own their own native pointer.
        guard visibleRect.contains(point),
              hitTest(convert(point, to: superview)) === self else { return false }
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        let rects = flags.isEmpty ? renderedLinkCursorRects
            : (flags == .command ? sourceLinkCursorRects : [])
        if !hasMarkedText(),
           MarkdownPresentation.taskCheckbox(at: point, in: self) != nil
            || (markdownLinkNavigation?.openLink != nil
                && rects.contains(where: { $0.contains(point) })) {
            NSCursor.pointingHand.set()
        } else { NSCursor.iBeam.set() }
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        window?.invalidateCursorRects(for: self)
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            updatePointer(at: point, modifiers: event.modifierFlags)
        }
    }

    func noteLinkCursorRects(modifiers: NSEvent.ModifierFlags) -> [NSRect] {
        guard markdownLinkNavigation?.openLink != nil, !hasMarkedText(),
              let manager = textLayoutManager,
              let content = manager.textContentManager else { return [] }
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty || flags == .command else { return [] }
        let source = string as NSString
        let snapshot = MarkdownLivePreview.snapshot(for: self)
        var rects: [NSRect] = []
        if markdownLinkNavigation?.openURL != nil {
            for link in markdownSyntaxCache.textRuleDecorations.links where flags == .command
                || MarkdownLivePreview.conceals(link.range, in: source, snapshot: snapshot) {
                guard NSMaxRange(link.range) <= source.length else { continue }
                for frame in MarkdownPresentation.textSegmentFrames(
                    for: link.range, layoutManager: manager, contentManager: content
                ) {
                    let rect = frame.offsetBy(dx: textContainerOrigin.x,
                        dy: textContainerOrigin.y).intersection(visibleRect)
                    if !rect.isNull, rect.width > 1, rect.height > 0 { rects.append(rect) }
                }
            }
        }
        for link in noteLinks where !link.isEmbed {
            guard flags == .command || MarkdownLivePreview.conceals(
                link.range, in: source, snapshot: snapshot
            ) else { continue }
            // The pointer belongs to the visible label, including each wrapped
            // line. Hidden destinations and trailing blank space stay editable.
            let range: NSRange
            if flags == .command { range = link.openingRange }
            else if link.form == .definition { range = link.destinationRange }
            else if link.kind == .markdown {
                range = NSRange(location: link.range.location + 1,
                    length: (link.label ?? "").utf16.count)
            } else if link.label != nil {
                let start = NSMaxRange(link.destinationRange) + 1
                range = NSRange(location: start, length: NSMaxRange(link.range) - 2 - start)
            } else { range = link.destinationRange }
            for frame in MarkdownPresentation.textSegmentFrames(
                for: range, layoutManager: manager, contentManager: content
            ) {
                let rect = frame.offsetBy(dx: textContainerOrigin.x,
                    dy: textContainerOrigin.y).intersection(visibleRect)
                if !rect.isNull, rect.width > 1, rect.height > 0 { rects.append(rect) }
            }
        }
        return rects
    }

    func insertNoteLink(_ change: MarkdownEditingChange, expected: String) -> Bool {
        guard isEditable, !hasMarkedText(), string.literallyEquals(expected),
              NSMaxRange(change.range) <= (string as NSString).length else { return false }
        window?.makeFirstResponder(self)
        breakUndoCoalescing()
        insertText(change.replacement, replacementRange: change.range)
        breakUndoCoalescing()
        let updated = (expected as NSString).replacingCharacters(
            in: change.range, with: change.replacement)
        if string == updated { setSelectedRange(updated.clampedSelection(change.selection)) }
        return true
    }

    /// Files and images become attachments next to the note. Paste and
    /// Match Style keeps pasting text.
    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        // A paste of several items (say, a URL and a photo) stays whole.
        if selectedRange().length > 0, pasteboard.pasteboardItems?.count == 1,
           let pasted = pasteboard.string(forType: .URL)
            ?? pasteboard.string(forType: .string),
           linkSelection(pasted: pasted) { return }
        if let sources = MarkdownFileTransfer.sources(on: pasteboard),
           includeFiles({ try MarkdownFileTransfer.write(sources) }, at: selectedRange()) {
            return
        }
        super.paste(sender)
    }

    /// Finder offers a copied file's name as text, but the text view would
    /// look for the file instead and insert nothing.
    override func pasteAsPlainText(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        guard pasteboard.canReadObject(forClasses: [NSURL.self],
                                       options: [.urlReadingFileURLsOnly: true]),
              let text = pasteboard.string(forType: .string) else {
            return super.pasteAsPlainText(sender)
        }
        insertText(text, replacementRange: selectedRange())
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        let extra: [NSPasteboard.PasteboardType] = [.fileURL] + MarkdownFileTransfer.imageTypes
            + (MarkdownEditor.notebookItemType.map { [NSPasteboard.PasteboardType($0)] } ?? [])
        types.append(contentsOf: extra.filter { !types.contains($0) })
        return types
    }

    override func dragOperation(
        for dragInfo: any NSDraggingInfo, type: NSPasteboard.PasteboardType
    ) -> NSDragOperation {
        if draggedNotebookFiles(dragInfo) != nil { return .copy }
        if dragInfo.draggingSource == nil, markdownLinkNavigation?.prepareFileInclusion != nil,
           MarkdownFileTransfer.sources(on: dragInfo.draggingPasteboard) != nil {
            return .copy
        }
        return super.dragOperation(for: dragInfo, type: type)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let location = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        let range = NSRange(location: location, length: 0)
        if let references = draggedNotebookFiles(sender) {
            insertIncluded(references, at: range, expected: string)
            return true
        }
        if sender.draggingSource == nil,
           let sources = MarkdownFileTransfer.sources(on: sender.draggingPasteboard),
           includeFiles({ try MarkdownFileTransfer.write(sources) }, at: range) {
            return true
        }
        return super.performDragOperation(sender)
    }

    private func draggedNotebookFiles(_ info: any NSDraggingInfo) -> [String]? {
        guard isEditable, info.draggingSource != nil,
              let type = MarkdownEditor.notebookItemType,
              info.draggingPasteboard.types?.contains(NSPasteboard.PasteboardType(type)) == true
        else { return nil }
        return markdownLinkNavigation?.includeDraggedFiles?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        let offset = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        if let link = noteLinks.first(where: {
            !$0.isEmbed && NSLocationInRange(offset, $0.range)
        }) {
            let item = NSMenuItem(title: String(localized: "Open Linked Note"),
                action: #selector(openMarkdownLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = link
            menu?.insertItem(item, at: 0)
        } else if markdownLinkNavigation?.openURL != nil,
                  let link = MarkdownTextRulePresentation.link(
                      at: offset, in: self, includingEdited: true),
                  let url = URL(string: link.url) {
            let item = NSMenuItem(
                title: link.label.map { String(localized: "Open \($0)") }
                    ?? String(localized: "Open Link"),
                action: #selector(openRuleLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            menu?.insertItem(item, at: 0)
        }
        return menu
    }

    @objc private func openRuleLink(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL {
            markdownLinkNavigation?.openURL?(url)
        }
    }

    @objc private func openMarkdownLink(_ sender: NSMenuItem) {
        if let link = sender.representedObject as? NotebookLinkOccurrence {
            markdownLinkNavigation?.openLink?(link)
        }
    }

    @discardableResult
    func performMarkdownCommand(_ command: MarkdownEditingCommand,
                                tableColumn: Int? = nil) -> Bool {
        if markdownCellController.isActive, !markdownCellController.forwarding {
            return markdownCellController.perform(command)
        }
        guard isEditable, !hasMarkedText() else { return false }
        if command == .link, let request = markdownLinkNavigation?.requestLink {
            request(string, selectedRange())
            return true
        }
        if command == .includeFile, let request = markdownLinkNavigation?.requestFile {
            request(string, selectedRange())
            return true
        }
        let syntaxResult = command == .toggleTask || command.headingLevel != nil
            ? markdownSyntaxCache.result(for: string) : nil
        guard let change = MarkdownEditingRules.change(
            for: command, text: string, selection: selectedRange(),
            syntaxResult: syntaxResult, tableColumn: tableColumn
        ) else { return false }
        applyMarkdownChange(change)
        return true
    }

    private func applyMarkdownChange(_ change: MarkdownEditingChange) {
        let expected = (string as NSString).replacingCharacters(
            in: change.range, with: change.replacement
        )
        window?.makeFirstResponder(self)
        if string.utf8.elementsEqual(expected.utf8) {
            setSelectedRange(expected.clampedSelection(change.selection))
            return
        }
        breakUndoCoalescing()
        super.insertText(change.replacement, replacementRange: change.range)
        breakUndoCoalescing()
        // A synchronous commit may merge remote text and remap the selection.
        if string.utf8.elementsEqual(expected.utf8) {
            setSelectedRange(expected.clampedSelection(change.selection))
            scrollRangeToVisible(selectedRange())
        }
    }

    /// Wraps the selection as a link when the user pastes a URL over it or
    /// types `[`. Returns false to leave the input to the text view.
    private func linkSelection(pasted: String?) -> Bool {
        let selection = selectedRange()
        guard isEditable, !hasMarkedText(), selection.length > 0,
              selectedRanges.count == 1,
              !markdownCellController.isActive else { return false }
        let syntaxResult = markdownSyntaxCache.result(for: string)
        let change = if let pasted {
            MarkdownEditingRules.pastedLinkChange(
                text: string, selection: selection, pasted: pasted,
                syntaxResult: syntaxResult)
        } else {
            MarkdownEditingRules.bracketChange(
                text: string, selection: selection, syntaxResult: syntaxResult)
        }
        guard let change else { return false }
        applyMarkdownChange(change)
        return true
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let typed = (insertString as? String)
            ?? (insertString as? NSAttributedString)?.string
        if typed == "[", replacementRange.location == NSNotFound
            || replacementRange == selectedRange(),
           linkSelection(pasted: nil) { return }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    func toggleMarkdownTask(at location: Int) {
        guard isEditable, !hasMarkedText() else { return }
        let syntaxResult = markdownSyntaxCache.result(for: string)
        guard let change = MarkdownEditingRules.toggleTask(
            text: string, at: location, syntaxResult: syntaxResult
        ) else { return }
        let selection = selectedRange()
        // A checkbox is a button, not a caret placement: insertText would
        // scroll to the caret, wherever it is.
        breakUndoCoalescing()
        guard shouldChangeText(in: change.range,
                               replacementString: change.replacement) else { return }
        textStorage?.replaceCharacters(in: change.range, with: change.replacement)
        didChangeText()
        breakUndoCoalescing()
        setSelectedRange(string.clampedSelection(selection))
        markdownDidToggleTask?()
    }

    override func mouseDown(with event: NSEvent) {
        markdownCellController.end()
        let point = convert(event.locationInWindow, from: nil)
        if let ring = historyRemoval(at: point),
           let tapped = markdownLinkNavigation?.removalTapped,
           let scrollView = enclosingScrollView {
            let size = MarkdownHistoryMarks.ringHitSize
            let origin = textContainerOrigin
            var rect = convert(CGRect(
                x: ring.center.x + origin.x - size / 2,
                y: ring.center.y + origin.y - size / 2,
                width: size, height: size
            ), to: scrollView)
            if !scrollView.isFlipped {
                rect.origin.y = scrollView.bounds.height - rect.maxY
            }
            tapped(ring.removal, rect)
            return
        }
        if let checkbox = MarkdownPresentation.taskCheckbox(at: point, in: self) {
            toggleMarkdownTask(at: checkbox.range.location)
            return
        }
        if event.clickCount == 1,
           let open = markdownLinkNavigation?.openLink,
           let link = noteLink(at: point, modifiers: event.modifierFlags) {
            open(link)
            return
        }
        if event.clickCount == 1,
           let open = markdownLinkNavigation?.openURL,
           let link = ruleLink(at: point, modifiers: event.modifierFlags),
           let url = URL(string: link.url) {
            open(url)
            return
        }
        scrollingSelectionWithWheel(clickCount: event.clickCount) {
            super.mouseDown(with: event)
        }
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        if stillSelecting { isDragSelecting = true }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
    }

    // AppKit's selection drag reads only mouse events, so wheel input waits
    // until the button is released. Each time that loop goes idle, scroll
    // for the waiting wheel events and send a drag at the pointer, so the
    // selection reaches the text that scrolled under it.
    private func scrollingSelectionWithWheel(clickCount: Int, _ track: () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scrollSelectionForWheel() }
        }
        CFRunLoopAddObserver(CFRunLoopGetCurrent(), observer, .commonModes)
        // A single click reports its selection right away, but a held
        // double or triple click waits for the pointer to move.
        isDragSelecting = clickCount > 1
        defer {
            CFRunLoopObserverInvalidate(observer)
            isDragSelecting = false
            // Hand back the input this drag didn't use, in its order and
            // ahead of anything newer.
            for wheel in heldWheels.reversed() {
                NSApp.postEvent(wheel, atStart: true)
            }
            heldWheels = []
        }
        track()
    }

    private func scrollSelectionForWheel() {
        // A drag of already selected text starts a drag session instead.
        guard isDragSelecting, let window,
              let scrollView = enclosingScrollView else { return }
        let clipView = scrollView.contentView
        var pointer: NSPoint?
        // Take only vertical input over this editor. Sideways or Shift
        // input, which scrolls wide tables, and input over other views wait
        // for the button's release.
        while let wheel = NSApp.nextEvent(
            matching: .scrollWheel, until: .distantPast,
            inMode: .eventTracking, dequeue: true
        ) {
            let location = wheel.window === window ? wheel.locationInWindow
                : wheel.window == nil
                ? window.convertPoint(fromScreen: wheel.locationInWindow) : nil
            guard let location,
                  scrollView.bounds.contains(scrollView.convert(location, from: nil)),
                  !wheel.modifierFlags.contains(.shift),
                  wheel.scrollingDeltaY != 0
                      ? abs(wheel.scrollingDeltaY) >= abs(wheel.scrollingDeltaX)
                      : wheel.scrollingDeltaX == 0
            else {
                heldWheels.append(wheel)
                continue
            }
            var bounds = clipView.bounds
            bounds.origin.y -= wheel.hasPreciseScrollingDeltas
                ? wheel.scrollingDeltaY
                : wheel.scrollingDeltaY * scrollView.verticalLineScroll
            clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
            pointer = location
        }
        guard let pointer else { return }
        scrollView.reflectScrolledClipView(clipView)
        guard let drag = NSEvent.mouseEvent(
            with: .leftMouseDragged, location: pointer,
            modifierFlags: NSEvent.modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ) else { return }
        window.postEvent(drag, atStart: true)
    }

    // Test the displayed glyph, not merely the nearest insertion position:
    // clicking blank space after a link should still place the caret.
    func noteLink(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> NotebookLinkOccurrence? {
        guard !hasMarkedText(), let window else { return nil }
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty || flags == .command else { return nil }
        let snapshot = MarkdownLivePreview.snapshot(for: self)
        let source = string as NSString
        let offset = characterIndexForInsertion(at: point)
        let links = noteLinks
        for candidate in [offset, offset - 1] where candidate >= 0 && candidate < source.length {
            let character = source.rangeOfComposedCharacterSequence(at: candidate)
            let screenRect = firstRect(forCharacterRange: character, actualRange: nil)
            let rect = convert(window.convertFromScreen(screenRect), from: nil)
            guard rect.width > 1, rect.contains(point),
                  let link = links.first(where: {
                      !$0.isEmbed && NSLocationInRange(candidate, $0.openingRange)
                  }) else { continue }
            if flags == .command || MarkdownLivePreview.conceals(
                link.range, in: source, snapshot: snapshot
            ) { return link }
        }
        return nil
    }

    /// A link a text rule shows under the point. Like note links, it opens
    /// with a click outside the edited paragraph, or a Command-click.
    func ruleLink(at point: NSPoint, modifiers: NSEvent.ModifierFlags)
        -> MarkdownTextRuleDecorations.Link? {
        guard !hasMarkedText(), let window else { return nil }
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty || flags == .command else { return nil }
        let source = string as NSString
        let offset = characterIndexForInsertion(at: point)
        for candidate in [offset, offset - 1] where candidate >= 0 && candidate < source.length {
            let character = source.rangeOfComposedCharacterSequence(at: candidate)
            let screenRect = firstRect(forCharacterRange: character, actualRange: nil)
            let rect = convert(window.convertFromScreen(screenRect), from: nil)
            guard rect.width > 1, rect.contains(point),
                  let link = MarkdownTextRulePresentation.link(
                      at: candidate, in: self, includingEdited: flags == .command)
            else { continue }
            return link
        }
        return nil
    }

    /// Whether the completion list was worked out for what the editor
    /// holds now. The cached snapshot is the one the list got, so while
    /// nothing changed the comparison doesn't read the whole note.
    private var hasCurrentLinkCompletion: Bool {
        guard let navigation = markdownLinkNavigation, navigation.hasLinkCompletion,
              !hasMarkedText(), let textStorage else { return false }
        let text = MarkdownPresentation.syntaxCache(for: self).textSnapshot(in: textStorage)
        return navigation.hasLinkCompletion(for: text, selection: selectedRange())
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let command: String?
        switch event.keyCode {
        case 124, 125: command = "next"
        case 123, 126: command = "previous"
        case 36: command = "accept"
        case 53: command = "dismiss"
        default: command = nil
        }
        if let command, flags.isEmpty, hasCurrentLinkCompletion,
           markdownLinkNavigation?.completionCommand?(command) == true { return }
        super.keyDown(with: event)
    }

    override func deleteBackward(_ sender: Any?) {
        if !revealCollapsedLine(deletingBackward: true) { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        if !revealCollapsedLine(deletingBackward: false) { super.deleteForward(sender) }
    }

    private func revealCollapsedLine(deletingBackward: Bool) -> Bool {
        guard let storage = textStorage,
              let caret = MarkdownLivePreview.caretRevealingCollapsedLine(
                  deletingBackward: deletingBackward, selection: selectedRange(),
                  in: string as NSString,
                  collapsedLines: collapsedQuoteLines(in: storage)
              ) else { return false }
        setSelectedRange(NSRange(location: caret, length: 0))
        return true
    }

    override func insertNewline(_ sender: Any?) {
        if hasCurrentLinkCompletion,
           markdownLinkNavigation?.completionCommand?("accept") == true { return }
        if !performMarkdownCommand(.continueLine) { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) {
        if performMarkdownCommand(.tableNextCell) { return }
        if !performMarkdownCommand(.indent) { super.insertTab(sender) }
    }

    override func insertBacktab(_ sender: Any?) {
        if performMarkdownCommand(.tablePreviousCell) { return }
        if !performMarkdownCommand(.outdent) { super.insertBacktab(sender) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let command: MarkdownEditingCommand?
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("b", .command): command = .bold
        case ("i", .command): command = .italic
        case ("k", .command): command = .link
        case ("h", [.command, .shift]): command = .heading
        case ("c", [.command, .shift]): command = .inlineCode
        case ("t", [.command, .shift]): command = .toggleTask
        case ("x", [.command, .shift]): command = .strikethrough
        case ("e", [.command, .shift]): command = .highlight
        default: command = nil
        }
        if let command, performMarkdownCommand(command) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        if let markdownTitleHost, !children.contains(where: {
            ($0 as AnyObject) === markdownTitleHost
        }) {
            children.append(markdownTitleHost)
        }
        for overlay in markdownTableScrollOverlays where !children.contains(where: {
            ($0 as AnyObject) === overlay
        }) {
            children.append(overlay)
        }
        return children
    }

    func historyRemoval(at point: CGPoint) -> MarkdownHistoryMarks.Ring? {
        guard let layoutManager = textLayoutManager else { return nil }
        let origin = textContainerOrigin
        return MarkdownHistoryMarks.ring(
            at: CGPoint(x: point.x - origin.x, y: point.y - origin.y),
            changes: markdownHistoryChanges,
            layoutManager: layoutManager,
            textLength: textStorage?.length ?? 0
        )
    }
}

struct MarkdownEditor: NSViewRepresentable {
    /// The type of an item dragged from the notebook's own list.
    @MainActor static var notebookItemType: String?
    @Binding var text: String
    var isReadOnly = false
    /// Reading Mode: the open note, locked against edits. Unlike
    /// `isReadOnly`, it stays the live editor and can unlock in place.
    var isReading = false
    private var allowsEditing: Bool { !isReadOnly && !isReading }
    var editRevision: Data?
    var commitEdit: ((String, Data) throws -> MarkdownEditorCommit)?
    var commitNativeEdit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)?

    private var revisionedCommit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)? {
        if let commitNativeEdit { return commitNativeEdit }
        guard let commitEdit else { return nil }
        return { text, revision, _ in try commitEdit(text, revision) }
    }
    var onEditError: ((Error) -> Void)?
    var navigation: MarkdownEditorNavigation?
    var onBeginEditing: () -> Void
    var onEndEditing: () -> Void
    var onToggleTask: () -> Void
    var title: AnyView?
    var titleHeight: CGFloat
    var focusRequest: Int
    var fontSize: Double
    var fontFamily: EditorFontFamily
    var mode: MarkdownEditorMode
    var palette: MehPalette
    /// Lowercased names of every note, so links to a missing note can look
    /// different. Nil leaves all links alike.
    var knownLinkNames: Set<String>?
    var historyChanges: NoteHistoryChanges
    var timeCalculator: Bool
    /// Text rules to run in Live Preview, a Labs experiment.
    var textRules: [MarkdownTextRuleConfiguration]
    var noteTitle: String
    /// The latest problem of each rule, for a page that explains it.
    var onTextRuleProblems: (([UUID: MarkdownTextRuleError]) -> Void)?
    /// Off for small sample boxes, where formatting buttons only take room.
    var showsFormattingBar: Bool
    @AppStorage(EditorLineWidth.key, store: NotebookEditorPreferences.store)
    private var lineWidth = EditorLineWidth.standard

    private var maxTextWidth: CGFloat? {
        lineWidth.maxTextWidth(fontSize: fontSize, fontFamily: fontFamily)
    }

    init(
        text: Binding<String>,
        isReadOnly: Bool = false,
        isReading: Bool = false,
        editRevision: Data? = nil,
        commitEdit: ((String, Data) throws -> MarkdownEditorCommit)? = nil,
        commitNativeEdit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)? = nil,
        onEditError: ((Error) -> Void)? = nil,
        navigation: MarkdownEditorNavigation? = nil,
        onBeginEditing: @escaping () -> Void = {},
        onEndEditing: @escaping () -> Void = {},
        onToggleTask: @escaping () -> Void = {},
        title: AnyView? = nil,
        titleHeight: CGFloat = 0,
        focusRequest: Int = 0,
        fontSize: Double = 17,
        fontFamily: EditorFontFamily = .system,
        mode: MarkdownEditorMode = .source,
        palette: MehPalette = MehStyle.palette,
        knownLinkNames: Set<String>? = nil,
        historyChanges: NoteHistoryChanges = .none,
        timeCalculator: Bool = false,
        textRules: [MarkdownTextRuleConfiguration] = [],
        noteTitle: String = "",
        onTextRuleProblems: (([UUID: MarkdownTextRuleError]) -> Void)? = nil,
        showsFormattingBar: Bool = true
    ) {
        _text = text
        self.isReadOnly = isReadOnly
        self.isReading = isReading
        self.editRevision = editRevision
        self.commitEdit = commitEdit
        self.commitNativeEdit = commitNativeEdit
        self.onEditError = onEditError
        self.navigation = navigation
        self.onBeginEditing = onBeginEditing
        self.onEndEditing = onEndEditing
        self.onToggleTask = onToggleTask
        self.title = title
        self.titleHeight = titleHeight
        self.focusRequest = focusRequest
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.mode = mode
        self.palette = palette
        self.knownLinkNames = knownLinkNames
        self.historyChanges = historyChanges
        self.timeCalculator = timeCalculator
        self.textRules = textRules
        self.noteTitle = noteTitle
        self.onTextRuleProblems = onTextRuleProblems
        self.showsFormattingBar = showsFormattingBar
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = MarkdownEditorScrollView()
        let textView = MarkdownTextView(usingTextLayoutManager: true)

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = textView

        textView.delegate = context.coordinator
        textView.string = text
        // AppKit leaves the caret after the last character. A note opens at
        // its top, so the caret belongs there until a saved position or the
        // user moves it; otherwise edits elsewhere scroll to the end.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.isRichText = false
        textView.isEditable = allowsEditing
        textView.markdownIsReading = isReading
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = MarkdownPresentation.bodyFont(
            for: fontFamily,
            pointSize: MarkdownPresentation.normalizedFontSize(fontSize)
        )
        textView.textColor = .textColor
        textView.textContainerInset = NSSize(width: 22, height: 20)
        textView.textContainer?.lineFragmentPadding = 4
        textView.markdownMaxTextWidth = maxTextWidth
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.usesFindBar = true
        textView.setAccessibilityIdentifier(
            isReadOnly ? "note-history-preview" : "markdown-editor"
        )
        MehStyle.palette = palette
        MarkdownPresentation.knownLinkNames = knownLinkNames
        // The first parse must already know whether underlines make headings.
        textView.markdownSyntaxCache.legacyTimeSums = timeCalculator
        // The first refresh runs the rules, so they need to be set already.
        textView.markdownSyntaxCache.textRules.onProblemsChange = onTextRuleProblems
        textView.markdownSyntaxCache.textRules.configurations = textRules
        textView.markdownSyntaxCache.textRules.noteTitle = noteTitle
        MarkdownPresentation.configure(
            textView,
            fontSize: fontSize,
            fontFamily: fontFamily,
            mode: mode
        )
        context.coordinator.observeUndoAndRedo(for: textView)
        textView.markdownHistoryChanges = historyChanges
        textView.markdownTimeCalculator = timeCalculator
        // History reports what's visible; editors keep floating
        // suggestions on the caret while the writer scrolls.
        context.coordinator.observeViewport(of: scrollView)

        context.coordinator.attachNavigation(to: textView)
        textView.updateMarkdownTitle(title, height: titleHeight)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else {
            return
        }
        context.coordinator.update(parent: self, textView: textView)
        (textView as? MarkdownTextView)?.markdownMaxTextWidth = maxTextWidth
        (textView as? MarkdownTextView)?.updateMarkdownTitle(
            title, height: titleHeight
        )
        context.coordinator.consumeFocusRequest(
            focusRequest, in: textView
        )
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        private var displayedText: String
        private(set) var displayedRevision: Data?
        private var staleParentRevision: Data?
        private var hasUncommittedText = false
        private var isUpdating = false
        private weak var observedTextView: NSTextView?
        private var displayedFontSize: CGFloat
        private var displayedFontFamily: EditorFontFamily
        private var displayedPalette: MehPalette
        private var displayedLinkNames: Set<String>?
        private var displayedMode: MarkdownEditorMode
        private var presentationRefreshScheduled = false
        private var pendingPosition: MarkdownEditorPosition?
        private var pendingPositionCompletion: (() -> Void)?
        private var positionRestoreScheduled = false
        private var positionRestoreGeneration = 0
        private var pendingSearchMatch: NSRange?
        private var destinationHighlightRange: NSRange?
        private var destinationCenterGeometry: CGSize?
        private var handledFocusRequest: Int
        private let textUndoManager = UndoManager()

        init(parent: MarkdownEditor) {
            self.parent = parent
            handledFocusRequest = parent.focusRequest
            displayedText = parent.text
            displayedMode = parent.mode
            displayedFontFamily = parent.fontFamily
            displayedPalette = parent.palette
            displayedLinkNames = parent.knownLinkNames
            displayedRevision = parent.editRevision
            displayedFontSize = MarkdownPresentation.normalizedFontSize(
                parent.fontSize
            )
        }

        func consumeFocusRequest(_ request: Int, in textView: NSTextView) {
            guard request != handledFocusRequest else { return }
            handledFocusRequest = request
            // The host has received the nonediting title in this update.
            let caret = parent.navigation?.focusCaretLocation
            parent.navigation?.focusCaretLocation = nil
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.isEditable else { return }
                textView.window?.makeFirstResponder(textView)
                if let caret, caret <= (textView.string as NSString).length {
                    textView.setSelectedRange(NSRange(location: caret, length: 0))
                    textView.scrollRangeToVisible(NSRange(location: caret, length: 0))
                }
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func observeUndoAndRedo(for textView: NSTextView) {
            observedTextView = textView

            let center = NotificationCenter.default
            for name in [
                Notification.Name.NSUndoManagerDidUndoChange,
                Notification.Name.NSUndoManagerDidRedoChange,
            ] {
                center.removeObserver(self, name: name, object: nil)
                center.addObserver(
                    self,
                    selector: #selector(undoManagerDidChange(_:)),
                    name: name,
                    object: nil
                )
            }
        }

        private func refreshTableCommands(in textView: NSTextView) {
            guard let textView = textView as? MarkdownTextView else { return }
            parent.navigation?.tableCommands.scheduleRefresh(from: textView)
            parent.navigation?.headingCommands.scheduleRefresh(from: textView)
        }

        func attachNavigation(to textView: MarkdownTextView) {
            textView.markdownCellController.onCompositionEnded = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.update(parent: self.parent, textView: textView)
            }
            installDestinationHighlightRendering(in: textView)
            textView.markdownDidBeginEditing = { [weak self] in
                self?.cancelPositionRestore()
                self?.parent.onBeginEditing()
            }
            textView.markdownDidEndEditing = { [weak self] in
                self?.parent.onEndEditing()
            }
            textView.markdownDidToggleTask = { [weak self] in
                self?.parent.onToggleTask()
            }
            textView.markdownDidLayout = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.centerDestinationIfGeometryChanged(in: textView)
                self.reportVisibleRange(in: textView)
            }
            refreshTableCommands(in: textView)
            parent.navigation?.prepareCommand = { [weak textView] command in
                textView?.preparedMarkdownCommand(command)
            }
            let navigation = parent.navigation
            parent.navigation?.prepareToLeave = { [weak self, weak textView] in
                guard let self, let textView else { return true }
                guard !textView.hasMarkedText(),
                      !textView.markdownCellController.hasMarkedText else { return false }
                textView.markdownCellController.end()
                self.synchronizeBinding(from: textView)
                guard !self.hasUncommittedText else { return false }
                textView.isEditable = false
                return true
            }
            parent.navigation?.performCommand = { [weak textView] command in
                _ = (textView as? MarkdownTextView)?
                    .performMarkdownCommand(command)
            }
            parent.navigation?.resumeEditing = { [weak self, weak textView] in
                guard let self else { return }
                textView?.isEditable = self.parent.allowsEditing
            }
            parent.navigation?.setCovered = { [weak textView] covered in
                guard let textView else { return }
                if covered, textView.window?.firstResponder === textView {
                    textView.window?.makeFirstResponder(nil)
                }
                (textView.enclosingScrollView ?? textView).isHidden = covered
            }
            parent.navigation?.focusEditor = { [weak textView] in
                guard let textView, textView.isEditable else { return }
                if let window = textView.window,
                   window.makeFirstResponder(textView) { return }
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, textView.isEditable else { return }
                    textView.window?.makeFirstResponder(textView)
                }
            }
            parent.navigation?.captureHasEditingFocus = { [weak textView] in
                guard let textView else { return false }
                return textView.window?.firstResponder === textView
                    || textView.markdownCellController.hasFocus
            }
            parent.navigation?.showFind = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.clearDestinationHighlight(in: textView)
                textView.markdownCellController.end(focusSource: true)
                let sender = NSMenuItem()
                sender.tag = NSTextFinder.Action.showFindInterface.rawValue
                textView.performFindPanelAction(sender)
            }
            parent.navigation?.clearSearchMark = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.clearDestinationHighlight(in: textView)
            }
            parent.navigation?.presentNearLink = { [weak textView] occurrence, content in
                textView?.presentMarkdownPopover(for: occurrence, content: content) ?? false
            }
            parent.navigation?.revealSearchMatch = {
                [weak self, weak textView] range in
                guard let self, let textView else { return }
                self.scheduleSearchMatchReveal(range, in: textView)
            }
            parent.navigation?.capturePosition = { [weak self, weak textView] in
                guard let self, let textView else { return nil }
                return self.capturePosition(in: textView)
            }
            parent.navigation?.capturePositionRevision = { [weak self] in self?.displayedRevision }
            parent.navigation?.restorePosition = {
                [weak self, weak textView] position in
                guard let self, let textView else { return }
                self.schedulePositionRestore(position, in: textView)
            }
            parent.navigation?.restorePositionAndNotify = {
                [weak self, weak textView] position, completion in
                // SwiftUI can replace this editor before a visit restores it.
                // The caller still waits for the call to release its preview.
                guard let self, let textView else { return completion() }
                self.schedulePositionRestore(position, in: textView, completion: completion)
            }
            textView.markdownLinkNavigation = navigation
            navigation?.addLinkInsertion(textView) { [weak self] in self?.displayedRevision }
            textView.markdownDidAttachToWindow = { [weak navigation] in
                navigation?.didAttach()
            }
        }

        func update(parent: MarkdownEditor, textView: NSTextView) {
            let readingChanged = self.parent.isReading != parent.isReading
            self.parent = parent
            (textView as? MarkdownTextView)?.markdownHistoryChanges = parent.historyChanges
            if let nativeView = textView as? MarkdownTextView,
               nativeView.markdownTimeCalculator != parent.timeCalculator {
                // Underline headings come and go with the calculator.
                nativeView.markdownTimeCalculator = parent.timeCalculator
                schedulePresentationRefresh(for: textView)
            }
            if let nativeView = textView as? MarkdownTextView {
                let rules = nativeView.markdownSyntaxCache.textRules
                rules.onProblemsChange = parent.onTextRuleProblems
                rules.noteTitle = parent.noteTitle
                if rules.configurations != parent.textRules {
                    let wasEmpty = rules.configurations.isEmpty
                    rules.configurations = parent.textRules
                    // The first rule switches the rules on in the next refresh.
                    if wasEmpty || parent.textRules.isEmpty {
                        schedulePresentationRefresh(for: textView)
                    }
                }
            }
            if let nativeView = textView as? MarkdownTextView,
               nativeView.markdownLinkNavigation !== parent.navigation {
                attachNavigation(to: nativeView)
                if nativeView.window != nil { parent.navigation?.didAttach() }
            }
            textView.isEditable = parent.allowsEditing
            if readingChanged {
                (textView as? MarkdownTextView)?.markdownIsReading = parent.isReading
                // Live Preview reveals the caret's line only while editing.
                schedulePresentationRefresh(for: textView)
            }
            guard !textView.hasMarkedText(),
                  !((textView as? MarkdownTextView)?.markdownCellController.hasMarkedText ?? false)
            else { return }
            (textView as? MarkdownTextView)?.markdownCellController.synchronize(mode: parent.mode)

            let fontSize = MarkdownPresentation.normalizedFontSize(
                parent.fontSize
            )
            if displayedFontSize != fontSize
                || displayedFontFamily != parent.fontFamily
                || displayedPalette != parent.palette
                || displayedMode != parent.mode {
                // A new palette changes no text, so no line would redraw
                // its decorations in the new colors on its own.
                let paletteChanged = displayedPalette != parent.palette
                displayedMode = parent.mode
                displayedFontSize = fontSize
                displayedFontFamily = parent.fontFamily
                displayedPalette = parent.palette
                MehStyle.palette = parent.palette
                schedulePresentationRefresh(for: textView)
                if paletteChanged {
                    (textView as? MarkdownTextView)?.redrawMarkdownDecorations()
                }
            }
            if displayedLinkNames != parent.knownLinkNames {
                // Links change look without any text changing.
                displayedLinkNames = parent.knownLinkNames
                MarkdownPresentation.knownLinkNames = parent.knownLinkNames
                schedulePresentationRefresh(for: textView)
            }
            guard !hasUncommittedText else { return }

            if parent.revisionedCommit != nil, let revision = parent.editRevision,
               revision == displayedRevision {
                // A local commit or an earlier replacement already installed
                // this state. Avoid scanning the entire native/model buffer.
                acceptParentRevision(revision)
                schedulePendingSearchMatchReveal(in: textView)
                schedulePendingPositionRestore(in: textView)
                return
            }

            if textView.string.utf8.elementsEqual(parent.text.utf8) {
                displayedText = textView.string
                acceptParentRevision(parent.editRevision)
                schedulePendingSearchMatchReveal(in: textView)
                schedulePendingPositionRestore(in: textView)
                return
            }

            if let staleParentRevision,
               parent.editRevision == staleParentRevision {
                return
            }
            staleParentRevision = nil

            replaceDisplayedText(
                with: parent.text,
                revision: parent.editRevision,
                in: textView
            )
            schedulePendingSearchMatchReveal(in: textView)
            schedulePendingPositionRestore(in: textView)
        }

        func observeViewport(of scrollView: NSScrollView) {
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(viewportDidChange(_:)),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
        }

        @objc private func viewportDidChange(_ notification: Notification) {
            guard let clipView = notification.object as? NSClipView,
                  let textView = clipView.documentView as? NSTextView else { return }
            reportVisibleRange(in: textView)
            reportCaret(in: textView)
        }

        private func reportCaret(in textView: NSTextView) {
            guard let anchor = parent.navigation?.caretAnchor,
                  let scrollView = textView.enclosingScrollView else { return }
            // The scroll view can reach past the window's edges, so only
            // its visible part counts.
            let insets = scrollView.contentInsets
            let visible = scrollView.visibleRect
            let height = scrollView.bounds.height
            let visibleTop = scrollView.isFlipped ? max(insets.top, visible.minY)
                : max(insets.top, height - visible.maxY)
            let visibleBottom = scrollView.isFlipped ? min(height - insets.bottom, visible.maxY)
                : min(height - insets.bottom, height - visible.minY)
            guard let window = textView.window else {
                anchor.update(caret: nil, visibleTop: visibleTop, visibleBottom: visibleBottom)
                return
            }
            let selection = textView.selectedRange()
            let screen = textView.firstRect(
                forCharacterRange: NSRange(location: NSMaxRange(selection), length: 0),
                actualRange: nil)
            var rect = scrollView.convert(window.convertFromScreen(screen), from: nil)
            if !scrollView.isFlipped { rect.origin.y = scrollView.bounds.height - rect.maxY }
            anchor.update(caret: rect, visibleTop: visibleTop, visibleBottom: visibleBottom)
        }

        private func reportVisibleRange(in textView: NSTextView) {
            guard let report = parent.navigation?.visibleRangeChanged else { return }
            let visible = textView.visibleRect
            // Above the text, AppKit can return a character far down the
            // note, which made History's jumper point up at the top.
            let start = visible.minY <= textView.textContainerOrigin.y
                ? 0
                : textView.characterIndexForInsertion(
                    at: CGPoint(x: visible.minX + 40, y: visible.minY)
                )
            let covered = parent.navigation?.coveredBottomHeight ?? 0
            let end = textView.characterIndexForInsertion(
                at: CGPoint(x: visible.maxX - 1, y: max(visible.minY, visible.maxY - covered))
            )
            report(NSRange(location: start, length: max(0, end - start)))
        }

        @objc private func undoManagerDidChange(_ notification: Notification) {
            guard let textView = observedTextView,
                  let undoManager = notification.object as? UndoManager,
                  undoManager === textView.undoManager else {
                return
            }
            synchronizeBinding(from: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating,
                  let textView = notification.object as? NSTextView else {
                return
            }
            refreshTableCommands(in: textView)
            reportLinkSelection(in: textView)
            if parent.mode == .livePreview {
                (textView as? MarkdownTextView)?.markdownCellController
                    .activateRenderedTableSelection()
                schedulePresentationRefresh(for: textView)
            } else if MarkdownPresentation.syntaxCache(for: textView).hasUnclosedCode {
                schedulePresentationRefresh(for: textView)
            }
            schedulePendingSearchMatchReveal(in: textView)
            schedulePendingPositionRestore(in: textView)
        }

        /// The note keeps its own undo, as UITextView does on iOS. On the
        /// window's, clearing it for a new note also dropped Undo Move.
        func undoManager(for view: NSTextView) -> UndoManager? { textUndoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else {
                return
            }
            clearDestinationHighlight(in: textView)
            synchronizeBinding(from: textView)
            reportLinkSelection(in: textView)
            schedulePendingSearchMatchReveal(in: textView)
            schedulePendingPositionRestore(in: textView)
        }

        private func reportLinkSelection(in textView: NSTextView) {
            guard !textView.hasMarkedText(), let storage = textView.textStorage else { return }
            reportCaret(in: textView)
            let text = MarkdownPresentation.syntaxCache(for: textView)
                .textSnapshot(in: storage)
            let selection = textView.selectedRange()
            let editing = textView.window?.firstResponder === textView
            let navigation = parent.navigation
            DispatchQueue.main.async { [weak navigation] in
                navigation?.selectionChanged?(text, selection, editing)
            }
        }

        private func scheduleSearchMatchReveal(
            _ range: NSRange,
            in textView: NSTextView
        ) {
            cancelPositionRestore()
            parent.navigation?.searchLandingPosition = nil
            pendingSearchMatch = range
            schedulePendingSearchMatchReveal(in: textView)
        }

        private func schedulePendingSearchMatchReveal(
            in textView: NSTextView
        ) {
            guard !textView.hasMarkedText(),
                  let range = pendingSearchMatch else { return }
            pendingSearchMatch = nil
            (textView as? MarkdownTextView)?.markdownCellController.end()
            let selection = textView.string.clampedSelection(range)
            if textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
            textView.setSelectedRange(selection)
            textView.scrollRangeToVisible(selection)
            setDestinationHighlight(selection, in: textView)
            centerDestination(selection, in: textView)
        }

        private func installDestinationHighlightRendering(
            in textView: NSTextView
        ) {
            guard let layoutManager = textView.textLayoutManager else { return }
            let baseValidator = layoutManager.renderingAttributesValidator
            layoutManager.renderingAttributesValidator = {
                [weak self] manager, fragment in
                baseValidator?(manager, fragment)
                self?.applyDestinationHighlight(
                    to: manager, fragment: fragment
                )
            }
        }

        private func applyDestinationHighlight(
            to layoutManager: NSTextLayoutManager,
            fragment: NSTextLayoutFragment
        ) {
            guard let highlight = destinationHighlightRange,
                  highlight.length > 0,
                  let fragmentRange = MarkdownEditorDestinationHighlight
                    .nsRange(for: fragment.rangeInElement, in: layoutManager)
            else { return }
            let intersection = NSIntersectionRange(highlight, fragmentRange)
            guard intersection.length > 0,
                  let textRange = MarkdownEditorDestinationHighlight.textRange(
                    for: intersection, in: layoutManager
                  ) else { return }
            layoutManager.addRenderingAttribute(
                .backgroundColor,
                value: MehStyle.destinationHighlighter,
                for: textRange
            )
        }

        private func setDestinationHighlight(
            _ range: NSRange,
            in textView: NSTextView
        ) {
            clearDestinationHighlight(in: textView)
            guard range.length > 0 else { return }
            destinationHighlightRange = range
            destinationCenterGeometry = nil
            if let layoutManager = textView.textLayoutManager,
               let textRange = MarkdownEditorDestinationHighlight.textRange(
                for: range, in: layoutManager
               ) {
                layoutManager.addRenderingAttribute(
                    .backgroundColor,
                    value: MehStyle.destinationHighlighter,
                    for: textRange
                )
            }
            textView.needsDisplay = true
        }

        private func clearDestinationHighlight(in textView: NSTextView) {
            guard let range = destinationHighlightRange else {
                destinationCenterGeometry = nil
                parent.navigation?.searchLandingPosition = nil
                return
            }
            destinationHighlightRange = nil
            destinationCenterGeometry = nil
            parent.navigation?.searchLandingPosition = nil
            MarkdownEditorDestinationHighlight.invalidate(
                range, in: textView as? MarkdownTextView
            )
            textView.needsDisplay = true
        }

        private func centerDestinationIfGeometryChanged(
            in textView: NSTextView
        ) {
            guard let range = destinationHighlightRange,
                  let scrollView = textView.enclosingScrollView,
                  destinationCenterGeometry != scrollView.contentView.bounds.size
            else { return }
            centerDestination(range, in: textView)
        }

        private func centerDestination(
            _ range: NSRange,
            in textView: NSTextView
        ) {
            guard let scrollView = textView.enclosingScrollView else { return }
            layoutViewport(in: textView)
            guard let targetRect = localCaretRect(
                at: range.location, in: textView
            ) else { return }
            let clipView = scrollView.contentView
            destinationCenterGeometry = clipView.bounds.size
            let minimumY = textView.bounds.minY
            let maximumY = max(
                minimumY, textView.bounds.maxY - clipView.bounds.height
            )
            let targetY = min(
                maximumY,
                max(minimumY, targetRect.midY - clipView.bounds.height / 2)
            )
            if abs(clipView.bounds.minY - targetY) > 0.5 {
                clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
            }
            parent.navigation?.searchLandingPosition = capturePosition(
                in: textView
            )
        }

        private func capturePosition(
            in textView: NSTextView
        ) -> MarkdownEditorPosition? {
            guard !textView.hasMarkedText() else { return nil }
            layoutViewport(in: textView)
            let source = textView.string
            let selection = source.clampedSelection(textView.selectedRange())
            let visibleRect = textView.visibleRect
            let point = NSPoint(
                x: visibleRect.minX + textView.textContainerInset.width + 1,
                y: visibleRect.minY + 1
            )
            // Scrolled to the top, the probe lands above the text, where
            // AppKit can return a character far down the note.
            let rawAnchor = visibleRect.minY <= 0
                ? 0 : textView.characterIndexForInsertion(at: point)
            let anchor = source.clampedSelection(
                NSRange(location: rawAnchor, length: 0)
            ).location
            let offset = localCaretRect(at: anchor, in: textView)
                .map { Double($0.minY - visibleRect.minY) } ?? 0
            return MarkdownEditorPosition(
                selection: selection,
                scrollAnchor: anchor,
                scrollAnchorOffset: offset.isFinite ? offset : 0
            )
        }

        private func schedulePositionRestore(
            _ position: MarkdownEditorPosition,
            in textView: NSTextView,
            completion: (() -> Void)? = nil
        ) {
            cancelPositionRestore()
            pendingPosition = position
            pendingPositionCompletion = completion
            schedulePendingPositionRestore(in: textView)
        }

        private func cancelPositionRestore() {
            positionRestoreGeneration &+= 1
            pendingPosition = nil
            let completion = pendingPositionCompletion
            pendingPositionCompletion = nil
            // As on iOS, the caller still hears back once an edit, reveal, or
            // newer restore owns the selection.
            completion?()
        }

        private func schedulePendingPositionRestore(in textView: NSTextView) {
            guard pendingPosition != nil, !positionRestoreScheduled else {
                return
            }
            positionRestoreScheduled = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.positionRestoreScheduled = false
                guard let textView, !textView.hasMarkedText(),
                      let position = self.pendingPosition else { return }
                let completion = self.pendingPositionCompletion
                self.pendingPosition = nil
                self.pendingPositionCompletion = nil
                self.restore(position, in: textView)
                completion?()
            }
        }

        private func restore(
            _ position: MarkdownEditorPosition,
            in textView: NSTextView
        ) {
            let source = textView.string
            let selection = source.clampedSelection(position.selection)
            let anchor = source.clampedSelection(
                NSRange(location: position.scrollAnchor, length: 0)
            ).location

            textView.layoutSubtreeIfNeeded()
            textView.setSelectedRange(selection)
            textView.scrollRangeToVisible(
                NSRange(location: anchor, length: 0)
            )
            layoutViewport(in: textView)

            let generation = positionRestoreGeneration
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.finishRestore(
                    position, generation: generation, attemptsRemaining: 2,
                    in: textView
                )
            }
        }

        private func finishRestore(
            _ position: MarkdownEditorPosition,
            generation: Int,
            attemptsRemaining: Int,
            in textView: NSTextView
        ) {
            guard generation == positionRestoreGeneration else { return }
            guard !textView.hasMarkedText() else {
                pendingPosition = position
                return
            }
            layoutViewport(in: textView)
            let anchor = textView.string.clampedSelection(
                NSRange(location: position.scrollAnchor, length: 0)
            ).location
            guard let scrollView = textView.enclosingScrollView,
                  let anchorRect = localCaretRect(at: anchor, in: textView)
            else { return }
            let clipView = scrollView.contentView
            let offset = position.scrollAnchorOffset.isFinite
                ? CGFloat(position.scrollAnchorOffset) : 0
            // Native top insets can make the legal clip origin negative.
            // Let AppKit preserve that space when restoring a note.
            var proposedBounds = clipView.bounds
            proposedBounds.origin.y = anchorRect.minY - offset
            let targetY = clipView.constrainBoundsRect(proposedBounds).minY
            if abs(clipView.bounds.minY - targetY) <= 0.5 { return }
            clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: targetY))
            scrollView.reflectScrolledClipView(clipView)
            // Layout after scrolling can replace estimated fragment positions.
            // Check again on the next layout turn, with a strict attempt limit.
            guard attemptsRemaining > 0 else { return }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.finishRestore(
                    position, generation: generation,
                    attemptsRemaining: attemptsRemaining - 1, in: textView
                )
            }
        }

        private func layoutViewport(in textView: NSTextView) {
            textView.layoutSubtreeIfNeeded()
            textView.textLayoutManager?.textViewportLayoutController
                .layoutViewport()
            textView.layoutSubtreeIfNeeded()
        }

        private func localCaretRect(
            at location: Int,
            in textView: NSTextView
        ) -> NSRect? {
            guard let layoutManager = textView.textLayoutManager,
                  let contentManager = layoutManager.textContentManager,
                  let start = contentManager.location(
                      contentManager.documentRange.location, offsetBy: location
                  ), let range = NSTextRange(location: start, end: start)
            else { return nil }
            // Query the anchor itself. NSTextView's input-method rectangle
            // can describe the active selection instead of an offscreen range.
            layoutManager.ensureLayout(for: range)
            var caretRect: NSRect?
            layoutManager.enumerateTextSegments(
                in: range, type: .selection, options: [.rangeNotRequired]
            ) { _, frame, _, _ in
                if frame.minY.isFinite, !frame.isNull {
                    caretRect = frame.offsetBy(
                        dx: textView.textContainerOrigin.x,
                        dy: textView.textContainerOrigin.y
                    )
                }
                return false
            }
            return caretRect
        }

        private func synchronizeBinding(from textView: NSTextView) {
            refreshTableCommands(in: textView)
            guard !isUpdating, !textView.hasMarkedText() else { return }
            guard let storage = textView.textStorage else { return }
            let nativeText = MarkdownPresentation.syntaxCache(for: textView)
                .textSnapshot(in: storage)
            guard !displayedText.literallyEquals(nativeText) else {
                MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
                return
            }

            guard let commitEdit = parent.revisionedCommit,
                  let baseRevision = displayedRevision else {
                displayedText = nativeText
                MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
                parent.text = nativeText
                schedulePresentationRefresh(for: textView)
                return
            }

            do {
                let cache = MarkdownPresentation.syntaxCache(for: textView)
                let commit = try commitEdit(
                    nativeText, baseRevision,
                    textView.textStorage.flatMap { cache.nativeTextChange(in: $0) }
                )
                cache.acknowledgeNativeText()
                hasUncommittedText = false
                staleParentRevision = baseRevision
                if nativeText.literallyEquals(commit.text) {
                    displayedText = nativeText
                    displayedRevision = commit.revision
                    schedulePresentationRefresh(for: textView)
                } else {
                    replaceDisplayedText(
                        with: commit.text,
                        revision: commit.revision,
                        in: textView
                    )
                }
            } catch {
                hasUncommittedText = true
                parent.onEditError?(error)
            }
        }

        private func acceptParentRevision(_ revision: Data?) {
            guard revision != staleParentRevision else { return }
            staleParentRevision = nil
            displayedRevision = revision
        }

        private func schedulePresentationRefresh(for textView: NSTextView) {
            guard !presentationRefreshScheduled else { return }
            presentationRefreshScheduled = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.presentationRefreshScheduled = false
                guard let textView, !textView.hasMarkedText() else { return }
                MarkdownPresentation.refresh(
                    textView,
                    fontSize: self.parent.fontSize,
                    fontFamily: self.parent.fontFamily,
                    mode: self.parent.mode
                )
                // Deferred TextKit styling can leave the native indicator
                // hidden after successive empty lines. Restore its normal
                // focus and blink lifecycle after presentation settles.
                textView.updateInsertionPointStateAndRestartTimer(true)
            }
        }

        private func replaceDisplayedText(
            with newText: String,
            revision: Data?,
            in textView: NSTextView
        ) {
            clearDestinationHighlight(in: textView)
            let oldText = textView.string
            let selection = MarkdownEditorSelection.map(
                textView.selectedRange(),
                from: oldText,
                to: newText
            )

            isUpdating = true
            defer { isUpdating = false }
            let undoManager = textView.undoManager
            let undoRegistrationWasEnabled =
                undoManager?.isUndoRegistrationEnabled == true
            if undoRegistrationWasEnabled {
                undoManager?.disableUndoRegistration()
            }
            let oldRange = NSRange(
                location: 0,
                length: (oldText as NSString).length
            )
            textView.textStorage?.replaceCharacters(in: oldRange, with: newText)
            if undoRegistrationWasEnabled {
                undoManager?.enableUndoRegistration()
            }

            textView.setSelectedRange(selection)
            refreshTableCommands(in: textView)
            MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
            displayedText = newText
            displayedRevision = revision
            hasUncommittedText = false
            // Native undo ranges refer to the replaced buffer. Clear them only
            // for external replacements; later local edits start a fresh chain.
            undoManager?.removeAllActions()
            MarkdownPresentation.refresh(
                textView,
                fontSize: parent.fontSize,
                fontFamily: parent.fontFamily,
                mode: parent.mode
            )
        }

        func textDidBeginEditing(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            schedulePresentationRefresh(for: textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else {
                return
            }
            // Moving into a table cell keeps editing the same note.
            if let textView = textView as? MarkdownTextView,
               !textView.markdownCellController.isActive {
                textView.markdownDidEndEditing?()
            }
            MarkdownPresentation.refresh(
                textView,
                fontSize: parent.fontSize,
                fontFamily: parent.fontFamily,
                mode: parent.mode
            )
            // The view is still first responder here, so a lone backtick
            // would keep its code style. Refresh again once focus has moved.
            guard MarkdownPresentation.syntaxCache(for: textView).hasUnclosedCode else { return }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, !textView.hasMarkedText() else { return }
                MarkdownPresentation.refresh(
                    textView,
                    fontSize: self.parent.fontSize,
                    fontFamily: self.parent.fontFamily,
                    mode: self.parent.mode
                )
            }
        }
    }
}

#else
import UIKit
import UIKit.UIGestureRecognizerSubclass
import ObjectiveC

nonisolated(unsafe) private var markdownTextViewStateKey: UInt8 = 0

// UIKit's TextKit factory can bypass Swift subclass property initializers.
// Keep editor state in a normally initialized object attached to the view.
final class MarkdownTextView: UITextView, UIGestureRecognizerDelegate,
    UIPointerInteractionDelegate {
    var markdownDidEndEditing: (() -> Void)?
    var markdownDidToggleTask: (() -> Void)?
    override var contentSize: CGSize {
        get { super.contentSize }
        set {
            // UIKit supplies the natural text extent. Extend the scrollable
            // document without turning whitespace into a caret-reveal margin.
            markdownState.naturalContentSize = newValue
            super.contentSize = contentSizeWithEndPadding(newValue)
        }
    }

    private func contentSizeWithEndPadding(_ size: CGSize) -> CGSize {
        CGSize(width: size.width,
               height: size.height + markdownScrollPastEndPadding)
    }

    var markdownMaxTextWidth: CGFloat? {
        get { markdownState.maxTextWidth }
        set {
            guard markdownState.maxTextWidth != newValue
                || !markdownState.managesHorizontalInsets else { return }
            markdownState.maxTextWidth = newValue
            markdownState.managesHorizontalInsets = true
            setNeedsLayout()
        }
    }

    private var markdownMargin: CGFloat {
        EditorTextMargin.horizontal(
            width: bounds.width, maxTextWidth: markdownState.maxTextWidth,
            isCompact: traitCollection.horizontalSizeClass == .compact
        )
    }

    var markdownFindPresentation: MarkdownEditorFindPresentation? {
        get { markdownState.findPresentation }
        set { markdownState.findPresentation = newValue }
    }

    override func findInteraction(
        _ interaction: UIFindInteraction, didBegin session: UIFindSession
    ) {
        super.findInteraction(interaction, didBegin: session)
        markdownState.isFinding = true
        markdownFindPresentation?.isVisible = true
        setNeedsLayout()
    }

    override func findInteraction(
        _ interaction: UIFindInteraction, didEnd session: UIFindSession
    ) {
        super.findInteraction(interaction, didEnd: session)
        markdownState.isFinding = false
        markdownFindPresentation?.isVisible = false
        updateKeyboardInsets()
    }

    private func updateKeyboardInsets() {
        // Read-only navigation previews pin the captured source viewport.
        // Their bottom inset must survive subsequent layout passes as well.
        if !isEditable, contentInsetAdjustmentBehavior == .never,
           !markdownState.isFinding { return }
        // Switching apps or opening Control Center can hide the keyboard
        // until the scene is active again. Shrinking the inset meanwhile
        // would clamp the scroll position.
        if let scene = window?.windowScene,
           scene.activationState != .foregroundActive { return }
        // UIKit owns keyboard avoidance while the editor keeps its frame.
        // Reserve actual covered space without changing the text viewport.
        let coveredHeight = keyboardCoveredHeight
        // The keyboard includes the bottom safe area. UIKit already adds
        // that automatic contribution to our custom scrolling inset.
        let automaticBottom = max(
            0, adjustedContentInset.bottom - contentInset.bottom
        )
        // UIKit follows the caret right up to the inset edge, where the
        // line would touch the formatting bar. Keep a little air above it.
        let gap: CGFloat = coveredHeight > 0 ? 12 : 0
        let bottom = max(0, coveredHeight + gap - automaticBottom)
        if contentInset.bottom != bottom {
            contentInset.bottom = bottom
            verticalScrollIndicatorInsets.bottom = bottom
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateKeyboardInsets()
        alignKeyboardToolbar()
        let padding = MarkdownEditorScrollPadding.bottom(
            for: max(0, bounds.height - adjustedContentInset.bottom)
        )
        var insets = textContainerInset
        let titleExtent = markdownState.titleHost == nil
            ? 0 : markdownState.titleHeight + 12
        insets.top = 18 + titleExtent
        if markdownState.managesHorizontalInsets {
            insets.left = markdownMargin - textContainer.lineFragmentPadding
            insets.right = insets.left
        }
        // Small system gestures can briefly resize the editor. Keep optional
        // end space stable so those changes do not move the scrollable extent.
        // Optional space below the document may differ from half the viewport
        // by less than half a body-font line. Compare against applied padding
        // so accumulated resizes still update it, independently of the title.
        let previousPadding = markdownState.appliedEndPadding
        if previousPadding == nil
            || abs(markdownScrollPastEndPadding - padding) >= markdownBodyLineHeight / 2 {
            markdownState.appliedEndPadding = padding
        }
        // Text margins also affect native caret reveal. Keep optional space
        // below the note in its scrollable extent instead.
        insets.bottom = 18
        if insets != textContainerInset {
            let marginChanged = insets.left != textContainerInset.left
            textContainerInset = insets
            // Margins follow the editor width. UIKit lays out the text
            // before this point, so a changed margin leaves the content
            // size from the previous width, and scrolling snaps back.
            if marginChanged {
                textLayoutManager?.textViewportLayoutController.layoutViewport()
            }
        }
        if previousPadding != markdownState.appliedEndPadding,
           let naturalSize = markdownState.naturalContentSize {
            // A viewport resize can change padding without a new text extent.
            // Start from the last native size so layout never adds it twice.
            super.contentSize = contentSizeWithEndPadding(naturalSize)
        }
        layoutMarkdownTitle()
        markdownSyntaxCache.refreshTablesAfterResize(
            width: textContainer.size.width - 2 * textContainer.lineFragmentPadding
        )
        updateMarkdownTableScrollOverlays()
        updateMarkdownEmbedOverlays()
        // Showing a link highlight adds its preview to the editor, which lays
        // it out again. Refreshing the regions then would restart the effect
        // in a loop, so only refresh them when they can have moved.
        let pointerGeometry = [bounds, CGRect(origin: .zero, size: contentSize)]
        if markdownState.linkPointerGeometry != pointerGeometry
            || markdownState.linkPointerInsets != textContainerInset {
            markdownState.linkPointerGeometry = pointerGeometry
            markdownState.linkPointerInsets = textContainerInset
            refreshMarkdownLinkPointer()
        }
        markdownState.didLayout?()
    }

    override func becomeFirstResponder() -> Bool {
        if markdownCellController.hasFocus, !markdownCellController.forwarding,
           undoManager?.isUndoing != true, undoManager?.isRedoing != true {
            markdownCellController.end()
        }
        let wasFirstResponder = isFirstResponder
        let accepted = super.becomeFirstResponder()
        if accepted, !wasFirstResponder {
            markdownState.pendingKeyboardSelectionReveal = true
        }
        refreshMarkdownLinkPointer()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let wasFirstResponder = isFirstResponder
        let accepted = super.resignFirstResponder()
        if accepted, wasFirstResponder {
            markdownLinkNavigation?.editingFocusEndedAt = ProcessInfo.processInfo.systemUptime
        }
        if accepted {
            markdownState.pendingKeyboardSelectionReveal = false
            markdownState.offsetBeforeDeactivation = nil
        }
        refreshMarkdownLinkPointer()
        return accepted
    }

    func updateMarkdownTitle(_ title: AnyView?, height: CGFloat) {
        if let title {
            if let host = markdownState.titleHost {
                host.rootView = title
            } else {
                let host = UIHostingController(rootView: title)
                host.view.backgroundColor = .clear
                markdownState.titleHost = host
            }
            attachMarkdownTitleHostIfNeeded()
        } else {
            removeMarkdownTitleHost()
        }
        markdownState.titleHeight = max(0, height)
        measureMarkdownTitle()
        setNeedsLayout()
    }

    private func attachMarkdownTitleHostIfNeeded() {
        guard let host = markdownState.titleHost else { return }
        var responder = next
        var owner: UIViewController?
        while let current = responder {
            if let controller = current as? UIViewController {
                owner = controller
                break
            }
            responder = current.next
        }
        if let owner, host.parent !== owner {
            detachMarkdownTitleHost(host)
            owner.addChild(host)
            addSubview(host.view)
            host.didMove(toParent: owner)
        } else if host.view.superview !== self {
            // Representable construction can precede its owning controller.
            // Adopt the host once the native editor joins that hierarchy.
            addSubview(host.view)
        }
    }

    private func detachMarkdownTitleHost(_ host: UIHostingController<AnyView>) {
        if host.parent != nil { host.willMove(toParent: nil) }
        host.view.removeFromSuperview()
        if host.parent != nil { host.removeFromParent() }
    }

    func removeMarkdownTitleHost() {
        if let host = markdownState.titleHost { detachMarkdownTitleHost(host) }
        markdownState.titleHost = nil
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil {
            if let host = markdownState.titleHost { detachMarkdownTitleHost(host) }
        } else {
            attachMarkdownTitleHostIfNeeded()
        }
    }

    private func layoutMarkdownTitle() {
        guard let host = markdownState.titleHost else { return }
        measureMarkdownTitle()
        host.view.frame = CGRect(
            x: markdownMargin, y: 18,
            width: max(0, bounds.width - 2 * markdownMargin),
            height: markdownState.titleHeight
        )
    }

    private func measureMarkdownTitle() {
        guard let host = markdownState.titleHost else { return }
        let width = max(0, bounds.width - 2 * markdownMargin)
        guard width > 0 else { return }
        let measured = host.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)
        ).height
        if measured.isFinite, measured > 0,
           abs(markdownState.titleHeight - measured) > 0.5 {
            markdownState.titleHeight = measured
            // The top inset was computed from the previous height.
            setNeedsLayout()
        }
    }

    private var markdownState: MarkdownTextViewState {
        if let state = objc_getAssociatedObject(
            self,
            &markdownTextViewStateKey
        ) as? MarkdownTextViewState {
            return state
        }
        let state = MarkdownTextViewState()
        objc_setAssociatedObject(
            self,
            &markdownTextViewStateKey,
            state,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return state
    }

    var markdownSyntaxCache: MarkdownSyntaxCache {
        markdownState.syntaxCache
    }

    var markdownBodyLineHeight: CGFloat {
        get { markdownState.bodyLineHeight }
        set {
            guard newValue.isFinite, newValue > 0,
                  newValue != markdownState.bodyLineHeight else { return }
            markdownState.bodyLineHeight = newValue
            setNeedsLayout()
        }
    }

    var markdownScrollPastEndPadding: CGFloat {
        markdownState.appliedEndPadding ?? 0
    }

    var markdownDidAttachToWindow: (() -> Void)? {
        get { markdownState.didAttachToWindow }
        set {
            markdownState.didAttachToWindow = newValue
            reportWindowAttachmentIfNeeded()
        }
    }

    var markdownDidLayout: (() -> Void)? {
        get { markdownState.didLayout }
        set { markdownState.didLayout = newValue }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { attachMarkdownTitleHostIfNeeded() }
        let center = NotificationCenter.default
        markdownState.windowObservers.forEach(center.removeObserver)
        markdownState.windowObservers = []
        if let window {
            markdownState.windowObservers = [
                center.addObserver(
                    forName: UIResponder.keyboardDidShowNotification,
                    object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.revealSelectionAfterKeyboardDidShow()
                        self?.restoreOffsetAfterReactivation(lastChance: true)
                    }
                },
                center.addObserver(
                    forName: UIScene.willDeactivateNotification,
                    object: window.windowScene, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.markdownState.offsetBeforeDeactivation =
                            self.offsetWorthRestoring()
                    }
                },
                center.addObserver(
                    forName: UIScene.didActivateNotification,
                    object: window.windowScene, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.setNeedsLayout()
                        self?.restoreOffsetAfterReactivation()
                    }
                },
                center.addObserver(
                    forName: UITextView.textDidChangeNotification,
                    object: self, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.markdownState.offsetBeforeDeactivation = nil
                    }
                },
            ]
        } else {
            markdownState.pendingKeyboardSelectionReveal = false
            markdownState.offsetBeforeDeactivation = nil
        }
        reportWindowAttachmentIfNeeded()
    }

    /// Switching apps hides and shows the keyboard, and UIKit can clamp the
    /// scroll position in between. Once the scene is active and the keyboard
    /// is back, return to where the writer left the note.
    private func restoreOffsetAfterReactivation(lastChance: Bool = false) {
        guard let saved = markdownState.offsetBeforeDeactivation,
              window?.windowScene?.activationState == .foregroundActive
        else { return }
        layoutIfNeeded()
        if isFirstResponder, keyboardCoveredHeight == 0 { return }
        let inset = adjustedContentInset
        let maxY = max(-inset.top, contentSize.height + inset.bottom - bounds.height)
        let y = min(max(saved.y, -inset.top), maxY)
        // A keyboard still settling can leave the range short. Let its
        // did-show notification finish the job, then stop either way.
        if y == saved.y || lastChance {
            markdownState.offsetBeforeDeactivation = nil
        }
        if contentOffset.y != y {
            setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
        }
    }

    /// Only an editing session with the keyboard covering the editor can
    /// be clamped. A position mid-scroll is not where the writer stopped.
    private func offsetWorthRestoring() -> CGPoint? {
        guard isFirstResponder, keyboardCoveredHeight > 0,
              !isDragging, !isDecelerating else { return nil }
        return contentOffset
    }

    private var keyboardCoveredHeight: CGFloat {
        let overlap = bounds.intersection(keyboardLayoutGuide.layoutFrame)
        return overlap.isNull ? 0 : overlap.height
    }

    /// A writer who scrolls after returning chose a new position.
    func forgetOffsetBeforeDeactivation() {
        markdownState.offsetBeforeDeactivation = nil
    }

    private func revealSelectionAfterKeyboardDidShow() {
        guard window != nil else { return }
        // The stable editor frame may not schedule a layout on keyboard
        // guide changes. Resolve its covered area even when Find owns focus.
        setNeedsLayout()
        layoutIfNeeded()
        guard markdownState.pendingKeyboardSelectionReveal else { return }
        markdownState.pendingKeyboardSelectionReveal = false
        guard isFirstResponder, isEditable,
              !markdownState.isFinding else { return }
        let selection = selectedRange
        let length = textStorage.length
        guard selection.location != NSNotFound,
              selection.location <= length,
              selection.length <= length - selection.location else { return }
        // Estimated TextKit extents can leave the caret covered on focus.
        // Reveal the current selection once native keyboard bounds settle.
        scrollRangeToVisible(selection)
        revealRestOfParagraph(after: selection)
    }

    /// Live Preview reveals the syntax of the paragraph you tap, which can
    /// add lines below the caret. Show them too, so they don't end up under
    /// the formatting bar, unless the paragraph is taller than the space.
    private func revealRestOfParagraph(after selection: NSRange) {
        let source = textStorage.string as NSString
        let paragraph = source.paragraphRange(for: selection)
        var end = NSMaxRange(paragraph)
        if end > NSMaxRange(selection), end > 0,
           source.character(at: end - 1) == 10 {
            end -= 1
        }
        guard end > NSMaxRange(selection),
              let start = position(from: beginningOfDocument, offset: selection.location),
              let last = position(from: beginningOfDocument, offset: end) else { return }
        let top = caretRect(for: start).minY
        let bottom = caretRect(for: last).maxY
        // The bottom inset already reserves the keyboard and its bar.
        let visible = bounds.height - adjustedContentInset.top
            - adjustedContentInset.bottom
        guard bottom - top <= visible else { return }
        scrollRangeToVisible(NSRange(location: end, length: 0))
    }

    private func reportWindowAttachmentIfNeeded() {
        guard window != nil, !markdownState.reportedWindowAttachment,
              let didAttachToWindow = markdownState.didAttachToWindow else {
            return
        }
        markdownState.reportedWindowAttachment = true
        didAttachToWindow()
    }

    /// History's preview marks the lines this version changed.
    var markdownHistoryChanges: NoteHistoryChanges {
        get { markdownState.historyChanges }
        set {
            guard newValue != markdownState.historyChanges else { return }
            markdownState.historyChanges = newValue
            // Marks widen each fragment's drawing surface, not only its pixels.
            if let layoutManager = textLayoutManager {
                layoutManager.invalidateLayout(for: layoutManager.documentRange)
            }
            redrawMarkdownDecorations()
        }
    }

    /// Reading Mode: Live Preview keeps every line rendered, even the
    /// one holding the selection.
    var markdownIsReading: Bool {
        get { markdownState.isReading }
        set {
            guard newValue != markdownState.isReading else { return }
            markdownState.isReading = newValue
            reloadInputViews()
        }
    }

    /// UIKit gives focus back to the note when a menu closes, and a note
    /// selected for copying keeps it. Reading shows no writing bar then.
    override var inputAccessoryView: UIView? {
        get { markdownState.isReading ? nil : super.inputAccessoryView }
        set { super.inputAccessoryView = newValue }
    }

    /// Whether this note shows time calculator results.
    var markdownTimeCalculator: Bool {
        get { markdownState.timeCalculator }
        set {
            guard newValue != markdownState.timeCalculator else { return }
            markdownState.timeCalculator = newValue
            markdownSyntaxCache.legacyTimeSums = newValue
            MarkdownTimeCalculator.update(self)
        }
    }

    var markdownTimeSums: [MarkdownTimeSum] {
        get { markdownState.timeSums }
        set { markdownState.timeSums = newValue }
    }

    func historyRemoval(at point: CGPoint) -> MarkdownHistoryMarks.Ring? {
        guard let layoutManager = textLayoutManager else { return nil }
        return MarkdownHistoryMarks.ring(
            at: CGPoint(
                x: point.x - textContainerInset.left,
                y: point.y - textContainerInset.top
            ),
            changes: markdownHistoryChanges,
            layoutManager: layoutManager,
            textLength: textStorage.length
        )
    }

    var markdownLinkNavigation: MarkdownEditorNavigation? {
        get { markdownState.linkNavigation }
        set {
            let changed = markdownState.linkNavigation !== newValue
            markdownState.linkNavigation?.linkActivationChanged = nil
            markdownState.linkNavigation = newValue
            newValue?.linkActivationChanged = { [weak self] in
                self?.refreshMarkdownLinkPointer()
            }
            installMarkdownLinkPointer()
            refreshMarkdownLinkPointer()
            // The first presentation runs before the editor has a
            // navigation, so it couldn't show embeds yet.
            if changed { markdownSyntaxCache.presentationRefresh?() }
        }
    }

    private func installMarkdownLinkPointer() {
        guard markdownState.linkPointer == nil else { return }
        let interaction = UIPointerInteraction(delegate: self)
        addInteraction(interaction)
        markdownState.linkPointer = interaction
        // Synced text or a new presentation can move links without changing
        // the editor's size, which layout watches.
        NotificationCenter.default.addObserver(
            self, selector: #selector(markdownTextStorageDidProcessEditing),
            name: NSTextStorage.didProcessEditingNotification, object: textStorage)
    }

    @objc private func markdownTextStorageDidProcessEditing() {
        refreshMarkdownLinkPointer()
    }

    /// How often link regions were refreshed, for tests.
    var markdownLinkPointerRefreshes: Int { markdownState.linkPointerRefreshes }

    private func refreshMarkdownLinkPointer() {
        guard let pointer = markdownState.linkPointer else { return }
        markdownState.linkPointerRefreshes += 1
        pointer.invalidate()
    }

    /// Like the Mac: a rendered link opens even while editing. A link shown
    /// as source on the edited line takes the caret; Command opens it anyway.
    private func passiveNoteLink(at point: CGPoint,
                                 modifiers: UIKeyModifierFlags = []) -> NotebookLinkOccurrence? {
        let flags = modifiers.intersection([.command, .shift, .alternate, .control])
        guard markedTextRange == nil, markdownLinkNavigation?.openLink != nil,
              flags.isEmpty || flags == .command,
              let link = noteLink(at: point) else { return nil }
        if flags == .command { return link }
        return MarkdownLivePreview.conceals(
            link.range, in: (text ?? "") as NSString,
            snapshot: MarkdownLivePreview.snapshot(for: self)
        ) ? link : nil
    }

    /// Match the pointer to the visible label segment under it, including
    /// wrapped labels. Hidden destinations and trailing space remain text.
    func noteLinkPointerRegion(at point: CGPoint,
                               modifiers: UIKeyModifierFlags = []) -> UIPointerRegion? {
        guard window != nil, let link = passiveNoteLink(at: point, modifiers: modifiers) else {
            return nil
        }
        let labelRange: NSRange
        if link.form == .definition {
            labelRange = link.destinationRange
        } else if link.kind == .markdown {
            labelRange = NSRange(location: link.range.location + 1,
                                 length: (link.label ?? "").utf16.count)
        } else if link.label != nil {
            let start = NSMaxRange(link.destinationRange) + 1
            labelRange = NSRange(location: start, length: NSMaxRange(link.range) - 2 - start)
        } else { labelRange = link.destinationRange }
        guard let start = position(from: beginningOfDocument, offset: labelRange.location),
              let end = position(from: start, offset: labelRange.length),
              let range = textRange(from: start, to: end) else { return nil }
        for selection in selectionRects(for: range) {
            let rect = selection.rect.intersection(bounds)
            if !rect.isNull, rect.width > 1, rect.height > 0, rect.contains(point) {
                return UIPointerRegion(rect: rect, identifier: link.range.location)
            }
        }
        return nil
    }

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        noteLinkPointerRegion(at: request.location, modifiers: request.modifiers)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard interaction === markdownState.linkPointer,
              let current = noteLinkPointerRegion(at: CGPoint(x: region.rect.midX,
                                                              y: region.rect.midY)),
              current.identifier == region.identifier else { return nil }
        return UIPointerStyle(effect: .highlight(noteLinkPointerPreview(for: region.rect)),
                              shape: .roundedRect(region.rect, radius: 4))
    }

    /// With the editor itself as the preview, the whole note vanished while
    /// the pointer rested on a link, leaving only a misplaced fragment. An
    /// empty view over the link gives the highlight its place instead, and
    /// the link itself stays in the text.
    func noteLinkPointerPreview(for rect: CGRect) -> UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        return UITargetedPreview(
            view: UIView(frame: CGRect(origin: .zero, size: rect.size)),
            parameters: parameters,
            target: UIPreviewTarget(container: self,
                                    center: CGPoint(x: rect.midX, y: rect.midY)))
    }

    func insertNoteLink(_ change: MarkdownEditingChange, expected: String) -> Bool {
        guard isEditable, markedTextRange == nil, text.literallyEquals(expected),
              NSMaxRange(change.range) <= (text as NSString).length else { return false }
        markdownState.isApplyingCommand = true
        defer { markdownState.isApplyingCommand = false }
        becomeFirstResponder()
        undoManager?.beginUndoGrouping()
        selectedRange = change.range
        super.insertText(change.replacement)
        undoManager?.endUndoGrouping()
        let updated = (expected as NSString).replacingCharacters(
            in: change.range, with: change.replacement)
        if text == updated { selectedRange = updated.clampedSelection(change.selection) }
        delegate?.textViewDidChange?(self)
        return true
    }

    /// A link a text rule shows under the point, outside the paragraph
    /// being edited.
    func ruleLink(at point: CGPoint) -> URL? {
        guard markedTextRange == nil, markdownLinkNavigation?.openURL != nil,
              let position = closestPosition(to: point) else { return nil }
        let offset = self.offset(from: beginningOfDocument, to: position)
        for candidate in [offset, offset - 1] where candidate >= 0 {
            guard let link = MarkdownTextRulePresentation.link(at: candidate, in: self),
                  let start = self.position(from: beginningOfDocument, offset: link.range.location),
                  let end = self.position(from: start, offset: link.range.length),
                  let range = textRange(from: start, to: end),
                  selectionRects(for: range).contains(where: {
                      $0.rect.insetBy(dx: -4, dy: -4).contains(point)
                  }) else { continue }
            return URL(string: link.url)
        }
        return nil
    }

    private func noteLink(at point: CGPoint) -> NotebookLinkOccurrence? {
        guard let position = closestPosition(to: point) else { return nil }
        let offset = self.offset(from: beginningOfDocument, to: position)
        guard let link = NotebookLinkParser.parse(text ?? "").first(where: {
            !$0.isEmbed && NSLocationInRange(offset, $0.openingRange)
        }), let start = self.position(from: beginningOfDocument, offset: link.openingRange.location),
            let end = self.position(from: start, offset: link.openingRange.length),
            let range = textRange(from: start, to: end),
            selectionRects(for: range).contains(where: {
                $0.rect.insetBy(dx: -4, dy: -4).contains(point)
            }) else { return nil }
        return link
    }

    @discardableResult
    func performMarkdownCommand(_ command: MarkdownEditingCommand,
                                tableColumn: Int? = nil) -> Bool {
        if markdownCellController.isActive, !markdownCellController.forwarding {
            return markdownCellController.perform(command)
        }
        guard isEditable, markedTextRange == nil,
              !markdownState.isApplyingCommand else { return false }
        if command == .link, let request = markdownLinkNavigation?.requestLink {
            request(text ?? "", selectedRange)
            return true
        }
        if command == .includeFile, let request = markdownLinkNavigation?.requestFile {
            request(text ?? "", selectedRange)
            return true
        }
        let source = text ?? ""
        let syntaxResult = command == .toggleTask || command.headingLevel != nil
            ? markdownSyntaxCache.result(for: source) : nil
        guard let change = MarkdownEditingRules.change(
            for: command, text: source, selection: selectedRange,
            syntaxResult: syntaxResult, tableColumn: tableColumn
        ) else { return false }
        applyMarkdownChange(change)
        if command == .insertTable {
            markdownCellController.activateSourceSelection()
        }
        return true
    }

    private func applyMarkdownChange(_ change: MarkdownEditingChange) {
        let expected = ((text ?? "") as NSString).replacingCharacters(
            in: change.range, with: change.replacement
        )
        becomeFirstResponder()
        if (text ?? "").utf8.elementsEqual(expected.utf8) {
            selectedRange = expected.clampedSelection(change.selection)
            return
        }
        markdownState.isApplyingCommand = true
        defer { markdownState.isApplyingCommand = false }
        selectedRange = change.range
        super.insertText(change.replacement)
        if (text ?? "").utf8.elementsEqual(expected.utf8) {
            selectedRange = expected.clampedSelection(change.selection)
            scrollRangeToVisible(selectedRange)
        }
        // UIKit programmatic insertion does not consistently notify delegates.
        delegate?.textViewDidChange?(self)
    }

    /// Wraps the selection as a link when the user pastes a URL over it or
    /// types `[`. Returns false to leave the input to the text view.
    private func linkSelection(pasted: String?) -> Bool {
        guard isEditable, markedTextRange == nil, selectedRange.length > 0,
              !markdownState.isApplyingCommand,
              !markdownCellController.isActive else { return false }
        let source = text ?? ""
        let syntaxResult = markdownSyntaxCache.result(for: source)
        let change = if let pasted {
            MarkdownEditingRules.pastedLinkChange(
                text: source, selection: selectedRange, pasted: pasted,
                syntaxResult: syntaxResult)
        } else {
            MarkdownEditingRules.bracketChange(
                text: source, selection: selectedRange, syntaxResult: syntaxResult)
        }
        guard let change else { return false }
        applyMarkdownChange(change)
        return true
    }

    func toggleMarkdownTask(at location: Int) {
        guard isEditable, markedTextRange == nil else { return }
        let source = text ?? ""
        let syntaxResult = markdownSyntaxCache.result(for: source)
        guard let change = MarkdownEditingRules.toggleTask(
            text: source, at: location, syntaxResult: syntaxResult
        ) else { return }
        let selection = selectedRange
        markdownState.isApplyingCommand = true
        defer { markdownState.isApplyingCommand = false }
        selectedRange = change.range
        super.insertText(change.replacement)
        selectedRange = (text ?? "").clampedSelection(selection)
        delegate?.textViewDidChange?(self)
        let updated = text ?? ""
        if change.replacement == "[x]", !MarkdownEditingRules.hasOpenTask(
            in: updated, syntaxResult: markdownSyntaxCache.result(for: updated)
        ) {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        markdownDidToggleTask?()
    }

    func installMarkdownTaskTap() {
        installMarkdownLinkPointer()
        defer { refreshMarkdownLinkPointer() }
        guard markdownState.taskTap == nil else { return }
        let tap = UITapGestureRecognizer(
            target: self, action: #selector(tappedMarkdownTask(_:))
        )
        tap.delegate = self
        addGestureRecognizer(tap)
        markdownState.taskTap = tap
        let swipe = MarkdownListSwipe(
            target: self, action: #selector(swipedMarkdownListItem(_:))
        )
        swipe.delegate = self
        swipe.startsOnItem = { [weak self] in self?.listItemLocation(at: $0) != nil }
        swipe.moves = { [weak self] in self?.listItemIndentChange(at: $0, outdent: $1) != nil }
        addGestureRecognizer(swipe)
        panGestureRecognizer.require(toFail: swipe)
        markdownState.listSwipe = swipe
        accessibilityCustomActions = [UIAccessibilityCustomAction(
            name: String(localized: "Toggle Task"),
            target: self,
            selector: #selector(accessibilityToggleMarkdownTask(_:))
        )]
    }

    @objc private func accessibilityToggleMarkdownTask(
        _ action: UIAccessibilityCustomAction
    ) -> Bool {
        // The VoiceOver action stands in for tapping the checkbox.
        guard performMarkdownCommand(.toggleTask) else { return false }
        markdownDidToggleTask?()
        return true
    }

    /// Indents a list item by one level when it is swiped right and
    /// outdents it when swiped left, without moving the caret.
    @objc private func swipedMarkdownListItem(_ swipe: MarkdownListSwipe) {
        guard !markdownState.isApplyingCommand,
              let change = listItemIndentChange(at: swipe.start, outdent: swipe.distance < 0),
              let start = position(from: beginningOfDocument, offset: change.range.location),
              let end = position(from: start, offset: change.range.length),
              let range = textRange(from: start, to: end) else { return }
        let offset = contentOffset
        markdownState.isApplyingCommand = true
        defer { markdownState.isApplyingCommand = false }
        // The new spaces take the line's own style, not the caret's, so the
        // line keeps its height until the presentation refreshes.
        let typing = typingAttributes
        typingAttributes = textStorage.attributes(at: change.range.location, effectiveRange: nil)
        replace(range, withText: change.replacement)
        typingAttributes = typing
        selectedRange = (text ?? "").clampedSelection(change.selection)
        setContentOffset(offset, animated: false)
        delegate?.textViewDidChange?(self)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func listItemIndentChange(at point: CGPoint, outdent: Bool) -> MarkdownEditingChange? {
        guard let location = listItemLocation(at: point) else { return nil }
        let source = text ?? ""
        return MarkdownEditingRules.listItemIndentChange(
            text: source, at: location, selection: selectedRange, outdent: outdent,
            syntaxResult: markdownSyntaxCache.result(for: source)
        )
    }

    /// Near the caret, UIKit can start dragging it before a sideways
    /// swipe has traveled far enough to recognize.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === markdownState.listSwipe,
              let view = other.view else { return false }
        if view === self { return other is UILongPressGestureRecognizer }
        // Full-width Back and split view pans also wait for list swipes.
        return other is UIPanGestureRecognizer && isDescendant(of: view)
    }

    /// The source location of the list item at `point`, if a swipe there
    /// can move it.
    private func listItemLocation(at point: CGPoint) -> Int? {
        guard isEditable, markedTextRange == nil,
              !markdownCellController.isActive,
              // The left screen edge belongs to the system's Back swipe.
              convert(point, to: nil).x > 24,
              let position = closestPosition(to: point) else { return nil }
        let caret = caretRect(for: position)
        guard point.y >= caret.minY - 4, point.y <= caret.maxY + 4 else { return nil }
        let location = offset(from: beginningOfDocument, to: position)
        let source = text ?? ""
        return MarkdownEditingRules.startsListItem(
            text: source, at: location,
            syntaxResult: markdownSyntaxCache.result(for: source)
        ) ? location : nil
    }

    @objc private func tappedMarkdownTask(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: self)
        if let ring = markdownState.tappedRemoval {
            markdownState.tappedRemoval = nil
            let size = MarkdownHistoryMarks.ringHitSize
            markdownLinkNavigation?.removalTapped?(ring.removal, CGRect(
                x: ring.center.x + textContainerInset.left - size / 2 - contentOffset.x,
                y: ring.center.y + textContainerInset.top - size / 2 - contentOffset.y,
                width: size, height: size
            ))
            return
        }
        if let link = markdownState.tappedLink {
            markdownState.tappedLink = nil
            markdownLinkNavigation?.openLink?(link)
            return
        }
        if let url = markdownState.tappedRuleLink {
            markdownState.tappedRuleLink = nil
            markdownLinkNavigation?.openURL?(url)
            return
        }
        guard let checkbox = MarkdownPresentation.taskCheckbox(
            at: point, in: self
        ) else { return }
        toggleMarkdownTask(at: checkbox.range.location)
    }

    /// Whether the completion list was worked out for what the editor
    /// holds now. The cached snapshot is the one the list got, so while
    /// nothing changed the comparison doesn't read the whole note.
    private var hasCurrentLinkCompletion: Bool {
        guard let navigation = markdownLinkNavigation, navigation.hasLinkCompletion,
              markedTextRange == nil else { return false }
        let text = MarkdownPresentation.syntaxCache(for: self).textSnapshot(in: textStorage)
        return navigation.hasLinkCompletion(for: text, selection: selectedRange)
    }

    private var linkCompletionKeyCommands: [UIKeyCommand] {
        guard hasCurrentLinkCompletion else { return [] }
        let keys = [UIKeyCommand.inputDownArrow, UIKeyCommand.inputUpArrow,
                    UIKeyCommand.inputRightArrow, UIKeyCommand.inputLeftArrow,
                    "\r", UIKeyCommand.inputEscape]
        let commands = keys.map {
            let command = UIKeyCommand(input: $0, modifierFlags: [],
                action: #selector(handleLinkCompletionKey(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
        return commands
    }

    @objc private func handleLinkCompletionKey(_ sender: UIKeyCommand) {
        let command: String
        switch sender.input {
        case UIKeyCommand.inputDownArrow, UIKeyCommand.inputRightArrow: command = "next"
        case UIKeyCommand.inputUpArrow, UIKeyCommand.inputLeftArrow: command = "previous"
        case UIKeyCommand.inputEscape: command = "dismiss"
        default: command = "accept"
        }
        // UIKit can reuse commands it collected before the text changed.
        let current = hasCurrentLinkCompletion
        if current, markdownLinkNavigation?.completionCommand?(command) == true { return }
        switch sender.input {
        case "\r": if current { super.insertText("\n") } else { insertText("\n") }
        // A `](` list hides when nothing matches; the arrows still move the caret.
        case UIKeyCommand.inputDownArrow: moveCaret(.down)
        case UIKeyCommand.inputUpArrow: moveCaret(.up)
        case UIKeyCommand.inputRightArrow: moveCaret(.right)
        case UIKeyCommand.inputLeftArrow: moveCaret(.left)
        default: break
        }
    }

    private func moveCaret(_ direction: UITextLayoutDirection) {
        guard let current = selectedTextRange else { return }
        let backward = direction == .left || direction == .up
        let start = backward ? current.start : current.end
        if !current.isEmpty, direction == .left || direction == .right {
            selectedTextRange = textRange(from: start, to: start)
        } else if let target = position(from: start, in: direction, offset: 1) {
            selectedTextRange = textRange(from: target, to: target)
        }
    }

    override func deleteBackward() {
        guard markedTextRange == nil,
              let caret = MarkdownLivePreview.caretRevealingCollapsedLine(
                  deletingBackward: true, selection: selectedRange,
                  in: (text ?? "") as NSString,
                  collapsedLines: collapsedQuoteLines(in: textStorage)
              ) else { return super.deleteBackward() }
        selectedRange = NSRange(location: caret, length: 0)
        // UIKit does not always report a selection set in code.
        delegate?.textViewDidChangeSelection?(self)
    }

    override func insertText(_ text: String) {
        if text == "\n", hasCurrentLinkCompletion,
           markdownLinkNavigation?.completionCommand?("accept") == true { return }
        if !markdownState.isApplyingCommand, !markdownState.isPasting,
           !markdownCellController.forwarding {
            if text == "[", linkSelection(pasted: nil) { return }
            if text == "\t", performMarkdownCommand(.tableNextCell) { return }
            let command: MarkdownEditingCommand? = text == "\n"
                ? .continueLine : (text == "\t" ? .indent : nil)
            if let command, performMarkdownCommand(command) { return }
        }
        super.insertText(text)
    }

    /// TextKit lays out the empty line after a final line break with the
    /// last paragraph's style, so that line repeats the paragraph's space
    /// above. Below a heading the caret then sits far below where the
    /// first typed character appears. Show it where that character goes.
    override func caretRect(for position: UITextPosition) -> CGRect {
        let rect = super.caretRect(for: position)
        guard offset(from: beginningOfDocument, to: position)
            == textStorage.length else { return rect }
        return rect.offsetBy(
            dx: 0, dy: -MarkdownPresentation.repeatedEndLineGap(in: self)
        )
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !markdownCellController.forwarding { markdownCellController.end() }
        super.touchesBegan(touches, with: event)
    }

    /// Paste also takes a copied photo or file, which becomes an attachment.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), isEditable,
           markdownLinkNavigation?.prepareFileInclusion != nil,
           UIPasteboard.general.types.contains(where: { identifier in
               guard let type = UTType(identifier) else { return false }
               return !MarkdownFileTransfer.textTypes.contains(identifier)
                   && !type.isDynamic && type.conforms(to: .data)
           }) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        // A paste of several items (say, a URL and a photo) stays whole.
        if selectedRange.length > 0, UIPasteboard.general.numberOfItems == 1,
           let pasted = UIPasteboard.general.url?.absoluteString
            ?? UIPasteboard.general.string,
           linkSelection(pasted: pasted) { return }
        markdownState.isPasting = true
        defer { markdownState.isPasting = false }
        super.paste(sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        // Titles list the styles while ⌘ is held; the Mac shows the same
        // shortcuts in its Format menu.
        let commands: [(String, String, UIKeyModifierFlags, Selector)] = [
            (String(localized: "Indent"), "\t", [], #selector(indentMarkdown)),
            (String(localized: "Outdent"), "\t", .shift, #selector(outdentMarkdown)),
            (String(localized: "Bold"), "b", .command, #selector(boldMarkdown)),
            (String(localized: "Italic"), "i", .command, #selector(italicMarkdown)),
            (String(localized: "Strikethrough"), "x", [.command, .shift], #selector(strikethroughMarkdown)),
            (String(localized: "Highlight"), "e", [.command, .shift], #selector(highlightMarkdown)),
            (String(localized: "Inline Code"), "c", [.command, .shift], #selector(codeMarkdown)),
            (String(localized: "Link"), "k", .command, #selector(linkMarkdown)),
            (String(localized: "Heading"), "h", [.command, .shift], #selector(headingMarkdown)),
            (String(localized: "Check or Uncheck Task"), "t", [.command, .shift], #selector(toggleTaskMarkdown)),
        ]
        return linkCompletionKeyCommands + (super.keyCommands ?? []) + commands.map {
            title, input, flags, action in
            // Tab keeps no title: it is typing, not a menu command.
            let key = input == "\t"
                ? UIKeyCommand(input: input, modifierFlags: flags, action: action)
                : UIKeyCommand(title: title, action: action, input: input, modifierFlags: flags)
            key.wantsPriorityOverSystemBehavior = true
            return key
        }
    }

    @objc private func indentMarkdown() {
        if performMarkdownCommand(.tableNextCell) { return }
        if !performMarkdownCommand(.indent) { insertText("\t") }
    }
    @objc private func outdentMarkdown() {
        if !performMarkdownCommand(.tablePreviousCell) {
            _ = performMarkdownCommand(.outdent)
        }
    }
    @objc private func boldMarkdown() { _ = performMarkdownCommand(.bold) }
    @objc private func italicMarkdown() { _ = performMarkdownCommand(.italic) }
    @objc private func strikethroughMarkdown() { _ = performMarkdownCommand(.strikethrough) }
    @objc private func highlightMarkdown() { _ = performMarkdownCommand(.highlight) }
    @objc private func linkMarkdown() { _ = performMarkdownCommand(.link) }
    @objc private func headingMarkdown() { _ = performMarkdownCommand(.heading) }
    @objc private func codeMarkdown() { _ = performMarkdownCommand(.inlineCode) }
    @objc private func toggleTaskMarkdown() {
        _ = performMarkdownCommand(.toggleTask)
    }

    override func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // An image or file card handles its own taps and menu; placing the
        // caret there too would show its Markdown underneath.
        if gestureRecognizer.view === self, gestureRecognizer !== panGestureRecognizer,
           markdownEmbedOverlay(at: gestureRecognizer.location(in: self)) {
            return false
        }
        guard gestureRecognizer === markdownState.taskTap,
              let tap = gestureRecognizer as? UITapGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let point = tap.location(in: self)
        markdownState.tappedRemoval = markdownLinkNavigation?.removalTapped == nil
            ? nil : historyRemoval(at: point)
        markdownState.tappedLink = passiveNoteLink(at: point, modifiers: tap.modifierFlags)
        markdownState.tappedRuleLink = markdownState.tappedLink == nil
            ? ruleLink(at: point) : nil
        return MarkdownPresentation.taskCheckbox(at: point, in: self) != nil
            || markdownState.tappedLink != nil
            || markdownState.tappedRuleLink != nil
            || markdownState.tappedRemoval != nil
    }
}

/// A quick sideways swipe that starts on a list item. It waits for a
/// clear horizontal move, so a drag that turns vertical still scrolls and
/// a press and hold still moves the caret.
final class MarkdownListSwipe: UIGestureRecognizer {
    var startsOnItem: ((CGPoint) -> Bool)?
    /// Whether a swipe from the start point, outdenting when true, would
    /// change the text. A swipe that wouldn't leaves the touch to others.
    var moves: ((CGPoint, Bool) -> Bool)?
    private(set) var start = CGPoint.zero
    private(set) var distance: CGFloat = 0
    private var startTime: TimeInterval = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first, event.allTouches?.count == 1 else {
            state = .failed
            return
        }
        start = touch.location(in: view)
        startTime = touch.timestamp
        guard startsOnItem?(start) == true else {
            state = .failed
            return
        }
        // A stationary finger sends no move events. Give a deliberate
        // hold back to the caret even if the finger hasn't moved yet.
        perform(#selector(releaseHold), with: nil, afterDelay: 0.25, inModes: [.common])
    }

    @objc private func releaseHold() {
        if state == .possible, abs(distance) <= 10 { state = .failed }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: view)
        let dx = point.x - start.x, dy = abs(point.y - start.y)
        if dy > 12 || dy > 6 && dy > abs(dx) || touch.timestamp - startTime > 0.5 {
            state = .failed
            return
        }
        distance = dx
        if abs(dx) >= 32, abs(dx) > dy * 2 {
            guard moves?(start, dx < 0) != false else {
                state = .failed
                return
            }
            state = .recognized
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
    }

    override func reset() {
        NSObject.cancelPreviousPerformRequests(
            withTarget: self, selector: #selector(releaseHold), object: nil
        )
        distance = 0
    }
}

private final class MarkdownTextViewState: NSObject {
    var windowObservers: [NSObjectProtocol] = []
    var pendingKeyboardSelectionReveal = false
    var offsetBeforeDeactivation: CGPoint?

    isolated deinit {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }

    var appliedEndPadding: CGFloat?
    var naturalContentSize: CGSize?
    var bodyLineHeight = UIFont.systemFont(
        ofSize: MarkdownPresentation.defaultFontSize
    ).lineHeight
    weak var findPresentation: MarkdownEditorFindPresentation?
    var isFinding = false
    var isApplyingCommand = false
    var isPasting = false
    var reportedWindowAttachment = false
    var didAttachToWindow: (() -> Void)?
    var didLayout: (() -> Void)?
    let syntaxCache = MarkdownSyntaxCache()
    var taskTap: UITapGestureRecognizer?
    var listSwipe: MarkdownListSwipe?
    var tappedLink: NotebookLinkOccurrence?
    var tappedRuleLink: URL?
    var tappedRemoval: MarkdownHistoryMarks.Ring?
    var historyChanges = NoteHistoryChanges.none
    var timeCalculator = false
    var isReading = false
    var timeSums: [MarkdownTimeSum] = []
    var linkPointer: UIPointerInteraction?
    var linkPointerGeometry: [CGRect] = []
    var linkPointerInsets = UIEdgeInsets.zero
    var linkPointerRefreshes = 0
    weak var linkNavigation: MarkdownEditorNavigation?
    var layoutDelegate: MarkdownLayoutManagerDelegate?
    var viewportDelegate: MarkdownViewportLayoutDelegate?
    var titleHost: UIHostingController<AnyView>?
    var titleHeight: CGFloat = 0
    var maxTextWidth: CGFloat?
    var managesHorizontalInsets = false
}

/// Drags the app keeps for itself, such as a note on its way to a new
/// window, carry a link the open note must not paste. The app decides which
/// drags those are.
/// Files dragged from the notebook's own list are the exception: they
/// become references, as Include File writes them.
extension MarkdownEditor.Coordinator: UITextDropDelegate {
    func textDroppableView(
        _ textDroppableView: UIView & UITextDroppable,
        proposalForDrop drop: UITextDropRequest
    ) -> UITextDropProposal {
        let items = drop.dropSession.localDragSession?.items ?? []
        guard items.contains(where: MarkdownEditor.refusesDrop) else { return drop.suggestedProposal }
        let navigation = (textDroppableView as? MarkdownTextView)?.markdownLinkNavigation
        return navigation?.includeDraggedFiles?() != nil
            ? UITextDropProposal(operation: .copy) : UITextDropProposal(operation: .cancel)
    }
}

/// Pastes and drops both arrive here, one item at a time.
extension MarkdownEditor.Coordinator: UITextPasteDelegate {
    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        transform item: any UITextPasteItem
    ) {
        let provider = item.itemProvider
        guard let textView = textPasteConfigurationSupporting as? MarkdownTextView,
              let navigation = textView.markdownLinkNavigation else {
            item.setDefaultResult()
            return
        }
        if let type = MarkdownEditor.notebookItemType,
           provider.hasItemConformingToTypeIdentifier(type) {
            guard !includedDraggedFiles,
                  let references = navigation.includeDraggedFiles?(), !references.isEmpty else {
                item.setNoResult()
                return
            }
            includedDraggedFiles = true
            let joined = references.joined(separator: "\n")
            includedReferences.append(joined)
            item.setResult(string: joined)
            return
        }
        guard let type = MarkdownFileTransfer.fileType(of: provider),
              let include = navigation.prepareFileInclusion?() else {
            item.setDefaultResult()
            return
        }
        Task { @MainActor in
            if await MarkdownFileTransfer.hasRealText(provider) {
                item.setDefaultResult()
                return
            }
            let url: URL
            do {
                url = try await MarkdownFileTransfer.load(provider, as: type)
            } catch {
                navigation.reportError?(MarkdownFileTransfer.UnreadableFile())
                item.setNoResult()
                return
            }
            defer { MarkdownFileTransfer.removeTemporary([url]) }
            if let reference = await include([url]).first {
                includedReferences.append(reference)
                item.setResult(string: reference)
            } else {
                item.setNoResult()
            }
        }
    }

    /// References land on lines of their own, so each shows as an image
    /// or card.
    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        combineItemAttributedStrings itemStrings: [NSAttributedString],
        for textRange: UITextRange
    ) -> NSAttributedString {
        includedDraggedFiles = false
        var pending = includedReferences
        let generated = itemStrings.map { item in
            guard let index = pending.firstIndex(of: item.string) else { return false }
            pending.remove(at: index)
            return true
        }
        includedReferences = pending
        guard let textView = textPasteConfigurationSupporting as? UITextView,
              generated.contains(true) else {
            let combined = NSMutableAttributedString()
            itemStrings.forEach(combined.append)
            return combined
        }
        let start = textView.offset(from: textView.beginningOfDocument, to: textRange.start)
        let end = textView.offset(from: textView.beginningOfDocument, to: textRange.end)
        let range = NSRange(location: start, length: end - start)
        let text = textView.text ?? ""
        guard !generated.contains(false) else {
            // Text came along: references still get lines of their own.
            let combined = NSMutableAttributedString()
            for (index, (item, isReference)) in zip(itemStrings, generated).enumerated() {
                guard isReference else { combined.append(item); continue }
                // The text before and after this reference: neighbours in
                // the paste, or the note around the insertion at the ends.
                let before = combined.length > 0 ? combined.string
                    : (text as NSString).substring(to: range.location)
                let after = index + 1 < itemStrings.count ? itemStrings[index + 1].string
                    : (text as NSString).substring(from: NSMaxRange(range))
                var line = item.string
                if !before.isEmpty, !before.hasSuffix("\n") { line = "\n" + line }
                if !after.isEmpty, !after.hasPrefix("\n") { line += "\n" }
                combined.append(NSAttributedString(string: line))
            }
            return combined
        }
        return NSAttributedString(string: MarkdownFileTransfer.snippet(
            itemStrings.map(\.string), replacing: range, in: text))
    }
}

struct MarkdownEditor: UIViewRepresentable {
    @MainActor static var refusesDrop: (UIDragItem) -> Bool = { _ in false }
    /// The type of an item dragged from the notebook's own list.
    @MainActor static var notebookItemType: String?
    @Binding var text: String
    var isReadOnly = false
    /// Reading Mode: the open note, locked against edits. Unlike
    /// `isReadOnly`, it stays the live editor and can unlock in place.
    var isReading = false
    private var allowsEditing: Bool { !isReadOnly && !isReading }
    var editRevision: Data?
    var commitEdit: ((String, Data) throws -> MarkdownEditorCommit)?
    var commitNativeEdit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)?

    private var revisionedCommit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)? {
        if let commitNativeEdit { return commitNativeEdit }
        guard let commitEdit else { return nil }
        return { text, revision, _ in try commitEdit(text, revision) }
    }
    var onEditError: ((Error) -> Void)?
    var navigation: MarkdownEditorNavigation?
    var onBeginEditing: () -> Void
    var onEndEditing: () -> Void
    var onToggleTask: () -> Void
    var title: AnyView?
    var titleHeight: CGFloat
    var focusRequest: Int
    var fontSize: Double
    var fontFamily: EditorFontFamily
    var mode: MarkdownEditorMode
    var palette: MehPalette
    /// Lowercased names of every note, so links to a missing note can look
    /// different. Nil leaves all links alike.
    var knownLinkNames: Set<String>?
    var historyChanges: NoteHistoryChanges
    var timeCalculator: Bool
    /// Text rules to run in Live Preview, a Labs experiment.
    var textRules: [MarkdownTextRuleConfiguration]
    var noteTitle: String
    /// The latest problem of each rule, for a page that explains it.
    var onTextRuleProblems: (([UUID: MarkdownTextRuleError]) -> Void)?
    /// Off for small sample boxes, where formatting buttons only take room.
    var showsFormattingBar: Bool
    var initialPreviewPosition: MarkdownEditorPosition?
    var initialPreviewInsets: UIEdgeInsets?
    var initialPreviewOriginY: CGFloat?
    @AppStorage(EditorLineWidth.key, store: NotebookEditorPreferences.store)
    private var lineWidth = EditorLineWidth.standard

    private var maxTextWidth: CGFloat? {
        lineWidth.maxTextWidth(fontSize: fontSize, fontFamily: fontFamily)
    }

    init(
        text: Binding<String>,
        isReadOnly: Bool = false,
        isReading: Bool = false,
        editRevision: Data? = nil,
        commitEdit: ((String, Data) throws -> MarkdownEditorCommit)? = nil,
        commitNativeEdit: ((String, Data, NoteEditorTextChange?) throws -> MarkdownEditorCommit)? = nil,
        onEditError: ((Error) -> Void)? = nil,
        navigation: MarkdownEditorNavigation? = nil,
        onBeginEditing: @escaping () -> Void = {},
        onEndEditing: @escaping () -> Void = {},
        onToggleTask: @escaping () -> Void = {},
        title: AnyView? = nil,
        titleHeight: CGFloat = 0,
        focusRequest: Int = 0,
        fontSize: Double = 17,
        fontFamily: EditorFontFamily = .system,
        mode: MarkdownEditorMode = .source,
        palette: MehPalette = MehStyle.palette,
        knownLinkNames: Set<String>? = nil,
        historyChanges: NoteHistoryChanges = .none,
        timeCalculator: Bool = false,
        textRules: [MarkdownTextRuleConfiguration] = [],
        noteTitle: String = "",
        onTextRuleProblems: (([UUID: MarkdownTextRuleError]) -> Void)? = nil,
        showsFormattingBar: Bool = true,
        initialPreviewPosition: MarkdownEditorPosition? = nil,
        initialPreviewInsets: UIEdgeInsets? = nil,
        initialPreviewOriginY: CGFloat? = nil
    ) {
        _text = text
        self.isReadOnly = isReadOnly
        self.isReading = isReading
        self.editRevision = editRevision
        self.commitEdit = commitEdit
        self.commitNativeEdit = commitNativeEdit
        self.onEditError = onEditError
        self.navigation = navigation
        self.onBeginEditing = onBeginEditing
        self.onEndEditing = onEndEditing
        self.onToggleTask = onToggleTask
        self.title = title
        self.titleHeight = titleHeight
        self.focusRequest = focusRequest
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.mode = mode
        self.palette = palette
        self.knownLinkNames = knownLinkNames
        self.historyChanges = historyChanges
        self.timeCalculator = timeCalculator
        self.textRules = textRules
        self.noteTitle = noteTitle
        self.onTextRuleProblems = onTextRuleProblems
        self.showsFormattingBar = showsFormattingBar
        self.initialPreviewPosition = initialPreviewPosition
        self.initialPreviewInsets = initialPreviewInsets
        self.initialPreviewOriginY = initialPreviewOriginY
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = MarkdownTextView(usingTextLayoutManager: true)
        // Notes sit on paper. The hard edge effect would lay a white strip
        // under the bars, so let the text blur away instead.
        textView.topEdgeEffect.style = .soft
        textView.bottomEdgeEffect.style = .soft
        if let layoutManager = textView.textLayoutManager {
            textView.installMarkdownLayoutManagerDelegate(on: layoutManager)
        }

        textView.delegate = context.coordinator
        textView.textDropDelegate = context.coordinator
        textView.pasteDelegate = context.coordinator
        // Files and images too, which become attachments next to the note.
        let pasteConfiguration = textView.pasteConfiguration
            ?? UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier])
        pasteConfiguration.addAcceptableTypeIdentifiers([UTType.data.identifier])
        textView.pasteConfiguration = pasteConfiguration
        textView.isFindInteractionEnabled = true
        textView.keyboardLayoutGuide.usesBottomSafeArea = false
        textView.alwaysBounceVertical = true
        textView.text = text
        textView.allowsEditingTextAttributes = false
        textView.isEditable = allowsEditing
        textView.markdownIsReading = isReading
        textView.isSelectable = true
        textView.font = MarkdownPresentation.bodyFont(
            for: fontFamily,
            pointSize: MarkdownPresentation.normalizedFontSize(fontSize)
        )
        textView.textColor = .label
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(
            top: 18,
            left: 16,
            bottom: 18,
            right: 16
        )
        textView.textContainer.lineFragmentPadding = 4
        textView.markdownMaxTextWidth = maxTextWidth
        textView.accessibilityIdentifier = isReadOnly
            ? "note-history-preview" : "markdown-editor"
        MehStyle.palette = palette
        MarkdownPresentation.knownLinkNames = knownLinkNames
        // The first parse must already know whether underlines make headings.
        textView.markdownSyntaxCache.legacyTimeSums = timeCalculator
        // The first refresh runs the rules, so they need to be set already.
        textView.markdownSyntaxCache.textRules.onProblemsChange = onTextRuleProblems
        textView.markdownSyntaxCache.textRules.configurations = textRules
        textView.markdownSyntaxCache.textRules.noteTitle = noteTitle
        MarkdownPresentation.configure(
            textView,
            fontSize: fontSize,
            fontFamily: fontFamily,
            mode: mode
        )

        textView.markdownHistoryChanges = historyChanges
        textView.markdownTimeCalculator = timeCalculator
        context.coordinator.attachNavigation(to: textView)
        textView.updateMarkdownTitle(title, height: titleHeight)
        context.coordinator.applyInitialPreviewInsets(in: textView)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        // Folding iPhone Duo changes the size class while the editor stays.
        let isCompact = context.environment.horizontalSizeClass == .compact
        let dismissMode: UIScrollView.KeyboardDismissMode = isCompact ? .interactive : .none
        if textView.keyboardDismissMode != dismissMode {
            textView.keyboardDismissMode = dismissMode
        }
        // iPad keeps only the status bar clear (see NotebookStatusBarStrip);
        // the edge effect would also cover the floating buttons.
        let hidesTopEdge = !isCompact
        if textView.topEdgeEffect.isHidden != hidesTopEdge {
            textView.topEdgeEffect.isHidden = hidesTopEdge
        }
        context.coordinator.update(parent: self, textView: textView)
        (textView as? MarkdownTextView)?.markdownMaxTextWidth = maxTextWidth
        (textView as? MarkdownTextView)?.updateMarkdownTitle(
            title, height: titleHeight
        )
        context.coordinator.consumeFocusRequest(
            focusRequest, in: textView
        )
    }

    static func dismantleUIView(_ textView: UITextView, coordinator: Coordinator) {
        (textView as? MarkdownTextView)?.removeMarkdownTitleHost()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        /// References this paste or drop wrote, which go on lines of their
        /// own. Pasted text that only looks like one is left as it is.
        var includedReferences: [String] = []
        /// Whether this drop already wrote the dragged notebook files. One
        /// item carries the whole selection; any other stays empty.
        var includedDraggedFiles = false
        isolated deinit {
            // A replaced editor still owes its pending restore an answer,
            // which releases a link visit's preview. Answer after teardown.
            if let completion = pendingPositionCompletion {
                Task { @MainActor in completion() }
            }
        }

        var parent: MarkdownEditor
        private var displayedText: String
        private(set) var displayedRevision: Data?
        private var staleParentRevision: Data?
        private var hasUncommittedText = false
        private var isUpdating = false
        private var displayedFontSize: CGFloat
        private var handledFocusRequest: Int
        private var displayedFontFamily: EditorFontFamily
        private var displayedPalette: MehPalette
        private var displayedLinkNames: Set<String>?
        private var displayedMode: MarkdownEditorMode
        private var presentationRefreshScheduled = false
        private var pendingPosition: MarkdownEditorPosition?
        private var positionRestoreScheduled = false
        private var positionRestoreGeneration = 0
        private var pendingSearchMatch: NSRange?
        private var destinationHighlightRange: NSRange?
        private var destinationCenterGeometry: DestinationCenterGeometry?
        private struct VisibleRangeViewport: Equatable {
            var offset: CGFloat
            var size: CGSize
            var length: Int
        }
        private var visibleRangeRetry: (viewport: VisibleRangeViewport?, count: Int) = (nil, 0)
        private var visibleRangeRetryScheduled = false
        private var pendingPositionCompletion: (() -> Void)?
        private var pendingInitialPreviewPosition: MarkdownEditorPosition?
        private var initialPreviewGeometry: DestinationCenterGeometry?
        private var initialPreviewOriginY: CGFloat?

        private struct DestinationCenterGeometry: Equatable {
            let size: CGSize
            let adjustedInset: UIEdgeInsets
            let textContainerInset: UIEdgeInsets
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            cancelPositionRestore()
            (scrollView as? MarkdownTextView)?.forgetOffsetBeforeDeactivation()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let textView = scrollView as? UITextView else { return }
            reportVisibleRange(in: textView)
            reportCaret(in: textView)
        }

        func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
            guard let textView = scrollView as? UITextView else { return }
            reportCaret(in: textView)
        }

        private func reportCaret(in textView: UITextView) {
            guard let anchor = parent.navigation?.caretAnchor else { return }
            let insets = textView.adjustedContentInset
            let visibleBottom = textView.bounds.height - insets.bottom
            guard let end = textView.selectedTextRange?.end else {
                anchor.update(caret: nil, visibleTop: insets.top, visibleBottom: visibleBottom)
                return
            }
            let rect = textView.caretRect(for: end)
                .offsetBy(dx: -textView.contentOffset.x, dy: -textView.contentOffset.y)
            anchor.update(caret: rect, visibleTop: insets.top, visibleBottom: visibleBottom)
        }

        private func reportVisibleRange(in textView: UITextView) {
            guard let report = parent.navigation?.visibleRangeChanged else { return }
            let inset = textView.adjustedContentInset
            let bottom = max(inset.bottom, parent.navigation?.coveredBottomHeight ?? 0)
            let x = textView.textContainerInset.left + 8
            let top = textView.contentOffset.y + inset.top
            let bottomY = textView.contentOffset.y + textView.bounds.height - bottom
            guard let start = textView.closestPosition(to: CGPoint(x: x, y: top)),
                  let end = textView.closestPosition(to: CGPoint(
                      x: textView.bounds.width - 1, y: bottomY
                  )) else { return }
            // Before layout settles, a probe can land on the end of the
            // note. At the top that made History's jumper point up; at the
            // bottom it hid the jumper. Measure again once layout is done.
            // After three tries the estimate is the best there is.
            let endRect = textView.caretRect(for: end)
            let viewport = VisibleRangeViewport(
                offset: textView.contentOffset.y, size: textView.bounds.size,
                length: (textView.text as NSString).length
            )
            if visibleRangeRetry.viewport != viewport {
                visibleRangeRetry = (viewport, 0)
            }
            if endRect.minY > bottomY + max(endRect.height, 1) * 2,
               visibleRangeRetry.count < 3 {
                guard !visibleRangeRetryScheduled else { return }
                visibleRangeRetry.count += 1
                visibleRangeRetryScheduled = true
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self else { return }
                    self.visibleRangeRetryScheduled = false
                    guard let textView else { return }
                    textView.layoutIfNeeded()
                    self.reportVisibleRange(in: textView)
                }
                return
            }
            let lower = top <= textView.textContainerInset.top
                ? 0 : textView.offset(from: textView.beginningOfDocument, to: start)
            let upper = textView.offset(from: textView.beginningOfDocument, to: end)
            report(NSRange(location: lower, length: max(0, upper - lower)))
        }

        init(parent: MarkdownEditor) {
            self.parent = parent
            pendingInitialPreviewPosition = parent.initialPreviewPosition
            handledFocusRequest = parent.focusRequest
            displayedText = parent.text
            displayedMode = parent.mode
            displayedFontFamily = parent.fontFamily
            displayedPalette = parent.palette
            displayedLinkNames = parent.knownLinkNames
            displayedRevision = parent.editRevision
            displayedFontSize = MarkdownPresentation.normalizedFontSize(
                parent.fontSize
            )
        }

        func consumeFocusRequest(_ request: Int, in textView: UITextView) {
            guard request != handledFocusRequest else { return }
            handledFocusRequest = request
            // Wait for the hosting controller to remove the title text field.
            let caret = parent.navigation?.focusCaretLocation
            parent.navigation?.focusCaretLocation = nil
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.isEditable else { return }
                if let caret, caret <= ((textView.text ?? "") as NSString).length {
                    textView.selectedRange = NSRange(location: caret, length: 0)
                }
                _ = textView.becomeFirstResponder()
                if caret != nil { textView.scrollRangeToVisible(textView.selectedRange) }
            }
        }

        private func refreshTableCommands(in textView: UITextView) {
            guard let textView = textView as? MarkdownTextView else { return }
            parent.navigation?.tableCommands.scheduleRefresh(from: textView)
            parent.navigation?.headingCommands.scheduleRefresh(from: textView)
        }

        func attachNavigation(to textView: MarkdownTextView) {
            if parent.showsFormattingBar {
                textView.installMarkdownKeyboardToolbar(navigation: parent.navigation)
            } else {
                textView.inputAccessoryView = nil
            }
            textView.markdownFindPresentation = parent.navigation?.findPresentation
            textView.markdownDidEndEditing = { [weak self] in
                self?.parent.onEndEditing()
            }
            textView.markdownDidToggleTask = { [weak self] in
                self?.parent.onToggleTask()
            }
            textView.markdownCellController.onCompositionEnded = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.update(parent: self.parent, textView: textView)
            }
            installDestinationHighlightRendering(in: textView)
            textView.markdownDidLayout = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.restoreInitialPreviewIfNeeded(in: textView)
                self.centerDestinationIfGeometryChanged(in: textView)
                self.reportVisibleRange(in: textView)
            }
            refreshTableCommands(in: textView)
            parent.navigation?.prepareCommand = { [weak textView] command in
                textView?.preparedMarkdownCommand(command)
            }
            let navigation = parent.navigation
            parent.navigation?.prepareToLeave = { [weak self, weak textView] in
                guard let self, let textView else { return true }
                guard textView.markedTextRange == nil,
                      !textView.markdownCellController.hasMarkedText else { return false }
                textView.markdownCellController.end()
                self.textViewDidChange(textView)
                guard !self.hasUncommittedText else { return false }
                textView.isEditable = false
                return true
            }
            parent.navigation?.performCommand = { [weak textView] command in
                _ = (textView as? MarkdownTextView)?
                    .performMarkdownCommand(command)
            }
            parent.navigation?.resumeEditing = { [weak self, weak textView] in
                guard let self else { return }
                textView?.isEditable = self.parent.allowsEditing
            }
            parent.navigation?.setCovered = { [weak textView] covered in
                guard let textView else { return }
                // A hardware keyboard would otherwise keep typing into it.
                if covered { textView.resignFirstResponder() }
                textView.isHidden = covered
                // SwiftUI's host lists the text view for VoiceOver itself.
                textView.superview?.accessibilityElementsHidden = covered
            }
            parent.navigation?.focusEditor = { [weak textView] in
                guard let textView, textView.isEditable else { return }
                if !textView.becomeFirstResponder() {
                    DispatchQueue.main.async { [weak textView] in
                        guard let textView, textView.isEditable else { return }
                        _ = textView.becomeFirstResponder()
                    }
                }
            }
            parent.navigation?.captureHasEditingFocus = { [weak textView] in
                textView?.isFirstResponder == true
                    || textView?.markdownCellController.hasFocus == true
            }
            parent.navigation?.showFind = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.clearDestinationHighlight(in: textView)
                // The find navigator owns keyboard input while it is visible.
                // Resigning first removes the Markdown writing accessory.
                textView.markdownCellController.end()
                _ = textView.resignFirstResponder()
                textView.findInteraction?.presentFindNavigator(
                    showingReplace: false
                )
            }
            parent.navigation?.clearSearchMark = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.clearDestinationHighlight(in: textView)
            }
            parent.navigation?.presentNearLink = { [weak textView] occurrence, content in
                textView?.presentMarkdownPopover(for: occurrence, content: content) ?? false
            }
            parent.navigation?.revealSearchMatch = {
                [weak self, weak textView] range in
                guard let self, let textView else { return }
                self.scheduleSearchMatchReveal(range, in: textView)
            }
            parent.navigation?.capturePosition = { [weak self, weak textView] in
                guard let self, let textView else { return nil }
                return self.capturePosition(in: textView)
            }
            parent.navigation?.capturePositionRevision = { [weak self] in self?.displayedRevision }
            parent.navigation?.restorePosition = {
                [weak self, weak textView] position in
                guard let self, let textView else { return }
                self.schedulePositionRestore(position, in: textView)
            }
            parent.navigation?.restorePositionAndNotify = {
                [weak self, weak textView] position, completion in
                // SwiftUI can replace this editor before a visit restores it.
                // The caller still waits for the call to release its preview.
                guard let self, let textView else { return completion() }
                self.schedulePositionRestore(position, in: textView, completion: completion)
            }
            parent.navigation?.captureViewportInsets = { [weak textView] in
                guard let textView else { return nil }
                textView.layoutIfNeeded()
                return textView.adjustedContentInset
            }
            parent.navigation?.captureViewportOriginY = { [weak textView] in
                guard let textView, let window = textView.window else { return nil }
                return textView.convert(textView.bounds, to: window).minY
            }
            textView.markdownLinkNavigation = navigation
            navigation?.addLinkInsertion(textView) { [weak self] in self?.displayedRevision }
            textView.markdownDidAttachToWindow = { [weak navigation] in
                navigation?.didAttach()
            }
        }

        /// Locks or unlocks the note for Reading Mode.
        private func applyEditing(to textView: UITextView) {
            textView.isEditable = parent.allowsEditing
            guard let nativeView = textView as? MarkdownTextView,
                  nativeView.markdownIsReading != parent.isReading else { return }
            nativeView.markdownIsReading = parent.isReading
            if parent.isReading { textView.resignFirstResponder() }
            // Live Preview reveals the caret's line only while editing.
            schedulePresentationRefresh(for: textView)
        }

        func update(parent: MarkdownEditor, textView: UITextView) {
            if parent.isReadOnly,
               parent.initialPreviewPosition != self.parent.initialPreviewPosition
                || parent.initialPreviewInsets != self.parent.initialPreviewInsets
                || parent.initialPreviewOriginY != self.parent.initialPreviewOriginY {
                pendingInitialPreviewPosition = parent.initialPreviewPosition
                textView.setNeedsLayout()
            }
            self.parent = parent
            (textView as? MarkdownTextView)?.markdownHistoryChanges = parent.historyChanges
            if let nativeView = textView as? MarkdownTextView,
               nativeView.markdownTimeCalculator != parent.timeCalculator {
                // Underline headings come and go with the calculator.
                nativeView.markdownTimeCalculator = parent.timeCalculator
                schedulePresentationRefresh(for: textView)
            }
            if let nativeView = textView as? MarkdownTextView {
                let rules = nativeView.markdownSyntaxCache.textRules
                rules.onProblemsChange = parent.onTextRuleProblems
                rules.noteTitle = parent.noteTitle
                if rules.configurations != parent.textRules {
                    let wasEmpty = rules.configurations.isEmpty
                    rules.configurations = parent.textRules
                    // The first rule switches the rules on in the next refresh.
                    if wasEmpty || parent.textRules.isEmpty {
                        schedulePresentationRefresh(for: textView)
                    }
                }
            }
            applyInitialPreviewInsets(in: textView)
            // SwiftUI can retain the native view while a navigation visit or
            // History changes its owner. Selection reporting uses the updated
            // parent, so insertion and toolbar callbacks must follow it too.
            if let nativeView = textView as? MarkdownTextView,
               nativeView.markdownLinkNavigation !== parent.navigation {
                attachNavigation(to: nativeView)
                if nativeView.window != nil { parent.navigation?.didAttach() }
            }
            if textView.isFirstResponder,
               (textView as? MarkdownTextView)?.markdownIsReading != parent.isReading {
                // Changing the keyboard's bars makes UIKit lay out the
                // toolbar and size the items this update adds, such as
                // Speaker Mode's island. Inside the update, that sizing never
                // finishes with a hardware keyboard on iPad, so the note
                // locks or unlocks just after. The rest of the update runs
                // again then, so a table cell ends once the note is locked.
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    applyEditing(to: textView)
                    update(parent: self.parent, textView: textView)
                }
            } else {
                applyEditing(to: textView)
            }
            guard textView.markedTextRange == nil,
                  !((textView as? MarkdownTextView)?.markdownCellController.hasMarkedText ?? false)
            else { return }
            (textView as? MarkdownTextView)?.markdownCellController.synchronize(mode: parent.mode)

            let fontSize = MarkdownPresentation.normalizedFontSize(
                parent.fontSize
            )
            if displayedFontSize != fontSize
                || displayedFontFamily != parent.fontFamily
                || displayedPalette != parent.palette
                || displayedMode != parent.mode {
                // A new palette changes no text, so no line would redraw
                // its decorations in the new colors on its own.
                let paletteChanged = displayedPalette != parent.palette
                displayedMode = parent.mode
                displayedFontSize = fontSize
                displayedFontFamily = parent.fontFamily
                displayedPalette = parent.palette
                MehStyle.palette = parent.palette
                schedulePresentationRefresh(for: textView)
                if paletteChanged {
                    (textView as? MarkdownTextView)?.redrawMarkdownDecorations()
                }
            }
            if displayedLinkNames != parent.knownLinkNames {
                // Links change look without any text changing.
                displayedLinkNames = parent.knownLinkNames
                MarkdownPresentation.knownLinkNames = parent.knownLinkNames
                schedulePresentationRefresh(for: textView)
            }
            guard !hasUncommittedText else { return }

            if parent.revisionedCommit != nil, let revision = parent.editRevision,
               revision == displayedRevision {
                // A local commit or an earlier replacement already installed
                // this state. Avoid scanning the entire native/model buffer.
                acceptParentRevision(revision)
                schedulePendingSearchMatchReveal(in: textView)
                schedulePendingPositionRestore(in: textView)
                return
            }

            if textView.text.utf8.elementsEqual(parent.text.utf8) {
                displayedText = textView.text
                acceptParentRevision(parent.editRevision)
                schedulePendingSearchMatchReveal(in: textView)
                schedulePendingPositionRestore(in: textView)
                return
            }

            if let staleParentRevision,
               parent.editRevision == staleParentRevision {
                return
            }
            staleParentRevision = nil

            replaceDisplayedText(
                with: parent.text,
                revision: parent.editRevision,
                in: textView
            )
            schedulePendingSearchMatchReveal(in: textView)
            schedulePendingPositionRestore(in: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdating else { return }
            refreshTableCommands(in: textView)
            reportLinkSelection(in: textView)
            if parent.mode == .livePreview {
                (textView as? MarkdownTextView)?.markdownCellController
                    .activateRenderedTableSelection()
                schedulePresentationRefresh(for: textView)
            } else if MarkdownPresentation.syntaxCache(for: textView).hasUnclosedCode {
                schedulePresentationRefresh(for: textView)
            }
            schedulePendingSearchMatchReveal(in: textView)
            schedulePendingPositionRestore(in: textView)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdating, textView.markedTextRange == nil else { return }
            defer { reportLinkSelection(in: textView) }
            refreshTableCommands(in: textView)
            clearDestinationHighlight(in: textView)
            defer {
                schedulePendingSearchMatchReveal(in: textView)
                schedulePendingPositionRestore(in: textView)
            }
            let nativeText = MarkdownPresentation.syntaxCache(for: textView)
                .textSnapshot(in: textView.textStorage)
            guard !displayedText.literallyEquals(nativeText) else {
                MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
                return
            }

            guard let commitEdit = parent.revisionedCommit,
                  let baseRevision = displayedRevision else {
                displayedText = nativeText
                MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
                parent.text = nativeText
                schedulePresentationRefresh(for: textView)
                return
            }

            do {
                let cache = MarkdownPresentation.syntaxCache(for: textView)
                let commit = try commitEdit(
                    nativeText, baseRevision,
                    cache.nativeTextChange(in: textView.textStorage)
                )
                cache.acknowledgeNativeText()
                hasUncommittedText = false
                staleParentRevision = baseRevision
                if nativeText.literallyEquals(commit.text) {
                    displayedText = nativeText
                    displayedRevision = commit.revision
                    schedulePresentationRefresh(for: textView)
                } else {
                    replaceDisplayedText(
                        with: commit.text,
                        revision: commit.revision,
                        in: textView
                    )
                }
            } catch {
                hasUncommittedText = true
                parent.onEditError?(error)
            }
        }

        private func reportLinkSelection(in textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            reportCaret(in: textView)
            let text = MarkdownPresentation.syntaxCache(for: textView)
                .textSnapshot(in: textView.textStorage)
            let selection = textView.selectedRange
            let editing = textView.isFirstResponder
            let navigation = parent.navigation
            DispatchQueue.main.async { [weak navigation] in
                navigation?.selectionChanged?(text, selection, editing)
            }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let link = NotebookLinkParser.parse(textView.text ?? "").first {
                !$0.isEmbed && (NSIntersectionRange($0.range, range).length > 0
                    || NSLocationInRange(range.location, $0.range))
            }
            guard let link else { return UIMenu(children: suggestedActions) }
            let action = UIAction(title: String(localized: "Open Linked Note"),
                                  image: UIImage(systemName: "link")) {
                [weak navigation = parent.navigation] _ in
                navigation?.openLink?(link)
            }
            return UIMenu(children: [action] + suggestedActions)
        }

        private func scheduleSearchMatchReveal(
            _ range: NSRange,
            in textView: UITextView
        ) {
            cancelPositionRestore()
            parent.navigation?.searchLandingPosition = nil
            pendingSearchMatch = range
            schedulePendingSearchMatchReveal(in: textView)
        }

        private func schedulePendingSearchMatchReveal(
            in textView: UITextView
        ) {
            guard textView.markedTextRange == nil,
                  let range = pendingSearchMatch else { return }
            pendingSearchMatch = nil
            (textView as? MarkdownTextView)?.markdownCellController.end()
            let selection = textView.text.clampedSelection(range)
            if textView.window?.endEditing(false) != true {
                _ = textView.resignFirstResponder()
            }
            textView.selectedRange = selection
            textView.scrollRangeToVisible(selection)
            setDestinationHighlight(selection, in: textView)
            centerDestination(selection, in: textView)
        }

        private func installDestinationHighlightRendering(
            in textView: UITextView
        ) {
            guard let layoutManager = textView.textLayoutManager else { return }
            let baseValidator = layoutManager.renderingAttributesValidator
            layoutManager.renderingAttributesValidator = {
                [weak self] manager, fragment in
                baseValidator?(manager, fragment)
                self?.applyDestinationHighlight(
                    to: manager, fragment: fragment
                )
            }
        }

        private func applyDestinationHighlight(
            to layoutManager: NSTextLayoutManager,
            fragment: NSTextLayoutFragment
        ) {
            guard let highlight = destinationHighlightRange,
                  highlight.length > 0,
                  let fragmentRange = MarkdownEditorDestinationHighlight
                    .nsRange(for: fragment.rangeInElement, in: layoutManager)
            else { return }
            let intersection = NSIntersectionRange(highlight, fragmentRange)
            guard intersection.length > 0,
                  let textRange = MarkdownEditorDestinationHighlight.textRange(
                    for: intersection, in: layoutManager
                  ) else { return }
            layoutManager.addRenderingAttribute(
                .backgroundColor,
                value: MehStyle.destinationHighlighter,
                for: textRange
            )
        }

        private func setDestinationHighlight(
            _ range: NSRange,
            in textView: UITextView
        ) {
            clearDestinationHighlight(in: textView)
            guard range.length > 0 else { return }
            destinationHighlightRange = range
            destinationCenterGeometry = nil
            if let layoutManager = textView.textLayoutManager,
               let textRange = MarkdownEditorDestinationHighlight.textRange(
                for: range, in: layoutManager
               ) {
                layoutManager.addRenderingAttribute(
                    .backgroundColor,
                    value: MehStyle.destinationHighlighter,
                    for: textRange
                )
            }
            textView.setNeedsDisplay()
        }

        private func clearDestinationHighlight(in textView: UITextView) {
            guard let range = destinationHighlightRange else {
                destinationCenterGeometry = nil
                parent.navigation?.searchLandingPosition = nil
                return
            }
            destinationHighlightRange = nil
            destinationCenterGeometry = nil
            parent.navigation?.searchLandingPosition = nil
            MarkdownEditorDestinationHighlight.invalidate(
                range, in: textView as? MarkdownTextView
            )
            textView.setNeedsDisplay()
        }

        private func centerDestinationIfGeometryChanged(
            in textView: UITextView
        ) {
            guard let range = destinationHighlightRange else { return }
            let geometry = centerGeometry(for: textView)
            guard destinationCenterGeometry != geometry else { return }
            centerDestination(range, in: textView)
        }

        private func centerDestination(
            _ range: NSRange,
            in textView: UITextView
        ) {
            textView.layoutIfNeeded()
            guard let start = textView.position(
                from: textView.beginningOfDocument,
                offset: range.location
            ) else { return }
            // TextKit 2 places text far from the viewport by estimate, and
            // a long note can be thousands of points taller than estimated.
            // Lay out everything above the target, then measure again after
            // scrolling until the target stays put.
            if let layoutManager = textView.textLayoutManager,
               let contentManager = layoutManager.textContentManager,
               let end = contentManager.location(
                   contentManager.documentRange.location,
                   offsetBy: range.location
               ),
               let above = NSTextRange(
                   location: contentManager.documentRange.location, end: end
               ) {
                layoutManager.ensureLayout(for: above)
            }
            let inset = textView.adjustedContentInset
            let visibleHeight = max(
                0, textView.bounds.height - inset.top - inset.bottom
            )
            guard visibleHeight > 0 else { return }
            destinationCenterGeometry = centerGeometry(for: textView)
            for _ in 0..<4 {
                let targetRect = textView.caretRect(for: start)
                let minimumY = -inset.top
                let maximumY = max(
                    minimumY,
                    textView.contentSize.height - textView.bounds.height
                        + inset.bottom
                )
                let targetY = min(
                    maximumY,
                    max(
                        minimumY,
                        targetRect.midY - inset.top - visibleHeight / 2
                    )
                )
                guard abs(textView.contentOffset.y - targetY) > 0.5 else {
                    break
                }
                textView.setContentOffset(
                    CGPoint(x: textView.contentOffset.x, y: targetY),
                    animated: false
                )
                textView.layoutIfNeeded()
            }
            parent.navigation?.searchLandingPosition = capturePosition(
                in: textView
            )
        }

        private func centerGeometry(
            for textView: UITextView
        ) -> DestinationCenterGeometry {
            DestinationCenterGeometry(
                size: textView.bounds.size,
                adjustedInset: textView.adjustedContentInset,
                textContainerInset: textView.textContainerInset
            )
        }

        private func capturePosition(
            in textView: UITextView
        ) -> MarkdownEditorPosition? {
            guard textView.markedTextRange == nil else { return nil }
            let source = textView.text ?? ""
            let selection = source.clampedSelection(textView.selectedRange)
            let visibleBounds = textView.bounds
            let point = CGPoint(
                x: visibleBounds.minX + textView.textContainerInset.left
                    + textView.textContainer.lineFragmentPadding + 1,
                y: visibleBounds.minY + 1
            )
            let rawAnchor: Int
            if let textPosition = textView.closestPosition(to: point) {
                rawAnchor = textView.offset(
                    from: textView.beginningOfDocument,
                    to: textPosition
                )
            } else {
                rawAnchor = selection.location
            }
            let anchor = source.clampedSelection(
                NSRange(location: rawAnchor, length: 0)
            ).location
            let offset = localCaretRect(at: anchor, in: textView)
                .map { Double($0.minY - visibleBounds.minY) } ?? 0
            return MarkdownEditorPosition(
                selection: selection,
                scrollAnchor: anchor,
                scrollAnchorOffset: offset.isFinite ? offset : 0
            )
        }

        func applyInitialPreviewInsets(in textView: UITextView) {
            guard parent.isReadOnly, let insets = parent.initialPreviewInsets else { return }
            textView.contentInsetAdjustmentBehavior = .never
            if textView.contentInset != insets { textView.contentInset = insets }
            textView.scrollIndicatorInsets = insets
        }

        private func restoreInitialPreviewIfNeeded(in textView: UITextView) {
            guard parent.isReadOnly, let window = textView.window,
                  textView.bounds.width > 0,
                  textView.bounds.height > 0,
                  let position = parent.initialPreviewPosition else { return }
            let origin = textView.convert(textView.bounds, to: window).minY
            let geometry = centerGeometry(for: textView)
            guard pendingInitialPreviewPosition != nil
                    || initialPreviewGeometry != geometry || initialPreviewOriginY != origin
            else { return }
            // A lazy navigation preview must be positioned before its first
            // paint, including the outgoing screen during a link push.
            pendingInitialPreviewPosition = nil
            initialPreviewGeometry = geometry
            initialPreviewOriginY = origin
            applyPreviewPosition(position, origin: origin, in: textView)
        }

        private func applyPreviewPosition(_ position: MarkdownEditorPosition,
                                          origin: CGFloat, in textView: UITextView) {
            cancelPositionRestore()
            let offset = parent.initialPreviewOriginY.map { $0 - origin } ?? 0
            let previewPosition = MarkdownEditorPosition(
                selection: position.selection, scrollAnchor: position.scrollAnchor,
                scrollAnchorOffset: position.scrollAnchorOffset + Double(offset)
            )
            restore(previewPosition, generation: positionRestoreGeneration,
                    in: textView, completion: nil, immediately: true)
        }

        private func cancelPositionRestore() {
            positionRestoreGeneration &+= 1
            pendingPosition = nil
            let completion = pendingPositionCompletion
            pendingPositionCompletion = nil
            // An explicit scroll, focus, or reveal owns the new viewport.
            // A canceled restoration must still release its retained preview.
            completion?()
        }

        private func schedulePositionRestore(
            _ position: MarkdownEditorPosition,
            in textView: UITextView,
            completion: (() -> Void)? = nil
        ) {
            cancelPositionRestore()
            pendingPosition = position
            if let completion {
                let generation = positionRestoreGeneration
                var completed = false
                pendingPositionCompletion = { [weak self] in
                    guard !completed else { return }
                    completed = true
                    if self?.positionRestoreGeneration == generation {
                        self?.pendingPositionCompletion = nil
                    }
                    completion()
                }
            }
            schedulePendingPositionRestore(in: textView)
        }

        private func schedulePendingPositionRestore(in textView: UITextView) {
            guard pendingPosition != nil, !positionRestoreScheduled else {
                return
            }
            positionRestoreScheduled = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.positionRestoreScheduled = false
                guard let textView, textView.markedTextRange == nil,
                      let position = self.pendingPosition else { return }
                let completion = self.pendingPositionCompletion
                self.pendingPosition = nil
                self.restore(
                    position,
                    generation: self.positionRestoreGeneration,
                    in: textView,
                    completion: completion
                )
            }
        }

        private func restore(
            _ position: MarkdownEditorPosition,
            generation: Int,
            in textView: UITextView,
            completion: (() -> Void)?,
            immediately: Bool = false
        ) {
            let source = textView.text ?? ""
            let selection = source.clampedSelection(position.selection)
            let anchor = source.clampedSelection(
                NSRange(location: position.scrollAnchor, length: 0)
            ).location

            textView.layoutIfNeeded()
            if let layoutManager = textView.textLayoutManager,
               let contentManager = layoutManager.textContentManager {
                // A newly launched editor initially exposes a provisional
                // TextKit extent. Materialize the document before positioning
                // the saved anchor so clamping uses the real scroll range.
                layoutManager.ensureLayout(for: contentManager.documentRange)
            }
            textView.selectedRange = selection
            textView.scrollRangeToVisible(
                NSRange(location: anchor, length: 0)
            )
            textView.setNeedsLayout()
            textView.layoutIfNeeded()
            if immediately {
                finishRestore(position, generation: generation, attemptsRemaining: 0,
                              in: textView, completion: completion)
                return
            }
            // TextKit 2 can expose an estimated contentSize until a scroll
            // reaches that provisional extent. Apply the offset after this
            // layout turn, then converge again if the anchor misses its saved
            // viewport coordinate as more content is materialized.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                guard textView.markedTextRange == nil else {
                    guard generation == self.positionRestoreGeneration else {
                        return
                    }
                    self.pendingPosition = position
                    self.pendingPositionCompletion = completion
                    return
                }
                self.finishRestore(
                    position,
                    generation: generation,
                    attemptsRemaining: 2,
                    in: textView,
                    completion: completion
                )
            }
        }

        private func finishRestore(
            _ position: MarkdownEditorPosition,
            generation: Int,
            attemptsRemaining: Int,
            in textView: UITextView,
            completion: (() -> Void)?
        ) {
            guard generation == positionRestoreGeneration else { return }
            let source = textView.text ?? ""
            let anchor = source.clampedSelection(
                NSRange(location: position.scrollAnchor, length: 0)
            ).location
            textView.layoutIfNeeded()

            guard let anchorRect = localCaretRect(at: anchor, in: textView)
            else { completion?(); return }
            let offset = position.scrollAnchorOffset.isFinite
                ? CGFloat(position.scrollAnchorOffset) : 0
            let insets = textView.adjustedContentInset
            let minimumY = -insets.top
            let maximumY = max(
                minimumY,
                textView.contentSize.height - textView.bounds.height
                    + insets.bottom
            )
            let desiredY = anchorRect.minY - offset
            textView.setContentOffset(
                CGPoint(
                    x: textView.contentOffset.x,
                    y: min(maximumY, max(minimumY, desiredY))
                ),
                animated: false
            )
            let restoredOffset = anchorRect.minY - textView.bounds.minY
            guard attemptsRemaining > 0,
                  abs(restoredOffset - offset) > 1 else {
                // The incoming live editor may now replace the retained
                // navigation preview without exposing its initial offset.
                completion?()
                return
            }
            textView.setNeedsLayout()
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView,
                      generation == self.positionRestoreGeneration else {
                    return
                }
                guard textView.markedTextRange == nil else {
                    self.pendingPosition = position
                    self.pendingPositionCompletion = completion
                    return
                }
                textView.layoutIfNeeded()
                self.finishRestore(
                    position,
                    generation: generation,
                    attemptsRemaining: attemptsRemaining - 1,
                    in: textView,
                    completion: completion
                )
            }
        }

        private func localCaretRect(
            at location: Int,
            in textView: UITextView
        ) -> CGRect? {
            guard let position = textView.position(
                from: textView.beginningOfDocument,
                offset: location
            ) else { return nil }
            let rect = textView.caretRect(for: position)
            guard rect.minX.isFinite, rect.minY.isFinite else { return nil }
            return rect
        }

        private func acceptParentRevision(_ revision: Data?) {
            guard revision != staleParentRevision else { return }
            staleParentRevision = nil
            displayedRevision = revision
        }

        private func schedulePresentationRefresh(for textView: UITextView) {
            guard !presentationRefreshScheduled else { return }
            presentationRefreshScheduled = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.presentationRefreshScheduled = false
                guard let textView, textView.markedTextRange == nil else {
                    return
                }
                MarkdownPresentation.refresh(
                    textView,
                    fontSize: self.parent.fontSize,
                    fontFamily: self.parent.fontFamily,
                    mode: self.parent.mode
                )
            }
        }

        private func replaceDisplayedText(
            with newText: String,
            revision: Data?,
            in textView: UITextView
        ) {
            clearDestinationHighlight(in: textView)
            let oldText = textView.text ?? ""
            let selection = MarkdownEditorSelection.map(
                textView.selectedRange,
                from: oldText,
                to: newText
            )

            isUpdating = true
            defer { isUpdating = false }
            let oldRange = NSRange(
                location: 0,
                length: (oldText as NSString).length
            )
            textView.textStorage.replaceCharacters(in: oldRange, with: newText)

            textView.selectedRange = selection
            refreshTableCommands(in: textView)
            MarkdownPresentation.syntaxCache(for: textView).acknowledgeNativeText()
            displayedText = newText
            displayedRevision = revision
            hasUncommittedText = false
            // Native undo ranges refer to the replaced buffer. Clear them only
            // for external replacements; later local edits start a fresh chain.
            // UIKit can replace its private undo manager while text storage is
            // changed, so do not balance registration calls across this edit.
            textView.undoManager?.removeAllActions()
            MarkdownPresentation.refresh(
                textView,
                fontSize: parent.fontSize,
                fontFamily: parent.fontFamily,
                mode: parent.mode
            )
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onBeginEditing()
            cancelPositionRestore()
            schedulePresentationRefresh(for: textView)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            // Moving into a table cell keeps editing the same note.
            if let textView = textView as? MarkdownTextView,
               !textView.markdownCellController.isActive {
                textView.markdownDidEndEditing?()
            }
            MarkdownPresentation.refresh(
                textView,
                fontSize: parent.fontSize,
                fontFamily: parent.fontFamily,
                mode: parent.mode
            )
        }
    }
}
#endif

/// Live Preview draws its decorations line by line: each line's fragment
/// paints the bullets, checkboxes, rules, panels and marks beside its own
/// text, so they move with the text when TextKit moves the line.
extension MarkdownTextView {
#if os(iOS)
    fileprivate var markdownLayoutDelegate: MarkdownLayoutManagerDelegate? {
        get { markdownState.layoutDelegate }
        set { markdownState.layoutDelegate = newValue }
    }
    fileprivate var markdownViewportDelegate: MarkdownViewportLayoutDelegate? {
        get { markdownState.viewportDelegate }
        set { markdownState.viewportDelegate = newValue }
    }
#endif

    func installMarkdownLayoutManagerDelegate(
        on layoutManager: NSTextLayoutManager
    ) {
        if !(layoutManager.textSelectionNavigation is MarkdownSelectionNavigation) {
            layoutManager.textSelectionNavigation = MarkdownSelectionNavigation(
                dataSource: layoutManager
            )
        }
        let viewportController = layoutManager.textViewportLayoutController
        if let base = viewportController.delegate,
           !(base is MarkdownViewportLayoutDelegate) {
            let delegate = MarkdownViewportLayoutDelegate(textView: self, forwardingTo: base)
            markdownViewportDelegate = delegate
            viewportController.delegate = delegate
        }
        if let installed = markdownLayoutDelegate, layoutManager.delegate === installed {
            return
        }
        let fragmentSelector = NSSelectorFromString(
            "textLayoutManager:textLayoutFragmentForLocation:inTextElement:"
        )
        if layoutManager.delegate?.responds(to: fragmentSelector) == true {
            assertionFailure(
                "Cannot replace an existing TextKit 2 fragment factory"
            )
            return
        }
        let delegate = MarkdownLayoutManagerDelegate(
            textView: self,
            forwardingTo: layoutManager.delegate
        )
        markdownLayoutDelegate = delegate
        layoutManager.delegate = delegate
        // Lines laid out before this draw without their decorations.
        layoutManager.invalidateLayout(for: layoutManager.documentRange)
    }

    /// Redraws the decorations of the lines in `range`, or of every line,
    /// after a change that moves no text, such as a new palette or sum.
    /// On the Mac each visible line keeps its drawing in a view of its own,
    /// which laying the line out again does not redraw.
    func redrawMarkdownDecorations(for range: NSTextRange? = nil) {
        guard let range, let layoutManager = textLayoutManager else {
            redraw(self, in: nil)
            return
        }
        var lines = CGRect.null
        layoutManager.enumerateTextLayoutFragments(from: range.location) { line in
            guard lines.isNull
                || line.rangeInElement.location.compare(range.endLocation) == .orderedAscending
            else { return false }
            lines = lines.union(line.layoutFragmentFrame)
            return true
        }
#if os(macOS)
        let origin = textContainerOrigin
#else
        let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
#endif
        redraw(self, in: lines.offsetBy(dx: origin.x, dy: origin.y))
    }

#if os(macOS)
    private func redraw(_ view: NSView, in rect: CGRect?) {
        if let rect, !convert(view.bounds, from: view).intersects(rect) { return }
        view.needsDisplay = true
        view.subviews.forEach { redraw($0, in: rect) }
    }
#else
    private func redraw(_ view: UIView, in rect: CGRect?) {
        if let rect, !convert(view.bounds, from: view).intersects(rect) { return }
        view.setNeedsDisplay()
        view.subviews.forEach { redraw($0, in: rect) }
    }
#endif
}

private final class MarkdownLayoutManagerDelegate:
    NSObject, NSTextLayoutManagerDelegate {
    private weak var textView: MarkdownTextView?
    nonisolated(unsafe) private weak var forwardedDelegate:
        (any NSTextLayoutManagerDelegate)?

    init(
        textView: MarkdownTextView,
        forwardingTo delegate: (any NSTextLayoutManagerDelegate)?
    ) {
        self.textView = textView
        forwardedDelegate = delegate
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector)
            || forwardedDelegate?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(
        for selector: Selector!
    ) -> Any? {
        if forwardedDelegate?.responds(to: selector) == true {
            return forwardedDelegate
        }
        return super.forwardingTarget(for: selector)
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        guard let textView else {
            return NSTextLayoutFragment(
                textElement: textElement,
                range: nil
            )
        }
        return MarkdownTextLayoutFragment(
            textElement: textElement,
            range: nil,
            textView: textView
        )
    }
}

/// Renders the lines the text view is about to show that missed a reset of
/// their rendering attributes, on every layout of the viewport, such as
/// on a scroll. Everything else goes to the text view's own delegate.
private final class MarkdownViewportLayoutDelegate:
    NSObject, NSTextViewportLayoutControllerDelegate {
    private weak var textView: MarkdownTextView?
    nonisolated(unsafe) private weak var forwardedDelegate:
        (any NSTextViewportLayoutControllerDelegate)?

    init(
        textView: MarkdownTextView,
        forwardingTo delegate: any NSTextViewportLayoutControllerDelegate
    ) {
        self.textView = textView
        forwardedDelegate = delegate
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector)
            || forwardedDelegate?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(
        for selector: Selector!
    ) -> Any? {
        if forwardedDelegate?.responds(to: selector) == true {
            return forwardedDelegate
        }
        return super.forwardingTarget(for: selector)
    }

    func viewportBounds(
        for textViewportLayoutController: NSTextViewportLayoutController
    ) -> CGRect {
        forwardedDelegate?.viewportBounds(for: textViewportLayoutController) ?? .zero
    }

    func textViewportLayoutControllerWillLayout(
        _ textViewportLayoutController: NSTextViewportLayoutController
    ) {
        forwardedDelegate?.textViewportLayoutControllerWillLayout?(
            textViewportLayoutController
        )
    }

    func textViewportLayoutController(
        _ textViewportLayoutController: NSTextViewportLayoutController,
        configureRenderingSurfaceFor textLayoutFragment: NSTextLayoutFragment
    ) {
        forwardedDelegate?.textViewportLayoutController(
            textViewportLayoutController,
            configureRenderingSurfaceFor: textLayoutFragment
        )
    }

    func textViewportLayoutControllerDidLayout(
        _ textViewportLayoutController: NSTextViewportLayoutController
    ) {
        forwardedDelegate?.textViewportLayoutControllerDidLayout?(
            textViewportLayoutController
        )
        guard let textView, let layoutManager = textView.textLayoutManager else { return }
        MarkdownPresentation.renderStaleLines(
            in: layoutManager, syntaxCache: textView.markdownSyntaxCache
        )
    }
}

/// Moving up from the start of a line that follows a line separator
/// (U+2028), such as in text pasted from a Bible app, TextKit stays at the
/// same position when the line above is shorter than the caret's place
/// across, as with the indent of a list item's wrapped lines. TextKit takes
/// the end of that line to be after its separator. The caret then doesn't
/// move, and the text view jumps to the start of the note as it does on
/// the first line. This moves it to the end of the line above instead.
nonisolated private final class MarkdownSelectionNavigation:
    NSTextSelectionNavigation {
    private static let lineSeparators: Set<unichar> = [0x2028, 0x0085]

    override func destinationSelection(
        for selection: NSTextSelection,
        direction: NSTextSelectionNavigation.Direction,
        destination: NSTextSelectionNavigation.Destination,
        extending: Bool,
        confined: Bool
    ) -> NSTextSelection? {
        let result = super.destinationSelection(
            for: selection, direction: direction, destination: destination,
            extending: extending, confined: confined
        )
        // Moving up, the start of the selection moves while its end stays,
        // whether the caret moves or Shift extends the selection upward.
        guard direction == .up, destination == .character, !confined,
              let result, let moved = result.textRanges.first,
              let original = selection.textRanges.first,
              extending || original.isEmpty,
              moved.endLocation.compare(original.endLocation) == .orderedSame,
              let manager = textSelectionDataSource as? NSTextLayoutManager,
              let content = manager.textContentManager as? NSTextContentStorage,
              let text = content.attributedString?.string as NSString?
        else { return result }
        let offset = content.offset(
            from: content.documentRange.location, to: moved.location
        )
        guard offset > 0, offset <= text.length,
              Self.lineSeparators.contains(text.character(at: offset - 1))
        else { return result }
        // The position after the separator is the start of a line. Only on
        // the moving edge's own line is it the wrong one.
        var lineStart: NSTextLocation?
        textSelectionDataSource?.enumerateCaretOffsetsInLineFragment(
            at: original.location
        ) { _, location, _, _ in
            if lineStart.map({ location.compare($0) == .orderedAscending }) ?? true {
                lineStart = location
            }
        }
        guard let lineStart,
              lineStart.compare(moved.location) == .orderedSame,
              let lineEnd = content.location(moved.location, offsetBy: -1),
              let range = extending
                ? NSTextRange(location: lineEnd, end: moved.endLocation)
                : NSTextRange(location: lineEnd)
        else { return result }
        let corrected = NSTextSelection(
            range: range,
            affinity: extending ? result.affinity : .downstream,
            granularity: result.granularity
        )
        corrected.anchorPositionOffset = result.anchorPositionOffset
        return corrected
    }
}

nonisolated private final class MarkdownTextLayoutFragment:
    NSTextLayoutFragment {
    private struct UnsafeTransfer<Value>: @unchecked Sendable {
        let value: Value
    }

    nonisolated(unsafe) private weak var textView: MarkdownTextView?

    nonisolated init(
        textElement: NSTextElement,
        range: NSTextRange?,
        textView: MarkdownTextView
    ) {
        self.textView = textView
        super.init(textElement: textElement, range: range)
    }

    nonisolated required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    nonisolated override var renderingSurfaceBounds: CGRect {
        let defaultBounds = super.renderingSurfaceBounds
        let fragment = UnsafeTransfer(value: self)
        return MainActor.assumeIsolated {
            guard let textView = fragment.value.textView else {
                return defaultBounds
            }
            let fragmentFrame = fragment.value.layoutFragmentFrame
            let fonts = [textView.font, MarkdownPresentation.editorBodyFont].compactMap { $0 }
#if os(macOS)
            let lineHeight = fonts.map { $0.ascender - $0.descender + $0.leading }.max() ?? 0
#else
            let lineHeight = fonts.map(\.lineHeight).max() ?? 0
#endif
            let verticalPadding = lineHeight * 0.3
            let marksExtension = textView.markdownHistoryChanges.isEmpty
                ? 0 : MarkdownHistoryMarks.surfaceExtension
            // Tables start a cell padding left of the text.
            let leading = max(3, textView.markdownSyntaxCache.tableLayout?.padding ?? 0)
            let panelBounds = CGRect(
                x: -fragmentFrame.minX - leading - marksExtension,
                y: -verticalPadding,
                width: (fragment.value.textLayoutManager?.textContainer?.size.width ?? 0)
                    + leading + marksExtension,
                height: fragmentFrame.height + 2 * verticalPadding
            )
            let sumBounds = MarkdownTimeCalculator.surfaceBounds(
                of: fragment.value, textView: textView
            ) ?? .null
            let insertBounds = MarkdownTextRulePresentation.surfaceBounds(
                of: fragment.value, textView: textView
            ) ?? .null
            return defaultBounds.union(panelBounds).union(sumBounds).union(insertBounds)
        }
    }

    nonisolated override func draw(at point: CGPoint, in context: CGContext) {
        let fragment = UnsafeTransfer(value: self)
        let drawingContext = UnsafeTransfer(value: context)
        MainActor.assumeIsolated {
            if let textView = fragment.value.textView {
                MarkdownPresentation.drawBlockBackgrounds(
                    in: fragment.value,
                    textView: textView,
                    at: point,
                    context: drawingContext.value
                )
                MarkdownHistoryMarks.draw(
                    in: fragment.value,
                    textView: textView,
                    at: point,
                    context: drawingContext.value
                )
                MarkdownTimeCalculator.draw(
                    in: fragment.value,
                    textView: textView,
                    at: point,
                    context: drawingContext.value
                )
                MarkdownTextRulePresentation.draw(
                    in: fragment.value,
                    textView: textView,
                    at: point,
                    context: drawingContext.value
                )
            }
        }
        super.draw(at: point, in: context)
    }
}
