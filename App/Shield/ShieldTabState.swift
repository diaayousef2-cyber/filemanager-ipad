import SwiftUI
import FileManagerCore

/// What the shield stopped on the current page of one tab.
struct ShieldPageStats: Equatable {
    var requests = 0
    var popups = 0
    var redirects = 0
    var overlays = 0
    var autoplay = 0
    var hidden = 0
    var walls = 0
    var total: Int { requests + popups + redirects + overlays + autoplay + hidden + walls }
}

struct ShieldBlockedPopup: Identifiable, Equatable {
    let id = UUID()
    let url: URL?
    /// The opener when this request occurred, not whichever page its tab later shows.
    let source: URL?
    let reason: ShieldBlockReason
    let date = Date()
}

/// Requests the lists blocked on the current page, in first-seen order with counts (memory only, bounded).
struct ShieldRequestLog: Equatable {
    static let limit = 400
    private(set) var addresses: [String] = []
    private(set) var counts: [String: Int] = [:]
    var isEmpty: Bool { addresses.isEmpty }

    mutating func add(_ address: String) {
        if let count = counts[address] { counts[address] = count + 1; return }
        guard addresses.count < Self.limit else { return }
        addresses.append(address)
        counts[address] = 1
    }

    /// Blocked addresses grouped by host, busiest host first.
    var byHost: [(host: String, addresses: [String], count: Int)] {
        var groups: [String: [String]] = [:], order: [String] = []
        for address in addresses {
            let host = URL(string: address)?.host ?? address
            if groups[host] == nil { order.append(host) }
            groups[host, default: []].append(address)
        }
        return order.map { host in (host, groups[host]!, groups[host]!.reduce(0) { $0 + (counts[$1] ?? 0) }) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.host < $1.host }
    }
}

/// A short message over the page after the shield acted.
struct ShieldNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case popups(count: Int, site: String, last: URL?)
        case redirect(URL)
        /// An anti-adblock wall; `trying` is the method the page was just reloaded with, if any.
        case wall(site: String, trying: ShieldAntiAdblockMethod?)
    }
    let id = UUID()
    var kind: Kind
}

/// The element picker's state while "Hide Elements" is on.
struct ShieldZapper: Equatable {
    let tab: UUID
    var scope: ShieldScope
    var selector: String?
    var label: String?
    var matches = 0
    var hidden = 0
}

/// Shield bookkeeping for one tab; memory only.
struct ShieldTabState {
    var activation: ShieldActivation?
    /// After a pop-up, unrequested reloads and redirects of this tab are stopped until then.
    var guardUntil: Double?
    /// A navigation the person or the app started is in progress; its redirects are expected.
    var chainUntil: Double?
    var expected: String?
    /// Where the tab went, so that a website that adds a tracking parameter itself is not cleaned for ever.
    var trail = TrackingParameters.Trail()
    var expectedAt: Double = 0
    var blocked: [ShieldBlockedPopup] = []
    var lastBlocked: Double?
    var stats = ShieldPageStats()
    /// Scriptlets installed for each frame host on the current page.
    var frameRules: [String: [ShieldScriptletCall]] = [:]
    /// Everything else lists run on the current page (hiding, styles, stand-ins).
    var rules = ShieldPageRules()
    var host: String?
    var opener: UUID?
    /// Never overwritten by redirects or later navigation in the pop-up.
    var popupWasOpened = false
    var popupSource: URL?
    var popupInitial: URL?
    /// The page the settings were resolved for.
    var page: URL?
    var effective = ShieldEffectiveSettings()
    var requests = ShieldRequestLog()
    /// Generic selectors applied on demand on this page (for the inspector), bounded.
    var applied: [String] = []
    var wall = false
    /// The page answers a form that was sent: loading it again would send it twice.
    var posted = false
}

/// One element-hiding rule as the "Hidden on This Page" inspector shows it.
struct ShieldHiddenItem: Identifiable, Equatable {
    enum Origin: String { case site = "Site filter", generic = "Generic filter", yours = "Hidden by you" }
    var id: String { selector }
    let selector: String
    let origin: Origin
    let count: Int
    let shown: Bool
}
