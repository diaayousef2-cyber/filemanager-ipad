import Foundation

/// The Public Suffix List, used to group hosts into sites (registrable domains) so that a shield
/// setting for `example.co.uk` covers `www.example.co.uk` but never `other.co.uk`.
/// Rules are ASCII (internationalized suffixes in punycode, as URL hosts are).
public struct PublicSuffixList: Sendable {
    private let rules: Set<String>
    private let wildcards: Set<String>
    private let exceptions: Set<String>

    public init(text: String) {
        var rules = Set<String>(), wildcards = Set<String>(), exceptions = Set<String>()
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).prefix(100_000) {
            let line = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            guard !line.isEmpty, !line.hasPrefix("//"), line.utf8.count <= 253, line.utf8.allSatisfy({ $0 < 0x80 }) else { continue }
            let rule = line.lowercased()
            if rule.hasPrefix("!") { exceptions.insert(String(rule.dropFirst())) }
            else if rule.hasPrefix("*.") { wildcards.insert(String(rule.dropFirst(2))) }
            else if !rule.contains("*") { rules.insert(rule) }
        }
        self.rules = rules; self.wildcards = wildcards; self.exceptions = exceptions
    }

    public var count: Int { rules.count + wildcards.count + exceptions.count }

    /// Built-in fallback when the bundled list cannot be read: generic top-level domains only.
    public static let minimal = PublicSuffixList(text: "com\nnet\norg\nedu\ngov\nio\nco\nco.uk\norg.uk\ncom.au\nco.jp\ncom.br\ncom.cn\nco.in")

    /// The registrable domain of `host` (one label below its public suffix), or nil for an IP
    /// address, a single label, or a host that is itself a public suffix.
    public func registrableDomain(_ host: String) -> String? {
        let normalized = Self.normalize(host)
        guard !normalized.isEmpty, !Self.isIPAddress(normalized) else { return nil }
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty) else { return nil }
        var suffixLength = 1 // the implicit "*" rule
        for start in 0..<labels.count {
            let candidate = labels[start...].joined(separator: ".")
            if exceptions.contains(candidate) { suffixLength = labels.count - start - 1; break }
            if rules.contains(candidate) { suffixLength = labels.count - start; break }
            if start + 1 < labels.count, wildcards.contains(labels[(start + 1)...].joined(separator: ".")) {
                suffixLength = labels.count - start; break
            }
        }
        guard suffixLength < labels.count else { return nil }
        return labels.suffix(suffixLength + 1).joined(separator: ".")
    }

    /// A stable key for per-site settings: the registrable domain, or the host itself.
    public func site(_ host: String) -> String {
        registrableDomain(host) ?? Self.normalize(host)
    }

    public static func normalize(_ host: String) -> String {
        var value = host.lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        return value
    }

    static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }
}

/// Domain helpers shared by filter scopes and shield policies.
public enum ShieldDomain {
    /// Whether `host` is `domain` or one of its subdomains.
    @inlinable public static func host(_ host: String, isWithin domain: String) -> Bool {
        guard host.utf8.count >= domain.utf8.count else { return false }
        if host.utf8.count == domain.utf8.count { return host == domain }
        return host.hasSuffix(domain) && host.utf8[host.utf8.index(host.utf8.endIndex, offsetBy: -domain.utf8.count - 1)] == UInt8(ascii: ".")
    }

    /// `host` and each parent domain, longest first: a.b.c → a.b.c, b.c, c.
    public static func suffixes(of host: String) -> [String] {
        var output = [host]
        var rest = Substring(host)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if rest.isEmpty { break }
            output.append(String(rest))
        }
        return output
    }

    /// `host` and its parents under any public suffix, as lists write them: www.google.co.uk → www.google.*, google.*.
    public static func entities(of host: String, sites: PublicSuffixList) -> [String] {
        guard let site = sites.registrableDomain(host), let dot = site.firstIndex(of: ".") else { return [] }
        let suffix = site.utf8.distance(from: site.startIndex, to: site.endIndex) - site.utf8.distance(from: site.startIndex, to: dot)
        return suffixes(of: String(host.dropLast(suffix))).map { $0 + ".*" }
    }

    /// A lowercase ASCII host name usable in a WebKit `if-domain` list.
    public static func isValidName(_ value: Substring) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 253, value.first != ".", value.last != ".", value.first != "-" else { return false }
        var previous: UInt8 = 0
        for byte in value.utf8 {
            guard (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 46 || byte == 45 || byte == 95 else { return false }
            if byte == 46, previous == 46 { return false }
            previous = byte
        }
        return true
    }
}
