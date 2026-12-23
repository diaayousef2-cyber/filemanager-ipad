import Foundation

// MARK: Scopes

/// Where a person's shield choice applies: a whole website (registrable domain and its subdomains),
/// exactly one domain, or one page (a path on one domain, or every path under it when it ends in `*`).
public enum ShieldScope: Hashable, Sendable {
    case site(String)
    case host(String)
    case page(host: String, path: String)

    public static let maximumPathBytes = 512

    /// Stable storage key: `example.com`, `=www.example.com`, `www.example.com/path` (`/path*` for a prefix).
    public var key: String {
        switch self {
        case .site(let site): site
        case .host(let host): "=" + host
        case .page(let host, let path): host + path
        }
    }

    public init?(key: String) {
        if key.hasPrefix("=") {
            let host = String(key.dropFirst())
            guard Self.isValidHost(host) else { return nil }
            self = .host(host)
        } else if let slash = key.firstIndex(of: "/") {
            let host = String(key[..<slash]), path = String(key[slash...])
            guard Self.isValidHost(host), Self.isValidPath(path) else { return nil }
            self = .page(host: host, path: path)
        } else {
            guard Self.isValidHost(key) else { return nil }
            self = .site(key)
        }
    }

    /// The domain part (the site itself for a website scope).
    public var host: String {
        switch self {
        case .site(let site): site
        case .host(let host): host
        case .page(let host, _): host
        }
    }

    /// 0 for a website, 1 for a domain, 2 for a page: higher is more specific.
    public var rank: Int {
        switch self {
        case .site: 0
        case .host: 1
        case .page: 2
        }
    }

    public var isPrefix: Bool { if case .page(_, let path) = self { return path.hasSuffix("*") }; return false }

    /// The three scopes of an address, least specific first; nil for addresses a scope cannot name.
    public static func scopes(for url: URL, sites: PublicSuffixList) -> [ShieldScope]? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = url.host, case let host = PublicSuffixList.normalize(rawHost), isValidHost(host) else { return nil }
        let site = sites.site(host)
        var output: [ShieldScope] = [isValidHost(site) ? .site(site) : .site(host), .host(host)]
        if let path = pagePath(url) { output.append(.page(host: host, path: path)) }
        return output
    }

    /// The percent-encoded path of an address (no query or fragment), as page scopes store it.
    public static func pagePath(_ url: URL) -> String? {
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let path = raw.isEmpty ? "/" : raw
        return isValidPath(path) && !path.hasSuffix("*") ? path : nil
    }

    /// Whether this scope covers a page at `host` + `path` (path as `pagePath` gives it).
    public func covers(host: String, path: String, sites: PublicSuffixList) -> Bool {
        switch self {
        case .site(let site): return ShieldDomain.host(host, isWithin: site)
        case .host(let exact): return host == exact
        case .page(let exact, let pattern):
            guard host == exact else { return false }
            return pattern.hasSuffix("*") ? path.hasPrefix(pattern.dropLast()) : path == pattern
        }
    }

    static func isValidHost(_ host: String) -> Bool { ShieldDomain.isValidName(Substring(host)) }

    /// Printable ASCII starting with `/`; `*` only as the last character (a prefix).
    static func isValidPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.first == UInt8(ascii: "/"), bytes.count <= maximumPathBytes else { return false }
        for (index, byte) in bytes.enumerated() {
            guard byte > 0x20, byte < 0x7F, byte != UInt8(ascii: "\""), byte != UInt8(ascii: "\\") else { return false }
            if byte == UInt8(ascii: "*"), index != bytes.count - 1 { return false }
        }
        return true
    }

    /// The WebKit trigger condition limiting a rule to pages in this scope.
    public var webKitCondition: String? {
        switch self {
        case .site(let site): return "\"if-domain\":" + ShieldFilterCompiler.jsonArray(["*" + site])
        case .host(let host): return "\"if-domain\":" + ShieldFilterCompiler.jsonArray([host])
        case .page(let host, let path):
            var pattern = "^https?://" + Self.escape(host) + "(:[0-9]+)?"
            if path.hasSuffix("*") { pattern += Self.escape(String(path.dropLast())) }
            else { pattern += Self.escape(path) + "([?#].*)?$" }
            guard WebKitRegex.isValid(pattern) else { return nil }
            return "\"if-top-url\":" + ShieldFilterCompiler.jsonArray([pattern])
        }
    }

    static func escape(_ text: String) -> String {
        var output = ""
        for character in text {
            if ".*+?^$()[]{}|\\".contains(character) { output.append("\\") }
            output.append(character)
        }
        return output
    }
}

