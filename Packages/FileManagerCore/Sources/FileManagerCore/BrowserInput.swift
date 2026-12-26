import Foundation

// What the address bar, links and failed loads mean (A09). Pure Foundation, host-fuzzed.

/// A search shortcut: `yt cats` searches YouTube for "cats".
public struct SearchShortcut: Codable, Equatable, Identifiable, Sendable {
    public static let maximum = 40
    public var keyword: String
    public var name: String
    /// An HTTP(S) address with `%s` where the query goes.
    public var template: String
    public var id: String { keyword }

    public init(keyword: String, name: String, template: String) {
        self.keyword = keyword; self.name = name; self.template = template
    }

    public static let defaults = [
        SearchShortcut(keyword: "yt", name: "YouTube", template: "https://www.youtube.com/results?search_query=%s"),
        SearchShortcut(keyword: "w", name: "Wikipedia", template: "https://en.wikipedia.org/w/index.php?search=%s"),
        SearchShortcut(keyword: "gh", name: "GitHub", template: "https://github.com/search?q=%s"),
        SearchShortcut(keyword: "r", name: "Reddit", template: "https://www.reddit.com/search/?q=%s"),
        SearchShortcut(keyword: "maps", name: "Google Maps", template: "https://www.google.com/maps/search/%s"),
        SearchShortcut(keyword: "ddg", name: "DuckDuckGo", template: "https://duckduckgo.com/?q=%s"),
        SearchShortcut(keyword: "imdb", name: "IMDb", template: "https://www.imdb.com/find/?q=%s"),
    ]

    /// 1–12 lowercase letters or digits.
    public static func validKeyword(_ keyword: String) -> Bool {
        (1...12).contains(keyword.count) && keyword.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// An HTTP(S) address with exactly one `%s`.
    public static func validTemplate(_ template: String) -> Bool {
        guard template.utf8.count <= 2_048, template.components(separatedBy: "%s").count == 2,
              let url = URL(string: template.replacingOccurrences(of: "%s", with: "test")) else { return false }
        return HTTPPolicy.allowed(url)
    }

    public var isValid: Bool {
        Self.validKeyword(keyword) && Self.validTemplate(template) && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 60
    }

    /// The address for a query; nil when the result is not an allowed address.
    public func url(for query: String) -> URL? {
        guard isValid else { return nil }
        let address = template.replacingOccurrences(of: "%s", with: BrowserInput.formEncoded(query))
        return URL(string: address).flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
    }

    /// Valid shortcuts only, first keyword wins, bounded.
    public static func sanitized(_ list: [SearchShortcut]) -> [SearchShortcut] {
        var seen = Set<String>(), result: [SearchShortcut] = []
        for item in list where item.isValid && seen.insert(item.keyword).inserted {
            result.append(item)
            if result.count == maximum { break }
        }
        return result
    }
}

public enum BrowserInput {
    public enum Resolution: Equatable, Sendable {
        case address(URL)
        case shortcut(URL, keyword: String)
        case search(String)
    }

