import UIKit
import FileManagerCore

/// Brings the list from one state to the next with the least work that shows it, and with a movement that
/// explains it: rows come, go and move; a folder grows out of its picture; another size or order glides.
extension ExplorerCoordinator {
    func update(_ new: ExplorerCollectionState) {
        updating = true; defer { updating = false }
        let old = state
        let boundary = old.style.session != new.style.session || Self.library(old.context) != Self.library(new.context)
            || old.showsHiddenFiles != new.showsHiddenFiles
        let hidden = new.style.obscured || !new.style.presentationVisible
        // Hosted cell buttons can remain in UIKit's accessibility tree even
        // while SwiftUI hides the explorer behind a document or full-screen player.
        if collectionView.accessibilityElementsHidden != hidden {
            collectionView.accessibilityElementsHidden = hidden
        }
        let elsewhere = old.context != new.context
        if boundary || elsewhere { collectionView.heldKeyboardFocusForCover = false }
        if let container {
            // A hosted cell can escape the collection's own accessibility flag. Suppress the
            // whole native explorer (including its temporary folder pictures) as soon as covered.
            if container.accessibilityElementsHidden != hidden {
                container.accessibilityElementsHidden = hidden
                container.accessibilityElements = hidden ? [] : nil
            }
            // Only remove the actual drawing once the full-screen cover has settled. The stage
            // owns the timing, so a reveal or changed presentation always restores it immediately.
            let hidesBacking = hidden && new.hidesCoveredBacking
            if container.isHidden != hidesBacking {
                if hidesBacking, !boundary, !elsewhere, collectionView.isFirstResponder { collectionView.heldKeyboardFocusForCover = true }
                container.isHidden = hidesBacking
            }
        }
        if !hidden, collectionView.heldKeyboardFocusForCover {
            collectionView.heldKeyboardFocusForCover = false
            let context = new.context, session = new.style.session
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.context == context, self.state.style.session == session,
                      self.model.listingContext == context, self.model.presentationID == session,
                      self.state.style.presentationVisible, !self.state.style.obscured, self.model.explorerInFront,
                      !self.model.settingsShown, !self.model.unlockPrompt, !self.model.obscured, !self.model.windowClosed,
                      self.model.opened == nil, !self.model.stage.state.covering,
                      self.collectionView.window?.isKeyWindow == true, UIResponder.currentFirst == nil else { return }
                self.collectionView.becomeFirstResponder()
            }
        }
        let listCanPaint = !hidden && new.layout == .list && new.style.selecting
        if let gesture = listPaintGesture {
            if elsewhere || boundary || old.collapsed != new.collapsed || old.listing.revision != new.listing.revision {
                gesture.isEnabled = false
                finishListPaint()
            }
            if gesture.isEnabled != listCanPaint { gesture.isEnabled = listCanPaint }
        }
        // Another place, a lock or a cover ends a change of size where it stands.
        if elsewhere || boundary || hidden || old.layout != new.layout { dropResizing() }
        // Snapshot the old live cells *before* replacing their state or invalidating their layout.
        // Arrangement of the next place is async.
        if elsewhere { leave(to: new, keepsPicture: !boundary && !hidden && !old.style.obscured && old.style.presentationVisible) }
        state = new
        if old.background != new.background {
            container.backgroundColor = Design.uiCanvas; collectionView.backgroundColor = Design.uiCanvas
            // Rows of the list get their color from UIKit.
            if !elsewhere, shown.layout == .list { collectionView.reloadData() }
        }
        if hidden || elsewhere || old.style.session != new.style.session { stopPrefetching() }
        // Covered or locked: no snapshot of a listing outlives what it showed.
        if boundary || hidden {
            pictures = []; opening = nil
            place?.finish(); swipe?.clear()
        } else if elsewhere {
            // Navigator changes before a newly-arranged listing can arrive.
            // Abort third-context overlays without waiting for a disk browse.
            swipe?.navigating(to: new.context)
        }
        if !painting, collectionView.isEditing != new.style.selecting { collectionView.isEditing = new.style.selecting }
        let room: CGFloat = new.showsSelectionBar ? 76 : 0
        if collectionView.contentInset.bottom != room { collectionView.contentInset.bottom = room; collectionView.verticalScrollIndicatorInsets.bottom = room }
        // Picking ended elsewhere (the passcode screen came up): the list scrolls again; the model has
        // already cleared its picks, and is not changed during a view update.
        if !new.holdPicks, holding { endHold(clearingPicks: false) }

