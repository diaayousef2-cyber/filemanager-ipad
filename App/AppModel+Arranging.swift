import Foundation
import FileManagerCore

/// Sorting, and arranging by hand.
extension AppModel {
    /// The sort in effect: Manual applies to places that keep an order (Recently Deleted and search
    /// results fall back to import order).
    var effectiveSort: SortKey {
        let wanted = display.sort
        return wanted == .manual && !source.sortKeys.contains(.manual) ? .imported : wanted
    }
    /// Called when the folders' sort key changed.
    func sortChanged() {
        manualRankRequest = UUID()
        guard effectiveSort == .manual else { updateVisible(); return }
        // A drag supplies its own places; never let an old async read replace them.
        guard !supplyingManualOrder else { return }
        let listed = entries, origin = folderReadOrigin, request = manualRankRequest, place = place
        Task {
            let ranks = await place.ranks(for: listed)
            guard request == manualRankRequest, origin == folderReadOrigin, effectiveSort == .manual else { return }
            manualOrder = ranks; updateVisible()
        }
    }
    /// Arranging needs the whole place in view: with a search or filter active, the hidden
    /// items would lose their places.
    var canArrange: Bool { source.abilities.contains(.arrange) && itemQuery.isEmpty && searchResults == nil }

    /// Drag to reorder: `moving` items are placed before `target` (or at the end), the whole order is kept, and
    /// the listing rearranges at once.
    func reorder(_ moving: [String], before target: String?) {
        guard canArrange, listing.context == listingContext, listing.items.count == entries.count else { return }
        let source = listing.items.map(\.id), sort = display.sort
        guard let ids = ExplorerArrangement.moved(source, moving: Set(moving), before: target), ids != source || sort != .manual else { return }
        guard ids.count <= FolderOrdering.itemLimit else { notice = "This folder has too many items to arrange by hand."; return }
        let undo = arrangementToRestore(sort: sort)
        apply(order: ids, sort: sort)
        guard sort != .manual else { return }
        showToast("Arranged by hand. Sort by Manual keeps this order.", symbol: "hand.draw", actionTitle: "Undo") { undo() }
    }
    private func apply(order ids: [String], sort: SortKey) {
        manualRankRequest = UUID()
        if sort != .manual { supplyingManualOrder = true; display.sort = .manual; supplyingManualOrder = false }
        manualOrder = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        place.keep(order: ids.compactMap { listing.entry($0) })
        rearrange()
    }
    /// Takes the first drag in another sort back: the sort, and the order that was kept from an earlier time.
    private func arrangementToRestore(sort: SortKey) -> @MainActor () -> Void {
        let origin = folderContext, session = fileInteractionSession, album = (place as? AlbumSource)?.album
        let folder = FolderOrderStore.folderKey(self), vault = listsVault ? vault : nil, token = vault == nil ? nil : privateAlbumSession
        let allAlbums = place is AlbumSource && album == nil, places = allAlbums ? Dictionary(playlists.map { ($0.id, $0.place) }, uniquingKeysWith: { first, _ in first }) : [:]
        if album == nil, !allAlbums { folderOrder.remembering = folder }
        return { [weak self] in
            guard let self, session == self.fileInteractionSession else { return }
            if allAlbums {
                self.editAlbums { albums in for index in albums.indices where albums[index].parentID == nil { albums[index].place = places[albums[index].id] ?? nil } }
                if origin == self.folderContext { self.sortChanged() }
                return
            }
            if let album {
                // Files that were added since stay.
                self.changeAlbum(album.id) { $0.entries = AlbumSource.merged($0.entries, album.entries); $0.appearance = album.appearance; $0.nested = album.nested }
                if origin == self.folderContext { self.sortChanged() }
                return
            }
            self.sort = sort
            Task {
                guard let keys = await self.folderOrder.overwritten(folder: folder, session: token), session == self.fileInteractionSession else { return }
                self.folderOrder.enqueue(folder: folder, keys: keys, vault: vault, session: token)
            }
        }
    }
}
