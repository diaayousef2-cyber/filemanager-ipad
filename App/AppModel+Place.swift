import Foundation
import FileManagerCore

/// What the open place is and which library it belongs to.
extension AppModel {
    var publicFolder: String { breadcrumbs.last?.publicPath ?? "" }
    var vaultFolder: UUID? { breadcrumbs.last?.vaultID }
    /// The private library's "Public" folder: the live public area, browsed and changed from
    /// inside the private library. Its identifier can never be a library path.
    nonisolated static let publicMirrorID = "/"
    nonisolated var publicMirror: ExplorerEntry {
        ExplorerEntry(id: Self.publicMirrorID, name: "Public", kind: .folder, size: 0, modified: .distantPast, anchor: true, publicPath: "")
    }
    /// True while the private library shows its Public folder (or a folder inside it).
    var inPublicMirror: Bool { inVault && destination == .files && breadcrumbs.first?.id == Self.publicMirrorID }
    /// The listing holds private items (as opposed to public ones, also inside the Public folder).
    var listsVault: Bool { inVault && !inPublicMirror }
    /// Items of the open library: public items belong to the private library too, through its
    /// Public folder; private items never appear outside it.
    func ofOpenLibrary(_ entry: ExplorerEntry) -> Bool { inVault || entry.vaultID == nil }
    /// The breadcrumbs of a public folder in the library on screen.
    func publicBreadcrumbs(_ path: String) -> [ExplorerEntry] { (inVault ? [publicMirror] : []) + Self.publicChain(path) }
    var rootName: String { inVault ? "Private Library" : "My Files" }

    /// True while a folder is shown, as opposed to a collection or search results.
    var browsingFolder: Bool { destination == .files && !searchingEverywhere }
    var searchingEverywhere: Bool { searchEverywhere && (!searchTokens.isEmpty || search.contains { !$0.isWhitespace }) }
    /// The search text and tokens as one filter.
    var itemQuery: ItemQuery { SearchToken.query(text: search.trimmingCharacters(in: .whitespacesAndNewlines), tokens: searchTokens) }
    /// The unfiltered root listing of the open library.
    var atLibraryRoot: Bool { destination == .files && breadcrumbs.isEmpty && !searchingEverywhere && itemQuery.isEmpty }
    /// Recently Deleted and search results mix folders, so items show where they live.
    var showsLocations: Bool { source.abilities.contains(.mixed) }

    var canCreate: Bool { source.abilities.contains(.create) }
    /// Imports go to the open folder, or to Downloads (the top level when private) from search results and albums,
    /// which then hold them too.
    var canImport: Bool { destination.explorer && source.abilities.contains(.importFiles) }
    /// Something copied or cut in the app can be put here.
    var pasteReady: Bool { source.abilities.contains(.paste) && source.target.map(takesClipboard) == true }
    /// What was copied or cut here or in another window can go to `target`.
    func takesClipboard(on target: DropTarget) -> Bool {
        guard let clipboard else { return false }
        guard clipboard.vault != inVault else { return true }
        let rows = Self.handoverRows(clipboard.entries)
        return handover(rows.rows, secret: rows.secret, from: clipboard.vault, on: target) != .refuse
    }
    /// The folder that receives imports, for labels.
    var importTargetName: String {
        if browsingFolder { return breadcrumbs.last?.name ?? rootName }
        if creationAlbum != nil { return title }
        return inVault ? "Private Library" : "Downloads"
    }
    var title: String { destination == .browser ? "Browser" : source.title }

    /// Selected items in listing order.
    var selectedEntries: [ExplorerEntry] {
        guard !selection.isEmpty, listing.context == listingContext else { return [] }
        if selection.count * 8 < listing.items.count { return selection.compactMap { listing.index[$0] }.sorted().map { listing.items[$0] } }
        return listing.items.filter { selection.contains($0.id) }
    }
    /// The name as shown, without the extension when extensions are hidden.
    func displayName(_ entry: ExplorerEntry) -> String {
        guard !showExtensions, !entry.folder else { return entry.name }
        let stem = (entry.name as NSString).deletingPathExtension
        return stem.isEmpty ? entry.name : stem
    }
}
