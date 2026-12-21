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
    init(master: SymmetricKey) {
        sealing = KeyDerivation.hkdf(master, salt: Data(), info: "FileManager/thumbnails/seal/v1")
        naming = KeyDerivation.hkdf(master, salt: Data(), info: "FileManager/thumbnails/names/v1")
    }
    /// 32 hex digits, the same for the same text in the same library.
    public func name(_ text: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: naming).prefix(16).map { String(format: "%02x", $0) }.joined()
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
        case .sealed(let sealer): return "p-" + sealer.name("library")
        }
    }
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
    private var access: [URL: Date] = [:]
    private func touched(_ url: URL) {
        if access.count >= 32_768 { access.removeAll(keepingCapacity: true) }
        access[url] = Date()
    }
    public let limit: Int64

    public init(root: URL, limit: Int64 = 1_536 * 1_048_576) { self.root = root; self.limit = max(0, limit) }

    private static let magic: [UInt8] = Array("FMT1".utf8)
    static let maximumParts = 256
    static let maximumBytes = 64 * 1_048_576

    // MARK: Container

    /// Long presentation paths must not collide merely because their first
    /// 1024 bytes match. Existing short variants remain readable.
    static func variantBytes(_ variant: String) -> [UInt8] {
        if variant.utf8.count <= 1024 { return Array(variant.utf8) }
        return Array(("sha256:" + SHA256.hash(data: Data(variant.utf8)).map { String(format: "%02x", $0) }.joined()).utf8)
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

    func directory(_ space: ThumbnailSpace, item: String) -> URL {
        let name: String
        switch space {
        case .shared: name = Self.digest(item)
        case .sealed(let sealer): name = sealer.name("item|" + item)
        }
        return root.appendingPathComponent(space.directory, isDirectory: true).appendingPathComponent(name, isDirectory: true)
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
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The stored frames of `key`, or nil when missing, of another variant, or damaged.
    public func read(_ key: ThumbnailSlot, in space: ThumbnailSpace) -> [Data]? {
        let url = file(space, key)
        guard let result = readSlot(key, in: space) else { return nil }
        lock.withLock { touched(url) }
        return result
    }
    private func readSlot(_ key: ThumbnailSlot, in space: ThumbnailSpace) -> [Data]? {
        let url = file(space, key)
        guard let stamp = try? FileSystemSupport.Stamp(url),
              stamp.length <= UInt64(Self.maximumBytes + 64),
              let stored = try? BoundedIO.read(url, limit: Self.maximumBytes + 64) else { return nil }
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
            if readSlot(key, in: space) == parts { touched(url); return }
            var data = Self.pack(parts, variant: key.variant)
            if case .sealed(let sealer) = space {
                guard let sealed = try? sealer.seal(data, label: url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent) else { return }
                data = sealed
            }
            guard !Task.isCancelled else { return }
            if estimatedBytes == nil { estimatedBytes = entries().reduce(0) { $0 + $1.size } }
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
    /// Removes the items of a private library that are not in `items` (deleted since).
    public func sweep(keeping items: Set<String>, in space: ThumbnailSpace) {
        let kept = Set(items.map { directory(space, item: $0).lastPathComponent })
        let folder = root.appendingPathComponent(space.directory, isDirectory: true)
        lock.withLock {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names where !kept.contains(name) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }
    /// Every rendered image of every library. Choices are kept with the files, not here.
    public func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: root)
            estimatedBytes = FileManager.default.fileExists(atPath: root.path) ? nil : 0
            access.removeAll()
        }
    }

    // MARK: Size

    struct Entry { let url: URL; let size: Int64; let date: Date }
    private func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var result: [Entry] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            result.append(Entry(url: url, size: Int64(values.fileSize ?? 0), date: values.contentModificationDate ?? .distantPast))
        }
        return result
    }
    /// Bytes on disk.
    public func size() -> Int64 {
        lock.withLock {
            let total = entries().reduce(Int64(0)) { $0 + $1.size }
            estimatedBytes = total; return total
        }
    }
    /// Above the limit, removes the least recently used files. Recency is never written.
    public func trim() { lock.withLock { trimLocked() } }
    private func trimLocked() {
        let all = entries()
        var total = all.reduce(Int64(0)) { $0 + $1.size }
        let sizes = Dictionary(all.map { ($0.url, $0.size) }, uniquingKeysWith: { first, _ in first })
        for url in Self.trimmed(all.map { ($0.url, $0.size, access[$0.url] ?? $0.date) }, limit: limit) {
            do {
                try FileManager.default.removeItem(at: url)
                total -= sizes[url] ?? 0
                access.removeValue(forKey: url)
                let folder = url.deletingLastPathComponent()
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? FileManager.default.removeItem(at: folder) }
            } catch { /* conservative: failed removal still counts */ }
        }
        estimatedBytes = max(0, total)
    }
    /// What `trim` removes: nothing within the limit, else the oldest down to three quarters.
    static func trimmed<Key>(_ files: [(Key, Int64, Date)], limit: Int64) -> [Key] {
        var total = files.reduce(Int64(0)) { $0 + $1.1 }
        guard total > limit else { return [] }
        let target = limit / 4 * 3
        var removed: [Key] = []
        for file in files.sorted(by: { $0.2 < $1.2 }) where total > target { removed.append(file.0); total -= file.1 }
        return removed
    }
}
