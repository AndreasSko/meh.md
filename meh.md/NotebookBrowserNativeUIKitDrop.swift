#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Finds a row's current frame from its cell, which UIKit can move without
/// laying out the row's SwiftUI contents.
struct NotebookBrowserUIKitRowAnchor: UIViewRepresentable {
    let itemID: UUID
    let state: NotebookBrowserDragState

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.configure(itemID: itemID, state: state)
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        view.configure(itemID: itemID, state: state)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: ()) {
        view.disconnect()
    }

    final class AnchorView: UIView {
        private weak var state: NotebookBrowserDragState?
        private var itemID: UUID?

        func configure(itemID: UUID, state: NotebookBrowserDragState) {
            if self.itemID != itemID || self.state !== state { disconnect() }
            self.itemID = itemID
            self.state = state
            connect()
        }

        func disconnect() {
            if let itemID { state?.unregisterRowAnchor(self, for: itemID) }
            itemID = nil
            state = nil
        }

        private func connect() {
            guard let itemID else { return }
            if window != nil {
                state?.registerRowAnchor(self, for: itemID)
            } else {
                state?.unregisterRowAnchor(self, for: itemID)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            connect()
        }
    }
}

/// Hands rows of one list a destination they share, so it outlives any row
/// that scrolls away. The list's owner detaches it.
struct NotebookBrowserUIKitSharedDropReader: UIViewRepresentable {
    let coordinator: NotebookBrowserUIKitDropReader.Coordinator

    func makeUIView(context: Context) -> NotebookBrowserUIKitDropReader.ReaderView {
        let view = NotebookBrowserUIKitDropReader.ReaderView()
        view.isUserInteractionEnabled = false
        view.onHierarchyChange = { [weak coordinator] view in coordinator?.attach(from: view) }
        return view
    }

    func updateUIView(_ view: NotebookBrowserUIKitDropReader.ReaderView, context: Context) {
        coordinator.attach(from: view)
    }

    static func dismantleUIView(
        _ view: NotebookBrowserUIKitDropReader.ReaderView, coordinator: ()
    ) {
        view.onHierarchyChange = nil
    }
}

