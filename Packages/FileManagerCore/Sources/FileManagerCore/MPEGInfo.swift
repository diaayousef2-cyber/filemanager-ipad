import Foundation

/// MPEG program streams may have no index. Sample the ends, without scanning a whole movie.
/// PTS is a 33-bit, 90 kHz clock. Keep video streams separate and allow one wrap.
public struct MPEGInfo: Sendable {
    public static func accepts(_ ext: String) -> Bool {
        ["mpeg", "mpg", "mpe", "vob", "m2v", "m1v"].contains(ext.lowercased())
    }
    public private(set) var aspect: Double?
    public private(set) var seconds: Double?

    public private(set) var width: Int?
    public private(set) var height: Int?
    private var countedEnd = false

    /// Read disjoint windows. A timestamp alone can miss the last pictures in a reordered
    /// stream. Only stop early when we also found a timed group and counted its pictures.
    public static func probe(size: UInt64, timing: Bool, read: (UInt64, Int) throws -> Data) throws -> Self {
        let small = 65536, limit = 524288
        func part(_ offset: UInt64, _ count: Int) throws -> Data {
            try Task.checkCancellation()
            let bytes = try read(offset, count)
            guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
            return bytes
        }
        if !timing || size <= UInt64(2 * small) {
            let count = timing ? Int(size) : Int(min(size, UInt64(small)))
            return Self(head: try part(0, count), tail: Data())
        }
        var head = try part(0, small)
        let end = size - UInt64(small)
        let suffix = try part(end, small)
        let quick = Self(head: head, tail: suffix)
        if quick.countedEnd, quick.aspect != nil { return quick }
        if size <= UInt64(2 * limit) {
            head.append(try part(UInt64(small), Int(size) - 2 * small))
            head.append(suffix)
            return Self(head: head, tail: Data())
        }
        head.append(try part(UInt64(small), limit - small))
        var tail = try part(size - UInt64(limit), limit - small)
        tail.append(suffix)
        return Self(head: head, tail: tail)
    }

    /// Store only completed duration probes, never the timing of a thumbnail prefix.
    public var cacheData: Data? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return try? JSONEncoder().encode([seconds, aspect ?? 0, Double(width ?? 0), Double(height ?? 0)])
    }

    public init?(cached data: Data) {
        guard data.count <= 256, let fields = try? JSONDecoder().decode([Double].self, from: data),
              fields.count == 4, fields[0] > 0, fields[0] <= 86401, (0...8192).contains(fields[1]),
              let w = Int(exactly: fields[2]), let h = Int(exactly: fields[3]),
              (0...4095).contains(w), (0...4095).contains(h), (w == 0) == (h == 0),
              fields[1] == 0 || (w > 0 && fields[1] >= 0.0001) else { return nil }
        seconds = fields[0]
        aspect = fields[1] == 0 ? nil : fields[1]
        width = w == 0 ? nil : w
        height = h == 0 ? nil : h
    }

    private struct Bytes {
        let data: Data
        var count: Int { data.count }
        subscript(_ offset: Int) -> Int { Int(data[data.startIndex + offset]) }
    }

    public init(head: Data, tail: Data) {
        var first: [Int: Int] = [:], last: [Int: Int] = [:]
        var sequence: (Int, Int, Int)?, extended = false
        var fps = 0.0, firstGroup: Double?, lastGroup: Double?, pictures = 0
        for (index, data) in [head, tail].enumerated() {
            let b = Bytes(data: data)
            guard b.count >= 8 else { continue }
            for i in 0...(b.count - 8) where b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 {
                let code = b[i+3]
                if code == 0xb3, sequence == nil {
                    let w = b[i+4] * 16 + b[i+5] / 16, h = (b[i+5] & 15) * 256 + b[i+6]
                    let rate = b[i+7] & 15
                    guard w > 0, h > 0, (1...8).contains(rate) else { continue }
                    sequence = (w, h, b[i+7] >> 4)
                    fps = [0, 24000.0/1001, 24, 25, 30000.0/1001, 30, 50, 60000.0/1001, 60][rate]
                } else if code == 0xb5, b[i+4] >> 4 == 1 { extended = true }
                else if code == 0xb8, fps > 0 {
                    let h = (b[i+4] >> 2) & 31, m = (b[i+4] & 3) * 16 + (b[i+5] >> 4)
                    let s = (b[i+5] & 7) * 8 + (b[i+6] >> 5), f = (b[i+6] & 31) * 2 + (b[i+7] >> 7)
                    guard h < 24, m < 60, s < 60, f < 60, b[i+5] & 8 != 0 else { continue }
                    let time = Double(h * 3600 + m * 60 + s) + Double(f) / fps
                    if index == 0 && firstGroup == nil { firstGroup = time }
                    if index == 1 || tail.isEmpty { lastGroup = time; pictures = 0 }
                } else if code == 0, lastGroup != nil, (1...4).contains((b[i+5] >> 3) & 7) { pictures += 1 }
                guard (0xe0...0xef).contains(code) else { continue }
                var p = i + 6
                if b[p] & 0xc0 == 0x80 {
                    guard b[p+1] & 0x80 != 0 else { continue }
                    p += 3
                } else {
                    while p < b.count && b[p] == 255 && p < i + 23 { p += 1 }
                    if p < b.count && b[p] & 0xc0 == 0x40 { p += 2 }
                }
                guard p + 5 <= b.count, b[p] & 0xe1 == 0x21, b[p+2] & 1 == 1, b[p+4] & 1 == 1 else { continue }
                let hi = (b[p] & 14) << 29, mid = (b[p+1] << 22) + ((b[p+2] >> 1) << 15)
                let stamp = hi + mid + (b[p+3] << 7) + (b[p+4] >> 1)
                if index == 0 && first[code] == nil { first[code] = stamp }
                if index == 1 || tail.isEmpty { last[code] = stamp }
            }
        }
        if let (w, h, ratio) = sequence {
            width = w; height = h
            let raster = Double(w) / Double(h)
            if extended {
                aspect = [1: raster, 2: 4.0/3, 3: 16.0/9, 4: 2.21][ratio]
            } else {
                let pixels = [0, 1, 0.6735, 0.7031, 0.7615, 0.8055, 0.8437, 0.8935, 0.9157, 0.9815, 1.0255, 1.0695, 1.095, 1.1575, 1.2015]
                if ratio > 0, ratio < pixels.count { aspect = raster / pixels[ratio] }
            }
        }
        for code in first.keys.sorted() {
            guard let start = first[code], let end = last[code] else { continue }
            let delta = (end - start) & 0x1ffffffff
            if delta > 0, delta < 86400 * 90000 {
                seconds = Double(delta) / 90000 + (fps > 0 ? 1 / fps : 0)
                break
            }
        }
        if let start = firstGroup, let end = lastGroup, end >= start, pictures > 0 {
            let estimate = end - start + Double(pictures) / fps
            if seconds == nil || abs((seconds ?? 0) - estimate) < 0.5 { seconds = estimate; countedEnd = true }
        }
    }
}
