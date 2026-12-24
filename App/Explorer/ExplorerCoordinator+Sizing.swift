import UIKit
import FileManagerCore

/// The size of the tiles, live: under two fingers, or while a slider moves.
///
/// Tiles are drawn larger or smaller around the place that is held, as pictures (`transform`), in every frame. Nothing
/// is measured, read or made for that. Only when they stand too far apart or too far out of view the list lays them out
/// anew (`TileSizing` decides, a few times on the whole way), and they glide from where they were seen. The size is
/// stored once, at the end, where everything comes to rest with one spring.
extension ExplorerCoordinator {
    struct Resizing {
        var sizing: TileSizing
        /// The row that is held, the place in it (as a part of its frame), and where on screen that place stays.
        let row: String
        let part: CGPoint
        var point: CGPoint
        let fingers: Bool
        /// Picture sides when it began: tiles keep asking for the thumbnails they have.
        let tileSides: [FileKind?: CGFloat], gallerySides: [FileKind: CGFloat]
    }
    /// The wanted size the list is laid out for.
    var laidSize: Double { resizing?.sizing.laid ?? state.style.tileSize }
    /// Section titles grow with the tiles, but only once they rest.
    var headerSize: Double { resizing?.sizing.base ?? state.style.tileSize }
    func pictureSide(_ entry: ExplorerEntry, gallery: Bool) -> CGFloat {
        let size = CGFloat(resizing?.sizing.base ?? state.style.tileSize)
        if gallery { return (resizing?.gallerySides ?? gallerySides)[entry.kind] ?? size }
        let side = (resizing?.tileSides ?? tileSides)[state.gallery ? entry.kind : nil] ?? size
        return max(1, side - TileLook(side: side).padding * 2)
    }

    // MARK: Beginning, following, ending

    /// - Parameter point: the place that stays where it is, on screen.
    func beginResizing(at point: CGPoint, fingers: Bool) -> Bool {
        guard resizing == nil, currentRows, shown.layout == .grid, collectionView.window != nil, gap == nil, !lifting else { return false }
        collectionView.layoutIfNeeded()
        let place = CGPoint(x: point.x, y: point.y + collectionView.contentOffset.y)
        guard let path = collectionView.indexPathForItem(at: place) ?? nearestRow(to: place), let id = shownEntry(path)?.id,
              let frame = collectionView.layoutAttributesForItem(at: path)?.frame, frame.width > 1, frame.height > 1 else { return false }
        coolDown(); stopPrefetching()
        let width = layoutWidth, base = state.style.tileSize
        // The list neither scrolls nor bounces meanwhile.
        collectionView.panGestureRecognizer.isEnabled = false
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        resizing = Resizing(sizing: TileSizing(base: base) { self.fit(section: path.section, wanted: $0, width: width).side }, row: id,
                            part: CGPoint(x: (place.x - frame.minX) / frame.width, y: (place.y - frame.minY) / frame.height), point: point, fingers: fingers,
                            tileSides: tileSides, gallerySides: gallerySides)
        return true
    }
    private func nearestRow(to point: CGPoint) -> IndexPath? {
        func away(_ frame: CGRect) -> CGFloat { hypot(max(0, frame.minX - point.x, point.x - frame.maxX), max(0, frame.minY - point.y, point.y - frame.maxY)) }
        return collectionView.indexPathsForVisibleItems.compactMap { path in collectionView.layoutAttributesForItem(at: path).map { (path, away($0.frame)) } }.min { $0.1 < $1.1 }?.0
    }
    func resize(ratio: Double, at point: CGPoint) {
        resizing?.point = point; resizing?.sizing.follow(ratio: ratio)
        stepResizing()
    }
    /// What a slider asks for. True while it, or two fingers, are in charge of the list.
    func follow(_ size: Double?) -> Bool {
        guard let size else {
            guard let live = resizing else { return false }
            if live.fingers { return true }
            // Exactly the size that was chosen.
            settle(at: state.style.tileSize)
            return false
        }
        guard state.layout == .grid, shown.arrived, state.listing.context == state.context else { return false }
        if resizing == nil {
            // From the top of the page down, else around its middle.
            let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top < 40
            var point = CGPoint(x: collectionView.bounds.width / 2, y: collectionView.bounds.height / 2)
            if top, let first = topRow(), let frame = collectionView.layoutAttributesForItem(at: first)?.frame { point.y = frame.minY - collectionView.contentOffset.y + 1 }
            guard beginResizing(at: point, fingers: false) else { return false }
        }
        resizing?.sizing.ask(size)
        stepResizing()
        return true
    }
    private func stepResizing() {
        guard let live = resizing, let section = indexPath(for: live.row)?.section else { return }
        let width = layoutWidth
        if let next = live.sizing.next(side: { self.fit(section: section, wanted: $0, width: width).side }) { layOut(for: next, section: section) }
        else { drawSized() }
    }
    /// The fingers have let go: the size whose tiles are nearest to what is seen.
    func endResizing() {
        guard let live = resizing, live.fingers else { return }
        let sizing = live.sizing, width = layoutWidth
        var size = TileSize.settled(sizing.wanted)
        if let section = indexPath(for: live.row)?.section {
            size = TileSize.landing(on: sizing.visual, wanted: sizing.wanted, base: sizing.base) { self.fit(section: section, wanted: $0, width: width).side }
        }
        settle(at: size)
        if size != sizing.base { Haptics.select() }
        // Stored once. The list has that size already and finds nothing to do.
        if model.display.tileSize != size { model.display.tileSize = size }
    }

