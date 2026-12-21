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
/// Presentation belongs to the album, not the folder or the underlying files.
public struct AlbumAppearance: Codable, Equatable, Sendable {
    public enum Layout: String, Codable, CaseIterable, Sendable { case grid, list }
    public enum Order: String, Codable, CaseIterable, Sendable { case manual, name, modified, size, kind }
    public var layout: Layout = .grid
    public var order: Order = .manual
    public var ascending = true
    public var tileSize: Double = 180
    public var hideNames = false
    public var showExtensions = true
    public var liveThumbnails = true
    public init() {}
    public var valid: Bool { tileSize.isFinite && (100...320).contains(tileSize) }
}

/// Optional per-shortcut presentation. Only deliberately chosen data is saved.
/// Encoded thumbnail choices use the same compact validated format as file metadata.
public struct AlbumShortcutStyle: Codable, Equatable, Sendable {
    public var source: PlaylistReference
    public var alias: String?
    public var thumbnailData: Data?
    public var artwork: AlbumCover?
    public var cacheID: UUID?
    public var thumbnail: ThumbnailChoice? { thumbnailData.flatMap(ThumbnailChoice.init(encoded:)) }
    public init(source: PlaylistReference, alias: String? = nil, thumbnail: ThumbnailChoice? = nil, artwork: AlbumCover? = nil) {
        self.source = source; self.alias = alias; self.thumbnailData = thumbnail?.encoded(); self.artwork = artwork; self.cacheID = UUID()
    }
    public var isEmpty: Bool { alias == nil && thumbnailData == nil && artwork == nil }
    public var valid: Bool {
        (alias.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 255 } ?? true)
            && (thumbnailData == nil || thumbnail != nil) && (artwork?.valid ?? true)
    }
}

/// A picture from anywhere in the album's library, even when not a member.
public struct AlbumCover: Codable, Equatable, Sendable {
    public var source: PlaylistReference
    public var thumbnailData: Data?
    public var thumbnail: ThumbnailChoice? { thumbnailData.flatMap(ThumbnailChoice.init(encoded:)) }
    public init(source: PlaylistReference, thumbnail: ThumbnailChoice? = nil) {
        self.source = source; self.thumbnailData = thumbnail?.encoded()
    }
    public var valid: Bool { thumbnailData == nil || thumbnail != nil }
}

