import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#else
import _CryptoExtras
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Key derivation and random bytes shared by the vault. On Apple platforms this uses
/// CryptoKit and CommonCrypto; the host checks build the same source with swift-crypto.
enum KeyDerivation {
    /// PBKDF2-HMAC-SHA256 with a 32-byte output.
    static func pbkdf2(_ secret: [UInt8], salt: Data, rounds: Int) throws -> SymmetricKey {
        guard !secret.isEmpty, secret.count <= 1024, salt.count >= 16, rounds >= 100_000, rounds <= 10_000_000 else { throw FMError.invalidData }
        #if canImport(CommonCrypto)
        var output = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            secret.withUnsafeBufferPointer { password in
                password.withMemoryRebound(to: Int8.self) { characters in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), characters.baseAddress, characters.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &output, output.count)
                }
            }
        }
        guard status == kCCSuccess else { throw FMError.invalidData }
        defer { output.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) } }
        return SymmetricKey(data: output)
        #else
        return try KDF.Insecure.PBKDF2.deriveKey(from: secret, salt: salt, using: .sha256, outputByteCount: 32, unsafeUncheckedRounds: rounds)
        #endif
    }
    static func hkdf(_ input: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data(info.utf8), outputByteCount: 32)
    }
    static func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
    static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
    static func uuidBytes(_ id: Foundation.UUID) -> Data { var raw = id.uuid; return withUnsafeBytes(of: &raw) { Data($0) } }
    static func seal(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(plain, using: key, authenticating: aad).combined else { throw FMError.invalidData }
        return combined
    }
    static func open(_ sealed: Data, key: SymmetricKey, aad: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad)
    }
}

