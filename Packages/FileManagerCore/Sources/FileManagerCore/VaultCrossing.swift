import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Moving and copying between the public area (plain files) and the private library (encrypted).
//
// Every crossing is journaled in the open library's `Transfers/<id>` folder: a sealed plan written
// once, and a sealed append-only log of the few facts that cannot be read back from the libraries
// themselves (durable byte checkpoints of a big file, the name a decrypted item is about to take).
// Everything else is derived: a file that entered the private library has its planned record, a
// decrypted file is no longer in its partial file. So a crossing that stops anywhere, by Pause, a
// lock, a crash or a kill, continues where it stopped, never writes an item twice, and never
// removes a source before its copy is complete, verified and recorded.

/// Which way a crossing goes.
public enum CrossingDirection: String, Codable, Sendable {
    /// Public files are encrypted into the private library.
    case intoVault
    /// Private files are decrypted into the public area.
    case intoPublic
}

/// An unfinished crossing of the open library, for the Resume / Cancel offer.
public struct CrossingSummary: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let direction: CrossingDirection
    public let copy: Bool
    /// The destination folder's name, as shown when the crossing started.
    public let destination: String
    public let created: Date
    /// The first top-level item and how many there are.
    public let firstName: String
    public let topLevelCount: Int
    public let progress: CrossingProgress
}

/// How far a crossing is. Items count files; bytes count file contents.
public struct CrossingProgress: Sendable, Equatable {
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    public var itemsDone = 0
    public var itemsTotal = 0
    /// The file being worked on.
    public var current: String?
    public init() {}
}

/// What a finished crossing made, and what it could not do.
public struct CrossingResult: Sendable {
    /// Top-level items made in the private library.
    public var vaultItems: [UUID] = []
    /// Top-level items made in the public area (paths relative to its root).
    public var publicPaths: [String] = []
    /// Top-level public items that a move took away.
    public var removedSources: [String] = []
    public var failures: [ItemFailure] = []
}

/// Simulated interruptions for tests: called at every step where a crash would matter.
typealias CrossingFault = @Sendable (String) throws -> Void

// MARK: Plan and journal

struct CrossingPlan: Codable, Sendable {
    struct Node: Codable, Sendable {
        /// Index of the containing folder in `nodes`; nil at the top level.
        var parent: Int?
        var name: String
        var folder: Bool
        var size: Int64 = 0
        var modified: Date?
        var created: Date?
        /// Public path and on-volume identity of the source (into the vault).
        var source: String?
        var publicIdentity: PublicFileIdentity?
        /// Private source item and its content (into the public area).
        var sourceID: UUID?
        var storage: UUID?
        /// The private record this node becomes (into the vault). Planned up front, so a record
        /// that exists means the node arrived, and no node is ever recorded twice.
        var target: UUID?
        /// Metadata is captured in the authenticated transfer plan so paused
        /// jobs retain descriptions, loops and thumbnail choices.
        var metadataCaptured: Bool?
        var metadataIssue: String?
        var thumbnailData: Data?
        var sourceAnnotation: ItemAnnotation?
        var annotation: ItemAnnotation?
    }
    var id: UUID
    var direction: CrossingDirection
    var copy: Bool
    var created: Date
    /// The private destination folder (into the vault).
    var parent: UUID?
    /// The public destination folder (into the public area).
    var folder: String
    var destination: String
    /// Parents always come before their children.
    var nodes: [Node]
}

/// The append-only log of a crossing: `[length: UInt32 LE][AES-GCM box]` records, each bound to
/// the crossing and its position. A torn last record (a crash mid-append) is cut away on open.
final class CrossingJournal: @unchecked Sendable {
    struct Record: Codable, Sendable {
        enum Kind: UInt8, Codable, Sendable {
            /// `value` bytes of the node are durable in its partial file.
            case bytes = 1
            /// A top-level public folder took the name `text`.
            case named = 2
            /// A decrypted file is about to take the path `text`.
            case publishing = 3
            /// The node is complete, its source handled.
            case done = 4
            /// The node was left out; `text` says why.
            case failed = 5
            /// The source file changed: `value` is its size now, `date` its modification date.
            case changed = 6
        }
        var kind: Kind
        var node: Int
        var value: Int64?
        var text: String?
        var date: Date?
        var inode: UInt64?
        var digest: String?
        /// Only for a published public folder; written once to support a safe
        /// resume without confusing a replacement directory for the original.
        var folderIdentity: PublicFileIdentity?
    }
    struct State: Sendable {
        var bytes: [Int: Int64] = [:]
        var named: [Int: String] = [:]
        var folderIdentities: [Int: PublicFileIdentity] = [:]
        var publishing: [Int: String] = [:]
        var publishedIdentity: [Int: (UInt64, Date)] = [:]
        var publishedDigest: [Int: String] = [:]
        var done = Set<Int>()
        var failed: [Int: String] = [:]
        var changed: [Int: (size: Int64, modified: Date?)] = [:]
        mutating func apply(_ record: Record) {
            switch record.kind {
            case .bytes: bytes[record.node] = record.value ?? 0
            case .named:
                if let text = record.text { named[record.node] = text; folderIdentities[record.node] = record.folderIdentity }
            case .publishing:
                if let text = record.text { publishing[record.node] = text }
                if let inode = record.inode, let date = record.date { publishedIdentity[record.node] = (inode, date) }
                if let digest = record.digest { publishedDigest[record.node] = digest }
            case .done: done.insert(record.node); bytes[record.node] = nil
            case .failed: failed[record.node] = record.text ?? "The item could not be transferred."; bytes[record.node] = nil
            case .changed: changed[record.node] = (record.value ?? 0, record.date); bytes[record.node] = nil
            }
        }
    }

    static let planName = "plan.dat", logName = "log.dat"
    static let planLimit = 96 * 1_048_576
    static let logLimit = 256 * 1_048_576
    static let maximumNodes = 400_000

    let folder: URL
    let id: UUID
    private let key: SymmetricKey
    private let lock = NSLock()
    private var handle: FileHandle?
    private var sequence: UInt64 = 0
    /// Where the intact records end: a failed append is cut back to here.
    private var end: UInt64 = 0
    private(set) var state = State()

    static func key(_ master: SymmetricKey, _ id: UUID) -> SymmetricKey {
        KeyDerivation.hkdf(master, salt: KeyDerivation.uuidBytes(id), info: "FileManager/crossing/v1")
    }
    private static func planAAD(_ id: UUID) -> Data { Data("FileManager/crossing-plan/v1".utf8) + KeyDerivation.uuidBytes(id) }
    private func recordAAD(_ index: UInt64) -> Data {
        var data = Data("FileManager/crossing-log/v1".utf8) + KeyDerivation.uuidBytes(id)
        var little = index.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        return data
    }

