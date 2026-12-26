import Foundation
import CGuard

public enum PlaylistMode: String, Codable, CaseIterable, Sendable {
    case once, repeatAll, repeatOne, backAndForth, shuffle
    public var title: String {
        switch self { case .once: return "Play Once"; case .repeatAll: return "Repeat All"; case .repeatOne: return "Repeat One"; case .backAndForth: return "Back and Forth"; case .shuffle: return "Shuffle" }
    }
    public var symbol: String {
        switch self { case .once: return "play"; case .repeatAll, .repeatOne, .backAndForth: return repeatMode.symbol; case .shuffle: return "shuffle" }
    }
    /// How a player repeats what it opens from the album.
    public var repeatMode: PlaybackRepeat {
        switch self { case .once: return .off; case .repeatAll, .shuffle: return .all; case .repeatOne: return .one; case .backAndForth: return .backAndForth }
    }
}
/// A public file's on-volume identity. Renames preserve it without writing an
/// extended attribute; copies and replacements receive a different identity.
public struct PublicFileIdentity: Codable, Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let created: Date
    public init?(attributes: [FileAttributeKey: Any]) {
        guard let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value, inode != 0,
              let created = attributes[.creationDate] as? Date, created.timeIntervalSinceReferenceDate.isFinite,
              let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory else { return nil }
        self.device = device; self.inode = inode; self.created = created
    }
    private init(device: UInt64, inode: UInt64, created: Date) {
        self.device = device; self.inode = inode; self.created = created
    }
    #if os(Linux)
    /// One no-follow statx snapshot. Foundation creationDate can be ctime on Linux;
    /// combining its identity or clock with this one makes untouched files look replaced.
    static func linuxMetadata(_ url: URL) -> (identity: PublicFileIdentity?, size: Int64, modified: Date?, folder: Bool)? {
        var native = FMDownloadObject()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return fm_download_object(path, &native)
        }
        if result == 0, native.inode != 0 {
            let created = Date(timeIntervalSince1970: Double(native.birth_seconds) + Double(native.birth_nanos) / 1_000_000_000)
            let modified = Date(timeIntervalSince1970: Double(native.modified_seconds) + Double(native.modified_nanos) / 1_000_000_000)
            return (Self(device: native.device, inode: native.inode, created: created), native.bytes, modified, native.directory != 0)
        }
        // Keep the existing Foundation fallback on filesystems without a birth time.
        // All callers use this same representation, including the later revision check.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory,
              let size = (attrs[.size] as? NSNumber)?.int64Value else { return nil }
        return (Self(attributes: attrs), size, attrs[.modificationDate] as? Date, type == .typeDirectory)
    }
    #endif
    public static func read(_ url: URL) -> Self? {
        #if os(Linux)
        return linuxMetadata(url)?.identity
        #else
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Self(attributes: attributes)
        #endif
    }
}
public struct PlaylistReference: Codable, Hashable, Sendable {
    public var path: String?
    public var item: UUID?
    public var identity: PublicFileIdentity?
    public init(path: String? = nil, item: UUID? = nil, identity: PublicFileIdentity? = nil) { self.path = path; self.item = item; self.identity = identity }
}
/// A simultaneous set of path changes. A -> B, B -> A is a swap, not
/// two sequential substitutions. Longest directory match wins.
public struct PublicPathMap: Sendable {
    private let paths: [String: String?]
    private let single: (path: String, prefix: String, length: Int, target: String?)?
    public init(_ changes: [(from: String, to: String?)]) {
        paths = Dictionary(changes.filter { !$0.from.isEmpty && $0.from != $0.to }.map { ($0.from, $0.to) }, uniquingKeysWith: { _, last in last })
        if paths.count == 1, let pair = paths.first {
            single = (pair.key, pair.key + "/", pair.key.count, pair.value)
        } else { single = nil }
    }
    public var isEmpty: Bool { paths.isEmpty }
    public func resolve(_ path: String) -> String? {
        // A single rename/deletion is the normal case. Reject unrelated paths
        // without allocating a String and searching a dictionary for every ancestor.
        if let single {
            if path == single.path { return single.target }
            guard path.hasPrefix(single.prefix) else { return path }
            return single.target.map { $0 + path.dropFirst(single.length) }
        }
        var prefix = path
        while !prefix.isEmpty {
            if let target = paths[prefix] { return target.map { $0 + String(path.dropFirst(prefix.count)) } }
            guard let slash = prefix.lastIndex(of: "/") else { break }
            prefix = String(prefix[..<slash])
        }
        return path
    }
    public func resolve(_ reference: PlaylistReference) -> PlaylistReference? {
        guard let path = reference.path else { return reference }
        guard let target = resolve(path) else { return nil }
        var next = reference; next.path = target; return next
    }
}
public enum SlideshowTransition: String, Codable, CaseIterable, Sendable {
    /// `plain`, not `none`: an optional transition's `.none` would be ambiguous.
    case plain, crossfade, kenBurns
    public var title: String { switch self { case .plain: return "None"; case .crossfade: return "Cross-fade"; case .kenBurns: return "Ken Burns" } }
}
/// Presentation belongs to the album, not the folder or the underlying files.
public struct AlbumAppearance: Codable, Equatable, Sendable {
    public enum Layout: String, Codable, CaseIterable, Sendable { case grid, list }
    /// Stored by name. A folder can be sorted in the same ways.
    public enum Order: String, Codable, CaseIterable, Sendable {
        case manual, name, imported, created, modified, size, length, kind
        public var key: SortKey {
            switch self {
            case .manual: return .manual
            case .name: return .name
            case .imported: return .imported
            case .created: return .created
            case .modified: return .date
            case .size: return .size
            case .length: return .length
            case .kind: return .kind
            }
        }
        public init(_ key: SortKey) { self = Self.allCases.first { $0.key == key } ?? .manual }
    }
    public var layout: Layout = .grid
    public var order: Order = .manual
    public var ascending = true
    public var tileSize: Double = 180
    public var hideNames = false
    public var showExtensions = true
    public var liveThumbnails = true
    public enum Tint: String, Codable, CaseIterable, Sendable {
        case indigo, teal, purple, orange, pink, blue, green
        public var title: String { rawValue.capitalized }
    }
    /// Nil: the app's accent.
    public var tint: Tint?
    /// Sections by kind and wide videos; nil: as the folders do.
    public var grouped: Bool?
    public var largeVideos: Bool?
    public init() {}
    public var valid: Bool { tileSize.isFinite && TileSize.range.contains(tileSize) }
}

