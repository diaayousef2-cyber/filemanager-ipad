import Foundation

/// One change to a text and what is selected afterwards, in UTF-16 units. Every tool of the editor makes one of these,
/// so each is one step of Undo.
struct TextEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange
}

/// The tools of the editor. They take the text and the selection and change nothing themselves; nil when there is
/// nothing to do. Line endings that are there stay as they are.
enum TextEdits {
    // MARK: Lines

    /// The whole lines the selection touches.
    static func block(_ text: NSString, _ selection: NSRange) -> NSRange { text.paragraphRange(for: selection) }

    static func duplicate(_ text: NSString, _ selection: NSRange) -> TextEdit {
        let block = block(text, selection), copy = text.substring(with: block), end = NSMaxRange(block)
        let between = ending(text, block) == nil ? lineEnding(text, near: block.location) : ""
        return TextEdit(range: NSRange(location: end, length: 0), replacement: between + copy,
                        selection: NSRange(location: selection.location + block.length + between.utf16.count, length: selection.length))
    }
    static func delete(_ text: NSString, _ selection: NSRange) -> TextEdit? {
        var block = block(text, selection)
        // The last line takes the ending before it along, or an empty line would stay.
        if ending(text, block) == nil, block.location > 0 {
            let before = ending(text, text.paragraphRange(for: NSRange(location: block.location - 1, length: 0)))?.utf16.count ?? 0
            block = NSRange(location: block.location - before, length: block.length + before)
        }
        guard block.length > 0 else { return nil }
        return TextEdit(range: block, replacement: "", selection: NSRange(location: block.location, length: 0))
    }
    static func move(_ text: NSString, _ selection: NSRange, up: Bool) -> TextEdit? {
        let block = block(text, selection)
        let first: NSRange, second: NSRange
        if up {
            guard block.location > 0 else { return nil }
            first = text.paragraphRange(for: NSRange(location: block.location - 1, length: 0)); second = block
        } else {
            guard NSMaxRange(block) < text.length || ending(text, block) != nil else { return nil }
            first = block; second = text.paragraphRange(for: NSRange(location: NSMaxRange(block), length: 0))
        }
        let end = ending(text, second) == nil ? ending(text, first) ?? "" : ""
        let head = text.substring(with: NSRange(location: first.location, length: first.length - end.utf16.count))
        let shift = up ? -first.length : second.length + end.utf16.count
        let last = NSMaxRange(second), start = min(selection.location + shift, last)
        return TextEdit(range: NSUnionRange(first, second), replacement: text.substring(with: second) + end + head,
                        selection: NSRange(location: start, length: min(selection.length, last - start)))
    }
    static func indent(_ text: NSString, _ selection: NSRange, out: Bool) -> TextEdit? {
        rewrite(text, selection) { lines in
            for index in lines.indices {
                let body = lines[index].body
                if !out { if !body.isEmpty || lines.count == 1 { lines[index].body = "\t" + body } }
                else if body.utf16.first == 9 { lines[index].body = dropped(body, 1) }
                else { lines[index].body = dropped(body, body.utf16.prefix(4).prefix { $0 == 32 }.count) }
            }
        }
    }

    enum Tidy: String, CaseIterable, Identifiable {
        case sort, reverse, unique, trim, blank
        var id: String { rawValue }
        var title: String {
            switch self {
            case .sort: "Sort Lines"
            case .reverse: "Reverse Lines"
            case .unique: "Remove Repeated Lines"
            case .trim: "Remove Spaces at Line Ends"
            case .blank: "Remove Empty Lines"
            }
        }
    }
    /// Works on the selected lines, or on all of them when no more than one is selected.
    static func tidy(_ text: NSString, _ selection: NSRange, _ kind: Tidy) -> TextEdit? {
        let chosen = block(text, selection)
        let several = selection.length > 0 && NSMaxRange(text.paragraphRange(for: NSRange(location: chosen.location, length: 0))) < NSMaxRange(chosen)
        return rewrite(text, several ? selection : NSRange(location: 0, length: text.length)) { lines in
            switch kind {
            case .sort: lines = lines.enumerated().sorted { a, b in
                let order = a.element.body.compare(b.element.body, options: [.caseInsensitive, .numeric], locale: .current)
                return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
            }.map(\.element)
            case .reverse: lines.reverse()
            case .unique: var seen = Set<[UInt16]>(); lines.removeAll { !seen.insert(Array($0.body.utf16)).inserted }
            case .trim: for index in lines.indices {
                let body = lines[index].body
                lines[index].body = dropped(body, last: body.utf16.reversed().prefix { $0 == 32 || $0 == 9 }.count)
            }
            case .blank: lines.removeAll { $0.body.utf16.allSatisfy { $0 == 32 || $0 == 9 } }
            }
        }
    }

