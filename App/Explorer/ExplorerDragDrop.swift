import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// One O(n) capture per selection change. The collection asks about the item
/// under the finger at display rate; neither its identifier set nor its common
/// parent should be rebuilt for each of those hover proposals.
struct ExplorerDragIndex {
    var ids: Set<String> = []
    /// The folder or album all of them lie in; nil when they come from several.
    var home: DropTarget?
    /// Albums among them, and rows that only refer to an original.
    var albums = false, references = false
    @MainActor init(_ entries: [ExplorerEntry] = []) {
        guard let first = entries.first else { return }
        home = AppModel.home(of: first)
        ids.reserveCapacity(entries.count)
        for entry in entries {
            ids.insert(entry.id)
            if entry.albumID != nil { albums = true } else if entry.presentationAlbumID != nil { references = true }
            if let home, AppModel.home(of: entry) != home { self.home = nil }
        }
    }
}

private struct ExplorerDragContext {
    let session: FileInteractionSession
    let entries: [ExplorerEntry]
    let id = UUID()
}

/// What dropping does. Drop proposals and the final operation use the same typed identity of a place. A public
/// root is not a private root, even though both used to look like a missing parent ID.
enum DropEffect: Equatable {
    case none
    /// Between the rows of the open place.
    case arrange
    case move(DropTarget)
    /// The originals stay where they are: out of an album into a folder, or files into an album.
    case copy(DropTarget)

    static func of(_ drag: ExplorerDragIndex, pointed: DropTarget?, open: DropTarget?, canArrange: Bool) -> Self {
        guard !drag.ids.isEmpty, let target = pointed ?? open else { return .none }
        if drag.home == target { return pointed == nil && canArrange ? .arrange : .none }
        switch target {
        case .trash: return drag.albums || drag.references ? .none : .move(target)
        case .folder: return drag.albums ? .none : drag.references ? .copy(target) : .move(target)
        // The top level holds albums only.
        case .album(nil): return drag.albums && drag.home != nil ? .move(target) : .none
        case .album: return drag.albums || drag.references ? .move(target) : .copy(target)
        }
    }
    @MainActor static func of(_ entries: [ExplorerEntry], pointed: DropTarget?, open: DropTarget?, canArrange: Bool) -> Self {
        of(ExplorerDragIndex(entries), pointed: pointed, open: open, canArrange: canArrange)
    }
}

extension AppModel {
    /// The place a row lies in.
    static func home(of entry: ExplorerEntry) -> DropTarget? {
        if entry.albumID != nil || entry.presentationAlbumID != nil { return .album(entry.presentationAlbumID) }
        return directParent(of: entry).map { .folder($0) }
    }
    /// Where a row takes other rows.
    static func dropTarget(of entry: ExplorerEntry) -> DropTarget? {
        if let album = entry.albumID { return .album(album) }
        return entry.folder && !entry.inTrash ? .folder(FolderSource.target(of: entry)) : nil
    }
    /// What dropping the dragged rows on a place would do.
    func dropEffect(on target: DropTarget) -> DropEffect {
        if case .album(let id?) = target, playlists.first(where: { $0.id == id })?.smart != false { return .none }
        return DropEffect.of(dragIndex, pointed: target, open: nil, canArrange: false)
    }
    /// Drops what is being dragged, on the path, a tile or the strip. False when nothing was dropped.
    func dropDragged(_ ids: [String], into target: DropTarget) -> Bool {
        guard ids.contains(where: dragIndex.ids.contains) else { return false }
        switch dropEffect(on: target) {
        case .none, .arrange: return false
        case .move: drop(draggedEntries, on: target, copy: false)
        case .copy: drop(draggedEntries, on: target, copy: true)
        }
        return true
    }
    /// Puts rows into a folder, an album or Recently Deleted.
    func drop(_ entries: [ExplorerEntry], on target: DropTarget, copy: Bool) {
        let rows = entries.filter { !$0.anchor && !$0.inTrash && ofOpenLibrary($0) }
        guard !rows.isEmpty else { return }
        switch target {
        case .trash: delete(rows)
        case .folder(let folder): transfer(rows.filter { $0.albumID == nil }, to: folder, copy: copy)
        case .album(let id): put(rows, in: id, copy: copy)
        }
    }
    private func put(_ rows: [ExplorerEntry], in album: UUID?, copy: Bool) {
        for id in rows.compactMap(\.albumID) { moveAlbum(id, to: album) }
        let items = rows.filter { $0.albumID == nil }
        guard let album, !items.isEmpty else { return }
        let name = playlists.first { $0.id == album }?.name ?? "the album"
        // Between albums, items take the name and picture they were given along.
        var moved = false
        if let source = items.first?.presentationAlbumID, source != album, items.allSatisfy({ $0.presentationAlbumID == source && $0.albumRef != nil }) {
            moved = !copy
            transferAlbumShortcuts(Set(items.compactMap(\.albumRef)), from: source, to: album, move: moved)
        } else { addToAlbum(items, id: album) }
        selecting = false
        showToast((moved ? "Moved " : "Added ") + Format.count(items.count, "item") + " to “" + name + "”", symbol: "rectangle.stack.fill")
    }
}