/// Optional per-shortcut presentation. Only deliberately chosen data is saved.
/// Encoded thumbnail choices use the same compact validated format as file metadata.
public struct AlbumShortcutStyle: Codable, Equatable, Sendable {
    public var source: PlaylistReference
    public var alias: String?
    public var thumbnailData: Data?
    /// Nil/inherited uses the library's current thumbnail. An explicit
    /// automatic choice is independent even if the library later has a poster.
    public var automaticThumbnail: Bool?
    public var artwork: AlbumCover?
    public var cacheID: UUID?
    public var alwaysLoop: ABLoop?
    public var thumbnail: ThumbnailChoice? { thumbnailData.flatMap(ThumbnailChoice.init(encoded:)) }
    public func effectiveThumbnail(original: ThumbnailChoice?) -> ThumbnailChoice? {
        automaticThumbnail == true ? nil : thumbnail ?? original
    }
    public init(source: PlaylistReference, alias: String? = nil, thumbnail: ThumbnailChoice? = nil, artwork: AlbumCover? = nil) {
        self.source = source; self.alias = alias; self.thumbnailData = thumbnail?.encoded(); self.artwork = artwork; self.cacheID = UUID()
    }
    public var hasAppearance: Bool { alias != nil || thumbnailData != nil || automaticThumbnail == true || artwork != nil }
    public var isEmpty: Bool { !hasAppearance && alwaysLoop == nil }
    public var valid: Bool {
        (alias.map { (try? PathPolicy.filename($0)) != nil } ?? true)
            && (thumbnailData == nil || thumbnail != nil) && (artwork?.valid ?? true)
            && (automaticThumbnail != true || thumbnailData == nil) && (alwaysLoop?.persistable ?? true)
    }
}

