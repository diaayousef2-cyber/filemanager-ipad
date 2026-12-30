import UIKit
import FileManagerCore

/// The size of the tiles, live: under two fingers, or while a slider moves.
///
/// Each section keeps as many columns as fit (`TileSizing`), from its leading edge. Between two layouts its rows are only
/// drawn smaller, as pictures (`transform`), in every frame; nothing is measured, read or made for that. `TilePage` tells
/// where everything is drawn: titles and the space between sections keep their size, only rows of tiles shrink. While the
/// big title is in view the page stands still under it; farther down the row under the fingers stays there.
/// The size is stored once, at the end, where the rows fill the width with one spring.
extension ExplorerCoordinator {
    struct Resizing {
        /// The wanted size when it began.
        let base: Double
        let context: String, session: UUID
        /// One for each section.
        var parts: [TileSizing]
        /// The row that is held, the place in it (as a part of its height), and where on screen that place stays.
        let row: IndexPath, part: CGFloat
        var point: CGPoint
        /// What the list was scrolled to when it began; nil once the big title has gone.
        let still: CGFloat?
        let fingers: Bool
        /// The list's own insets: they change while it reaches past the lower edge.
        let inset: UIEdgeInsets
        /// Where the rows of the sections stand in the layout, and the page that was read for.
        var rows: [(section: Int, top: Double, bottom: Double)] = []
        var content: CGFloat = -1
    }
    /// Section titles grow with the tiles, but only once they rest.
    var headerSize: Double { resizing?.base ?? state.style.tileSize }
    /// The columns and tile width a section is laid out with, now.
    func laidFit(section index: Int, width: CGFloat) -> TileFit {
        if let parts = resizing?.parts, parts.indices.contains(index) { return parts[index].fit }
        return fit(section: index, wanted: state.style.tileSize, width: width)
    }
    /// For the thumbnail: while the size changes, tiles keep asking for the one they have.
    func pictureSide(_ entry: ExplorerEntry, section: Int?, gallery: Bool) -> CGFloat {
        guard let section else { return CGFloat(state.style.tileSize) }
        let side = resizing.flatMap { $0.parts.indices.contains(section) ? $0.parts[section].first.side : nil } ?? fit(section: section, wanted: state.style.tileSize, width: layoutWidth).side
        return side.rounded(.down)
    }

    // MARK: Beginning, following, ending

    /// - Parameter point: the place that stays where it is, on screen.
    func beginResizing(at point: CGPoint, fingers: Bool) -> Bool {
        guard resizing == nil, currentRows, shown.layout == .grid, collectionView.window != nil, gap == nil, !lifting else { return false }
        collectionView.layoutIfNeeded()
        let place = CGPoint(x: point.x, y: point.y + collectionView.contentOffset.y)
        guard let path = collectionView.indexPathForItem(at: place) ?? nearestRow(to: place),
              shownEntry(path) != nil, let frame = collectionView.layoutAttributesForItem(at: path)?.frame, frame.width > 1, frame.height > 1 else { return false }
        coolDown(); stopPrefetching()
        let width = layoutWidth, base = state.style.tileSize, offset = collectionView.contentOffset.y, inset = collectionView.adjustedContentInset
        let parts = shown.map.sections.indices.map { index -> TileSizing in
            let kind = shown.map.sections[index].info?.kind, gallery = kind.map(inGallery) == true
            return TileSizing(base: base, width: width, inset: gallery ? TileMetrics.galleryGap * 2 : TileMetrics.inset, spacing: gallery ? TileMetrics.galleryGap : nil) {
                self.fit(section: index, wanted: $0, width: width)
            }
        }
        // The list neither scrolls nor bounces meanwhile.
        collectionView.panGestureRecognizer.isEnabled = false
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        resizing = Resizing(base: base, context: state.context, session: model.presentationID, parts: parts, row: path, part: min(1, max(0, (place.y - frame.minY) / frame.height)), point: point,
                            still: titleGone(offset + inset.top) ? nil : max(-inset.top, offset), fingers: fingers, inset: inset)
        reach()
        return true
    }
    private func nearestRow(to point: CGPoint) -> IndexPath? {
        func away(_ frame: CGRect) -> CGFloat { hypot(max(0, frame.minX - point.x, point.x - frame.maxX), max(0, frame.minY - point.y, point.y - frame.maxY)) }
        return collectionView.indexPathsForVisibleItems.compactMap { path in collectionView.layoutAttributesForItem(at: path).map { (path, away($0.frame)) } }.min { $0.1 < $1.1 }?.0
    }
    func resize(ratio: Double, at point: CGPoint) {
        guard let live = resizing, live.parts.indices.contains(live.row.section) else { return }
        resizing?.point = point
        // The section under the fingers has the say; the others change by as much.
        let ratio = live.parts[live.row.section].held(ratio)
        for index in live.parts.indices { resizing?.parts[index].follow(ratio: ratio) }
        let visible = Set(collectionView.indexPathsForVisibleItems.map(\.section))
        if visible.contains(where: { live.parts.indices.contains($0) && resizing?.parts[$0].next != nil }) { layOut() } else { drawSized() }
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
        let point = resizing?.point ?? CGPoint(x: collectionView.bounds.width / 2, y: collectionView.bounds.height / 2)
        if resizing == nil { guard beginResizing(at: point, fingers: false) else { return false } }
        if let base = resizing?.base { resize(ratio: size / base, at: point) }
        return true
    }
    /// The fingers have let go: every tile stays in its row.
    func endResizing() {
        guard let live = resizing, live.fingers else { return }
        // SwiftUI may not have delivered a just-opened folder or lock to UIKit yet.
        guard live.session == model.presentationID, live.context == model.listingContext else { dropResizing(); return }
        let section = live.row.section, width = layoutWidth
        var size = live.base
        if live.parts.indices.contains(section), shown.map.sections.indices.contains(section) {
            size = live.parts[section].landing(count: shown.map.sections[section].rows.count, base: live.base) { self.fit(section: section, wanted: $0, width: width) }
        }
        settle(at: size)
        if size != live.base { Haptics.select() }
        // Stored once. The list has that size already and finds nothing to do.
        if model.display.tileSize != size { model.display.tileSize = size }
    }

