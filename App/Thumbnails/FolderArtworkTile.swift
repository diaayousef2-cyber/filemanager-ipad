import SwiftUI
import FileManagerCore

extension ExplorerEntry {
    func matchesFolderArtwork(_ reference: PlaylistReference) -> Bool {
        if let item = reference.item { return item == vaultID }
        guard let path = reference.path, publicPath != nil, vaultID == nil else { return false }
        if let identity = reference.identity { return identity == publicIdentity }
        return publicPath == path
    }
    var folderArtworkIdentity: String {
        if let id = vaultID { return "folder-artwork-" + id.uuidString }
        if let identity = publicIdentity {
            return "folder-artwork-\(identity.device)-\(identity.inode)-\(identity.created.timeIntervalSinceReferenceDate)"
        }
        return "folder-artwork-path-" + id
    }
}

struct FolderArtworkBadge: View {
    let symbolSize: CGFloat
    var body: some View {
        Image(systemName: "folder.fill").font(.system(size: max(11, symbolSize * 0.48), weight: .semibold))
            .foregroundStyle(Design.onAccent).padding(symbolSize > 24 ? 8 : 4)
            .background(Design.accent, in: .rounded(Design.Radius.small))
            .padding(symbolSize > 24 ? 8 : 3)
            .accessibilityHidden(true)
    }
}

/// A folder retains its own poster/loop choice but the chosen media is never copied.
struct FolderArtworkTile: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    let symbolSize: CGFloat
    let artwork: AlbumCover
    @State private var visual: ExplorerEntry?
    @State private var loaded: Key?
    private struct Key: Equatable {
        let artwork: AlbumCover
        let folder: String
        let session: UUID
        let revision: UUID
        let obscured: Bool
    }
    private var key: Key {
        Key(artwork: artwork, folder: entry.folderArtworkIdentity, session: style.session,
            revision: model.albumFilesystemRevision, obscured: style.obscured)
    }
    var body: some View {
        Group {
            if !style.obscured, loaded?.artwork == key.artwork, loaded?.folder == key.folder,
               loaded?.session == key.session, let visual {
                MediaTileImage(entry: visual, style: style, model: model, symbolSize: symbolSize)
                    .overlay(alignment: .bottomTrailing) {
                        FolderArtworkBadge(symbolSize: symbolSize)
                    }
            } else {
                MediaTileImage(entry: entry, style: style, model: model, symbolSize: symbolSize)
            }
        }
        .task(id: key) {
            let request = key
            guard !request.obscured else { visual = nil; loaded = nil; return }
            let resolved = await model.annotationArtwork(request.artwork.source)
            guard !Task.isCancelled, request == key else { return }
            guard var source = resolved else { visual = nil; loaded = request; return }
            source.thumbnail = request.artwork.effectiveThumbnail(original: source.thumbnail)
            source.thumbnailIdentity = request.folder
            visual = source; loaded = request
            if entry.vaultID == nil { await model.repairPublicFolderArtwork(entry, previous: request.artwork, source: source) }
        }
    }
}
