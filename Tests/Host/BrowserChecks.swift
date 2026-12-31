// Host checks for the browser's pure rules (A09): address/shortcut parsing, link classification,
// failure responses, automatic HTTPS, settings resolution, residency, bar collapse, dialog gate,
// and seeded fuzzing of bookmarks (random operations against invariants), history and suggestions.
import Foundation
import Core

enum BrowserChecks {
    static func run(seed: UInt64, cases: Int) {
        inputExamples()
        inputFuzz(seed: seed, cases: max(5_000, cases / 5))
        addressExamples()
        linkExamples()
        linkFuzz(seed: seed &+ 1, cases: max(5_000, cases / 5))
        failureTable()
        httpsChecks(seed: seed &+ 2, cases: max(2_000, cases / 20))
        settingsChecks(seed: seed &+ 3, cases: max(2_000, cases / 20))
        residencyChecks()
        pinnedTabs()
        barScrollFuzz(seed: seed &+ 5, cases: max(2_000, cases / 20))
        tabStripFuzz(seed: seed &+ 11, cases: max(4_000, cases / 10))
        tabChainFuzz(seed: seed &+ 12, cases: max(4_000, cases / 10))
        tabCarryFuzz(seed: seed &+ 13, cases: max(2_000, cases / 20))
        dialogGateChecks()
        bookmarkFuzz(seed: seed &+ 6, cases: max(400, cases / 100))
        historyFuzz(seed: seed &+ 7, cases: max(400, cases / 100))
        suggestionChecks(seed: seed &+ 8, cases: max(1_000, cases / 50))
        suggestionRanking()
        if ProcessInfo.processInfo.environment["FM_BENCH"] != nil { suggestionBench() }
        decodingFuzz(seed: seed &+ 9, cases: max(1_000, cases / 50))
    }

    // MARK: Address bar

    static func inputExamples() {
        let shortcuts = SearchShortcut.defaults
        func resolve(_ text: String) -> BrowserInput.Resolution? { BrowserInput.resolve(text, shortcuts: shortcuts) }
        check(resolve("example.com/watch?x=1") == .address(URL(string: "https://example.com/watch?x=1")!), "bare host becomes https")
        check(resolve("http://localhost:8080/a") == .address(URL(string: "http://localhost:8080/a")!), "explicit http kept")
        if case .shortcut(let url, let keyword)? = resolve("yt  cats & dogs") {
            check(keyword == "yt" && url.absoluteString == "https://www.youtube.com/results?search_query=cats%20%26%20dogs", "yt shortcut: \(url)")
        } else { check(false, "yt shortcut resolves") }
        if case .shortcut(let url, _)? = resolve("W C++") { check(url.absoluteString.hasSuffix("search=C%2B%2B"), "keyword is case-insensitive, + encoded") }
        else { check(false, "W shortcut") }
        check(resolve("yt") == .search("yt"), "keyword alone is a search")
        check(resolve("zz cats") == .search("zz cats"), "unknown keyword is a search")
        check(resolve("javascript:alert(1)") == nil, "javascript: refused")
        check(resolve("JavaScript: alert(1)") == nil, "javascript: with a space refused")
        check(resolve("file:///etc/passwd") == nil, "file: refused")
        check(resolve("mailto:a@b.c") == nil, "mailto: from the address bar refused")
        check(resolve("data:text/html,<b>") == nil, "data: refused")
        check(resolve("ftp://example.com") == nil, "other schemes refused")
        check(resolve("https://name:pass@example.com") == nil, "credentials in URL refused")
        check(resolve("   ") == nil, "blank refused")
        check(resolve("what is 2+2") == .search("what is 2+2"), "plain search")
        let google = BrowserSearchEngine.google.search("C++ café & videos")
        let items = google.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        check(items == [URLQueryItem(name: "q", value: "C++ café & videos")], "search query round trip \(String(describing: items))")
        check(SearchShortcut.validTemplate("https://x.test/?q=%s") && !SearchShortcut.validTemplate("https://x.test/?q=%s&r=%s")
              && !SearchShortcut.validTemplate("javascript:%s") && !SearchShortcut.validTemplate("https://x.test/"), "template rules")
        check(SearchShortcut.validKeyword("gh2") && !SearchShortcut.validKeyword("G") && !SearchShortcut.validKeyword("") && !SearchShortcut.validKeyword("a b"), "keyword rules")
        let doubled = SearchShortcut.sanitized(shortcuts + [SearchShortcut(keyword: "yt", name: "Dup", template: "https://dup.test/%s"),
                                                            SearchShortcut(keyword: "bad", name: "Bad", template: "ftp://x/%s")])
        check(doubled == shortcuts, "sanitize drops duplicates and invalid ones")
    }

    /// Addresses typed without a scheme, their plain fallback, and links without what only follows people.
    static func addressExamples() {
        check(BrowserInput.address("192.168.1.1/setup")?.scheme == "http" && BrowserInput.address("printer.local")?.scheme == "http" && BrowserInput.address("localhost:3000")?.scheme == "http", "nearby names open as they are")
        check(BrowserInput.assumesHTTPS("example.com") && !BrowserInput.assumesHTTPS("http://example.com") && !BrowserInput.assumesHTTPS("nas.local") && !BrowserInput.assumesHTTPS("two words"), "what is tried securely first")
        let typed = URL(string: "https://old.example.com:8443/a?b=1#c")!
        check(HTTPSUpgrade.fallback(from: typed, after: .cannotConnect)?.absoluteString == "http://old.example.com:8443/a?b=1#c", "nothing answers: plain")
        check(HTTPSUpgrade.fallback(from: typed, after: .insecure(bypassable: true)) == nil && HTTPSUpgrade.fallback(from: typed, after: .hostNotFound) == nil
              && HTTPSUpgrade.fallback(from: URL(string: "http://x.com")!, after: .timedOut) == nil, "a wrong certificate is shown, not avoided")
        func clean(_ text: String) -> String? { TrackingParameters.strip(URL(string: text)!)?.absoluteString }
        check(clean("https://a.com/p?id=1&utm_source=x&UTM_Medium=y&q=%2B%20&fbclid=z#top") == "https://a.com/p?id=1&q=%2B%20#top", "the rest stays exactly as it was")
        check(clean("https://a.com/p?gclid=1") == "https://a.com/p" && clean("https://a.com/p?id=1") == nil && clean("https://a.com/p") == nil, "all or nothing")
        check(clean("https://www.youtube.com/watch?v=1&si=2&t=9") == "https://www.youtube.com/watch?v=1&t=9" && clean("https://a.com/?si=2") == nil, "names of one site only")
        check(clean("https://mail.a.com/unsubscribe?u=1&utm_id=2") == nil && clean("https://a.com/oauth/callback?utm_source=x") == nil, "signed links are left alone")
        trailExamples()
    }

