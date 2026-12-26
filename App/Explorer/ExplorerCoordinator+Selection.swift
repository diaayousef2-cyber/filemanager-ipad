import SwiftUI
import UIKit
import FileManagerCore

/// Tapping, selecting one by one and painting with two fingers, and folders that open under dragged rows.
extension ExplorerCoordinator: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        !claim.claimed && !selectionRefused && (collectionView.isEditing || dropActive)
    }
    // Two fingers on the icons change their size: no row answers them, neither while they are down nor as they lift.
    func collectionView(_ collectionView: UICollectionView, shouldDeselectItemAt indexPath: IndexPath) -> Bool { !claim.claimed }
    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { !claim.claimed }
    func collectionView(_ collectionView: UICollectionView, canPerformPrimaryActionForItemAt indexPath: IndexPath) -> Bool { !claim.claimed }
    func collectionView(_ collectionView: UICollectionView, performPrimaryActionForItemAt indexPath: IndexPath) {
        // While a finger holds empty space, taps pick folders (see `HoldWatcher`) and open nothing.
        guard !claim.claimed, !holdPending else { return }
        openTapped(indexPath)
    }
    func openTapped(_ indexPath: IndexPath) {
        guard !holding, !collectionView.isEditing, !model.selecting, let entry = entry(at: indexPath) else { return }
        collectionView.becomeFirstResponder()
        if choosing {
            choosing = false
            // Once the list is done with this tap: in select mode it would take the same tap for one that lets go of the row again.
            let context = state.context
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.context == context, !self.model.selecting else { return }
                Design.Motion.run { self.model.selecting = true; self.model.addSelection(entry) }
                self.lastChosen = entry.id
            }
            return
        }
        open(entry)
    }
    /// What opens grows out of the row's picture.
    func open(_ entry: ExplorerEntry) {
        let rect = picture(of: entry.id)
        if entry.folder { opening = rect.map { (entry.id, $0) } }
        let point: UnitPoint? = rect.flatMap { rect in
            guard let window = container.window, window.bounds.width > 0, window.bounds.height > 0 else { return nil }
            let place = container.convert(rect, to: window)
            return UnitPoint(x: place.midX / window.bounds.width, y: place.midY / window.bounds.height)
        }
        model.navigate(entry, from: point)
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let entry = entry(at: indexPath) else { return }
        if collectionView.isEditing {
            if painting { model.addSelection(entry) }
            else {
                collectionView.deselectItem(at: indexPath, animated: false)
                if extending, canExtend(to: entry) { extend(to: entry) } else { toggle(entry) }
            }
        } else {
            // Spring-loaded folder while dragging.
            collectionView.deselectItem(at: indexPath, animated: false)
            if entry.folder { opening = picture(of: entry.id).map { (entry.id, $0) }; openLoaded(entry) }
        }
    }
    func toggle(_ entry: ExplorerEntry) { model.toggleSelection(entry); lastChosen = model.selection.contains(entry.id) ? entry.id : nil }

    // MARK: From one row to another

    /// A row was chosen before, is still chosen and still here, and this one is not yet.
    func canExtend(to entry: ExplorerEntry) -> Bool {
        guard model.selecting, let first = lastChosen, first != entry.id, model.selection.contains(first) else { return false }
        return !model.selection.contains(entry.id) && shown.listing.index[first] != nil && shown.listing.index[entry.id] != nil
    }
    /// Chooses everything between the row chosen last and this one. What a folded section hides is left out.
    func extend(to entry: ExplorerEntry) {
        guard canExtend(to: entry), let first = lastChosen.flatMap({ shown.listing.index[$0] }), let last = shown.listing.index[entry.id] else { return }
        Design.Motion.run { for run in shown.map.rows(between: first, and: last) { model.select(run, of: shown.listing.revision) } }
        lastChosen = entry.id
    }
    private func openLoaded(_ entry: ExplorerEntry) { if entry.albumID != nil { model.openAlbum(entry) } else { model.openFolder(entry) } }
    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard painting, let entry = entry(at: indexPath) else { return }
        model.removeSelection(entry.id)
    }
    /// In the list, two fingers select by moving together; among icons they change the size and select nothing (there,
    /// one finger moved sideways paints in select mode). On one media file, fingers moving apart (or back
    /// together) spread it into a picture instead, and once a spread opened one, nothing selects
    /// until the fingers lift.
    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        if spreading != nil || spreadHold || holding || claim.claimed || resizing != nil { return false }
        // A click with Command or Shift held asks here too, without a finger moving. The system's own way ended with a row marked
        // and nothing counted, so it goes on as a plain tap (see `openTapped`).
        if choosing { return false }
        // Among icons two fingers change the size, whatever the system counts at this moment; painting is for select mode.
        if shown.layout == .grid, !model.selecting { return false }
        if shown.layout == .grid, collectionView.gestureRecognizers?.contains(where: { $0 is UIPanGestureRecognizer && $0.numberOfTouches > 1 }) == true { return false }
        // The fingers as the list's own two-finger pan sees them, in case it asks before the
        // watcher heard of them.
        if spreadEntry == nil, let pan = collectionView.gestureRecognizers?.first(where: { $0 is UIPanGestureRecognizer && $0.numberOfTouches == 2 }) {
            noteFingers((0..<2).map { pan.location(ofTouch: $0, in: collectionView) })
        }
        // On one media file: only fingers clearly moving together (a swipe) select; anything
        // like a spread is left to the pinch.
        return !spreadPossible
    }
    func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        if spreadPossible || claim.claimed {
            selectionRefused = true
            if collectionView.isEditing, !model.selecting { collectionView.isEditing = false }
            return
        }
        // Selecting now: these fingers no longer spread a picture.
        spreadEntry = nil
        painting = true
        collectionView.isEditing = true
        if !model.selecting { Design.Motion.run { model.selecting = true } }
    }
    func collectionViewDidEndMultipleSelectionInteraction(_ collectionView: UICollectionView) {
        selectionRefused = false
        painting = false
        for indexPath in collectionView.indexPathsForSelectedItems ?? [] { collectionView.deselectItem(at: indexPath, animated: false) }
    }
    func collectionView(_ collectionView: UICollectionView, shouldSpringLoadItemAt indexPath: IndexPath, with context: UISpringLoadedInteractionContext) -> Bool {
        guard let entry = entry(at: indexPath), entry.folder, !entry.inTrash, !model.dragging.contains(entry.id) else { return false }
        // With room made elsewhere another row may be drawn here: only the one that lights up opens.
        return model.activeExplorerDrag == nil || dropSpot == entry.id
    }

    // MARK: Showing rows

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        displayed(cell, at: indexPath)
        if resizing != nil { standSized(cell, at: indexPath) }
        else if gap != nil { stand(cell, at: indexPath) }
        // Drawn at another size when it left the screen.
        else if !lifting, !cell.transform.isIdentity { cell.transform = .identity }
        if lifting, cell.alpha != 1 { cell.alpha = 1 }
    }
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) { hidden(cell) }
}
