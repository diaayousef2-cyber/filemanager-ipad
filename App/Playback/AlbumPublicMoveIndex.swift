import Foundation
import FileManagerCore

/// A metadata-only repair index, populated only after an ordinary lookup misses.
/// Coalesces concurrent album/cover/PiP queries; a later group-only request can
/// extend coverage without repeating a scan for identities known to be absent.
@MainActor final class AlbumPublicMoveIndex {
    private struct Key: Equatable { let library: URL; let revision: UUID; let membership: UUID }
    private struct Batch: Sendable { let examined: Set<PublicFileIdentity>; let paths: [PublicFileIdentity: String] }
    private var current: Key?
    private var covered = Set<PublicFileIdentity>()
    private var paths: [PublicFileIdentity: String] = [:]
    private var job: (id: UUID, task: Task<Batch, Error>)?
    func find(in store: PublicStore, albums: [FileAlbum], requested: Set<PublicFileIdentity>, revision: UUID, generation: UUID) async throws -> [PublicFileIdentity: String] {
        let key = Key(library: store.root, revision: revision, membership: generation)
        if current != key { clear(); current = key }
        while !requested.isSubset(of: covered) {
            try Task.checkCancellation()
            let work: (id: UUID, task: Task<Batch, Error>)
            if let job { work = job }
            else {
                let remaining = requested.subtracting(covered), seedAlbums = covered.isEmpty ? albums : []
                work = (UUID(), Task { try await BackgroundWork.run {
                    var wanted = remaining
                    for album in seedAlbums {
                        try Task.checkCancellation()
                        album.forEachSource { if let id = $0.identity { wanted.insert(id) } }
                    }
                    return Batch(examined: wanted, paths: try store.findAlbumOriginals(wanted))
                } })
                job = work
            }
            do {
                let batch = try await work.task.value
                guard current == key else { throw CancellationError() }
                if job?.id == work.id {
                    covered.formUnion(batch.examined); paths.merge(batch.paths) { _, latest in latest }; job = nil
                }
            } catch {
                if job?.id == work.id { job = nil }
                throw error
            }
        }
        return paths
    }
    func clear() { job?.task.cancel(); job = nil; current = nil; paths.removeAll(); covered.removeAll() }
}
