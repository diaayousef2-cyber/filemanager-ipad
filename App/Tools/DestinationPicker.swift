import SwiftUI
import FileManagerCore

/// A folder offered by the destination picker.
struct PickerFolder: Identifiable, Hashable, Sendable {
    /// Public path ("" for the top level) or private folder ID ("" for the top level).
    let id: String
    let name: String
    let target: FolderTarget
    /// Where it lives, for search results.
    var location = ""
}

/// The folder tree behind the picker: children are loaded when a folder is opened (the public
/// library one folder at a time, the private library from one call), memory only.
@MainActor final class FolderTree: ObservableObject {
    @Published private(set) var children: [String: [PickerFolder]] = [:]
    @Published var expanded: Set<String> = [""]
    @Published private(set) var loading: Set<String> = []
    /// Private folders by parent, and each folder's parent, read once.
    private var vaultChildren: [String: [PickerFolder]]?
    private(set) var vaultParents: [String: String] = [:]
    let model: AppModel
    let privateLibrary: Bool
    let origin: FileInteractionSession
    let privateSession: UUID?
    var current: Bool { origin == model.fileInteractionSession && (!privateLibrary || privateSession == model.privateAlbumSession) }
    /// Inside the private library, public folders (its Public folder) carry this prefix, so their
    /// identifiers never meet private ones.
    static let publicPrefix = "public:"
    init(model: AppModel) {
        self.model = model; privateLibrary = model.inVault
        origin = model.fileInteractionSession; privateSession = model.privateAlbumSession
    }
    /// The picker identifier of a public path in this tree.
    func publicID(_ path: String) -> String { privateLibrary ? Self.publicPrefix + path : path }
    /// The public path behind an identifier, or nil for a private folder.
    func publicPath(_ id: String) -> String? {
        if !privateLibrary { return id }
        return id.hasPrefix(Self.publicPrefix) ? String(id.dropFirst(Self.publicPrefix.count)) : nil
    }
    /// The Public folder's row inside the private library.
    var publicRoot: PickerFolder { PickerFolder(id: Self.publicPrefix, name: "Public", target: .publicFolder("")) }

