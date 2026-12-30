import UIKit
import FileManagerCore

/// Two fingers and held fingers. On one media file, spreading opens it as a looping picture that follows the
/// fingers; elsewhere a pinch changes the size of the tiles. At the public top level a finger held on empty
/// space makes taps pick folders.
extension ExplorerCoordinator {
    func addFingers(to view: UICollectionView) {
        // The pinch runs beside the list's own pans (scrolling, selecting): otherwise whichever
        // started first blocked it, and a spread on a file only sometimes opened a picture.
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinchDelegate.allowed = { [weak self] in self.map { $0.shown.layout == .grid || $0.spreadEntry != nil || $0.spreading != nil } ?? false }
        pinch.delegate = pinchDelegate
        view.addGestureRecognizer(pinch)
        // Watches where two fingers land without taking part (both on one media file: a spread
        // opens it as a looping picture, and the list neither resizes nor starts selecting).
        let watcher = FingerWatcher(coordinator: self)
        view.addGestureRecognizer(watcher); self.watcher = watcher
        // A single finger can sweep the List during explicit selection, too. A vertical start
        // fails the paint gesture so that the collection's ordinary scroll owns it.
        let listPaint = ListPaintGesture(coordinator: self)
        listPaint.isEnabled = false
        view.addGestureRecognizer(listPaint); listPaintGesture = listPaint
        view.panGestureRecognizer.require(toFail: listPaint)
        let hold = HoldWatcher(coordinator: self)
        view.addGestureRecognizer(hold); holdWatcher = hold
        // Two taps beside the items leave select mode, like Done. Touches on items never reach it, so nothing waits.
        let leave = UITapGestureRecognizer(target: self, action: #selector(tappedBeside(_:)))
        leave.numberOfTapsRequired = 2
        leave.cancelsTouchesInView = false; leave.delaysTouchesEnded = false
        besideDelegate.receives = { [weak self] point in self?.model.selecting == true && self?.beside(point) == true }
        leave.delegate = besideDelegate
        view.addGestureRecognizer(leave)
        barDelegate.blank = { [weak self] in self?.model.selecting == true && self?.collectionView.window != nil }
    }
    /// The bar over the list belongs to its navigation stack, which is known once the list stands in it.
    func watchBar() {
        var next = collectionView.next
        while let responder = next, !(responder is UINavigationController) { next = responder.next }
        guard let bar = (next as? UINavigationController)?.navigationBar, barTaps?.view !== bar else { return }
        barTaps?.view?.removeGestureRecognizer(barTaps!)
        let taps = UITapGestureRecognizer(target: self, action: #selector(tappedBar(_:)))
        taps.numberOfTapsRequired = 2; taps.cancelsTouchesInView = false; taps.delaysTouchesEnded = false
        taps.delegate = barDelegate
        bar.addGestureRecognizer(taps); barTaps = taps
    }
    @objc private func tappedBar(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, model.selecting else { return }
        Haptics.tap()
        Design.Motion.run { model.selecting = false }
    }

    @objc private func tappedBeside(_ gesture: UITapGestureRecognizer) {
        // Both taps close together: one here and one far away are two single taps.
        guard gesture.state == .ended, model.selecting, besideDelegate.close, beside(gesture.location(in: collectionView)) else { return }
        Haptics.tap()
        Design.Motion.run { model.selecting = false }
    }
    /// Empty space of the list: no item, header or footer. While selecting, the big title counts as empty too: a full
    /// folder has little else.
    private func beside(_ point: CGPoint) -> Bool {
        guard collectionView.indexPathForItem(at: point) == nil else { return false }
        if model.selecting {
            // Only the title's own line and half: the path is below it, buttons at its other end.
            let leftToRight = collectionView.effectiveUserInterfaceLayoutDirection == .leftToRight
            for title in collectionView.visibleSupplementaryViews(ofKind: Self.titleKind) where title.frame.contains(point) {
                let place = title.convert(point, from: collectionView)
                return place.y < Design.Size.touch && (place.x < title.bounds.midX) == leftToRight
            }
        }
        let kinds = [UICollectionView.elementKindSectionHeader, Self.titleKind]
        return !kinds.contains { kind in collectionView.visibleSupplementaryViews(ofKind: kind).contains { $0.frame.contains(point) } }
    }

    /// The video, audio, photo or GIF under both fingers where they went down, if they share one:
    /// noted the moment the second finger lands, before any gesture of the list moves.
    func noteFingers(_ points: [CGPoint]) {
        guard spreading == nil else { return }
        guard points.count == 2, !collectionView.isEditing, !model.selecting,
              let first = collectionView.indexPathForItem(at: points[0]), first == collectionView.indexPathForItem(at: points[1]),
              let entry = entry(at: first), MediaStage.supported(entry), !entry.inTrash,
              let cell = collectionView.layoutAttributesForItem(at: first)?.frame else { spreadEntry = nil; return }
        spreadEntry = (entry, cell.size)
    }
    /// Fingers went down on the list. Two of them on the icons belong to the size from here on.
    func fingersLanded(_ count: Int) {
        let before = claim.claimed
        claim.down(count, sizes: shown.layout == .grid && !holding && model.activeExplorerDrag == nil)
        guard claim.claimed, !before else { return }
        // Two fingers never pull the list down, so the sign of reading again does not come. (A list that is pulled already
        // goes back by itself.)
        if collectionView.contentOffset.y >= -collectionView.adjustedContentInset.top { collectionView.bounces = false }
        // The first finger may have pressed a tile already.
        for cell in collectionView.visibleCells where cell.isHighlighted { cell.isHighlighted = false }
    }
    func fingersUp(_ count: Int) {
        claim.up(count)
        guard claim.claimed, claim.fingers == 0 else { return }
        // UIKit hears of the last finger after this, and must still be refused.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            self.claim.released()
            if !self.claim.claimed { self.collectionView.bounces = true }
        }
    }
    func fingersLifted() { spreadEntry = nil; spreadHold = false; selectionRefused = false }

    /// Fingers on one media file that are not clearly moving together (a swipe selects).
    var spreadPossible: Bool {
        if spreading != nil || spreadHold { return true }
        guard spreadEntry != nil else { return false }
        guard let motion = watcher?.motion() else { return true }
        return !(motion.travel >= 8 && motion.travel > abs(motion.spread) * 1.5)
    }

    @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
        // A picture opened by this spread follows the fingers until they lift.
        if let spreading { follow(gesture, spreading); return }
        // Two fingers spread on one media file open it as a picture that plays it over and over.
        if let spread = spreadEntry {
            if gesture.state == .changed, gesture.scale > 1.18, !painting { openSpread(gesture, spread) }
            else if [.ended, .cancelled, .failed].contains(gesture.state) { spreadEntry = nil }
            // Fingers that come together on a large picture make the icons smaller, like anywhere else.
            guard gesture.state == .changed, gesture.scale < 0.9, shown.layout == .grid else { return }
            spreadEntry = nil
        }
        switch gesture.state {
        case .began: pinchStart = nil; pinchDone = false
        case .changed:
            guard !pinchDone, !holding, !painting, state.layout == .grid, gesture.scale > 0 else { return }
            // With one finger left its place jumps to that finger, and the size is no question any more.
            guard gesture.numberOfTouches >= 2 else { pinchDone = true; endResizing(); return }
            var point = gesture.location(in: collectionView)
            point.y -= collectionView.contentOffset.y
            if pinchStart == nil {
                // Two fingers that scroll never keep quite the same distance.
                guard abs(log(gesture.scale)) > 0.035, model.activeExplorerDrag == nil, beginResizing(at: point, fingers: true) else { return }
                holdWatcher?.pinching()
                pinchStart = gesture.scale
            }
            guard let start = pinchStart else { return }
            resize(ratio: Double(gesture.scale / start), at: point)
        case .ended: pinchStart = nil; pinchDone = false; endResizing()
        case .cancelled, .failed: pinchStart = nil; dropResizing(applyWaitingRows: true)
        default: break
        }
    }
    private func openSpread(_ gesture: UIPinchGestureRecognizer, _ spread: (entry: ExplorerEntry, tile: CGSize)) {
        spreadEntry = nil; pinchStart = nil; spreadHold = true
        let id = UUID()
        // The tile's size, as wide as it shows its media (a list row by its height).
        let tile = CGSize(width: min(spread.tile.width, spread.tile.height * 16 / 9), height: spread.tile.height)
        spreading = (id, tile)
        // The list stops scrolling under the fingers.
        collectionView.panGestureRecognizer.isEnabled = false; collectionView.panGestureRecognizer.isEnabled = true
        Haptics.tap()
        if let frame = LibraryMediaSpread.frame(gesture, tileWidth: tile.width, id: id, model: model) { model.stage.spread(id, frame: frame.points, place: frame.place) }
        model.openLoopingPicture(spread.entry, id: id)
    }
    private func follow(_ gesture: UIPinchGestureRecognizer, _ spread: (id: UUID, tile: CGSize)) {
        switch gesture.state {
        case .changed:
            // Fingers back together (closer than where they began): letting go closes it,
            // and the picture says so (with a tap felt as it starts and stops saying it).
            let closing = gesture.scale < 1
            if closing != spreadClosing { spreadClosing = closing; if closing { Haptics.lift() } else { Haptics.tap() } }
            if let frame = LibraryMediaSpread.frame(gesture, tileWidth: spread.tile.width, id: spread.id, model: model) {
                model.stage.spread(spread.id, frame: frame.points, place: frame.place, closing: closing)
            }
        case .ended, .cancelled, .failed:
            spreading = nil; spreadClosing = false
            model.stage.endSpread(spread.id, close: gesture.state == .ended && gesture.scale < 1)
        default: break
        }
    }

