import Foundation
import FileManagerCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// One digest over a file read in order, a megabyte at a time.
enum FileDigest {
    static func hex(_ algorithm: ChecksumClaim.Algorithm, length: UInt64, progress: (UInt64) -> Void = { _ in }, read: (UInt64, Int) throws -> Data) throws -> String {
        switch algorithm {
        case .md5: try run(Insecure.MD5(), length, progress, read)
        case .sha1: try run(Insecure.SHA1(), length, progress, read)
        case .sha256: try run(SHA256(), length, progress, read)
        case .sha512: try run(SHA512(), length, progress, read)
        }
    }
    private static func run<Hash: HashFunction>(_ start: Hash, _ length: UInt64, _ progress: (UInt64) -> Void, _ read: (UInt64, Int) throws -> Data) throws -> String {
        var hash = start, offset: UInt64 = 0
        while offset < length {
            try Task.checkCancellation()
            let count = Int(min(UInt64(BlockMap.size), length - offset)), data = try read(offset, count)
            guard !data.isEmpty, data.count <= count else { throw FMError.invalidData }
            hash.update(data: data)
            offset += UInt64(data.count)
            progress(offset)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
