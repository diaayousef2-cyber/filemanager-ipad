import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Where a download collects its bytes in order: a plain file for the public library, or
/// authenticated encrypted records for the private one. Appends are buffered in memory and
/// reach the disk a megabyte at a time; `commit` makes everything so far durable and returns
/// the length a checkpoint may claim.
public protocol TransferSpool: AnyObject, Sendable {
    var length: Int64 { get }
    func append(_ data: Data) throws
    @discardableResult func commit() throws -> Int64
    /// Drops everything after `length` (a checkpoint's committed length).
    func truncate(to length: Int64) throws
    /// The bytes from the start, in order (after a `commit`).
    func reader() throws -> MediaByteSource
    func close()
}

public final class PlainSpool: TransferSpool, @unchecked Sendable {
    private let url: URL, lock = NSLock()
    private var handle: FileHandle?
    private var buffer = Data(), written: Int64 = 0
    private var dirty = false, needsDirectorySync = false
    /// Why writing failed. Nothing may be written after it, and everyone who asks learns the real reason.
    private var failure: Error?
    public var length: Int64 { lock.withLock { written + Int64(buffer.count) } }
    public init(url: URL) throws {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
            needsDirectorySync = true
        }
        let original = try FileSystemSupport.Stamp(url), opened = try FileHandle(forWritingTo: url)
        do {
            #if canImport(Darwin) || canImport(Glibc)
            guard try FileSystemSupport.Stamp(descriptor: opened.fileDescriptor).sameContent(as: original) else { throw FMError.conflict }
            #endif
            guard try FileSystemSupport.Stamp(url).sameContent(as: original) else { throw FMError.conflict }
            let end = try opened.seekToEnd()
            guard end <= 1 << 40 else { throw FMError.tooLarge }
            written = Int64(end); handle = opened
        } catch { try? opened.close(); throw error }
    }
    public func append(_ data: Data) throws {
        try lock.withLock {
            guard let handle, failure == nil else { throw failure ?? FMError.locked }
            guard Int64(data.count) <= (1 << 40) - written - Int64(buffer.count) else { throw FMError.tooLarge }
            guard !data.isEmpty else { return }
            dirty = true
            if data.count >= 1_048_576 {
                try flush()
                do { try StorageFaults.pass(.write(url)); try handle.write(contentsOf: data) } catch { failure = error; throw error }
                written += Int64(data.count)
            } else {
                buffer.append(data)
                if buffer.count >= 1_048_576 { try flush() }
            }
        }
    }
    private func flush() throws {
        guard let handle, !buffer.isEmpty else { return }
        do { try StorageFaults.pass(.write(url)); try handle.write(contentsOf: buffer) } catch { failure = error; throw error }
        written += Int64(buffer.count)
        let keep = buffer.count <= 1_048_576
        buffer.removeAll(keepingCapacity: keep)
    }
    public func commit() throws -> Int64 {
        try lock.withLock {
            guard let handle, failure == nil else { throw failure ?? FMError.locked }
            if dirty { try flush(); try FileSystemSupport.synchronize(handle, at: url, .ordered); dirty = false }
            if needsDirectorySync { try FileSystemSupport.synchronizeDirectory(url.deletingLastPathComponent()); needsDirectorySync = false }
            return written
        }
    }
    public func truncate(to length: Int64) throws {
        try lock.withLock {
            guard let handle, failure == nil else { throw failure ?? FMError.locked }
            guard length >= 0, length <= written + Int64(buffer.count) else { throw FMError.invalidData }
            if length == written + Int64(buffer.count) { return }
            dirty = true
            if length >= written { buffer = Data(buffer.prefix(Int(length - written))); return }
            buffer = Data()
            do { try handle.truncate(atOffset: UInt64(length)); try handle.seek(toOffset: UInt64(length)); written = length }
            catch { failure = error; throw error }
        }
    }
    public func reader() throws -> MediaByteSource {
        let limit = try commit()
        return LimitedSource(try FileByteSource(url: url), limit: limit)
    }
    public func close() { lock.withLock { buffer = Data(); try? handle?.close(); handle = nil } }
}

