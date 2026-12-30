import Foundation
import CGuard

/// New folders and files, imports and replacements. Bytes are staged outside the library and
/// outside the actor; the actor only gives a finished item its name.
extension PublicStore {
    @discardableResult
    public func createFolder(_ name: String, in path: String, uniquing: Bool = false) throws -> String {
        try createFolderPublication(name, in: path, uniquing: uniquing).path
    }
    public func createFolderPublication(_ name: String, in path: String, uniquing: Bool = false) throws -> PublicPublication {
        try PathPolicy.filename(name)
        let directory = try folderURL(path)
        guard Self.isDirectory(directory) else { throw FMError.invalidPath }
        let destination = try PathPolicy.child(Self.join(path, name), of: root)
        if !uniquing, FileManager.default.fileExists(atPath: destination.path) { throw FMError.nameTaken }
        let staged = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        defer { if Self.isDirectory(staged) { try? FileManager.default.removeItem(at: staged) } }
        if uniquing { return try publishWitnessed(staged, named: name, in: path, style: .number) }
        guard let identity = PublicFileIdentity.read(staged) else { throw FMError.invalidData }
        try FileSystemSupport.renameExclusively(staged, to: destination)
        try FileSystemSupport.synchronizeDirectory(directory)
        return PublicPublication(path: Self.join(path, name), identity: identity)
    }
    /// Copies a file or folder into the library, keeping both when the name is taken. The copy
    /// runs outside the actor; only publishing it under a free name runs inside.
    @discardableResult
    public nonisolated func importFile(_ source: URL, in path: String, consumingCopy owned: PublicFileIdentity? = nil) async throws -> String {
        try await importPublication(source, in: path, consumingCopy: owned).path
    }
    public nonisolated func importPublication(_ source: URL, in path: String, consumingCopy owned: PublicFileIdentity? = nil, monitor: CopyMonitor? = nil) async throws -> PublicPublication {
        let name = FileNaming.accepted(source.lastPathComponent)
        let values = try source.freshResourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else {
            throw FMError.unsupported("Only files and folders can be imported.")
        }
        let directory = try folderURL(path)
        if let owned, try acceptsDisposableCopy(source, identity: owned, destination: directory) {
            // The picker already made this private copy. Rename it into place instead
            // of allocating and writing a second multi-GB temporary payload.
            // Whoever made it may have left its bytes to the system, and the original may go right after the import.
            try await BackgroundWork.run { try Self.flush(source); monitor?.add(CopyMonitor.size(of: source)) }
            return try await publishWitnessed(source, named: name, in: path, style: .number, expectedSource: owned)
        }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        try await BackgroundWork.run { try Self.copy(source, to: pending, monitor: monitor) }
        return try await publishWitnessed(pending, named: name, in: path, style: .number)
    }
    /// Copies a file or folder into the staging area. Between volumes the bytes are also handed to the
    /// storage: the person may eject the drive, or delete the original, right after the import. Within
    /// one volume APFS clones, and there is nothing to write.
    static func copy(_ source: URL, to pending: URL, monitor: CopyMonitor? = nil) throws {
        if let monitor { try monitor.copy(source, to: pending) } else { try FileManager.default.copyItem(at: source, to: pending) }
        guard PublicFileIdentity.read(source)?.device != PublicFileIdentity.read(pending)?.device else { return }
        try flush(pending)
    }
    /// Hands the bytes of a file, or of every file in a folder, to the storage.
    private static func flush(_ item: URL) throws {
        func flush(_ file: URL) throws {
            // Opening for reading is enough, and also works for a file copied without write permission.
            #if os(Windows)
            let handle = try FileHandle(forUpdating: file)
            #else
            let handle = try FileHandle(forReadingFrom: file)
            #endif
            defer { try? handle.close() }
            try FileSystemSupport.synchronizeData(handle, at: file)
        }
        guard isDirectory(item) else { return try flush(item) }
        guard let files = FileManager.default.enumerator(atPath: item.path) else { throw FMError.invalidData }
        for case let relative as String in files {
            try Task.checkCancellation()
            if files.fileAttributes?[.type] as? FileAttributeType == .typeRegular { try flush(item.appendingPathComponent(relative)) }
        }
    }
    /// Ownership comes only from our private staging or a system-provided import
    /// copy, never a Files URL opened in place. A live library or Trash path is
    /// never consumable even if a caller accidentally supplies an identity for it.
    private nonisolated func acceptsDisposableCopy(_ source: URL, identity: PublicFileIdentity, destination: URL) throws -> Bool {
        guard PublicFileIdentity.read(source) == identity else { throw FMError.conflict }
        let parts = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        for protected in [root, trashRoot] {
            let base = protected.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
            guard !parts.starts(with: base), !base.starts(with: parts) else { throw FMError.invalidPath }
        }
        return PublicFileIdentity.read(destination)?.device == identity.device
    }

