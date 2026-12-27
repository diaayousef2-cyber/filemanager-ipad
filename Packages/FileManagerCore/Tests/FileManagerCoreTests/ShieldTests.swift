import XCTest
@testable import FileManagerCore

/// Filter-list compiler, WebKit regex subset and pop-up policy. The seeded fuzz and the bundled-list
/// corpus run in Tests/Host/ShieldChecks.swift; these pin the behavior the app relies on.
final class ShieldTests: XCTestCase {
    func testOverlappingNetworkRulesSurviveEachCategorySelection() throws {
        let filters = """
        ||ordinary-overlap.example^
        ||ordinary-overlap.example^
        ||priority-overlap.example^$important
        ||priority-overlap.example^$important
        @@||allowed-overlap.example^
        """
        let sources = ShieldListGroup.allCases.map { ShieldFilterSource(id: $0.rawValue, text: filters, group: $0) }
        for order in [sources, Array(sources.reversed())] {
            let compiled = ShieldFilterCompiler.compile(order)
            for group in ShieldListGroup.allCases {
                let chunks = try compiled.checkedContentRuleChunks(kinds: [.network(group)])
                XCTAssertEqual(chunks.map(\.kind), [.network(group)])
                let rules = try XCTUnwrap(chunks.first?.rules)
                XCTAssertEqual(rules.filter { $0.contains("ordinary-overlap") }.count, 1)
                XCTAssertEqual(rules.filter { $0.contains("priority-overlap") }.count, 1)
                XCTAssertEqual(rules.filter { $0.contains("allowed-overlap") }.count, 1)
                let exception = try XCTUnwrap(rules.firstIndex { $0.contains("allowed-overlap") })
                let priority = try XCTUnwrap(rules.firstIndex { $0.contains("priority-overlap") })
                XCTAssertGreaterThan(priority, exception)
            }
        }
    }

    func testFiniteRegexBoundsNeverBecomeOpenEnded() throws {
        for low in 0...18 {
            for high in 0...82 {
                let source = "aQ{\(low),\(high)}z"
                guard low <= high && high <= 16 else {
                    XCTAssertNil(WebKitRegex.convert(source), source)
                    continue
                }
                let filters = try XCTUnwrap(WebKitRegex.convert(source), source)
                let regex = try NSRegularExpression(pattern: "^(?:" + filters.joined(separator: "|") + ")$")
                for count in 0...18 {
                    let text = "a" + String(repeating: "Q", count: count) + "z"
                    XCTAssertEqual(regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
                                   (low...high).contains(count), "\(source), \(count)")
                }
            }
        }
        for source in ["aQ{3,}z", "aQ{0,}z", "aQ{64,}z"] { XCTAssertNotNil(WebKitRegex.convert(source), source) }
        for source in ["aQ{2,65}z", "aQ{2,066}z", "aQ{2,foo}z", "aQ{2,  }z"] { XCTAssertNil(WebKitRegex.convert(source), source) }
    }