    // MARK: Letters

    enum Letters: String, CaseIterable, Identifiable {
        case upper, lower, capital, plain, arabicDigits, westernDigits
        var id: String { rawValue }
        var title: String {
            switch self {
            case .upper: "UPPERCASE"
            case .lower: "lowercase"
            case .capital: "Capitalize Words"
            case .plain: "Remove Arabic Marks"
            case .arabicDigits: "Digits to ١٢٣"
            case .westernDigits: "Digits to 123"
            }
        }
        static let cases: [Letters] = [.upper, .lower, .capital], arabic: [Letters] = [.plain, .arabicDigits, .westernDigits]
        func apply(_ text: String) -> String {
            switch self {
            case .upper: return text.uppercased()
            case .lower: return text.lowercased()
            case .capital: return text.capitalized
            case .plain:
                return String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
                    switch scalar.value { case 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED: false; default: true }
                }))
            case .arabicDigits: return digits(text) { (48...57).contains($0) ? $0 - 48 + 0x0660 : nil }
            case .westernDigits:
                return digits(text) { (0x0660...0x0669).contains($0) ? $0 - 0x0660 + 48 : (0x06F0...0x06F9).contains($0) ? $0 - 0x06F0 + 48 : nil }
            }
        }
        private func digits(_ text: String, _ other: (UInt32) -> UInt32?) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.map { other($0.value).flatMap(Unicode.Scalar.init) ?? $0 }))
        }
    }
    /// The selected letters, or the line of the cursor.
    static func change(_ text: NSString, _ selection: NSRange, _ kind: Letters) -> TextEdit? {
        var range = selection
        if range.length == 0 { range = block(text, selection); range.length -= ending(text, range)?.utf16.count ?? 0 }
        let old = text.substring(with: range), new = kind.apply(old)
        guard !new.utf16.elementsEqual(old.utf16) else { return nil }
        let length = new.utf16.count
        return TextEdit(range: range, replacement: new, selection: selection.length > 0 ? NSRange(location: range.location, length: length)
                        : NSRange(location: range.location + min(length, selection.location - range.location), length: 0))
    }
    static func insert(_ words: String, _ selection: NSRange) -> TextEdit {
        TextEdit(range: selection, replacement: words, selection: NSRange(location: selection.location + words.utf16.count, length: 0))
    }

    // MARK: Markdown

    enum Mark: String, CaseIterable, Identifiable {
        case bold = "**", italic = "*", strike = "~~", code = "`"
        var id: String { rawValue }
        var title: String { switch self { case .bold: "Bold"; case .italic: "Italic"; case .strike: "Strikethrough"; case .code: "Code" } }
        var symbol: String { switch self { case .bold: "bold"; case .italic: "italic"; case .strike: "strikethrough"; case .code: "chevron.left.forwardslash.chevron.right" } }
    }
    /// Puts the marks around the selection, or takes them away where they are.
    static func mark(_ text: NSString, _ selection: NSRange, _ mark: Mark) -> TextEdit {
        // Marks beside a space mean nothing.
        var start = selection.location, end = NSMaxRange(selection)
        func space(_ place: Int) -> Bool { let unit = text.character(at: place); return unit == 32 || unit == 9 || TextLines.ends(unit) }
        while start < end, space(start) { start += 1 }
        while end > start, space(end - 1) { end -= 1 }
        let sign = mark.rawValue.utf16.first!, size = mark.rawValue.utf16.count
        /// How many of the sign stand on both sides, going outward from the selection or into it.
        func signs(outward: Bool) -> Int {
            var count = 0
            while count < 3 {
                let left = outward ? start - 1 - count : start + count, right = outward ? end + count : end - 1 - count
                guard left >= 0, right < text.length, outward || left < right, text.character(at: left) == sign, text.character(at: right) == sign else { break }
                count += 1
            }
            return count
        }
        func has(_ count: Int) -> Bool { mark == .italic ? count % 2 == 1 : count >= size }
        if has(signs(outward: true)) {
            return TextEdit(range: NSRange(location: start - size, length: end - start + 2 * size), replacement: text.substring(with: NSRange(location: start, length: end - start)),
                            selection: NSRange(location: start - size, length: end - start))
        }
        let inside = end - start - 2 * size
        if inside > 0, has(signs(outward: false)) {
            return TextEdit(range: NSRange(location: start, length: end - start), replacement: text.substring(with: NSRange(location: start + size, length: inside)),
                            selection: NSRange(location: start, length: inside))
        }
        return TextEdit(range: NSRange(location: start, length: end - start), replacement: mark.rawValue + text.substring(with: NSRange(location: start, length: end - start)) + mark.rawValue,
                        selection: NSRange(location: start + size, length: end - start))
    }
    static func link(_ text: NSString, _ selection: NSRange) -> TextEdit {
        let words = text.substring(with: selection)
        // The cursor waits where something is missing.
        return TextEdit(range: selection, replacement: "[" + words + "]()", selection: NSRange(location: selection.location + (words.isEmpty ? 1 : words.utf16.count + 3), length: 0))
    }

    enum Prefix: Hashable, Identifiable {
        case heading(Int), bullet, number, task, quote
        var id: Self { self }
        static let lists: [Prefix] = [.bullet, .number, .task, .quote]
        var title: String { switch self { case .heading(let level): "Heading \(level)"; case .bullet: "Bulleted List"; case .number: "Numbered List"; case .task: "Checklist"; case .quote: "Quote" } }
        var symbol: String { switch self { case .heading: "number"; case .bullet: "list.bullet"; case .number: "list.number"; case .task: "checklist"; case .quote: "text.quote" } }
        func text(_ place: Int) -> String {
            switch self { case .heading(let level): String(repeating: "#", count: level) + " "; case .bullet: "- "; case .number: "\(place). "; case .task: "- [ ] "; case .quote: "> " }
        }
    }
    /// Gives the selected lines this beginning in place of another; lines that all have it lose it.
    static func prefix(_ text: NSString, _ selection: NSRange, _ prefix: Prefix) -> TextEdit? {
        rewrite(text, selection) { lines in
            let used = lines.indices.filter { lines.count == 1 || !lines[$0].body.isEmpty }
            let found = used.map { found(Array(lines[$0].body.utf16)) }
            let remove = found.allSatisfy { $0.kind == prefix }
            for (place, index) in used.enumerated() {
                let body = lines[index].body, old = found[place]
                let indent = String(decoding: body.utf16.prefix(old.indent), as: UTF16.self)
                lines[index].body = indent + (remove ? "" : prefix.text(place + 1)) + dropped(body, old.indent + old.length)
            }
        }
    }
    /// The spaces before a line, what kind of line its beginning makes it, and how long that beginning is.
    static func found(_ line: [UInt16]) -> (indent: Int, kind: Prefix?, length: Int) {
        let indent = line.prefix { $0 == 32 || $0 == 9 }.count, rest = Array(line[indent...].prefix(16))
        func starts(_ text: String) -> Bool { rest.starts(with: Array(text.utf16)) }
        for sign in ["- ", "* ", "+ "] where starts(sign) {
            if starts(sign + "[ ] ") || starts(sign + "[x] ") || starts(sign + "[X] ") { return (indent, .task, 6) }
            return (indent, .bullet, 2)
        }
        if starts("> ") { return (indent, .quote, 2) }
        let hashes = rest.prefix { $0 == 35 }.count
        if (1...6).contains(hashes), rest.count > hashes, rest[hashes] == 32 { return (indent, .heading(hashes), hashes + 1) }
        let digits = rest.prefix { (48...57).contains($0) }.count
        if (1...9).contains(digits), rest.count > digits + 1, rest[digits] == 46 || rest[digits] == 41, rest[digits + 1] == 32 { return (indent, .number, digits + 2) }
        return (indent, nil, 0)
    }

    /// What Return does where it is more than a new line: the next line begins as far in as this one, and in Markdown goes on
    /// with its list. On an empty item it ends the list.
    static func newLine(_ text: NSString, _ selection: NSRange, markdown: Bool) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        let start = block(text, selection).location, before = text.units(NSRange(location: start, length: min(selection.location - start, 512)))
        let line = found(before), listed = markdown && line.length > 0
        if listed, line.indent + line.length == before.count, line.kind.map({ if case .heading = $0 { false } else { true } }) == true {
            let end = NSMaxRange(block(text, selection)) - (ending(text, block(text, selection))?.utf16.count ?? 0)
            if end == selection.location { return TextEdit(range: NSRange(location: start, length: before.count), replacement: "", selection: NSRange(location: start, length: 0)) }
        }
        var next = String(decoding: before.prefix(line.indent), as: UTF16.self)
        if listed, let kind = line.kind {
            let sign = String(decoding: before[line.indent..<line.indent + line.length], as: UTF16.self)
            switch kind {
            case .heading: break
            case .bullet, .quote: next += sign
            case .task: next += String(sign.prefix(2)) + "[ ] "
            case .number:
                let digits = sign.prefix { $0.isNumber }
                next += String((Int(digits) ?? 0) + 1) + sign.dropFirst(digits.count)
            }
        }
        let separator = ending(text, block(text, selection)) ?? lineEnding(text, near: start)
        return next.isEmpty && separator == "\n" ? nil : insert(separator + next, selection)
    }

    // MARK: Parts

    /// The ending of the last line in `block`.
    static func ending(_ text: NSString, _ block: NSRange) -> String? {
        guard block.length > 0 else { return nil }
        let end = NSMaxRange(block), last = text.character(at: end - 1)
        guard TextLines.ends(last) else { return nil }
        return last == 10 && block.length > 1 && text.character(at: end - 2) == 13 ? "\r\n" : String(decoding: [last], as: UTF16.self)
    }
    /// The ending in use around a place.
    static func lineEnding(_ text: NSString, near place: Int) -> String {
        (place > 0 ? ending(text, text.paragraphRange(for: NSRange(location: place - 1, length: 0))) : nil)
            ?? ending(text, text.paragraphRange(for: NSRange(location: 0, length: 0))) ?? "\n"
    }
    private static func dropped(_ text: String, _ count: Int) -> String { count == 0 ? text : String(decoding: text.utf16.dropFirst(count), as: UTF16.self) }
    private static func dropped(_ text: String, last count: Int) -> String { count == 0 ? text : String(decoding: text.utf16.dropLast(count), as: UTF16.self) }

    private typealias Line = (body: String, end: String?)
    /// Changes whole lines; each keeps its ending, and the last one stays without if it had none.
    private static func rewrite(_ text: NSString, _ selection: NSRange, _ change: (inout [Line]) -> Void) -> TextEdit? {
        let block = block(text, selection)
        var lines: [Line] = [], place = block.location
        repeat {
            let line = NSIntersectionRange(text.paragraphRange(for: NSRange(location: place, length: 0)), block), end = ending(text, line)
            lines.append((text.substring(with: NSRange(location: line.location, length: line.length - (end?.utf16.count ?? 0))), end))
            place = max(NSMaxRange(line), place + 1)
        } while place < NSMaxRange(block)
        let last = lines.last?.end, usual = lineEnding(text, near: block.location), count = lines.count
        change(&lines)
        var result = ""
        for (index, line) in lines.enumerated() { result += line.body + (index == lines.count - 1 ? last ?? "" : line.end ?? usual) }
        guard !result.utf16.elementsEqual(text.substring(with: block).utf16) else { return nil }
        let length = result.utf16.count - (lines.isEmpty ? 0 : last?.utf16.count ?? 0)
        if count == 1, lines.count == 1, selection.length == 0 {
            // The cursor stays at its letter.
            let tail = NSMaxRange(block) - (last?.utf16.count ?? 0) - selection.location
            return TextEdit(range: block, replacement: result, selection: NSRange(location: block.location + max(0, length - max(0, tail)), length: 0))
        }
        return TextEdit(range: block, replacement: result, selection: NSRange(location: block.location, length: length))
    }
}

/// Words, characters and lines.
struct TextCount: Equatable, Sendable {
    var words = 0, characters = 0, lines = 0
}
