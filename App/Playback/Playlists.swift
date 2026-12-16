import SwiftUI
import FileManagerCore

extension AppModel {
    func loadPlaylists() async {
        let token = playlistGeneration, privateMode = inVault
        loadingPlaylists = true
        defer { if token == playlistGeneration { loadingPlaylists = false } }
        do {
            let lists: [MediaPlaylist]
            if privateMode { lists = try await vault.playlists() }
            else { lists = try await publicPlaylists.load() }
            guard token == playlistGeneration, privateMode == inVault else { return }; playlists = lists; playlistLoadFailed = false
        } catch { if token == playlistGeneration, privateMode == inVault { playlistLoadFailed = true; notice = "Playlists could not be read: " + error.localizedDescription } }
    }
    func savePlaylists(_ next: [MediaPlaylist]) {
        guard !playlistLoadFailed else { notice = "The existing playlist data could not be verified. Back it up before restoring it; this app will not overwrite it with an empty collection."; return }
        guard !loadingPlaylists else { return }; playlistGeneration = UUID()
        let token = playlistGeneration, privateMode = inVault, previous = playlistSave, epoch = self.epoch
        playlistSave = Task {
            await previous?.value
            do {
                try MediaPlaylist.validate(next, privateMode: privateMode)
                if privateMode { try await self.vault.savePlaylists(next) }
                else { try await self.publicPlaylists.save(next) }
                guard token == self.playlistGeneration, privateMode == self.inVault else { return }; self.playlists = next
                if let active = next.first(where: { $0.id == self.activePlaylistID }), let playback = self.mediaWorkspace?.selected?.playback {
                    playback.repeatMode = active.mode == .repeatOne ? .one : (active.mode == .once ? .off : .all)
                    playback.shuffle = active.mode == .shuffle
                }
                if let active = next.first(where: { $0.id == self.activePlaylistID }) {
                    let queue = try await self.playlistEntries(active)
                    if token == self.playlistGeneration { self.playbackQueue = queue }
                } else if self.activePlaylistID != nil { self.activePlaylistID = nil; self.playbackQueue = [] }
            } catch is CancellationError {} catch { if epoch == self.epoch { self.notice = FileJob.message(error) } }
        }
    }
    func createPlaylist(_ name: String, adding entry: ExplorerEntry? = nil, rules: SmartRules? = nil) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        var list = MediaPlaylist(name: value, rules: rules)
        if let entry, rules == nil { list.entries = [PlaylistReference(path: entry.publicPath, item: entry.vaultID)] }
        if rules != nil { list.mode = .repeatAll }
        savePlaylists(playlists + [list])
    }
    func addToPlaylist(_ entry: ExplorerEntry, id: UUID) {
        guard entry.kind.media, (entry.vaultID != nil) == inVault, let index = playlists.firstIndex(where: { $0.id == id }), !playlists[index].smart else { return }
        let reference = PlaylistReference(path: entry.publicPath, item: entry.vaultID)
        var next = playlists
        if !next[index].entries.contains(reference) { next[index].entries.append(reference); savePlaylists(next) }
    }

    /// Every media file of the open library, with what smart rules look at.
    func mediaLibrary() async throws -> [(entry: ExplorerEntry, candidate: SmartCandidate)] {
        if inVault {
            let files = try await vault.allFiles().filter { $0.kind.media }
            let folders = try await vault.folders()
            return try await BackgroundWork.run {
                let parents = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parent) })
                return files.map { item in
                    var chain: [String] = [], cursor = item.parent, depth = 0
                    while let id = cursor, depth < 128 { chain.append(id.uuidString); cursor = parents[id] ?? nil; depth += 1 }
                    return (Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain.reversed(), modified: item.modified, size: item.size))
                }
            }
        }
        let files = try await publicStore.allFiles().filter { $0.kind.media }
        return try await BackgroundWork.run {
            files.map { item in
                var chain: [String] = []
                for part in item.path.split(separator: "/").dropLast() { chain.append(chain.last.map { $0 + "/" + part } ?? String(part)) }
                return (Self.entry(item), SmartCandidate(name: item.name, kind: item.kind.rawValue, ancestors: chain, modified: item.modified, size: item.size))
            }
        }
    }

    func playlistEntries(_ list: MediaPlaylist) async throws -> [ExplorerEntry] {
        let library = try await mediaLibrary()
        if let rules = list.rules {
            let candidates = library.map(\.candidate), entropy = UInt64.random(in: .min ... .max)
            let indices = try await BackgroundWork.run { SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: entropy) }
            return indices.map { library[$0].entry }
        }
        let byID = Dictionary(library.map { ($0.entry.vaultID?.uuidString ?? $0.entry.publicPath ?? $0.entry.id, $0.entry) }, uniquingKeysWith: { first, _ in first })
        return list.entries.compactMap { byID[$0.item?.uuidString ?? $0.path ?? ""] }
    }
    func playPlaylist(_ id: UUID) {
        guard let list = playlists.first(where: { $0.id == id }) else { return }
        let token = playlistGeneration
        attempt {
            let entries = try await self.playlistEntries(list)
            guard token == self.playlistGeneration else { throw FMError.locked }
            guard !entries.isEmpty else { throw FMError.unsupported(list.smart ? "No media matches this smart playlist's rules yet." : "This playlist has no available media. Add files or restore any missing originals.") }
            try await self.play(entries, playlist: id, mode: list.mode)
        }
    }
    /// Plays a queue (a playlist, an album) from its first item, or a random one when shuffling.
    func play(_ entries: [ExplorerEntry], playlist: UUID?, mode: PlaylistMode) async throws {
        let initial = mode == .shuffle ? Int.random(in: entries.indices) : 0
        let token = epoch
        let file = try await open(entries[initial])
        guard token == epoch else { if let reader = file.reader { await vault.release(reader) }; throw FMError.locked }
        if opened != nil { closePreview() }
        playbackQueue = entries; activePlaylistID = playlist
        var state = PreviewWorkspace(); state.repeatMode = mode == .repeatOne ? .one : (mode == .repeatAll || mode == .shuffle ? .all : .off); state.shuffle = mode == .shuffle
        playlistLibrary = false; presentPreview(file, state: state)
    }
}

