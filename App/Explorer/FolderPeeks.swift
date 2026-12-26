import SwiftUI
import FileManagerCore

/// What looks out of a folder or an album: its newest pictures and what it mostly holds.
struct FolderPeek: Sendable, Equatable {
    /// The front one first, at most three.
    var pictures: [ExplorerEntry] = []
    /// What the direct contents are, the most frequent first, at most three.
    var kinds: [Kind] = []
    struct Kind: Sendable, Equatable { let kind: FileKind; let count: Int }

    static let pictureLimit = 3, sampleLimit = 400

    /// One pass over the contents. `media` are the candidates for pictures, in any order.
    nonisolated static func of(_ contents: some Sequence<ExplorerEntry>) -> FolderPeek {
        var counts: [FileKind: Int] = [:], newest: [ExplorerEntry] = []
        for entry in contents {
            // Text, pages and documents are one topic to the eye.
            counts[entry.kind, default: 0] += 1
            guard entry.kind == .image || entry.kind == .video else { continue }
            let place = newest.firstIndex { $0.modified < entry.modified } ?? newest.count
            if place < pictureLimit { newest.insert(entry, at: place); if newest.count > pictureLimit { newest.removeLast() } }
        }
        let kinds = counts.sorted { $0.value == $1.value ? $0.key.rawValue < $1.key.rawValue : $0.value > $1.value }.prefix(3).map { Kind(kind: $0.key, count: $0.value) }
        return FolderPeek(pictures: newest, kinds: kinds)
    }
}

/// Reads peeks for the folders on screen: a few hundred names of each at most, off the main actor, a few folders at
/// a time, given up when the tile scrolls away. In memory only, and forgotten when the library locks: a private
/// folder's peek is named by its session, as its pictures are.
@MainActor final class FolderPeeks {
    static let shared = FolderPeeks()
    private final class Box { let peek: FolderPeek; init(_ peek: FolderPeek) { self.peek = peek } }
    private let known = NSCache<NSString, Box>()
    /// The last one of a folder, whatever has changed in it since: shown until the new one is read.
    private let last = NSCache<NSString, Box>()
    private let jobs = SharedJobs<FolderPeek>()
    private var editions: [String: Int] = [:]
    private var free = 3
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() { known.countLimit = 600; last.countLimit = 600 }

    /// Changes when the folder's contents may have.
    static func key(_ entry: ExplorerEntry, _ model: AppModel) -> String? {
        guard entry.folder, !entry.inTrash else { return nil }
        if let id = entry.albumID {
            guard let album = model.playlists.first(where: { $0.id == id }), !album.smart else { return nil }
            return name(entry, model) + "|\(album.entries.prefix(12).hashValue)|\(album.cover.hashValue)|" + model.albumFilesystemRevision.uuidString
        }
        let name = name(entry, model)
        return name + "|\(shared.editions[name] ?? 0)|\(entry.modified.timeIntervalSinceReferenceDate)|\(entry.childCount ?? 0)|" + (entry.vaultID == nil ? "" : model.albumFilesystemRevision.uuidString)
    }
    static func name(_ entry: ExplorerEntry, _ model: AppModel) -> String { name(entry.id, model) }
    private static func name(_ id: String, _ model: AppModel) -> String {
        // An album of the private library is not one of the public one, even with the same id.
        (model.inVault ? model.presentationID.uuidString : "public") + "|" + id
    }
    /// Another picture was chosen for a file: its folder shows it too. Nothing else about the folder says so.
    func pictureChanged(_ entry: ExplorerEntry, _ model: AppModel) {
        guard let parent = entry.vaultID == nil ? entry.publicPath.map({ PublicStore.parent(of: $0) }) : entry.parentID?.uuidString, !parent.isEmpty else { return }
        if editions.count >= 512 { editions = [:]; known.removeAllObjects() }
        editions[Self.name(parent, model), default: 0] += 1
    }
    /// What is known without reading, and whether it is current.
    func seed(_ entry: ExplorerEntry, _ model: AppModel) -> (peek: FolderPeek?, current: Bool) {
        guard let key = Self.key(entry, model) else { return (nil, true) }
        if let hit = known.object(forKey: key as NSString) { return (hit.peek, true) }
        return (last.object(forKey: Self.name(entry, model) as NSString)?.peek, false)
    }
    func read(_ entry: ExplorerEntry, _ model: AppModel) async -> FolderPeek? {
        guard let key = Self.key(entry, model) else { return nil }
        if let hit = known.object(forKey: key as NSString) { return hit.peek }
        let name = Self.name(entry, model), session = model.presentationID
        return await jobs.value(key) { [weak self, weak model] in
            guard let self, let model else { return nil }
            await self.enter(); defer { self.leave() }
            guard !Task.isCancelled, session == model.presentationID, let peek = await Self.look(into: entry, model),
                  !Task.isCancelled, session == model.presentationID else { return nil }
            let box = Box(peek)
            self.known.setObject(box, forKey: key as NSString); self.last.setObject(box, forKey: name as NSString)
            return peek
        }
    }
    func forget() { jobs.cancelAll(); known.removeAllObjects(); last.removeAllObjects(); editions = [:] }