/// Full authenticated slots are immutable until rollback; the acknowledged partial
/// slot lives in a separate atomically published checkpoint, never overwritten in place.
public final class SealedSpool: TransferSpool, @unchecked Sendable {
    public static let block = 1_048_576
    static let slot = 4 + 12 + block + 16
    private static let maximumLength: Int64 = 1 << 40
    private let url: URL, checkpoint: URL, identity: Data
    private let lock = NSLock()
    private var key: SymmetricKey?, handle: FileHandle?
    private var slots: Int64 = 0, tail = Data()
    private var dirty = false
    /// Why writing failed. Nothing may be written after it, and everyone who asks learns the real reason.
    private var failure: Error?
    private var revision: UInt64 = 0
    private var logicalLength: Int64 { slots * Int64(Self.block) + Int64(tail.count) }
    public var length: Int64 { lock.withLock { logicalLength } }
    public init(url: URL, key: SymmetricKey, identity: UUID, committedLength: Int64? = nil) throws {
        self.url = url; self.checkpoint = url.appendingPathExtension("tail"); self.key = key
        var raw = identity.uuid
        self.identity = withUnsafeBytes(of: &raw) { Data($0) }
        if let committedLength, !(0...Self.maximumLength).contains(committedLength) { throw FMError.invalidData }
        if !FileManager.default.fileExists(atPath: url.path) {
            guard committedLength == nil || committedLength == 0,
                  try FileSystemSupport.Stamp.existing(checkpoint) == nil,
                  FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        let original = try FileSystemSupport.Stamp(url), opened = try FileHandle(forUpdating: url)
        handle = opened
        do {
            #if canImport(Darwin) || canImport(Glibc)
            guard try FileSystemSupport.Stamp(descriptor: opened.fileDescriptor).sameContent(as: original) else { throw FMError.conflict }
            #endif
            guard try FileSystemSupport.Stamp(url).sameContent(as: original) else { throw FMError.conflict }
            let size = try opened.seekToEnd()
            guard size <= UInt64(Self.maximumLength / Int64(Self.block) + 1) * UInt64(Self.slot) else { throw FMError.tooLarge }
            if try FileSystemSupport.Stamp.existing(checkpoint) != nil {
                let marker = try BoundedIO.read(checkpoint, limit: Self.block + 36)
                guard marker.count >= 36 else { throw FMError.invalidData }
                let index = marker.prefix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                guard index <= UInt64(Self.maximumLength / Int64(Self.block)), index * UInt64(Self.slot) <= size else { throw FMError.invalidData }
                slots = Int64(index)
                tail = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(marker.dropFirst(8))), using: key, authenticating: markerAAD(slots))
                guard tail.count < Self.block, logicalLength <= Self.maximumLength else { throw FMError.invalidData }
                if slots > 0, try readSlot(slots - 1).count != Self.block { throw FMError.invalidData }
            } else if committedLength != 0, size > 0 {
                let count = Int64((size + UInt64(Self.slot) - 1) / UInt64(Self.slot))
                let last = try readSlot(count - 1)
                if last.count == Self.block { slots = count } else { slots = count - 1; tail = last }
                guard logicalLength <= Self.maximumLength else { throw FMError.invalidData }
                dirty = true
            } else if size > 0 { dirty = true }
            if let committedLength {
                guard committedLength <= logicalLength else { throw FMError.invalidData }
                if committedLength < logicalLength { try truncate(to: committedLength) }
            }
            if dirty { _ = try commit() }
        } catch { try? opened.close(); handle = nil; throw error }
    }
    private func aad(_ index: Int64) -> Data {
        var data = identity, little = UInt64(index).littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        return data
    }
    private func markerAAD(_ index: Int64) -> Data { aad(index) + Data("FileManager/spool-tail/v2".utf8) }
    private func readSlot(_ index: Int64) throws -> Data {
        guard let handle, let key, failure == nil else { throw failure ?? FMError.locked }
        try handle.seek(toOffset: UInt64(index) * UInt64(Self.slot))
        let head = try BoundedIO.readUpTo(handle, count: 4)
        guard head.count == 4 else { throw FMError.invalidData }
        let length = Int(head[head.startIndex]) << 24 | Int(head[head.startIndex+1]) << 16 | Int(head[head.startIndex+2]) << 8 | Int(head[head.startIndex+3])
        guard (1...Self.block).contains(length) else { throw FMError.invalidData }
        let box = try BoundedIO.readUpTo(handle, count: 28+length)
        guard box.count == 28+length else { throw FMError.invalidData }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key, authenticating: aad(index))
    }
    private func writeSlot(_ index: Int64, _ plain: Data) throws {
        guard let handle, let key, failure == nil else { throw failure ?? FMError.locked }
        guard plain.count == Self.block, let combined = try AES.GCM.seal(plain, using: key, authenticating: aad(index)).combined else { throw FMError.invalidData }
        var record = Data([UInt8(plain.count >> 24 & 0xFF), UInt8(plain.count >> 16 & 0xFF), UInt8(plain.count >> 8 & 0xFF), UInt8(plain.count & 0xFF)])
        record.append(combined)
        try handle.seek(toOffset: UInt64(index) * UInt64(Self.slot))
        try StorageFaults.pass(.write(url))
        try handle.write(contentsOf: record)
    }
    public func append(_ data: Data) throws {
        try lock.withLock {
            guard handle != nil, key != nil, failure == nil else { throw failure ?? FMError.locked }
            guard Int64(data.count) <= Self.maximumLength-logicalLength else { throw FMError.tooLarge }
            guard !data.isEmpty else { return }
            revision &+= 1
            do {
                var position = data.startIndex
                while position < data.endIndex {
                    let amount = min(Self.block-tail.count, data.endIndex-position)
                    tail.append(data[position..<(position+amount)]); dirty = true; position += amount
                    if tail.count == Self.block {
                        try writeSlot(slots, tail); slots += 1; tail.removeAll(keepingCapacity: true)
                    }
                }
            } catch { failure = error; throw error }
        }
    }
    private func commitLocked() throws -> Int64 {
        guard let handle, let key, failure == nil else { throw failure ?? FMError.locked }
        if dirty {
            do {
                try FileSystemSupport.synchronize(handle, at: url, .ordered)
                guard let sealed = try AES.GCM.seal(tail, using: key, authenticating: markerAAD(slots)).combined else { throw FMError.invalidData }
                var index = UInt64(slots).littleEndian
                var marker = withUnsafeBytes(of: &index) { Data($0) }; marker.append(sealed)
                try FileSystemSupport.publish(marker, to: checkpoint, replacing: true, durability: .ordered, protection: .completeFileProtectionUntilFirstUserAuthentication)
                try FileSystemSupport.synchronizeDirectory(url.deletingLastPathComponent())
                let end = UInt64(slots) * UInt64(Self.slot)
                if try handle.seekToEnd() > end { try handle.truncate(atOffset: end); try FileSystemSupport.synchronize(handle, at: url, .ordered) }
                dirty = false
            } catch { failure = error; throw error }
        }
        return logicalLength
    }
    public func commit() throws -> Int64 { try lock.withLock { try commitLocked() } }
    public func truncate(to length: Int64) throws {
        try lock.withLock {
            guard handle != nil, key != nil, failure == nil else { throw failure ?? FMError.locked }
            guard length >= 0, length <= logicalLength else { throw FMError.invalidData }
            if length == logicalLength { return }
            let keep = length/Int64(Self.block), rest = Int(length%Int64(Self.block))
            if keep < slots { tail = rest > 0 ? Data(try readSlot(keep).prefix(rest)) : Data(); slots = keep }
            else { tail = Data(tail.prefix(rest)) }
            revision &+= 1; dirty = true
            // Commit the rollback before overwriting any discarded full slot.
            _ = try commitLocked()
        }
    }
    public func reader() throws -> MediaByteSource {
        try lock.withLock {
            _ = try commitLocked()
            return Reader(self, slots: slots, tail: tail, revision: revision)
        }
    }
    public func close() { revoke() }
    public func revoke() { lock.withLock { key = nil; tail = Data(); try? handle?.close(); handle = nil } }
    private final class Reader: MediaByteSource {
        private let spool: SealedSpool, count: Int64, revision: UInt64
        private var lastTail: Data, index: Int64 = 0, buffer = Data(), cursor = 0
        init(_ spool: SealedSpool, slots: Int64, tail: Data, revision: UInt64) {
            self.spool = spool; count = slots; lastTail = tail; self.revision = revision
        }
        func read(_ amount: Int) throws -> Data {
            guard amount >= 0 else { throw FMError.invalidData }
            return try spool.lock.withLock {
                guard spool.key != nil, spool.handle != nil, spool.failure == nil else { lastTail = Data(); buffer = Data(); throw spool.failure ?? FMError.locked }
                guard spool.revision == revision else { throw FMError.conflict }
                var result = Data()
                while result.count < amount {
                    if cursor == buffer.count {
                        // A consumed record must stay consumed even at EOF or if the
                        // next record fails authentication. Never rewind stale bytes.
                        buffer = Data()
                        cursor = 0
                        if index < count {
                            let next = try spool.readSlot(index)
                            guard next.count == SealedSpool.block else { throw FMError.invalidData }
                            buffer = next
                            index += 1
                        } else if !lastTail.isEmpty { buffer = lastTail; lastTail = Data() }
                        else { break }
                    }
                    let take = min(amount-result.count, buffer.count-cursor)
                    let start = buffer.startIndex + cursor
                    result.append(buffer[start..<(start+take)]); cursor += take
                }
                return result
            }
        }
    }
}

