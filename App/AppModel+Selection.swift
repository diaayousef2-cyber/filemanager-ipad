import Foundation
import FileManagerCore

/// The selection, and saying what happened.
extension AppModel {
    // MARK: Selection

    /// Folds or unfolds a section of the listing.
    func toggleSection(_ id: String) {
        if collapsedSections.contains(id) { collapsedSections.remove(id) } else { collapsedSections.insert(id) }
    }
    func toggleSelection(_ entry: ExplorerEntry) {
        if selection.contains(entry.id) { removeSelection(entry.id) } else { addSelection(entry) }
    }
    func addSelection(_ entry: ExplorerEntry) { selection.insert(entry.id) }
    func removeSelection(_ id: String) { selection.remove(id) }
    func selectAll() {
        guard !visible.isEmpty else { return }
        selecting = true
        select(visible.startIndex..<visible.endIndex)
    }
    /// Adds a run of rows. A long one is gathered off the main actor.
    /// - Parameter revision: of the listing the run was counted in. In a newer one other items may stand there.
    func select(_ rows: Range<Int>, of revision: Int? = nil) {
        let listing = listing
        guard revision ?? listing.revision == listing.revision, listing.context == listingContext, rows.lowerBound >= 0, rows.upperBound <= listing.items.count else { return }
        guard rows.count > 5_000 else { selection.formUnion(listing.items[rows].lazy.map(\.id)); return }
        Task {
            let all = try? await BackgroundWork.run { Set(listing.items[rows].lazy.map(\.id)) }
            guard let all, selecting, self.listing.revision == listing.revision, listing.context == listingContext else { return }
            selection = selection.isEmpty ? all : selection.union(all)
        }
    }
    /// The selection when selecting, otherwise the given item.
    func targets(_ entry: ExplorerEntry?) -> [ExplorerEntry] {
        if let entry, !selection.contains(entry.id) { return [entry] }
        // A stale selected path must never turn into a replacement row.
        if !selection.isEmpty { return selectedEntries }
        return entry.map { [$0] } ?? []
    }

    // MARK: Feedback

    func showToast(_ text: String, symbol: String = "checkmark.circle.fill", actionTitle: String? = nil, action: (@MainActor () -> Void)? = nil) {
        toasts.show(Toast(text: text, symbol: symbol, tone: symbol.hasPrefix("exclamationmark") ? .warning : .neutral, actionTitle: actionTitle, action: action))
    }
    nonisolated static func count(_ value: Int, _ noun: String) -> String { Format.count(value, noun) }
}
