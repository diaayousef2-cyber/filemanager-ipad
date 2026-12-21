import SwiftUI
import FileManagerCore

/// Whether the open library's picture groups have been read.
enum PictureGroupsState: Equatable { case unread, loading, loaded, failed }

/// Picture groups: the pictures on screen saved under a name and opened again together later.
/// Public groups live in one JSON file beside the playlists; private ones are sealed inside the
/// library. Public members follow moves and renames made in the app; a member whose file is gone
/// (deleted, or moved outside the app) leaves its group.
extension AppModel {
    /// A library opened or closed: its groups are read again when next needed.
    func forgetPictureGroups() {
        pictureGroupGeneration = UUID(); pictureGroups = []; pictureGroupsState = .unread; pictureGroupsShown = false
        pictureGroupEntries = [:]
    }

    func loadPictureGroups(force: Bool = false) async {
        guard force || pictureGroupsState == .unread || pictureGroupsState == .failed else { return }
        let token = pictureGroupGeneration, privateMode = inVault
        pictureGroupsState = .loading
        await pictureGroupSave?.value
        guard token == pictureGroupGeneration, privateMode == inVault else { return }
        do {
            let groups = privateMode ? try await vault.pictureGroups() : try await publicPictureGroups.load()
            guard token == pictureGroupGeneration, privateMode == inVault else { return }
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
        let privateMode = inVault, token = pictureGroupGeneration, previous = pictureGroupSave, epoch = self.epoch
        let session = privateAlbumSession
        guard next != pictureGroups, !privateMode || session != nil else { return }
        let before = pictureGroups
        pictureGroups = next
        pictureGroupSave = Task {
            await previous?.value
            do {
                if privateMode { try await self.vault.savePictureGroups(next, session: session) } else { try await self.publicPictureGroups.save(next) }
            } catch is CancellationError {} catch {
                guard token == self.pictureGroupGeneration, privateMode == self.inVault, epoch == self.epoch else { return }
                if self.pictureGroups == next { self.pictureGroups = before }
                self.notice = FileJob.message(error)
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

    /// Saves the pictures on screen as a new group (or into an existing one).
    func saveCurrentPictures(name: String, into existing: UUID? = nil) {
        let (members, synced) = stage.groupMembers()
        guard !members.isEmpty else { showToast("Open some pictures first", symbol: "pip"); return }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        let docks = stage.state.docks
        attempt {
            await self.loadPictureGroups()
            guard self.pictureGroupsState == .loaded else { return }
            if let existing, let index = self.pictureGroups.firstIndex(where: { $0.id == existing }) {
                var next = self.pictureGroups
                next[index].members = members; next[index].synced = synced; next[index].docks = docks; next[index].cover = .mosaic
                self.savePictureGroups(next)
                self.warmPictureGroup(next[index])
                self.showToast("Updated “\(next[index].name)” · " + Self.count(members.count, "picture"), symbol: "pip.swap")
            } else {
                let group = PictureGroup(name: trimmed.isEmpty ? PictureGroups.suggestedName(self.pictureGroups) : trimmed, members: members, docks: docks, synced: synced)
                self.savePictureGroups([group] + self.pictureGroups)
                self.warmPictureGroup(group)
                self.showToast("Saved “\(group.name)” · " + Self.count(members.count, "picture"), symbol: "pip.swap")
            }
        }
    }

    /// Warm saved member icons once on explicit save. A cache hit uses no
    /// decoding or writes; private icons are sealed by ThumbnailLoader.
    private func warmPictureGroup(_ group: PictureGroup) {
        let token = epoch
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.pictureGroupSave?.value
            for member in group.members {
                guard !Task.isCancelled, token == self.epoch,
                      self.pictureGroups.contains(where: { $0.id == group.id && $0.members == group.members }) else { return }
                guard let entry = await self.pictureGroupEntry(member.source) else { continue }
                guard token == self.epoch else { return }
                let icon = entry.savedGroupIcon(group: group.id, member: member)
                _ = await ThumbnailLoader.shared.image(for: icon, bucket: ThumbnailPlan.bucket(pixels: 128), model: self, urgent: false)
            }
        }
    }

    /// The file a member refers to, if it is still in the open library (and not deleted).
    func pictureGroupEntry(_ reference: PlaylistReference) async -> ExplorerEntry? {
        let token = epoch
        if let id = reference.item {
            guard inVault, await vault.isVisible(id), let item = try? await vault.item(id), !item.folder,
                  token == epoch, inVault else { return nil }
            let annotations = (try? await vault.itemAnnotations(for: [id])) ?? [:]
            guard token == epoch, inVault else { return nil }
            var entry = Self.entry(item); entry.annotation = annotations[id]
            pictureGroupEntries[reference] = entry; return entry
        }
        guard !inVault, let path = reference.path, let url = try? publicStore.fileURL(path) else { return nil }
        let values = await BackgroundWork.optional { () -> (regular: Bool, size: Int, modified: Date?, identity: PublicFileIdentity?, thumbnail: ThumbnailChoice?, annotation: ItemAnnotation?) in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            return (values.isRegularFile == true && values.isSymbolicLink != true, values.fileSize ?? 0, values.contentModificationDate,
                    PublicFileIdentity.read(url), PublicStore.thumbnail(at: url), PublicStore.annotation(at: url))
        }
        guard let values, values.regular, token == epoch, !inVault,
              reference.identity == nil || reference.identity == values.identity else { return nil }
        let entry = ExplorerEntry(id: path, name: url.lastPathComponent, kind: FileKind(extension: url.pathExtension), size: Int64(values.size),
                                  modified: values.modified ?? .distantPast, publicPath: path, publicIdentity: values.identity, thumbnail: values.thumbnail, annotation: values.annotation, location: PublicStore.parent(of: path))
        pictureGroupEntries[reference] = entry
        return entry
    }

    /// Opens a group's pictures: replacing the pictures on screen or beside them, on screen or all on
    /// the shelf. Members whose file is gone leave the group (and say so).
    func openPictureGroup(_ id: UUID, replacing: Bool, shelf: Bool = false) {
        guard let group = pictureGroups.first(where: { $0.id == id }) else { return }
        let token = epoch
        pictureGroupsShown = false
        attempt {
            var files: [UUID: (file: OpenFile, queue: [ExplorerEntry])] = [:], missing = Set<UUID>()
            func releaseAll() async { for value in files.values { if let reader = value.file.reader { await self.vault.release(reader) } } }
            for member in group.members {
                guard token == self.epoch else { await releaseAll(); throw FMError.locked }
                guard let entry = await self.pictureGroupEntry(member.source), MediaStage.supported(entry), let file = try? await self.open(entry) else { missing.insert(member.id); continue }
                var queue: [ExplorerEntry] = []
                if member.queue.count > 1 {
                    for reference in member.queue {
                        if reference == member.source { queue.append(entry) }
                        else if let next = self.pictureGroupEntries[reference] { queue.append(next) }
                        else if let next = await self.pictureGroupEntry(reference) { queue.append(next) }
                    }
                }
                files[member.id] = (file, queue)
            }
            guard token == self.epoch else { await releaseAll(); throw FMError.locked }
            // A temporary decode/permission/identity failure is not a request
            // to delete a saved group or its member. Keep the group intact.
            guard !files.isEmpty else { throw FMError.unsupported("None of the saved pictures are available right now. The group was kept.") }
            self.stage.openGroup(group, files: files, replacing: replacing, shelf: shelf)
            if !missing.isEmpty { self.showToast(Self.count(missing.count, "picture") + " unavailable. Their saved shortcuts were kept.", symbol: "exclamationmark.triangle") }
        }
    }

    func duplicatePictureGroup(_ id: UUID) {
        guard let index = pictureGroups.firstIndex(where: { $0.id == id }) else { return }
        var copy = pictureGroups[index]
        let members = copy.members.map { member -> PictureGroupMember in var member = member; member.id = UUID(); return member }
        let map = Dictionary(uniqueKeysWithValues: zip(copy.members.map(\.id), members.map(\.id)))
        copy.id = UUID(); copy.created = Date(); copy.members = members
        copy.name = String((copy.name + " Copy").prefix(PictureGroups.nameLimit / 4))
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