    // MARK: Layouts

    private func noted() -> ListMotion {
        ListMotion(collectionView, id: { self.shownEntry($0)?.id }, stays: { _ in true }, heads: supplements.allObjects)
    }
    /// A new layout in the middle of the way: each tile looks as large as before and glides to its new place.
    private func layOut(for size: Double, section: Int) {
        guard let row = resizing?.row else { return }
        let motion = noted()
        UIView.performWithoutAnimation {
            rest()
            resizing?.sizing.laidOut(size, side: fit(section: section, wanted: size, width: layoutWidth).side)
            relay(holding: row) { self.heldOffset($0) }
            reconfigureVisible()
            drawSized()
        }
        motion.play(.move, id: { self.shownEntry($0)?.id })
    }
    /// The last layout, for the size that stays, within the ends of the page.
    private func settle(at size: Double) {
        guard let live = resizing else { return }
        let motion = noted()
        UIView.performWithoutAnimation {
            rest()
            resizing = nil
            state.style.tileSize = size; geometry = state.geometry
            relay(holding: live.row) { self.withinPage($0.minY + $0.height * live.part.y - live.point.y) }
            reconfigureVisible(); reconfigureHeaders()
            collectionView.layoutIfNeeded()
        }
        collectionView.panGestureRecognizer.isEnabled = !holding
        followScroll()
        motion.play(.settle, id: { self.shownEntry($0)?.id })
        // Rows that arrived meanwhile waited.
        if live.fingers { Task { [weak self] in if let self, self.resizing == nil { self.update(self.state) } } }
    }
    /// Ends it without a movement: another place, a lock, a cover.
    func dropResizing() {
        guard resizing != nil else { return }
        rest(); resizing = nil; pinchDone = true
        collectionView.panGestureRecognizer.isEnabled = !holding
        collectionView.collectionViewLayout.invalidateLayout()
    }
    /// Lays out anew with the held row at its place at once, so that no tiles are made for a place nobody sees.
    private func relay(holding row: String, offset: (CGRect) -> CGFloat) {
        let layout = collectionView.collectionViewLayout
        layout.invalidateLayout()
        guard let path = indexPath(for: row) else { collectionView.layoutIfNeeded(); return }
        layout.prepare()
        if let frame = layout.layoutAttributesForItem(at: path)?.frame { collectionView.contentOffset.y = offset(frame) }
        collectionView.layoutIfNeeded()
        // Titles are measured only as they are shown, which may have moved it.
        if let frame = collectionView.layoutAttributesForItem(at: path)?.frame, abs(collectionView.contentOffset.y - offset(frame)) > 0.5 {
            collectionView.contentOffset.y = offset(frame)
            collectionView.layoutIfNeeded()
        }
    }
    private func withinPage(_ y: CGFloat) -> CGFloat {
        let inset = collectionView.adjustedContentInset, height = collectionView.collectionViewLayout.collectionViewContentSize.height
        return min(max(-inset.top, height - collectionView.bounds.height + inset.bottom), max(-inset.top, y))
    }

