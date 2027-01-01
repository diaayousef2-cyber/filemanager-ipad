import Foundation
import FileManagerCore

/// The names one item has in the caches, worked out once per request: several strings with dates and identities.
struct ThumbnailName {
    enum Slot {
        case still(Int), live(Int)
        var name: String { switch self { case .still(let side): "s" + String(side); case .live(let side): "l" + String(side) } }
    }
    let owner: ThumbnailOwner
    /// Library, item and version. Pictures of a private library are named by its session as well.
    let whole: String
    @MainActor init(_ entry: ExplorerEntry, _ session: UUID) {
        owner = ThumbnailOwner(space: ThumbnailLoader.space(entry, session: session), item: ThumbnailLoader.item(entry), variant: ThumbnailLoader.variant(entry))
        whole = owner.space + "|" + owner.item + "|" + owner.variant
    }
    func memory(_ slot: Slot) -> String { slot.name + "|" + whole }
    func disk(_ slot: Slot) -> ThumbnailSlot { ThumbnailSlot(item: owner.item, slot: slot.name, variant: owner.variant) }
}

extension ThumbnailLoader {
    static func supports(_ entry: ExplorerEntry) -> Bool {
        switch entry.kind {
        case .image, .video: return true
        // Quick Look draws public documents; private ones, which it cannot read, show the picture or the
        // first lines inside the file. Text and web pages keep their icon: their Quick Look posters are
        // mostly blank at tile size.
        case .pdf: return true
        case .document: return entry.vaultID == nil || OfficePicture.supports(entry.ext)
        case .folder, .audio, .archive, .text, .html: return false
        }
    }
    /// A video whose chosen thumbnail is a live loop.
    static func live(_ entry: ExplorerEntry) -> Bool { entry.kind == .video && entry.thumbnail?.mode == .live }
    /// The item in memory: library, item and version. Lengths share it (`DurationStore`).
    static func key(_ entry: ExplorerEntry, session: UUID) -> String {
        sourceIdentity(entry, session: session) + "|\(entry.modified.timeIntervalSinceReferenceDate)|\(entry.size)"
    }
    /// The actual source, not an album's reusable artwork slot. A new file
    /// at an old path must not inherit its previous image or duration.
    static func sourceIdentity(_ entry: ExplorerEntry, session: UUID) -> String {
        let identity = entry.storage?.uuidString ?? entry.publicIdentity.map {
            "\($0.device):\($0.inode):\($0.created.timeIntervalSinceReferenceDate)"
        } ?? (entry.publicPath ?? entry.id)
        return space(entry, session: session) + "|" + identity
    }
    static func space(_ entry: ExplorerEntry, session: UUID) -> String {
        entry.vaultID == nil ? (entry.trashedID == nil ? "public" : "trash") : "private." + session.uuidString
    }
    /// A public copy inherits its source's thumbnail xattr but not its file identity.
    /// A rename retains the slot, while independent copies never evict each other.
    static func item(_ entry: ExplorerEntry) -> String {
        if let identity = entry.thumbnailIdentity { return identity }
        if let id = entry.vaultID { return id.uuidString }
        if let id = entry.publicIdentity {
            return "file:\(id.device):\(id.inode):\(id.created.timeIntervalSinceReferenceDate)"
        }
        return "path:" + (entry.publicPath ?? entry.id)
    }
    /// Everything that changes the picture: the file's content, the choice and the renderer.
    /// Private content is named by its storage ID (a rename or move keeps it); public files by
    /// their modification date and size.
    static func variant(_ entry: ExplorerEntry) -> String {
        let publicVersion = entry.publicIdentity.map { "\($0.device):\($0.inode):\($0.created.timeIntervalSinceReferenceDate)" }
            ?? (entry.thumbnailIdentity == nil ? "" : (entry.publicPath ?? entry.id))
        let content = entry.storage.map { $0.uuidString } ?? "\(entry.modified.timeIntervalSinceReferenceDate)|" + publicVersion
        // VLC's pictures were stretched once: every file Apple's decoder may not have read is looked at again.
        let version = entry.kind == .video && !["mp4", "m4v", "mov", "qt"].contains(entry.ext.lowercased()) ? "r3|" : "r1|"
        return version + content + "|\(entry.size)|" + (entry.kind == .video ? entry.thumbnail?.variant ?? "auto" : (entry.kind == .image ? entry.thumbnail?.variant ?? "file" : "file"))
    }
}
