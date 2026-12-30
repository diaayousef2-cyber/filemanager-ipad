import Foundation
import FileManagerCore

/// Attribution for the rule manager, not a scripting handle. Only origin/path
/// are needed for matching; transient redirect tokens and fragments stay out
/// of saved history. Incognito tabs never enter the session document.
struct BrowserPopupAttribution: Codable, Equatable {
    var source: URL?
    var initial: URL
    init?(source: URL?, initial: URL) {
        guard let safe = Self.ruleAddress(initial) else { return nil }
        self.initial = safe; self.source = source.flatMap(Self.ruleAddress)
    }
    private static func ruleAddress(_ url: URL) -> URL? {
        guard url.absoluteString.utf8.count <= 8192, HTTPPolicy.allowed(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil; parts.fragment = nil
        return parts.url
    }
}

struct BrowserTab: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = "New Tab"
    var address = "about:blank"
    var options: BrowserTabOptions?
    var group: UUID?
    /// The tab this one was opened from; Back returns to it.
    var opener: UUID?
    /// In which life of that tab; nil: its first. Not saved, like `lives`: after a restart every tab opens a new group.
    var openerLife: Int?
    /// Where its owner sent it somewhere by hand; nil: nowhere yet.
    var lives: BrowserTabLives?
    var popup: BrowserPopupAttribution?
    /// The window it is open in, when that is not the leading one (`BrowserModel+Windows.swift`).
    var window: UUID?
    /// A circle before the strip that only its own menu closes; nil: an ordinary tab. (Nothing to do with pages that are
    /// kept in memory.)
    var pinned: Bool?
    var isPinned: Bool { pinned == true }
    private enum CodingKeys: String, CodingKey { case id, title, address, options, group, opener, popup, window, pinned }
    /// Both together.
    var link: BrowserTabLink<UUID>? {
        get { opener.map { BrowserTabLink($0, life: openerLife ?? 0) } }
        set { opener = newValue?.opener; openerLife = newValue.flatMap { $0.life == 0 ? nil : $0.life } }
    }
}

extension BrowserTab {
    /// A tab keeps its page even when one of its choices cannot be read.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let address = (try? values.decode(String.self, forKey: .address)) ?? "about:blank"
        // An empty tab may have shown a saved page, which is not opened again by itself.
        let opener = try? values.decode(UUID.self, forKey: .opener)
        self.init(id: try values.decode(UUID.self, forKey: .id), title: address == "about:blank" ? "New Tab" : (try? values.decode(String.self, forKey: .title)) ?? "New Tab",
                  address: address, options: try? values.decode(BrowserTabOptions.self, forKey: .options),
                  group: try? values.decode(UUID.self, forKey: .group), opener: opener,
                  openerLife: opener == nil ? nil : BrowserTabLives.earlier,
                  popup: try? values.decode(BrowserPopupAttribution.self, forKey: .popup), window: try? values.decode(UUID.self, forKey: .window),
                  pinned: (try? values.decode(Bool.self, forKey: .pinned)) == true ? true : nil)
    }
}

struct BrowserSession: Identifiable, Codable {
    var id = UUID()
    var name: String
    /// A symbol or emoji chosen for it (`BrowserSessionMark`); nil: the first letter of its name.
    var icon: String?
    var tabs: [BrowserTab] = [BrowserTab()]
    var selected: UUID?
    var incognito: Bool?
    var groups: [BrowserTabGroup]?
    var split: BrowserSplit?
}

/// The browser keeps three files so a navigation never rewrites bookmarks or settings, and a settings
/// change never rewrites history. When each is written: `BrowserModel+Persistence.swift`.
typealias BrowserFilePart = VaultBrowserPart
