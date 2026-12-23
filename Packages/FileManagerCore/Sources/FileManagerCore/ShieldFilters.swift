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

    public var count: Int { blocked.count + popupBlocked.count + popupPatterns.count }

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
        if suffixes.contains(where: { blocked.contains($0) || popupBlocked.contains($0) }) { return true }
        let address = url.absoluteString
        let opener = PublicSuffixList.normalize(openerHost)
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

/// Converts Adblock Plus / uBlock Origin filter lists into WebKit content rules and shield data.
/// Unsupported syntax is counted and skipped; nothing from a list is ever executed as code.
public enum ShieldFilterCompiler {
    // Compiled WebKit lists must not be reused once what is compiled changes.
    public static let version = 6

    public struct Options: Sendable {
        /// Build WebKit JSON (skip when the compiled lists are already cached and only page data is needed).
        public var emitContentRules = true
        /// Keep class/id-only generic selectors out of WebKit (see `ShieldGenericIndex`).
        public var lazyGeneric = true
        /// Selectors combined into one `css-display-none` rule.
        public var selectorsPerRule = 48
        public var maximumLineBytes = 8_192
        public var maximumLines = 600_000
        public init() {}
    }

    /// Preprocessor tokens (`!#if …`) that are true here: WebKit, a uBlock-compatible scriptlet set,
    /// user stylesheets (WebKit hides elements natively). Everything else is false.
    static let environment: Set<String> = ["env_safari", "ext_ublock", "cap_user_stylesheet", "true"]

    public static func compile(_ sources: [ShieldFilterSource], options: Options = Options()) -> ShieldRuleSet {
        var state = State(options: options)
        for source in sources { state.collectBadfilters(source.text) }
        for source in sources { state.group = source.group; state.trusted = source.trusted; state.parse(source.text) }
        return state.finish()
    }

    // MARK: Network options

    struct NetworkOptions {
        var types: Set<String>?          // WebKit resource types; nil = every type except documents
        var party: String?               // "first-party" / "third-party"
        var scope = ShieldDomainScope()
        var matchCase = false
        var important = false
        var popup = false
        var documentException = false
        var genericHide = false
        var elementHide = false
        var specificHide = false
        /// What a blocked load is answered with, and whether the rule only says that (`$redirect-rule`).
        var redirect: String?
        var redirectOnly = false
    }

