import Foundation

/// Public side metadata stores use the same semantics: cached reads are validated against the
/// file's identity, unchanged snapshots never write, and stale edits never knowingly overwrite
/// a newer file. The stamp is checked again after flushing the staged bytes, before publication.
private struct PublicMetadataFile<Value: Codable & Equatable & Sendable>: Sendable {
    let url: URL
    let empty: Value
    let limit: Int
    var secondsDates = false
    let validate: @Sendable (Value) throws -> Void
    private var cached: Value?
    private var stamp: FileSystemSupport.Stamp?

    init(url: URL, empty: Value, limit: Int, secondsDates: Bool = false, validate: @escaping @Sendable (Value) throws -> Void) {
        self.url = url; self.empty = empty; self.limit = limit; self.secondsDates = secondsDates; self.validate = validate
    }
    mutating func load() throws -> Value {
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached, actual == stamp { return cached }
        var lists = empty
        if actual != nil {
            let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
            let decoder = JSONDecoder()
            if secondsDates { decoder.dateDecodingStrategy = .secondsSince1970 }
            lists = try decoder.decode(Value.self, from: BoundedIO.read(input, limit: limit))
            try validate(lists)
            guard try FileSystemSupport.Stamp.existing(input) == actual else { throw FMError.conflict }
        }
        stamp = actual; cached = lists; return lists
    }
    mutating func basis() throws -> Value {
        if let cached { return cached }; return try load()
    }
    mutating func save(_ lists: Value) throws {
        try Task.checkCancellation()
        if cached == nil { _ = try load() }
        let expected = stamp
        guard try FileSystemSupport.Stamp.existing(url) == expected else { throw FMError.conflict }
        if cached == lists { return }
        try validate(lists)
        let encoder = JSONEncoder()
        if secondsDates { encoder.dateEncodingStrategy = .secondsSince1970 }
        let encoded = try encoder.encode(lists)
        guard encoded.count <= limit else { throw FMError.tooLarge }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = try PathPolicy.child(url.lastPathComponent, of: directory)
        try FileSystemSupport.publish(encoded, to: output, replacing: expected != nil, validate: {
            try Task.checkCancellation()
            guard try FileSystemSupport.Stamp.existing(output) == expected else { throw FMError.conflict }
        })
        try FileSystemSupport.synchronizeDirectory(directory)
        stamp = try FileSystemSupport.Stamp(output); cached = lists
    }
}

public actor PublicPlaylistStore {
    private var file: PublicMetadataFile<[FileAlbum]>
    public init(url: URL) {
        file = PublicMetadataFile(url: url, empty: [], limit: 32 * 1_048_576) { try FileAlbum.validate($0, privateMode: false) }
    }
    public func load() throws -> [FileAlbum] { try file.load() }
    public func save(_ lists: [FileAlbum]) throws { try file.save(lists) }
    public func relocate(from source: String, to destination: String?) throws -> [FileAlbum]? {
        try relocate(using: PublicPathMap([(source, destination)]))
    }
    public func relocate(using map: PublicPathMap) throws -> [FileAlbum]? {
        guard let next = FileAlbum.relocated(try load(), using: map) else { return nil }
        try save(next); return next
    }
    public func removeSources(_ refs: Set<PlaylistReference>) throws {
        guard !refs.isEmpty, let next = FileAlbum.removingSources(try load(), matching: refs.contains) else { return }
        try save(next)
    }
    public func rebind(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) throws -> [FileAlbum]? {
        guard let next = FileAlbum.rebind(try load(), path: path, from: old, to: new) else { return nil }
        try save(next); return next
    }
}

public actor PublicPictureGroupStore {
    private var file: PublicMetadataFile<[PictureGroup]>
    public init(url: URL) {
        file = PublicMetadataFile(url: url, empty: [], limit: PictureGroups.storageLimit, secondsDates: true) { try PictureGroups.validate($0, privateMode: false) }
    }
    public func load() throws -> [PictureGroup] { try file.load() }
    public func save(_ groups: [PictureGroup]) throws { try file.save(groups) }
    public func rebind(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) throws -> [PictureGroup]? {
        guard let next = PictureGroups.rebind(try load(), path: path, from: old, to: new) else { return nil }
        try save(next); return next
    }
    public func relocate(from source: String, to destination: String?) throws -> [PictureGroup]? {
        try relocate(using: PublicPathMap([(source, destination)]))
    }
    public func relocate(using map: PublicPathMap) throws -> [PictureGroup]? {
        guard let next = PictureGroups.relocated(try load(), using: map) else { return nil }
        try save(next); return next
    }
}

public actor PublicFolderOrderStore {
    private var file: PublicMetadataFile<FolderOrdering.Map>
    public init(url: URL, limit: Int = FolderOrdering.byteLimit) {
        file = PublicMetadataFile(url: url, empty: [:], limit: limit) { orders in
            guard orders.count <= FolderOrdering.folderLimit,
                  orders.values.allSatisfy({ $0.count <= FolderOrdering.itemLimit }) else { throw FMError.tooLarge }
        }
    }
    public func keys(in folder: String) throws -> [String] { try file.load()[folder] ?? [] }
    public func replace(_ edits: FolderOrdering.Map) throws {
        let next = try FolderOrdering.replacing(edits, in: file.basis())
        try file.save(next)
    }
    public func relocate(using map: PublicPathMap) throws {
        guard !map.isEmpty else { return }
        let original = try file.basis()
        guard !original.isEmpty else { return }
        var next: FolderOrdering.Map = [:]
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
        try file.save(next)
    }
}
