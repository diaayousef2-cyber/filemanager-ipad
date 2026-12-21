import Foundation

/// A small visual signature; no source pixels or decoded frames are retained.
public struct VisualFingerprint: Hashable, Sendable {
    public let bits: UInt64
    public let luminance: UInt8
    public let chromaRed: UInt8
    public let chromaBlue: UInt8

    /// 9×8 RGBA pixels, oriented as displayed. Reject flat frames that would
    /// otherwise make unrelated black intros appear to be identical.
    public init?(rgba: [UInt8]) {
        guard rgba.count == 9 * 8 * 4 else { return nil }
        var luma = [Int](repeating: 0, count: 72)
        var sum = 0, red = 0, blue = 0
        for i in 0..<72 {
            let p = i * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            let y = (77 * r + 150 * g + 29 * b) >> 8
            luma[i] = y; sum += y; red += r - y; blue += b - y
        }
        let mean = sum / 72
        guard luma.reduce(0, { $0 + abs($1 - mean) }) >= 72 * 5 else { return nil }
        var bits: UInt64 = 0
        for row in 0..<8 {
            for column in 0..<8 {
                if luma[row * 9 + column] > luma[row * 9 + column + 1] {
                    bits |= UInt64(1) << (row * 8 + column)
                }
            }
        }
        self.bits = bits; luminance = UInt8(mean)
        chromaRed = UInt8(clamping: 128 + red / 72)
        chromaBlue = UInt8(clamping: 128 + blue / 72)
    }

    public func similarity(to other: Self) -> Double {
        let shape = 1 - Double((bits ^ other.bits).nonzeroBitCount) / 64
        let colorDistance = abs(Int(luminance) - Int(other.luminance)) +
            abs(Int(chromaRed) - Int(other.chromaRed)) + abs(Int(chromaBlue) - Int(other.chromaBlue))
        return max(0, shape - min(0.30, Double(colorDistance) / 600))
    }

    /// Four locality-sensitive bands. Query each band with at most a single
    /// flipped bit, avoiding a full all-pairs scan of a large media library.
    public var bands: [UInt32] {
        (0..<4).map { UInt32($0 << 16) | UInt32((bits >> ($0 * 16)) & 0xffff) }
    }
}

/// Approximate partial-clip matching: ordered one-to-one matches (not all-to-all
/// repeated frames) against the shorter sample sequence. No decoder or I/O.
public enum VisualSimilarity {
    public static let frameThreshold = 0.86
    public static func score(_ a: [VisualFingerprint], _ b: [VisualFingerprint]) -> Double? {
        guard !a.isEmpty, !b.isEmpty, a.count <= 32, b.count <= 32 else { return nil }
        if a.count == 1 && b.count == 1 {
            let value = a[0].similarity(to: b[0]); return value >= frameThreshold ? value : nil
        }
        guard min(a.count, b.count) >= 3 else { return nil }
        // Weighted longest common subsequence permits different sample offsets
        // and trimmed intros/outros but does not reward unrelated frame order.
        var prior = [Double](repeating: 0, count: b.count + 1)
        var next = prior
        for first in a {
            next[0] = 0
            for (j, second) in b.enumerated() {
                let value = first.similarity(to: second)
                let matched = value >= frameThreshold ? prior[j] + value : 0
                next[j + 1] = max(prior[j + 1], next[j], matched)
            }
            swap(&prior, &next)
        }
        let normalized = prior[b.count] / Double(min(a.count, b.count))
        return normalized >= 0.65 ? normalized : nil
    }
}

/// Incremental bounded candidate lookup. Repetitive videos cannot cause an
/// unbounded all-pairs expansion. A skipped dense band is reported to the UI.
public struct VisualFingerprintIndex: Sendable {
    private static let bucketLimit = 192
    private var buckets: [UInt32: [Int]] = [:]
    public private(set) var truncated = false
    public init() {}
    public mutating func candidates(for frames: [VisualFingerprint], limit: Int = 512) -> Set<Int> {
        var result = Set<Int>()
        for frame in frames {
            for band in frame.bands {
                for bit in -1..<16 {
                    let key = bit < 0 ? band : band ^ (UInt32(1) << bit)
                    if let values = buckets[key] {
                        for value in values {
                            result.insert(value)
                            if result.count >= limit { truncated = true; return result }
                        }
                    }
                }
            }
        }
        return result
    }
    public mutating func insert(_ id: Int, frames: [VisualFingerprint]) {
        let unique = Set(frames.flatMap(\.bands))
        for band in unique {
            if buckets[band, default: []].count < Self.bucketLimit { buckets[band, default: []].append(id) }
            else { truncated = true }
        }
    }
}
