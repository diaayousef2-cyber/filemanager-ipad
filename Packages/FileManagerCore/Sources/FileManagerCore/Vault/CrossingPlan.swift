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
    /// It brings items from outside the app (another app's folder, a drive).
    public let imported: Bool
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
    /// What it added to the private library and what it put in Recently Deleted for it, for Undo.
    public var added: [VaultUndoReceipt] = []
    public var displaced: [VaultUndoReceipt] = []
}

/// Where the items of an import are: outside the app, reachable again after a restart by their bookmarks.
public struct CrossingOrigin: Codable, Sendable, Equatable {
    public var root: String
    public var paths: [String]
    public var bookmarks: [Data]
    public init(root: String, paths: [String], bookmarks: [Data]) { self.root = root; self.paths = paths; self.bookmarks = bookmarks }

    /// The deepest folder that holds all of `sources`, and their paths inside it.
    public static func common(_ sources: [URL]) -> (root: URL, paths: [String])? {
        let parts = sources.map(\.standardizedFileURL.pathComponents)
        guard var shared = parts.first?.dropLast(), !shared.isEmpty else { return nil }
        for part in parts {
            let folder = part.dropLast()
            while !folder.starts(with: shared) { shared = shared.dropLast() }
        }
        guard !shared.isEmpty, let first = sources.first else { return nil }
        var root = first.standardizedFileURL
        for _ in 0..<((parts.first?.count ?? 0) - shared.count) { root.deleteLastPathComponent() }
        return (root, parts.map { $0.dropFirst(shared.count).joined(separator: "/") })
    }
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
        /// Replace: this folder is not made, its contents go into the one that is there already
        /// (`target` is that folder in the private library, `mergePath` the one in the public area).
        var merges: Bool?
        var mergePath: String?
        /// The existing public folder chosen for Replace, not a later occupant of its path.
        var mergeIdentity: PublicFileIdentity?
        /// Replace: the file that goes to Recently Deleted when this one takes its place.
        var replaces: Replaced?
        struct Replaced: Codable, Sendable {
            var item: UUID?, storage: UUID?
            var path: String?, identity: PublicFileIdentity?
        }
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
    /// Set for an import: the sources are not in the public area.
    var origin: CrossingOrigin?
    /// Where a source is. Of an import only the chosen items may be looked at, not the folder around them.
    func source(_ path: String, in root: URL) throws -> URL { try Self.source(path, in: root, imported: origin != nil) }
    static func source(_ path: String, in root: URL, imported: Bool) throws -> URL {
        guard imported else { return try PathPolicy.child(path, of: root) }
        try PathPolicy.existing(path)
        return root.appendingPathComponent(path)
    }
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
    /// Read it between steps; background steps use the accessors below.
    private(set) var state = State()
    /// The durable bytes of an unfinished file, and its size and date if it changed since the plan.
    func bytes(_ node: Int) -> Int64 { lock.withLock { state.bytes[node] ?? 0 } }
    func changed(_ node: Int) -> (size: Int64, modified: Date?)? { lock.withLock { state.changed[node] } }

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
                let url = staged.appendingPathComponent(name), handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try FileSystemSupport.synchronizeData(handle, at: url)
            }
            try FileSystemSupport.synchronizeDirectory(staged)
            try FileSystemSupport.move(staged, to: folder)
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
            let url = folder.appendingPathComponent(Self.logName)
            do {
                try StorageFaults.pass(.append(url))
                try handle.write(contentsOf: frame)
                // What follows a record (a rename, a removal) must not reach the storage before it.
                try FileSystemSupport.synchronize(handle, at: url, .ordered)
            } catch {
                do { try StorageFaults.pass(.truncate(url)); try handle.truncate(atOffset: end); try FileSystemSupport.synchronize(handle, at: url, .ordered); try handle.seek(toOffset: end) }
                catch { try? handle.close(); self.handle = nil }
                throw error
            }
            sequence = next; end += UInt64(frame.count)
            for record in records { state.apply(record) }
        }
    }
    func close() { lock.withLock { try? handle?.close(); handle = nil } }
}