struct PlaylistToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var identifier = "playlists.open"
    var body: some View {
        Button { model.playlistLibrary = true } label: { Image(systemName: "music.note.list") }
            .accessibilityLabel("Playlists").accessibilityIdentifier(identifier)
    }
}

struct PlaylistLibraryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var query = ""
    @State private var smart = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(model.inVault ? "Private playlists" : "Your playlists", systemImage: model.inVault ? "lock.shield" : "music.note.list")
                    Text("Mix photos, GIFs, videos and audio. Playlists reference your originals and do not duplicate them.").font(.caption).foregroundStyle(.secondary)
                    NavigationLink { MusicLibraryView() } label: { Label("Albums & Artists", systemImage: "square.stack") }
                        .accessibilityIdentifier("playlists.music")
                }
                if model.loadingPlaylists { ProgressView("Loading playlists…") }
                Section("New playlist") {
                    TextField("Playlist name", text: $name).accessibilityIdentifier("playlists.name")
                    Button("Create playlist", systemImage: "plus") {
                        model.createPlaylist(name)
                        name = ""
                    }
                    .accessibilityIdentifier("playlists.create")
                    .disabled(model.loadingPlaylists || model.playlistLoadFailed || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("New smart playlist…", systemImage: "sparkles.rectangle.stack") { smart = true }
                        .disabled(model.loadingPlaylists || model.playlistLoadFailed)
                }
                ForEach(model.playlists.filter { query.isEmpty || $0.name.localizedStandardContains(query) }) { list in
                    NavigationLink { PlaylistDetailView(id: list.id) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: list.smart ? "sparkles.rectangle.stack" : list.mode.symbol).font(.title2).foregroundStyle(.indigo).frame(width: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(list.name).font(.headline)
                                Text(list.smart ? "Smart · \(list.mode.title)" : "\(list.entries.count) items · \(list.mode.title)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }.padding(.vertical, 6)
                    }.contextMenu {
                        Button("Play", systemImage: "play.fill") { model.playPlaylist(list.id) }
                        Button("Delete playlist", systemImage: "trash", role: .destructive) { model.savePlaylists(model.playlists.filter { $0.id != list.id }) }
                    }
                }
                if model.playlists.isEmpty { ContentUnavailableView("Start a collection", systemImage: "music.note.list", description: Text("Create a playlist, then use Add to playlist on any media item. Smart playlists fill themselves from rules.")) }
            }.navigationTitle("Playlists").searchable(text: $query, prompt: "Find a playlist")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
                .alert("Playlists", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) { Button("OK") { model.notice = nil } } message: { Text(model.notice ?? "") }
                .sheet(isPresented: $smart) { SmartRulesEditor(title: "New smart playlist", name: "", rules: SmartRules()) { name, rules in model.createPlaylist(name, rules: rules) } }
        }
    }
}