extension ShieldScope: Comparable {
    /// Least specific first: website, domain, page prefixes (shorter first), then exact pages.
    public static func < (left: ShieldScope, right: ShieldScope) -> Bool {
        if left.rank != right.rank { return left.rank < right.rank }
        if left.isPrefix != right.isPrefix { return left.isPrefix }
        if left.key.utf8.count != right.key.utf8.count { return left.key.utf8.count < right.key.utf8.count }
        return left.key < right.key
    }
}

// MARK: Settings for one scope

/// What a person set for one scope (or, for the browser-wide defaults, every switch). Every field is
/// optional: unset fields inherit from a wider scope, and finally from the browser-wide defaults.
public struct ShieldScopeSettings: Codable, Equatable, Sendable {
    /// False turns every shield off.
    public var shields: Bool?
    /// Pop-up blocker: smart (needs a real tap), allow, or block every window.
    public var popups: ShieldSitePopups?
    /// Ad requests from the ad, regional, annoyance and added lists.
    public var ads: Bool?
    /// Tracker requests from the privacy lists.
    public var trackers: Bool?
    /// Scam, malware and phishing sites from the security lists.
    public var malware: Bool?
    /// Filter-list element hiding.
    public var cosmetic: Bool?
    /// Filter-list page fixes (scriptlets and procedural filters).
    public var scriptlets: Bool?
    /// Redirect blocker: unrequested redirects and reloads after pop-ups, ad frames moving the page.
    public var redirects: Bool?
    /// Defuse invisible click-jacking layers.
    public var overlays: Bool?
    /// Stop tiny and hidden autoplaying ads.
    public var autoplay: Bool?
    /// Anti-adblock defense: stand-ins for blocked ad scripts and detector defusers.
    public var antiAdblock: Bool?
    /// Anti-adblock stealth: no generic element hiding, which is what bait elements detect.
    public var stealth: Bool?
    /// Anti-adblock cloak: hidden bait elements report believable sizes and styles to page measurements.
    public var cloak: Bool?
    /// Remove anti-adblock walls the shield detects, without asking.
    public var removeWall: Bool?
    /// Requests allowed despite the lists (Adblock Plus patterns such as `||cdn.example^`).
    public var allow: [String]?
    /// Extra requests to block.
    public var block: [String]?
    /// Selectors to hide (the element picker and the rule editor).
    public var hide: [String]?
    /// List selectors to show again.
    public var show: [String]?
    /// Extra page fixes, in uBlock Origin syntax (`set, adsBlocked, false`).
    public var fixes: [String]?
    /// List page fixes switched off (same syntax).
    public var disabledFixes: [String]?

    public static let maximumEntries = 200

    public init(shields: Bool? = nil, popups: ShieldSitePopups? = nil, ads: Bool? = nil, trackers: Bool? = nil, malware: Bool? = nil,
                cosmetic: Bool? = nil, scriptlets: Bool? = nil, redirects: Bool? = nil, overlays: Bool? = nil, autoplay: Bool? = nil,
                antiAdblock: Bool? = nil, stealth: Bool? = nil, cloak: Bool? = nil, removeWall: Bool? = nil, allow: [String]? = nil, block: [String]? = nil,
                hide: [String]? = nil, show: [String]? = nil, fixes: [String]? = nil, disabledFixes: [String]? = nil) {
        self.shields = shields; self.popups = popups; self.ads = ads; self.trackers = trackers; self.malware = malware
        self.cosmetic = cosmetic; self.scriptlets = scriptlets; self.redirects = redirects; self.overlays = overlays; self.autoplay = autoplay
        self.antiAdblock = antiAdblock; self.stealth = stealth; self.cloak = cloak; self.removeWall = removeWall
        self.allow = allow; self.block = block; self.hide = hide; self.show = show; self.fixes = fixes; self.disabledFixes = disabledFixes
    }

    /// The browser-wide defaults: every shield on, smart pop-ups, stealth and automatic wall removal off.
    public static let defaults = ShieldScopeSettings(shields: true, popups: .automatic, ads: true, trackers: true, malware: true, cosmetic: true,
                                                     scriptlets: true, redirects: true, overlays: true, autoplay: true, antiAdblock: true,
                                                     stealth: false, cloak: false, removeWall: false)

    public var isEmpty: Bool { self == ShieldScopeSettings() }

