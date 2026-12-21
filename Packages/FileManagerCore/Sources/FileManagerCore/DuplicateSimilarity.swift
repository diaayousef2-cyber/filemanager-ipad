import Foundation

/// Compact visual evidence, independent of the original resolution. No source pixels are retained.
public struct VisualFingerprint: Hashable, Sendable {
    private let horizontal: UInt64, vertical: UInt64, tilesLow: UInt64, tilesHigh: UInt64
    private let luminance: UInt8, chromaRed: UInt8, chromaBlue: UInt8

    /// 9×8 RGBA pixels, oriented as displayed. Flat frames are not evidence:
    /// unrelated black intros should not be treated as matching content.
    public init?(rgba: [UInt8]) {
        guard rgba.count == 9 * 8 * 4 else { return nil }
        var luma = [Int](repeating: 0, count: 72), tiles = [Int](repeating: 0, count: 16)
        var sum = 0, red = 0, blue = 0
        for i in 0..<72 {
            let p = i * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            let y = (77 * r + 150 * g + 29 * b) >> 8
            luma[i] = y; sum += y; red += r - y; blue += b - y
            if i % 9 < 8 { tiles[(i / 9 / 2) * 4 + (i % 9) / 2] += y }
        }
        let mean = sum / 72
        guard luma.reduce(0, { $0 + abs($1 - mean) }) >= 72 * 5 else { return nil }
        var x: UInt64 = 0, y: UInt64 = 0, low: UInt64 = 0, high: UInt64 = 0
        for row in 0..<8 {
            for col in 0..<8 {
                let bit = UInt64(1) << (row * 8 + col), value = luma[row * 9 + col]
                if value > luma[row * 9 + col + 1] + 3 { x |= bit }
                if value > luma[((row + 1) % 8) * 9 + col] + 3 { y |= bit }
            }
        }
        for i in 0..<8 {
            low |= UInt64(tiles[i] / 4) << (i * 8); high |= UInt64(tiles[8 + i] / 4) << (i * 8)
        }
        horizontal = x; vertical = y; tilesLow = low; tilesHigh = high
        luminance = UInt8(mean); chromaRed = UInt8(clamping: 128 + red / 72); chromaBlue = UInt8(clamping: 128 + blue / 72)
    }

    /// A fast upper bound rejects distant pairs before the 16 spatial comparisons.
    fileprivate func match(to other: Self) -> Double? {
        let edgeDistance = (horizontal ^ other.horizontal).nonzeroBitCount + (vertical ^ other.vertical).nonzeroBitCount
        let delta = Int(luminance) - Int(other.luminance)
        let colorDistance = abs(delta) + abs(Int(chromaRed) - Int(other.chromaRed)) + abs(Int(chromaBlue) - Int(other.chromaBlue))
        let upper = 1 - Double(edgeDistance) / 128 - min(0.30, Double(colorDistance) / 600)
        guard upper >= VisualSimilarity.frameThreshold else { return nil }
        let exposure = min(20, max(-20, delta))
        var spatial = 0
        for i in 0..<8 {
            let shift = i * 8
            spatial += abs(Int((tilesLow >> shift) & 255) - Int((other.tilesLow >> shift) & 255) - exposure)
            spatial += abs(Int((tilesHigh >> shift) & 255) - Int((other.tilesHigh >> shift) & 255) - exposure)
        }
        let score = upper - Double(spatial) / (16 * 200)
        return score >= VisualSimilarity.frameThreshold ? score : nil
    }

    /// Interleave both gradient directions. Horizontal-only dHash cannot distinguish
    /// the sky at the top from the sky at the bottom: both often have zero horizontal bits.
    fileprivate var bands: [UInt32] {
        let mask: UInt64 = 0x5555_5555_5555_5555
        let bits = (horizontal & mask) | (vertical & ~mask)
        return (0..<4).map { UInt32($0 << 16) | UInt32((bits >> ($0 * 16)) & 0xffff) }
    }
}

/// Nested time grids use the same quarter-second origin and power-of-two sample spacings.
/// A 6-second excerpt and its 24-second source share useful sample positions rather than
/// stretching them both to 12 unrelated percentiles. The per-file decode budget stays bounded.
public struct DuplicateSampleGrid: Sendable, Equatable {
    public let duration: Double, interval: Double, first: Double
    public let count: Int
    public init?(duration: Double) {
        guard duration.isFinite, duration >= 3.0 / 600, duration <= Double(Int32.max) else { return nil }
        self.duration = duration
        if duration <= 1.5 { count = 3; interval = duration / 3; first = interval / 2 }
        else {
            let exponent = max(0, ceil(log2(duration / 16)))
            interval = 0.5 * pow(2, exponent); first = 0.25
            count = min(32, max(3, Int(ceil((duration - first) / interval))))
        }
    }
    public func time(at index: Int) -> Double { first + Double(index) * interval }
}

