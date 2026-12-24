import SwiftUI
import FileManagerCore

/// Whether the open library's picture groups have been read.
enum PictureGroupsState: Equatable { case unread, loading, loaded, failed }

/// A slow, corrupt or evicted disk cache must not hold up opening a group. Reads already
/// in progress remain shareable by visible cells until they finish or their session is revoked.
enum DockFirstFrame {
    @MainActor static func prime(within budget: Duration = .milliseconds(80), _ read: @escaping @MainActor @Sendable () async -> Void) async {
        guard !Task.isCancelled else { return }
        let (finished, signal) = AsyncStream<Void>.makeStream()
        let worker = Task { @MainActor in
            defer { signal.finish() }
            guard !Task.isCancelled else { return }
            await read()
        }
        let deadline = Task {
            do { try await Task.sleep(for: budget) } catch { return }
            signal.finish()
        }
        await withTaskCancellationHandler {
            for await _ in finished {}
        } onCancel: { worker.cancel(); deadline.cancel(); signal.finish() }
        deadline.cancel()
    }
}

struct PictureGroupWrite {
    let groups: [PictureGroup]
    let privateMode: Bool
    let session: UUID?
    let generation: UUID
    let epoch: UUID
}

/// Picture groups: the pictures on screen saved under a name and opened again together later.
/// Public groups live in one JSON file beside the playlists; private ones are sealed inside the
/// library. Public members follow moves and renames made in the app; a member whose file is gone
/// (deleted, or moved outside the app) leaves its group.
extension AppModel {
    /// A library opened or closed: its groups are read again when next needed.
    func forgetPictureGroups() {
        let shelf = shelf
        shelf.groupRead?.task.cancel(); shelf.groupRead = nil; pictureGroupOpenGeneration = UUID()
        shelf.groupGeneration = UUID(); shelf.groups = []; shelf.groupsState = .unread; pictureGroupsShown = false
    }

    func loadPictureGroups(force: Bool = false) async { await loadPictureGroups(in: shelf, force: force) }
    private func loadPictureGroups(in shelf: LibraryShelf, force: Bool) async {
        let token = shelf.groupGeneration
        if let existing = shelf.groupRead, existing.generation == token { await existing.task.value; return }
        guard force || shelf.groupsState != .loaded else { return }
        shelf.groupsState = .loading
        let task = Task { await self.readPictureGroups(shelf, token: token) }
        shelf.groupRead = (token, task)
        await task.value
        if shelf.groupRead?.generation == token { shelf.groupRead = nil }
    }
    private func readPictureGroups(_ shelf: LibraryShelf, token: UUID) async {
        let privateMode = shelf.privately
        await shelf.groupSave?.value
        func current() -> Bool { token == shelf.groupGeneration && !shelf.closed }
        guard current() else { return }
        do {
            // Groups remain usable even if an unrelated album document could not load.
            var session = privateAlbumSession
            if privateMode, session == nil { session = try await vault.metadataSession() }
            let groups = privateMode ? try await vault.pictureGroups() : try await publicPictureGroups.load()
            guard current() else { return }
            if privateMode, inVault { privateAlbumSession = session }
            shelf.groups = groups; shelf.groupsState = .loaded
            if !privateMode, await publicPictureGroups.takeRepair() {
                notice = "Some picture groups could not be read. " + Format.count(groups.count, "group") + " could, and a copy of the damaged list was kept."
            }
        } catch {
            guard current() else { return }
            shelf.groupsState = .failed; notice = "Picture groups could not be read: " + error.localizedDescription
        }
    }

    /// Saves the whole list; every window of the library shows `next` at once. Never saves over data that could not
    /// be read.
    func savePictureGroups(_ next: [PictureGroup]) { savePictureGroups(next, in: shelf) }
    private func savePictureGroups(_ next: [PictureGroup], in shelf: LibraryShelf) {
        guard shelf.groupsState == .loaded else {
            if shelf.groupsState == .failed { notice = "The saved picture groups could not be verified, so nothing was changed. Back up the library before trying again." }
            return
        }
        let privateMode = shelf.privately, session = privateMode ? privateAlbumSession : nil
        guard next != shelf.groups, !shelf.closed, !privateMode || session != nil else { return }
        shelf.groupGeneration = UUID()
        shelf.groups = next
        shelf.pendingGroups = PictureGroupWrite(groups: next, privateMode: privateMode, session: session, generation: shelf.groupGeneration, epoch: epoch)
        guard shelf.groupSave == nil else { return }
        shelf.groupSave = Task { await self.drainPictureGroupWrites(shelf) }
    }