    /// Percent-encodes everything except RFC 3986 unreserved characters (spaces become %20, `+` becomes %2B).
    public static func formEncoded(_ text: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// An HTTP(S) address typed with or without a scheme; nil for anything else.
    public static func address(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 8192,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !text.contains("\\"), !text.contains(where: \.isWhitespace) else { return nil }
        let explicit = text.contains("://")
        // A router or a computer on the network rarely has a certificate: those open as they are.
        let nearby = !explicit && URL(string: "http://" + text)?.host.map(HTTPSUpgrade.isNearby) == true
        guard let url = URL(string: explicit ? text : (nearby ? "http://" : "https://") + text), HTTPPolicy.allowed(url),
              let host = url.host, explicit || host.contains(".") || host.contains(":") || host == "localhost" else { return nil }
        return url
    }

    /// An address typed without a scheme that is tried over HTTPS first.
    public static func assumesHTTPS(_ input: String) -> Bool { !input.contains("://") && address(input)?.scheme == "https" }

    /// Typed text in order: an address, then a shortcut keyword followed by a query, then a search.
    /// Text that names another scheme (`javascript:`, `file:`, `mailto:`) is never searched or opened.
    public static func resolve(_ input: String, shortcuts: [SearchShortcut]) -> Resolution? {
        if let url = address(input) { return .address(url) }
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 2048,
              !query.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\t" }) else { return nil }
        if query.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) != nil { return nil }
        if query.range(of: "(?i)^(about|blob|data|file|javascript):", options: .regularExpression) != nil { return nil }
        if !query.contains(where: \.isWhitespace),
           query.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil { return nil }
        if let space = query.firstIndex(where: \.isWhitespace) {
            let keyword = query[..<space].lowercased()
            let rest = query[space...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty, let shortcut = shortcuts.first(where: { $0.keyword == keyword }), let url = shortcut.url(for: rest) {
                return .shortcut(url, keyword: keyword)
            }
        }
        return .search(query)
    }
}

/// Another app a link asks to open.
public struct ExternalApp: Equatable, Sendable {
    public let scheme: String
    public let name: String
    public let symbol: String
}

/// What a navigation's address is, before WebKit loads it.
public enum BrowserLinkKind: Equatable, Sendable {
    /// HTTP or HTTPS.
    case web
    /// about:blank, about:srcdoc and blob: (decided elsewhere).
    case internalPage
    /// Never opened from a web page: javascript:, data:, file:, settings and installer schemes, malformed.
    case blocked
    /// Mail, Phone, Messages, FaceTime, Maps, the App Store, Calendar or another app.
    case app(ExternalApp)
    /// An Android intent link; its HTTP(S) fallback, if any, is loaded instead.
    case intent(fallback: URL?)

    public static func classify(_ url: URL) -> BrowserLinkKind {
        let address = url.absoluteString
        guard address.utf8.count <= 8192, let raw = url.scheme?.lowercased(), !raw.isEmpty else { return .blocked }
        switch raw {
        case "http", "https": return HTTPPolicy.allowed(url) ? .web : .blocked
        case "about": return address == "about:blank" || address == "about:srcdoc" ? .internalPage : .blocked
        case "blob": return .internalPage
        case "javascript", "data", "file", "ws", "wss", "ftp", "itms-services", "prefs", "app-prefs", "x-apple-systempreferences",
             "applewebdata", "x-apple-data-detectors", "webkit-fake-url", "filesystem", "content", "chrome", "view-source", "resource":
            return .blocked
        case "intent": return .intent(fallback: Self.intentFallback(address))
        case "mailto": return .app(ExternalApp(scheme: raw, name: "Mail", symbol: "envelope"))
        case "tel", "telprompt": return .app(ExternalApp(scheme: raw, name: "Phone", symbol: "phone"))
        case "sms", "imessage": return .app(ExternalApp(scheme: raw, name: "Messages", symbol: "message"))
        case "facetime", "facetime-audio": return .app(ExternalApp(scheme: raw, name: "FaceTime", symbol: "video"))
        case "maps": return .app(ExternalApp(scheme: raw, name: "Maps", symbol: "map"))
        case "itms-apps", "itms-appss", "macappstore": return .app(ExternalApp(scheme: raw, name: "the App Store", symbol: "bag"))
        case "webcal": return .app(ExternalApp(scheme: raw, name: "Calendar", symbol: "calendar"))
        default:
            guard raw.count <= 40, raw.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0) }),
                  raw.unicodeScalars.first.map({ ("a"..."z").contains($0) }) == true else { return .blocked }
            return .app(ExternalApp(scheme: raw, name: "another app", symbol: "arrow.up.forward.app"))
        }
    }

    /// `S.browser_fallback_url` from `intent://…#Intent;…;end`, when it is HTTP(S).
    static func intentFallback(_ address: String) -> URL? {
        guard let hash = address.firstIndex(of: "#") else { return nil }
        for part in address[address.index(after: hash)...].split(separator: ";") where part.hasPrefix("S.browser_fallback_url=") {
            let value = part.dropFirst("S.browser_fallback_url=".count)
            guard let decoded = String(value).removingPercentEncoding, let url = URL(string: decoded), HTTPPolicy.allowed(url) else { return nil }
            return url
        }
        return nil
    }
}

