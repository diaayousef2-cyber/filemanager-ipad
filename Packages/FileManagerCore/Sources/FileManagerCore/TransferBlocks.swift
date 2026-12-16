import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// Which 1 MiB blocks of a file are written, as a bitmap.
public struct BlockMap: Codable, Equatable, Sendable {
    public static let size: Int64 = 1_048_576
    public let count: Int
    private var bits: [UInt64]
    public private(set) var done = 0

    public init(total: Int64) {
        count = Int(max(0, (total + Self.size - 1) / Self.size))
        bits = Array(repeating: 0, count: (count + 63) / 64)
    }
    public var complete: Bool { done == count }
    public func contains(_ block: Int) -> Bool {
        guard block >= 0, block < count else { return false }
        return bits[block >> 6] & (1 << UInt64(block & 63)) != 0
    }
    public mutating func insert(_ block: Int) {
        guard block >= 0, block < count, !contains(block) else { return }
        bits[block >> 6] |= 1 << UInt64(block & 63)
        done += 1
    }
    public mutating func removeAll() { bits = Array(repeating: 0, count: bits.count); done = 0 }
    /// The first missing block at or after `start`.
    public func firstGap(from start: Int = 0) -> Int? {
        var block = max(0, start)
        while block < count {
            let word = bits[block >> 6] >> UInt64(block & 63)
            if word == UInt64.max >> UInt64(block & 63) { block = (block | 63) + 1; continue }
            if !contains(block) { return block }
            block += 1
        }
        return nil
    }
    /// The end of the run of missing blocks starting at `start`.
    public func gapEnd(from start: Int) -> Int {
        var block = start
        while block < count, !contains(block) { block += 1 }
        return block
    }
    /// Runs of missing blocks, in order.
    public var gaps: [Range<Int>] {
        var result: [Range<Int>] = []
        var block = 0
        while let start = firstGap(from: block) {
            let end = gapEnd(from: start)
            result.append(start..<end)
            block = end
        }
        return result
    }

    enum CodingKeys: String, CodingKey { case count, bits }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        count = try values.decode(Int.self, forKey: .count)
        guard count >= 0, count <= Int(DownloadPolicy.maximum / Self.size) + 1 else { throw FMError.invalidData }
        let data = try values.decode(Data.self, forKey: .bits)
        guard data.count == ((count + 63) / 64) * 8 else { throw FMError.invalidData }
        bits = stride(from: 0, to: data.count, by: 8).map { start -> UInt64 in
            var word: UInt64 = 0
            for byte in 0..<8 {
                let value = UInt64(data[data.startIndex + start + byte])
                word |= value << UInt64(8 * byte)
            }
            return word
        }
        if count & 63 != 0, let last = bits.last { bits[bits.count - 1] = last & ((1 << UInt64(count & 63)) - 1) }
        done = bits.reduce(0) { $0 + $1.nonzeroBitCount }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(count, forKey: .count)
        var data = Data(capacity: bits.count * 8)
        for word in bits { for byte in 0..<8 { data.append(UInt8(truncatingIfNeeded: word >> UInt64(8 * byte))) } }
        try values.encode(data, forKey: .bits)
    }
}

/// Splitting work between connections: each connection owns a run of blocks from its cursor to
/// its end; a new connection takes a missing run nobody owns, or the back half of the largest
/// remaining run (so fast connections help slow ones until the file is done).
public enum RegionPlanner {
    public struct Region: Equatable, Sendable {
        public var cursor: Int
        public var end: Int
        public init(cursor: Int, end: Int) { self.cursor = cursor; self.end = end }
        public var remaining: Int { max(0, end - cursor) }
    }

    /// The next region to start, and the index of an active region whose end moves to its start.
    public static func next(map: BlockMap, active: [Region], minimum: Int = 2) -> (region: Region, shrinks: Int?)? {
        // A missing run nobody is downloading.
        var block = 0
        while let start = map.firstGap(from: block) {
            let end = map.gapEnd(from: start)
            var cursor = start
            while cursor < end {
                if let owner = active.first(where: { cursor >= $0.cursor && cursor < $0.end }) { cursor = owner.end; continue }
                let stop = active.filter { $0.cursor > cursor && $0.cursor < end }.map(\.cursor).min() ?? end
                return (Region(cursor: cursor, end: stop), nil)
            }
            block = end
        }
        // Otherwise share the largest run that is still long enough.
        guard let (index, largest) = active.enumerated().max(by: { $0.element.remaining < $1.element.remaining }),
              largest.remaining >= 2 * max(1, minimum) else { return nil }
        let middle = largest.cursor + largest.remaining / 2
        return (Region(cursor: middle, end: largest.end), index)
    }
}

