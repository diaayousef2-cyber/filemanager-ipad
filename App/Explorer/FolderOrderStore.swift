import Foundation
import FileManagerCore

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

    /// Set before a drag that replaces an order from an earlier time: what the next edit of this folder
    /// overwrites is kept in memory, to put it back (`overwritten`).
    var remembering: String?
    private var replaced: (folder: String, session: UUID?, keys: [String])?
    /// The order the remembered edit replaced, once it is written.
    func overwritten(folder: String, session: UUID?) async -> [String]? {
        await pendingWrite?.value
        guard let replaced, replaced.folder == folder, replaced.session == session else { return nil }
        return replaced.keys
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
                    let wanted = remembering.flatMap { edit.folders[$0] == nil ? nil : $0 }
                    do {
                        if let vault = edit.vault {
                            guard let session = edit.session else { throw FMError.locked }
                            let base: FolderOrdering.Map
                            if privateSession == session, let privateOrders { base = privateOrders }
                            else { base = try await vault.checkedFolderOrders(session: session) }
                            if let wanted { remembering = nil; replaced = (wanted, session, base[wanted] ?? []) }
                            let next = try FolderOrdering.replacing(edit.folders, in: base)
                            try await vault.saveFolderOrders(next, session: session)
                            if privateSession == session { privateOrders = next }
                        } else {
                            if let wanted { remembering = nil; replaced = (wanted, nil, try await publicFile.keys(in: wanted)) }
                            try await publicFile.replace(edit.folders)
                        }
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
    func forgetPrivate() { privateOrders = nil; privateSession = nil; remembering = nil; if replaced?.session != nil { replaced = nil } }
}
