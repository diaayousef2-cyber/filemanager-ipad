import Foundation

/// Compact visual evidence, independent of the original resolution. No source pixels are retained.
public struct VisualFingerprint: Hashable, Sendable {
    private let horizontal: UInt64, vertical: UInt64, tilesLow: UInt64, tilesHigh: UInt64
    private let quadrantChroma: UInt64
    private let luminance: UInt8, chromaRed: UInt8, chromaBlue: UInt8

    /// 9×8 RGBA pixels, oriented as displayed. Flat frames are not evidence:
    /// unrelated black intros should not be treated as matching content.
    public init?(rgba: [UInt8]) {
        guard rgba.count == 9 * 8 * 4 else { return nil }
        var luma = [Int](repeating: 0, count: 72), tiles = [Int](repeating: 0, count: 16)
        var sum = 0, red = 0, blue = 0
        var quadrant = [Int](repeating: 0, count: 8)
        for i in 0..<72 {
            let p = i * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            let y = (77 * r + 150 * g + 29 * b) >> 8
            luma[i] = y; sum += y; red += r - y; blue += b - y
            // Sample the same 8×8 interior as the tile grid: each of four
            // quadrants now has exactly 16 R−Y / B−Y observations.
            if i % 9 < 8 {
                let q = ((i / 9) / 4 * 2 + (i % 9) / 4) * 2
                quadrant[q] += r - y; quadrant[q + 1] += b - y
            }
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
        var chroma: UInt64 = 0
        for i in 0..<8 { chroma |= UInt64(UInt8(clamping: 128 + quadrant[i] / 16)) << (8 * i) }
        quadrantChroma = chroma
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
        let lumaScore = upper - Double(spatial) / (16 * 200)
        guard lumaScore >= VisualSimilarity.frameThreshold else { return nil }
        // Equal global colors and luminance can hide an exact top/bottom color swap.
        // Compare localized chroma after allowing a mild whole-image tint adjustment.
        let tintR = min(12, max(-12, Int(chromaRed) - Int(other.chromaRed)))
        let tintB = min(12, max(-12, Int(chromaBlue) - Int(other.chromaBlue)))
        var local = 0
        for i in 0..<8 {
            let shift = i * 8
            local += abs(Int((quadrantChroma >> shift) & 255) - Int((other.quadrantChroma >> shift) & 255) - (i & 1 == 0 ? tintR : tintB))
        }
        let score = lumaScore - Double(local) / (8 * 210)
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
    /// Photos dominate many large libraries. Store their one fingerprint inline
    /// rather than allocating a separate one-element array for every photo.
    fileprivate enum Storage: Sendable {
        case still(VisualFingerprint)
        case movie(DuplicateSampleGrid, [VisualFingerprint?])
    }
    fileprivate let storage: Storage
    public var indexFrames: [VisualFingerprint] {
        switch storage {
        case .still(let frame): return [frame]
        case .movie(_, let frames): return frames.compactMap { $0 }
        }
    }
    public init(still: VisualFingerprint) { storage = .still(still) }
    public init?(movie grid: DuplicateSampleGrid, frames: [VisualFingerprint?]) {
        guard frames.count == grid.count, frames.lazy.compactMap({ $0 }).prefix(3).count == 3 else { return nil }
        storage = .movie(grid, frames)
    }
}

public enum VisualSimilarity {
    public static let frameThreshold = 0.86
    public static func score(_ a: VisualMediaSignature, _ b: VisualMediaSignature) -> Double? {
        switch (a.storage, b.storage) {
        case let (.still(left), .still(right)): return left.match(to: right)
        case let (.movie(ag, af), .movie(bg, bf)):
            if ag.interval >= bg.interval { return video(af, ag, bf, bg) }
            return video(bf, bg, af, ag)
        default: return nil
        }
    }

    /// Evaluate one alignment at a time, using the same time grid, match
    /// threshold, and coverage rules as exhaustive pairwise voting. Only
    /// geometric impossibilities are skipped; no perceptual evidence is lost.
    private static func video(_ coarse: [VisualFingerprint?], _ cg: DuplicateSampleGrid,
                              _ fine: [VisualFingerprint?], _ fg: DuplicateSampleGrid) -> Double? {
        let shorter = min(cg.duration, fg.duration), ratio = cg.interval / fg.interval
        guard shorter / cg.interval >= 2, ratio.isFinite, ratio <= 32 else { return nil }
        let expected = max(3, min(cg.count, fg.count, Int((shorter / cg.interval).rounded())))
        let origin = cg.first - fg.first, minSpan = shorter * 0.65
        let required = max(3, Int(ceil(0.65 * Double(expected))))
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: coarse.count) { bins in
            for i in coarse.indices { bins[i] = Int((Double(i) * ratio).rounded()) }
            let lo = max(-(fine.count - 1), Int(floor((minSpan - fg.interval / 2 - fg.duration - origin) / fg.interval)) - 1)
            let hi = min(bins[coarse.count - 1], Int(ceil((cg.duration - minSpan + fg.interval / 2 - origin) / fg.interval)) + 1)
            guard lo <= hi else { return nil }
            var best = 0.0, begin = 0, end = 0
            for bucket in lo...hi {
                while begin < coarse.count && bins[begin] < bucket { begin += 1 }
                while end < coarse.count && bins[end] < bucket + fine.count { end += 1 }
                let count = end - begin
                guard count >= required, Double(count) * cg.interval >= minSpan else { continue }
                let offset = origin + Double(bucket) * fg.interval
                let overlap = min(cg.duration, offset + fg.duration) - max(0, offset)
                guard overlap + fg.interval / 2 >= minSpan else { continue }
                var hits = 0, first = 0, last = 0, weight = 0.0
                for i in begin..<end {
                    if hits + end - i < required { break }
                    guard let frame = coarse[i], let other = fine[bins[i] - bucket],
                          let score = frame.match(to: other) else { continue }
                    if hits == 0 { first = i }
                    hits += 1; last = i; weight += score
                }
                guard hits >= required, Double(last - first + 1) * cg.interval >= minSpan else { continue }
                best = max(best, weight / Double(max(expected, hits)))
                if best == 1 { return best }
            }
            return best >= 0.65 ? best : nil
        }
    }
}

/// Incremental, bounded candidate lookup. Prioritize rare exact bands before one-bit
/// neighbors so a common logo or title card cannot starve stronger evidence as easily.
public struct VisualFingerprintIndex: Sendable {
    private static let bucketLimit = 192
    // The catalog caps at 500,000 items, so integer posting IDs don't need 64 bits.
    // Large media libraries can accumulate millions of postings; halve their payload.
    private var buckets: [UInt32: [UInt32]] = [:]
    public private(set) var truncated = false
    public init() {}
    public mutating func candidates(for frames: [VisualFingerprint], limit: Int = 512) -> Set<Int> {
        guard limit > 0 else { return [] }
        let exact = Set(frames.flatMap(\.bands))
        var result: Set<Int> = []
        func add(_ keys: Set<UInt32>, from source: [UInt32: [UInt32]], to result: inout Set<Int>) -> Bool {
            let populated = keys.compactMap { key in source[key].map { (key, $0) } }.sorted {
                $0.1.count != $1.1.count ? $0.1.count < $1.1.count : $0.0 < $1.0
            }
            for (_, members) in populated {
                for member in members where !result.contains(Int(member)) {
                    guard result.count < limit else { return false }
                    result.insert(Int(member))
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
        guard let slot = UInt32(exactly: id) else { truncated = true; return }
        for band in Set(frames.flatMap(\.bands)) {
            if buckets[band, default: []].count < Self.bucketLimit { buckets[band, default: []].append(slot) }
            else { truncated = true }
        }
    }
}