    func load(_ id: String) async {
        guard current, children[id] == nil, !loading.contains(id) else { return }
        loading.insert(id); defer { loading.remove(id) }
        if let path = publicPath(id) {
            guard let folders = try? await model.publicStore.folders(in: path), current, !Task.isCancelled else { return }
            children[id] = folders.map { PickerFolder(id: publicID($0.path), name: $0.name, target: .publicFolder($0.path)) }
        } else {
            if vaultChildren == nil { await loadVault() }
            guard current, let vaultChildren else { return }
            children[id] = vaultChildren[id] ?? []
        }
    }
    private func loadVault() async {
        guard current, privateSession != nil, let folders = try? await model.vault.folders(), current, !Task.isCancelled else { return }
        let prepared = try? await BackgroundWork.run {
            var grouped: [String: [PickerFolder]] = [:], parents: [String: String] = [:]
            for (index, folder) in folders.enumerated() {
                if index & 255 == 0 { try Task.checkCancellation() }
                let parent = folder.parent?.uuidString ?? ""
                parents[folder.id.uuidString] = parent
                grouped[parent, default: []].append(PickerFolder(id: folder.id.uuidString, name: folder.name, target: .vaultFolder(folder.id)))
            }
            for key in grouped.keys {
                try Task.checkCancellation()
                grouped[key]?.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            return (grouped, parents)
        }
        guard let prepared, current, !Task.isCancelled else { return }
        vaultChildren = prepared.0; vaultParents = prepared.1
    }
    /// Folders whose names contain `text`.
    func search(_ text: String) async -> [PickerFolder] {
        guard current else { return [] }
        let folders = (try? await model.publicStore.searchFolders(text)) ?? []
        guard current else { return [] }
        let publicResults = folders.map { folder in
            PickerFolder(id: publicID(folder.path), name: folder.name, target: .publicFolder(folder.path),
                         location: (privateLibrary ? "Public/" : "") + PublicStore.parent(of: folder.path))
        }
        if privateLibrary {
            if vaultChildren == nil { await loadVault() }
            let children = vaultChildren ?? [:], parents = vaultParents
            let vaultResults: [PickerFolder] = (try? await BackgroundWork.run { () throws -> [PickerFolder] in
                let all = children.values.joined()
                let names = Dictionary(all.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                var matches: [PickerFolder] = []
                for (index, folder) in all.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    guard folder.name.localizedStandardContains(text) else { continue }
                    var found = folder
                    var chain: [String] = [], cursor = parents[folder.id] ?? "", depth = 0
                    while !cursor.isEmpty, depth < 128 { chain.append(names[cursor] ?? ""); cursor = parents[cursor] ?? ""; depth += 1 }
                    found.location = chain.reversed().joined(separator: "/"); matches.append(found)
                    if matches.count >= 300 { break }
                }
                return matches
            }) ?? []
            guard current else { return [] }
            return vaultResults + publicResults.prefix(300 - min(300, vaultResults.count))
        }
        return publicResults
    }
    /// True for a folder that is, or is inside, one of `blocked`.
    func isInside(_ id: String, _ blocked: Set<String>) -> Bool {
        guard !blocked.isEmpty else { return false }
        if let path = publicPath(id) {
            // Walk the path, not the whole selection, for each picker result.
            var cursor = path
            while !cursor.isEmpty {
                if blocked.contains(publicID(cursor)) { return true }
                cursor = PublicStore.parent(of: cursor)
            }
            return false
        }
        var cursor = id, remaining = vaultParents.count + 1
        while !cursor.isEmpty, remaining > 0 {
            if blocked.contains(cursor) { return true }
            cursor = vaultParents[cursor] ?? ""; remaining -= 1
        }
        return !cursor.isEmpty // An invalid cyclic parent chain is not a safe destination.
    }
    func reload(_ id: String) {
        children[id] = nil
        if privateLibrary { vaultChildren = nil }
        Task { await load(id) }
    }
}

/// Iterators keep work proportional to the displayed outline, not all children in a
/// wide folder. An explicit stack also supports very deep imported folder hierarchies.
enum DestinationOutline {
    struct Row { let folder: PickerFolder; let depth: Int; let blocked: Bool }
    struct Result { var rows: [Row] = []; var truncated = false }
    private struct Level { let items: [PickerFolder]; var index: Int; let blocked: Bool }
    static func visible(roots: [PickerFolder], expanded: Set<String>, children: [String: [PickerFolder]],
                        blocked: Set<String>, limit: Int = 5_000) -> Result {
        var result = Result(), seen = Set<String>()
        for (index, root) in roots.enumerated() {
            // Even a huge private tree cannot hide its public peer completely.
            let budget = max(0, limit - (roots.count - index - 1))
            var stack = [Level(items: [root], index: 0, blocked: false)]
            while let level = stack.last {
                guard level.index < level.items.count else { stack.removeLast(); continue }
                guard result.rows.count < budget else { result.truncated = true; break }
                let folder = level.items[level.index], depth = stack.count - 1
                stack[depth].index += 1
                guard seen.insert(folder.id).inserted else { continue }
                let inside = level.blocked || blocked.contains(folder.id)
                result.rows.append(Row(folder: folder, depth: depth, blocked: inside))
                if expanded.contains(folder.id), let next = children[folder.id], !next.isEmpty {
                    stack.append(Level(items: next, index: 0, blocked: inside))
                }
            }
        }
        return result
    }
}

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
    @State private var naming = false
    @State private var newName = ""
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
    var body: some View {
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    let recent = model.recentDestinations.filter { $0.privateLibrary == model.inVault }
                    if !recent.isEmpty {
                        Section("Recent") {
                            ForEach(recent) { place in row(place.folder, depth: 0, expandable: false, blocked: tree.isInside(place.folder.id, blockedIDs)) }
                        }
                    }
                    Section("Folders") {
                        if model.inVault {
                            Menu("Browse Grid or List…", systemImage: "square.grid.2x2") {
                                Button("Private Library", systemImage: "lock.shield") { browse = BrowseRealm(privateMode: true) }
                                Button("Public Library", systemImage: "folder") { browse = BrowseRealm(privateMode: false) }
                            }
                        } else {
                            Button("Browse Grid or List…", systemImage: "square.grid.2x2") { browse = BrowseRealm(privateMode: false) }
                        }
                        let outline = visibleRows
                        ForEach(outline.rows, id: \.folder.id) { item in row(item.folder, depth: item.depth, expandable: true, blocked: item.blocked) }
                        if outline.truncated { Text("Search or browse to reach folders beyond this outline.").font(.footnote).foregroundStyle(.secondary) }
                    }
                } else {
                    Section("Results") {
                        if results.isEmpty { Text("No folders match").foregroundStyle(.secondary) }
                        ForEach(results) { folder in row(folder, depth: 0, expandable: false, blocked: tree.isInside(folder.id, blockedIDs)) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search folders")
            .task(id: query) {
                let text = query.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { results = []; return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let found = await tree.search(text)
                if !Task.isCancelled { results = found }
            }
            .appNavigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if request.mode != .extract, request.mode != .choose {
                    ToolbarItem(placement: .principal) {
                        Picker("Action", selection: $mode) {
                            if movable { Text("Move").tag(DestinationRequest.Mode.move) }
                            Text("Copy").tag(DestinationRequest.Mode.copy)
                        }
                        .pickerStyle(.segmented).frame(width: 180)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) { confirm() }.disabled(!canConfirm).fontWeight(.semibold).accessibilityIdentifier("destination.confirm")
                }
            }
            .safeAreaInset(edge: .bottom) { footer }
            .alert("New Folder", isPresented: $naming) {
                TextField("Folder name", text: $newName).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Create") { createFolder() }
            } message: { Text("The folder is made inside “" + (selected?.name ?? model.rootName) + "”.") }
        }
        .task { await tree.load("") }
        .sheet(item: $browse) { realm in
            LibraryFilePicker(title: "Choose Destination", mode: .foldersOnly, identifierPrefix: "destinationBrowse",
                privateLibrary: realm.privateMode, canSelect: { entry in
                    let folder = pickerFolder(entry, privateMode: realm.privateMode)
                    return !tree.isInside(folder.id, blockedIDs)
                }, chooseCurrentFolder: { entry in
                    selected = pickerFolder(entry, privateMode: realm.privateMode)
                }) { entries in
                    if let entry = entries.first { selected = pickerFolder(entry, privateMode: realm.privateMode) }
                }
        }
        .onChange(of: model.fileInteractionSession) { _, _ in selected = nil; results = []; browse = nil; dismiss() }
    }

    private func pickerFolder(_ entry: ExplorerEntry?, privateMode: Bool) -> PickerFolder {
        if let entry, let id = entry.vaultID { return PickerFolder(id: id.uuidString, name: entry.name, target: .vaultFolder(id)) }
        if let entry, let path = entry.publicPath { return PickerFolder(id: tree.publicID(path), name: entry.name, target: .publicFolder(path)) }
        return privateMode ? PickerFolder(id: "", name: model.rootName, target: .vaultFolder(nil)) :
            PickerFolder(id: tree.publicID(""), name: "Public", target: .publicFolder(""))
    }

    private var title: String {
        let subject = request.items.count == 1 ? "“" + request.items[0].name + "”" : AppModel.count(request.items.count, "item")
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
        guard let selected, !tree.isInside(selected.id, blockedIDs) else { return false }
        // Moving items into the folder they are already in changes nothing.
        if mode == .move { return !request.items.allSatisfy { AppModel.isDirectChild($0, of: selected.target) } }
        return true
    }
    private var footer: some View {
        HStack(spacing: Design.Space.m) {
            Image(systemName: "folder.fill").foregroundStyle(Design.accent)
            Text(selected.map { $0.id.isEmpty ? model.rootName : $0.name } ?? "Choose a folder").font(.subheadline.weight(.medium)).lineLimit(1)
            Spacer()
            Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; naming = true }
                .buttonStyle(.bordered).accessibilityIdentifier("destination.newFolder")
        }
        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.m)
        .background(.bar)
    }

    /// The expanded part of the tree, depth first.
    private var visibleRows: DestinationOutline.Result {
        let root = PickerFolder(id: "", name: model.rootName, target: tree.privateLibrary ? .vaultFolder(nil) : .publicFolder(""))
        return DestinationOutline.visible(roots: tree.privateLibrary ? [root, tree.publicRoot] : [root],
            expanded: tree.expanded, children: tree.children, blocked: blockedIDs)
    }
    private func row(_ folder: PickerFolder, depth: Int, expandable: Bool, blocked: Bool) -> some View {
        let isSelected = selected?.id == folder.id && selected?.target == folder.target
        let open = tree.expanded.contains(folder.id)
        return HStack(spacing: Design.Space.s) {
            if expandable {
                let leaf = tree.children[folder.id]?.isEmpty == true
                Button {
                    if open { tree.expanded.remove(folder.id) } else { tree.expanded.insert(folder.id); Task { await tree.load(folder.id) } }
                } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.bold)).rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(leaf ? Color.clear : Color.secondary)
                        .frame(width: 28, height: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(leaf)
                .accessibilityLabel(open ? "Collapse " + folder.name : "Expand " + folder.name)
            }
            Image(systemName: folder.id.isEmpty ? (model.inVault ? "lock.shield" : "house") : folder.id == FolderTree.publicPrefix ? "rectangle.stack" : "folder.fill")
                .foregroundStyle(blocked ? Color.secondary : Design.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(folder.id.isEmpty ? model.rootName : folder.name).lineLimit(1)
                if !expandable, !folder.location.isEmpty || !folder.id.isEmpty {
                    Text(folder.location.isEmpty ? model.rootName : folder.location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if tree.loading.contains(folder.id) { ProgressView().controlSize(.small) }
            if isSelected { Image(systemName: "checkmark").foregroundStyle(Design.accent).fontWeight(.semibold) }
        }
        .padding(.leading, CGFloat(min(depth, 12)) * 18)
        .frame(minHeight: Design.Size.touch)
        .contentShape(Rectangle())
        .onTapGesture { if !blocked { selected = folder } }
        .opacity(blocked ? 0.45 : 1)
        .listRowBackground(isSelected ? Design.accent.opacity(0.12) : nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(blocked ? "A folder cannot go into itself." : "Chooses this folder.")
        .accessibilityIdentifier("destination." + (folder.id.isEmpty ? "root" : folder.name))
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
                    model.recordUndo("New Folder", privateLibrary: true, [.vaultAdded([folder.id])])
                }
                tree.expanded.insert(parent.id)
                tree.reload(parent.id)
                selected = made
                model.refreshSoon()
            } catch { if tree.current { model.showToast(FileJob.message(error), symbol: "exclamationmark.triangle.fill") } }
        }
    }
}

/// A destination used recently, memory only.
struct RecentDestination: Identifiable {
    let folder: PickerFolder
    let privateLibrary: Bool
    var id: String { (privateLibrary ? "private:" : "public:") + folder.id }
}

extension AppModel {
    func rememberDestination(_ folder: PickerFolder) {
        var list = recentDestinations.filter { !($0.privateLibrary == inVault && $0.folder.id == folder.id) }
        var named = folder
        if named.id.isEmpty { named = PickerFolder(id: "", name: rootName, target: folder.target) }
        list.insert(RecentDestination(folder: named, privateLibrary: inVault), at: 0)
        recentDestinations = Array(list.prefix(12))
    }
}
