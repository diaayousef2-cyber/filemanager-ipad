import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Seals a private library's rendered thumbnails and names their files. Derived from the
/// library's master key, held in memory only while the library is open: on disk a private
/// thumbnail is ciphertext under a name that says nothing about the file.
public struct ThumbnailSealer: Sendable {
    private let sealing: SymmetricKey
    private let naming: SymmetricKey
    fileprivate let directory: String
    init(master: SymmetricKey) {
        sealing = KeyDerivation.hkdf(master, salt: Data(), info: "FileManager/thumbnails/seal/v1")
        let key = KeyDerivation.hkdf(master, salt: Data(), info: "FileManager/thumbnails/names/v1")
        naming = key
        directory = "p-" + Self.name("library", using: key)
    }
    /// 32 hex digits, the same for the same text in the same library.
    public func name(_ text: String) -> String { Self.name(text, using: naming) }
    private static func name(_ text: String, using key: SymmetricKey) -> String {
        Checksum.hex(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key).prefix(16))
    }
    func seal(_ data: Data, label: String) throws -> Data { try KeyDerivation.seal(data, key: sealing, aad: Data(label.utf8)) }
    func open(_ data: Data, label: String) throws -> Data { try KeyDerivation.open(data, key: sealing, aad: Data(label.utf8)) }
}

/// Which library's thumbnails: the public one in the clear, a private one sealed.
public enum ThumbnailSpace: Sendable {
    case shared
    case sealed(ThumbnailSealer)
    var directory: String {
        switch self {
        case .shared: return "public"
        case .sealed(let sealer): return sealer.directory
        }
    }
}

/// An opaque, key-free maintenance handle. It can only select one library and never names its
/// siblings. In particular, size/clear workers do not retain a private library's sealing key.
public struct ThumbnailNamespace: Hashable, Sendable {
    fileprivate let directory: String
    fileprivate init(_ space: ThumbnailSpace) { directory = space.directory }
}

extension ThumbnailSpace {
    public var namespace: ThumbnailNamespace { ThumbnailNamespace(self) }
}

/// Value snapshot for maintenance. Original IDs cost 16 bytes each instead of
/// a String allocation and hash-table slot per item. Format only IDs consumed
/// by a sweep, off the vault actor; checking an empty cache asks for none.
public struct ThumbnailMaintenanceItems: Sequence, Sendable {
    let originalIDs: [UUID]
    let customSlots: [String]
    public struct Iterator: IteratorProtocol {
        fileprivate var custom: IndexingIterator<[String]>
        fileprivate var originals: IndexingIterator<[UUID]>
        public mutating func next() -> String? { custom.next() ?? originals.next()?.uuidString }
    }
    public func makeIterator() -> Iterator { Iterator(custom: customSlots.makeIterator(), originals: originalIDs.makeIterator()) }
}

/// One slot of rendered thumbnails: an item, what was rendered (still or live, and the size), and
/// the variant (the file's version and the person's choice). A slot holds one variant; writing a
/// new one replaces the old, so a changed file or a new choice never leaves images behind.
public struct ThumbnailSlot: Hashable, Sendable {
    public var item: String
    public var slot: String
    public var variant: String
    public init(item: String, slot: String, variant: String) { self.item = item; self.slot = slot; self.variant = variant }
}

/// Small encoded thumbnails on disk (Caches/Thumbnails), so scrolling back or opening the app
/// again shows pictures at once instead of decoding videos again. Each slot is one file: a
/// header naming its variant, then the encoded frames. Thread-safe; the calls block, so run them
/// off the main actor. Bounded: `trim` drops the oldest files beyond the limit.
public final class ThumbnailStore: @unchecked Sendable {
    public let root: URL
    private let lock = NSLock()
    // A conservative RAM-only byte estimate, established lazily by the first
    // actual publication. System purges and explicit forget/sweep can only
    // make it an overestimate; a trim or size request reconciles it.
    private var estimatedBytes: Int64?
    // Recency is deliberately RAM-only. Reading a thumbnail never updates its disk metadata.
    // Keep it separate from slow filesystem publication/eviction so display
    // reads need not wait for an initial inventory or a cache trim.
    private struct SweepChanges { let id: UUID; var updated: Set<String> = [] }
    private struct Candidates: Sendable { let names: Set<String>; let directory: URL }
    // Only active sweeps track writes. A racing publication wins over a stale inventory.
    private var sweeps: [String: SweepChanges] = [:]
    private let recencyLock = NSLock()
    private var access: [String: Date] = [:]
    /// Library, item and slot. Never the whole path: listing a folder may spell the way to it differently ("/private/var"
    /// for "/var"), and then nothing would count as used.
    private static func place(_ url: URL) -> String { url.pathComponents.suffix(3).joined(separator: "/") }
    private func touched(_ url: URL) {
        let place = Self.place(url)
        recencyLock.withLock {
            if access.count >= 32_768, access[place] == nil { access.removeAll(keepingCapacity: true) }
            access[place] = Date()
        }
    }
    public let limit: Int64