    // MARK: Layouts

    /// Notes what is seen. Tiles that will stand in another row are not followed: they fade out here and in there.
    private func noted(next: [TileFit]) -> ListMotion {
        let live = resizing, paths = live?.parts ?? []
        return ListMotion(collectionView, id: { self.shownEntry($0)?.id }, stays: { id in
            guard let path = self.indexPath(for: id), paths.indices.contains(path.section), next.indices.contains(path.section) else { return true }
            let held = live?.still == nil && live?.row.section == path.section ? live?.row.item : nil
            return TileSizing.stays(path.item, from: paths[path.section].fit.columns, to: next[path.section].columns, held: held)
        }, heads: supplements.allObjects)
    }
    /// Another number of columns: each tile looks as large as before.
    private func layOut() {
        guard let parts = resizing?.parts else { return }
        let next = parts.map { part -> TileSizing in var part = part; part.lay(); return part }
        let motion = noted(next: next.map(\.fit))
        UIView.performWithoutAnimation {
            rest()
            resizing?.parts = next; resizing?.content = -1
            reach()
            let layout = collectionView.collectionViewLayout
            layout.invalidateLayout()
            // At its place at once, so that no tiles are made for one that nobody sees.
            layout.prepare()
            scrollSized(settling: false)
            reconfigureVisible()
            drawSized()
        }
        motion.play(.move, id: { self.shownEntry($0)?.id })
    }
    /// The last layout, for the size that stays, within the ends of the page.
    private func settle(at size: Double) {
        guard let live = resizing else { return }
        let width = layoutWidth
        let motion = noted(next: live.parts.indices.map { fit(section: $0, wanted: size, width: width) })
        UIView.performWithoutAnimation {
            rest()
            resizing = nil; reach()
            state.style.tileSize = size; geometry = state.geometry
            let layout = collectionView.collectionViewLayout
            layout.invalidateLayout()
            layout.prepare()
            let place = { @MainActor in
                guard self.shownEntry(live.row) != nil, let frame = layout.layoutAttributesForItem(at: live.row)?.frame else { return }
                let y = TilePage.offset(held: live.still == nil ? frame.minY + frame.height * live.part : nil, point: live.point.y, start: live.still ?? 0,
                                        content: layout.collectionViewContentSize.height, height: self.collectionView.bounds.height, top: live.inset.top, bottom: live.inset.bottom)
                if abs(self.collectionView.contentOffset.y - y) > 0.25 { self.collectionView.contentOffset.y = y }
                self.collectionView.layoutIfNeeded()
            }
            // Titles are measured only as they are shown, which may move the row.
            place(); reconfigureVisible(); reconfigureHeaders(); collectionView.layoutIfNeeded(); place()
        }
        collectionView.panGestureRecognizer.isEnabled = !holding
        followScroll()
        motion.play(.settle, id: { self.shownEntry($0)?.id })
        // Rows that arrived meanwhile waited.
        if live.fingers { Task { [weak self] in if let self, self.resizing == nil { self.update(self.state) } } }
    }
    /// Ends it without a movement: another place, a lock, a cover.
    func dropResizing(applyWaitingRows: Bool = false) {
        guard let live = resizing else { return }
        rest(); resizing = nil; pinchDone = true; reach()
        collectionView.panGestureRecognizer.isEnabled = !holding
        collectionView.collectionViewLayout.invalidateLayout()
        // A finger pinch kept the old rows alive while a new listing was delivered. Once
        // UIKit cancels that pinch there may be no further SwiftUI update to install them.
        if applyWaitingRows, live.fingers {
            Task { [weak self] in
                guard let self, self.container != nil, self.resizing == nil, !self.model.windowClosed,
                      self.state.context == self.model.listingContext,
                      self.state.style.session == self.model.presentationID else { return }
                self.update(self.state)
            }
        }
    }
    /// Rows drawn smaller would leave the lower part of the screen empty: the list reaches below it for that long.
    private func reach() {
        let height = container.bounds.height, visible = Set(collectionView.indexPathsForVisibleItems.map(\.section))
        let factor = resizing.map { live in live.parts.indices.filter { visible.contains($0) || $0 == live.row.section }.map { live.parts[$0].reserve }.max() ?? 1 } ?? 1
        let extra = (height * CGFloat(min(2.2, factor) - 1)).rounded()
        guard abs(collectionView.reach - extra) > 1 || (extra == 0 && collectionView.reach != 0) else { return }
        collectionView.reach = extra
        collectionView.frame.size.height = height + extra
    }

