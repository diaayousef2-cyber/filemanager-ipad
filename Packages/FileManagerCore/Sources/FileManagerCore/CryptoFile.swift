import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import CGuard

/// One MiB independently authenticated records allow bounded-memory random access.
/// Header and record index are authenticated, preventing reordering and truncation.
///
/// `domain` separates key families that share the format: file content uses "blob";
/// the vault's inventory snapshot uses "inventory", so a file's ciphertext can never be
/// accepted as an inventory.
public final class CryptoReader: @unchecked Sendable {
    private let handle: FileHandle
    private let sourceURL: URL
    public let openingRevision: DuplicateFileStamp
    private let mutex = NSLock()
    private var key: SymmetricKey?
    private struct CachedRecord {
        let index: UInt64
        let bytes: Data
    }
    private var currentRecord: CachedRecord?
    private var otherHead: CachedRecord?
    private let header: Data
    public let size: UInt64
    /// The storage UUID bound into the header.
    public let id: UUID
    public static let chunkSize = 1_048_576

    public init(url: URL, master: SymmetricKey, expectedID: UUID? = nil, domain: String = "blob") throws {
        sourceURL = url; openingRevision = try DuplicateFileStamp(url)
        let openedHandle = try FileHandle(forReadingFrom: url); handle = openedHandle
        var accepted = false
        defer { if !accepted { try? openedHandle.close() } }
        let raw = try BoundedIO.readUpTo(handle, count: 64)
        guard raw.count == 64 else { throw FMError.invalidData }
        header = Data(raw.prefix(32))
        var chunk: UInt32 = 0, plainSize: UInt64 = 0
        guard header.withUnsafeBytes({ fm_parse_header($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &chunk, &plainSize) }) == 1 else { throw FMError.invalidData }
        var raw16: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let idBytes = raw.subdata(in: 16..<32)
        withUnsafeMutableBytes(of: &raw16) { $0.copyBytes(from: idBytes) }
        id = UUID(uuid: raw16)
        if let expectedID, expectedID != id { throw FMError.invalidData }
        let fileKey = Self.derive(master, salt: header.suffix(16), domain: domain)
        let headerKey = Self.derive(master, salt: header.suffix(16), purpose: "header", domain: domain)
        guard HMAC<SHA256>.isValidAuthenticationCode(raw.suffix(32), authenticating: header, using: headerKey) else { throw FMError.invalidData }
        size = plainSize; key = fileKey
        let count = (size + UInt64(Self.chunkSize) - 1) / UInt64(Self.chunkSize)
        let expected = 64 + size + count * 28
        guard try handle.seekToEnd() == expected else { throw FMError.invalidData }
        guard openingRevision.matches(url, descriptor: handle.fileDescriptor) else { throw FMError.conflict }
        accepted = true
    }
    /// Strong scan-only witness. Other reads do not incur descriptor or path-stat traffic.
    public func stillMatchesScan(_ stamp: DuplicateFileStamp) -> Bool {
        mutex.lock(); defer { mutex.unlock() }
        return key != nil && stamp == openingRevision && stamp.matches(sourceURL, descriptor: handle.fileDescriptor)
    }
    deinit { try? handle.close() }
    public func revoke() {
        mutex.lock(); defer { mutex.unlock() }
        key = nil; currentRecord = nil; otherHead = nil; try? handle.close()
    }

