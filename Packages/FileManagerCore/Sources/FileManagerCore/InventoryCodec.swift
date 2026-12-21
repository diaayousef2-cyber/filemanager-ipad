import Foundation

/// One validated batch of inventory records: new or changed items and removed IDs.
public struct InventoryChange: Sendable, Equatable {
    public var upserts: [LibraryItem]
    public var removals: [UUID]
    public init(upserts: [LibraryItem] = [], removals: [UUID] = []) { self.upserts = upserts; self.removals = removals }
    public var isEmpty: Bool { upserts.isEmpty && removals.isEmpty }
}

/// Compact binary form of the private inventory (vault format v2).
///
/// Record (little-endian):
///
/// | Field | Size | Present when |
/// | --- | --- | --- |
/// | flags | 1 | always: 0x01 folder, 0x02 annotation, 0x04 parent, 0x08 content ID, 0x10 poster time (read only), 0x20 deleted date, 0x40 thumbnail, 0x80 dates |
/// | id | 16 | always |
/// | parent | 16 | 0x04 |
/// | content ID | 16 | 0x08 |
/// | size | 8 (Int64) | always, 0…2⁴⁰ |
/// | modified | 8 (Float64, seconds since 2001) | always, finite |
/// | poster time | 8 (Float64) | 0x10, finite and ≥ 0 |
/// | deleted date | 8 (Float64, seconds since 2001) | 0x20, finite |
/// | name length | 2 (UInt16) then UTF-8 name | always, 1…255 bytes |
/// | thumbnail | 1 (UInt8 length, 37 or 69) then `ThumbnailChoice` | 0x40: the video's chosen still or live thumbnail and its square crop (formerly a color tag list here, refused) |
/// | added date, created date | 8 + 8 (Float64, seconds since 2001) | 0x80, both finite: when the item entered the library, and the original's creation date |
/// | annotation | 3 (AN1 marker), 2 (UInt16 length) then validated encoded metadata | 0x02, 1…16384 bytes |
///
/// A snapshot is `FMI2`, UInt32 version 1, UInt64 count, then the records. A journal
/// entry is UInt32 upsert count, records, UInt32 removal count, then 16-byte IDs.
/// Decoding is bounded and fails closed on any unknown flag, invalid value or trailing byte.
public enum InventoryCodec {
    public static let maximumItems = 2_000_000
    public static let snapshotMagic: [UInt8] = Array("FMI2".utf8)
    static let maximumRecordBytes = 512 + ItemAnnotation.maximumEncodedBytes
    private static let knownFlags: UInt8 = 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x20 | 0x40 | 0x80

    // MARK: Encoding

