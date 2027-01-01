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
    /// Items of the private library among them, and public ones.
    var secret = false, shared = false
    /// The folders and albums among them: they cannot go into themselves or into what lies in them.
    var places: Set<DropTarget> = []
    @MainActor init(_ entries: [ExplorerEntry] = []) {
        guard let first = entries.first else { return }
        home = AppModel.home(of: first)
        ids.reserveCapacity(entries.count)
        for entry in entries {
            ids.insert(entry.id)
            if entry.vaultID != nil { secret = true } else { shared = true }
            if let place = AppModel.dropTarget(of: entry) { places.insert(place) }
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
        guard reaches(target) else { return .none }
        return allowed(DropEffect.of(dragIndex, pointed: target, open: nil, canArrange: false))
    }
    /// False where a dragged folder or album would end up in itself.
    func reaches(_ target: DropTarget) -> Bool { dragIndex.places.isEmpty || !DropReach.closed(chain(of: target), to: dragIndex.places) }
    /// A place and those it lies in, as far as this window knows them.
    private func chain(of target: DropTarget) -> [DropTarget] {
        switch target {
        case .trash: return []
        case .folder(.publicFolder(let path)): return DropReach.chain(ofPublic: path).map { .folder(.publicFolder($0)) }
        case .folder(.vaultFolder):
            // One of the path, or a folder in the open place.
            let path = source.path.compactMap(\.target)
            return path.firstIndex(of: target).map { Array(path[...$0]) } ?? path + [target]
        case .album(let id):
            var chain: [DropTarget] = [], next = id
            while let album = next, chain.count < playlists.count { chain.append(.album(album)); next = playlists.first { $0.id == album }?.parentID }
            return chain
        }
    }
    /// Whether the dragged rows and this file can go into a new folder beside it. The handover between libraries has questions
    /// of its own, and albums hold references only.
    func joins(_ entry: ExplorerEntry) -> Bool {
        guard canCreate, case .folder? = source.target, let open = source.target, dragRealm == inVault, !dragIndex.ids.isEmpty, !dragIndex.ids.contains(entry.id) else { return false }
        guard !entry.folder, !entry.anchor, !entry.inTrash, !dragIndex.albums, !dragIndex.references else { return false }
        return !(entry.vaultID == nil ? dragIndex.secret : dragIndex.shared) && reaches(open)
    }
    /// Puts the dragged rows and the file they were dropped on into a new folder in the file's place.
    func dropDragged(with entry: ExplorerEntry) {
        guard joins(entry) else { return }
        center.dragMoved = true
        newFolder("", containing: [entry] + draggedEntries)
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
        case .move: center.dragMoved = true; drop(draggedEntries, on: target, copy: false, from: dragRealm)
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
/// - Resting with them on a file offers a new folder for both.
/// - Dropping items of the open place between other items arranges them by hand (Manual order).
/// - Where nothing takes them they turn red (`DragRefuser`) and fly back when let go.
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
        let item = dragItem(entry)
        if let cell = collectionView.cellForItem(at: indexPath) { DragRefuser.shared.add(.init(item, cell: cell)) }
        reconfigureVisible()
        return [item]
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
        guard let origin = session.localContext as? ExplorerDragContext, origin.session == model.fileInteractionSession else { return }
        model.activeExplorerDrag = origin.id; model.center.dragSource = model
        model.draggedEntries = origin.entries
        model.center.dragMoved = false
        arriveDeparted()
        // Pictures of those in view, for the red ones; the system stacks only a few.
        DragRefuser.shared.begin(session.items.compactMap { item -> DragRefuser.Look? in
            guard let entry = item.localObject as? ExplorerEntry else { return nil }
            if origin.entries.count > Self.itemLimit { return .init(item) { Self.bundle(origin.entries.count, tint: $0 ? Design.danger : Design.accent) } }
            return indexPath(for: entry.id).flatMap { collectionView.cellForItem(at: $0) }.map { .init(item, cell: $0) }
        }.prefix(12).map { $0 })
        lift(true)
    }
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
        // However it ended, nothing stays lifted, refused or pointed at.
        defer { endDrop(); lift(false) }
        guard let origin = session.localContext as? ExplorerDragContext, model.activeExplorerDrag == origin.id else { return }
        if model.center.dragMoved { model.center.dragMoved = false; depart(model.dragging) }
        model.stage.finishShownDrop()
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
                Self.bundle(count, tint: Design.accent)
            }
        }
        return item
    }
    /// So many that they travel as one.
    private static func bundle(_ count: Int, tint: Color) -> UIDragPreview {
        let label = UIHostingConfiguration { Label(Format.count(count, "item"), systemImage: "square.stack.3d.up.fill").font(.headline).foregroundStyle(tint) }.makeContentView()
        label.frame.size = label.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return UIDragPreview(view: label)
    }

    // MARK: Rows that were dropped elsewhere

    /// Their places stay empty until the move is in the list and the others close up. Back they come when it takes long, or
    /// waits for an answer.
    private func depart(_ ids: Set<String>) {
        departing = ids
        departure?.cancel()
        departure = Task { [weak self] in
            for _ in 0..<15 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.model.confirmation == nil, self.model.center.openWindows.allSatisfy({ $0.conflict == nil }),
                      self.collectionView.indexPathsForVisibleItems.contains(where: { self.shownEntry($0).map { self.departing.contains($0.id) } ?? false }) else { break }
            }
            self?.arriveDeparted()
        }
    }
    private func arriveDeparted() {
        departure?.cancel(); departure = nil
        guard !departing.isEmpty else { return }
        departing = []; reconfigureVisible()
    }
}

