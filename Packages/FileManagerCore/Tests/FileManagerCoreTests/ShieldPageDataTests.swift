import XCTest
@testable import FileManagerCore

final class ShieldPageDataTests: XCTestCase {
    private let text = """
    ||ads.example^
    ||pop.example^$popup
    |https://win.example/open^$popup,domain=~safe.example
    @@||good.example^
    @@||plain.example^$generichide
    ##.ad-box
    ~news.example###top-ad
    news.example,~shop.news.example##+js(set, a.b, false)
    news.*##.site-ad
    news.example##.x:has-text(/ad\\d/)
    news.example##body:style(overflow: auto !important)
    news.example#@#+js(nowoif)
    ||bait.example/ads.js$script,redirect=noopjs
    """
    private func made() -> ShieldPageData { ShieldPageData(ShieldFilterCompiler.compile([ShieldFilterSource(id: "a", text: text)])) }

    func testPlainHostPopupScopesSurviveCacheWithoutBecomingGlobal() throws {
        let text = """
        ||listed.example^$popup
        @@||listed.example^$popup,domain=portal.example|~shop.portal.example
        ||limited.example^$popup,domain=~portal.example
        ||ordinary.example^$domain=~portal.example
        ||except.example^
        @@||except.example^$domain=~portal.example
        ||document.example^
        @@||document.example^$document,domain=~portal.example
        """
        let rules = ShieldFilterCompiler.compile([ShieldFilterSource(id: "scopes", text: text)])
        XCTAssertTrue(rules.siteExceptions.isEmpty, "A document rule with an excluded opener isn't a site-wide exemption")
        let page = ShieldPageData(rules)
        let cached = try XCTUnwrap(ShieldPageData(file: page.file(key: "scopes"), key: "scopes"))
        for index in [page.hosts, cached.hosts] {
            func blocked(_ host: String, from opener: String) throws -> Bool {
                index.blocksPopup(try XCTUnwrap(URL(string: "https://" + host + "/article")), openerHost: opener)
            }
            XCTAssertFalse(try blocked("sub.listed.example", from: "www.portal.example"))
            XCTAssertTrue(try blocked("listed.example", from: "shop.portal.example"))
            XCTAssertTrue(try blocked("listed.example", from: "unrelated.example"))
            for host in ["limited.example", "ordinary.example"] {
                XCTAssertFalse(try blocked(host, from: "www.portal.example"))
                XCTAssertTrue(try blocked(host, from: "unrelated.example"))
                XCTAssertFalse(index.isListed(host), "A scoped block isn't an unconditional listing")
            }
            for host in ["except.example", "document.example"] {
                XCTAssertTrue(try blocked(host, from: "www.portal.example"))
                XCTAssertFalse(try blocked(host, from: "unrelated.example"))
            }
        }
    }

    func testReadsWhatWasWritten() throws {
        let one = made(), file = one.file(key: "k1"), two = try XCTUnwrap(ShieldPageData(file: file, key: "k1"))
        XCTAssertEqual(two.statistics, one.statistics)
        for host in ["news.example", "shop.news.example", "news.other", "plain.example", "x.org"] {
            XCTAssertEqual(two.pageRules.rules(for: host, sites: .minimal), one.pageRules.rules(for: host, sites: .minimal), host)
            XCTAssertEqual(two.genericIndex.selectors(for: [".ad-box", "#top-ad"], host: host), one.genericIndex.selectors(for: [".ad-box", "#top-ad"], host: host), host)
        }
        XCTAssertFalse(two.pageRules.rules(for: "news.example").scriptlets.isEmpty)
        for host in ["ads.example", "good.example"] { XCTAssertEqual(two.hosts.isListed(host), one.hosts.isListed(host)) }
        for (address, opener) in [("https://pop.example/", "a.org"), ("https://win.example/open", "a.org"), ("https://win.example/open", "safe.example")] {
            XCTAssertEqual(two.hosts.blocksPopup(URL(string: address)!, openerHost: opener), one.hosts.blocksPopup(URL(string: address)!, openerHost: opener), address + opener)
        }
        XCTAssertNil(ShieldPageData(file: file, key: "k2"), "of other lists")
    }

    func testADamagedFileIsNoData() {
        let file = made().file(key: "k")
        XCTAssertNil(ShieldPageData(file: Data(), key: "k"))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<600 {
            var bytes = [UInt8](file)
            let at = Int.random(in: 0..<bytes.count, using: &random)
            if Bool.random(using: &random) { bytes[at] ^= UInt8.random(in: 1...255, using: &random) } else { bytes.removeLast(at + 1) }
            XCTAssertNil(ShieldPageData(file: Data(bytes), key: "k"))
        }
    }

    /// `/\d+/` in a list means digits, and what the editor shows reads back as the same rule.
    func testArgumentsKeepTheirBackslashes() {
        func arguments(_ text: String) -> [String]? { ShieldFilterCompiler.scriptletCall(Substring(text))?.arguments }
        XCTAssertEqual(arguments(#"nostif, /a\d+\.js/, 100"#), [#"/a\d+\.js/"#, "100"])
        XCTAssertEqual(arguments(#"aeld, click, /.{2\,5}/"#), ["click", "/.{2,5}/"])
        XCTAssertEqual(arguments(#"nostif, '{e(n,t,r)}', 30000"#), ["{e(n,t,r)}", "30000"])
        XCTAssertEqual(arguments(#"acs, x, 'a' + b"#), ["x", "'a' + b"])
        XCTAssertEqual(arguments(#"rpnt, script, "say \"a, b\"""#), ["script", #"say "a, b""#])
        XCTAssertNil(ShieldFilterCompiler.scriptletCall("replace-fetch-response, a, b", trusted: false), "free text only from trusted lists, whatever it is called")
        XCTAssertEqual(arguments("json-prune, a, , propsToMatch, /x"), ["a", "", "propsToMatch", "/x"])
        for text in [#"nostif, /a\d+\.js/, 100"#, #"aeld, click, /.{2\,5}/"#, #"set, a, '""'"#, #"rpnt, script, '"a", b', `it's "x", y`"#, #"trusted-rpfr, '"ads"', x, player?"#] {
            let call = ShieldFilterCompiler.scriptletCall(Substring(text))
            XCTAssertEqual(call.flatMap { ShieldFilterCompiler.scriptletCall(Substring($0.text)) }, call, text)
        }
    }
}
