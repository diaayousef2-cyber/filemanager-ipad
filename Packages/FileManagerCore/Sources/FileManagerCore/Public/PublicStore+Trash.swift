import Foundation

/// Recently Deleted: one folder per deleted item, holding the item under its own name and a small
/// record of where it came from. Deleting and restoring are renames.
extension PublicStore {
    /// Moves items into Recently Deleted. Each one keeps its name, metadata and origin.
    /// Returns the Recently Deleted identifiers, for Undo.
    @discardableResult
    public func moveToTrash(_ paths: [String], expected: [String: PublicFileRevision] = [:],
                            keeping: [String: (path: String, revision: PublicFileRevision)] = [:], identities: [String: PublicFileIdentity] = [:]) throws -> [UUID] {
        let fm = FileManager.default
        let requested = keeping.isEmpty ? Set<String>() : Set(paths.map(Self.fileSystemKey))
        try prepareTrash()
        struct Move { let id: UUID, source: URL, payload: URL, check: () throws -> Void }
        // Every item is checked before the first one moves: a wrong one changes nothing.
        let moves = try Self.topLevel(paths).map { path -> Move in
            try Task.checkCancellation()
            try Self.checkMutable(path)
            let source = try PathPolicy.child(path, of: root)
            guard fm.fileExists(atPath: source.path) else { throw FMError.invalidPath }
            let retained = try keeping[path].map { keeper -> (URL, PublicFileRevision) in
                var parent = keeper.path
                while !parent.isEmpty {
                    guard !requested.contains(Self.fileSystemKey(parent)) else { throw FMError.conflict }
                    parent = Self.parent(of: parent)
                }
                return (try PathPolicy.child(keeper.path, of: root), keeper.revision)
            }
            let id = UUID()
            return Move(id: id, source: source, payload: trashRoot.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent(Self.trashPayloadName(source.lastPathComponent))) {
                if let identity = identities[path], PublicFileIdentity.read(source) != identity { throw FMError.conflict }
                if let revision = expected[path], !revision.matches(source) { throw FMError.conflict }
                if let (url, revision) = retained, !revision.matches(url) { throw FMError.conflict }
            }
        }
        for move in moves { try move.check() }
        var moved: [Move] = [], prepared: [URL] = []
        do {
            // First every record, flushed together, then every rename: deleting a thousand
            // files waits for the storage a few times instead of four times each.
            let now = Date()
            for (index, move) in moves.enumerated() {
                let container = move.payload.deletingLastPathComponent()
                try fm.createDirectory(at: container, withIntermediateDirectories: false)
                prepared.append(container)
                try Self.writeRecord(TrashRecord(path: Self.relative(move.source, to: root), date: now), in: container, index == moves.count - 1 ? .ordered : nil)
            }
            try FileSystemSupport.synchronizeDirectory(trashRoot)
            for move in moves {
                try Task.checkCancellation()
                // Files and a connected computer can edit Public outside this actor.
                // Recheck both path revisions immediately before moving the selected file.
                try move.check()
                try FileSystemSupport.move(move.source, to: move.payload)
                moved.append(move)
            }
            for folder in Set(moves.map { $0.payload.deletingLastPathComponent() } + moves.map { $0.source.deletingLastPathComponent() }) {
                try FileSystemSupport.synchronizeDirectory(folder)
            }
        } catch {
            // Nobody receives the identifiers needed to undo half a deletion, so put it back. What
            // cannot go back stays in Recently Deleted; its folder may be the only copy.
            for move in moved.reversed() { try? FileSystemSupport.move(move.payload, to: move.source) }
            for container in prepared { Self.removeSpentTrashRecord(in: container) }
            throw error
        }
        return moves.map(\.id)
    }
    private static func relative(_ item: URL, to root: URL) -> String {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count
        return item.standardizedFileURL.pathComponents.dropFirst(base).joined(separator: "/")
    }
    /// A real hidden file may itself be named ".record", including a case variant on a
    /// case-insensitive volume. Keep its public name in the existing durable receipt.
    static func trashPayloadName(_ name: String) -> String {
        FileNaming.key(name) == ".record" ? ".fm-trash-payload" : name
    }
    /// Trash may be inspected externally. Once the payload has returned, only remove our
    /// own receipt and the now-empty directory, never recursive-delete a newly arrived file.
    static func removeSpentTrashRecord(in directory: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              names.isEmpty || names == [".record"] else { return }
        if !names.isEmpty { try? FileSystemSupport.unlinkFile(directory.appendingPathComponent(".record")) }
        try? FileSystemSupport.removeEmptyDirectory(directory)
    }
    /// The record goes in before the item. Its bytes are handed to the storage at once; `durability`
    /// also orders everything written so far before what follows.
    static func writeRecord(_ record: TrashRecord, in container: URL, _ durability: FileSystemSupport.Durability?) throws {
        let file = container.appendingPathComponent(".record")
        try StorageFaults.pass(.write(file))
        try JSONEncoder().encode(record).write(to: file, options: [.withoutOverwriting, .completeFileProtection])
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        if let durability { try FileSystemSupport.synchronize(handle, at: file, durability) } else { try FileSystemSupport.synchronizeData(handle, at: file) }
        try FileSystemSupport.synchronizeDirectory(container)
    }
    public nonisolated func trashedItems() async throws -> [TrashedEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashRoot.path) else { return [] }
        try checkTrashRoot()
        let ids = try fm.contentsOfDirectory(atPath: trashRoot.path).compactMap(UUID.init(uuidString:))
        return try Parallel.map(ids.count) { try? trashEntry(ids[$0]).entry }.compactMap { $0 }.sorted { $0.date > $1.date }
    }
    /// How many items wait in Recently Deleted: one directory listing, no records read.
    public nonisolated func trashedCount() async -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: trashRoot.path)) ?? []
        return names.reduce(0) { UUID(uuidString: $1) == nil ? $0 : $0 + 1 }
    }
    /// The URL of a deleted item, for previewing it before restoring.
    public nonisolated func trashedURL(_ id: UUID) throws -> URL { try trashEntry(id).payload }
    /// Restores items to their folder, or the top level when that folder is gone.
    @discardableResult
    public func restoreFromTrash(_ ids: [UUID]) throws -> [String] {
        try ids.map { try restorePublication($0).path }
    }
    /// Bind Undo to the payload still inside Recently Deleted, never to an inode
    /// statted at its public name after returning to a reentrant UI task.
    public func restorePublication(_ id: UUID) throws -> PublicPublication {
        try Task.checkCancellation()
        let (entry, payload) = try trashEntry(id)
        var folder = Self.parent(of: entry.originalPath)
        if !folder.isEmpty {
            let original = try? PathPolicy.child(folder, of: root)
            if original.map(Self.isDirectory) != true { folder = "" }
        }
        let published = try publishWitnessed(payload, named: FileNaming.accepted(entry.name), in: folder, style: .number)
        Self.removeSpentTrashRecord(in: payload.deletingLastPathComponent())
        try FileSystemSupport.synchronizeDirectory(trashRoot)
        return published
    }
    /// Deletes items for good. Each one leaves Recently Deleted at once (a rename); the data
    /// is removed afterwards outside the actor.
    public typealias AlbumPurge = @Sendable (Set<PlaylistReference>) async -> Void
    public nonisolated func deletePermanently(trashed ids: [UUID], albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws {
        let witnessed = try albumSources(inTrash: ids, albums: albums)
        var removed = Set<PlaylistReference>()
        do {
            for id in ids {
                try Task.checkCancellation()
                let container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
                guard Self.isDirectory(container) else { continue }
                try await discard(container)
                if let refs = witnessed[id] { removed.formUnion(refs) }
            }
        } catch {
            if !removed.isEmpty { await didPurge?(removed) }
            throw error
        }
        if !removed.isEmpty { await didPurge?(removed) }
    }
    public nonisolated func emptyTrash(albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws {
        guard FileManager.default.fileExists(atPath: trashRoot.path) else { return }
        try checkTrashRoot()
        try await deletePermanently(trashed: try FileManager.default.contentsOfDirectory(atPath: trashRoot.path).compactMap(UUID.init(uuidString:)), albums: albums, didPurge: didPurge)
    }
    /// Removes items deleted before `date`, and incomplete entries left by an interruption.
    @discardableResult
    public nonisolated func purgeTrash(olderThan date: Date, albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws -> Int {
        try await purgeTrash(olderThan: date, now: Date(), albums: albums, didPurge: didPurge)
    }
    // An orphan's one-day grace period is independent of the user's normal trash-retention cutoff.
    nonisolated func purgeTrash(olderThan date: Date, now: Date, albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws -> Int {
        let orphanCutoff = now.addingTimeInterval(-86_400)
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashRoot.path) else { return 0 }
        try checkTrashRoot()
        var expired: [UUID] = []
        for name in try fm.contentsOfDirectory(atPath: trashRoot.path) {
            guard let id = UUID(uuidString: name) else { continue }
            if let entry = try? trashEntry(id) { if entry.entry.date < date { expired.append(id) } }
            else {
                // Only an entry left empty by an interruption is removed early; one whose item
                // cannot be told apart is kept rather than risk deleting a file.
                let container = trashRoot.appendingPathComponent(name)
                guard let contents = try? fm.contentsOfDirectory(atPath: container.path),
                      contents.allSatisfy({ $0 == ".record" }) else { continue }
                #if os(Linux)
                let created = PublicFileIdentity.read(container)?.created
                #else
                let created = try? container.resourceValues(forKeys: [.creationDateKey]).creationDate
                #endif
                guard let created, created < orphanCutoff else { continue }
                expired.append(id)
            }
        }
        try await deletePermanently(trashed: expired, albums: albums, didPurge: didPurge)
        return expired.count
    }
    /// Takes an item out of view with one rename into the staging area (wiped at launch, so an
    /// interruption still finishes the job), then deletes it there off the actor.
    nonisolated func discard(_ url: URL) async throws {
        let doomed = try StagingArea.freshURL()
        try await moveAside(url, to: doomed)
        try? await BackgroundWork.run(priority: .utility) { try FileManager.default.removeItem(at: doomed) }
    }
    private func moveAside(_ url: URL, to doomed: URL) throws {
        try FileSystemSupport.move(url, to: doomed)
    }
    nonisolated func trashEntry(_ id: UUID) throws -> (entry: TrashedEntry, payload: URL) {
        let fm = FileManager.default
        let container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let flags = try container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let names = try fm.contentsOfDirectory(atPath: container.path).filter { $0 != ".record" }
        // A damaged or missing record still leaves a restorable item: it goes back to the
        // top level and is dated by its folder.
        let stored = try? JSONDecoder().decode(TrashRecord.self, from: BoundedIO.read(container.appendingPathComponent(".record"), limit: 64 * 1024))
        let valid = stored.flatMap { (try? PathPolicy.existing($0.path)) != nil ? $0 : nil }
        let original = valid.map { ($0.path as NSString).lastPathComponent }
        // Prefer the recorded payload over unrelated visible/hidden files added in this container.
        let expected = original.map(Self.trashPayloadName)
        guard let name = expected.flatMap({ names.contains($0) ? $0 : nil }) ?? (names.count == 1 ? names.first : nil) else { throw FMError.invalidData }
        try PathPolicy.existing(name)
        let record = valid ?? TrashRecord(path: name, date: (try? container.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
        let display = name == ".fm-trash-payload" && original.map({ FileNaming.key($0) == ".record" }) == true ? (original ?? name) : name
        let payload = container.appendingPathComponent(name)
        let values = try payload.freshResourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true else { throw FMError.invalidData }
        let folder = values.isDirectory == true
        return (TrashedEntry(id: id, name: display, originalPath: record.path, date: record.date, folder: folder, size: folder ? 0 : Int64(values.fileSize ?? 0),
                             folderTone: folder ? ItemAttributes.annotation(at: payload.path)?.folderTone : nil), payload)
    }
    func prepareTrash() throws {
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        try checkTrashRoot()
    }
    private nonisolated func checkTrashRoot() throws {
        try FileSystemSupport.requireDirectory(trashRoot)
    }

    // MARK: Albums

    /// Before permanently emptying a known trash container, match only
    /// album references against the actual payload's identity, even after an
    /// external move. No media bytes are read; unrelated replacement files survive.
    private nonisolated func albumSources(inTrash ids: [UUID], albums: [FileAlbum]) throws -> [UUID: Set<PlaylistReference>] {
        guard !ids.isEmpty, !albums.isEmpty else { return [:] }
        var byInode: [UInt64: [PlaylistReference]] = [:], legacy = Set<String>()
        for album in albums {
            try Task.checkCancellation()
            album.forEachSource { ref in
                if let id = ref.identity { byInode[id.inode, default: []].append(ref) }
                else if let path = ref.path { legacy.insert(path) }
            }
        }
        guard !byInode.isEmpty || !legacy.isEmpty else { return [:] }
        var removed: [UUID: Set<PlaylistReference>] = [:]
        let fm = FileManager.default
        for id in Set(ids) {
            try Task.checkCancellation()
            guard let trash = try? trashEntry(id) else { continue }
            func witness(_ url: URL, _ oldPath: String, attributes: [FileAttributeKey: Any]) {
                if let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                   let candidates = byInode[inode], let actual = PublicFileIdentity.read(url) {
                    // Match the object, not the possibly obsolete stored path:
                    // Finder can move it and the user can trash it before opening the album.
                    for ref in candidates where ref.identity == actual { removed[id, default: []].insert(ref) }
                }
                if legacy.contains(oldPath), let live = try? fileURL(oldPath), !fm.fileExists(atPath: live.path) {
                    removed[id, default: []].insert(PlaylistReference(path: oldPath))
                }
            }
            let attrs = (try? fm.attributesOfItem(atPath: trash.payload.path)) ?? [:]
            witness(trash.payload, trash.entry.originalPath, attributes: attrs)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let walk = fm.enumerator(atPath: trash.payload.path) else { continue }
            var visited = 0
            for case let relative as String in walk {
                visited += 1; if visited & 255 == 0 { try Task.checkCancellation() }
                let attrs = walk.fileAttributes ?? [:]
                guard attrs[.type] as? FileAttributeType != .typeSymbolicLink,
                      !(relative as NSString).lastPathComponent.hasPrefix(".") else { walk.skipDescendants(); continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
                guard inode.map({ byInode[$0] != nil }) == true || !legacy.isEmpty else { continue }
                witness(trash.payload.appendingPathComponent(relative), Self.join(trash.entry.originalPath, relative), attributes: attrs)
            }
        }
        return removed
    }
}

struct TrashRecord: Codable { var path: String; var date: Date }
