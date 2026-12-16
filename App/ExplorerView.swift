import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// In-app drag payload for SwiftUI drop targets (path bar, Recently Deleted tile). Holds only an identifier;
/// the dragged items themselves are `AppModel.draggedEntries`.
struct DraggedItem: Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .fileManagerItem) { Data($0.id.utf8) } importing: { DraggedItem(id: String(decoding: $0, as: UTF8.self)) }
    }
}

extension AppModel {
    /// Moves the items being dragged into `target`. Returns false when nothing could move.
    func dropDragged(_ ids: [String], into target: FolderTarget) -> Bool {
        let wanted = Set(ids)
        let items = draggedEntries.filter { wanted.contains($0.id) && !$0.anchor && ($0.vaultID != nil) == inVault }
        guard !items.isEmpty else { return false }
        transfer(items, to: target, copy: false)
        return true
    }
    /// Moves the items being dragged onto the Recently Deleted tile at the end of the root listing.
    func trashDragged(_ ids: [String]) -> Bool {
        let wanted = Set(ids)
        let items = draggedEntries.filter { wanted.contains($0.id) && !$0.anchor && !$0.inTrash && ($0.vaultID != nil) == inVault }
        guard !items.isEmpty else { return false }
        delete(items)
        return true
    }
}

struct ExplorerView: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var searchFocused: Bool
    @State private var suggestions: [SearchToken] = []
    var body: some View {
        VStack(spacing: 0) {
            ExplorerHeader()
            Divider()
            ZStack {
                ExplorerCollectionView(model: model, state: collectionState)
                    .ignoresSafeArea(.container, edges: .bottom)
                // The root footer is available even when the library is empty.
                if model.visible.isEmpty && !model.atLibraryRoot { emptyOverlay }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Design.canvas)
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $model.search, tokens: $model.searchTokens, suggestedTokens: $suggestions, prompt: prompt) { token in
            Label(token.title, systemImage: token.symbol)
        }
        .searchFocused($searchFocused)
        .searchScopes($model.searchEverywhere) {
            Text(model.browsingFolder ? "This Folder" : "This List").tag(false)
            Text("Everywhere").tag(true)
        }
        .onAppear { suggestions = SearchToken.suggestions(for: model.search, excluding: model.searchTokens) }
        .onChange(of: model.search) { _, text in suggestions = SearchToken.suggestions(for: text, excluding: model.searchTokens) }
        .onChange(of: model.searchTokens) { _, tokens in suggestions = SearchToken.suggestions(for: model.search, excluding: tokens) }
        .onChange(of: model.searchFocusRequest) { _, _ in searchFocused = true }
        // ⌘F lives on the explorer itself, so the browser's own ⌘F (find in page) is never shadowed.
        .background {
            Button("Find") { searchFocused = true }.keyboardShortcut("f", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .toolbar { toolbar }
        // The covered explorer must not compete with the workspace to present
        // the same sheet, or dismiss its full-screen media host on completion.
        .sheet(isPresented: Binding(get: { model.opened == nil && model.playlistLibrary }, set: { if model.opened == nil { model.playlistLibrary = $0 } })) { PlaylistLibraryView() }
        .sheet(item: Binding(get: { model.opened == nil ? model.playlistCandidate : nil }, set: { if model.opened == nil { model.playlistCandidate = $0 } })) { entry in PlaylistDestinationPicker(entry: entry) }
        .sensoryFeedback(.selection, trigger: model.selection.count)
        .task(id: model.highlighted) {
            // The highlight after "Show in Enclosing Folder" fades after a moment.
            guard model.highlighted != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { model.highlighted = nil }
        }
    }
    private var prompt: String {
        if model.searchEverywhere { return "Search everywhere" }
        return model.browsingFolder ? "Search this folder" : "Search this list"
    }
    private var collectionState: ExplorerCollectionState {
        var state = ExplorerCollectionState()
        state.listing = model.listing
        state.layout = model.layout
        state.style = TileStyle(tileSize: model.tileSize, hideNames: model.hideNames, showExtensions: model.showExtensions, showsLocations: model.showsLocations,
                                rootName: model.rootName, live: model.livePreviewsAllowed, frames: model.previewFrames, segment: model.previewSeconds,
                                obscured: model.obscured, session: model.presentationID, selecting: model.selecting)
        state.gallery = model.groupByKind
        state.largeVideos = model.largeVideoTiles
        state.selection = model.selection
        state.highlighted = model.highlighted
        if let clipboard = model.clipboard, !clipboard.copy { state.cut = Set(clipboard.entries.map(\.id)) }
        state.collapsed = model.collapsedSections
        state.isLibraryRoot = model.atLibraryRoot
        state.context = "\(model.inVault)|\(model.destination.rawValue)|\(model.breadcrumbs.last?.id ?? "")|\(model.searchingEverywhere)"
        return state
    }
    @ViewBuilder private var emptyOverlay: some View {
        if (model.loading && model.entries.isEmpty) || model.filtering || model.searching {
            ProgressView(model.searching ? "Searching…" : "Loading…")
        } else {
            ExplorerEmptyState()
                .padding(.top, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Design.canvas)
                .dropDestination(for: URL.self) { urls, _ in
                    let files = urls.filter(\.isFileURL)
                    guard !files.isEmpty, model.canImport else { return false }
                    model.importURLs(files); return true
                }
        }
    }
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if model.selecting {
            ToolbarItemGroup(placement: .primaryAction) {
                let all = !model.visible.isEmpty && model.selection.count == model.visible.count
                Button(all ? "Deselect All" : "Select All") { if all { model.selection = [] } else { model.selectAll() } }
                Button("Done") { model.selecting = false }.fontWeight(.semibold).accessibilityIdentifier("explorer.done")
            }
            ToolbarItemGroup(placement: .bottomBar) { SelectionActions() }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                Button { model.show(.browser) } label: { Image(systemName: "globe") }
                    .accessibilityLabel("Browser")
                    .accessibilityIdentifier("explorer.browser")
                    .hoverEffect(.highlight)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if model.destination != .trash { AddMenu() }
                ViewOptionsMenu()
                Button("Select") { model.selecting = true }.disabled(model.visible.isEmpty).accessibilityIdentifier("explorer.select")
                PlaylistToolbarButton()
                if model.inVault {
                    Button(action: model.lock) { Image(systemName: "lock.fill") }.accessibilityLabel("Lock library").accessibilityIdentifier("library.lock")
                }
            }
        }
    }
}

