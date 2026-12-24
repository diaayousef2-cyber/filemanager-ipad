import SwiftUI
import FileManagerCore

/// The main screen: a place (`AppModel.source`) as icons or a list from edge to edge, its controls floating above.
struct ExplorerView: View {
    @EnvironmentObject private var model: AppModel
    @State private var header = HeaderTracker()
    var body: some View {
        ExplorerCanvas(header: header)
            .ignoresSafeArea(.container)
            .pageBackground()
            .overlay(alignment: .top) { DragStrip(header: header) }
            .overlay(alignment: .bottom) { SelectionBar() }
            .modifier(ExplorerChrome(header: header))
            .modifier(ExplorerSearch())
            .modifier(ExplorerUpkeep())
            .environment(\.pageLight, model.display.tint)
    }
}

/// Whether the big title at the top of the list has scrolled away. Its own object: scrolling redraws only what reads it.
@MainActor @Observable final class HeaderTracker {
    var gone = false
}

/// The list itself. Reads what the rows are drawn from, so a change of the selection or the listing redraws no bar.
private struct ExplorerCanvas: View {
    @EnvironmentObject private var model: AppModel
    let header: HeaderTracker
    var body: some View { ExplorerCollectionView(model: model, header: header, state: state) }

    private var state: ExplorerCollectionState {
        let display = model.display
        var state = ExplorerCollectionState()
        state.listing = model.listing
        state.layout = display.layout
        state.style = TileStyle(tileSize: display.tileSize, hideNames: display.hideNames, showExtensions: display.showExtensions, showsLocations: model.showsLocations,
                                rootName: model.rootName, obscured: model.obscured, session: model.presentationID, selecting: model.selecting,
                                allowLiveThumbnails: display.liveThumbnails)
        state.tint = display.tint
        state.gallery = display.grouped
        state.largeVideos = display.largeVideos
        state.selection = model.selection
        state.highlighted = model.highlighted
        if let clipboard = model.clipboard, !clipboard.copy { state.cut = clipboard.ids }
        state.collapsed = model.collapsedSections
        state.sizing = model.sizing
        state.background = AppearanceStore.shared.background
        state.holdPicks = model.holdPicks
        state.context = model.listingContext
        state.trail = model.breadcrumbs.map(\.id)
        state.depth = model.source.path.count
        return state
    }
}

/// The title, the bars' buttons and what they show.
private struct ExplorerChrome: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let header: HeaderTracker
    func body(content: Content) -> some View {
        content
            .appNavigationTitle(title) { items }
            .navigationBarTitleDisplayMode(.inline)
    }
    private var title: String { model.selecting ? "\(model.selection.count.formatted()) Selected" : model.title }

    @ToolbarContentBuilder private var items: some ToolbarContent {
        if model.selecting {
            ToolbarItem(placement: .topBarLeading) {
                let all = !model.visible.isEmpty && model.selection.count == model.visible.count
                Button(all ? "Deselect All" : "Select All") { if all { model.selection = [] } else { model.selectAll() } }
            }
            ToolbarItem(placement: .principal) { CompactTitle(title: title, steps: [], header: nil) }
            // Search and then Done, the last button of the bar, left of the lock.
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarPinnedTrailing) {
                Button("Done") { Design.Motion.run { model.selecting = false } }.fontWeight(.semibold).accessibilityIdentifier("explorer.done")
            }
        } else {
            if model.canGoUp {
                ToolbarItem(placement: .topBarLeading) { ParentButton(steps: model.place.path.dropLast()) }
            }
            ToolbarItem(placement: .principal) { CompactTitle(title: title, steps: model.source.path.dropLast(), header: header) }
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItemGroup(placement: .topBarTrailing) {
                let adding = ItemActions.adding(model)
                if !adding.isEmpty { AddMenu(groups: adding) }
                let own = model.source.ownActions()
                if !own.isEmpty { PlaceActionsMenu(title: model.title, groups: own) }
                ViewOptionsButton()
                Button("Select", systemImage: "checkmark.circle") { Design.Motion.run { model.selecting = true } }
                    .disabled(model.visible.isEmpty).accessibilityIdentifier("explorer.select")
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            // Only while something downloads or needs a look.
            if model.downloads.badged(privately: model.inVault) { ToolbarItem(placement: .topBarTrailing) { DownloadsPanelButton() } }
            ToolbarItemGroup(placement: .topBarTrailing) {
                AlbumToolbarButton()
                PictureGroupsToolbarButton()
            }
        }
    }
}

/// The place's name in the bar once the big title has scrolled away. A tap lists the levels above.
private struct CompactTitle: View {
    let title: String
    let steps: ArraySlice<PathStep>
    /// Nil: always shown.
    let header: HeaderTracker?
    var body: some View {
        let shown = header?.gone ?? true
        Group {
            if steps.isEmpty { name } else {
                Menu { PlaceMenu(steps: steps) } label: {
                    HStack(spacing: Design.Space.xs) {
                        name
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.pressCard).foregroundStyle(.primary).disabled(!shown)
            }
        }
        .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 6)
        .motion(Design.Motion.quick, value: shown)
        .accessibilityHidden(!shown)
    }
    private var name: some View {
        Text(title).font(.headline).lineLimit(1).monospacedDigit().contentTransition(.numericText())
            .motion(Design.Motion.quick, value: title).accessibilityAddTraits(.isHeader)
    }
}