    /// Number of rules (allow, block, hide, show, fixes).
    public var ruleCount: Int {
        [allow, block, hide, show, fixes, disabledFixes].reduce(0) { $0 + ($1?.count ?? 0) }
    }

    /// Drops invalid and duplicate entries and empty lists.
    public func normalized() -> ShieldScopeSettings {
        var value = self
        func clean(_ list: [String]?, _ check: (String) -> String?) -> [String]? {
            var seen = Set<String>(), output: [String] = []
            for item in list ?? [] { if let valid = check(item), seen.insert(valid).inserted { output.append(valid) } }
            return output.isEmpty ? nil : Array(output.prefix(Self.maximumEntries))
        }
        value.allow = clean(allow, ShieldUserRules.requestPattern)
        value.block = clean(block, ShieldUserRules.requestPattern)
        value.hide = clean(hide, ShieldUserRules.selector)
        value.show = clean(show, ShieldUserRules.selector)
        value.fixes = clean(fixes, ShieldUserRules.fix)
        value.disabledFixes = clean(disabledFixes, ShieldUserRules.fix)
        return value
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func optional<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? values.decodeIfPresent(type, forKey: key)) ?? nil }
        shields = optional(Bool.self, .shields); popups = optional(ShieldSitePopups.self, .popups)
        ads = optional(Bool.self, .ads); trackers = optional(Bool.self, .trackers); malware = optional(Bool.self, .malware)
        cosmetic = optional(Bool.self, .cosmetic); scriptlets = optional(Bool.self, .scriptlets); redirects = optional(Bool.self, .redirects)
        overlays = optional(Bool.self, .overlays); autoplay = optional(Bool.self, .autoplay); antiAdblock = optional(Bool.self, .antiAdblock)
        stealth = optional(Bool.self, .stealth); cloak = optional(Bool.self, .cloak); removeWall = optional(Bool.self, .removeWall)
        allow = optional([String].self, .allow); block = optional([String].self, .block); hide = optional([String].self, .hide)
        show = optional([String].self, .show); fixes = optional([String].self, .fixes); disabledFixes = optional([String].self, .disabledFixes)
        self = normalized()
    }
}

extension ShieldScopeSettings {
    public func value(_ field: ShieldEffectiveSettings.Switch) -> Bool? {
        switch field {
        case .shields: shields
        case .popups: popups.map { $0 != .allow }
        case .ads: ads
        case .trackers: trackers
        case .malware: malware
        case .cosmetic: cosmetic
        case .scriptlets: scriptlets
        case .redirects: redirects
        case .overlays: overlays
        case .autoplay: autoplay
        case .antiAdblock: antiAdblock
        case .stealth: stealth
        case .cloak: cloak
        case .removeWall: removeWall
        }
    }

    public mutating func set(_ field: ShieldEffectiveSettings.Switch, _ value: Bool?) {
        switch field {
        case .shields: shields = value
        case .popups: popups = value.map { $0 ? .automatic : .allow }
        case .ads: ads = value
        case .trackers: trackers = value
        case .malware: malware = value
        case .cosmetic: cosmetic = value
        case .scriptlets: scriptlets = value
        case .redirects: redirects = value
        case .overlays: overlays = value
        case .autoplay: autoplay = value
        case .antiAdblock: antiAdblock = value
        case .stealth: stealth = value
        case .cloak: cloak = value
        case .removeWall: removeWall = value
        }
    }
}

/// The settings in force on one page after combining its website, domain and page scopes.
public struct ShieldEffectiveSettings: Sendable, Equatable {
    public enum Switch: String, CaseIterable, Sendable {
        case shields, popups, ads, trackers, malware, cosmetic, scriptlets, redirects, overlays, autoplay, antiAdblock, stealth, cloak, removeWall
    }

    public var shields = true
    public var popups = ShieldSitePopups.automatic
    public var ads = true
    public var trackers = true
    public var malware = true
    public var cosmetic = true
    public var scriptlets = true
    public var redirects = true
    public var overlays = true
    public var autoplay = true
    public var antiAdblock = true
    public var stealth = false
    public var cloak = false
    public var removeWall = false
    public var hide: [String] = []
    public var show: Set<String> = []
    public var fixes: [ShieldScriptletCall] = []
    /// Keys (`ShieldScriptletCall.key`) of list page fixes switched off.
    public var disabledFixes: Set<String> = []
    /// The scope each switch was set on (absent: the browser-wide default).
    public var origins: [Switch: ShieldScope] = [:]

    public init() {}

