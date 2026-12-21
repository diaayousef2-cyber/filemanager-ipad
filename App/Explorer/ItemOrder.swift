import SwiftUI
import AVFoundation
import FileManagerCore

/// Video and audio lengths, read from the file's header once and kept in memory.
/// Shared jobs and the thumbnail gate bound the work; a failure is remembered as unknown so it is
/// not read again.
@MainActor final class DurationStore {
    static let shared = DurationStore()
    private var seconds: [String: Double] = [:]
    private let jobs = SharedJobs<Double>()
    private init() {}

    static func measurable(_ entry: ExplorerEntry) -> Bool { (entry.kind == .video || entry.kind == .audio) && !entry.inTrash }
    /// Known length; nil while unknown or unreadable.
    func cached(_ entry: ExplorerEntry, session: UUID) -> Double? {
        seconds[ThumbnailLoader.key(entry, session: session)].flatMap { $0 >= 0 ? $0 : nil }
    }
    func attempted(_ entry: ExplorerEntry, session: UUID) -> Bool { seconds[ThumbnailLoader.key(entry, session: session)] != nil }
    func record(_ value: Double, for entry: ExplorerEntry, session: UUID) {
        guard value.isFinite, value > 0 else { return }
        seconds[ThumbnailLoader.key(entry, session: session)] = value
    }
    func duration(for entry: ExplorerEntry, model: AppModel) async -> Double? {
        guard Self.measurable(entry) else { return nil }
        let session = model.presentationID, key = ThumbnailLoader.key(entry, session: session)
        if let known = seconds[key] { return known >= 0 ? known : nil }
        let value = await jobs.value(key) { [weak model] () -> Double? in
            guard let model else { return nil }
            do { try await ThumbnailGate.shared.acquire() } catch { return nil }
            defer { Task { await ThumbnailGate.shared.release() } }
            guard !Task.isCancelled, let file = try? await model.open(entry) else { return -1 }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            let loader: EncryptedAssetLoader?
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url); loader = nil }
            else if let reader = file.reader { let made = EncryptedAssetLoader(reader: reader, name: entry.name); loader = made; asset = made.asset }
            else { return -1 }
            let length = (try? await asset.load(.duration).seconds) ?? -1
            withExtendedLifetime(loader) {}
            return length.isFinite && length > 0 ? length : -1
        }
        guard let value, !Task.isCancelled, session == model.presentationID else { return nil }
        seconds[key] = value
        return value >= 0 ? value : nil
    }
    func purge() { jobs.cancelAll(); seconds.removeAll() }
}

/// Manual order of a folder's items, chosen by dragging. Public folders keep item names in
/// `Application Support/Folder Order.json`; the private library keeps item IDs in its sealed
/// `order.dat`. One small write per reorder; read once per library and kept in memory.
@MainActor final class FolderOrderStore {
    private let publicURL: URL
    private var publicOrders: [String: [String]]?
    private var privateOrders: [String: [String]]?
    private var privateSession: UUID?
    var pendingWrite: Task<Void, Never>? { writing }
    func beginPrivate(session: UUID?) { privateOrders = nil; privateSession = session }
    /// The newest write wins; writes run one after another.
    private var writing: Task<Void, Never>?
    static let folderLimit = 20_000, itemLimit = 200_000

    init(publicURL: URL) { self.publicURL = publicURL }

    static func folderKey(_ model: AppModel) -> String {
        model.listsVault ? (model.vaultFolder?.uuidString ?? "") : model.publicFolder
    }
    /// Identifier stored for an entry: its name in public folders, its ID in the private library.
    static func storedKey(_ entry: ExplorerEntry) -> String { entry.vaultID?.uuidString ?? entry.name }

