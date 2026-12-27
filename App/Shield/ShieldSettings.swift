import Foundation
import FileManagerCore

/// A filter list the shield can use: bundled with the app or added from a URL.
struct ShieldListInfo: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var summary: String
    var category: String
    var enabledByDefault: Bool
    var url: URL?
    var bundledFile: String?
    var bundledVersion: String
    var bundledSHA: String
    var custom: Bool
    var group: ShieldListGroup { ShieldListGroup(category: category) }
}

/// Per-list choices and the downloaded copy that replaces the bundled snapshot.
struct ShieldListState: Codable, Equatable, Sendable {
    var enabled: Bool?
    var updated: Date?
    var version: String?
    var sha256: String?
    var bytes: Int?
}

struct ShieldCustomList: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var url: URL
}

/// What got past a website's ad-blocker check, found without asking and used from then on.
struct ShieldLearned: Codable, Equatable, Sendable {
    var method: ShieldAntiAdblockMethod?
    var removeWall: Bool?
    var date = Date.distantPast
}

/// Everything the person chose for the shield. Saved with the browser snapshot; nothing else is written.
struct ShieldSettings: Codable, Equatable, Sendable {
    static let maximumScopes = 2_000
    static let maximumCustomLists = 8
    static let maximumLearned = 1_000
    static let maximumMyFilters = 256 * 1_024

    /// Browser-wide value of every switch; scopes override them.
    var defaults = ShieldScopeSettings.defaults
    /// Website (`example.com`), domain (`=www.example.com`) and page (`www.example.com/path`) settings.
    var scopes: [String: ShieldScopeSettings] = [:]
    var popupRules = PopupRuleBook()
    /// Watch pages for anti-adblock walls.
    var detectWalls = true
    /// When a wall appears, reload with the next anti-adblock method (once each) before asking.
    var autoEscalate = true
    var autoUpdate = true
    var lastUpdate: Date?
    var lists: [String: ShieldListState] = [:]
    var custom: [ShieldCustomList] = []
    /// The person's own filters in uBlock Origin syntax, compiled with the lists.
    var myFilters = ""
    var totalBlocked = 0
    /// What worked on websites that look for ad blockers, by registrable domain.
    var learned: [String: ShieldLearned] = [:]

    init() {}

    /// Keeps what was learned about a site; the oldest leave when there are too many.
    mutating func remember(_ value: ShieldLearned, for site: String) {
        learned[site] = value
        while learned.count > Self.maximumLearned, let oldest = learned.min(by: { $0.value.date < $1.value.date }) { learned[oldest.key] = nil }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? values.decodeIfPresent(type, forKey: key)) ?? nil }
        defaults = Self.complete(value(ShieldScopeSettings.self, .defaults) ?? .defaults)
        let saved = value([String: ShieldScopeSettings].self, .scopes) ?? [:]
        scopes = Dictionary(uniqueKeysWithValues: saved.filter { ShieldScope(key: $0.key) != nil && !$0.value.isEmpty }.sorted { $0.key < $1.key }
            .prefix(Self.maximumScopes).map { ($0.key, $0.value) })
        popupRules = value(PopupRuleBook.self, .popupRules) ?? PopupRuleBook()
        detectWalls = value(Bool.self, .detectWalls) ?? true
        autoEscalate = value(Bool.self, .autoEscalate) ?? true
        autoUpdate = value(Bool.self, .autoUpdate) ?? true
        lastUpdate = value(Date.self, .lastUpdate)
        lists = value([String: ShieldListState].self, .lists) ?? [:]
        custom = Array((value([ShieldCustomList].self, .custom) ?? []).prefix(Self.maximumCustomLists))
        myFilters = String(decoding: Array((value(String.self, .myFilters) ?? "").utf8.prefix(Self.maximumMyFilters)), as: UTF8.self)
        totalBlocked = max(0, value(Int.self, .totalBlocked) ?? 0)
        learned = value([String: ShieldLearned].self, .learned) ?? [:]
    }

    /// Browser-wide defaults always set every switch (shields stay on: they are turned off per scope).
    static func complete(_ value: ShieldScopeSettings) -> ShieldScopeSettings {
        let base = ShieldScopeSettings.defaults
        return ShieldScopeSettings(shields: true, popups: value.popups ?? base.popups, ads: value.ads ?? base.ads, trackers: value.trackers ?? base.trackers,
                                   malware: value.malware ?? base.malware, cosmetic: value.cosmetic ?? base.cosmetic, scriptlets: value.scriptlets ?? base.scriptlets,
                                   redirects: value.redirects ?? base.redirects, overlays: value.overlays ?? base.overlays, autoplay: value.autoplay ?? base.autoplay,
                                   antiAdblock: value.antiAdblock ?? base.antiAdblock, stealth: value.stealth ?? base.stealth, cloak: value.cloak ?? base.cloak,
                                   removeWall: value.removeWall ?? base.removeWall)
    }

    func isEnabled(_ list: ShieldListInfo) -> Bool { lists[list.id]?.enabled ?? list.enabledByDefault }
}

/// What the person's choices add to the compiled lists: request allows (network lists) and the
/// selectors shown somewhere (element-hiding lists).
struct ShieldUserCompile: Equatable, Sendable {
    var exceptions: [String] = []
    var shown: [String: String] = [:]
}

/// A window's unsaved text and the saved version it started editing. Never persisted or shared.
struct ShieldFiltersDraft: Equatable {
    private(set) var base: String
    var text: String

    init(saved: String) { base = saved; text = saved }
    var edited: Bool { text != base }
    func conflicts(with saved: String) -> Bool { edited && saved != base && saved != text }

    mutating func observe(saved: String) {
        if !edited || text == saved { self = Self(saved: saved) }
    }
}
