import Foundation

/// Little-endian appender.
struct ByteWriter {
    private(set) var data: Data
    init(capacity: Int) { data = Data(); data.reserveCapacity(capacity) }
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f64(_ value: Double) { u64(value.bitPattern) }
    mutating func uuid(_ value: UUID) { var raw = value.uuid; withUnsafeBytes(of: &raw) { data.append(contentsOf: $0) } }
    mutating func bytes<C: Collection>(_ values: C) where C.Element == UInt8 { data.append(contentsOf: values) }
}

/// Bounds-checked little-endian reader over borrowed bytes.
struct ByteReader {
    private let base: UnsafeRawBufferPointer
    private(set) var offset = 0
    init(_ base: UnsafeRawBufferPointer) { self.base = base }
    var remaining: Int { base.count - offset }
    mutating func skip(to position: Int) { offset = min(max(0, position), base.count) }
    mutating func bytes(_ count: Int) throws -> UnsafeRawBufferPointer.SubSequence {
        guard count >= 0, count <= remaining else { throw FMError.invalidData }
        defer { offset += count }
        return base[offset..<(offset + count)]
    }
    /// Fixed-size fields are loaded in place: a snapshot has more than a million of them.
    @inline(__always) private mutating func load<Value: BitwiseCopyable>(_ type: Value.Type, size: Int) throws -> Value {
        guard size <= remaining else { throw FMError.invalidData }
        defer { offset += size }
        return base.loadUnaligned(fromByteOffset: offset, as: type)
    }
    mutating func u8() throws -> UInt8 { try load(UInt8.self, size: 1) }
    mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
    mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func u64() throws -> UInt64 { try integer(UInt64.self) }
    mutating func f64() throws -> Double { Double(bitPattern: try u64()) }
    mutating func uuid() throws -> UUID { UUID(uuid: try load(uuid_t.self, size: 16)) }
    private mutating func integer<T: FixedWidthInteger & BitwiseCopyable>(_ type: T.Type) throws -> T {
        T(littleEndian: try load(type, size: MemoryLayout<T>.size))
    }
}