/// Drag and drop for the explorer collection.
///
/// - Dragging: public files carry a file representation, so other apps (Files, Mail, …) receive a
///   copy; every item also carries its in-app identifier. Private items carry only the in-app
///   identifier, visible to this process alone: copying out of the private library takes Share
///   or Export, which ask first.
/// - Dropping in-app items on a folder or album (or a spring-loaded one, or the open place) puts them there.
/// - Dropping items of the open place between other items arranges them by hand (Manual order).
/// - Dropping from other apps imports into the folder under the finger or the open folder.
extension ExplorerCoordinator: UICollectionViewDragDelegate {
    /// More rows than this travel as one, inside the app only: making a hundred thousand drag items would freeze it,
    /// and another app would get them only in part.
    private static let itemLimit = 500

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard let entry = entry(at: indexPath), !entry.anchor, !entry.inTrash else { return [] }
        let entries = model.selection.contains(entry.id) ? model.selectedEntries.filter { !$0.anchor } : [entry]
        // The model hears of the rows when the drag really starts, not at every lift that becomes a menu.
        session.localContext = ExplorerDragContext(session: model.fileInteractionSession, entries: entries)
        guard entries.count <= Self.itemLimit else { return [dragItem(entry, travels: false, count: entries.count)] }
        return entries.map { dragItem($0) }
    }
    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id,
              let entry = entry(at: indexPath), !entry.anchor, !model.dragging.contains(entry.id), model.draggedEntries.count < Self.itemLimit else { return [] }
        model.draggedEntries.append(entry)
        return [dragItem(entry)]
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession else { return }
        model.activeExplorerDrag = origin.id
        model.draggedEntries = origin.entries
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, model.activeExplorerDrag == origin.id else { return }
        model.activeExplorerDrag = nil; model.draggedEntries = []
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        // Private items never leave the app by dragging.
        session.items.contains { ($0.localObject as? ExplorerEntry)?.vaultID != nil }
    }
    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? ExplorerTileCell else { return nil }
        let outline = Self.outline(of: cell), parameters = UIDragPreviewParameters()
        parameters.backgroundColor = outline.backgroundColor; parameters.visiblePath = outline.visiblePath
        return parameters
    }
    private func dragItem(_ entry: ExplorerEntry, travels: Bool = true, count: Int = 1) -> UIDragItem {
        let provider = NSItemProvider()
        if travels, entry.vaultID == nil, entry.trashedID == nil, let path = entry.publicPath, !path.isEmpty, let url = try? model.publicStore.fileURL(path) {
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
        if count > 1 {
            item.previewProvider = {
                let label = UIHostingConfiguration { Label(Format.count(count, "item"), systemImage: "square.stack.3d.up.fill").font(.headline).foregroundStyle(Design.accent) }.makeContentView()
                label.frame.size = label.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
                return UIDragPreview(view: label)
            }
        }
        return item
    }
}

