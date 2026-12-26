import Foundation

/// The last trusted tap or key press the shield script saw in a tab, with what it landed on.
public struct ShieldActivation: Sendable, Equatable {
    /// Seconds on the caller's monotonic clock.
    public var time: Double
    /// A link, button or form control (not a bare container or the page itself).
    public var interactive: Bool
    /// The element looked like a click-jacking overlay: invisible, or an empty layer over most of the page.
    public var overlay: Bool
    /// The tap landed on a video or audio player (its surface or controls).
    public var media: Bool
    /// The link the tap landed on, if any.
    public var link: URL?
    /// The site of the frame that received the tap.
    public var site: String
    public init(time: Double, interactive: Bool, overlay: Bool, media: Bool = false, link: URL? = nil, site: String) {
        self.time = time; self.interactive = interactive; self.overlay = overlay; self.media = media; self.link = link; self.site = site
    }
}

public enum ShieldSitePopups: String, Codable, Sendable, CaseIterable {
    case automatic, allow, block
}

/// Why the shield stopped something; shown in the shield panel and banner.
public enum ShieldBlockReason: String, Sendable, Equatable, CaseIterable {
    case notTapped, overlay, hijackedLink, playerTap, listed, flood, perTabLimit, sitePolicy, crossSiteFrame, unrequestedRedirect, reload
}

public enum ShieldPopupVerdict: Sendable, Equatable {
    case allow(background: Bool)
    case block(ShieldBlockReason)
}

/// Per-site token bucket: a site may open `capacity` windows, refilled over `window` seconds.
public struct ShieldRateLimiter: Sendable {
    public let capacity: Double
    public let window: Double
    private var buckets: [String: (tokens: Double, time: Double)] = [:]

    public init(capacity: Int = 3, window: Double = 10) {
        self.capacity = Double(max(1, capacity)); self.window = max(0.001, window)
    }

    /// Takes one token for `site` at `now`; false when the site has used its allowance.
    public mutating func take(_ site: String, now: Double) -> Bool {
        var bucket = buckets[site] ?? (capacity, now)
        let elapsed = max(0, now - bucket.time)
        bucket.tokens = min(capacity, bucket.tokens + elapsed * capacity / window)
        bucket.time = max(bucket.time, now)
        guard bucket.tokens >= 1 else { buckets[site] = bucket; return false }
        bucket.tokens -= 1
        buckets[site] = bucket
        if buckets.count > 512 { prune(now: now) }
        return true
    }

    /// Whether `site` could open a window now, without using a token.
    public func available(_ site: String, now: Double) -> Bool {
        guard let bucket = buckets[site] else { return true }
        return min(capacity, bucket.tokens + max(0, now - bucket.time) * capacity / window) >= 1
    }

    private mutating func prune(now: Double) {
        buckets = buckets.filter { now - $0.value.time < window }
    }
}

/// Pop-up, opener-redirect and tab-flood decisions. Pure, so every rule is tested on the host.
public enum ShieldPolicy {
    /// A tap opens at most one window, within this many seconds.
    public static let activationWindow = 1.0
    /// After a pop-up is opened or blocked, the opener ignores unrequested navigations this long.
    public static let openerGuard = 3.0
    /// Pop-ups one tab may keep open at once.
    public static let popupsPerTab = 5

    public struct PopupRequest: Sendable {
        public var now: Double
        /// WebKit reports a real link click (`target=_blank`); window.open calls are not.
        public var linkActivated: Bool
        public var target: URL?
        public var openerSite: String
        public var activation: ShieldActivation?
        /// Filter lists name the target as an ad or pop-under destination.
        public var listed: Bool
        public var shieldsUp: Bool
        public var blockPopups: Bool
        public var sitePolicy: ShieldSitePopups
        public var openPopups: Int
        /// The opener recently tried to open blocked windows (pop-unders stay behind it).
        public var recentlyBlocked: Bool
        public init(now: Double, linkActivated: Bool, target: URL?, openerSite: String, activation: ShieldActivation?, listed: Bool,
                    shieldsUp: Bool, blockPopups: Bool, sitePolicy: ShieldSitePopups, openPopups: Int, recentlyBlocked: Bool) {
            self.now = now; self.linkActivated = linkActivated; self.target = target; self.openerSite = openerSite
            self.activation = activation; self.listed = listed; self.shieldsUp = shieldsUp; self.blockPopups = blockPopups
            self.sitePolicy = sitePolicy; self.openPopups = openPopups; self.recentlyBlocked = recentlyBlocked
        }
    }

    /// Sites whose sign-in, payment and sharing windows open from ordinary buttons; they open in front.
    public static let trustedPopupSites: Set<String> = [
        "google.com", "apple.com", "microsoftonline.com", "live.com", "microsoft.com", "facebook.com", "x.com", "twitter.com",
        "github.com", "gitlab.com", "paypal.com", "stripe.com", "discord.com", "linkedin.com", "reddit.com", "pinterest.com",
        "whatsapp.com", "telegram.org", "amazon.com", "yahoo.com", "okta.com", "auth0.com", "dropbox.com", "spotify.com",
        "twitch.tv", "steamcommunity.com", "yandex.ru", "vk.com", "line.me", "tiktok.com", "instagram.com", "youtube.com"
    ]