        if elsewhere || boundary { gap = nil; gapSettling = false; aimed = nil; rest(on: nil); landing?.cancel(); landing = nil; dropSpot = nil; departure?.cancel(); departing = [] }
        if elsewhere {
            // The new title shows at once, its rows when they are read.
            shown = Shown(context: new.context, layout: new.layout, collapsed: new.collapsed)
            geometry = new.geometry
            setLayoutConfiguration()
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
            followScroll()
        }
        if !hidden, !boundary, follow(new.sizing) { return }
        if new.listing.context == new.context, !shown.arrived { arrive() }
        else if shown.arrived, new.listing.context == new.context { change(); if !prefetchTokens.isEmpty { checkPrefetches() } }
        else if geometry != new.geometry || shown.layout != new.layout {
            geometry = new.geometry; shown.layout = new.layout
            setLayoutConfiguration(); collectionView.reloadData()
        }
        scrollToHighlight()
    }
    func setLayoutConfiguration() {
        (collectionView.collectionViewLayout as? UICollectionViewCompositionalLayout)?.configuration = layoutConfiguration()
    }

    // MARK: From place to place

    private func leave(to next: ExplorerCollectionState, keepsPicture: Bool) {
        rememberSpot()
        // Up the path: the folder just below the new place.
        rising = next.depth < state.depth
        leaving = next.trail.count < state.trail.count && state.trail.starts(with: next.trail) ? state.trail[next.trail.count] : nil
        guard keepsPicture, shown.arrived, shown.context == state.context, collectionView.window != nil,
              collectionView.bounds.width > 40, collectionView.bounds.height > 40,
              let still = collectionView.snapshotView(afterScreenUpdates: false) else { return }
        still.isUserInteractionEnabled = false
        pictures.removeAll { $0.context == state.context }
        pictures.append((state.context, still))
        if pictures.count > 6 { pictures.removeFirst(pictures.count - 6) }
        // A swipe brings its own picture of the place it goes to.
        if swipe?.awaits(next.context) != true { place?.hold(still) }
    }
    /// The first rows of a place.
    private func arrive() {
        shown = Shown(listing: state.listing, map: state.listing.map(folded: state.collapsed), context: state.context, layout: state.layout, collapsed: state.collapsed, arrived: true)
        // A search typed meanwhile takes the library's places away.
        if geometry != state.geometry { geometry = state.geometry; setLayoutConfiguration() }
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if state.highlighted == nil { restoreSpot() }
        followScroll()
        // Out of the tapped picture, or back into the folder that was left.
        let folder = opening, up = leaving
        opening = nil; leaving = nil
        if let folder, folder.folder == state.trail.last { place?.arrive(deeper: true, rect: folder.rect) }
        else { place?.arrive(deeper: !rising, rect: up.flatMap(picture(of:))) }
        swipe?.listingShown(state.context)
        warmSoon()
    }
    /// Where the picture of a visible row is, in the container.
    func picture(of id: String) -> CGRect? {
        guard let path = indexPath(for: id), let cell = collectionView.cellForItem(at: path) else { return nil }
        let rect = cell.convert(pictureRect(cell), to: container)
        return container.bounds.intersects(rect) ? rect : nil
    }
    /// The picture's place in a cell.
    func pictureRect(_ cell: UICollectionViewCell) -> CGRect {
        guard let tile = cell as? ExplorerTileCell else {
            let side: CGFloat = 46, x = Design.Space.l, rightToLeft = cell.effectiveUserInterfaceLayoutDirection == .rightToLeft
            return CGRect(x: rightToLeft ? cell.bounds.width - x - side : x, y: (cell.bounds.height - side) / 2, width: side, height: side)
        }
        if tile.shown?.style.gallery == true { return cell.bounds }
        return CGRect(x: 0, y: 0, width: cell.bounds.width, height: tile.shown?.pictureHeight ?? cell.bounds.width)
    }

    // MARK: Scroll positions

    func rememberSpot() {
        guard shown.arrived, let context = shown.context, collectionView != nil else { return }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        guard top > 40 else { model.folderBackPages.remember(nil, of: context); return }
        let first = topRow()
        model.folderBackPages.remember(.init(id: first.flatMap(shownEntry)?.id, offset: first.flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame.minY }.map { top - $0 } ?? 0, y: top), of: context)
    }
    /// The first row that is more than half visible.
    func topRow() -> IndexPath? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return collectionView.indexPathsForVisibleItems.compactMap { path in collectionView.layoutAttributesForItem(at: path).map { (path, $0.frame) } }
            .filter { $0.1.midY > top }.min { ($0.1.minY, $0.1.minX) < ($1.1.minY, $1.1.minX) }?.0
    }
    private func restoreSpot() {
        guard let context = shown.context, let spot = model.folderBackPages.spot(context) else { return }
        let row = spot.id.flatMap(indexPath(for:)).flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame.minY }
        scroll(top: row.map { $0 + spot.offset } ?? spot.y)
    }
    /// Puts `top` of the content under the bars, as far as the content reaches.
    private func scroll(top: CGFloat) {
        let inset = collectionView.adjustedContentInset
        let end = max(-inset.top, collectionView.contentSize.height - collectionView.bounds.height + inset.bottom)
        collectionView.setContentOffset(CGPoint(x: 0, y: min(end, max(-inset.top, top - inset.top))), animated: false)
    }
    private func scrollToHighlight() {
        guard let id = state.highlighted else { scrolledHighlight = nil; return }
        guard scrolledHighlight != id, currentRows, let indexPath = indexPath(for: id) else { return }
        scrolledHighlight = id
        let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame ?? .zero
        // A row already in view stays where the eye has it.
        if !collectionView.bounds.inset(by: collectionView.adjustedContentInset).contains(frame) {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: !Design.Motion.reduced)
        }
        if collectionView.isFirstResponder { focus(indexPath) }
    }
    func focus(_ indexPath: IndexPath) {
        focusTarget = indexPath
        collectionView.setNeedsFocusUpdate()
    }

    // MARK: In the same place

    private func change() {
        let listing = state.listing
        let resized = geometry != state.geometry, relaid = shown.layout != state.layout
        let relisted = shown.listing.revision != listing.revision, folded = shown.collapsed != state.collapsed
        guard relisted || folded || resized || relaid else { reconfigureVisible(); return }

        let map = relisted || folded ? listing.map(folded: state.collapsed) : shown.map
        let next = Shown(listing: listing, map: map, context: state.context, layout: state.layout, collapsed: state.collapsed, arrived: true)
        if gap != nil {
            // Dropped into the gap, the new order looks as the rows already stand. Anything else that changes closes it.
            let settled = gapSettling && relisted
            gapArrived()
            if settled, !resized, !relaid {
                shown = next
                UIView.performWithoutAnimation { collectionView.reloadData(); collectionView.layoutIfNeeded() }
                reconfigureHeaders(); return
            }
        }
        if !resized, !relaid {
            var step: ListingChange?
            if !relisted { step = ListingChange.folding(shown.map, map) }
            else if !folded, let known = listing.step, known.from == shown.listing.revision, known.folded == state.collapsed { step = known.change }
            if let step {
                if step.isEmpty {
                    let renamed = relisted && renamed(next)
                    shown = next; reconfigureVisible(); reconfigureHeaders()
                    if renamed { fitNames() }
                } else { play(step, to: next) }
                return
            }
        }
        // Too much changed to follow row by row: lay out anew and glide. What the eye rests on stays in place.
        let anchor = resized || relaid ? anchorRow() : nil
        let picture = relaid ? { [unowned self] cell in self.pictureRect(cell) } : nil
        let grows = relaid && state.layout == .grid
        coolDown()
        let stays: (String) -> Bool = { id in listing.index[id].map { map.spot(of: $0) != nil } ?? false }
        let motion = ListMotion(collectionView, id: { self.shownEntry($0)?.id }, stays: stays, picture: picture, grows: grows, heads: supplements.allObjects)
        if relaid || resized {
            shown = next; geometry = state.geometry
            if relaid { setLayoutConfiguration() }
        } else { shown = next }
        if relisted || folded || relaid { collectionView.reloadData() } else { collectionView.collectionViewLayout.invalidateLayout() }
        collectionView.layoutIfNeeded()
        reconfigureVisible(); reconfigureHeaders()
        if let anchor, let path = indexPath(for: anchor.id), let frame = collectionView.layoutAttributesForItem(at: path)?.frame {
            let y = frame.minY + frame.height * anchor.part - anchor.y, inset = collectionView.adjustedContentInset
            let end = max(-inset.top, collectionView.contentSize.height - collectionView.bounds.height + inset.bottom)
            collectionView.contentOffset.y = min(end, max(-inset.top, y))
            collectionView.layoutIfNeeded()
        }
        followScroll()
        motion.play(.move, id: { self.shownEntry($0)?.id }, picture: picture)
        warmSoon()
    }
    /// The first row in view, and where on screen it is held.
    private func anchorRow() -> (id: String, part: CGFloat, y: CGFloat)? {
        let offset = collectionView.contentOffset.y
        if offset + collectionView.adjustedContentInset.top < 40 { return nil }
        guard let path = topRow(), let id = shownEntry(path)?.id,
              let frame = collectionView.layoutAttributesForItem(at: path)?.frame, frame.height > 0 else { return nil }
        return (id, 0, frame.minY - offset)
    }
    /// A few rows come, go or move.
    private func play(_ step: ListingChange, to next: Shown) {
        // Off screen there is nothing to follow, and nothing the list has counted yet.
        guard collectionView.window != nil else { shown = next; collectionView.reloadData(); return }
        func paths(_ spots: [ListingMap.Spot]) -> [IndexPath] { spots.map { IndexPath(item: $0.item, section: $0.section) } }
        let update = {
            self.collectionView.performBatchUpdates {
                self.shown = next
                self.collectionView.deleteSections(IndexSet(step.removedSections))
                self.collectionView.insertSections(IndexSet(step.insertedSections))
                self.collectionView.deleteItems(at: paths(step.removed))
                self.collectionView.insertItems(at: paths(step.inserted))
                for move in step.moved { self.collectionView.moveItem(at: IndexPath(item: move.from.item, section: move.from.section), to: IndexPath(item: move.to.item, section: move.to.section)) }
            }
        }
        if Design.Motion.reduced { UIView.performWithoutAnimation(update) } else { Design.Motion.animate(.move, update) }
        // Rows and headers keep their cells; what those show may have changed.
        reconfigureVisible(); reconfigureHeaders()
    }
    /// The same rows in the same places, one of them under another name (an item of the private library or of an album).
    private func renamed(_ next: Shown) -> Bool {
        let old = shown.listing.items, new = next.listing.items
        guard shown.layout == .grid, collectionView.window != nil, old.count == new.count else { return false }
        return next.map.sections.contains { $0.rows.count <= Self.measured && $0.rows.contains { old[$0].displayedName != new[$0].displayedName } }
    }
    /// The name may have become longer or shorter by a line: its row makes room.
    private func fitNames() {
        let fit = { self.collectionView.collectionViewLayout.invalidateLayout(); self.collectionView.layoutIfNeeded() }
        if Design.Motion.reduced { UIView.performWithoutAnimation(fit) } else { Design.Motion.animate(.move, fit) }
    }
    func reconfigureHeaders() {
        for path in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
            guard let view = collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: path) as? ExplorerSupplement else { continue }
            view.section = path.section
            configureHeader(view)
        }
    }
    /// The library part of a listing context (see `AppModel.listingContext`).
    static func library(_ context: String) -> Substring { context.prefix { $0 != "|" } }
}