    public static func encodeSnapshot<S: Sequence>(_ items: S, count: Int) -> Data where S.Element == LibraryItem {
        var writer = ByteWriter(capacity: 16 + count * 72)
        writer.bytes(snapshotMagic); writer.u32(1); writer.u64(UInt64(count))
        var written = 0
        for item in items { encode(item, into: &writer); written += 1 }
        precondition(written == count, "Snapshot count does not match its items")
        return writer.data
    }
    public static func encodeChange(_ change: InventoryChange) -> Data {
        var writer = ByteWriter(capacity: 8 + change.upserts.count * 80 + change.removals.count * 16)
        writer.u32(UInt32(change.upserts.count))
        for item in change.upserts { encode(item, into: &writer) }
        writer.u32(UInt32(change.removals.count))
        for id in change.removals { writer.uuid(id) }
        return writer.data
    }
    static func encode(_ item: LibraryItem, into writer: inout ByteWriter) {
        var flags: UInt8 = 0
        if item.folder { flags |= 0x01 }
        if item.parent != nil { flags |= 0x04 }
        if item.contentID != nil { flags |= 0x08 }
        // 0x10 (a bare poster time) is read but no longer written: 0x40 carries the whole choice.
        let thumbnail = item.thumbnail.map { $0.encoded() }
        // Inventory.check validates every item before publication. If an
        // invalid caller bypasses it, preserve a deliberately invalid marker
        // rather than silently dropping user data.
        let annotation = item.annotation.map { (try? $0.encoded(privateMode: true, kind: item.kind)) ?? Data([0]) }
        if annotation != nil { flags |= 0x02 }
        if thumbnail != nil { flags |= 0x40 }
        if item.trashed != nil { flags |= 0x20 }
        let dates = item.added.map { added in (added.timeIntervalSinceReferenceDate, (item.created ?? added).timeIntervalSinceReferenceDate) }
        if let dates, dates.0.isFinite, dates.1.isFinite { flags |= 0x80 }
        writer.u8(flags)
        writer.uuid(item.id)
        if let parent = item.parent { writer.uuid(parent) }
        if let content = item.contentID { writer.uuid(content) }
        writer.u64(UInt64(bitPattern: item.size))
        writer.f64(item.modified.timeIntervalSinceReferenceDate)
        if let trashed = item.trashed { writer.f64(trashed.timeIntervalSinceReferenceDate) }
        let name = Array(item.name.utf8)
        writer.u16(UInt16(truncatingIfNeeded: name.count)); writer.bytes(name)
        if let thumbnail { writer.u8(UInt8(thumbnail.count)); writer.bytes(thumbnail) }
        if flags & 0x80 != 0, let dates { writer.f64(dates.0); writer.f64(dates.1) }
        if let annotation { writer.bytes([0x41, 0x4e, 0x31]); writer.u16(UInt16(annotation.count)); writer.bytes(annotation) }
    }

    /// Exact encoded length, without allocating a copy of the inventory.
    static func encodedSize(_ item: LibraryItem) -> Int {
        let dates = item.added.map { ($0.timeIntervalSinceReferenceDate, (item.created ?? $0).timeIntervalSinceReferenceDate) }
        let thumbnail = item.thumbnail.map { 1 + $0.encoded().count } ?? 0
        let annotation = item.annotation.map { 5 + ((try? $0.encoded(privateMode: true, kind: item.kind))?.count ?? 1) } ?? 0
        return 35 + (item.parent == nil ? 0 : 16) + (item.contentID == nil ? 0 : 16)
            + (item.trashed == nil ? 0 : 8) + item.name.utf8.count + thumbnail + annotation
            + (dates.map { $0.0.isFinite && $0.1.isFinite } == true ? 16 : 0)
    }

    // MARK: Decoding