    /// Replaces exactly the item that was on screen when Replace was confirmed.
    /// Copies are completed outside the actor. If an import's source *is* the
    /// destination there are no disk writes, and nothing goes to Recently Deleted.
    public nonisolated func replacePublication(_ source: URL, at path: String, expected: PublicFileIdentity,
                                               sourceIdentity: PublicFileIdentity? = nil, moving: Bool = false, consumingCopy owned: PublicFileIdentity? = nil, monitor: CopyMonitor? = nil) async throws -> PublicPublication? {
        try Self.checkMutable(path)
        let original = try fileURL(path)
        guard let incoming = PublicFileIdentity.read(source), PublicFileIdentity.read(original) == expected,
              sourceIdentity == nil || sourceIdentity == incoming else { throw FMError.conflict }
        if incoming == expected { return nil }
        let a = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        let b = original.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        guard !a.starts(with: b), !b.starts(with: a) else { throw FMError.invalidPath }
        if let owned, try acceptsDisposableCopy(source, identity: owned, destination: original),
           PublicFileIdentity.read(trashRoot.deletingLastPathComponent())?.device == owned.device {
            try await BackgroundWork.run { try Self.flush(source) }
            return PublicPublication(path: path, identity: owned, displacedTrash: try await publishReplacement(source, sourceID: owned, at: path, expected: expected))
        }
        if moving {
            let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
            guard a.starts(with: rootParts) else { throw FMError.invalidPath }
            let relative = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.dropFirst(rootParts.count).joined(separator: "/")
            try Self.checkMutable(relative)
            return PublicPublication(path: path, identity: incoming, displacedTrash: try await publishReplacement(source, sourceID: incoming, at: path, expected: expected))
        }
        let staged = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: staged) }
        let isFolder = Self.isDirectory(source)
        let stamp = isFolder ? nil : try FileSystemSupport.Stamp(source)
        let folderDate = isFolder ? try source.freshResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate : nil
        try await BackgroundWork.run { try Self.copy(source, to: staged, monitor: monitor) }
        if isFolder { try prepareReplacementArtwork(from: source, staged: staged, to: path) }
        if let stamp, try FileSystemSupport.Stamp(source) != stamp { throw FMError.conflict }
        if isFolder, try source.freshResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate != folderDate { throw FMError.conflict }
        guard PublicFileIdentity.read(source) == incoming,
              let stagedID = PublicFileIdentity.read(staged) else { throw FMError.conflict }
        return PublicPublication(path: path, identity: stagedID, displacedTrash: try await publishReplacement(staged, sourceID: stagedID, at: path, expected: expected))
    }

    /// Put the complete incoming object in its own *durable* trash container,
    /// then exchange it with the live name. The original is never unlinked or
    /// sent through the purgeable staging directory. A crash on either side
    /// of the exchange leaves both objects recoverable.
    private func publishReplacement(_ incoming: URL, sourceID: PublicFileIdentity,
                                    at path: String, expected: PublicFileIdentity) throws -> UUID {
        try Task.checkCancellation()
        let original = try fileURL(path), fm = FileManager.default
        guard PublicFileIdentity.read(original) == expected, PublicFileIdentity.read(incoming) == sourceID else { throw FMError.conflict }
        try prepareTrash()
        let id = UUID(), container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: false)
        let payload = container.appendingPathComponent(Self.trashPayloadName(original.lastPathComponent))
        var exchanged = false
        do {
            try Self.writeRecord(TrashRecord(path: path, date: Date()), in: container, .ordered)
            try FileSystemSupport.synchronizeDirectory(trashRoot)
            guard PublicFileIdentity.read(incoming) == sourceID else { throw FMError.conflict }
            try FileSystemSupport.renameExclusively(incoming, to: payload)
            try FileSystemSupport.synchronizeDirectory(container)
            try FileSystemSupport.synchronizeDirectory(incoming.deletingLastPathComponent())
            try Task.checkCancellation()
            guard PublicFileIdentity.read(try fileURL(path)) == expected, PublicFileIdentity.read(payload) == sourceID else { throw FMError.conflict }
            try FileSystemSupport.exchange(payload, original)
            exchanged = true
            try FileSystemSupport.synchronizeDirectory(original.deletingLastPathComponent())
            try FileSystemSupport.synchronizeDirectory(container)
            guard PublicFileIdentity.read(payload) == expected, PublicFileIdentity.read(original) == sourceID else { throw FMError.conflict }
            return id
        } catch {
            // Never remove content when the namespace changed unexpectedly or
            // a durability barrier failed. If rollback cannot restore the source
            // without overwriting a new occupant, leave it in Recently Deleted.
            if !exchanged, PublicFileIdentity.read(payload) == sourceID {
                try? FileSystemSupport.renameExclusively(payload, to: incoming)
            }
            if !fm.fileExists(atPath: payload.path) { Self.removeSpentTrashRecord(in: container) }
            throw error
        }
    }

    /// Publishes bytes as a new file. One write to a protected staging file, then a rename.
    @discardableResult
    public nonisolated func save(_ data: Data, named name: String, in folder: String) async throws -> String {
        try await savePublication(data, named: name, in: folder).path
    }
    public nonisolated func savePublication(_ data: Data, named name: String, in folder: String) async throws -> PublicPublication {
        try PathPolicy.filename(name)
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        try StorageFaults.pass(.write(pending))
        try data.write(to: pending, options: [.withoutOverwriting, .completeFileProtection])
        let handle = try FileHandle(forUpdating: pending)
        defer { try? handle.close() }
        try FileSystemSupport.synchronize(handle, at: pending, .ordered)
        try handle.close()
        try Task.checkCancellation()
        return try await publishWitnessed(pending, named: name, in: folder, style: .number)
    }
    /// Moves a finished temporary file into the library without copying its bytes.
    @discardableResult
    public func adopt(_ file: URL, named name: String, in folder: String) throws -> String {
        try adoptPublication(file, named: name, in: folder).path
    }
    public func adoptPublication(_ file: URL, named name: String, in folder: String) throws -> PublicPublication {
        try publishWitnessed(file, named: name, in: folder, style: .number)
    }
    @discardableResult
    public func writeText(_ text: String, path: String, expectedDigest: Data? = nil, expectedIdentity: PublicFileIdentity? = nil) throws -> (PublicFileIdentity?, PublicFileIdentity?) {
        try writeText(text, path: path, expectedDigest: expectedDigest, expectedIdentity: expectedIdentity,
                      synchronizingParent: { try FileSystemSupport.synchronizeDirectory($0) })
    }
    func writeText(_ text: String, path: String, expectedDigest: Data? = nil, expectedIdentity: PublicFileIdentity? = nil,
                   synchronizingParent: @Sendable (URL) throws -> Void) throws -> (PublicFileIdentity?, PublicFileIdentity?) {
        try Self.checkMutable(path)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        let url = try PathPolicy.child(path, of: root), data = Data(text.utf8)
        let stamp = try FileSystemSupport.Stamp(url), before = PublicFileIdentity.read(url)
        guard expectedIdentity == nil || expectedIdentity == before else { throw FMError.conflict }
        let current = try BoundedIO.read(url, limit: 8 * 1_048_576)
        if let expectedDigest, Checksum.sha256(current) != expectedDigest { throw FMError.conflict }
        guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        if current == data { return (before, before) }
        // Preserve the original bytes exactly, even if a future version wrote
        // metadata we cannot decode. An unreadable xattr is not an absent one.
        let annotation = try readMutationAttribute(ItemAttributes.annotation, url.path)
        let created = try url.resourceValues(forKeys: [.creationDateKey]).creationDate
        // Small documents are staged and flushed exactly once, then published
        // only if the original has not changed while the staging write ran.
        var published: PublicFileIdentity?
        try FileSystemSupport.publish(data, to: url, replacing: true, prepare: { staged in
            if let annotation { try ItemAttributes.set(ItemAttributes.annotation, annotation, at: staged.path) }
            if let created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: staged.path) }
            // Capture the actual object after its birth date is fixed. Files can
            // replace the public pathname immediately after the atomic rename.
            guard let id = PublicFileIdentity.read(staged) else { throw CocoaError(.fileReadUnknown) }
            published = id
        }, validate: {
            guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        })
        try synchronizingParent(url.deletingLastPathComponent())
        return (before, published)
    }
    public func createText(_ text: String, path: String) throws {
        try Self.checkMutable(path)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        let url = try PathPolicy.child(path, of: root)
        try FileSystemSupport.publish(Data(text.utf8), to: url, replacing: false)
        try FileSystemSupport.synchronizeDirectory(url.deletingLastPathComponent())
    }
}
