import Foundation
import FileManagerCore

/// What refers to public files by their path: albums, picture groups, playback positions and the order of folders.
extension AppModel {
    /// Follows files that moved or were renamed. The files are in their new place already, so a failure is noted on
    /// the job and never passes for one of the move. Goes on when the job is cancelled.
    func followMoves(_ pairs: [ReversibleChange.PathPair], job: FileJob) async {
        guard !pairs.isEmpty else { return }
        let task = Task { try await relocatePublicReferences(pairs.map { ($0.from, Optional($0.to)) }) }
        do { try await task.value } catch { job.fail("Albums and playback positions", error) }
    }

    /// Keeps playback positions, folder order and playlist references attached to public files
    /// after a move or rename.
    func relocatePublicReferences(from source: String, to destination: String?) async throws {
        try await relocatePublicReferences([(source, destination)])
    }
    func relocatePublicReferences(_ changes: [(from: String, to: String?)]) async throws {
        let map = PublicPathMap(changes)
        guard !map.isEmpty else { return }
        ResumeCenter.shared.relocate(using: map)
        await folderOrder.relocate(using: map)
        try await editPublicAlbums({ FileAlbum.relocated($0, using: map) }) { _ = try await publicPlaylists.relocate(using: map) }
        await relocatePictureGroups(using: map)
    }
    func rebindPublicAlbumOriginal(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) async throws {
        try await editPublicAlbums({ FileAlbum.rebind($0, path: path, from: old, to: new) }) { _ = try await publicPlaylists.rebind(path: path, from: old, to: new) }
        try await rebindPublicGroupOriginal(path: path, from: old, to: new)
    }

    /// The Public mirror can be entered while a private album snapshot is loaded.
    /// Do not use that snapshot to decide which public files a trash purge removed.
    func publicAlbumsForPurge() async -> [FileAlbum] {
        await center.publicShelf.save?.value
        return (try? await publicPlaylists.load()) ?? []
    }

    func prunePublicAlbumSources(_ refs: Set<PlaylistReference>) async {
        guard !refs.isEmpty else { return }
        do { try await editPublicAlbums({ FileAlbum.removingSources($0, matching: refs.contains) }) { try await publicPlaylists.removeSources(refs) } }
        catch { if !inVault { notice = "Files were deleted, but album metadata could not be updated." } }
    }

    /// Deleting a trash entry must not remove metadata for a different file
    /// subsequently created at the same public path. Batch the remaining paths.
    func retirePublicReferences(for paths: [String]) async throws {
        let store = publicStore
        let missing = try await BackgroundWork.run {
            paths.filter { path in
                guard let url = try? store.fileURL(path) else { return false }
                return !FileManager.default.fileExists(atPath: url.path)
            }
        }
        try await relocatePublicReferences(missing.map { ($0, nil) })
    }
}
