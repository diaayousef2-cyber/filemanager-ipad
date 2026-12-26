import SwiftUI
import FileManagerCore

/// Chooses files or folders of a library, for albums, covers, music and clips. A folder opens with a tap; the
/// button beside it chooses the folder itself. Nothing is copied: the chosen entries are the ones there are.
struct LibraryFilePicker: View {
    struct Mode: Sendable {
        var allowsMultiple: Bool
        var folders: Bool
        var files: Bool = true
        var kinds: Set<FileKind>? = nil
        static let multiple = Mode(allowsMultiple: true, folders: true)
        static let visual = Mode(allowsMultiple: false, folders: false, kinds: [.image, .video])
        static let foldersOnly = Mode(allowsMultiple: false, folders: true, files: false)
        func allows(_ entry: ExplorerEntry) -> Bool { entry.folder ? folders : files && (kinds?.contains(entry.kind) ?? true) }
        /// What a search in the whole library returns: only what can be chosen, before its limit.
        var searchKinds: Set<FileKind>? {
            if files && folders && kinds == nil { return nil }
            var result = files ? (kinds ?? Set(FileKind.allCases)) : []
            if folders { result.insert(.folder) } else { result.remove(.folder) }
            return result
        }
    }
    @EnvironmentObject private var model: AppModel
    private let title: String, mode: Mode, prefix: String, privateLibrary: Bool?
    private let dismissOnSelection: Bool
    private let canSelect: ((ExplorerEntry) -> Bool)?
    private let chooseCurrentFolder: ((ExplorerEntry?) -> Void)?
    private let chosen: ([ExplorerEntry]) -> Void
    @State private var listing: LibraryListing?

    init(title: String, mode: Mode, identifierPrefix: String = "library", privateLibrary: Bool? = nil, dismissOnSelection: Bool = true,
         canSelect: ((ExplorerEntry) -> Bool)? = nil, chooseCurrentFolder: ((ExplorerEntry?) -> Void)? = nil, chosen: @escaping ([ExplorerEntry]) -> Void) {
        self.title = title; self.mode = mode; prefix = identifierPrefix; self.privateLibrary = privateLibrary; self.dismissOnSelection = dismissOnSelection
        self.canSelect = canSelect; self.chooseCurrentFolder = chooseCurrentFolder; self.chosen = chosen
    }
    var body: some View {
        ZStack {
            if let listing {
                PickerPanel(listing: listing, title: title, mode: mode, prefix: prefix, dismissOnSelection: dismissOnSelection, canSelect: canSelect, chooseCurrentFolder: chooseCurrentFolder, chosen: chosen)
            } else { PanelSheet(title, size: .page, close: .cancel) { LoadingState() } }
        }
        .onAppear { if listing == nil { listing = LibraryListing(model: model, mode: mode, isPrivate: privateLibrary ?? model.inVault) } }
    }
}

