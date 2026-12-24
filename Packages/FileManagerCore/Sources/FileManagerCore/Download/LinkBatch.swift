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
            // Marks of the sentence around it; brackets stay when they were opened inside.
            func open(_ first: Character, _ last: Character) -> Bool { address.count { $0 == last } > address.count { $0 == first } }
            while let last = address.last, ".,;:!?".contains(last) || (last == ")" && open("(", ")")) || (last == "]" && open("[", "]")) { address.removeLast() }
            guard address.utf8.count <= 8192 else { continue }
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
        guard limit > 0, let open = pattern.firstIndex(of: "["), let close = pattern[open...].firstIndex(of: "]") else { return limit > 0 ? [pattern] : [] }
        let head = String(pattern[..<open]), tail = String(pattern[pattern.index(after: close)...])
        guard let values = values(pattern[pattern.index(after: open)..<close], limit: limit) else {
            // Brackets that are not a range belong to the address.
            return expand(tail, limit: limit).map { String(pattern[...close]) + $0 }
        }
        var result: [String] = []
        let rests = expand(tail, limit: limit)
        for value in values {
            for rest in rests { result.append(head + value + rest); if result.count >= limit { return result } }
        }
        return result
    }
    private static func values(_ range: Substring, limit: Int) -> [String]? {
        let step = range.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let ends = step[0].split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, !ends[0].isEmpty, !ends[1].isEmpty else { return nil }
        let by = step.count == 2 ? Int(step[1]) ?? 0 : 1
        guard by > 0 else { return nil }
        if let first = Int(ends[0]), let last = Int(ends[1]), first >= 0, last >= 0, ends[0].count <= 15, ends[1].count <= 15 {
            let width = ends[0].hasPrefix("0") || ends[0].count == ends[1].count ? ends[0].count : 0
            return stride(from: first, through: last, by: first <= last ? by : -by).prefix(limit).map { value in
                let text = String(value)
                return String(repeating: "0", count: max(0, width - text.count)) + text
            }
        }
        guard ends[0].count == 1, ends[1].count == 1, let first = ends[0].unicodeScalars.first, let last = ends[1].unicodeScalars.first,
              first.isASCII, last.isASCII, first.properties.isAlphabetic, last.properties.isAlphabetic, first.properties.isLowercase == last.properties.isLowercase else { return nil }
        return stride(from: Int(first.value), through: Int(last.value), by: first.value <= last.value ? by : -by).prefix(limit).compactMap { UnicodeScalar($0).map { String(Character($0)) } }
    }
}

/// Links written in the source of a web page.
public enum LinkHarvest {
    public struct Link: Hashable, Identifiable, Sendable {
        public var url: URL
        public var title: String
        public var id: URL { url }
        public var category: DownloadCategory { DownloadCategory(name: url.lastPathComponent) }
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
