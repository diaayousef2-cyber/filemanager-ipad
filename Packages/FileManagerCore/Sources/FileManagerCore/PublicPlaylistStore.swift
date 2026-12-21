import Foundation

/// Serializes public metadata updates, including references changed by a move.
public actor PublicPlaylistStore {
    private let url: URL
    private var cached: [FileAlbum]?
    public init(url: URL) { self.url = url }
    public func load() throws -> [FileAlbum] {
        guard FileManager.default.fileExists(atPath: url.path) else { cached = []; return [] }
        let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        let lists = try JSONDecoder().decode([FileAlbum].self, from: BoundedIO.read(input, limit: 32 * 1_048_576))
        try FileAlbum.validate(lists, privateMode: false)
        cached = lists; return lists
    }
    public func save(_ lists: [FileAlbum]) throws {
        try Task.checkCancellation(); try write(lists)
    }
    private func write(_ lists: [FileAlbum]) throws {
        if try (cached ?? load()) == lists { return }
        try FileAlbum.validate(lists, privateMode: false)
        let encoded = try JSONEncoder().encode(lists)
        guard encoded.count <= 32 * 1_048_576 else { throw FMError.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let output = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        try FileSystemSupport.publish(encoded, to: output, replacing: FileManager.default.fileExists(atPath: output.path))
        try FileSystemSupport.synchronizeDirectory(output.deletingLastPathComponent())
        cached = lists
    }
    public func relocate(from source: String, to destination: String?) throws -> [FileAlbum]? {
        let old = try cached ?? load()
        guard let next = FileAlbum.relocated(old, from: source, to: destination) else { return nil }
        try write(next); return next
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
