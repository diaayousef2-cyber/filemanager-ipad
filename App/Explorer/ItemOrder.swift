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
            else if let reader = file.reader, let made = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) { loader = made; asset = made.asset }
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
    private let publicFile: PublicFolderOrderStore
    private var privateOrders: FolderOrdering.Map?
    private var privateSession: UUID?
    private struct Edit {
        let vault: VaultStore?
        let session: UUID?
        var folders: FolderOrdering.Map
    }
    private enum Step {
        case edit(Edit)
        case relocate(PublicPathMap, CheckedContinuation<Void, Never>)
    }
    private var pending: [Step] = []
    private(set) var pendingWrite: Task<Void, Never>?
    var reportFailure: ((Error) -> Void)?
    init(publicURL: URL) { publicFile = PublicFolderOrderStore(url: publicURL) }
    func beginPrivate(session: UUID?) { privateOrders = nil; privateSession = session }
    static func folderKey(_ model: AppModel) -> String { model.listsVault ? (model.vaultFolder?.uuidString ?? "") : model.publicFolder }
    nonisolated static func storedKey(_ entry: ExplorerEntry) -> String { entry.vaultID?.uuidString ?? entry.name }

    /// Read after previously accepted mutations. This is a continuation, not a delay or a poll.
    func ranks(folder: String, entries: [ExplorerEntry], vault: VaultStore?, session: UUID? = nil) async throws -> [String: Int] {
        await pendingWrite?.value
        let stored: [String]
        if let vault {
            guard let session, session == privateSession else { throw FMError.locked }
            if let privateOrders { stored = privateOrders[folder] ?? [] }
            else {
                let loaded = try await vault.checkedFolderOrders(session: session)
                guard session == privateSession else { throw FMError.locked }
                if privateOrders == nil { privateOrders = loaded }
                stored = privateOrders?[folder] ?? []
            }
        } else { stored = try await publicFile.keys(in: folder) }
        guard !stored.isEmpty else { return [:] }
        return try await BackgroundWork.run {
            var position: [String: Int] = [:]; position.reserveCapacity(stored.count)
            for (i, key) in stored.enumerated() where position[key] == nil { position[key] = i }
            var result: [String: Int] = [:]; result.reserveCapacity(min(stored.count, entries.count))
            for entry in entries { if let place = position[Self.storedKey(entry)] { result[entry.id] = place } }
            return result
        }
    }

    /// Accept the change synchronously. Even a lock in the next line sees
    /// pendingWrite. Changes to distinct folders merge; newer changes to the same
    /// folder supersede only its queued order, never its neighbors or a rename.
    func enqueue(folder: String, keys: [String], vault: VaultStore?, session: UUID?) {
        guard vault == nil || (session != nil && privateSession == session) else { return }
        if case .edit(var last)? = pending.last, last.session == session, last.vault === vault {
            last.folders[folder] = keys; pending[pending.count - 1] = .edit(last)
        } else { pending.append(.edit(Edit(vault: vault, session: session, folders: [folder: keys]))) }
        startWriting()
    }
    func relocate(from source: String, to destination: String?) async { await relocate(using: PublicPathMap([(source, destination)])) }
    func relocate(using map: PublicPathMap) async {
        guard !map.isEmpty else { return }
        await withCheckedContinuation { continuation in
            pending.append(.relocate(map, continuation)); startWriting()
        }
    }
    private func startWriting() {
        guard pendingWrite == nil else { return }
        pendingWrite = Task { await drain() }
    }
    private func drain() async {
        defer { pendingWrite = nil }
        while !pending.isEmpty {
            let batch = pending; pending.removeAll(keepingCapacity: true)
            for step in batch {
                switch step {
                case let .relocate(map, continuation):
                    do { try await publicFile.relocate(using: map) } catch { reportFailure?(error) }
                    continuation.resume()
                case let .edit(edit):
                    do {
                        if let vault = edit.vault {
                            guard let session = edit.session else { throw FMError.locked }
                            let base: FolderOrdering.Map
                            if privateSession == session, let privateOrders { base = privateOrders }
                            else { base = try await vault.checkedFolderOrders(session: session) }
                            let next = try FolderOrdering.replacing(edit.folders, in: base)
                            try await vault.saveFolderOrders(next, session: session)
                            if privateSession == session { privateOrders = next }
                        } else { try await publicFile.replace(edit.folders) }
                    } catch {
                        if edit.vault == nil || privateSession == edit.session {
                            if edit.vault != nil { privateOrders = nil }
                            reportFailure?(error)
                        }
                    }
                }
            }
        }
    }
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
        let origin = fileInteractionSession, target = openFolderTarget
        do { return try await folderOrder.ranks(folder: FolderOrderStore.folderKey(self), entries: entries, vault: listsVault ? vault : nil, session: listsVault ? privateAlbumSession : nil) }
        catch {
            if origin == fileInteractionSession, target == openFolderTarget, !Task.isCancelled {
                notice = "The saved folder order could not be read. Its data was not overwritten."
            }
            return [:]
        }
    }
    /// Drag to reorder: `moving` items are placed before `target` (or at the end), the folder's
    /// whole order is saved, and the listing rearranges at once.
    /// Arranging needs the whole folder in view: with a search or filter active, the hidden
    /// items would lose their places.
    var canArrange: Bool { browsingFolder && itemQuery.isEmpty && searchResults == nil }
    func reorder(_ moving: [String], before target: String?) {
        guard canArrange else { return }
        let destination = openFolderTarget
        guard listing.items.allSatisfy({ $0.id == Self.publicMirrorID ? destination == .vaultFolder(nil) : Self.isDirectChild($0, of: destination) }) else { return }
        let source = listing.items.map(\.id)
        guard let ids = ExplorerArrangement.moved(source, moving: Set(moving), before: target), ids != source || sort != .manual else { return }
        guard ids.count <= FolderOrdering.itemLimit else { notice = "This folder has too many items for manual ordering."; return }
        manualRankRequest = UUID()
        if sort != .manual { supplyingManualOrder = true; sort = .manual; supplyingManualOrder = false }
        var ranks: [String: Int] = [:]
        for (index, id) in ids.enumerated() { ranks[id] = index }
        manualOrder = ranks
        let keys = ids.compactMap { listing.entry($0).map(FolderOrderStore.storedKey) }
        let store = folderOrder, folder = FolderOrderStore.folderKey(self), library = listsVault ? vault : nil
        let session = listsVault ? privateAlbumSession : nil
        store.enqueue(folder: folder, keys: keys, vault: library, session: session)
        rearrange()
    }
}
