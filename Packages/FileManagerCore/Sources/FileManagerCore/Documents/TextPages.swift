import Foundation

/// A text file too long for the editor, in parts of about the same length. Only the part on screen is read. A part begins
/// and ends between two lines, so that none is cut, however the file is encoded; what one part leaves out the next one has.
public struct TextPages: Sendable, Equatable {
    /// How the bytes become letters, told by the beginning of the file.
    public enum Kind: Sendable, Equatable {
        /// UTF-8, or an older encoding with one byte for each letter.
        case narrow
        case wide16(littleEndian: Bool), wide32(littleEndian: Bool)
        var unit: Int { switch self { case .narrow: 1; case .wide16: 2; case .wide32: 4 } }
    }
    public static let pageBytes = 524_288
    /// How far behind the end of a part the end of its last line is looked for.
    static let reach = 65_536
    public let kind: Kind
    public let count: Int
    private let bytes: UInt64, size: Int, reach: Int

    public init(bytes: UInt64, head: Data) {
        // A dense log can put tens of thousands of paragraphs in a single
        // text view. Bound layout and accessibility work using the existing sample.
        let lines = head.prefix(4_096).reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        let divisor = lines >= 64 ? 8 : 1
        self.init(bytes: bytes, head: head, size: Self.pageBytes / divisor, reach: Self.reach / divisor)
    }
    /// - Parameter size: a multiple of four, larger than `reach`.
    init(bytes: UInt64, head: Data, size: Int, reach: Int) {
        self.bytes = bytes; self.size = size; self.reach = reach; kind = Self.kind(head)
        // A short rest belongs to the part before it.
        let rest = bytes > UInt64(reach) ? bytes - UInt64(reach) : 0
        count = rest == 0 ? 1 : Int(clamping: 1 + (rest - 1) / UInt64(size))
    }
    private static func kind(_ data: Data) -> Kind {
        let head = [UInt8](data.prefix(4_096))
        if head.starts(with: [0xff, 0xfe, 0, 0]) { return .wide32(littleEndian: true) }
        if head.starts(with: [0, 0, 0xfe, 0xff]) { return .wide32(littleEndian: false) }
        if head.starts(with: [0xff, 0xfe]) { return .wide16(littleEndian: true) }
        if head.starts(with: [0xfe, 0xff]) { return .wide16(littleEndian: false) }
        var even = 0, odd = 0
        for (index, byte) in head.enumerated() where byte == 0 { if index.isMultiple(of: 2) { even += 1 } else { odd += 1 } }
        let half = head.count / 2
        if half > 0, odd > half * 7 / 10, even < half / 20 + 1 { return .wide16(littleEndian: true) }
        if half > 0, even > half * 7 / 10, odd < half / 20 + 1 { return .wide16(littleEndian: false) }
        return .narrow
    }

    /// What to read for a part, counted from 1.
    public func window(_ page: Int) -> (offset: UInt64, count: Int) {
        let index = UInt64(min(max(1, page), count) - 1), unit = kind.unit
        let start = index * UInt64(size), before = index == 0 ? 0 : unit
        let end = Int(index) == count - 1 ? bytes : min(bytes, start + UInt64(size + reach))
        return (start - UInt64(before), Int(clamping: end - min(end, start) + UInt64(before)))
    }
    /// The letters of a part from the bytes of its window.
    public func text(_ page: Int, _ data: Data) -> String {
        let page = min(max(1, page), count), data = data.startIndex == 0 ? data : Data(data), before = page == 1 ? 0 : kind.unit
        let from = page == 1 ? 0 : cut(data, at: before)
        let to = page == count ? data.count : cut(data, at: before + size)
        guard from < to else { return "" }
        let text = decoded(data[from..<to])
        // The mark some programs put before the first letter.
        return page == 1 && text.unicodeScalars.first == "\u{FEFF}" ? String(text.unicodeScalars.dropFirst()) : text
    }
    /// Where the part that should begin at `place` really begins: after the first line that ends there or behind.
    private func cut(_ data: Data, at place: Int) -> Int {
        guard place < data.count else { return data.count }
        let unit = kind.unit, end = min(data.count, place + reach)
        func value(_ at: Int) -> UInt32 {
            switch kind {
            case .narrow: return UInt32(data[at])
            case .wide16(let little): return little ? UInt32(data[at]) | UInt32(data[at + 1]) << 8 : UInt32(data[at + 1]) | UInt32(data[at]) << 8
            case .wide32(let little):
                let four = (0..<4).map { UInt32(data[at + $0]) }
                return little ? four[0] | four[1] << 8 | four[2] << 16 | four[3] << 24 : four[3] | four[2] << 8 | four[1] << 16 | four[0] << 24
            }
        }
        var at = place - unit
        while at + unit <= end { if value(at) == 0x0A { return at + unit }; at += unit }
        // One endless line: between two letters.
        at = place
        switch kind {
        case .narrow: while at < min(data.count, place + 3), data[at] & 0xC0 == 0x80 { at += 1 }
        case .wide16: if at + 2 <= data.count, (0xDC00...0xDFFF).contains(value(at)) { at += 2 }
        case .wide32: break
        }
        return at
    }
    private func decoded(_ data: Data) -> String {
        let encoding: String.Encoding
        switch kind {
        case .narrow:
            if let text = String(data: data, encoding: .utf8) { return text }
            // A few broken letters stay broken; where most of what is not plain fits no UTF-8 it is an older encoding.
            let text = String(decoding: data, as: UTF8.self)
            var broken = 0, whole = 0
            for scalar in text.unicodeScalars where scalar.value >= 0x80 { if scalar == "\u{FFFD}" { broken += 1 } else { whole += 1 } }
            return broken > whole ? String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? text : text
        case .wide16(let little): encoding = little ? .utf16LittleEndian : .utf16BigEndian
        case .wide32(let little): encoding = little ? .utf32LittleEndian : .utf32BigEndian
        }
        // A file cut off in the middle of a letter still shows the rest.
        let whole = data.prefix(data.count - data.count % kind.unit)
        guard let text = String(data: whole, encoding: encoding) else { return String(decoding: whole, as: UTF8.self).replacingOccurrences(of: "\u{0}", with: "") }
        return text
    }
}
