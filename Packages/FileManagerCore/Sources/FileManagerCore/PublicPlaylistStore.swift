import Foundation

/// Serializes public metadata updates, including references changed by a move.
public actor PublicPlaylistStore {
    private let url: URL
    private var cached: [FileAlbum]?
    private var stamp: FileSystemSupport.Stamp?
    public init(url: URL) { self.url = url }
    public func load() throws -> [FileAlbum] {
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached, actual == stamp { return cached }
        let lists: [FileAlbum]
        if actual == nil { lists = [] }
        else {
            let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
            lists = try JSONDecoder().decode([FileAlbum].self, from: BoundedIO.read(input, limit: 32 * 1_048_576))
            try FileAlbum.validate(lists, privateMode: false)
            guard try FileSystemSupport.Stamp.existing(url) == actual else { throw FMError.conflict }
        }
        stamp = actual; cached = lists; return lists
    }
    public func save(_ lists: [FileAlbum]) throws {
        try Task.checkCancellation(); try write(lists)
    }
    private func write(_ lists: [FileAlbum]) throws {
        if cached == nil { _ = try load() }
        // An external modification is not authorization to replace it with an
        // older optimistic editor snapshot.
        guard try FileSystemSupport.Stamp.existing(url) == stamp else { throw FMError.conflict }
        if cached == lists { return }
        try FileAlbum.validate(lists, privateMode: false)
        let encoded = try JSONEncoder().encode(lists)
        guard encoded.count <= 32 * 1_048_576 else { throw FMError.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let output = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
        guard try FileSystemSupport.Stamp.existing(url) == stamp else { throw FMError.conflict }
        try FileSystemSupport.publish(encoded, to: output, replacing: stamp != nil)
        try FileSystemSupport.synchronizeDirectory(output.deletingLastPathComponent())
        stamp = try FileSystemSupport.Stamp(output); cached = lists
    }
    public func relocate(from source: String, to destination: String?) throws -> [FileAlbum]? {
        try relocate(using: PublicPathMap([(source, destination)]))
    }
    public func relocate(using map: PublicPathMap) throws -> [FileAlbum]? {
        guard let next = FileAlbum.relocated(try load(), using: map) else { return nil }
        try write(next); return next
    }
    public func rebind(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) throws -> [FileAlbum]? {
        guard let next = FileAlbum.rebind(try load(), path: path, from: old, to: new) else { return nil }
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
        try relocate(using: PublicPathMap([(source, destination)]))
    }
    public func relocate(using map: PublicPathMap) throws -> [PictureGroup]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let next = PictureGroups.relocated(try load(), using: map) else { return nil }
        try save(next); return next
    }
}
