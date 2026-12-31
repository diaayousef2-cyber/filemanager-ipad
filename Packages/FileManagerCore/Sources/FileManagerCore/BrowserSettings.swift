import Foundation

// Browser preferences and per-site settings (A09). Pure Foundation, host-checked.

public enum BrowserSearchEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case google = "Google", duckDuckGo = "DuckDuckGo", brave = "Brave Search", bing = "Bing"

    public var id: Self { self }

    public func search(_ query: String) -> URL? {
        var url = URLComponents()
        url.scheme = "https"
        switch self {
        case .google: url.host = "www.google.com"; url.path = "/search"
        case .duckDuckGo: url.host = "duckduckgo.com"; url.path = "/"
        case .brave: url.host = "search.brave.com"; url.path = "/search"
        case .bing: url.host = "www.bing.com"; url.path = "/search"
        }
        url.percentEncodedQuery = "q=" + BrowserInput.formEncoded(query)
        return url.url
    }
}

public enum BrowserWebsiteMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case desktop = "Desktop", mobile = "Mobile"
    public var id: Self { self }
}

/// Joining the next page of a list while scrolling: always, only after a tap on the page's button
/// (for that page until it is loaded again), or never.
public enum BrowserPagingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic = "Automatically", overlay = "With Overlay Button", off = "Off"
    public var id: Self { self }
}

/// How the browser names itself to websites (its user agent). Automatic is Safari on this iPad, following
/// the website version; the others name another browser, whatever the website version.
public enum BrowserAgent: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic = "Automatic (Safari)"
    case safariMac = "Safari on Mac", safariPad = "Safari on iPad", safariPhone = "Safari on iPhone"
    case chromeWindows = "Chrome on Windows", chromeMac = "Chrome on Mac", chromeAndroid = "Chrome on Android"
    case edgeWindows = "Edge on Windows", firefoxWindows = "Firefox on Windows", firefoxMac = "Firefox on Mac"
    case custom = "Custom"
    public var id: Self { self }

    /// Names of browsers that are not Safari, as current versions send them.
    public var fixedName: String? {
        let chrome = "144.0.0.0", firefox = "146.0"
        switch self {
        case .chromeWindows: return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome) Safari/537.36"
        case .chromeMac: return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome) Safari/537.36"
        case .chromeAndroid: return "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome) Mobile Safari/537.36"
        case .edgeWindows: return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome) Safari/537.36 Edg/\(chrome)"
        case .firefoxWindows: return "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:\(firefox)) Gecko/20100101 Firefox/\(firefox)"
        case .firefoxMac: return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:\(firefox)) Gecko/20100101 Firefox/\(firefox)"
        case .automatic, .safariMac, .safariPad, .safariPhone, .custom: return nil
        }
    }

    /// A custom name as it may be sent: one line of printable text, at most 512 characters; nil when empty.
    public static func cleanCustom(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }.prefix(512).map(Character.init)).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }
}

public enum BrowserAppearance: String, Codable, CaseIterable, Identifiable, Sendable {
    case system = "Match iPad", light = "Light", dark = "Dark"
    public var id: Self { self }
}

public enum BrowserDownloadQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case best = "Best available", fullHD = "Up to 1080p", hd = "Up to 720p", economy = "Up to 480p"

    public var id: Self { self }
    /// Stored by its raw value, shown by this.
    public var title: String { self == .best ? "Best Available" : rawValue }
    public var height: Int? {
        switch self {
        case .best: nil
        case .fullHD: 1080
        case .hd: 720
        case .economy: 480
        }
    }
}

/// Where a sideways swipe moves between the pages of a tab.
public enum BrowserSwipeArea: String, Codable, CaseIterable, Identifiable, Sendable {
    case edges = "From the edges", anywhere = "Anywhere on the page", off = "Off"
    public var id: Self { self }
    /// Stored by its raw value, shown by this.
    public var title: String { switch self { case .edges: "From the Edges"; case .anywhere: "Anywhere on the Page"; case .off: "Off" } }
}

