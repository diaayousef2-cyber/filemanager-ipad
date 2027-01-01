import UIKit
import FileManagerCore

/// Thumbnails of rows about to scroll into view.
extension ExplorerCoordinator: UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !state.style.obscured, state.style.presentationVisible else { return }
        for path in indexPaths {
            guard let entry = entry(at: path) else { continue }
            let bucket = cellState(entry).style.bucket
            if let existing = prefetchTokens[path] {
                if existing.entry == entry, existing.bucket == bucket { continue }
                releasePrefetch(path)
            }
            // Pictures that are ready take no place; otherwise rows that never came into view would end all prefetching.
            if prefetchTokens.count >= 32 { prefetchTokens = prefetchTokens.filter { ThumbnailLoader.shared.working($0.value.token) } }
            guard prefetchTokens.count < 32,
                  let token = ThumbnailLoader.shared.prefetch(shown.listing.artwork[entry.id] ?? entry, bucket: bucket, model: model) else { continue }
            prefetchTokens[path] = PrefetchLease(entry: entry, bucket: bucket, token: token)
        }
    }
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for path in indexPaths { releasePrefetch(path) }
    }
    func displayed(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        let owner = ObjectIdentifier(cell)
        if let retired = displayedPrefetch.removeValue(forKey: owner) { ThumbnailLoader.shared.detach(retired.token) }
        guard let lease = prefetchTokens.removeValue(forKey: indexPath) else { return }
        if shownEntry(indexPath)?.id == lease.entry.id { displayedPrefetch[owner] = lease }
        else { ThumbnailLoader.shared.detach(lease.token) }
    }
    func hidden(_ cell: UICollectionViewCell) {
        if let lease = displayedPrefetch.removeValue(forKey: ObjectIdentifier(cell)) { ThumbnailLoader.shared.detach(lease.token) }
    }
    func releasePrefetch(_ position: IndexPath) {
        if let lease = prefetchTokens.removeValue(forKey: position) { ThumbnailLoader.shared.detach(lease.token) }
    }
    /// After a change of the rows: work for rows that are no longer where they were ends.
    func checkPrefetches() {
        for (path, lease) in prefetchTokens {
            if let now = shownEntry(path), now == lease.entry, cellState(now).style.bucket == lease.bucket { continue }
            releasePrefetch(path)
        }
    }
    func stopPrefetching() {
        guard !(prefetchTokens.isEmpty && displayedPrefetch.isEmpty) else { return }
        for lease in prefetchTokens.values { ThumbnailLoader.shared.detach(lease.token) }
        for lease in displayedPrefetch.values { ThumbnailLoader.shared.detach(lease.token) }
        prefetchTokens.removeAll(); displayedPrefetch.removeAll()
    }
}
