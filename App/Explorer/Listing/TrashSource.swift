import Foundation
import FileManagerCore

/// Recently Deleted of the open library. It lies directly below the top level.
struct TrashSource: ListingSource {
    let model: AppModel

    var title: String { "Recently Deleted" }
    var path: [PathStep] { [model.rootStep, PathStep(index: 0, title: title, symbol: "trash")] }
    var note: String? { "Items stay for 30 days, then they are deleted for good." }
    var empty: EmptyNote { EmptyNote(title: "Nothing in Recently Deleted", symbol: "trash", message: "Deleted items stay here for 30 days, so you can restore them.") }
    var abilities: ListingAbilities { [.mixed, .group] }
    var target: DropTarget? { nil }
    var removal: Removal { Removal(title: "Delete Permanently", symbol: "trash.slash") }

    func load() async throws -> ListingRows {
        ListingRows(entries: model.inVault ? try await Self.rows(vault: model.vault) : try await Self.rows(store: model.publicStore))
    }
    private nonisolated static func rows(store: PublicStore) async throws -> [ExplorerEntry] {
        try await store.trashedItems().map { item in
            ExplorerEntry(id: "trash:" + item.id.uuidString, name: item.name, kind: item.kind, size: item.size, modified: item.date,
                          annotation: item.folderTone.map { ItemAnnotation(folderTone: $0) }, location: PublicStore.parent(of: item.originalPath), trashedID: item.id, deleted: item.date)
        }
    }
    private nonisolated static func rows(vault: VaultStore) async throws -> [ExplorerEntry] {
        let items = try await vault.trashedItems()
        let locations = try await vault.locations(for: items.map(\.id))
        // One call for every deleted folder instead of one inventory walk each.
        let totals = try await vault.statistics(of: items.filter(\.folder).map(\.id), includingDeleted: true)
        return items.map { item in
            var entry = AppModel.entry(item)
            entry.trashedID = item.id; entry.deleted = item.trashed; entry.location = locations[item.id] ?? ""
            if item.folder, let total = totals[item.id] { entry.childCount = total.files + total.folders; entry.size = total.bytes }
            return entry
        }
    }
    func open(_ entry: ExplorerEntry) { model.sheet = .info([entry]) }
    func remove(_ entries: [ExplorerEntry]) { if !entries.isEmpty { model.confirmation = .deletePermanently(entries) } }
    func placeActions() -> [ItemActionGroup] {
        guard !model.entries.isEmpty else { return [] }
        return [ItemActionGroup("trash", [ItemAction("emptyTrash", "Empty Recently Deleted", "trash.slash", role: .destructive) { [model] in model.confirmation = .emptyTrash }])]
    }
}