/// How plain-HTTP addresses are handled.
public enum BrowserHTTPSMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Try HTTPS first and fall back to HTTP quietly when the site has no secure version.
    case automatic = "Upgrade automatically"
    /// Try HTTPS first and ask before loading a site over HTTP.
    case only = "HTTPS only"
    case off = "Off"
    public var id: Self { self }
    /// Stored by its raw value, shown by this.
    public var title: String { switch self { case .automatic: "Upgrade Automatically"; case .only: "HTTPS Only"; case .off: "Off" } }
}

/// How long history is kept.
public enum BrowserHistoryRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case day = "One day", week = "One week", month = "One month", year = "One year", forever = "Until I remove it"
    public var id: Self { self }
    /// Stored by its raw value, shown by this.
    public var title: String { switch self { case .day: "One Day"; case .week: "One Week"; case .month: "One Month"; case .year: "One Year"; case .forever: "Until I Remove It" } }
    public var interval: TimeInterval? {
        switch self {
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 31 * 86_400
        case .year: 366 * 86_400
        case .forever: nil
        }
    }
}

/// A website's access to the camera, microphone or motion sensors.
public enum SitePermission: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask = "Ask", allow = "Allow", deny = "Deny"
    public var id: Self { self }
}

/// Reader typography (saved with the preferences).
public struct ReaderStyle: Codable, Equatable, Sendable {
    public enum Font: String, Codable, CaseIterable, Identifiable, Sendable {
        case system = "System", serif = "Serif", rounded = "Rounded", mono = "Monospaced"
        public var id: Self { self }
        public var css: String {
            switch self {
            case .system: "-apple-system, system-ui, sans-serif"
            case .serif: "ui-serif, 'New York', Georgia, serif"
            case .rounded: "ui-rounded, -apple-system, sans-serif"
            case .mono: "ui-monospace, Menlo, monospace"
            }
        }
    }
    public enum Theme: String, Codable, CaseIterable, Identifiable, Sendable {
        case system = "Match iPad", light = "Light", sepia = "Sepia", gray = "Gray", dark = "Dark"
        public var id: Self { self }
    }
    public enum Width: String, Codable, CaseIterable, Identifiable, Sendable {
        case narrow = "Narrow", medium = "Medium", wide = "Wide"
        public var id: Self { self }
        public var ems: Int { switch self { case .narrow: 32; case .medium: 40; case .wide: 52 } }
    }
    public static let sizes = 13...32
    public var font = Font.serif
    public var size = 20
    public var theme = Theme.system
    public var width = Width.medium
    public var lineSpacing = 1.55

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ReaderStyle()
        font = (try? values.decodeIfPresent(Font.self, forKey: .font)) ?? defaults.font
        size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, (try? values.decodeIfPresent(Int.self, forKey: .size)) ?? defaults.size))
        theme = (try? values.decodeIfPresent(Theme.self, forKey: .theme)) ?? defaults.theme
        width = (try? values.decodeIfPresent(Width.self, forKey: .width)) ?? defaults.width
        let spacing = (try? values.decodeIfPresent(Double.self, forKey: .lineSpacing)) ?? defaults.lineSpacing
        lineSpacing = spacing.isFinite ? min(2.2, max(1.2, spacing)) : defaults.lineSpacing
    }
}

/// Page zoom steps (percent), as Safari offers them.
public enum BrowserZoom {
    public static let levels = [50, 75, 85, 100, 115, 125, 150, 175, 200, 250, 300]
    public static let range = 50...300
    public static func clamp(_ value: Int) -> Int { min(range.upperBound, max(range.lowerBound, value)) }
    public static func step(_ value: Int, larger: Bool) -> Int {
        let current = clamp(value)
        if larger { return levels.first { $0 > current } ?? range.upperBound }
        return levels.last { $0 < current } ?? range.lowerBound
    }
}

/// Choices that apply to one tab only, over its website's settings.
public struct BrowserTabOptions: Codable, Equatable, Sendable {
    public var websiteMode: BrowserWebsiteMode?
    public var appearance: BrowserAppearance?
    public var allowJavaScript: Bool?
    public var zoom: Int?