// MARK: Header

/// The folder path (every level can be tapped, and takes dropped items), Recently Deleted's place
/// below the library, or a description of search results.
private struct ExplorerHeader: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        HStack(spacing: Design.Space.s) {
            if model.destination == .trash && !model.searchingEverywhere {
                ParentButton { model.goToBreadcrumb(-1) } menu: { EmptyView() }
                PathBar(trash: true)
            } else if model.browsingFolder {
                if !model.breadcrumbs.isEmpty {
                    ParentButton { model.up() } menu: {
                        // Long press: every enclosing folder at once.
                        ForEach(Array(model.breadcrumbs.enumerated().dropLast().reversed()), id: \.element.id) { index, folder in
                            Button(folder.name, systemImage: "folder") { model.goToBreadcrumb(index) }
                        }
                        Button(model.rootName, systemImage: model.inVault ? "lock.shield" : "house") { model.goToBreadcrumb(-1) }
                    }
                }
                PathBar(trash: false)
            } else {
                Label("Results from every folder in " + model.rootName, systemImage: "magnifyingglass")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.leading, Design.Space.s)
            }
            Spacer(minLength: Design.Space.s)
            if model.loading || model.filtering || model.searching { ProgressView().controlSize(.small) }
            Text(AppModel.count(model.visible.count, "item")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if model.destination == .trash, !model.searchingEverywhere {
                Button("Empty", role: .destructive) { model.confirmation = .emptyTrash }
                    .buttonStyle(.bordered).controlSize(.small).disabled(model.entries.isEmpty)
                    .accessibilityIdentifier("trash.empty")
            }
        }
        .padding(.horizontal, Design.Space.m)
        .frame(minHeight: 52)
        .background(.bar)
    }
}

/// The 44-point Parent folder button: a tap goes up one level, a long press lists every level.
private struct ParentButton<Levels: View>: View {
    let action: () -> Void
    @ViewBuilder let menu: () -> Levels
    var body: some View {
        Menu { menu() } label: {
            Image(systemName: "chevron.backward").font(.body.weight(.semibold)).frame(width: Design.Size.touch, height: Design.Size.touch)
        } primaryAction: { action() }
        .buttonStyle(.plain).foregroundStyle(Design.accent).hoverEffect(.highlight)
        .accessibilityLabel("Parent folder")
        .accessibilityIdentifier("Parent folder")
    }
}