    public func value(_ field: Switch) -> Bool {
        switch field {
        case .shields: shields
        case .popups: popups != .allow
        case .ads: ads
        case .trackers: trackers
        case .malware: malware
        case .cosmetic: cosmetic
        case .scriptlets: scriptlets
        case .redirects: redirects
        case .overlays: overlays
        case .autoplay: autoplay
        case .antiAdblock: antiAdblock
        case .stealth: stealth
        case .cloak: cloak
        case .removeWall: removeWall
        }
    }

    /// Combines the browser-wide `defaults` with scopes (any order): more specific scopes win for switches,
    /// rule lists are joined.
    public static func resolve(_ layers: [(ShieldScope, ShieldScopeSettings)], defaults: ShieldScopeSettings = .defaults) -> ShieldEffectiveSettings {
        var output = ShieldEffectiveSettings()
        var hidden = Set<String>()
        let all: [(ShieldScope?, ShieldScopeSettings)] = [(nil, defaults)] + layers.sorted(by: { $0.0 < $1.0 }).map { ($0.0, $0.1) }
        for (scope, settings) in all {
            func take<T>(_ value: T?, _ field: Switch, _ apply: (T) -> Void) {
                guard let value else { return }
                apply(value)
                if let scope { output.origins[field] = scope } else { output.origins[field] = nil }
            }
            take(settings.shields, .shields) { output.shields = $0 }
            take(settings.popups, .popups) { output.popups = $0 }
            take(settings.ads, .ads) { output.ads = $0 }
            take(settings.trackers, .trackers) { output.trackers = $0 }
            take(settings.malware, .malware) { output.malware = $0 }
            take(settings.cosmetic, .cosmetic) { output.cosmetic = $0 }
            take(settings.scriptlets, .scriptlets) { output.scriptlets = $0 }
            take(settings.redirects, .redirects) { output.redirects = $0 }
            take(settings.overlays, .overlays) { output.overlays = $0 }
            take(settings.autoplay, .autoplay) { output.autoplay = $0 }
            take(settings.antiAdblock, .antiAdblock) { output.antiAdblock = $0 }
            take(settings.stealth, .stealth) { output.stealth = $0 }
            take(settings.cloak, .cloak) { output.cloak = $0 }
            take(settings.removeWall, .removeWall) { output.removeWall = $0 }
            for selector in settings.hide ?? [] where hidden.insert(selector).inserted { output.hide.append(selector) }
            output.show.formUnion(settings.show ?? [])
            for text in settings.fixes ?? [] { if let call = ShieldUserRules.fixCall(text), !output.fixes.contains(call) { output.fixes.append(call) } }
            for text in settings.disabledFixes ?? [] { if let call = ShieldUserRules.fixCall(text) { output.disabledFixes.insert(call.key) } }
        }
        return output
    }
}

/// Ways to defeat ad-blocker detection. They trade off against each other (hiding fewer elements, spoofing
/// measurements, letting ad requests through), so one is chosen per website, domain or page, and on a wall
/// the browser can walk the ladder (`next`) until a method works.
public enum ShieldAntiAdblockMethod: String, CaseIterable, Sendable, Codable {
    /// Block ads; stand-ins for blocked ad scripts and detector defusers.
    case standard
    /// Standard without generic element hiding (what bait elements detect).
    case stealth
    /// Standard, with hidden bait elements reporting believable sizes and styles.
    case cloak
    case stealthCloak
    /// Ad requests load (for sites that check real ad scripts ran); ads stay hidden, trackers blocked.
    case letAdsLoad
    /// No stand-ins or defusers.
    case off

    /// The method a page's settings amount to.
    public init(_ settings: ShieldEffectiveSettings) {
        if !settings.ads { self = .letAdsLoad }
        else if !settings.antiAdblock && !settings.stealth && !settings.cloak { self = .off }
        else if settings.stealth && settings.cloak { self = .stealthCloak }
        else if settings.stealth { self = .stealth }
        else if settings.cloak { self = .cloak }
        else { self = .standard }
    }

    /// The switches this method sets (on a scope, or over a page during a trial).
    public var switches: (ads: Bool, antiAdblock: Bool, stealth: Bool, cloak: Bool) {
        switch self {
        case .standard: (true, true, false, false)
        case .stealth: (true, true, true, false)
        case .cloak: (true, true, false, true)
        case .stealthCloak: (true, true, true, true)
        case .letAdsLoad: (false, true, false, false)
        case .off: (true, false, false, false)
        }
    }

