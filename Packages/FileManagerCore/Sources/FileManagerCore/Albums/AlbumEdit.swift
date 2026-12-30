import Foundation

/// One album before and after a change, so that the change can be taken back. Nil: there was no such album.
public struct AlbumEdit: Equatable, Sendable {
    public let before: FileAlbum?
    public let after: FileAlbum?
    public init(before: FileAlbum?, after: FileAlbum?) { self.before = before; self.after = after }
    public var id: UUID? { before?.id ?? after?.id }
    /// Another tile size or order, nothing that was in the album or given to it.
    public var lookOnly: Bool {
        guard var before, let after else { return false }
        before.appearance = after.appearance
        return before == after
    }
    public var reversed: AlbumEdit { AlbumEdit(before: after, after: before) }

    /// What differs between two states of all albums.
    public static func between(_ old: [FileAlbum], _ new: [FileAlbum]) -> [AlbumEdit] {
        let earlier = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), kept = Set(new.map(\.id))
        let changed = new.compactMap { album -> AlbumEdit? in
            let before = earlier[album.id]
            return before == album ? nil : AlbumEdit(before: before, after: album)
        }
        return changed + old.filter { !kept.contains($0.id) }.map { AlbumEdit(before: $0, after: nil) }
    }

    /// The albums with `edits` taken back. Only what an edit changed is put back, so another size of the tiles or a
    /// new name given since stays. Nil when the same thing was changed again meanwhile: the newer change wins.
    public static func undoing(_ edits: [AlbumEdit], in albums: [FileAlbum]) -> [FileAlbum]? {
        var next = albums
        for edit in edits {
            let place = next.firstIndex { $0.id == edit.id }
            switch (edit.before, edit.after) {
            case (nil, nil): continue
            case (nil, let made?):
                // Never throws away what was added to a new album since.
                guard let place else { return nil }
                var live = next[place]; live.appearance = made.appearance
                guard live == made else { return nil }
                next.remove(at: place)
            case (let gone?, nil):
                guard place == nil else { return nil }
                next.append(gone)
            case (let before?, let after?):
                guard let place, restore(before, after, in: &next[place]) else { return nil }
            }
        }
        return connected(next) ? next : nil
    }

    private static func restore(_ before: FileAlbum, _ after: FileAlbum, in live: inout FileAlbum) -> Bool {
        func back<Value: Equatable>(_ field: WritableKeyPath<FileAlbum, Value>) -> Bool {
            guard before[keyPath: field] != after[keyPath: field] else { return true }
            guard live[keyPath: field] == after[keyPath: field] else { return false }
            live[keyPath: field] = before[keyPath: field]
            return true
        }
        return back(\.name) && back(\.parentID) && back(\.appearance) && back(\.entries) && back(\.shortcutStyles) && back(\.cover)
            && back(\.mode) && back(\.slides) && back(\.rules) && back(\.transition) && back(\.music) && back(\.nested) && back(\.place)
    }
    // Count *parents*, not the album itself: a legal breadcrumb may have 129 entries.
    static let maximumParents = 128
    static func reachesRoot(_ album: FileAlbum, parents: [UUID: UUID?]) -> Bool {
        var cursor = album.parentID, depth = 0
        while let parent = cursor {
            guard depth < maximumParents, let next = parents[parent] else { return false }
            depth += 1; cursor = next  // a cycle cannot reach nil, and is bounded by the same limit
        }
        return true
    }
    /// Every album lies in one that exists, and none in itself.
    public static func connected(_ albums: [FileAlbum]) -> Bool {
        let parents = Dictionary(albums.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        return parents.count == albums.count && albums.allSatisfy { reachesRoot($0, parents: parents) }
    }
    /// Called after salvaging individual records. Build one index for the whole recovery,
    /// not one copy of the entire catalog for each album with a parent.
    static func repairDisconnectedParents(in albums: inout [FileAlbum]) {
        var parents = Dictionary(albums.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        for index in albums.indices where albums[index].parentID != nil && !reachesRoot(albums[index], parents: parents) {
            albums[index].parentID = nil
            parents.updateValue(nil, forKey: albums[index].id)
        }
    }
}

extension FileAlbum {
    /// A copy of an album with everything nested in it, to stand in `parent`. The files are the same ones.
    public static func copies(of id: UUID, to parent: UUID?, in albums: [Self]) throws -> [Self] {
        let wanted = descendants(of: id, in: albums), originals = albums.filter { wanted.contains($0.id) }
        guard originals.contains(where: { $0.id == id }) else { return [] }
        let fresh = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, UUID()) })
        let siblings = Set(albums.filter { $0.parentID == parent }.map { FileNaming.key($0.name) })
        return try originals.map { original in
            var copy = original
            copy.id = fresh[original.id] ?? UUID(); copy.place = nil; copy.nested = original.nested?.compactMap { fresh[$0] }
            if original.id == id {
                copy.parentID = parent
                copy.name = try FileNaming.unique(original.name, folder: true) { siblings.contains(FileNaming.key($0)) }
            } else { copy.parentID = original.parentID.flatMap { fresh[$0] } }
            return copy
        }
    }
    /// The albums from the outermost to `id`. Empty when it does not exist.
    public static func chain(to id: UUID, in albums: [Self]) -> [Self] {
        let index = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var chain: [Self] = [], next: UUID? = id, seen = Set<UUID>()
        while let current = next, chain.count <= AlbumEdit.maximumParents, seen.insert(current).inserted, let album = index[current] {
            chain.append(album); next = album.parentID
        }
        return chain.reversed()
    }
}