/// Up one level with a tap; a long press lists every level.
private struct ParentButton: View {
    @EnvironmentObject private var model: AppModel
    let steps: ArraySlice<PathStep>
    var body: some View {
        Menu { PlaceMenu(steps: steps) } label: {
            Label("Parent folder", systemImage: "chevron.backward")
        } primaryAction: { model.up() }
        .labelStyle(.iconOnly)
        .help("Enclosing Folder")
        .accessibilityLabel("Parent folder").accessibilityIdentifier("Parent folder")
    }
}
/// The levels above, nearest first.
private struct PlaceMenu: View {
    @EnvironmentObject private var model: AppModel
    let steps: ArraySlice<PathStep>
    var body: some View {
        ForEach(steps.reversed()) { step in Button(step.title, systemImage: step.symbol ?? "folder") { model.go(to: step) } }
    }
}

private struct AddMenu: View {
    let groups: [ItemActionGroup]
    var body: some View {
        Menu { ItemActionMenu(groups: groups) } label: { Label("Add", systemImage: "plus") }
            .accessibilityLabel("Add").accessibilityIdentifier("explorer.add")
    }
}

/// What can be done with the open place itself.
private struct PlaceActionsMenu: View {
    let title: String
    let groups: [ItemActionGroup]
    var body: some View {
        Menu { ItemActionMenu(groups: groups) } label: { Label("Album Options", systemImage: "ellipsis") }
            .accessibilityLabel("Options for " + title).accessibilityIdentifier("album.options")
    }
}

// MARK: Search

private struct ExplorerSearch: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @FocusState private var focused: Bool
    @State private var suggestions: [SearchToken] = []
    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .searchable(text: $model.search, tokens: $model.searchTokens, prompt: prompt) { token in
                Label(token.title, systemImage: token.symbol)
            }
            // A list of its own: the system's lies on glass and cannot be read over pictures.
            .overlay(alignment: .topTrailing) {
                ZStack { if focused, !suggestions.isEmpty { tokens.arrives(y: -10, scale: 0.94, anchor: .top) } }
                    .motion(Design.Motion.quick, value: focused).motion(Design.Motion.quick, value: suggestions)
            }
            .searchFocused($focused)
            .searchScopes($model.searchEverywhere) {
                Text(model.destination == .files ? "This Folder" : "This List").tag(false)
                Text("Everywhere").tag(true)
            }
            .onAppear(perform: suggest)
            .onChange(of: model.search) { _, _ in suggest() }
            .onChange(of: model.searchTokens) { _, _ in suggest() }
            .onChange(of: model.searchFocusRequest) { _, _ in focused = true }
            // ⌘F lives on the explorer itself, so the browser's own ⌘F (find in page) is never shadowed.
            .shortcut("Find", "f") { focused = true }
    }
    private var tokens: some View {
        VStack(spacing: 0) {
            ForEach(suggestions.prefix(8)) { token in
                Button {
                    Haptics.select()
                    model.searchTokens.append(token); model.search = ""
                } label: {
                    Label(token.title, systemImage: token.symbol).foregroundStyle(Color.primary).lineLimit(1)
                        .padding(.horizontal, Design.Space.l).frame(maxWidth: .infinity, minHeight: Design.Size.touch, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.pressCard).hoverEffect(.highlight)
                .accessibilityIdentifier("search.token." + token.id)
            }
        }
        .padding(.vertical, Design.Space.xs).frame(width: 280)
        .floatingPanel()
        .padding(.trailing, Design.Space.xl).padding(.top, Design.Space.xs)
    }
    private var prompt: String {
        if model.searchEverywhere { return "Search everywhere" }
        return model.destination == .files ? "Search this folder" : "Search this list"
    }
    private func suggest() { suggestions = SearchToken.suggestions(for: model.search, excluding: model.searchTokens) }
}

// MARK: Upkeep

/// Work that goes with the screen but shows nothing.
private struct ExplorerUpkeep: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Environment(\.thumbnailPlaybackVisible) private var visible
    func body(content: Content) -> some View {
        content
            .task(id: visible ? model.parentPageKey : nil) {
                if visible, let key = model.parentPageKey { await model.prepareParentPage(key) }
            }
            // An album changed elsewhere: from the player, a picker or another album.
            .onChange(of: AlbumSource.look(model)) { old, new in if old != nil, new != nil { model.refreshSoon() } }
            .onChange(of: model.selection.count) { _, _ in if model.selecting { Haptics.select() } }
            .task(id: model.highlighted) {
                // The highlight after "Show in Enclosing Folder" fades after a moment.
                guard model.highlighted != nil else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                model.highlighted = nil
            }
    }
}