/// At most `limit` bytes of another source.
public final class LimitedSource: MediaByteSource {
    private let source: MediaByteSource
    private var left: Int64
    public init(_ source: MediaByteSource, limit: Int64) { self.source = source; left = max(0, limit) }
    public func read(_ count: Int) throws -> Data {
        guard left > 0 else { return Data() }
        let data = try source.read(Int(min(Int64(count), left)))
        left -= Int64(data.count)
        return data
    }
}

/// The keys of one vault file (derived from the library key and the file's identity), so a
/// download can start writing as soon as it learns the length.
public struct CryptoBlobKeys: @unchecked Sendable {
    public let id: UUID
    let payload: SymmetricKey
    let header: SymmetricKey
    init(id: UUID, master: SymmetricKey) {
        let salt = KeyDerivation.uuidBytes(id)
        self.id = id
        payload = CryptoReader.derive(master, salt: salt); header = CryptoReader.derive(master, salt: salt, purpose: "header")
    }
}

/// A vault file written in place in random order, one 1 MiB record at a time, in the format
/// `CryptoReader` reads (see `CryptoFile.swift`). The full length is fixed at creation; records not
/// yet written are zeros and fail authentication until they are.
public final class CryptoBlobWriter: @unchecked Sendable {
    public let size: UInt64
    public let id: UUID
    private let url: URL
    private let header: Data
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var handle: FileHandle?
    public static var chunkSize: Int { CryptoReader.chunkSize }