    private func drainPictureGroupWrites(_ shelf: LibraryShelf) async {
        defer { shelf.groupSave = nil }
        while let write = shelf.pendingGroups {
            shelf.pendingGroups = nil
            do {
                if write.privateMode { try await vault.savePictureGroups(write.groups, session: write.session) }
                else { try await publicPictureGroups.save(write.groups) }
            } catch {
                guard write.generation == shelf.groupGeneration, !shelf.closed else { continue }
                // The preceding optimistic revision need not have reached disk either. Recover
                // the actual committed list (including external edits), never a guessed rollback.
                let saved = write.privateMode ? try? await vault.pictureGroups() : try? await publicPictureGroups.load()
                guard write.generation == shelf.groupGeneration, !shelf.closed else { continue }
                if let saved { shelf.groups = saved }
                else { shelf.groupsState = .failed }
                (windowClosed ? center.window(privately: write.privateMode) : self)?.notice = FileJob.message(error)
            }
        }
    }

    func changePictureGroup(_ id: UUID, _ edit: (inout PictureGroup) -> Void) {
        guard let index = pictureGroups.firstIndex(where: { $0.id == id }) else { return }
        var next = pictureGroups
        edit(&next[index])
        guard next[index] != pictureGroups[index] else { return }
        if next[index].members.isEmpty { next.remove(at: index) }
        savePictureGroups(next)
    }

    /// Apply the current list selection to the latest group exactly once. Replaying a stale
    /// pre-delete snapshot for each row used to resurrect all but the final selected picture.
    func removePictureGroupMembers(_ ids: Set<UUID>, from id: UUID) {
        guard !ids.isEmpty else { return }
        changePictureGroup(id) { group in
            let kept = Set(group.members.map(\.id)).subtracting(ids)
            if let pruned = PictureGroups.pruned(group, keeping: kept) { group = pruned }
            else { group.members.removeAll() }
        }
    }

    /// Saves the pictures on screen as a new group (or into an existing one).
    func saveCurrentPictures(name: String, into existing: UUID? = nil) {
        let token = epoch, library = inVault
        let snapshot = stage.groupMembers()
        let members = snapshot.members.filter { ($0.source.item != nil) == library }
        let ids = Set(members.map(\.id))
        let selected = snapshot.synced.filter(ids.contains)
        let synced = selected.count >= 2 ? selected : []
        guard !members.isEmpty else { showToast("Open pictures from this library first", symbol: "pip"); return }
        let trimmed = PictureGroups.boundedName(name), docks = stage.state.docks
        attempt {
            await self.loadPictureGroups()
            guard token == self.epoch, self.pictureGroupsState == .loaded else { return }
            let group: PictureGroup
            if let existing {
                guard let index = self.pictureGroups.firstIndex(where: { $0.id == existing }) else { return }
                var next = self.pictureGroups
                group = PictureGroups.updating(next[index], members: members, docks: docks, synced: synced)
                next[index] = group
                self.savePictureGroups(next)
            } else {
                group = PictureGroup(name: trimmed.isEmpty ? PictureGroups.suggestedName(self.pictureGroups) : trimmed, members: members, docks: docks, synced: synced)
                self.savePictureGroups([group] + self.pictureGroups)
            }
            await self.pictureGroupSave?.value
            guard token == self.epoch, self.pictureGroupsState == .loaded, self.pictureGroups.first(where: { $0.id == group.id }) == group else { return }
            await self.warmPictureGroup(group)
            guard token == self.epoch, self.pictureGroups.first(where: { $0.id == group.id }) == group else { return }
            self.showToast((existing == nil ? "Saved" : "Updated") + " “" + group.name + "” · " + Self.count(members.count, "picture"), symbol: "pip.swap")
        }
    }

