import Foundation

/// The table of contents of a ZIP file, read from its end without touching the packed files: the contents of an
/// archive on screen at once, also of an encrypted one, and single small files out of Office documents.
/// Extracting whole archives stays with libarchive.
public struct ZipDirectory: Sendable {
    public struct Entry: Sendable, Equatable {
        public let path: String
        public let folder: Bool
        public let size: Int64
        let packed: Int64, method: UInt16, offset: UInt64
        public let encrypted: Bool
    }
    /// Reads that many bytes at an offset inside the file.
    public typealias Read = (UInt64, Int) throws -> Data
    /// Unpacks raw DEFLATE data into at most that many bytes.
    public typealias Inflate = (Data, Int) throws -> Data

    public let entries: [Entry]
    private let dataEnd: UInt64
    public static let maximumEntries = 500_000
    static let maximumBytes = 96 * 1_048_576

    public init(size: UInt64, read: Read) throws {
        let tail = Int(min(size, 65_557))
        guard tail >= 22 else { throw FMError.invalidData }
        let end = Bytes(try read(size - UInt64(tail), tail))
        guard end.count == tail, let found = stride(from: tail - 22, through: 0, by: -1).first(where: { end.u32($0) == 0x0605_4b50 && $0 + 22 + Int(end.u16($0 + 20)) <= tail }) else { throw FMError.invalidData }
        var count = UInt64(end.u16(found + 10)), length = UInt64(end.u32(found + 12)), start = UInt64(end.u32(found + 16))
        let place = size - UInt64(tail) + UInt64(found)
        if count == 0xffff || length == 0xffff_ffff || start == 0xffff_ffff, place >= 76 {
            let locator = Bytes(try read(place - 20, 20))
            if locator.count == 20, locator.u32(0) == 0x0706_4b50, locator.u64(8) <= size - 56 {
                let wide = Bytes(try read(locator.u64(8), 56))
                guard wide.count == 56, wide.u32(0) == 0x0606_4b50 else { throw FMError.invalidData }
                count = wide.u64(32); length = wide.u64(40); start = wide.u64(48)
            }
        }
        guard count <= UInt64(Self.maximumEntries), length <= UInt64(Self.maximumBytes) else { throw FMError.tooLarge }
        guard start <= size, length <= size - start else { throw FMError.invalidData }
        let table = Bytes(try Self.whole(read, start, Int(length)))
        var entries: [Entry] = [], at = 0
        entries.reserveCapacity(Int(min(count, length / 46)))
        for index in 0..<Int(count) {
            if index & 4095 == 0 { try Task.checkCancellation() }
            guard at + 46 <= table.count, table.u32(at) == 0x0201_4b50 else { throw FMError.invalidData }
            let flags = table.u16(at + 8), nameLength = Int(table.u16(at + 28)), extraLength = Int(table.u16(at + 30)), noteLength = Int(table.u16(at + 32))
            let next = at + 46 + nameLength + extraLength + noteLength
            guard next <= table.count else { throw FMError.invalidData }
            var packed = UInt64(table.u32(at + 20)), full = UInt64(table.u32(at + 24)), offset = UInt64(table.u32(at + 42))
            var extra = at + 46 + nameLength
            while extra + 4 <= at + 46 + nameLength + extraLength {
                let bytes = Int(table.u16(extra + 2)), stop = min(extra + 4 + bytes, at + 46 + nameLength + extraLength)
                if table.u16(extra) == 1 {
                    var cursor = extra + 4
                    func wide(_ value: inout UInt64) { if value == 0xffff_ffff, cursor + 8 <= stop { value = table.u64(cursor); cursor += 8 } }
                    wide(&full); wide(&packed); wide(&offset)
                }
                extra += 4 + bytes
            }
            guard offset <= size, let length = Int64(exactly: full), let small = Int64(exactly: packed) else { throw FMError.invalidData }
            let raw = table.data[(at + 46)..<(at + 46 + nameLength)]
            // Unmarked names are usually UTF-8 today, and Latin letters otherwise.
            let name = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1) ?? ""
            let folder = name.hasSuffix("/")
            let path = folder ? String(name.dropLast()) : name
            if !path.isEmpty {
                entries.append(Entry(path: path, folder: folder, size: folder ? 0 : length, packed: small, method: table.u16(at + 10), offset: offset, encrypted: flags & 1 != 0))
            }
            at = next
        }
        self.entries = entries; self.dataEnd = start
    }

    /// One small file out of the archive. With `prefix`, a longer one gives its first `limit` bytes.
    public func data(_ entry: Entry, limit: Int, prefix: Bool = false, read: Read, inflate: Inflate) throws -> Data {
        guard !entry.folder, !entry.encrypted, entry.method == 0 || entry.method == 8 else { throw FMError.unsupported("This part of the file cannot be read.") }
        guard limit > 0, prefix || entry.size <= Int64(limit) else { throw FMError.tooLarge }
        guard entry.offset <= dataEnd, dataEnd - entry.offset >= 30 else { throw FMError.invalidData }
        let head = Bytes(try read(entry.offset, 30))
        guard head.count == 30, head.u32(0) == 0x0403_4b50 else { throw FMError.invalidData }
        let headerSize = 30 + UInt64(head.u16(26)) + UInt64(head.u16(28))
        guard headerSize <= dataEnd - entry.offset else { throw FMError.invalidData }
        let start = entry.offset + headerSize, wanted = Int(min(entry.size, Int64(limit)))
        guard UInt64(entry.packed) <= dataEnd - start, entry.method != 0 || entry.packed == entry.size else { throw FMError.invalidData }
        guard wanted > 0 else { return Data() }
        if entry.method == 0 {
            let data = try Self.whole(read, start, wanted)
            guard data.count == wanted else { throw FMError.invalidData }
            return data
        }
        // Packed data is hardly ever longer than what it unpacks to.
        guard entry.packed > 0 else { throw FMError.invalidData }
        let allowance = min(Int64(limit), Int64.max - 65_536) + 65_536
        let packed = try Self.whole(read, start, Int(min(entry.packed, allowance)))
        let data = try inflate(packed, wanted)
        guard data.count <= wanted, prefix || data.count == wanted else { throw FMError.invalidData }
        return data
    }
    private static func whole(_ read: Read, _ start: UInt64, _ count: Int) throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            try Task.checkCancellation()
            let chunk = min(1_048_576, count - data.count)
            guard UInt64(data.count) <= UInt64.max - start else { throw FMError.invalidData }
            let part = try read(start + UInt64(data.count), chunk)
            guard !part.isEmpty, part.count <= chunk else { throw FMError.invalidData }
            data.append(part)
        }
        return data
    }

    /// Little-endian numbers at offsets counted from 0, whatever slice the data came from.
    private struct Bytes {
        let data: Data
        init(_ data: Data) { self.data = data.startIndex == 0 ? data : Data(data) }
        var count: Int { data.count }
        func u16(_ at: Int) -> UInt16 { UInt16(data[at]) | UInt16(data[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }
    }
}
