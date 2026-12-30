import Foundation

/// Addresses in whatever a person pastes: a list, a mail, a page's source, or a numbered pattern such as
/// `https://example.com/photo[001-120].jpg` or `…/part[a-f].zip`.
public enum LinkBatch {
    public static let limit = 1_000

    public struct Found: Equatable, Sendable {
        public var links: [URL] = []
        /// Patterns stand for more than `limit` addresses: the rest was left out.
        public var truncated = false
    }

    /// The addresses in `text`, in order, each once.
    public static func links(in text: String) -> Found {
        var found = Found(), seen = Set<URL>()
        func add(_ url: URL) -> Bool {
            guard found.links.count < limit else { found.truncated = true; return false }
            if seen.insert(url).inserted { found.links.append(url) }
            return true
        }
        let bounded = text.utf8.count > 2_097_152 ? String(decoding: text.utf8.prefix(2_097_152), as: UTF8.self) : text
        for word in bounded.split(whereSeparator: { $0.isWhitespace || "<>\"'`|".contains($0) }) {
            guard let start = scheme(word) else { continue }
            var address = word[start...]
            guard address.utf8.count <= 8192 else { continue }
            // Compute excess closing punctuation once, not once per removed character.
            var round = 0, square = 0
            if address.last.map({ ".,;:!?)]".contains($0) }) == true {
                for byte in address.utf8 {
                    switch byte { case 40: round -= 1; case 41: round += 1; case 91: square -= 1; case 93: square += 1; default: break }
                }
            }
            while let last = address.last {
                if last == ")", round > 0 { round -= 1 }
                else if last == "]", square > 0 { square -= 1 }
                else if !".,;:!?".contains(last) { break }
                address.removeLast()
            }
            let expanded = expand(String(address), limit: limit - found.links.count + 1)
            for value in expanded { if let url = url(value), !add(url) { return found } }
        }
        return found
    }