    public init(root: URL, limit: Int64 = 1_536 * 1_048_576) { self.root = root; self.limit = max(0, limit) }

    private static let magic: [UInt8] = Array("FMT1".utf8)
    static let maximumParts = 320
    static let maximumBytes = 64 * 1_048_576

    // MARK: Container

    /// Long presentation paths must not collide merely because their first
    /// 1024 bytes match. Existing short variants remain readable.
    static func variantBytes(_ variant: String) -> [UInt8] {
        if variant.utf8.count <= 1024 { return Array(variant.utf8) }
        return Array(("sha256:" + Checksum.hex(SHA256.hash(data: Data(variant.utf8)))).utf8)
    }
    /// Header, variant, then each part with its length.
    static func pack(_ parts: [Data], variant: String) -> Data {
        let name = variantBytes(variant)
        var writer = ByteWriter(capacity: 16 + name.count + parts.reduce(0) { $0 + $1.count + 4 })
        writer.bytes(magic); writer.u16(UInt16(name.count)); writer.bytes(name); writer.u16(UInt16(min(parts.count, maximumParts)))
        for part in parts.prefix(maximumParts) { writer.u32(UInt32(part.count)); writer.bytes(part) }
        return writer.data
    }
    /// The parts when the container is whole and holds `variant`; nil otherwise.
    static func unpack(_ data: Data, variant: String) -> [Data]? {
        data.withUnsafeBytes { raw -> [Data]? in
            var reader = ByteReader(raw)
            guard let head = try? reader.bytes(4), head.elementsEqual(magic), let length = try? reader.u16(),
                  let name = try? reader.bytes(Int(length)), name.elementsEqual(variantBytes(variant)),
                  let count = try? reader.u16(), count > 0, count <= maximumParts else { return nil }
            var parts: [Data] = []
            for _ in 0..<count {
                guard let size = try? reader.u32(), let bytes = try? reader.bytes(Int(size)) else { return nil }
                parts.append(Data(bytes))
            }
            return reader.remaining == 0 ? parts : nil
        }
    }

    // MARK: Files

