import Foundation

/// WebKit content blockers accept a small regular-expression subset in `url-filter`: printable ASCII
/// literals, `.`, bracket classes, groups and the quantifiers `* + ?`, with `^` only first and `$`
/// only last. No alternation, counted repetition, shorthand classes, assertions or backreferences.
/// One invalid filter fails a whole list's compilation, so every emitted filter passes `isValid`.
public enum WebKitRegex {
    public static let maximumLength = 2048

    public static func isValid(_ pattern: String) -> Bool {
        var pattern = pattern
        return pattern.withUTF8 { isValid(bytes: $0) }
    }

    static func isValid<C: RandomAccessCollection>(bytes: C) -> Bool where C.Element == UInt8, C.Index == Int {
        guard !bytes.isEmpty, bytes.count <= maximumLength else { return false }
        var index = 0, depth = 0
        var canQuantify = false
        var groupHasAtom: [Bool] = []
        while index < bytes.count {
            let byte = bytes[index]
            guard byte >= 0x20, byte < 0x7F else { return false }
            switch byte {
            case UInt8(ascii: "^"):
                guard index == 0 else { return false }
                canQuantify = false
            case UInt8(ascii: "$"):
                guard index == bytes.count - 1, depth == 0 else { return false }
                canQuantify = false
            case UInt8(ascii: "\\"):
                guard index + 1 < bytes.count, isEscapable(bytes[index + 1]) else { return false }
                index += 1
                canQuantify = true; markAtom(&groupHasAtom)
            case UInt8(ascii: "["):
                guard let end = classEnd(bytes, from: index) else { return false }
                index = end
                canQuantify = true; markAtom(&groupHasAtom)
            case UInt8(ascii: "("):
                guard index + 1 < bytes.count, bytes[index + 1] != UInt8(ascii: "?") else { return false }
                depth += 1
                groupHasAtom.append(false)
                canQuantify = false
            case UInt8(ascii: ")"):
                guard depth > 0, groupHasAtom.removeLast() else { return false }
                depth -= 1
                canQuantify = true; markAtom(&groupHasAtom)
            case UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"):
                guard canQuantify else { return false }
                canQuantify = false
            case UInt8(ascii: "|"), UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "]"):
                return false
            default:
                canQuantify = true; markAtom(&groupHasAtom)
            }
            index += 1
        }
        return depth == 0
    }

    private static func markAtom(_ groups: inout [Bool]) {
        if !groups.isEmpty { groups[groups.count - 1] = true }
    }

    static func isEscapable(_ byte: UInt8) -> Bool {
        guard byte >= 0x21, byte < 0x7F else { return false }
        let letter = (byte | 0x20) >= UInt8(ascii: "a") && (byte | 0x20) <= UInt8(ascii: "z")
        let digit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
        return !letter && !digit
    }

    /// Index of the `]` closing the class that opens at `start`, or nil when the class is malformed.
    private static func classEnd<C: RandomAccessCollection>(_ bytes: C, from start: Int) -> Int? where C.Element == UInt8, C.Index == Int {
        var index = start + 1
        if index < bytes.count, bytes[index] == UInt8(ascii: "^") { index += 1 }
        var members = 0
        var previous: UInt8?
        while index < bytes.count {
            var byte = bytes[index]
            guard byte >= 0x20, byte < 0x7F else { return nil }
            if byte == UInt8(ascii: "]") { return members > 0 ? index : nil }
            if byte == UInt8(ascii: "[") { return nil }
            if byte == UInt8(ascii: "\\") {
                guard index + 1 < bytes.count, isEscapable(bytes[index + 1]) else { return nil }
                index += 1
                byte = bytes[index]
            } else if byte == UInt8(ascii: "-"), let low = previous, index + 1 < bytes.count, bytes[index + 1] != UInt8(ascii: "]") {
                var high = bytes[index + 1]
                var step = 1
                if high == UInt8(ascii: "\\") {
                    guard index + 2 < bytes.count, isEscapable(bytes[index + 2]) else { return nil }
                    high = bytes[index + 2]; step = 2
                }
                guard high >= 0x20, high < 0x7F, low <= high else { return nil }
                index += step + 1
                members += 1
                previous = nil
                continue
            }
            previous = byte
            members += 1
            index += 1
        }
        return nil
    }

    // MARK: Regular-expression filters

    private indirect enum Node {
        case literal(UInt8)
        case any
        case set(String)
        case group([[Node]])
        case start, end
        case repeated(Node, Int, Int?)
    }

    /// Converts a JavaScript-style regular expression (a `/…/` filter) into WebKit filters.
    /// Alternation is expanded into separate filters (at most `limit`); unsupported constructs return nil.
    public static func convert(_ source: String, limit: Int = 12) -> [String]? {
        let utf8 = source.utf8
        guard !utf8.isEmpty, utf8.count <= maximumLength else { return nil }
        let bytes = Array(utf8)
        var index = 0
        guard let alternatives = parseAlternatives(bytes, &index, depth: 0), index == bytes.count else { return nil }
        var output: [String] = []
        for sequence in alternatives {
            guard let variants = emit(sequence, limit: limit) else { return nil }
            output += variants
            guard output.count <= limit else { return nil }
        }
        var seen = Set<String>()
        output = output.filter { seen.insert($0).inserted }
        guard !output.isEmpty, output.allSatisfy({ isValid($0) && !matchesEverything($0) }) else { return nil }
        return output
    }

    /// True when a valid filter matches every URL: it can match the empty string and is not
    /// anchored at both ends (URLs are never empty).
    public static func matchesEverything(_ pattern: String) -> Bool { matchesEverything(bytes: Array(pattern.utf8)) }

    static func matchesEverything(bytes: [UInt8]) -> Bool {
        var bytes = bytes
        var anchors = 0
        if bytes.first == UInt8(ascii: "^") { bytes.removeFirst(); anchors += 1 }
        if bytes.last == UInt8(ascii: "$"), !(bytes.count >= 2 && bytes[bytes.count - 2] == UInt8(ascii: "\\")) { bytes.removeLast(); anchors += 1 }
        guard anchors < 2 else { return false }
        var index = 0
        return nullable(bytes, &index)
    }

    /// Whether the sequence starting at `index` (up to a closing parenthesis) can match nothing.
    private static func nullable(_ bytes: [UInt8], _ index: inout Int) -> Bool {
        var result = true
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: ")") { return result }
            var atomNullable = false
            switch byte {
            case UInt8(ascii: "("):
                index += 1
                atomNullable = nullable(bytes, &index)
            case UInt8(ascii: "["):
                index = classEnd(bytes, from: index) ?? bytes.count
            case UInt8(ascii: "\\"):
                index += 1
            default: break
            }
            index += 1
            if index < bytes.count, [UInt8(ascii: "*"), UInt8(ascii: "?")].contains(bytes[index]) { atomNullable = true; index += 1 }
            else if index < bytes.count, bytes[index] == UInt8(ascii: "+") { index += 1 }
            if !atomNullable { result = false }
        }
        return result
    }

    private static func parseAlternatives(_ bytes: [UInt8], _ index: inout Int, depth: Int) -> [[Node]]? {
        guard depth <= 8 else { return nil }
        var alternatives: [[Node]] = [[]]
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: ")") { return depth > 0 ? alternatives : nil }
            if byte == UInt8(ascii: "|") { alternatives.append([]); index += 1; continue }
            guard let atom = parseAtom(bytes, &index, depth: depth) else { return nil }
            guard let quantified = parseQuantifier(atom, bytes, &index) else { return nil }
            alternatives[alternatives.count - 1].append(quantified)
            guard alternatives[alternatives.count - 1].count <= 512 else { return nil }
        }
        return depth == 0 ? alternatives : nil
    }

    private static func parseAtom(_ bytes: [UInt8], _ index: inout Int, depth: Int) -> Node? {
        let byte = bytes[index]
        switch byte {
        case UInt8(ascii: "("):
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "?") {
                guard index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: ":") else { return nil }
                index += 2
            }
            guard let inner = parseAlternatives(bytes, &index, depth: depth + 1),
                  index < bytes.count, bytes[index] == UInt8(ascii: ")") else { return nil }
            index += 1
            return .group(inner)
        case UInt8(ascii: "["):
            return parseClass(bytes, &index)
        case UInt8(ascii: "."):
            index += 1; return .any
        case UInt8(ascii: "^"):
            index += 1; return .start
        case UInt8(ascii: "$"):
            index += 1; return .end
        case UInt8(ascii: "\\"):
            guard index + 1 < bytes.count else { return nil }
            let next = bytes[index + 1]
            index += 2
            switch next {
            case UInt8(ascii: "d"): return .set("[0-9]")
            case UInt8(ascii: "w"): return .set("[a-zA-Z0-9_]")
            default:
                guard isEscapable(next) else { return nil }
                return .literal(next)
            }
        case UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "]"):
            return nil
        default:
            guard byte >= 0x20, byte < 0x7F else { return nil }
            index += 1
            return .literal(byte)
        }
    }

    private static func parseClass(_ bytes: [UInt8], _ index: inout Int) -> Node? {
        index += 1
        var text = "["
        if index < bytes.count, bytes[index] == UInt8(ascii: "^") { text += "^"; index += 1 }
        var members = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte >= 0x20, byte < 0x7F else { return nil }
            if byte == UInt8(ascii: "]") {
                guard members > 0 else { return nil }
                index += 1
                text += "]"
                return isValid(text) ? .set(text) : nil
            }
            if byte == UInt8(ascii: "[") { return nil }
            if byte == UInt8(ascii: "\\") {
                guard index + 1 < bytes.count else { return nil }
                let next = bytes[index + 1]
                index += 2
                switch next {
                case UInt8(ascii: "d"): text += "0-9"
                case UInt8(ascii: "w"): text += "a-zA-Z0-9_"
                default:
                    guard isEscapable(next) else { return nil }
                    text += "\\" + String(UnicodeScalar(next))
                }
                members += 1
                continue
            }
            text += String(UnicodeScalar(byte))
            members += 1
            index += 1
        }
        return nil
    }

    private static func parseQuantifier(_ atom: Node, _ bytes: [UInt8], _ index: inout Int) -> Node? {
        guard index < bytes.count else { return atom }
        var minimum = 1, maximum: Int? = 1
        switch bytes[index] {
        case UInt8(ascii: "*"): minimum = 0; maximum = nil; index += 1
        case UInt8(ascii: "+"): minimum = 1; maximum = nil; index += 1
        case UInt8(ascii: "?"): minimum = 0; maximum = 1; index += 1
        case UInt8(ascii: "{"):
            var cursor = index + 1
            func number() -> Int? {
                var value = 0, digits = 0
                while cursor < bytes.count, bytes[cursor] >= UInt8(ascii: "0"), bytes[cursor] <= UInt8(ascii: "9") {
                    value = value * 10 + Int(bytes[cursor] - UInt8(ascii: "0")); digits += 1; cursor += 1
                    if value > 64 { return nil }
                }
                return digits > 0 ? value : nil
            }
            guard let low = number() else { return nil }
            var high: Int? = low
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ",") {
                cursor += 1
                if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "}") {
                    high = nil // Only a missing upper bound means unbounded repetition.
                } else {
                    guard let explicit = number() else { return nil }
                    high = explicit
                }
            }
            guard cursor < bytes.count, bytes[cursor] == UInt8(ascii: "}") else { return nil }
            if let high, high < low { return nil }
            minimum = low; maximum = high
            index = cursor + 1
        default:
            return atom
        }
        // A lazy quantifier matches the same URLs as a greedy one.
        if index < bytes.count, bytes[index] == UInt8(ascii: "?") { index += 1 }
        switch atom {
        case .start, .end: return nil
        default: break
        }
        return .repeated(atom, minimum, maximum)
    }

    /// Every concrete filter for a sequence; alternation and counted repetition become separate or repeated text.
    private static func emit(_ sequence: [Node], limit: Int) -> [String]? {
        var variants = [""]
        for (position, node) in sequence.enumerated() {
            switch node {
            case .start:
                guard position == 0 else { return nil }
                variants = variants.map { $0 + "^" }
                continue
            case .end:
                guard position == sequence.count - 1 else { return nil }
                variants = variants.map { $0 + "$" }
                continue
            default: break
            }
            guard let pieces = emit(node, limit: limit) else { return nil }
            var next: [String] = []
            for prefix in variants {
                for piece in pieces { next.append(prefix + piece) }
                guard next.count <= limit else { return nil }
            }
            variants = next
            guard variants.allSatisfy({ $0.utf8.count <= maximumLength }) else { return nil }
        }
        return variants
    }

    private static func emit(_ node: Node, limit: Int) -> [String]? {
        switch node {
        case .literal(let byte):
            let character = String(UnicodeScalar(byte))
            return [isEscapable(byte) && ".*+?^$()[]{}|\\".utf8.contains(byte) ? "\\" + character : character]
        case .any: return ["."]
        case .set(let text): return [text]
        case .start, .end: return nil
        case .group(let alternatives):
            var output: [String] = []
            for sequence in alternatives {
                guard let variants = emit(sequence, limit: limit) else { return nil }
                output += variants
                guard output.count <= limit else { return nil }
            }
            if output.count == 1 { return output[0].isEmpty ? [""] : ["(" + output[0] + ")"] }
            return output
        case .repeated(let atom, let minimum, let maximum):
            guard let pieces = emit(atom, limit: limit) else { return nil }
            if pieces.count == 1 {
                let piece = pieces[0]
                if piece.isEmpty { return [""] }
                let unit = piece.hasPrefix("(") || piece.utf8.count == 1 || isSingleAtom(piece) ? piece : "(" + piece + ")"
                switch (minimum, maximum) {
                case (0, nil): return [unit + "*"]
                case (1, nil): return [unit + "+"]
                case (0, 1): return [unit + "?"]
                case (let low, nil): return [String(repeating: unit, count: low - 1) + unit + "+"]
                case (let low, let high?):
                    guard high <= 16 else { return nil }
                    return [String(repeating: unit, count: low) + String(repeating: unit + "?", count: high - low)]
                }
            }
            // Alternatives can only repeat as an optional or single choice.
            switch (minimum, maximum) {
            case (1, 1): return pieces
            case (0, 1): return [""] + pieces
            default: return nil
            }
        }
    }

    private static func isSingleAtom(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        if bytes.count == 2, bytes[0] == UInt8(ascii: "\\") { return true }
        if bytes.first == UInt8(ascii: "["), bytes.last == UInt8(ascii: "]") {
            return classEnd(bytes, from: 0) == bytes.count - 1
        }
        return false
    }
}

