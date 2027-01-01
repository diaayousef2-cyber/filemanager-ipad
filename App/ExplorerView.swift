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

/// Whether the big title at the top of the list has scrolled away, and which files stand under the bar then. Its own object:
/// scrolling redraws only what reads it.
@MainActor @Observable final class HeaderTracker {
    /// A section whose own title has scrolled away as well.
    struct Files: Equatable { var title: String, symbol: String, kind: FileKind, count: Int }
    var gone = false
    var files: Files?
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
        state.showsSelectionBar = model.showsFileSelectionBar
        state.highlighted = model.highlighted
        if let clipboard = model.clipboard, !clipboard.copy { state.cut = clipboard.ids }
        state.collapsed = model.collapsedSections
        state.sizing = model.sizing
        state.background = AppearanceStore.shared.background
        state.holdPicks = model.holdPicks
        state.showsHiddenFiles = model.showHiddenFiles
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
    @State private var width: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .appNavigationTitle(title) { items }
            .navigationBarTitleDisplayMode(.inline)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
    /// What the buttons of the bar leave for the name, which always stands at the leading side. The search field gives way first.
    private var room: CGFloat {
        guard width >= 700 else { return 96 }
        let more = (model.downloads.badged(privately: model.inVault) ? 1 : 0) + (model.source.ownActions().isEmpty ? 0 : 1) + (model.inVault ? 1 : 0)
        // Upright the search is only a button.
        return min(460, max(190, width - (width >= 1000 ? 690 : 480) - CGFloat(more) * 52))
    }
    private var title: String { model.selecting ? "\(model.selection.count.formatted()) Selected" : model.source.title }