/// A picture from anywhere in the album's library, even when not a member.
public struct AlbumCover: Codable, Hashable, Sendable {
    public var source: PlaylistReference
    public var thumbnailData: Data?
    public var automaticThumbnail: Bool?
    public var thumbnail: ThumbnailChoice? { thumbnailData.flatMap(ThumbnailChoice.init(encoded:)) }
    public func effectiveThumbnail(original: ThumbnailChoice?) -> ThumbnailChoice? {
        automaticThumbnail == true ? nil : thumbnail ?? original
    }
    public init(source: PlaylistReference, thumbnail: ThumbnailChoice? = nil) {
        self.source = source; self.thumbnailData = thumbnail?.encoded()
    }
    public var valid: Bool { (thumbnailData == nil || thumbnail != nil) && (automaticThumbnail != true || thumbnailData == nil) }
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
    /// The albums inside it as they were arranged by hand; nil: by name.
    public var nested: [UUID]?
    /// Its place among the albums at the top once those were arranged by hand; nil: by name, or it came later.
    public var place: Int?
    public init(name: String, id: UUID = UUID(), parentID: UUID? = nil, mode: PlaylistMode = .once, slides: Double = 6, entries: [PlaylistReference] = [], rules: SmartRules? = nil) {
        self.id = id; self.name = name; self.parentID = parentID; self.mode = mode; self.slides = slides; self.entries = entries; self.rules = rules
    }
    public var smart: Bool { rules != nil }
    public var display: AlbumAppearance { appearance ?? AlbumAppearance() }
    public var coverCacheIdentity: String { "album-cover-" + id.uuidString }
    public func forEachSource(_ visit: (PlaylistReference) -> Void) {
        entries.forEach(visit)
        if let cover { visit(cover.source) }
        if let music { visit(music) }
        for style in shortcutStyles ?? [] { if let art = style.artwork { visit(art.source) } }
    }
    public func shortcutCacheIdentity(_ style: AlbumShortcutStyle) -> String {
        "album-" + id.uuidString + "-" + (style.cacheID?.uuidString ?? style.source.item?.uuidString ?? style.source.path ?? "")
    }
    public func style(for source: PlaylistReference) -> AlbumShortcutStyle? {
        shortcutStyles?.first { $0.source == source }
    }
    public func effectiveThumbnail(for source: PlaylistReference, original: ThumbnailChoice?) -> ThumbnailChoice? {
        guard let style = style(for: source) else { return original }
        return style.effectiveThumbnail(original: original)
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
    /// Arranges album items without touching the originals. The optional
    /// basis is the fully resolved visible sort order, not a partial search.
    /// Repeated/no-op drops do not modify the album or journal.
    @discardableResult public mutating func reorder(_ moving: Set<PlaylistReference>, before target: PlaylistReference?, basis: [PlaylistReference]? = nil) -> Bool {
        guard !smart, !moving.isEmpty, target.map({ !moving.contains($0) && entries.contains($0) }) ?? true else { return false }
        let membership = Set(entries)
        let source = basis.flatMap { $0.count == entries.count && Set($0) == membership ? $0 : nil } ?? entries
        guard let next = ExplorerArrangement.moved(source, moving: moving, before: target) else { return false }
        guard next != entries || display.order != .manual else { return false }
        entries = next
        var options = display; options.order = .manual; appearance = options
        return true
    }
    /// Removing album items never touches a file or the independent album cover.
    public mutating func remove(_ references: Set<PlaylistReference>) {
        entries.removeAll { references.contains($0) }
        shortcutStyles?.removeAll { references.contains($0.source) }
        if shortcutStyles?.isEmpty == true { shortcutStyles = nil }
    }
    public mutating func relink(_ old: PlaylistReference, to replacement: PlaylistReference) {
        guard !smart, old != replacement, let index = entries.firstIndex(of: old) else { return }
        let prior = style(for: old)
        if entries.contains(replacement) { remove([old]) }
        else {
            entries[index] = replacement
            shortcutStyles?.removeAll { $0.source == old }
        }
        if style(for: replacement) == nil, var prior { prior.source = replacement; setStyle(prior) }
        if cover?.source == old { cover?.source = replacement }
        if music == old { music = replacement }
        if var styles = shortcutStyles {
            var changed = false
            for i in styles.indices where styles[i].artwork?.source == old { styles[i].artwork?.source = replacement; changed = true }
            if changed { shortcutStyles = styles }
        }
    }
    /// The albums directly in `parent`, in the order it was given by hand. Those that came later follow by name.
    public static func nested(in parent: UUID?, of albums: [Self]) -> [Self] {
        let places = parent == nil ? Dictionary(albums.compactMap { album in album.parentID == nil ? album.place.map { (album.id, $0) } : nil }, uniquingKeysWith: { first, _ in first }) : Dictionary((parent.flatMap { id in albums.first { $0.id == id }?.nested } ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return albums.filter { $0.parentID == parent }.sorted { a, b in
            let left = places[a.id] ?? .max, right = places[b.id] ?? .max
            return left == right ? a.name.localizedStandardCompare(b.name) == .orderedAscending : left < right
        }
    }
    /// Keeps an order given by hand; one that is by name anyway needs no list.
    public static func arrange(nested order: [UUID], in parent: UUID, of albums: inout [Self]) {
        guard let place = albums.firstIndex(where: { $0.id == parent }) else { return }
        albums[place].nested = nil
        if nested(in: parent, of: albums).map(\.id) != order { albums[place].nested = order }
    }
    /// The albums at the top were arranged by hand.
    public static func arranged(_ albums: [Self]) -> Bool { albums.contains { $0.parentID == nil && $0.place != nil } }
    /// Keeps the order of the albums at the top; nil: by name again.
    public static func arrange(top order: [UUID]?, of albums: inout [Self]) {
        let places = Dictionary((order ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for index in albums.indices {
            let place = albums[index].parentID == nil ? places[albums[index].id] : nil
            if albums[index].place != place { albums[index].place = place }
        }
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
        relocated(albums, using: PublicPathMap([(source, destination)]))
    }
    public static func relocated(_ albums: [Self], using map: PublicPathMap) -> [Self]? {
        guard !map.isEmpty else { return nil }
        func moved(_ reference: PlaylistReference) -> PlaylistReference? {
            // An identity-bound shortcut remains as a missing original after deletion.
            // A different file at the same path cannot inherit its presentation.
            if let path = reference.path, map.resolve(path) == nil, reference.identity != nil { return reference }
            return map.resolve(reference)
        }
        return rewriting(albums, moved)
    }
    /// A positively identified permanent deletion also clears independent
    /// artwork and styles. Never hand the old appearance to a path replacement.
    public static func removingSources(_ albums: [Self], matching remove: (PlaylistReference) -> Bool) -> [Self]? {
        rewriting(albums) { remove($0) ? nil : $0 }
    }
    private static func rewriting(_ albums: [Self], _ moved: (PlaylistReference) -> PlaylistReference?) -> [Self]? {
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
    public static func rebind(_ albums: [Self], path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) -> [Self]? {
        guard old != new else { return nil }
        func bind(_ ref: PlaylistReference) -> PlaylistReference {
            guard ref.path == path, ref.identity == old else { return ref }
            var next = ref; next.identity = new; return next
        }
        var result = albums
        for index in result.indices {
            var seen = Set<PlaylistReference>()
            result[index].entries = result[index].entries.map(bind).filter { seen.insert($0).inserted }
            if let styles = result[index].shortcutStyles {
                var styled = Set<PlaylistReference>()
                result[index].shortcutStyles = styles.compactMap { style in
                    var next = style; next.source = bind(style.source)
                    guard seen.contains(next.source), styled.insert(next.source).inserted else { return nil }
                    if let artwork = next.artwork { next.artwork?.source = bind(artwork.source) }
                    return next
                }
            }
            if let cover = result[index].cover { result[index].cover?.source = bind(cover.source) }
            if let music = result[index].music { result[index].music = bind(music) }
        }
        return result == albums ? nil : result
    }
    /// Merge membership and presentation in linear time rather than inserting each
    /// styled shortcut with a full-array scan.
    public mutating func add(_ references: [PlaylistReference], styles: [AlbumShortcutStyle]) {
        guard !smart else { return }
        let existing = Set(entries)
        add(references)
        let wanted = Set(references).subtracting(existing)
        var addedStyles = Set<PlaylistReference>()
        let additions = styles.filter { wanted.contains($0.source) && !$0.isEmpty && addedStyles.insert($0.source).inserted }
        if !additions.isEmpty { shortcutStyles = (shortcutStyles ?? []) + additions }
    }
    /// Repair only identity-proven references after a deliberate filesystem search.
    public mutating func reconnect(_ locations: [PublicFileIdentity: String]) {
        func move(_ reference: PlaylistReference) -> PlaylistReference {
            guard let id = reference.identity, let path = locations[id] else { return reference }
            var next = reference; next.path = path; return next
        }
        var seen = Set<PlaylistReference>()
        entries = entries.map(move).filter { seen.insert($0).inserted }
        if let styles = shortcutStyles {
            var used = Set<PlaylistReference>()
            shortcutStyles = styles.compactMap { style in
                var next = style; next.source = move(style.source)
                guard seen.contains(next.source), used.insert(next.source).inserted else { return nil }
                if let art = next.artwork { next.artwork?.source = move(art.source) }
                return next
            }
        }
        if let current = cover { cover?.source = move(current.source) }
        if let current = music { music = move(current) }
    }
    public static func validate(_ lists: [Self], privateMode: Bool) throws {
        guard lists.count <= 10_000, lists.allSatisfy({ $0.nested?.count ?? 0 <= 10_000 }), Set(lists.map(\.id)).count == lists.count,
              lists.reduce(0, { $0 + $1.entries.count }) <= 500_000 else { throw FMError.tooLarge }
        let parents = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0.parentID) })
        func check(_ reference: PlaylistReference) throws {
            if privateMode { guard reference.item != nil, reference.path == nil, reference.identity == nil else { throw FMError.invalidData } }
            else { guard reference.item == nil, let path = reference.path else { throw FMError.invalidData }; try PathPolicy.existing(path) }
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
                    if privateMode { guard UUID(uuidString: folder) != nil else { throw FMError.invalidData } } else { try PathPolicy.existing(folder) }
                }
            }
        }
    }
}


/// Transient lookup for bulk restoration. An identity-less reference can match the same path;
/// a reference bound to a different incarnation of that path must never lend it personal data.
public struct AlbumStyleIndex: Sendable {
    public let id: UUID
    private let exact: [PlaylistReference: AlbumShortcutStyle]
    private let unbound: [String: AlbumShortcutStyle]
    private let shadowed: Set<PlaylistReference>
    public init(_ album: FileAlbum) {
        id = album.id
        let styles = album.shortcutStyles ?? []
        exact = Dictionary(styles.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        unbound = Dictionary(styles.compactMap { style -> (String, AlbumShortcutStyle)? in
            guard style.source.identity == nil, let path = style.source.path else { return nil }
            return (path, style)
        }, uniquingKeysWith: { first, _ in first })
        // In modern libraries every public member is identity-bound; don't index hundreds
        // of thousands of unstyled files merely to support legacy path-only references.
        let paths = Set(unbound.keys)
        shadowed = paths.isEmpty ? [] : Set(album.entries.filter { $0.identity != nil && $0.path.map(paths.contains) == true })
    }
    public func style(for ref: PlaylistReference) -> AlbumShortcutStyle? {
        if let style = exact[ref] { return style }
        guard !shadowed.contains(ref) else { return nil }
        return ref.path.flatMap { unbound[$0] }
    }
}

/// Identifies the exact picture being cropped. An old editor cannot publish a
/// crop to a newly chosen cover/artwork, or override a more recent crop. Changes
/// to the item's alias, A–B loop, or the album's appearance remain independent.
public struct AlbumArtworkEdit: Equatable, Sendable {
    public let albumID: UUID
    public let item: PlaylistReference?
    public let previous: AlbumCover
    private let independentSource: Bool

