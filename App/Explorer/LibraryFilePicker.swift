import SwiftUI
import FileManagerCore

/// Shared in-app library selector. Browsing is separate from selection: a folder
/// always opens normally, with a distinct control to select the folder itself.
/// No media bytes are copied; requested selection contains existing entries.
struct LibraryFilePicker: View {
    struct Mode: Sendable {
        var allowsMultiple: Bool
        var folders: Bool
        var files: Bool = true
        var kinds: Set<FileKind>? = nil
        static let multiple = Mode(allowsMultiple: true, folders: true)
        static let single = Mode(allowsMultiple: false, folders: true)
        static let visual = Mode(allowsMultiple: false, folders: false, kinds: [.image, .video])
        static let foldersOnly = Mode(allowsMultiple: false, folders: true, files: false)
        static let filesOnly = Mode(allowsMultiple: true, folders: false)
        func allows(_ entry: ExplorerEntry) -> Bool {
            entry.folder ? folders : files && (kinds?.contains(entry.kind) ?? true)
        }
    }
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String
    let mode: Mode
    var identifierPrefix = "library"
    var privateLibrary: Bool? = nil
    var dismissOnSelection = true
    var canSelect: ((ExplorerEntry) -> Bool)? = nil
    var chooseCurrentFolder: ((ExplorerEntry?) -> Void)? = nil
    let chosen: ([ExplorerEntry]) -> Void

