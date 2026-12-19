import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// Drag and drop for the explorer collection.
///
/// - Dragging: public files carry a file representation, so other apps (Files, Mail, …) receive a
///   copy; every item also carries its in-app identifier. Private items carry only the in-app
///   identifier, visible to this process alone: copying out of the private library takes Share
///   or Export, which ask first.
/// - Dropping in-app items on a folder (or a spring-loaded folder, or the open folder) moves them.
/// - Dropping items of the open folder between other items arranges them by hand (Manual order).
/// - Dropping from other apps imports into the folder under the finger or the open folder.
extension ExplorerCoordinator {
    // MARK: Drag

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let entry = entry(at: indexPath), !entry.anchor else { return [] }
        let entries = model.selection.contains(entry.id) ? model.selectedEntries.filter { !$0.anchor } : [entry]
        return entries.map(dragItem)
    }
    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] {
        guard let entry = entry(at: indexPath), !entry.anchor, !model.dragging.contains(entry.id) else { return [] }
        model.draggedEntries.append(entry)
        return [dragItem(entry)]
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        model.draggedEntries = session.items.compactMap { $0.localObject as? ExplorerEntry }
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        model.draggedEntries = []
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        // Private items never leave the app by dragging.
        session.items.contains { ($0.localObject as? ExplorerEntry)?.vaultID != nil }
    }
    private func dragItem(_ entry: ExplorerEntry) -> UIDragItem {
        let provider = NSItemProvider()
        if entry.vaultID == nil, entry.trashedID == nil, let path = entry.publicPath, let url = try? model.publicStore.fileURL(path) {
            let type: UTType = entry.folder ? .folder : (UTType(filenameExtension: entry.ext) ?? .data)
            provider.registerFileRepresentation(for: type, visibility: .all, openInPlace: false) { completion in
                completion(url, false, nil); return nil
            }
            provider.suggestedName = entry.name
        }
        let id = entry.id
        provider.registerDataRepresentation(for: .fileManagerItem, visibility: .ownProcess) { completion in
            completion(Data(id.utf8), nil); return nil
        }
        let item = UIDragItem(itemProvider: provider)
        item.localObject = entry
        return item
    }

    // MARK: Drop

    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
        if session.localDragSession != nil { return true }
        return model.canImport && session.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnter session: UIDropSession) { dropActive = true }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) { dropActive = false; model.stage.preview.dropZone = nil }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) { dropActive = false; model.stage.preview.dropZone = nil }

    /// One media file of this library dragged to an edge of the app: the side it would dock on,
    /// as a picture that plays it over and over.
    private func edgeDock(_ session: UIDropSession, in collectionView: UICollectionView) -> (entry: ExplorerEntry, side: StageDockSide)? {
        guard session.localDragSession != nil, model.draggedEntries.count == 1, let entry = model.draggedEntries.first,
              MediaStage.supported(entry), !entry.inTrash, (entry.vaultID != nil) == model.inVault else { return nil }
        let point = session.location(in: collectionView), visible = collectionView.bounds
        guard let side = StageSnap.dockZone(x: point.x, y: point.y, bounds: StageRect(visible), edge: 56) else { return nil }
        return (entry, side)
    }

    /// The folder under the finger, when it can take the dragged items.
    private func folder(at session: UIDropSession, in collectionView: UICollectionView) -> ExplorerEntry? {
        guard let indexPath = collectionView.indexPathForItem(at: session.location(in: collectionView)),
              let entry = entry(at: indexPath), entry.folder, !entry.inTrash, (entry.vaultID != nil) == model.inVault,
              !model.dragging.contains(entry.id) else { return nil }
        return entry
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        let dock = edgeDock(session, in: collectionView)
        if model.stage.preview.dropZone != dock?.side { model.stage.preview.dropZone = dock?.side }
        if dock != nil { return UICollectionViewDropProposal(operation: .copy, intent: .unspecified) }
        let local = session.localDragSession != nil
        if let folder = folder(at: session, in: collectionView) {
            if local, !model.draggedEntries.isEmpty, model.draggedEntries.allSatisfy({ isInside($0, folder: folder) }) {
                return UICollectionViewDropProposal(operation: .forbidden)
            }
            return UICollectionViewDropProposal(operation: local ? .move : .copy, intent: .insertIntoDestinationIndexPath)
        }
        guard model.browsingFolder else { return UICollectionViewDropProposal(operation: .forbidden) }
        if local {
            // Items of this folder are being arranged; items from elsewhere move here.
            if !model.draggedEntries.isEmpty, model.draggedEntries.allSatisfy({ isInOpenFolder($0) }) {
                return model.canArrange ? UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
                    : UICollectionViewDropProposal(operation: .forbidden)
            }
            return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
        }
        return UICollectionViewDropProposal(operation: model.canImport ? .copy : .forbidden, intent: .unspecified)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        dropActive = false
        let session = coordinator.session
        model.stage.preview.dropZone = nil
        if let dock = edgeDock(session, in: collectionView) { model.openLoopingPicture(dock.entry, dock: dock.side); return }
        let target: FolderTarget
        if let folder = folder(at: session, in: collectionView) { target = Self.target(of: folder) }
        else if model.browsingFolder { target = model.inVault ? .vaultFolder(model.vaultFolder) : .publicFolder(model.publicFolder) }
        else { return }
        let local = coordinator.items.compactMap { $0.dragItem.localObject as? ExplorerEntry }
        if !local.isEmpty, folder(at: session, in: collectionView) == nil, model.browsingFolder, local.allSatisfy({ isInOpenFolder($0) }) {
            if model.canArrange { arrange(local, at: coordinator.destinationIndexPath, in: collectionView) }
            return
        }
        if !local.isEmpty {
            let moving = local.filter { !$0.anchor && ($0.vaultID != nil) == model.inVault }
            guard !moving.isEmpty else { return }
            model.transfer(moving, to: target, copy: false)
            return
        }
        importDropped(coordinator.items.map(\.dragItem.itemProvider), into: target)
    }
    /// Places the dragged items before the item now at `indexPath` (or after the section's last
    /// item), switching the folder to Manual order with an Undo.
    private func arrange(_ items: [ExplorerEntry], at indexPath: IndexPath?, in collectionView: UICollectionView) {
        var target: String?
        if let indexPath {
            if let id = dataSource.itemIdentifier(for: indexPath) { target = id }
            else {
                // Past the end of a section: before the first item of the next nonempty one.
                let snapshot = dataSource.snapshot()
                let sections = snapshot.sectionIdentifiers
                if indexPath.section < sections.count {
                    for section in sections[(indexPath.section + 1)...] {
                        if let first = snapshot.itemIdentifiers(inSection: section).first { target = first; break }
                    }
                }
            }
        }
        let moving = items.map(\.id)
        if let target, moving.contains(target) { return }
        let previous = model.sort
        model.reorder(moving, before: target)
        if previous != .manual {
            let model = model
            model.showToast("Arranged by hand. Sort By → Manual keeps this order.", symbol: "hand.draw", actionTitle: "Undo") { model.sort = previous }
        }
    }
    static func target(of folder: ExplorerEntry) -> FolderTarget {
        if let id = folder.vaultID { return .vaultFolder(id) }
        return .publicFolder(folder.publicPath ?? "")
    }
    private func isInOpenFolder(_ entry: ExplorerEntry) -> Bool {
        if let path = entry.publicPath { return entry.vaultID == nil && PublicStore.parent(of: path) == model.publicFolder }
        return entry.parentID == model.vaultFolder
    }
    private func isInside(_ entry: ExplorerEntry, folder: ExplorerEntry) -> Bool {
        if let path = entry.publicPath, let target = folder.publicPath { return PublicStore.parent(of: path) == target }
        return entry.vaultID != nil && entry.parentID == folder.vaultID
    }

    /// Copies each dropped file into its own staging folder inside the load callback (the
    /// system deletes its copy afterwards), then imports them all and removes the staging.
    private func importDropped(_ providers: [NSItemProvider], into target: FolderTarget) {
        let collector = DropCollector()
        let group = DispatchGroup()
        for provider in providers {
            // File contents or a folder; a dragged link's URL type is not a file to import.
            let types = provider.registeredContentTypes.filter { $0 != .fileManagerItem && !$0.conforms(to: .url) }
            guard let type = types.first(where: { $0.conforms(to: .data) || $0.conforms(to: .directory) }) else { continue }
            let suggested = provider.suggestedName
            group.enter()
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                defer { group.leave() }
                guard let url else { if let error { collector.fail(error) }; return }
                do {
                    let folder = try StagingArea.freshURL()
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                    var name = url.lastPathComponent
                    if let suggested, !suggested.isEmpty, (try? PathPolicy.filename(suggested)) != nil {
                        name = ExplorerArrangement.pathExtension(suggested).isEmpty && !url.pathExtension.isEmpty ? suggested + "." + url.pathExtension : suggested
                    }
                    if (try? PathPolicy.filename(name)) == nil { name = "Dropped Item" + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension) }
                    let staged = folder.appendingPathComponent(name)
                    do { try FileManager.default.copyItem(at: url, to: staged) }
                    catch { try? FileManager.default.removeItem(at: folder); throw error }
                    collector.add(staged)
                } catch { collector.fail(error) }
            }
        }
        group.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { collector.discard(); return }
                let (urls, failure) = collector.take()
                if urls.isEmpty {
                    if let failure { self.model.notice = failure.localizedDescription }
                    return
                }
                self.model.importURLs(urls, into: target, cleanup: urls.map { $0.deletingLastPathComponent() })
            }
        }
    }
}

/// Thread-safe accumulator for drop callbacks, which arrive on background queues.
private final class DropCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var failure: Error?
    func add(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    func fail(_ error: Error) { lock.lock(); if failure == nil { failure = error }; lock.unlock() }
    func take() -> ([URL], Error?) { lock.lock(); defer { lock.unlock() }; return (urls, failure) }
    func discard() { for url in take().0 { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
}