    public var chunks: Int { Int((size + UInt64(Self.chunkSize) - 1) / UInt64(Self.chunkSize)) }

    /// Opens (or with `create`, makes) the partial file at `url` for `size` bytes.
    public init(url: URL, keys: CryptoBlobKeys, size: UInt64, create: Bool) throws {
        guard size > 0, size <= 1 << 40 else { throw FMError.tooLarge }
        self.size = size; id = keys.id; self.url = url
        header = CryptoReader.header(size: size, id: keys.id)
        let mac = Data(HMAC<SHA256>.authenticationCode(for: header, using: keys.header))
        let total = CryptoReader.encryptedLength(size)
        if create {
            if try FileSystemSupport.Stamp.existing(url) != nil { try FileManager.default.removeItem(at: url) }
            guard FileManager.default.createFile(atPath: url.path, contents: header + mac, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        _ = try FileSystemSupport.Stamp(url)
        let opened = try FileHandle(forUpdating: url)
        let existing = try BoundedIO.readUpTo(opened, count: 64)
        guard existing == header + mac else { try? opened.close(); throw FMError.invalidData }
        if try opened.seekToEnd() != total { try opened.truncate(atOffset: total) }
        handle = opened
        key = keys.payload
    }

    /// The plain length of chunk `index`.
    public func length(of index: Int) -> Int {
        guard index >= 0, index < chunks else { return 0 }
        let start = UInt64(index) * UInt64(Self.chunkSize)
        return Int(min(UInt64(Self.chunkSize), size - start))
    }
    public func write(chunk index: Int, _ plain: Data) throws { try store(chunk: index, seal(chunk: index, plain)) }
    /// Encrypts one chunk. Several may be sealed at once; only `store` waits for the file.
    func seal(chunk index: Int, _ plain: Data) throws -> Data {
        guard let key = lock.withLock({ key }) else { throw FMError.locked }
        guard index >= 0, index < chunks, plain.count == length(of: index) else { throw FMError.invalidData }
        return try KeyDerivation.seal(plain, key: key, aad: CryptoReader.aad(header, UInt64(index)))
    }
    func store(chunk index: Int, _ record: Data) throws {
        guard index >= 0, index < chunks, record.count == length(of: index) + 28 else { throw FMError.invalidData }
        try lock.withLock {
            guard let handle, key != nil else { throw FMError.locked }
            try handle.seek(toOffset: 64 + UInt64(index) * UInt64(Self.chunkSize + 28))
            try handle.write(contentsOf: record)
        }
    }
    /// The plain bytes of chunk `index`, or nil when it was never written (or is damaged).
    public func read(chunk index: Int) throws -> Data? {
        guard index >= 0, index < chunks else { throw FMError.invalidData }
        let (key, record) = try lock.withLock { () -> (SymmetricKey, Data) in
            guard let handle, let key = self.key else { throw FMError.locked }
            try handle.seek(toOffset: 64 + UInt64(index) * UInt64(Self.chunkSize + 28))
            return (key, try BoundedIO.readUpTo(handle, count: length(of: index) + 28))
        }
        guard record.count == length(of: index) + 28 else { return nil }
        return try? KeyDerivation.open(record, key: key, aad: CryptoReader.aad(header, UInt64(index)))
    }
    public func synchronize() throws {
        try lock.withLock {
            guard let handle else { throw FMError.locked }
            try FileSystemSupport.synchronizeData(handle, at: url)
        }
    }
    public func revoke() { lock.withLock { key = nil; try? handle?.close(); handle = nil } }
}
