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
        pinchDelegate.allowed = { [weak self] in self.map { $0.spreadEntry != nil || $0.spreading != nil } ?? false }
        pinch.delegate = pinchDelegate
        view.addGestureRecognizer(pinch)
        // Watches where two fingers land without taking part (both on one media file: a spread
        // opens it as a looping picture, and the list neither resizes nor starts selecting).
        let watcher = FingerWatcher(coordinator: self)
        view.addGestureRecognizer(watcher); self.watcher = watcher
        view.addGestureRecognizer(HoldWatcher(coordinator: self))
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
        // Two fingers spread on one media file open it as a picture that plays it over and over;
        // pinched in on it, nothing happens (the tiles keep their size).
        if let spread = spreadEntry {
            if gesture.state == .changed, gesture.scale > 1.18, !painting { openSpread(gesture, spread) }
            else if [.ended, .cancelled, .failed].contains(gesture.state) { spreadEntry = nil }
            return
        }
        guard state.layout == .grid, !selectionRefused, !holding else { return }
        switch gesture.state {
        case .began: pinchBase = model.display.tileSize
        case .changed:
            // Steps of 20 points: the layout changes at most a dozen times per pinch.
            guard let base = pinchBase else { return }
            pinchPoint = gesture.location(in: collectionView)
            let next = TileFit.step(base * Double(gesture.scale))
            if next != model.display.tileSize { Haptics.select(); model.display.tileSize = next }
        default: pinchBase = nil; pinchPoint = nil
        }
    }
    private func openSpread(_ gesture: UIPinchGestureRecognizer, _ spread: (entry: ExplorerEntry, tile: CGSize)) {
        spreadEntry = nil; pinchBase = nil; spreadHold = true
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
        guard currentRows, state.holdPicks, !model.selecting, swipe?.active != true, collectionView.indexPathForItem(at: point) == nil else { return false }
        let kinds = [UICollectionView.elementKindSectionHeader, Self.rootFooterKind, Self.titleKind]
        return !kinds.contains { kind in
            collectionView.visibleSupplementaryViews(ofKind: kind).contains { $0.frame.contains(point) }
        }
    }
    func beginHold() {
        guard state.holdPicks, !holding else { return }
        holding = true
        // The held finger does not scroll the list.
        collectionView.panGestureRecognizer.isEnabled = false
    }
    func endHold(clearingPicks: Bool = true) {
        guard holding else { return }
        holding = false
        collectionView.panGestureRecognizer.isEnabled = true
        if clearingPicks { model.endHold() }
    }
    /// Another finger tapped while holding: a folder there is picked.
    func holdTap(at point: CGPoint) {
        guard holding, let indexPath = collectionView.indexPathForItem(at: point), let entry = entry(at: indexPath) else { return }
        model.pickHeld(entry)
    }
}