private struct PathBar: View {
    @EnvironmentObject private var model: AppModel
    /// Recently Deleted sits directly below the library's top level.
    let trash: Bool
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                Crumb(title: model.rootName, symbol: model.inVault ? "lock.shield" : "house", index: -1, current: !trash && model.breadcrumbs.isEmpty,
                      target: model.inVault ? .vaultFolder(nil) : .publicFolder(""))
                if trash {
                    Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    Crumb(title: "Recently Deleted", symbol: "trash", index: 0, current: true, target: nil)
                } else {
                    ForEach(Array(model.breadcrumbs.enumerated()), id: \.element.id) { index, folder in
                        Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                        Crumb(title: folder.name, symbol: nil, index: index, current: index == model.breadcrumbs.count - 1,
                              target: folder.vaultID.map { .vaultFolder($0) } ?? .publicFolder(folder.publicPath ?? ""))
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .defaultScrollAnchor(.trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder path")
    }
}

private struct Crumb: View {
    @EnvironmentObject private var model: AppModel
    let title: String
    let symbol: String?
    let index: Int
    let current: Bool
    /// Where dropped items go; nil takes no drops.
    let target: FolderTarget?
    @State private var targeted = false
    var body: some View {
        Button { model.goToBreadcrumb(index) } label: {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.caption.weight(.semibold)) }
                Text(title).font(.subheadline.weight(current ? .semibold : .regular)).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(minHeight: 32)
            .background(current || targeted ? Design.accent.opacity(targeted ? 0.25 : 0.12) : Color.clear, in: Capsule())
            .foregroundStyle(current ? Design.accent : Color.primary)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(current)
        .accessibilityAddTraits(current ? .isSelected : [])
        // Drop dragged items on any level of the path to move them there.
        .dropDestination(for: DraggedItem.self) { items, _ in
            guard !current, let target else { return false }
            return model.dropDragged(items.map(\.id), into: target)
        } isTargeted: { targeted = $0 && !current && target != nil }
    }
}

// MARK: Empty state

private struct ExplorerEmptyState: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let query = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty || !model.searchTokens.isEmpty {
            ContentUnavailableView.search(text: query.isEmpty ? model.searchTokens.map(\.title).joined(separator: ", ") : query)
        } else {
            ContentUnavailableView {
                Label(title, systemImage: symbol)
            } description: {
                Text(message)
            } actions: {
                if model.browsingFolder {
                    HStack(spacing: Design.Space.m) {
                        Button("Import Files", systemImage: "square.and.arrow.down") { model.presentFileImporter() }.buttonStyle(.borderedProminent)
                        Button("From Photos", systemImage: "photo.on.rectangle") { model.importingPhotos = true }.buttonStyle(.bordered)
                        Button("New Folder", systemImage: "folder.badge.plus") { model.prompt = .newFolder }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }
    private var title: String { model.destination == .trash ? "Nothing in Recently Deleted" : "This folder is empty" }
    private var symbol: String { model.destination == .trash ? "trash" : "folder" }
    private var message: String {
        model.destination == .trash ? "Deleted items stay here for 30 days, so you can restore them."
            : "Import files or photos, create a folder, or drop items here."
    }
}

// MARK: Menus

private struct AddMenu: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Menu {
            Section("Import to “" + model.importTargetName + "”") {
                Button("Import from Files…", systemImage: "folder") { model.presentFileImporter() }.disabled(!model.canImport)
                Button("Import Folder…", systemImage: "folder.badge.plus") { model.presentFolderImporter() }.disabled(!model.canImport)
                Button("Import from Photos…", systemImage: "photo.on.rectangle") { model.importingPhotos = true }.disabled(!model.canImport)
            }
            Section {
                Button("New Folder", systemImage: "folder.badge.plus") { model.prompt = .newFolder }.disabled(!model.canCreate)
                Button("New Text File", systemImage: "square.and.pencil") { model.prompt = .newText }.disabled(!model.canCreate)
            }
            Section {
                if let clipboard = model.clipboard, model.canPaste {
                    Button((clipboard.copy ? "Paste " : "Move ") + AppModel.count(clipboard.entries.count, "item") + " Here", systemImage: "doc.on.clipboard") { model.paste() }
                }
                Button("Save Clipboard as File", systemImage: "list.clipboard") { model.pasteFromClipboard() }.disabled(!model.canImport)
            }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("Add")
        .accessibilityIdentifier("explorer.add")
    }
}

struct ViewOptionsMenu: View {
    @EnvironmentObject private var model: AppModel
    @State private var editingOrder = false
    /// Tile sizes move in 20-point steps between 100 and 320.
    static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 180 }
        return min(320, max(100, (value / 20).rounded() * 20))
    }
    var body: some View {
        Menu {
            Picker("Layout", selection: $model.layout) {
                ForEach(ExplorerLayout.allCases, id: \.self) { layout in Label(layout.title, systemImage: layout.symbol).tag(layout) }
            }
            .pickerStyle(.inline)
            if model.layout == .grid {
                ControlGroup {
                    Button("Smaller", systemImage: "minus.magnifyingglass") { model.tileSize = Self.clamp(model.tileSize - 20) }.disabled(model.tileSize <= 100)
                    Button("Larger", systemImage: "plus.magnifyingglass") { model.tileSize = Self.clamp(model.tileSize + 20) }.disabled(model.tileSize >= 320)
                }
            }
            Section("Sort By") {
                Picker("Sort By", selection: $model.sort) {
                    // Manual (drag to arrange) belongs to folders; collections use import order instead.
                    ForEach(SortKey.allCases.filter { $0 != .manual || model.browsingFolder }, id: \.self) { key in
                        Label(key.rawValue, systemImage: key.symbol).tag(key)
                    }
                }
                .pickerStyle(.inline)
                if model.sort != .manual {
                    Picker("Order", selection: $model.ascending) {
                        Label(model.sort.ascendingTitle, systemImage: "arrow.up").tag(true)
                        Label(model.sort.descendingTitle, systemImage: "arrow.down").tag(false)
                    }
                    .pickerStyle(.inline)
                }
            }
            Section("Sections") {
                Toggle("Group by Kind", systemImage: "square.grid.3x1.below.line.grid.1x2", isOn: $model.groupByKind)
                Button("Kind Order…", systemImage: "arrow.up.arrow.down") { editingOrder = true }
                if !model.collapsedSections.isEmpty {
                    Button("Unfold All Sections", systemImage: "chevron.down.2") { model.collapsedSections = [] }
                }
            }
            Section {
                Toggle("Show File Extensions", isOn: $model.showExtensions)
                Toggle("Names on Photos & Videos", isOn: Binding(get: { !model.hideNames }, set: { model.hideNames = !$0 }))
                Toggle("Large Video Tiles", isOn: $model.largeVideoTiles)
                Toggle("Animated Thumbnails", isOn: $model.liveThumbnails)
                if model.liveThumbnails {
                    Picker("Frames", selection: $model.previewFrames) {
                        ForEach(PreviewPlan.frameChoices, id: \.self) { Text("\($0) frames").tag($0) }
                    }
                    .pickerStyle(.menu)
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
        }
        .accessibilityLabel("View options")
        .accessibilityIdentifier("explorer.view")
        .sheet(isPresented: $editingOrder) {
            NavigationStack {
                KindOrderEditor().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { editingOrder = false } } }
            }
        }
    }
}