/// Why a page did not load, in words the error page and banner use.
public enum BrowserFailureKind: Equatable, Sendable {
    case offline, hostNotFound, cannotConnect, timedOut, connectionLost, tooManyRedirects, badServerResponse
    /// A certificate or TLS problem; `bypassable` when the person may choose to visit anyway.
    case insecure(bypassable: Bool)
    case clientCertificate
    case badAddress
    case other
}

/// What to do about a failed load.
public enum BrowserFailureResponse: Equatable, Sendable {
    /// Nothing to show (cancelled, replaced, a script's bad redirect).
    case ignore
    /// A full error page instead of the tab's content.
    case page(BrowserFailureKind)
    /// A banner over the page that is still shown.
    case banner(BrowserFailureKind)
    /// A filter list blocked the whole page.
    case blockedPage

    /// - Parameters:
    ///   - userInitiated: typed, a bookmark, a tap on a link, a form, Reload, Back or Forward.
    ///   - showingPage: the tab still shows an earlier page (the failure is not the first load).
    public static func respond(domain: String, code: Int, userInitiated: Bool, showingPage: Bool) -> Self {
        if domain == "WebKitErrorDomain" {
            switch code {
            case 102, 204: return .ignore
            case 104: return .blockedPage
            case 101, 103: return userInitiated ? .banner(.badAddress) : .ignore
            default: return userInitiated ? .page(.other) : .ignore
            }
        }
        guard domain == "NSURLErrorDomain" else { return userInitiated || !showingPage ? .page(.other) : .ignore }
        if code == -999 { return .ignore }
        let kind = Self.kind(code)
        if kind == .badAddress { return userInitiated ? .banner(.badAddress) : .ignore }
        if userInitiated || !showingPage { return .page(kind) }
        // A script's background navigation failed while the page is still shown: tell, don't replace.
        if case .insecure = kind { return .ignore }
        return .banner(kind)
    }

    public static func kind(_ code: Int) -> BrowserFailureKind {
        switch code {
        case -1009, -1018, -1020: .offline
        case -1003, -1006: .hostNotFound
        case -1004: .cannotConnect
        case -1001: .timedOut
        case -1005: .connectionLost
        case -1007: .tooManyRedirects
        case -1011, -1015, -1016, -1017: .badServerResponse
        case -1201, -1202, -1203, -1204: .insecure(bypassable: true)
        case -1200, -1022: .insecure(bypassable: false)
        case -1205, -1206: .clientCertificate
        case -1000, -1002: .badAddress
        default: .other
        }
    }
}

/// Which plain-HTTP addresses WebKit's own HTTPS upgrade (with its fallback or warning page) applies to.
public enum HTTPSUpgrade {
    /// Local and private names, IP addresses and non-default ports are never upgraded.
    public static func eligible(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", HTTPPolicy.allowed(url), let raw = url.host?.lowercased(), !raw.isEmpty else { return false }
        if let port = url.port, port != 80 { return false }
        let host = PublicSuffixList.normalize(raw)
        return host.contains(".") && !isNearby(host)
    }

    /// `localhost`, an IP address, or a name only a local network knows.
    public static func isNearby(_ name: String) -> Bool {
        let host = PublicSuffixList.normalize(name)
        if host == "localhost" || host.contains(":") { return true }
        if host.contains("."), host.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) { return true }
        return [".local", ".localhost", ".test", ".internal", ".home.arpa", ".lan", ".home", ".corp", ".intranet", ".invalid", ".example"].contains(where: host.hasSuffix)
    }

    /// The plain address to try when one typed without a scheme does not answer over HTTPS. A certificate that is
    /// wrong is not "no answer": that is shown, and never got around quietly.
    public static func fallback(from failed: URL, after kind: BrowserFailureKind) -> URL? {
        switch kind {
        case .cannotConnect, .connectionLost, .timedOut, .insecure(bypassable: false): break
        default: return nil
        }
        guard var parts = URLComponents(url: failed, resolvingAgainstBaseURL: false), parts.scheme?.lowercased() == "https" else { return nil }
        parts.scheme = "http"
        return parts.url.flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
    }
}

