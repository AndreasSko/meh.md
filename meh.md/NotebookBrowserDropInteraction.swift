import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
typealias NotebookRowAnchorView = NSView
#else
import UIKit
typealias NotebookRowAnchorView = UIView
#endif

extension UTType {
    nonisolated static let mehNotebookItem = UTType(exportedAs: "de.andreas-sk.meh-md.browser-item")
}

@MainActor @Observable
final class NotebookBrowserDragState {
    var drag: NotebookBrowserDrag?
    var target: NotebookBrowserDropTarget?
    /// Turns the target's highlight off for a moment, as Finder blinks a
    /// folder just before it springs open.
    private(set) var springFlash = false
    /// Dropped rows stay hidden until they land, so a row never shows twice
    /// or slides across the list.
    private(set) var landingIDs: Set<UUID> = []
    @ObservationIgnored private var landingToken: UUID?
    @ObservationIgnored private var landingSteps = 0
    @ObservationIgnored private var landingShowsWithMove = false
    @ObservationIgnored private var landingTimeout: Task<Void, Never>?
    @ObservationIgnored var rowFrames: [UUID: CGRect] = [:]
    @ObservationIgnored var filesHeaderFrame: CGRect = .zero
    @ObservationIgnored var faceFrame: CGRect = .zero
    #if os(macOS)
    @ObservationIgnored weak var scrollView: NSScrollView?
    @ObservationIgnored weak var dropSurface: NSView?
    #endif
    @ObservationIgnored private var rowAnchors: [UUID: WeakRowAnchor] = [:]

    private final class WeakRowAnchor {
        weak var view: NotebookRowAnchorView?

        init(_ view: NotebookRowAnchorView) { self.view = view }
    }

    func registerRowAnchor(_ view: NotebookRowAnchorView, for itemID: UUID) {
        rowAnchors[itemID] = WeakRowAnchor(view)
    }

    func unregisterRowAnchor(_ view: NotebookRowAnchorView, for itemID: UUID) {
        guard rowAnchors[itemID]?.view === view else { return }
        rowAnchors.removeValue(forKey: itemID)
    }
    @ObservationIgnored private var provider: NSItemProvider?
    /// The dragged note's link, which opens it in a new window when the
    /// drag ends at the screen's edge.
    @ObservationIgnored private(set) var link: URL?
    @ObservationIgnored private(set) var latestToken: UUID?
    @ObservationIgnored var isSessionActive = false
    /// Whether the finger has moved since the lift, in any list, so drop
    /// indicators don't show for the lift itself.
    @ObservationIgnored var hasMoved = false
    @ObservationIgnored private var springTask: Task<Void, Never>?

    func rowFrame(for itemID: UUID) -> CGRect? {
        #if os(macOS)
        guard let anchor = rowAnchors[itemID]?.view else {
            rowAnchors.removeValue(forKey: itemID)
            return nil
        }
        guard let window = dropSurface?.window, anchor.window === window,
              anchor.superview != nil, !anchor.isHiddenOrHasHiddenAncestor,
              !anchor.bounds.isEmpty, let content = window.contentView else { return nil }
        // List can move its hosting cells without laying out their SwiftUI
        // contents. Resolve from the current AppKit hierarchy on every hover.
        let frame = anchor.convert(anchor.bounds, to: content)
        guard !frame.isEmpty else { return nil }
        return CGRect(x: frame.minX,
                      y: content.isFlipped ? frame.minY : content.bounds.height - frame.maxY,
                      width: frame.width, height: frame.height)
        #else
        // A cell can move without its SwiftUI contents reporting a new
        // frame, such as when a row above it is added.
        if let anchor = rowAnchors[itemID]?.view, anchor.window != nil {
            let frame = anchor.convert(anchor.bounds, to: nil)
            if !frame.isEmpty { return frame }
        }
        return rowFrames[itemID]
        #endif
    }

    /// The row whose cell is under the point, among rows with an anchor.
    func rowID(at point: CGPoint) -> UUID? {
        rowAnchors.keys.first { rowFrame(for: $0)?.contains(point) == true }
    }

    #if os(iOS)
    /// Like rowID(at:), but over the whole list cell, so the row's insets
    /// and highlight count as the row.
    func cellRowID(at point: CGPoint) -> UUID? {
        rowAnchors.first { _, anchor in
            var view = anchor.view
            while let current = view, !(current is UICollectionViewCell) {
                view = current.superview
            }
            guard let cell = view, cell.window != nil else { return false }
            return cell.convert(cell.bounds, to: nil).contains(point)
        }?.key
    }
    #endif