    private static func itemName(_ item: String, in space: ThumbnailSpace) -> String {
        switch space {
        case .shared: return digest(item)
        case .sealed(let sealer): return sealer.name("item|" + item)
        }
    }
    func directory(_ space: ThumbnailSpace, item: String) -> URL {
        root.appendingPathComponent(space.directory, isDirectory: true).appendingPathComponent(Self.itemName(item, in: space), isDirectory: true)
    }
    func file(_ space: ThumbnailSpace, _ key: ThumbnailSlot) -> URL {
        let name: String
        switch space {
        case .shared: name = key.slot.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) } && !key.slot.isEmpty ? key.slot : Self.digest(key.slot)
        case .sealed(let sealer): name = sealer.name("slot|" + key.slot)
        }
        return directory(space, item: key.item).appendingPathComponent(name + ".thumb")
    }
    /// A short stable name for public items (their paths may be long or contain anything).
    static func digest(_ text: String) -> String {
        Checksum.hex(SHA256.hash(data: Data(text.utf8)).prefix(16))
    }

    /// The stored frames of `key`, or nil when missing, of another variant, or damaged.
    public func read(_ key: ThumbnailSlot, in space: ThumbnailSpace, byteLimit: Int = 64 * 1_048_576 + 64) -> [Data]? {
        let url = file(space, key)
        guard let result = readSlot(key, in: space, at: url, byteLimit: byteLimit) else { return nil }
        touched(url)
        return result
    }
    private func readSlot(_ key: ThumbnailSlot, in space: ThumbnailSpace, at url: URL, byteLimit: Int = maximumBytes + 64) -> [Data]? {
        // BoundedIO already requires a regular, non-symlink file within the
        // size limit and detects short/growing reads. No duplicate stat here.
        guard byteLimit > 0, let stored = try? BoundedIO.read(url, limit: min(byteLimit, Self.maximumBytes + 64)) else { return nil }
        let plain: Data
        switch space {
        case .shared: plain = stored
        case .sealed(let sealer):
            guard let opened = try? sealer.open(stored, label: url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent) else { return nil }
            plain = opened
        }
        return Self.unpack(plain, variant: key.variant)
    }
    /// Replaces the slot's file. Failures are ignored: the cache only saves work.
    public func write(_ parts: [Data], key: ThumbnailSlot, in space: ThumbnailSpace) {
        guard !parts.isEmpty, parts.count <= Self.maximumParts, parts.reduce(0, { $0 + $1.count }) <= Self.maximumBytes - 2048 else { return }
        let url = file(space, key)
        lock.withLock {
            // Serialize publication and eviction. Cancelled jobs must not recreate
            // a cleared cache or write a retired private thumbnail.
            guard !Task.isCancelled else { return }
            if sweeps[space.directory] != nil { sweeps[space.directory]?.updated.insert(url.deletingLastPathComponent().lastPathComponent) }
            if readSlot(key, in: space, at: url) == parts { touched(url); return }
            var data = Self.pack(parts, variant: key.variant)
            if case .sealed(let sealer) = space {
                guard let sealed = try? sealer.seal(data, label: url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent) else { return }
                data = sealed
            }
            guard !Task.isCancelled else { return }
            if estimatedBytes == nil { estimatedBytes = diskBytes() }
            let replaced = (try? FileSystemSupport.Stamp(url)).map { Int64(clamping: $0.length) } ?? 0
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch { return }
            touched(url)
            estimatedBytes = max(0, (estimatedBytes ?? 0) - replaced) + Int64(data.count)
            // No repeated whole-cache enumeration below capacity. At the
            // threshold, trim once to 75% and resume incremental accounting.
            if (estimatedBytes ?? 0) > limit { trimLocked() }
        }
    }
    /// Removes every rendered image of an item (a new choice, the file deleted).
    public func forget(item: String, in space: ThumbnailSpace) {
        lock.withLock {
            let folder = directory(space, item: item)
            try? FileManager.default.removeItem(at: folder)
            // Leave RAM-only recency entries to age out; no extra filesystem work.
        }
    }
    private func beginSweep(in space: ThumbnailSpace, id: UUID) -> Candidates? {
        lock.withLock {
            let name = space.directory, folder = root.appendingPathComponent(name, isDirectory: true)
            guard !Task.isCancelled, sweeps[name] == nil,
                  let listed = try? FileManager.default.contentsOfDirectory(atPath: folder.path), !listed.isEmpty else { return nil }
            sweeps[name] = SweepChanges(id: id)
            return Candidates(names: Set(listed), directory: folder)
        }
    }
    private func endSweep(in space: ThumbnailSpace, id: UUID) {
        lock.withLock {
            if sweeps[space.directory]?.id == id { sweeps.removeValue(forKey: space.directory) }
        }
    }
    private func removeStale<S: Sequence>(_ saved: Candidates, keeping items: S, in space: ThumbnailSpace, id: UUID) where S.Element == String {
        // Working memory grows with populated cache directories, not vault size.
        // If all cached items were found, nothing else needs even a UUID string.
        var stale = saved.names
        for (offset, item) in items.enumerated() {
            if offset & 255 == 0, Task.isCancelled { return }
            stale.remove(Self.itemName(item, in: space))
            if stale.isEmpty { return }
        }
        lock.withLock {
            guard let window = sweeps[space.directory], window.id == id else { return }
            for name in stale where !window.updated.contains(name) {
                guard !Task.isCancelled else { return }
                try? FileManager.default.removeItem(at: saved.directory.appendingPathComponent(name))
            }
        }
    }
    public func sweep<S: Sequence>(keeping items: S, in space: ThumbnailSpace) where S.Element == String {
        let id = UUID()
        guard let saved = beginSweep(in: space, id: id) else { return }
        defer { endSweep(in: space, id: id) }
        removeStale(saved, keeping: items, in: space, id: id)
    }
    /// Avoid even asking for a vault/album inventory if nothing is cached. Snapshot on-disk
    /// candidates before the inventory; newly created or republished slots are never evicted.
    public func sweep<S: Sequence & Sendable>(in space: ThumbnailSpace, inventory: @Sendable () async throws -> S) async where S.Element == String {
        let id = UUID()
        defer { endSweep(in: space, id: id) }
        do {
            guard let saved = try await BackgroundWork.run(priority: .utility, { self.beginSweep(in: space, id: id) }) else { return }
            let kept = try await inventory()
            try await BackgroundWork.run(priority: .utility) { self.removeStale(saved, keeping: kept, in: space, id: id) }
        } catch { /* Cache only: a failed inventory must not trigger eviction. */ }
    }
    /// Settings can remove only the selected library; other namespaces and their active sweeps
    /// remain intact. Its thumbnails are disposable, not its choices or original media.
    public func clear(in space: ThumbnailNamespace) throws {
        try lock.withLock {
            try Task.checkCancellation()
            let folder = root.appendingPathComponent(space.directory, isDirectory: true)
            do { try FileManager.default.removeItem(at: folder) }
            catch where FileSystemSupport.isMissing(error) {}
            sweeps.removeValue(forKey: space.directory)
            recencyLock.withLock {
                access = access.filter { !$0.key.hasPrefix(space.directory + "/") }
            }
            // A high estimate only brings the next normal trim forward. Do not walk the other
            // libraries to count them as a side effect of clearing this one.
        }
    }

    private final class EnumerationFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Error?
        func record(_ error: Error) { lock.withLock { value = error } }
        func check() throws { if let error = lock.withLock({ value }) { throw error } }
    }
    /// An approximate point-in-time size of one library, like Finder's Get Info. Enumeration
    /// holds no publication lock: a large Settings inventory must not stall a different window's
    /// incoming artwork. A disappearing cache entry is normal; an unreadable directory is not.
    public func size(in space: ThumbnailNamespace) throws -> Int64 {
        try Task.checkCancellation()
        let folder = root.appendingPathComponent(space.directory, isDirectory: true)
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        do {
            let values = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { throw FMError.invalidPath }
        } catch where FileSystemSupport.isMissing(error) { return 0 }
        let failure = EnumerationFailure()
        guard let children = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [],
                errorHandler: { _, error in
                    if FileSystemSupport.isMissing(error) { return true }
                    failure.record(error); return false
                }) else { throw FMError.invalidPath }
        var bytes: Int64 = 0
        let resources = Set(keys)
        for case let url as URL in children {
            try Task.checkCancellation()
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: resources) }
            catch where FileSystemSupport.isMissing(error) { continue }
            if values.isSymbolicLink == true { children.skipDescendants(); continue }
            guard values.isRegularFile == true else { continue }
            let (sum, overflow) = bytes.addingReportingOverflow(Int64(max(0, values.fileSize ?? 0)))
            bytes = overflow ? .max : sum
        }
        try failure.check()
        return bytes
    }

    /// Every rendered image of every library. Choices are kept with the files, not here.
    public func clear() {
        lock.withLock {
            sweeps.removeAll() // an older worker must not touch newly recreated slots
            try? FileManager.default.removeItem(at: root)
            estimatedBytes = FileManager.default.fileExists(atPath: root.path) ? nil : 0
            recencyLock.withLock { access.removeAll() }
        }
    }

    // MARK: Size

    struct Entry { let url: URL; let size: Int64; let date: Date }
    private func visitFiles(byDate: Bool = false, _ receive: (Entry) -> Void) {
        let keys: [URLResourceKey] = byDate ? [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey] : [.isRegularFileKey, .fileSizeKey]
        let wanted = Set(keys)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: wanted), values.isRegularFile == true else { continue }
            receive(Entry(url: url, size: Int64(values.fileSize ?? 0), date: values.contentModificationDate ?? .distantPast))
        }
    }
    private func diskBytes() -> Int64 {
        var total: Int64 = 0
        visitFiles { total += $0.size }
        return total
    }
    /// Bytes on disk.
    public func size() -> Int64 {
        lock.withLock {
            let total = diskBytes()
            estimatedBytes = total; return total
        }
    }
    /// Above the limit, removes the least recently used files. Recency is never written.
    public func trim() { lock.withLock { trimLocked() } }
    private func trimLocked() {
        var total: Int64 = 0
        var files: [(URL, Int64, Date)] = []
        let recent = recencyLock.withLock { access }
        visitFiles(byDate: true) { entry in
            total += entry.size
            files.append((entry.url, entry.size, recent[Self.place(entry.url)] ?? entry.date))
        }
        var folders: Set<URL> = []
        estimatedBytes = Self.evict(&files, total: total, limit: limit) { url in
            do {
                try FileManager.default.removeItem(at: url)
                _ = recencyLock.withLock { access.removeValue(forKey: Self.place(url)) }
                folders.insert(url.deletingLastPathComponent())
                return true
            } catch { return false }
        }
        for folder in folders where (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: folder)
        }
    }
    /// One in-place sort, without a second all-files dictionary or a parallel
    /// removal list. Only successful unlinks count toward the target.
    private static func evict<Key>(_ files: inout [(Key, Int64, Date)], total: Int64, limit: Int64,
                                   remove: (Key) -> Bool) -> Int64 {
        guard total > limit else { return total }
        files.sort { $0.2 < $1.2 }
        var remaining = total
        let target = limit / 4 * 3
        for (key, bytes, _) in files {
            guard remaining > target else { break }
            if remove(key) { remaining -= bytes }
        }
        return remaining
    }
    /// What `trim` removes: nothing within the limit, else the oldest down to three quarters.
    static func trimmed<Key>(_ files: [(Key, Int64, Date)], limit: Int64) -> [Key] {
        var sorted = files
        var removed: [Key] = []
        _ = evict(&sorted, total: files.reduce(Int64(0)) { $0 + $1.1 }, limit: limit) { removed.append($0); return true }
        return removed
    }
}