/// Query parameters that say where a link was found, or who opened it, and change nothing on the page.
public enum TrackingParameters {
    static let names: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "twclid", "ttclid", "yclid", "ysclid", "igshid", "igsh", "li_fat_id", "srsltid", "epik", "irclickid",
        "mc_cid", "mc_eid", "mkt_tok", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsctatracking", "vero_id", "vero_conv", "oly_anon_id", "oly_enc_id", "rb_clickid", "s_cid", "sc_cid",
        "wickedid", "_openstat", "ml_subscriber", "ml_subscriber_hash", "ref_src", "ref_url", "cvid", "oicd", "gad_source", "gad_campaignid", "_branch_match_id", "_branch_referrer", "dm_i",
        "ef_id", "s_kwcid", "zanpid", "guccounter", "guce_referrer", "guce_referrer_sig", "vgo_ee", "__s", "_gl", "ncid", "cmpid", "fb_action_ids", "fb_action_types", "fb_source"
    ]
    static let prefixes = ["utm_", "pk_", "mtm_", "piwik_", "matomo_", "hsa_", "ga_"]
    /// Names that are tracking on one site only.
    static let bySite: [(site: String, names: Set<String>)] = [
        ("youtube.com", ["si", "pp", "feature"]), ("youtu.be", ["si", "feature"]), ("open.spotify.com", ["si", "context"]), ("x.com", ["s", "t"]), ("twitter.com", ["s", "t"]),
        ("instagram.com", ["igsh", "hl"]), ("tiktok.com", ["is_from_webapp", "sender_device", "_r", "_t"]), ("reddit.com", ["share_id", "rdt"]),
        ("amazon.com", ["pd_rd_i", "pd_rd_r", "pd_rd_w", "pd_rd_wg", "pf_rd_p", "pf_rd_r", "sprefix", "crid", "dib", "dib_tag"]), ("linkedin.com", ["trackingid", "trk", "refid", "lipi"])
    ]

    /// The address without them, everything else exactly as it was; nil when there is nothing to take out.
    public static func strip(_ url: URL) -> URL? {
        guard HTTPPolicy.allowed(url), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let query = parts.percentEncodedQuery, !query.isEmpty,
              let host = url.host?.lowercased() else { return nil }
        // Unsubscribe and sign-in links are signed over the whole address.
        let path = parts.percentEncodedPath.lowercased()
        guard !["unsubscribe", "optout", "opt-out", "preferences", "oauth", "signin", "login", "/sso", "callback"].contains(where: path.contains) else { return nil }
        let own = bySite.filter { ShieldDomain.host(host, isWithin: $0.site) }.reduce(into: Set<String>()) { $0.formUnion($1.names) }
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = items.filter { item in
            let name = item.prefix { $0 != "=" }.lowercased()
            return !(names.contains(name) || own.contains(name) || prefixes.contains(where: name.hasPrefix))
        }
        guard kept.count < items.count else { return nil }
        parts.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return parts.url
    }

    /// Where a tab went a moment ago. Some websites add such a parameter themselves, by sending the browser on from the
    /// very address without it, and count with it. Taken out again and again, the page would never open.
    public struct Trail: Equatable, Sendable {
        private static let window = 30.0, limit = 12
        private var visits: [(address: String, time: Double)] = []
        public init() {}
        public static func == (one: Self, other: Self) -> Bool { one.visits.elementsEqual(other.visits) { $0 == $1 } }

        /// The address to open instead of `url`; nil to go on to `url` itself. `strip`: tracking is to be taken out.
        public mutating func next(_ url: URL, strip: Bool, now: Double) -> URL? {
            visits.removeAll { now - $0.time > Self.window || $0.time > now }
            var clean = strip ? TrackingParameters.strip(url) : nil
            if let address = clean?.absoluteString, visits.contains(where: { $0.address == address }) { clean = nil }
            visits.append(((clean ?? url).absoluteString, now))
            if visits.count > Self.limit { visits.removeFirst() }
            return clean
        }
    }
}
