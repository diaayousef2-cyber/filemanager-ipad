import SwiftUI
import FileManagerCore

/// Whether the open library's picture groups have been read.
enum PictureGroupsState: Equatable { case unread, loading, loaded, failed }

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
        pictureGroupRead?.task.cancel(); pictureGroupRead = nil; pictureGroupOpenGeneration = UUID()
        pictureGroupGeneration = UUID(); pictureGroups = []; pictureGroupsState = .unread; pictureGroupsShown = false
    }

    func loadPictureGroups(force: Bool = false) async {
        let token = pictureGroupGeneration, privateMode = inVault
        if let existing = pictureGroupRead, existing.generation == token { await existing.task.value; return }
        guard force || pictureGroupsState == .unread || pictureGroupsState == .failed || pictureGroupsState == .loading else { return }
        pictureGroupsState = .loading
        let task = Task { [weak self] in
            guard let self else { return }
            await self.readPictureGroups(token: token, privateMode: privateMode)
        }
        pictureGroupRead = (token, task)
        await task.value
        if pictureGroupRead?.generation == token { pictureGroupRead = nil }
    }
    private func readPictureGroups(token: UUID, privateMode: Bool) async {
        await pictureGroupSave?.value
        guard token == pictureGroupGeneration, privateMode == inVault else { return }
        do {
            // Groups remain usable even if an unrelated album document could not load.
            var session = privateAlbumSession
            if privateMode, session == nil { session = try await vault.metadataSession() }
            let groups = privateMode ? try await vault.pictureGroups() : try await publicPictureGroups.load()
            guard token == pictureGroupGeneration, privateMode == inVault else { return }
            if privateMode { privateAlbumSession = session }
            pictureGroups = groups; pictureGroupsState = .loaded
        } catch {
            guard token == pictureGroupGeneration, privateMode == inVault else { return }
            pictureGroupsState = .failed; notice = "Picture groups could not be read: " + error.localizedDescription
        }
    }

    /// Saves the whole list; the screen shows `next` at once. Never saves over data that could not
    /// be read.
    func savePictureGroups(_ next: [PictureGroup]) {
        guard pictureGroupsState == .loaded else {
            if pictureGroupsState == .failed { notice = "The saved picture groups could not be verified, so nothing was changed. Back up the library before trying again." }
            return
        }
        let privateMode = inVault, session = privateAlbumSession
        guard next != pictureGroups, !privateMode || session != nil else { return }
        pictureGroupGeneration = UUID()
        pictureGroups = next
        pendingPictureGroupWrite = PictureGroupWrite(groups: next, privateMode: privateMode, session: session, generation: pictureGroupGeneration, epoch: epoch)
        guard pictureGroupSave == nil else { return }
        pictureGroupSave = Task { await self.drainPictureGroupWrites() }
    }

    private func drainPictureGroupWrites() async {
        defer { pictureGroupSave = nil }
        while let write = pendingPictureGroupWrite {
            pendingPictureGroupWrite = nil
            do {
                if write.privateMode { try await vault.savePictureGroups(write.groups, session: write.session) }
                else { try await publicPictureGroups.save(write.groups) }
            } catch {
                guard write.generation == pictureGroupGeneration, write.epoch == epoch, write.privateMode == inVault else { continue }
                // The preceding optimistic revision need not have reached disk either. Recover
                // the actual committed list (including external edits), never a guessed rollback.
                let saved = write.privateMode ? try? await vault.pictureGroups() : try? await publicPictureGroups.load()
                guard write.generation == pictureGroupGeneration, write.epoch == epoch, write.privateMode == inVault else { continue }
                if let saved { pictureGroups = saved }
                else { pictureGroupsState = .failed }
                notice = FileJob.message(error)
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
            self.warmPictureGroup(group)
            self.showToast((existing == nil ? "Saved" : "Updated") + " “" + group.name + "” · " + Self.count(members.count, "picture"), symbol: "pip.swap")
        }
    }

    /// Warm saved member icons once on explicit save. Resolve unique files as one batch; don't
    /// retain a whole-library metadata cache or scan every saved playback queue for each icon.
    private func warmPictureGroup(_ group: PictureGroup) {
        let token = epoch
        Task(priority: .utility) { [weak self] in
            guard let self, token == self.epoch else { return }
            guard let sources = try? await self.resolveGroupReferences(PictureGroups.references(in: group, includingQueues: false)) else { return }
            for member in group.members {
                guard !Task.isCancelled, token == self.epoch,
                      let current = self.pictureGroups.first(where: { $0.id == group.id }) else { return }
                guard member.kind != "audio", let source = sources[member.source],
                      current.members.contains(where: { $0.id == member.id && $0.source == member.source && $0.playback.seconds == member.playback.seconds }) else { continue }
                let icon = source.savedGroupIcon(group: group.id, member: member)
                await ThumbnailLoader.shared.persistPoster(for: icon, bucket: 128, model: self)
            }
        }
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
            self.stage.openGroup(group, files: files, replacing: replacing, shelf: shelf, deferredSources: deferred, deferQueues: true)
            if !missing.isEmpty { self.showToast(Self.count(missing.count, "picture") + " unavailable. Their group entries were kept.", symbol: "exclamationmark.triangle") }
        }
    }

    func duplicatePictureGroup(_ id: UUID) {
        guard let index = pictureGroups.firstIndex(where: { $0.id == id }) else { return }
        var copy = pictureGroups[index]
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
    }

    /// Preserve group references after a verified atomic edit by the app. An open
    /// manager merges into its current optimistic snapshot, never an older disk read.
    func rebindPublicGroupOriginal(path: String, from old: PublicFileIdentity, to new: PublicFileIdentity) async throws {
        guard old != new else { return }
        if !inVault, pictureGroupsState == .loaded {
            guard let next = PictureGroups.rebind(pictureGroups, path: path, from: old, to: new) else { return }
            savePictureGroups(next); await pictureGroupSave?.value
            // A failed optimistic save may have rolled back. Validate the actual
            // store, and repair it if still bound to the old identity.
        } else { await pictureGroupSave?.value }
        // Invalidate a load started before the replacement: its old snapshot
        // cannot later overwrite the repaired one.
        let loading = !inVault && pictureGroupsState == .loading
        if loading { pictureGroupGeneration = UUID(); pictureGroupsState = .unread }
        let token = pictureGroupGeneration
        let fixed = try await publicPictureGroups.rebind(path: path, from: old, to: new)
        if !inVault, token == pictureGroupGeneration {
            if let fixed, pictureGroupsState == .loaded || loading { pictureGroups = fixed; pictureGroupsState = .loaded }
            else if loading { await loadPictureGroups(force: true) }
        }
    }

    /// A public move, rename or deletion: groups follow (written only when one referred to it).
    func relocatePictureGroups(from source: String, to destination: String?) async {
        await relocatePictureGroups(using: PublicPathMap([(source, destination)]))
    }
    func relocatePictureGroups(using map: PublicPathMap) async {
        let token = inVault ? nil : pictureGroupGeneration
        await pictureGroupSave?.value
        guard let next = try? await publicPictureGroups.relocate(using: map) else { return }
        if let token, !inVault, token == pictureGroupGeneration, pictureGroupsState == .loaded { pictureGroups = next }
    }
}

extension BackgroundWork {
    /// Runs `body` off the main actor; nil when it throws.
    static func optional<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async -> T? { try? await run(body) }
}
