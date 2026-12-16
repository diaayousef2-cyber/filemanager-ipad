import Foundation

public enum PlaylistMode: String, Codable, CaseIterable, Sendable {
    case once, repeatAll, repeatOne, shuffle
    public var title: String {
        switch self { case .once: return "Play once"; case .repeatAll: return "Repeat all"; case .repeatOne: return "Repeat one"; case .shuffle: return "Shuffle" }
    }
    public var symbol: String {
        switch self { case .once: return "play"; case .repeatAll: return "repeat"; case .repeatOne: return "repeat.1"; case .shuffle: return "shuffle" }
    }
}
public struct PlaylistReference: Codable, Hashable, Sendable {
    public var path: String?
    public var item: UUID?
    public init(path: String? = nil, item: UUID? = nil) { self.path = path; self.item = item }
}
public enum SlideshowTransition: String, Codable, CaseIterable, Sendable {
    /// `plain`, not `none`: an optional transition's `.none` would be ambiguous.
    case plain, crossfade, kenBurns
    public var title: String { switch self { case .plain: return "None"; case .crossfade: return "Cross-fade"; case .kenBurns: return "Ken Burns" } }
}
public struct MediaPlaylist: Codable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var mode: PlaylistMode
    public var slides: Double
    public var entries: [PlaylistReference]
    /// Present for smart playlists: the media come from these rules, `entries` stays empty.
    public var rules: SmartRules?
    public var transition: SlideshowTransition?
    /// Audio played in a loop while photos are shown.
    public var music: PlaylistReference?
    public init(name: String, id: UUID = UUID(), mode: PlaylistMode = .once, slides: Double = 6, entries: [PlaylistReference] = [], rules: SmartRules? = nil) {
        self.id = id; self.name = name; self.mode = mode; self.slides = slides; self.entries = entries; self.rules = rules
    }
    public var smart: Bool { rules != nil }
    public static func validate(_ lists: [Self], privateMode: Bool) throws {
        guard lists.count <= 10_000, Set(lists.map(\.id)).count == lists.count,
              lists.reduce(0, { $0 + $1.entries.count }) <= 500_000 else { throw FMError.tooLarge }
        for list in lists {
            guard !list.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  list.name.utf8.count <= 256, list.slides.isFinite, (1...3600).contains(list.slides),
                  Set(list.entries).count == list.entries.count else { throw FMError.invalidData }
            for entry in list.entries + (list.music.map { [$0] } ?? []) {
                if privateMode { guard entry.item != nil, entry.path == nil else { throw FMError.invalidData } }
                else { guard entry.item == nil, let path = entry.path else { throw FMError.invalidData }; try PathPolicy.validate(path) }
            }
            if let rules = list.rules {
                guard list.entries.isEmpty else { throw FMError.invalidData }
                try rules.validate()
                if let folder = rules.folder {
                    if privateMode { guard UUID(uuidString: folder) != nil else { throw FMError.invalidData } } else { try PathPolicy.validate(folder) }
                }
            }
        }
    }
}
