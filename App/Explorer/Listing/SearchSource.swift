import Foundation
import FileManagerCore

/// What a search in every folder of the open library finds. The place it was started from stays open behind it.
struct SearchSource: ListingSource {
    let model: AppModel

    var title: String { "Search" }
    var path: [PathStep] { [] }
    var note: String? { "Results from every folder in " + model.rootName }
    var empty: EmptyNote { EmptyNote(title: "No Results", symbol: "magnifyingglass", message: "Nothing in " + model.rootName + " matches.") }
    var abilities: ListingAbilities { [.importFiles, .mixed, .group] }
    var target: DropTarget? { nil }
    var watched: URL? { model.place.watched }
    /// The open place is read again; the search itself starts from `AppModel.searchChanged`.
    func load() async throws -> ListingRows { try await model.place.load() }

    /// Text finds names and descriptions; tokens alone look through every file.
    nonisolated static func find(_ query: ItemQuery, privately: Bool, vault: VaultStore, store: PublicStore, hidden: Bool = false) async throws -> [ExplorerEntry] {
        if privately {
            let items = query.text.isEmpty ? try await vault.allFiles() : try await vault.search(query.text)
            let locations = try await vault.locations(for: items.map(\.id)), counts = try await vault.childCounts()
            return items.map { item in
                var entry = AppModel.entry(item)
                entry.location = locations[item.id]; entry.childCount = item.folder ? counts[item.id] ?? 0 : nil
                return entry
            }
        }
        let items = query.text.isEmpty ? try await store.allFiles(hidden: hidden) : try await store.search(query.text, hidden: hidden)
        return items.map { item in
            var entry = AppModel.entry(item)
            entry.location = PublicStore.parent(of: item.path)
            return entry
        }
    }
}
