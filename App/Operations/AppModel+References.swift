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
        let sources = OpenPublicSources(publicStore)
        center.everyWindow { window in
            window.stage.follow(map)
            window.followOpenDocuments(map, checking: sources)
        }
        ResumeCenter.shared.relocate(using: map)
        await folderOrder.relocate(using: map)
        try await editPublicAlbums({ FileAlbum.relocated($0, using: map) }) { _ = try await publicPlaylists.relocate(using: map) }
        await relocatePictureGroups(using: map)
    }
    /// Keep both the editor on screen and drafts parked behind a browser/library attached
    /// to the same public file across a rename (including a renamed ancestor). Recreate the
    /// preview's identity so its editor cannot continue writing a now-stale URL.
    private func followOpenDocuments(_ map: PublicPathMap, checking sources: OpenPublicSources) {
        func current(_ entry: ExplorerEntry) -> (changed: Bool, entry: ExplorerEntry?) {
            guard !entry.inTrash, let old = entry.publicPath else { return (false, nil) }
            let next = map.resolve(old)
            guard next != old else { return (false, nil) }
            // Files or another window may already have opened a newly published
            // object at this name. A delayed removal must not close that reader.
            guard next != nil else { return (sources.isGone(entry, at: old), nil) }
            guard let moved = MediaStage.moved(entry, map),
                  let path = moved.publicPath, let url = try? publicStore.fileURL(path),
                  let identity = entry.publicIdentity, PublicFileIdentity.read(url) == identity else { return (true, nil) }
            return (true, moved)
        }
        func follow(_ file: OpenFile?, draft: PreviewWorkspace) -> OpenFile? {
            guard let file else { return nil }
            let result = current(file.entry)
            guard result.changed else { return file }
            guard let entry = result.entry, let path = entry.publicPath, let url = try? publicStore.fileURL(path) else {
                center.rescue(draft, of: file.entry, from: self); return nil
            }
            return OpenFile(entry: entry, url: url)
        }
        func follow(_ parked: ParkedDocument, _ result: (changed: Bool, entry: ExplorerEntry?)) -> ParkedDocument? {
            var doc = parked
            guard let entry = result.entry else { center.rescue(doc.preview, of: doc.entry, from: self); return nil }
            doc.entry = entry; return doc
        }
        if let file = opened {
            TextDraft.settleAll()
            let next = follow(file, draft: previewWorkspace)
            if next?.id != file.id {
                if let next { opened = next } else { closePreview() }
            }
        }
        if let parked = parkedDocument {
            let change = current(parked.entry)
            if change.changed { parkedDocument = follow(parked, change) }
        }
        if var place = publicPlace {
            var changed = false
            if let file = place.opened {
                let next = follow(file, draft: place.preview)
                if next?.id != file.id {
                    place.opened = next
                    if next == nil { place.preview = PreviewWorkspace() }
                    changed = true
                }
            }
            if let parked = place.parked {
                let change = current(parked.entry)
                if change.changed { place.parked = follow(parked, change); changed = true }
            }
            if changed { publicPlace = place }
        }
    }

    /// A trash/undo started by another window does not own its editor. Keep the draft
    /// before closing the view, including documents temporarily hidden by the browser.
    func retirePublicOpenItems(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let paths = PublicPathMap(ids.map { ($0, nil) })
        let sources = OpenPublicSources(publicStore)
        center.everyWindow { window in
            window.followOpenDocuments(paths, checking: sources)
            window.stage.close { entry in
                guard !entry.inTrash, entry.vaultID == nil, let path = entry.publicPath,
                      paths.resolve(path) == nil else { return false }
                return sources.isGone(entry, at: path)
            }
        }
    }

    func retirePrivateOpenItems(_ ids: Set<UUID>, session: UUID?) async {
        guard !ids.isEmpty else { return }
        await reconcilePrivateOpenItems(session: session)
    }

    /// Only the editors and players which are actually open are looked up, not a large
    /// deleted folder's entire tree. The inventory's visibility index includes all ancestors.
    /// Verify even a direct removal receipt: another window might have already restored that
    /// same UUID and opened a new document while the original operation was resuming.
    func reconcilePrivateOpenItems(session: UUID?) async {
        guard let session else { return }
        func members() -> [AppModel] {
            center.openWindows.filter { $0.inVault && $0.privateAlbumSession == session }
        }
        var candidates = Set<UUID>()
        for window in members() {
            if let id = window.opened?.entry.vaultID { candidates.insert(id) }
            if let id = window.parkedDocument?.entry.vaultID { candidates.insert(id) }
            candidates.formUnion(window.stage.openPrivateSourceIDs)
        }
        guard !candidates.isEmpty, let visible = try? await vault.albumItems(Array(candidates)) else { return }
        let retired = candidates.subtracting(visible.map(\.id))
        guard !retired.isEmpty else { return }
        // A library may have locked or switched while another actor answered.
        for window in members() {
            func matches(_ entry: ExplorerEntry) -> Bool { entry.vaultID.map(retired.contains) == true }
            if let file = window.opened, matches(file.entry) { window.putDocumentAway() }
            if let parked = window.parkedDocument, matches(parked.entry) {
                window.parkedDocument = nil; window.center.rescue(parked.preview, of: parked.entry, from: window)
            }
            window.stage.close(matching: matches)
        }
    }

    func rebindPublicAlbumOriginal(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) async throws {
        history.replaced(path, old, by: new)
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
        catch { if !inVault { notice = "The files were deleted, but the albums they were in could not be updated." } }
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

/// One observation per affected open path, shared by all windows in the same
/// synchronous notification. Never enumerate the folder being displaced.
private final class OpenPublicSources {
    private enum Occupant { case known(PublicFileIdentity), absent, unknown }
    private let store: PublicStore
    private var occupants: [String: Occupant] = [:]
    init(_ store: PublicStore) { self.store = store }
    func isGone(_ entry: ExplorerEntry, at path: String) -> Bool {
        let actual: Occupant
        if let observed = occupants[path] { actual = observed }
        else {
            do {
                let url = try store.fileURL(path)
                let attributes = try Foundation.FileManager.default.attributesOfItem(atPath: url.path)
                actual = PublicFileIdentity(attributes: attributes).map(Occupant.known) ?? .unknown
            } catch FMError.invalidPath {
                // The previously valid path now crosses a link; no ordinary
                // explorer object can still be opened through this route.
                actual = .absent
            } catch {
                let e = error as NSError
                let missing = (e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code))
                    || (e.domain == NSPOSIXErrorDomain && [Int(POSIXErrorCode.ENOENT.rawValue), Int(POSIXErrorCode.ENOTDIR.rawValue)].contains(e.code))
                actual = missing ? .absent : .unknown
            }
            occupants[path] = actual
        }
        switch actual {
        case .known(let live): return entry.publicIdentity.map { $0 != live } ?? false
        case .absent: return true
        case .unknown: return false // Permission or transient I/O is not proof that the reader lost its file.
        }
    }
}