    public init?(album: FileAlbum, item ref: PlaylistReference?) {
        albumID = album.id; item = ref
        if let ref {
            guard !album.smart, album.entries.contains(ref) else { return nil }
            let style = album.style(for: ref)
            if let artwork = style?.artwork { previous = artwork; independentSource = true }
            else {
                var prior = AlbumCover(source: ref)
                prior.thumbnailData = style?.thumbnailData; prior.automaticThumbnail = style?.automaticThumbnail
                previous = prior; independentSource = false
            }
        } else {
            guard let cover = album.cover else { return nil }
            previous = cover; independentSource = false
        }
    }
    @discardableResult public func apply(_ choice: ThumbnailChoice?, to album: inout FileAlbum) -> Bool {
        guard Self(album: album, item: item) == self else { return false }
        if let choice, let before = previous.thumbnail, choice.samePresentation(as: before) { return true }
        if choice == nil, previous.automaticThumbnail == true { return true }
        var next = previous
        next.thumbnailData = choice?.encoded(); next.automaticThumbnail = choice == nil ? true : nil
        if let item {
            var style = album.style(for: item) ?? AlbumShortcutStyle(source: item)
            if independentSource { style.artwork = next }
            else { style.thumbnailData = next.thumbnailData; style.automaticThumbnail = next.automaticThumbnail }
            album.setStyle(style)
        } else { album.cover = next }
        return true
    }
}
