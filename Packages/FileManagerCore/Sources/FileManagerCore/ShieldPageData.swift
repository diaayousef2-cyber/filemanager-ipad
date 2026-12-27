import Foundation

/// What pages are asked about while browsing: the lists' rules for a site, ad hosts and generic hiding. WebKit keeps the
/// compiled lists; this is their other half as one small file, so a start with unchanged lists reads no list at all.
/// Names and patterns are each written once and shared again when read, which also takes less memory than parsing does.
public struct ShieldPageData: Sendable {
    public let pageRules: ShieldPageRuleIndex
    public let hosts: ShieldHostIndex
    public let genericIndex: ShieldGenericIndex
    public let statistics: ShieldStatistics

    public init(_ rules: ShieldRuleSet) { pageRules = rules.pageRules; hosts = rules.hosts; genericIndex = rules.genericIndex; statistics = rules.statistics }

    /// Together with the compiler's version in `key`.
    private static let mark = Array("FMSHIELD2".utf8)
    private static let numbers: [WritableKeyPath<ShieldStatistics, Int> & Sendable] = [\.lines, \.networkRules, \.exceptionRules, \.cosmeticSelectors, \.scriptlets, \.procedural,
                                                                                      \.redirects, \.hosts, \.unsupported, \.badfiltered, \.contentRules]

    // MARK: Writing

    private struct Writer {
        var bytes: [UInt8] = []
        var names: [String: Int] = [:], order: [String] = []
        mutating func number(_ value: Int) {
            var rest = UInt64(max(0, value))
            while rest >= 128 { bytes.append(UInt8(rest & 127) | 128); rest >>= 7 }
            bytes.append(UInt8(rest))
        }
        mutating func text(_ value: String) {
            if let known = names[value] { number(known); return }
            names[value] = order.count; number(order.count); order.append(value)
        }
        mutating func texts(_ values: some Collection<String>) { number(values.count); for value in values { text(value) } }
        mutating func scope(_ scope: ShieldDomainScope) { texts(scope.include); texts(scope.exclude) }
        mutating func sets(_ values: [String: Set<String>]) { number(values.count); for (key, set) in values { text(key); texts(set) } }
    }

    /// `key` says which lists it was made from.
    public func file(key: String) -> Data {
        var out = Writer()
        for path in Self.numbers { out.number(statistics[keyPath: path]) }
        out.number(pageRules.entries.count)
        for entry in pageRules.entries {
            switch entry.rule {
            case .scriptlet(let call): out.number(0); out.text(call.name); out.texts(call.arguments)
            case .procedural(let selector): out.number(1); out.text(selector)
            case .hide(let selector): out.number(2); out.text(selector)
            case .style(let rule): out.number(3); out.text(rule.selector); out.text(rule.declarations)
            case .redirect(let redirect): out.number(4); out.text(redirect.pattern); out.text(redirect.resource); out.text(redirect.kinds)
            }
            out.scope(entry.scope)
        }
        out.sets(pageRules.scriptletExceptions); out.sets(pageRules.proceduralExceptions)
        for set in [hosts.blocked, hosts.popupBlocked, hosts.allowed, hosts.popupAllowed] { out.texts(set) }
        out.number(hosts.scopedPopupHosts.count)
        for (host, rules) in hosts.scopedPopupHosts {
            out.text(host); out.number(rules.count)
            for rule in rules { out.number(rule.allow ? 1 : 0); out.scope(rule.scope) }
        }
        out.number(hosts.popupPatterns.count)
        for (pattern, scope) in hosts.popupPatterns {
            out.number((pattern.anchor == .none ? 0 : pattern.anchor == .start ? 1 : 2) + (pattern.endAnchor ? 4 : 0) + (pattern.matchCase ? 8 : 0))
            out.text(String(decoding: pattern.body, as: UTF8.self)); out.scope(scope)
        }
        out.texts(genericIndex.selectors); out.texts(genericIndex.hideDomains)
        out.number(genericIndex.exclusions.count)
        for (index, domains) in genericIndex.exclusions { out.number(Int(index)); out.texts(domains) }
        out.number(genericIndex.tokens.count)
        for (token, indexes) in genericIndex.tokens { out.text(token); out.number(indexes.count); for index in indexes { out.number(Int(index)) } }

        var head = Writer()
        head.number(key.utf8.count); head.bytes += Array(key.utf8)
        head.number(out.order.count)
        for name in out.order { head.number(name.utf8.count); head.bytes += Array(name.utf8) }
        let body = head.bytes + out.bytes
        return Data(Self.mark + withUnsafeBytes(of: Self.sum(body[...]).littleEndian, Array.init) + body)
    }