    private func enter() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }

    private static func look(into entry: ExplorerEntry, _ model: AppModel) async -> FolderPeek? {
        if let id = entry.albumID {
            guard let album = model.playlists.first(where: { $0.id == id }), let found = try? await model.resolveAlbumReferences(Array(album.entries.prefix(12))) else { return nil }
            var peek = FolderPeek.of(found.values)
            // An album shows its first pictures in its own order, not its newest.
            peek.pictures = Array(album.entries.prefix(12).compactMap { found[$0] }.filter { $0.kind == .image || $0.kind == .video }.prefix(FolderPeek.pictureLimit))
            return peek
        }
        if let id = entry.vaultID {
            guard model.inVault, let token = model.privateAlbumSession, let items = try? await model.vault.list(parent: id, session: token, limit: FolderPeek.sampleLimit) else { return nil }
            return await BackgroundWork.optional { FolderPeek.of(items.lazy.map { AppModel.entry($0) }) }
        }
        guard let path = entry.publicPath, let url = path.isEmpty ? model.publicStore.root : try? model.publicStore.fileURL(path) else { return nil }
        return await BackgroundWork.optional { try sample(url, path: path) }
    }
    /// The first names of a public folder. Only the pictures it will show are read further (identity and chosen
    /// frame), so they share the thumbnails the open folder makes.
    private nonisolated static func sample(_ directory: URL, path: String) throws -> FolderPeek {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let children = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                                            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { return FolderPeek() }
        var rows: [ExplorerEntry] = []
        for case let url as URL in children {
            try Task.checkCancellation()
            guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else { continue }
            let name = url.lastPathComponent, inner = path.isEmpty ? name : path + "/" + name
            rows.append(ExplorerEntry(id: inner, name: name, kind: values.isDirectory == true ? .folder : FileKind(extension: url.pathExtension),
                                      size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast, publicPath: inner))
            if rows.count >= FolderPeek.sampleLimit { break }
        }
        var peek = FolderPeek.of(rows)
        peek.pictures = peek.pictures.map { row in
            var row = row
            let url = directory.appendingPathComponent(row.name)
            row.publicIdentity = PublicFileIdentity.read(url); row.thumbnail = PublicStore.thumbnail(at: url)
            return row
        }
        return peek
    }
}

/// Holds the peek of one tile: at once what is in memory, then what is read while the tile is on screen.
struct PeekReader<Content: View>: View {
    private let entry: ExplorerEntry
    private let model: AppModel
    private let active: Bool, reads: Bool
    private let content: (FolderPeek?) -> Content
    private struct Request: Equatable { let name: String, key: String?, reads: Bool }
    @State private var peek: FolderPeek?
    @State private var owner: String?
    init(_ entry: ExplorerEntry, model: AppModel, active: Bool, reads: Bool = true, @ViewBuilder content: @escaping (FolderPeek?) -> Content) {
        self.entry = entry; self.model = model; self.active = active; self.reads = reads; self.content = content
        _peek = State(initialValue: active ? FolderPeeks.shared.seed(entry, model).peek : nil)
        _owner = State(initialValue: active ? FolderPeeks.name(entry, model) : nil)
    }
    var body: some View {
        let request = Request(name: FolderPeeks.name(entry, model), key: active ? FolderPeeks.key(entry, model) : nil, reads: reads)
        let shown = active && request.key != nil && owner == request.name ? peek : nil
        content(shown)
            .motion(Design.Motion.lift, value: shown)
            .task(id: request) {
                guard request.key != nil else { peek = nil; owner = nil; return }
                let seed = FolderPeeks.shared.seed(entry, model)
                if owner != request.name || peek != seed.peek { owner = request.name; peek = seed.peek }
                // Passive swipe-back pages may reuse an in-memory peek but never start directory or media reads.
                guard reads, !seed.current, let next = await FolderPeeks.shared.read(entry, model),
                      !Task.isCancelled, request.name == FolderPeeks.name(entry, model) else { return }
                if peek != next { peek = next }
            }
    }
}
