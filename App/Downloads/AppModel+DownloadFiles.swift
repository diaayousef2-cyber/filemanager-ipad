import Foundation
import FileManagerCore

/// Deleting what was downloaded together with its entry in the downloads list.
extension AppModel {
    /// The entries have left the list. Each file goes to Recently Deleted if it is surely the one that was saved, also
    /// when it was moved or renamed since; any other stays. Undo brings back files and entries.
    func deleteDownloaded(_ removed: [RemovedDownload]) {
        let session = privateAlbumSession, store = publicStore
        startJob("Deleting " + Format.count(removed.count, "downloaded file"), symbol: "trash", weight: .light) { job in
            var gone = removed, moved: Set<String> = [], kept: [String] = [], step: [ReversibleChange] = []
            let ledger = UndoLedger(self, "Remove Download")
            defer {
                if !job.privateLibrary { self.retirePublicOpenItems(moved) }
                ledger.add(.downloadsRemoved(gone))
                for change in step { ledger.add(change) }
                ledger.record()
            }
            if job.privateLibrary {
                guard let session else { throw FMError.locked }
                for entry in removed {
                    guard case .vaultItem(let id)? = entry.item.location, await self.vault.isVisible(id) else { kept.append(entry.item.name); continue }
                    let published = try await self.vault.trashPublications([id], session: session)
                    moved.insert(id.uuidString); step.append(.vaultTrashed(published))
                    await self.retirePrivateOpenItems([id], session: session)
                }
            } else {
                // A file is known by its identity, not by its place.
                let wanted = removed.map { ($0.receipt?.identity, $0.receipt?.path) }
                let places = try await BackgroundWork.run { () -> [PublicFileIdentity: String] in
                    var places: [PublicFileIdentity: String] = [:], lost = Set<PublicFileIdentity>()
                    for case let (identity?, path?) in wanted {
                        if let url = try? store.fileURL(path), PublishedDownload.identity(at: url) == identity { places[identity] = path } else { lost.insert(identity) }
                    }
                    if !lost.isEmpty { places.merge(try store.albumOriginalSearch(lost, published: true).paths) { first, _ in first } }
                    return places
                }
                for (index, entry) in removed.enumerated() {
                    guard let identity = entry.receipt?.identity, let path = places[identity] else { kept.append(entry.item.name); continue }
                    do {
                        let url = try store.fileURL(path)
                        guard PublishedDownload.identity(at: url) == identity, let moveIdentity = PublicFileIdentity.read(url),
                              PublishedDownload.identity(at: url) == identity else { kept.append(entry.item.name); continue }
                        let ids = try await store.moveToTrash([path], identities: [path: moveIdentity])
                        moved.insert(path); step.append(.publicTrashed(ids))
                        gone[index].item.location = .publicPath(path); gone[index].receipt?.path = path
                    } catch { if Self.stopsJob(error) { throw error }; kept.append(entry.item.name) }
                }
            }
            let text = moved.isEmpty ? "Removed from the list" : (moved.count == 1 && removed.count == 1 ? "“" + removed[0].item.name + "”" : Format.count(moved.count, "file")) + " moved to Recently Deleted"
            let rest = kept.isEmpty ? "" : ". " + (kept.count == 1 ? "“" + kept[0] + "” is not surely the file that was downloaded" : Format.count(kept.count, "file") + " are not surely those that were downloaded") + " and was left alone"
            ledger.add(.downloadsRemoved(gone)); gone = []
            for change in step { ledger.add(change) }
            step = []
            self.announce(job, text + rest, symbol: "trash.fill", undo: ledger.record())
        }
    }
}
