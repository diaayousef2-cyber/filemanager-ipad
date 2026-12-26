// Host checks for the browser shield core: WebKit regex subset, ABP pattern semantics (differential
// against the emitted WebKit filters), regular-expression filter conversion, the list compiler on the
// bundled corpus and on random input, public suffixes, and the pop-up and redirect policy.
import Foundation
import Core

enum ShieldChecks {
    static func run(seed: UInt64, cases: Int) {
        regexExamples()
        patternExamples()
        patternDifferential(seed: seed, cases: cases / 5)
        regexConversion(seed: seed &+ 1, cases: cases / 5)
        compilerExamples()
        compilerFuzz(seed: seed &+ 2, cases: max(200, cases / 50))
        suffixChecks()
        policyChecks(seed: seed &+ 3, cases: cases)
        rulesChecks(seed: seed &+ 4, cases: max(2_000, cases / 5))
        corpus()
    }

    // MARK: Personal rules, scopes and includes

    static func rulesChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let sites = PublicSuffixList(text: "com\nco.uk\nnet\norg\ngithub.io")
        let hosts = ["a.com", "www.a.com", "m.news.co.uk", "x.github.io", "127.0.0.1", "localhost", "sub.sub.b.net", "A.Com", "bad host", "", "a..com", "é.com"]
        let paths = ["/", "/watch", "/watch/12", "/a%20b", "/x?y", "/p*", "/q\"", "/very/long/" + String(repeating: "x", count: 600), "/(x)", "/[x]", "/+$^"]
        for _ in 0..<cases {
            // Scopes from addresses: keys round-trip, conditions are valid WebKit and cover the page.
            let host = random.pick(hosts), path = random.pick(paths), query = random.chance(30) ? "?a=1#f" : ""
            if let url = URL(string: "http\(random.chance(50) ? "s" : "")://" + host + path + query), let scopes = ShieldScope.scopes(for: url, sites: sites) {
                check(scopes.count >= 2 && scopes.count <= 3, "scope count for \(url)")
                let pagePath = ShieldScope.pagePath(url) ?? "/"
                for scope in scopes {
                    check(ShieldScope(key: scope.key) == scope, "scope key round trip: \(scope.key)")
                    check(scope.covers(host: scopes[1].host, path: pagePath, sites: sites), "a page's scopes cover it: \(scope.key)")
                    if let condition = scope.webKitCondition {
                        let parsed = (try? JSONSerialization.jsonObject(with: Data(("{" + condition + "}").utf8))) as? [String: [String]]
                        check(parsed?.count == 1, "condition JSON: \(condition)")
                        if let pattern = parsed?["if-top-url"]?.first { check(WebKitRegex.isValid(pattern), "top-url regex: \(pattern)") }
                        for domain in parsed?["if-domain"] ?? [] { check(ShieldDomain.isValidName(Substring(domain.hasPrefix("*") ? String(domain.dropFirst()) : domain)), "domain: \(domain)") }
                    } else { check(false, "no WebKit condition for \(scope.key)") }
                }
            }
            // Arbitrary keys never crash and only valid ones parse.
            var key = ""
            for _ in 0..<random.int(0...6) { key += random.pick(["=", "a", ".", "com", "/", "*", "x", "\"", " ", "%", "Z", "-"]) }
            if let scope = ShieldScope(key: key) { check(scope.key == key, "parsed key is canonical: \(key)") }
            // Personal inputs: valid outputs are canonical (validating again keeps them) and compile to valid rules.
            var input = ""
            for _ in 0..<random.int(1...8) {
                input += random.pick(["||", "|", "^", "*", "$", "ads", ".", "example", "com", "https://", "/", "?", "#", "a", " ", ",", ":", "(", ")", "[", "]", "\"", ">", "set", "aopr"])
            }
            if let pattern = ShieldUserRules.requestPattern(input) {
                check(ShieldUserRules.requestPattern(pattern) == pattern, "request pattern is canonical: \(input) → \(pattern)")
                let scope = random.pick([ShieldScope.site("a.com"), .host("www.a.com"), .page(host: "a.com", path: "/w"), .page(host: "a.com", path: "/w/*")])
                for rule in ShieldUserRules.exceptionRules([(scope, pattern)]) + ShieldUserRules.personalRules(block: [(scope, pattern)], hide: []) {
                    let object = (try? JSONSerialization.jsonObject(with: Data(rule.utf8))) as? [String: Any]
                    let filter = (object?["trigger"] as? [String: Any])?["url-filter"] as? String
                    check(filter.map(WebKitRegex.isValid) == true && filter.map(WebKitRegex.matchesEverything) == false, "personal rule: \(rule)")
                }
            }
            if let selector = ShieldUserRules.selector(input) {
                check(ShieldUserRules.selector(selector) == selector, "selector canonical: \(selector)")
                let showable = ShieldUserRules.showable(selector, key: ShieldUserRules.showKey(selector))
                check(ShieldFilterCompiler.isPlainSelector(showable), "showable selector stays plain CSS: \(showable)")
            }
            if let fix = ShieldUserRules.fix(input) { check(ShieldUserRules.fix(fix) == fix, "fix canonical: \(input) → \(fix)") }
        }
        // Resolution: each switch takes the most specific layer that sets it, else the default.
        let fields = ShieldEffectiveSettings.Switch.allCases.filter { $0 != .popups }
        let scopes = [ShieldScope.site("a.com"), .host("www.a.com"), .page(host: "www.a.com", path: "/w*"), .page(host: "www.a.com", path: "/w/1")]
        for _ in 0..<cases / 4 {
            var layers: [(ShieldScope, ShieldScopeSettings)] = []
            for scope in scopes where random.chance(70) {
                var settings = ShieldScopeSettings()
                for field in fields where random.chance(30) { settings.set(field, random.chance(50)) }
                layers.append((scope, settings))
            }
            let shuffled = layers.sorted { _, _ in random.chance(50) }
            let effective = ShieldEffectiveSettings.resolve(shuffled)
            for field in fields {
                let expected = layers.last { $0.1.value(field) != nil }.flatMap { $0.1.value(field) } ?? ShieldScopeSettings.defaults.value(field)!
                check(effective.value(field) == expected, "resolve \(field): \(effective.value(field)) != \(expected)")
            }
        }
        // Includes: arbitrary directives never escape the folder and inlining never loses ordinary lines.
        for _ in 0..<cases / 4 {
            var lines: [String] = []
            for _ in 0..<random.int(1...12) {
                lines.append(random.chance(40) ? "!#include " + random.pick(["a.txt", "../x.txt", "b.txt", "/etc/passwd", ".hidden", "c d.txt", "a.txt"]) : random.pick(["||x.com^", "##.ad", "! comment", "!#if env_safari", "!#endif"]))
            }
            let text = lines.joined(separator: "\n")
            let names = ShieldListIncludes.names(in: text)
            check(names.allSatisfy { ShieldListIncludes.isValidName($0) && !$0.contains("/") }, "include names: \(names)")
            let inlined = ShieldListIncludes.inline(text) { $0 == "a.txt" ? "||a-inc.com^\n!#include b.txt" : $0 == "b.txt" ? "##.b-inc" : nil }
            for line in lines where !line.hasPrefix("!#include ") { check(inlined.contains(line), "inlined text keeps \(line)") }
        }
    }
    

    // MARK: WebKit regex subset

    static func regexExamples() {
        for valid in ["^https?://", "ads", "a.*b", "[a-z0-9]+", "(ab)+c?", "x\\{", "[^a-zA-Z0-9_.%-]", "\\.js$", "^[a-z][a-z0-9.+-]*://+([^/:?#]*\\.)?doubleclick\\.net[/:]"] {
            check(WebKitRegex.isValid(valid), "valid WebKit filter rejected: \(valid)")
        }
        for invalid in ["", "a{2}", "a|b", "(?:a)", "\\d", "a^b", "a$b", "*a", "a**", "()", "[]", "[z-a]", "é", "(a", "a)", "]", "a\\", "(a$)"] {
            check(!WebKitRegex.isValid(invalid), "invalid WebKit filter accepted: \(invalid)")
        }
        check(WebKitRegex.matchesEverything(".*"), ".* matches everything")
        check(WebKitRegex.matchesEverything("a*"), "a nullable filter matches everything")
        check(WebKitRegex.matchesEverything("^(ab)?"), "an anchored nullable filter matches everything")
        check(!WebKitRegex.matchesEverything("^$"), "^$ matches only the empty URL")
        check(!WebKitRegex.matchesEverything("ads"), "a literal does not match everything")
        check(WebKitRegex.convert("a|b") == ["a", "b"], "alternation expands: \(WebKitRegex.convert("a|b") ?? [])")
        check(WebKitRegex.convert("x(?:ab|cd)y") == ["xaby", "xcdy"], "group alternation expands")
        check(WebKitRegex.convert("\\d{2,3}") == ["[0-9][0-9][0-9]?"], "counted repetition expands: \(WebKitRegex.convert("\\d{2,3}") ?? [])")
        check(WebKitRegex.convert("a(?=b)") == nil, "lookahead unsupported")
        check(WebKitRegex.convert("(a|b)+") == nil, "repeated alternation unsupported")
        check(WebKitRegex.convert(".*") == nil, "an everything filter is refused")
    }

    // MARK: ABP patterns

    static func patternExamples() {
        func matches(_ pattern: String, _ url: String) -> Bool { ABPPattern(Substring(pattern))?.matches(url) ?? false }
        check(matches("||example.com^", "https://example.com/"), "||host^ matches the host")
        check(matches("||example.com^", "https://ads.example.com:8080/x"), "||host^ matches a subdomain and port")
        check(!matches("||example.com^", "https://badexample.com/"), "||host^ needs a label boundary")
        check(!matches("||example.com^", "https://example.com.evil.net/"), "^ is not a dot")
        check(!matches("||example.com^", "https://other.net/?u=https://example.com/"), "|| anchors to the request host only")
        check(matches("/ads/banner^", "https://a.com/ads/banner"), "^ matches the end")
        check(matches("/ads/banner^", "https://a.com/ads/banner?x"), "^ matches a separator")
        check(!matches("/ads/banner^", "https://a.com/ads/banner2"), "^ is not a letter or digit")
        check(matches("|https://ads.", "https://ads.example.com/"), "| anchors the start")
        check(!matches("|https://ads.", "http://x.com/https://ads."), "| is only the start")
        check(matches(".swf|", "https://a.com/x.swf"), "end anchor")
        check(!matches(".swf|", "https://a.com/x.swf?x"), "end anchor needs the end")
        check(matches("ad*banner", "https://a.com/ad-123-banner"), "wildcard")
        check(matches("AdBanner", "https://a.com/adbanner"), "case-insensitive by default")
        check(ABPPattern("AdBanner", matchCase: true)?.matches("https://a.com/adbanner") == false, "match-case")
        check(ABPPattern("||ads.example.com^")?.plainHost == "ads.example.com", "plain host")
        check(ABPPattern("||ads.example.com/x")?.plainHost == nil, "a path is not a plain host")
        check(ABPPattern("*") == nil && ABPPattern("^") == nil && ABPPattern("||") == nil, "empty patterns are rejected")
        check(ABPPattern("|https://")?.isBroad == true, "a scheme-only pattern is broad")
        check(ABPPattern("||a.com^")?.isBroad == false, "a host pattern is not broad")
    }

    static let schemes = ["https", "http", "wss"]
    static let hosts = ["example.com", "ads.example.com", "a.b.c.example.co.uk", "cdn-1.net", "x.io", "example.com.evil.net", "127.0.0.1"]
    static let pathPieces = ["/", "ads", "/ads/", "banner", "-", "_", ".", "%20", "?", "&", "=", "x", "1", "AD", "js", "#", ":", "~", "/b^", "*"]

    static func randomURL(_ random: inout Random) -> String {
        var url = random.pick(schemes) + "://" + random.pick(hosts)
        if random.chance(15) { url += ":" + String(random.int(1...65_535)) }
        url += "/"
        for _ in 0..<random.int(0...8) { url += random.pick(pathPieces).replacingOccurrences(of: "^", with: "").replacingOccurrences(of: "*", with: "") }
        return url
    }

    static func randomPattern(_ random: inout Random) -> String {
        var text = ""
        switch random.int(0...3) {
        case 0: text = "||" + random.pick(["example.com", "ads.", "example", "b.c", "cdn-1.net", "x.io", "co.uk"]) + (random.chance(60) ? "^" : "")
        case 1: text = "|" + random.pick(["https://", "http://ads", "wss:"])
        default: break
        }
        for _ in 0..<random.int(0...5) { text += random.pick(pathPieces + ["*", "^", "*", "^"]) }
        if random.chance(15) { text += "|" }
        return text
    }

    /// The emitted WebKit filters must accept exactly the URLs the ABP matcher accepts.
    static func patternDifferential(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        var compared = 0
        for _ in 0..<cases {
            let text = randomPattern(&random)
            let matchCase = random.chance(10)
            guard let pattern = ABPPattern(Substring(text), matchCase: matchCase) else { continue }
            guard let filters = pattern.webKitFilters() else { continue }
            let expressions = filters.compactMap { try? NSRegularExpression(pattern: $0, options: matchCase ? [] : [.caseInsensitive]) }
            check(expressions.count == filters.count, "emitted filter does not compile: \(filters)")
            for filter in filters { check(WebKitRegex.isValid(filter), "emitted filter invalid: \(filter) from \(text)") }
            for _ in 0..<8 {
                let url = randomURL(&random)
                let range = NSRange(url.startIndex..., in: url)
                let regex = expressions.contains { $0.firstMatch(in: url, range: range) != nil }
                if pattern.matches(url) != regex {
                    check(false, "pattern \(text) vs filters \(filters) disagree on \(url): matcher \(pattern.matches(url))")
                }
                compared += 1
            }
        }
        check(compared > cases, "differential compared too few URLs: \(compared)")
    }

    // MARK: Regular-expression filters

    static func regexConversion(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let atoms = ["a", "b", "x", ".", "\\.", "\\d", "\\w", "[a-c]", "[^/]", "/", "-", "(?:ab|cd)", "(a|b)", "(x)", "\\/", "%", "_", "1"]
        let quantifiers = ["", "", "", "*", "+", "?", "{2}", "{1,3}", "{2,}", "*?"]
        var converted = 0
        for _ in 0..<cases {
            var source = random.chance(30) ? "^" : ""
            for _ in 0..<random.int(1...6) { source += random.pick(atoms) + random.pick(quantifiers) }
            if random.chance(20) { source += "|" + random.pick(atoms) }
            if random.chance(20) { source += "$" }
            guard let original = try? NSRegularExpression(pattern: source, options: [.caseInsensitive]) else { continue }
            guard let filters = WebKitRegex.convert(source) else { continue }
            converted += 1
            let expressions = filters.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
            check(expressions.count == filters.count && filters.allSatisfy(WebKitRegex.isValid), "converted filter invalid: \(source) → \(filters)")
            for _ in 0..<8 {
                let url = randomURL(&random)
                let range = NSRange(url.startIndex..., in: url)
                let expected = original.firstMatch(in: url, range: range) != nil
                let actual = expressions.contains { $0.firstMatch(in: url, range: range) != nil }
                if expected != actual { check(false, "regex \(source) → \(filters) disagree on \(url): expected \(expected)") }
            }
        }
        check(converted > cases / 10, "too few regular expressions converted: \(converted)")
    }

    // MARK: Compiler

    static func rules(_ document: String) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: Data(document.utf8))) as? [[String: Any]] ?? []
    }

    static func validate(_ set: ShieldRuleSet, context: String) {
        let documents = set.contentRuleChunks().map(\.document)
        for document in documents {
            let parsed = rules(document)
            check(!parsed.isEmpty, "\(context): empty or invalid JSON document")
            check(parsed.count <= 150_000, "\(context): document over WebKit's rule limit (\(parsed.count))")
            for rule in parsed {
                guard let trigger = rule["trigger"] as? [String: Any], let filter = trigger["url-filter"] as? String else {
                    check(false, "\(context): rule without url-filter"); continue
                }
                check(WebKitRegex.isValid(filter), "\(context): invalid url-filter \(filter)")
                let conditions = ["if-domain", "unless-domain", "if-top-url", "unless-top-url"].filter { trigger[$0] != nil }
                check(conditions.count <= 1, "\(context): a trigger has more than one condition")
                for key in ["if-domain", "unless-domain"] {
                    for domain in trigger[key] as? [String] ?? [] {
                        check(domain.hasPrefix("*") && domain.dropFirst().allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") },
                              "\(context): bad domain \(domain)")
                    }
                }
                if let action = rule["action"] as? [String: Any], action["type"] as? String == "block", conditions.isEmpty,
                   trigger["resource-type"] == nil, trigger["load-type"] == nil {
                    check(!WebKitRegex.matchesEverything(filter), "\(context): unrestricted rule blocks everything: \(filter)")
                }
            }
        }
    }

    static func compilerExamples() {
        let list = """
        [Adblock Plus 2.0]
        ! comment
        ||ads.example.com^
        ||tracker.example.net^$third-party
        /banner/*/img^$image,domain=news.com|~sports.news.com
        @@||ads.example.com/allowed.js$script
        ||popunder.example^$popup
        @@/allowed-window/*$popup
        ##.ad-banner
        news.com##.sponsored
        ~shop.news.com,news.com##.promo
        news.com#@#.ad-banner
        news.com##+js(set, adsBlocked, false)
        news.com##+js(nowoif)
        news.com##.story:has-text(Sponsored)
        news.com#@#+js(nowoif)
        ||bad.example^$badfilter
        ||bad.example^
        !#if ext_ublock
        ||ublock-only.example^
        !#endif
        !#if env_chromium
        ||chromium-only.example^
        !#endif
        example.org#$#body { color: red }
        example.org#%#alert(1)
        ##a[href^="javascript:"]
        ##div:has(> div:has(> .x))
        ||everything^$csp=script-src 'none'
        /regex-(ads|track)/$script
        """
        let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "test", text: list)])
        validate(set, context: "examples")
        check(set.hosts.isListed("ads.example.com") && set.hosts.isListed("x.ads.example.com"), "plain host listed")
        check(set.hosts.isListed("ublock-only.example"), "!#if ext_ublock is true")
        check(!set.hosts.isListed("chromium-only.example"), "!#if env_chromium is false")
        check(!set.hosts.isListed("bad.example"), "badfilter removes its filter")
        check(set.hosts.blocksPopup(URL(string: "https://popunder.example/x")!, openerHost: "news.com"), "$popup host")
        let page = set.pageRules.rules(for: "www.news.com")
        check(page.scriptlets.contains(ShieldScriptletCall(name: "set-constant", arguments: ["adsBlocked", "false"])), "scriptlet with alias and arguments")
        check(!page.scriptlets.contains { $0.name == "prevent-window-open" }, "scriptlet exception")
        check(page.procedural == [".story:has-text(Sponsored)"], "procedural filter: \(page.procedural)")
        check(set.pageRules.rules(for: "other.com").isEmpty, "page rules are per site")
        let selectors = set.cosmeticSelectors
        check(selectors.contains(".sponsored") && selectors.contains("a[href^=\"javascript:\"]"), "cosmetic selectors: \(selectors)")
        check(!selectors.contains(".ad-banner"), "class-only generic selectors are not given to WebKit")
        check(!selectors.contains("div:has(> div:has(> .x))"), "nested :has is refused")
        check(!selectors.contains(".promo"), "an exclusion inside an inclusion is refused")
        check(set.genericIndex.selectors(for: [".ad-banner", ".unrelated"], host: "other.com") == [".ad-banner"], "generic index finds a used class")
        check(set.genericIndex.selectors(for: [".ad-banner"], host: "www.news.com").isEmpty, "a cosmetic exception excludes its domain")
        check(set.genericIndex.selectors(for: [".missing"], host: "other.com").isEmpty, "unused names hide nothing")
        let json = set.contentRuleChunks().map(\.document).joined()
        check(!json.contains("color: red") && !json.contains("alert(1)"), "list-supplied CSS and JavaScript are never emitted")
        check(!json.contains("everything"), "unsupported options drop the rule")
        check(json.contains("regex-ads") && json.contains("regex-track"), "regex alternation expands")
        check(set.statistics.badfiltered == 1, "badfilter counted")
        check(!json.contains("allowed-window"), "a pop-up exception is not a general exception")
        auditExamples()
        pageRuleExamples()
    }

    /// What the page runs because WebKit's lists cannot say it: `site.*` names, `:style()`, stand-in resources and
    /// trusted scriptlets; and a site's own bait files, which load.
    static func pageRuleExamples() {
        let list = """
        video.*##+js(set, adsBlocked, false)
        video.*,~video.example##.promo
        news.com,video.*##.banner-top
        video.*#@#.kept
        video.*##.kept
        ~video.*##.generic-ad
        news.com##body:style(overflow: auto !important; position: static !important)
        news.com##.x:style(background: url(https://evil.test/))
        news.com##.y:style(color: red } body { display: none)
        news.com##.z:has-text(ad):style(height: 0)
        news.com##.lock:remove-class(lock)
        ||sdk.example/ima3.js$script,redirect=google-ima.js:5
        *$script,redirect-rule=noopjs,domain=video.*
        ||cdn.example/x.js$script,xhr,redirect-rule=noopjs,domain=news.com
        ||entity.example^$script,domain=video.*
        ||mixed.example^$script,domain=video.*|news.com
        news.com##+js(trusted-set, premium, json:true)
        news.com##+js(rpnt, script, adblock, x)
        news.com##+js(prevent-fetch, /ads/, <b>text</b>)
        news.com##+js(prevent-fetch, /bait/, length:2000)
        """
        let sites = PublicSuffixList(text: "com\nco.uk\nexample\nuk")
        let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "test", text: list)])
        validate(set, context: "page rules")
        let uk = set.pageRules.rules(for: "www.video.co.uk", sites: sites)
        check(uk.scriptlets == [ShieldScriptletCall(name: "set-constant", arguments: ["adsBlocked", "false"])], "site.* matches under any public suffix: \(uk.scriptlets)")
        check(uk.hidden == [".promo", ".banner-top"], "site.* hiding, less its exceptions: \(uk.hidden)")
        check(set.pageRules.rules(for: "video.example", sites: sites).hidden == [".banner-top"], "an exclusion beats site.*")
        check(set.pageRules.rules(for: "video.evil.com", sites: sites).isEmpty && set.pageRules.rules(for: "notvideo.com", sites: sites).isEmpty, "only the site's own name counts")
        check(ShieldDomain.entities(of: "a.b.video.co.uk", sites: sites) == ["a.b.video.*", "b.video.*", "video.*"] && ShieldDomain.entities(of: "co.uk", sites: sites).isEmpty, "names under any suffix")
        let news = set.pageRules.rules(for: "news.com", sites: sites)
        check(news.styles == [ShieldStyleRule(selector: "body", declarations: "overflow: auto !important; position: static !important")], ":style() on plain CSS, never an address or a second rule: \(news.styles)")
        check(news.procedural.contains(".z:has-text(ad):style(height: 0)") && news.procedural.contains(".lock:remove-class(lock)"), "new operators run in the page: \(news.procedural)")
        check(news.scriptlets.contains { $0.name == "set-value" } && news.scriptlets.contains { $0.name == "replace-node-text" }, "trusted scriptlets from a trusted list")
        check(news.redirects.contains { $0.resource == "noopjs" && $0.kinds == "sx" && $0.pattern.contains("cdn") }, "redirect-rule: \(news.redirects)")
        check(set.pageRules.rules(for: "other.com", sites: sites).redirects.map(\.resource) == ["google-ima.js"], "a generic redirect everywhere")
        let json = set.contentRuleChunks().map(\.document).joined()
        check(json.contains("sdk\\\\.example") && !json.contains("cdn\\\\.example"), "redirect= blocks, redirect-rule= does not")
        check(!json.contains("entity\\\\.example") && json.contains("mixed\\\\.example") && !json.contains(".*\"]"), "WebKit gets only names it can match")
        check(json.contains("/ads(\\\\.min)?\\\\.js") && json.contains("first-party"), "a site's own ads.js loads")
        check(ShieldFilterCompiler.compile([ShieldFilterSource(id: "empty", text: "##.x")]).contentRuleChunks().map(\.document).joined().contains("ads(") == false, "no exceptions without blocks")
        check(ShieldAntiAdblockMethod.standard.nextAutomatic() == .stealthCloak && ShieldAntiAdblockMethod.cloak.nextAutomatic(skipping: [.stealthCloak]) == nil
              && ShieldAntiAdblockMethod.stealthCloak.nextAutomatic() == nil && ShieldAntiAdblockMethod.letAdsLoad.nextAutomatic() == nil, "walls are answered in one step, never with ads")
        // The same text from a list that is not trusted.
        let plain = ShieldFilterCompiler.compile([ShieldFilterSource(id: "other", text: list, trusted: false)]).pageRules.rules(for: "news.com", sites: sites)
        check(!plain.scriptlets.contains { ["set-value", "replace-node-text"].contains($0.name) }, "other lists cannot use trusted scriptlets")
        check(plain.scriptlets.filter { $0.name == "prevent-fetch" }.map(\.arguments) == [["/ads/"], ["/bait/", "length:2000"]], "nor choose a request's answer freely: \(plain.scriptlets)")
    }

    /// Regressions from the A08 audits (B-160 to B-163).
    static func auditExamples() {
        let list = """
        ||tagmanager.example^
        @@||tagmanager.example^$domain=shop.example
        ||analytics.example^$third-party
        @@||analytics.example^$third-party
        ||cdn.example^
        @@||cdn.example^$stealth
        @@||cdn.example^$genericblock
        shop.example#?#.unit:-abp-has(ul.top)
        news.example#?#.story:has-text(Ad)
        ##.generic-ad
        ##div[data-ad]
        exempt.example##.banner
        exempt.example##+js(set, adsBlocked, false)
        exempt.example##.story:has-text(Sponsored)
        @@||exempt.example^$document
        a.example,b.example##.wide
        @@||b.example^$specifichide
        a.example#@#.wide
        """
        let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "audit", text: list)])
        validate(set, context: "audit examples")
        // B-160: an exception limited to some sites (or parties) leaves the host listed everywhere else.
        check(set.hosts.isListed("tagmanager.example"), "a domain-scoped exception does not unlist the host")
        check(set.hosts.isListed("analytics.example"), "a party-scoped exception does not unlist the host")
        // B-161: AdGuard behavior modifiers never become plain exceptions.
        let json = set.contentRuleChunks().map(\.document).joined()
        let rules = set.contentRuleChunks().map(\.document).flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]]) ?? [] }
        let exceptionFilters = rules.filter { ($0["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" }
            .compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        check(!exceptionFilters.contains { $0.contains("cdn") }, "stealth/genericblock exceptions are dropped: \(exceptionFilters)")
        check(set.hosts.isListed("cdn.example"), "stealth/genericblock exceptions leave the host listed")
        // B-162: `#?#` with plain CSS is hidden natively; real procedural filters still go to the page.
        check(set.cosmeticSelectors.contains(".unit:has(ul.top)"), "#?# plain CSS is native: \(set.cosmeticSelectors)")
        check(set.pageRules.rules(for: "shop.example").procedural.isEmpty, "and is not sent to the page script")
        check(set.pageRules.rules(for: "news.example").procedural == [".story:has-text(Ad)"], "#?# procedural stays procedural")
        // B-163: a site exempt as a whole gets no scriptlets, procedural filters or on-demand hiding.
        let exempt = set.pageRules.rules(for: "www.exempt.example")
        check(exempt.isEmpty, "exempt site has no page rules: \(exempt)")
        check(set.genericIndex.selectors(for: [".generic-ad"], host: "www.exempt.example").isEmpty, "exempt site gets no generic hiding")
        check(set.genericIndex.selectors(for: [".generic-ad"], host: "other.example") == [".generic-ad"], "other sites still do")
        check(json.contains("ignore-previous-rules") && json.contains("*exempt.example"), "exempt site cancels WebKit rules")
        // Specific hiding: exceptions and $specifichide remove only their own domains.
        let groups = set.cosmeticGroups.filter { $0.selectors.contains(".wide") }
        check(groups.flatMap(\.ifDomains).isEmpty, "both domains of .wide are disabled: \(groups)")
    }

    static func compilerFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let pieces = ["||", "|", "^", "*", "$", ",", "~", "=", "@@", "##", "#@#", "#?#", "+js(", ")", "(", "[", "]", "\"", "'", ":",
                      "has(", "has-text(", "upward(", ".", "#", "/", "\\", "a", "example.com", "script", "domain=", "third-party", "popup",
                      "important", "badfilter", "~third-party", "1p", "redirect=noop.js", "csp=x", "!#if ", "!#endif", "env_safari", "&&", "!",
                      "set", "nowoif", "aopr", " ", "é", "\u{0}", "\u{7F}", "-", "_", "%", "?", "{", "}", ";", "xpath(", "/re(a|b)x/"]
        for _ in 0..<cases {
            var lines: [String] = []
            for _ in 0..<random.int(1...40) {
                var line = ""
                for _ in 0..<random.int(1...12) { line += random.pick(pieces) }
                lines.append(line)
            }
            let set = ShieldFilterCompiler.compile([ShieldFilterSource(id: "fuzz", text: lines.joined(separator: random.chance(20) ? "\r\n" : "\n"))])
            validate(set, context: "fuzz")
            _ = set.pageRules.rules(for: "example.com", sites: .minimal)
            for selector in set.genericIndex.selectors { check(ShieldFilterCompiler.isPlainSelector(selector), "indexed selector is plain CSS: \(selector)") }
            _ = set.hosts.blocksPopup(URL(string: "https://example.com/a")!, openerHost: "x.example.com")
        }
    }

    /// The bundled lists (FM_SHIELD_LISTS) compile into valid WebKit documents within the limits.
    static func corpus() {
        guard let directory = ProcessInfo.processInfo.environment["FM_SHIELD_LISTS"] else { print("SHIELD corpus skipped (FM_SHIELD_LISTS not set)"); return }
        let root = URL(fileURLWithPath: directory)
        guard let manifest = try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("manifest.json"))) as? [String: Any],
              let entries = manifest["lists"] as? [[String: Any]] else { check(false, "shield manifest unreadable"); return }
        // Lists without a bundled copy are downloaded by the app.
        let bundled = entries.filter { ($0["file"] as? String)?.isEmpty == false }
        let sources = bundled.compactMap { entry -> ShieldFilterSource? in
            guard let file = entry["file"] as? String, let text = try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) else { return nil }
            return ShieldFilterSource(id: file, text: text, group: ShieldListGroup(category: entry["category"] as? String ?? ""))
        }
        check(sources.count == bundled.count, "every bundled list is readable")
        let start = Date()
        let set = ShieldFilterCompiler.compile(sources)
        let elapsed = Date().timeIntervalSince(start)
        validate(set, context: "corpus")
        // The usual start reads this instead of the lists.
        let packing = Date(), file = ShieldPageData(set).file(key: "k"), reading = Date(), page = ShieldPageData(file: file, key: "k")
        print("SHIELD page data: \(file.count / 1_000) KB, written in \(Int(reading.timeIntervalSince(packing) * 1_000)) ms, read in \(Int(Date().timeIntervalSince(reading) * 1_000)) ms")
        check(page?.statistics == set.statistics && page?.pageRules.count == set.pageRules.count && page?.hosts.count == set.hosts.count && page?.genericIndex.count == set.genericIndex.count, "page data complete")
        for host in ["www.youtube.com", "www.google.co.uk", "m.facebook.com", "news.example"] {
            check(page?.pageRules.rules(for: host, sites: .minimal) == set.pageRules.rules(for: host, sites: .minimal), "page data for \(host)")
        }
        for host in ["www.youtube.com", "www.facebook.com", "news.bg", "work.ink", "linkedin.com"] {
            for call in set.pageRules.rules(for: host, sites: .minimal).scriptlets { check(ShieldFilterCompiler.scriptletCall(Substring(call.text)) == call, "page fix reads back: \(call.text)") }
        }
        let statistics = set.statistics
        check(statistics.networkRules > 100_000 && statistics.cosmeticSelectors > 20_000 && statistics.scriptlets > 2_000, "corpus statistics: \(statistics)")
        check(set.hosts.isListed("doubleclick.net") && set.hosts.isListed("pagead2.googlesyndication.com"), "well-known ad hosts are listed")
        check(set.genericIndex.count > 10_000, "most generic hiding is name-indexed: \(set.genericIndex.count)")
        check(!set.genericIndex.selectors(for: [".ad-slot", "#ad-banner", ".adsbygoogle-wrapper"], host: "example.org").isEmpty, "common ad class names match")
        check(!set.hosts.isListed("wikipedia.org") && !set.hosts.isListed("apple.com"), "ordinary sites are not listed")
        check(!set.blockGroups.values.contains { $0.isEmpty } && set.blockGroups.count == ShieldListGroup.allCases.count, "every list group blocks something")
        check(sources.contains { $0.text.contains("! >>> filters-2025.txt") }, "uBlock sublists are bundled inline")
        // Personal choices ride along: every network list ends with the allows, and shown selectors are rewritten.
        let shownSelector = set.cosmeticSelectors.first ?? ".x"
        let allows = ShieldUserRules.exceptionRules([(.page(host: "news.example", path: "/a"), "||doubleclick.net^")])
        let chunks = set.contentRuleChunks(userExceptions: allows, shown: [shownSelector: "s1"])
        check(Set(chunks.map(\.kind)) == Set(ShieldChunkKind.all), "every chunk kind present: \(Set(chunks.map(\.kind.code)))")
        for chunk in chunks {
            check(chunk.rules.count <= 150_000, "chunk under WebKit's limit")
            if chunk.kind.isNetwork { check(Array(chunk.rules.suffix(allows.count)) == allows, "allows close every network list") }
        }
        check(chunks.contains { !$0.kind.isNetwork && $0.rules.contains { $0.contains("data-fm-show~=\\\"s1\\\"") } }, "shown selector rewritten")
        let generic = set.pageRules.rules(for: "nothing-lists-name.example", sites: .minimal)
        check(generic.redirects.count < 300 && generic.scriptlets.count < 40, "little runs everywhere: \(generic.redirects.count) redirects, \(generic.scriptlets.count) scriptlets")
        let lookups = Date()
        for host in ["www.youtube.com", "www.google.co.uk", "m.facebook.com", "news.example"] { for _ in 0..<250 { _ = set.pageRules.rules(for: host, sites: .minimal) } }
        print("SHIELD page rules: \(set.pageRules.count) entries, \(generic.redirects.count) redirects everywhere, \(String(format: "%.2f", Date().timeIntervalSince(lookups))) ms a lookup")
        print("SHIELD corpus: \(sources.count) lists, \(statistics.contentRules) WebKit rules, \(statistics.scriptlets) scriptlets, \(statistics.unsupported) unsupported, \(String(format: "%.2f", elapsed)) s")
        if let suffixes = try? String(contentsOf: root.appendingPathComponent("public_suffix_list.txt"), encoding: .utf8) {
            let list = PublicSuffixList(text: suffixes)
            check(list.count > 9_000, "bundled suffix list size")
            check(list.registrableDomain("www.example.co.uk") == "example.co.uk", "co.uk")
            check(list.registrableDomain("a.b.github.io") == "b.github.io", "private suffixes count")
            check(list.registrableDomain("x.city.kawasaki.jp") == "city.kawasaki.jp", "exception rule")
            check(list.registrableDomain("a.b.kawasaki.jp") == "a.b.kawasaki.jp", "wildcard rule")
            check(list.registrableDomain("co.uk") == nil, "a public suffix has no registrable domain")
        }
    }

    // MARK: Public suffixes

    static func suffixChecks() {
        let list = PublicSuffixList(text: "com\nuk\nco.uk\n*.ck\n!www.ck\ngithub.io")
        check(list.registrableDomain("www.example.com") == "example.com", "com")
        check(list.registrableDomain("EXAMPLE.com.") == "example.com", "normalized")
        check(list.registrableDomain("a.example.co.uk") == "example.co.uk", "co.uk")
        check(list.registrableDomain("a.b.foo.ck") == "b.foo.ck", "wildcard")
        check(list.registrableDomain("www.ck") == "www.ck", "exception")
        check(list.registrableDomain("x.user.github.io") == "user.github.io", "private suffix")
        check(list.registrableDomain("192.168.0.1") == nil && list.site("192.168.0.1") == "192.168.0.1", "IPv4")
        check(list.registrableDomain("[::1]") == nil, "IPv6")
        check(list.registrableDomain("localhost") == nil && list.site("localhost") == "localhost", "single label")
        check(list.registrableDomain("example.unknowntld") == "example.unknowntld", "implicit * rule")
        check(list.registrableDomain("a..com") == nil, "empty label")
    }

    // MARK: Policy

    static func policyChecks(seed: UInt64, cases: Int) {
        let sites = PublicSuffixList(text: "com\nco.uk\nnet")
        let page = URL(string: "https://video.example.com/watch")!
        func popup(_ activation: ShieldActivation?, target: String = "https://ads.other.net/", link: Bool = false, listed: Bool = false,
                   policy: ShieldSitePopups = .automatic, open: Int = 0, shields: Bool = true) -> ShieldPopupVerdict {
            var limiter = ShieldRateLimiter()
            let request = ShieldPolicy.PopupRequest(now: 100, linkActivated: link, target: URL(string: target), openerSite: "example.com",
                                                    activation: activation, listed: listed, shieldsUp: shields, blockPopups: true,
                                                    sitePolicy: policy, openPopups: open, recentlyBlocked: false)
            return ShieldPolicy.decide(request, limiter: &limiter, sites: sites)
        }
        let button = ShieldActivation(time: 99.8, interactive: true, overlay: false, site: "example.com")
        let player = ShieldActivation(time: 99.8, interactive: true, overlay: false, media: true, site: "example.com")
        let linkTap = ShieldActivation(time: 99.8, interactive: true, overlay: false, link: URL(string: "https://docs.other.net/a")!, site: "example.com")
        check(popup(nil) == .block(.notTapped), "no tap, no window")
        check(popup(ShieldActivation(time: 90, interactive: true, overlay: false, site: "example.com")) == .block(.notTapped), "a stale tap opens nothing")
        check(popup(ShieldActivation(time: 99.9, interactive: true, overlay: true, site: "example.com")) == .block(.overlay), "overlay tap")
        check(popup(ShieldActivation(time: 99.9, interactive: false, overlay: false, site: "example.com")) == .block(.notTapped), "a tap on a bare container")
        check(popup(player) == .block(.playerTap), "player controls open nothing on another site")
        check(popup(player, target: "https://video.example.com/popout") == .allow(background: false), "a player may open its own site")
        check(popup(linkTap, target: "https://docs.other.net/a", link: true) == .allow(background: false), "a real link opens in front")
        check(popup(linkTap, target: "https://ads.evil.com/") == .block(.hijackedLink), "a tapped link that opens another site is hijacked")
        check(popup(button, target: "https://accounts.google.com/o/oauth2") == .allow(background: false), "sign-in windows open in front")
        check(popup(button) == .allow(background: true), "other cross-site windows from buttons open behind")
        check(popup(button, listed: true) == .block(.listed), "listed destinations are blocked")
        check(popup(nil, policy: .allow) == .allow(background: false), "an allowed site opens anything")
        check(popup(button, policy: .block) == .block(.sitePolicy), "a blocked site opens nothing")
        check(popup(button, open: ShieldPolicy.popupsPerTab) == .block(.perTabLimit), "per-tab limit")
        check(popup(nil, shields: false) == .allow(background: false), "shields down: only the flood guard applies")

        // Flood guard: never more than capacity plus refill over any interval.
        var random = Random(state: seed)
        for _ in 0..<max(10, cases / 500) {
            var limiter = ShieldRateLimiter(capacity: 3, window: 10)
            var now = 0.0, allowed: [Double] = []
            for _ in 0..<200 {
                now += Double(random.int(0...4000)) / 1000
                if limiter.take("site", now: now) { allowed.append(now) }
            }
            for (index, start) in allowed.enumerated() {
                for end in allowed[index...] where end - start <= 10 {
                    let count = allowed.filter { $0 >= start && $0 <= end }.count
                    if Double(count) > 3 + (end - start) * 0.3 + 1e-9 { check(false, "rate limiter allowed \(count) in \(end - start) s") }
                }
            }
        }
        var burst = ShieldRateLimiter()
        let opened = (0..<10).filter { _ in burst.take("x", now: 5) }.count
        check(opened == 3, "a burst of ten opens three: \(opened)")

        func navigate(_ kind: ShieldPolicy.NavigationKind, to destination: String, app: Bool = false, chain: Bool = false, frame: Bool = false,
                      activation: ShieldActivation? = nil, guarded: Bool = false, listed: Bool = false, shields: Bool = true) -> ShieldBlockReason? {
            ShieldPolicy.decide(ShieldPolicy.NavigationRequest(now: 100, kind: kind, appInitiated: app, userChain: chain, destination: URL(string: destination)!,
                                                               currentSite: sites.site(page.host!), sourceIsCrossSiteFrame: frame, activation: activation,
                                                               guardUntil: guarded ? 102 : nil, listed: listed, shieldsUp: shields), sites: sites)
        }
        check(navigate(.other, to: "https://ads.other.net/", guarded: true) == .unrequestedRedirect, "pop-under redirect after a pop-up")
        check(navigate(.reload, to: page.absoluteString, activation: button, guarded: true) == .reload, "a scripted reload after a pop-up")
        check(navigate(.other, to: "https://video.example.com/next", guarded: true) == nil, "same-site navigation is fine")
        check(navigate(.other, to: "https://ads.other.net/", chain: true, guarded: true) == nil, "server redirects of a navigation the person started")
        check(navigate(.link, to: "https://docs.other.net/a", activation: linkTap, guarded: true) == nil, "the tapped link itself")
        check(navigate(.link, to: "https://evil.net/", activation: linkTap, guarded: true) == .hijackedLink, "a different site than the tapped link")
        check(navigate(.other, to: "https://ads.other.net/", frame: true) == .crossSiteFrame, "an ad frame moving the page")
        check(navigate(.link, to: "https://ads.other.net/", frame: true, activation: button) == nil, "a link tapped inside a frame")
        check(navigate(.other, to: "https://tracker.net/", listed: true) == .listed, "scripted jump to a listed host")
        check(navigate(.other, to: "https://ads.other.net/", app: true, frame: true, guarded: true, listed: true) == nil, "the app's own loads are never stopped")
        check(navigate(.backForward, to: "https://ads.other.net/", frame: true, guarded: true, listed: true) == nil, "back and forward are never stopped")
        check(navigate(.other, to: "https://ads.other.net/", frame: true, guarded: true, listed: true, shields: false) == nil, "shields down")
    }
}