    /// Writes a new journal. It is assembled beside its final place and appears in one rename,
    /// so a crossing is either fully planned or absent.
    static func create(_ plan: CrossingPlan, in folder: URL, master: SymmetricKey) throws {
        let fm = FileManager.default
        guard plan.nodes.count <= maximumNodes else { throw FMError.tooLarge }
        let encoded = try JSONEncoder().encode(plan)
        guard encoded.count <= planLimit - 28 else { throw FMError.tooLarge }
        let staged = folder.deletingLastPathComponent().appendingPathComponent("." + folder.lastPathComponent + ".new", isDirectory: true)
        try? fm.removeItem(at: staged)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        do {
            try KeyDerivation.seal(encoded, key: key(master, plan.id), aad: planAAD(plan.id))
                .write(to: staged.appendingPathComponent(planName), options: [.withoutOverwriting])
            try Data().write(to: staged.appendingPathComponent(logName), options: [.withoutOverwriting])
            for name in [planName, logName] {
                let handle = try FileHandle(forWritingTo: staged.appendingPathComponent(name))
                defer { try? handle.close() }
                try handle.synchronize()
            }
            try FileSystemSupport.synchronizeDirectory(staged)
            try fm.moveItem(at: staged, to: folder)
            try FileSystemSupport.synchronizeDirectory(folder.deletingLastPathComponent())
        } catch { try? fm.removeItem(at: staged); throw error }
    }
    static func readPlan(_ folder: URL, master: SymmetricKey, id: UUID) throws -> CrossingPlan {
        let sealed = try BoundedIO.read(folder.appendingPathComponent(planName), limit: planLimit)
        let plan = try JSONDecoder().decode(CrossingPlan.self, from: KeyDerivation.open(sealed, key: key(master, id), aad: planAAD(id)))
        guard plan.id == id, plan.nodes.count <= maximumNodes else { throw FMError.invalidData }
        for (index, node) in plan.nodes.enumerated() {
            if let parent = node.parent { guard parent >= 0, parent < index, plan.nodes[parent].folder else { throw FMError.invalidData } }
            try PathPolicy.filename(node.name)
            guard (0...(1 << 40)).contains(node.size) else { throw FMError.invalidData }
        }
        return plan
    }
    /// Opens the log for appending, after reading every intact record.
    init(folder: URL, master: SymmetricKey, id: UUID, nodeCount: Int, readOnly: Bool = false) throws {
        self.folder = folder; self.id = id; key = Self.key(master, id)
        let url = folder.appendingPathComponent(Self.logName)
        let original = try FileSystemSupport.Stamp(url)
        let input = try JournalInput(url, length: original.length, limit: UInt64(Self.logLimit))
        var offset = 0
        let decoder = JSONDecoder()
        while input.remaining >= 4 {
            let length = try input.length()
            guard length <= input.remaining else { break }
            guard length >= 28, length <= 64 * 1024 else { throw FMError.invalidData }
            let plain = try KeyDerivation.open(input.take(length), key: key, aad: recordAAD(sequence))
            let record = try decoder.decode(Record.self, from: plain)
            guard (0..<nodeCount).contains(record.node) else { throw FMError.invalidData }
            if let value = record.value, !(0...(1 << 40)).contains(value) { throw FMError.invalidData }
            state.apply(record)
            sequence += 1
            offset = input.offset
        }
        try input.handle.close()
        if readOnly { return }
        guard try FileSystemSupport.Stamp(url) == original else { throw FMError.conflict }
        let opened = try FileHandle(forUpdating: url)
        if offset < input.size { try opened.truncate(atOffset: UInt64(offset)) }
        try opened.seek(toOffset: UInt64(offset))
        handle = opened; end = UInt64(offset)
    }
    /// Appends records and makes them durable before returning. A failed append leaves the log
    /// exactly as it was (or unusable, never with records after a torn one).
    func append(_ records: [Record]) throws {
        guard !records.isEmpty else { return }
        try lock.withLock {
            guard let handle else { throw FMError.locked }
            var frame = Data(), next = sequence
            let encoder = JSONEncoder()
            for record in records {
                let sealed = try KeyDerivation.seal(try encoder.encode(record), key: key, aad: recordAAD(next))
                guard sealed.count <= 64 * 1024 else { throw FMError.tooLarge }
                var length = UInt32(sealed.count).littleEndian
                withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
                frame.append(sealed)
                next += 1
            }
            guard end + UInt64(frame.count) <= UInt64(Self.logLimit) else { throw FMError.tooLarge }
            do {
                try handle.write(contentsOf: frame)
                try FileSystemSupport.synchronizeCommit(handle)
            } catch {
                do { try handle.truncate(atOffset: end); try FileSystemSupport.synchronizeCommit(handle); try handle.seek(toOffset: end) }
                catch { try? handle.close(); self.handle = nil }
                throw error
            }
            sequence = next; end += UInt64(frame.count)
            for record in records { state.apply(record) }
        }
    }
    func close() { lock.withLock { try? handle?.close(); handle = nil } }
}

// MARK: The library side

