import SwiftUI
import FileManagerCore

/// Move To…, Copy To… and Extract To…: a folder tree of the open library with search, recent
/// destinations and New Folder. A folder cannot go into itself or its own subfolders.
struct DestinationPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let request: DestinationRequest
    private let afterDismiss: ((@escaping @MainActor () -> Void) -> Void)?
    private let blockedIDs: Set<String>
    @StateObject private var tree: FolderTree
    @State private var mode: DestinationRequest.Mode
    @State private var selected: PickerFolder?
    @State private var query = ""
    @State private var results: [PickerFolder] = []
    /// The text `results` belong to.
    @State private var searched = ""
    @State private var naming = false
    @State private var newName = ""
    @State private var problem: String?
    @State private var browse: BrowseRealm?
    private struct BrowseRealm: Identifiable { let privateMode: Bool; var id: Bool { privateMode } }
    init(request: DestinationRequest, model: AppModel, afterDismiss: ((@escaping @MainActor () -> Void) -> Void)? = nil) {
        self.request = request; self.afterDismiss = afterDismiss
        let prefix = model.inVault ? FolderTree.publicPrefix : ""
        blockedIDs = request.mode == .extract ? [] : Set(request.items.lazy.filter(\.folder).compactMap { item in
            item.vaultID?.uuidString ?? item.publicPath.map { prefix + $0 }
        })
        _mode = State(initialValue: request.mode)
        _tree = StateObject(wrappedValue: FolderTree(model: model))
    }
    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }
    private struct SearchRequest: Equatable { let text: String; let hidden: Bool }

    var body: some View {
        PanelSheet(title, size: .standard, close: .cancel, confirm: PanelAction(confirmTitle, enabled: canConfirm, id: "destination.confirm", action: confirm)) {
            VStack(spacing: 0) {
                if request.mode == .move || request.mode == .copy, movable {
                    Picker("Action", selection: $mode) { Text("Move").tag(DestinationRequest.Mode.move); Text("Copy").tag(DestinationRequest.Mode.copy) }
                        .pickerStyle(.segmented).padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                }
                folders
            }
            .pageBackground()
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search folders")
            .safeAreaInset(edge: .bottom) { footer }
            .alert("New Folder", isPresented: $naming) {
                TextField("Folder name", text: $newName).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Create") { createFolder() }
            } message: { Text("It is made inside “" + name(of: selected) + "”.") }
            .message("New Folder", $problem)
        }
        .task { await tree.load("") }
        .onChange(of: model.showHiddenFiles) { _, _ in
            if let item = selected, !tree.isShown(item.id) { selected = nil }
            results = []; searched = ""
            Task { await tree.refreshPublicVisibility() }
        }
        .task(id: SearchRequest(text: trimmed, hidden: model.showHiddenFiles)) {
            let text = trimmed
            guard !text.isEmpty else { results = []; searched = ""; return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            let found = await tree.search(text)
            if !Task.isCancelled { results = found; searched = text }
        }
        .sheet(item: $browse) { realm in browser(realm.privateMode) }
        .onChange(of: model.fileInteractionSession) { _, _ in selected = nil; results = []; browse = nil; dismiss() }
    }

    // MARK: Folders

    private var folders: some View {
        CardList {
            if trimmed.isEmpty {
                let recent = model.recentDestinations.filter { $0.privateLibrary == model.inVault && tree.isShown($0.folder.id) }
                if !recent.isEmpty {
                    Section("Recent") { ForEach(recent) { place in FolderRow(place.folder, title: name(of: place.folder), symbol: symbol(place.folder), blocked: tree.isInside(place.folder.id, blockedIDs), chosen: isChosen(place.folder)) { choose(place.folder) } } }
                }
                Section("Folders") {
                    let outline = visibleRows
                    ForEach(outline.rows, id: \.folder.id) { item in branch(item) }
                    if outline.truncated { Text("Search or browse to reach the folders beyond these.").font(.footnote).foregroundStyle(.secondary) }
                }
            } else if searched != trimmed {
                Section { LoadingRow("Searching folders…") }
            } else if results.isEmpty {
                NoResults(query: trimmed).listRowBackground(Color.clear)
            } else {
                Section("Results") {
                    ForEach(results) { folder in
                        FolderRow(folder, title: name(of: folder), detail: folder.location.isEmpty ? model.rootName : folder.location, symbol: symbol(folder), blocked: tree.isInside(folder.id, blockedIDs), chosen: isChosen(folder)) { choose(folder) }
                    }
                }
            }
        }
        .motion(value: tree.expanded)
    }
    private func branch(_ item: DestinationOutline.Row) -> some View {
        let folder = item.folder, open = tree.expanded.contains(folder.id), leaf = tree.children[folder.id]?.isEmpty == true
        return FolderRow(folder, title: name(of: folder), symbol: symbol(folder), depth: item.depth, blocked: item.blocked, chosen: isChosen(folder),
                         loading: tree.loading.contains(folder.id), open: leaf ? nil : open) {
            choose(folder)
        } expand: {
            if open { tree.expanded.remove(folder.id) } else { tree.expanded.insert(folder.id); Task { await tree.load(folder.id) } }
        }
    }
    private func choose(_ folder: PickerFolder) { Haptics.select(); selected = folder }
    private func isChosen(_ folder: PickerFolder) -> Bool { selected?.id == folder.id && selected?.target == folder.target }
    private func name(of folder: PickerFolder?) -> String { folder.map { $0.id.isEmpty ? model.rootName : $0.name } ?? model.rootName }
    private func symbol(_ folder: PickerFolder) -> String {
        folder.id.isEmpty ? (model.inVault ? "lock.shield" : "house") : folder.id == FolderTree.publicPrefix ? "globe" : "folder.fill"
    }
    /// The expanded part of the tree, depth first.
    private var visibleRows: DestinationOutline.Result {
        let root = PickerFolder(id: "", name: model.rootName, target: tree.privateLibrary ? .vaultFolder(nil) : .publicFolder(""))
        return DestinationOutline.visible(roots: tree.privateLibrary ? [root, tree.publicRoot] : [root],
            expanded: tree.expanded, children: tree.children, blocked: blockedIDs)
    }

    private var footer: some View {
        FloatingBar(spacing: Design.Space.s) {
            Image(systemName: selected.map(symbol) ?? "folder").foregroundStyle(Design.color(FolderTone.resolved(own: selected?.tone, library: model.folderTone))).padding(.leading, Design.Space.m).accessibilityHidden(true)
            Text(selected == nil ? "Choose a folder" : name(of: selected)).font(.subheadline.weight(.medium)).lineLimit(1)
            if model.inVault {
                Menu { Button("Private Library", systemImage: "lock.shield") { browse = BrowseRealm(privateMode: true) }; Button("Public Folder", systemImage: "globe") { browse = BrowseRealm(privateMode: false) } } label: { IconLabel(symbol: "square.grid.2x2") }
                    .accessibilityLabel("Browse")
            } else { IconButton("Browse with Pictures", symbol: "square.grid.2x2") { browse = BrowseRealm(privateMode: false) } }
            IconButton("New Folder", symbol: "folder.badge.plus") { newName = ""; naming = true }.accessibilityIdentifier("destination.newFolder")
        }
        .padding(.horizontal, Design.Space.l).padding(.bottom, Design.Space.m)
    }
    private func browser(_ privateMode: Bool) -> some View {
        LibraryFilePicker(title: "Choose Destination", mode: .foldersOnly, identifierPrefix: "destinationBrowse", privateLibrary: privateMode, canSelect: { entry in
            !tree.isInside(pickerFolder(entry, privateMode: privateMode).id, blockedIDs)
        }, chooseCurrentFolder: { selected = pickerFolder($0, privateMode: privateMode) }) { entries in
            if let entry = entries.first { selected = pickerFolder(entry, privateMode: privateMode) }
        }
    }
    private func pickerFolder(_ entry: ExplorerEntry?, privateMode: Bool) -> PickerFolder {
        if let entry, let id = entry.vaultID { return PickerFolder(id: id.uuidString, name: entry.name, target: .vaultFolder(id), tone: entry.annotation?.folderTone) }
        if let entry, let path = entry.publicPath { return PickerFolder(id: tree.publicID(path), name: entry.name, target: .publicFolder(path), tone: entry.annotation?.folderTone) }
        return privateMode ? PickerFolder(id: "", name: model.rootName, target: .vaultFolder(nil)) :
            PickerFolder(id: tree.publicID(""), name: tree.privateLibrary ? "Public" : model.rootName, target: .publicFolder(""))
    }

    // MARK: Doing

    private var title: String {
        let subject = request.items.count == 1 ? "“" + request.items[0].name + "”" : Format.count(request.items.count, "Item")
        switch mode {
        case .move: return "Move " + subject
        case .copy: return "Copy " + subject
        case .extract: return "Extract " + subject
        case .choose: return "Choose a Folder"
        }
    }
    private var movable: Bool { !request.items.contains(where: \.anchor) }
    private var confirmTitle: String {
        switch mode {
        case .move: return "Move Here"
        case .copy: return "Copy Here"
        case .extract: return "Extract Here"
        case .choose: return "Choose"
        }
    }
    private var canConfirm: Bool {
        guard let selected, tree.isShown(selected.id), !tree.isInside(selected.id, blockedIDs) else { return false }
        // Moving items into the folder they are already in changes nothing.
        if mode == .move { return !request.items.allSatisfy { AppModel.isDirectChild($0, of: selected.target) } }
        return true
    }

    private func confirm() {
        guard tree.current, let selected, canConfirm else { return }
        model.rememberDestination(selected)
        if mode == .choose { dismiss(); request.chosen?(selected.target); return }
        let model = model, items = request.items, mode = mode, target = selected.target, tree = tree
        let start: @MainActor () -> Void = {
            guard tree.current else { return }
            switch mode {
            case .move: model.transfer(items, to: target, copy: false)
            case .copy: model.transfer(items, to: target, copy: true)
            case .extract: if let archive = items.first { model.extract(archive, into: target) }
            case .choose: break
            }
        }
        if let afterDismiss { afterDismiss(start); dismiss() }
        else { dismiss(); start() }
    }
    private func createFolder() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = selected ?? PickerFolder(id: "", name: model.rootName, target: model.inVault ? .vaultFolder(nil) : .publicFolder(""))
        let model = model, tree = tree
        Task {
            do {
                guard tree.current else { return }
                let made: PickerFolder
                switch parent.target {
                case .publicFolder(let folder):
                    let receipt = try await model.publicStore.createFolderPublication(name.isEmpty ? "New Folder" : name, in: folder, uniquing: name.isEmpty), path = receipt.path
                    guard tree.current else { return }
                    made = PickerFolder(id: tree.publicID(path), name: (path as NSString).lastPathComponent, target: .publicFolder(path))
                    model.recordUndo("New Folder", privateLibrary: false, [.publicAdded([path])], publicIdentities: [path: receipt.identity])
                case .vaultFolder(let id):
                    guard let token = tree.privateSession else { throw FMError.locked }
                    let folder = try await model.vault.createFolder(name: name.isEmpty ? "New Folder" : name, parent: id, uniquing: name.isEmpty, session: token)
                    guard tree.current else { return }
                    made = PickerFolder(id: folder.id.uuidString, name: folder.name, target: .vaultFolder(folder.id))
                    model.recordUndo("New Folder", privateLibrary: true, [.vaultAdded([.init(published: folder, session: token)])])
                }
                tree.expanded.insert(parent.id)
                tree.reload(parent.id)
                selected = made
                model.refreshSoon()
            } catch { if tree.current { problem = FileJob.message(error) } }
        }
    }
}

