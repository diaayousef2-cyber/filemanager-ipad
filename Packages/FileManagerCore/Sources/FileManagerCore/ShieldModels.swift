import Foundation

/// Which shield switch a list's request blocking belongs to.
public enum ShieldListGroup: String, Sendable, CaseIterable, Codable {
    case ads = "a", trackers = "t", malware = "m"

    /// From a list's category: privacy lists block trackers, security lists malware; the rest ads.
    public init(category: String) {
        switch category {
        case "privacy": self = .trackers
        case "security": self = .malware
        default: self = .ads
        }
    }
}

/// One filter list's text with a stable identifier (statistics) and the switch its blocks belong to.
public struct ShieldFilterSource: Sendable {
    public let id: String
    public let text: String
    public let group: ShieldListGroup
    /// uBlock Origin's own lists and the person's filters may use `trusted-` scriptlets, which take free text.
    public let trusted: Bool
    public init(id: String, text: String, group: ShieldListGroup = .ads, trusted: Bool = true) {
        self.id = id; self.text = text; self.group = group; self.trusted = trusted
    }
}

/// What a compiled WebKit list holds, so each tab installs only the kinds its settings allow.
public enum ShieldChunkKind: Hashable, Sendable {
    case network(ShieldListGroup)
    /// Element hiding on every site (what anti-adblock bait trips; off in stealth).
    case genericCosmetic
    /// Element hiding for named sites.
    case specificCosmetic

    /// Short code used in rule-list identifiers.
    public var code: String {
        switch self {
        case .network(let group): "n" + group.rawValue
        case .genericCosmetic: "g"
        case .specificCosmetic: "s"
        }
    }

    public init?(code: String) {
        switch code {
        case "g": self = .genericCosmetic
        case "s": self = .specificCosmetic
        default:
            guard code.count == 2, code.hasPrefix("n"), let group = ShieldListGroup(rawValue: String(code.dropFirst())) else { return nil }
            self = .network(group)
        }
    }

    public static let all: [ShieldChunkKind] = ShieldListGroup.allCases.map { .network($0) } + [.genericCosmetic, .specificCosmetic]
    public var isNetwork: Bool { if case .network = self { return true }; return false }
}

public struct ShieldRuleChunk: Sendable {
    public let kind: ShieldChunkKind
    public let rules: [String]
    public init(kind: ShieldChunkKind, rules: [String]) { self.kind = kind; self.rules = rules }
    /// A rule that never matches, for kinds with nothing to block: a compiled list still marks the kind as cached.
    public static let placeholderRule = "{\"trigger\":{\"url-filter\":\"^fm-shield-empty:\"},\"action\":{\"type\":\"block\"}}"
    public var document: String { "[" + rules.joined(separator: ",") + "]" }
}

/// Where a cosmetic rule, scriptlet or network rule applies: `a.com,~b.a.com`. The most specific
/// matching domain decides, so `example.com,~shop.example.com` skips the shop.
public struct ShieldDomainScope: Sendable, Hashable {
    public let include: [String]
    public let exclude: [String]
    public init(include: [String] = [], exclude: [String] = []) {
        self.include = include.count > 1 ? Array(Set(include)).sorted() : include
        self.exclude = exclude.count > 1 ? Array(Set(exclude)).sorted() : exclude
    }
    /// Names that were sorted before.
    init(sortedInclude: [String], exclude: [String]) { include = sortedInclude; self.exclude = exclude }
    public var isGeneric: Bool { include.isEmpty }

    /// `entities` are the host's names under any public suffix (`ShieldDomain.entities`), for `site.*`.
    public func applies(to host: String, entities: [String] = []) -> Bool {
        var best = -1, allowed = include.isEmpty
        func matches(_ domain: String) -> Bool { domain.utf8.last == 42 ? entities.contains(domain) : ShieldDomain.host(host, isWithin: domain) }
        for domain in include where domain.utf8.count > best && matches(domain) { best = domain.utf8.count; allowed = true }
        for domain in exclude where domain.utf8.count >= best && matches(domain) { best = domain.utf8.count; allowed = false }
        return allowed
    }

    /// The same scope without `site.*` names, which WebKit cannot express; nil when nothing else is included.
    var withoutEntities: ShieldDomainScope? {
        guard include.contains(where: { $0.utf8.last == 42 }) || exclude.contains(where: { $0.utf8.last == 42 }) else { return self }
        let named = include.filter { $0.utf8.last != 42 }
        return named.isEmpty && !include.isEmpty ? nil : ShieldDomainScope(include: named, exclude: exclude.filter { $0.utf8.last != 42 })
    }
}

/// A call of one of the bundled scriptlets, such as `set-constant(adsBlocked, false)`.
public struct ShieldScriptletCall: Sendable, Hashable, Codable {
    public let name: String
    public let arguments: [String]
    public init(name: String, arguments: [String]) { self.name = name; self.arguments = arguments }
}

/// A style a list gives a site's own elements (`body:style(overflow: auto !important)`).
public struct ShieldStyleRule: Sendable, Equatable {
    public let selector: String
    public let declarations: String
    public init(selector: String, declarations: String) { self.selector = selector; self.declarations = declarations }
}