struct PlaylistDetailView: View {
    @EnvironmentObject private var model: AppModel
    let id: UUID
    @State private var resolved: [PlaylistReference: ExplorerEntry] = [:]
    @State private var matches: [ExplorerEntry] = []
    @State private var loading = false
    @State private var adding = false
    @State private var choosingMusic = false
    @State private var editingRules = false
    @State private var name = ""
    @State private var renaming = false
    private var list: MediaPlaylist? { model.playlists.first { $0.id == id } }
    private func change(_ edit: (inout MediaPlaylist) -> Void) {
        guard let index = model.playlists.firstIndex(where: { $0.id == id }) else { return }
        var next = model.playlists; edit(&next[index]); model.savePlaylists(next)
    }
    var body: some View {
        List {
            if let list {
                Section {
                    Button("Play playlist", systemImage: "play.fill") { model.playPlaylist(id) }.disabled((list.smart ? matches.isEmpty : resolved.isEmpty))
                    Picker("Playback", selection: Binding(get: { list.mode }, set: { mode in change { $0.mode = mode } })) { ForEach(PlaylistMode.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }.accessibilityIdentifier("playlist.mode")
                    if list.smart { Button("Edit rules", systemImage: "slider.horizontal.3") { editingRules = true } }
                    else { Button("Add media", systemImage: "plus") { adding = true } }
                    Button("Rename playlist", systemImage: "pencil") { name = list.name; renaming = true }
                }
                Section("Slideshow") {
                    Picker("Photo duration", selection: Binding(get: { list.slides }, set: { seconds in change { $0.slides = seconds } })) { ForEach([2.0, 4, 6, 10, 15, 30, 60], id: \.self) { Text("\(Int($0)) seconds").tag($0) } }
                    Picker("Transition", selection: Binding(get: { list.transition ?? .plain }, set: { value in change { $0.transition = value == .plain ? nil : value } })) {
                        ForEach(SlideshowTransition.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Button { choosingMusic = true } label: {
                        LabeledContent("Background music") { Text(list.music.map { reference in reference.path.map { ($0 as NSString).lastPathComponent } ?? "Private audio" } ?? "None") }
                    }
                    if list.music != nil { Button("Remove music", role: .destructive) { change { $0.music = nil } } }
                }
                if list.smart {
                    Section("Matching now · \(matches.count)") {
                        ForEach(matches.prefix(500)) { item in Label(item.name, systemImage: item.kind.symbol) }
                        if matches.isEmpty && !loading { Text("Nothing matches these rules yet. They are checked again every time you play.").foregroundStyle(.secondary) }
                    }
                } else {
                    Section("Media · \(list.entries.count)") {
                        ForEach(Array(list.entries.enumerated()), id: \.element) { index, reference in
                            let item = resolved[reference]
                            Label(item?.name ?? "Missing original", systemImage: item?.kind.symbol ?? "exclamationmark.triangle").foregroundStyle(item == nil ? Color.secondary : Color.primary)
                                .accessibilityIdentifier("playlist.item." + (item?.name ?? "missing-\(index)"))
                                .swipeActions { Button("Remove", role: .destructive) { change { $0.entries.remove(at: index) } } }
                        }.onMove { indices, destination in change { $0.entries.move(fromOffsets: indices, toOffset: destination) } }
                    }
                }
            }
            if loading { ProgressView() }
        }.navigationTitle(list?.name ?? "Playlist").toolbar { if list?.smart == false { EditButton() } }
            .task(id: refreshKey) {
                guard let list else { return }
                loading = true; defer { loading = false }
                do {
                    let entries = try await model.playlistEntries(list)
                    if list.smart { matches = entries }
                    else { resolved = Dictionary(entries.map { (PlaylistReference(path: $0.publicPath, item: $0.vaultID), $0) }, uniquingKeysWith: { first, _ in first }) }
                } catch { model.notice = error.localizedDescription }
            }
            .alert("Rename playlist", isPresented: $renaming) { TextField("Name", text: $name); Button("Save") { change { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) } }; Button("Cancel", role: .cancel) {} }
            .sheet(isPresented: $adding) { PlaylistMediaPicker(id: id, audioOnly: false) { _ in } }
            .sheet(isPresented: $choosingMusic) { PlaylistMediaPicker(id: id, audioOnly: true) { entry in change { $0.music = PlaylistReference(path: entry.publicPath, item: entry.vaultID) } } }
            .sheet(isPresented: $editingRules) {
                if let list, let rules = list.rules {
                    SmartRulesEditor(title: "Edit rules", name: list.name, rules: rules) { name, rules in change { $0.name = name; $0.rules = rules } }
                }
            }
    }
    private var refreshKey: String {
        guard let list else { return "" }
        let rules = (try? JSONEncoder().encode(list.rules)).map { $0.base64EncodedString() } ?? ""
        return "\(list.entries.count):\(list.entries.hashValue):\(rules)"
    }
}

/// Rules of a smart playlist: kinds, folder, name, age, order and size.
struct SmartRulesEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State var name: String
    @State var rules: SmartRules
    let save: (String, SmartRules) -> Void
    @State private var folders: [(key: String, title: String)] = []
    @State private var preview: Int?
    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Playlist name", text: $name).accessibilityIdentifier("smart.name") }
                Section("Include") {
                    ForEach(["video", "audio", "image"], id: \.self) { kind in
                        Toggle(isOn: Binding(get: { rules.kinds.isEmpty || rules.kinds.contains(kind) }, set: { on in
                            var set = Set(rules.kinds.isEmpty ? ["video", "audio", "image"] : rules.kinds)
                            if on { set.insert(kind) } else { set.remove(kind) }
                            rules.kinds = set.count == 3 ? [] : set.sorted()
                        })) { Label(kind == "video" ? "Videos" : (kind == "audio" ? "Audio" : "Photos and GIFs"), systemImage: FileKind(rawValue: kind)?.symbol ?? "doc") }
                    }
                }
                Section("Where") {
                    Picker("Folder", selection: Binding(get: { rules.folder ?? "" }, set: { rules.folder = $0.isEmpty ? nil : $0 })) {
                        Text("Whole library").tag("")
                        ForEach(folders, id: \.key) { Text($0.title).tag($0.key) }
                    }
                    if rules.folder != nil { Toggle("Include subfolders", isOn: $rules.includeSubfolders) }
                    TextField("Name contains", text: $rules.nameContains)
                }
                Section("Order and size") {
                    Picker("Modified", selection: $rules.modifiedWithinDays) {
                        Text("Any time").tag(Int?.none); Text("Last 7 days").tag(Int?.some(7)); Text("Last 30 days").tag(Int?.some(30))
                        Text("Last 90 days").tag(Int?.some(90)); Text("Last year").tag(Int?.some(365))
                    }
                    Picker("Order", selection: $rules.sort) { ForEach(SmartRules.Sort.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Picker("Limit", selection: $rules.limit) {
                        Text("No limit").tag(Int?.none); ForEach([25, 50, 100, 250, 500], id: \.self) { Text("\($0) items").tag(Int?.some($0)) }
                    }
                }
                if let preview { Section { Label("\(preview) items match now", systemImage: "sparkles") } }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(name.trimmingCharacters(in: .whitespacesAndNewlines), rules); dismiss() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (try? rules.validate()) == nil)
                }
            }
            .task {
                guard let library = try? await model.mediaLibrary() else { return }
                var seen: [String: String] = [:]
                if model.inVault {
                    let all = (try? await model.vault.folders()) ?? []
                    for folder in all { seen[folder.id.uuidString] = folder.name }
                } else {
                    for item in library { for key in item.candidate.ancestors { seen[key] = key } }
                }
                folders = seen.map { ($0.key, $0.value) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            .task(id: (try? JSONEncoder().encode(rules))?.base64EncodedString() ?? "") {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let library = try? await model.mediaLibrary() else { return }
                let candidates = library.map(\.candidate), rules = self.rules
                preview = try? await BackgroundWork.run { SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: Date(), entropy: 0).count }
            }
        }
    }
}