extension VaultStore {
    static let crossingsName = "Transfers"
    /// Chunks between durable checkpoints of a big file (64 MiB).
    nonisolated(unsafe) static var checkpointChunks = 64
    /// Small files are recorded in groups of this many, or once a second.
    static let crossingBatch = 32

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
    public func planIntoVault(_ paths: [String], publicRoot: URL, parent: UUID?, copy: Bool, destination: String) async throws -> UUID {
        let s = try current()
        guard s.inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        var nodes = try await BackgroundWork.run { try Self.scanPublic(paths, root: publicRoot) }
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
            if kind != .folder { annotation.folderArtwork = nil }
            if kind != .video && kind != .audio { annotation.alwaysLoop = nil }
            if !annotation.isEmpty { nodes[index].annotation = annotation }
        }
        guard session === s else { throw FMError.locked }
        guard !nodes.isEmpty else { throw FMError.invalidPath }
        let plan = CrossingPlan(id: UUID(), direction: .intoVault, copy: copy, created: Date(), parent: parent, folder: "", destination: destination, nodes: nodes)
        _ = try crossingsRoot(s, create: true)
        try CrossingJournal.create(plan, in: crossingFolder(plan.id, s), master: s.master)
        return plan.id
    }
    /// Plans decrypting private items (none inside another) into the public `folder`.
    public func planIntoPublic(_ ids: [UUID], folder: String, copy: Bool, destination: String) throws -> UUID {
        let s = try current(), inventory = s.inventory
        try migrateAnnotationsIfNeeded(s)
        if !folder.isEmpty { try PathPolicy.validate(folder) }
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
        let plan = CrossingPlan(id: UUID(), direction: .intoPublic, copy: copy, created: Date(), parent: nil, folder: folder, destination: destination, nodes: nodes)
        _ = try crossingsRoot(s, create: true)
        try CrossingJournal.create(plan, in: crossingFolder(plan.id, s), master: s.master)
        return plan.id
    }
    /// Reads a public tree in depth-first order. Hidden items and links are left out.
    static func scanPublic(_ paths: [String], root: URL) throws -> [CrossingPlan.Node] {
        let fm = FileManager.default
        var nodes: [CrossingPlan.Node] = []
        func visit(_ path: String, name: String, parent: Int?) throws {
            if nodes.count & 255 == 255 { try Task.checkCancellation() }
            guard nodes.count < CrossingJournal.maximumNodes else { throw FMError.tooLarge }
            let url = try PathPolicy.child(path, of: root)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            let modified = attributes[.modificationDate] as? Date, created = attributes[.creationDate] as? Date
            #if os(Linux)
            let identity = PublicFileIdentity.read(url)
            #else
            let identity = PublicFileIdentity(attributes: attributes)
            #endif
            let kind = type == .typeDirectory ? FileKind.folder : FileKind(extension: url.pathExtension)
            var annotation: ItemAnnotation?, thumbnail: Data?, metadataIssue: String?
            do {
                annotation = try ItemAttributes.strictAnnotation(at: url.path, kind: kind)
                thumbnail = try ItemAttributes.strictThumbnail(at: url.path, video: kind == .video, image: kind == .image)?.encoded()
            } catch {
                // Display tolerates malformed metadata; transfer planning must
                // record that it was unreadable rather than treating it as absent.
                metadataIssue = "Item metadata could not be read. " + error.localizedDescription
            }
            if type == .typeDirectory {
                nodes.append(CrossingPlan.Node(parent: parent, name: name, folder: true, modified: modified, created: created, source: path, publicIdentity: identity, target: UUID(),
                                               metadataCaptured: metadataIssue == nil, metadataIssue: metadataIssue, sourceAnnotation: annotation))
                let index = nodes.count - 1
                for child in try fm.contentsOfDirectory(atPath: url.path).sorted() where !child.hasPrefix(".") && (try? PathPolicy.filename(child)) != nil {
                    let childURL = url.appendingPathComponent(child)
                    guard let kind = (try? fm.attributesOfItem(atPath: childURL.path))?[.type] as? FileAttributeType,
                          kind == .typeDirectory || kind == .typeRegular else { continue }
                    try visit(path + "/" + child, name: child, parent: index)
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
            try PathPolicy.validate(path)
            try visit(path, name: (path as NSString).lastPathComponent, parent: nil)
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
                                          firstName: top.first?.name ?? "", topLevelCount: top.count, progress: Self.progress(plan, journal.state)))
        }
        return result.sorted { $0.created < $1.created }
    }
    public func isCrossingRunning(_ id: UUID) -> Bool { activeCrossings.contains(id) }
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
    public func cancelCrossing(_ id: UUID, publicRoot: URL) throws {
        let s = try current()
        guard !activeCrossings.contains(id) else { throw FMError.unsupported("Pause the transfer before cancelling it.") }
        let folder = crossingFolder(id, s)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let plan = try CrossingJournal.readPlan(folder, master: s.master, id: id)
        let journal = try CrossingJournal(folder: folder, master: s.master, id: id, nodeCount: plan.nodes.count)
        // The journal goes only once everything worth keeping is kept; a failure leaves the
        // transfer listed, to be resumed or cancelled again.
        defer { journal.close() }
        try salvageCancelled(plan, journal: journal, folder: folder, publicRoot: publicRoot, s: s)
        journal.close()
        try FileManager.default.removeItem(at: folder)
    }
    private func salvageCancelled(_ plan: CrossingPlan, journal: CrossingJournal, folder: URL, publicRoot: URL, s: Session) throws {
        let fm = FileManager.default
        switch plan.direction {
        case .intoVault:
            // Encrypted files that were moved into the library but not yet recorded, and complete
            // encrypted copies still in the transfer's folder: kept when their source went away
            // meanwhile (they are the only copy now), discarded otherwise.
            var salvage: [Int] = []
            for (index, node) in plan.nodes.enumerated() where !node.folder && !journal.state.done.contains(index) {
                guard let target = node.target, s.inventory[target] == nil else { continue }
                let blob = Self.blob(target, in: s.directory)
                let source = try node.source.map { try PathPolicy.child($0, of: publicRoot) }
                let stamp = try source.flatMap { try FileSystemSupport.Stamp.existing($0) }
                func sourceMatches(_ candidate: URL) throws -> Bool {
                    guard let source, let stamp else { return false }
                    return try Self.matchPlaintext(source, stamp: stamp, to: candidate, master: s.master, id: target)
                }
                if fm.fileExists(atPath: blob.path) {
                    if try sourceMatches(blob) { try fm.removeItem(at: blob) }
                    else { salvage.append(index) }
                    continue
                }
                let partial = folder.appendingPathComponent(target.uuidString.lowercased() + ".dat")
                if fm.fileExists(atPath: partial.path), try Self.completeBlob(partial, master: s.master, id: target), try !sourceMatches(partial) {
                    try beginBlobChanges(s)
                    try fm.moveItem(at: partial, to: blob)
                    salvage.append(index)
                }
            }
            if !salvage.isEmpty { try recordArrivals(salvage, plan: plan, s: s, anywhere: true) }
        case .intoPublic:
            // A complete decrypted copy whose private original went away meanwhile is published:
            // at its journaled path, or else beside the transfer's destination.
            for (index, node) in plan.nodes.enumerated() where !node.folder && !journal.state.done.contains(index) {
                let part = folder.appendingPathComponent("\(index).part")
                guard fm.fileExists(atPath: part.path), let source = node.sourceID, let storage = node.storage,
                      try FileSystemSupport.Stamp(part).length == UInt64(node.size) else { continue }
                let original = Self.blob(storage, in: s.directory)
                if s.inventory[source]?.storageID == storage, try FileSystemSupport.Stamp.existing(original) != nil,
                   try Self.completeBlob(original, master: s.master, id: storage) { continue }
                let path = journal.state.publishing[index] ?? Self.join(plan.folder, node.name)
                let destination = try PathPolicy.child(path, of: publicRoot)
                let directory = destination.deletingLastPathComponent()
                try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let free = (try? Self.freePublicName(destination.lastPathComponent, in: directory, folder: false)) ?? destination.lastPathComponent
                try fm.moveItem(at: part, to: directory.appendingPathComponent(free))
                try FileSystemSupport.synchronizeDirectory(directory)
                try FileSystemSupport.synchronizeDirectory(folder)
            }
        }
    }

    // MARK: Running

    /// Runs a crossing until it finishes, is cancelled (Pause) or the library locks. A paused or
    /// interrupted crossing keeps its journal and continues from its last durable step.
    public func runCrossing(_ id: UUID, publicRoot: URL, progress: @escaping @Sendable (CrossingProgress) -> Void = { _ in }) async throws -> CrossingResult {
        try await runCrossing(id, publicRoot: publicRoot, progress: progress, fault: nil)
    }
    func runCrossing(_ id: UUID, publicRoot: URL, progress: @escaping @Sendable (CrossingProgress) -> Void, fault: CrossingFault?) async throws -> CrossingResult {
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
        case .intoPublic: result = try await runIntoPublic(run, s)
        }
        run.publish(force: true)
        try run.hit("finish")
        journal.close()
        try? FileManager.default.removeItem(at: folder)
        return result
    }

    // MARK: Into the private library

    private func runIntoVault(_ run: CrossingRun, _ s: Session) async throws -> CrossingResult {
        let plan = run.plan, fm = FileManager.default
        guard s.inventory.isLiveFolder(plan.parent) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        var arrived: [Int] = [], lastFlush = ProcessInfo.processInfo.systemUptime
        var result = CrossingResult()
        func flush() async throws {
            guard !arrived.isEmpty else { return }
            guard session === s else { throw FMError.locked }
            try run.hit("commit")
            try recordArrivals(arrived.filter { plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }, plan: plan, s: s)
            try run.hit("committed")
            try await finishArrivals(arrived, run: run, s: s, result: &result)
            arrived.removeAll(); lastFlush = ProcessInfo.processInfo.systemUptime
        }
        for (index, node) in plan.nodes.enumerated() where !node.folder {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            if run.journal.state.done.contains(index) || run.journal.state.failed[index] != nil { continue }
            guard let target = node.target, let path = node.source else { continue }
            run.current(node.name)
            if s.inventory[target] != nil || fm.fileExists(atPath: Self.blob(target, in: s.directory).path) {
                // Recorded, or moved into the library just before an interruption.
                let blob = Self.blob(target, in: s.directory)
                let master = s.master
                let valid = try await BackgroundWork.run { try Self.completeBlob(blob, master: master, id: target) }
                guard session === s else { throw FMError.locked }
                try Task.checkCancellation()
                guard valid, s.inventory[target].map({ $0.storageID == target }) ?? true else { throw FMError.invalidData }
                arrived.append(index)
            } else {
                do {
                    try await encryptNode(index, node: node, target: target, path: path, run: run, s: s)
                    arrived.append(index)
                } catch let error where Self.itemProblem(error) {
                    try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
                    run.finished(index); run.publish(force: true)
                    continue
                }
            }
            if arrived.count >= Self.crossingBatch || ProcessInfo.processInfo.systemUptime - lastFlush >= 1 || node.size >= 16 * 1_048_576 { try await flush() }
        }
        try await flush()
        guard session === s else { throw FMError.locked }
        // Folders that hold nothing (or only failed files) still arrive.
        let folders = plan.nodes.indices.filter { plan.nodes[$0].folder && plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }
        if !folders.isEmpty { try recordArrivals(folders, plan: plan, s: s) }
        if !plan.copy {
            // Source folders are removed once they hold nothing but what a computer leaves behind.
            for node in plan.nodes.reversed() where node.folder {
                guard let path = node.source, let url = try? PathPolicy.child(path, of: run.publicRoot),
                      node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(url) else { continue }
                guard Self.publicMetadataMatches(node, url: url) else {
                    result.failures.append(ItemFailure(name: node.name, message: "Folder metadata changed or could not be verified; the original folder was kept."))
                    continue
                }
                if Self.removeIfEmpty(url), node.parent == nil { result.removedSources.append(path) }
            }
        }
        if plan.copy {
            for node in plan.nodes where node.folder && node.metadataCaptured != true {
                result.failures.append(ItemFailure(name: node.name, message: node.metadataIssue ?? "Folder metadata could not be verified."))
            }
        }
        for node in plan.nodes where node.parent == nil {
            if let target = node.target, s.inventory[target] != nil { result.vaultItems.append(target) }
        }
        result.failures = Self.journaledFailures(run) + result.failures
        return result
    }

    /// Encrypts one public file into the crossing's folder, continuing from its last checkpoint,
    /// verifies every record, then moves it into the library (a rename; recorded at the next flush).
    private func encryptNode(_ index: Int, node: CrossingPlan.Node, target: UUID, path: String, run: CrossingRun, s: Session) async throws {
        let fm = FileManager.default
        let source = try PathPolicy.child(path, of: run.publicRoot)
        guard let attributes = try? fm.attributesOfItem(atPath: source.path), attributes[.type] as? FileAttributeType == .typeRegular else {
            throw CrossingItemError.sourceMissing
        }
        guard node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source) else {
            throw CrossingItemError.sourceChanged
        }
        let stamp = try FileSystemSupport.Stamp(source)
        let size = Int64(stamp.length), modified = stamp.modified
        guard size <= 1 << 40 else { throw FMError.tooLarge }
        let expected = run.journal.state.changed[index] ?? (node.size, node.modified)
        if size != expected.size || !Self.sameDate(modified, expected.modified) {
            // Edited since it was planned (or since the last attempt): start this file again.
            try run.journal.append([.init(kind: .changed, node: index, value: size, date: modified)])
            run.changed(index, from: expected.size, to: size)
        }
        let partial = run.folder.appendingPathComponent(target.uuidString.lowercased() + ".dat")
        let durable = run.journal.state.bytes[index] ?? 0
        let keys = try blobKeys(target)
        let master = s.master, journal = run.journal
        let opened: OpenedWriter? = size > 0 ? try Self.openWriter(partial, keys: keys, size: UInt64(size), durable: durable) : nil
        if let opened { transferCredentials.removeAll { $0.value == nil }; transferCredentials.append(WeakTransferCredential(opened.writer)) }
        defer { if let opened { opened.writer.revoke(); transferCredentials.removeAll { $0.value == nil || $0.value === opened.writer } } }
        let checkpoint = opened?.resumeChunk ?? 0
        try await BackgroundWork.run {
            if let writer = opened?.writer {
                // Authenticate each saved chunk AND compare it with the current
                // source. Same-size/same-date external edits must not make a hybrid file.
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                var resumeAt = 0
                while resumeAt < checkpoint {
                    try Task.checkCancellation()
                    guard let saved = try writer.read(chunk: resumeAt),
                          try BoundedIO.readUpTo(input, count: saved.count) == saved else { break }
                    resumeAt += 1
                }
                run.advance(0, node: index, at: Int64(resumeAt) * Int64(CryptoBlobWriter.chunkSize))
                try input.seek(toOffset: UInt64(resumeAt) * UInt64(CryptoBlobWriter.chunkSize))
                var sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
                for chunk in resumeAt..<writer.chunks {
                    try Task.checkCancellation()
                    let length = writer.length(of: chunk)
                    let plain = try BoundedIO.readUpTo(input, count: length)
                    guard plain.count == length else { throw CrossingItemError.sourceChanged }
                    try writer.write(chunk: chunk, plain)
                    run.advance(Int64(length), node: index, at: Int64(chunk) * Int64(CryptoBlobWriter.chunkSize) + Int64(length))
                    try run.hit("chunk")
                    sinceCheckpoint += 1
                    if chunk + 1 < writer.chunks, sinceCheckpoint >= Self.checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                        try writer.synchronize()
                        try run.hit("checkpoint")
                        try journal.append([.init(kind: .bytes, node: index, value: Int64(chunk + 1) * Int64(CryptoBlobWriter.chunkSize))])
                        sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
                    }
                }
                guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw CrossingItemError.sourceChanged }
                try writer.synchronize()
            } else {
                try? FileManager.default.removeItem(at: partial)
                try CryptoReader.write(data: Data(), to: partial, master: master, id: target)
            }
            guard try FileSystemSupport.Stamp(source) == stamp else { throw CrossingItemError.sourceChanged }
            // A copy must be internally consistent as well as authenticated.
            // Compare the final plaintext for a copy; a move compares again
            // immediately before retirement, after inventory publication.
            if run.plan.copy {
                guard try Self.matchPlaintext(source, stamp: stamp, to: partial, master: master, id: target) else {
                    throw CrossingItemError.sourceChanged
                }
                return
            }
            // Every record must open before the file may stand in for its source.
            let reader = try CryptoReader(url: partial, master: master, expectedID: target)
            defer { reader.revoke() }
            guard reader.size == UInt64(size) else { throw FMError.invalidData }
            var offset: UInt64 = 0
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { throw FMError.invalidData }
                offset += UInt64(piece.count)
            }
        }
        guard session === s else { throw FMError.locked }
        try beginBlobChanges(s)
        try run.hit("adopt")
        try fm.moveItem(at: partial, to: Self.blob(target, in: s.directory))
        try run.hit("adopted")
    }
    private struct OpenedWriter: @unchecked Sendable { let writer: CryptoBlobWriter; let resumeChunk: Int }
    /// The partial file of a big file, reopened at its last durable checkpoint when that checkpoint
    /// still reads back, or started again.
    private static func openWriter(_ url: URL, keys: CryptoBlobKeys, size: UInt64, durable: Int64) throws -> OpenedWriter {
        let chunk = Int64(CryptoBlobWriter.chunkSize)
        let resume = Int(max(0, durable) / chunk)
        if resume > 0, FileManager.default.fileExists(atPath: url.path), let writer = try? CryptoBlobWriter(url: url, keys: keys, size: size, create: false) {
            if resume <= writer.chunks { return OpenedWriter(writer: writer, resumeChunk: resume) }
            writer.revoke()
        }
        return OpenedWriter(writer: try CryptoBlobWriter(url: url, keys: keys, size: size, create: true), resumeChunk: 0)
    }

    /// Records arrived nodes (files whose data is in the library, and folders) with the folders
    /// above them, in one change. Top-level names are made unique against the destination. With
    /// `anywhere` (salvage), a destination that is gone is replaced by the top level.
    private func recordArrivals(_ indices: [Int], plan: CrossingPlan, s: Session, anywhere: Bool = false) throws {
        guard !indices.isEmpty else { return }
        let inventory = s.inventory
        let destination = anywhere && !inventory.isLiveFolder(plan.parent) ? nil : plan.parent
        var upserts: [LibraryItem] = [], planned: [UUID: Int] = [:], taken: [UUID?: Set<String>] = [:]
        func parentID(_ node: CrossingPlan.Node) -> UUID? { node.parent.flatMap { plan.nodes[$0].target } ?? (node.parent == nil ? destination : nil) }
        func place(_ index: Int) throws {
            let node = plan.nodes[index]
            guard let target = node.target, inventory[target] == nil, planned[target] == nil else { return }
            if let parent = node.parent { try place(parent) }
            let parent = parentID(node)
            var item = LibraryItem(id: target, parent: parent, name: node.name, folder: node.folder)
            item.name = try FileNaming.unique(node.name, folder: node.folder) {
                let key = FileNaming.key($0)
                return taken[parent]?.contains(key) == true || inventory.owner(ofName: key, in: parent) != nil
            }
            taken[parent, default: []].insert(FileNaming.key(item.name))
            if let modified = node.modified, modified.timeIntervalSinceReferenceDate.isFinite { item.modified = modified }
            item.created = node.created.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } ?? item.modified
            item.thumbnail = node.thumbnailData.flatMap(ThumbnailChoice.init(encoded:))
            item.annotation = node.annotation
            if !node.folder {
                let blob = Self.blob(target, in: s.directory)
                let reader = try CryptoReader(url: blob, master: s.master, expectedID: target)
                item.size = Int64(reader.size); reader.revoke()
            }
            planned[target] = upserts.count; upserts.append(item)
        }
        guard inventory.isLiveFolder(destination) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        for index in indices { try place(index) }
        try commit(InventoryChange(upserts: upserts))
    }
    /// After their records are durable: a move removes each source that is still the file that
    /// was encrypted; then the nodes are marked done.
    private func finishArrivals(_ indices: [Int], run: CrossingRun, s: Session, result: inout CrossingResult) async throws {
        let plan = run.plan, fm = FileManager.default
        var records: [CrossingJournal.Record] = []
        for index in indices {
            let node = plan.nodes[index]
            guard let target = node.target, s.inventory[target] != nil else { continue }
            if node.metadataCaptured != true {
                records.append(.init(kind: .failed, node: index, text: (node.metadataIssue ?? "Item metadata could not be verified.") + (plan.copy ? " Media was copied." : " Media was copied and the original was kept.")))
                run.finished(index); continue
            }
            if !plan.copy, let path = node.source {
                let source = try PathPolicy.child(path, of: run.publicRoot)
                if let stamp = try FileSystemSupport.Stamp.existing(source) {
                    guard node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source) else {
                        records.append(.init(kind: .failed, node: index, text: "A different original now occupies this path and was kept."))
                        run.finished(index); continue
                    }
                    let blob = Self.blob(target, in: s.directory), master = s.master
                    let blobStamp = try FileSystemSupport.Stamp(blob)
                    run.current("Verifying " + node.name)
                    try run.hit("removeSource")
                    let verified = try await BackgroundWork.run {
                        try Self.matchPlaintext(source, stamp: stamp, to: blob, master: master, id: target)
                    }
                    guard session === s else { throw FMError.locked }
                    try Task.checkCancellation()
                    // Check again after suspension and immediately before deletion.
                    // A new item at an old path, or modified source, is never retired.
                    if let final = try FileSystemSupport.Stamp.existing(source), verified,
                       final == stamp, (try? FileSystemSupport.Stamp(blob)) == blobStamp,
                       node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source),
                       Self.publicMetadataMatches(node, url: source),
                       s.inventory[target]?.storageID == target {
                        do {
                            try fm.removeItem(at: source)
                            try FileSystemSupport.synchronizeDirectory(source.deletingLastPathComponent())
                            if node.parent == nil { result.removedSources.append(path) }
                        } catch {
                            records.append(.init(kind: .failed, node: index, text: "Copied into the private library, but the original could not be removed."))
                            run.finished(index); continue
                        }
                    } else {
                        records.append(.init(kind: .failed, node: index, text: "The original no longer matched the authenticated copy and was kept."))
                        run.finished(index); continue
                    }
                }
            }
            records.append(.init(kind: .done, node: index))
            run.finished(index)
        }
        try run.hit("done")
        try run.journal.append(records)
        run.publish(force: false)
    }

    /// Compare the current public bytes with the authenticated vault copy in bounded
    /// chunks. This is deliberately required before irreversible source retirement.
    static func matchPlaintext(_ source: URL, stamp: FileSystemSupport.Stamp, to blob: URL, master: SymmetricKey, id: UUID) throws -> Bool {
        guard try FileSystemSupport.Stamp(source) == stamp else { return false }
        let blobStamp = try FileSystemSupport.Stamp(blob)
        let reader = try CryptoReader(url: blob, master: master, expectedID: id)
        defer { reader.revoke() }
        guard reader.size == stamp.length else { return false }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var offset: UInt64 = 0
        while offset < reader.size {
            try Task.checkCancellation()
            let expected = try reader.read(offset: offset, count: CryptoReader.chunkSize)
            guard !expected.isEmpty, try BoundedIO.readUpTo(handle, count: expected.count) == expected else { return false }
            offset += UInt64(expected.count)
        }
        guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { return false }
        return try FileSystemSupport.Stamp(source) == stamp && FileSystemSupport.Stamp(blob) == blobStamp
    }

    // MARK: Into the public area

    private func runIntoPublic(_ run: CrossingRun, _ s: Session) async throws -> CrossingResult {
        let plan = run.plan, fm = FileManager.default
        var result = CrossingResult()
        // Decrypted files waiting for their names, then for their originals to be removed.
        var ready: [(index: Int, directory: String, digest: String)] = [], published: [Int] = []
        var readyBytes: Int64 = 0, lastFlush = ProcessInfo.processInfo.systemUptime
        var directories: [Int: String] = [:]
        var folderIDs: [Int: PublicFileIdentity] = [:], unverified = Set<Int>()
        var folderReceipts: [CrossingJournal.Record] = []
        func flushFolderReceipts() throws {
            guard !folderReceipts.isEmpty else { return }
            try run.journal.append(folderReceipts)
            folderReceipts.removeAll(keepingCapacity: true)
        }
        func folderIdentity(_ url: URL) throws -> PublicFileIdentity {
            try FileSystemSupport.requireDirectory(url)
            guard let id = PublicFileIdentity.read(url) else { throw FMError.conflict }
            return id
        }
        /// Cache newly created folders by identity, and retain this proof across
        /// pauses for moves. A name left behind without a receipt is ambiguous:
        /// it can still be shown, but must not justify deleting the private folder.
        func directory(of index: Int) throws -> String {
            if let known = directories[index] { return known }
            let node = plan.nodes[index]
            let path: String
            if let parent = node.parent { path = try directory(of: parent) + "/" + node.name }
            else if let named = run.journal.state.named[index],
                    run.journal.state.folderIdentities[index] != nil || Self.isDirectoryOrMissing(named, root: run.publicRoot) { path = named }
            else {
                let base = try Self.publicURL(plan.folder, root: run.publicRoot)
                let name = try Self.freePublicName(node.name, in: base, folder: true)
                path = Self.join(plan.folder, name)
                try run.journal.append([.init(kind: .named, node: index, text: path)])
                try run.hit("named")
            }
            let url = try PathPolicy.child(path, of: run.publicRoot)
            let prior = run.journal.state.folderIdentities[index]
            let existed = fm.fileExists(atPath: url.path)
            if !existed {
                // A previously published directory disappeared outside the app.
                // Never silently attach an old move to a new object at its name.
                guard prior == nil else { throw FMError.conflict }
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            }
            let identity = try folderIdentity(url)
            if let prior {
                guard prior == identity, run.journal.state.named[index] == path else { throw FMError.conflict }
            } else if !plan.copy {
                if existed || node.parent.map({ unverified.contains($0) }) == true {
                    unverified.insert(index)
                } else {
                    folderReceipts.append(.init(kind: .named, node: index, text: path, folderIdentity: identity))
                    if folderReceipts.count >= Self.crossingBatch { try flushFolderReceipts() }
                }
            }
            directories[index] = path; folderIDs[index] = identity
            return path
        }
        func verifiedDirectory(_ index: Int) throws -> URL {
            guard let path = directories[index], let expected = folderIDs[index] else { throw FMError.invalidData }
            let url = try PathPolicy.child(path, of: run.publicRoot)
            guard try folderIdentity(url) == expected else { throw FMError.conflict }
            return url
        }
        func publishReady() throws {
            guard !ready.isEmpty else { return }
            var records: [CrossingJournal.Record] = [], paths: [(index: Int, path: String)] = []
            var chosen: [String: Set<String>] = [:]
            for entry in ready {
                let folder = try Self.publicURL(entry.directory, root: run.publicRoot)
                var names = chosen[entry.directory] ?? []
                let name = try FileNaming.unique(plan.nodes[entry.index].name, folder: false) { candidate in
                    names.contains(FileNaming.key(candidate)) || fm.fileExists(atPath: folder.appendingPathComponent(candidate).path)
                }
                names.insert(FileNaming.key(name)); chosen[entry.directory] = names
                let path = Self.join(entry.directory, name)
                let part = run.folder.appendingPathComponent("\(entry.index).part")
                let stamp = try FileSystemSupport.Stamp(part)
                records.append(.init(kind: .publishing, node: entry.index, text: path, date: stamp.modified, inode: stamp.inode, digest: entry.digest))
                paths.append((entry.index, path))
            }
            try run.hit("publishing")
            try run.journal.append(records)
            for entry in paths {
                try run.hit("rename")
                try Self.finishPublishing(entry.index, path: entry.path, run: run)
                published.append(entry.index)
            }
            ready.removeAll(); readyBytes = 0
        }
        func flush() async throws {
            try publishReady()
            guard !published.isEmpty else { return }
            guard session === s else { throw FMError.locked }
            try await finishPublished(published, run: run, s: s)
            published.removeAll(); lastFlush = ProcessInfo.processInfo.systemUptime
        }
        for (index, node) in plan.nodes.enumerated() where !node.folder {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            if run.journal.state.done.contains(index) || run.journal.state.failed[index] != nil { continue }
            run.current(node.name)
            if let path = run.journal.state.publishing[index] {
                // Named before an interruption: finish the rename (it may have happened already).
                try Self.finishPublishing(index, path: path, run: run)
                published.append(index)
            } else {
                do {
                    let folder = try node.parent.map { try directory(of: $0) } ?? plan.folder
                    let part = run.folder.appendingPathComponent("\(index).part")
                    let original = node.storage.map { Self.blob($0, in: s.directory) }
                    let retained = node.sourceID.flatMap { s.inventory[$0] }?.storageID == node.storage
                    let originalExists = try original.map { try FileSystemSupport.Stamp.existing($0) != nil } ?? false
                    let digest: String
                    if (!retained || !originalExists), let partial = try FileSystemSupport.Stamp.existing(part) {
                        // A private revision can disappear while a transfer is
                        // paused. Keep the already complete decrypted draft
                        // instead of failing the node and erasing its only copy.
                        guard partial.length == UInt64(node.size) else {
                            throw CrossingRecoveryError.incompleteOriginal
                        }
                        let checksum = try await BackgroundWork.run { try Checksum.digests(of: part, kinds: [.sha256])[.sha256] }
                        guard session === s else { throw FMError.locked }
                        guard let checksum, try FileSystemSupport.Stamp(part) == partial else { throw CrossingRecoveryError.unverifiedOriginal }
                        let output = try FileHandle(forUpdating: part)
                        defer { try? output.close() }
                        try FileSystemSupport.synchronizeCommit(output)
                        try output.close()
                        digest = checksum
                    } else {
                        digest = try await decryptNode(index, node: node, run: run, s: s)
                    }
                    ready.append((index, folder, digest)); readyBytes += node.size
                } catch let error where Self.itemProblem(error) {
                    let part = run.folder.appendingPathComponent("\(index).part")
                    if let stamp = try FileSystemSupport.Stamp.existing(part), stamp.length == UInt64(node.size),
                       (error as? FMError) == .invalidData || error is CryptoKitError {
                        // The ciphertext may have become damaged after this
                        // draft was completed. Don't erase it on a failed retry.
                        throw CrossingRecoveryError.unverifiedOriginal
                    }
                    try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
                    run.finished(index); run.publish(force: true)
                    continue
                }
            }
            if ready.count + published.count >= Self.crossingBatch || readyBytes >= 64 * 1_048_576 || ProcessInfo.processInfo.systemUptime - lastFlush >= 1 { try await flush() }
        }
        try await flush()
        guard session === s else { throw FMError.locked }
        var directoryFences = Set<String>()
        for index in plan.nodes.indices where plan.nodes[index].folder {
            try Task.checkCancellation()
            _ = try directory(of: index)
            let url = try verifiedDirectory(index)
            directoryFences.insert(url.deletingLastPathComponent().path)
        }
        try flushFolderReceipts()
        // All files now have their final collision-resolved paths. Convert a
        // folder's artwork reference only when that media crossed with it.
        let originalIndices = Dictionary(plan.nodes.enumerated().compactMap { index, node in node.sourceID.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
        var copiedFolderMetadata: [Int: ItemAnnotation] = [:]
        for (index, node) in plan.nodes.enumerated() where node.folder {
            try Task.checkCancellation()
            guard !unverified.contains(index), var annotation = node.annotation else { continue }
            if var artwork = annotation.folderArtwork {
                if let source = artwork.source.item, let member = originalIndices[source],
                   run.journal.state.done.contains(member), let destination = run.journal.state.publishing[member],
                   let url = try? PathPolicy.child(destination, of: run.publicRoot),
                   let stamp = try? FileSystemSupport.Stamp(url),
                   let (inode, modified) = run.journal.state.publishedIdentity[member],
                   stamp.inode == inode, stamp.modified == modified, stamp.length == UInt64(plan.nodes[member].size),
                   [.image, .video].contains(FileKind(extension: url.pathExtension)),
                   let identity = PublicFileIdentity.read(url) {
                    artwork.source = PlaylistReference(path: destination, identity: identity); annotation.folderArtwork = artwork
                } else { annotation.folderArtwork = nil }
            }
            if !annotation.isEmpty {
                let url = try verifiedDirectory(index)
                let prior = try ItemAttributes.strictAnnotation(at: url.path, kind: .folder)
                copiedFolderMetadata[index] = annotation
                if prior != annotation {
                    guard prior == nil else { throw FMError.conflict }
                    try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false, kind: .folder), at: url.path)
                    directoryFences.insert(url.path)
                }
            }
        }
        // finishPublished fences parents of regular files only. Empty folders
        // (including empty siblings created after the final file batch) need
        // their own parent entry to be durable before we retire a private name.
        if !directoryFences.isEmpty { try run.hit("folderFences") }
        for path in directoryFences {
            try Task.checkCancellation()
            try FileSystemSupport.synchronizeDirectory(URL(fileURLWithPath: path, isDirectory: true))
        }
        if !plan.copy {
            for index in plan.nodes.indices.reversed() where plan.nodes[index].folder {
                let node = plan.nodes[index]
                guard let id = node.sourceID, let item = s.inventory[id],
                      Self.privateMetadataMatches(node, item: item), s.inventory.childIDs(of: id).isEmpty else { continue }
                if unverified.contains(index) {
                    result.failures.append(ItemFailure(name: node.name, message: "The destination folder could not be identified. The private folder was kept."))
                    continue
                }
                try run.hit("removeFolder")
                try Task.checkCancellation()
                let url = try verifiedDirectory(index)
                if let expected = copiedFolderMetadata[index],
                   try ItemAttributes.strictAnnotation(at: url.path, kind: .folder) != expected { throw FMError.conflict }
                try deletePermanently([id])
            }
        }
        for (index, node) in plan.nodes.enumerated() where node.parent == nil {
            if node.folder { if let path = directories[index] { result.publicPaths.append(path) } }
            else if run.journal.state.done.contains(index), let path = run.journal.state.publishing[index] { result.publicPaths.append(path) }
        }
        result.failures = Self.journaledFailures(run) + result.failures
        return result
    }

    /// Decrypts one private file into the crossing's folder, continuing from its last checkpoint.
    private func decryptNode(_ index: Int, node: CrossingPlan.Node, run: CrossingRun, s: Session) async throws -> String {
        guard let id = node.sourceID, let storage = node.storage, let item = s.inventory[id], !item.folder, item.storageID == storage else {
            throw CrossingItemError.sourceMissing
        }
        let blob = Self.blob(storage, in: s.directory), master = s.master, journal = run.journal
        let partial = run.folder.appendingPathComponent("\(index).part")
        let durable = run.journal.state.bytes[index] ?? 0
        let reader = try CryptoReader(url: blob, master: master, expectedID: storage)
        readersForCrossing(reader)
        defer { releaseCrossingReader(reader) }
        guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
        let digest = try await BackgroundWork.run {
            let fm = FileManager.default
            if durable == 0 || !fm.fileExists(atPath: partial.path) { try? fm.removeItem(at: partial); guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidPath } }
            let output = try FileHandle(forUpdating: partial)
            defer { try? output.close() }
            let existing = try output.seekToEnd()
            let available = min(existing, UInt64(max(0, durable)), reader.size)
            let checkpoint = available - available % UInt64(CryptoReader.chunkSize)
            var offset: UInt64 = 0
            var hash = SHA256()
            try output.seek(toOffset: 0)
            // The partial plaintext lives on disk specifically so a paused transfer
            // can resume. Verify its prefix before trusting any of those bytes.
            while offset < checkpoint {
                try Task.checkCancellation()
                let expected = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                let actual = try BoundedIO.readUpTo(output, count: expected.count)
                guard actual == expected else { break }
                hash.update(data: expected)
                offset += UInt64(expected.count)
            }
            run.advance(0, node: index, at: Int64(offset))
            if existing != offset { try output.truncate(atOffset: offset) }
            try output.seek(toOffset: offset)
            var sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { throw FMError.invalidData }
                try output.write(contentsOf: piece)
                hash.update(data: piece)
                offset += UInt64(piece.count)
                run.advance(Int64(piece.count), node: index, at: Int64(offset))
                try run.hit("chunk")
                sinceCheckpoint += 1
                if offset < reader.size, sinceCheckpoint >= Self.checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                    try output.synchronize()
                    try run.hit("checkpoint")
                    try journal.append([.init(kind: .bytes, node: index, value: Int64(offset))])
                    sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
                }
            }
            guard try output.seekToEnd() == reader.size else { throw FMError.invalidData }
            var dates: [FileAttributeKey: Any] = [:]
            if let modified = node.modified, modified.timeIntervalSinceReferenceDate.isFinite { dates[.modificationDate] = modified }
            if let created = node.created, created.timeIntervalSinceReferenceDate.isFinite { dates[.creationDate] = created }
            if !dates.isEmpty { try? fm.setAttributes(dates, ofItemAtPath: partial.path) }
            if let bytes = node.thumbnailData, ThumbnailChoice(encoded: bytes) != nil {
                try ItemAttributes.set(ItemAttributes.thumbnail, bytes, at: partial.path)
            }
            if var annotation = node.annotation {
                annotation.folderArtwork = nil // non-folder files have no folder cover
                if !annotation.isEmpty {
                    try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false, kind: item.kind), at: partial.path)
                }
            }
            // Attribute writes belong to the eventual permanent file; flush
            // them before the journal records publication.
            try output.synchronize()
            try output.close()
            return Checksum.hex(hash.finalize())
        }
        guard session === s else { throw FMError.locked }
        return digest
    }
    private func readersForCrossing(_ reader: CryptoReader) { crossingReaders.append(reader) }
    private func releaseCrossingReader(_ reader: CryptoReader) { reader.revoke(); crossingReaders.removeAll { $0 === reader } }

    /// Renames a decrypted file to its journaled path. Done already when the partial file is gone.
    private static func finishPublishing(_ index: Int, path: String, run: CrossingRun) throws {
        let fm = FileManager.default
        let part = run.folder.appendingPathComponent("\(index).part")
        guard fm.fileExists(atPath: part.path) else { return }
        var destination = try PathPolicy.child(path, of: run.publicRoot)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            // Something took the name after it was chosen: choose again, journaled first.
            let name = try freePublicName(destination.lastPathComponent, in: destination.deletingLastPathComponent(), folder: false)
            let again = join(parentPath(path), name)
            try run.journal.append([.init(kind: .publishing, node: index, text: again)])
            destination = try PathPolicy.child(again, of: run.publicRoot)
        }
        try fm.moveItem(at: part, to: destination)
    }
    /// Verify every published copy (including Copy, not merely Move). Journal
    /// failures durably, so a second interruption cannot turn a failed copy
    /// into a successful result or remove an unrelated source.
    private func finishPublished(_ indices: [Int], run: CrossingRun, s: Session) async throws {
        let plan = run.plan
        var verified: [(index: Int, url: URL, stamp: FileSystemSupport.Stamp)] = []
        var failures: [Int: String] = [:]
        for index in indices {
            let node = plan.nodes[index]
            guard let path = run.journal.state.publishing[index],
                  let url = try? PathPolicy.child(path, of: run.publicRoot),
                  let stamp = try? FileSystemSupport.Stamp(url),
                  let (inode, modified) = run.journal.state.publishedIdentity[index],
                  stamp.inode == inode, stamp.modified == modified, stamp.length == UInt64(node.size) else {
                failures[index] = "The decrypted copy changed or was removed. Any private original was kept."
                continue
            }
            run.current("Verifying " + node.name)
            let expected = run.journal.state.publishedDigest[index]
            let master = s.master
            let source = node.storage.map { Self.blob($0, in: s.directory) }
            let valid: Bool
            do {
                valid = try await BackgroundWork.run {
                    let digest: String
                    if let expected { digest = expected }
                    else if let source, let storage = node.storage {
                        let reader = try CryptoReader(url: source, master: master, expectedID: storage)
                        defer { reader.revoke() }
                        var sha = SHA256(), offset: UInt64 = 0
                        while offset < reader.size {
                            try Task.checkCancellation()
                            let bytes = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                            guard !bytes.isEmpty else { return false }
                            sha.update(data: bytes); offset += UInt64(bytes.count)
                        }
                        digest = Checksum.hex(sha.finalize())
                    } else { return false }
                    guard try FileSystemSupport.Stamp(url) == stamp else { return false }
                    let actual = try Checksum.digests(of: url, kinds: [.sha256])[.sha256]
                    let after = try FileSystemSupport.Stamp(url)
                    return actual == digest && after == stamp
                }
            } catch {
                if Self.itemProblem(error) { valid = false } else { throw error }
            }
            guard session === s else { throw FMError.locked }
            if valid { verified.append((index, url, stamp)) }
            else { failures[index] = "The decrypted copy did not match its authenticated source. Any private original was kept." }
        }
        if !verified.isEmpty {
            // Persist newly published directory entries for both copies and moves
            // before claiming completion (or retiring an encrypted original).
            var directories = Set<URL>()
            let root = run.publicRoot.resolvingSymlinksInPath().standardizedFileURL
            for file in verified {
                var directory = file.url.deletingLastPathComponent().standardizedFileURL
                while directory.path == root.path || directory.path.hasPrefix(root.path + "/") {
                    directories.insert(directory)
                    if directory.path == root.path { break }
                    directory = directory.deletingLastPathComponent()
                }
            }
            for directory in directories { try FileSystemSupport.synchronizeDirectory(directory) }
            if !plan.copy { try run.hit("removeVault") }
            var removals: [UUID] = []
            for file in verified {
                let node = plan.nodes[file.index]
                // A restarted job has a fresh ctime snapshot. Files may have
                // edited only the xattrs: the payload, inode and mtime could
                // all still match. Never retire the sole original note or cover.
                guard Self.publishedFileMetadataMatches(node, at: file.url) else {
                    failures[file.index] = "The public copy’s thumbnail or details changed or could not be verified. Any private original was kept."
                    continue
                }
                guard (try? FileSystemSupport.Stamp(file.url)) == file.stamp else {
                    failures[file.index] = "The destination changed. Any private original was kept."
                    continue
                }
                if !plan.copy, let id = node.sourceID, let item = s.inventory[id] {
                    guard item.storageID == node.storage, Self.privateMetadataMatches(node, item: item) else {
                        failures[file.index] = "The private source or its metadata changed and was kept."
                        continue
                    }
                    removals.append(id)
                }
            }
            if !removals.isEmpty { try deletePermanently(removals) }
        }
        try run.hit("done")
        try run.journal.append(indices.map { index in
            if let reason = failures[index] { return .init(kind: .failed, node: index, text: reason) }
            return .init(kind: .done, node: index)
        })
        for index in indices { run.finished(index) }
        run.publish(force: false)
    }

    // MARK: Helpers

    /// Check only metadata the transfer promised to preserve. Ordinary files
    /// do not pay for any xattr reads, and a newer public edit is never undone.
    private static func publishedFileMetadataMatches(_ node: CrossingPlan.Node, at url: URL) -> Bool {
        do {
            if let expected = node.thumbnailData,
               try ItemAttributes.strictGet(ItemAttributes.thumbnail, at: url.path) != expected { return false }
            if var expected = node.annotation {
                expected.folderArtwork = nil  // Same projection as decryptNode.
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
    static func completeBlob(_ url: URL, master: SymmetricKey, id: UUID) throws -> Bool {
        do {
            let reader = try CryptoReader(url: url, master: master, expectedID: id)
            defer { reader.revoke() }
            var offset: UInt64 = 0
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { return false }
                offset += UInt64(piece.count)
            }
            return true
        } catch FMError.invalidData { return false }
        catch CryptoKitError.authenticationFailure { return false }
        catch let error as CryptoKitError {
            #if !canImport(CryptoKit)
            if case .underlyingCoreCryptoError = error { return false }
            #endif
            throw error
        }
    }

    /// Items the journal left out, in plan order.
    static func journaledFailures(_ run: CrossingRun) -> [ItemFailure] {
        run.journal.state.failed.sorted { $0.key < $1.key }.map { ItemFailure(name: run.plan.nodes[$0.key].name, message: $0.value) }
    }

    static func publicURL(_ path: String, root: URL) throws -> URL { path.isEmpty ? root : try PathPolicy.child(path, of: root) }
    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    static func parentPath(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }
    static func freePublicName(_ name: String, in folder: URL, folder isFolder: Bool) throws -> String {
        try FileNaming.unique(name, folder: isFolder) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }
    private static func isDirectoryOrMissing(_ path: String, root: URL) -> Bool {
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
    /// Removes only a truly empty source folder; unplanned hidden files stay.
    @discardableResult
    static func removeIfEmpty(_ url: URL) -> Bool {
        // rmdir checks emptiness atomically, including hidden or newly added
        // children; do not allocate every remaining name just to ask if any exist.
        (try? FileSystemSupport.removeEmptyDirectory(url)) != nil
    }
    /// Errors that belong to one item; the crossing goes on with the rest. A full disk is not one:
    /// every following item would fail the same way, so the crossing stops and can be resumed.
    static func itemProblem(_ error: Error) -> Bool {
        if error is CancellationError || outOfSpace(error) { return false }
        if let error = error as? FMError { return error != .locked }
        if error is CrossingItemError { return true }
        if let error = error as? CocoaError {
            return [.fileNoSuchFile, .fileReadNoSuchFile, .fileReadCorruptFile, .fileReadInvalidFileName, .fileWriteInvalidFileName].contains(error.code)
        }
        if let error = error as? POSIXError { return [.ENOENT, .ENOTDIR, .EISDIR, .ELOOP].contains(error.code) }
        if let error = error as? CryptoKitError {
            if case .authenticationFailure = error { return true }
            #if !canImport(CryptoKit)
            if case .underlyingCoreCryptoError = error { return true }
            #endif
        }
        // Device protection, I/O and a disconnected provider can affect all
        // files. Pause with the journal intact; do not mark the whole job failed.
        return false
    }
    static func outOfSpace(_ error: Error) -> Bool {
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return true }
        if let error = error as? POSIXError, error.code == .ENOSPC { return true }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == Int(ENOSPC)
            || underlying.map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC) } ?? false
    }
    static func describe(_ error: Error) -> String {
        if let error = error as? CrossingItemError { return error.message }
        if let error = error as? FMError { return error.errorDescription ?? "The item could not be transferred." }
        return error.localizedDescription
    }
}

