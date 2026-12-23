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
    func addSelection(_ entry: ExplorerEntry) {
        selectionWitnesses[entry.id] = ExplorerSelectionWitness(entry)
        selection.insert(entry.id)
    }
    func removeSelection(_ id: String) {
        selectionWitnesses[id] = nil
        selection.remove(id)
    }
    func selectAll() {
        selecting = true
        selectionWitnesses = Dictionary(visible.lazy.map { ($0.id, ExplorerSelectionWitness($0)) }, uniquingKeysWith: { _, last in last })
        selection = Set(selectionWitnesses.keys)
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
