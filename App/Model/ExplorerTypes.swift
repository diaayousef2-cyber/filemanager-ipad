import Foundation
import FileManagerCore

struct OpenFile: Identifiable, Sendable {
    let id = UUID()
    var entry: ExplorerEntry
    var url: URL?
    var reader: CryptoReader?
    func data(limit: Int) throws -> Data {
        if let reader { return try reader.all(limit: limit) }
        guard let url else { throw FMError.invalidData }
        return try BoundedIO.read(url, limit: limit)
    }
}

/// What fills the window. Folders and Recently Deleted are explorer listings; Settings is a
/// screen pushed over the explorer (`AppModel.settingsShown`). Media is browsed through
/// folders only, and there are no cross-folder collections besides Recently Deleted.
enum Destination: String, CaseIterable, Codable, Sendable {
    case files = "Files", trash = "Recently Deleted", browser = "Browser"
    /// Destinations that list files rather than another tool.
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
    /// Changes with every published arrangement, so views can skip unchanged ones cheaply.
    var revision = 0
    func entry(_ id: String) -> ExplorerEntry? { index[id].map { items[$0] } }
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

/// Items placed on the in-app clipboard with Copy or Cut.
struct FileClipboard {
    var entries: [ExplorerEntry]
    var copy: Bool
    var vault: Bool
}
