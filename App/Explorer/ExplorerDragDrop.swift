import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// One O(n) capture per selection change. The collection asks about the item
/// under the finger at display rate; neither its identifier set nor its common
/// parent should be rebuilt for each of those hover proposals.
struct ExplorerDragIndex {
    var ids: Set<String> = []
    var commonParent: FolderTarget?
    @MainActor init(_ entries: [ExplorerEntry] = []) {
        guard let first = entries.first else { return }
        commonParent = AppModel.directParent(of: first)
        ids.reserveCapacity(entries.count)
        for entry in entries {
            ids.insert(entry.id)
            if let commonParent, AppModel.directParent(of: entry) != commonParent { self.commonParent = nil }
        }
    }
}

private struct ExplorerDragContext {
    let session: FileInteractionSession
    let id = UUID()
}

/// Drop proposals and the final operation use the same typed folder identity. A public
/// root is not a private root, even though both used to look like a missing parent ID.
enum ExplorerLocalDrop: Equatable {
    case forbidden, arrange, transfer(FolderTarget)
    static func route(_ index: ExplorerDragIndex, pointed: FolderTarget?, open: FolderTarget?, canArrange: Bool) -> Self {
        guard !index.ids.isEmpty, let target = pointed ?? open else { return .forbidden }
        if index.commonParent == target { return pointed == nil && canArrange ? .arrange : .forbidden }
        return .transfer(target)
    }
    @MainActor static func route(_ entries: [ExplorerEntry], pointed: FolderTarget?, open: FolderTarget?, canArrange: Bool) -> Self {
        route(ExplorerDragIndex(entries), pointed: pointed, open: open, canArrange: canArrange)
    }
}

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
        session.localContext = ExplorerDragContext(session: model.fileInteractionSession)
        return entries.map(dragItem)
    }
    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id,
              let entry = entry(at: indexPath), !entry.anchor, !model.dragging.contains(entry.id) else { return [] }
        model.draggedEntries.append(entry)
        return [dragItem(entry)]
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession else { return }
        model.activeExplorerDrag = origin.id
        model.draggedEntries = session.items.compactMap { $0.localObject as? ExplorerEntry }
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, model.activeExplorerDrag == origin.id else { return }
        model.activeExplorerDrag = nil; model.draggedEntries = []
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
        guard currentRows else { return false }
        if session.localDragSession != nil { return true }
        return model.canImport && session.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnter session: UIDropSession) { dropActive = true }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) { dropActive = false; model.stage.preview.dropZone = nil }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) { dropActive = false; model.stage.preview.dropZone = nil }

    /// One media file of this library dragged to an edge of the app: the side it would dock on,
    /// as a picture that plays it over and over.
    private func edgeDock(_ session: UIDropSession, in collectionView: UICollectionView) -> (entry: ExplorerEntry, side: StageDockSide)? {
        guard let origin = session.localDragSession?.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id,
              let entry = model.dockableDrag else { return nil }
        let point = session.location(in: collectionView), visible = collectionView.bounds
        guard let side = StageSnap.dockZone(x: point.x, y: point.y, bounds: StageRect(visible), edge: 56) else { return nil }
        return (entry, side)
    }

    /// The folder under the finger, when it can take the dragged items.
    private func folder(at session: UIDropSession, in collectionView: UICollectionView) -> ExplorerEntry? {
        guard let indexPath = collectionView.indexPathForItem(at: session.location(in: collectionView)),
              let entry = entry(at: indexPath), entry.folder, !entry.inTrash, model.ofOpenLibrary(entry),
              !model.dragging.contains(entry.id) else { return nil }
        return entry
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard currentRows else {
            if model.stage.preview.dropZone != nil { model.stage.preview.dropZone = nil }
            return UICollectionViewDropProposal(operation: .forbidden)
        }
        let dock = edgeDock(session, in: collectionView)
        if model.stage.preview.dropZone != dock?.side { model.stage.preview.dropZone = dock?.side }
        if dock != nil { return UICollectionViewDropProposal(operation: .copy, intent: .unspecified) }
        let pointed = folder(at: session, in: collectionView).map(Self.target(of:))
        let open = model.browsingFolder ? model.openFolderTarget : nil
        if let local = session.localDragSession, let origin = local.localContext as? ExplorerDragContext {
            guard origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id else { return UICollectionViewDropProposal(operation: .forbidden) }
            switch ExplorerLocalDrop.route(model.dragIndex, pointed: pointed, open: open, canArrange: model.canArrange) {
            case .forbidden: return UICollectionViewDropProposal(operation: .forbidden)
            case .arrange: return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
            case .transfer: return UICollectionViewDropProposal(operation: .move, intent: pointed == nil ? .unspecified : .insertIntoDestinationIndexPath)
            }
        }
        guard model.canImport, pointed != nil || open != nil else { return UICollectionViewDropProposal(operation: .forbidden) }
        return UICollectionViewDropProposal(operation: .copy, intent: pointed == nil ? .unspecified : .insertIntoDestinationIndexPath)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        dropActive = false
        let session = coordinator.session
        model.stage.preview.dropZone = nil
        guard currentRows else { return }
        let pointed = folder(at: session, in: collectionView).map(Self.target(of:))
        let open = model.browsingFolder ? model.openFolderTarget : nil
        if let local = session.localDragSession, let origin = local.localContext as? ExplorerDragContext {
            guard origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id else { return }
            if let dock = edgeDock(session, in: collectionView) { model.openLoopingPicture(dock.entry, dock: dock.side); return }
            let entries = coordinator.items.compactMap { $0.dragItem.localObject as? ExplorerEntry }
                .filter { !$0.anchor && !$0.inTrash && model.ofOpenLibrary($0) }
            switch ExplorerLocalDrop.route(entries, pointed: pointed, open: open, canArrange: model.canArrange) {
            case .forbidden: return
            case .arrange: arrange(entries, at: coordinator.destinationIndexPath, in: collectionView)
            case .transfer(let target): model.transfer(entries, to: target, copy: false)
            }
        } else if model.canImport, let target = pointed ?? open {
            importDropped(coordinator.items.map(\.dragItem.itemProvider), into: target)
        }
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
    /// Copies each dropped file into its own staging folder inside the load callback (the
    /// system deletes its copy afterwards), then imports them all and removes the staging.
    private func importDropped(_ providers: [NSItemProvider], into target: FolderTarget) {
        let origin = model.fileInteractionSession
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
                guard let self, self.model.fileInteractionSession == origin else { collector.discard(); return }
                let (urls, failure) = collector.take()
                if urls.isEmpty {
                    if let failure { self.model.notice = failure.localizedDescription }
                    return
                }
                self.model.importURLs(urls, into: target, cleanup: urls.map { $0.deletingLastPathComponent() }, startedIn: origin)
                if let failure { self.model.notice = "Some dropped items could not be read: " + failure.localizedDescription }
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
