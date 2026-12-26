import Foundation
import FileManagerCore

/// What an album shows for one of its items: the original with the name, picture and loop it was given here.
struct AlbumRow: Identifiable, Sendable {
    let ref: PlaylistReference
    let original: ExplorerEntry
    let image: ExplorerEntry?
    let title: String
    let style: AlbumShortcutStyle?
    let artworkResolved: Bool
    var id: PlaylistReference { ref }
    var playableEntry: ExplorerEntry {
        var entry = original
        entry.albumRef = ref
        entry.albumTitle = style?.alias
        entry.albumBound = true
        entry.albumAlwaysLoop = style?.alwaysLoop
        if let image, image.id == entry.id, image.publicIdentity == entry.publicIdentity, image.vaultID == entry.vaultID {
            entry.thumbnail = image.thumbnail; entry.thumbnailIdentity = image.thumbnailIdentity
        }
        return entry
    }

    nonisolated static func mediaQueue(_ rows: [Self]) throws -> [ExplorerEntry] {
        var queue: [ExplorerEntry] = []
        for (index, row) in rows.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            if row.original.kind.media { queue.append(row.playableEntry) }
        }
        return queue
    }
    /// The items in the album's order, those that were found. `lengths`: the session whose known lengths sort them.
    nonisolated static func build(album: FileAlbum, sources: [PlaylistReference: ExplorerEntry], matches: [ExplorerEntry] = [], lengths: UUID? = nil) throws -> [Self] {
        let styles = Dictionary(uniqueKeysWithValues: (album.shortcutStyles ?? []).map { ($0.source, $0) })
        let pairs = matches.compactMap { entry -> (PlaylistReference, ExplorerEntry)? in
            if let id = entry.vaultID { return (PlaylistReference(item: id), entry) }
            if let path = entry.publicPath { return (PlaylistReference(path: path, identity: entry.publicIdentity), entry) }
            return nil
        }
        let refs = album.smart ? pairs.map(\.0) : album.entries
        let originals = album.smart ? Dictionary(pairs, uniquingKeysWith: { a, _ in a }) : sources
        let appearance = album.display
        var rows: [Self] = []; rows.reserveCapacity(refs.count)
        for (index, ref) in refs.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            // Trash takes the file out of the album immediately. Keeping its
            // reference until a witnessed purge lets Restore bring it back.
            guard var original = originals[ref] else { continue }
            original.presentationAlbumID = album.id
            let style = styles[ref], title = style?.alias ?? original.name
            let art = style?.artwork.flatMap { sources[$0.source] }
            var image = art ?? original
            let choice: ThumbnailChoice?
            if let art, let artwork = style?.artwork { choice = artwork.effectiveThumbnail(original: art.thumbnail) }
            else if let style { choice = style.effectiveThumbnail(original: original.thumbnail) }
            else { choice = original.thumbnail }
            image.thumbnail = choice
            // Inherited original thumbnails share library cache entries. An
            // independent crop/poster or artwork gets its own cache slot.
            if let style, (art != nil && (style.artwork?.thumbnail != nil || style.artwork?.automaticThumbnail == true)) || (art == nil && (style.thumbnail != nil || style.automaticThumbnail == true)) {
                image.thumbnailIdentity = album.shortcutCacheIdentity(style)
            }
            rows.append(AlbumRow(ref: ref, original: original, image: image, title: title, style: style, artworkResolved: art != nil))
        }
        if let order = appearance.order == .manual ? nil : appearance.order.key {
            var projected = rows.map(\.original)
            if order == .length, let lengths { _ = try DurationStore.known.fill(&projected, session: lengths) }
            for index in projected.indices { projected[index].id = String(index); projected[index].name = rows[index].title; projected[index].anchor = false }
            let sorted = try ExplorerArrangement.arrange(projected, query: ItemQuery(), options: .init(sort: order, ascending: appearance.ascending), checkpoint: { try Task.checkCancellation() })
            rows = sorted.items.compactMap { Int($0.id).map { rows[$0] } }
        }
        try Task.checkCancellation()
        return rows
    }
}