/// The collection view owns the destination while SwiftUI keeps its rows,
/// selection, menus, and drag source. One delegate handles the whole tree.
/// It also reports taps, since SwiftUI rows don't cover the empty space.
struct NotebookBrowserUIKitDropReader: UIViewRepresentable {
    let interaction: NotebookBrowserDropInteraction
    let tapEmptySpace: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(interaction: interaction, tapEmptySpace: tapEmptySpace)
    }

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.onHierarchyChange = { [weak coordinator = context.coordinator] view in
            coordinator?.attach(from: view)
        }
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        context.coordinator.interaction = interaction
        context.coordinator.tapEmptySpace = tapEmptySpace
        context.coordinator.attach(from: view)
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: ReaderView, coordinator: Coordinator) {
        view.onHierarchyChange = nil
        coordinator.detach()
    }

    final class ReaderView: UIView {
        var onHierarchyChange: ((UIView) -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onHierarchyChange?(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onHierarchyChange?(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onHierarchyChange?(self)
        }
    }

    final class Coordinator: NSObject, UICollectionViewDropDelegate,
                             UIGestureRecognizerDelegate {
        var interaction: NotebookBrowserDropInteraction
        var tapEmptySpace: (CGPoint) -> Void
        private weak var collectionView: UICollectionView?
        private weak var originalDelegate: (any UICollectionViewDropDelegate)?
        private var acceptedToken: UUID?
        /// Where the drag was lifted. Right after a lift, the finger sits on
        /// the row's own edge, which would show a drop target at once.
        private var liftPoint: CGPoint?
        private lazy var tap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            return tap
        }()

        init(interaction: NotebookBrowserDropInteraction,
             tapEmptySpace: @escaping (CGPoint) -> Void) {
            self.interaction = interaction
            self.tapEmptySpace = tapEmptySpace
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let window = collectionView?.window else { return }
            tapEmptySpace(recognizer.location(in: window))
        }

        /// Only touches on the bare collection view count. Rows, the footer
        /// and revealed swipe actions are subviews; a swiped row slides its
        /// whole cell aside, so its Trash button lies outside every cell.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
        ) -> Bool {
            touch.view === collectionView
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        func attach(from view: UIView) {
            var ancestor = view.superview
            while let current = ancestor, !(current is UICollectionView) {
                ancestor = current.superview
            }
            guard let enclosing = ancestor as? UICollectionView else { return }
            if collectionView !== enclosing {
                detach()
                collectionView = enclosing
                enclosing.addGestureRecognizer(tap)
            }
            if enclosing.dropDelegate !== self {
                originalDelegate = enclosing.dropDelegate
                enclosing.dropDelegate = self
            }
        }

        func detach() {
            if let collectionView, collectionView.dropDelegate === self {
                collectionView.dropDelegate = originalDelegate
            }
            collectionView?.removeGestureRecognizer(tap)
            collectionView = nil
            originalDelegate = nil
            interaction.hover(nil)
        }

        private func canHandle(_ session: any UIDropSession) -> Bool {
            session.localDragSession != nil
                && interaction.state.drag != nil
                && !session.items.isEmpty
                && session.items.allSatisfy {
                    $0.itemProvider.hasItemConformingToTypeIdentifier(
                        UTType.mehNotebookItem.identifier
                    )
                }
        }

        private func location(_ session: any UIDropSession) -> CGPoint? {
            guard let window = collectionView?.window else { return nil }
            return session.location(in: window)
        }

        func collectionView(
            _ collectionView: UICollectionView, canHandle session: any UIDropSession
        ) -> Bool {
            canHandle(session)
        }

        func collectionView(
            _ collectionView: UICollectionView,
            dropSessionDidUpdate session: any UIDropSession,
            withDestinationIndexPath destinationIndexPath: IndexPath?
        ) -> UICollectionViewDropProposal {
            let point = location(session)
            let resolved = canHandle(session) ? point.map(interaction.resolution) : nil
            let target = resolved?.target
            let state = interaction.state
            if !state.hasMoved, let point {
                if let liftPoint {
                    state.hasMoved = hypot(point.x - liftPoint.x, point.y - liftPoint.y) > 12
                } else {
                    liftPoint = point
                }
            }
            interaction.hover(state.hasMoved ? resolved?.hover : nil)
            // Back in place isn't refused, so it shows no badge.
            let operation: UIDropOperation = target != nil ? .move
                : resolved?.isInPlace == true ? .cancel : .forbidden
            return UICollectionViewDropProposal(operation: operation, intent: .unspecified)
        }

        func collectionView(
            _ collectionView: UICollectionView,
            performDropWith coordinator: any UICollectionViewDropCoordinator
        ) {
            guard canHandle(coordinator.session), let drag = interaction.state.drag,
                  let point = location(coordinator.session),
                  let target = interaction.resolution(at: point).target,
                  let window = collectionView.window else {
                return
            }
            guard acceptedToken != drag.token else { return }
            acceptedToken = drag.token

            let state = interaction.state
            let providers = coordinator.session.items.map(\.itemProvider)
            let accepted = AcceptedDrop(
                drag: drag, target: target, state: state,
                providerCount: providers.count, commit: interaction.commit
            )
            let landing = interaction.landing(drag, target, point)
            state.reset()
            state.beginLanding(
                interaction.landingIDs(drag, target), token: drag.token,
                showsWithMove: landing?.isRow != true)
            // The list moves its rows while the preview lands. The preview
            // settles where the first dropped row appears, or shrinks into
            // a closed folder.
            let animators = coordinator.items.map { item in
                let previewTarget: UIDragPreviewTarget
                if let landing, landing.isRow {
                    previewTarget = UIDragPreviewTarget(
                        container: window,
                        center: CGPoint(
                            x: landing.icon.x - NotebookDragPreview.iconCenter
                                + item.previewSize.width / 2,
                            y: landing.icon.y))
                } else {
                    previewTarget = UIDragPreviewTarget(
                        container: window,
                        center: landing?.icon
                            ?? target.rowID.flatMap { state.rowFrame(for: $0)?.center }
                            ?? point,
                        transform: CGAffineTransform(scaleX: 0.01, y: 0.01))
                }
                return coordinator.drop(item.dragItem, to: previewTarget)
            }
            if let first = animators.first {
                first.addCompletion { _ in
                    Task { @MainActor in state.landingStepDone(drag.token) }
                }
            } else {
                state.landingStepDone(drag.token)
            }
            // List can lift one native item per selected row. Each provider
            // must carry this gesture's token; the captured roots move once.
            for provider in providers {
                provider.loadDataRepresentation(
                    forTypeIdentifier: UTType.mehNotebookItem.identifier
                ) { data, _ in
                    Task { @MainActor in
                        accepted.complete(data: data)
                    }
                }
            }
        }

        func collectionView(
            _ collectionView: UICollectionView,
            dropSessionDidExit session: any UIDropSession
        ) {
            // Exiting one destination is not the end of the source session.
            // Keep its token so the user can drag back into the collection.
            interaction.hover(nil)
        }

        func collectionView(
            _ collectionView: UICollectionView,
            dropSessionDidEnd session: any UIDropSession
        ) {
            liftPoint = nil
            interaction.hover(nil)
        }
    }

    /// An accepted gesture outlives the header that installed its destination.
    /// SwiftUI can dismantle that header when reset removes its drag styling.
    /// The model checks the captured notebook and source placement atomically.
    @MainActor
    private final class AcceptedDrop {
        let drag: NotebookBrowserDrag
        let target: NotebookBrowserDropTarget
        let state: NotebookBrowserDragState
        let commit: (NotebookBrowserDrag, NotebookBrowserDropTarget) -> Void
        private var completed = false
        private var remainingProviders: Int
        private var providersMatch = true

        init(
            drag: NotebookBrowserDrag, target: NotebookBrowserDropTarget,
            state: NotebookBrowserDragState,
            providerCount: Int,
            commit: @escaping (NotebookBrowserDrag, NotebookBrowserDropTarget) -> Void
        ) {
            self.drag = drag
            self.target = target
            self.state = state
            remainingProviders = providerCount
            self.commit = commit
        }

        func complete(data: Data?) {
            guard !completed else { return }
            providersMatch = providersMatch && data.flatMap {
                String(data: $0, encoding: .utf8)
            } == drag.token.uuidString
            remainingProviders -= 1
            guard remainingProviders == 0 else { return }
            completed = true
            guard providersMatch, state.latestToken == drag.token, state.drag == nil else {
                state.endLanding(drag.token)
                return
            }
            commit(drag, target)
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif
