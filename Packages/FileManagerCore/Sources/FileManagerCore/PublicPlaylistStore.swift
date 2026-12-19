import Foundation

/// Serializes public metadata updates, including references changed by a move.
public actor PublicPlaylistStore {
    private let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> [MediaPlaylist] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        let lists = try JSONDecoder().decode([MediaPlaylist].self, from: BoundedIO.read(input, limit: 32 * 1_048_576))
        try MediaPlaylist.validate(lists, privateMode: false); return lists
    }
    public func save(_ lists: [MediaPlaylist]) throws {
        try Task.checkCancellation(); try write(lists)
    }
    private func write(_ lists: [MediaPlaylist]) throws {
        try MediaPlaylist.validate(lists, privateMode: false)
        let encoded = try JSONEncoder().encode(lists)
        guard encoded.count <= 32 * 1_048_576 else { throw FMError.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let output = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        try encoded.write(to: output, options: [.atomic, .completeFileProtection])
    }
    public func relocate(from source: String, to destination: String?) throws -> [MediaPlaylist]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var lists = try load()
        func moved(_ path: String) -> String?? {
            guard path == source || path.hasPrefix(source + "/") else { return .none }
            return .some(destination.map { $0 + String(path.dropFirst(source.count)) })
        }
        var changed = false
        for index in lists.indices {
            lists[index].entries = lists[index].entries.compactMap { entry in
                guard let path = entry.path, let next = moved(path) else { return entry }
                changed = true
                return next.map { PlaylistReference(path: $0) }
            }
            if let path = lists[index].music?.path, let next = moved(path) { lists[index].music = next.map { PlaylistReference(path: $0) }; changed = true }
            // A smart playlist follows its folder when it moves; a deleted folder matches nothing.
            if let folder = lists[index].rules?.folder, let next = moved(folder), let path = next { lists[index].rules?.folder = path; changed = true }
        }
        // Nothing referred to the moved item: nothing is written.
        guard changed else { return nil }
        // The corresponding file move/delete already committed. Finish updating
        // its references even if a foreground operation was cancelled meanwhile.
        try write(lists); return lists
    }
}

/// The public library's picture groups, one JSON file; written only when a group changes.
public actor PublicPictureGroupStore {
    private let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> [PictureGroup] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let groups = try decoder.decode([PictureGroup].self, from: BoundedIO.read(input, limit: PictureGroups.storageLimit))
        try PictureGroups.validate(groups, privateMode: false); return groups
    }
    public func save(_ groups: [PictureGroup]) throws {
        try Task.checkCancellation()
        try PictureGroups.validate(groups, privateMode: false)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let encoded = try encoder.encode(groups)
        guard encoded.count <= PictureGroups.storageLimit else { throw FMError.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent()), options: [.atomic, .completeFileProtection])
    }
    /// Follows a public move, rename or deletion; nil (and no write) when no group refers to it.
    public func relocate(from source: String, to destination: String?) throws -> [PictureGroup]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let next = PictureGroups.relocated(try load(), from: source, to: destination) else { return nil }
        try save(next); return next
    }
}
