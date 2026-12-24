import Foundation

public enum BoundedIO {
    public static func read(_ url: URL, limit: Int) throws -> Data {
        guard limit >= 0, limit < Int.max else { throw FMError.tooLarge }
        let values = try url.freshResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size >= 0 else { throw FMError.invalidPath }
        guard size <= limit else { throw FMError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try readUpTo(handle, count: size + 1)
        // Do not allocate a large caller limit to read a tiny file, and
        // reject a file truncated or grown while its snapshot is being read.
        guard data.count == size else { throw FMError.conflict }
        return data
    }
    /// Foundation allows short reads before EOF. Complete a requested range without
    /// confusing an ordinary short read with a truncated authenticated record.
    public static func readUpTo(_ handle: FileHandle, count: Int) throws -> Data {
        guard count >= 0 else { throw FMError.invalidData }
        guard count > 0 else { return Data() }
        var result = try handle.read(upToCount: count) ?? Data()
        while result.count < count {
            try Task.checkCancellation()
            guard let piece = try handle.read(upToCount: count - result.count), !piece.isEmpty else { break }
            result.append(piece)
        }
        return result
    }
}

extension URL {
    /// Apple's systems remember on the URL itself what was asked once, off the main thread for as long as the URL lives.
    /// Of a file that may have been written since, that is the old size and date: this asks the disk.
    /// In a listing with prefetched values the ordinary call is right.
    public func freshResourceValues(forKeys keys: Set<URLResourceKey>) throws -> URLResourceValues {
        var url = self
        url.removeAllCachedResourceValues()
        return try url.resourceValues(forKeys: keys)
    }
}

/// Read small frames in batches. Memory is bounded by one record plus a read-ahead
/// window, even for a gigabyte journal. A short OS read is never a repair signal.
final class JournalInput {
    let handle: FileHandle
    let size: Int
    private(set) var offset = 0
    var remaining: Int { size - offset }
    private var buffer = Data()
    private var cursor = 0

    init(_ url: URL, length: UInt64, limit: UInt64) throws {
        guard length <= limit, length <= UInt64(Int.max) else { throw FMError.tooLarge }
        size = Int(length)
        handle = try FileHandle(forReadingFrom: url)
    }
    deinit { try? handle.close() }
    func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw FMError.invalidData }
        var result = Data()
        while result.count < count {
            if cursor == buffer.count {
                try Task.checkCancellation()
                let request = min(remaining, max(128 * 1024, count - result.count))
                guard let bytes = try handle.read(upToCount: request), !bytes.isEmpty else { throw CocoaError(.fileReadUnknown) }
                buffer = bytes
                cursor = 0
            }
            let amount = min(buffer.count - cursor, count - result.count)
            let start = buffer.startIndex + cursor
            if amount == count {
                cursor += amount
                offset += amount
                return buffer[start..<(start + amount)]
            }
            if result.isEmpty { result.reserveCapacity(count) }
            result.append(buffer[start..<(start + amount)])
            cursor += amount
            offset += amount
        }
        return result
    }
    func length() throws -> Int {
        try take(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
    }
}
