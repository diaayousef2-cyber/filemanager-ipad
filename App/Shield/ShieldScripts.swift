import Foundation
import WebKit
import FileManagerCore

/// The shield's bundled JavaScript and the isolated content world it runs in.
@MainActor enum ShieldScripts {
    /// Page scripts cannot see or patch code in this world, and only it can message the shield.
    static let world = WKContentWorld.world(name: "FileManagerShield")

    static let page = load("ShieldPage")
    static let scriptlets = load("Scriptlets")
    static let surrogates = load("Surrogates")
    static let cloak = load("Cloak")

    /// Page-world measurement cloak for hidden bait elements (the "Cloak" anti-adblock method).
    static let cloakScript: WKUserScript? = cloak.isEmpty ? nil
        : WKUserScript(source: cloak, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Page-world stand-ins for blocked ad and analytics scripts plus ad-blocker detector defusers. Identical
    /// for every page, so one script object is shared by all tabs.
    static let surrogateScript: WKUserScript? = surrogates.isEmpty ? nil
        : WKUserScript(source: surrogates, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    private static func load(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
              let data = try? BoundedIO.read(url, limit: 512 * 1024) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    struct PageConfiguration: Encodable {
        var defuse: Bool
        var autoplay: Bool
        /// Report class and id names for generic element hiding.
        var generic: Bool
        var procedural: [String]
        /// Elements hidden in Incognito (never compiled to disk).
        var hidden: [String]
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
        guard !page.isEmpty, let data = try? JSONEncoder().encode(configuration) else { return nil }
        return WKUserScript(source: page + "(" + String(decoding: data, as: UTF8.self) + ");", injectionTime: .atDocumentStart,
                            forMainFrameOnly: false, in: world)
    }

    /// The page-world scriptlets for each frame host that has any (keyed by exact host).
    static func scriptletScript(_ rules: [String: [ShieldScriptletCall]]) -> WKUserScript? {
        let calls = rules.filter { !$0.value.isEmpty }.mapValues { $0.map { [$0.name] + $0.arguments } }
        guard !calls.isEmpty, !scriptlets.isEmpty, let data = try? JSONSerialization.data(withJSONObject: calls) else { return nil }
        return WKUserScript(source: scriptlets + "(" + String(decoding: data, as: UTF8.self) + ");", injectionTime: .atDocumentStart,
                            forMainFrameOnly: false, in: .page)
    }
}
