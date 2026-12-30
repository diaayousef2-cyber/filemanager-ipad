import Foundation

/// Pins a saved playlist to its exact file, containing folder, name, content and unlock.
/// Never contains a library key, a copy of the listing, or an on-disk URL.
public struct VaultPlaybackSource: Sendable {
    public let name: String
    fileprivate let folder: UUID?
    fileprivate let item, storage, session: UUID
}

/// A revocable byte lease, reusable only after resolving the same live inventory entry again.
public struct VaultPlaybackSegment: Sendable {
    public let reader: CryptoReader
    fileprivate let item, storage, session: UUID
}

extension VaultStore {
    public func playbackSource(for id: UUID, using reader: CryptoReader) throws -> VaultPlaybackSource {
        try Task.checkCancellation()
        let state = try current()
        guard let item = state.inventory[id], !item.folder, state.inventory.isVisible(id) else { throw FMError.invalidPath }
        guard item.storageID == reader.id else { throw FMError.conflict }
        // A stale OpenFile from a previous unlock cannot turn into a new playback session.
        // A zero-length read checks the original lease without reading any disk bytes.
        _ = try reader.read(offset: 0, count: 0)
        return VaultPlaybackSource(name: item.name, folder: item.parent, item: id, storage: item.storageID, session: state.albumSession)
    }

    /// Resolve one request in one actor turn. The inventory shares a compact, maintained name
    /// index across all players; never materialize a player's own dictionary of whole folder rows.
    public func playbackSegment(_ path: [String], from source: VaultPlaybackSource,
                                reusing cached: VaultPlaybackSegment? = nil) throws -> VaultPlaybackSegment {
        try Task.checkCancellation()
        let state = try current(session: source.session), inventory = state.inventory
        guard let playlist = inventory[source.item], inventory.isVisible(source.item), !playlist.folder,
              playlist.parent == source.folder, playlist.name == source.name, playlist.storageID == source.storage else { throw FMError.conflict }
        guard !path.isEmpty, path.count <= LoopbackHTTP.depthLimit else { throw FMError.invalidPath }
        var parent = source.folder
        for (offset, name) in path.enumerated() {
            try Task.checkCancellation()
            try PathPolicy.filename(name)
            guard !name.contains("\\"), let id = inventory.owner(ofName: FileNaming.key(name), in: parent),
                  inventory.isVisible(id), let item = inventory[id], item.parent == parent, item.name == name else { throw FMError.invalidPath }
            if offset == path.count - 1 {
                guard !item.folder else { throw FMError.invalidPath }
                if let cached, cached.session == source.session, cached.item == id, cached.storage == item.storageID,
                   (try? cached.reader.read(offset: 0, count: 0)) != nil { return cached }
                let lease = try reader(for: id, session: source.session, expectedStorage: item.storageID)
                return VaultPlaybackSegment(reader: lease, item: id, storage: item.storageID, session: source.session)
            }
            guard item.folder else { throw FMError.invalidPath }
            parent = id
        }
        throw FMError.invalidPath
    }
}