    /// One typed address; "https://" may be left out.
    public static func url(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = scheme(trimmed[...]) == trimmed.startIndex ? trimmed : "https://" + trimmed
        guard let url = URL(string: full) ?? full.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:)), url.host?.contains(".") == true || url.host == "localhost" else { return nil }
        return url.user == nil && url.password == nil ? (HTTPPolicy.allowed(url) ? url : nil) : url
    }
    private static let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "#%"))

    /// An address that carries a name and password ("https://name:word@host/…"), taken apart.
    public static func login(in url: URL) -> (url: URL, user: String, password: String)? {
        guard let user = url.user, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let password = parts.password ?? ""
        parts.user = nil; parts.password = nil
        guard let clean = parts.url, HTTPPolicy.allowed(clean) else { return nil }
        return (clean, user.removingPercentEncoding ?? user, password)
    }

    private static func scheme(_ word: Substring) -> Substring.Index? {
        let first = word.range(of: "http://", options: .caseInsensitive)?.lowerBound, second = word.range(of: "https://", options: .caseInsensitive)?.lowerBound
        guard let first, let second else { return first ?? second }
        return min(first, second)
    }

    /// Every address a pattern stands for: `[1-20]`, `[001-120]`, `[0-100:5]`, `[a-z]`, several in one address.
    public static func expand(_ pattern: String, limit: Int = LinkBatch.limit) -> [String] {
        guard limit > 0, pattern.utf8.count <= 8192 else { return [] }
        // Parse each bracket only once. A mixed-radix counter enumerates the requested
        // prefix of the product without recursion, huge intermediate arrays or unsafe strides.
        var parts: [(head: Substring, step: Step)] = []
        var rest = pattern.startIndex, at = rest
        while at < pattern.endIndex, let open = pattern[at...].firstIndex(of: "["),
              let close = pattern[open...].firstIndex(of: "]") {
            at = pattern.index(after: close)
            if let step = Step(pattern[pattern.index(after: open)..<close]) {
                parts.append((pattern[rest..<open], step)); rest = at
            }
        }
        guard !parts.isEmpty else { return [pattern] }
        let maximum = min(limit, Self.limit + 1), tail = pattern[rest...]
        var indices = [Int](repeating: 0, count: parts.count), result: [String] = []
        repeat {
            var value = ""
            value.reserveCapacity(pattern.utf8.count)
            for i in parts.indices { value += parts[i].head; value += parts[i].step.value(indices[i]) }
            value += tail; result.append(value)
            if result.count == maximum { break }
            var digit = parts.count
            while digit > 0 {
                digit -= 1; indices[digit] += 1
                if indices[digit] < parts[digit].step.count { break }
                indices[digit] = 0
            }
            if digit == 0, indices[0] == 0 { break }
        } while true
        return result
    }
    private struct Step {
        let first, stride, count: Int
        let width: Int? // nil for letters
        init?(_ range: Substring) {
            let pieces = range.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let bounds = pieces.first else { return nil }
            let ends = bounds.split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count == 2, !ends[0].isEmpty, !ends[1].isEmpty else { return nil }
            let by = pieces.count == 2 ? Int(pieces[1]) ?? 0 : 1
            guard by > 0 else { return nil }
            let last: Int
            if ends[0].utf8.count <= 15, ends[1].utf8.count <= 15,
               let a = Int(ends[0]), let b = Int(ends[1]), a >= 0, b >= 0 {
                first = a; last = b
                width = ends[0].hasPrefix("0") || ends[0].count == ends[1].count ? ends[0].count : 0
            } else {
                guard ends[0].utf8.count == 1, ends[1].utf8.count == 1, let a = ends[0].unicodeScalars.first, let b = ends[1].unicodeScalars.first,
                      a.isASCII, b.isASCII, a.properties.isAlphabetic, b.properties.isAlphabetic, a.properties.isLowercase == b.properties.isLowercase else { return nil }
                first = Int(a.value); last = Int(b.value); width = nil
            }
            count = abs(last - first) / by + 1
            stride = first <= last ? by : -by
        }
        func value(_ index: Int) -> String {
            let number = first + index * stride
            guard let width else { return String(UnicodeScalar(number)!) }
            let digits = String(number)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
    }
}

/// Links written in the source of a web page.
public enum LinkHarvest {
    public struct Link: Hashable, Identifiable, Sendable {
        public var url: URL
        public var title: String
        public var id: URL { url }
        /// Its address ends like a file, not like another page.
        public var isFile: Bool {
            let ext = url.pathExtension.lowercased()
            return !ext.isEmpty && ext.count <= 5 && !["html", "htm", "xhtml", "php", "asp", "aspx", "jsp", "cfm", "cgi", "com", "org", "net", "io", "js", "css", "json", "xml", "woff", "woff2", "map"].contains(ext)
        }
    }

