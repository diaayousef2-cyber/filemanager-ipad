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
    private let url: URL
    private let lock = NSLock()
    private var handle: FileHandle?
    private var buffer = Data()
    private var written: Int64 = 0
    public var length: Int64 { lock.withLock { written + Int64(buffer.count) } }

    public init(url: URL) throws {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        let handle = try FileHandle(forWritingTo: url)
        written = Int64(try handle.seekToEnd())
        self.handle = handle
    }
    public func append(_ data: Data) throws {
        try lock.withLock {
            guard handle != nil else { throw FMError.locked }
            buffer.append(data)
            if buffer.count >= 1_048_576 { try flush() }
        }
    }
    private func flush() throws {
        guard let handle, !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        written += Int64(buffer.count)
        buffer.removeAll(keepingCapacity: true)
    }
    public func commit() throws -> Int64 {
        try lock.withLock {
            guard let handle else { throw FMError.locked }
            try flush()
            try handle.synchronize()
            return written
        }
    }
    public func truncate(to length: Int64) throws {
        try lock.withLock {
            try flush()
            guard let handle, length >= 0, length <= written else { throw FMError.invalidData }
            try handle.truncate(atOffset: UInt64(length))
            try handle.seek(toOffset: UInt64(length))
            written = length
        }
    }
    public func reader() throws -> MediaByteSource {
        let limit = try commit()
        return LimitedSource(try FileByteSource(url: url), limit: limit)
    }
    public func close() { lock.withLock { try? flush(); try? handle?.close(); handle = nil } }
}

/// Encrypted spool: fixed slots of `4 + 12 + 1 MiB + 16` bytes, each `[plain length][AES-GCM box]`
/// bound to the spool's identity and the slot number. The last slot may be partial and is
/// rewritten (with a fresh nonce) as it grows.
public final class SealedSpool: TransferSpool, @unchecked Sendable {
    public static let block = 1_048_576
    static let slot = 4 + 12 + block + 16
    private let url: URL
    private let identity: Data
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var handle: FileHandle?
    /// Complete slots written.
    private var slots: Int64 = 0
    /// Bytes after the last complete slot, in memory.
    private var tail = Data()
    private var dirty = false
    public var length: Int64 { lock.withLock { slots * Int64(Self.block) + Int64(tail.count) } }

    /// Opens or creates the spool. An existing file's committed length is read back.
    public init(url: URL, key: SymmetricKey, identity: UUID) throws {
        self.url = url; self.key = key
        var raw = identity.uuid
        self.identity = withUnsafeBytes(of: &raw) { Data($0) }
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        _ = try FileSystemSupport.Stamp(url)
        handle = try FileHandle(forUpdating: url)
        let size = Int64(try handle?.seekToEnd() ?? 0)
        let count = (size + Int64(Self.slot) - 1) / Int64(Self.slot)
        if count > 0 {
            let last = try readSlot(count - 1)
            if last.count == Self.block { slots = count } else { slots = count - 1; tail = last }
        }
    }