    public init(websiteMode: BrowserWebsiteMode? = nil, appearance: BrowserAppearance? = nil, allowJavaScript: Bool? = nil, zoom: Int? = nil) {
        self.websiteMode = websiteMode; self.appearance = appearance; self.allowJavaScript = allowJavaScript; self.zoom = zoom.map(BrowserZoom.clamp)
    }

    public var isEmpty: Bool { self == BrowserTabOptions() }
}

/// Settings remembered for a website (registrable domain): how its pages look and what they may use.
public struct BrowserSiteSettings: Codable, Equatable, Sendable {
    public static let maximumSites = 4_000
    public var websiteMode: BrowserWebsiteMode?
    public var appearance: BrowserAppearance?
    public var allowJavaScript: Bool?
    public var zoom: Int?
    public var camera: SitePermission?
    public var microphone: SitePermission?
    public var motion: SitePermission?
    /// Open articles on this site in Reader automatically.
    public var reader: Bool?
    /// Load the next page while scrolling, and pull down to reload; nil follows the browser setting.
    public var paging: BrowserPagingMode?
    public var pullToRefresh: Bool?
    /// Let the website ask for a passkey (security keys and nearby devices only in this browser).
    public var passkeys: Bool?
    /// The name the browser gives itself on this website, and the text of a custom one.
    public var agent: BrowserAgent?
    public var customAgent: String?

    public init() {}

    public var isEmpty: Bool { normalized() == BrowserSiteSettings() }

    /// Defaults dropped (zoom 100, Ask) and values clamped, so an all-default site leaves the store.
    public func normalized() -> BrowserSiteSettings {
        var value = self
        if let zoom = value.zoom { value.zoom = BrowserZoom.clamp(zoom) == 100 ? nil : BrowserZoom.clamp(zoom) }
        if value.camera == .ask { value.camera = nil }
        if value.microphone == .ask { value.microphone = nil }
        if value.motion == .ask { value.motion = nil }
        if value.reader == false { value.reader = nil }
        value.customAgent = value.agent == .custom ? BrowserAgent.cleanCustom(value.customAgent) : nil
        if value.agent == .custom, value.customAgent == nil { value.agent = nil }
        return value
    }
}

/// Which layer a resolved value came from.
public enum BrowserSettingOrigin: Sendable { case browser, site, tab }

/// The values in force for a tab: tab choice, then website setting, then the browser default.
public struct BrowserResolvedOptions: Equatable, Sendable {
    public let websiteMode: BrowserWebsiteMode
    public let appearance: BrowserAppearance
    public let allowJavaScript: Bool
    public let zoom: Int
    public let paging: BrowserPagingMode
    public let pullToRefresh: Bool
    public let passkeys: Bool
    public let agent: BrowserAgent
    /// The custom name, when `agent` is custom.
    public let customAgent: String?
    // Ordinary navigation and scrolling need the resolved values, not a String-keyed report.
    // Eight inline enum fields avoid allocating a hash table for every live-options lookup.
    private struct Sources: Sendable {
        var websiteMode = BrowserSettingOrigin.browser, appearance = BrowserSettingOrigin.browser
        var allowJavaScript = BrowserSettingOrigin.browser, zoom = BrowserSettingOrigin.browser
        var paging = BrowserSettingOrigin.browser, pullToRefresh = BrowserSettingOrigin.browser
        var passkeys = BrowserSettingOrigin.browser, agent = BrowserSettingOrigin.browser
    }
    private let sources: Sources
    /// Materialize the eight labels only when a caller requests a complete settings report.
    public var origins: [String: BrowserSettingOrigin] {
        ["websiteMode": sources.websiteMode, "appearance": sources.appearance,
         "allowJavaScript": sources.allowJavaScript, "zoom": sources.zoom,
         "paging": sources.paging, "pullToRefresh": sources.pullToRefresh,
         "passkeys": sources.passkeys, "agent": sources.agent]
    }

