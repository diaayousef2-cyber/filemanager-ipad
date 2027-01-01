import SwiftUI
import UIKit
import FileManagerCore

/// Making room between the rows while some are dragged. The list does this itself instead of leaving it to UIKit's
/// interactive move: UIKit gives that up for good the first time a drag's answer is anything but "between these rows"
/// (over a side, a folder, the bar), which left the original dimmed in its place for the rest of the drag. Here only
/// the drawn place of the visible cells moves (their `transform`); the layout stays, so the room can close and open
/// again as often as the finger leaves and comes back.
extension ExplorerCoordinator {
    /// The dragged rows look lifted out wherever they are drawn.
    func lift(_ on: Bool) {
        guard lifting != on else { return }
        lifting = on; liftedRows = nil
        if !on, !gapSettling { setGap(nil) }
        reconfigureVisible()
        guard !on else { return }
        // Whatever UIKit did to a cell during the drag ends with it.
        for cell in collectionView.visibleCells where cell.alpha != 1 { cell.alpha = 1 }
    }

    /// The section the dragged rows come from, and their places in it.
    func liftedPlaces() -> (section: Int, rows: [Int])? {
        let dragged = model.draggedEntries
        if liftedRows.map({ $0.revision == shown.listing.revision && $0.collapsed == shown.collapsed && $0.count == dragged.count }) != true {
            guard let home = dragged.lazy.compactMap({ self.indexPath(for: $0.id) }).first else { return nil }
            let rows = Set(dragged.compactMap { indexPath(for: $0.id) }.filter { $0.section == home.section }.map(\.item)).sorted()
            liftedRows = (shown.listing.revision, shown.collapsed, dragged.count, home.section, rows)
        }
        return liftedRows.flatMap { shown.map.sections.indices.contains($0.section) ? ($0.section, $0.rows) : nil }
    }
    /// The room for a drop at `point`, between the rows of the section the dragged ones come from; nil leaves it as it is.
    func room(at point: CGPoint) -> ReorderGap? {
        guard let lifted = liftedPlaces() else { return nil }
        let count = shown.map.sections[lifted.section].rows.count
        let near = (collectionView.collectionViewLayout.layoutAttributesForElements(in: collectionView.bounds) ?? []).filter { $0.representedElementCategory == .cell }
        // Over another section: the end of this one that is nearer.
        if let hit = near.first(where: { $0.frame.contains(point) }), hit.indexPath.section != lifted.section {
            return ReorderGap(section: lifted.section, lifted: lifted.rows, count: count, over: hit.indexPath.section < lifted.section ? 0 : count)
        }
        // The nearest place, not the nearest row: in the room itself, or where a dragged row was, the finger has what it asked for.
        guard let nearest = near.filter({ $0.indexPath.section == lifted.section }).min(by: { distance($0.frame, point) < distance($1.frame, point) }),
              let path = drawn(at: nearest.indexPath), let entry = shownEntry(path), !model.dragging.contains(entry.id) else { return nil }
        let aim = DropAim.read(x: point.x, y: point.y, in: StageRect(nearest.frame), flow: flow, taker: .none, arranges: true, last: aimed?.id == entry.id ? aimed?.aim : nil)
        return aim == .keep ? nil : ReorderGap(section: lifted.section, lifted: lifted.rows, count: count, beside: path.item, after: aim == .after)
    }
    var flow: DropAim.Flow { shown.layout == .list ? .lines : .tiles(rightToLeft: collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft) }
    private func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        let x = max(0, max(frame.minX - point.x, point.x - frame.maxX)), y = max(0, max(frame.minY - point.y, point.y - frame.maxY))
        // Rows before columns: between two tiles of a line the nearer one of that line counts.
        return x + y * 3
    }
    /// The row drawn under a point, which is not the one the layout has there while there is room elsewhere.
    func drawnRow(at point: CGPoint) -> IndexPath? {
        collectionView.indexPathForItem(at: point).flatMap(drawn)
    }
    /// The row drawn at a place of the layout; nil in the room.
    private func drawn(at path: IndexPath) -> IndexPath? {
        guard let gap, gap.section == path.section else { return path }
        return gap.item(at: path.item).map { IndexPath(item: $0, section: path.section) }
    }

    func setGap(_ next: ReorderGap?) {
        guard gap != next else { return }
        if next != nil, gap != nil { Haptics.select() }
        gap = next
        Design.Motion.animate(.move) { self.standCells() }
    }
    /// Draws the visible cells at their places.
    func standCells() { for path in collectionView.indexPathsForVisibleItems { if let cell = collectionView.cellForItem(at: path) { stand(cell, at: path) } } }
    func stand(_ cell: UICollectionViewCell, at path: IndexPath) {
        guard resizing == nil else { standSized(cell, at: path); return }
        var shift = CGAffineTransform.identity
        if let gap, gap.section == path.section, path.item < gap.count {
            let place = gap.place(of: path.item)
            if place != path.item, let own = collectionView.layoutAttributesForItem(at: path), let other = collectionView.layoutAttributesForItem(at: IndexPath(item: place, section: path.section)) {
                shift = CGAffineTransform(translationX: other.center.x - own.center.x, y: other.center.y - own.center.y)
            }
        }
        if cell.transform != shift { cell.transform = shift }
    }

    /// Dropped between the rows: they stay where they are drawn until the new order is in the list.
    func dropIntoGap(_ rows: [ExplorerEntry], _ coordinator: UICollectionViewDropCoordinator) {
        guard let gap, !gap.still else {
            // Back where they were.
            for item in coordinator.items.prefix(20) {
                guard let entry = item.dragItem.localObject as? ExplorerEntry, let path = indexPath(for: entry.id), let place = collectionView.layoutAttributesForItem(at: path) else { continue }
                coordinator.drop(item.dragItem, to: UIDragPreviewTarget(container: collectionView, center: place.center))
            }
            setGap(nil); return
        }
        let before = gap.before.flatMap { shownEntry(IndexPath(item: $0, section: gap.section)) }
            ?? shown.map.position(atOrAfter: .init(section: gap.section, item: gap.count)).map { shown.listing.items[$0] }
        for (index, item) in coordinator.items.prefix(20).enumerated() where index < gap.lifted.count {
            guard let place = collectionView.layoutAttributesForItem(at: IndexPath(item: gap.slot + index, section: gap.section)) else { continue }
            coordinator.drop(item.dragItem, to: UIDragPreviewTarget(container: collectionView, center: place.center))
        }
        gapSettling = true
        model.reorder(rows.map(\.id), before: before?.id)
        // The new order comes from the background. If none comes (too many rows, no change), the room closes.
        gapTimeout?.cancel()
        gapTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
            guard let self, self.gapSettling else { return }
            self.gapSettling = false; self.setGap(nil)
        }
    }
    /// The list shows the new order now, drawn exactly as the gap showed it.
    func gapArrived() {
        gapTimeout?.cancel(); gapTimeout = nil
        gapSettling = false; gap = nil
        for cell in collectionView.visibleCells { cell.transform = .identity }
    }
}

/// Over a file that dragged rows would share a new folder with.
struct JoinSign: View {
    let tint: Color
    let side: CGFloat
    var body: some View {
        Image(systemName: "folder.fill.badge.plus").font(.system(size: side * 0.42, weight: .semibold)).foregroundStyle(Design.onAccent)
            .frame(width: side, height: side).background(tint, in: Circle())
            .accessibilityHidden(true)
    }
}

/// The dashed place a dragged row has left.
struct LiftedPlace: View {
    let radius: CGFloat
    var body: some View {
        RoundedRectangle.rounded(radius).fill(Design.accent.opacity(0.08))
            .overlay { RoundedRectangle.rounded(radius).strokeBorder(Design.accent.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [7, 6])) }
            .accessibilityHidden(true)
    }
}
