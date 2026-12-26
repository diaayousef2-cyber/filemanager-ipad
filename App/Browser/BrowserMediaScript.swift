import Foundation
import JavaScriptCore
import WebKit
import FileManagerCore

// The browser's injected scripts live in `App/Browser/Scripts`; the shield's in `App/Shield/Scripts`.

/// A script bundled with the app, by name.
enum BundledScript {
    static func text(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
              let data = try? BoundedIO.read(url, limit: 512 * 1024) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A value as a JavaScript literal.
    static func literal<Value: Encodable>(_ value: Value) -> String {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// Finds the media of a page, controls its players and keeps them silent when the app is muted. Runs in the
/// page's own world, joined with the shield's page-world scripts (`ShieldScripts.pageWorld`).
enum BrowserMediaScript {
    /// Shared by the page's detector and the downloader's signed-link refresh.
    static let addresses = BundledScript.text("BrowserMediaAddresses")
    static let source = BundledScript.text("BrowserMedia").replacingOccurrences(of: "/*MEDIA_ADDRESSES*/", with: addresses)

    /// The one property the script adds to a page. Another name every launch, so no page can look for it.
    static let tools: String = {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        return "_" + String((0..<10).map { _ in letters[Int.random(in: 0..<letters.count)] })
    }()

    /// `tools.name(arguments)` for `evaluateJavaScript`; does nothing on a page without the script.
    static func call(_ name: String, _ arguments: String = "") -> String { "window.\(tools)?.\(name)(\(arguments))" }

    static func refreshedManifest(in html: Data, matching original: URL) -> URL? {
        guard let javascript = JSContext() else { return nil }
        javascript.evaluateScript(addresses)
        javascript.evaluateScript("globalThis.fmManifestAddresses = fmManifestAddresses")
        let text = String(decoding: html, as: UTF8.self)
        let result = javascript.objectForKeyedSubscript("fmManifestAddresses")?.call(withArguments: [text])?.toArray()
        return result?.lazy.compactMap { ($0 as? String).flatMap { URL(string: $0, relativeTo: original)?.absoluteURL } }.first {
            HTTPPolicy.allowed($0) && HTTPPolicy.sameOrigin($0, original) && $0.path == original.path && $0 != original
        }
    }
}

/// Gives light-only sites a dark palette and leaves site-provided dark colors and media intact.
enum BrowserWebAppearance {
    @MainActor static let script = WKUserScript(source: BundledScript.text("BrowserAppearance"), injectionTime: .atDocumentStart, forMainFrameOnly: true,
                                                in: WKContentWorld.world(name: "BrowserWebAppearance"))
}

/// Joins the pages of a list while it scrolls (what it takes for a next page is described in the script).
/// In the overlay mode the browser asks `fmPagingOffer()` whether to show its button once the page is in its
/// lower tenth (reported as `{lower}`), and pages join only after `fmPagingAllow()`, for as long as this
/// document lives.
enum BrowserPagination {
    @MainActor static let world = WKContentWorld.world(name: "BrowserPagination")
    @MainActor static let script = WKUserScript(source: BundledScript.text("BrowserPagination"), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)
}
