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
    /// What can still be read of a damaged file.
    let salvage: (@Sendable (Data) -> Value)?
    /// Something was salvaged and nobody was told yet.
    var repaired = false
    private var cached: Value?
    private var stamp: FileSystemSupport.Stamp?

    init(url: URL, empty: Value, limit: Int, secondsDates: Bool = false, salvage: (@Sendable (Data) -> Value)? = nil, validate: @escaping @Sendable (Value) throws -> Void) {
        self.url = url; self.empty = empty; self.limit = limit; self.secondsDates = secondsDates; self.salvage = salvage; self.validate = validate
    }
    mutating func load() throws -> Value {
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached, actual == stamp { return cached }
        var lists = empty
        if actual != nil {
            let input = try PathPolicy.child(url.lastPathComponent, of: url.deletingLastPathComponent())
            let decoder = JSONDecoder()
            if secondsDates { decoder.dateDecodingStrategy = .secondsSince1970 }
            let stored = try BoundedIO.read(input, limit: limit)
            do {
                lists = try decoder.decode(Value.self, from: stored)
                try validate(lists)
            } catch {
                // One bad entry must not take all the others away. The damaged file is set aside first; without
                // that copy nothing is touched.
                guard let salvage else { throw error }
                let rest = salvage(stored)
                try validate(rest)
                try keepDamaged(stored)
                lists = rest; repaired = true
            }
            guard try FileSystemSupport.Stamp.existing(input) == actual else { throw FMError.conflict }
        }
        stamp = actual; cached = lists; return lists
    }
    /// Beside the file, under a name of its own; an earlier copy is never replaced.
    private func keepDamaged(_ data: Data) throws {
        let stem = url.deletingPathExtension().lastPathComponent + " damaged", folder = url.deletingLastPathComponent()
        for number in 1...50 {
            let copy = folder.appendingPathComponent(stem + (number == 1 ? "" : " \(number)") + ".json")
            if try FileSystemSupport.Stamp.existing(copy) == nil {
                do {
                    try FileSystemSupport.publish(data, to: copy, replacing: false)
                    try FileSystemSupport.synchronizeDirectory(folder)
                    return
                } catch FMError.nameTaken {
                    // Another recovery won the name between the check and publication.
                } catch let error as CocoaError where error.code == .fileWriteFileExists {}
            }
            if (try? BoundedIO.read(copy, limit: limit)) == data { return }
        }
        throw FMError.conflict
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
        var staged: FileSystemSupport.Stamp?
        try FileSystemSupport.publish(encoded, to: output, replacing: expected != nil, prepare: { staged = try FileSystemSupport.Stamp($0) }, validate: {
            try Task.checkCancellation()
            guard try FileSystemSupport.Stamp.existing(output) == expected else { throw FMError.conflict }
        })
        // Keep the stamp of the bytes we actually published. In particular, never adopt the
        // identity of a different file someone placed at this name during the directory flush.
        let published = try FileSystemSupport.Stamp(output)
        if published.inode == 0 || staged?.sameContent(as: published) != true {
            // A filesystem can implement a move by copying. Only in this unusual case do
            // we re-read the bounded bytes before accepting a different object as our own.
            guard try BoundedIO.read(output, limit: limit) == encoded,
                  try FileSystemSupport.Stamp.existing(output) == published else { throw FMError.conflict }
        }
        try FileSystemSupport.synchronizeDirectory(directory)
        stamp = published; cached = lists
    }
}

/// An element of a list, or nothing where it cannot be read.
private struct Readable<Element: Decodable>: Decodable {
    let value: Element?
    init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
}

public actor PublicPlaylistStore {
    private var file: PublicMetadataFile<[FileAlbum]>
    public init(url: URL) {
        file = PublicMetadataFile(url: url, empty: [], limit: 32 * 1_048_576, salvage: Self.salvage) { try FileAlbum.validate($0, privateMode: false) }
    }
    /// True once after a damaged list was read: some albums may be missing, and a copy of the file was kept.
    public func takeRepair() -> Bool { defer { file.repaired = false }; return file.repaired }
    private static let salvage: @Sendable (Data) -> [FileAlbum] = { data in
        var seen = Set<UUID>()
        var albums = ((try? JSONDecoder().decode([Readable<FileAlbum>].self, from: data)) ?? []).compactMap(\.value).filter { album in
            var alone = album; alone.parentID = nil
            return (try? FileAlbum.validate([alone], privateMode: false)) != nil && seen.insert(album.id).inserted
        }
        // Albums whose place is gone, or that lie in themselves, come to the top.
        for index in albums.indices where albums[index].parentID != nil {
            let chain = FileAlbum.chain(to: albums[index].id, in: albums)
            if chain.first?.parentID != nil { albums[index].parentID = nil }
        }
        return albums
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
        file = PublicMetadataFile(url: url, empty: [], limit: PictureGroups.storageLimit, secondsDates: true, salvage: Self.salvage) { try PictureGroups.validate($0, privateMode: false) }
    }
    public func takeRepair() -> Bool { defer { file.repaired = false }; return file.repaired }
    private static let salvage: @Sendable (Data) -> [PictureGroup] = { data in
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        var seen = Set<UUID>()
        return ((try? decoder.decode([Readable<PictureGroup>].self, from: data)) ?? []).compactMap(\.value)
            .filter { (try? PictureGroups.validate([$0], privateMode: false)) != nil && seen.insert($0.id).inserted }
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
        file = PublicMetadataFile(url: url, empty: [:], limit: limit, salvage: { data in
            ((try? JSONDecoder().decode([String: Readable<[String]>].self, from: data)) ?? [:]).compactMapValues(\.value)
        }) { orders in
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