    public init(tab: BrowserTabOptions?, site: BrowserSiteSettings?, websiteMode defaultMode: BrowserWebsiteMode, appearance defaultAppearance: BrowserAppearance,
                paging defaultPaging: BrowserPagingMode = .overlay, pullToRefresh defaultRefresh: Bool = true, passkeys defaultPasskeys: Bool = false,
                agent defaultAgent: BrowserAgent = .automatic, customAgent defaultCustom: String? = nil) {
        var sources = Sources()
        func pick<T>(_ result: inout BrowserSettingOrigin, _ tabValue: T?, _ siteValue: T?, _ fallback: T) -> T {
            if let tabValue { result = .tab; return tabValue }
            if let siteValue { result = .site; return siteValue }
            return fallback
        }
        websiteMode = pick(&sources.websiteMode, tab?.websiteMode, site?.websiteMode, defaultMode)
        appearance = pick(&sources.appearance, tab?.appearance, site?.appearance, defaultAppearance)
        allowJavaScript = pick(&sources.allowJavaScript, tab?.allowJavaScript, site?.allowJavaScript, true)
        zoom = BrowserZoom.clamp(pick(&sources.zoom, tab?.zoom, site?.zoom, 100))
        paging = pick(&sources.paging, nil, site?.paging, defaultPaging)
        pullToRefresh = pick(&sources.pullToRefresh, nil, site?.pullToRefresh, defaultRefresh)
        passkeys = pick(&sources.passkeys, nil, site?.passkeys, defaultPasskeys)
        // A website's custom name goes with its own choice; a custom choice without a name is automatic.
        let siteAgent = site?.agent == .custom && BrowserAgent.cleanCustom(site?.customAgent) == nil ? nil : site?.agent
        let chosen = pick(&sources.agent, nil, siteAgent, defaultAgent)
        let custom = chosen == .custom ? BrowserAgent.cleanCustom(siteAgent == .custom ? site?.customAgent : defaultCustom) : nil
        agent = chosen == .custom && custom == nil ? .automatic : chosen
        customAgent = custom
        self.sources = sources
    }

    public func origin(_ field: String) -> BrowserSettingOrigin {
        switch field {
        case "websiteMode": sources.websiteMode
        case "appearance": sources.appearance
        case "allowJavaScript": sources.allowJavaScript
        case "zoom": sources.zoom
        case "paging": sources.paging
        case "pullToRefresh": sources.pullToRefresh
        case "passkeys": sources.passkeys
        case "agent": sources.agent
        default: .browser
        }
    }

    /// Website version, JavaScript, passkeys and the browser's name take effect only on a fresh load.
    public func requiresReload(from other: Self) -> Bool {
        websiteMode != other.websiteMode || allowJavaScript != other.allowJavaScript || passkeys != other.passkeys
            || agent != other.agent || customAgent != other.customAgent
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.websiteMode == right.websiteMode && left.appearance == right.appearance && left.allowJavaScript == right.allowJavaScript && left.zoom == right.zoom
            && left.paging == right.paging && left.pullToRefresh == right.pullToRefresh && left.passkeys == right.passkeys && left.agent == right.agent && left.customAgent == right.customAgent
    }
}

/// How many web views stay alive.
public enum BrowserResidency {
    /// 12 on a 16 GB iPad, 8 on 8 GB, 4 below.
    public static func limit(physicalMemory: UInt64) -> Int {
        let gigabytes = physicalMemory / (1_024 * 1_048_576)
        if gigabytes >= 12 { return 12 }
        if gigabytes >= 6 { return 8 }
        return 4
    }
}

/// JavaScript dialogs on one page: from the second, the person may block the rest; past 40 they stop anyway.
public struct BrowserDialogGate: Equatable, Sendable {
    public static let pageLimit = 40
    public private(set) var shown = 0
    public private(set) var blocked = false

    public init() {}

    public enum Decision: Equatable, Sendable { case show(offerBlock: Bool), suppress }

    public mutating func next() -> Decision {
        guard !blocked, shown < Self.pageLimit else { return .suppress }
        shown += 1
        return .show(offerBlock: shown >= 2)
    }

    public mutating func block() { blocked = true }
}
