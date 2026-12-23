import FileManagerCore

// How the shield names its decisions, switches, methods and scopes to people.

extension ShieldBlockReason {
    var title: String {
        switch self {
        case .notTapped: "Opened without a tap"
        case .overlay: "Hidden click-jacking layer"
        case .hijackedLink: "Link hijacked to another site"
        case .playerTap: "Video player tap"
        case .listed: "Ad or pop-under address"
        case .flood: "Too many pop-ups at once"
        case .perTabLimit: "Too many pop-ups from this tab"
        case .sitePolicy: "Pop-ups blocked for this site"
        case .crossSiteFrame: "Ad frame tried to leave the page"
        case .unrequestedRedirect: "Redirect after a pop-up"
        case .reload: "Reload after a pop-up"
        }
    }
}

extension ShieldEffectiveSettings.Switch {
    var title: String {
        switch self {
        case .shields: "Shields"
        case .popups: "Pop-up blocker"
        case .ads: "Block ads"
        case .trackers: "Block trackers"
        case .malware: "Block scam and malware sites"
        case .cosmetic: "Hide ads and clutter"
        case .scriptlets: "Page fixes from lists"
        case .redirects: "Redirect blocker"
        case .overlays: "Defuse click-jacking layers"
        case .autoplay: "Stop autoplaying ads"
        case .antiAdblock: "Anti-adblock defense"
        case .stealth: "Anti-adblock stealth"
        case .cloak: "Anti-adblock cloak"
        case .removeWall: "Remove ad-blocker walls"
        }
    }

    var detail: String {
        switch self {
        case .shields: "Every shield below."
        case .popups: "Windows need a real tap; pop-unders and floods are stopped."
        case .ads: "Ad servers and ad scripts from the ad and regional lists."
        case .trackers: "Analytics, fingerprinting and tracking requests."
        case .malware: "Scam, malware and fake-download sites."
        case .cosmetic: "Hides ad slots and leftovers the lists name."
        case .scriptlets: "Small built-in fixes lists apply against anti-adblock walls and pop-unders."
        case .redirects: "Stops reloads and redirects after pop-ups, and ad frames moving the page."
        case .overlays: "Invisible layers that catch taps are passed through."
        case .autoplay: "Tiny or hidden videos playing sound are paused."
        case .antiAdblock: "Blocked ad scripts look loaded; ad-blocker detectors are defused."
        case .stealth: "Skips generic hiding, which detectors notice. Use it where a site still complains."
        case .cloak: "Hidden bait elements report believable sizes to detectors."
        case .removeWall: "Removes detected “disable your ad blocker” overlays automatically."
        }
    }

    var symbol: String {
        switch self {
        case .shields: "shield.lefthalf.filled"
        case .popups: "macwindow.badge.plus"
        case .ads: "rectangle.slash"
        case .trackers: "eye.trianglebadge.exclamationmark"
        case .malware: "exclamationmark.shield"
        case .cosmetic: "eye.slash"
        case .scriptlets: "wrench.and.screwdriver"
        case .redirects: "arrow.uturn.left"
        case .overlays: "hand.tap"
        case .autoplay: "speaker.slash"
        case .antiAdblock: "theatermasks"
        case .stealth: "figure.walk.motion"
        case .cloak: "theatermask.and.paintbrush"
        case .removeWall: "rectangle.on.rectangle.slash"
        }
    }

    /// The switches people turn on or off per scope, in the order the panel lists them (the anti-adblock
    /// switches are chosen together as a method).
    static let components: [Self] = [.ads, .trackers, .malware, .cosmetic, .scriptlets, .popups, .redirects, .overlays, .autoplay, .removeWall]
    static let antiAdblock: Set<Self> = [.antiAdblock, .stealth, .cloak]
}

extension ShieldAntiAdblockMethod {
    var title: String {
        switch self {
        case .standard: "Standard"
        case .stealth: "Stealth"
        case .cloak: "Cloak"
        case .stealthCloak: "Stealth + Cloak"
        case .letAdsLoad: "Let Ads Load, Hide Them"
        case .off: "Off"
        }
    }

    var detail: String {
        switch self {
        case .standard: "Ads are blocked; blocked ad scripts look loaded and ad-blocker detectors are defused."
        case .stealth: "Like Standard, without generic element hiding: detectors find nothing hidden. A few more ad leftovers may show."
        case .cloak: "Like Standard, and hidden bait elements report believable sizes and styles when detectors measure them."
        case .stealthCloak: "Stealth and Cloak together, for the most stubborn detectors."
        case .letAdsLoad: "Ad requests load, for sites that check their ad scripts really ran; ads stay hidden and trackers blocked."
        case .off: "No stand-ins or defusers. For sites where the defense itself causes trouble."
        }
    }

    var symbol: String {
        switch self {
        case .standard: "shield.lefthalf.filled"
        case .stealth: "figure.walk.motion"
        case .cloak: "theatermask.and.paintbrush"
        case .stealthCloak: "theatermasks"
        case .letAdsLoad: "eye.slash.circle"
        case .off: "shield.slash"
        }
    }
}

extension ShieldScope {
    /// "Website", "Domain", "Page"; prefixes read "Pages".
    var kindTitle: String {
        switch self {
        case .site: "Website"
        case .host: "Domain"
        case .page: isPrefix ? "Pages" : "Page"
        }
    }

    /// `example.com`, `www.example.com`, `www.example.com/watch`.
    var title: String {
        switch self {
        case .site(let site): site
        case .host(let host): host
        case .page(let host, let path): host + (path.removingPercentEncoding ?? path)
        }
    }
}
