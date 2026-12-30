import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Planning, listing, running and cancelling crossings. What happens to each file is in
/// `VaultStore+CrossingIn.swift` and `VaultStore+CrossingOut.swift`.
extension VaultStore {
    static let crossingsName = "Transfers"
    /// Chunks between durable checkpoints of a big file (64 MiB).
    nonisolated(unsafe) static var checkpointChunks = 64
    /// Small files are worked on and recorded in groups of this many, a few at a time side by side.
    static let crossingBatch = 32

    /// The files still to do, in plan order: a big file alone, small ones together.
    static func groups(_ plan: CrossingPlan, journal: CrossingJournal) -> [[Int]] {
        var groups: [[Int]] = [], group: [Int] = [], bytes: Int64 = 0
        func close() { if !group.isEmpty { groups.append(group) }; group = []; bytes = 0 }
        for (index, node) in plan.nodes.enumerated() where !node.folder && !journal.state.done.contains(index) && journal.state.failed[index] == nil {
            if node.size >= 16 * 1_048_576 { close(); groups.append([index]); continue }
            group.append(index); bytes += node.size
            if group.count >= crossingBatch || bytes >= 64 * 1_048_576 { close() }
        }
        close()
        return groups
    }
    /// Runs `job` for every node, a few at a time. An error that belongs to one item is part of the
    /// answer; any other stops them all.
    static func each<Value: Sendable>(_ indices: [Int], _ job: @escaping @Sendable (Int) throws -> Value) async throws -> [(Int, Result<Value, Error>)] {
        let answers = Answers<Value>()
        try await BackgroundWork.each(indices.count) { position in
            let answer: Result<Value, Error>
            do { answer = .success(try job(indices[position])) }
            catch let error where itemProblem(error) { answer = .failure(error) }
            answers.set(position, answer)
        }
        return indices.enumerated().compactMap { position, index in answers.get(position).map { (index, $0) } }
    }
    private final class Answers<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int: Result<Value, Error>] = [:]
        func set(_ position: Int, _ value: Result<Value, Error>) { lock.withLock { values[position] = value } }
        func get(_ position: Int) -> Result<Value, Error>? { lock.withLock { values[position] } }
    }

    // In the app, plans, logs and protected unpublished output all live in
    // Application Support, keyed by library ID. No decrypted prefix in Documents.
    func transferDirectory(_ s: Session) -> URL {
        transferRoot?.appendingPathComponent(s.catalog.vaultID.uuidString.lowercased(), isDirectory: true) ?? s.directory
    }
    private func crossingsRoot(_ s: Session, create: Bool) throws -> URL {
        let folder = transferDirectory(s).appendingPathComponent(Self.crossingsName, isDirectory: true)
        if create, !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            FileSystemSupport.excludeFromBackup(folder)
        }
        return folder
    }
    private func crossingFolder(_ id: UUID, _ s: Session) -> URL {
        transferDirectory(s).appendingPathComponent(Self.crossingsName, isDirectory: true).appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }
    /// Records that unfinished crossings will create. Their encrypted data may already sit in the
    /// library without a record; it belongs to the crossing, not to "Recovered Files".
    static func crossingClaims(in directory: URL, master: SymmetricKey) -> Set<UUID> {
        let root = directory.appendingPathComponent(crossingsName, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var claims = Set<UUID>()
        for name in names {
            guard let id = UUID(uuidString: name), let plan = try? CrossingJournal.readPlan(root.appendingPathComponent(name, isDirectory: true), master: master, id: id),
                  plan.direction == .intoVault else { continue }
            for node in plan.nodes { if let target = node.target { claims.insert(target) } }
        }
        return claims
    }

    // MARK: Planning

    /// Plans encrypting public items (paths relative to `publicRoot`, none inside another) into
    /// `parent`. Folders come with everything inside them. Returns the crossing's identifier.
    public func planIntoVault(_ paths: [String], publicRoot: URL, parent: UUID?, copy: Bool, destination: String,
                              expectedSources: [String: PublicFileIdentity]? = nil, merging: Bool = false, origin: CrossingOrigin? = nil,
                              session token: UUID? = nil) async throws -> UUID {
        let s = try current(session: token)
        guard s.inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        guard origin == nil || copy else { throw FMError.invalidPath }
        var nodes = try await BackgroundWork.run { try Self.scanPublic(paths, root: publicRoot, expectedSources: expectedSources, imported: origin != nil) }
        let byPath = Dictionary(nodes.enumerated().compactMap { index, node in node.source.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
        var byIdentity: [PublicFileIdentity: Int] = [:], ambiguous = Set<PublicFileIdentity>()
        for (index, node) in nodes.enumerated() where !node.folder {
            if let identity = node.publicIdentity, byIdentity.updateValue(index, forKey: identity) != nil { ambiguous.insert(identity) }
        }
        for index in nodes.indices {
            guard var annotation = nodes[index].sourceAnnotation else { continue }
            // Realm changes never keep a public pathname in an encrypted
            // folder cover. A source copied with the folder gets its new UUID.
            if var artwork = annotation.folderArtwork {
                let direct = artwork.source.path.flatMap { byPath[$0] }.flatMap { candidate -> Int? in
                    guard !nodes[candidate].folder, artwork.source.identity == nil || artwork.source.identity == nodes[candidate].publicIdentity else { return nil }
                    return candidate
                }
                let renamed = artwork.source.identity.flatMap { ambiguous.contains($0) ? nil : byIdentity[$0] }
                if let targetIndex = direct ?? renamed, let target = nodes[targetIndex].target,
                   [.image, .video].contains(FileKind(extension: (nodes[targetIndex].name as NSString).pathExtension)) {
                    artwork.source = PlaylistReference(item: target); annotation.folderArtwork = artwork
                } else { annotation.folderArtwork = nil }
            }
            let kind = nodes[index].folder ? FileKind.folder : FileKind(extension: (nodes[index].name as NSString).pathExtension)
            if kind != .folder { annotation.folderArtwork = nil; annotation.folderTone = nil }
            if kind != .video && kind != .audio { annotation.alwaysLoop = nil }
            if !annotation.isEmpty { nodes[index].annotation = annotation }
        }
        guard session === s else { throw FMError.locked }
        guard !nodes.isEmpty else { throw FMError.invalidPath }
        if merging { Self.merge(&nodes, into: parent, s.inventory) }
        return try await record(CrossingPlan(id: UUID(), direction: .intoVault, copy: copy, created: Date(), parent: parent, folder: "", destination: destination, nodes: nodes, origin: origin), s)
    }
    /// Replace, as computers do it: a folder goes into the folder of its name, a file takes the place of the file
    /// of its name. A file and a folder of one name both stay.
    private static func merge(_ nodes: inout [CrossingPlan.Node], into parent: UUID?, _ inventory: Inventory) {
        var used = Set<UUID>()
        for index in nodes.indices {
            var folder = parent
            if let above = nodes[index].parent { guard nodes[above].merges == true else { continue }; folder = nodes[above].target }
            guard let id = inventory.owner(ofName: FileNaming.key(nodes[index].name), in: folder), let there = inventory[id],
                  there.folder == nodes[index].folder, used.insert(id).inserted else { continue }
            if there.folder { nodes[index].target = id; nodes[index].merges = true }
            else { nodes[index].replaces = .init(item: id, storage: there.storageID) }
        }
    }
    private static func merge(_ nodes: inout [CrossingPlan.Node], into folder: String, root: URL) throws {
        var listed: [String: [String: String]] = [:], used = Set<String>()
        for index in nodes.indices {
            if index & 255 == 255 { try Task.checkCancellation() }
            var base = folder
            if let above = nodes[index].parent { guard let merged = nodes[above].mergePath else { continue }; base = merged }
            if listed[base] == nil {
                let names = try FileManager.default.contentsOfDirectory(atPath: publicURL(base, root: root).path)
                listed[base] = Dictionary(names.map { (PublicPath.key($0), $0) }, uniquingKeysWith: { first, _ in first })
            }
            guard let name = listed[base]?[PublicPath.key(nodes[index].name)] else { continue }
            let path = PublicPath.join(base, name), url = try PathPolicy.child(path, of: root)
            let isFolder = (try? FileSystemSupport.requireDirectory(url)) != nil
            guard isFolder == nodes[index].folder, used.insert(path).inserted else {
                // Inside a folder that is there already nothing else looks for a free name.
                if nodes[index].folder { nodes[index].name = try freePublicName(nodes[index].name, in: url.deletingLastPathComponent(), folder: true) }
                continue
            }
            if isFolder {
                guard let identity = PublicFileIdentity.read(url) else { throw FMError.conflict }
                nodes[index].mergePath = path; nodes[index].mergeIdentity = identity; nodes[index].merges = true
            } else if let identity = PublicFileIdentity.read(url) { nodes[index].replaces = .init(path: path, identity: identity) }
        }
    }
    /// Where the items of an unfinished import are; nil for a transfer between the libraries.
    public func crossingOrigin(_ id: UUID) throws -> CrossingOrigin? {
        let s = try current()
        return try CrossingJournal.readPlan(crossingFolder(id, s), master: s.master, id: id).origin
    }
    /// Plans decrypting private items (none inside another) into the public `folder`.
    public func planIntoPublic(_ ids: [UUID], folder: String, copy: Bool, destination: String,
                               expectedSources: [UUID: VaultMoveLocation]? = nil, mergingIn publicRoot: URL? = nil, session token: UUID? = nil) async throws -> UUID {
        let s = try current(session: token), inventory = s.inventory
        if let expectedSources {
            for id in ids {
                guard let selected = expectedSources[id], let current = inventory[id], inventory.isVisible(id),
                      selected == VaultMoveLocation(current) else { throw FMError.conflict }
            }
        }
        try migrateAnnotationsIfNeeded(s)
        if !folder.isEmpty { try PathPolicy.existing(folder) }
        var nodes: [CrossingPlan.Node] = []
        func add(_ item: LibraryItem, parent: Int?) throws {
            guard nodes.count < CrossingJournal.maximumNodes else { throw FMError.tooLarge }
            nodes.append(CrossingPlan.Node(parent: parent, name: item.name, folder: item.folder, size: item.folder ? 0 : item.size, modified: item.modified,
                                           created: item.created, sourceID: item.id, storage: item.folder ? nil : item.storageID,
                                           metadataCaptured: true, thumbnailData: item.thumbnail?.encoded(), sourceAnnotation: item.annotation, annotation: item.annotation))
            guard item.folder else { return }
            let index = nodes.count - 1
            for child in inventory.visibleChildren(of: item.id) { try add(child, parent: index) }
        }
        for id in topLevel(ids, in: inventory) {
            guard let item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            try add(item, parent: nil)
        }
        guard !nodes.isEmpty else { throw FMError.invalidPath }
        if let publicRoot {
            nodes = try await BackgroundWork.run { [nodes] in var merged = nodes; try Self.merge(&merged, into: folder, root: publicRoot); return merged }
        }
        return try await record(CrossingPlan(id: UUID(), direction: .intoPublic, copy: copy, created: Date(), parent: nil, folder: folder, destination: destination, nodes: nodes), s)
    }
    /// Writes the plan. Encoding hundreds of thousands of files takes seconds, so not on the actor.
    private func record(_ plan: CrossingPlan, _ s: Session) async throws -> UUID {
        _ = try crossingsRoot(s, create: true)
        let folder = crossingFolder(plan.id, s), master = s.master
        try await BackgroundWork.run { try CrossingJournal.create(plan, in: folder, master: master) }
        try requireOpen(s)
        return plan.id
    }
    /// Reads a public tree in depth-first order. Skip system leftovers and links, preserving user dotfiles.
    /// Of an import everything comes along but what computers leave for themselves; other volumes may keep no
    /// identities or attributes, so neither is asked for.
    static func scanPublic(_ paths: [String], root: URL, expectedSources: [String: PublicFileIdentity]? = nil, imported: Bool = false) throws -> [CrossingPlan.Node] {
        let fm = FileManager.default
        var nodes: [CrossingPlan.Node] = []
        func visit(_ path: String, name: String, parent: Int?, attributes known: [FileAttributeKey: Any]? = nil) throws {
            if nodes.count & 255 == 255 { try Task.checkCancellation() }
            guard nodes.count < CrossingJournal.maximumNodes else { throw FMError.tooLarge }
            let url = try CrossingPlan.source(path, in: root, imported: imported)
            let attributes = try known ?? fm.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            let modified = attributes[.modificationDate] as? Date, created = attributes[.creationDate] as? Date
            #if os(Linux)
            let identity = imported ? nil : PublicFileIdentity.read(url)
            #else
            let identity = imported ? nil : PublicFileIdentity(attributes: attributes)
            #endif
            if parent == nil, let expectedSources {
                guard let selected = expectedSources[path], selected == identity else { throw FMError.conflict }
            }
            let kind = type == .typeDirectory ? FileKind.folder : FileKind(extension: url.pathExtension)
            var annotation: ItemAnnotation?, thumbnail: Data?, metadataIssue: String?
            if !imported { do {
                annotation = try ItemAttributes.strictAnnotation(at: url.path, kind: kind)
                thumbnail = try ItemAttributes.strictThumbnail(at: url.path, video: kind == .video, image: kind == .image)?.encoded()
            } catch {
                // Display tolerates malformed metadata; transfer planning must
                // record that it was unreadable rather than treating it as absent.
                metadataIssue = "Item metadata could not be read. " + error.localizedDescription
            } }
            if type == .typeDirectory {
                nodes.append(CrossingPlan.Node(parent: parent, name: name, folder: true, modified: modified, created: created, source: path, publicIdentity: identity, target: UUID(),
                                               metadataCaptured: metadataIssue == nil, metadataIssue: metadataIssue, sourceAnnotation: annotation))
                let index = nodes.count - 1
                for child in try fm.contentsOfDirectory(atPath: url.path).sorted() where !FileNaming.isLeftover(child) && (try? PathPolicy.existing(child)) != nil {
                    let childURL = url.appendingPathComponent(child)
                    let found = try fm.attributesOfItem(atPath: childURL.path)
                    guard let kind = found[.type] as? FileAttributeType,
                          kind == .typeDirectory || kind == .typeRegular else { continue }
                    try visit(path + "/" + child, name: FileNaming.accepted(child), parent: index, attributes: found)
                }
            } else if type == .typeRegular {
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                guard size <= 1 << 40 else { throw FMError.tooLarge }
                nodes.append(CrossingPlan.Node(parent: parent, name: name, folder: false, size: size, modified: modified, created: created, source: path, publicIdentity: identity, target: UUID(),
                                               metadataCaptured: metadataIssue == nil, metadataIssue: metadataIssue, thumbnailData: thumbnail,
                                               sourceAnnotation: annotation))
            } else {
                throw FMError.unsupported("Only files and folders can be moved into the private library.")
            }
        }
        for path in paths {
            try PathPolicy.existing(path)
            try visit(path, name: FileNaming.accepted((path as NSString).lastPathComponent), parent: nil)
        }
        return nodes
    }

    // MARK: Listing and cancelling

    /// Listing never discards an unreadable transfer or truncates an active writer.
    public func crossings() -> [CrossingSummary] {
        guard let s = session, let root = try? crossingsRoot(s, create: false),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [CrossingSummary] = []
        for name in names {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let id = UUID(uuidString: name),
                  let plan = try? CrossingJournal.readPlan(folder, master: s.master, id: id),
                  let journal = try? CrossingJournal(folder: folder, master: s.master, id: id, nodeCount: plan.nodes.count, readOnly: true) else { continue }
            let top = plan.nodes.filter { $0.parent == nil }
            result.append(CrossingSummary(id: id, direction: plan.direction, copy: plan.copy, destination: plan.destination, created: plan.created,
                                          firstName: top.first?.name ?? "", topLevelCount: top.count, imported: plan.origin != nil, progress: Self.progress(plan, journal.state)))
        }
        return result.sorted { $0.created < $1.created }
    }
    static func progress(_ plan: CrossingPlan, _ state: CrossingJournal.State) -> CrossingProgress {
        var progress = CrossingProgress()
        for (index, node) in plan.nodes.enumerated() where !node.folder {
            let size = state.changed[index]?.size ?? node.size
            progress.itemsTotal += 1; progress.bytesTotal += size
            if state.done.contains(index) || state.failed[index] != nil { progress.itemsDone += 1; progress.bytesDone += size }
            else { progress.bytesDone += min(size, state.bytes[index] ?? 0) }
        }
        return progress
    }

    /// Stops a crossing for good. Finished items stay; partial copies are removed. Anything that
    /// is already the only copy of a file (its source went away meanwhile) is kept, never discarded.
    public func cancelCrossing(_ id: UUID, publicRoot: URL, session token: UUID? = nil) async throws {
        let s = try current(session: token)
        guard activeCrossings.insert(id).inserted else { throw FMError.unsupported("Pause the transfer before cancelling it.") }
        defer { activeCrossings.remove(id) }
        let folder = crossingFolder(id, s)
        guard fm.fileExists(atPath: folder.path) else { s.crossingUndo[id] = nil; return }
        let plan = try CrossingJournal.readPlan(folder, master: s.master, id: id)
        let journal = try CrossingJournal(folder: folder, master: s.master, id: id, nodeCount: plan.nodes.count)
        defer { journal.close() }
        // The journal goes only once everything worth keeping is kept; a failure leaves the
        // transfer listed, to be resumed or cancelled again.
        switch plan.direction {
        case .intoVault: try await keepArrivals(plan, journal: journal, folder: folder, publicRoot: publicRoot, s: s)
        case .intoPublic: try await keepDrafts(plan, journal: journal, folder: folder, publicRoot: publicRoot, s: s)
        }
        journal.close()
        try Self.dropCrossing(folder)
        s.crossingUndo[id] = nil
    }
    /// Takes a finished or cancelled crossing out of the list in one rename, then deletes it. Deleting
    /// file by file could leave decrypted parts behind without the plan that explains them.
    private static func dropCrossing(_ folder: URL) throws {
        let doomed = folder.deletingLastPathComponent().appendingPathComponent("." + folder.lastPathComponent + ".old", isDirectory: true)
        try? FileManager.default.removeItem(at: doomed)
        try FileSystemSupport.move(folder, to: doomed)
        try? FileManager.default.removeItem(at: doomed)
    }
    /// Removes what an interruption left of a crossing that was being planned or dropped.
    func sweepCrossings(_ s: Session) {
        let root = transferDirectory(s).appendingPathComponent(Self.crossingsName, isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".") && (name.hasSuffix(".new") || name.hasSuffix(".old")) {
            try? fm.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        }
    }
    /// Complete encrypted copies whose public original is gone are recorded; every other is discarded.
    private func keepArrivals(_ plan: CrossingPlan, journal: CrossingJournal, folder: URL, publicRoot: URL, s: Session) async throws {
        let open = plan.nodes.enumerated().filter { !$1.folder && !journal.state.done.contains($0) && $1.target.map { s.inventory[$0] == nil } == true }.map(\.offset)
        let lease = lease(s)
        defer { retire(lease) }
        let (kept, dropped) = try await BackgroundWork.run { () -> ([Int], [URL]) in
            var kept: [Int] = [], dropped: [URL] = []
            for index in open {
                try Task.checkCancellation()
                let node = plan.nodes[index]
                guard let target = node.target else { continue }
                let stored = Self.blob(target, in: lease.directory), partial = Self.crossingBlob(target, in: folder)
                let inLibrary = try FileSystemSupport.Stamp.existing(stored) != nil
                guard try inLibrary || FileSystemSupport.Stamp.existing(partial) != nil else { continue }
                let candidate = inLibrary ? stored : partial
                if try Self.sourceRemains(node, journal.changed(index), at: node.source.map { try plan.source($0, in: publicRoot) }),
                   let path = node.source {
                    // An editor can replace all the public bytes without replacing its inode,
                    // changing its size, or keeping a new modification date. Cancellation may
                    // drop an unfinished draft, but not the only intact copy of earlier bytes.
                    let source = try plan.source(path, in: publicRoot), stamp = try FileSystemSupport.Stamp(source)
                    let same: Bool
                    do { same = try Self.matchPlaintext(source, stamp: stamp, to: candidate, id: target, lease: lease) }
                    catch let error where KeyDerivation.isDamage(error) {
                        if inLibrary { dropped.append(stored) }; continue
                    }
                    if same { if inLibrary { dropped.append(stored) }; continue }
                }
                if try Self.isWhole(candidate, id: target, lease: lease) { kept.append(index) }
            }
            return (kept, dropped)
        }
        try requireOpen(s)
        for file in dropped { try FileSystemSupport.remove(file) }
        try recordArrivals(kept, plan: plan, folder: folder, s: s, anywhere: true)
    }
    /// The planned original is still at its place, as the same file.
    private static func sourceRemains(_ node: CrossingPlan.Node, _ changed: (size: Int64, modified: Date?)?, at url: URL?) throws -> Bool {
        guard let url, let stamp = try FileSystemSupport.Stamp.existing(url) else { return false }
        if let identity = node.publicIdentity { return PublicFileIdentity.read(url) == identity }
        let (size, modified) = changed ?? (node.size, node.modified)
        return Int64(stamp.length) == size && sameDate(stamp.modified, modified)
    }
    /// A complete decrypted copy whose private original went away meanwhile is published:
    /// at its journaled path, or else beside the transfer's destination.
    private func keepDrafts(_ plan: CrossingPlan, journal: CrossingJournal, folder: URL, publicRoot: URL, s: Session) async throws {
        let retained = Set(plan.nodes.indices.filter { plan.nodes[$0].sourceID.flatMap { s.inventory[$0] }?.storageID == plan.nodes[$0].storage })
        let lease = lease(s)
        defer { retire(lease) }
        try await BackgroundWork.run {
            for (index, node) in plan.nodes.enumerated() where !node.folder && !journal.state.done.contains(index) {
                try Task.checkCancellation()
                let part = Self.draft(index, in: folder)
                guard let storage = node.storage, let stamp = try FileSystemSupport.Stamp.existing(part), stamp.length == UInt64(node.size) else { continue }
                let original = Self.blob(storage, in: lease.directory)
                if retained.contains(index), try FileSystemSupport.Stamp.existing(original) != nil, try Self.isWhole(original, id: storage, lease: lease) { continue }
                let path = journal.state.publishing[index] ?? PublicPath.join(plan.folder, node.name)
                let destination = try PathPolicy.child(path, of: publicRoot), directory = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let free = try Self.freePublicName(destination.lastPathComponent, in: directory, folder: false)
                try FileSystemSupport.move(part, to: directory.appendingPathComponent(free))
                try FileSystemSupport.synchronizeDirectory(directory)
                try FileSystemSupport.synchronizeDirectory(folder)
            }
        }
        try requireOpen(s)
    }
    static func draft(_ index: Int, in folder: URL) -> URL { folder.appendingPathComponent("\(index).part") }

    // MARK: Running

    /// Runs a crossing until it finishes, is cancelled (Pause) or the library locks. A paused or
    /// interrupted crossing keeps its journal and continues from its last durable step.
    /// `retire` sends a public file that is being replaced to Recently Deleted; without it both stay.
    public func runCrossing(_ id: UUID, publicRoot: URL, progress: @escaping @Sendable (CrossingProgress) -> Void = { _ in }, retire: CrossingRetire? = nil) async throws -> CrossingResult {
        try await runCrossing(id, publicRoot: publicRoot, progress: progress, retire: retire, fault: nil)
    }
    public typealias CrossingRetire = @Sendable (String, PublicFileIdentity) async throws -> Void
    func runCrossing(_ id: UUID, publicRoot: URL, progress: @escaping @Sendable (CrossingProgress) -> Void, retire: CrossingRetire? = nil, fault: CrossingFault?) async throws -> CrossingResult {
        let s = try current()
        guard activeCrossings.insert(id).inserted else { throw FMError.unsupported("This transfer is already running.") }
        defer { activeCrossings.remove(id) }
        let folder = crossingFolder(id, s)
        let plan = try CrossingJournal.readPlan(folder, master: s.master, id: id)
        let journal = try CrossingJournal(folder: folder, master: s.master, id: id, nodeCount: plan.nodes.count)
        defer { journal.close() }
        let run = CrossingRun(plan: plan, journal: journal, folder: folder, publicRoot: publicRoot, report: progress, fault: fault)
        run.publish(force: true)
        let result: CrossingResult
        switch plan.direction {
        case .intoVault: result = try await runIntoVault(run, s)
        case .intoPublic: result = try await runIntoPublic(run, s, retire: retire)
        }
        run.publish(force: true)
        try run.hit("finish")
        journal.close()
        try? Self.dropCrossing(folder)
        s.crossingUndo[id] = nil
        return result
    }

    // MARK: Helpers

    /// Check only metadata the transfer promised to preserve. Ordinary files
    /// do not pay for any xattr reads, and a newer public edit is never undone.
    static func publishedFileMetadataMatches(_ node: CrossingPlan.Node, at url: URL) -> Bool {
        do {
            if let expected = node.thumbnailData,
               try ItemAttributes.strictGet(ItemAttributes.thumbnail, at: url.path) != expected { return false }
            if var expected = node.annotation {
                expected.folderArtwork = nil; expected.folderTone = nil  // Same projection as decryptNode.
                if !expected.isEmpty, try ItemAttributes.strictAnnotation(at: url.path) != expected { return false }
            }
            return true
        } catch { return false }
    }

    static func publicMetadataMatches(_ node: CrossingPlan.Node, url: URL) -> Bool {
        guard node.metadataCaptured == true else { return false }
        let kind = node.folder ? FileKind.folder : FileKind(extension: url.pathExtension)
        do {
            let annotation = try ItemAttributes.strictAnnotation(at: url.path, kind: kind)
            let thumbnail = try ItemAttributes.strictThumbnail(at: url.path, video: kind == .video, image: kind == .image)?.encoded()
            return annotation == node.sourceAnnotation && (node.folder || thumbnail == node.thumbnailData)
        } catch { return false }
    }
    static func privateMetadataMatches(_ node: CrossingPlan.Node, item: LibraryItem) -> Bool {
        guard node.metadataCaptured == true else { return true }
        return item.annotation == node.sourceAnnotation && item.thumbnail?.encoded() == node.thumbnailData
    }

    /// True when every record of an encrypted file opens.
    static func isWhole(_ url: URL, id: UUID, lease: KeyLease) throws -> Bool {
        do { try lease.read(url, id: id) { try $0.authenticate() }; return true }
        catch let error where KeyDerivation.isDamage(error) { return false }
    }

    /// Items the journal left out, in plan order.
    static func journaledFailures(_ run: CrossingRun) -> [ItemFailure] {
        run.journal.state.failed.sorted { $0.key < $1.key }.map { ItemFailure(name: run.plan.nodes[$0.key].name, message: $0.value) }
    }

    static func publicURL(_ path: String, root: URL) throws -> URL { path.isEmpty ? root : try PathPolicy.child(path, of: root) }
    static func freePublicName(_ name: String, in folder: URL, folder isFolder: Bool) throws -> String {
        try FileNaming.unique(name, folder: isFolder) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }
    static func isDirectoryOrMissing(_ path: String, root: URL) -> Bool {
        guard let url = try? PathPolicy.child(path, of: root) else { return false }
        var directory: ObjCBool = false
        return !FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) || directory.boolValue
    }
    static func sameDate(_ first: Date?, _ second: Date?) -> Bool {
        switch (first, second) {
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < 0.001
        case (nil, nil): return true
        default: return false
        }
    }
    /// Removes a source folder that holds nothing, or only the view settings a Mac leaves in every
    /// folder it opens. Anything else that is hidden or new stays, and the folder with it.
    static func removeIfEmpty(_ url: URL) -> Bool {
        // rmdir checks emptiness atomically, including hidden or newly added
        // children; do not allocate every remaining name just to ask if any exist.
        if (try? FileSystemSupport.removeEmptyDirectory(url)) != nil { return true }
        guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) == [".DS_Store"] else { return false }
        try? FileSystemSupport.remove(url.appendingPathComponent(".DS_Store"))
        return (try? FileSystemSupport.removeEmptyDirectory(url)) != nil
    }
    /// Errors that belong to one item; the crossing goes on with the rest. A full disk is not one:
    /// every following item would fail the same way, so the crossing stops and can be resumed.
    static func itemProblem(_ error: Error) -> Bool {
        if error is CancellationError || FileSystemSupport.outOfSpace(error) { return false }
        if let error = error as? FMError { return error != .locked }
        if error is CrossingItemError || KeyDerivation.isDamage(error) { return true }
        if let error = error as? CocoaError {
            return [.fileNoSuchFile, .fileReadNoSuchFile, .fileReadCorruptFile, .fileReadInvalidFileName, .fileWriteInvalidFileName].contains(error.code)
        }
        // Device protection, I/O and a disconnected provider can affect all
        // files. Pause with the journal intact; do not mark the whole job failed.
        if let error = error as? POSIXError { return [ENOENT, ENOTDIR, EISDIR, ELOOP].contains(error.code.rawValue) }
        return false
    }
    static func describe(_ error: Error) -> String {
        if let error = error as? CrossingItemError { return error.message }
        if let error = error as? FMError { return error.errorDescription ?? "The item could not be transferred." }
        return error.localizedDescription
    }
}
