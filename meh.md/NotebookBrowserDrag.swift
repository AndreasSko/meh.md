import CoreGraphics
import Foundation
import NoteCore

/// A local drag captures identity and ancestry, never note contents or paths.
struct NotebookBrowserDrag {
    let token = UUID()
    let notebookID: UUID
    let sources: [NotebookBrowserPlacementExpectation]

    var itemIDs: [UUID] { sources.map(\.itemID) }

    /// The items a drop moves. A drop on a folder page itself leaves those
    /// already in its folder where they are.
    func movingSources(
        to target: NotebookBrowserDropTarget, keepsItemsInPlace: Bool
    ) -> [NotebookBrowserPlacementExpectation] {
        keepsItemsInPlace ? sources.filter { $0.parentID != target.parentID } : sources
    }
}

struct NotebookBrowserDropTarget: Equatable {
    enum Position: Equatable { case before, after, into, root }
    let rowID: UUID?
    let position: Position
    let parentID: UUID?
    let beforeID: UUID?
}

/// A dropped move. Files animates catalog changes until it shows this
/// move, so a sync that lands first doesn't use the animation up.
struct NotebookBrowserMove {
    let token: UUID
    let itemIDs: [UUID]
    let target: NotebookBrowserDropTarget

    func isShown(in replica: NotebookReplica) -> Bool {
        let siblings = replica.orderedChildren(parentID: target.parentID).map(\.item.id)
        guard let first = itemIDs.first, let start = siblings.firstIndex(of: first),
              siblings[start...].starts(with: itemIDs) else { return false }
        let next = start + itemIDs.count
        return next < siblings.endIndex ? siblings[next] == target.beforeID : target.beforeID == nil
    }
}

enum NotebookBrowserDragPlacement {
    /// The row a drop at `point` aims at, and where: the row whose middle is
    /// nearest. A folder takes its middle half as inside it; other rows, and
    /// a folder's outer quarters, split at the middle. On the Files header
    /// or below the last row, the drop goes to the top level.
    static func aim(
        at point: CGPoint, header: CGRect,
        rows: [(id: UUID, frame: CGRect, isFolder: Bool)]
    ) -> (rowID: UUID?, position: NotebookBrowserDropTarget.Position) {
        guard !header.contains(point), point.y <= rows.map(\.frame.maxY).max() ?? header.maxY,
              let row = rows.min(by: { abs($0.frame.midY - point.y) < abs($1.frame.midY - point.y) })
        else { return (nil, .root) }
        let fraction = (point.y - row.frame.minY) / row.frame.height
        if row.isFolder, fraction > 0.25, fraction < 0.75 { return (row.id, .into) }
        return (row.id, fraction < 0.5 ? .before : .after)
    }

    static func target(
        rowID: UUID?, position: NotebookBrowserDropTarget.Position,
        drag: NotebookBrowserDrag, placements: [NotebookPlacement]
    ) -> NotebookBrowserDropTarget? {
        let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.item.id, $0) })
        let sources = Set(drag.itemIDs)
        guard !sources.isEmpty, sources.count == drag.sources.count,
              drag.sources.allSatisfy({ expected in
                  guard let current = byID[expected.itemID] else { return false }
                  return !current.isInTrash && !current.item.isPermanentlyDeleted
                      && !current.issues.contains(.concurrentMove)
                      && current.item.parentID == expected.parentID
              }) else { return nil }

        let parentID: UUID?
        let beforeID: UUID?
        if position == .root {
            parentID = nil
            beforeID = nil
        } else {
            guard let rowID, let row = byID[rowID], !row.isInTrash,
                  !sources.contains(rowID) else { return nil }
            if position == .into {
                guard row.item.kind == .folder else { return nil }
                parentID = rowID
                beforeID = nil
            } else {
                // Recovered roots require an explicit repair move first.
                guard row.parentID == row.item.parentID else { return nil }
                parentID = row.parentID
                let siblings = NotebookOrdering.orderedChildren(
                    placements, parentID: parentID, inTrash: false
                ).filter { $0.parentID == $0.item.parentID }.map(\.item.id)
                guard let index = siblings.firstIndex(of: rowID) else { return nil }
                beforeID = position == .before ? rowID
                    : siblings.dropFirst(index + 1).first { !sources.contains($0) }
            }
        }
        guard allowsDestination(parentID, excluding: sources, byID: byID)
        else { return nil }
        return NotebookBrowserDropTarget(
            rowID: rowID, position: position, parentID: parentID, beforeID: beforeID
        )
    }

    /// Whether the drop would leave every item where it is, by the same rule
    /// the catalog uses to skip a move. A move that settles a conflict from
    /// two devices still counts.
    static func movesNothing(
        _ drag: NotebookBrowserDrag, to target: NotebookBrowserDropTarget,
        placements: [NotebookPlacement]
    ) -> Bool {
        let parentID = target.parentID
        let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.item.id, $0) })
        guard drag.itemIDs.allSatisfy({ id in
            guard let placement = byID[id] else { return false }
            return placement.parentID == parentID && placement.item.parentID == parentID
                && !placement.issues.contains(.concurrentMove)
                && !placement.issues.contains(.concurrentReorder)
        }) else { return false }
        let moving = Set(drag.itemIDs)
        // Recovered rows show here but belong elsewhere.
        let current = NotebookOrdering.orderedChildren(
            placements, parentID: parentID, inTrash: false
        ).filter { $0.item.parentID == parentID }.map(\.item.id)
        let remaining = current.filter { !moving.contains($0) }
        let index: Int
        if let beforeID = target.beforeID {
            guard let found = remaining.firstIndex(of: beforeID) else { return false }
            index = found
        } else {
            index = remaining.endIndex
        }
        return current == Array(remaining.prefix(index)) + drag.itemIDs
            + Array(remaining.dropFirst(index))
    }

    /// Display recovery must not hide ancestry that a durable move rejects.
    static func allowsDestination(
        _ parentID: UUID?, excluding sources: Set<UUID>,
        byID: [UUID: NotebookPlacement]
    ) -> Bool {
        var ancestor = parentID
        var visited = Set<UUID>()
        while let id = ancestor {
            guard !sources.contains(id), visited.insert(id).inserted,
                  let folder = byID[id], folder.item.kind == .folder,
                  !folder.isInTrash, !folder.item.isTrashed,
                  !folder.item.isPermanentlyDeleted,
                  folder.parentID == folder.item.parentID
            else { return false }
            ancestor = folder.item.parentID
        }
        return true
    }
}