    /// Websites that add a tracking parameter themselves, by sending the browser on: every one has to open in the end.
    static func trailExamples() {
        let page = URL(string: "https://www.reddit.com/")!, marked = URL(string: "https://www.reddit.com/?rdt=41233")!, consent = URL(string: "https://consent.test/")!
        /// How many loads it takes until the browser stays, answering each address with `next`.
        func loads(from first: URL, _ next: (URL) -> URL?) -> Int {
            var trail = TrackingParameters.Trail(), address = first, count = 0, now = 100.0
            while count < 50 {
                count += 1; now += 0.2
                if let clean = trail.next(address, strip: true, now: now) { address = clean; continue }
                guard let onward = next(address) else { return count }
                address = onward
            }
            return count
        }
        check(loads(from: page) { $0 == page ? marked : nil } == 2, "a page that marks itself opens at once")
        check(loads(from: marked) { $0 == page ? marked : nil } == 3, "also from a marked link")
        check(loads(from: page) { $0 == page ? consent : $0 == consent ? marked : nil } == 3, "through another website and back")
        var trail = TrackingParameters.Trail()
        check(trail.next(marked, strip: true, now: 1) == page && trail.next(marked, strip: true, now: 5) == nil && trail.next(marked, strip: true, now: 60) == page, "a while later it is cleaned again")
        check(trail.next(marked, strip: false, now: 200) == nil, "only when asked for")
        for number in 0..<100 { _ = trail.next(URL(string: "https://a.com/\(number)")!, strip: true, now: 201) }
        check(trail.next(URL(string: "https://a.com/99?utm_id=1")!, strip: true, now: 202) == nil && trail.next(URL(string: "https://a.com/1?utm_id=1")!, strip: true, now: 202) != nil, "only the latest are remembered")
    }