/// The bottom bar while selecting.
private struct SelectionActions: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let items = model.selectedEntries
        let none = items.isEmpty
        if model.destination == .trash {
            Button("Restore") { model.restore(items) }.disabled(none)
            Spacer()
            Text(AppModel.count(items.count, "item") + " selected").font(.subheadline.monospacedDigit())
            Spacer()
            Button("Delete", role: .destructive) { model.confirmation = .deletePermanently(items) }.disabled(none)
        } else {
            let movable = !items.contains(where: \.anchor)
            Button { model.share(items) } label: { Label("Share", systemImage: "square.and.arrow.up") }.disabled(none)
            Button { model.copyToClipboard(items, cut: false) } label: { Label("Copy", systemImage: "doc.on.doc") }.disabled(none)
            Button { model.copyToClipboard(items, cut: true) } label: { Label("Cut", systemImage: "scissors") }.disabled(none || !movable)
            Spacer()
            Text(AppModel.count(items.count, "item") + " selected").font(.subheadline.monospacedDigit())
            Spacer()
            Menu {
                Button("Get Info", systemImage: "info.circle") { model.sheet = .info(items) }
                if movable { Button("Move To…", systemImage: "folder") { model.sheet = .destination(DestinationRequest(items: items, mode: .move)) } }
                Button("Copy To…", systemImage: "doc.on.doc") { model.sheet = .destination(DestinationRequest(items: items, mode: .copy)) }
                Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicate(items) }
                if movable, items.count > 1 { Button("Rename \(items.count) Items…", systemImage: "character.cursor.ibeam") { model.sheet = .batchRename(items) } }
                Button("Compress", systemImage: "archivebox") { model.prompt = .compress(items) }
                if movable { Button("New Folder with Items", systemImage: "folder.badge.plus") { model.prompt = .folderWithSelection(items) } }
                Divider()
                Button("Export to Files…", systemImage: "folder.badge.plus") { model.exportToFiles(items) }
                if items.contains(where: \.photosCompatible) { Button("Save to Photos", systemImage: "photo.badge.arrow.down") { model.saveToPhotos(items) } }
                if model.inVault { Button("Export Decrypted Copy to Downloads", systemImage: "lock.open") { model.confirmation = .exportDecrypted(items) } }
            } label: { Label("More", systemImage: "ellipsis.circle") }.disabled(none)
            Button(role: .destructive) { model.delete(items) } label: { Label("Delete", systemImage: "trash") }.disabled(none || !movable)
        }
    }
}
