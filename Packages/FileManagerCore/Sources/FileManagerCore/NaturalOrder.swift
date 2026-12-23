import Foundation

/// Finder-style name order: case, width and diacritics ignored, digit runs compared as numbers
/// ("File 2" before "File 10").
public struct NaturalKey: Sendable {
    let scalars: [UInt32]
    public init(_ name: String) {
        var folded: [UInt32] = []
        Self.fold(name, into: &folded)
        scalars = folded
    }
    private static let locale = Locale(identifier: "en_US_POSIX")
    /// Appends the scalars of a name that count for its order. Plain names take a short way, about
    /// twenty times faster than the system's folding.
    static func fold(_ name: String, into scalars: inout [UInt32]) {
        var name = name
        let start = scalars.count
        let plain = name.withUTF8 { bytes in
            for byte in bytes {
                guard byte < 0x80 else { return false }
                scalars.append(UInt32(byte >= 65 && byte <= 90 ? byte | 0x20 : byte))
            }
            return true
        }
        guard !plain else { return }
        scalars.removeSubrange(start...)
        for scalar in name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale).unicodeScalars { scalars.append(scalar.value) }
    }
    @inline(__always) static func digit(_ value: UInt32) -> Bool { value >= 48 && value <= 57 }
    /// -1, 0 or 1.
    public static func compare(_ a: NaturalKey, _ b: NaturalKey) -> Int {
        a.scalars.withUnsafeBufferPointer { x in b.scalars.withUnsafeBufferPointer { y in compare(x[...], y[...]) } }
    }
    static func compare(_ x: Slice<UnsafeBufferPointer<UInt32>>, _ y: Slice<UnsafeBufferPointer<UInt32>>) -> Int {
        var i = x.startIndex, j = y.startIndex
        let endX = x.endIndex, endY = y.endIndex, xs = x.base, ys = y.base
        while i < endX && j < endY {
            let p = xs[i], q = ys[j]
            if digit(p) && digit(q) {
                // Skip leading zeros, then the longer run is the larger number.
                var si = i, sj = j
                while si < endX, xs[si] == 48 { si += 1 }
                while sj < endY, ys[sj] == 48 { sj += 1 }
                var ei = si, ej = sj
                while ei < endX, digit(xs[ei]) { ei += 1 }
                while ej < endY, digit(ys[ej]) { ej += 1 }
                let lengthX = ei - si, lengthY = ej - sj
                if lengthX != lengthY { return lengthX < lengthY ? -1 : 1 }
                var k = 0
                while k < lengthX {
                    if xs[si + k] != ys[sj + k] { return xs[si + k] < ys[sj + k] ? -1 : 1 }
                    k += 1
                }
                // Equal values: fewer leading zeros first ("2" before "02").
                let zerosX = si - i, zerosY = sj - j
                if zerosX != zerosY { return zerosX < zerosY ? -1 : 1 }
                i = ei; j = ej
                continue
            }
            if p != q { return p < q ? -1 : 1 }
            i += 1; j += 1
        }
        if i < endX { return 1 }
        if j < endY { return -1 }
        return 0
    }
}

/// The keys of a whole listing in one block of memory: no allocation per name, and most comparisons
/// end at the first eight letters without leaving one array.
struct NaturalKeys: Sendable {
    private var scalars: [UInt32] = []
    private var starts: [Int32] = [0]
    private var heads: [UInt64] = []

    /// Folds on several cores when there are many names.
    init(_ names: [String], checkpoint: () throws -> Void = {}) throws {
        let width = 4_096
        guard names.count > width * 2 else {
            append(names[...])
            return
        }
        let parts = try Parallel.map((names.count + width - 1) / width) { part -> NaturalKeys in
            var keys = NaturalKeys()
            keys.append(names[(part * width)..<min(names.count, (part + 1) * width)])
            return keys
        }
        try checkpoint()
        scalars.reserveCapacity(parts.reduce(0) { $0 + $1.scalars.count })
        starts.reserveCapacity(names.count + 1); heads.reserveCapacity(names.count)
        for part in parts {
            let base = Int32(clamping: scalars.count)
            scalars += part.scalars; heads += part.heads
            for start in part.starts.dropFirst() { starts.append(base + start) }
        }
    }
    private init() {}
    private mutating func append(_ names: ArraySlice<String>) {
        for name in names {
            let start = scalars.count
            NaturalKey.fold(name, into: &scalars)
            starts.append(Int32(clamping: scalars.count))
            heads.append(Self.head(scalars[start...]))
        }
    }
    /// The first letters as one number that never contradicts the full comparison: it stops at the first
    /// digit (numbers compare by value) and at the first letter that does not fit into a byte.
    private static func head(_ name: ArraySlice<UInt32>) -> UInt64 {
        var head: UInt64 = 0, shift: UInt64 = 56
        for scalar in name.prefix(8) {
            head |= UInt64(NaturalKey.digit(scalar) ? 48 : min(scalar, 255)) << shift
            if NaturalKey.digit(scalar) || scalar >= 255 || scalar == 0 { break }
            shift &-= 8
        }
        return head
    }
    /// For a sort: compares by index, with the memory held still.
    func withComparison<Result>(_ body: ((Int, Int) -> Int) throws -> Result) rethrows -> Result {
        try scalars.withUnsafeBufferPointer { scalars in
            try starts.withUnsafeBufferPointer { starts in
                try heads.withUnsafeBufferPointer { heads in
                    try body { a, b in
                        let left = heads[a], right = heads[b]
                        if left != right { return left < right ? -1 : 1 }
                        return NaturalKey.compare(scalars[Int(starts[a])..<Int(starts[a + 1])], scalars[Int(starts[b])..<Int(starts[b + 1])])
                    }
                }
            }
        }
    }
}