    /// Explicit save/duplicate only. Resolve at most the group's source files once.
    /// A cold launch, lock or merely opening the manager never scans all saved groups.
    private func warmPictureGroup(_ group: PictureGroup, copyingFrom original: PictureGroup? = nil) async {
        let origin = fileInteractionSession
        guard let sources = try? await resolveGroupReferences(PictureGroups.references(in: group, includingQueues: false)) else { return }
        for (index, member) in group.members.enumerated() {
            guard !Task.isCancelled, origin == fileInteractionSession, pictureGroupsState == .loaded,
                  let current = pictureGroups.first(where: { $0.id == group.id }) else { return }
            guard member.kind != "audio", let source = sources[member.source],
                  current.members.contains(where: { $0.id == member.id && $0.source == member.source && $0.playback.seconds == member.playback.seconds && $0.photoArtwork == member.photoArtwork }) else { continue }
            var donor: ExplorerEntry?
            if let original, original.members.indices.contains(index) {
                let prior = original.members[index]
                if prior.source == member.source, prior.kind == member.kind, prior.playback.seconds == member.playback.seconds, prior.photoArtwork == member.photoArtwork {
                    donor = source.savedGroupIcon(group: original.id, member: prior)
                }
            }
            await ThumbnailLoader.shared.persistPoster(for: source.savedGroupIcon(group: group.id, member: member),
                                                      bucket: ThumbnailLoader.dockSide, model: self, copyingFrom: donor)
        }
    }

    /// The closed stack shows its last three members; its open list has room for six.
    /// Warm only the union (up to nine 128px icons), not all members or playback queues.
    static func firstDockPosters(in members: [PictureGroupMember], deferred: Set<UUID>) -> [PictureGroupMember] {
        let hidden = members.filter { deferred.contains($0.id) }
        var seen: Set<UUID> = []
        return (Array(hidden.suffix(3).reversed()) + hidden.prefix(6)).filter { $0.kind != "audio" && seen.insert($0.id).inserted }
    }

    // The album and picture-group resolvers perform exactly the same path, identity and vault
    // visibility checks. Album presentation belongs to the consumer, not a saved group source.
    func resolveGroupReferences(_ refs: [PlaylistReference]) async throws -> [PlaylistReference: ExplorerEntry] {
        let entries = try await resolveAlbumReferences(refs)
        return entries.compactMapValues { entry in
            guard !entry.folder else { return nil }
            var copy = entry; copy.albumBound = false; return copy
        }
    }

    func pictureGroupEntry(_ reference: PlaylistReference) async -> ExplorerEntry? {
        let entries = try? await resolveGroupReferences([reference])
        return entries?[reference]
    }

    /// Opens a group's pictures: replacing the pictures on screen or beside them, on screen or all on
    /// the shelf. Members whose file is gone leave the group (and say so).
    func openPictureGroup(_ id: UUID, replacing: Bool, shelf: Bool = false) {
        guard let group = pictureGroups.first(where: { $0.id == id }) else { return }
        let origin = fileInteractionSession
        if replacing { pictureGroupOpenGeneration = UUID() }
        let request = pictureGroupOpenGeneration
        pictureGroupsShown = false
        attempt {
            var files: [UUID: (file: OpenFile, queue: [ExplorerEntry])] = [:], missing = Set<UUID>(), deferred: Set<UUID> = []
            @MainActor
            func current() -> Bool { !Task.isCancelled && origin == self.fileInteractionSession && request == self.pictureGroupOpenGeneration }
            func releaseAll() async { for value in files.values { if let reader = value.file.reader { await self.vault.release(reader) } } }
            // At most the 64 displayed sources; the saved queues may contain
            // another 64,000 references. Hidden members need no reader or decoder.
            let sources = try await self.resolveGroupReferences(PictureGroups.references(in: group, includingQueues: false))
            for member in group.members {
                guard current() else { await releaseAll(); throw CancellationError() }
                guard let entry = sources[member.source], MediaStage.supported(entry) else { missing.insert(member.id); continue }
                if shelf || member.minimized {
                    files[member.id] = (OpenFile(entry: entry), []); deferred.insert(member.id)
                } else if let file = try? await self.open(entry) { files[member.id] = (file, []) }
                else { missing.insert(member.id) }
            }
            guard current() else { await releaseAll(); throw CancellationError() }
            // A temporary decode/permission/identity failure is not a request
            // to delete a saved group or its member. Keep the group intact.
            guard !files.isEmpty else { throw FMError.unsupported("None of the saved pictures are available right now. The group was kept.") }
            // Seed the first visible overlay before publishing it, so warm cache hits appear
            // on its very first frame after a process restart. Cache misses remain file icons.
            let icons = Self.firstDockPosters(in: group.members, deferred: deferred).compactMap { member in
                files[member.id]?.file.entry.savedGroupIcon(group: group.id, member: member)
            }
            if !icons.isEmpty {
                await DockFirstFrame.prime {
                    for icon in icons {
                        guard current() else { return }
                        _ = await ThumbnailLoader.shared.savedDockPoster(for: icon, model: self)
                    }
                }
            }
            guard current() else { await releaseAll(); throw CancellationError() }
            self.stage.openGroup(group, files: files, replacing: replacing, shelf: shelf, deferredSources: deferred, deferQueues: true)
            if !missing.isEmpty { self.showToast(Self.count(missing.count, "picture") + " unavailable. Their group entries were kept.", symbol: "exclamationmark.triangle") }
        }
    }

