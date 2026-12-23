import Foundation

public struct ShieldCosmeticGroup: Sendable, Equatable {
    /// Domains (with subdomains) the selectors are limited to; empty means every site.
    public let ifDomains: [String]
    /// Domains excluded from generic selectors.
    public let unlessDomains: [String]
    public let selectors: [String]
}

public struct ShieldStatistics: Sendable, Equatable {
    public var lines = 0
    public var networkRules = 0
    public var exceptionRules = 0
    public var cosmeticSelectors = 0
    public var scriptlets = 0
    public var procedural = 0
    public var redirects = 0
    public var hosts = 0
    public var unsupported = 0
    public var badfiltered = 0
    public var contentRules = 0
    public init() {}
}

/// Everything compiled from a set of filter lists: WebKit rules plus in-memory page and host data.
public struct ShieldRuleSet: Sendable {
    /// Block rules by the switch they belong to.
    public internal(set) var blockGroups: [ShieldListGroup: [String]] = [:]
    public internal(set) var exceptionRules: [String] = []
    /// `$important` block rules by switch; they follow the exceptions so lists cannot cancel them.
    public internal(set) var importantGroups: [ShieldListGroup: [String]] = [:]
    public var blockRules: [String] { ShieldListGroup.allCases.flatMap { blockGroups[$0] ?? [] } }
    public var importantRules: [String] { ShieldListGroup.allCases.flatMap { importantGroups[$0] ?? [] } }
    /// Element-hiding selectors grouped by where they apply; turned into rules by `contentRuleLists`
    /// after the app drops selectors WebKit's CSS parser rejects (one bad selector voids its rule).
    public internal(set) var cosmeticGroups: [ShieldCosmeticGroup] = []
    /// `ignore-previous-rules` for sites a list exempts entirely (`@@||site^$document`).
    public internal(set) var siteExceptions: [String] = []
    public internal(set) var pageRules = ShieldPageRuleIndex()
    public internal(set) var hosts = ShieldHostIndex()
    public internal(set) var genericIndex = ShieldGenericIndex()
    public internal(set) var statistics = ShieldStatistics()

    /// Every distinct element-hiding selector, for validation before compiling.
    public var cosmeticSelectors: [String] {
        var seen = Set<String>()
        return cosmeticGroups.flatMap(\.selectors).filter { seen.insert($0).inserted }
    }

    /// `css-display-none` rules, leaving out `invalid` selectors. `shown` maps selectors a person showed
    /// somewhere to their key: those stay hidden except on pages whose `<html>` carries the key
    /// (`ShieldUserRules.showable`). `generic` limits the output to generic or site-specific groups.
    public func cosmeticRules(invalid: Set<String> = [], shown: [String: String] = [:], generic: Bool? = nil, selectorsPerRule: Int = 48) -> [String] {
        let size = max(1, selectorsPerRule)
        var rules: [String] = []
        for group in cosmeticGroups where generic.map({ $0 == group.ifDomains.isEmpty }) ?? true {
            var selectors = invalid.isEmpty ? group.selectors : group.selectors.filter { !invalid.contains($0) }
            if !shown.isEmpty { selectors = selectors.map { selector in shown[selector].map { ShieldUserRules.showable(selector, key: $0) } ?? selector } }
            var scope = ""
            if !group.ifDomains.isEmpty { scope = ",\"if-domain\":" + ShieldFilterCompiler.jsonArray(group.ifDomains.map { "*" + $0 }) }
            else if !group.unlessDomains.isEmpty { scope = ",\"unless-domain\":" + ShieldFilterCompiler.jsonArray(group.unlessDomains.map { "*" + $0 }) }
            for start in stride(from: 0, to: selectors.count, by: size) {
                let chunk = selectors[start..<min(selectors.count, start + size)].joined(separator: ", ")
                rules.append("{\"trigger\":{\"url-filter\":\".*\"" + scope + "},\"action\":{\"type\":\"css-display-none\",\"selector\":" + ShieldFilterCompiler.json(chunk) + "}}")
            }
        }
        return rules
    }

    /// WebKit rule-list JSON documents, each under `maximumRules` (see `contentRuleChunks`).
    public func contentRuleLists(maximumRules: Int = 120_000, invalidSelectors: Set<String> = []) -> [String] {
        contentRuleChunks(maximumRules: maximumRules, invalidSelectors: invalidSelectors).map(\.document)
    }

    /// The WebKit lists, by kind. Exceptions must sit in the same list as the rules they cancel, so every
    /// network chunk repeats the list exceptions, then the `$important` rules they may not cancel, then the
    /// person's own allow rules (`userExceptions`), which cancel everything before them.
    public func contentRuleChunks(maximumRules: Int = 120_000, invalidSelectors: Set<String> = [], userExceptions: [String] = [],
                                  shown: [String: String] = [:], kinds: Set<ShieldChunkKind>? = nil) -> [ShieldRuleChunk] {
        var output: [ShieldRuleChunk] = []
        let shared = exceptionRules + siteExceptions + (blockGroups.isEmpty ? [] : ShieldFilterCompiler.baitExceptions)
        for group in ShieldListGroup.allCases where kinds?.contains(.network(group)) ?? true {
            let blocks = blockGroups[group] ?? [], tail = (importantGroups[group] ?? []) + userExceptions
            guard !blocks.isEmpty || !(importantGroups[group] ?? []).isEmpty else { continue }
            let capacity = max(1, maximumRules - shared.count - tail.count)
            var start = 0
            repeat {
                let end = min(blocks.count, start + capacity)
                output.append(ShieldRuleChunk(kind: .network(group), rules: Array(blocks[start..<end]) + shared + tail))
                start = end
            } while start < blocks.count
        }
        for (kind, generic) in [(ShieldChunkKind.genericCosmetic, true), (.specificCosmetic, false)] where kinds?.contains(kind) ?? true {
            let hiding = cosmeticRules(invalid: invalidSelectors, shown: shown, generic: generic)
            let capacity = max(1, maximumRules - siteExceptions.count)
            var start = 0
            while start < hiding.count {
                let end = min(hiding.count, start + capacity)
                output.append(ShieldRuleChunk(kind: kind, rules: Array(hiding[start..<end]) + siteExceptions))
                start = end
            }
        }
        return output
    }
}