    func begin(_ drag: NotebookBrowserDrag, link: URL? = nil) -> NSItemProvider {
        if let current = self.drag, current.notebookID == drag.notebookID,
           current.sources == drag.sources, let provider { return provider }
        // A different source cannot inherit or replace an active gesture.
        if isSessionActive, self.drag != nil { return NSItemProvider() }
        reset()
        self.drag = drag
        latestToken = drag.token
        hasMoved = false
        let provider = NSItemProvider()
        provider.suggestedName = drag.token.uuidString
        let data = Data(drag.token.uuidString.utf8)
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.mehNotebookItem.identifier,
            visibility: .ownProcess
        ) { completion in
            completion(data, nil)
            return nil
        }
        if let link { provider.registerObject(link as NSURL, visibility: .all) }
        self.link = link
        self.provider = provider
        return provider
    }

    func hover(
        _ target: NotebookBrowserDropTarget?, expand: @escaping (UUID?) -> Void,
        canExpand: (UUID?) -> Bool
    ) {
        guard self.target != target else { return }
        springTask?.cancel()
        springFlash = false
        self.target = target
        guard let target, target.position == .into || target.position == .root,
              canExpand(target.rowID) else { return }
        let token = drag?.token
        springTask = Task { @MainActor [weak self] in
            for (delay, flash) in [(470, true), (70, false), (70, true), (70, false)] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, self.drag?.token == token,
                      self.target == target else { return }
                self.springFlash = flash
            }
            expand(target.rowID)
        }
    }

    /// Hides the dropped rows until both the drop preview and the move have
    /// finished. Steps of an earlier drop don't count toward a later one.
    /// A preview that shrinks away leaves no spot to fill, so its rows can
    /// show with the move.
    func beginLanding(_ ids: [UUID], token: UUID, showsWithMove: Bool = false) {
        landingToken = token
        landingIDs = Set(ids)
        landingSteps = 2
        landingShowsWithMove = showsWithMove
        landingTimeout?.cancel()
        landingTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.endLanding(token)
        }
    }

    func landingStepDone(_ token: UUID) {
        guard landingToken == token, landingSteps > 0 else { return }
        landingSteps -= 1
        if landingSteps == 0 { endLanding(token) }
    }

    /// Called inside the move's animation, so rows whose preview shrank
    /// away appear as their folder opens rather than after it.
    func moveShown(_ token: UUID) {
        if landingShowsWithMove { endLanding(token) }
    }

    /// Shows the rows right away, as when the drop is turned down.
    func endLanding(_ token: UUID) {
        guard landingToken == token else { return }
        landingTimeout?.cancel()
        landingToken = nil
        landingSteps = 0
        landingShowsWithMove = false
        landingIDs = []
    }

    #if os(iOS)
    @ObservationIgnored private var sessionID: DragSession.ID?

    /// A drag's state belongs to its session. A copy that finishes late in
    /// another app must not clear a newer drag.
    func sessionUpdated(_ session: DragSession) {
        switch session.phase {
        case .initial, .active:
            sessionID = session.id
            isSessionActive = true
        case .ended, .dataTransferCompleted:
            if sessionID == nil || sessionID == session.id { reset() }
        default: break
        }
    }
    #endif

    func reset() {
        #if os(iOS)
        sessionID = nil
        #endif
        springTask?.cancel()
        springTask = nil
        springFlash = false
        target = nil
        drag = nil
        provider = nil
        link = nil
        isSessionActive = false
    }
}