    public func apply(to settings: inout ShieldScopeSettings) {
        let value = switches
        settings.ads = value.ads; settings.antiAdblock = value.antiAdblock; settings.stealth = value.stealth; settings.cloak = value.cloak
    }

    public func apply(to settings: inout ShieldEffectiveSettings) {
        let value = switches
        settings.ads = value.ads; settings.antiAdblock = value.antiAdblock; settings.stealth = value.stealth; settings.cloak = value.cloak
    }

    /// The order walls are retried in: least relaxed first.
    public static let ladder: [ShieldAntiAdblockMethod] = [.standard, .stealth, .cloak, .stealthCloak, .letAdsLoad]

    /// What to try without asking: at once the strongest method that keeps ads blocked, so a website that sees the
    /// shield is dealt with in one step. Ads are never let through on their own.
    public func nextAutomatic(skipping tried: Set<ShieldAntiAdblockMethod> = []) -> ShieldAntiAdblockMethod? {
        self == .stealthCloak || self == .letAdsLoad || tried.contains(.stealthCloak) ? nil : .stealthCloak
    }

    /// The next method to try after this one, skipping those already tried.
    public func next(skipping tried: Set<ShieldAntiAdblockMethod> = []) -> ShieldAntiAdblockMethod? {
        let start = (Self.ladder.firstIndex(of: self) ?? -1) + 1
        return Self.ladder.dropFirst(start).first { !tried.contains($0) && $0 != self }
    }
}

extension ShieldScriptletCall {
    /// Identity of a call (name and arguments), used for exceptions and switches.
    public var key: String { ShieldPageRuleIndex.key(self) }
    /// uBlock Origin syntax without the `+js()` wrapper: `set, adsBlocked, false`.
    public var text: String {
        ([name] + arguments).map { part in
            part.contains(",") || part.contains("\"") || part.hasPrefix(" ") || part.hasSuffix(" ")
                ? "\"" + part.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
                : part
        }.joined(separator: ", ")
    }
}

// MARK: Validation and WebKit rules for user choices

