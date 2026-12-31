import Foundation

/// Ephemeral witness for a physical source. Capture only when a duplicate candidate
/// opens, never during normal folder listings. No path, digest or key material is persisted.
public struct DuplicateFileStamp: Equatable, Sendable {
    private let stamp: FileSystemSupport.Stamp
    public init(_ url: URL) throws { stamp = try FileSystemSupport.Stamp(url) }
    /// AppModel already verifies the catalog identity on open. Confirm that the
    /// cheap POSIX witness describes that same entry (Foundation Date may round a
    /// fraction of a microsecond); full nanosecond ctime governs later changes.
    public func describes(_ identity: PublicFileIdentity, size: Int64, modified: Date) -> Bool {
        size >= 0 && stamp.device == identity.device && stamp.inode == identity.inode && stamp.length == UInt64(size) &&
            abs(stamp.modified.timeIntervalSince(modified)) <= 0.000_001
    }
    public func matches(_ url: URL, descriptor: Int32? = nil) -> Bool {
        guard (try? FileSystemSupport.Stamp(url)) == stamp else { return false }
        #if canImport(Darwin) || canImport(Glibc)
        if let descriptor { return (try? FileSystemSupport.Stamp(descriptor: descriptor)) == stamp }
        #endif
        return true
    }
}

public struct DuplicateCatalog<Element: Sendable>: Sendable {
    public let files: [Element]
    public let protectedCount: Int
    public var artworkSources: [PlaylistReference] = []
    public var artworkComplete = true
}

public enum DuplicatePackages {
    public static func isManifest(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        switch name[name.index(after: dot)...].lowercased() {
        case "m3u", "m3u8", "mpd": return true
        default: return false
        }
    }
    static func underProtectedFolder(_ path: String, roots: Set<String>) -> Bool {
        func parentOf(_ value: String) -> String { value.lastIndex(of: "/").map { String(value[..<$0]) } ?? "" }
        var parent = parentOf(path)
        while true {
            if roots.contains(parent.precomposedStringWithCanonicalMapping.lowercased()) { return true }
            if parent.isEmpty { return false }
            parent = parentOf(parent)
        }
    }
}

extension VaultStore {
    /// Build one in-memory package index, including arbitrary manifest names, renamed
    /// folders, and nested segment subdirectories. Never hash/trash a stream component.
    public func duplicateCatalog(session token: UUID? = nil) throws -> DuplicateCatalog<LibraryItem> {
        let inv = try current(session: token).inventory, records = try allFiles()
        let artwork = inv.items.values.compactMap { $0.folder && inv.isVisible($0.id) ? $0.annotation?.folderArtwork?.source : nil }
        var roots: Set<UUID?> = []
        for item in records where DuplicatePackages.isManifest(item.name) { roots.insert(item.parent) }
        guard !roots.isEmpty else { return DuplicateCatalog(files: records, protectedCount: 0, artworkSources: artwork) }
        var cache: [UUID?: Bool] = [:]
        func protects(_ parent: UUID?) -> Bool {
            if let known = cache[parent] { return known }
            let result = roots.contains(parent) || (parent.flatMap { inv[$0] }.map { protects($0.parent) } ?? false)
            cache[parent] = result; return result
        }
        let files = records.filter { !protects($0.parent) }
        return DuplicateCatalog(files: files, protectedCount: records.count - files.count, artworkSources: artwork)
    }

    /// Assess only ancestors of items being removed, against the live actor snapshot.
    func requireOutsideDuplicatePackage(_ item: LibraryItem, inventory: Inventory, cache: inout [UUID?: Bool]) throws {
        var parent = item.parent
        while true {
            let hit: Bool
            if let known = cache[parent] { hit = known }
            else {
                hit = inventory.childIDs(of: parent).contains { id in
                    guard let node = inventory[id], !node.folder, DuplicatePackages.isManifest(node.name) else { return false }
                    return inventory.isVisible(id)
                }
                cache[parent] = hit
            }
            if hit { throw FMError.unsupported("This file belongs to a playlist folder. Its components were not moved.") }
            guard let id = parent else { return }
            parent = inventory[id]?.parent
        }
    }
}

/// Small-first exact filter: taking a 64 KiB sample across an encrypted chunk boundary
/// decrypts two MiB. Align the middle sample inside one chunk and read the edges only
/// after middles collide. Short private sources already fit in one authenticated read.
public enum DuplicateReadPlan {
    public static let sampleBytes = 65_536
    public static func fullFirst(_ size: UInt64, privateFile: Bool) -> Bool {
        size <= UInt64(privateFile ? CryptoReader.chunkSize : 3 * sampleBytes)
    }
    public static func middle(_ size: UInt64, privateFile: Bool) -> UInt64 {
        let span = UInt64(sampleBytes)
        guard size > span else { return 0 }
        let midpoint = (size - span) / 2
        guard privateFile else { return midpoint }
        let chunk = UInt64(CryptoReader.chunkSize)
        let block = min((size / 2) / chunk, (size - span) / chunk)
        return block * chunk + min((chunk - span) / 2, size - span - block * chunk)
    }
}

/// A review-only index of durable references. Old references without identity still
/// protect their path; renamed public files protect their on-volume identity.
public struct DuplicateReferenceProtection: Sendable {
    private var privateIDs = Set<UUID>(), paths = Set<String>(), publicIDs = Set<PublicFileIdentity>()
    public init(albums: [FileAlbum], groups: [PictureGroup], artwork: [PlaylistReference]) {
        func add(_ r: PlaylistReference?) {
            if let id = r?.item { privateIDs.insert(id) }
            if let path = r?.path { paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()) }
            if let identity = r?.identity { publicIDs.insert(identity) }
        }
        for source in artwork { add(source) }
        for album in albums {
            add(album.cover?.source); add(album.music)
            for source in album.entries { add(source) }
            for style in album.shortcutStyles ?? [] { add(style.source); add(style.artwork?.source) }
        }
        for group in groups {
            for member in group.members { add(member.source); for source in member.queue { add(source) } }
        }
    }
    public func contains(item: UUID?, path: String?, identity: PublicFileIdentity?) -> Bool {
        if let item, privateIDs.contains(item) { return true }
        if let identity, publicIDs.contains(identity) { return true }
        if let path, paths.contains(path.precomposedStringWithCanonicalMapping.lowercased()) { return true }
        return false
    }
}

extension VaultStore {
    /// Only exact-match candidate IDs need individual customization checks. Folder
    /// artwork references are refreshed from the in-memory inventory, not file bytes.
    public func customDuplicateItems(_ ids: Set<UUID>, session token: UUID? = nil) throws -> (protected: Set<UUID>, artwork: [PlaylistReference]) {
        let inv = try current(session: token).inventory
        let protected = ids.filter { id in
            guard let item = inv[id], inv.isVisible(id) else { return true }
            return item.thumbnail != nil || item.annotation?.isEmpty == false
        }
        let artwork = inv.items.values.compactMap { $0.folder && inv.isVisible($0.id) ? $0.annotation?.folderArtwork?.source : nil }
        return (protected, artwork)
    }
}
