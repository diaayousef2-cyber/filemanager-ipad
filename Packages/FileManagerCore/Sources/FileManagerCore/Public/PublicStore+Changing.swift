import Foundation

/// Renaming, moving, copying and zipping.
extension PublicStore {
    /// Renames in place. A case-only change ("notes" → "Notes") is supported on
    /// case-insensitive volumes. Returns the new path.
    @discardableResult
    public func rename(_ path: String, to name: String, expectedIdentity: PublicFileIdentity? = nil) throws -> String {
        try Self.checkMutable(path); try PathPolicy.filename(name)
        let fm = FileManager.default
        let source = try PathPolicy.child(path, of: root)
        if let expectedIdentity, PublicFileIdentity.read(source) != expectedIdentity { throw FMError.conflict }
        let newPath = Self.join(Self.parent(of: path), name)
        guard source.lastPathComponent != name else { return path }
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        if fm.fileExists(atPath: destination.path) {
            guard let own = PublicFileIdentity.read(source), PublicFileIdentity.read(destination) == own else { throw FMError.nameTaken }
            // A case-only change on a case-insensitive volume: one atomic rename, with no
            // temporary name that a crash could leave behind.
            try FileSystemSupport.replace(destination, with: source)
        } else { try FileSystemSupport.move(source, to: destination) }
        try FileSystemSupport.synchronizeDirectory(destination.deletingLastPathComponent())
        return newPath
    }
    /// Applies many renames, checking every target before changing anything.
    @discardableResult
    public func rename(_ changes: [(path: String, name: String)], identities: [String: PublicFileIdentity] = [:]) throws -> [String] {
        let fm = FileManager.default
        var targets = Set<String>()
        for change in changes {
            try Self.checkMutable(change.path); try PathPolicy.filename(change.name)
            if let id = identities[change.path], PublicFileIdentity.read(try fileURL(change.path)) != id { throw FMError.conflict }
            let parent = Self.parent(of: change.path)
            guard targets.insert(FileNaming.key(Self.join(parent, change.name))).inserted else { throw FMError.nameTaken }
        }
        let renamed = Set(changes.map { FileNaming.key($0.path) })
        for change in changes where change.name != (change.path as NSString).lastPathComponent {
            let parent = Self.parent(of: change.path)
            let target = Self.join(parent, change.name)
            // A target may only exist if it is the item itself or is being renamed away.
            if fm.fileExists(atPath: try PathPolicy.child(target, of: root).path), FileNaming.key(target) != FileNaming.key(change.path), !renamed.contains(FileNaming.key(target)) {
                throw FMError.nameTaken
            }
        }
        // Two phases avoid collisions when names are swapped or shifted. The plan is recorded
        // first, so an interruption is finished at the next launch.
        var interim: [(from: URL, to: URL, original: URL)] = []
        var intent = RenameIntent(steps: [])
        for change in changes where change.name != (change.path as NSString).lastPathComponent {
            let parent = Self.parent(of: change.path)
            intent.steps.append(.init(interim: Self.join(parent, ".fm-rename-" + UUID().uuidString), original: change.path, target: Self.join(parent, change.name)))
        }
        guard !intent.steps.isEmpty else { return changes.map(\.path) }
        try fm.createDirectory(at: renamesRoot, withIntermediateDirectories: true)
        let intentFile = renamesRoot.appendingPathComponent(UUID().uuidString + ".json")
        let encoded = try JSONEncoder().encode(intent)
        guard encoded.count <= 16 * 1_048_576 else { throw FMError.tooLarge }
        try FileSystemSupport.publish(encoded, to: intentFile, replacing: false, durability: .ordered)
        // The plan must survive a power loss before any original name moves.
        try FileSystemSupport.synchronizeDirectory(renamesRoot)
        let affected = Set(try intent.steps.map { try PathPolicy.child($0.original, of: root).deletingLastPathComponent() })
        var keepIntent = false
        defer {
            if keepIntent { recheckRenames() }
            else {
                try? fm.removeItem(at: intentFile)
                try? FileSystemSupport.synchronizeDirectory(renamesRoot)
            }
        }
        var stepIndex = 0
        do {
            for change in changes where change.name != (change.path as NSString).lastPathComponent {
                let source = try PathPolicy.child(change.path, of: root)
                let temporary = try PathPolicy.child(intent.steps[stepIndex].interim, of: root); stepIndex += 1
                if let id = identities[change.path], PublicFileIdentity.read(try fileURL(change.path)) != id { throw FMError.conflict }
                try FileSystemSupport.move(source, to: temporary)
                interim.append((from: temporary, to: source.deletingLastPathComponent().appendingPathComponent(change.name), original: source))
            }
            for (index, step) in interim.enumerated() {
                do { try FileSystemSupport.move(step.from, to: step.to) }
                catch {
                    // Free all occupied destinations before undoing a cycle.
                    for done in interim[..<index].reversed() {
                        do { try FileSystemSupport.move(done.to, to: done.from) }
                        catch { keepIntent = true }
                    }
                    throw error
                }
            }
        } catch {
            for step in interim where fm.fileExists(atPath: step.from.path) {
                do { try FileSystemSupport.move(step.from, to: step.original) }
                catch { keepIntent = true }
            }
            // Do not retire the durable rename plan until rollback itself is
            // durable. A later prepare can finish any remaining interim name.
            do { for directory in affected { try FileSystemSupport.synchronizeDirectory(directory) } }
            catch { keepIntent = true }
            throw error
        }
        do { for directory in affected { try FileSystemSupport.synchronizeDirectory(directory) } }
        catch { keepIntent = true; throw error }
        return changes.map { Self.join(Self.parent(of: $0.path), $0.name) }
    }
    /// Moves or copies one item into `folder`, keeping both when a name is taken. Copying into
    /// its own folder produces "Name copy". Copies are made outside the actor (APFS clones
    /// inside the library); a move is a single rename.
    @discardableResult
    public nonisolated func transfer(_ path: String, to folder: String, copy: Bool, expectedIdentity: PublicFileIdentity? = nil) async throws -> String {
        try await transferPublication(path, to: folder, copy: copy, expectedIdentity: expectedIdentity).path
    }
    public nonisolated func transferPublication(_ path: String, to folder: String, copy: Bool, named desired: String? = nil, expectedIdentity: PublicFileIdentity? = nil) async throws -> PublicPublication {
        if let desired { guard !copy else { throw FMError.invalidPath }; try PathPolicy.existing(desired) }
        let target = try folderURL(folder)
        guard Self.isDirectory(target) else { throw FMError.invalidPath }
        if copy { try PathPolicy.existing(path) } else { try Self.checkMutable(path) }
        let source = try PathPolicy.child(path, of: root)
        guard let initial = PublicFileIdentity.read(source), expectedIdentity == nil || expectedIdentity == initial else { throw FMError.conflict }
        // Compared without case: APFS volumes on iPad are case-insensitive.
        let lowerFolder = folder.lowercased(), lowerPath = path.lowercased()
        guard lowerFolder != lowerPath, !lowerFolder.hasPrefix(lowerPath + "/") else { throw FMError.unsupported("A folder cannot be placed inside itself.") }
        let parent = Self.parent(of: path)
        if !copy {
            let wanted = desired ?? source.lastPathComponent
            if parent == folder, wanted == source.lastPathComponent { return PublicPublication(path: path, identity: initial) }
            return try await publishWitnessed(source, named: FileNaming.accepted(wanted), in: folder, style: .number, expectedSource: initial)
        }
        if Self.isDirectory(source) {
            let results = try await copyArtworkPublications([(path, folder)], expected: [path: initial])
            guard let result = results.first else { throw FMError.invalidData }
            return result
        }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        let before = try FileSystemSupport.Stamp(source)
        try FileManager.default.copyItem(at: source, to: pending)
        guard PublicFileIdentity.read(source) == initial, try FileSystemSupport.Stamp(source) == before else { throw FMError.conflict }
        try Task.checkCancellation()
        return try await publishWitnessed(pending, named: FileNaming.accepted(source.lastPathComponent), in: folder, style: parent == folder ? .copy : .number)
    }
    /// Moves or copies items; items inside another listed folder travel with it.
    @discardableResult
    public nonisolated func transfer(_ paths: [String], to folder: String, copy: Bool) async throws -> [String] {
        let roots = Self.topLevel(paths)
        if copy, roots.count > 1, try roots.contains(where: { Self.isDirectory(try fileURL($0)) }) {
            return try await copyWithArtwork(roots.map { ($0, folder) })
        }
        var results: [String] = []
        for path in roots {
            try Task.checkCancellation()
            results.append(try await transfer(path, to: folder, copy: copy))
        }
        return results
    }
    @discardableResult
    public nonisolated func duplicate(_ paths: [String]) async throws -> [String] {
        let roots = Self.topLevel(paths)
        if roots.count > 1, try roots.contains(where: { Self.isDirectory(try fileURL($0)) }) {
            return try await copyWithArtwork(roots.map { ($0, Self.parent(of: $0)) })
        }
        var results: [String] = []
        for path in roots { results.append(try await transfer(path, to: Self.parent(of: path), copy: true)) }
        return results
    }
    /// Permanently removes items. The app normally uses Recently Deleted instead.
    public nonisolated func delete(_ paths: [String]) async throws {
        for path in Self.topLevel(paths) {
            try Task.checkCancellation()
            try Self.checkMutable(path)
            try await discard(PathPolicy.child(path, of: root))
        }
    }
    /// Zips the items into a new archive in `folder`. A single folder is zipped as itself;
    /// several items share a folder named after the archive. Zipping runs outside the actor.
    @discardableResult
    public nonisolated func compress(_ paths: [String], in folder: String, name: String) async throws -> String {
        try await compressPublication(paths, in: folder, name: name).path
    }
    public nonisolated func compressPublication(_ paths: [String], in folder: String, name: String) async throws -> PublicPublication {
        let fm = FileManager.default
        let sources = try Self.topLevel(paths).map { try PathPolicy.child($0, of: root) }
        guard !sources.isEmpty else { throw FMError.invalidPath }
        try PathPolicy.filename(name)
        let staging = try StagingArea.freshURL()
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? fm.removeItem(at: staging) }
        let container: URL
        if sources.count == 1, Self.isDirectory(sources[0]) { container = sources[0] }
        else {
            let stem = ArchiveFormat.stem(of: name)
            container = staging.appendingPathComponent(stem.isEmpty ? "Archive" : stem, isDirectory: true)
            try fm.createDirectory(at: container, withIntermediateDirectories: false)
            // APFS clones these copies, so staging costs no extra space.
            for source in sources {
                try Task.checkCancellation()
                // Items found by a search can have one name in different folders.
                let name = try FileNaming.unique(FileNaming.accepted(source.lastPathComponent), folder: Self.isDirectory(source)) { fm.fileExists(atPath: container.appendingPathComponent($0).path) }
                try fm.copyItem(at: source, to: container.appendingPathComponent(name))
            }
        }
        let output = try Self.pack(container, into: staging, as: ArchiveFormat(name: name) ?? .zip)
        try Task.checkCancellation()
        return try await publishWitnessed(output, named: name, in: folder, style: .number)
    }
    /// Packs a folder (and its contents) into a new file inside `staging`.
    public static func pack(_ directory: URL, into staging: URL, as format: ArchiveFormat) throws -> URL {
        guard format == .zip else {
            guard let system = SystemArchive.shared else { throw FMError.unsupported("This iPadOS can only make ZIP files here. Choose a name that ends in .zip.") }
            let output = staging.appendingPathComponent(UUID().uuidString)
            try system.pack(directory, as: format, to: output)
            return output
        }
        #if canImport(Darwin)
        let output = staging.appendingPathComponent(UUID().uuidString + ".zip")
        var coordination: NSError?, failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: [.forUploading], error: &coordination) { zip in
            do { try FileManager.default.moveItem(at: zip, to: output) }
            catch { do { try FileManager.default.copyItem(at: zip, to: output) } catch { failure = error } }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
        return output
        #else
        throw FMError.unsupported("Zipping needs Apple's file coordination.")
        #endif
    }

    // MARK: Interrupted batch renames

    /// Completes batch renames that an interruption left half done: every item reaches its
    /// new name, or its old one when that is taken, or a free name beside it. Nothing stays
    /// under a hidden temporary name.
    func finishInterruptedRenames() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: renamesRoot.path) else { return true }
        guard let names = try? fm.contentsOfDirectory(atPath: renamesRoot.path) else { return false }
        var completed = true
        for name in names where name.hasSuffix(".json") {
            let file = renamesRoot.appendingPathComponent(name)
            do {
                let data = try BoundedIO.read(file, limit: 16 * 1_048_576)
                let intent = try JSONDecoder().decode(RenameIntent.self, from: data)
                for step in intent.steps {
                    let interim = try PathPolicy.child(step.interim, of: root)
                    guard fm.fileExists(atPath: interim.path) else { continue }
                    let folder = interim.deletingLastPathComponent()
                    let candidates = try [step.target, step.original].map { try PathPolicy.child($0, of: root) }
                    if let free = candidates.first(where: { !fm.fileExists(atPath: $0.path) }) {
                        try FileSystemSupport.move(interim, to: free)
                    } else {
                        let original = (step.original as NSString).lastPathComponent
                        let free = try FileNaming.unique(original, folder: Self.isDirectory(interim)) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
                        try FileSystemSupport.move(interim, to: folder.appendingPathComponent(free))
                    }
                }
                for directory in Set(try intent.steps.map { try PathPolicy.child($0.original, of: root).deletingLastPathComponent() }) {
                    try FileSystemSupport.synchronizeDirectory(directory)
                }
                try FileSystemSupport.remove(file)
                try FileSystemSupport.synchronizeDirectory(renamesRoot)
            } catch { completed = false }
        }
        return completed
    }
}

/// A batch rename in progress, written before the first move so an interruption is
/// finished at the next launch instead of leaving items under hidden temporary names.
private struct RenameIntent: Codable {
    struct Step: Codable { var interim: String; var original: String; var target: String }
    var steps: [Step]
}
