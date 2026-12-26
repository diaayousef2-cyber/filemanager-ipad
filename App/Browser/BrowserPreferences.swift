import SwiftUI
import FileManagerCore

/// Browser-wide choices, saved in the browser library file. The value types (search engine, modes,
/// shortcuts, reader style) are pure and live in the core package (`BrowserSettings.swift`).
struct BrowserPreferences: Codable, Equatable, Sendable {
    var searchEngine = BrowserSearchEngine.google
    var homepage: URL?
    var openHomepageInNewTabs = true
    var websiteMode = BrowserWebsiteMode.desktop
    var appearance = BrowserAppearance.system
    var shield = ShieldSettings()
    var https = BrowserHTTPSMode.automatic
    /// Bars shrink to a slim address line while scrolling down a page.
    var collapseBars = true
    var paging = BrowserPagingMode.overlay
    var pullToRefresh = true
    /// Let websites ask for passkeys. Off: they are told this browser has none, so they offer the password.
    var passkeys = false
    /// The name the browser gives itself to websites, and the text of a custom one.
    var agent = BrowserAgent.automatic
    var customAgent = ""
    var swipeNavigation = BrowserSwipeArea.edges
    var shortcuts = SearchShortcut.defaults
    var historyRetention = BrowserHistoryRetention.forever
    var reader = ReaderStyle()
    /// Suggestions from open tabs, bookmarks and history while typing an address.
    var suggestions = true
    /// Take the parameters that only follow people from site to site out of links.
    var stripTracking = true

    init() {}

    /// Missing or unreadable keys fall back to defaults, so one bad value never discards the file.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BrowserPreferences()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? values.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        searchEngine = value(.searchEngine, defaults.searchEngine)
        homepage = (try? values.decodeIfPresent(URL.self, forKey: .homepage)).flatMap { $0 }.flatMap { HTTPPolicy.allowed($0) ? $0 : nil }
        openHomepageInNewTabs = value(.openHomepageInNewTabs, defaults.openHomepageInNewTabs)
        websiteMode = value(.websiteMode, defaults.websiteMode)
        appearance = value(.appearance, defaults.appearance)
        shield = value(.shield, defaults.shield)
        https = value(.https, defaults.https)
        collapseBars = value(.collapseBars, defaults.collapseBars)
        paging = value(.paging, defaults.paging)
        pullToRefresh = value(.pullToRefresh, defaults.pullToRefresh)
        passkeys = value(.passkeys, defaults.passkeys)
        agent = value(.agent, defaults.agent)
        customAgent = String(value(.customAgent, defaults.customAgent).prefix(512))
        swipeNavigation = value(.swipeNavigation, defaults.swipeNavigation)
        shortcuts = SearchShortcut.sanitized((try? values.decodeIfPresent([SearchShortcut].self, forKey: .shortcuts)) ?? defaults.shortcuts)
        historyRetention = value(.historyRetention, defaults.historyRetention)
        reader = value(.reader, defaults.reader)
        suggestions = value(.suggestions, defaults.suggestions)
        stripTracking = value(.stripTracking, defaults.stripTracking)
    }

    static func address(_ input: String) -> URL? { BrowserInput.address(input) }

    /// Where typed text goes: an address, a search shortcut (`yt cats`) or the search engine.
    func destination(_ input: String) -> URL? {
        switch BrowserInput.resolve(input, shortcuts: shortcuts) {
        case .address(let url): url
        case .shortcut(let url, _): url
        case .search(let query): searchEngine.search(query)
        case nil: nil
        }
    }

    func resolved(tab: BrowserTabOptions?, site: BrowserSiteSettings?) -> BrowserResolvedOptions {
        BrowserResolvedOptions(tab: tab, site: site, websiteMode: websiteMode, appearance: appearance, paging: paging, pullToRefresh: pullToRefresh, passkeys: passkeys,
                                agent: agent, customAgent: customAgent)
    }
}

enum BrowserTabCloseScope {
    case this, all, left, right, others
}

/// A named, colored set of tabs inside a session.
struct BrowserTabGroup: Identifiable, Codable, Equatable {
    enum Tint: String, Codable, CaseIterable, Identifiable {
        case indigo, blue, teal, green, yellow, orange, red, pink, purple, gray
        var id: Self { self }
        var color: Color {
            switch self {
            case .indigo: .indigo
            case .blue: .blue
            case .teal: .teal
            case .green: .green
            case .yellow: .yellow
            case .orange: .orange
            case .red: .red
            case .pink: .pink
            case .purple: .purple
            case .gray: .gray
            }
        }
        var title: String { rawValue.capitalized }
    }
    static let maximum = 20
    var id = UUID()
    var name: String
    var tint: Tint
}

/// Two tabs side by side; `share` is the leading pane's part of the width.
struct BrowserSplit: Codable, Equatable {
    var leading: UUID
    var trailing: UUID
    var share = 0.5
}