    func duplicatePictureGroup(_ id: UUID) {
        guard let index = pictureGroups.firstIndex(where: { $0.id == id }) else { return }
        let original = pictureGroups[index], origin = fileInteractionSession
        var copy = original
        let members = copy.members.map { member -> PictureGroupMember in var member = member; member.id = UUID(); return member }
        let map = Dictionary(uniqueKeysWithValues: zip(copy.members.map(\.id), members.map(\.id)))
        copy.id = UUID(); copy.created = Date(); copy.members = members
        copy.name = PictureGroups.boundedName(copy.name, reserving: " Copy") + " Copy"
        copy.synced = copy.synced.compactMap { map[$0] }
        switch copy.cover {
        case .mosaic: break
        case let .frame(member, seconds): copy.cover = map[member].map { .frame(member: $0, seconds: seconds) } ?? .mosaic
        case let .live(member): copy.cover = map[member].map { .live(member: $0) } ?? .mosaic
        case let .custom(member, bytes): copy.cover = map[member].map { .custom(member: $0, thumbnailData: bytes) } ?? .mosaic
        }
        var next = pictureGroups; next.insert(copy, at: index + 1)
        savePictureGroups(next)
        let savedCopy = copy
        attempt {
            await self.pictureGroupSave?.value
            guard self.fileInteractionSession == origin, self.pictureGroupsState == .loaded, self.pictureGroups.contains(savedCopy) else { return }
            await self.warmPictureGroup(savedCopy, copyingFrom: original)
        }
    }

    /// Preserve group references after a verified atomic edit by the app. An open
    /// manager merges into its current optimistic snapshot, never an older disk read.
    func rebindPublicGroupOriginal(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) async throws {
        guard old != new else { return }
        let shelf = center.publicShelf
        if shelf.groupsState == .loaded {
            guard let next = PictureGroups.rebind(shelf.groups, path: path, from: old, to: new) else { return }
            savePictureGroups(next, in: shelf); await shelf.groupSave?.value
            // A failed optimistic save may have rolled back. Validate the actual
            // store, and repair it if still bound to the old identity.
        } else { await shelf.groupSave?.value }
        // Invalidate a load started before the replacement: its old snapshot
        // cannot later overwrite the repaired one.
        let loading = shelf.groupsState == .loading
        if loading { shelf.groupGeneration = UUID(); shelf.groupsState = .unread }
        let token = shelf.groupGeneration
        let fixed = try await publicPictureGroups.rebind(path: path, from: old, to: new)
        if token == shelf.groupGeneration {
            if let fixed, shelf.groupsState == .loaded || loading { shelf.groups = fixed; shelf.groupsState = .loaded }
            else if loading { await loadPictureGroups(in: shelf, force: true) }
        }
    }

    /// A public move, rename or deletion: groups follow (written only when one referred to it).
    func relocatePictureGroups(from source: String, to destination: String?) async {
        await relocatePictureGroups(using: PublicPathMap([(source, destination)]))
    }
    func relocatePictureGroups(using map: PublicPathMap) async {
        let shelf = center.publicShelf, token = shelf.groupGeneration
        await shelf.groupSave?.value
        guard let next = try? await publicPictureGroups.relocate(using: map) else { return }
        if token == shelf.groupGeneration, shelf.groupsState == .loaded { shelf.groups = next }
        // Changed or being read meanwhile: read again rather than keep the old places.
        else if shelf.groupsState != .unread { shelf.groupGeneration = UUID(); shelf.groupsState = .unread; await loadPictureGroups(in: shelf, force: true) }
    }
}

extension BackgroundWork {
    /// Runs `body` off the main actor; nil when it throws.
    static func optional<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async -> T? { try? await run(body) }
}