    /// A sequential consumer needs one record. Alternating seek heads (e.g.,
    /// an AV asset loader and VLC) otherwise decrypt the same two MiB for
    /// every tiny read. Keep a second slot only on a nonsequential miss.
    /// Called under mutex; both cached values have already been authenticated.
    private func record(_ index: UInt64, key: SymmetricKey) throws -> Data {
        if let currentRecord, currentRecord.index == index { return currentRecord.bytes }
        if let alternate = otherHead, alternate.index == index {
            otherHead = currentRecord; currentRecord = alternate
            return alternate.bytes
        }
        var fileOffset: UInt64 = 0, plainLength: UInt32 = 0
        guard fm_chunk_range(size, UInt32(Self.chunkSize), index, &fileOffset, &plainLength) == 1 else { throw FMError.invalidData }
        try handle.seek(toOffset: fileOffset)
        let bytes = try BoundedIO.readUpTo(handle, count: Int(plainLength) + 28)
        guard bytes.count == Int(plainLength) + 28 else { throw FMError.invalidData }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: Self.aad(header, index))
        otherHead = currentRecord.flatMap { $0.index + 1 == index ? nil : $0 }
        currentRecord = CachedRecord(index: index, bytes: plain)
        return plain
    }

    /// Direct bounded fill for a single VLC pull. When straddling a record,
    /// authenticate *both* records before touching the caller's buffer.
    public func read(offset: UInt64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) throws -> Int {
        mutex.lock(); defer { mutex.unlock() }
        guard let key else { throw FMError.locked }
        guard offset <= size, (0...Self.chunkSize).contains(count) else { throw FMError.tooLarge }
        let length = Int(min(UInt64(count), size - offset))
        guard length > 0 else { return 0 }
        let index = offset / UInt64(Self.chunkSize)
        let first = try record(index, key: key)
        let local = Int(offset % UInt64(Self.chunkSize)), n = min(first.count - local, length)
        let rest = length - n
        let second = rest > 0 ? try record(index + 1, key: key) : nil
        first.copyBytes(to: UnsafeMutableBufferPointer(start: buffer, count: n), from: local..<(local + n))
        if let second {
            second.copyBytes(to: UnsafeMutableBufferPointer(start: buffer + n, count: rest), from: 0..<rest)
        }
        return length
    }
    public func read(offset: UInt64, count: Int) throws -> Data {
        mutex.lock(); defer { mutex.unlock() }
        guard let key else { throw FMError.locked }
        guard offset <= size, count >= 0, count <= 8 * Self.chunkSize else { throw FMError.tooLarge }
        let length = Int(min(UInt64(count), size - offset))
        if length == 0 { return Data() }
        var result = Data(), cursor = offset
        while result.count < length {
            let plain = try record(cursor / UInt64(Self.chunkSize), key: key)
            let local = Int(cursor % UInt64(Self.chunkSize))
            let amount = min(plain.count - local, length - result.count)
            if amount == length && local == 0 && amount == plain.count { return plain }
            if result.isEmpty { result.reserveCapacity(length) }
            result.append(plain[local..<(local + amount)]); cursor += UInt64(amount)
        }
        return result
    }
    public func all(limit: Int = 64 * 1_048_576) throws -> Data {
        guard limit >= 0, size <= UInt64(limit) else { throw FMError.tooLarge }
        _ = try read(offset: 0, count: 0)
        var data = Data(); data.reserveCapacity(Int(size))
        while data.count < Int(size) {
            try Task.checkCancellation()
            data.append(try read(offset: UInt64(data.count), count: min(Self.chunkSize, Int(size) - data.count)))
        }
        return data
    }
    static func derive(_ master: SymmetricKey, salt: Data, purpose: String = "payload", domain: String = "blob") -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt, info: Data("FileManager/\(domain)/\(purpose)/v1".utf8), outputByteCount: 32)
    }
    static func aad(_ header: Data, _ index: UInt64) -> Data {
        var data = header; var little = index.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }; return data
    }
    public static func write(data: Data, to destination: URL, master: SymmetricKey, id: UUID = UUID()) throws {
        guard data.count <= 256 * chunkSize else { throw FMError.tooLarge }
        try writeStream(length: UInt64(data.count), to: destination, master: master, id: id) { offset, amount in
            // Data.SubSequence is Data and may begin anywhere in the parent. Hand the
            // encoder a borrowed record-sized slice, not a zero-based, separately copied buffer.
            let start = data.startIndex + Int(offset)
            return data[start..<(start + amount)]
        }
    }
    public static func write(from source: URL, to destination: URL, master: SymmetricKey, id: UUID = UUID()) throws {
        let original = try FileSystemSupport.Stamp(source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        func verifySource() throws {
            guard try FileSystemSupport.Stamp(source) == original else { throw FMError.conflict }
            #if canImport(Darwin) || canImport(Glibc)
            guard try FileSystemSupport.Stamp(descriptor: input.fileDescriptor) == original else { throw FMError.conflict }
            #endif
        }
        try verifySource()
        try writeStream(length: original.length, to: destination, master: master, id: id, validate: {
            try verifySource()
            guard try (input.read(upToCount: 1) ?? Data()).isEmpty else { throw FMError.invalidData }
        }) { _, amount in
            try BoundedIO.readUpTo(input, count: amount)
        }
    }
    public static func copy(reader: CryptoReader, to destination: URL, master: SymmetricKey, id: UUID) throws {
        try writeStream(length: reader.size, to: destination, master: master, id: id) { offset, amount in
            try reader.read(offset: offset, count: amount)
        }
    }
    /// Encrypts `length` bytes produced in order by `read`. With `replacing`, an existing
    /// destination is swapped atomically once the new file is complete.
    public static func write(length: UInt64, to destination: URL, master: SymmetricKey, id: UUID, domain: String = "blob", replacing: Bool = false, read: (UInt64, Int) throws -> Data) throws {
        try writeStream(length: length, to: destination, master: master, id: id, domain: domain, replacing: replacing, read: read)
    }
    /// Restore ciphertext in one pass, authenticating each record before writing it.
    public static func verifiedCopy(from source: URL, to destination: URL, master: SymmetricKey, id: UUID, expectedSize: UInt64? = nil, domain: String = "blob", progress: (Int64) -> Void = { _ in }) throws {
        try Task.checkCancellation()
        let sourceStamp = try FileSystemSupport.Stamp(source)
        let reader = try CryptoReader(url: source, master: master, expectedID: id, domain: domain)
        defer { reader.revoke() }
        guard expectedSize.map({ reader.size == $0 }) ?? true, let key = reader.key else { throw FMError.invalidData }
        try Data().write(to: destination, options: [.withoutOverwriting, .completeFileProtection])
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: destination) } }
        let output = try FileHandle(forWritingTo: destination); defer { try? output.close() }
        try output.write(contentsOf: reader.header)
        let headerKey = derive(master, salt: reader.header.suffix(16), purpose: "header", domain: domain)
        try output.write(contentsOf: Data(HMAC<SHA256>.authenticationCode(for: reader.header, using: headerKey)))
        let count = (reader.size + UInt64(chunkSize) - 1) / UInt64(chunkSize)
        for index in 0..<count {
            try Task.checkCancellation()
            var offset: UInt64 = 0, length: UInt32 = 0
            guard fm_chunk_range(reader.size, UInt32(chunkSize), index, &offset, &length) == 1 else { throw FMError.invalidData }
            try reader.handle.seek(toOffset: offset)
            let record = try BoundedIO.readUpTo(reader.handle, count: Int(length) + 28)
            guard record.count == Int(length) + 28 else { throw FMError.invalidData }
            _ = try AES.GCM.open(AES.GCM.SealedBox(combined: record), using: key, authenticating: aad(reader.header, index))
            try output.write(contentsOf: record)
            if index & 15 == 15 { progress(Int64((index + 1) * UInt64(chunkSize))) }
        }
        if domain == "inventory" { try FileSystemSupport.synchronizeCommit(output) }
        else { try output.synchronize() }
        try output.close()
        try Task.checkCancellation()
        guard try FileSystemSupport.Stamp(source) == sourceStamp else { throw FMError.conflict }
        complete = true
    }
    private static func writeStream(length: UInt64, to destination: URL, master: SymmetricKey, id: UUID, domain: String = "blob", replacing: Bool = false, validate: () throws -> Void = {}, read: (UInt64, Int) throws -> Data) throws {
        try Task.checkCancellation()
        guard length <= 1 << 40 else { throw FMError.tooLarge }
        guard replacing || !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.conflict }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        var header = Data("FMV1".utf8)
        var chunk = UInt32(chunkSize).littleEndian, size = length.littleEndian
        withUnsafeBytes(of: &chunk) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { header.append(contentsOf: $0) }
        var uuid = id.uuid; withUnsafeBytes(of: &uuid) { header.append(contentsOf: $0) }
        let key = derive(master, salt: header.suffix(16), domain: domain)
        try Data().write(to: pending, options: [.withoutOverwriting, .completeFileProtection])
        let output = try FileHandle(forWritingTo: pending); defer { try? output.close() }
        try output.write(contentsOf: header)
        try output.write(contentsOf: Data(HMAC<SHA256>.authenticationCode(for: header, using: derive(master, salt: header.suffix(16), purpose: "header", domain: domain))))
        var cursor: UInt64 = 0, index: UInt64 = 0
        while cursor < length {
            try Task.checkCancellation()
            let amount = Int(min(UInt64(chunkSize), length - cursor))
            let plain = try read(cursor, amount)
            guard plain.count == amount else { throw FMError.invalidData }
            let box = try AES.GCM.seal(plain, using: key, authenticating: aad(header, index))
            guard let combined = box.combined else { throw FMError.invalidData }
            try output.write(contentsOf: combined); cursor += UInt64(amount); index += 1
        }
        try validate()
        // Blob batches already get a durable journal commit after the
        // destination directory is synchronized. Full-sync only standalone
        // inventory snapshots here, not every media file in a large batch.
        if domain == "inventory" { try FileSystemSupport.synchronizeCommit(output) }
        else { try output.synchronize() }
        try output.close(); try Task.checkCancellation()
        if replacing { try FileSystemSupport.replace(destination, with: pending) }
        else { try FileManager.default.moveItem(at: pending, to: destination) }
    }
}