    @State private var folders: [ExplorerEntry] = []
    @State private var raw: [ExplorerEntry] = []
    @State private var items: [ExplorerEntry] = []
    @State private var selected: [ExplorerEntry] = []
    @State private var selectedIDs: Set<String> = []
    @State private var search = ""
    @State private var everywhere = false
    @State private var layout = ExplorerLayout.grid
    @State private var sort = SortKey.name
    @State private var ascending = true
    @State private var loading = false
    @State private var error: String?
    @State private var loadedKey: LoadKey?
    @State private var dataRevision = UUID()
    @State private var arrangedKey: ArrangeKey?
    @State private var session: UUID?
    @State private var loadGeneration = UUID()
    @State private var navigationGeneration = UUID()
    private struct LoadKey: Equatable, Sendable {
        let folder: String?
        let globalQuery: String
        let session: UUID
    }
    private struct ArrangeKey: Equatable, Sendable {
        let revision: UUID
        let query: String
        let sort: SortKey
        let ascending: Bool
    }
    private var isPrivate: Bool { privateLibrary ?? model.inVault }
    private var cleanQuery: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var loadKey: LoadKey {
        LoadKey(folder: folders.last?.id, globalQuery: everywhere ? cleanQuery : "", session: model.presentationID)
    }
    private var arrangeKey: ArrangeKey {
        ArrangeKey(revision: dataRevision, query: everywhere ? "" : cleanQuery, sort: sort, ascending: ascending)
    }
    private var waiting: Bool { loading || loadedKey != loadKey || arrangedKey != arrangeKey }
    private var sorts: [SortKey] { [.name, .date, .created, .imported, .size, .kind] }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                breadcrumbBar
                Divider()
                listing
                if mode.allowsMultiple, !selected.isEmpty {
                    HStack {
                        Label("\(selected.count) selected", systemImage: "checkmark.circle.fill")
                            .contentTransition(.numericText()).font(.subheadline.weight(.medium))
                        Spacer()
                        Button("Clear") { selected = []; selectedIDs = [] }
                    }.padding(Design.Space.m).background(.bar)
                }
            }
            .background(Design.canvas)
            .navigationTitle(folders.last?.name ?? title).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Find files")
            .searchScopes($everywhere) {
                Text("This Folder").tag(false)
                Text("Everywhere").tag(true)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu("View", systemImage: layout.symbol) {
                        Picker("Layout", selection: $layout) {
                            Label("Grid", systemImage: "square.grid.2x2").tag(ExplorerLayout.grid)
                            Label("List", systemImage: "list.bullet").tag(ExplorerLayout.list)
                        }
                        Picker("Sort by", selection: $sort) {
                            ForEach(sorts, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Toggle("Ascending", isOn: $ascending)
                        if mode.allowsMultiple {
                            Button("Select All Shown", systemImage: "checkmark.circle") {
                                for entry in items where selectable(entry) && selectedIDs.insert(entry.id).inserted {
                                    selected.append(entry)
                                }
                            }
                        }
                    }.accessibilityIdentifier(identifierPrefix + ".files.layout")
                }
                if let chooseCurrentFolder {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Choose Here") {
                            guard session == model.presentationID else { return }
                            chooseCurrentFolder(folders.last); dismiss()
                        }
                        .disabled(folders.last.map { !selectable($0) } ?? false)
                    }
                } else if mode.allowsMultiple {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add \(selected.count)") { finish(selected) }.disabled(selected.isEmpty)
                            .accessibilityIdentifier(identifierPrefix + ".files.confirm")
                    }
                }
            }
            .task(id: loadKey) { await load(loadKey) }
            .task(id: arrangeKey) { await arrange(arrangeKey) }
            .onAppear { if session == nil { session = model.presentationID } }
            .onChange(of: model.presentationID) { _, value in
                if value != session { selected = []; selectedIDs = []; raw = []; items = []; dismiss() }
            }
            .sensoryFeedback(.selection, trigger: selectedIDs.count)
            .motion(Design.Motion.quick, value: layout)
        }
        .presentationSizing(.page)
    }

    private var breadcrumbBar: some View {
        HStack(spacing: Design.Space.s) {
            if !folders.isEmpty {
                Button { jump(to: folders.count - 2) } label: {
                    Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                }.accessibilityLabel("Parent folder")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button(isPrivate ? "Private" : "Public") { jump(to: -1) }
                        .fontWeight(.semibold).buttonStyle(.plain)
                    ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                        Button(folder.name) { jump(to: index) }.buttonStyle(.plain).lineLimit(1)
                    }
                }.font(.subheadline).padding(.horizontal, Design.Space.s)
            }.defaultScrollAnchor(.trailing)
            Spacer(minLength: 4)
            if waiting { ProgressView().controlSize(.small) }
        }.padding(.horizontal, Design.Space.m).frame(minHeight: 46).background(.bar)
    }

    @ViewBuilder private var listing: some View {
        if let error {
            ContentUnavailableView(label: { Label("Cannot load files", systemImage: "exclamationmark.triangle") },
                description: { Text(error) },
                actions: { Button("Retry") { Task { await load(loadKey) } } })
        } else if waiting && items.isEmpty {
            ProgressView("Loading files").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            ContentUnavailableView("No files", systemImage: "folder", description: Text(cleanQuery.isEmpty ? "This folder is empty." : "No matching files."))
        } else if layout == .grid {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 220), spacing: Design.Space.s)], spacing: Design.Space.s) {
                    ForEach(items) { entry in gridCell(entry) }
                }.padding(Design.Space.m)
            }
        } else {
            List(items) { entry in listCell(entry) }.listStyle(.plain)
        }
    }
    private func jump(to index: Int) {
        navigationGeneration = UUID()
        folders = index < 0 ? [] : Array(folders.prefix(index + 1))
        search = ""
    }
    private func enter(_ entry: ExplorerEntry) {
        guard entry.folder, session == model.presentationID else { return }
        navigationGeneration = UUID()
        let navigation = navigationGeneration
        if everywhere && !cleanQuery.isEmpty {
            // A search result may be several levels deep. Rebuild its actual
            // ancestor chain instead of showing a misleading breadcrumb.
            let current = model.presentationID
            Task {
                do {
                    let chain: [ExplorerEntry]
                    if let id = entry.vaultID {
                        chain = try await model.vault.ancestors(of: id).map(AppModel.entry) + [entry]
                    } else if let path = entry.publicPath { chain = AppModel.publicChain(path) }
                    else { return }
                    guard current == model.presentationID, navigation == navigationGeneration else { return }
                    folders = chain; search = ""; everywhere = false
                } catch { if navigation == navigationGeneration { self.error = FileJob.message(error) } }
            }
        } else { folders.append(entry); search = "" }
    }
    private func pickerState(_ entry: ExplorerEntry, grid: Bool) -> ExplorerCellState {
        ExplorerCellState(entry: entry, style: TileStyle(tileSize: grid ? 160 : 56, obscured: model.obscured,
            session: model.presentationID, selecting: !entry.folder && mode.allowsMultiple, pictureSide: grid ? 0 : 44,
            allowLiveThumbnails: false), selected: selectedIDs.contains(entry.id), highlighted: false, cut: false)
    }
    private func gridCell(_ entry: ExplorerEntry) -> some View {
        let marked = selectedIDs.contains(entry.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button { if entry.folder { enter(entry) } else { choose(entry) } } label: {
                ExplorerGridCell(state: pickerState(entry, grid: true), model: model)
            }.buttonStyle(.pressCard).accessibilityLabel(entry.name)
                .accessibilityIdentifier(identifierPrefix + ".file." + entry.name)
                .accessibilityAddTraits(marked ? .isSelected : [])
            if entry.folder && mode.folders {
                Button { choose(entry) } label: {
                    Label(marked ? "Selected" : "Select Folder", systemImage: marked ? "checkmark.circle.fill" : "plus.circle")
                        .font(.caption.weight(.semibold)).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.small)
                    .disabled(!selectable(entry))
                    .accessibilityLabel("Select folder " + entry.name)
            }
            if everywhere, !cleanQuery.isEmpty, let location = entry.location {
                Text(location.isEmpty ? "Library" : location).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }.motion(Design.Motion.quick, value: marked)
    }
    private func listCell(_ entry: ExplorerEntry) -> some View {
        HStack(spacing: 12) {
            Button { if entry.folder { enter(entry) } else { choose(entry) } } label: {
                ExplorerListRow(state: pickerState(entry, grid: false), model: model)
            }.buttonStyle(.plain).accessibilityIdentifier(identifierPrefix + ".file." + entry.name)
            if entry.folder && mode.folders {
                Button { choose(entry) } label: { Image(systemName: selectedIDs.contains(entry.id) ? "checkmark.circle.fill" : "plus.circle") }
                    .buttonStyle(.borderless).disabled(!selectable(entry)).accessibilityLabel("Select folder " + entry.name)
            }
        }
    }
    private func selectable(_ entry: ExplorerEntry) -> Bool { mode.allows(entry) && (canSelect?(entry) ?? true) }
    private func choose(_ entry: ExplorerEntry) {
        guard session == model.presentationID, !entry.inTrash, selectable(entry),
              (entry.vaultID != nil) == isPrivate else { return }
        if mode.allowsMultiple {
            if selectedIDs.insert(entry.id).inserted { selected.append(entry) }
            else { selectedIDs.remove(entry.id); selected.removeAll { $0.id == entry.id } }
        } else { finish([entry]) }
    }
    private func finish(_ values: [ExplorerEntry]) {
        guard session == model.presentationID, !values.isEmpty else { dismiss(); return }
        chosen(values); if dismissOnSelection { dismiss() }
    }
    private func load(_ token: LoadKey) async {
        loadGeneration = UUID()
        let generation = loadGeneration
        loading = true; error = nil; items = []; raw = []; loadedKey = nil
        defer { if token == loadKey && generation == loadGeneration { loading = false } }
        do {
            let global = token.globalQuery
            if !global.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
            var values: [ExplorerEntry]
            if isPrivate {
                guard model.inVault else { throw FMError.locked }
                let files = global.isEmpty ? try await model.vault.list(parent: folders.last?.vaultID) : try await model.vault.search(global)
                values = files.map(AppModel.entry)
                if !global.isEmpty {
                    let locations = try await model.vault.locations(for: files.map(\.id))
                    for i in values.indices { if let id = values[i].vaultID { values[i].location = locations[id] } }
                }
            } else {
                let path = folders.last?.publicPath ?? ""
                let files = global.isEmpty ? try await model.publicStore.list(path) : try await model.publicStore.search(global, in: "")
                values = files.map(AppModel.entry)
                if !global.isEmpty {
                    for i in values.indices { if let path = values[i].publicPath { values[i].location = PublicStore.parent(of: path) } }
                }
            }
            guard !Task.isCancelled, token == loadKey, generation == loadGeneration else { return }
            raw = values; loadedKey = token; dataRevision = UUID()
        } catch { if !Task.isCancelled, token == loadKey, generation == loadGeneration { self.error = FileJob.message(error) } }
    }
    private func arrange(_ token: ArrangeKey) async {
        guard loadedKey == loadKey else { return }
        let values = raw, mode = mode
        do {
            let sorted = try await BackgroundWork.run {
                let eligible = values.filter { !$0.inTrash && ($0.vaultID != nil || $0.publicPath?.isEmpty == false) &&
                    ($0.folder || mode.allows($0)) }
                return try ExplorerArrangement.arrange(eligible, query: ItemQuery(text: token.query),
                    options: .init(sort: token.sort, ascending: token.ascending), checkpoint: { try Task.checkCancellation() }).items
            }
            guard !Task.isCancelled, token == arrangeKey, loadedKey == loadKey else { return }
            items = sorted; arrangedKey = token
        } catch { if !Task.isCancelled, token == arrangeKey { self.error = FileJob.message(error) } }
    }
}
