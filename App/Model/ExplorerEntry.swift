import Foundation
import FileManagerCore

struct ExplorerEntry: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: FileKind
    var size: Int64
    var modified: Date
    var anchor = false
    var publicPath: String?
    var publicIdentity: PublicFileIdentity?
    var presentationAlbumID: UUID?
    var albumBound = false
    var albumAlwaysLoop: ABLoop?
    /// Presentation only; the name/path used to open, export and edit
    /// the actual file stay unchanged.
    var albumTitle: String?
    var displayedName: String { albumTitle ?? name }
    var vaultID: UUID?
    /// A video's chosen thumbnail (still or live, with its crop); nil is automatic.
    var thumbnail: ThumbnailChoice?
    /// Optional presentation-specific disk/memory slot. The original file identity is unchanged.
    var thumbnailIdentity: String?
    var annotation: ItemAnnotation?
    var searchableNote: String? { annotation?.note }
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
    var folder: Bool { kind == .folder }
    var inTrash: Bool { trashedID != nil }
    var ext: String { folder ? "" : ExplorerArrangement.pathExtension(name) }
}
extension ExplorerEntry: ArrangeableItem {}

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
            guard let childCount else { return "Folder" }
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
        var parts = [kind.title, secondaryLine]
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