/// What a page is given when a list blocks an address (`$redirect=`): a pattern and a resource's name.
public struct ShieldRedirect: Sendable, Hashable {
    public let pattern: String
    public let resource: String
    /// `s` scripts, `i` images, `x` requests, `c` stylesheets; empty for all.
    public let kinds: String
}

/// Per-site rules that run in the page: scriptlets, procedural cosmetic filters, and the hiding and styles
/// WebKit's rule lists cannot express.
public struct ShieldPageRules: Sendable, Equatable {
    public var scriptlets: [ShieldScriptletCall] = []
    /// uBlock-style procedural selectors (`:has-text`, `:upward`, `:remove`…), run by the shield script.
    public var procedural: [String] = []
    /// Selectors hidden on sites named under any suffix (`site.*`).
    public var hidden: [String] = []
    public var styles: [ShieldStyleRule] = []
    public var redirects: [ShieldRedirect] = []
    public init(scriptlets: [ShieldScriptletCall] = [], procedural: [String] = []) {
        self.scriptlets = scriptlets; self.procedural = procedural
    }
    public var isEmpty: Bool { scriptlets.isEmpty && procedural.isEmpty && hidden.isEmpty && styles.isEmpty }
}

/// Domain-indexed lookup for everything a page runs.
public struct ShieldPageRuleIndex: Sendable {
    enum Rule: Sendable { case scriptlet(ShieldScriptletCall), procedural(String), hide(String), style(ShieldStyleRule), redirect(ShieldRedirect) }
    struct Entry: Sendable { let scope: ShieldDomainScope; let rule: Rule }
    var entries: [Entry] = []
    var byDomain: [String: [Int32]] = [:]
    var generic: [Int32] = []
    /// Disabled scriptlets per domain ("" disables every scriptlet there); "*" holds generic exceptions.
    var scriptletExceptions: [String: Set<String>] = [:]
    /// Disabled selectors per domain, procedural or plain, the same way.
    var proceduralExceptions: [String: Set<String>] = [:]

    public static let maximumPerPage = 256

    public var count: Int { entries.count }

    mutating func add(_ scope: ShieldDomainScope, _ rule: Rule) {
        guard entries.count < 400_000 else { return }
        let index = Int32(entries.count)
        entries.append(Entry(scope: scope, rule: rule))
        if scope.isGeneric { generic.append(index) } else { for domain in scope.include { byDomain[domain, default: []].append(index) } }
    }

    static func key(_ call: ShieldScriptletCall) -> String { ([call.name] + call.arguments).joined(separator: "\u{1F}") }

    /// `sites` resolves names like `google.*`; without it only plain domains match.
    public func rules(for host: String, sites: PublicSuffixList? = nil) -> ShieldPageRules {
        let host = PublicSuffixList.normalize(host)
        let entities = sites.map { ShieldDomain.entities(of: host, sites: $0) } ?? []
        let names = ShieldDomain.suffixes(of: host) + entities
        var own = Set<Int32>()
        for domain in names { own.formUnion(byDomain[domain] ?? []) }
        var disabledScriptlets = scriptletExceptions["*"] ?? []
        // "" in either set disables every scriptlet or procedural filter there (a site the lists exempt).
        var disabledSelectors = proceduralExceptions["*"] ?? []
        for domain in names {
            disabledScriptlets.formUnion(scriptletExceptions[domain] ?? [])
            disabledSelectors.formUnion(proceduralExceptions[domain] ?? [])
        }
        let selectorsAllowed = !disabledSelectors.contains(""), scriptletsAllowed = !disabledScriptlets.contains("")
        var output = ShieldPageRules()
        var seen = Set<String>(), redirects = Set<ShieldRedirect>()
        // The site's own rules first: only those for everywhere are left out where there are too many.
        for index in own.sorted() + generic {
            let entry = entries[Int(index)]
            guard entry.scope.applies(to: host, entities: entities) else { continue }
            switch entry.rule {
            case .scriptlet(let call):
                guard scriptletsAllowed, output.scriptlets.count < Self.maximumPerPage else { continue }
                let key = Self.key(call)
                if !disabledScriptlets.contains(key), seen.insert("j" + key).inserted { output.scriptlets.append(call) }
            case .procedural(let selector):
                guard selectorsAllowed, output.procedural.count < Self.maximumPerPage, !disabledSelectors.contains(selector) else { continue }
                if seen.insert("p" + selector).inserted { output.procedural.append(selector) }
            case .hide(let selector):
                guard selectorsAllowed, output.hidden.count < 4 * Self.maximumPerPage, !disabledSelectors.contains(selector) else { continue }
                if seen.insert("h" + selector).inserted { output.hidden.append(selector) }
            case .style(let rule):
                guard selectorsAllowed, output.styles.count < Self.maximumPerPage, !disabledSelectors.contains(rule.selector + ":style(" + rule.declarations + ")") else { continue }
                if !output.styles.contains(rule) { output.styles.append(rule) }
            case .redirect(let redirect):
                if output.redirects.count < Self.maximumPerPage, redirects.insert(redirect).inserted { output.redirects.append(redirect) }
            }
        }
        return output
    }
}

