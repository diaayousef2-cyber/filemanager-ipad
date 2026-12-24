import SwiftUI
import FileManagerCore

/// The most used actions on the selected rows, floating at the bottom while selecting. Everything else is in its menu.
struct SelectionBar: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        // A search without a result has nothing to act on, and says so in the same place, above the keyboard.
        let shown = model.selecting && !(model.visible.isEmpty && !model.itemQuery.isEmpty)
        ZStack {
            if shown { SelectionActions().padding(.bottom, Design.Space.m).arrives(y: 40, scale: 0.94, anchor: .bottom) }
        }
        .motion(value: shown)
    }
}

/// What the bar needs to know about the selection. Counting a hundred thousand rows is not the main actor's work.
private struct SelectionSummary: Equatable, Sendable {
    var bytes: Int64 = 0
    var anchors = false
    nonisolated static func of(_ ids: Set<String>, in listing: ExplorerListing) throws -> Self {
        var summary = Self()
        for (index, id) in ids.enumerated() {
            if index & 4095 == 4095 { try Task.checkCancellation() }
            guard let entry = listing.entry(id) else { continue }
            if !entry.folder { summary.bytes += entry.size }
            if entry.anchor { summary.anchors = true }
        }
        return summary
    }
}

private struct SelectionActions: View {
    @EnvironmentObject private var model: AppModel
    @State private var summary = SelectionSummary()
    private struct Key: Equatable { let selection: Set<String>; let revision: Int }

    var body: some View {
        let count = model.selection.count, none = count == 0, removal = model.source.removal
        FloatingBar(spacing: Design.Space.xs) {
            Text(summary.bytes > 0 && !none ? Format.bytes(summary.bytes) : none ? "Tap items" : Format.count(count, "item"))
                .font(Design.Typography.readout).foregroundStyle(.secondary).lineLimit(1)
                .contentTransition(.numericText()).motion(Design.Motion.quick, value: count)
                .padding(.leading, Design.Space.m).padding(.trailing, Design.Space.xs)
                .accessibilityLabel(Format.count(count, "item") + " selected" + (summary.bytes > 0 ? ", " + Format.bytes(summary.bytes) : ""))
            Group {
                if model.destination == .trash {
                    IconButton("Restore", symbol: "arrow.uturn.backward") { model.restore(model.selectedEntries) }
                } else {
                    IconButton("Share", symbol: "square.and.arrow.up") { model.share(files) }
                    IconButton("Copy", symbol: "doc.on.doc") { model.copyToClipboard(model.selectedEntries, cut: false) }
                    IconButton("Cut", symbol: "scissors") { model.copyToClipboard(model.selectedEntries, cut: true) }.disabled(summary.anchors)
                }
                IconButton(removal.title, symbol: removal.symbol, role: removal.destructive ? .destructive : nil) { model.source.remove(model.selectedEntries) }
                    .disabled(summary.anchors)
                Menu { SelectionMenu() } label: { IconLabel(symbol: "ellipsis") }
                    .accessibilityLabel("More")
            }
            .disabled(none)
        }
        .task(id: Key(selection: model.selection, revision: model.listing.revision)) {
            let ids = model.selection, listing = model.listing
            if let next = try? await BackgroundWork.run({ try SelectionSummary.of(ids, in: listing) }), !Task.isCancelled { summary = next }
        }
    }
    /// Albums among the rows have nothing of their own to share.
    private var files: [ExplorerEntry] { model.selectedEntries.filter { $0.albumID == nil } }
}
private struct SelectionMenu: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { ItemActionMenu(groups: ItemActions.forSelection(model)) }
}