    @ToolbarContentBuilder private var items: some ToolbarContent {
        if model.selecting {
            ToolbarItem(placement: .topBarLeading) {
                let all = !model.visible.isEmpty && model.selection.count == model.visible.count
                Button(all ? "Deselect All" : "Select All") { if all { model.selection = [] } else { model.selectAll() } }
            }
            ToolbarItem(placement: .topBarLeading) { CompactTitle(title: title, steps: [], header: nil, room: room).contentShape(Rectangle()).onTapGesture(count: 2) { Design.Motion.run { model.selecting = false } } }.sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .principal) { NoTitle() }
            // Search and then Done, the last button of the bar.
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                DoneButton { Design.Motion.run { model.selecting = false } }.accessibilityIdentifier("explorer.done")
            }
        } else {
            if model.canGoUp {
                ToolbarItem(placement: .topBarLeading) { ParentButton(steps: model.place.path.dropLast()) }
            }
            ToolbarItem(placement: .topBarLeading) { CompactTitle(title: title, steps: model.source.path.dropLast(), header: header, room: room) }.sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .principal) { NoTitle() }
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItemGroup(placement: .topBarTrailing) {
                let adding = ItemActions.adding(model)
                if !adding.isEmpty { AddMenu(groups: adding) }
                let own = model.source.ownActions()
                if !own.isEmpty { PlaceActionsMenu(title: model.source.title, groups: own) }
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

/// Keeps the system from writing the title in the middle of the bar.
private struct NoTitle: View {
    var body: some View { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
}

/// The place's name in the bar once the big title has scrolled away, and beside it which files are on screen. A tap on the
/// name lists the levels above.
private struct CompactTitle: View {
    let title: String
    let steps: ArraySlice<PathStep>
    /// Nil: always shown.
    let header: HeaderTracker?
    let room: CGFloat
    var body: some View {
        let shown = header?.gone ?? true, files = shown ? header?.files : nil
        // Always as wide as the bar allows, so that no button moves as the files change.
        ViewThatFits(in: .horizontal) {
            row(files, .whole); row(files, .named); row(files, .sign)
            HStack(spacing: Design.Space.s) { place(shown); if let files { FilesSign(files: files, size: .sign) } }
        }
        .frame(width: room, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 6)
        .motion(Design.Motion.quick, value: shown)
        .motion(Design.Motion.quick, value: files)
        .accessibilityHidden(!shown)
    }
    private func row(_ files: HeaderTracker.Files?, _ size: FilesSign.Size) -> some View {
        HStack(spacing: Design.Space.m) {
            place(header?.gone ?? true)
            if let files { FilesSign(files: files, size: size).arrives(x: -8, scale: 0.9, anchor: .leading) }
        }
        .fixedSize()
    }
    private func place(_ shown: Bool) -> some View {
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
    }
    private var name: some View {
        Text(title).font(.headline).lineLimit(1).monospacedDigit().contentTransition(.numericText())
            .motion(Design.Motion.quick, value: title).accessibilityAddTraits(.isHeader)
    }
}

/// Which files are on screen: a small, quiet note beside the name.
private struct FilesSign: View {
    enum Size { case whole, named, sign }
    let files: HeaderTracker.Files
    let size: Size
    var body: some View {
        HStack(spacing: Design.Space.xs) {
            Image(systemName: files.symbol).imageScale(.small).contentTransition(.symbolEffect(.replace))
            if size != .sign { Text(files.title).contentTransition(.opacity) }
            if size == .whole { Text(files.count.formatted()).monospacedDigit().contentTransition(.numericText(value: Double(files.count))) }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(files.title + ", " + Format.count(files.count, "item")).accessibilityIdentifier("explorer.files")
    }
}

/// Up one level with a tap; a long press lists every level.
private struct ParentButton: View {
    @EnvironmentObject private var model: AppModel
    let steps: ArraySlice<PathStep>
    var body: some View {
        Menu { PlaceMenu(steps: steps) } label: {
            Label("Parent Folder", systemImage: "chevron.backward")
        } primaryAction: { model.up() }
        .labelStyle(.iconOnly)
        .help("Enclosing Folder")
        .accessibilityLabel("Parent Folder").accessibilityIdentifier("Parent folder")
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
                if focused, !suggestions.isEmpty {
                    GeometryReader { room in
                        let margin = Design.Space.m, top = Design.Space.xs
                        // The library's own controls sit at the trailing side of its large title. Keep
                        // the suggestions toward the middle, leaving that side free even while typing.
                        let tools = model.atLibraryRoot ? min(room.size.width / 3, 2 * Design.Size.touch + 4 * Design.Space.l) : 0
                        let width = min(280, max(0, room.size.width - tools - 2 * margin))
                        let height = min(CGFloat(min(8, suggestions.count) + 1) * Design.Size.touch + 2 * Design.Space.xs + 1,
                                         max(0, room.size.height - 2 * top))
                        VStack(spacing: 0) {
                            HStack {
                                Text("Filters").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: Design.Space.xs)
                                Button(action: dismissSuggestions) {
                                    Text("Done").font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                                        .frame(minWidth: Design.Size.touch, minHeight: Design.Size.touch).contentShape(Rectangle())
                                }
                                .accessibilityHint("Dismisses search suggestions and the keyboard.")
                                .accessibilityIdentifier("search.dismissSuggestions")
                            }
                            .padding(.horizontal, Design.Space.m)
                            Divider()
                            ScrollView { tokens }.scrollBounceBehavior(.basedOnSize)
                        }
                            .frame(width: width, height: height)
                            .floatingPanel()
                            .padding(.top, top)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(.trailing, tools)
                            .arrives(y: -10, scale: 0.94, anchor: .top)
                    }
                }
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
            // These suggestions are our own overlay, not the searchable field's system suggestions.
            // Escape must release the field too; otherwise the still-visible panel takes the next tap.
            .leavesOnEscape(enabled: focused && model.explorerInFront && !model.settingsShown, dismissSuggestions)
            // ⌘F lives on the explorer itself, so the browser's own ⌘F (find in page) is never shadowed.
            .shortcut("Find", "f", enabled: model.explorerInFront) { focused = true }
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
        .padding(.vertical, Design.Space.xs)
    }
    private var prompt: String {
        if model.searchEverywhere { return "Search everywhere" }
        return model.destination == .files ? "Search this folder" : "Search this list"
    }
    private func dismissSuggestions() { focused = false }
    private func suggest() { suggestions = SearchToken.suggestions(for: model.search, excluding: model.searchTokens) }
}

// MARK: Upkeep

/// Work that goes with the screen but shows nothing.
private struct ExplorerUpkeep: ViewModifier {
    private struct Highlight: Equatable { let id: String?, there: Bool, reading: Bool }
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
            .task(id: Highlight(id: model.highlighted, there: model.highlighted.map { model.listing.context == model.listingContext && model.listing.index[$0] != nil } ?? false, reading: model.loading || model.filtering)) {
                // The highlight after "Show in Folder" fades after a moment. A large folder is read first: gone before
                // its rows are there, it would neither be seen nor scrolled to.
                guard let id = model.highlighted, model.listing.index[id] != nil || !(model.loading || model.filtering) else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                model.highlighted = nil
            }
    }
}
