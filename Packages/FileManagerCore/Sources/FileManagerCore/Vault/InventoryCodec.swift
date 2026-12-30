import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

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
/// A thumbnail or annotation that this version cannot read costs only itself, never its record.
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
        let annotation = annotationBytes(item)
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

    /// `Inventory.check` validates every item before it is recorded, so nothing is dropped here.
    private static func annotationBytes(_ item: LibraryItem) -> Data? { item.annotation.flatMap { try? $0.encoded(privateMode: true) } }

    /// Exact encoded length, without allocating a copy of the inventory.
    static func encodedSize(_ item: LibraryItem) -> Int {
        let dates = item.added.map { ($0.timeIntervalSinceReferenceDate, (item.created ?? $0).timeIntervalSinceReferenceDate) }
        let thumbnail = item.thumbnail.map { 1 + $0.encoded().count } ?? 0
        let annotation = annotationBytes(item).map { 5 + $0.count } ?? 0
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
        var item = LibraryItem(id: id, parent: parent, name: name, folder: flags & 0x01 != 0, size: size, modified: Date(timeIntervalSinceReferenceDate: modified))
        item.contentID = content
        if thumbnail != nil { item.thumbnail = thumbnail }
        if flags & 0x02 != 0 {
            // 0x02 previously marked a retired favorite bit with no tail.
            // Require the new marker so that format remains explicitly refused.
            guard reader.remaining >= 5, try reader.bytes(3).elementsEqual([0x41, 0x4e, 0x31]) else {
                throw FMError.unsupported("This version cannot open the library’s inventory format.")
            }
            let length = Int(try reader.u16())
            guard (1...ItemAnnotation.maximumEncodedBytes).contains(length) else { throw FMError.invalidData }
            item.annotation = ItemAnnotation.surviving(Data(try reader.bytes(length)))
        }
        item.trashed = trashed.map { Date(timeIntervalSinceReferenceDate: $0) }
        // Records without dates (made before they existed) keep none, rather than "now".
        item.added = dates.map { Date(timeIntervalSinceReferenceDate: $0.0) }
        item.created = dates.map { Date(timeIntervalSinceReferenceDate: $0.1) }
        return item
    }
}

// MARK: Snapshots on disk

extension InventoryCodec {
    /// The snapshot length is authenticated by the encrypted container. Produce one
    /// chunk at a time, retaining at most one chunk and the overflow record.
    static func writeSnapshot<C: Collection>(_ items: C, count: Int, maximum: Int,
                                               to url: URL, master: SymmetricKey, id: UUID,
                                               replacing: Bool) throws where C.Element == LibraryItem {
        guard count == items.count, count <= maximumItems else { throw FMError.tooLarge }
        var length = 16
        for (index, item) in items.enumerated() {
            if index & 4095 == 0 { try Task.checkCancellation() }
            length += encodedSize(item)
            guard length <= maximum else { throw FMError.tooLarge }
        }
        var header = ByteWriter(capacity: 16)
        header.bytes(snapshotMagic); header.u32(1); header.u64(UInt64(count))
        var next = items.makeIterator(), pending = header.data, position = 0
        try CryptoReader.write(length: UInt64(length), to: url, master: master, id: id,
                               domain: VaultLedger.domain, replacing: replacing) { offset, amount in
            guard offset == UInt64(position) else { throw FMError.invalidData }
            var writer = ByteWriter(capacity: amount + InventoryCodec.maximumRecordBytes)
            writer.bytes(pending)
            while writer.data.count < amount {
                guard let item = next.next() else { throw FMError.invalidData }
                encode(item, into: &writer)
            }
            let bytes = writer.data
            pending = Data(bytes.dropFirst(amount))
            position += amount
            if position == length {
                guard pending.isEmpty, next.next() == nil else { throw FMError.invalidData }
            }
            return bytes.count == amount ? bytes : Data(bytes.prefix(amount))
        }
    }

    /// Reads a snapshot through a bounded, authenticated window. The same record decoder is used for
    /// the journal and for the in-memory form. `visit` receives every record in file order.
    static func decodeSnapshot(_ source: CryptoReader, maximum: Int, prepare: (Int) -> Void = { _ in }, visit: (LibraryItem) throws -> Void) throws {
        guard maximum >= 16, source.size <= UInt64(maximum) else { throw FMError.tooLarge }
        guard source.size >= 16 else { throw FMError.invalidData }
        // Records left from the window before, then one more megabyte.
        var window = Data(), done = false, total: UInt64 = 0, read: UInt64 = 0
        try source.forEachRecord { index, plain in
            read += UInt64(plain.count)
            let last = read == source.size
            if window.isEmpty { window = plain } else { window.append(plain) }
            let used: Int = try window.withUnsafeBytes { raw in
                var reader = ByteReader(raw)
                if index == 0 {
                    total = try snapshotCount(&reader, size: source.size)
                    prepare(Int(total))
                }
                while total > 0, last || reader.remaining >= maximumRecordBytes {
                    if total & 4095 == 0 { try Task.checkCancellation() }
                    try visit(decodeItem(&reader)); total -= 1
                }
                if last { guard total == 0, reader.remaining == 0 else { throw FMError.invalidData }; done = true }
                return reader.offset
            }
            window = Data(window.dropFirst(used))
        }
        guard done else { throw FMError.invalidData }
    }
    private static func snapshotCount(_ reader: inout ByteReader, size: UInt64) throws -> UInt64 {
        guard try reader.bytes(4).elementsEqual(snapshotMagic) else { throw FMError.invalidData }
        guard try reader.u32() == 1 else { throw FMError.unsupported("Unknown private inventory version.") }
        let count = try reader.u64()
        // Each record needs at least 35 bytes, which bounds the count by the input size.
        guard count <= UInt64(maximumItems), count <= (size - 16) / 35 else { throw FMError.invalidData }
        return count
    }

