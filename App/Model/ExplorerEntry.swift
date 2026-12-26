import Foundation
import FileManagerCore

/// One row of the explorer: a file, a folder, an item in Recently Deleted, or something an album holds.
struct ExplorerEntry: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: FileKind
    var size: Int64
    var modified: Date
    var anchor = false
    var publicPath: String?
    var publicIdentity: PublicFileIdentity?
    var vaultID: UUID?
    /// Private files: where the content is stored (changes only when the content does).
    var storage: UUID?
    /// Visible children, for folders.
    var childCount: Int?
    var created: Date?
    /// The containing folder, shown in collections and search results.
    var location: String?
    /// Set while the item is listed in Recently Deleted.
    var trashedID: UUID?
    var deleted: Date?
    /// The containing private folder, for private items.
    var parentID: UUID?
    /// When the item arrived (import, save, copy or move into its folder).
    var added: Date?
    /// Seconds, for videos and audio, filled in when sorting by length.
    var duration: Double?
    /// What only a few items have, kept apart: a listing is copied with every arrangement, and most of a
    /// hundred thousand rows carry none of it.
    private var extras: Extras?

    init(id: String, name: String, kind: FileKind, size: Int64, modified: Date, anchor: Bool = false, publicPath: String? = nil,
         publicIdentity: PublicFileIdentity? = nil, albumBound: Bool = false, vaultID: UUID? = nil, thumbnail: ThumbnailChoice? = nil,
         annotation: ItemAnnotation? = nil, storage: UUID? = nil, childCount: Int? = nil, created: Date? = nil, location: String? = nil,
         trashedID: UUID? = nil, deleted: Date? = nil, parentID: UUID? = nil, added: Date? = nil, duration: Double? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.size = size; self.modified = modified; self.anchor = anchor
        self.publicPath = publicPath; self.publicIdentity = publicIdentity; self.vaultID = vaultID; self.storage = storage
        self.childCount = childCount; self.created = created; self.location = location; self.trashedID = trashedID; self.deleted = deleted
        self.parentID = parentID; self.added = added; self.duration = duration
        if thumbnail != nil || annotation != nil || albumBound {
            extras = Extras(Extras.Fields(thumbnail: thumbnail, annotation: annotation, albumBound: albumBound))
        }
    }

    var folder: Bool { kind == .folder }
    var inTrash: Bool { trashedID != nil }
    var ext: String { folder ? "" : ExplorerArrangement.pathExtension(name) }
    var searchableNote: String? { annotation?.note }
    var displayedName: String { albumTitle ?? name }
}

/// Immutable and shared by the copies of an entry; a change makes a new one.
private final class Extras: Hashable, Sendable {
    struct Fields: Hashable, Sendable {
        var thumbnail: ThumbnailChoice?
        var thumbnailIdentity: String?
        var annotation: ItemAnnotation?
        var albumBound = false
        var albumAlwaysLoop: ABLoop?
        var albumTitle: String?
        var presentationAlbumID: UUID?
        var albumID: UUID?
        var albumRef: PlaylistReference?
        static let none = Fields()
    }
    let fields: Fields
    init(_ fields: Fields) { self.fields = fields }
    static func == (a: Extras, b: Extras) -> Bool { a === b || a.fields == b.fields }
    func hash(into hasher: inout Hasher) { hasher.combine(fields) }
}

extension ExplorerEntry {
    private mutating func edit(_ change: (inout Extras.Fields) -> Void) {
        var fields = extras?.fields ?? .none
        change(&fields)
        guard fields != extras?.fields ?? .none else { return }
        extras = fields == .none ? nil : Extras(fields)
    }
    /// A video's chosen thumbnail (still or live, with its crop); nil is automatic.
    var thumbnail: ThumbnailChoice? { get { extras?.fields.thumbnail } set { edit { $0.thumbnail = newValue } } }
    /// Optional presentation-specific disk/memory slot. The original file identity is unchanged.
    var thumbnailIdentity: String? { get { extras?.fields.thumbnailIdentity } set { edit { $0.thumbnailIdentity = newValue } } }
    var annotation: ItemAnnotation? { get { extras?.fields.annotation } set { edit { $0.annotation = newValue } } }

    // Albums. Files and folders in one keep their own identity, path and name: everything done to the original works.

    /// The album whose listing or player shows this item; for an album, the one around it.
    var presentationAlbumID: UUID? { get { extras?.fields.presentationAlbumID } set { edit { $0.presentationAlbumID = newValue } } }
    /// This row is an album itself. It has no path and no private item: file operations never apply to it.
    var albumID: UUID? { get { extras?.fields.albumID } set { edit { $0.albumID = newValue } } }
    /// The album's own reference to this item.
    var albumRef: PlaylistReference? { get { extras?.fields.albumRef } set { edit { $0.albumRef = newValue } } }
    var albumBound: Bool { get { extras?.fields.albumBound ?? false } set { edit { $0.albumBound = newValue } } }
    var albumAlwaysLoop: ABLoop? { get { extras?.fields.albumAlwaysLoop } set { edit { $0.albumAlwaysLoop = newValue } } }
    /// Presentation only; the name/path used to open, export and edit
    /// the actual file stay unchanged.
    var albumTitle: String? { get { extras?.fields.albumTitle } set { edit { $0.albumTitle = newValue } } }
}

extension ExplorerEntry: ArrangeableItem {
    /// An album sorts and finds its items by the names it shows.
    var shownName: String { displayedName }
}

/// A path is a location, not a selection. Files/Finder can replace its occupant
/// while a menu is open or the next listing is being arranged.
struct ExplorerSelectionWitness: Equatable {
    let publicIdentity: PublicFileIdentity?
    let storage: UUID?
    let deleted: Date?
    let fallback: Date?
    init(_ entry: ExplorerEntry) {
        publicIdentity = entry.publicIdentity; storage = entry.storage; deleted = entry.deleted
        fallback = entry.publicIdentity == nil && entry.vaultID == nil && entry.trashedID == nil ? entry.modified : nil
    }
}

extension ExplorerEntry {
    /// "3.2 MB", "12 items", or the deletion countdown, for secondary lines.
    var detail: String {
        if folder {
            guard let childCount else { return albumID == nil ? "Folder" : "Album" }
            return Format.count(childCount, "item")
        }
        return Format.bytes(size)
    }
    /// The line under a name: deletion countdown, size or item count.
    var secondaryLine: String {
        if let days = daysLeft { return days == 1 ? "1 day left" : "\(days) days left" }
        return detail
    }
    var accessibilityDetail: String {
        var parts = [albumID == nil ? kind.title : "Album", secondaryLine]
        if let location, !location.isEmpty { parts.append("in " + location) }
        return parts.joined(separator: ", ")
    }
    /// Days until an item in Recently Deleted is removed for good.
    var daysLeft: Int? {
        guard let deleted else { return nil }
        let remaining = deleted.addingTimeInterval(AppModel.trashRetention).timeIntervalSinceNow
        return max(0, Int((remaining / 86_400).rounded(.up)))
    }
}
