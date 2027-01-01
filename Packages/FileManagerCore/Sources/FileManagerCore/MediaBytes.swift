import Foundation

/// Sequential bytes from a spool or a file: `read` returns fewer than `count` bytes only at the end.
public protocol MediaByteSource: AnyObject {
    func read(_ count: Int) throws -> Data
}

/// Bytes held in memory, for tests and small inputs.
public final class DataByteSource: MediaByteSource {
    private let data: Data
    private var cursor: Int
    public init(_ data: Data) { self.data = data; cursor = data.startIndex }
    public func read(_ count: Int) throws -> Data {
        let end = cursor + min(data.endIndex - cursor, max(0, count))
        defer { cursor = end }
        return data.subdata(in: cursor..<end)
    }
}

/// A file read in order through a handle.
public final class FileByteSource: MediaByteSource {
    private let handle: FileHandle
    public init(url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
    deinit { try? handle.close() }
    public func read(_ count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let piece = try handle.read(upToCount: count - result.count), !piece.isEmpty else { break }
            result.append(piece)
        }
        return result
    }
}

/// Buffered reading with a position, for the container parsers.
final class BufferedByteSource {
    private let source: MediaByteSource
    private var buffer = Data()
    private var start = 0
    private(set) var position: Int64 = 0
    private var ended = false
    init(_ source: MediaByteSource) { self.source = source }

    /// Up to `count` bytes without consuming them.
    func peek(_ count: Int) throws -> Data {
        try fill(count)
        let available = min(count, buffer.count - start)
        return buffer.subdata(in: (buffer.startIndex + start)..<(buffer.startIndex + start + available))
    }
    func read(_ count: Int) throws -> Data {
        let available = buffer.count - start
        if count <= 1_048_576 || available >= count {
            let data = try peek(count)
            start += data.count; position += Int64(data.count)
            return data
        }
        // A large sample is materialized exactly once. The read-ahead buffer and upstream
        // allocations stay small rather than retaining a second entire sample (or box).
        var result = Data(); result.reserveCapacity(count)
        if available > 0 { result.append(buffer[(buffer.startIndex + start)..<buffer.endIndex]) }
        buffer = Data(); start = 0
        while result.count < count, !ended {
            try Task.checkCancellation()
            let piece = try source.read(min(1_048_576, count - result.count))
            if piece.isEmpty { ended = true } else { result.append(piece) }
        }
        position += Int64(result.count)
        return result
    }
    func skip(_ count: Int64) throws {
        var left = count
        while left > 0 {
            let available = Int64(buffer.count - start)
            if available >= left { start += Int(left); position += left; return }
            position += available; left -= available
            buffer = Data(); start = 0
            if ended { throw FMError.invalidData }
            let piece = try source.read(Int(min(left, 4 * 1_048_576)))
            if piece.isEmpty { ended = true; throw FMError.invalidData }
            buffer = piece
        }
    }
    var atEnd: Bool { get throws { try fill(1); return buffer.count - start == 0 } }
    private func fill(_ count: Int) throws {
        guard buffer.count - start < count, !ended else { return }
        if start > 0 { buffer = buffer.subdata(in: (buffer.startIndex + start)..<buffer.endIndex); start = 0 }
        while buffer.count < count {
            let piece = try source.read(max(count - buffer.count, 1_048_576))
            if piece.isEmpty { ended = true; break }
            buffer.append(piece)
        }
    }
}

/// Big-endian fields of ISO base media boxes.
struct MP4ByteReader {
    let data: Data
    private(set) var position = 0
    init(_ data: Data) { self.data = data }
    var remaining: Int { data.count - position }
    private func byte(_ offset: Int) -> UInt8 { data[data.startIndex + position + offset] }
    mutating func u8() throws -> UInt8 { guard remaining >= 1 else { throw FMError.invalidData }; defer { position += 1 }; return byte(0) }
    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw FMError.invalidData }
        defer { position += 2 }
        return UInt16(byte(0)) << 8 | UInt16(byte(1))
    }
    mutating func u24() throws -> UInt32 {
        guard remaining >= 3 else { throw FMError.invalidData }
        defer { position += 3 }
        return UInt32(byte(0)) << 16 | UInt32(byte(1)) << 8 | UInt32(byte(2))
    }
    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw FMError.invalidData }
        defer { position += 4 }
        return UInt32(byte(0)) << 24 | UInt32(byte(1)) << 16 | UInt32(byte(2)) << 8 | UInt32(byte(3))
    }
    mutating func u64() throws -> UInt64 {
        let high = UInt64(try u32())
        let low = UInt64(try u32())
        return high << 32 | low
    }
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw FMError.invalidData }
        defer { position += count }
        return data.subdata(in: (data.startIndex + position)..<(data.startIndex + position + count))
    }
    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw FMError.invalidData }
        position += count
    }
    mutating func fourCC() throws -> String { String(decoding: try bytes(4), as: UTF8.self) }
    /// Box type, total size and header length. A size of zero means "to the end".
    mutating func boxHeader() throws -> (type: String, size: Int64, header: Int) {
        let start = position
        var size = Int64(try u32())
        let type = try fourCC()
        if size == 1 { size = Int64(bitPattern: try u64()) }
        else if size == 0 { size = Int64(data.count - start) }
        let header = position - start
        guard size >= Int64(header), size <= Int64(data.count - start) else { throw FMError.invalidData }
        return (type, size, header)
    }
    /// The child boxes of a container payload: type and payload.
    static func children(_ payload: Data) throws -> [(type: String, payload: Data)] {
        var reader = MP4ByteReader(payload)
        var result: [(String, Data)] = []
        while reader.remaining >= 8 {
            let (type, size, header) = try reader.boxHeader()
            result.append((type, try reader.bytes(Int(size) - header)))
            guard result.count <= 100_000 else { throw FMError.tooLarge }
        }
        return result
    }
}

