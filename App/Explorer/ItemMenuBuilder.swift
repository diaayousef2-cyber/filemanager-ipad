import SwiftUI
import UIKit
import FileManagerCore

/// The item menu (long press, right click, ⋯ in the selection bar), as UIKit menus so the
/// collection view combines them with its drag lift and previews.
@MainActor enum ItemMenuBuilder {
    static func menu(model: AppModel, entry: ExplorerEntry, targets: [ExplorerEntry], current: @escaping @MainActor () -> Bool) -> UIMenu {
        func action(_ title: String, _ symbol: String, destructive: Bool = false, _ handler: @escaping @MainActor () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), attributes: destructive ? .destructive : []) { _ in
                if current() { handler() }
            }
        }
        if entry.inTrash {
            return UIMenu(children: [
                action("Restore", "arrow.uturn.backward") { model.restore(targets) },
                action("Get Info", "info.circle") { model.sheet = .info(targets) },
                UIMenu(options: .displayInline, children: [
                    action("Delete Permanently", "trash.slash", destructive: true) { model.confirmation = .deletePermanently(targets) }
                ])
            ])
        }
        let single = targets.count == 1
        let movable = !targets.contains(where: \.anchor)
        var open: [UIMenuElement] = []
        if single {
            open.append(action("Open", entry.folder ? "folder" : "arrow.up.forward.app") {
                if entry.folder { model.openFolder(entry) } else { model.navigate(entry) }
            })
        }
        if single, model.showsLocations { open.append(action("Show in Enclosing Folder", "folder.badge.questionmark") { model.reveal(entry) }) }
        open.append(action("Get Info", "info.circle") { model.sheet = .info(targets) })

        var edit: [UIMenuElement] = [action("Copy", "doc.on.doc") { model.copyToClipboard(targets, cut: false) }]
        if movable { edit.append(action("Cut", "scissors") { model.copyToClipboard(targets, cut: true) }) }
        edit.append(action("Duplicate", "plus.square.on.square") { model.duplicate(targets) })
        if movable {
            edit.append(single ? action("Rename", "pencil") { model.prompt = .rename(entry) }
                               : action("Rename \(targets.count) Items…", "character.cursor.ibeam") { model.sheet = .batchRename(targets) })
        }
        var place: [UIMenuElement] = []
        if movable { place.append(action("Move To…", "folder") { model.sheet = .destination(DestinationRequest(items: targets, mode: .move)) }) }
        place.append(action("Copy To…", "doc.on.doc") { model.sheet = .destination(DestinationRequest(items: targets, mode: .copy)) })
        if movable { place.append(action(single ? "New Folder with Item" : "New Folder with Items", "folder.badge.plus") { model.prompt = .folderWithSelection(targets) }) }
        place.append(action("Compress", "archivebox") { model.prompt = .compress(targets) })
        if single, entry.kind == .archive {
            place.append(action("Extract", "archivebox.fill") { model.extract(entry) })
            place.append(action("Extract To…", "arrow.up.bin") { model.sheet = .destination(DestinationRequest(items: [entry], mode: .extract)) })
        }

        if targets.allSatisfy({ model.albumReference($0) != nil }) { place.append(action("Add to Album…", "rectangle.stack.badge.plus") { model.playlistCandidate = AlbumDestinationRequest(entries: targets) }) }
        var media: [UIMenuElement] = []
        if single, entry.kind.media {
            media.append(action("Open as Picture", "pip.enter") { model.openPicture(entry) })
        }
        if single, !entry.inTrash, entry.vaultID != nil || !(entry.publicPath ?? "").isEmpty {
            if entry.kind == .image || entry.kind == .video || entry.folder {
                media.append(action(entry.folder ? "Folder Picture…" : "Thumbnail…", "photo.badge.checkmark") { model.thumbnailCandidate = entry })
            }
            if entry.kind == .image || entry.kind == .video {
                media.append(action("Use as Folder Cover…", "folder.badge.plus") { model.sheet = .folderCoverFrom(entry) })
            }
            if entry.folder, entry.annotation?.folderArtwork != nil {
                media.append(action("Remove Folder Picture", "photo.badge.minus") { model.updateAnnotation(entry, patch: .folderArtwork(nil)) })
            }
            media.append(action("Edit Description…", "text.alignleft") { model.descriptionCandidate = entry })
        }
        // Several videos join; one becomes a GIF or a smaller copy.
        let videos = targets.filter { $0.kind == .video }
        if !videos.isEmpty, videos.count == targets.count, videos.count <= 100 {
            media.append(action(videos.count > 1 ? "Join in Clip Studio…" : "Make GIF or Smaller Copy…", "film.stack") { model.sheet = .clipStudio(videos) })
        }

        var share: [UIMenuElement] = [action("Share…", "square.and.arrow.up") { model.share(targets) }]
        if targets.contains(where: { $0.kind == .image }) {
            share.append(action("Share Without Location", "location.slash") { model.share(targets, stripMetadata: true) })
        }
        share.append(action("Export to Files…", "folder.badge.plus") { model.exportToFiles(targets) })
        if targets.contains(where: \.photosCompatible) { share.append(action("Save to Photos", "photo.badge.arrow.down") { model.saveToPhotos(targets) }) }
        if targets.contains(where: { $0.vaultID != nil }) { share.append(action("Export Decrypted Copy to Downloads", "lock.open") { model.confirmation = .exportDecrypted(targets) }) }

        var groups: [UIMenuElement] = [inline(open), inline(edit), inline(place)]
        if !media.isEmpty { groups.append(inline(media)) }
        groups.append(inline(share))
        if movable { groups.append(inline([action("Move to Recently Deleted", "trash", destructive: true) { model.delete(targets) }])) }
        return UIMenu(children: groups)
    }

    private static func inline(_ children: [UIMenuElement]) -> UIMenu { UIMenu(options: .displayInline, children: children) }
}