/// Virtual folders with ordered references only. Playback is optional, not the organizing model.
public struct FileAlbum: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var parentID: UUID?
    public var appearance: AlbumAppearance?
    public var shortcutStyles: [AlbumShortcutStyle]?
    public var cover: AlbumCover?
    public var mode: PlaylistMode
    public var slides: Double
    public var entries: [PlaylistReference]
    /// Optional smart albums. Their membership comes from rules, not copied media.
    public var rules: SmartRules?
    public var transition: SlideshowTransition?
    public var music: PlaylistReference?
    public init(name: String, id: UUID = UUID(), parentID: UUID? = nil, mode: PlaylistMode = .once, slides: Double = 6, entries: [PlaylistReference] = [], rules: SmartRules? = nil) {
        self.id = id; self.name = name; self.parentID = parentID; self.mode = mode; self.slides = slides; self.entries = entries; self.rules = rules
    }
    public var smart: Bool { rules != nil }
    public var display: AlbumAppearance { appearance ?? AlbumAppearance() }
    public func style(for source: PlaylistReference) -> AlbumShortcutStyle? {
        shortcutStyles?.first { $0.source == source }
    }
    public mutating func setStyle(_ style: AlbumShortcutStyle) {
        guard entries.contains(style.source) else { return }
        var updated = style
        if let old = self.style(for: style.source) { updated.cacheID = old.cacheID ?? updated.cacheID; if old == updated { return } }
        var styles = shortcutStyles ?? []
        styles.removeAll { $0.source == updated.source }
        if !updated.isEmpty { styles.append(updated) }
        shortcutStyles = styles.isEmpty ? nil : styles
    }
    @discardableResult
    public mutating func add(_ references: [PlaylistReference]) -> Int {
        guard !smart else { return 0 }
        var seen = Set(entries)
        let added = references.filter { seen.insert($0).inserted }
        entries.append(contentsOf: added); return added.count
    }
    /// Removing shortcuts never touches a file or the independent album cover.
    public mutating func remove(_ references: Set<PlaylistReference>) {
        entries.removeAll { references.contains($0) }
        shortcutStyles?.removeAll { references.contains($0.source) }
        if shortcutStyles?.isEmpty == true { shortcutStyles = nil }
    }
    public mutating func relink(_ old: PlaylistReference, to replacement: PlaylistReference) {
        guard !smart, old != replacement, let index = entries.firstIndex(of: old) else { return }
        if entries.contains(replacement) { remove([old]); return }
        let prior = style(for: old)
        entries[index] = replacement
        shortcutStyles?.removeAll { $0.source == old }
        if var prior { prior.source = replacement; setStyle(prior) }
        if cover?.source == old { cover?.source = replacement }
    }
    public static func descendants(of root: UUID, in albums: [Self]) -> Set<UUID> {
        let children = Dictionary(grouping: albums, by: \.parentID)
        var found: Set<UUID> = [root], queue = [root], cursor = 0
        while cursor < queue.count {
            for child in children[queue[cursor]] ?? [] where found.insert(child.id).inserted { queue.append(child.id) }
            cursor += 1
        }
        return found
    }
    public static func canMove(_ id: UUID, to parent: UUID?, in albums: [Self]) -> Bool {
        guard albums.contains(where: { $0.id == id }) else { return false }
        guard let parent else { return true }
        return albums.contains(where: { $0.id == parent }) && !descendants(of: id, in: albums).contains(parent)
    }
    /// A file relocation changes the references but never writes or copies the file.
    public static func relocated(_ albums: [Self], from source: String, to destination: String?) -> [Self]? {
        if source == destination { return nil }
        func moved(_ reference: PlaylistReference) -> PlaylistReference? {
            guard let path = reference.path, path == source || path.hasPrefix(source + "/") else { return reference }
            return destination.map { PlaylistReference(path: $0 + String(path.dropFirst(source.count))) }
        }
        var next = albums
        for index in next.indices {
            var seen = Set<PlaylistReference>()
            next[index].entries = next[index].entries.compactMap(moved).filter { seen.insert($0).inserted }
            if let styles = next[index].shortcutStyles {
                var kept = Set<PlaylistReference>()
                let resolved = styles.compactMap { style -> AlbumShortcutStyle? in
                    guard let ref = moved(style.source), seen.contains(ref), kept.insert(ref).inserted else { return nil }
                    var copy = style; copy.source = ref
                    if var art = copy.artwork {
                        if let artwork = moved(art.source) { art.source = artwork; copy.artwork = art }
                        else { copy.artwork = nil }
                    }
                    return copy.isEmpty ? nil : copy
                }
                if resolved != styles { next[index].shortcutStyles = resolved.isEmpty ? nil : resolved }
            }
            if var cover = next[index].cover {
                if let ref = moved(cover.source) { cover.source = ref; next[index].cover = cover }
                else { next[index].cover = nil }
            }
            if let music = next[index].music { next[index].music = moved(music) }
            if let folder = next[index].rules?.folder, let target = moved(PlaylistReference(path: folder))?.path {
                next[index].rules?.folder = target
            }
        }
        return next == albums ? nil : next
    }
    public static func validate(_ lists: [Self], privateMode: Bool) throws {
        guard lists.count <= 10_000, Set(lists.map(\.id)).count == lists.count,
              lists.reduce(0, { $0 + $1.entries.count }) <= 500_000 else { throw FMError.tooLarge }
        let parents = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0.parentID) })
        func check(_ reference: PlaylistReference) throws {
            if privateMode { guard reference.item != nil, reference.path == nil else { throw FMError.invalidData } }
            else { guard reference.item == nil, let path = reference.path else { throw FMError.invalidData }; try PathPolicy.validate(path) }
        }
        for list in lists {
            let entries = Set(list.entries)
            guard !list.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  list.name.utf8.count <= 256, list.slides.isFinite, (1...3600).contains(list.slides),
                  entries.count == list.entries.count, list.appearance?.valid ?? true else { throw FMError.invalidData }
            var seen: Set<UUID> = [list.id], cursor = list.parentID
            while let parent = cursor {
                guard seen.count <= 128, seen.insert(parent).inserted, let next = parents[parent] else { throw FMError.invalidData }
                cursor = next
            }
            for entry in list.entries { try check(entry) }
            if let music = list.music { try check(music) }
            if let cover = list.cover { guard cover.valid else { throw FMError.invalidData }; try check(cover.source) }
            if let styles = list.shortcutStyles {
                guard styles.count <= list.entries.count, Set(styles.map(\.source)).count == styles.count else { throw FMError.invalidData }
                for style in styles {
                    guard entries.contains(style.source), style.valid, !style.isEmpty else { throw FMError.invalidData }
                    if let artwork = style.artwork { try check(artwork.source) }
                }
            }
            if let rules = list.rules {
                guard list.entries.isEmpty, list.shortcutStyles?.isEmpty ?? true else { throw FMError.invalidData }
                try rules.validate()
                if let folder = rules.folder {
                    if privateMode { guard UUID(uuidString: folder) != nil else { throw FMError.invalidData } } else { try PathPolicy.validate(folder) }
                }
            }
        }
    }
}
