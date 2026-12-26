import Foundation
import CGuard
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// The points where a crash, a full disk or a power loss can stop a change to a library.
enum StorageStep: Sendable {
    case write(URL), append(URL), truncate(URL), synchronize(URL), synchronizeDirectory(URL)
    case rename(from: URL, to: URL), exchange(URL, URL), remove(URL)
}
/// The host checks stop a change at every one of its steps and look at what is left on disk
/// (`Tests/Host/VaultCrashChecks.swift`). The finished app is built without the hook.
enum StorageFaults {
    #if DEBUG || FM_STORAGE_FAULTS
    nonisolated(unsafe) static var hook: (@Sendable (StorageStep) throws -> Void)?
    #endif
    @inline(__always) static func pass(_ step: @autoclosure () -> StorageStep) throws {
        #if DEBUG || FM_STORAGE_FAULTS
        try hook?(step())
        #endif
    }
}

/// File operations the libraries need with exact semantics on every platform.
enum FileSystemSupport {
    /// Identity, length and times of a regular file, without following a link supplied through Files.
    struct Stamp: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let length: UInt64
        let modified: Date
        /// When the attributes last changed; always 0 on Windows, which does not tell.
        var changeSeconds: Int64 = 0, changeNanos: Int64 = 0
        #if canImport(Darwin) || canImport(Glibc)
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
            guard status == 0 else { throw Self.failure(errno) }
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
        /// Any write to the file changes its stamp, whatever dates are set afterwards. Not on Windows,
        /// where the checks read files again instead.
        static var showsEveryWrite: Bool {
            #if canImport(Darwin) || canImport(Glibc)
            return true
            #else
            return false
            #endif
        }
        /// The open file `handle` is the file `self` describes. Windows cannot ask, and says yes.
        func describes(_ handle: FileHandle) -> Bool {
            #if canImport(Darwin) || canImport(Glibc)
            return (try? Stamp(descriptor: handle.fileDescriptor)) == self
            #else
            return true
            #endif
        }
        /// The open file `handle` still holds what it held when this was taken, whatever its name is now.
        func describesContent(of handle: FileHandle) -> Bool {
            #if canImport(Darwin) || canImport(Glibc)
            return (try? Stamp(descriptor: handle.fileDescriptor)).map(sameContent) == true
            #else
            return true
            #endif
        }
        /// The same bytes in the same file. A rename or a new link changes only the attribute time.
        func sameContent(as other: Stamp) -> Bool {
            device == other.device && inode == other.inode && length == other.length && modified == other.modified
        }
        static func existing(_ url: URL) throws -> Stamp? {
            do { return try Stamp(url) }
            catch let error where FileSystemSupport.isMissing(error) { return nil }
        }
        private static func failure(_ code: Int32) -> Error { FileSystemSupport.failure(code) }
    }

    static func failure(_ code: Int32) -> Error { code == EEXIST ? FMError.nameTaken : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    /// The platform's exchange primitive is unavailable; do not substitute a non-atomic move.
    static func exchangeUnsupported(_ error: POSIXError) -> Bool {
        let code = error.code.rawValue
        return code == ENOTSUP || code == EINVAL || code == EXDEV || code == ENOSYS
    }
    /// Nothing exists at the path.
    static func isMissing(_ error: Error) -> Bool {
        if let error = error as? CocoaError { return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile }
        return (error as? POSIXError)?.code == .ENOENT
    }
    /// The volume is full: every following write would fail the same way.
    static func outOfSpace(_ error: Error) -> Bool {
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return true }
        func full(_ error: NSError) -> Bool { error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) }
        let error = error as NSError
        return full(error) || (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(full) == true
    }

    static func requireDirectory(_ url: URL) throws {
        let flags = try url.freshResourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
    }
    /// One level, including hidden entries. Do not build an array of every filename in a large vault.
    static func forEachChild(in directory: URL, _ visit: (URL) throws -> Void) throws {
        try requireDirectory(directory)
        final class Failure: @unchecked Sendable { var error: Error? }
        let failure = Failure() // synchronous enumerator and its callback run on this thread
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [],
            options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in failure.error = error; return false }) else { throw FMError.invalidPath }
        for (i, entry) in entries.enumerated() {
            if i & 1023 == 0 { try Task.checkCancellation() }
            guard let child = entry as? URL else { throw FMError.invalidPath }
            try visit(child)
        }
        if let error = failure.error { throw error }
    }
    /// Refuses a large write that cannot fit before any of it is written.
    static func requireSpace(_ bytes: UInt64, near url: URL) throws {
        #if canImport(Darwin)
        guard bytes >= 64 * 1_048_576,
              let values = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage, available > 0, UInt64(available) < bytes else { return }
        throw CocoaError(.fileWriteOutOfSpace)
        #endif
    }

    // MARK: Writing

    /// How far a flush must reach before the next step may run.
    enum Durability {
        /// On the storage itself when the call returns: the record that a change happened.
        case full
        /// Written before anything that follows, which is all a crash can observe. Much cheaper.
        case ordered
    }

    /// Flush the new bytes before publishing a small, irreplaceable metadata file.
    static func publish(_ data: Data, to destination: URL, replacing: Bool, durability: Durability = .full,
                        protection: Data.WritingOptions = .completeFileProtection,
                        prepare: (URL) throws -> Void = { _ in }, validate: () throws -> Void = {}) throws {
        var staged = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try StorageFaults.pass(.write(staged))
            try data.write(to: staged, options: [.withoutOverwriting, protection])
        } catch let error where isMissing(error) {
            // The system empties temporary folders when it likes: make ours again.
            staged = try StagingArea.freshURL()
            try data.write(to: staged, options: [.withoutOverwriting, protection])
        }
        try prepare(staged)
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try synchronize(handle, at: staged, durability)
        try handle.close()
        try validate()
        if replacing { try replace(destination, with: staged) }
        else { try move(staged, to: destination) }
    }

    static func synchronize(_ handle: FileHandle, at url: URL, _ durability: Durability) throws {
        try StorageFaults.pass(.synchronize(url))
        #if canImport(Darwin)
        while fcntl(handle.fileDescriptor, durability == .full ? F_FULLFSYNC : F_BARRIERFSYNC) != 0 {
            if errno == EINTR { continue }
            if errno == EINVAL || errno == ENOTSUP || errno == ENOTTY { try handle.synchronize(); return }
            throw failure(errno)
        }
        #else
        try handle.synchronize()
        #endif
    }
    /// Hands a file's bytes to the drive. The commit that refers to them flushes the drive.
    static func synchronizeData(_ handle: FileHandle, at url: URL) throws {
        try StorageFaults.pass(.synchronize(url))
        try handle.synchronize()
    }

    /// Persist directory entries before their new identities are referenced by the journal.
    static func synchronizeDirectory(_ url: URL) throws {
        try StorageFaults.pass(.synchronizeDirectory(url))
        try flush(url, flags: O_RDONLY, directory: true)
    }
    /// Flush an explicitly changed extended attribute. One call per actual
    /// metadata edit; a cache lookup and a no-op edit never call this.
    static func synchronizeItemMetadata(_ url: URL) throws { try flush(url, flags: O_RDONLY, directory: false) }

    private static func flush(_ url: URL, flags: Int32, directory: Bool) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, flags | (directory ? O_DIRECTORY : O_NOFOLLOW))
        }
        guard fd >= 0 else { throw failure(errno) }
        defer { _ = close(fd) }
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            // Some Apple filesystem implementations do not support directory fsync.
            #if canImport(Darwin)
            if errno == EINVAL || errno == ENOTSUP { return }
            #endif
            throw failure(errno)
        }
        #endif
    }

    // MARK: Renaming and removing

    /// Gives a file or folder a name that must be free, in one rename. Never overwrites, never copies.
    static func renameExclusively(_ source: URL, to destination: URL) throws {
        try StorageFaults.pass(.rename(from: source, to: destination))
        let code = exclusiveRename(source, destination)
        guard code == 0 else { throw failure(code) }
    }
    /// The same, falling back to a checked move where the volume has no exclusive rename.
    static func move(_ source: URL, to destination: URL) throws {
        try StorageFaults.pass(.rename(from: source, to: destination))
        let code = exclusiveRename(source, destination)
        switch code {
        case 0: return
        case ENOTSUP, EXDEV, EINVAL: try FileManager.default.moveItem(at: source, to: destination)
        default: throw failure(code)
        }
    }
    private static func exclusiveRename(_ source: URL, _ destination: URL) -> Int32 {
        source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return EINVAL }
                return fm_download_rename_exclusive(from, to)
            }
        }
    }
    /// Atomically replaces `destination` with `source` (both on the same volume).
    static func replace(_ destination: URL, with source: URL) throws {
        try StorageFaults.pass(.rename(from: source, to: destination))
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
        guard status == 0 else { throw failure(errno) }
        #endif
    }
    /// Exchanges two names in one operation, including after a crash.
    static func exchange(_ first: URL, _ second: URL) throws {
        try StorageFaults.pass(.exchange(first, second))
        let code = first.withUnsafeFileSystemRepresentation { one in
            second.withUnsafeFileSystemRepresentation { two -> Int32 in
                guard let one, let two else { return EINVAL }
                return fm_file_exchange(one, two)
            }
        }
        guard code == 0 else { throw failure(code) }
    }
    static func remove(_ url: URL) throws {
        try StorageFaults.pass(.remove(url))
        try FileManager.default.removeItem(at: url)
    }
    /// Unlike FileManager.removeItem, never recurses into a directory swapped into this path.
    static func unlinkFile(_ url: URL) throws {
        try StorageFaults.pass(.remove(url))
        #if os(Windows)
        let ok = native(url).withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
        guard ok else { throw CocoaError(.fileWriteUnknown) }
        #else
        let status = url.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } ?? -1 }
        guard status == 0 else { throw failure(errno) }
        #endif
    }
    /// Removes a directory only when it is empty. Never deletes content that appeared
    /// after a check.
    static func removeEmptyDirectory(_ url: URL) throws {
        try StorageFaults.pass(.remove(url))
        #if os(Windows)
        let ok = native(url).withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
        guard ok else { throw FMError.unsupported("Existing library data will not be replaced.") }
        #else
        let status = url.withUnsafeFileSystemRepresentation { rmdir($0!) }
        guard status == 0 else { throw failure(errno) }
        #endif
    }
    #if os(Windows)
    private static func native(_ url: URL) -> String { url.withUnsafeFileSystemRepresentation { String(cString: $0!) } }
    #endif

    // MARK: Access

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
/// intermediate file is left accessible to a reader. Only the app writes these files, and always
/// what it knows best at that moment: whatever lies there is replaced, never a reason to refuse.
public enum DurableMetadata {
    public static func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileSystemSupport.requireDirectory(parent)
        // Refuses a link or a folder in its place.
        _ = try FileSystemSupport.Stamp.existing(url)
        try FileSystemSupport.publish(data, to: url, replacing: true, durability: .ordered,
                                      protection: .completeFileProtectionUntilFirstUserAuthentication)
        try FileSystemSupport.synchronizeDirectory(parent)
    }
}