    /// `href` and `src` addresses, in order, each once, with the text of the link when there is some.
    public static func links(in html: String, base: URL, limit: Int = 5_000) -> [Link] {
        let bytes = Array(html.utf8.prefix(8_388_608))
        var root = base, result: [Link] = [], seen: [URL: Int] = [:]
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
        var index = 0
        while index < bytes.count, result.count < limit {
            guard bytes[index] == UInt8(ascii: "<") else { index += 1; continue }
            index += 1
            let nameStart = index
            while index < bytes.count, (bytes[index] | 0x20) >= 0x61, (bytes[index] | 0x20) <= 0x7A { index += 1 }
            let tag = String(decoding: bytes[nameStart..<index], as: UTF8.self).lowercased()
            if tag.isEmpty { continue }
            var address: String?
            while index < bytes.count, bytes[index] != UInt8(ascii: ">") {
                while index < bytes.count, isSpace(bytes[index]) || bytes[index] == UInt8(ascii: "/") { index += 1 }
                let keyStart = index
                while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: "="), bytes[index] != UInt8(ascii: ">"), bytes[index] != UInt8(ascii: "/") { index += 1 }
                let key = String(decoding: bytes[keyStart..<index], as: UTF8.self).lowercased()
                if index == keyStart, index < bytes.count, bytes[index] != UInt8(ascii: "="), bytes[index] != UInt8(ascii: ">") { index += 1; continue }
                while index < bytes.count, isSpace(bytes[index]) { index += 1 }
                guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { continue }
                index += 1
                while index < bytes.count, isSpace(bytes[index]) { index += 1 }
                guard index < bytes.count else { break }
                let quote = bytes[index], quoted = quote == 0x22 || quote == 0x27
                if quoted { index += 1 }
                let valueStart = index
                while index < bytes.count, quoted ? bytes[index] != quote : (!isSpace(bytes[index]) && bytes[index] != UInt8(ascii: ">")) { index += 1 }
                if (key == "href" && ["a", "area", "link", "base"].contains(tag)) || (key == "src" && ["img", "video", "audio", "source"].contains(tag)), index - valueStart <= 8192 {
                    address = decoded(String(decoding: bytes[valueStart..<index], as: UTF8.self))
                }
                if quoted, index < bytes.count { index += 1 }
            }
            if index < bytes.count { index += 1 }
            guard let address = address?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty, !address.hasPrefix("#"),
                  let url = HLSDocument.resolve(address, base: root, variables: [:]) else { continue }
            if tag == "base" { root = url; continue }
            if tag == "link" { continue }
            var title = ""
            if tag == "a" {
                // The words up to </a>, without the tags between them.
                var cursor = index, depth = 0, text: [UInt8] = []
                while cursor < bytes.count, cursor - index < 2_048 {
                    if bytes[cursor] == UInt8(ascii: "<") {
                        if cursor + 2 < bytes.count, bytes[cursor + 1] == UInt8(ascii: "/"), bytes[cursor + 2] | 0x20 == UInt8(ascii: "a"),
                           cursor + 3 >= bytes.count || !((bytes[cursor + 3] | 0x20) >= 0x61 && (bytes[cursor + 3] | 0x20) <= 0x7A) { break }
                        depth += 1; text.append(0x20)
                    } else if bytes[cursor] == UInt8(ascii: ">"), depth > 0 { depth -= 1 }
                    else if depth == 0 { text.append(bytes[cursor]) }
                    cursor += 1
                }
                title = decoded(String(decoding: text, as: UTF8.self)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                title = String(title.prefix(160))
            }
            if let known = seen[url] { if result[known].title.isEmpty { result[known].title = title }; continue }
            seen[url] = result.count
            result.append(Link(url: url, title: title))
        }
        return result
    }

    /// The new address of a file whose link ran out: the one link of its page that names the same file.
    public static func renewed(_ old: URL, in html: String, base: URL) -> URL? {
        let name = old.lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        let candidates = links(in: html, base: base).map(\.url).filter { $0.lastPathComponent == name && $0 != old }
        let samePath = candidates.filter { $0.path == old.path }
        let best = Set(samePath.isEmpty ? candidates : samePath)
        return best.count == 1 ? best.first : nil
    }

    private static func decoded(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = "", rest = text[...]
        while let start = rest.firstIndex(of: "&") {
            result += rest[..<start]
            let after = rest[rest.index(after: start)...]
            guard let end = after.prefix(10).firstIndex(of: ";") else { result += "&"; rest = after; continue }
            let name = after[..<end]
            let value: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") { value = UInt32(name.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init).map { String(Character($0)) } }
            else if name.hasPrefix("#") { value = UInt32(name.dropFirst()).flatMap(UnicodeScalar.init).map { String(Character($0)) } }
            else { value = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "][String(name)] }
            if let value { result += value; rest = after[after.index(after: end)...] } else { result += "&"; rest = after }
        }
        return result + rest
    }
}