/// Hosts that filter lists name as ad, tracker or malware endpoints, for the popup and redirect guards.
public struct ShieldHostIndex: Sendable {
    var blocked: Set<String> = []
    var popupBlocked: Set<String> = []
    var allowed: Set<String> = []
    var popupAllowed: Set<String> = []
    var popupPatterns: [(ABPPattern, ShieldDomainScope)] = []

    // Scoped plain-host rules need the opener; putting them in a destination-only set
    // would turn a limited exception or block into one for every site.
    struct ScopedPopup: Sendable, Hashable { let scope: ShieldDomainScope; let allow: Bool }
    var scopedPopupHosts: [String: Set<ScopedPopup>] = [:]
    private var scopedBlockCount = 0
    mutating func addScopedPopup(_ host: String, scope: ShieldDomainScope, allow: Bool) {
        if scopedPopupHosts[host, default: []].insert(ScopedPopup(scope: scope, allow: allow)).inserted, !allow { scopedBlockCount += 1 }
    }

    public var count: Int { blocked.count + popupBlocked.count + popupPatterns.count + scopedBlockCount }

    /// Whether a navigation to `host` would only ever serve ads, trackers or malware.
    public func isListed(_ host: String) -> Bool {
        let suffixes = ShieldDomain.suffixes(of: PublicSuffixList.normalize(host))
        guard !suffixes.contains(where: allowed.contains) else { return false }
        return suffixes.contains(where: blocked.contains)
    }

    /// Whether filter lists block opening `url` as a new window from a page on `openerHost`.
    public func blocksPopup(_ url: URL, openerHost: String) -> Bool {
        guard let host = url.host.map(PublicSuffixList.normalize) else { return false }
        let suffixes = ShieldDomain.suffixes(of: host)
        guard !suffixes.contains(where: { allowed.contains($0) || popupAllowed.contains($0) }) else { return false }
        var blockedHere = suffixes.contains(where: { blocked.contains($0) || popupBlocked.contains($0) })
        if scopedPopupHosts.isEmpty && (blockedHere || popupPatterns.isEmpty) { return blockedHere }
        let opener = PublicSuffixList.normalize(openerHost)
        for suffix in suffixes {
            guard let rules = scopedPopupHosts[suffix] else { continue }
            for rule in rules where rule.scope.applies(to: opener) {
                if rule.allow { return false }
                blockedHere = true
            }
        }
        if blockedHere { return true }
        let address = url.absoluteString
        return popupPatterns.contains { pattern, scope in scope.applies(to: opener) && pattern.matches(address) }
    }
}

/// Generic element hiding made only of class and id names (`.ad`, `#banner.top`): the bulk of every
/// list. WebKit would parse all of them for every document; instead the page reports which names it
/// uses and only the selectors naming one of them are applied (uBlock Origin's approach).
public struct ShieldGenericIndex: Sendable {
    public internal(set) var selectors: [String] = []
    var tokens: [String: [Int32]] = [:]
    /// Domains where a selector must not apply (its own exceptions).
    var exclusions: [Int32: [String]] = [:]
    /// Sites where no generic hiding applies (`$generichide`, `$elemhide`).
    var hideDomains: Set<String> = []

    public var count: Int { selectors.count }

    /// `.ad`, `#top.banner`, `.a.b`: compound class and id selectors only, no escapes.
    static func tokens(_ selector: String) -> [String]? {
        var output: [String] = [], current = ""
        for character in selector {
            if character == "." || character == "#" {
                if !current.isEmpty { output.append(current) }
                current = String(character)
            } else if character.isASCII, character.isLetter || character.isNumber || character == "-" || character == "_", !current.isEmpty {
                current.append(character)
            } else { return nil }
        }
        if current.count > 1 { output.append(current) }
        guard !output.isEmpty, output.allSatisfy({ $0.count > 1 && $0.count <= 256 && !($0.dropFirst().first?.isNumber ?? true) }) else { return nil }
        return output
    }

    mutating func add(_ selector: String, excluded: Set<String>) -> Bool {
        guard let names = Self.tokens(selector) else { return false }
        let index = Int32(selectors.count)
        selectors.append(selector)
        if !excluded.isEmpty { exclusions[index] = excluded.sorted() }
        // One name is enough to find it; WebKit's CSS engine matches the full selector.
        tokens[names[0], default: []].append(index)
        return true
    }

    /// Selectors to apply in a frame on `host` that uses the given names (`.class` or `#id`).
    public func selectors<S: Sequence>(for names: S, host: String) -> [String] where S.Element == String {
        let host = PublicSuffixList.normalize(host)
        let suffixes = ShieldDomain.suffixes(of: host)
        guard !suffixes.contains(where: hideDomains.contains) else { return [] }
        var seen = Set<Int32>(), output: [String] = []
        for name in names {
            for index in tokens[name] ?? [] where seen.insert(index).inserted {
                if let excluded = exclusions[index], excluded.contains(where: { ShieldDomain.host(host, isWithin: $0) }) { continue }
                output.append(selectors[Int(index)])
            }
        }
        return output
    }
}