    private func aad(_ index: Int64) -> Data {
        var data = identity
        var little = UInt64(index).littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        return data
    }
    private func readSlot(_ index: Int64) throws -> Data {
        guard let handle, let key else { throw FMError.locked }
        try handle.seek(toOffset: UInt64(index) * UInt64(Self.slot))
        guard let head = try handle.read(upToCount: 4), head.count == 4 else { throw FMError.invalidData }
        let length = Int(head[head.startIndex]) << 24 | Int(head[head.startIndex + 1]) << 16 | Int(head[head.startIndex + 2]) << 8 | Int(head[head.startIndex + 3])
        guard (1...Self.block).contains(length), let box = try handle.read(upToCount: 28 + length), box.count == 28 + length else { throw FMError.invalidData }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key, authenticating: aad(index))
    }
    private func writeSlot(_ index: Int64, _ plain: Data) throws {
        guard let handle, let key else { throw FMError.locked }
        guard let combined = try AES.GCM.seal(plain, using: key, authenticating: aad(index)).combined else { throw FMError.invalidData }
        var record = Data([UInt8(plain.count >> 24 & 0xFF), UInt8(plain.count >> 16 & 0xFF), UInt8(plain.count >> 8 & 0xFF), UInt8(plain.count & 0xFF)])
        record.append(combined)
        try handle.seek(toOffset: UInt64(index) * UInt64(Self.slot))
        try handle.write(contentsOf: record)
    }
    public func append(_ data: Data) throws {
        try lock.withLock {
            guard handle != nil, key != nil else { throw FMError.locked }
            var position = data.startIndex
            while position < data.endIndex {
                let amount = min(Self.block - tail.count, data.endIndex - position)
                tail.append(data[position..<(position + amount)])
                dirty = true
                position += amount
                if tail.count == Self.block {
                    try writeSlot(slots, tail)
                    slots += 1
                    tail.removeAll(keepingCapacity: true)
                }
            }
        }
    }
    public func commit() throws -> Int64 {
        try lock.withLock {
            guard let handle, key != nil else { throw FMError.locked }
            if dirty {
                if !tail.isEmpty { try writeSlot(slots, tail) }
                // Only a rollback needs to shorten the file.
                let end = UInt64(slots) * UInt64(Self.slot) + UInt64(tail.isEmpty ? 0 : 32 + tail.count)
                if try handle.seekToEnd() > end { try handle.truncate(atOffset: end) }
                try handle.synchronize()
                dirty = false
            }
            return slots * Int64(Self.block) + Int64(tail.count)
        }
    }
    public func truncate(to length: Int64) throws {
        try lock.withLock {
            guard handle != nil, key != nil else { throw FMError.locked }
            let current = slots * Int64(Self.block) + Int64(tail.count)
            guard length >= 0, length <= current else { throw FMError.invalidData }
            if length == current { return }
            let keep = length / Int64(Self.block), rest = Int(length % Int64(Self.block))
            if keep < slots {
                tail = rest > 0 ? try readSlot(keep).prefix(rest) : Data()
                slots = keep
            } else {
                tail = tail.prefix(rest)
            }
            dirty = true
        }
    }
    public func reader() throws -> MediaByteSource {
        let size = try commit()
        return Reader(self, slots: (size + Int64(Self.block) - 1) / Int64(Self.block))
    }
    public func close() { lock.withLock { try? handle?.close(); handle = nil } }
    /// Forgets the key: nothing more can be read or written.
    public func revoke() { lock.withLock { key = nil; tail = Data(); try? handle?.close(); handle = nil } }

    private final class Reader: MediaByteSource {
        private let spool: SealedSpool
        private let count: Int64
        private var index: Int64 = 0
        private var buffer = Data()
        init(_ spool: SealedSpool, slots: Int64) { self.spool = spool; count = slots }
        func read(_ amount: Int) throws -> Data {
            guard amount >= 0 else { throw FMError.invalidData }
            return try spool.lock.withLock {
                guard spool.key != nil, spool.handle != nil else { throw FMError.locked }
                return try pull(amount)
            }
        }
        private func pull(_ amount: Int) throws -> Data {
            var result = Data()
            while result.count < amount {
                if buffer.isEmpty {
                    guard index < count else { break }
                    buffer = try spool.readSlot(index)
                    index += 1
                }
                let take = min(amount - result.count, buffer.count)
                result.append(buffer.prefix(take))
                buffer.removeFirst(take)
            }
            return result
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
}

/// A vault file written in place in random order, one 1 MiB record at a time, in the format
/// `CryptoReader` reads (see `CryptoFile.swift`). The full length is fixed at creation; records not
/// yet written are zeros and fail authentication until they are.
public final class CryptoBlobWriter: @unchecked Sendable {
    public let size: UInt64
    public let id: UUID
    private let header: Data
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var handle: FileHandle?
    public static var chunkSize: Int { CryptoReader.chunkSize }

    public var chunks: Int { Int((size + UInt64(Self.chunkSize) - 1) / UInt64(Self.chunkSize)) }

    /// Opens (or with `create`, makes) the partial file at `url` for `size` bytes.
    public init(url: URL, keys: CryptoBlobKeys, size: UInt64, create: Bool) throws {
        guard size > 0, size <= 1 << 40 else { throw FMError.tooLarge }
        self.size = size; id = keys.id
        var headerBytes = Data("FMV1".utf8)
        var chunk = UInt32(CryptoReader.chunkSize).littleEndian, length = size.littleEndian
        withUnsafeBytes(of: &chunk) { headerBytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &length) { headerBytes.append(contentsOf: $0) }
        var uuid = keys.id.uuid
        withUnsafeBytes(of: &uuid) { headerBytes.append(contentsOf: $0) }
        header = headerBytes
        let mac = Data(HMAC<SHA256>.authenticationCode(for: header, using: keys.header))
        let count = (size + UInt64(CryptoReader.chunkSize) - 1) / UInt64(CryptoReader.chunkSize)
        let total = 64 + size + count * 28
        if create {
            if try FileSystemSupport.Stamp.existing(url) != nil { try FileManager.default.removeItem(at: url) }
            guard FileManager.default.createFile(atPath: url.path, contents: header + mac, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        _ = try FileSystemSupport.Stamp(url)
        let opened = try FileHandle(forUpdating: url)
        let existing = try opened.read(upToCount: 64) ?? Data()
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
    public func write(chunk index: Int, _ plain: Data) throws {
        try lock.withLock {
            guard let handle, let key else { throw FMError.locked }
            guard index >= 0, index < chunks, plain.count == length(of: index) else { throw FMError.invalidData }
            guard let combined = try AES.GCM.seal(plain, using: key, authenticating: CryptoReader.aad(header, UInt64(index))).combined else { throw FMError.invalidData }
            try handle.seek(toOffset: 64 + UInt64(index) * UInt64(Self.chunkSize + 28))
            try handle.write(contentsOf: combined)
        }
    }
    /// The plain bytes of chunk `index`, or nil when it was never written (or is damaged).
    public func read(chunk index: Int) throws -> Data? {
        try lock.withLock {
            guard let handle, let key else { throw FMError.locked }
            guard index >= 0, index < chunks else { throw FMError.invalidData }
            try handle.seek(toOffset: 64 + UInt64(index) * UInt64(Self.chunkSize + 28))
            guard let record = try handle.read(upToCount: length(of: index) + 28), record.count == length(of: index) + 28 else { return nil }
            return try? AES.GCM.open(AES.GCM.SealedBox(combined: record), using: key, authenticating: CryptoReader.aad(header, UInt64(index)))
        }
    }
    public func synchronize() throws {
        try lock.withLock {
            guard let handle else { throw FMError.locked }
            try handle.synchronize()
        }
    }
    public func revoke() { lock.withLock { key = nil; try? handle?.close(); handle = nil } }
}
