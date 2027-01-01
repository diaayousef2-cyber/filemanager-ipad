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
    /// Its own color; nil follows the library.
    var tone: String?
}

/// The folder tree behind the picker: children are loaded when a folder is opened (the public
/// library one folder at a time, the private library from one call), memory only.
@MainActor final class FolderTree: ObservableObject {
    @Published private(set) var children: [String: [PickerFolder]] = [:]
    @Published var expanded: Set<String> = [""]
    @Published private(set) var loading: Set<String> = []
    private var publicRevision = UUID()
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

    func isShown(_ id: String) -> Bool {
        model.showHiddenFiles || publicPath(id)?.split(separator: "/").contains(where: { $0.hasPrefix(".") }) != true
    }
    /// Only already-expanded public branches need to be reread. Older in-flight
    /// reads must not put hidden children back or clear a newer loading indicator.
    func refreshPublicVisibility() async {
        publicRevision = UUID()
        let revision = publicRevision
        children = children.filter { publicPath($0.key) == nil }
        loading = loading.filter { publicPath($0) == nil }
        expanded = expanded.filter(isShown)
        for id in expanded.filter({ publicPath($0) != nil }) {
            guard !Task.isCancelled, current, revision == publicRevision else { return }
            await load(id)
        }
    }

    func load(_ id: String) async {
        guard current, isShown(id), children[id] == nil, !loading.contains(id) else { return }
        let revision = publicPath(id) == nil ? nil : publicRevision
        loading.insert(id); defer { if revision == nil || revision == publicRevision { loading.remove(id) } }
        if let path = publicPath(id) {
            let hidden = model.showHiddenFiles
            guard let folders = try? await model.publicStore.folders(in: path, hidden: hidden), current,
                  revision == publicRevision, hidden == model.showHiddenFiles, !Task.isCancelled else { return }
            children[id] = folders.map { PickerFolder(id: publicID($0.path), name: $0.name, target: .publicFolder($0.path), tone: $0.folderTone) }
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
                grouped[parent, default: []].append(PickerFolder(id: folder.id.uuidString, name: folder.name, target: .vaultFolder(folder.id), tone: folder.annotation?.folderTone))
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
        let folders = (try? await model.publicStore.searchFolders(text, hidden: model.showHiddenFiles)) ?? []
        guard current else { return [] }
        let publicResults = folders.map { folder in
            PickerFolder(id: publicID(folder.path), name: folder.name, target: .publicFolder(folder.path),
                         location: (privateLibrary ? "Public/" : "") + PublicStore.parent(of: folder.path), tone: folder.folderTone)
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
