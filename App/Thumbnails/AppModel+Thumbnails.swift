import Foundation
import FileManagerCore

extension AppModel {
    /// Stores a video's thumbnail choice with the file (nil: automatic) and drops the images
    /// rendered for the old one.
    func setThumbnail(_ entry: ExplorerEntry, choice: ThumbnailChoice?) {
        guard (entry.kind == .video || entry.kind == .image), !entry.inTrash, choice?.valid ?? true,
              !ThumbnailEdit.unchanged(entry.thumbnail, choice) else { return }
        let scope = ExplorerPresentationScope.current(self)
        startJob("Setting thumbnail", symbol: "photo", weight: .light) { _ in
            try Task.checkCancellation()
            guard scope.permitsInteraction(in: self) else { throw CancellationError() }
            if let id = entry.vaultID {
                guard let token = scope.privateSession, let storage = entry.storage else { throw FMError.conflict }
                let baseline = VaultStore.ThumbnailBaseline(storage: storage, revision: entry.thumbnail?.revision, motion: entry.thumbnail?.motion ?? LiveMotion())
                guard try await self.vault.setThumbnail(id, choice: choice, baseline: baseline, session: token) else { return }
            }
            else if let path = entry.publicPath { try self.publicStore.setThumbnail(path, choice: choice, expectedIdentity: entry.publicIdentity) }
            else { return }
            guard scope.permitsInteraction(in: self) else { return }
            FolderPeeks.shared.pictureChanged(entry, self)
            // A new direction or speed shows the same images: what is being made of them goes on.
            guard entry.thumbnail?.variant != choice?.variant else { return }
            ThumbnailLoader.shared.choiceChanged(entry, session: scope.presentation)
        }
    }
    /// Public items in Recently Deleted as the thumbnail cache knows them (their old place and
    /// their choice, read from the file before it goes), so their rendered images go with them.
    func renderedThumbnails(_ trashed: [(id: UUID, path: String)]) async -> [ExplorerEntry] {
        let wanted = trashed.compactMap { id, path -> (id: UUID, entry: ExplorerEntry)? in
            let name = Self.name(of: path)
            let entry = ExplorerEntry(id: path, name: name, kind: FileKind(extension: (name as NSString).pathExtension), size: 0, modified: .distantPast, publicPath: path)
            return ThumbnailLoader.supports(entry) ? (id, entry) : nil
        }
        let store = publicStore
        return (try? await BackgroundWork.run {
            wanted.map { id, entry in
                var entry = entry
                if let payload = try? store.trashedURL(id) { entry.publicIdentity = PublicFileIdentity.read(payload) }
                return entry
            }
        }) ?? wanted.map(\.entry)
    }
}