    public static func decodeSnapshot(_ data: Data) throws -> [LibraryItem] {
        try data.withUnsafeBytes { raw in
            var reader = ByteReader(raw)
            guard try reader.bytes(4).elementsEqual(snapshotMagic) else { throw FMError.invalidData }
            guard try reader.u32() == 1 else { throw FMError.unsupported("Unknown private inventory version.") }
            let count = try reader.u64()
            // Each record needs at least 35 bytes, which bounds the count by the input size.
            guard count <= UInt64(maximumItems), count <= UInt64(reader.remaining / 35) else { throw FMError.invalidData }
            var items: [LibraryItem] = []; items.reserveCapacity(Int(count))
            for _ in 0..<count { items.append(try decodeItem(&reader)) }
            guard reader.remaining == 0 else { throw FMError.invalidData }
            return items
        }
    }
    public static func decodeChange(_ data: Data) throws -> InventoryChange {
        try data.withUnsafeBytes { raw in
            var reader = ByteReader(raw)
            let upsertCount = try reader.u32()
            guard upsertCount <= UInt32(maximumItems), Int(upsertCount) <= reader.remaining / 35 else { throw FMError.invalidData }
            var change = InventoryChange()
            change.upserts.reserveCapacity(Int(upsertCount))
            for _ in 0..<upsertCount { change.upserts.append(try decodeItem(&reader)) }
            let removalCount = try reader.u32()
            guard removalCount <= UInt32(maximumItems), Int(removalCount) * 16 == reader.remaining else { throw FMError.invalidData }
            change.removals.reserveCapacity(Int(removalCount))
            for _ in 0..<removalCount { change.removals.append(try reader.uuid()) }
            return change
        }
    }
    static func decodeItem(_ reader: inout ByteReader) throws -> LibraryItem {
        let flags = try reader.u8()
        guard flags & ~knownFlags == 0 else { throw FMError.unsupported("This version cannot open the library’s inventory format.") }
        let id = try reader.uuid()
        let parent = flags & 0x04 != 0 ? try reader.uuid() : nil
        let content = flags & 0x08 != 0 ? try reader.uuid() : nil
        let size = Int64(bitPattern: try reader.u64())
        let modified = try reader.f64()
        let poster = flags & 0x10 != 0 ? try reader.f64() : nil
        let trashed = flags & 0x20 != 0 ? try reader.f64() : nil
        guard (0...(Int64(1) << 40)).contains(size), modified.isFinite,
              poster.map({ $0.isFinite && $0 >= 0 }) ?? true, trashed?.isFinite ?? true else { throw FMError.invalidData }
        let nameLength = Int(try reader.u16())
        guard (1...255).contains(nameLength), let name = String(validating: try reader.bytes(nameLength), as: UTF8.self) else { throw FMError.invalidData }
        var thumbnail = poster.map { ThumbnailChoice(mode: .still, revision: ThumbnailChoice.legacy, start: $0) }
        if flags & 0x40 != 0 {
            // 0x40 once marked a color tag list in this place (a count of 1...16). A thumbnail is
            // 37 or 69 bytes long; anything else is that retired format, refused like before (no
            // repair). A thumbnail that does not decode costs only the thumbnail.
            let length = Int(try reader.u8())
            guard length == 37 || length == 69 else { throw FMError.unsupported("This version cannot open the library’s inventory format.") }
            thumbnail = ThumbnailChoice(encoded: Data(try reader.bytes(length)))
        }
        var dates: (Double, Double)?
        if flags & 0x80 != 0 {
            let added = try reader.f64(), created = try reader.f64()
            guard added.isFinite, created.isFinite else { throw FMError.invalidData }
            dates = (added, created)
        }
        var item = LibraryItem(id: id, parent: parent, name: name, folder: flags & 0x01 != 0, size: size)
        item.modified = Date(timeIntervalSinceReferenceDate: modified)
        item.contentID = content
        item.thumbnail = thumbnail
        if flags & 0x02 != 0 {
            // 0x02 previously marked a retired favorite bit with no tail.
            // Require the new marker so that format remains explicitly refused.
            guard reader.remaining >= 5, try reader.bytes(3).elementsEqual([0x41, 0x4e, 0x31]) else {
                throw FMError.unsupported("This version cannot open the library’s inventory format.")
            }
            let length = Int(try reader.u16())
            guard (1...ItemAnnotation.maximumEncodedBytes).contains(length) else { throw FMError.invalidData }
            let annotation = try ItemAnnotation.decode(Data(try reader.bytes(length)), privateMode: true)
            try annotation.validate(privateMode: true, kind: item.kind)
            item.annotation = annotation.isEmpty ? nil : annotation
        }
        item.trashed = trashed.map { Date(timeIntervalSinceReferenceDate: $0) }
        // Records without dates (made before they existed) keep none, rather than "now".
        item.added = dates.map { Date(timeIntervalSinceReferenceDate: $0.0) }
        item.created = dates.map { Date(timeIntervalSinceReferenceDate: $0.1) }
        return item
    }
}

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
    mutating func bytes(_ count: Int) throws -> UnsafeRawBufferPointer.SubSequence {
        guard count >= 0, count <= remaining else { throw FMError.invalidData }
        defer { offset += count }
        return base[offset..<(offset + count)]
    }
    mutating func u8() throws -> UInt8 { try bytes(1).first! }
    mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
    mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func u64() throws -> UInt64 { try integer(UInt64.self) }
    mutating func f64() throws -> Double { Double(bitPattern: try u64()) }
    mutating func uuid() throws -> UUID {
        let raw = try bytes(16)
        var value: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: raw) }
        return UUID(uuid: value)
    }
    private mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let raw = try bytes(MemoryLayout<T>.size)
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: raw) }
        return T(littleEndian: value)
    }
}