    // MARK: Drawing

    private func page() -> TilePage? {
        let layout = collectionView.collectionViewLayout, content = layout.collectionViewContentSize.height
        guard let live = resizing else { return nil }
        if live.content != content {
            // Read first, stored after: asking for a frame may lay out again, and that reads `resizing` (`laidFit`).
            // In one line with `resizing?.rows =` it would be open for writing meanwhile, which stops the app.
            let rows = shown.map.sections.indices.compactMap { index -> (section: Int, top: Double, bottom: Double)? in
                let count = shown.map.sections[index].rows.count
                guard live.parts.indices.contains(index), count > 0, let first = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: index))?.frame,
                      let last = layout.layoutAttributesForItem(at: IndexPath(item: count - 1, section: index))?.frame else { return nil }
                return (index, first.minY, last.maxY)
            }
            resizing?.content = content; resizing?.rows = rows
        }
        guard let live = resizing else { return nil }
        return TilePage(live.rows.compactMap { row in
            guard live.parts.indices.contains(row.section) else { return nil }
            return .init(top: row.top, bottom: row.bottom, scale: live.parts[row.section].scale)
        })
    }
    /// Scrolls the layout to what is drawn at the upper edge of the screen, and tells what the page is scrolled to as drawn.
    @discardableResult private func scrollSized(settling: Bool = true) -> (page: TilePage, offset: CGFloat)? {
        var result: (page: TilePage, offset: CGFloat)?
        // Twice where titles that come into view turn out higher or lower than thought.
        for _ in 0..<(settling ? 2 : 1) {
            guard let page = page(), let live = resizing, let frame = collectionView.collectionViewLayout.layoutAttributesForItem(at: live.row)?.frame else { return nil }
            let content = collectionView.collectionViewLayout.collectionViewContentSize.height
            let offset = CGFloat(TilePage.offset(held: live.still == nil ? page.drawn(frame.minY + frame.height * live.part) : nil, point: live.point.y, start: live.still ?? 0,
                                                 content: page.drawn(content), height: container.bounds.height, top: live.inset.top, bottom: live.inset.bottom))
            let y = page.laid(offset)
            if abs(collectionView.contentOffset.y - y) > 0.01 { collectionView.contentOffset.y = y }
            collectionView.layoutIfNeeded()
            result = (page, offset)
            if collectionView.collectionViewLayout.collectionViewContentSize.height == content { break }
        }
        return result
    }
    private func drawSized() {
        UIView.performWithoutAnimation {
            guard let (page, offset) = scrollSized(), let live = resizing else { return }
            let shift = collectionView.contentOffset.y - offset
            for path in collectionView.indexPathsForVisibleItems { if let cell = collectionView.cellForItem(at: path) { stand(cell, at: path, page: page, shift: shift) } }
            // Titles keep their size and stay above their rows.
            for head in supplements.allObjects where head.window != nil {
                let height = head.bounds.height, laid = head.center.y - height / 2
                var y = page.drawn(laid)
                if let section = head.section, let rows = live.rows.first(where: { $0.section == section }) {
                    y = page.drawn(rows.top) - topInset(of: section) - height
                }
                head.transform = CGAffineTransform(translationX: 0, y: y + shift - laid)
            }
        }
    }
    private func stand(_ cell: UICollectionViewCell, at path: IndexPath, page: TilePage, shift: CGFloat) {
        guard let parts = resizing?.parts, parts.indices.contains(path.section) else { return }
        let scale = CGFloat(parts[path.section].scale), centre = cell.center, inset = sideInset(of: path.section)
        let edge = collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft ? collectionView.bounds.width - inset : inset
        cell.transform = CGAffineTransform(translationX: (centre.x - edge) * (scale - 1), y: page.drawn(centre.y) + shift - centre.y).scaledBy(x: scale, y: scale)
    }
    /// A tile that comes into view meanwhile.
    func standSized(_ cell: UICollectionViewCell, at path: IndexPath) {
        guard let page = page(), let live = resizing, let frame = collectionView.collectionViewLayout.layoutAttributesForItem(at: live.row)?.frame else { return }
        let content = collectionView.collectionViewLayout.collectionViewContentSize.height
        let offset = TilePage.offset(held: live.still == nil ? page.drawn(frame.minY + frame.height * live.part) : nil, point: live.point.y, start: live.still ?? 0,
                                     content: page.drawn(content), height: container.bounds.height, top: live.inset.top, bottom: live.inset.bottom)
        stand(cell, at: path, page: page, shift: collectionView.contentOffset.y - offset)
    }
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