/// One destination resolves both insertion edges and folder centers. It never
/// changes the catalog while the pointer is moving through the hierarchy.
struct NotebookBrowserDropInteraction {
    let state: NotebookBrowserDragState
    let resolve: (CGPoint) -> NotebookBrowserDropTarget?
    let expand: (UUID?) -> Void
    let commit: (NotebookBrowserDrag, NotebookBrowserDropTarget) -> Void
    /// Whether holding over the target would open something.
    var canExpand: (UUID?) -> Bool = { _ in false }
    /// Whether Files and the page highlight the target. Files highlights
    /// the row it names, which is wrong for a drop on a page itself.
    var showsTarget: (NotebookBrowserDropTarget) -> Bool = { _ in true }
    /// The items whose rows stay hidden until the drop lands.
    var landingIDs: (NotebookBrowserDrag, NotebookBrowserDropTarget) -> [UUID] = { drag, _ in
        drag.itemIDs
    }
    /// Whether the target would leave the dragged items where they are.
    var isInPlace: (NotebookBrowserDrag, NotebookBrowserDropTarget) -> Bool = { _, _ in false }
    /// Whether the point is over a dragged row itself, which is no target.
    var isOverSource: (CGPoint) -> Bool = { _ in false }
    /// Where the drop preview goes once the move is done, given the drop's
    /// point in the window.
    var landing: (NotebookBrowserDrag, NotebookBrowserDropTarget, CGPoint)
        -> NotebookBrowserLanding? = { _, _, _ in nil }

    /// The target at the point. A drop that would leave the items where
    /// they are has none: it shows no line and the items slide back,
    /// rather than landing a little off after a move that changes nothing.
    func resolution(at point: CGPoint) -> NotebookBrowserDropResolution {
        guard let target = resolve(point) else {
            return NotebookBrowserDropResolution(isInPlace: isOverSource(point))
        }
        guard let drag = state.drag, isInPlace(drag, target) else {
            return NotebookBrowserDropResolution(target: target, hover: target)
        }
        // A folder still springs open, so a finer spot inside it can be
        // reached.
        return NotebookBrowserDropResolution(
            hover: target.position == .into ? target : nil, isInPlace: true)
    }

    func hover(_ target: NotebookBrowserDropTarget?) {
        state.hover(target.flatMap { showsTarget($0) ? $0 : nil },
                    expand: expand, canExpand: canExpand)
    }
}

struct NotebookBrowserDropResolution {
    var target: NotebookBrowserDropTarget?
    /// What Files highlights and springs open.
    var hover: NotebookBrowserDropTarget?
    var isInPlace = false
}

/// In window coordinates.
struct NotebookBrowserLanding {
    /// The middle of the first dropped row's icon, where the preview's icon
    /// lands. For a closed folder, it is the folder's icon and the preview
    /// shrinks into it.
    let icon: CGPoint
    let isRow: Bool
}

extension Animation {
    /// Files rows that open, close or move. The Mac's native list keeps
    /// its own behaviour.
    @MainActor static var notebookBrowserRows: Animation? {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled ? nil : .snappy(duration: 0.3)
        #else
        nil
        #endif
    }

    /// Drop indicators fading in and out.
    static let notebookDropIndicator = Animation.easeOut(duration: 0.12)
}

/// Native macOS cells can move independently of their SwiftUI contents. UIKit
/// keeps the row's last observed frame so a recycled row restores its cache.
private struct NotebookBrowserRowGeometry: ViewModifier {
    let itemID: UUID
    let state: NotebookBrowserDragState
    @State private var lastFrame: CGRect = .zero

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background(NotebookBrowserAppKitRowAnchor(itemID: itemID, state: state))
        #else
        content
            .background(NotebookBrowserUIKitRowAnchor(itemID: itemID, state: state))
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .global)
            } action: { frame in
                lastFrame = frame
                state.rowFrames[itemID] = frame
            }
            .onAppear {
                if !lastFrame.isEmpty { state.rowFrames[itemID] = lastFrame }
            }
            .onDisappear {
                state.rowFrames.removeValue(forKey: itemID)
            }
        #endif
    }
}

extension View {
    func notebookBrowserRowGeometry(
        itemID: UUID, state: NotebookBrowserDragState
    ) -> some View {
        modifier(NotebookBrowserRowGeometry(itemID: itemID, state: state))
    }

    @ViewBuilder
    func notebookDragSource<Preview: View>(
        enabled: Bool, provider: @escaping () -> NSItemProvider,
        @ViewBuilder preview: () -> Preview
    ) -> some View {
        #if os(macOS)
        // AppKit owns source tracking. Keep native row identity stable when
        // inline naming changes whether a drag is allowed.
        self
        #else
        if enabled {
            // No outside-app setting: with copying forbidden outright, the
            // system doesn't open a single note's link in a new window at the
            // screen's edge.
            onDrag(provider, preview: preview)
                .dragConfiguration(DragConfiguration(
                    operationsWithinApp: .init(allowMove: true)
                ))
        } else { self }
        #endif
    }
}