    // MARK: Drawing

    /// The scroll position that keeps the held place under the fingers. The top of the page never leaves the bar.
    private func heldOffset(_ frame: CGRect) -> CGFloat {
        guard let live = resizing else { return collectionView.contentOffset.y }
        let held = frame.minY + frame.height * live.part.y, y = held - live.point.y
        let top = held - held * CGFloat(live.sizing.scale) - y - collectionView.adjustedContentInset.top
        return y + max(0, top)
    }
    /// How the page is drawn: the held place in the layout, where it is seen (both in the list), and how large.
    private struct Lens { let from: CGPoint; let to: CGPoint; let scale: CGFloat }
    private var lens: Lens? {
        guard let live = resizing, let path = indexPath(for: live.row), let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { return nil }
        let from = CGPoint(x: frame.minX + frame.width * live.part.x, y: frame.minY + frame.height * live.part.y)
        return Lens(from: from, to: CGPoint(x: live.point.x, y: from.y), scale: CGFloat(live.sizing.scale))
    }
    private func drawSized() {
        guard let live = resizing, let path = indexPath(for: live.row), let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { return }
        UIView.performWithoutAnimation {
            let y = heldOffset(frame)
            if abs(collectionView.contentOffset.y - y) > 0.01 { collectionView.contentOffset.y = y; collectionView.layoutIfNeeded() }
            guard let lens else { return }
            for path in collectionView.indexPathsForVisibleItems { if let cell = collectionView.cellForItem(at: path) { stand(cell, lens) } }
            // Titles keep their size and stay above their rows; one that is held at the top stays there.
            let edge = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            for head in supplements.allObjects where head.window != nil {
                let bottom = head.center.y + head.bounds.height / 2
                var y = lens.to.y + (bottom - lens.from.y) * lens.scale - bottom
                if head.section != nil { y = max(y, min(0, edge - (bottom - head.bounds.height))) }
                head.transform = CGAffineTransform(translationX: 0, y: y)
            }
        }
    }
    private func stand(_ cell: UICollectionViewCell, _ lens: Lens) {
        let centre = cell.center
        cell.transform = CGAffineTransform(translationX: lens.to.x + (centre.x - lens.from.x) * lens.scale - centre.x, y: lens.to.y + (centre.y - lens.from.y) * lens.scale - centre.y)
            .scaledBy(x: lens.scale, y: lens.scale)
    }
    /// A tile that comes into view meanwhile.
    func standSized(_ cell: UICollectionViewCell) { if let lens { stand(cell, lens) } }
    /// Everything back to where the layout has it.
    private func rest() {
        for cell in collectionView.visibleCells { cell.transform = .identity }
        for head in supplements.allObjects { head.transform = .identity }
    }
}

// MARK: Pictures for the other view

/// In the list, the pictures of the rows in view are read in the size the icons need as soon as it rests. Changing to
/// icons then shows sharp pictures from the first moment.
extension ExplorerCoordinator {
    func warmSoon() {
        warming?.cancel()
        guard shown.layout == .list, shown.arrived else { return }
        warming = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.warm()
        }
    }
    private func warm() {
        coolDown()
        guard shown.layout == .list, currentRows, !state.style.obscured, state.style.presentationVisible, collectionView.window != nil else { return }
        let width = collectionView.bounds.width
        for path in collectionView.indexPathsForVisibleItems.prefix(24) {
            guard let entry = shownEntry(path), !entry.folder else { continue }
            let kind = state.gallery ? entry.kind : nil, rows = shown.map.sections.indices.contains(path.section) ? shown.map.sections[path.section].rows.count : 0
            let side = fit(kind, count: rows, wanted: state.style.tileSize, width: width).side
            var style = state.style
            style.pictureSide = kind.map(inGallery) == true ? side : max(1, side - TileLook(side: side).padding * 2)
            if let token = ThumbnailLoader.shared.prefetch(shown.listing.artwork[entry.id] ?? entry, bucket: style.bucket, model: model) { warmTokens.append(token) }
        }
    }
    func coolDown() {
        for token in warmTokens { ThumbnailLoader.shared.detach(token) }
        warmTokens = []
    }
}