/// Exp-Golomb and plain bits of codec headers, after removing emulation-prevention bytes.
struct BitReader {
    private let bytes: [UInt8]
    private var bit = 0
    init(rbsp: [UInt8]) { bytes = rbsp }
    /// NAL unit payload with every `00 00 03` turned back into `00 00`.
    init(nal: Data, skipping header: Int) {
        var output: [UInt8] = []
        output.reserveCapacity(min(nal.count, 4096))
        var zeros = 0
        for (index, value) in nal.enumerated() where index >= header {
            if zeros >= 2, value == 3 { zeros = 0; continue }
            output.append(value)
            zeros = value == 0 ? zeros + 1 : 0
            if output.count >= 4096 { break }
        }
        bytes = output
    }
    var left: Int { bytes.count * 8 - bit }
    mutating func bits(_ count: Int) throws -> UInt64 {
        guard count >= 0, count <= 64, left >= count else { throw FMError.invalidData }
        var value: UInt64 = 0
        for _ in 0..<count {
            value = value << 1 | UInt64((bytes[bit >> 3] >> (7 - UInt8(bit & 7))) & 1)
            bit += 1
        }
        return value
    }
    mutating func flag() throws -> Bool { try bits(1) == 1 }
    mutating func skip(_ count: Int) throws { guard left >= count else { throw FMError.invalidData }; bit += count }
    mutating func ue() throws -> UInt32 {
        var zeros = 0
        while try bits(1) == 0 { zeros += 1; guard zeros < 32 else { throw FMError.invalidData } }
        var suffix: UInt64 = 0
        if zeros > 0 { suffix = try bits(zeros) }
        return UInt32((UInt64(1) << zeros) - 1 + suffix)
    }
    mutating func se() throws -> Int32 {
        let value = try ue()
        return value & 1 == 1 ? Int32((value + 1) / 2) : -Int32(value / 2)
    }
}

/// Builds big-endian box bytes.
struct BoxWriter {
    private(set) var data = Data()
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u16(_ value: UInt16) { data.append(UInt8(value >> 8)); data.append(UInt8(value & 0xFF)) }
    mutating func u24(_ value: UInt32) { data.append(UInt8((value >> 16) & 0xFF)); u16(UInt16(value & 0xFFFF)) }
    mutating func u32(_ value: UInt32) { u16(UInt16(value >> 16)); u16(UInt16(value & 0xFFFF)) }
    mutating func i32(_ value: Int32) { u32(UInt32(bitPattern: value)) }
    mutating func u64(_ value: UInt64) { u32(UInt32(value >> 32)); u32(UInt32(value & 0xFFFF_FFFF)) }
    mutating func bytes(_ value: Data) { data.append(value) }
    mutating func zeros(_ count: Int) { data.append(contentsOf: [UInt8](repeating: 0, count: count)) }
    mutating func fourCC(_ value: String) { data.append(contentsOf: Array(value.utf8.prefix(4)) + [UInt8](repeating: 32, count: max(0, 4 - value.utf8.count))) }
    /// A box around `payload`.
    static func box(_ type: String, _ payload: Data) -> Data {
        var writer = BoxWriter()
        writer.u32(UInt32(8 + payload.count))
        writer.fourCC(type)
        writer.bytes(payload)
        return writer.data
    }
    static func box(_ type: String, _ build: (inout BoxWriter) -> Void) -> Data {
        var inner = BoxWriter()
        build(&inner)
        return box(type, inner.data)
    }
    /// A full box (version and flags) around the payload.
    static func full(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ build: (inout BoxWriter) -> Void) -> Data {
        var inner = BoxWriter()
        inner.u8(version); inner.u24(flags)
        build(&inner)
        return box(type, inner.data)
    }
}
