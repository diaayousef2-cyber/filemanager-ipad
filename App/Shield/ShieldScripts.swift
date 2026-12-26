import Foundation
import WebKit
import FileManagerCore

/// The shield's bundled JavaScript, and how it is joined for a page.
@MainActor enum ShieldScripts {
    /// Page scripts cannot see or patch code in this world, and only it can message the shield.
    static let world = WKContentWorld.world(name: "FileManagerShield")

    static let page = BundledScript.text("ShieldPage")
    private static let kit = BundledScript.text("PageKit")
    private static let standIns = BundledScript.text("StandIns")
    private static let surrogates = BundledScript.text("Surrogates")
    private static let cloak = BundledScript.text("Cloak")
    private static let scriptlets = BundledScript.text("Scriptlets")

    /// Everything that runs in the page's own world for one page.
    struct PageWorld: Equatable {
        /// Players start silent (the whole app is muted).
        var muted = false
        /// Stand-ins for blocked ad and analytics scripts, and answers for blocked requests.
        var defended = false
        /// Hidden bait reports believable sizes, and workers get the same answers.
        var strong = false
        /// What lists answer blocked addresses with on this page.
        var redirects: [ShieldRedirect] = []
        /// Page fixes for each frame host that has any (keyed by exact host).
        var scriptlets: [String: [ShieldScriptletCall]] = [:]
        /// Tell pages this browser has no passkeys.
        var refusesPasskeys = false
    }

    /// One script for the page's own world: every part shares one page kit, so functions are replaced in one
    /// place and read as the browser's own, and nothing is left on `window` for a page to find.
    static func pageWorld(_ parts: PageWorld) -> WKUserScript {
        var body = "const kit=(" + kit + ")();"
        body += "(" + BrowserMediaScript.source + ")(kit," + BundledScript.literal(MediaConfiguration(tools: BrowserMediaScript.tools, muted: parts.muted)) + ");"
        if parts.defended {
            let redirects = parts.redirects.map { [$0.pattern, $0.resource, $0.kinds] }
            body += "const stand=(" + standIns + ")(kit);(" + surrogates + ")(kit,stand," + BundledScript.literal(DefenseConfiguration(strong: parts.strong, redirects: redirects)) + ");"
        }
        if parts.strong { body += "(" + cloak + ")(kit);" }
        if parts.refusesPasskeys { body += PasskeyGuard.source }
        let calls = rules(parts.scriptlets)
        if !calls.isEmpty { body += "(" + scriptlets + ")(" + BundledScript.literal(calls) + ",kit);" }
        return script(body)
    }

    /// The native downloader's part of a page it opened itself (`PageVisitor`): never in a tab.
    static func player(capture: Bool, from: Double) -> WKUserScript {
        struct Configuration: Encodable { let capture: Bool; let from: Double }
        return script("const kit=(" + kit + ")();(" + BundledScript.text("PagePlayer") + ")(kit," + BundledScript.literal(Configuration(capture: capture, from: from)) + ");")
    }

    /// Page fixes for a frame that appeared after its page's script was made. Other frames skip it at once.
    static func frameScriptlets(_ host: String, _ calls: [ShieldScriptletCall]) -> WKUserScript? {
        let calls = rules([host: calls])
        guard !calls.isEmpty else { return nil }
        return script("if(location.hostname!==" + BundledScript.literal(host) + ")return;const kit=(" + kit + ")();(" + scriptlets + ")(" + BundledScript.literal(calls) + ",kit);")
    }

    private static func rules(_ calls: [String: [ShieldScriptletCall]]) -> [String: [[String]]] {
        calls.filter { !$0.value.isEmpty }.mapValues { $0.map { [$0.name] + $0.arguments } }
    }

    private static func script(_ body: String) -> WKUserScript {
        WKUserScript(source: "(()=>{" + body + "})();", injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    private struct MediaConfiguration: Encodable { let tools: String; let muted: Bool }
    private struct DefenseConfiguration: Encodable { let strong: Bool; let redirects: [[String]] }

    struct PageConfiguration: Encodable {
        var defuse: Bool
        var autoplay: Bool
        /// Report class and id names for generic element hiding.
        var generic: Bool
        var procedural: [String]
        /// Elements hidden from memory: Incognito picks, and lists' hiding on `site.*` names.
        var hidden: [String]
        /// Styles lists give this site's own elements (selector, declarations).
        var styles: [[String]]
        /// Keys of list selectors shown on this page (set on `<html>`, see `ShieldUserRules.showable`).
        var show: [String]
        var wall: Wall

        struct Wall: Encodable {
            /// Report "disable your ad blocker" walls.
            var detect: Bool
            /// Remove them right away.
            var remove: Bool
        }
    }

    /// The isolated-world script: tap tracking, overlay defusal, autoplay guard, generic and procedural hiding,
    /// shown-element keys, wall detection and the element picker.
    static func pageScript(_ configuration: PageConfiguration) -> WKUserScript? {
        guard !page.isEmpty else { return nil }
        return WKUserScript(source: page + "(" + BundledScript.literal(configuration) + ");", injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
}
