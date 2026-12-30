import Foundation
import FileManagerCore

struct OpenFile: Identifiable, Sendable {
    let id = UUID()
    var entry: ExplorerEntry
    var url: URL?
    var reader: CryptoReader?
    var mpegSession: (vault: UUID, presentation: UUID)?
    /// Chosen by the owner instead of what the name says, and what its first bytes say then (OpenWith.swift).
    var openedAs: FileKind?
    var look: FileLook?
    func data(limit: Int) throws -> Data {
        if let reader { return try reader.all(limit: limit) }
        guard let url else { throw FMError.invalidData }
        return try BoundedIO.read(url, limit: limit)
    }
}

/// What fills the window. Folders, Recently Deleted and albums are explorer listings (`ListingSource`); Settings
/// is a screen pushed over the explorer (`AppModel.settingsShown`).
enum Destination: String, CaseIterable, Codable, Sendable {
    case files = "Files", trash = "Recently Deleted", albums = "Albums", browser = "Browser"
    /// Destinations that list items rather than another tool.
    var explorer: Bool { self != .browser }
}
enum ExplorerLayout: String, CaseIterable, Sendable {
    case grid, list
    var title: String { self == .grid ? "Icons" : "List" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}
/// The arranged listing, published as one value so views see items, sections and the
/// identifier index change together. Built off the main actor.
struct ExplorerListing: Sendable {
    /// The location that supplied the entries, independent of a newer navigation intent.
    var context: String? = nil
    var items: [ExplorerEntry] = []
    var sections: [ExplorerSection] = []
    /// Position of each item in `items`.
    var index: [String: Int] = [:]
    /// Pictures of items that show another file's (album covers and chosen item pictures).
    var artwork: [String: ExplorerEntry] = [:]
    /// Changes with every published arrangement, so views can skip unchanged ones cheaply.
    var revision = 0
    /// How to get here from the listing published before, when little changed; worked out with the arrangement.
    var step: Step? = nil
    struct Step: Sendable {
        let from: Int
        /// The sections folded when it was worked out.
        let folded: Set<String>
        let change: ListingChange
    }
    func entry(_ id: String) -> ExplorerEntry? { index[id].map { items[$0] } }
    func map(folded: Set<String>) -> ListingMap { ListingMap(sections: sections, folded: folded, count: items.count) }
    func state(folded: Set<String>) -> ListingChange.State {
        let items = items, index = index
        return ListingChange.State(map(folded: folded), id: { items[$0].id }, position: { index[$0] })
    }
}
/// How everything in the open place is ordered, without a copy of the rows.
struct WholeOrder: Sendable {
    let options: ExplorerArrangement.Options
    /// Positions in the rows as they were read.
    let order: [Int32]
}
/// A completed read can arrive after a synchronous tap or Back, before the next refresh starts.
struct ExplorerReadOrigin: Equatable {
    let request: UUID
    let epoch: UUID
    let context: String
}
/// A place in the explorer, for Back and Forward.
struct ExplorerLocation: Equatable {
    var destination: Destination
    var breadcrumbs: [ExplorerEntry]
}
/// Why the open place shows nothing.
struct ListingFailure: Equatable {
    let context: String
    let message: String
}

/// Items placed on the in-app clipboard with Copy or Cut.
struct FileClipboard {
    let entries: [ExplorerEntry]
    let copy: Bool
    let vault: Bool
    /// Computed once for menus rather than rescanning or truncating a large selection.
    let containsAlbum: Bool
    let copiesFiles: Bool
    /// The rows shown as cut.
    let ids: Set<String>
    init(entries: [ExplorerEntry], copy: Bool, vault: Bool) {
        self.entries = entries; self.copy = copy; self.vault = vault
        ids = copy ? [] : Set(entries.lazy.map(\.id))
        containsAlbum = entries.contains { $0.albumID != nil }
        // Rows cut inside an album reference originals rather than taking them away.
        copiesFiles = copy || entries.contains { $0.presentationAlbumID != nil }
    }
}