    func orders(vault: VaultStore?, session: UUID? = nil) async -> [String: [String]] {
        if let vault {
            guard let session, session == privateSession else { return [:] }
            if let privateOrders { return privateOrders }
            let loaded = await vault.folderOrders(session: session)
            guard session == privateSession else { return [:] }
            if let privateOrders { return privateOrders }
            privateOrders = loaded; return loaded
        }
        if let publicOrders { return publicOrders }
        let url = publicURL
        let loaded = (try? await BackgroundWork.run { () -> [String: [String]] in
            guard let data = try? BoundedIO.read(url, limit: 16 * 1_048_576) else { return [:] }
            return (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
        }) ?? [:]
        if let publicOrders { return publicOrders }
        publicOrders = loaded; return loaded
    }
    /// Places for the entries of one folder, by entry ID.
    func ranks(folder: String, entries: [ExplorerEntry], vault: VaultStore?, session: UUID? = nil) async -> [String: Int] {
        let stored = await orders(vault: vault, session: session)[folder] ?? []
        guard !stored.isEmpty else { return [:] }
        var position: [String: Int] = [:]
        for (index, key) in stored.enumerated() where position[key] == nil { position[key] = index }
        var ranks: [String: Int] = [:]
        for entry in entries { if let rank = position[Self.storedKey(entry)] { ranks[entry.id] = rank } }
        return ranks
    }
    /// Saves one folder's order. The stored orders are read first, so the other folders'
    /// arrangements are never lost to a write made before they were loaded.
    func save(folder: String, keys: [String], vault: VaultStore?, session: UUID? = nil) async {
        var orders = await self.orders(vault: vault, session: session)
        guard vault == nil || (session != nil && session == privateSession) else { return }
        let prior = orders
        if keys.isEmpty { orders[folder] = nil } else { orders[folder] = Array(keys.prefix(Self.itemLimit)) }
        if orders.count > Self.folderLimit, let drop = orders.keys.first(where: { $0 != folder }) { orders[drop] = nil }
        if orders != prior { write(orders, vault: vault, session: session) }
    }
    /// Keeps the orders in memory and writes them, one write after another (the newest wins).
    private func write(_ orders: [String: [String]], vault: VaultStore?, session: UUID? = nil) {
        if vault == nil { publicOrders = orders } else { privateOrders = orders }
        let previous = writing, url = publicURL
        writing = Task {
            await previous?.value
            if let vault { try? await vault.saveFolderOrders(orders, session: session); return }
            _ = try? await BackgroundWork.run {
                let data = try JSONEncoder().encode(orders)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }
    /// A public item was renamed, moved or deleted: its name follows within its folder, and a
    /// renamed or moved folder takes its own arrangement (and its subfolders') along.
    func relocate(from source: String, to destination: String?) async {
        await relocate(using: PublicPathMap([(source, destination)]))
    }
    func relocate(using map: PublicPathMap) async {
        let original = await orders(vault: nil)
        guard !original.isEmpty else { return }
        var next: [String: [String]] = [:]
        for (folder, names) in original {
            guard let destination = map.resolve(folder) else { continue }
            var seen = Set<String>()
            let mapped = names.compactMap { name -> String? in
                guard let path = map.resolve(PublicStore.join(folder, name)), PublicStore.parent(of: path) == destination else { return nil }
                let value = (path as NSString).lastPathComponent
                return seen.insert(value).inserted ? value : nil
            }
            if !mapped.isEmpty { next[destination] = mapped }
        }
        if next != original { write(next, vault: nil) }
    }
    /// Lock: the private order leaves memory (it stays sealed on disk).
    func forgetPrivate() { privateOrders = nil; privateSession = nil }
}

extension AppModel {
    /// The sort in effect: Manual applies to folders only (Recently Deleted and search results
    /// fall back to import order).
    var effectiveSort: SortKey {
        if sort == .manual && !browsingFolder { return .imported }
        return sort
    }
    /// Loads the open folder's manual places (when sorting manually) before arranging.
    func loadManualOrder(for entries: [ExplorerEntry]) async -> [String: Int] {
        guard sort == .manual, browsingFolder else { return [:] }
        return await folderOrder.ranks(folder: FolderOrderStore.folderKey(self), entries: entries, vault: listsVault ? vault : nil, session: listsVault ? privateAlbumSession : nil)
    }
    /// Drag to reorder: `moving` items are placed before `target` (or at the end), the folder's
    /// whole order is saved, and the listing rearranges at once.
    /// Arranging needs the whole folder in view: with a search or filter active, the hidden
    /// items would lose their places.
    var canArrange: Bool { browsingFolder && itemQuery.isEmpty && searchResults == nil }
    func reorder(_ moving: [String], before target: String?) {
        guard canArrange, !moving.isEmpty else { return }
        if sort != .manual { sort = .manual }
        let movingSet = Set(moving)
        var ids = listing.items.map(\.id).filter { !movingSet.contains($0) }
        let insert = target.flatMap { id in ids.firstIndex(of: id) } ?? ids.count
        let placed = moving.filter { listing.index[$0] != nil }
        ids.insert(contentsOf: placed, at: insert)
        var ranks: [String: Int] = [:]
        for (index, id) in ids.enumerated() { ranks[id] = index }
        manualOrder = ranks
        let keys = ids.compactMap { listing.entry($0).map(FolderOrderStore.storedKey) }
        let store = folderOrder, folder = FolderOrderStore.folderKey(self), library = listsVault ? vault : nil
        let session = listsVault ? privateAlbumSession : nil
        Task { await store.save(folder: folder, keys: keys, vault: library, session: session) }
        rearrange()
    }
}