public struct VisualMediaSignature: Sendable {
    fileprivate let grid: DuplicateSampleGrid?
    fileprivate let frames: [VisualFingerprint?]
    public var indexFrames: [VisualFingerprint] { frames.compactMap { $0 } }
    public init(still: VisualFingerprint) { grid = nil; frames = [still] }
    public init?(movie grid: DuplicateSampleGrid, frames: [VisualFingerprint?]) {
        guard frames.count == grid.count, frames.lazy.compactMap({ $0 }).prefix(3).count == 3 else { return nil }
        self.grid = grid; self.frames = frames
    }
}

public enum VisualSimilarity {
    public static let frameThreshold = 0.86
    private struct Evidence { var count = 0, weight = 0.0, first = 0, last = 0 }
    public static func score(_ a: VisualMediaSignature, _ b: VisualMediaSignature) -> Double? {
        switch (a.grid, b.grid) {
        case (nil, nil): return a.frames[0].flatMap { first in b.frames[0].flatMap { first.match(to: $0) } }
        case let (aGrid?, bGrid?):
            if aGrid.interval >= bGrid.interval { return video(a, aGrid, b, bGrid) }
            return video(b, bGrid, a, aGrid)
        default: return nil
        }
    }

    /// Vote for a single temporal offset. Each source or excerpt frame can vote only
    /// once per offset, even for repeated visuals. A shared intro or reordered slideshow
    /// cannot earn credit from unrelated positions. Missing frames retain their time slots.
    private static func video(_ coarse: VisualMediaSignature, _ cg: DuplicateSampleGrid,
                              _ fine: VisualMediaSignature, _ fg: DuplicateSampleGrid) -> Double? {
        let shorter = min(cg.duration, fg.duration)
        let ratio = cg.interval / fg.interval
        guard shorter / cg.interval >= 2, ratio.isFinite, ratio <= 32 else { return nil }
        let expected = max(3, min(cg.count, fg.count, Int((shorter / cg.interval).rounded())))
        var evidence: [Int: Evidence] = [:]
        for (i, frame) in coarse.frames.enumerated() {
            guard let frame else { continue }
            for (j, other) in fine.frames.enumerated() {
                guard let other, let score = frame.match(to: other) else { continue }
                let bucket = Int((Double(i) * ratio).rounded()) - j
                let offset = cg.first - fg.first + Double(bucket) * fg.interval
                let overlap = min(cg.duration, offset + fg.duration) - max(0, offset)
                guard overlap + fg.interval / 2 >= shorter * 0.65 else { continue }
                var hit = evidence[bucket] ?? Evidence(first: i, last: i)
                hit.count += 1; hit.weight += score; hit.last = i; evidence[bucket] = hit
            }
        }
        var best = 0.0
        for hit in evidence.values where hit.count >= 3 && Double(hit.last - hit.first + 1) * cg.interval >= shorter * 0.65 {
            best = max(best, hit.weight / Double(max(expected, hit.count)))
        }
        return best >= 0.65 ? best : nil
    }
}

/// Incremental, bounded candidate lookup. Prioritize rare exact bands before one-bit
/// neighbors so a common logo or title card cannot starve stronger evidence as easily.
public struct VisualFingerprintIndex: Sendable {
    private static let bucketLimit = 192
    private var buckets: [UInt32: [Int]] = [:]
    public private(set) var truncated = false
    public init() {}
    public mutating func candidates(for frames: [VisualFingerprint], limit: Int = 512) -> Set<Int> {
        guard limit > 0 else { return [] }
        let exact = Set(frames.flatMap(\.bands))
        var result: Set<Int> = []
        func add(_ keys: Set<UInt32>, from source: [UInt32: [Int]], to result: inout Set<Int>) -> Bool {
            let populated = keys.compactMap { key in source[key].map { (key, $0) } }.sorted {
                $0.1.count != $1.1.count ? $0.1.count < $1.1.count : $0.0 < $1.0
            }
            for (_, members) in populated {
                for value in members where !result.contains(value) {
                    guard result.count < limit else { return false }
                    result.insert(value)
                }
            }
            return true
        }
        guard add(exact, from: buckets, to: &result) else { truncated = true; return result }
        var near = Set<UInt32>()
        for band in exact {
            for bit in 0..<16 {
                let key = band ^ (UInt32(1) << bit)
                if !exact.contains(key), buckets[key] != nil { near.insert(key) }
            }
        }
        if !add(near, from: buckets, to: &result) { truncated = true }
        return result
    }
    public mutating func insert(_ id: Int, frames: [VisualFingerprint]) {
        for band in Set(frames.flatMap(\.bands)) {
            if buckets[band, default: []].count < Self.bucketLimit { buckets[band, default: []].append(id) }
            else { truncated = true }
        }
    }
}
