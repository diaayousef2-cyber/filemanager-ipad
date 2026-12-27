import Foundation

/// Converts Adblock Plus / uBlock Origin filter lists into WebKit content rules and shield data.
/// Unsupported syntax is counted and skipped; nothing from a list is ever executed as code.
public enum ShieldFilterCompiler {
    // Compiled WebKit lists must not be reused once what is compiled changes.
    public static let version = 10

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
        "set-attr": "set-attr", "trusted-set-attr": "set-attr-value", "spoof-css": "spoof-css", "set-cookie-reload": "set-cookie-reload", "trusted-set-cookie-reload": "set-cookie-reload",
        "trusted-set-session-storage-item": "set-session-value", "trusted-click-element": "click-element", "trusted-override-element-method": "override-element-method",
        "alert-buster": "alert-buster", "window-close-if": "window-close-if", "close-window": "window-close-if"
    ]

    /// The behaviors' own names, as rules are shown and saved here, where lists only know a `trusted-` one.
    private static let ownNames = Dictionary(scriptletAliases.values.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }).filter { scriptletAliases[$0.key] == nil }

    /// Names that take free text into the page: only trusted lists and the person may use them.
    static func needsTrust(_ name: String) -> Bool {
        name == "rpnt" || name == "replace-node-text" || name.hasPrefix("trusted-") && !["trusted-set-cookie", "trusted-set-local-storage-item"].contains(name)
    }

    /// The arguments of `name, arg, "quoted, arg"`, as uBlock Origin splits them: `\,` is a comma, a backslash before
    /// anything else belongs to the argument (`/\d+/`), and quotes count only around a whole argument.
    static func arguments(_ body: Substring) -> [String] {
        let bytes = Array(body.utf8), comma = UInt8(ascii: ","), backslash = UInt8(ascii: "\\"), space = UInt8(ascii: " ")
        var parts: [String] = [], at = 0
        /// The next `mark` from `start` that no backslash escapes, and the text up to it with its escaped marks plain.
        func text(until mark: UInt8, from start: Int) -> (end: Int, text: [UInt8]) {
            var output: [UInt8] = [], index = start, slashes = 0
            while index < bytes.count {
                if bytes[index] == mark {
                    guard slashes % 2 == 1 else { return (index, output) }
                    output.removeLast()
                }
                slashes = bytes[index] == backslash ? slashes + 1 : 0
                output.append(bytes[index]); index += 1
            }
            return (index, output)
        }
        while true {
            while at < bytes.count, bytes[at] == space { at += 1 }
            if at < bytes.count, [UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`")].contains(bytes[at]) {
                let quoted = text(until: bytes[at], from: at + 1)
                var next = quoted.end + 1
                while next < bytes.count, bytes[next] == space { next += 1 }
                if quoted.end < bytes.count, next >= bytes.count || bytes[next] == comma {
                    parts.append(String(decoding: quoted.text, as: UTF8.self))
                    guard next < bytes.count else { return parts }
                    at = next + 1; continue
                }
            }
            let plain = text(until: comma, from: at)
            parts.append(String(decoding: plain.text, as: UTF8.self).trimmingCharacters(in: .whitespaces))
            guard plain.end < bytes.count else { return parts }
            at = plain.end + 1
        }
    }

    /// One call of a bundled scriptlet; nil for a name that is not known or not allowed for the list.
    public static func scriptletCall(_ body: Substring, trusted: Bool = true) -> ShieldScriptletCall? {
        guard body.utf8.count <= 4_096 else { return nil }
        var parts = arguments(body)
        var name = parts.removeFirst().lowercased()
        if name.hasSuffix(".js") { name.removeLast(3) }
        if name.hasPrefix("ubo-") { name.removeFirst(4) }
        guard let canonical = scriptletAliases[name] ?? (trusted ? ownNames[name] : nil), trusted || !needsTrust(name), parts.count <= 12, parts.allSatisfy({ $0.utf8.count <= 2_048 }) else { return nil }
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
        let (kind, normalized) = classify(Substring(selector))
        return kind == .css && normalized == selector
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
}
