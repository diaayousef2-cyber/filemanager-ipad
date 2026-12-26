import SwiftUI
import UIKit
import FileManagerCore

/// The menu of a row and of empty space, swipe actions, and the keyboard.
extension ExplorerCoordinator {
    /// What a menu was opened on, to refuse its actions once that is no longer the row on screen.
    private final class ContextItem: NSObject, NSCopying {
        let entry: ExplorerEntry?
        let scope: ExplorerPresentationScope
        let place: String
        init(_ entry: ExplorerEntry?, scope: ExplorerPresentationScope, place: String) { self.entry = entry; self.scope = scope; self.place = place }
        nonisolated func copy(with zone: NSZone? = nil) -> Any { self }
    }
    private func current(_ item: ContextItem) -> Bool {
        guard currentRows, item.scope.permitsInteraction(in: model), state.style.presentationVisible, state.context == item.place else { return false }
        guard let entry = item.entry else { return true }
        return stillThere(entry)
    }
    private func stillThere(_ entry: ExplorerEntry) -> Bool {
        shown.listing.entry(entry.id).map { ExplorerSelectionWitness($0) == ExplorerSelectionWitness(entry) } ?? false
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard !claim.claimed else { return nil }
        guard let first = indexPaths.first else { return placeMenu(at: point) }
        guard let entry = entry(at: first) else { return nil }
        // Very many chosen rows are neither gathered nor checked one by one for a menu: an action takes those that are chosen
        // when it runs, and what was replaced meanwhile is no longer chosen (`AppModel.updateVisible`).
        let many = model.selection.count > ItemActions.manyRows && model.selection.contains(entry.id)
        let targets = many ? [entry] : indexPaths.count > 1 ? indexPaths.compactMap { self.entry(at: $0) } : model.targets(entry)
        let item = ContextItem(entry, scope: .current(model), place: state.context)
        guard state.style.session == item.scope.presentation, current(item) else { return nil }
        let model = model
        return UIContextMenuConfiguration(identifier: item, previewProvider: { [weak self] in
            guard self?.current(item) == true, entry.albumID == nil else { return nil }
            return ItemPreviewController(entry: entry, model: model, scope: item.scope)
        }, actionProvider: { [weak self] _ in
            guard self?.current(item) == true else { return nil }
            var groups = many ? ItemActions.forSelection(model) : ItemActions.groups(for: targets, model: model)
            if let self, self.canExtend(to: entry) {
                groups.insert(ItemActionGroup("extend", [ItemAction("selectToHere", "Select Up to Here", "checklist") { [weak self] in self?.extend(to: entry) }]), at: 0)
            }
            return ItemMenuBuilder.menu(groups) { [weak self] in
                guard let self, self.current(item) else { return false }
                return targets.allSatisfy(self.stillThere)
            }
        })
    }
    /// Empty space: what can be added here, and selecting. Not where a held finger picks folders.
    private func placeMenu(at point: CGPoint) -> UIContextMenuConfiguration? {
        guard currentRows, !state.holdPicks, !model.selecting, collectionView.indexPathForItem(at: point) == nil else { return nil }
        let item = ContextItem(nil, scope: .current(model), place: state.context), model = model
        var groups = ItemActions.adding(model)
        if !model.visible.isEmpty { groups.append(ItemActionGroup("select", [ItemAction("select", "Select", "checkmark.circle") { Design.Motion.run { model.selecting = true } }])) }
        guard !groups.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: item, previewProvider: nil) { [weak self] _ in ItemMenuBuilder.menu(groups) { self?.current(item) == true } }
    }
    func collectionView(_ collectionView: UICollectionView, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionCommitAnimating) {
        guard let item = configuration.identifier as? ContextItem, let entry = item.entry, current(item) else { return }
        animator.addCompletion { [weak self] in
            guard let self, self.current(item) else { return }
            self.model.navigate(entry)
        }
    }
    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        lifted(collectionView.cellForItem(at: indexPath))
    }
    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        lifted(collectionView.cellForItem(at: indexPath))
    }
    /// A tile lifts in its own round shape. Rows keep the system's.
    private func lifted(_ cell: UICollectionViewCell?) -> UITargetedPreview? {
        guard let cell = cell as? ExplorerTileCell, cell.window != nil else { return nil }
        return UITargetedPreview(view: cell.contentView, parameters: Self.outline(of: cell))
    }
    static func outline(of cell: ExplorerTileCell) -> UIPreviewParameters {
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: cell.contentView.bounds, cornerRadius: cell.shown?.radius ?? Design.Radius.card)
        return parameters
    }

    // MARK: Swipe actions (list)

    func swipeActions(_ indexPath: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
        guard let entry = entry(at: indexPath), !model.selecting else { return nil }
        let item = ContextItem(entry, scope: .current(model), place: state.context)
        guard current(item) else { return nil }
        // The same actions as in the menu, found by their names.
        let all = ItemActions.groups(for: [entry], model: model).flatMap(\.actions)
        func swipe(_ id: String, _ title: String, _ color: UIColor) -> UIContextualAction? {
            guard let action = all.first(where: { $0.id == id }) else { return nil }
            // Tinted rather than destructive: the row stays until the listing refreshes.
            let swipe = UIContextualAction(style: .normal, title: title) { [weak self] _, _, done in
                guard let self, self.current(item) else { done(false); return }
                action.run(); done(true)
            }
            swipe.image = UIImage(systemName: action.symbol); swipe.backgroundColor = color
            return swipe
        }
        let actions = leading
            ? [swipe("restore", "Restore", Design.Palette.green.uiColor), swipe("share", "Share", Design.Palette.blue.uiColor), entry.inTrash ? nil : swipe("info", "Info", Design.Palette.graphite.uiColor)]
            : [swipe("remove", "Remove", Design.Palette.orange.uiColor) ?? swipe("deletePermanently", "Delete", Design.Palette.red.uiColor) ?? swipe("delete", "Delete", Design.Palette.red.uiColor), swipe("rename", "Rename", Design.Palette.indigo.uiColor)]
        let offered = actions.compactMap { $0 }
        guard !offered.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: offered)
        configuration.performsFirstActionWithFullSwipe = leading
        return configuration
    }

    // MARK: Keyboard

    private var focusedEntry: ExplorerEntry? {
        guard let cell = UIFocusSystem.focusSystem(for: collectionView)?.focusedItem as? UICollectionViewCell,
              let indexPath = collectionView.indexPath(for: cell) else { return nil }
        return entry(at: indexPath)
    }
    var hasTargets: Bool { currentRows && (!model.selection.isEmpty || focusedEntry != nil) }
    private var keyboardTargets: [ExplorerEntry] {
        if !model.selection.isEmpty { return model.selectedEntries }
        return focusedEntry.map { [$0] } ?? []
    }
    func copyTargets(cut: Bool) { model.copyToClipboard(keyboardTargets, cut: cut) }
    func deleteTargets() { model.source.remove(keyboardTargets) }
    func indexPathForPreferredFocusedView(in collectionView: UICollectionView) -> IndexPath? {
        defer { focusTarget = nil }
        return focusTarget.flatMap { shownEntry($0) == nil ? nil : $0 }
    }
    /// Space previews (folders and albums show Get Info); letters jump to the first matching name; Escape ends selecting.
    func handle(_ key: UIKey) -> Bool {
        guard currentRows, key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty else { return false }
        if key.keyCode == .keyboardEscape, model.selecting { Design.Motion.run { model.selecting = false }; return true }
        if key.keyCode == .keyboardSpacebar, let entry = focusedEntry {
            if model.selecting { if key.modifierFlags.contains(.shift), canExtend(to: entry) { extend(to: entry) } else { toggle(entry) } }
            else if let album = entry.albumID { model.albumSheet = .info(album) }
            else if entry.folder { model.sheet = .info([entry]) } else { open(entry) }
            return true
        }
        let characters = key.charactersIgnoringModifiers
        guard characters.count == 1, let scalar = characters.unicodeScalars.first, CharacterSet.alphanumerics.contains(scalar) else { return false }
        let now = Date()
        typed = now.timeIntervalSince(typedAt) > 1 ? characters : typed + characters
        typedAt = now
        jump(to: typed)
        return true
    }
    private func jump(to prefix: String) {
        typing?.cancel()
        let listing = shown.listing
        typing = Task { [weak self] in
            let found = try? await BackgroundWork.run { try ExplorerArrangement.firstName(prefix, in: listing.items) { try Task.checkCancellation() }.map { listing.items[$0].id } }
            guard let self, !Task.isCancelled, self.currentRows, self.shown.listing.revision == listing.revision, let id = found else { return }
            self.model.highlighted = id
        }
    }
}
