import Foundation

/// Both public metadata stores use the same semantics: cached reads are validated against the
/// file's identity, unchanged snapshots never write, and stale edits never knowingly overwrite
/// a newer file. The stamp is checked again after flushing the staged bytes, before publication.
private struct PublicMetadataList<Element: Codable & Equatable & Sendable>: Sendable {
    let url: URL
    let limit: Int
    var secondsDates = false
    let validate: @Sendable ([Element]) throws -> Void
    private var cached: [Element]?
    private var stamp: FileSystemSupport.Stamp?

    init(url: URL, limit: Int, secondsDates: Bool = false, validate: @escaping @Sendable ([Element]) throws -> Void) {
        self.url = url; self.limit = limit; self.secondsDates = secondsDates; self.validate = validate
    }
    mutating func load() throws -> [Element] {
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached, actual == stamp { return cached }
        var lists: [Element] = []
        if actual != nil {
            let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
            let decoder = JSONDecoder()
            if secondsDates { decoder.dateDecodingStrategy = .secondsSince1970 }
            lists = try decoder.decode([Element].self, from: BoundedIO.read(input, limit: limit))
            try validate(lists)
            guard try FileSystemSupport.Stamp.existing(input) == actual else { throw FMError.conflict }
        }
        stamp = actual; cached = lists; return lists
    }
    mutating func save(_ lists: [Element]) throws {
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
    private var file: PublicMetadataList<FileAlbum>
    public init(url: URL) {
        file = PublicMetadataList(url: url, limit: 32 * 1_048_576) { try FileAlbum.validate($0, privateMode: false) }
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
    public func rebind(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) throws -> [FileAlbum]? {
        guard let next = FileAlbum.rebind(try load(), path: path, from: old, to: new) else { return nil }
        try save(next); return next
    }
}

public actor PublicPictureGroupStore {
    private var file: PublicMetadataList<PictureGroup>
    public init(url: URL) {
        file = PublicMetadataList(url: url, limit: PictureGroups.storageLimit, secondsDates: true) { try PictureGroups.validate($0, privateMode: false) }
    }
    public func load() throws -> [PictureGroup] { try file.load() }
    public func save(_ groups: [PictureGroup]) throws { try file.save(groups) }
    public func relocate(from source: String, to destination: String?) throws -> [PictureGroup]? {
        try relocate(using: PublicPathMap([(source, destination)]))
    }
    public func relocate(using map: PublicPathMap) throws -> [PictureGroup]? {
        guard let next = PictureGroups.relocated(try load(), using: map) else { return nil }
        try save(next); return next
    }
}
