import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Digests shown in Get Info.
public enum ChecksumKind: String, CaseIterable, Sendable, Identifiable {
    case sha256 = "SHA-256", sha1 = "SHA-1", md5 = "MD5"
    public var id: String { rawValue }
}

/// Streaming checksums: every requested digest in one pass over the data, in chunks, so a
/// file of any size needs only one chunk of memory. Cancellation is checked per chunk.
public enum Checksum {
    public static let chunkSize = 1_048_576
    /// Compact optimistic-concurrency baseline for small in-memory documents.
    public static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// `read(offset, count)` returns up to `count` bytes at `offset`; an empty result ends the data
    /// early (which is an error when `length` promised more). `progress` receives bytes done.
    public static func digests(_ kinds: Set<ChecksumKind>, length: UInt64, progress: (UInt64) -> Void = { _ in },
                               read: (UInt64, Int) throws -> Data) throws -> [ChecksumKind: String] {
        guard !kinds.isEmpty else { return [:] }
        var sha256 = kinds.contains(.sha256) ? SHA256() : nil
        var sha1 = kinds.contains(.sha1) ? Insecure.SHA1() : nil
        var md5 = kinds.contains(.md5) ? Insecure.MD5() : nil
        var offset: UInt64 = 0
        while offset < length {
            try Task.checkCancellation()
            let count = Int(min(UInt64(chunkSize), length - offset))
            let data = try read(offset, count)
            guard !data.isEmpty, data.count <= count else { throw FMError.invalidData }
            sha256?.update(data: data); sha1?.update(data: data); md5?.update(data: data)
            offset += UInt64(data.count)
            progress(offset)
        }
        var result: [ChecksumKind: String] = [:]
        if let sha256 { result[.sha256] = hex(sha256.finalize()) }
        if let sha1 { result[.sha1] = hex(sha1.finalize()) }
        if let md5 { result[.md5] = hex(md5.finalize()) }
        return result
    }
    /// Digests of a file on disk, read in chunks without loading it.
    public static func digests(of url: URL, kinds: Set<ChecksumKind>, progress: (UInt64) -> Void = { _ in }) throws -> [ChecksumKind: String] {
        let stamp = try FileSystemSupport.Stamp(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // This fresh handle is private to the strictly forward, single-pass digest.
        // Short reads advance it by precisely the number of bytes actually consumed.
        let result = try digests(kinds, length: stamp.length, progress: progress) { _, count in
            try handle.read(upToCount: count) ?? Data()
        }
        guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        return result
    }
    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        for byte in digest { bytes.append(digits[Int(byte >> 4)]); bytes.append(digits[Int(byte & 0x0F)]) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
