import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#elseif FM_HOST_CRYPTO
import Crypto
import _CryptoExtras
#endif

/// Which 1 MiB blocks of a file are written, as a bitmap.
public struct BlockMap: Codable, Equatable, Sendable {
    public static let size: Int64 = 1_048_576
    public let count: Int
    private var bits: [UInt64]
    public private(set) var done = 0
    // Derived in memory only. No extra bytes in public/private checkpoints and no invalidation scans.
    private var firstMissing = 0
    private var highest = -1

    public init(total: Int64) {
        // Raw lengths may come from out-of-date metadata. The download engine itself caps
        // resources at one TiB; never overflow or allocate an unbounded bitmap before validation.
        let length = min(DownloadPolicy.maximum, max(0, total))
        count = length == 0 ? 0 : Int((length - 1) / Self.size + 1)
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
        done += 1; highest = max(highest, block)
        if block == firstMissing { firstMissing = nextBit(from: block + 1, before: count, present: false) }
    }
    /// Index of the next matching bit. A 200 GiB file has only 3,200 words to visit even
    /// in its worst case. Masking the first word also handles an unaligned seek without a loop.
    private func nextBit(from start: Int, before limit: Int, present: Bool) -> Int {
        let start = max(0, start), end = min(count, max(0, limit))
        guard start < end else { return end }
        var word = start >> 6
        let last = (end - 1) >> 6
        var found = (present ? bits[word] : ~bits[word]) & (UInt64.max << UInt64(start & 63))
        while true {
            if found != 0 { return min(end, word * 64 + found.trailingZeroBitCount) }
            guard word < last else { return end }
            word += 1; found = present ? bits[word] : ~bits[word]
        }
    }
    public func firstGap(from start: Int = 0) -> Int? {
        guard !complete else { return nil }
        if start <= firstMissing { return firstMissing }
        let gap = nextBit(from: start, before: count, present: false)
        return gap < count ? gap : nil
    }
    /// The exclusive end of the contiguous missing range, optionally stopping at an active worker.
    public func gapEnd(from start: Int, before limit: Int = .max) -> Int {
        nextBit(from: start, before: limit, present: true)
    }
    /// Highest block the durable bitmap claims, without inspecting every potential empty block.
    public var lastPresent: Int? { highest >= 0 ? highest : nil }
    /// How many blocks of a range are written.
    public func count(in range: Range<Int>) -> Int {
        let start = max(0, range.lowerBound), end = min(count, range.upperBound)
        guard start < end else { return 0 }
        var total = 0, word = start >> 6
        let last = (end - 1) >> 6
        while word <= last {
            var value = bits[word]
            if word == start >> 6 { value &= UInt64.max << UInt64(start & 63) }
            if word == last, end & 63 != 0 { value &= (1 << UInt64(end & 63)) - 1 }
            total += value.nonzeroBitCount
            word += 1
        }
        return total
    }
    /// The written share of each of `cells` equal parts of the file, for drawing it.
    public func shares(cells: Int) -> [Float] {
        guard count > 0, cells > 0 else { return [] }
        let cells = min(cells, count)
        return (0..<cells).map { cell in
            let from = cell * count / cells, to = (cell + 1) * count / cells
            return Float(count(in: from..<to)) / Float(max(1, to - from))
        }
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
        if let word = bits.lastIndex(where: { $0 != 0 }) { highest = word * 64 + 63 - bits[word].leadingZeroBitCount }
        firstMissing = nextBit(from: 0, before: count, present: false)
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
        public var remaining: Int { end > max(0, cursor) ? end - max(0, cursor) : 0 }
    }

    /// The next region to start, and the index of an active region whose end moves to its start.
    public static func next(map: BlockMap, active: [Region], minimum: Int = 2) -> (region: Region, shrinks: Int?)? {
        guard !map.complete else { return nil }
        // Skip the entire owned span before examining its bitmap. Splitting one enormous run
        // 32 ways should not rescan the same 200,000 missing blocks 32 times.
        var block = 0
        while let start = map.firstGap(from: block) {
            var ownedTo = start, stop = map.count
            for worker in active where worker.cursor < worker.end {
                if worker.cursor <= start, start < worker.end { ownedTo = max(ownedTo, min(map.count, worker.end)) }
                else if worker.cursor > start { stop = min(stop, worker.cursor) }
            }
            if ownedTo > start { block = ownedTo; continue }
            return (Region(cursor: start, end: map.gapEnd(from: start, before: stop)), nil)
        }
        // A normal in-flight span is entirely missing past its cursor and lies inside the map.
        // Split it in two, returning the original index so the caller can transfer ownership.
        var best: Int?, largestWidth = 0
        for (i, worker) in active.enumerated() where worker.cursor >= 0 && worker.end <= map.count && worker.remaining > largestWidth {
            best = i; largestWidth = worker.remaining
        }
        guard let index = best else { return nil }
        let largest = active[index]
        guard largest.remaining / 2 >= max(1, minimum) else { return nil }
        let middle = largest.cursor + largest.remaining / 2
        return (Region(cursor: middle, end: largest.end), index)
    }

    /// The same for connections whose speeds are known (`rates`, bytes a second, zero while unknown). The run
    /// that would finish last is shared, in the ratio of the speeds, so that both parts end together: a slow
    /// connection keeps little. `starts` are blocks a run should begin with (parts of them are saved already).
    public static func next(map: BlockMap, active: [Region], rates: [Double], starts: [Int] = []) -> (region: Region, shrinks: Int?)? {
        if let free = next(map: map, active: active, minimum: .max) {
            let stop = starts.filter { $0 > free.region.cursor && $0 < free.region.end }.min() ?? free.region.end
            return (Region(cursor: free.region.cursor, end: stop), nil)
        }
        let known = rates.filter { $0.isFinite && $0 > 0 }
        let scale = known.max() ?? 1
        let usual = known.isEmpty ? 1 : known.reduce(0) { $0 + $1 / scale } / Double(known.count)
        func relative(_ i: Int) -> Double {
            guard rates.indices.contains(i), rates[i].isFinite, rates[i] > 0 else { return usual }
            return max(.leastNormalMagnitude, rates[i] / scale)
        }
        var best: (index: Int, wait: Double)?
        for (index, worker) in active.enumerated() where worker.cursor >= 0 && worker.end <= map.count && worker.remaining >= 2 {
            let rate = relative(index)
            let wait = Double(worker.remaining) / rate
            if best == nil || wait > best!.wait { best = (index, wait) }
        }
        guard let best else { return nil }
        let owner = active[best.index], rate = relative(best.index)
        // The block it is reading stays with it.
        let kept = min(owner.remaining - 1, max(1, Int((Double(owner.remaining) * (rate / (rate + usual))).rounded())))
        return (Region(cursor: owner.cursor + kept, end: owner.end), best.index)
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
        #elseif FM_HOST_CRYPTO
        // The checks that run off Apple's systems.
        guard key.count == 16, iv.count == 16, !data.isEmpty, data.count % 16 == 0 else { throw FMError.unsupported("A stream segment is not correctly encrypted. The download will try it again.") }
        do { return try AES._CBC.decrypt(data, using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: iv)) }
        catch { throw FMError.unsupported("A stream segment could not be decrypted with its key. The download will try it again.") }
        #else
        throw FMError.unsupported("Encrypted streams need Apple's crypto library.")
        #endif
    }
}