/// What a downloaded piece of a stream contains, and where its real data starts.
public enum StreamPayload: String, Codable, Sendable {
    case transportStream, fragmentedMP4, packedAudio, webVTT, ttml, webM, other

    /// The kind of `data` and the number of leading bytes to drop. Some sites disguise segments
    /// as pictures by putting an image header in front of the transport stream.
    public static func sniff(_ data: Data) -> (kind: StreamPayload, skip: Int) {
        let bytes = [UInt8](data.prefix(65_536))
        guard bytes.count >= 4 else { return (.other, 0) }
        if isTS(bytes, at: 0) { return (.transportStream, 0) }
        if bytes.count >= 8 {
            let type = String(decoding: bytes[4..<8], as: UTF8.self)
            if ["ftyp", "styp", "moof", "moov", "sidx", "emsg", "prft", "free", "mdat"].contains(type) { return (.fragmentedMP4, 0) }
        }
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33, bytes.count >= 10 {
            let size = Int(bytes[6] & 0x7F) << 21 | Int(bytes[7] & 0x7F) << 14 | Int(bytes[8] & 0x7F) << 7 | Int(bytes[9] & 0x7F)
            let after = 10 + size
            if after < bytes.count, isTS(bytes, at: after) { return (.transportStream, after) }
            return (.packedAudio, 0)
        }
        if bytes[0] == 0x1A, bytes[1] == 0x45, bytes[2] == 0xDF, bytes[3] == 0xA3 { return (.webM, 0) }
        let text = String(decoding: bytes.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        if trimmed.hasPrefix("WEBVTT") { return (.webVTT, 0) }
        if trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<tt") { return trimmed.contains("<tt") || trimmed.contains("ttml") ? (.ttml, 0) : (.other, 0) }
        if bytes[0] == 0xFF, bytes[1] & 0xF0 == 0xF0 { return (.packedAudio, 0) }
        if bytes[0] == 0x0B, bytes[1] == 0x77 { return (.packedAudio, 0) }
        // A disguised transport stream: find three sync bytes 188 apart.
        var offset = 1
        while offset + 376 < bytes.count {
            if isTS(bytes, at: offset) { return (.transportStream, offset) }
            offset += 1
        }
        return (.other, 0)
    }

    private static func isTS(_ bytes: [UInt8], at offset: Int) -> Bool {
        guard offset + 188 * 2 < bytes.count else { return offset < bytes.count && bytes[offset] == 0x47 && bytes.count - offset < 377 && (bytes.count - offset) % 188 == 0 }
        return bytes[offset] == 0x47 && bytes[offset + 188] == 0x47 && bytes[offset + 376] == 0x47
    }

    /// Whether `data` is a web page or an error message instead of media.
    public static func looksLikePage(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html") || head.hasPrefix("<head") || head.hasPrefix("<body")
            || (head.hasPrefix("{") && head.contains("\"error"))
    }
}

public enum HLSDecryption {
    /// AES-128-CBC with PKCS#7 padding (RFC 8216 §5.2).
    public static func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        #if canImport(CommonCrypto)
        guard key.count == 16, iv.count == 16, !data.isEmpty, data.count % 16 == 0 else { throw FMError.unsupported("A stream segment is not correctly encrypted. The download will try it again.") }
        var output = Data(count: data.count + 16)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, 16, ivBytes.baseAddress, input.baseAddress, data.count, out.baseAddress, out.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw FMError.unsupported("A stream segment could not be decrypted with its key. The download will try it again.") }
        output.removeSubrange(moved..<output.count)
        return output
        #else
        throw FMError.unsupported("Encrypted streams need Apple's crypto library.")
        #endif
    }
}