/// An Adblock Plus URL pattern (`||host^path*`, `|start`, `end|`), matched the way filter lists define it.
/// The compiler turns the same pattern into WebKit filters; host checks prove both agree.
public struct ABPPattern: Sendable, Hashable {
    public enum Anchor: Sendable, Hashable { case none, start, host }
    public let anchor: Anchor
    public let endAnchor: Bool
    /// Pattern body bytes, lowercased unless `matchCase`.
    public let body: [UInt8]
    public let matchCase: Bool

    init(anchor: Anchor, endAnchor: Bool, body: [UInt8], matchCase: Bool) { self.anchor = anchor; self.endAnchor = endAnchor; self.body = body; self.matchCase = matchCase }

    public init?(_ text: Substring, matchCase: Bool = false) {
        let utf8 = text.utf8
        guard utf8.count <= WebKitRegex.maximumLength else { return nil }
        var start = utf8.startIndex, end = utf8.endIndex
        if utf8.count >= 2, utf8[start] == 124, utf8[utf8.index(after: start)] == 124 { anchor = .host; start = utf8.index(start, offsetBy: 2) }
        else if utf8.first == 124 { anchor = .start; start = utf8.index(after: start) }
        else { anchor = .none }
        if start < end, utf8[utf8.index(before: end)] == 124 { endAnchor = true; end = utf8.index(before: end) } else { endAnchor = false }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.distance(from: start, to: end))
        var meaningful = false
        for byte in utf8[start..<end] {
            guard byte > 0x20, byte < 0x7F, byte != 124 else { return nil }
            if byte != 42, byte != 94 { meaningful = true }
            bytes.append(matchCase ? byte : Self.lower(byte))
        }
        guard meaningful else { return nil }
        self.matchCase = matchCase
        body = bytes
    }

    static func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
    static func isSeparator(_ byte: UInt8) -> Bool {
        let letter = (byte | 0x20) >= 97 && (byte | 0x20) <= 122
        let digit = byte >= 48 && byte <= 57
        return !(letter || digit || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "%"))
    }

    /// True when the pattern names nothing beyond a scheme, so on its own it would match every address.
    public var isBroad: Bool {
        var text = String(decoding: body, as: UTF8.self)
        for scheme in ["https://", "http://", "wss://", "ws://", "https:", "http:", "wss:", "ws:", "https", "http"] where text.hasPrefix(scheme) {
            text.removeFirst(scheme.count); break
        }
        return !text.utf8.contains { !"*^:/".utf8.contains($0) }
    }

    /// The pattern's host when it is exactly `||host^` (or `||host`), the common ad-server form.
    public var plainHost: String? {
        guard anchor == .host, !endAnchor else { return nil }
        var host = body
        if host.last == UInt8(ascii: "^") { host.removeLast() }
        guard !host.isEmpty, host.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 }),
              host.first != 46, host.last != 46, host.contains(46) else { return nil }
        return String(decoding: host, as: UTF8.self)
    }

    public func matches(_ url: String) -> Bool {
        let subject = matchCase ? Array(url.utf8) : url.utf8.map(Self.lower)
        switch anchor {
        case .start: return glob(subject, from: 0)
        case .host:
            guard let starts = Self.hostStarts(subject) else { return false }
            return starts.contains { glob(subject, from: $0) }
        case .none:
            for start in 0...subject.count where glob(subject, from: start) { return true }
            return false
        }
    }

    /// Where a `||` anchor may begin: the host's first label and each label after a dot.
    static func hostStarts(_ url: [UInt8]) -> [Int]? {
        guard let first = url.first, (first | 0x20) >= 97, (first | 0x20) <= 122 else { return nil }
        var index = 1
        while index < url.count, url[index] != UInt8(ascii: ":") {
            let byte = url[index] | 0x20
            guard (byte >= 97 && byte <= 122) || (url[index] >= 48 && url[index] <= 57) || url[index] == 43 || url[index] == 46 || url[index] == 45 else { return nil }
            index += 1
        }
        guard index + 2 < url.count, url[index + 1] == UInt8(ascii: "/"), url[index + 2] == UInt8(ascii: "/") else { return nil }
        index += 3
        while index < url.count, url[index] == UInt8(ascii: "/") { index += 1 }
        var starts = [index]
        while index < url.count, ![UInt8(ascii: "/"), UInt8(ascii: ":"), UInt8(ascii: "?"), UInt8(ascii: "#")].contains(url[index]) {
            if url[index] == UInt8(ascii: "."), index + 1 < url.count { starts.append(index + 1) }
            index += 1
        }
        return starts
    }

    /// Glob match of the body from `start` with `*` (any run) and `^` (a separator or the end).
    private func glob(_ subject: [UInt8], from start: Int) -> Bool {
        var p = 0, s = start
        var star: Int?, resume = 0
        while true {
            if p < body.count {
                let token = body[p]
                if token == UInt8(ascii: "*") { star = p; resume = s; p += 1; continue }
                if token == UInt8(ascii: "^") {
                    if s < subject.count, Self.isSeparator(subject[s]) { p += 1; s += 1; continue }
                    if s == subject.count { p += 1; continue }
                } else if s < subject.count, subject[s] == token { p += 1; s += 1; continue }
            } else if !endAnchor || s == subject.count {
                return true
            }
            guard let star, resume < subject.count else { return false }
            resume += 1
            p = star + 1
            s = resume
        }
    }

    /// WebKit filters equivalent to this pattern for canonical URLs (scheme, `//`, host, then a path).
    public func webKitFilters() -> [String]? {
        let head: String
        switch anchor {
        case .none: head = ""
        case .start: head = "^"
        case .host: head = "^[a-z][a-z0-9.+-]*://+([^/:?#]*\\.)?"
        }
        var tokens = body
        // Leading and trailing wildcards add nothing to an unanchored search.
        if anchor == .none { while tokens.first == UInt8(ascii: "*") { tokens.removeFirst() } }
        if !endAnchor { while tokens.last == UInt8(ascii: "*") { tokens.removeLast() } }
        var hostLength = 0
        if anchor == .host {
            while hostLength < tokens.count, Self.isHostByte(tokens[hostLength]) { hostLength += 1 }
        }
        // `^` also matches the end of the address, so a separator in the final run of `^` and `*`
        // becomes two filters (a separator, or the end). Two such separators are not expressible.
        let lastLiteral = tokens.lastIndex { $0 != UInt8(ascii: "*") && $0 != UInt8(ascii: "^") } ?? -1
        // (The separator right after a `||` host is always followed by `/` or `:` in a canonical URL.)
        let endSeparators = tokens.indices.filter { $0 > lastLiteral && tokens[$0] == UInt8(ascii: "^") && !(anchor == .host && hostLength > 0 && $0 == hostLength) }
        guard endSeparators.count <= 1 else { return nil }
        let finalSeparator = endSeparators.first
        var output: [UInt8] = []
        output.reserveCapacity(tokens.count * 2)
        var trailingSeparator = false
        let separator = Self.separatorClass
        for (index, token) in tokens.enumerated() {
            if index == finalSeparator { trailingSeparator = true; break }
            switch token {
            case UInt8(ascii: "*"):
                if !(output.count >= 2 && output[output.count - 2] == UInt8(ascii: ".") && output[output.count - 1] == UInt8(ascii: "*")
                     && !(output.count >= 3 && output[output.count - 3] == UInt8(ascii: "\\"))) {
                    output += [UInt8(ascii: "."), UInt8(ascii: "*")]
                }
            case UInt8(ascii: "^"):
                output += index == hostLength && anchor == .host && hostLength > 0 ? Self.hostEnd : separator
            default:
                if Self.special.contains(token) { output.append(UInt8(ascii: "\\")) }
                output.append(token)
            }
        }
        if anchor == .none, output.starts(with: [46, 42]) { output.removeFirst(2) }
        let prefix = Array(head.utf8), tail: [UInt8] = endAnchor ? [36] : []
        // After the final separator only wildcards remain: "X[sep].*$" is just "X[sep]".
        let wildcardAfter = finalSeparator.map { tokens[($0 + 1)...].contains(UInt8(ascii: "*")) } ?? false
        let variants: [[UInt8]] = trailingSeparator
            ? [prefix + output + Self.separatorClass + (wildcardAfter ? [] : tail), prefix + output + [36]]
            : [prefix + output + tail]
        var filters: [String] = []
        for variant in variants {
            guard variant.count <= WebKitRegex.maximumLength, WebKitRegex.isValid(bytes: variant), !WebKitRegex.matchesEverything(bytes: variant) else { return nil }
            filters.append(String(decoding: variant, as: UTF8.self))
        }
        return filters
    }

    private static let special = Set(".+?^$()[]{}|\\".utf8)
    private static let hostEnd = Array("[/:]".utf8)
    private static let separatorClass = Array("[^a-zA-Z0-9_.%-]".utf8)

    private static func isHostByte(_ byte: UInt8) -> Bool {
        (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90) || (byte >= 48 && byte <= 57) || byte == 46 || byte == 45 || byte == 95
    }
}
