import Foundation
import FileManagerCore

/// A metadata-only repair index, populated only after an ordinary lookup misses.
/// Coalesces concurrent album/cover/PiP queries; a later group-only request can
/// extend coverage without repeating a scan for identities known to be absent.
@MainActor final class AlbumPublicMoveIndex {
    private struct Key: Equatable { let library: URL; let revision: UUID; let membership: UUID }
    private struct Batch: Sendable { let examined: Set<PublicFileIdentity>; let paths: [PublicFileIdentity: String]; let complete: Bool }
    private(set) var incomplete = false
    private var current: Key?
    private var covered = Set<PublicFileIdentity>(), waiting = Set<PublicFileIdentity>()
    private var paths: [PublicFileIdentity: String] = [:]
    private var job: (id: UUID, task: Task<Batch, Error>)?
    func find(in store: PublicStore, albums: [FileAlbum], requested: Set<PublicFileIdentity>, revision: UUID, generation: UUID) async throws -> [PublicFileIdentity: String] {
        let key = Key(library: store.root, revision: revision, membership: generation)
        if current != key { clear(); current = key }
        if !requested.isSubset(of: covered) { waiting.formUnion(requested.subtracting(covered)) }
        while !requested.isSubset(of: covered) {
            try Task.checkCancellation()
            let work: (id: UUID, task: Task<Batch, Error>)
            if let job { work = job }
            else {
                let remaining = waiting.subtracting(covered), seedAlbums = covered.isEmpty ? albums : []
                waiting.removeAll(keepingCapacity: true)
                work = (UUID(), Task { try await BackgroundWork.run {
                    var wanted = remaining
                    for album in seedAlbums {
                        try Task.checkCancellation()
                        album.forEachSource { if let id = $0.identity { wanted.insert(id) } }
                    }
                    do {
                        let result = try store.albumOriginalSearch(wanted)
                        return Batch(examined: wanted, paths: result.paths, complete: result.complete)
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        // Repair is optional. A failed directory enumeration must not
                        // take healthy, directly resolved files out of this album.
                        return Batch(examined: wanted, paths: [:], complete: false)
                    }
                } })
                job = work
            }
            do {
                let batch = try await work.task.value
                guard current == key else { throw CancellationError() }
                if job?.id == work.id {
                    incomplete = incomplete || !batch.complete
                    covered.formUnion(batch.examined); paths.merge(batch.paths) { _, latest in latest }; job = nil
                }
            } catch {
                if job?.id == work.id { job = nil; waiting.formUnion(requested) }
                throw error
            }
        }
        return paths
    }
    func clear() { job?.task.cancel(); job = nil; current = nil; incomplete = false; paths.removeAll(); covered.removeAll(); waiting.removeAll() }
}