    static let typeNames: [String: [String]] = [
        "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"], "css": ["style-sheet"],
        "xmlhttprequest": ["fetch"], "xhr": ["fetch"], "subdocument": ["child-document"], "frame": ["child-document"],
        "media": ["media"], "font": ["font"], "ping": ["ping"], "beacon": ["ping"], "websocket": ["websocket"],
        "other": ["other"], "document": ["top-document"], "doc": ["top-document"], "object": ["media"]
    ]
    static let subresourceTypes = ["fetch", "font", "image", "media", "other", "ping", "script", "style-sheet", "svg-document", "websocket"]
    static let subresourceField = "\"resource-type\":" + jsonArray(subresourceTypes)
    static let allTypes: Set<String> = ["script", "image", "style-sheet", "fetch", "child-document", "media", "font", "ping", "websocket", "other"]
    static let ignoredOptions: Set<String> = ["reason"]
    static let skippedOptions: Set<String> = [
        "csp", "removeparam", "replace", "urltransform", "uritransform", "urlskip", "header", "permissions", "method",
        "rewrite", "cname", "ipaddress", "to", "denyallow", "empty", "mp4", "inline-script", "inline-font", "webrtc",
        "object-subrequest", "cookie", "network", "app", "jsonprune", "extension", "content", "sitekey",
        "requestheader", "responseheader", "hls", "jsinject", "urlblock", "elemhide-generic", "all-generic",
        // AdGuard/ABP exception modifiers that change behavior on matching pages; as plain exceptions they
        // would unblock every request to the page's host.
        "stealth", "genericblock", "specificblock"
    ]

    // MARK: Scriptlets

    /// Bundled scriptlets (see the shield's Scriptlets.js) and the aliases lists use for them.
    public static let scriptletAliases: [String: String] = [
        "set-constant": "set-constant", "set": "set-constant",
        "abort-on-property-read": "abort-on-property-read", "aopr": "abort-on-property-read",
        "abort-on-property-write": "abort-on-property-write", "aopw": "abort-on-property-write",
        "abort-current-script": "abort-current-script", "acs": "abort-current-script",
        "abort-current-inline-script": "abort-current-script", "acis": "abort-current-script",
        "abort-on-stack-trace": "abort-on-stack-trace", "aost": "abort-on-stack-trace",
        "prevent-addeventlistener": "prevent-addEventListener", "addeventlistener-defuser": "prevent-addEventListener", "aeld": "prevent-addEventListener",
        "prevent-settimeout": "prevent-setTimeout", "no-settimeout-if": "prevent-setTimeout", "nostif": "prevent-setTimeout", "settimeout-defuser": "prevent-setTimeout",
        "prevent-setinterval": "prevent-setInterval", "no-setinterval-if": "prevent-setInterval", "nosiif": "prevent-setInterval", "setinterval-defuser": "prevent-setInterval",
        "prevent-window-open": "prevent-window-open", "no-window-open-if": "prevent-window-open", "nowoif": "prevent-window-open", "window.open-defuser": "prevent-window-open",
        "nowebrtc": "nowebrtc",
        "remove-attr": "remove-attr", "ra": "remove-attr",
        "remove-class": "remove-class", "rc": "remove-class",
        "json-prune": "json-prune",
        "prevent-fetch": "prevent-fetch", "no-fetch-if": "prevent-fetch",
        "prevent-xhr": "prevent-xhr", "no-xhr-if": "prevent-xhr",
        "noeval": "noeval", "noeval-if": "noeval-if", "prevent-eval-if": "noeval-if",
        "nano-setinterval-booster": "nano-setInterval-booster", "nano-sib": "nano-setInterval-booster",
        "nano-settimeout-booster": "nano-setTimeout-booster", "nano-stb": "nano-setTimeout-booster",
        "remove-node-text": "remove-node-text", "rmnt": "remove-node-text",
        "set-local-storage-item": "set-local-storage-item", "set-session-storage-item": "set-session-storage-item",
        "cookie-remover": "remove-cookie", "remove-cookie": "remove-cookie",
        "disable-newtab-links": "disable-newtab-links",
        "set-cookie": "set-cookie", "trusted-set-cookie": "trusted-set-cookie",
        "trusted-set-local-storage-item": "trusted-set-local-storage-item",
        "href-sanitizer": "href-sanitizer", "urlskip": "href-sanitizer",
        "json-prune-fetch-response": "json-prune-fetch-response", "json-prune-xhr-response": "json-prune-xhr-response",
        "nobab": "defuse-detectors", "nofab": "defuse-detectors", "bab-defuser": "defuse-detectors", "fuckadblock.js-3.2.0": "defuse-detectors",
        "popads-dummy": "popads-dummy", "popads.net": "popads-dummy", "refresh-defuser": "refresh-defuser", "refresh-blocker": "refresh-defuser",
        // AdGuard names for the same behaviors (`#%#//scriptlet('…')`).
        "abort-current-script-if": "abort-current-script", "adjust-settimeout": "nano-setTimeout-booster",
        "adjust-setinterval": "nano-setInterval-booster", "prevent-eval": "noeval",
        "prevent-requestanimationframe": "prevent-requestAnimationFrame", "norafif": "prevent-requestAnimationFrame", "no-requestanimationframe-if": "prevent-requestAnimationFrame",
        "replace-node-text": "replace-node-text", "rpnt": "replace-node-text", "trusted-rpnt": "replace-node-text", "trusted-replace-node-text": "replace-node-text",
        "trusted-replace-argument": "replace-argument", "trusted-replace-outbound-text": "replace-outbound-text", "trusted-prevent-dom-bypass": "prevent-dom-bypass",
        "trusted-suppress-native-method": "suppress-native-method", "trusted-set": "set-value", "trusted-set-constant": "set-value",
        "trusted-rpfr": "replace-fetch-response", "trusted-replace-fetch-response": "replace-fetch-response", "trusted-replace-xhr-response": "replace-xhr-response",
        "trusted-prevent-fetch": "prevent-fetch", "trusted-prevent-xhr": "prevent-xhr",
        "json-edit": "json-edit", "trusted-json-edit": "json-edit", "json-edit-fetch-response": "json-edit-fetch-response", "trusted-json-edit-fetch-response": "json-edit-fetch-response",
        "json-edit-xhr-response": "json-edit-xhr-response", "trusted-json-edit-xhr-response": "json-edit-xhr-response",
        "jsonl-edit-xhr-response": "jsonl-edit-xhr-response", "trusted-jsonl-edit-xhr-response": "jsonl-edit-xhr-response",
        "jsonl-edit-fetch-response": "jsonl-edit-fetch-response", "trusted-jsonl-edit-fetch-response": "jsonl-edit-fetch-response",
        "edit-inbound-object": "edit-inbound-object", "trusted-edit-inbound-object": "edit-inbound-object", "edit-object-on-setter": "edit-object-on-setter",
        "xml-prune": "xml-prune", "m3u-prune": "m3u-prune", "prevent-innerhtml": "prevent-innerHTML", "prevent-canvas": "prevent-canvas",
        "set-attr": "set-attr", "trusted-set-attr": "set-attr", "spoof-css": "spoof-css", "set-cookie-reload": "set-cookie-reload", "trusted-set-cookie-reload": "set-cookie-reload",
        "trusted-set-session-storage-item": "set-session-value", "trusted-click-element": "click-element", "trusted-override-element-method": "override-element-method",
        "alert-buster": "alert-buster", "window-close-if": "window-close-if", "close-window": "window-close-if"
    ]

    /// Names that take free text into the page: only trusted lists and the person may use them.
    static func needsTrust(_ name: String) -> Bool {
        name == "rpnt" || name == "replace-node-text" || name.hasPrefix("trusted-") && !["trusted-set-cookie", "trusted-set-local-storage-item"].contains(name)
    }

    /// Splits `name, arg, "quoted, arg"` with `\,` escapes, as uBlock Origin does (AdGuard quotes every part).
    public static func scriptletCall(_ body: Substring, trusted: Bool = true) -> ShieldScriptletCall? {
        guard body.utf8.count <= 4_096 else { return nil }
        var parts: [String] = [], current = "", quote: Character?, escaped = false, atStart = true
        for character in body {
            if escaped { current.append(character); escaped = false; atStart = false; continue }
            if character == "\\" { escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            if atStart, character == " " { continue }
            if atStart, character == "\"" || character == "'" || character == "`" { quote = character; atStart = false; continue }
            if character == "," { parts.append(current.trimmingCharacters(in: .whitespaces)); current = ""; atStart = true; continue }
            current.append(character); atStart = false
        }
        guard quote == nil, !escaped else { return nil }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        var name = parts.removeFirst().lowercased()
        if name.hasSuffix(".js") { name.removeLast(3) }
        if name.hasPrefix("ubo-") { name.removeFirst(4) }
        guard let canonical = scriptletAliases[name], trusted || !needsTrust(name), parts.count <= 12, parts.allSatisfy({ $0.utf8.count <= 2_048 }) else { return nil }
        while parts.last == "" { parts.removeLast() }
        // Other lists choose the answer of a stopped request from a few harmless ones.
        if !trusted, canonical == "prevent-fetch" || canonical == "prevent-xhr", parts.count > 1,
           !["emptyObj", "emptyArr", "emptyStr", "true", "false"].contains(parts[1]), !parts[1].hasPrefix("length:"), !parts[1].hasPrefix("war:") { parts.removeSubrange(1...) }
        return ShieldScriptletCall(name: canonical, arguments: parts)
    }

    // MARK: Cosmetic selectors

    static let pseudoClasses: Set<String> = [
        "not", "is", "where", "has", "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type", "first-child", "last-child",
        "only-child", "first-of-type", "last-of-type", "only-of-type", "empty", "root", "link", "any-link", "visited", "checked",
        "disabled", "enabled", "required", "optional", "read-only", "read-write", "placeholder-shown", "default", "indeterminate",
        "target", "lang", "dir", "focus", "focus-within", "focus-visible", "hover", "active", "scope", "defined", "valid", "invalid",
        "in-range", "out-of-range", "before", "after", "first-line", "first-letter", "marker", "placeholder", "selection", "backdrop"
    ]
    static let proceduralOperators: Set<String> = [
        "has-text", "upward", "remove", "min-text-length", "matches-css", "matches-css-before", "matches-css-after", "matches-attr", "matches-path", "matches-media",
        "others", "xpath", "watch-attr", "style", "remove-attr", "remove-class"
    ]
    static let proceduralAliases: [String: String] = ["-abp-contains": "has-text", "contains": "has-text"]

    enum SelectorKind { case css, procedural, unsupported }

    /// Classifies a selector: plain CSS WebKit can hide natively, a supported procedural filter, or neither.
    /// Conservative: every pseudo-class must be known, brackets, parentheses and quotes must balance,
    /// and only characters valid in CSS selectors may appear outside strings.
    /// Plain CSS that WebKit can hide natively (used for selectors the person picks).
    public static func isPlainSelector(_ selector: String) -> Bool {
        classify(Substring(selector)).0 == .css && classify(Substring(selector)).1 == selector
    }

    static func classify(_ selector: Substring) -> (SelectorKind, String) {
        var text = String(selector)
        if text.utf8.contains(58), text.utf8.contains(45) || text.contains(":contains(") {
            if text.contains(":-abp-has(") { text = text.replacingOccurrences(of: ":-abp-has(", with: ":has(") }
            for (alias, name) in proceduralAliases where text.contains(":" + alias + "(") {
                text = text.replacingOccurrences(of: ":" + alias + "(", with: ":" + name + "(")
            }
        }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 2_048, ![UInt8(ascii: ">"), UInt8(ascii: "+"), UInt8(ascii: "~"), UInt8(ascii: ","), UInt8(ascii: " ")].contains(bytes[0]) else {
            return (.unsupported, text)
        }
        var index = 0
        var procedural = false
        var stack: [Bool] = [] // open parentheses; procedural arguments are skipped whole
        var hasDepth: [Int] = [] // stack depths of open `:has(` (WebKit rejects nesting them)
        func isIdentifierStart(_ byte: UInt8) -> Bool {
            (byte | 0x20 >= 97 && byte | 0x20 <= 122) || byte == 95 || byte == 45 || byte >= 0x80 || byte == 92
        }
        func isIdentifier(_ byte: UInt8) -> Bool { isIdentifierStart(byte) || (byte >= 48 && byte <= 57) }
        while index < bytes.count {
            let byte = bytes[index]
            if byte < 0x20 || byte == 0x7F { return (.unsupported, text) }
            switch byte {
            case UInt8(ascii: "\\"):
                guard index + 1 < bytes.count, bytes[index + 1] >= 0x20 else { return (.unsupported, text) }
                index += 2; continue
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard let end = closingQuote(bytes, from: index) else { return (.unsupported, text) }
                index = end + 1; continue
            case UInt8(ascii: "["):
                guard let end = attributeEnd(bytes, from: index) else { return (.unsupported, text) }
                index = end + 1; continue
            case UInt8(ascii: "("):
                stack.append(false)
            case UInt8(ascii: ")"):
                guard stack.popLast() != nil else { return (.unsupported, text) }
                if hasDepth.last == stack.count { hasDepth.removeLast() }
            case UInt8(ascii: "."), UInt8(ascii: "#"):
                guard index + 1 < bytes.count, isIdentifierStart(bytes[index + 1]) else { return (.unsupported, text) }
                if bytes[index + 1] == 45, index + 2 < bytes.count, bytes[index + 2] >= 48, bytes[index + 2] <= 57 { return (.unsupported, text) }
            case UInt8(ascii: ":"):
                var cursor = index + 1
                if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ":") { cursor += 1 }
                let start = cursor
                while cursor < bytes.count, (bytes[cursor] | 0x20 >= 97 && bytes[cursor] | 0x20 <= 122) || bytes[cursor] == 45 { cursor += 1 }
                let name = String(decoding: bytes[start..<cursor], as: UTF8.self).lowercased()
                if proceduralOperators.contains(name) {
                    // Arguments are free text (or a regular expression): skip to the matching parenthesis.
                    guard !stack.contains(false), cursor < bytes.count, bytes[cursor] == UInt8(ascii: "("),
                          let end = closingParenthesis(bytes, from: cursor) else { return (.unsupported, text) }
                    procedural = true
                    index = end + 1; continue
                }
                guard pseudoClasses.contains(name) else { return (.unsupported, text) }
                if name == "has" {
                    guard hasDepth.isEmpty else { return (.unsupported, text) }
                    hasDepth.append(stack.count)
                }
                index = cursor; continue
            case UInt8(ascii: "*"), UInt8(ascii: ">"), UInt8(ascii: "+"), UInt8(ascii: "~"), UInt8(ascii: ","), UInt8(ascii: " "), UInt8(ascii: "|"):
                break
            default:
                guard isIdentifier(byte) else { return (.unsupported, text) }
            }
            index += 1
        }
        guard stack.isEmpty else { return (.unsupported, text) }
        return (procedural ? .procedural : .css, text)
    }

    private static func closingQuote(_ bytes: [UInt8], from start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "\\") { index += 2; continue }
            if bytes[index] == bytes[start] { return index }
            if bytes[index] < 0x20 { return nil }
            index += 1
        }
        return nil
    }

    /// End of an attribute selector `[name op "value" i]`; unquoted values must be identifiers.
    private static func attributeEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "]"): return index > start + 1 ? index : nil
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard let end = closingQuote(bytes, from: index) else { return nil }
                index = end + 1; continue
            case UInt8(ascii: "\\"): index += 2; continue
            default:
                let allowed = (byte | 0x20 >= 97 && byte | 0x20 <= 122) || (byte >= 48 && byte <= 57) || byte >= 0x80
                    || "-_=~|^$* ".utf8.contains(byte)
                guard allowed else { return nil }
            }
            index += 1
        }
        return nil
    }

    private static func closingParenthesis(_ bytes: [UInt8], from start: Int) -> Int? {
        var depth = 0, index = start
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2; continue
            case UInt8(ascii: "("): depth += 1
            case UInt8(ascii: ")"): depth -= 1; if depth == 0 { return index }
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                // Quotes inside regular-expression arguments need not pair; only skip a closed string.
                if let end = closingQuote(bytes, from: index) { index = end + 1; continue }
            default:
                if bytes[index] < 0x20 { return nil }
            }
            index += 1
        }
        return nil
    }

    /// `selector:style(declarations)` on plain CSS, as one style rule; nil for anything else. Declarations never
    /// load an address or leave their rule.
    static func styleRule(_ text: String) -> ShieldStyleRule? {
        guard text.hasSuffix(")"), let start = text.range(of: ":style(") else { return nil }
        let selector = String(text[..<start.lowerBound]), declarations = String(text[start.upperBound...].dropLast()).trimmingCharacters(in: .whitespaces)
        guard !declarations.isEmpty, declarations.utf8.count <= 1_024, declarations.contains(":"), !declarations.contains(where: { "{}@\\<".contains($0) }),
              declarations.range(of: "url(", options: .caseInsensitive) == nil, declarations.range(of: "expression", options: .caseInsensitive) == nil,
              isPlainSelector(selector) else { return nil }
        return ShieldStyleRule(selector: selector, declarations: declarations)
    }

    /// A site's own file named like an ad exists to be blocked: letting it load answers the question it asks,
    /// and whatever it loads from ad servers is still blocked. (WebKit's patterns have no alternatives.)
    static let baitExceptions: [String] = ["ads", "ad", "advert", "adverts", "advertisement", "advertisements", "advertising", "adframe", "adsense", "show_ads", "dfp", "banner", "banners",
                                           "sponsor", "sponsors", "prebid-ads", "ads-prebid", "pub", "ads-min", "ad-loader"].map { name in
        "{\"trigger\":{\"url-filter\":" + json("^https?://[^?]*/" + name + "(\\.min)?\\.js") + ",\"load-type\":[\"first-party\"],\"resource-type\":[\"fetch\",\"script\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}"
    }

    // MARK: Helpers

    /// A JSON string literal (byte-level: filters and selectors are mostly ASCII with backslashes).
    static func json(_ value: String) -> String {
        var output: [UInt8] = [34]
        output.reserveCapacity(value.utf8.count + 16)
        let hex = Array("0123456789abcdef".utf8)
        for byte in value.utf8 {
            switch byte {
            case 34: output += [92, 34]
            case 92: output += [92, 92]
            case 10: output += [92, 110]
            case 13: output += [92, 114]
            case 9: output += [92, 116]
            case 0..<0x20: output += [92, 117, 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]]
            default: output.append(byte)
            }
        }
        output.append(34)
        return String(decoding: output, as: UTF8.self)
    }

    static func jsonArray(_ values: [String]) -> String { "[" + values.map(json).joined(separator: ",") + "]" }

    /// Splits `a.com,~b.com` (or `a.com|~b.com`) into a scope; nil when every included domain is unusable
    /// (for example `google.*` entities, which WebKit cannot express).
    /// `entities` keeps names like `google.*`, for rules that run in the page.
    static func scope(_ text: Substring, separator: Character, entities: Bool = false) -> ShieldDomainScope? {
        var include: [String] = [], exclude: [String] = []
        var droppedInclude = false
        let divider = separator.asciiValue ?? 44
        for raw in text.utf8.split(separator: divider) {
            var item = State.trimmed(raw)
            if item.utf8.contains(where: { $0 >= 65 && $0 <= 90 }) { item = item.lowercased()[...] }
            let negated = item.utf8.first == 126
            if negated { item = item.dropFirst() }
            // `site>>` also means the frames under it: the page itself is what the browser can tell.
            if item.hasSuffix(">>") { item = item.dropLast(2) }
            let name = entities && item.hasSuffix(".*") ? item.dropLast(2) : item
            guard ShieldDomain.isValidName(name) else { if !negated { droppedInclude = true }; continue }
            if negated { exclude.append(String(item)) } else { include.append(String(item)) }
        }
        if droppedInclude && include.isEmpty { return nil }
        return ShieldDomainScope(include: include, exclude: exclude)
    }

    // MARK: State

    struct State {
        let options: Options
        var group = ShieldListGroup.ads
        var trusted = true
        var result = ShieldRuleSet()
        var badfilters = Set<String>()
        var emittedBlock = Set<String>(), emittedException = Set<String>(), emittedImportant = Set<String>()
        // Cosmetic collection, emitted at the end once every exception is known.
        var genericSelectors: [String] = []
        var genericSelectorSet = Set<String>()
        var genericExcluded: [String: Set<String>] = [:]      // selector → domains where it must not apply
        var specific: [String: (ShieldDomainScope, [String])] = [:] // domain-set key → selectors
        var specificOrder: [String] = []
        var specificExceptions: [String: Set<String>] = [:]   // selector → domains that disable it
        var genericHideDomains = Set<String>(), elementHideDomains = Set<String>(), specificHideDomains = Set<String>()
        var exemptSites = Set<String>()

        init(options: Options) { self.options = options }

        mutating func collectBadfilters(_ text: String) {
            let needle = Array("badfilter".utf8)
            var lines: [Substring] = []
            var text = text
            text.withUTF8 { buffer in
                guard buffer.count >= needle.count else { return }
                var index = 0
                while index <= buffer.count - needle.count {
                    guard buffer[index] == needle[0], needle.indices.allSatisfy({ buffer[index + $0] == needle[$0] }) else { index += 1; continue }
                    var start = index, end = index + needle.count
                    while start > 0, buffer[start - 1] != 10 { start -= 1 }
                    while end < buffer.count, buffer[end] != 10 { end += 1 }
                    lines.append(Substring(String(decoding: UnsafeBufferPointer(rebasing: buffer[start..<end]), as: UTF8.self)))
                    index = end
                }
            }
            for raw in lines {
                let line = State.trimmed(raw.utf8)
                guard line.utf8.first != 33, let dollar = line.utf8.lastIndex(of: 36) else { continue }
                let options = line[line.utf8.index(after: dollar)...].split(separator: ",").filter { $0 != "badfilter" }
                badfilters.insert(String(line[..<dollar]) + (options.isEmpty ? "" : "$" + options.joined(separator: ",")))
            }
        }

        /// The line without surrounding ASCII whitespace and control characters (byte-level, no Foundation).
        static func trimmed(_ bytes: Substring.UTF8View) -> Substring {
            var start = bytes.startIndex, end = bytes.endIndex
            while start < end, bytes[start] <= 0x20 { start = bytes.index(after: start) }
            while end > start, bytes[bytes.index(before: end)] <= 0x20 { end = bytes.index(before: end) }
            return Substring(bytes[start..<end])
        }

        mutating func parse(_ text: String) {
            var conditions: [Bool] = []
            var lines = 0
            var skipping = 0 // conditions currently false
            for raw in text[...].utf8.split(separator: 10) {
                lines += 1
                guard lines <= options.maximumLines else { break }
                guard raw.count <= options.maximumLineBytes else { continue }
                let line = Self.trimmed(raw)
                guard let first = line.utf8.first else { continue }
                if first == UInt8(ascii: "!") {
                    if line.hasPrefix("!#if ") { let value = Self.evaluate(line.dropFirst(5)); conditions.append(value); if !value { skipping += 1 } }
                    else if line.hasPrefix("!#else"), let last = conditions.popLast() { if !last { skipping -= 1 } else { skipping += 1 }; conditions.append(!last) }
                    else if line.hasPrefix("!#endif"), let last = conditions.popLast() { if !last { skipping -= 1 } }
                    continue
                }
                guard skipping == 0, first != UInt8(ascii: "[") else { continue }
                result.statistics.lines += 1
                if !parseCosmetic(line) { parseNetwork(line) }
            }
        }

        /// Evaluates a preprocessor condition: tokens, `!`, `&&`, `||` and parentheses.
        static func evaluate(_ expression: Substring) -> Bool {
            var tokens: [String] = []
            var current = ""
            for character in expression {
                if "()!".contains(character) { if !current.isEmpty { tokens.append(current); current = "" }; tokens.append(String(character)) }
                else if character == "&" || character == "|" {
                    if !current.isEmpty, !"&|".contains(current.last!) { tokens.append(current); current = "" }
                    current.append(character)
                    if current == "&&" || current == "||" { tokens.append(current); current = "" }
                } else if character == " " { if !current.isEmpty { tokens.append(current); current = "" } }
                else { current.append(character) }
            }
            if !current.isEmpty { tokens.append(current) }
            var position = 0
            func primary(_ depth: Int) -> Bool {
                guard position < tokens.count, depth < 16 else { return false }
                let token = tokens[position]; position += 1
                if token == "!" { return !primary(depth + 1) }
                if token == "(" {
                    let value = disjunction(depth + 1)
                    if position < tokens.count, tokens[position] == ")" { position += 1 }
                    return value
                }
                return environment.contains(token)
            }
            func conjunction(_ depth: Int) -> Bool {
                var value = primary(depth)
                while position < tokens.count, tokens[position] == "&&" { position += 1; value = primary(depth) && value }
                return value
            }
            func disjunction(_ depth: Int) -> Bool {
                var value = conjunction(depth)
                while position < tokens.count, tokens[position] == "||" { position += 1; value = conjunction(depth) || value }
                return value
            }
            return disjunction(0)
        }

        // MARK: Cosmetic and scriptlet lines

        /// Handles `domains##selector`, `#@#`, `##+js(…)` and other cosmetic forms; false when the line is a network filter.
        static let separators = ["#@#", "##", "#?#", "#@?#", "#$#", "#@$#", "#%#", "#@%#", "#$?#"]

        mutating func parseCosmetic(_ line: Substring) -> Bool {
            guard let hash = line.utf8.firstIndex(of: 35) else { return false }
            let domains = line[..<hash]
            let marker = line[hash...]
            guard marker.utf8.count >= 2, let separator = Self.separators.first(where: { marker.utf8.starts(with: $0.utf8) }) else { return false }
            // `/`, `$`, `|` or `^` before the marker means a network filter with a `#` in its pattern.
            if domains.utf8.contains(where: { $0 == 47 || $0 == 36 || $0 == 124 || $0 == 94 }) { return false }
            let body = marker.dropFirst(separator.count)
            guard let scope = domains.isEmpty ? ShieldDomainScope() : scope(domains, separator: ",", entities: true) else {
                result.statistics.unsupported += 1; return true
            }
            let exception = separator.utf8.contains(64)
            switch separator {
            case "##", "#@#", "#?#", "#@?#":
                if body.utf8.starts(with: "+js(".utf8) {
                    guard body.utf8.last == 41 else { result.statistics.unsupported += 1; return true }
                    let inner = body.dropFirst(4).dropLast()
                    if exception { addScriptletException(scope, inner) } else { addScriptlet(scope, inner) }
                    return true
                }
                if body.utf8.first == 94 || body.utf8.first == 43 { result.statistics.unsupported += 1; return true }
                addCosmetic(scope, body, exception: exception)
            case "#%#" where Self.isAdGuardScriptlet(body), "#@%#" where Self.isAdGuardScriptlet(body):
                // AdGuard's scriptlet syntax names a bundled behavior, like `+js()`; anything else after `#%#` is code.
                let inner = body.dropFirst(12).dropLast()
                if exception { addScriptletException(scope, inner) } else { addScriptlet(scope, inner) }
            default:
                // AdGuard CSS and JavaScript injection: never run list-supplied code.
                result.statistics.unsupported += 1
            }
            return true
        }

        static func isAdGuardScriptlet(_ body: Substring) -> Bool { body.utf8.starts(with: "//scriptlet(".utf8) && body.utf8.last == 41 }

        mutating func addScriptlet(_ scope: ShieldDomainScope, _ body: Substring) {
            guard let call = ShieldFilterCompiler.scriptletCall(body, trusted: trusted) else { result.statistics.unsupported += 1; return }
            result.pageRules.add(scope, .scriptlet(call))
            result.statistics.scriptlets += 1
        }

        mutating func addScriptletException(_ scope: ShieldDomainScope, _ body: Substring) {
            let key: String
            if body.trimmingCharacters(in: .whitespaces).isEmpty { key = "" }
            else if let call = ShieldFilterCompiler.scriptletCall(body) { key = ShieldPageRuleIndex.key(call) }
            else { return }
            for domain in scope.include.isEmpty ? ["*"] : scope.include { result.pageRules.scriptletExceptions[domain, default: []].insert(key) }
        }

        mutating func addCosmetic(_ scope: ShieldDomainScope, _ body: Substring, exception: Bool) {
            let (kind, selector) = ShieldFilterCompiler.classify(body)
            switch kind {
            case .unsupported:
                result.statistics.unsupported += 1
            case .procedural:
                if exception {
                    for domain in scope.include.isEmpty ? ["*"] : scope.include { result.pageRules.proceduralExceptions[domain, default: []].insert(selector) }
                } else if scope.isGeneric {
                    // Generic procedural filters would run on every page; skip them.
                    result.statistics.unsupported += 1
                } else {
                    result.pageRules.add(scope, ShieldFilterCompiler.styleRule(selector).map { .style($0) } ?? .procedural(selector))
                    result.statistics.procedural += 1
                }
            case .css:
                // `#?#` with plain CSS (often `:-abp-has`, now `:has`) is hidden natively like `##`.
                if exception {
                    if scope.isGeneric { genericExcluded[selector, default: []].insert("") }
                    for domain in scope.include {
                        // Hiding on `site.*` is looked up by page, where these exceptions belong too.
                        result.pageRules.proceduralExceptions[domain, default: []].insert(selector)
                        guard domain.utf8.last != 42 else { continue }
                        genericExcluded[selector, default: []].insert(domain)
                        specificExceptions[selector, default: []].insert(domain)
                    }
                    return
                }
                result.statistics.cosmeticSelectors += 1
                if scope.isGeneric {
                    if genericSelectorSet.insert(selector).inserted { genericSelectors.append(selector) }
                    let excluded = scope.exclude.filter { $0.utf8.last != 42 }
                    if !excluded.isEmpty { genericExcluded[selector, default: []].formUnion(excluded) }
                } else {
                    if scope.include.contains(where: { $0.utf8.last == 42 }) {
                        result.pageRules.add(ShieldDomainScope(include: scope.include.filter { $0.utf8.last == 42 }, exclude: scope.exclude), .hide(selector))
                    }
                    guard let scope = scope.withoutEntities else { return }
                    // WebKit cannot combine if-domain with unless-domain: skip when an exclusion narrows an inclusion.
                    if scope.exclude.contains(where: { excluded in scope.include.contains { ShieldDomain.host(excluded, isWithin: $0) } }) {
                        result.statistics.unsupported += 1; return
                    }
                    let plain = ShieldDomainScope(include: scope.include)
                    let key = plain.include.joined(separator: ",")
                    if specific[key] == nil { specific[key] = (plain, []); specificOrder.append(key) }
                    specific[key]!.1.append(selector)
                }
            }
        }

        // MARK: Network lines

        mutating func parseNetwork(_ line: Substring) {
            if badfilters.contains(String(line)) { result.statistics.badfiltered += 1; return }
            var exception = false
            var body = line
            if body.utf8.starts(with: "@@".utf8) { exception = true; body = body.dropFirst(2) }
            var optionText: Substring?
            if let dollar = body.utf8.lastIndex(of: 36) {
                let candidate = body[body.utf8.index(after: dollar)...]
                // Option values may contain spaces (`$csp=…`); URL patterns never do.
                if let first = candidate.utf8.first, (first | 0x20 >= 97 && first | 0x20 <= 122) || (first >= 48 && first <= 57) || first == 126 || first == 95 || first == 45 {
                    optionText = candidate; body = body[..<dollar]
                }
            }
            var settings = NetworkOptions()
            if let optionText {
                guard let parsed = Self.options(optionText, into: &settings) else { result.statistics.unsupported += 1; return }
                if parsed == false { return } // badfilter definition itself
            }
            // uBlock lists hostnames on their own lines: treat them as `||host^`.
            if !exception, optionText == nil, body.utf8.contains(46), body.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 }),
               ShieldDomain.isValidName(body) {
                body = "||" + body + "^"
            }
            if exception { addException(body, settings) } else { addBlock(body, settings) }
        }

        /// Parses `$options`; nil when a rule uses an option WebKit cannot honor, false for `$badfilter`.
        static func options(_ text: Substring, into settings: inout NetworkOptions) -> Bool? {
            var included = Set<String>(), excluded = Set<String>()
            var sawPopup = false
            for slice in text.utf8.split(separator: 44) {
                let raw = Substring(slice)
                var name = raw
                var value: Substring?
                if let equals = raw.utf8.firstIndex(of: 61) { value = raw[raw.utf8.index(after: equals)...]; name = raw[..<equals] }
                let negated = name.utf8.first == 126
                if negated { name = name.dropFirst() }
                let key = name.utf8.contains(where: { $0 >= 65 && $0 <= 90 }) ? name.lowercased() : String(name)
                switch key {
                case "badfilter": return false
                case "third-party", "3p", "strict3p": settings.party = negated ? "first-party" : "third-party"
                case "first-party", "1p", "strict1p": settings.party = negated ? "third-party" : "first-party"
                case "domain", "from":
                    guard let value, let scope = scope(value, separator: "|", entities: true) else { return nil }
                    settings.scope = scope
                case "redirect", "redirect-rule", "rewrite":
                    settings.redirect = value.map { String($0.split(separator: ":").first ?? "") }
                    if key == "redirect-rule" { settings.redirectOnly = true }
                case "match-case": settings.matchCase = true
                case "important": settings.important = true
                case "popup", "popunder": sawPopup = true
                case "all": included.formUnion(allTypes); included.insert("top-document"); sawPopup = true
                case "generichide", "ghide": settings.genericHide = true
                case "elemhide", "ehide": settings.elementHide = true
                case "specifichide", "shide": settings.specificHide = true
                default:
                    if ignoredOptions.contains(key) { continue }
                    if skippedOptions.contains(key) { return nil }
                    guard let types = typeNames[key] else { return nil }
                    if negated { excluded.formUnion(types) } else { included.formUnion(types) }
                }
            }
            settings.popup = sawPopup
            if !included.isEmpty { settings.types = included.subtracting(excluded) }
            else if !excluded.isEmpty { settings.types = allTypes.subtracting(excluded) }
            if settings.types?.isEmpty == true, !sawPopup { return nil }
            if let types = settings.types, types.contains("top-document"), !settings.genericHide, !settings.elementHide { settings.documentException = true }
            return true
        }

        /// Trigger JSON for each filter. Typeless block rules cover every subresource plus child-frame
        /// documents; only a bare `||host^` also blocks top-level pages (uBlock Origin's strict blocking).
        func triggers(_ settings: NetworkOptions, filters: [String], plainHost: Bool, exception: Bool) -> [String] {
            var variants: [[String]] = []
            if let types = settings.types {
                var resource = Set<String>(), contexts = Set<String>()
                for type in types {
                    switch type {
                    case "top-document": resource.insert("document"); contexts.insert("top-frame")
                    case "child-document": resource.insert("document"); contexts.insert("child-frame")
                    default: resource.insert(type)
                    }
                }
                if resource.contains("document"), contexts.count == 1, resource.count > 1 {
                    // A load context applies to the whole trigger: keep documents in their own rule.
                    variants.append(["\"resource-type\":" + ShieldFilterCompiler.jsonArray(resource.subtracting(["document"]).sorted())])
                    variants.append(["\"resource-type\":[\"document\"]", "\"load-context\":" + ShieldFilterCompiler.jsonArray(contexts.sorted())])
                } else if resource == ["document"], contexts.count == 1 {
                    variants.append(["\"resource-type\":[\"document\"]", "\"load-context\":" + ShieldFilterCompiler.jsonArray(contexts.sorted())])
                } else {
                    variants.append(["\"resource-type\":" + ShieldFilterCompiler.jsonArray(resource.sorted())])
                }
            } else if plainHost || exception {
                variants.append([])
            } else {
                variants.append([ShieldFilterCompiler.subresourceField])
                variants.append(["\"resource-type\":[\"document\"]", "\"load-context\":[\"child-frame\"]"])
            }
            var shared: [String] = []
            if let party = settings.party { shared.append("\"load-type\":[\"" + party + "\"]") }
            if !settings.scope.include.isEmpty { shared.append("\"if-domain\":" + ShieldFilterCompiler.jsonArray(settings.scope.include.map { "*" + $0 })) }
            else if !settings.scope.exclude.isEmpty { shared.append("\"unless-domain\":" + ShieldFilterCompiler.jsonArray(settings.scope.exclude.map { "*" + $0 })) }
            if settings.matchCase { shared.append("\"url-filter-is-case-sensitive\":true") }
            var output: [String] = []
            for filter in filters {
                for variant in variants {
                    let fields = variant + shared
                    output.append("{\"trigger\":{\"url-filter\":" + ShieldFilterCompiler.json(filter) + (fields.isEmpty ? "" : "," + fields.joined(separator: ",")) + "}")
                }
            }
            return output
        }

        mutating func pattern(_ body: Substring, matchCase: Bool) -> (ABPPattern?, [String])? {
            if body.isEmpty || body == "*" { return (nil, [".*"]) }
            if body.utf8.first == 47, body.utf8.last == 47, body.utf8.count > 2 {
                guard let filters = WebKitRegex.convert(String(body.dropFirst().dropLast())) else { return nil }
                return (nil, filters)
            }
            guard let pattern = ABPPattern(body, matchCase: matchCase) else { return nil }
            // Page data needs only the parsed pattern; WebKit filters are built when rules are emitted.
            guard options.emitContentRules else { return (pattern, []) }
            guard let filters = pattern.webKitFilters() else { return nil }
            return (pattern, filters)
        }

        mutating func addBlock(_ body: Substring, _ settings: NetworkOptions) {
            if let resource = settings.redirect, resource != "none", resource != "empty" { addRedirect(body, settings, resource: resource) }
            if settings.redirectOnly { return }
            guard let named = settings.scope.withoutEntities else { result.statistics.unsupported += 1; return }
            var settings = settings
            settings.scope = named
            guard let (pattern, filters) = pattern(body, matchCase: settings.matchCase) else { result.statistics.unsupported += 1; return }
            let restricted = !settings.scope.include.isEmpty || settings.types != nil || settings.party != nil
            if pattern?.isBroad ?? (filters == [".*"]), !restricted { result.statistics.unsupported += 1; return }
            if settings.popup {
                if let pattern {
                    if let host = pattern.plainHost, settings.scope.isGeneric { result.hosts.popupBlocked.insert(host) }
                    else { result.hosts.popupPatterns.append((pattern, settings.scope)) }
                    result.statistics.hosts += 1
                }
                if settings.types == nil { return }
            }
            if let host = pattern?.plainHost, settings.scope.isGeneric, settings.party != "first-party",
               settings.types == nil || settings.types?.contains("top-document") == true {
                result.hosts.blocked.insert(host)
                result.statistics.hosts += 1
            }
            result.statistics.networkRules += 1
            guard options.emitContentRules else { return }
            for trigger in triggers(settings, filters: filters, plainHost: pattern?.plainHost != nil, exception: false) {
                let rule = trigger + ",\"action\":{\"type\":\"block\"}}"
                if settings.important {
                    if emittedImportant.insert(rule).inserted { result.importantGroups[group, default: []].append(rule) }
                } else if emittedBlock.insert(rule).inserted { result.blockGroups[group, default: []].append(rule) }
            }
        }

        /// What pages are told when this address is blocked. Rules without a pattern of their own say nothing.
        mutating func addRedirect(_ body: Substring, _ settings: NetworkOptions, resource: String) {
            guard let filters = body.utf8.first == 47 && body.utf8.last == 47 ? WebKitRegex.convert(String(body.dropFirst().dropLast())) : ABPPattern(body)?.webKitFilters() else { return }
            var kinds = ""
            for (type, code) in [("script", "s"), ("image", "i"), ("fetch", "x"), ("style-sheet", "c")] where settings.types?.contains(type) == true { kinds += code }
            guard settings.types == nil || !kinds.isEmpty else { return }
            for filter in filters { result.pageRules.add(settings.scope, .redirect(ShieldRedirect(pattern: filter, resource: resource, kinds: kinds))) }
            result.statistics.redirects += 1
        }

        mutating func addException(_ body: Substring, _ original: NetworkOptions) {
            var settings = original
            guard settings.redirect == nil, let named = settings.scope.withoutEntities else { result.statistics.unsupported += 1; return }
            settings.scope = named
            let host = ABPPattern(body)?.plainHost
            if settings.genericHide || settings.elementHide || settings.specificHide {
                guard let host else { result.statistics.unsupported += 1; return }
                if settings.genericHide { genericHideDomains.insert(host) }
                if settings.elementHide { elementHideDomains.insert(host) }
                if settings.specificHide { specificHideDomains.insert(host) }
                return
            }
            if settings.popup {
                // Pop-up exceptions only ever allow windows; they must not unblock other loads.
                if let host { result.hosts.popupAllowed.insert(host) }
                if settings.types == nil { return }
            }
            // Only an exception for the host everywhere makes it safe for the pop-up and redirect guards.
            if let host, settings.scope.isGeneric, settings.party == nil, settings.types == nil || settings.documentException {
                result.hosts.allowed.insert(host)
            }
            if settings.documentException, let host, settings.scope.isGeneric {
                // The whole site is exempt: cancel every rule, cosmetic ones included, on its pages.
                if exemptSites.insert(host).inserted {
                    result.siteExceptions.append("{\"trigger\":{\"url-filter\":\".*\",\"if-domain\":[\"*" + host + "\"]},\"action\":{\"type\":\"ignore-previous-rules\"}}")
                }
                return
            }
            guard let (pattern, filters) = pattern(body, matchCase: settings.matchCase) else { result.statistics.unsupported += 1; return }
            result.statistics.exceptionRules += 1
            guard options.emitContentRules else { return }
            for trigger in triggers(settings, filters: filters, plainHost: pattern?.plainHost != nil, exception: true) {
                let rule = trigger + ",\"action\":{\"type\":\"ignore-previous-rules\"}}"
                if emittedException.insert(rule).inserted { result.exceptionRules.append(rule) }
            }
        }

        // MARK: Finish

        mutating func finish() -> ShieldRuleSet {
            result.hosts.blocked.subtract(result.hosts.allowed)
            // A site exempt as a whole (`@@||site^$document`) gets nothing from the lists: WebKit rules are
            // cancelled by `siteExceptions`, and the page-side work is switched off here.
            for site in exemptSites {
                result.pageRules.scriptletExceptions[site, default: []].insert("")
                result.pageRules.proceduralExceptions[site, default: []].insert("")
                genericHideDomains.insert(site)
            }
            emitCosmetics()
            result.statistics.contentRules = result.blockRules.count + result.exceptionRules.count + result.importantRules.count
                + result.siteExceptions.count + result.cosmeticGroups.reduce(0) { $0 + ($1.selectors.count + options.selectorsPerRule - 1) / max(1, options.selectorsPerRule) }
            return result
        }

        mutating func emitCosmetics() {
            let hidden = genericHideDomains.union(elementHideDomains)
            // Most generic selectors share one group; those with their own exclusions are grouped by them.
            var plain: [String] = []
            var groups: [String: (Set<String>, [String])] = [:], order: [String] = []
            result.genericIndex.hideDomains = hidden
            for selector in genericSelectors {
                let excluded = genericExcluded[selector] ?? []
                if excluded.contains("") { continue } // disabled everywhere
                if options.lazyGeneric, result.genericIndex.add(selector, excluded: excluded) { continue }
                guard !excluded.isEmpty else { plain.append(selector); continue }
                let key = excluded.sorted().joined(separator: ",")
                if groups[key] == nil { groups[key] = (excluded, []); order.append(key) }
                groups[key]!.1.append(selector)
            }
            let hiddenList = hidden.sorted()
            if !plain.isEmpty { result.cosmeticGroups.append(ShieldCosmeticGroup(ifDomains: [], unlessDomains: hiddenList, selectors: plain)) }
            for key in order {
                let (domains, selectors) = groups[key]!
                // Merge two sorted lists rather than sorting the union again for every group.
                let extra = domains.subtracting(hidden).sorted()
                var merged: [String] = [], left = 0, right = 0
                merged.reserveCapacity(hiddenList.count + extra.count)
                while left < hiddenList.count || right < extra.count {
                    if right == extra.count || (left < hiddenList.count && hiddenList[left] < extra[right]) { merged.append(hiddenList[left]); left += 1 }
                    else { merged.append(extra[right]); right += 1 }
                }
                result.cosmeticGroups.append(ShieldCosmeticGroup(ifDomains: [], unlessDomains: merged, selectors: selectors))
            }
            let blockedSpecific = elementHideDomains.union(specificHideDomains)
            // A domain is disabled when it or a parent is in a set: suffix lookups, not scans of the set.
            func within(_ domain: String, _ set: Set<String>) -> Bool {
                !set.isEmpty && ShieldDomain.suffixes(of: domain).contains(where: set.contains)
            }
            for key in specificOrder {
                let (scope, selectors) = specific[key]!
                let open = scope.include.filter { !within($0, blockedSpecific) }
                guard !open.isEmpty else { continue }
                var byDomains: [String: [String]] = [:], domainOrder: [String] = []
                for selector in selectors {
                    let domains = specificExceptions[selector].map { exceptions in open.filter { !within($0, exceptions) } } ?? open
                    guard !domains.isEmpty else { continue }
                    let groupKey = domains.joined(separator: ",")
                    if byDomains[groupKey] == nil { domainOrder.append(groupKey) }
                    byDomains[groupKey, default: []].append(selector)
                }
                for groupKey in domainOrder {
                    result.cosmeticGroups.append(ShieldCosmeticGroup(ifDomains: groupKey.split(separator: ",").map(String.init), unlessDomains: [], selectors: byDomains[groupKey]!))
                }
            }
        }
    }
}
