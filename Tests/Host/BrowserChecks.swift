// Host checks for the browser's pure rules (A09): address/shortcut parsing, link classification,
// failure responses, automatic HTTPS, settings resolution, residency, bar collapse, dialog gate,
// and seeded fuzzing of bookmarks (random operations against invariants), history and suggestions.
import Foundation
import Core

enum BrowserChecks {
    static func run(seed: UInt64, cases: Int) {
        inputExamples()
        inputFuzz(seed: seed, cases: max(5_000, cases / 5))
        linkExamples()
        linkFuzz(seed: seed &+ 1, cases: max(5_000, cases / 5))
        failureTable()
        httpsChecks(seed: seed &+ 2, cases: max(2_000, cases / 20))
        settingsChecks(seed: seed &+ 3, cases: max(2_000, cases / 20))
        residencyFuzz(seed: seed &+ 4, cases: max(2_000, cases / 20))
        barScrollFuzz(seed: seed &+ 5, cases: max(2_000, cases / 20))
        dialogGateChecks()
        bookmarkFuzz(seed: seed &+ 6, cases: max(400, cases / 100))
        historyFuzz(seed: seed &+ 7, cases: max(400, cases / 100))
        suggestionChecks(seed: seed &+ 8, cases: max(1_000, cases / 50))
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

    static func inputFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let alphabet = Array("ab yt w:/.%+?#@&=\\日本🔒\n\t-_~javscriptfle")
        for _ in 0..<cases {
            let text = String((0..<random.int(0...40)).map { _ in random.pick(alphabet) })
            switch BrowserInput.resolve(text, shortcuts: SearchShortcut.defaults) {
            case .address(let url)?, .shortcut(let url, _)?:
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
            if random.chance(50) { site.infinitePaging = random.chance(50) }
            if random.chance(50) { site.pullToRefresh = random.chance(50) }
            let paging = random.chance(50), refresh = random.chance(50)
            var tab = BrowserTabOptions()
            if random.chance(40) { tab.websiteMode = random.pick(BrowserWebsiteMode.allCases) }
            if random.chance(40) { tab.zoom = random.int(-50...500) }
            if random.chance(40) { tab.appearance = random.pick(BrowserAppearance.allCases) }
            let value = BrowserResolvedOptions(tab: tab, site: site, websiteMode: defaultMode, appearance: defaultAppearance,
                                               infinitePaging: paging, pullToRefresh: refresh)
            check(value.infinitePaging == (site.infinitePaging ?? paging) && value.pullToRefresh == (site.pullToRefresh ?? refresh), "a website's scrolling choices beat the browser's")
            check(value.requiresReload(from: value) == false, "nothing changed")
            if let data = try? JSONEncoder().encode(site) { check((try? JSONDecoder().decode(BrowserSiteSettings.self, from: data)) == site, "website settings survive saving") }
            check(value.websiteMode == (tab.websiteMode ?? site.websiteMode ?? defaultMode), "mode precedence")
            check(value.appearance == (tab.appearance ?? defaultAppearance), "appearance precedence")
            check(BrowserZoom.range.contains(value.zoom) && value.zoom == BrowserZoom.clamp(tab.zoom ?? site.zoom ?? 100), "zoom clamp and precedence")
            check(value.allowJavaScript == (site.allowJavaScript ?? true), "JavaScript precedence")
            check(site.normalized().normalized() == site.normalized(), "normalize is idempotent")
        }
    }

    static func residencyFuzz(seed: UInt64, cases: Int) {
        check(BrowserResidency.limit(physicalMemory: 16 * 1_073_741_824) == 12 && BrowserResidency.limit(physicalMemory: 8 * 1_073_741_824) == 8
              && BrowserResidency.limit(physicalMemory: 4 * 1_073_741_824) == 4, "resident limits")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let recency = Array(0..<random.int(0...30)).shuffled(using: &random)
            let pinned = Set(recency.filter { _ in random.chance(15) })
            let limit = random.int(0...14)
            let victims = BrowserResidency.victims(recency: recency, pinned: pinned, limit: limit)
            check(victims.allSatisfy { !pinned.contains($0) }, "pinned views stay")
            check(Set(victims).count == victims.count && victims.count <= max(0, recency.count - limit), "no extra victims")
            let unpinned = recency.filter { !pinned.contains($0) }
            check(victims == Array(unpinned.prefix(victims.count)), "oldest leave first")
            check(recency.count - victims.count <= limit || victims.count == unpinned.count, "down to the limit unless pinned")
        }
    }