private struct PickerPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Bindable var listing: LibraryListing
    let title: String, mode: LibraryFilePicker.Mode, prefix: String
    let dismissOnSelection: Bool
    let canSelect: ((ExplorerEntry) -> Bool)?
    let chooseCurrentFolder: ((ExplorerEntry?) -> Void)?
    let chosen: ([ExplorerEntry]) -> Void
    /// In the order they were chosen.
    @State private var selected: [ExplorerEntry] = []
    @State private var ids: Set<String> = []
    @AppStorage("pickerList") private var asList = false

    var body: some View {
        PanelSheet(listing.folders.last?.name ?? title, size: .page, close: .cancel, confirm: confirm) {
            VStack(spacing: 0) {
                PickerPath(listing: listing)
                rows.allowsHitTesting(listing.valid)
            }
            .pageBackground()
            .safeAreaInset(edge: .bottom) { bar }
            .searchable(text: $listing.query, prompt: listing.everywhere ? "Search everywhere" : "Search this folder")
            .searchScopes($listing.everywhere) { Text("This Folder").tag(false); Text("Everywhere").tag(true) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { view }
                DefaultToolbarItem(kind: .search, placement: .topBarLeading)
            }
        }
        .opacity(listing.valid ? 1 : 0)
        .onAppear { listing.start() }
        .onDisappear { listing.stop() }
        .onChange(of: model.showHiddenFiles) { _, shown in
            if !shown, !listing.isPrivate {
                selected.removeAll { $0.publicPath?.split(separator: "/").contains(where: { $0.hasPrefix(".") }) == true }
                ids = Set(selected.map(\.id))
            }
            listing.hiddenPreferenceChanged()
        }
        // Another library, or none: nothing of this one stays on screen.
        .onChange(of: listing.valid) { _, valid in if !valid { dismiss() } }
    }
    private var confirm: PanelAction? {
        if let chooseCurrentFolder {
            return PanelAction("Choose Here", enabled: listing.valid && !listing.loading && !listing.searching && listing.failure == nil && (listing.folders.last.map(selectable) ?? true), id: prefix + ".files.here") {
                guard listing.valid, !listing.loading, !listing.searching, listing.failure == nil, listing.folders.last.map(selectable) ?? true else { return }
                chooseCurrentFolder(listing.folders.last); dismiss()
            }
        }
        guard mode.allowsMultiple else { return nil }
        return PanelAction(selected.isEmpty ? "Add" : "Add " + Format.count(selected.count, "item"), enabled: !selected.isEmpty, id: prefix + ".files.confirm") { finish(selected) }
    }
    private var view: some View {
        Menu("View", systemImage: asList ? "list.bullet" : "square.grid.2x2") {
            Picker("Layout", selection: $asList) { Label("Icons", systemImage: "square.grid.2x2").tag(false); Label("List", systemImage: "list.bullet").tag(true) }
            Picker("Sort By", selection: $listing.sort) { ForEach([SortKey.name, .date, .created, .imported, .size, .kind], id: \.self) { Label($0.rawValue, systemImage: $0.symbol).tag($0) } }
            Toggle("Ascending", isOn: $listing.ascending)
            if mode.allowsMultiple { Button("Select All Shown", systemImage: "checkmark.circle", action: selectAll).disabled(listing.items.isEmpty) }
        }
        .accessibilityIdentifier(prefix + ".files.layout")
    }
    /// What was chosen so far, also in other folders.
    @ViewBuilder private var bar: some View {
        ZStack {
            if !selected.isEmpty, mode.allowsMultiple {
                FloatingBar(spacing: Design.Space.s) {
                    Text(Format.count(selected.count, "item") + " chosen").font(Design.Typography.readout).contentTransition(.numericText()).padding(.leading, Design.Space.m)
                    Button("Clear") { selected = []; ids = [] }.rowAction()
                }
                .padding(.bottom, Design.Space.m).arrives(y: 30, scale: 0.94, anchor: .bottom)
            }
        }
        .motion(value: selected.count)
    }

    // MARK: Rows

    @ViewBuilder private var rows: some View {
        if let failure = listing.failure { FailureState("Can’t Open This Folder", message: failure) { listing.retry() } }
        else if listing.items.isEmpty {
            if listing.loading { LoadingState() } else if !listing.trimmed.isEmpty { NoResults(query: listing.trimmed) }
            else { EmptyState(mode.files ? "Nothing to Choose Here" : "No Folders Here", symbol: "folder", message: mode.kinds == nil ? nil : "Only files that fit are shown.") }
        } else if asList {
            List { Group { ForEach(listing.items) { entry in listRow(entry) }; more }.listRowBackground(Color.clear) }.listStyle(.plain).scrollContentBackground(.hidden)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 210), spacing: Design.Space.s)], spacing: Design.Space.s) { ForEach(listing.items) { entry in tile(entry) } }
                    .padding(Design.Space.l)
                more
            }
        }
    }
    @ViewBuilder private var more: some View {
        if listing.truncated {
            Text("The first \(LibraryListing.limit.formatted()) matches. Type more to narrow them down.").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(Design.Space.m)
        }
    }
    private func state(_ entry: ExplorerEntry, tile: Bool) -> ExplorerCellState {
        ExplorerCellState(entry: entry, style: TileStyle(tileSize: tile ? 160 : 56, showsLocations: listing.searching, rootName: listing.rootName, obscured: model.obscured,
                                                         session: model.presentationID, selecting: mode.allowsMultiple && (!entry.folder || mode.folders), pictureSide: tile ? 0 : 44, allowLiveThumbnails: false),
                          selected: ids.contains(entry.id), highlighted: false, cut: false)
    }
    private func tile(_ entry: ExplorerEntry) -> some View {
        Button { tapped(entry) } label: { ExplorerGridCell(state: state(entry, tile: true), model: model) }
            .buttonStyle(.pressCard)
            .overlay(alignment: .topTrailing) { if entry.folder, mode.folders { chooser(entry, marked: true) } }
            .contextMenu { if selectable(entry) { Button(ids.contains(entry.id) ? "Don’t Choose" : "Choose", systemImage: "checkmark.circle") { choose(entry) } } }
            .accessibilityIdentifier(prefix + ".file." + entry.name)
    }
    private func listRow(_ entry: ExplorerEntry) -> some View {
        HStack(spacing: Design.Space.s) {
            Button { tapped(entry) } label: { ExplorerListRow(state: state(entry, tile: false), model: model).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityIdentifier(prefix + ".file." + entry.name)
            if entry.folder, mode.folders, !mode.allowsMultiple { chooser(entry, marked: false) }
        }
        .overlay(alignment: .leading) { if entry.folder, mode.folders, mode.allowsMultiple { chooser(entry, marked: true) } }
    }
    /// Chooses a folder itself; a tap on the folder opens it.
    /// Where the item draws its own circle (`marked`) this is only the place to tap: two circles never lie on each other.
    @ViewBuilder private func chooser(_ folder: ExplorerEntry, marked: Bool) -> some View {
        let chosen = ids.contains(folder.id), label = (chosen ? "Don’t Choose " : "Choose ") + folder.name
        if marked, mode.allowsMultiple {
            Button { choose(folder) } label: { Color.clear.frame(width: Design.Size.touch + 4, height: Design.Size.touch + 4).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel(label).disabled(!selectable(folder))
        } else {
            IconButton(label, symbol: "checkmark.circle", tint: Design.accent) { choose(folder) }.disabled(!selectable(folder))
        }
    }

    private func selectable(_ entry: ExplorerEntry) -> Bool { mode.allows(entry) && (canSelect?(entry) ?? true) }
    private func tapped(_ entry: ExplorerEntry) { if entry.folder { Design.Motion.run { listing.enter(entry) } } else { choose(entry) } }
    private func choose(_ entry: ExplorerEntry) {
        guard listing.valid, !entry.inTrash, selectable(entry), (entry.vaultID != nil) == listing.isPrivate else { return }
        guard mode.allowsMultiple else { finish([entry]); return }
        Haptics.select()
        if ids.insert(entry.id).inserted { selected.append(entry) } else { ids.remove(entry.id); selected.removeAll { $0.id == entry.id } }
    }
    private func selectAll() {
        guard listing.valid else { return }
        var known = ids
        let added = listing.items.filter { selectable($0) && known.insert($0.id).inserted }
        ids = known; selected += added
    }
    private func finish(_ entries: [ExplorerEntry]) {
        guard listing.valid, !entries.isEmpty else { return }
        chosen(entries)
        if dismissOnSelection { dismiss() }
    }
}

/// The folders from the top of the library to the open one; each goes back to itself.
private struct PickerPath: View {
    let listing: LibraryListing
    var body: some View {
        HStack(spacing: Design.Space.xs) {
            if !listing.folders.isEmpty { IconButton("Parent Folder", symbol: "chevron.backward") { listing.go(to: listing.folders.count - 2) } }
            ScrollView(.horizontal) {
                HStack(spacing: Design.Space.xs) {
                    step(listing.rootName, -1)
                    ForEach(Array(listing.folders.enumerated()), id: \.element.id) { index, folder in
                        Image(systemName: "chevron.forward").font(.caption2.weight(.bold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                        step(folder.name, index)
                    }
                }
                .padding(.horizontal, Design.Space.s)
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            // A short path begins at the leading edge; of a long one the end shows.
            .defaultScrollAnchor(.trailing, for: .initialOffset).defaultScrollAnchor(.trailing, for: .sizeChanges).defaultScrollAnchor(.leading, for: .alignment)
            if listing.loading, !listing.items.isEmpty { ProgressRing(size: 20) }
        }
        .padding(.horizontal, Design.Space.m).frame(minHeight: Design.Size.touch)
    }
    private func step(_ name: String, _ index: Int) -> some View {
        let here = index == listing.folders.count - 1
        return Button { listing.go(to: index) } label: { Text(name).font(.subheadline.weight(here ? .semibold : .regular)).foregroundStyle(here ? Color.primary : Color.secondary).lineLimit(1).frame(minHeight: Design.Size.touch).contentShape(Rectangle()) }
            .buttonStyle(.press).disabled(here)
    }
}