    /// Finds a file that was cut short or changed on the disk; nobody else writes it.
    private static func sum(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.withUnsafeBufferPointer { $0.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 } }
    }

    // MARK: Reading

    private struct Damaged: Error {}
    private struct Reader {
        let bytes: ArraySlice<UInt8>
        var at: Int
        var names: [String] = []
        init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes; at = bytes.startIndex }
        mutating func number() throws -> Int {
            var value: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard at < bytes.endIndex, shift < 56 else { throw Damaged() }
                let byte = bytes[at]; at += 1
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return Int(value) }
                shift += 7
            }
        }
        /// How many things follow: each takes a byte at least, so a wrong number never reserves memory for itself.
        mutating func count() throws -> Int { let value = try number(); guard value <= bytes.endIndex - at else { throw Damaged() }; return value }
        mutating func raw() throws -> String { let size = try count(); defer { at += size }; return String(decoding: bytes[at..<at + size], as: UTF8.self) }
        mutating func text() throws -> String { let index = try number(); guard index < names.count else { throw Damaged() }; return names[index] }
        mutating func texts() throws -> [String] {
            let count = try count()
            var output: [String] = []; output.reserveCapacity(count)
            for _ in 0..<count { output.append(try text()) }
            return output
        }
        mutating func set() throws -> Set<String> {
            let count = try count()
            var output = Set<String>(minimumCapacity: count)
            for _ in 0..<count { output.insert(try text()) }
            return output
        }
        mutating func scope() throws -> ShieldDomainScope { ShieldDomainScope(sortedInclude: try texts(), exclude: try texts()) }
        mutating func sets() throws -> [String: Set<String>] {
            var output: [String: Set<String>] = [:]
            for _ in 0..<(try count()) { let key = try text(); output[key] = try set() }
            return output
        }
    }

    /// Nil when it is another version's, of other lists, or damaged: the lists are read instead.
    public init?(file: Data, key: String) {
        let bytes = [UInt8](file), start = Self.mark.count + 8
        guard bytes.count > start, bytes.starts(with: Self.mark) else { return nil }
        let sum = bytes[Self.mark.count..<start].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard sum == Self.sum(bytes[start...]) else { return nil }
        do {
            var input = Reader(bytes[start...])
            guard try input.raw() == key else { return nil }
            let names = try input.count()
            input.names.reserveCapacity(names)
            for _ in 0..<names { input.names.append(try input.raw()) }
            var statistics = ShieldStatistics()
            for path in Self.numbers { statistics[keyPath: path] = try input.number() }
            var rules = ShieldPageRuleIndex()
            let entries = try input.count()
            rules.entries.reserveCapacity(entries)
            for _ in 0..<entries {
                let rule: ShieldPageRuleIndex.Rule
                switch try input.number() {
                case 0: rule = .scriptlet(ShieldScriptletCall(name: try input.text(), arguments: try input.texts()))
                case 1: rule = .procedural(try input.text())
                case 2: rule = .hide(try input.text())
                case 3: rule = .style(ShieldStyleRule(selector: try input.text(), declarations: try input.text()))
                case 4: rule = .redirect(ShieldRedirect(pattern: try input.text(), resource: try input.text(), kinds: try input.text()))
                default: return nil
                }
                rules.add(try input.scope(), rule)
            }
            rules.scriptletExceptions = try input.sets(); rules.proceduralExceptions = try input.sets()
            var hosts = ShieldHostIndex()
            hosts.blocked = try input.set(); hosts.popupBlocked = try input.set(); hosts.allowed = try input.set(); hosts.popupAllowed = try input.set()
            for _ in 0..<(try input.count()) {
                let host = try input.text()
                for _ in 0..<(try input.count()) {
                    let allow = try input.number()
                    guard allow <= 1 else { return nil }
                    hosts.addScopedPopup(host, scope: try input.scope(), allow: allow == 1)
                }
            }
            for _ in 0..<(try input.count()) {
                let kind = try input.number(), body = try input.text()
                hosts.popupPatterns.append((ABPPattern(anchor: kind & 3 == 0 ? .none : kind & 3 == 1 ? .start : .host, endAnchor: kind & 4 != 0, body: Array(body.utf8), matchCase: kind & 8 != 0), try input.scope()))
            }
            var generic = ShieldGenericIndex()
            generic.selectors = try input.texts(); generic.hideDomains = try input.set()
            func place() throws -> Int32 { let index = try input.number(); guard index < generic.selectors.count else { throw Damaged() }; return Int32(index) }
            for _ in 0..<(try input.count()) { let index = try place(); generic.exclusions[index] = try input.texts() }
            let tokens = try input.count()
            generic.tokens.reserveCapacity(tokens)
            for _ in 0..<tokens {
                let token = try input.text(), count = try input.count()
                var indexes: [Int32] = []; indexes.reserveCapacity(count)
                for _ in 0..<count { indexes.append(try place()) }
                generic.tokens[token] = indexes
            }
            guard input.at == bytes.count else { return nil }
            pageRules = rules; self.hosts = hosts; genericIndex = generic; self.statistics = statistics
        } catch { return nil }
    }
}