    // MARK: Holding to pick folders

    /// Whether a finger at `point` may hold: empty space (no item, header or footer) at the public top level.
    func mayHold(at point: CGPoint) -> Bool {
        currentRows && state.holdPicks && !model.selecting && swipe?.active != true && beside(point)
    }
    /// False when the list scrolls already.
    func beginHold() -> Bool {
        guard state.holdPicks, !holding, !collectionView.isDragging else { return false }
        holding = true; heldPicks = []
        // The held finger does not scroll the list.
        collectionView.panGestureRecognizer.isEnabled = false
        return true
    }
    func endHold(clearingPicks: Bool = true) {
        guard holding else { return }
        holding = false
        collectionView.panGestureRecognizer.isEnabled = true
        if clearingPicks { model.endHold() }
    }
    /// Another finger touches a folder while holding: it shows at once as selected, the same for every folder.
    func holdTouch(at point: CGPoint) {
        guard holding, let indexPath = collectionView.indexPathForItem(at: point), let entry = entry(at: indexPath), entry.folder else { return }
        Haptics.tap()
        if !model.selection.contains(entry.id) { model.addSelection(entry) }
        // Touched once more, it answers once more.
        guard !Design.Motion.reduced, let cell = collectionView.cellForItem(at: indexPath) as? ExplorerTileCell else { return }
        cell.contentView.transform = CGAffineTransform(scaleX: 0.93, y: 0.93)
        Design.Motion.animate(.pop) { cell.contentView.transform = .identity }
    }
    /// The touch was no tap: a folder not picked before is not selected any more.
    func holdLetGo(at point: CGPoint) {
        guard holding, let indexPath = collectionView.indexPathForItem(at: point), let entry = entry(at: indexPath), !heldPicks.contains(entry.id) else { return }
        model.removeSelection(entry.id)
    }
    /// Another finger tapped while holding: a folder there is picked.
    func holdTap(at point: CGPoint) {
        guard holding, let indexPath = collectionView.indexPathForItem(at: point), let entry = entry(at: indexPath) else { return }
        heldPicks.insert(entry.id)
        model.pickHeld(entry)
    }
    /// Two quick taps that were no hold: the row opens as usual.
    func openRow(at point: CGPoint) {
        guard let indexPath = collectionView.indexPathForItem(at: point) else { return }
        openTapped(indexPath)
    }
}