    func testCompilerSplitsListsIntoValidWebKitDocuments() throws {
        let list = """
        ||ads.example^
        ||cdn.example/banner/*.gif$image,third-party
        @@||cdn.example/banner/ok.gif$image
        ||must.example^$important
        ##.generic-ad
        news.example##.promo
        news.example##+js(aopr, popunder)
        """
        let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "a", text: list)])
        let chunks = set.contentRuleChunks(maximumRules: 2_000)
        XCTAssertEqual(chunks.map(\.kind), [.network(.ads), .specificCosmetic], "network and cosmetic rules live in separate lists")
        let network = try XCTUnwrap(chunks.first?.rules)
        let exception = try XCTUnwrap(network.firstIndex { $0.contains("ignore-previous-rules") })
        let important = try XCTUnwrap(network.firstIndex { $0.contains("must") })
        XCTAssertLessThan(network.firstIndex { $0.contains("banner") }!, exception, "exceptions follow the rules they cancel")
        XCTAssertGreaterThan(important, exception, "important rules follow exceptions")
        for document in set.contentRuleChunks().map(\.document) {
            let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(document.utf8)) as? [[String: Any]])
            for rule in rules {
                let filter = try XCTUnwrap((rule["trigger"] as? [String: Any])?["url-filter"] as? String)
                XCTAssertTrue(WebKitRegex.isValid(filter), filter)
            }
        }
        XCTAssertEqual(set.pageRules.rules(for: "m.news.example").scriptlets, [ShieldScriptletCall(name: "abort-on-property-read", arguments: ["popunder"])])
        XCTAssertTrue(set.hosts.isListed("x.ads.example"))
    }

    func testManyBlockRulesShareExceptionsInEveryChunk() {
        let hosts = (0..<2_500).map { "||host\($0).example^" }.joined(separator: "\n")
        let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "big", text: hosts + "\n@@||host1.example/ok^")])
        let chunks = set.contentRuleChunks(maximumRules: 1_001)
        XCTAssertGreaterThan(chunks.count, 2)
        for chunk in chunks { XCTAssertTrue(chunk.rules.contains { $0.contains("ignore-previous-rules") }) }
        XCTAssertTrue(chunks.allSatisfy { $0.rules.count <= 1_001 })
    }

    func testRegexFiltersAndPatterns() {
        XCTAssertEqual(WebKitRegex.convert("^https?://[a-z]+\\.example/(ads|track)/"), ["^https?://[a-z]+\\.example/ads/", "^https?://[a-z]+\\.example/track/"])
        XCTAssertNil(WebKitRegex.convert("(?<=x)ads"))
        let pattern = ABPPattern("||example.com^*/ad.js|")!
        XCTAssertTrue(pattern.matches("https://cdn.example.com/x/ad.js"))
        XCTAssertFalse(pattern.matches("https://cdn.example.com/x/ad.json"))
        XCTAssertNotNil(pattern.webKitFilters())
    }

    func testExplicitPopupRulesUseInitiationPathAndScope() throws {
        let suffix = PublicSuffixList(text: "com")
        let opener = URL(string: "https://www.example.com/watch")!
        let start = URL(string: "https://redirect.com/start?random=1")!
        let another = URL(string: "https://redirect.com/start?random=2#x")!
        let end = URL(string: "https://redirect.com/landing")!
        var book = PopupRuleBook()
        let global = try XCTUnwrap(PopupRule(decision: .block, openerScope: nil, destination: start, matchPath: true))
        XCTAssertTrue(book.set(global))
        XCTAssertEqual(book.decision(opener: opener, destination: another, sites: suffix), .block)
        XCTAssertNil(book.decision(opener: opener, destination: end, sites: suffix))
        let site = try XCTUnwrap(PopupRule(decision: .allow, openerScope: .site("example.com"), destination: start, matchPath: false))
        XCTAssertTrue(book.set(site))
        XCTAssertEqual(book.decision(opener: opener, destination: another, sites: suffix), .allow)
        let page = try XCTUnwrap(PopupRule(decision: .block, openerScope: .page(host: "www.example.com", path: "/watch"), destination: start, matchPath: true))
        XCTAssertTrue(book.set(page))
        XCTAssertEqual(book.decision(opener: opener, destination: another, sites: suffix), .block)
        let saved = try JSONDecoder().decode(PopupRuleBook.self, from: JSONEncoder().encode(book))
        XCTAssertEqual(saved, book)
        XCTAssertTrue(book.set(page))
        XCTAssertEqual(saved, book, "No repeated write for identical rule")
        book.remove(page.id)
        XCTAssertEqual(book.decision(opener: opener, destination: another, sites: suffix), .allow)
    }

    func testMoreSpecificPopupHostsWinRegardlessOfInsertionOrderAndSurviveDeletion() throws {
        let suffix = PublicSuffixList(text: "com")
        let opener = URL(string: "https://www.example.com/watch")!
        let target = URL(string: "https://video.media.example.com/play?token=2")!
        let wide = try XCTUnwrap(PopupRule(decision: .block, openerScope: nil,
                                           destination: URL(string: "https://example.com/")!, matchPath: false))
        let narrow = try XCTUnwrap(PopupRule(decision: .allow, openerScope: nil,
                                             destination: URL(string: "https://media.example.com/")!, matchPath: false))
        for sequence in [[narrow, wide], [wide, narrow]] {
            var book = PopupRuleBook()
            for rule in sequence { XCTAssertTrue(book.set(rule)) }
            XCTAssertEqual(book.decision(opener: opener, destination: target, sites: suffix), .allow)
            var restored = try JSONDecoder().decode(PopupRuleBook.self, from: JSONEncoder().encode(book))
            XCTAssertEqual(restored.decision(opener: opener, destination: target, sites: suffix), .allow)
            restored.remove(narrow.id)
            XCTAssertEqual(restored.decision(opener: opener, destination: target, sites: suffix), .block)
            XCTAssertNil(restored.decision(opener: opener, destination: URL(string: "https://notexample.com/")!, sites: suffix))
        }
    }

    func testDamagedPopupRuleDoesNotDropItsNeighbors() throws {
        let destination = URL(string: "https://media.example.com/watch")!
        let rule = try XCTUnwrap(PopupRule(decision: .allow, openerScope: nil, destination: destination, matchPath: true))
        let valid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rule))
        let data = try JSONSerialization.data(withJSONObject: [NSNull(), ["decision": 17], valid])
        let book = try JSONDecoder().decode(PopupRuleBook.self, from: data)
        XCTAssertEqual(book.rules, [rule])
        XCTAssertEqual(book.decision(opener: nil, destination: destination, sites: PublicSuffixList(text: "com")), .allow)
    }

    func testPopupPolicyAndRateLimit() {
        let sites = PublicSuffixList(text: "com")
        var limiter = ShieldRateLimiter(capacity: 3, window: 10)
        func request(_ activation: ShieldActivation?, now: Double = 10) -> ShieldPolicy.PopupRequest {
            ShieldPolicy.PopupRequest(now: now, linkActivated: false, target: URL(string: "https://other.com/x"), openerSite: "site.com",
                                      activation: activation, listed: false, shieldsUp: true, blockPopups: true, sitePolicy: .automatic,
                                      openPopups: 0, recentlyBlocked: false)
        }
        let tap = ShieldActivation(time: 9.5, interactive: true, overlay: false, site: "site.com")
        XCTAssertEqual(ShieldPolicy.decide(request(nil), limiter: &limiter, sites: sites), .block(.notTapped))
        let outcomes = (0..<5).map { _ in ShieldPolicy.decide(request(tap), limiter: &limiter, sites: sites) }
        XCTAssertEqual(outcomes.filter { $0 == .allow(background: true) }.count, 3)
        XCTAssertEqual(outcomes.last, .block(.flood))
        XCTAssertTrue(limiter.available("site.com", now: 14), "tokens refill over the window")
    }

    // MARK: Scopes and personal rules

    func testScopeKeysAddressesAndCoverage() throws {
        let sites = PublicSuffixList(text: "com\nco.uk")
        let url = try XCTUnwrap(URL(string: "https://WWW.News.co.uk:8443/watch/a%20b?x=1#y"))
        let scopes = try XCTUnwrap(ShieldScope.scopes(for: url, sites: sites))
        XCTAssertEqual(scopes, [.site("news.co.uk"), .host("www.news.co.uk"), .page(host: "www.news.co.uk", path: "/watch/a%20b")])
        for scope in scopes + [.page(host: "a.com", path: "/videos/*")] { XCTAssertEqual(ShieldScope(key: scope.key), scope) }
        XCTAssertNil(ShieldScope(key: "a.com/x*y"), "a star only ends a prefix")
        XCTAssertNil(ShieldScope(key: "=Bad Host"))
        XCTAssertNil(ShieldScope.scopes(for: URL(string: "file:///x")!, sites: sites))
        XCTAssertTrue(ShieldScope.site("news.co.uk").covers(host: "m.news.co.uk", path: "/", sites: sites))
        XCTAssertFalse(ShieldScope.host("www.news.co.uk").covers(host: "m.news.co.uk", path: "/", sites: sites))
        XCTAssertTrue(ShieldScope.page(host: "a.com", path: "/v/*").covers(host: "a.com", path: "/v/12", sites: sites))
        XCTAssertFalse(ShieldScope.page(host: "a.com", path: "/v").covers(host: "a.com", path: "/v/12", sites: sites))
        let condition = try XCTUnwrap(ShieldScope.page(host: "a.com", path: "/watch(1)").webKitCondition)
        let regex = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(("{" + condition + "}").utf8)) as? [String: [String]])?["if-top-url"]?.first)
        XCTAssertTrue(WebKitRegex.isValid(regex), regex)
        XCTAssertEqual(regex, "^https?://a\\.com(:[0-9]+)?/watch\\(1\\)([?#].*)?$")
        let ordered = [ShieldScope.page(host: "a.com", path: "/w"), .page(host: "a.com", path: "/w/x*"), .site("a.com"), .page(host: "a.com", path: "/w*"), .host("a.com")].sorted()
        XCTAssertEqual(ordered.map(\.key), ["a.com", "=a.com", "a.com/w*", "a.com/w/x*", "a.com/w"], "exact pages beat prefixes, longer prefixes beat shorter")
    }

    func testSettingsResolveMostSpecificSwitchAndJoinRules() {
        let site = ShieldScope.site("a.com"), host = ShieldScope.host("www.a.com"), page = ShieldScope.page(host: "www.a.com", path: "/p")
        let effective = ShieldEffectiveSettings.resolve([
            (page, ShieldScopeSettings(ads: true, hide: ["#x"], fixes: ["set, a, false"])),
            (site, ShieldScopeSettings(ads: false, cosmetic: false, hide: ["#x", "#y"], show: [".ad"])),
            (host, ShieldScopeSettings(redirects: false, stealth: true, disabledFixes: ["aopr, x"]))
        ])
        XCTAssertTrue(effective.ads, "the page scope wins")
        XCTAssertEqual(effective.origins[.ads], page)
        XCTAssertFalse(effective.cosmetic)
        XCTAssertEqual(effective.origins[.cosmetic], site)
        XCTAssertFalse(effective.redirects)
        XCTAssertTrue(effective.stealth)
        XCTAssertTrue(effective.trackers && effective.malware && effective.overlays, "unset switches use the defaults")
        XCTAssertNil(effective.origins[.trackers])
        XCTAssertEqual(effective.hide, ["#x", "#y"])
        XCTAssertEqual(effective.show, [".ad"])
        XCTAssertEqual(effective.fixes, [ShieldScriptletCall(name: "set-constant", arguments: ["a", "false"])])
        XCTAssertEqual(effective.disabledFixes, [ShieldScriptletCall(name: "abort-on-property-read", arguments: ["x"]).key])
        var defaults = ShieldScopeSettings.defaults
        defaults.autoplay = false
        XCTAssertFalse(ShieldEffectiveSettings.resolve([], defaults: defaults).autoplay, "browser-wide defaults apply")
        XCTAssertTrue(ShieldEffectiveSettings.resolve([(site, ShieldScopeSettings(autoplay: true))], defaults: defaults).autoplay)
    }

    func testPersonalRuleValidationAndWebKitRules() throws {
        XCTAssertEqual(ShieldUserRules.requestPattern("Ads.Example.com"), "||ads.example.com^")
        XCTAssertEqual(ShieldUserRules.requestPattern("https://cdn.x.com/a.js?v=1#f"), "|https://cdn.x.com/a.js?v=1|")
        XCTAssertEqual(ShieldUserRules.requestPattern("||cdn.x.com/ads/*"), "||cdn.x.com/ads/*")
        XCTAssertNil(ShieldUserRules.requestPattern("*"))
        XCTAssertNil(ShieldUserRules.requestPattern("https://"))
        XCTAssertNil(ShieldUserRules.requestPattern("||x.com^$script"), "options are not part of a personal rule")
        XCTAssertEqual(ShieldUserRules.selector("  .ad > div "), ".ad > div")
        XCTAssertNil(ShieldUserRules.selector("div:has-text(x)"))
        XCTAssertEqual(ShieldUserRules.fix("##+js(set, adsBlocked, false)"), "set-constant, adsBlocked, false")
        XCTAssertEqual(ShieldUserRules.fix("aopr, \"a,b\""), "abort-on-property-read, \"a,b\"")
        XCTAssertNil(ShieldUserRules.fix("unknown-thing, x"))
        let rules = ShieldUserRules.exceptionRules([(.page(host: "a.com", path: "/p"), "||cdn.x.com^"), (.site("a.com"), "||cdn.x.com^")])
        XCTAssertEqual(rules.count, 2)
        for rule in rules + ShieldUserRules.personalRules(block: [(.host("a.com"), "||y.com^")], hide: [(.site("a.com"), ["#a", ".b"])]) {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rule.utf8)) as? [String: Any])
            let trigger = try XCTUnwrap(object["trigger"] as? [String: Any])
            XCTAssertTrue(WebKitRegex.isValid(try XCTUnwrap(trigger["url-filter"] as? String)))
            XCTAssertEqual(["if-domain", "if-top-url"].filter { trigger[$0] != nil }.count, 1, rule)
        }
    }

    func testShowableSelectorsKeepPseudoElementsLast() {
        let key = ShieldUserRules.showKey(".ad")
        XCTAssertEqual(key, ShieldUserRules.showKey(".ad"))
        XCTAssertNotEqual(key, ShieldUserRules.showKey(".ad2"))
        XCTAssertEqual(ShieldUserRules.showable(".ad", key: "k"), ".ad:not(:root[data-fm-show~=\"k\"] *)")
        XCTAssertEqual(ShieldUserRules.showable(".a::before", key: "k"), ".a:not(:root[data-fm-show~=\"k\"] *)::before")
        XCTAssertEqual(ShieldUserRules.showable("a[href=\"x::y\"]:after", key: "k"), "a[href=\"x::y\"]:not(:root[data-fm-show~=\"k\"] *):after")
        XCTAssertEqual(ShieldUserRules.showable("div:has(> .b)", key: "k"), "div:has(> .b):not(:root[data-fm-show~=\"k\"] *)")
        XCTAssertTrue(ShieldFilterCompiler.isPlainSelector(ShieldUserRules.showable("div.x > span", key: "s12ab")))
    }

    func testIncludesInlineInPlaceAndRefuseOtherFolders() {
        let text = "a\n!#if env_mobile\n!#include m.txt\n!#endif\n!#include ../x.txt\n!#include y.txt\nz"
        XCTAssertEqual(ShieldListIncludes.names(in: text), ["m.txt", "y.txt"])
        let inlined = ShieldListIncludes.inline(text) { ["m.txt": "M", "y.txt": "Y1\n!#include m.txt"][$0] }
        XCTAssertEqual(inlined.components(separatedBy: "\n").filter { !$0.hasPrefix("! ") && !$0.isEmpty },
                       ["a", "!#if env_mobile", "M", "!#endif", "!#include ../x.txt", "Y1", "M", "z"])
        // Byte-for-byte the bundling script's format (an unchanged update must hash the same).
        XCTAssertEqual(ShieldListIncludes.inline("a\n!#include x.txt\nb\n") { _ in "X" }, "a\n! >>> x.txt\nX\n! <<< x.txt\nb\n")
        XCTAssertEqual(ShieldListIncludes.inline("a\n!#include x.txt\nb\n") { ["x.txt": "X\n!#include y.txt", "y.txt": "Y"][$0] },
                       "a\n! >>> x.txt\nX\n! >>> y.txt\nY\n! <<< y.txt\n! <<< x.txt\nb\n", "nested sublists match the script too")
    }

    func testListGroupsUserExceptionsAndAdGuardScriptlets() throws {
        let set = ShieldFilterCompiler.compile([
            ShieldFilterSource(id: "ads", text: "||ads.example^\n||must.example^$important\n@@||ads.example/ok^", group: .ads),
            ShieldFilterSource(id: "privacy", text: "||track.example^", group: .trackers),
            ShieldFilterSource(id: "guard", text: "news.example#%#//scriptlet('set-constant', 'adsOn', 'false')\nnews.example#%#alert(1)", group: .ads)
        ])
        let user = ShieldUserRules.exceptionRules([(.site("news.example"), "||must.example^")])
        let chunks = set.contentRuleChunks(userExceptions: user)
        XCTAssertEqual(chunks.map(\.kind), [.network(.ads), .network(.trackers)])
        let ads = try XCTUnwrap(chunks.first?.rules)
        XCTAssertGreaterThan(ads.firstIndex(of: user[0])!, ads.firstIndex { $0.contains("must") }!, "personal allows follow important rules")
        XCTAssertTrue(chunks[1].rules.contains { $0.contains("ok") }, "every network list carries every exception")
        XCTAssertEqual(set.pageRules.rules(for: "news.example").scriptlets, [ShieldScriptletCall(name: "set-constant", arguments: ["adsOn", "false"])])
        XCTAssertEqual(set.statistics.unsupported, 1, "AdGuard code injection is never used")
    }

    func testAntiAdblockMethodsRoundTripAndLadder() {
        for method in ShieldAntiAdblockMethod.allCases {
            var settings = ShieldScopeSettings()
            method.apply(to: &settings)
            XCTAssertEqual(ShieldAntiAdblockMethod(ShieldEffectiveSettings.resolve([(.site("a.com"), settings)])), method, "\(method)")
            var effective = ShieldEffectiveSettings()
            method.apply(to: &effective)
            XCTAssertEqual(ShieldAntiAdblockMethod(effective), method)
        }
        XCTAssertEqual(ShieldAntiAdblockMethod(ShieldEffectiveSettings()), .standard, "the default is Standard")
        XCTAssertEqual(ShieldAntiAdblockMethod.standard.next(), .stealth)
        XCTAssertEqual(ShieldAntiAdblockMethod.standard.next(skipping: [.stealth, .cloak]), .stealthCloak)
        XCTAssertEqual(ShieldAntiAdblockMethod.off.next(), .standard, "Off escalates from the start")
        XCTAssertNil(ShieldAntiAdblockMethod.letAdsLoad.next())
        var walked: [ShieldAntiAdblockMethod] = [.standard], tried: Set<ShieldAntiAdblockMethod> = [.standard]
        while let next = walked.last!.next(skipping: tried) { walked.append(next); tried.insert(next) }
        XCTAssertEqual(walked, ShieldAntiAdblockMethod.ladder, "a wall walks every method once")
    }
}
