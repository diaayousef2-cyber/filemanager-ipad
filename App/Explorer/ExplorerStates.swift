import SwiftUI
import FileManagerCore

/// Behind the rows while there are none: reading, searching, nothing found, an empty place, or why it cannot be
/// read. Drops land on the list in front of it.
struct ExplorerBackdrop: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        ZStack { state }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The same calm light in every folder; an album has the color it was given.
            .pageBackground().environment(\.pageLight, model.display.tint)
    }
    @ViewBuilder private var state: some View {
        let context = model.listingContext, source = model.source
        if let failure = model.listingFailure, failure.context == model.folderContext {
            FailureState("Couldn’t open “" + source.title + "”", message: failure.message) { Task { await model.refresh() } }
        } else if model.searching || model.listing.context != context || model.filtering || (model.loading && model.entries.isEmpty) {
            LoadingState(model.searching ? "Searching…" : nil)
        } else if !model.listing.items.isEmpty || model.atLibraryRoot {
            Color.clear
        } else if !model.itemQuery.isEmpty {
            NothingFound()
        } else {
            let empty = source.empty
            EmptyState(empty.title, symbol: empty.symbol, message: empty.message) { EmptyActions() }
        }
    }
}

private struct NothingFound: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let text = model.itemQuery.text
        VStack(spacing: 0) {
            NoResults(query: text.isEmpty ? model.searchTokens.map(\.title).joined(separator: ", ") : text).fixedSize(horizontal: false, vertical: true)
            if !model.searchEverywhere { Button("Search Everywhere", systemImage: "magnifyingglass") { model.searchEverywhere = true }.secondaryAction() }
        }
    }
}

private struct EmptyActions: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        // The first thing to add leads; the rest are beside it.
        let actions = ItemActions.adding(model).flatMap(\.actions).filter { ["importFiles", "importPhotos", "newFolder", "paste", "newAlbum", "addItems"].contains($0.id) }
        let first = actions.first { $0.id == "paste" } ?? actions.first { $0.id == "addItems" } ?? actions.first { $0.id == "importFiles" } ?? actions.first
        if let first {
            VStack(spacing: Design.Space.m) {
                Button(first.title, systemImage: first.symbol, action: first.run).primaryAction()
                ViewThatFits {
                    HStack(spacing: Design.Space.m) { others(actions, first) }
                    VStack(spacing: Design.Space.s) { others(actions, first) }
                }
            }
        }
    }
    private func others(_ actions: [ItemAction], _ first: ItemAction) -> some View {
        ForEach(actions.filter { $0.id != first.id }) { action in Button(action.title, systemImage: action.symbol, action: action.run).secondaryAction() }
    }
}