    /// Recover the complete records before the first broken chunk and after the last.
    /// A suffix has no record-start marker: prove its alignment all the way to EOF before
    /// yielding even its first record. The caller retains only the recovered inventory;
    /// the decoder holds at most a small number of chunks and one incomplete record.
    private enum RecoverySyntax: Error { case misaligned }

    static func visitSurvivors(_ source: CryptoReader, maximum: Int, visit: (LibraryItem) throws -> Void) throws {
        try visitSurvivors(size: source.size, maximum: maximum, readChunk: {
            try source.read(offset: $0 * UInt64(CryptoReader.chunkSize), count: CryptoReader.chunkSize)
        }, visit: visit)
    }

    static func visitSurvivors(size: UInt64, maximum: Int, readChunk: (UInt64) throws -> Data,
                               visit: (LibraryItem) throws -> Void) throws {
        guard maximum >= 16, size >= 16, size <= UInt64(maximum) else { return }
        let chunks = CryptoReader.records(size), chunk = UInt64(CryptoReader.chunkSize)
        var prefixOpen = true, prefixHeader = true, prefixRemaining = 0, emitted = 0
        var partial = Data(), afterDamage: UInt64?

        // Borrow the first trial window directly: a long run of bad starts must not copy
        // the first megabyte for every offset. Only the trailing incomplete record is kept.
        func page(_ bytes: Data, skip: Int = 0, final: Bool, prefix: Bool,
                  header: inout Bool, remaining: inout Int, output: (LibraryItem) throws -> Void) throws -> Data {
            try bytes.withUnsafeBytes { raw in
                var reader = ByteReader(UnsafeRawBufferPointer(rebasing: raw[skip...]))
                if header {
                    do { remaining = Int(try snapshotCount(&reader, size: size)) }
                    catch { throw RecoverySyntax.misaligned }
                    header = false
                }
                while reader.remaining > 0, final || reader.remaining >= maximumRecordBytes {
                    if remaining == 0 {
                        if prefix { return Data() }
                        throw RecoverySyntax.misaligned
                    }
                    if remaining & 1023 == 0 { try Task.checkCancellation() }
                    let item: LibraryItem
                    do { item = try decodeItem(&reader) }
                    catch { throw RecoverySyntax.misaligned }
                    try output(item); remaining -= 1
                }
                return reader.remaining == 0 || (prefix && remaining == 0) ? Data() : Data(raw[(skip + reader.offset)...])
            }
        }
        func consumeHead(_ bytes: Data, final: Bool) throws {
            guard prefixOpen else { return }
            if partial.isEmpty { partial = bytes } else { partial.append(bytes) }
            do {
                partial = try page(partial, final: final, prefix: true, header: &prefixHeader,
                                   remaining: &prefixRemaining) { item in try visit(item); emitted += 1 }
                prefixOpen = !final && prefixRemaining != 0
            } catch RecoverySyntax.misaligned { prefixOpen = false }
            if !prefixOpen { partial = Data() }
        }
        func block(_ i: UInt64) throws -> Data {
            let data = try readChunk(i)
            guard data.count == Int(min(chunk, size - i * chunk)) else { throw FMError.invalidData }
            return data
        }
        for i in 0..<chunks {
            try Task.checkCancellation()
            let bytes: Data
            do { bytes = try block(i) }
            catch let error where KeyDerivation.isDamage(error) {
                try consumeHead(Data(), final: true)
                afterDamage = i + 1
                continue
            }
            try consumeHead(bytes, final: i + 1 == chunks)
        }

        guard let first = afterDamage, first < chunks, emitted < maximumItems else { return }
        let initial = try block(first)
        func tail(from offset: Int, output: (LibraryItem) throws -> Void) throws {
            var header = false, budget = maximumItems - emitted
            var rest = try page(initial, skip: offset, final: first + 1 == chunks, prefix: false,
                                header: &header, remaining: &budget, output: output)
            for i in (first + 1)..<chunks {
                try Task.checkCancellation()
                let next = try block(i)
                if rest.isEmpty { rest = next } else { rest.append(next) }
                rest = try page(rest, final: i + 1 == chunks, prefix: false,
                                header: &header, remaining: &budget, output: output)
            }
        }
        for start in 0..<min(initial.count, maximumRecordBytes) {
            if start & 63 == 0 { try Task.checkCancellation() }
            do { try tail(from: start) { _ in } }
            catch RecoverySyntax.misaligned { continue }
            // Replay the proven range directly into the caller's dictionary. No decoded
            // suffix array, whole-snapshot Data, or plaintext scratch file is needed.
            try tail(from: start, output: visit)
            return
        }
    }

    static func survivors(_ source: CryptoReader, maximum: Int) throws -> [LibraryItem] {
        var result: [LibraryItem] = []
        try visitSurvivors(source, maximum: maximum) { result.append($0) }
        return result
    }
}