    static func inputFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let alphabet = Array("ab yt w:/.%+?#@&=\\日本🔒\n\t-_~javscriptfle")
        for _ in 0..<cases {
            let text = String((0..<random.int(0...40)).map { _ in random.pick(alphabet) })
            switch BrowserInput.resolve(text, shortcuts: SearchShortcut.defaults) {
            case .address(let url)?, .shortcut(let url, _)?:
                if let clean = TrackingParameters.strip(url) { check(HTTPPolicy.allowed(clean) && TrackingParameters.strip(clean) == nil && clean.host == url.host && clean.path == url.path, "stripping settles in one step: \(url)") }
                check(["http", "https"].contains(url.scheme ?? "") && url.host != nil && url.user == nil && url.password == nil, "input gives an allowed URL: \(text.debugDescription)")
            case .search(let query)?:
                check(!query.isEmpty && !query.lowercased().hasPrefix("javascript:"), "search text \(text.debugDescription)")
                check(BrowserSearchEngine.allCases.allSatisfy { $0.search(query).map(HTTPPolicy.allowed) == true }, "every engine builds a URL for \(query.debugDescription)")
            case nil: break
            }
        }
    }

    // MARK: Links

    static func linkExamples() {
        func kind(_ text: String) -> BrowserLinkKind? { URL(string: text).map(BrowserLinkKind.classify) }
        check(kind("https://example.com") == .web, "https is web")
        check(kind("about:blank") == .internalPage && kind("about:srcdoc") == .internalPage && kind("about:config") == .blocked, "about pages")
        check(kind("javascript:alert(1)") == .blocked && kind("data:text/html,x") == .blocked && kind("file:///x") == .blocked, "dangerous schemes")
        check(kind("itms-services://?action=download-manifest") == .blocked, "enterprise installs blocked")
        check(kind("app-prefs:root=General") == .blocked, "settings blocked")
        if case .app(let app)? = kind("mailto:someone@example.com") { check(app.name == "Mail", "mailto is Mail") } else { check(false, "mailto") }
        if case .app(let app)? = kind("TEL:+15551234") { check(app.name == "Phone", "tel is Phone, any case") } else { check(false, "tel") }
        if case .app(let app)? = kind("itms-apps://apps.apple.com/app/id1") { check(app.name == "the App Store", "App Store") } else { check(false, "itms-apps") }
        if case .app(let app)? = kind("zoommtg://zoom.us/join") { check(app.name == "another app", "custom scheme") } else { check(false, "custom scheme") }
        check(kind("intent://scan/#Intent;scheme=zxing;package=x;S.browser_fallback_url=https%3A%2F%2Fexample.com%2Fapp;end")
              == .intent(fallback: URL(string: "https://example.com/app")), "intent fallback")
        check(kind("intent://scan/#Intent;S.browser_fallback_url=javascript%3Aalert(1);end") == .intent(fallback: nil), "intent fallback must be web")
        check(kind("https://user:pw@example.com") == .blocked, "credentials blocked")
    }

    static func linkFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let schemes = ["http", "https", "mailto", "tel", "intent", "javascript", "data", "x-y", "1abc", "a+b", "about", "blob", "itms-apps", "Ws"]
        let body = Array("/:#;=%.?&abc S._~")
        for _ in 0..<cases {
            let text = random.pick(schemes) + ":" + String((0..<random.int(0...30)).map { _ in random.pick(body) })
            guard let url = URL(string: text) else { continue }
            switch BrowserLinkKind.classify(url) {
            case .web: check(HTTPPolicy.allowed(url), "web is allowed \(text)")
            case .app(let app): check(!["javascript", "data", "file", "http", "https", "about", "blob"].contains(app.scheme), "app scheme \(text)")
            case .intent(let fallback): check(fallback.map(HTTPPolicy.allowed) ?? true, "intent fallback allowed \(text)")
            case .internalPage, .blocked: break
            }
        }
    }

    // MARK: Failures

    static func failureTable() {
        typealias R = BrowserFailureResponse
        let ns = "NSURLErrorDomain", wk = "WebKitErrorDomain"
        check(R.respond(domain: ns, code: -999, userInitiated: true, showingPage: false) == .ignore, "cancel ignored")
        check(R.respond(domain: ns, code: -1000, userInitiated: false, showingPage: true) == .ignore, "script bad URL ignored (B-82)")
        check(R.respond(domain: ns, code: -1002, userInitiated: false, showingPage: false) == .ignore, "unsupported URL from a pop-up ignored")
        check(R.respond(domain: ns, code: -1002, userInitiated: true, showingPage: true) == .banner(.badAddress), "typed bad URL is a banner")
        check(R.respond(domain: wk, code: 102, userInitiated: true, showingPage: true) == .ignore, "policy change ignored")
        check(R.respond(domain: wk, code: 104, userInitiated: true, showingPage: true) == .blockedPage, "content rule block")
        check(R.respond(domain: ns, code: -1009, userInitiated: true, showingPage: true) == .page(.offline), "offline page")
        check(R.respond(domain: ns, code: -1009, userInitiated: false, showingPage: true) == .banner(.offline), "background failure is a banner")
        check(R.respond(domain: ns, code: -1202, userInitiated: true, showingPage: false) == .page(.insecure(bypassable: true)), "untrusted certificate")
        check(R.respond(domain: ns, code: -1200, userInitiated: true, showingPage: false) == .page(.insecure(bypassable: false)), "TLS failure")
        check(R.respond(domain: ns, code: -1003, userInitiated: true, showingPage: false) == .page(.hostNotFound), "DNS failure")
        check(R.respond(domain: ns, code: -1206, userInitiated: true, showingPage: false) == .page(.clientCertificate), "client certificate")
        for code in -1300 ... -900 {
            for flags in 0..<4 {
                let response = R.respond(domain: ns, code: code, userInitiated: flags & 1 != 0, showingPage: flags & 2 != 0)
                if flags & 1 == 0 && flags & 2 != 0, case .page = response { check(false, "a background failure never replaces a shown page (\(code))") }
                if flags & 1 == 0, response == .banner(.badAddress) { check(false, "a script's bad address is never shown (\(code))") }
            }
        }
    }

    // MARK: HTTPS

    static func httpsChecks(seed: UInt64, cases: Int) {
        func url(_ text: String) -> URL { URL(string: text)! }
        for text in ["http://localhost/", "http://127.0.0.1/", "http://192.168.1.1/x", "http://printer.local/", "http://nas/", "http://site.test/",
                     "http://example.com:8080/", "https://example.com/", "http://[::1]/", "http://router.home.arpa/"] {
            check(!HTTPSUpgrade.eligible(url(text)), "not eligible: \(text)")
        }
        check(HTTPSUpgrade.eligible(url("http://example.com/a?b#c")) && HTTPSUpgrade.eligible(url("http://EXAMPLE.org:80/")), "eligible web hosts")
        check(!HTTPSUpgrade.eligible(url("http://user:pw@example.com/")), "credentials refused")
        check(HTTPSUpgrade.eligible(url("http://example.com./x")), "a trailing dot is still a public name")
        var random = Random(state: seed)
        let labels = ["a", "1", "local", "test", "com", "example", "lan", "", "xn--p1ai", "0"]
        for _ in 0..<cases {
            let host = (0..<random.int(1...4)).map { _ in random.pick(labels) }.joined(separator: ".")
            guard let address = URL(string: "http://" + host + (random.chance(20) ? ":\(random.int(1...9000))" : "") + "/p") else { continue }
            if HTTPSUpgrade.eligible(address) {
                check(host.contains(".") && !host.split(separator: ".").allSatisfy({ $0.allSatisfy(\.isNumber) }) && (address.port ?? 80) == 80, "eligible shape \(address)")
                check(![".local", ".test", ".lan"].contains { host.hasSuffix($0) }, "private suffix \(host)")
            }
        }
    }

    // MARK: Settings

    static func settingsChecks(seed: UInt64, cases: Int) {
        var site = BrowserSiteSettings()
        site.websiteMode = .mobile; site.zoom = 150
        let tab = BrowserTabOptions(zoom: 75)
        let resolved = BrowserResolvedOptions(tab: tab, site: site, websiteMode: .desktop, appearance: .system)
        check(resolved.websiteMode == .mobile && resolved.origin("websiteMode") == .site, "site beats browser")
        check(resolved.zoom == 75 && resolved.origin("zoom") == .tab, "tab beats site")
        check(resolved.allowJavaScript && resolved.origin("allowJavaScript") == .browser, "browser default")
        var cleared = BrowserSiteSettings(); cleared.zoom = 100; cleared.camera = .ask
        check(cleared.isEmpty, "defaults normalize away")
        check(BrowserZoom.step(100, larger: true) == 115 && BrowserZoom.step(100, larger: false) == 85 && BrowserZoom.step(300, larger: true) == 300
              && BrowserZoom.step(50, larger: false) == 50 && BrowserZoom.step(110, larger: true) == 115, "zoom steps")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let defaultMode = random.pick(BrowserWebsiteMode.allCases), defaultAppearance = random.pick(BrowserAppearance.allCases)
            var site = BrowserSiteSettings()
            if random.chance(50) { site.websiteMode = random.pick(BrowserWebsiteMode.allCases) }
            if random.chance(50) { site.zoom = random.int(-50...500) }
            if random.chance(50) { site.allowJavaScript = random.chance(50) }
            if random.chance(50) { site.paging = random.pick(BrowserPagingMode.allCases) }
            if random.chance(50) { site.pullToRefresh = random.chance(50) }
            if random.chance(50) { site.passkeys = random.chance(50) }
            if random.chance(40) { site.agent = random.pick(BrowserAgent.allCases) }
            if random.chance(40) { site.customAgent = random.pick(["", "  ", "Bot/1.0", "x\u{7}y", String(repeating: "a", count: 900)]) }
            let agent = random.pick(BrowserAgent.allCases), custom = random.pick([nil, "", "Mine/2.0"] as [String?])
            let paging = random.pick(BrowserPagingMode.allCases), refresh = random.chance(50), passkeys = random.chance(50)
            var tab = BrowserTabOptions()
            if random.chance(40) { tab.websiteMode = random.pick(BrowserWebsiteMode.allCases) }
            if random.chance(40) { tab.zoom = random.int(-50...500) }
            if random.chance(40) { tab.appearance = random.pick(BrowserAppearance.allCases) }
            let value = BrowserResolvedOptions(tab: tab, site: site, websiteMode: defaultMode, appearance: defaultAppearance,
                                               paging: paging, pullToRefresh: refresh, passkeys: passkeys, agent: agent, customAgent: custom)
            check(value.agent != .custom || (value.customAgent.map { !$0.isEmpty && $0.count <= 512 && $0.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F } } ?? false),
                  "a custom name is always a clean line of text")
            check(value.agent == .custom || value.customAgent == nil, "a custom name only with the custom choice")
            let siteChoice = site.agent == .custom && BrowserAgent.cleanCustom(site.customAgent) == nil ? nil : site.agent
            if let siteChoice, siteChoice != .custom { check(value.agent == siteChoice, "a website's name beats the browser's") }
            if siteChoice == nil, agent != .custom { check(value.agent == agent, "the browser's name otherwise") }
            check(site.normalized().agent != .custom || site.normalized().customAgent != nil, "no custom choice without a name is kept")
            check(value.passkeys == (site.passkeys ?? passkeys), "a website's passkey choice beats the browser's")
            check(value.paging == (site.paging ?? paging) && value.pullToRefresh == (site.pullToRefresh ?? refresh), "a website's scrolling choices beat the browser's")
            check(value.requiresReload(from: value) == false, "nothing changed")
            if let data = try? JSONEncoder().encode(site) { check((try? JSONDecoder().decode(BrowserSiteSettings.self, from: data)) == site, "website settings survive saving") }
            check(value.websiteMode == (tab.websiteMode ?? site.websiteMode ?? defaultMode), "mode precedence")
            check(value.appearance == (tab.appearance ?? defaultAppearance), "appearance precedence")
            check(BrowserZoom.range.contains(value.zoom) && value.zoom == BrowserZoom.clamp(tab.zoom ?? site.zoom ?? 100), "zoom clamp and precedence")
            check(value.allowJavaScript == (site.allowJavaScript ?? true), "JavaScript precedence")
            check(site.normalized().normalized() == site.normalized(), "normalize is idempotent")
        }
    }

    static func residencyChecks() {
        check(BrowserResidency.limit(physicalMemory: 16 * 1_073_741_824) == 12 && BrowserResidency.limit(physicalMemory: 8 * 1_073_741_824) == 8
              && BrowserResidency.limit(physicalMemory: 4 * 1_073_741_824) == 4, "resident limits")
    }

    // MARK: Bars, tab strip and tab chain

    static func barScrollFuzz(seed: UInt64, cases: Int) {
        let height = 100.0, range = 5_000.0
        var bar = BrowserBarScroll()
        func drag(_ from: Double, _ to: Double, step: Double = 4) {
            var place = from
            while place != to {
                place = from < to ? min(to, place + step) : max(to, place - step)
                bar.move(offset: place, range: range, height: height, byFinger: true)
            }
        }
        bar.move(offset: 0, range: range, height: height, byFinger: true)
        drag(0, 40)
        check(abs(bar.visibility - 0.6) < 1e-9, "the bars leave with the page, point for point")
        drag(40, 600)
        check(bar.visibility == 0, "scrolling down hides them")
        for _ in 0..<6 { drag(600, 460); drag(460, 600) }
        drag(600, 101, step: 1)
        check(bar.visibility == 0, "scrolling up slowly, far and often never shows them")
        check(bar.release(velocity: -900, target: 1_200, height: height) == nil && bar.visibility == 0, "a gentle release neither")
        drag(101, 70, step: 1)
        check(abs(bar.visibility - 0.3) < 1e-9, "at the top they follow the finger at once")
        drag(70, 0)
        check(bar.visibility == 1, "and are there when the page is")
        bar.move(offset: -80, range: range, height: height, byFinger: true)
        bar.move(offset: 0, range: range, height: height, byFinger: true)
        check(bar.visibility == 1, "the bounce at the top changes nothing")
        drag(0, 900)
        check(bar.release(velocity: -2_000, target: 100, height: height) == nil && bar.visibility == 1, "a flick shows them")
        bar.move(offset: 860, range: range, height: height, byFinger: true)
        check(bar.visibility == 1, "and they stay while the page runs on")
        drag(860, 890)
        check(abs(bar.visibility - 0.7) < 1e-9, "then leave with the next scroll down")
        drag(890, 870)
        check(abs(bar.visibility - 0.9) < 1e-9, "or turn back with the finger")
        check(bar.settle(offset: 870, height: height) == nil && bar.visibility == 1, "never half shown at rest")
        drag(870, 2_000)
        bar.move(offset: 0, range: range, height: height, byFinger: false)
        check(bar.visibility == 1, "a page that jumps to its top brings them")
        bar.move(offset: 3_000, range: range, height: height, byFinger: false)
        bar.move(offset: 3_000, range: range, height: height, byFinger: true)
        check(bar.visibility == 1 || bar.visibility == 0, "a jump leaves nothing half done")
        drag(3_000, range); bar.move(offset: range + 90, range: range, height: height, byFinger: true); bar.move(offset: range, range: range, height: height, byFinger: true)
        check(bar.visibility == 0, "the bounce at the end does not show them")
        bar.reset(); bar.move(offset: 0, range: range, height: height, byFinger: true); drag(0, 60)
        check(bar.release(velocity: 0, target: 60, height: height) == height && bar.release(velocity: 0, target: 30, height: height) == 0, "comes to rest whole")
        check(bar.settle(offset: 60, height: height) == height, "or is taken there")
        bar.move(offset: 0, range: 120, height: height, byFinger: true); bar.move(offset: 110, range: 120, height: height, byFinger: true)
        check(bar.visibility == 1, "short pages keep their bars")
        bar.move(offset: .nan, range: range, height: height, byFinger: true)
        check(bar.visibility == 1, "NaN ignored")
        // Deep in a page, while the finger scrolls down slowly, the page jumps (content changes): the
        // bars stay away instead of flickering.
        bar.reset(); bar.move(offset: 0, range: range, height: height, byFinger: true); drag(0, 2_000)
        for start in stride(from: 2_000.0, to: 2_400, by: 40) {
            drag(start, start + 40, step: 2)
            bar.move(offset: start - 360, range: range, height: height, byFinger: true)
            bar.move(offset: start + 40, range: range, height: height, byFinger: true)
            check(bar.visibility == 0, "a jump back and forth never brings the bars at \(start)")
        }

        var random = Random(state: seed)
        var fuzz = BrowserBarScroll(), place = 0.0
        for _ in 0..<cases {
            let before = fuzz.visibility, finger = random.chance(85)
            let delta = Double(random.int(-90...90))
            let previous = min(range, max(0, place))
            place = max(-90, min(range + 90, place + delta))
            fuzz.move(offset: place, range: range, height: height, byFinger: finger)
            let now = min(range, max(0, place))
            check((0...1).contains(fuzz.visibility), "within bounds")
            check(fuzz.visibility >= 1 - now / height - 1e-9, "never a gap above the page")
            if finger, before == 0, now < previous, now >= height { check(fuzz.visibility == 0, "only a flick shows hidden bars away from the top") }
            if finger, now > previous { check(fuzz.visibility <= before + 1e-9, "scrolling down never shows more") }
            if random.chance(12) {
                let target = now + Double(random.int(-400...400)), speed = Double(random.int(-2_500...2_500))
                if let better = fuzz.release(velocity: speed, target: target, height: height) { check(better == 0 || better == height, "rests at an edge") }
                if speed <= -BrowserBarScroll.revealSpeed { check(fuzz.visibility == 1, "flick") }
            }
            if random.chance(12) {
                if let target = fuzz.settle(offset: now, height: height) {
                    place = target
                    fuzz.move(offset: place, range: range, height: height, byFinger: false)
                }
                check(fuzz.visibility == 0 || fuzz.visibility == 1, "whole at rest")
            }
        }
    }

    static func tabStripFuzz(seed: UInt64, cases: Int) {
        let few = BrowserTabStripLayout(count: 3, selected: 1, viewport: 1_000)
        check(few.furthest == 0 && abs(few.contentWidth - 1_000) < 1e-9 && few.width(0) == few.width(2) && abs(few.width(1) - few.width(0) - 44) < 1e-9, "tabs that fit share the strip, the open one is wider")
        let one = BrowserTabStripLayout(count: 1, selected: 0, viewport: 1_000), slim = BrowserTabStripLayout(count: 1, selected: 0, viewport: 300)
        check(one.width(0) == 500 && one.start(0) == 250 && one.furthest == 0 && one.place(0, offset: 0) == (250, 500), "one tab takes half of it, in the middle")
        check(slim.width(0) == 240 && slim.start(0) == 30 && slim.furthest == 0, "in a slim window a little more")
        let many = BrowserTabStripLayout(count: 20, selected: 10, viewport: 1_000)
        check(many.width == 123 && many.place(0, offset: many.furthest).x == -many.furthest, "tabs that do not fit scroll away")
        check(many.place(10, offset: many.furthest).x == 18 && many.place(10, offset: many.furthest).width == 119, "the open tab stays at the leading end, small")
        // Its neighbour there stays whole in the strip, under it, and shows only its end; at the leading end the same mirrored.
        let after = many.stacked(11, at: many.start(11)), before = many.stacked(9, at: many.start(9) - many.furthest)
        check(after.x == 1_000 - 123 && after.seen && many.covered(11, at: many.start(11)).leading == 123 - 18 - BrowserTabStripLayout.lap, "the next tab does not slide out past the end")
        check(before.x == 0 && before.seen && many.covered(9, at: many.start(9) - many.furthest).trailing == 123 - 18 - BrowserTabStripLayout.lap, "nor the one before at the start")
        check(many.place(10, offset: 0).x == 1_000 - 18 - 119 && many.place(10, offset: 0).width == 119, "and at the other")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let count = random.int(1...100), selected = random.int(0...(count - 1))
            let strip = BrowserTabStripLayout(count: count, selected: random.chance(5) ? nil : selected, viewport: Double(random.int(0...1_400)))
            let offset = Double(random.int(-200...200)) + strip.furthest * Double(random.int(0...100)) / 100
            check(strip.width >= 72 && strip.active >= min(strip.width, max(strip.viewport, 72)), "width")
            check((1..<max(1, count)).allSatisfy { abs(strip.start($0) - strip.start($0 - 1) - strip.width($0 - 1)) < 1e-6 }, "joined without gaps")
            if strip.viewport > 400, let open = strip.selected, strip.furthest > 0 {
                let settled = max(0, min(strip.furthest, offset)), shown = strip.place(open, offset: settled), next = strip.place(open, offset: settled + 1)
                check(shown.x >= -1e-6 && shown.x + shown.width <= strip.viewport + 1e-6 && shown.width >= 118.9, "the open tab is always in sight")
                check(abs(shown.x - next.x) <= 1.001 && abs(shown.width - next.width) <= 1.001, "it reaches an end and shrinks without a jump")
            }
            if strip.viewport > 400, strip.furthest > 0 {
                let settled = max(0, min(strip.furthest, offset)), places = (0..<count).map { strip.stacked($0, at: strip.start($0) - settled) }
                check((1..<count).allSatisfy { places[$0].x >= places[$0 - 1].x - 1e-6 }, "stacked tabs keep their order")
                check((0..<count).allSatisfy { !places[$0].seen || (places[$0].x >= -1e-6 && places[$0].x < strip.viewport) }, "what is seen lies in the strip")
                check((0..<count).allSatisfy { $0 == strip.selected || places[$0].x + strip.width($0) <= strip.viewport + 1e-6 }, "no tab reaches past its end")
                // From end to end without a gap: each begins at or before the end of the one before it.
                let shown = (0..<count).filter { places[$0].seen }
                func end(_ index: Int) -> Double { index == strip.selected ? places[index].x + strip.place(index, offset: settled).width : places[index].x + strip.width(index) }
                check(places[shown[0]].x < 1e-6 && end(shown[shown.count - 1]) > strip.viewport - 1e-6, "the strip is filled to both ends")
                check((1..<shown.count).allSatisfy { places[shown[$0]].x <= end(shown[$0 - 1]) + 1e-6 }, "stacked tabs leave no gap")
                // Without a ground of their own no two tabs are drawn over each other, except under the round end of the open one.
                var drawn = -1.0
                for index in shown where index != strip.selected {
                    let cover = strip.covered(index, at: strip.start(index) - settled), from = places[index].x + cover.leading, to = places[index].x + strip.width(index) - cover.trailing
                    let under = strip.beneath(index, at: strip.start(index) - settled)
                    check(under.leading >= 0 && under.trailing >= 0 && under.leading + under.trailing <= max(0, to - from) + 1e-6 && max(under.leading, under.trailing) <= BrowserTabStripLayout.lap, "only what is drawn shows through the open tab")
                    guard to > from + 1e-6 else { continue }
                    check(from >= drawn - 1e-6, "no title is drawn over another"); drawn = to
                    if let open = strip.selected { check(index < open ? to <= places[open].x + BrowserTabStripLayout.lap + 1e-6 : from >= end(open) - BrowserTabStripLayout.lap - 1e-6, "nor over the open tab") }
                }
                check(shown.count >= count || shown.count <= Int(strip.viewport / strip.width) + 5, "what lies under others is not drawn")
            }
            if strip.viewport > 400 {
                let slot = random.int(0...(count - 1)), shown = strip.centering(slot), place = strip.place(slot, offset: shown)
                check((0...strip.furthest).contains(shown), "scroll position within the strip")
                check(place.x >= -1e-6 && place.x + place.width <= strip.viewport + 1e-6 && place.width == strip.width(slot), "a centred tab is in sight, whole")
            }
            check((0..<count).contains(strip.slot(at: Double(random.int(-900...2_500)), offset: offset)), "slot within the strip")
        }
    }

    static func pinnedTabs() {
        let tabs = [("a", false), ("b", true), ("c", false), ("d", true)]
        check(BrowserTabPins.ordered(tabs) { $0.1 }.map(\.0) == ["b", "d", "a", "c"], "pinned tabs come first, in their order")
        check(BrowserTabPins.closing(tabs) { $0.1 }.map(\.0) == ["a", "c"], "closing many leaves them alone")
        check(BrowserTabPins.place(0, pinned: false, count: 2, total: 5) == 2 && BrowserTabPins.place(9, pinned: false, count: 2, total: 5) == 5, "others stay behind them")
        check(BrowserTabPins.place(4, pinned: true, count: 2, total: 5) == 2 && BrowserTabPins.place(-1, pinned: true, count: 2, total: 5) == 0, "they stay among themselves")
        check(BrowserTabPins.width(0, room: 900) == 0 && BrowserTabPins.width(2, room: 900) == 95 && BrowserTabPins.width(20, room: 900) == 300, "never more than a third")
        check(BrowserTabPins.slot(at: 60, offset: 0, count: 3) == 1 && BrowserTabPins.slot(at: 900, offset: 0, count: 3) == 2, "the circle under the finger")
    }

    /// A carried tab: sideways moves stay in the row, and the page only takes it well inside the page.
    static func tabCarryFuzz(seed: UInt64, cases: Int) {
        typealias Carry = BrowserTabCarry
        let strip = 100.0...900.0, top = 20.0, bottom = 70.0, pageTop = 130.0, page: ClosedRange<Double>? = 0.0...1_000.0
        var carry = Carry()
        // A finger that wobbles while it goes sideways never leaves the row.
        for x in stride(from: 60.0, through: 940.0, by: 7) {
            carry.move(x: x, y: 45 + (x.truncatingRemainder(dividingBy: 2) == 0 ? 30 : -20), stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page)
            check(carry.target == .strip, "a sideways move with some wobble stays in the row at \(x)")
        }
        // Just below the bars nothing happens yet; well inside the page it does.
        check(carry.move(x: 300, y: pageTop + 20, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page) == .none, "just under the bars is nowhere")
        check(carry.move(x: 300, y: pageTop + Carry.pageDepth, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page) == .page(leading: true), "deep in the page is its left half")
        check(carry.move(x: 300, y: pageTop + Carry.pageExit, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page) == .page(leading: true), "a little back up keeps it")
        check(carry.move(x: 510, y: 400, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page) == .page(leading: true), "the middle has some give")
        check(carry.move(x: 540, y: 400, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: page) == .page(leading: false), "past it, the right half")
        check(carry.move(x: 540, y: 400, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: nil) == .none, "a narrow page takes no tab")
        var random = Random(state: seed)
        for _ in 0..<cases {
            carry.reset()
            let narrow = random.chance(15)
            var previous = carry.target
            for _ in 0..<random.int(1...40) {
                let x = Double(random.int(-100...1_100)), y = Double(random.int(-80...900))
                let now = carry.move(x: x, y: y, stripX: strip, stripTop: top, stripBottom: bottom, pageTop: pageTop, pageX: narrow ? nil : page)
                if case .page = now {
                    check(!narrow && y >= pageTop + Carry.pageExit && page!.contains(x), "the page takes a tab only inside it")
                    if case .page = previous {} else { check(y >= pageTop + Carry.pageDepth, "the page makes room only well inside it") }
                }
                if case .page(let before) = previous, case .page(let after) = now, before != after {
                    check(abs(x - 500) >= Carry.sideGive, "a half changes only past the middle's give")
                }
                if now == .strip { check(y <= bottom + Carry.rowSlack && y >= top - Carry.rowSlack, "the row has a floor and a ceiling") }
                if previous != .strip, now == .strip { check(y <= bottom + Carry.rowReturn, "back to the row only well up") }
                if previous == .strip, y <= bottom + Carry.rowReturn, y >= top - Carry.rowSlack, x >= 60, x <= 940 { check(now == .strip, "the row holds what is near it") }
                previous = now
            }
        }
    }

    static func tabChainFuzz(seed: UInt64, cases: Int) {
        check(BrowserTabChain.successor(of: 2, closing: [2], order: [1, 2, 3], links: [2: BrowserTabLink(1)]) == 1, "back to the page it came from")
        check(BrowserTabChain.successor(of: 2, closing: [2], order: [1, 2, 3], links: [2: BrowserTabLink(1), 3: BrowserTabLink(1)]) == 3, "the next result first")
        check(BrowserTabChain.successor(of: 2, closing: [2], order: [1, 2, 3], links: [:]) == 3, "else the neighbour")
        check(BrowserTabChain.successor(of: 3, closing: [3, 2], order: [1, 2, 3], links: [3: BrowserTabLink(2), 2: BrowserTabLink(1)]) == 1, "past closed ones")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let order = Array(Set((0..<random.int(1...12)).map { _ in random.int(0...20) })).shuffled(using: &random)
            var links: [Int: BrowserTabLink<Int>] = [:]
            for _ in 0..<random.int(0...16) { links[random.int(0...20)] = BrowserTabLink(random.int(0...20), life: random.int(0...2)) }
            let resolved = BrowserTabChain.resolved(order, links: links)
            let open = Set(order)
            check(resolved.allSatisfy { open.contains($0.key) && open.contains($0.value.opener) && $0.key != $0.value.opener }, "only open tabs")
            for id in order {
                var current = id, steps = 0
                while let next = resolved[current]?.opener { current = next; steps += 1; if steps > order.count { break } }
                check(steps <= order.count, "no circles")
            }
            let closing = open.filter { _ in random.chance(40) }, selected = order[0]
            let next = BrowserTabChain.successor(of: selected, closing: closing, order: order, links: resolved)
            check(next.map { open.contains($0) && !closing.contains($0) } ?? (closing.count == open.count), "an open tab takes over")
            if !closing.contains(selected) { check(next == selected, "the open tab stays") }
        }

        // A tab's own pages as a list, walked at random, against the mark left on one of them.
        func url(_ number: Int) -> URL { URL(string: "https://site.test/page\(number)?q=\(random.int(0...9))")! }
        for _ in 0..<cases {
            var pages = [url(0)], place = 0, made = 1
            func walk() {
                if random.chance(40) { pages = Array(pages.prefix(place + 1)) + [url(made)]; made += 1; place += 1 }
                else { place = max(0, min(pages.count - 1, place + (random.chance(50) ? 1 : -1))) }
            }
            for _ in 0..<random.int(0...6) { walk() }
            let mark = BrowserForwardMark(depth: place, url: pages[place]), marked = place, number = pages[place].path
            for _ in 0..<8 {
                walk()
                let found = mark.place(depth: place, url: pages[place], ahead: Array(pages.dropFirst(place + 1)))
                let expected: BrowserForwardMark.Place = place == marked && pages[place].path == number ? .here
                    : place < marked && pages.indices.contains(marked) && pages[marked].path == number ? .behind : .gone
                check(found == expected, "forward mark")
            }
        }
    }

    static func dialogGateChecks() {
        var gate = BrowserDialogGate()
        check(gate.next() == .show(offerBlock: false), "first dialog plain")
        check(gate.next() == .show(offerBlock: true), "second offers blocking")
        gate.block()
        check(gate.next() == .suppress, "blocked")
        gate = BrowserDialogGate()
        for _ in 0..<60 { _ = gate.next() }
        check(gate.next() == .suppress && gate.shown == BrowserDialogGate.pageLimit, "page limit")
    }

    // MARK: Bookmarks

    static func bookmarkFuzz(seed: UInt64, cases: Int) {
        var tree = BookmarkTree()
        check(tree.consistencyProblem() == nil && tree.items.isEmpty, "an empty tree has nothing, not even a fixed folder")
        // A tree saved with the old Favorites folder: what it held moves to the top level.
        let retired = UUID(uuidString: "00000000-0000-4000-8000-00000000FA70")!
        let old = BookmarkTree(repairing: [BrowserBookmark(id: retired, title: "Favorites", address: nil, parent: nil),
                                           BrowserBookmark(title: "Kept", address: "https://kept.example/", parent: retired),
                                           BrowserBookmark(title: "Top", address: "https://top.example/", parent: nil)])
        check(old.items.map(\.title) == ["Kept", "Top"] && old.items.allSatisfy { $0.parent == nil }, "old favorites join the top level, none lost")
        // Drops between rows: the place the person sees, also for an item moving down its own folder.
        var rows = BookmarkTree()
        let a = try! rows.add(title: "a", address: "https://a.example/", in: nil), b = try! rows.add(title: "b", address: "https://b.example/", in: nil)
        let c = try! rows.add(title: "c", address: "https://c.example/", in: nil), box = try! rows.addFolder(title: "box", in: nil)
        try! rows.place(a, in: nil, atListed: 3)
        check(rows.listed(in: nil).map(\.id) == [b, c, a, box], "down its own list, before the row it was dropped on")
        try! rows.place(a, in: nil, atListed: 0)
        check(rows.listed(in: nil).map(\.id) == [a, b, c, box], "back up to the top")
        try! rows.place(c, in: box, atListed: 0)
        try! rows.place(b, in: box, atListed: 1)
        check(rows.listed(in: box).map(\.id) == [c, b] && rows.listed(in: nil).map(\.id) == [a, box], "into a folder, at its place")
        try! rows.place(b, in: nil, atListed: 99)
        check(rows.listed(in: nil).map(\.id) == [a, box, b], "out to the end of the top level")
        let folder = try! tree.addFolder(title: "  Work\n", in: nil)
        check(tree.item(folder)?.title == "Work", "titles cleaned")
        let inner = try! tree.addFolder(title: "Inner", in: folder)
        check((try? tree.move(folder, to: inner)) == nil, "no cycles")
        check((try? tree.add(title: "x", address: "javascript:alert(1)", in: nil)) == nil, "bookmark addresses are web")
        var chain: UUID? = nil
        for level in 0..<BookmarkTree.maximumDepth { chain = try? tree.addFolder(title: "L\(level)", in: chain) }
        check(chain != nil && (try? tree.addFolder(title: "too deep", in: chain)) == nil, "depth limit")
        check(tree.consistencyProblem() == nil, "after examples: \(tree.consistencyProblem() ?? "")")

        var random = Random(state: seed)
        for round in 0..<cases {
            var value = BookmarkTree()
            for _ in 0..<random.int(5...60) {
                let folders = [nil] + value.folders.map { Optional($0.folder.id) }
                let any = value.items.map(\.id)
                switch random.int(0...7) {
                case 0, 1: _ = try? value.add(title: random.pick(["a", "", "  b ", "日本"]), address: random.pick(["https://a.com/", "http://b.org/x", "ftp://no", "https://c.net/?q=1"]), in: random.pick(folders))
                case 2: _ = try? value.addFolder(title: "f", in: random.pick(folders))
                case 3:
                    if let id = any.randomElement(using: &random) {
                        if random.chance(50) { _ = try? value.move(id, to: random.pick(folders), at: random.chance(50) ? random.int(-1...6) : nil) }
                        else {
                            let parent = random.pick(folders), before = value.listed(in: parent).map(\.id), index = random.int(-2...before.count + 2)
                            if (try? value.place(id, in: parent, atListed: index)) != nil {
                                var expected = before.filter { $0 != id }
                                let wanted = max(0, min(index, before.count)) - (before.firstIndex(of: id).map { $0 < max(0, min(index, before.count)) ? 1 : 0 } ?? 0)
                                expected.insert(id, at: min(wanted, expected.count))
                                check(value.listed(in: parent).map(\.id) == expected, "a drop lands where it was let go")
                            }
                        }
                    }
                case 4: if let id = any.randomElement(using: &random) { _ = try? value.remove(id) }
                case 5: if let id = any.randomElement(using: &random) { try? value.update(id, title: "renamed", address: random.chance(50) ? "https://d.com/" : nil) }
                default:
                    let data = try! JSONEncoder().encode(value)
                    let decoded = try! JSONDecoder().decode(BookmarkTree.self, from: data)
                    check(decoded == value, "round trip \(round)")
                }
                if let problem = value.consistencyProblem() { check(false, "bookmark invariant (round \(round)): \(problem)"); return }
            }
        }
        // Repair: random parents, cycles, duplicates.
        for _ in 0..<cases {
            var raw: [BrowserBookmark] = []
            var ids = (0..<random.int(1...30)).map { _ in UUID() }
            if random.chance(20) { ids.append(UUID(uuidString: "00000000-0000-4000-8000-00000000FA70")!) }
            for id in ids {
                raw.append(BrowserBookmark(id: random.chance(10) ? ids[0] : id, title: "t", address: random.chance(40) ? nil : random.pick(["https://a.com/", "bad"]),
                                           parent: random.chance(70) ? ids.randomElement(using: &random) : nil))
            }
            let repaired = BookmarkTree(repairing: raw)
            if let problem = repaired.consistencyProblem() { check(false, "repair: \(problem)"); return }
        }
    }

    // MARK: History and suggestions

    static func historyFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let sessions = [UUID(), UUID()]
        for _ in 0..<cases {
            var history = BrowsingHistory()
            var clock = 1_000_000.0
            for _ in 0..<random.int(10...120) {
                clock += Double(random.int(1...20_000))
                switch random.int(0...9) {
                case 0...6:
                    history.record(title: random.pick(["A", "", "B page"]), address: "https://site\(random.int(0...12)).com/\(random.int(0...3))",
                                   session: random.pick(sessions), date: Date(timeIntervalSince1970: clock))
                case 7: history.remove(session: random.pick(sessions), since: Date(timeIntervalSince1970: clock - Double(random.int(0...100_000))))
                case 8: history.expire(before: Date(timeIntervalSince1970: clock - 200_000))
                default: if let id = history.entries.randomElement(using: &random)?.id { history.remove(ids: [id]) }
                }
                let keys = history.entries.map { $0.session.uuidString + $0.address }
                check(Set(keys).count == keys.count, "one entry per address and session")
                check(zip(history.entries, history.entries.dropFirst()).allSatisfy { $0.date >= $1.date }, "newest first")
                check(history.entries.count <= BrowsingHistory.limit, "bounded")
            }
            let data = try! JSONEncoder().encode(history)
            check((try? JSONDecoder().decode(BrowsingHistory.self, from: data)) == history, "history round trip")
            let days = BrowsingHistory.days(history.entries, calendar: Calendar(identifier: .gregorian))
            check(days.flatMap(\.entries) == history.entries, "days keep every entry in order")
        }
        var found = BrowsingHistory()
        found.record(title: "Café Größe", address: "https://shop.example/Menu", session: sessions[0]); found.record(title: "Other", address: "https://b.com/", session: sessions[1])
        check(found.search("cafe menu", session: sessions[0]).count == 1 && found.search("CAFÉ", session: sessions[0]).count == 1, "words in title and address, without case or accents")
        check(found.search("cafe other", session: sessions[0]).isEmpty && found.search("other", session: sessions[0]).isEmpty && found.search(" ", session: sessions[0]).count == 1, "every word, this session only")
        var big = BrowsingHistory()
        let session = UUID()
        for index in 0..<(BrowsingHistory.limit + 50) { big.record(title: "p", address: "https://x.com/\(index)", session: session, date: Date(timeIntervalSince1970: Double(index))) }
        check(big.entries.count == BrowsingHistory.limit && big.entries.first?.address == "https://x.com/\(BrowsingHistory.limit + 49)", "cap keeps the newest")
    }

    static func suggestionChecks(seed: UInt64, cases: Int) {
        let session = UUID(), tab = UUID()
        var history = BrowsingHistory()
        history.record(title: "Swift Forums", address: "https://forums.swift.org/", session: session)
        history.record(title: "Example", address: "https://www.example.com/", session: session)
        var tree = BookmarkTree()
        _ = try? tree.add(title: "Example docs", address: "https://example.com/docs", in: nil)
        let result = BrowserSuggestion.rank("exa", tabs: [(id: tab, title: "Open example", address: "https://example.com/open")],
                                           bookmarks: tree.items, history: history.entries)
        check(result.first?.source == .tab(tab), "matching open tab first: \(result.map(\.address))")
        check(result.contains { $0.address == "https://www.example.com/" } && !result.contains { $0.address.contains("swift") }, "host prefix matches, others not")
        check(BrowserSuggestion.rank("   ", tabs: [], bookmarks: tree.items, history: history.entries).isEmpty, "blank query")
        var random = Random(state: seed)
        for _ in 0..<cases {
            var history = BrowsingHistory()
            for _ in 0..<random.int(0...40) { history.record(title: random.pick(["a", "bc", "Ab"]), address: "https://\(random.pick(["a", "ab", "b"])).com/\(random.int(0...5))", session: session) }
            let query = random.pick(["a", "ab", "b c", "z", "https", ".com/1"])
            let list = BrowserSuggestion.rank(query, tabs: [], bookmarks: tree.items, history: history.entries, limit: 6)
            check(list.count <= 6 && Set(list.map(\.id)).count == list.count, "bounded and unique")
            check(Set(list.map { bare($0.address) }).count == list.count, "no address twice")
            let words = bare(query).split(separator: " ")
            check(list.allSatisfy { item in words.allSatisfy { (item.title + " " + item.address).lowercased().contains($0) } }, "every word matches")
            // The same as looking at every page one by one, however the search takes its short cuts.
            let every = Set(history.entries.filter { entry in words.allSatisfy { bare(entry.address).contains($0) || entry.title.lowercased().contains($0) } }.map(\.address))
            let all = BrowserSuggestion.rank(query, tabs: [], bookmarks: [], history: history.entries, limit: 500)
            check(words.isEmpty ? all.isEmpty : Set(all.map(\.address)) == every, "finds every page for \(query): \(all.count) of \(every.count)")
            check(Array(all.prefix(3)) == BrowserSuggestion.rank(query, tabs: [], bookmarks: [], history: history.entries, limit: 3), "a short list is the start of the long one")
            // Letter after letter in one address bar, as against each text by itself.
            let index = BrowserSuggestion.Index(tabs: [], bookmarks: tree.items, history: history.entries)
            var typed = ""
            for letter in random.pick(["ab.com/1", "docs", "zz", "b com", "a.com/33"]) {
                typed.append(letter)
                check(index.rank(typed, limit: 5) == BrowserSuggestion.rank(typed, tabs: [], bookmarks: tree.items, history: history.entries, limit: 5), "typed on: \(typed)")
            }
        }
    }

    private static func bare(_ text: String) -> String {
        var text = text.lowercased()
        for start in ["https://", "http://", "www."] where text.hasPrefix(start) { text.removeFirst(start.count) }
        return text
    }

    static func suggestionRanking() {
        let session = UUID(), other = UUID(), now = Date(timeIntervalSince1970: 1_800_000_000)
        func visit(_ title: String, _ address: String, _ visits: Int, daysAgo: Double = 1, session at: UUID? = nil) -> HistoryEntry {
            HistoryEntry(title: title, address: address, date: now.addingTimeInterval(-daysAgo * 86_400), session: at ?? session, visits: visits)
        }
        func order(_ query: String, _ entries: [HistoryEntry], tabs: [BrowserSuggestion.OpenTab] = [], bookmarks: [BrowserBookmark] = []) -> [String] {
            BrowserSuggestion.Index(tabs: tabs, bookmarks: bookmarks, history: entries, session: session, now: now).rank(query).map(\.address)
        }
        let middle = visit("Plain", "https://a.com/swift", 900), word = visit("Learn Swift", "https://b.com/", 50), host = visit("Home", "https://swift.org/", 1, daysAgo: 300)
        check(order("swift", [middle, word, host]) == [host, word, middle].map(\.address), "host name, then a title's word, then the middle")
        check(order("sw", [visit("", "https://sw-old.com/", 40, daysAgo: 60), visit("", "https://sw-new.com/", 12), visit("", "https://sw-once.com/", 1)]) == ["https://sw-new.com/", "https://sw-old.com/", "https://sw-once.com/"], "often and lately")
        check(order("swift", [host, visit("Theirs", "https://swift.com/", 99, session: other)]) == [host.address], "never another session's visits")
        check(order("mail", [visit("", "https://xmail.com/", 90), visit("", "https://www.mail.com/", 1), visit("", "https://my.mail.net/", 1)]) == ["https://www.mail.com/", "https://my.mail.net/", "https://xmail.com/"], "a word of the host before the middle of one")
        check(order("https://www.swift.org/", [host]) == [host.address] && order("https://www.swift.org", [host]) == [host.address] && order("cafe grosse", [visit("Café Größe", "https://c.de/", 1)]).count == 1, "typed in full; accents")
        // One page under four addresses keeps the chip of its tab, its visits together and every title.
        let tab = UUID(), page = ["http://www.one.com/a/", "https://one.com/a", "http://one.com/a", "https://www.ONE.com/a/"]
        let merged = BrowserSuggestion.Index(tabs: [(id: tab, title: "Open", address: page[0])], bookmarks: [BrowserBookmark(title: "Kept", address: page[1], parent: nil)],
                                             history: [visit("Seen", page[2], 3), visit("Seen", page[3], 3), visit("Case", "https://one.com/A", 1)], now: now)
        check(merged.count == 2 && merged.rank("one").map(\.source) == [.tab(tab), .history] && merged.rank("kept").first?.source == .tab(tab) && merged.rank("seen").first?.address == page[0], "one row for one page")
        // Chosen before.
        var history = BrowsingHistory()
        for (title, address) in [("One", "https://github.com/one"), ("Two", "https://github.com/two"), ("Three", "https://github.com/three")] {
            for _ in 0..<(title == "Three" ? 1 : 9) { history.record(title: title, address: address, session: session, date: now) }
        }
        func first(_ text: String) -> String? { BrowserSuggestion.rank(text, tabs: [], bookmarks: [], history: history.entries).first?.title }
        check(first("git") != "Three" && history.choose(typed: " Git ", address: "http://www.github.com/three/", session: session), "a choice is noted at its page")
        check(first("git") == "Three" && first("gi") == "Three" && first("gith") != "Three", "it comes first for the same letters, and on the way to them")
        history.record(title: "Three", address: "https://github.com/three", session: session, date: now.addingTimeInterval(1))
        check(first("git") == "Three", "a visit keeps it")
        check((try? JSONDecoder().decode(BrowsingHistory.self, from: JSONEncoder().encode(history))) == history, "and it is saved")
        check(history.choose(typed: "git", address: "https://github.com/one", session: session) && first("git") == "One" && history.entries.filter { $0.typed != nil }.count == 1, "the last choice counts")
        check(!history.choose(typed: "git", address: "https://nowhere.com/", session: session) && !history.choose(typed: "git", address: "https://github.com/one", session: other), "only a page of this session")
        history.remove(session: session, since: nil)
        check(history.entries.isEmpty, "choices go with the history")
        let old = Data("[{\"id\":\"\(UUID().uuidString)\",\"title\":\"Old\",\"address\":\"https://old.com/\",\"date\":1,\"session\":\"\(session.uuidString)\",\"visits\":2}]".utf8)
        check((try? JSONDecoder().decode(BrowsingHistory.self, from: old))?.entries.first?.typed == nil && (try? JSONDecoder().decode(BrowsingHistory.self, from: old))?.entries.count == 1, "older history opens")
    }

    /// FM_BENCH=1: one keystroke with 200,000 visits, 5,000 bookmarks and 500 tabs.
    static func suggestionBench() {
        var random = Random(state: 7)
        let words = "news video garden world recipe music swift apple review weather travel market photo forum library history build house river mountain quick simple guide open source science".split(separator: " ").map(String.init)
        let hosts = (0..<9_000).map { random.pick(["www.", "", "m."]) + random.pick(words) + random.pick(words) + "\($0 % 700)." + random.pick(["com", "org", "net"]) }
        func title() -> String { (0..<random.int(3...8)).map { _ in random.pick(words) }.joined(separator: " ").capitalized }
        func address() -> String { "https://" + random.pick(hosts) + "/" + random.pick(words) + "/" + random.pick(words) + "-\(random.int(0...99_999_999))" }
        let session = UUID(), clock = ContinuousClock()
        let history = (0..<200_000).map { HistoryEntry(title: title(), address: address(), date: Date(timeIntervalSinceNow: -Double($0) * 60), session: session, visits: random.int(1...30)) }
        let bookmarks = (0..<5_000).map { _ in BrowserBookmark(title: title(), address: address(), parent: nil) }, tabs = (0..<500).map { _ in (id: UUID(), title: title(), address: address()) }
        var index: BrowserSuggestion.Index?, worst = Duration.zero, slowest = ""
        let built = clock.measure { index = BrowserSuggestion.Index(tabs: tabs, bookmarks: bookmarks, history: history, session: session) }
        for word in ["garden", "zzqx", "github.com/swift", "house river", "www.news", "ing"] {
            var typed = ""
            for letter in word { typed.append(letter); 
                let spent = clock.measure { _ = index?.rank(typed, limit: 7) }
                if spent > worst { worst = spent; slowest = typed }
            }
        }
        print("Suggestions, 200,000 visits: prepared in \(built), slowest keystroke \(worst) (\(slowest))")
    }

    // MARK: Decoding

    static func decodingFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let pieces = ["{", "}", "[", "]", "\"searchEngine\":", "\"Bing\"", "\"zoom\":", "999", "\"shortcuts\":", "[{\"keyword\":\"x\",\"name\":\"X\",\"template\":\"https://x.test/%s\"}]",
                      "\"size\":", "900", "\"lineSpacing\":", "-4", "\"concurrentDownloads\":", "-3", ",", "null", "\"https\":", "\"nope\"", "true"]
        for _ in 0..<cases {
            let text = "{" + (0..<random.int(0...8)).map { _ in random.pick(pieces) }.joined() + "}"
            if let value = try? JSONDecoder().decode(ReaderStyle.self, from: Data(text.utf8)) {
                check(ReaderStyle.sizes.contains(value.size) && (1.2...2.2).contains(value.lineSpacing), "bounded reader style")
            }
            if let list = try? JSONDecoder().decode([SearchShortcut].self, from: Data(("[" + text + "]").utf8)) {
                check(SearchShortcut.sanitized(list).allSatisfy(\.isValid), "valid shortcuts only")
            }
            _ = try? JSONDecoder().decode(BrowserSiteSettings.self, from: Data(text.utf8))
            _ = try? JSONDecoder().decode(BookmarkTree.self, from: Data(text.utf8))
            _ = try? JSONDecoder().decode(BrowsingHistory.self, from: Data(text.utf8))
        }
        let style = try! JSONDecoder().decode(ReaderStyle.self, from: Data("{\"size\":900,\"theme\":\"bogus\"}".utf8))
        check(style.size == ReaderStyle.sizes.upperBound && style.theme == .system, "partial reader style keeps defaults")
    }
}
