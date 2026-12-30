import Foundation

/// Where the paragraphs of a text begin, in UTF-16 units as the text view counts. Kept up to date with each edit, so
/// line numbers and jumps never read the whole text again.
struct TextLines: Equatable, Sendable {
    private(set) var starts = [0]
    private(set) var length = 0
    var count: Int { starts.count }

    init(_ units: [UInt16] = []) {
        length = units.count
        for index in units.indices where Self.begins(units, index + 1) { starts.append(index + 1) }
    }
    /// The endings that TextKit and `NSString.paragraphRange` go by.
    static func ends(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 || unit == 0x2029 }
    /// A paragraph begins at `place`; never between the two halves of a Windows line ending.
    private static func begins(_ units: [UInt16], _ place: Int) -> Bool {
        place > 0 && ends(units[place - 1]) && !(units[place - 1] == 13 && place < units.count && units[place] == 10)
    }

    /// `edited` is what stands in `text` now, `delta` how much longer the text became.
    mutating func update(_ text: NSString, edited: NSRange, delta: Int) {
        length = text.length
        let from = max(0, min(edited.location, length)), to = max(from, min(NSMaxRange(edited), length)), old = to - delta
        // One unit more at either side: an edit can part or join a Windows line ending.
        let low = max(0, from - 1), high = min(length, to + 1)
        let units = text.units(NSRange(location: low, length: high - low))
        var fresh: [Int] = []
        if to >= 1 { for place in max(1, from)...to where place > low && Self.begins(units, place - low) { fresh.append(place) } }
        let first = index(from: max(1, from)), last = max(first, index(from: max(1, old + 1)))
        if delta != 0 { for index in last..<starts.count { starts[index] += delta } }
        starts.replaceSubrange(first..<last, with: fresh)
    }
    /// The first start at or behind `offset`.
    private func index(from offset: Int) -> Int {
        var low = 0, high = starts.count
        while low < high { let middle = (low + high) / 2; if starts[middle] < offset { low = middle + 1 } else { high = middle } }
        return low
    }
    /// The line, counted from 1, that `offset` lies in.
    func number(at offset: Int) -> Int { max(1, index(from: min(length, max(0, offset)) + 1)) }
    /// A line with its ending.
    func range(_ number: Int) -> NSRange {
        let index = min(max(1, number), count) - 1
        return NSRange(location: starts[index], length: (index + 1 < count ? starts[index + 1] : length) - starts[index])
    }
    /// The few longest lines, for the width of a text that does not wrap.
    func longest(_ wanted: Int) -> [NSRange] {
        var found: [NSRange] = []
        for number in 1...count {
            let line = range(number)
            if found.count == wanted, let least = found.last, least.length >= line.length { continue }
            found.insert(line, at: found.firstIndex { $0.length < line.length } ?? found.count)
            if found.count > wanted { found.removeLast() }
        }
        return found
    }
    /// A typed line number, also in Arabic digits.
    static func number(_ input: String, count: Int) -> Int? {
        let digits = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.count < 10 else { return nil }
        var number = 0
        for digit in digits { guard let value = digit.wholeNumberValue, (0...9).contains(value) else { return nil }; number = number * 10 + value }
        return (1...max(1, count)).contains(number) ? number : nil
    }
}

/// Which way a paragraph reads: its first letter decides, as Unicode has it.
enum TextDirection {
    /// A paragraph without a letter for this long is taken as having none.
    static let reach = 4_096

    /// True for right to left, nil for digits, marks, signs and emoji, which go along with the rest.
    static func rightward(_ scalar: UInt32) -> Bool? {
        if scalar < 0x80 { return (65...90).contains(scalar) || (97...122).contains(scalar) ? false : nil }
        switch scalar {
        case 0x200E: return false
        case 0x200F, 0x061C: return true
        default: break
        }
        guard let value = Unicode.Scalar(scalar) else { return nil }
        switch value.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: break
        default: return nil
        }
        switch scalar {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
        default: return false
        }
    }
    static func first(_ units: some Collection<UInt16>) -> Bool? {
        var lead: UInt32?
        for unit in units.prefix(reach) {
            let value = UInt32(unit)
            if (0xD800...0xDBFF).contains(value) { lead = value; continue }
            defer { lead = nil }
            if (0xDC00...0xDFFF).contains(value) {
                if let lead, let found = rightward(0x10000 + (lead - 0xD800) << 10 + (value - 0xDC00)) { return found }
            } else if let found = rightward(value) { return found }
        }
        return nil
    }
    static func first(_ text: NSString, _ range: NSRange) -> Bool? {
        // Nearly always one of the first letters tells.
        let head = NSRange(location: range.location, length: min(range.length, 64))
        if let found = first(text.units(head)) { return found }
        return range.length > 64 ? first(text.units(NSRange(location: range.location, length: min(range.length, reach)))) : nil
    }
}

/// What is worked out of a whole text once, away from the main thread.
struct TextOutline: Sendable {
    let lines: TextLines
    /// What reads from right to left. A paragraph without letters follows the one before it.
    let right: [NSRange]

    init(_ text: String) { self.init(units: Array(text.utf16)) }
    init(units: [UInt16]) {
        lines = TextLines(units)
        var runs: [NSRange] = [], direction = false
        for number in 1...lines.count {
            let line = lines.range(number)
            direction = TextDirection.first(units[line.location..<NSMaxRange(line)]) ?? direction
            guard direction, line.length > 0 else { continue }
            if let last = runs.last, NSMaxRange(last) == line.location { runs[runs.count - 1].length += line.length } else { runs.append(line) }
        }
        right = runs
    }
}

extension NSString {
    func units(_ range: NSRange) -> [UInt16] {
        guard range.length > 0 else { return [] }
        return Array(unsafeUninitializedCapacity: range.length) { buffer, count in
            getCharacters(buffer.baseAddress!, range: range); count = range.length
        }
    }
}