extension ExplorerCoordinator: UICollectionViewDropDelegate {
    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
        guard currentRows else { return false }
        if session.localDragSession != nil { return true }
        return takesFiles && session.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnter session: UIDropSession) { dropActive = true }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) { endDrop() }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) { endDrop() }
    private func endDrop() { dropActive = false; point(at: nil); setDock(nil) }

    /// Files from other apps land in a folder: not in Recently Deleted, an album or search results.
    private var takesFiles: Bool { if case .folder = model.source.target { return model.canImport } else { return false } }
    /// The folder or album under dragged rows opens a little and is outlined.
    private func point(at id: String?) {
        guard dropSpot != id else { return }
        if id != nil { Haptics.select() }
        dropSpot = id
        reconfigureVisible()
    }
    private func setDock(_ side: StageDockSide?) { if model.stage.preview.dropZone != side { model.stage.preview.dropZone = side } }

    /// One media file of this library dragged to an edge of the app: the side it would dock on,
    /// as a picture that plays it over and over.
    private func edgeDock(_ session: UIDropSession, in collectionView: UICollectionView) -> (entry: ExplorerEntry, side: StageDockSide)? {
        guard isOwn(session), let entry = model.dockableDrag else { return nil }
        let point = session.location(in: collectionView), visible = collectionView.bounds
        guard let side = StageSnap.dockZone(x: point.x, y: point.y, bounds: StageRect(visible), edge: 56) else { return nil }
        return (entry, side)
    }
    private func isOwn(_ session: UIDropSession) -> Bool {
        guard let origin = session.localDragSession?.localContext as? ExplorerDragContext else { return false }
        return origin.session == model.fileInteractionSession && model.activeExplorerDrag == origin.id
    }
    /// The folder or album under the finger, when it is not one of the dragged rows.
    private func container(at session: UIDropSession, in collectionView: UICollectionView) -> (id: String, target: DropTarget)? {
        guard let indexPath = collectionView.indexPathForItem(at: session.location(in: collectionView)),
              let entry = entry(at: indexPath), let target = AppModel.dropTarget(of: entry), model.ofOpenLibrary(entry), !model.dragging.contains(entry.id) else { return nil }
        if case .album(let id?) = target, model.playlists.first(where: { $0.id == id })?.smart != false { return nil }
        return (entry.id, target)
    }
    private func effect(_ pointed: DropTarget?) -> DropEffect { DropEffect.of(model.dragIndex, pointed: pointed, open: model.source.target, canArrange: model.canArrange) }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard currentRows else { endDrop(); dropActive = true; return UICollectionViewDropProposal(operation: .forbidden) }
        let dock = edgeDock(session, in: collectionView)
        setDock(dock?.side)
        if dock != nil { point(at: nil); return UICollectionViewDropProposal(operation: .copy, intent: .unspecified) }
        let pointed = container(at: session, in: collectionView)
        let into: UICollectionViewDropProposal.Intent = pointed == nil ? .unspecified : .insertIntoDestinationIndexPath
        if session.localDragSession != nil {
            let effect = isOwn(session) ? effect(pointed?.target) : .none
            switch effect {
            case .none: point(at: nil); return UICollectionViewDropProposal(operation: .forbidden)
            case .arrange: point(at: nil); return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
            case .move: point(at: pointed?.id); return UICollectionViewDropProposal(operation: .move, intent: into)
            case .copy: point(at: pointed?.id); return UICollectionViewDropProposal(operation: .copy, intent: into)
            }
        }
        // Files from elsewhere.
        let folder = pointed.flatMap { if case .folder = $0.target { return $0.id } else { return nil } }
        guard folder != nil || takesFiles else { point(at: nil); return UICollectionViewDropProposal(operation: .forbidden) }
        point(at: folder)
        return UICollectionViewDropProposal(operation: .copy, intent: folder == nil ? .unspecified : .insertIntoDestinationIndexPath)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let session = coordinator.session
        let dock = edgeDock(session, in: collectionView), pointed = container(at: session, in: collectionView)
        endDrop()
        guard currentRows else { return }
        if session.localDragSession != nil {
            guard isOwn(session) else { return }
            if let dock { model.openLoopingPicture(dock.entry, dock: dock.side); return }
            let rows = model.draggedEntries
            let effect = effect(pointed?.target)
            switch effect {
            case .none: return
            case .arrange: arrange(rows, at: coordinator.destinationIndexPath)
            case .move(let target): land(coordinator, on: pointed?.id); model.drop(rows, on: target, copy: false)
            case .copy(let target): land(coordinator, on: pointed?.id); model.drop(rows, on: target, copy: true)
            }
            return
        }
        let target = pointed?.target ?? model.source.target
        guard case .folder(let folder)? = target else { return }
        land(coordinator, on: pointed?.id)
        importDropped(coordinator.items.map(\.dragItem.itemProvider), into: folder)
    }
    /// The dragged pictures sink into the folder they were dropped on.
    private func land(_ coordinator: UICollectionViewDropCoordinator, on id: String?) {
        guard let id, let path = indexPath(for: id), let cell = collectionView.cellForItem(at: path) else { return }
        let rect = pictureRect(cell).insetBy(dx: cell.bounds.width * 0.3, dy: cell.bounds.height * 0.3)
        for item in coordinator.items.prefix(20) { coordinator.drop(item.dragItem, intoItemAt: path, rect: rect) }
    }
    /// Places the dragged items before the item now at `indexPath` (or after the section's last
    /// item), switching the place to Manual order with an Undo.
    private func arrange(_ items: [ExplorerEntry], at indexPath: IndexPath?) {
        let target = indexPath.flatMap { shown.map.position(atOrAfter: .init(section: $0.section, item: $0.item)) }.map { shown.listing.items[$0].id }
        let moving = items.map(\.id)
        if let target, moving.contains(target) { return }
        model.reorder(moving, before: target)
    }
    /// Takes each dropped file into its own staging folder inside the load callback (the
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
                    // The file is already ours to take; only another volume needs a copy.
                    do { do { try FileManager.default.moveItem(at: url, to: staged) } catch { try FileManager.default.copyItem(at: url, to: staged) } }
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
                    self.model.notice = failure.map(FileJob.message) ?? "These items hold no file that can be saved here."
                    return
                }
                self.model.importURLs(urls, into: target, cleanup: urls.map { $0.deletingLastPathComponent() }, startedIn: origin)
                if let failure { self.model.notice = "Some dropped items could not be read: " + FileJob.message(failure) }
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