    public static func decide(_ request: PopupRequest, limiter: inout ShieldRateLimiter, sites: PublicSuffixList) -> ShieldPopupVerdict {
        if request.sitePolicy == .block { return .block(.sitePolicy) }
        // An explicit Allow (also used when Shields is down) skips content/gesture checks, not
        // the browser's finite allocation limits. This matches an individually allowed popup.
        if request.sitePolicy == .allow {
            guard request.openPopups < popupsPerTab else { return .block(.perTabLimit) }
            return limiter.take(request.openerSite, now: request.now) ? .allow(background: false) : .block(.flood)
        }
        let targetSite = request.target.flatMap(\.host).map { sites.site($0) }
        let crossSite = targetSite.map { $0 != request.openerSite } ?? false
        let activation = request.activation.flatMap { request.now - $0.time >= -0.05 && request.now - $0.time <= activationWindow ? $0 : nil }
        if request.shieldsUp && request.blockPopups {
            if request.listed { return .block(.listed) }
            guard let activation else { return .block(.notTapped) }
            if activation.overlay { return .block(.overlay) }
            if let link = activation.link, let target = request.target, !sameDocument(link, target),
               sites.site(link.host ?? "") != targetSite {
                // A tap on one link that opens a different site is a hijacked click.
                return .block(.hijackedLink)
            }
            if !request.linkActivated {
                if !activation.interactive { return .block(.notTapped) }
                // Play, pause and seek controls never need a window on another site.
                if activation.media, crossSite { return .block(.playerTap) }
            }
        }
        if request.openPopups >= popupsPerTab { return .block(.perTabLimit) }
        guard limiter.take(request.openerSite, now: request.now) else { return .block(.flood) }
        guard request.shieldsUp else { return .allow(background: false) }
        let followsLink = request.linkActivated || activation?.link != nil
        let trusted = targetSite.map(trustedPopupSites.contains) ?? false
        return .allow(background: request.recentlyBlocked || (crossSite && !followsLink && !trusted))
    }

    static func sameDocument(_ first: URL, _ second: URL) -> Bool {
        func key(_ url: URL) -> String {
            var text = url.absoluteString
            if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
            return text.lowercased()
        }
        return key(first) == key(second)
    }

    public enum NavigationKind: Sendable, Equatable { case link, form, backForward, reload, other }

    public struct NavigationRequest: Sendable {
        public var now: Double
        public var kind: NavigationKind
        /// The app started it (address bar, bookmark, reload button).
        public var appInitiated: Bool
        /// The navigation continues one the person started (server redirects shortly after a tap or typed address).
        public var userChain: Bool
        public var destination: URL
        public var currentSite: String?
        public var sourceIsCrossSiteFrame: Bool
        public var activation: ShieldActivation?
        public var guardUntil: Double?
        public var listed: Bool
        public var shieldsUp: Bool
        public init(now: Double, kind: NavigationKind, appInitiated: Bool, userChain: Bool, destination: URL, currentSite: String?,
                    sourceIsCrossSiteFrame: Bool, activation: ShieldActivation?, guardUntil: Double?, listed: Bool, shieldsUp: Bool) {
            self.now = now; self.kind = kind; self.appInitiated = appInitiated; self.userChain = userChain; self.destination = destination
            self.currentSite = currentSite; self.sourceIsCrossSiteFrame = sourceIsCrossSiteFrame; self.activation = activation
            self.guardUntil = guardUntil; self.listed = listed; self.shieldsUp = shieldsUp
        }
    }

    /// Decides a main-frame navigation. Only navigations the person did not ask for are ever stopped.
    public static func decide(_ request: NavigationRequest, sites: PublicSuffixList) -> ShieldBlockReason? {
        guard request.shieldsUp, !request.appInitiated, request.kind != .backForward else { return nil }
        let activation = request.activation.flatMap { request.now - $0.time >= -0.05 && request.now - $0.time <= activationWindow ? $0 : nil }
        let tapped = activation.map { !$0.overlay } ?? false
        let destinationSite = sites.site(request.destination.host ?? "")
        let crossSite = request.currentSite.map { $0 != destinationSite } ?? false
        // An ad frame may not move the page unless the person tapped a link inside it.
        if request.sourceIsCrossSiteFrame, crossSite, !(request.kind == .link && tapped) { return .crossSiteFrame }
        if activation?.overlay == true, crossSite { return .overlay }
        if let until = request.guardUntil, request.now <= until {
            // A tap that opened (or tried to open) a window must not also reload or move this page.
            if request.kind == .reload { return .reload }
            if crossSite {
                if request.kind == .other, !request.userChain { return .unrequestedRedirect }
                if request.kind != .other, !tapped { return .unrequestedRedirect }
                if request.kind == .link, let link = activation?.link, sites.site(link.host ?? "") != destinationSite { return .hijackedLink }
            }
        }
        // Scripted jumps and meta refreshes to listed ad or malware hosts.
        if request.listed, request.kind == .other, !request.userChain, request.currentSite != nil { return .listed }
        return nil
    }
}
