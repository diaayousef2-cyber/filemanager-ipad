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
    /// Items of the private library among them.
    var secret = false
    @MainActor init(_ entries: [ExplorerEntry] = []) {
        guard let first = entries.first else { return }
        home = AppModel.home(of: first)
        ids.reserveCapacity(entries.count)
        for entry in entries {
            ids.insert(entry.id)
            if entry.vaultID != nil { secret = true }
            if entry.albumID != nil { albums = true } else if entry.presentationAlbumID != nil { references = true }
            if let home, AppModel.home(of: entry) != home { self.home = nil }
        }
    }
}

private struct ExplorerDragContext {
    let session: FileInteractionSession
    let entries: [ExplorerEntry]
    /// The listing they were picked up in.
    let context: String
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
        return allowed(DropEffect.of(dragIndex, pointed: target, open: nil, canArrange: false))
    }
    /// The library of the window the dragged rows come from.
    var dragRealm: Bool { center.dragSource?.inVault ?? inVault }
    /// Between a window of My Files and one of the private library only files and folders pass, and only into folders.
    func allowed(_ effect: DropEffect) -> DropEffect {
        guard dragRealm != inVault else { return effect }
        switch effect {
        case .none, .arrange: return .none
        case .move(let target), .copy(let target): return handover(dragIndex.albums ? .albums : dragIndex.references ? .albumItems : .files, secret: dragIndex.secret, from: dragRealm, on: target) == .refuse ? .none : effect
        }
    }
    func handover(_ rows: WindowHandover.Rows, secret: Bool, from source: Bool, on target: DropTarget) -> WindowHandover.Answer {
        let place: WindowHandover.Place = switch target { case .folder: .folder; case .album: .album; case .trash: .trash }
        return WindowHandover.decide(rows: rows, secret: secret, from: source, to: inVault, place: place)
    }
    static func handoverRows(_ entries: [ExplorerEntry]) -> (rows: WindowHandover.Rows, secret: Bool) {
        let index = ExplorerDragIndex(entries)
        return (index.albums ? .albums : index.references ? .albumItems : .files, index.secret)
    }
    /// Drops what is being dragged, on the path, a tile or the strip. False when nothing was dropped.
    func dropDragged(_ ids: [String], into target: DropTarget) -> Bool {
        guard ids.contains(where: dragIndex.ids.contains) else { return false }
        switch dropEffect(on: target) {
        case .none, .arrange: return false
        case .move: drop(draggedEntries, on: target, copy: false, from: dragRealm)
        case .copy: drop(draggedEntries, on: target, copy: true, from: dragRealm)
        }
        return true
    }
    /// Puts rows into a folder, an album or Recently Deleted.
    /// - Parameter source: the library of the window they come from, when it is another one.
    func drop(_ entries: [ExplorerEntry], on target: DropTarget, copy: Bool, from source: Bool? = nil) {
        if let source, source != inVault {
            let rows = Self.handoverRows(entries)
            switch handover(rows.rows, secret: rows.secret, from: source, on: target) {
            case .here: break
            case .refuse: showToast("These can only go into a folder here.", symbol: "exclamationmark.triangle"); return
            case .source:
                // Out of the private library: its own window runs the transfer, with the same questions, journal and Undo
                // as a move into its Public folder.
                guard case .folder(let folder) = target else { return }
                center.window(privately: true)?.transfer(entries.filter { !$0.anchor }, to: folder, copy: copy)
                return
            }
        }
        // Standard folders stay where they are, but can be copied and lie in albums.
        let rows: [ExplorerEntry]
        if case .album = target { rows = entries.filter { !$0.inTrash && ofOpenLibrary($0) } } else { rows = entries.filter { (!$0.anchor || copy) && !$0.inTrash && ofOpenLibrary($0) } }
        guard !rows.isEmpty else { return }
        switch target {
        case .trash: delete(rows)
        case .folder(let folder): transfer(rows.filter { $0.albumID == nil }, to: folder, copy: copy)
        case .album(let id): put(rows, in: id, copy: copy)
        }
    }
    private func put(_ rows: [ExplorerEntry], in album: UUID?, copy: Bool) {
        let albums = rows.compactMap(\.albumID), items = rows.filter { $0.albumID == nil }
        if !albums.isEmpty { if copy { duplicateAlbums(albums, to: album) } else { moveAlbums(albums, to: album) } }
        if let album, !items.isEmpty {
            // Between albums, items take the name and picture they were given along.
            if let source = items.first?.presentationAlbumID, source != album, items.allSatisfy({ $0.presentationAlbumID == source && $0.albumRef != nil }) {
                transferAlbumShortcuts(Set(items.compactMap(\.albumRef)), from: source, to: album, move: !copy)
            } else { addToAlbum(items, id: album) }
        }
        selecting = false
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
/// - Dropping from other apps imports into the folder or album under the finger, or the open one.
extension ExplorerCoordinator: UICollectionViewDragDelegate {
    /// More rows than this travel as one, inside the app only: making a hundred thousand drag items would freeze it,
    /// and another app would get them only in part.
    private static let itemLimit = 500

    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard !claim.claimed, let entry = entry(at: indexPath), !entry.anchor, !entry.inTrash else { return [] }
        let entries = model.selection.contains(entry.id) ? model.selectedEntries.filter { !$0.anchor } : [entry]
        // The model hears of the rows when the drag really starts, not at every lift that becomes a menu.
        session.localContext = ExplorerDragContext(session: model.fileInteractionSession, entries: entries, context: model.listingContext)
        guard entries.count <= Self.itemLimit else { return [dragItem(entry, travels: false, count: entries.count)] }
        return entries.map { dragItem($0) }
    }
    func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession, model.activeExplorerDrag == origin.id,
              let entry = entry(at: indexPath), !entry.anchor, !model.dragging.contains(entry.id), model.draggedEntries.count < Self.itemLimit else { return [] }
        model.draggedEntries.append(entry)
        // It joins the others in the finger: its place shows empty like theirs.
        reconfigureVisible()
        return [dragItem(entry)]
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession else { return }
        model.activeExplorerDrag = origin.id; model.center.dragSource = model
        model.draggedEntries = origin.entries
        lift(true)
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        // However it ended, nothing stays lifted, refused or pointed at.
        defer { endDrop(); lift(false) }
        guard let origin = session.localContext as? ExplorerDragContext, model.activeExplorerDrag == origin.id else { return }
        model.activeExplorerDrag = nil; model.draggedEntries = []; model.center.dragSource = nil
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
    func dragItem(_ entry: ExplorerEntry, travels: Bool = true, count: Int = 1) -> UIDragItem {
        let provider = NSItemProvider()
        if travels, entry.vaultID == nil, entry.trashedID == nil, let path = entry.publicPath, !path.isEmpty, let expected = entry.publicIdentity {
            let type: UTType = entry.folder ? .folder : (UTType(filenameExtension: entry.ext) ?? .data)
            let store = model.publicStore
            // Files can replace the path while the finger is still down. Resolve the original only when the
            // receiver asks, rather than looking up as many as 500 paths as the drag starts on the UI thread.
            provider.registerFileRepresentation(for: type, visibility: .all, openInPlace: false) { completion in
                do {
                    let url = try store.fileURL(path)
                    guard PublicFileIdentity.read(url) == expected else { throw FMError.conflict }
                    completion(url, false, nil)
                } catch { completion(nil, false, error) }
                return nil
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
        // The list of all albums takes files on an album only.
        return (takesFiles || model.destination == .albums) && session.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnter session: UIDropSession) { dropActive = true }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) { endDrop() }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) { endDrop() }
    private func endDrop() {
        dropActive = false; point(at: nil); setDock(nil); refuse(nil)
        if !gapSettling { setGap(nil) }
    }
    /// Shows that letting go here cancels: around the row under the finger, or with the words alone.
    private func refuse(_ spot: IndexPath?, shown refused: Bool = false) {
        let id = refused ? spot.flatMap(shownEntry)?.id : nil
        model.refuseDrag(refused ? .place : nil)
        guard refusedSpot != id else { return }
        refusedSpot = id; reconfigureVisible()
    }

    /// Files from other apps land in a folder or an album: not in Recently Deleted or search results.
    private var takesFiles: Bool { model.canImport && model.source.target != nil }
    /// The folder or album under dragged rows opens a little and is outlined.
    private func point(at id: String?) {
        if id != nil { refuse(nil) }
        guard dropSpot != id else { return }
        if id != nil { Haptics.select() }
        dropSpot = id
        reconfigureVisible()
    }
    private func setDock(_ side: StageDockSide?) {
        guard !model.stage.preview.zoneHeld, model.stage.preview.dropZone != side else { return }
        model.stage.preview.dropZone = side
    }

    /// One media file of this library dragged to an edge of the app: the side it would dock on,
    /// as a picture that plays it over and over.
    private func edgeDock(_ session: UIDropSession, in collectionView: UICollectionView) -> (entry: ExplorerEntry, side: StageDockSide)? {
        guard isOwn(session), let entry = model.dockableDrag else { return nil }
        // Below the bar: over the bar itself a drag cancels.
        let point = session.location(in: collectionView), visible = collectionView.bounds.inset(by: UIEdgeInsets(top: collectionView.adjustedContentInset.top, left: 0, bottom: 0, right: 0))
        guard let side = StageSnap.dockZone(x: point.x, y: point.y, bounds: StageRect(visible), edge: 56) else { return nil }
        return (entry, side)
    }
    private func isOwn(_ session: UIDropSession) -> Bool {
        guard let origin = session.localDragSession?.localContext as? ExplorerDragContext else { return false }
        guard model.activeExplorerDrag == origin.id else { return false }
        // From this window, or another one whose library has not changed since.
        return origin.session == model.fileInteractionSession || model.center.openWindows.contains { $0.fileInteractionSession == origin.session }
    }
    /// The folder or album under the finger, when it is not one of the dragged rows.
    private func container(at session: UIDropSession, in collectionView: UICollectionView) -> (id: String, target: DropTarget)? {
        guard let indexPath = drawnRow(at: session.location(in: collectionView)),
              let entry = entry(at: indexPath), let target = AppModel.dropTarget(of: entry), model.ofOpenLibrary(entry), !model.dragging.contains(entry.id) else { return nil }
        if case .album(let id?) = target, model.playlists.first(where: { $0.id == id })?.smart != false { return nil }
        return (entry.id, target)
    }
    private func effect(_ pointed: DropTarget?) -> DropEffect { model.allowed(DropEffect.of(model.dragIndex, pointed: pointed, open: model.source.target, canArrange: model.canArrange && model.center.dragSource === model)) }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard currentRows else { endDrop(); dropActive = true; return UICollectionViewDropProposal(operation: .forbidden) }
        let dock = edgeDock(session, in: collectionView)
        setDock(dock?.side)
        // Always the same kind of answer, never "between the rows": the list makes that room itself.
        if dock != nil { point(at: nil); refuse(nil); setGap(nil); return UICollectionViewDropProposal(operation: .move, intent: .unspecified) }
        let pointed = container(at: session, in: collectionView)
        if session.localDragSession != nil {
            let own = isOwn(session), effect = own ? effect(pointed?.target) : .none, finger = session.location(in: collectionView)
            switch effect {
            case .none:
                point(at: nil); setGap(nil)
                // Back in the place it was picked up in, letting go just puts it back: nothing to warn about.
                let under = drawnRow(at: finger), home = (session.localDragSession?.localContext as? ExplorerDragContext)?.context == model.listingContext
                let container = under.flatMap(shownEntry).map { $0.folder && !model.dragging.contains($0.id) } ?? false
                refuse(container ? under : nil, shown: own && (!home || container))
                return UICollectionViewDropProposal(operation: .cancel, intent: .unspecified)
            case .arrange:
                point(at: nil); refuse(nil); openGap(at: finger)
                return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
            case .move: point(at: pointed?.id); refuse(nil); return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
            case .copy: point(at: pointed?.id); refuse(nil); return UICollectionViewDropProposal(operation: .copy, intent: .unspecified)
            }
        }
        let into: UICollectionViewDropProposal.Intent = pointed == nil ? .unspecified : .insertIntoDestinationIndexPath
        // Files from elsewhere.
        guard pointed != nil || takesFiles else { point(at: nil); return UICollectionViewDropProposal(operation: .forbidden) }
        point(at: pointed?.id)
        return UICollectionViewDropProposal(operation: .copy, intent: into)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let session = coordinator.session
        let dock = edgeDock(session, in: collectionView), pointed = container(at: session, in: collectionView)
        let gapped = gap != nil
        if !gapped { endDrop() } else { point(at: nil); setDock(nil); refuse(nil) }
        guard currentRows else { endDrop(); return }
        if session.localDragSession != nil {
            guard isOwn(session) else { endDrop(); return }
            if let dock {
                endDrop()
                model.stage.preview.holdZone(dock.side)
                grow(coordinator, into: dock.side)
                model.openLoopingPicture(dock.entry, dock: dock.side)
                return
            }
            let rows = model.draggedEntries
            let effect = effect(pointed?.target)
            switch effect {
            case .none: endDrop()
            case .arrange: dropIntoGap(rows, coordinator)
            case .move(let target): land(coordinator, on: pointed?.id); endDrop(); model.drop(rows, on: target, copy: false, from: model.dragRealm)
            case .copy(let target): land(coordinator, on: pointed?.id); endDrop(); model.drop(rows, on: target, copy: true, from: model.dragRealm)
            }
            return
        }
        guard let target = pointed?.target ?? (takesFiles ? model.source.target : nil) else { return }
        land(coordinator, on: pointed?.id)
        let files = coordinator.items.map(\.dragItem.itemProvider)
        switch target {
        case .folder(let folder): importDropped(files, into: folder, arrival: nil)
        case .album(let album?): importDropped(files, into: model.creationTarget, arrival: model.arrival(in: album))
        case .album(nil), .trash: return
        }
    }
    /// The dragged picture grows into the place its window takes.
    private func grow(_ coordinator: UICollectionViewDropCoordinator, into side: StageDockSide) {
        guard let item = coordinator.items.first else { return }
        let seen = CGRect(origin: collectionView.contentOffset, size: container.bounds.size), part: CGFloat = 0.4
        var area = seen
        switch side {
        case .leading: area.size.width *= part
        case .trailing: area.origin.x += seen.width * (1 - part); area.size.width *= part
        case .top: area.size.height *= part
        case .bottom: area.origin.y += seen.height * (1 - part); area.size.height *= part
        }
        let tile = model.draggedEntries.first.flatMap { indexPath(for: $0.id) }.flatMap { collectionView.layoutAttributesForItem(at: $0)?.size } ?? CGSize(width: 180, height: 180)
        let scale = min(3, max(1, min(area.width / max(1, tile.width), area.height / max(1, tile.height))))
        coordinator.drop(item.dragItem, to: UIDragPreviewTarget(container: collectionView, center: CGPoint(x: area.midX, y: area.midY), transform: CGAffineTransform(scaleX: scale, y: scale)))
    }
    /// The dragged pictures sink into the folder they were dropped on.
    private func land(_ coordinator: UICollectionViewDropCoordinator, on id: String?) {
        guard let id, let path = indexPath(for: id), let cell = collectionView.cellForItem(at: path) else { return }
        let rect = pictureRect(cell).insetBy(dx: cell.bounds.width * 0.3, dy: cell.bounds.height * 0.3)
        for item in coordinator.items.prefix(20) { coordinator.drop(item.dragItem, intoItemAt: path, rect: rect) }
    }
    /// Takes each dropped file into its own staging folder inside the load callback (the
    /// system deletes its copy afterwards), then imports them all and removes the staging.
    private func importDropped(_ providers: [NSItemProvider], into target: FolderTarget, arrival: JobReceiver?) {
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
                    name = FileNaming.accepted(name, otherwise: "Dropped Item" + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension))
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
                self.model.importURLs(urls, into: target, cleanup: urls.map { $0.deletingLastPathComponent() }, startedIn: origin, completed: arrival)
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
