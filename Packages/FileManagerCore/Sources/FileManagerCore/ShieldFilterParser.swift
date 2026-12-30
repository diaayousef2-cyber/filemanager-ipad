import Foundation

// Reads filter lists line by line into a `ShieldRuleSet`.

extension ShieldFilterCompiler {
    struct State {
        let options: Options
        var group = ShieldListGroup.ads
        var trusted = true
        var result = ShieldRuleSet()
        var badfilters = Set<String>()
        // Tabs install categories independently. A duplicate in a different category must survive;
        // exceptions, on the other hand, are deliberately shared by every network chunk.
        var emittedBlock: [ShieldListGroup: Set<String>] = [:], emittedImportant: [ShieldListGroup: Set<String>] = [:]
        var emittedException = Set<String>()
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

        /// Walk the backing string without building an array of every line before the limits take
        /// effect. Empty lines don't consume the nonempty-line budget (matching the list format).
        struct Lines {
            var remaining: Substring.UTF8View
            var count: Int
            let maximumBytes: Int
            init(_ text: String, options: Options) {
                remaining = text[...].utf8; count = max(0, options.maximumLines); maximumBytes = options.maximumLineBytes
            }
            mutating func next() -> Substring.UTF8View? {
                while count > 0, !remaining.isEmpty {
                    let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
                    let line = remaining[..<end]
                    remaining = (end == remaining.endIndex) ? remaining[end...] : remaining[remaining.index(after: end)...]
                    if line.isEmpty { continue }
                    count -= 1
                    if line.count <= maximumBytes { return line }
                }
                return nil
            }
        }

        /// Apply list preprocessor branches identically in the definition prepass and the parser:
        /// a badfilter inside a foreign browser's branch must never cancel an active rule here.
        struct Branches {
            var conditions: [Bool] = []
            var skipped = 0
            mutating func consume(_ line: Substring) -> Bool {
                guard line.utf8.first == 33 else { return skipped > 0 }
                if line.hasPrefix("!#if ") {
                    let value = State.evaluate(line.dropFirst(5))
                    conditions.append(value); if !value { skipped += 1 }
                } else if line.hasPrefix("!#else"), let last = conditions.popLast() {
                    skipped += last ? 1 : -1; conditions.append(!last)
                } else if line.hasPrefix("!#endif"), let last = conditions.popLast(), !last { skipped -= 1 }
                return true
            }
        }

        mutating func collectBadfilters(_ text: String) {
            // The marker in a URL or an option value is not a badfilter definition.
            // The prepass must observe the very same line/byte budget as normal parsing.
            var input = Lines(text, options: options), branches = Branches()
            while let bytes = input.next() {
                let line = State.trimmed(bytes)
                guard !branches.consume(line), let dollar = line.utf8.lastIndex(of: 36) else { continue }
                let suffix = line[line.utf8.index(after: dollar)...]
                guard suffix.utf8.count >= 9, suffix.range(of: "badfilter", options: .caseInsensitive) != nil else { continue }
                let parts = suffix.split(separator: ",")
                let modifiers = parts.filter { $0.caseInsensitiveCompare("badfilter") != .orderedSame }
                guard modifiers.count < parts.count else { continue }
                badfilters.insert(String(line[..<dollar]) + (modifiers.isEmpty ? "" : "$" + modifiers.joined(separator: ",")))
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
            var input = Lines(text, options: options), branches = Branches()
            while let raw = input.next() {
                let line = Self.trimmed(raw)
                guard let first = line.utf8.first, !branches.consume(line), first != UInt8(ascii: "[") else { continue }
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
            if !badfilters.isEmpty, badfilters.contains(String(line)) { result.statistics.badfiltered += 1; return }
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
                    if let host = pattern.plainHost, settings.scope.isGeneric {
                        if settings.scope.exclude.isEmpty { result.hosts.popupBlocked.insert(host) }
                        else { result.hosts.addScopedPopup(host, scope: settings.scope, allow: false) }
                    } else { result.hosts.popupPatterns.append((pattern, settings.scope)) }
                    result.statistics.hosts += 1
                }
                if settings.types == nil { return }
            }
            if let host = pattern?.plainHost, settings.scope.isGeneric, settings.party != "first-party",
               settings.types == nil || settings.types?.contains("top-document") == true {
                if settings.scope.exclude.isEmpty { result.hosts.blocked.insert(host) }
                else { result.hosts.addScopedPopup(host, scope: settings.scope, allow: false) }
                result.statistics.hosts += 1
            }
            result.statistics.networkRules += 1
            guard options.emitContentRules else { return }
            for trigger in triggers(settings, filters: filters, plainHost: pattern?.plainHost != nil, exception: false) {
                let rule = trigger + ",\"action\":{\"type\":\"block\"}}"
                if settings.important {
                    if emittedImportant[group, default: []].insert(rule).inserted { result.importantGroups[group, default: []].append(rule) }
                } else if emittedBlock[group, default: []].insert(rule).inserted { result.blockGroups[group, default: []].append(rule) }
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
                if let host {
                    if settings.scope.include.isEmpty && settings.scope.exclude.isEmpty { result.hosts.popupAllowed.insert(host) }
                    else { result.hosts.addScopedPopup(host, scope: settings.scope, allow: true) }
                }
                if settings.types == nil { return }
            }
            // Only an exception for the host everywhere makes it safe for the pop-up and redirect guards.
            if let host, settings.scope.isGeneric, settings.party == nil, settings.types == nil || settings.documentException {
                if settings.scope.exclude.isEmpty { result.hosts.allowed.insert(host) }
                else { result.hosts.addScopedPopup(host, scope: settings.scope, allow: true) }
            }
            if settings.documentException, let host, settings.scope.isGeneric && settings.scope.exclude.isEmpty {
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
            result.statistics.contentRules = result.blockGroups.values.reduce(0) { $0 + $1.count } + result.exceptionRules.count + result.importantGroups.values.reduce(0) { $0 + $1.count }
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