/// One folder of the tree, of the recent ones or of a search.
private struct FolderRow: View {
    @EnvironmentObject private var model: AppModel
    let tone: String?
    let title: String
    let detail: String?
    let symbol: String, identifier: String
    let depth: Int
    let blocked: Bool, chosen: Bool, loading: Bool
    /// Nil: nothing to open below it.
    let open: Bool?
    let choose: () -> Void
    let expand: (() -> Void)?
    init(_ folder: PickerFolder, title: String, detail: String? = nil, symbol: String, depth: Int = 0, blocked: Bool, chosen: Bool, loading: Bool = false, open: Bool? = nil,
         choose: @escaping () -> Void, expand: (() -> Void)? = nil) {
        tone = folder.tone; self.title = title; self.detail = detail; self.symbol = symbol; self.depth = depth; self.blocked = blocked; self.chosen = chosen; self.loading = loading; self.open = open
        self.choose = choose; self.expand = expand; identifier = "destination." + (folder.id.isEmpty ? "root" : folder.name)
    }
    var body: some View {
        HStack(spacing: 0) {
            if let expand { disclosure(expand) }
            Button(action: choose) { label }
                .buttonStyle(.plain).disabled(blocked).opacity(blocked ? 0.45 : 1)
                .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
                .accessibilityHint(blocked ? "A folder cannot go into itself." : "Chooses this folder.").accessibilityIdentifier(identifier)
        }
        .padding(.leading, CGFloat(min(depth, 12)) * 18)
        .listRowBackground(chosen ? Design.accent.opacity(0.16) : Design.panel)
    }
    private func disclosure(_ expand: @escaping () -> Void) -> some View {
        let turned = open == true
        return Button(action: expand) {
            Image(systemName: "chevron.forward").font(.caption.weight(.bold)).foregroundStyle(.secondary).rotationEffect(.degrees(turned ? 90 : 0))
                .motion(Design.Motion.quick, value: turned).frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.press).opacity(open == nil ? 0 : 1).disabled(open == nil)
        .accessibilityLabel((turned ? "Collapse " : "Expand ") + title)
    }
    private var label: some View {
        HStack(spacing: Design.Space.s) {
            SymbolTile(symbol: symbol, tint: Design.color(FolderTone.resolved(own: tone, library: model.folderTone)), filled: chosen)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(.primary).lineLimit(1)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 0)
            if loading { ProgressRing(size: 18) }
            if chosen { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Design.accent) }
        }
        .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
    }
}