/// File operations the vault needs with exact semantics on every platform.
enum FileSystemSupport {
    /// Capture identity and length without following a link supplied through Files.
    struct Stamp: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let length: UInt64
        let modified: Date
        #if canImport(Darwin) || canImport(Glibc)
        let changeSeconds: Int64
        let changeNanos: Int64
        private init(_ info: stat) throws {
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size >= 0 else { throw FMError.invalidPath }
            #if canImport(Darwin)
            device = UInt64(UInt32(bitPattern: info.st_dev))
            let mt = info.st_mtimespec, ct = info.st_ctimespec
            #else
            device = UInt64(info.st_dev)
            let mt = info.st_mtim, ct = info.st_ctim
            #endif
            inode = UInt64(info.st_ino); length = UInt64(info.st_size)
            modified = Date(timeIntervalSince1970: Double(mt.tv_sec) + Double(mt.tv_nsec) / 1_000_000_000)
            changeSeconds = Int64(ct.tv_sec); changeNanos = Int64(ct.tv_nsec)
        }
        init(descriptor: Int32) throws {
            var info = stat()
            guard descriptor >= 0, fstat(descriptor, &info) == 0 else { throw FMError.conflict }
            try self.init(info)
        }
        #endif
        init(_ url: URL) throws {
            #if canImport(Darwin) || canImport(Glibc)
            var info = stat()
            let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return lstat(path, &info)
            }
            guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try self.init(info)
            #else
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date else { throw FMError.invalidPath }
            device = (attrs[.systemNumber] as? NSNumber)?.uint64Value ?? 0
            inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            length = size.uint64Value; modified = date
            #endif
        }
        static func existing(_ url: URL) throws -> Stamp? {
            do { return try Stamp(url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
            catch let error as POSIXError where error.code == .ENOENT { return nil }
        }
    }

    static func requireDirectory(_ url: URL) throws {
        let flags = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
    }

    /// Flush the new bytes before publishing a small, irreplaceable metadata file.
    static func publish(_ data: Data, to destination: URL, replacing: Bool,
                        protection: Data.WritingOptions = .completeFileProtection,
                        prepare: (URL) throws -> Void = { _ in }, validate: () throws -> Void = {}) throws {
        let staged = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: staged) }
        try data.write(to: staged, options: [.withoutOverwriting, protection])
        try prepare(staged)
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try synchronizeCommit(handle)
        try handle.close()
        try validate()
        if replacing { try replace(destination, with: staged) }
        else { try FileManager.default.moveItem(at: staged, to: destination) }
    }

    /// Persist directory entries before their new identities are referenced by the
    /// journal. The Windows recovery application is a reader; its test-host path
    /// uses the native write-through rename for replacement.
    static func synchronizeDirectory(_ url: URL) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_DIRECTORY) }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            // Some Apple filesystem implementations do not support directory fsync.
            #if canImport(Darwin)
            if errno == EINVAL || errno == ENOTSUP { return }
            #endif
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #endif
    }

    /// Flush an explicitly changed extended attribute. One call per actual
    /// metadata edit; a cache lookup and a no-op edit never call this.
    static func synchronizeItemMetadata(_ url: URL) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW) }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            #if canImport(Darwin)
            if errno == EINVAL || errno == ENOTSUP { return }
            #endif
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #endif
    }

    /// One durable commit per journal transaction, not per encrypted chunk.
    static func synchronizeCommit(_ handle: FileHandle) throws {
        #if canImport(Darwin)
        while fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 {
            if errno == EINTR { continue }
            if errno == EINVAL || errno == ENOTSUP { try handle.synchronize(); return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #else
        try handle.synchronize()
        #endif
    }

    /// Atomically replaces `destination` with `source` (both on the same volume).
    static func replace(_ destination: URL, with source: URL) throws {
        #if os(Windows)
        let ok = native(destination).withCString(encodedAs: UTF16.self) { target in
            native(source).withCString(encodedAs: UTF16.self) { origin in
                MoveFileExW(origin, target, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            }
        }
        guard ok else { throw CocoaError(.fileWriteUnknown) }
        #else
        let status = source.withUnsafeFileSystemRepresentation { origin in
            destination.withUnsafeFileSystemRepresentation { target in rename(origin!, target!) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #endif
    }
    /// APFS exchanges both directory names in one operation, including after a crash.
    static func exchangeDirectories(_ first: URL, _ second: URL) throws {
        #if canImport(Darwin)
        let status = first.withUnsafeFileSystemRepresentation { one in
            second.withUnsafeFileSystemRepresentation { two in renamex_np(one!, two!, UInt32(RENAME_SWAP)) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #else
        throw FMError.unsupported("Replacing a library requires atomic directory exchange.")
        #endif
    }

    /// Removes a directory only when it is empty. Never deletes content that appeared
    /// after a check.
    static func removeEmptyDirectory(_ url: URL) throws {
        #if os(Windows)
        let ok = native(url).withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
        guard ok else { throw FMError.unsupported("Existing library data will not be replaced.") }
        #else
        let status = url.withUnsafeFileSystemRepresentation { rmdir($0!) }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #endif
    }
    #if os(Windows)
    private static func native(_ url: URL) -> String { url.withUnsafeFileSystemRepresentation { String(cString: $0!) } }
    #endif
    /// Security-scoped access for URLs chosen in a document picker.
    static func beginAccess(_ url: URL) -> Bool {
        #if canImport(Darwin)
        return url.startAccessingSecurityScopedResource()
        #else
        return false
        #endif
    }
    static func endAccess(_ url: URL) {
        #if canImport(Darwin)
        url.stopAccessingSecurityScopedResource()
        #endif
    }
    /// Marks a directory as excluded from device backups where the platform supports it.
    static func excludeFromBackup(_ url: URL) {
        #if canImport(Darwin)
        var target = url, values = URLResourceValues(); values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
        #endif
    }
}

/// Small, permanent app-owned metadata (such as a resumable download checkpoint).
/// Publish one complete revision after its bytes have reached storage; no
/// intermediate file is left accessible to a reader.
public enum DurableMetadata {
    public static func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileSystemSupport.requireDirectory(parent)
        let previous = try FileSystemSupport.Stamp.existing(url)
        try FileSystemSupport.publish(data, to: url, replacing: previous != nil, protection: .completeFileProtectionUntilFirstUserAuthentication, validate: {
            guard try FileSystemSupport.Stamp.existing(url) == previous else { throw FMError.conflict }
        })
        try FileSystemSupport.synchronizeDirectory(parent)
    }
}