extension ExplorerCoordinator: UICollectionViewDropDelegate {
    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
        // Asked once for the whole drag: rows that are still on their way to a folder just opened are no reason to refuse.
        if session.localDragSession != nil { return true }
        guard currentRows else { return false }
        // The list of all albums takes files on an album only.
        return (takesFiles || model.destination == .albums) && session.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
    }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnter session: UIDropSession) { dropActive = true; if landing != nil { landed() } }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) { endDrop() }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) { endDrop() }
    private func endDrop() {
        dropActive = false; aimed = nil; rest(on: nil); model.stage.leaveDrop(); DragRefuser.shared.leave(self)
        if landing == nil { point(at: nil) }
        if !gapSettling { setGap(nil) }
    }
    /// The finger stays on a file: after a moment it offers a folder for both. Only passing over, it arranges.
    func rest(on id: String?) {
        guard resting != id else { return }
        resting = id; joined = nil; restTimer?.cancel(); restTimer = nil
        guard let id else { return }
        restTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
            guard let self, self.resting == id, self.dropActive else { return }
            self.joined = id; self.point(at: id)
        }
    }

    /// Files from other apps land in a folder or an album: not in Recently Deleted or search results.
    private var takesFiles: Bool { model.canImport && model.source.target != nil }
    /// The folder, album or file under dragged rows opens a little and is outlined.
    private func point(at id: String?) {
        guard dropSpot != id else { return }
        if id != nil { Haptics.select() }
        dropSpot = id
        reconfigureVisible()
    }
    /// One media file of this library dragged to an edge of the app, to the splitter or where a picture is docked: it would play
    /// there over and over, and everything moves to show it. False where the list itself is meant.
    private func docks(_ session: UIDropSession, over container: Bool) -> Bool {
        guard isOwn(session), model.dockableDrag != nil, let space = StageTouchSpace.space(of: collectionView) else { return false }
        // A folder at the edge takes a file that does not stay there.
        return model.stage.fileDrag(at: session.location(in: space)) && (!container || model.stage.preview.state != nil)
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
    /// What dropping on the open place would do.
    private var openEffect: DropEffect {
        guard let open = model.source.target, model.reaches(open) else { return .none }
        return model.allowed(DropEffect.of(model.dragIndex, pointed: nil, open: open, canArrange: model.canArrange && model.center.dragSource === model))
    }

    /// What letting go of the app's own rows would do now.
    private enum DropPlan {
        case refused
        /// Back in the place they come from: they just go back, nothing to warn about.
        case back
        /// Between the rows; nil leaves the room where it is.
        case arrange(ReorderGap?)
        case open(DropEffect)
        case into(row: String, DropEffect)
        /// On a file that takes them only if the finger stays.
        case file(ExplorerEntry, otherwise: DropEffect)
    }
    private func plan(at finger: CGPoint, home: Bool) -> DropPlan {
        // Rows pass under the bars; what is under those cannot be meant.
        guard finger.y >= collectionView.bounds.minY + collectionView.adjustedContentInset.top else { aimed = nil; return .refused }
        let open = openEffect, arranges = open == .arrange
        func place(_ room: @autoclosure () -> ReorderGap?) -> DropPlan { arranges ? .arrange(room()) : open == .none ? home ? .back : .refused : .open(open) }
        guard let path = drawnRow(at: finger), let entry = entry(at: path), !model.dragging.contains(entry.id) else { aimed = nil; return place(room(at: finger)) }
        let effect = model.ofOpenLibrary(entry) ? AppModel.dropTarget(of: entry).map(model.dropEffect) ?? .none : .none
        let taker: DropAim.Taker = effect != .none ? .container : model.joins(entry) ? .partner : .none
        // A folder that cannot take them, among rows that are not being arranged: not the place behind it instead.
        if taker == .none, entry.folder, !arranges { aimed = nil; return .refused }
        guard let under = collectionView.indexPathForItem(at: finger), let frame = collectionView.layoutAttributesForItem(at: under)?.frame else { return place(nil) }
        let lifted = arranges ? liftedPlaces() : nil, inside = lifted?.section == path.section
        let aim = DropAim.read(x: finger.x, y: finger.y, in: StageRect(frame), flow: flow, taker: taker, arranges: inside, last: aimed?.id == entry.id ? aimed?.aim : nil)
        aimed = (entry.id, aim)
        switch aim {
        case .onto: return taker == .container ? .into(row: entry.id, effect) : .file(entry, otherwise: open)
        case .before, .after:
            return .arrange(lifted.flatMap { ReorderGap(section: $0.section, lifted: $0.rows, count: shown.map.sections[$0.section].rows.count, beside: path.item, after: aim == .after) })
        case .keep: return place(room(at: finger))
        }
    }
    private func atHome(_ session: UIDropSession) -> Bool { (session.localDragSession?.localContext as? ExplorerDragContext)?.context == model.listingContext }
    private func proposal(_ effect: DropEffect) -> UICollectionViewDropProposal {
        let operation: UIDropOperation = switch effect { case .none: .cancel; case .arrange, .move: .move; case .copy: .copy }
        return UICollectionViewDropProposal(operation: operation, intent: .unspecified)
    }

    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard currentRows else {
            endDrop(); dropActive = true
            return UICollectionViewDropProposal(operation: session.localDragSession != nil ? .cancel : .forbidden)
        }
        // Always the same kind of answer, never "between the rows": the list makes that room itself.
        if session.localDragSession != nil {
            guard isOwn(session) else { point(at: nil); setGap(nil); return proposal(.none) }
            let plan = plan(at: session.location(in: collectionView), home: atHome(session))
            let over = switch plan { case .into: true; case .file(let entry, _): joined == entry.id; default: false }
            if docks(session, over: over) {
                point(at: nil); rest(on: nil); setGap(nil); DragRefuser.shared.hover(self, refused: false)
                return proposal(.move(.trash))
            }
            if case .refused = plan { DragRefuser.shared.hover(self, refused: true) } else { DragRefuser.shared.hover(self, refused: false) }
            if case .file(let entry, _) = plan { rest(on: entry.id) } else { rest(on: nil) }
            switch plan {
            case .refused, .back: point(at: nil); setGap(nil); return proposal(.none)
            case .arrange(let room): point(at: nil); if let room { setGap(room) }; return proposal(.arrange)
            case .open(let effect): point(at: nil); return proposal(effect)
            case .into(let row, let effect): point(at: row); return proposal(effect)
            case .file(let entry, let otherwise):
                if joined == entry.id { point(at: entry.id); return proposal(.arrange) }
                point(at: nil); return proposal(otherwise)
            }
        }
        let pointed = container(at: session, in: collectionView)
        let into: UICollectionViewDropProposal.Intent = pointed == nil ? .unspecified : .insertIntoDestinationIndexPath
        // Files from elsewhere.
        guard pointed != nil || takesFiles else { point(at: nil); return UICollectionViewDropProposal(operation: .forbidden) }
        point(at: pointed?.id)
        return UICollectionViewDropProposal(operation: .copy, intent: into)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let session = coordinator.session
        guard currentRows else { endDrop(); return }
        if session.localDragSession != nil {
            guard isOwn(session) else { endDrop(); return }
            let plan = plan(at: session.location(in: collectionView), home: atHome(session)), joined = joined, rows = model.draggedEntries
            let over = switch plan { case .into: true; case .file(let entry, _): joined == entry.id; default: false }
            if docks(session, over: over) {
                endDrop()
                if let space = StageTouchSpace.space(of: collectionView), let place = model.stage.performFileDrop(at: session.location(in: space)) {
                    grow(coordinator, into: collectionView.convert(place, from: space))
                }
                return
            }
            func put(_ effect: DropEffect) {
                switch effect {
                case .none: endDrop()
                case .arrange: point(at: nil); rest(on: nil); dropIntoGap(rows, coordinator)
                case .move(let target): endDrop(); model.center.dragMoved = true; model.drop(rows, on: target, copy: false, from: model.dragRealm)
                case .copy(let target): endDrop(); model.drop(rows, on: target, copy: true, from: model.dragRealm)
                }
            }
            switch plan {
            case .refused, .back: endDrop()
            case .arrange(let room): if let room { setGap(room) }; put(.arrange)
            case .open(let effect): put(effect)
            case .into(let row, let effect): land(coordinator, on: row); put(effect)
            case .file(let entry, let otherwise):
                guard joined == entry.id else { put(otherwise); return }
                land(coordinator, on: entry.id); endDrop(); model.dropDragged(with: entry)
            }
            return
        }
        let pointed = container(at: session, in: collectionView)
        if pointed == nil { endDrop() }
        guard let target = pointed?.target ?? (takesFiles ? model.source.target : nil) else { return }
        land(coordinator, on: pointed?.id)
        endDrop()
        let files = coordinator.items.map(\.dragItem.itemProvider)
        switch target {
        case .folder(let folder): importDropped(files, into: folder, arrival: nil)
        case .album(let album?): importDropped(files, into: model.creationTarget, arrival: model.arrival(in: album))
        case .album(nil), .trash: return
        }
    }
    /// The dragged picture grows into the place its window takes.
    private func grow(_ coordinator: UICollectionViewDropCoordinator, into area: CGRect) {
        guard let item = coordinator.items.first else { return }
        let tile = model.draggedEntries.first.flatMap { indexPath(for: $0.id) }.flatMap { collectionView.layoutAttributesForItem(at: $0)?.size } ?? CGSize(width: 180, height: 180)
        let scale = min(3, max(1, min(area.width / max(1, tile.width), area.height / max(1, tile.height))))
        coordinator.drop(item.dragItem, to: UIDragPreviewTarget(container: collectionView, center: CGPoint(x: area.midX, y: area.midY), transform: CGAffineTransform(scaleX: scale, y: scale)))
    }
    /// The dragged pictures sink into the folder they were dropped on. It stays open until they are in.
    private func land(_ coordinator: UICollectionViewDropCoordinator, on id: String?) {
        guard let id, let path = indexPath(for: id), let cell = collectionView.cellForItem(at: path) else { return }
        let picture = pictureRect(cell), rect = picture.insetBy(dx: picture.width * 0.3, dy: picture.height * 0.3)
        point(at: id)
        landing?.cancel()
        landing = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            self?.landed()
        }
        for (index, item) in coordinator.items.prefix(20).enumerated() {
            let flight = coordinator.drop(item.dragItem, intoItemAt: path, rect: rect)
            if index == 0 { flight.addCompletion { [weak self] _ in self?.landed() } }
        }
    }
    private func landed() {
        guard landing != nil else { return }
        landing?.cancel(); landing = nil
        point(at: nil)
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
