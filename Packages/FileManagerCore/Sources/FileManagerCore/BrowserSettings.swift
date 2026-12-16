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

public enum BrowserAppearance: String, Codable, CaseIterable, Identifiable, Sendable {
    case system = "Match iPad", light = "Light", dark = "Dark"
    public var id: Self { self }
}

public enum BrowserDownloadQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case best = "Best available", fullHD = "Up to 1080p", hd = "Up to 720p", economy = "Up to 480p"

    public var id: Self { self }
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
}

/// How plain-HTTP addresses are handled.
public enum BrowserHTTPSMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Try HTTPS first and fall back to HTTP quietly when the site has no secure version.
    case automatic = "Upgrade automatically"
    /// Try HTTPS first and ask before loading a site over HTTP.
    case only = "HTTPS only"
    case off = "Off"
    public var id: Self { self }
}

/// How long history is kept.
public enum BrowserHistoryRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case day = "One day", week = "One week", month = "One month", year = "One year", forever = "Until I remove it"
    public var id: Self { self }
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
    public var infinitePaging: Bool?
    public var pullToRefresh: Bool?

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
    public let infinitePaging: Bool
    public let pullToRefresh: Bool
    public let origins: [String: BrowserSettingOrigin]

    public init(tab: BrowserTabOptions?, site: BrowserSiteSettings?, websiteMode defaultMode: BrowserWebsiteMode, appearance defaultAppearance: BrowserAppearance,
                infinitePaging defaultPaging: Bool = true, pullToRefresh defaultRefresh: Bool = true) {
        var origins: [String: BrowserSettingOrigin] = [:]
        func pick<T>(_ name: String, _ tabValue: T?, _ siteValue: T?, _ fallback: T) -> T {
            if let tabValue { origins[name] = .tab; return tabValue }
            if let siteValue { origins[name] = .site; return siteValue }
            origins[name] = .browser
            return fallback
        }
        websiteMode = pick("websiteMode", tab?.websiteMode, site?.websiteMode, defaultMode)
        appearance = pick("appearance", tab?.appearance, site?.appearance, defaultAppearance)
        allowJavaScript = pick("allowJavaScript", tab?.allowJavaScript, site?.allowJavaScript, true)
        zoom = BrowserZoom.clamp(pick("zoom", tab?.zoom, site?.zoom, 100))
        infinitePaging = pick("infinitePaging", nil, site?.infinitePaging, defaultPaging)
        pullToRefresh = pick("pullToRefresh", nil, site?.pullToRefresh, defaultRefresh)
        self.origins = origins
    }

    public func origin(_ field: String) -> BrowserSettingOrigin { origins[field] ?? .browser }

    /// Website version and JavaScript take effect only on a fresh load.
    public func requiresReload(from other: Self) -> Bool {
        websiteMode != other.websiteMode || allowJavaScript != other.allowJavaScript
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.websiteMode == right.websiteMode && left.appearance == right.appearance && left.allowJavaScript == right.allowJavaScript && left.zoom == right.zoom
            && left.infinitePaging == right.infinitePaging && left.pullToRefresh == right.pullToRefresh
    }
}

/// How many web views stay alive, and which ones leave first.
public enum BrowserResidency {
    /// 12 on a 16 GB iPad, 8 on 8 GB, 4 below.
    public static func limit(physicalMemory: UInt64) -> Int {
        let gigabytes = physicalMemory / (1_024 * 1_048_576)
        if gigabytes >= 12 { return 12 }
        if gigabytes >= 6 { return 8 }
        return 4
    }

    /// Least recently used first, never a pinned one (visible panes, pages with an open dialog), until at most `limit` stay.
    public static func victims<ID: Hashable>(recency: [ID], pinned: Set<ID>, limit: Int) -> [ID] {
        let excess = recency.count - max(0, limit)
        guard excess > 0 else { return [] }
        return Array(recency.lazy.filter { !pinned.contains($0) }.prefix(excess))
    }
}

/// Browser chrome follows deliberate finger motion. Scroll-view bounce, deceleration and
/// offset changes from resizing the viewport are never treated as gestures.
public struct BrowserBarScroll: Equatable, Sendable {
    public private(set) var visibility = 1.0
    public var collapsed: Bool { visibility == 0 }
    private var downDistance = 0.0
    private var fastDownSince: Double?
    private var revealedWhileReading = false
    private var revealing = false
    private var topPull = false
    private var start: Double?
    private var priorOffset: Double?

    public init() {}

    public mutating func begin(offset: Double) {
        start = visibility
        priorOffset = offset.isFinite ? offset : nil
    }

    @discardableResult
    public mutating func update(offset: Double, contentHeight: Double, viewportHeight: Double,
                                delta: Double, velocity: Double, time: Double) -> Bool {
        guard offset.isFinite, contentHeight.isFinite, viewportHeight.isFinite,
              delta.isFinite, velocity.isFinite, time.isFinite else { return false }
        let before = visibility
        if start == nil { begin(offset: offset) }
        let previous = priorOffset ?? offset
        defer { priorOffset = offset }

        if viewportHeight <= 0 || contentHeight - viewportHeight < 55 {
            reset()
        } else if delta < 0 {
            downDistance = 0
            fastDownSince = nil
            if offset <= 2 {
                // Ignore the part of this movement that brought the document up to its top.
                let pull = max(0, -delta - max(0, previous - 2))
                topPull = topPull || pull > 0
                revealing = revealing || topPull
                visibility = min(1, visibility + pull / 94)
            } else if visibility < 1, velocity < -360 || revealing {
                revealing = true
                visibility = min(1, visibility - delta / 105)
            }
        } else if delta > 0 {
            if velocity >= 760 {
                if fastDownSince == nil { fastDownSince = time }
                if time - (fastDownSince ?? time) >= 1 {
                    revealedWhileReading = true
                    visibility = 1
                }
            } else { fastDownSince = nil }
            if !revealedWhileReading {
                if revealing {
                    visibility = max(0, visibility - delta / (topPull ? 94 : 105))
                    if visibility == 0 { revealing = false; topPull = false }
                } else if offset > 52 {
                    let previousDistance = max(0, downDistance - 22)
                    downDistance += delta
                    let travel = max(0, downDistance - 22) - previousDistance
                    visibility = max(0, visibility - travel / 74)
                }
            }
        }
        return before != visibility
    }

    public mutating func finish(cancelled: Bool) {
        if cancelled, let start { visibility = start }
        else { visibility = topPull || visibility >= 0.5 ? 1 : 0 }
        revealing = false
        topPull = false
        downDistance = 0
        fastDownSince = nil
        revealedWhileReading = false
        start = nil
        priorOffset = nil
    }

    public mutating func reset() { self = Self() }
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
    public mutating func pageChanged() { self = BrowserDialogGate() }
}