public enum ShieldUserRules {
    /// A request pattern from what a person typed: a domain becomes `||domain^`, an address becomes an exact
    /// match (`|https://…|`), and Adblock Plus patterns are kept. Nil when it would match everything or
    /// cannot be expressed for WebKit.
    public static func requestPattern(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2_048, !text.contains("$") else { return nil }
        var pattern = text
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://"), let url = URL(string: text), url.host != nil {
            var address = url.absoluteString
            if let hash = address.firstIndex(of: "#") { address = String(address[..<hash]) }
            pattern = "|" + address + "|"
        } else if ShieldDomain.isValidName(Substring(lower)), lower.contains(".") {
            pattern = "||" + lower + "^"
        }
        guard let parsed = ABPPattern(Substring(pattern)), !parsed.isBroad, parsed.webKitFilters() != nil else { return nil }
        return pattern
    }

    /// A plain CSS selector WebKit can hide natively.
    public static func selector(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.utf8.count <= 1_024 && ShieldFilterCompiler.isPlainSelector(text) ? text : nil
    }

    /// A page fix in uBlock Origin syntax (`set, adsBlocked, false` or `+js(…)` / `##+js(…)`), canonical form.
    public static func fix(_ input: String) -> String? { fixCall(input)?.text }

    public static func fixCall(_ input: String) -> ShieldScriptletCall? {
        var text = Substring(input.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.hasPrefix("##") { text = text.dropFirst(2) }
        if text.hasPrefix("+js("), text.hasSuffix(")") { text = text.dropFirst(4).dropLast() }
        guard !text.isEmpty else { return nil }
        return ShieldFilterCompiler.scriptletCall(text)
    }

    /// `ignore-previous-rules` for requests a person allowed; appended after every list rule (even
    /// `$important` ones) in each network list, which is the only place WebKit lets them cancel blocks.
    public static func exceptionRules(_ entries: [(ShieldScope, String)]) -> [String] {
        rules(entries, action: "{\"type\":\"ignore-previous-rules\"}")
    }

    /// The person's own list: extra blocks and hidden elements, each limited to its scope.
    public static func personalRules(block: [(ShieldScope, String)], hide: [(ShieldScope, [String])]) -> [String] {
        var output = rules(block, action: "{\"type\":\"block\"}")
        for (scope, selectors) in hide.sorted(by: { $0.0 < $1.0 }) where !selectors.isEmpty {
            guard let condition = scope.webKitCondition else { continue }
            output.append("{\"trigger\":{\"url-filter\":\".*\"," + condition + "},\"action\":{\"type\":\"css-display-none\",\"selector\":"
                          + ShieldFilterCompiler.json(selectors.joined(separator: ", ")) + "}}")
        }
        return output
    }

    private static func rules(_ entries: [(ShieldScope, String)], action: String) -> [String] {
        var output: [String] = [], seen = Set<String>()
        for (scope, pattern) in entries.sorted(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
            guard let condition = scope.webKitCondition, let parsed = ABPPattern(Substring(pattern)), !parsed.isBroad,
                  let filters = parsed.webKitFilters() else { continue }
            for filter in filters {
                let rule = "{\"trigger\":{\"url-filter\":" + ShieldFilterCompiler.json(filter) + "," + condition + "},\"action\":" + action + "}"
                if seen.insert(rule).inserted { output.append(rule) }
            }
        }
        return output
    }

    // MARK: Showing list-hidden elements

    /// The attribute the shield script sets on `<html>` with the keys of selectors shown on the page.
    public static let showAttribute = "data-fm-show"

    /// A short, stable key for a selector (FNV-1a, base 36). Compiled lists carry only selectors and these
    /// keys, never the sites a person chose.
    public static func showKey(_ selector: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in selector.utf8 { hash ^= UInt64(byte); hash = hash &* 0x100000001b3 }
        return "s" + String(hash, radix: 36)
    }

    /// `selector` hidden only where the page does not carry its key: `.ad:not(:root[data-fm-show~="key"] *)`.
    /// The exclusion goes before a trailing pseudo-element, which must stay last.
    public static func showable(_ selector: String, key: String) -> String {
        let guardText = ":not(:root[" + showAttribute + "~=\"" + key + "\"] *)"
        let bytes = Array(selector.utf8)
        var index = 0, depth = 0, quote: UInt8 = 0, split: Int?
        while index < bytes.count {
            let byte = bytes[index]
            if quote != 0 { if byte == UInt8(ascii: "\\") { index += 2; continue }; if byte == quote { quote = 0 } }
            else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") { quote = byte }
            else if byte == UInt8(ascii: "\\") { index += 2; continue }
            else if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "[") { depth += 1 }
            else if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "]") { depth -= 1 }
            else if byte == UInt8(ascii: ":"), depth == 0, split == nil {
                let rest = String(decoding: bytes[index...], as: UTF8.self).lowercased()
                if rest.hasPrefix("::") || ["before", "after", "first-line", "first-letter", "marker", "placeholder", "selection", "backdrop"]
                    .contains(where: { rest.hasPrefix(":" + $0) && !rest.dropFirst($0.count + 1).hasPrefix("-") }) {
                    split = index
                }
            }
            index += 1
        }
        guard let split else { return selector + guardText }
        return String(decoding: bytes[..<split], as: UTF8.self) + guardText + String(decoding: bytes[split...], as: UTF8.self)
    }
}

// MARK: List includes

/// `!#include file.txt` directives (uBlock Origin): sublists in the same folder, inlined before compiling.
public enum ShieldListIncludes {
    public static let maximumIncludes = 24

    /// Included file names, in order. Only plain names in the same folder are accepted.
    public static func names(in text: String) -> [String] {
        var output: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("!#include ") {
            let name = line.dropFirst(10).trimmingCharacters(in: .whitespaces)
            if isValidName(name), !output.contains(name) { output.append(name) }
            if output.count >= maximumIncludes { break }
        }
        return output
    }

    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && !name.hasPrefix(".") && !name.contains("..")
            && name.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    /// Replaces each include line with `! >>> name`, the included text (which may include once more) and
    /// `! <<< name`, keeping `!#if` blocks around it intact; a sublist that cannot be resolved keeps its line.
    /// The output is byte-for-byte what scripts/update-shield-lists.py bundles, so an unchanged update hashes
    /// the same and is never written again.
    public static func inline(_ text: String, depth: Int = 0, resolve: (String) -> String?) -> String {
        guard depth < 3, text.contains("!#include ") else { return text }
        var pieces: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("!#include ") {
                let name = line.dropFirst(10).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                if isValidName(name), let included = resolve(name) {
                    pieces.append("! >>> " + name + "\n" + inline(included, depth: depth + 1, resolve: resolve) + "\n! <<< " + name)
                    continue
                }
            }
            pieces.append(String(line))
        }
        return pieces.joined(separator: "\n")
    }
}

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