struct PlaylistDestinationPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    @State private var creating = false
    @State private var name = ""
    @State private var query = ""
    var body: some View {
        NavigationStack {
            List {
                Section { Label(entry.name, systemImage: entry.kind.symbol) }
                ForEach(model.playlists.filter { !$0.smart && (query.isEmpty || $0.name.localizedStandardContains(query)) }) { list in
                    Button { model.addToPlaylist(entry, id: list.id); dismiss() } label: {
                        HStack { Text(list.name); Spacer(); if list.entries.contains(PlaylistReference(path: entry.publicPath, item: entry.vaultID)) { Image(systemName: "checkmark") } }
                    }.accessibilityLabel(list.name).accessibilityIdentifier("playlist.destination." + list.id.uuidString)
                        .accessibilityValue(list.entries.contains(PlaylistReference(path: entry.publicPath, item: entry.vaultID)) ? "Already added" : "")
                }
                Button("Create playlist and add", systemImage: "plus") { creating = true }
            }.navigationTitle("Add to playlist").searchable(text: $query, prompt: "Find a playlist").toolbar { Button("Cancel") { dismiss() } }
                .alert("New playlist", isPresented: $creating) { TextField("Name", text: $name); Button("Create & add") { model.createPlaylist(name, adding: entry); dismiss() }; Button("Cancel", role: .cancel) {} }
        }
    }
}

/// Adds media to a playlist, or (audio only) picks its slideshow music.
private struct PlaylistMediaPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    let audioOnly: Bool
    let chosen: (ExplorerEntry) -> Void
    @State private var items: [ExplorerEntry] = []
    @State private var query = ""
    var body: some View {
        NavigationStack {
            List(items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }) { item in
                Button {
                    if audioOnly { chosen(item); dismiss() } else { model.addToPlaylist(item, id: id) }
                } label: {
                    HStack { Label(item.name, systemImage: item.kind.symbol); Spacer(); if !audioOnly, model.playlists.first(where: { $0.id == id })?.entries.contains(PlaylistReference(path: item.publicPath, item: item.vaultID)) == true { Image(systemName: "checkmark") } }
                }
            }.searchable(text: $query).navigationTitle(audioOnly ? "Choose music" : "Add media").toolbar { Button("Done") { dismiss() } }
                .task {
                    do { items = try await model.mediaLibrary().map(\.entry).filter { !audioOnly || $0.kind == .audio } }
                    catch { model.notice = error.localizedDescription }
                }
        }
    }
}