    static func barScrollFuzz(seed: UInt64, cases: Int) {
        var bar = BrowserBarScroll()
        for step in 0..<20 {
            bar.update(offset: Double(step * 10), contentHeight: 5000, viewportHeight: 800, delta: 10, velocity: 200, time: Double(step) / 20)
        }
        check(bar.collapsed, "scrolling down collapses")
        for step in 0..<20 {
            bar.update(offset: Double(4200 - step), contentHeight: 5000, viewportHeight: 800, delta: -1, velocity: -50, time: Double(step) / 20)
        }
        check(bar.collapsed, "bottom and slow reverse movement keep the bars collapsed")
        bar.update(offset: 4100, contentHeight: 5000, viewportHeight: 800, delta: -33, velocity: -600, time: 2)
        check((0.30...0.33).contains(bar.visibility), "fast swipe partially reveals the bars")
        bar.update(offset: 4133, contentHeight: 5000, viewportHeight: 800, delta: 33, velocity: 300, time: 2.1)
        check(bar.collapsed, "reversing the swipe hides the bars again")
        bar.finish(cancelled: false)
        bar.begin(offset: 12)
        bar.update(offset: 0, contentHeight: 5000, viewportHeight: 800, delta: -12, velocity: -120, time: 3)
        let firstPull = bar.visibility
        check(firstPull > 0 && firstPull < 0.1, "arriving at the top reveals only the small overshoot")
        bar.update(offset: -7, contentHeight: 5000, viewportHeight: 800, delta: -30, velocity: -110, time: 3.1)
        check(bar.visibility > firstPull && bar.visibility < 0.5, "a slow pull progressively reveals the bars")
        bar.finish(cancelled: true)
        check(bar.collapsed, "cancelling a pull restores the starting position")
        bar.begin(offset: 0)
        bar.update(offset: -1, contentHeight: 5000, viewportHeight: 800, delta: -2, velocity: -100, time: 3.3)
        bar.finish(cancelled: false)
        check(bar.visibility == 1, "releasing a deliberate top pull settles the bars open")
        for step in 0...24 {
            bar.update(offset: Double(160 + step * 44), contentHeight: 5000, viewportHeight: 800,
                       delta: 44, velocity: 880, time: 4 + Double(step) / 20)
            if (3..<20).contains(step) { check(bar.collapsed, "brief fast reading keeps the bars collapsed") }
        }
        check(bar.visibility == 1, "sustained fast scrolling shows the bars")

        var short = BrowserBarScroll()
        short.update(offset: 200, contentHeight: 830, viewportHeight: 800, delta: 100, velocity: 880, time: 1)
        check(short.visibility == 1, "short pages never collapse")
        var random = Random(state: seed)
        var fuzz = BrowserBarScroll(), offset = 0.0
        for index in 0..<cases {
            let delta = Double(random.int(-60...80))
            offset = max(-50, min(6000, offset + delta))
            let before = fuzz.visibility
            let changed = fuzz.update(offset: offset, contentHeight: 6000, viewportHeight: 900,
                                      delta: delta, velocity: delta * 20, time: Double(index) / 60)
            check(changed == (before != fuzz.visibility), "change report")
            check((0...1).contains(fuzz.visibility), "chrome stays within its layout bounds")
            if offset <= 2 && delta < 0 { check(fuzz.visibility >= before, "a top pull only reveals the bars") }
            if random.chance(10) { fuzz.finish(cancelled: random.chance(10)); check(fuzz.visibility == 0 || fuzz.visibility == 1, "ends at a natural stop") }
        }
        check(!fuzz.update(offset: .nan, contentHeight: 1, viewportHeight: 1, delta: 1, velocity: 1, time: 0), "NaN ignored")
    }

    static func dialogGateChecks() {
        var gate = BrowserDialogGate()
        check(gate.next() == .show(offerBlock: false), "first dialog plain")
        check(gate.next() == .show(offerBlock: true), "second offers blocking")
        gate.block()
        check(gate.next() == .suppress, "blocked")
        gate.pageChanged()
        check(gate.next() == .show(offerBlock: false), "new page resets")
        for _ in 0..<60 { _ = gate.next() }
        check(gate.next() == .suppress && gate.shown == BrowserDialogGate.pageLimit, "page limit")
    }

    // MARK: Bookmarks

    static func bookmarkFuzz(seed: UInt64, cases: Int) {
        var tree = BookmarkTree()
        check(tree.consistencyProblem() == nil && tree.favorites.isEmpty, "empty tree")
        check((try? tree.remove(BookmarkTree.favoritesID)) == nil && (try? tree.move(BookmarkTree.favoritesID, to: nil)) == nil, "favorites protected")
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
                case 3: if let id = any.randomElement(using: &random) { _ = try? value.move(id, to: random.pick(folders), at: random.chance(50) ? random.int(-1...6) : nil) }
                case 4: if let id = any.randomElement(using: &random) { _ = try? value.remove(id) }
                case 5: if let id = any.randomElement(using: &random) { try? value.update(id, title: "renamed", address: random.chance(50) ? "https://d.com/" : nil) }
                case 6:
                    let parent = random.pick(folders), count = value.listed(in: parent).count
                    if count > 0 {
                        let offsets = IndexSet((0..<random.int(1...2)).map { _ in random.int(0...count - 1) })
                        let before = value.listed(in: parent).map(\.id)
                        let destination = random.int(0...count)
                        var expected = before.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
                        expected.insert(contentsOf: offsets.map { before[$0] }, at: destination - offsets.count { $0 < destination })
                        value.moveChildren(of: parent, from: offsets, to: destination)
                        check(value.listed(in: parent).map(\.id) == expected, "reorder matches the List move rule")
                    }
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
            if random.chance(20) { ids.append(BookmarkTree.favoritesID) }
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
            let words = query.lowercased().split(separator: " ")
            check(list.allSatisfy { item in words.allSatisfy { (item.title + item.address).lowercased().contains($0) } }, "every word matches")
        }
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