enum CrossingRecoveryError: LocalizedError {
    case incompleteOriginal, unverifiedOriginal
    var errorDescription: String? {
        switch self {
        case .incompleteOriginal: return "The original disappeared and an incomplete copy remains. The transfer was kept for recovery; cancel explicitly to discard it."
        case .unverifiedOriginal: return "The remaining copy could not be verified. The transfer was kept for recovery."
        }
    }
}

enum CrossingItemError: Error, Equatable {
    case sourceMissing, sourceChanged
    var message: String {
        switch self {
        case .sourceMissing: return "The item is no longer there."
        case .sourceChanged: return "The file changed while it was being transferred. Try again."
        }
    }
}

/// The state of one running crossing, shared with its background steps.
final class CrossingRun: @unchecked Sendable {
    let plan: CrossingPlan
    let journal: CrossingJournal
    let folder: URL
    let publicRoot: URL
    private let report: @Sendable (CrossingProgress) -> Void
    private let fault: CrossingFault?
    private let lock = NSLock()
    private var progress: CrossingProgress
    /// Bytes of each unfinished file counted so far.
    private var partial: [Int: Int64] = [:]
    private var lastReport: TimeInterval = 0

    init(plan: CrossingPlan, journal: CrossingJournal, folder: URL, publicRoot: URL, report: @escaping @Sendable (CrossingProgress) -> Void, fault: CrossingFault?) {
        self.plan = plan; self.journal = journal; self.folder = folder; self.publicRoot = publicRoot; self.report = report; self.fault = fault
        progress = VaultStore.progress(plan, journal.state)
        partial = journal.state.bytes
    }
    func hit(_ point: String) throws { try fault?(point) }
    func current(_ name: String) { lock.withLock { progress.current = name }; publish(force: false) }
    /// `count` more bytes of node `index`, which has `total` bytes written now.
    func advance(_ count: Int64, node index: Int, at total: Int64) {
        lock.withLock {
            let before = partial[index] ?? 0
            partial[index] = total
            progress.bytesDone = max(0, progress.bytesDone + total - before)
        }
        publish(force: false)
    }
    func changed(_ index: Int, from oldSize: Int64, to newSize: Int64) {
        lock.withLock {
            progress.bytesTotal += newSize - oldSize
            progress.bytesDone -= partial[index] ?? 0
            partial[index] = 0
        }
        publish(force: true)
    }
    func finished(_ index: Int) {
        lock.withLock {
            let size = journal.state.changed[index]?.size ?? plan.nodes[index].size
            progress.bytesDone += max(0, size - (partial[index] ?? 0))
            partial[index] = nil
            progress.itemsDone += 1
        }
    }
    func publish(force: Bool) {
        let value: CrossingProgress? = lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastReport >= 0.1 else { return nil }
            lastReport = now
            return progress
        }
        if let value { report(value) }
    }
}
