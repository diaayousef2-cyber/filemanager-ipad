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
    private let openingStamp: FileSystemSupport.Stamp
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
        openingStamp = try FileSystemSupport.Stamp(url)
        guard try handle.seekToEnd() == Self.encryptedLength(size) else { throw FMError.invalidData }
        guard openingRevision.matches(url), openingStamp.describes(handle) else { throw FMError.conflict }
        accepted = true
    }
    /// Strong scan-only witness. Other reads do not incur descriptor or path-stat traffic.
    public func stillMatchesScan(_ stamp: DuplicateFileStamp) -> Bool {
        mutex.lock(); defer { mutex.unlock() }
        return key != nil && stamp == openingRevision && stamp.matches(sourceURL) && openingStamp.describes(handle)
    }
    deinit { try? handle.close() }
    public func revoke() {
        mutex.lock(); defer { mutex.unlock() }
        key = nil; currentRecord = nil; otherHead = nil; try? handle.close()
    }

    /// The encrypted record as it is on disk. Called under mutex.
    private func sealedRecord(_ index: UInt64) throws -> Data {
        var fileOffset: UInt64 = 0, plainLength: UInt32 = 0
        guard fm_chunk_range(size, UInt32(Self.chunkSize), index, &fileOffset, &plainLength) == 1 else { throw FMError.invalidData }
        try handle.seek(toOffset: fileOffset)
        let bytes = try BoundedIO.readUpTo(handle, count: Int(plainLength) + 28)
        guard bytes.count == Int(plainLength) + 28 else { throw FMError.invalidData }
        return bytes
    }
    private func open(_ sealed: Data, index: UInt64, key: SymmetricKey) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: Self.aad(header, index))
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
        let plain = try open(sealedRecord(index), index: index, key: key)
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
        // One record needs no second buffer; opening a photo or a note is a single read.
        if size <= UInt64(Self.chunkSize) { return try read(offset: 0, count: Int(size)) }
        var data = Data(); data.reserveCapacity(Int(size))
        try forEachRecord { _, plain in data.append(plain) }
        return data
    }

    // MARK: Whole files

    /// The number of records in a file of `size` plain bytes, and its exact encrypted length.
    static func records(_ size: UInt64) -> UInt64 { (size + UInt64(chunkSize) - 1) / UInt64(chunkSize) }
    static func encryptedLength(_ size: UInt64) -> UInt64 { 64 + size + records(size) * 28 }
    static func plainSize(ofEncrypted length: UInt64) -> UInt64? {
        guard length >= 64, length <= encryptedLength(1 << 40) else { return nil }
        let body = length - 64, record = UInt64(chunkSize) + 28
        let full = body / record, tail = body % record
        guard tail == 0 || tail > 28 else { return nil }
        return full * UInt64(chunkSize) + (tail == 0 ? 0 : tail - 28)
    }

    /// Every record in order from `first`, authenticated: for whole-file checks, copies and exports.
    /// A few are read and opened at a time on several cores. Other reads may go on meanwhile, and
    /// revoking the reader stops the pass at its next batch.
    public func forEachRecord(from first: UInt64 = 0, _ body: (UInt64, Data) throws -> Void) throws {
        _ = try read(offset: 0, count: 0) // An empty file of a locked library is not readable either.
        try RecordPipeline.run(from: first, count: Self.records(size), produce: { range in
            let (key, sealed) = try sealedRecords(range)
            return try Parallel.map(sealed.count) { try open(sealed[$0], index: range.lowerBound + UInt64($0), key: key) }
        }, consume: body)
    }
    private func sealedRecords(_ range: Range<UInt64>) throws -> (SymmetricKey, [Data]) {
        mutex.lock(); defer { mutex.unlock() }
        guard let key else { throw FMError.locked }
        return (key, try range.map { try sealedRecord($0) })
    }
    private func sourceHoldsStill() -> Bool { mutex.withLock { key != nil && openingStamp.describesContent(of: handle) } }
    /// Opens every record. Throws when one is damaged.
    func authenticate() throws { try forEachRecord { _, _ in } }

    /// Decrypts the whole file into a new file at `url`, which must not exist: the shared way to
    /// export, share or hand a private file to something that needs a path. A failed or cancelled
    /// call leaves nothing behind. `durable` also puts the bytes on the storage before returning.
    public func decrypt(to url: URL, protection: Data.WritingOptions = .completeFileProtection, durable: Bool = false) throws {
        try FileSystemSupport.requireSpace(size, near: url)
        try StorageFaults.pass(.write(url))
        try Data().write(to: url, options: [.withoutOverwriting, protection])
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: url) } }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try forEachRecord { _, plain in try output.write(contentsOf: plain) }
        if durable { try FileSystemSupport.synchronizeData(output, at: url) }
        try output.close()
        complete = true
    }

    static func derive(_ master: SymmetricKey, salt: Data, purpose: String = "payload", domain: String = "blob") -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt, info: Data("FileManager/\(domain)/\(purpose)/v1".utf8), outputByteCount: 32)
    }
    static func aad(_ header: Data, _ index: UInt64) -> Data {
        var data = header; var little = index.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }; return data
    }
    /// The first 32 bytes of a file: format, chunk size, plain size and identity.
    static func header(size: UInt64, id: UUID) -> Data {
        var writer = ByteWriter(capacity: 32)
        writer.bytes(Array("FMV1".utf8)); writer.u32(UInt32(chunkSize)); writer.u64(size); writer.uuid(id)
        return writer.data
    }

    // MARK: Writing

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
            guard try FileSystemSupport.Stamp(source) == original, original.describes(input) else { throw FMError.conflict }
        }
        try verifySource()
        try writeStream(length: original.length, to: destination, master: master, id: id, validate: {
            try verifySource()
            guard try (input.read(upToCount: 1) ?? Data()).isEmpty else { throw FMError.invalidData }
        }) { _, amount in
            try BoundedIO.readUpTo(input, count: amount)
        }
    }
    /// A copy under a new identity: every record is opened and sealed again.
    static func copy(reader: CryptoReader, to destination: URL, master: SymmetricKey, id: UUID) throws {
        let header = header(size: reader.size, id: id), key = derive(master, salt: header.suffix(16))
        try stage(size: reader.size, header: header, at: destination, master: master, domain: "blob", replacing: false) { output in
            _ = try reader.read(offset: 0, count: 0)
            try RecordPipeline.run(count: records(reader.size), produce: { range in
                let (old, sealed) = try reader.sealedRecords(range)
                return try Parallel.map(sealed.count) {
                    let index = range.lowerBound + UInt64($0)
                    return try seal(reader.open(sealed[$0], index: index, key: old), header: header, index: index, key: key)
                }
            }, consume: { _, record in try output.write(contentsOf: record) })
        }
    }
    /// Encrypts `length` bytes produced in order by `read`. With `replacing`, an existing
    /// destination is swapped atomically once the new file is complete.
    public static func write(length: UInt64, to destination: URL, master: SymmetricKey, id: UUID, domain: String = "blob", replacing: Bool = false, read: (UInt64, Int) throws -> Data) throws {
        try writeStream(length: length, to: destination, master: master, id: id, domain: domain, replacing: replacing, read: read)
    }
    /// Copies ciphertext in one pass, authenticating each record before it is written.
    static func verifiedCopy(from source: URL, to destination: URL, master: SymmetricKey, id: UUID, expectedSize: UInt64? = nil, progress: (Int64) -> Void = { _ in }) throws {
        let reader = try CryptoReader(url: source, master: master, expectedID: id)
        defer { reader.revoke() }
        try reader.copyVerified(to: destination, master: master, expectedSize: expectedSize, progress: progress)
    }
    /// The same through an open reader, so the owner of the library can stop it by revoking the reader.
    func copyVerified(to destination: URL, master: SymmetricKey, expectedSize: UInt64? = nil, domain: String = "blob", progress: (Int64) -> Void = { _ in }) throws {
        try Task.checkCancellation()
        guard expectedSize.map({ size == $0 }) ?? true else { throw FMError.invalidData }
        try StorageFaults.pass(.write(destination))
        try Data().write(to: destination, options: [.withoutOverwriting, .completeFileProtection])
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: destination) } }
        let output = try FileHandle(forWritingTo: destination); defer { try? output.close() }
        try output.write(contentsOf: Self.sealedHeader(header, master: master, domain: domain))
        _ = try read(offset: 0, count: 0)
        try RecordPipeline.run(count: Self.records(size), produce: { range in
            let (key, sealed) = try sealedRecords(range)
            _ = try Parallel.map(sealed.count) { try open(sealed[$0], index: range.lowerBound + UInt64($0), key: key).count }
            return sealed
        }, consume: { index, record in
            try output.write(contentsOf: record)
            if index & 15 == 15 { progress(Int64((index + 1) * UInt64(Self.chunkSize))) }
        })
        if domain == "inventory" { try FileSystemSupport.synchronize(output, at: destination, .full) }
        else { try FileSystemSupport.synchronizeData(output, at: destination) }
        try output.close()
        try Task.checkCancellation()
        // Its name may have changed meanwhile: a deletion sets data aside until this copy is done.
        guard sourceHoldsStill() else { throw FMError.conflict }
        complete = true
    }
    /// A header with its authentication code: the 64 bytes before the first record.
    static func sealedHeader(_ header: Data, master: SymmetricKey, domain: String) -> Data {
        header + Data(HMAC<SHA256>.authenticationCode(for: header, using: derive(master, salt: header.suffix(16), purpose: "header", domain: domain)))
    }
    private static func seal(_ plain: Data, header: Data, index: UInt64, key: SymmetricKey) throws -> Data {
        try KeyDerivation.seal(plain, key: key, aad: aad(header, index))
    }
    private static func writeStream(length: UInt64, to destination: URL, master: SymmetricKey, id: UUID, domain: String = "blob", replacing: Bool = false, validate: () throws -> Void = {}, read: (UInt64, Int) throws -> Data) throws {
        guard length <= 1 << 40 else { throw FMError.tooLarge }
        let header = header(size: length, id: id), key = derive(master, salt: header.suffix(16), domain: domain)
        try stage(size: length, header: header, at: destination, master: master, domain: domain, replacing: replacing) { output in
            try RecordPipeline.run(count: records(length), produce: { range in
                // Read in order on one thread, then seal on several.
                let plain = try range.map { index -> Data in
                    let offset = index * UInt64(chunkSize), amount = Int(min(UInt64(chunkSize), length - offset))
                    let piece = try read(offset, amount)
                    guard piece.count == amount else { throw FMError.invalidData }
                    return piece
                }
                return try Parallel.map(plain.count) { try seal(plain[$0], header: header, index: range.lowerBound + UInt64($0), key: key) }
            }, consume: { _, record in try output.write(contentsOf: record) })
            try validate()
        }
    }
    /// Writes an encrypted file in the staging area and gives it its name once it is complete and flushed.
    private static func stage(size: UInt64, header: Data, at destination: URL, master: SymmetricKey, domain: String, replacing: Bool,
                              _ body: (FileHandle) throws -> Void) throws {
        try Task.checkCancellation()
        guard replacing || !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.nameTaken }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        try FileSystemSupport.requireSpace(size, near: pending)
        try StorageFaults.pass(.write(pending))
        try Data().write(to: pending, options: [.withoutOverwriting, .completeFileProtection])
        let output = try FileHandle(forWritingTo: pending); defer { try? output.close() }
        try output.write(contentsOf: sealedHeader(header, master: master, domain: domain))
        try body(output)
        // Blob batches already get a durable journal commit after the
        // destination directory is synchronized. Full-sync only standalone
        // inventory snapshots here, not every media file in a large batch.
        if domain == "inventory" { try FileSystemSupport.synchronize(output, at: pending, .full) }
        else { try FileSystemSupport.synchronizeData(output, at: pending) }
        try output.close(); try Task.checkCancellation()
        if replacing { try FileSystemSupport.replace(destination, with: pending) }
        else { try FileSystemSupport.move(pending, to: destination) }
    }
}
