import Foundation

// An explicit pop-up exception applies to the ORIGINAL requested destination,
// not whichever redirect finishes loading. Query tokens and fragments are
// deliberately ignored; tracking redirects often generate them afresh.
public struct PopupRule: Codable, Equatable, Identifiable, Sendable {
    public enum Decision: String, Codable, CaseIterable, Sendable { case block, allow }
    public var id: UUID
    public var decision: Decision
    /// nil means global; otherwise a validated ShieldScope key of the opener.
    public var openerScope: String?
    public var destinationHost: String
    /// nil covers the destination domain and its subdomains. A path is exact.
    public var destinationPath: String?

    public init?(decision: Decision, openerScope: ShieldScope?, destination: URL, matchPath: Bool) {
        guard HTTPPolicy.allowed(destination), let rawHost = destination.host else { return nil }
        let host = PublicSuffixList.normalize(rawHost)
        guard ShieldScope.isValidHost(host) else { return nil }
        let path = matchPath ? ShieldScope.pagePath(destination) : nil
        guard !matchPath || path != nil else { return nil }
        id = UUID(); self.decision = decision; self.openerScope = openerScope?.key
        destinationHost = host; destinationPath = path
    }

    public var valid: Bool {
        ShieldScope.isValidHost(destinationHost) &&
        (openerScope == nil || openerScope.flatMap(ShieldScope.init(key:)) != nil) &&
        (destinationPath.map { ShieldScope.isValidPath($0) && !$0.hasSuffix("*") } ?? true)
    }

    public var targetLabel: String { destinationHost + (destinationPath ?? " (all paths)") }
    public var scopeLabel: String {
        guard let scope = openerScope.flatMap(ShieldScope.init(key:)) else { return "Global" }
        switch scope {
        case .site(let name): return "Website: " + name
        case .host(let name): return "Domain: " + name
        case .page(let host, let path): return "Page: " + host + path
        }
    }

    fileprivate typealias MatchRank = (Int, Int, Int, Int, Int)

    /// The opener's most specific scope wins first, then the destination's
    /// exact path or nearest domain. Never depend on the order rules were added.
    fileprivate func match(destinationHost host: String, path: String?, openerHost: String?, openerPath: String?,
                           sites: PublicSuffixList) -> MatchRank? {
        if let destinationPath, host != destinationHost || destinationPath != path { return nil }
        var openerRank = 0, precise = 0, length = 0
        if let openerScope {
            guard let scope = ShieldScope(key: openerScope), let openerHost,
                  (scope.rank != 2 || openerPath != nil),
                  scope.covers(host: openerHost, path: openerPath ?? "/", sites: sites) else { return nil }
            openerRank = scope.rank + 1
            precise = scope.isPrefix ? 0 : 1
            length = openerScope.utf8.count
        }
        return (openerRank, precise, length, destinationPath == nil ? 0 : 1, destinationHost.utf8.count)
    }
}

public struct PopupRuleBook: Codable, Equatable, Sendable {
    public static let maximumRules = 2_000
    public private(set) var rules: [PopupRule] = []
    /// In memory only. Most windows do not match any user rule; avoid validating
    /// and parsing up to 2,000 unrelated rules for each new window.
    private var rulesByHost: [String: [Int]] = [:]
    public init() {}
    public init(from decoder: Decoder) throws {
        let decoded = try browserRecords(PopupRule.self, from: decoder, limit: Self.maximumRules * 2)
        var ids = Set<UUID>()
        for rule in decoded where rule.valid && ids.insert(rule.id).inserted {
            rules.append(rule)
            if rules.count == Self.maximumRules { break }
        }
        rebuildIndex()
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rules)
    }
    @discardableResult public mutating func set(_ rule: PopupRule) -> Bool {
        guard rule.valid else { return false }
        if let index = rules.firstIndex(where: { $0.openerScope == rule.openerScope &&
            $0.destinationHost == rule.destinationHost && $0.destinationPath == rule.destinationPath }) {
            if rules[index].decision == rule.decision { return true }
            var updated = rule; updated.id = rules[index].id; rules[index] = updated; return true
        }
        guard rules.count < Self.maximumRules, !rules.contains(where: { $0.id == rule.id }) else { return false }
        rulesByHost[rule.destinationHost, default: []].append(rules.count)
        rules.append(rule); return true
    }
    public mutating func remove(_ id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules.remove(at: index)
        rebuildIndex()
    }
    private mutating func rebuildIndex() {
        rulesByHost = Dictionary(grouping: rules.indices, by: { rules[$0].destinationHost })
    }
    public func decision(opener: URL?, destination: URL, sites: PublicSuffixList) -> PopupRule.Decision? {
        guard !rules.isEmpty, HTTPPolicy.allowed(destination), let rawHost = destination.host else { return nil }
        let host = PublicSuffixList.normalize(rawHost)
        guard ShieldScope.isValidHost(host) else { return nil }
        let candidates = ShieldDomain.suffixes(of: host).compactMap { rulesByHost[$0] }
        guard !candidates.isEmpty else { return nil }
        let openerHost = opener?.host.map(PublicSuffixList.normalize)
        let openerPath = opener.flatMap(ShieldScope.pagePath)
        let path = ShieldScope.pagePath(destination)
        var best: (rank: PopupRule.MatchRank, decision: PopupRule.Decision)?
        for group in candidates {
            for index in group {
                let rule = rules[index]
                guard let rank = rule.match(destinationHost: host, path: path, openerHost: openerHost,
                                            openerPath: openerPath, sites: sites) else { continue }
                if let best, rank <= best.rank { continue }
                best = (rank, rule.decision)
            }
        }
        return best?.decision
    }
}
