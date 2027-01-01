import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The private library: an encrypted catalog, inventory and file blobs in one folder
/// (Documents/Private in the app). Only ciphertext and operational metadata are shared.
///
/// The passcode is the only secret and works on any device. The folder always contains a
/// second, separately keyed library in a subfolder; a second passcode opens it instead of
/// the main library, and every unlock derives both passcode keys so timing does not
/// reveal whether a second passcode exists.
///
/// The actor owns the inventory and orders changes. Everything slow (encryption, copying,
/// searching) runs outside it, holding a `KeyLease` that locking takes back.
///
/// By topic: `+Access` (setup, unlocking, passcodes), `+Browsing`, `+Items`, `+Import`, `+Trash`,
/// `+Documents` (albums, positions, browser …), `+Recovery`, `+Backup`, `+Restore`, `+Export`,
/// `+Downloads`, `+Crossings`.
public actor VaultStore {
    public nonisolated let root: URL
    public nonisolated let keys: DeviceKeyStore
    nonisolated let transferRoot: URL?

    final class Session {
        let directory: URL
        let master: SymmetricKey
        var catalog: VaultCatalog
        let main: Bool
        /// The main library's ID: attempts and Face ID are recorded under it.
        let mainID: UUID
        let ledger: VaultLedger
        let inventory: Inventory
        let albumSession = UUID()
        // Two removals in one wall-clock tick (or after a clock reversal) are distinct tombstones.
        private var lastRemoval = -Double.infinity
        func removalDate() -> Date {
            let value = max(Date().timeIntervalSinceReferenceDate, lastRemoval.nextUp)
            lastRemoval = value
            return Date(timeIntervalSinceReferenceDate: value)
        }
        func sawRemoval(_ date: Date) { lastRemoval = max(lastRemoval, date.timeIntervalSinceReferenceDate) }
        /// Immutable publications of unfinished crossings, for Undo in this unlocked session only.
        var crossingUndo: [UUID: CrossingUndo] = [:]
        var albumCache: [FileAlbum]?
        var albumStamp: FileSystemSupport.Stamp?
        var annotationMigrationChecked = false
        var readingCleaned = false
        /// Only a digest and filesystem revision, never another plaintext
        /// copy of a potentially large browser or presentation document.
        var metadataRevisions: [String: MetadataRevision] = [:]
        var spare: SpareLibrary?
        /// `.open-session` is on disk: data files changed since the library was opened.
        var marked = false
        /// Something could not be put right in this session; the marker stays for the next one.
        var needsRecovery = false
        /// Data of recorded deletions that is still to be removed from the disk.
        var doomed: [URL] = []
        var emptying = false
        /// Backups and exports that still read data which a deletion has set aside.
        var holds = 0
        init(directory: URL, master: SymmetricKey, catalog: VaultCatalog, main: Bool, mainID: UUID, ledger: VaultLedger, inventory: Inventory) {
            self.directory = directory; self.master = master; self.catalog = catalog; self.main = main; self.mainID = mainID
            self.ledger = ledger; self.inventory = inventory
        }
    }
    struct MetadataRevision {
        let stamp: FileSystemSupport.Stamp?
        let digest: Data?
        var readFailed = false
        /// The bytes on disk do not authenticate: unlike a failed read, trying again cannot help.
        var damaged = false
    }
    var session: Session?
    /// Backups being brought up to date now. Two updates of one would empty each other's unfinished files.
    var updatingBackups = Set<String>()
    /// A biometric prompt suspends the actor; a later access or lock must
    /// invalidate that prompt rather than let its old result close/reopen
    /// whichever library is active afterwards.
    var accessGeneration = UUID()
    /// Everything outside the actor that holds a key of the open library: writers and spools of
    /// unfinished downloads, crossings, backups. They lose it at lock.
    private var credentials: [WeakTransferCredential] = []
    private final class ReaderLease {
        let storage: UUID
        weak var reader: CryptoReader?
        init(storage: UUID, reader: CryptoReader) { self.storage = storage; self.reader = reader }
    }
    private var readers: [ReaderLease] = []
    /// Crossings running now (see `VaultStore+Crossings.swift`).
    var activeCrossings = Set<UUID>()
    /// Monotonic lock for the running process, so changing the clock does not help.
    var uptimeLock: (until: TimeInterval, failures: Int)?
    /// What the last unlock repaired, reported once.
    var repair: VaultRepair?
    /// Failed passcode entries made before the last successful unlock.
    var failuresBeforeUnlock: UnlockAttempts?
    weak var pendingReplacement: Replacement?
    /// Replaced libraries that this run could not remove safely.
    var retainedLibraries = Set<String>()
    let fm = FileManager.default
    /// Only sessions publishing or retiring blobs need a crash marker.
    static let sessionMarker = VaultLedger.recoveryMarker

    public init(root: URL, keys: DeviceKeyStore, transferRoot: URL? = nil) {
        self.root = root
        self.keys = keys
        self.transferRoot = transferRoot
    }
    public var exists: Bool { VaultCatalog.exists(in: root) }
    public var unlocked: Bool { session != nil }

    func current() throws -> Session {
        guard let session else { throw FMError.locked }
        return session
    }
    /// Validate the initiating unlock generation in the same actor turn as mutation.
    func current(session token: UUID?) throws -> Session {
        let s = try current()
        if let token, s.albumSession != token { throw FMError.locked }
        return s
    }
    /// After a suspension: the library is still open, and it is the same unlock.
    func requireOpen(_ s: Session) throws { guard session === s else { throw FMError.locked } }
    var inventory: Inventory { get throws { try current().inventory } }

    static func blob(_ id: UUID, in directory: URL) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".dat") }
    /// Where data waits while its deletion is recorded.
    static func aside(_ id: UUID, in directory: URL) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".deleted") }

    // MARK: Locking

    public func lock(ifSession token: UUID) {
        guard session?.albumSession == token else { return }
        lock()
    }
    public func lock() {
        accessGeneration = UUID()
        readers.forEach { $0.reader?.revoke() }; readers.removeAll()
        credentials.forEach { $0.value?.revoke() }; credentials.removeAll()
        if let open = session {
            // Housekeeping happens here, after the person has left the library.
            if open.holds == 0 { removeDoomed(open) } else if !open.doomed.isEmpty { open.needsRecovery = true }
            if open.ledger.needsCompaction { try? open.ledger.compact(open.inventory.items.values) }
            open.ledger.close()
            let marker = open.directory.appendingPathComponent(Self.sessionMarker)
            if open.marked, !open.needsRecovery, (try? FileSystemSupport.Stamp(marker)) != nil {
                // All prior directory changes must reach storage before clearing recovery.
                do {
                    try open.ledger.checkFiles()
                    try FileSystemSupport.synchronizeDirectory(open.directory)
                    try FileSystemSupport.remove(marker)
                } catch { /* Keep the marker for the next open. */ }
            }
        }
        session = nil
        failuresBeforeUnlock = nil
    }
    /// Releases rebuildable indexes after a memory warning.
    public func dropCaches() { session?.inventory.dropCaches() }

    // MARK: Keys and readers outside the actor

    func register(_ credential: any TransferCredential) {
        credentials.removeAll { $0.value == nil }
        credentials.append(WeakTransferCredential(credential))
    }
    func retire(_ credential: any TransferCredential) {
        credential.revoke()
        credentials.removeAll { $0.value == nil || $0.value === credential }
    }
    /// The key for one long job. `retire` it when the job ends.
    func lease(_ s: Session) -> KeyLease {
        let lease = KeyLease(master: s.master, directory: s.directory)
        register(lease)
        return lease
    }

    public func reader(for id: UUID, session token: UUID? = nil, expectedStorage: UUID? = nil) throws -> CryptoReader {
        let s = try current(session: token)
        guard let item = s.inventory[id], !item.folder else { throw FMError.invalidPath }
        guard expectedStorage == nil || item.storageID == expectedStorage else { throw FMError.conflict }
        let result: CryptoReader
        do { result = try CryptoReader(url: Self.blob(item.storageID, in: s.directory), master: s.master, expectedID: item.storageID) }
        catch let error where FileSystemSupport.isMissing(error) && s.needsRecovery {
            // A deletion whose outcome is unknown until the next unlock has set it aside.
            result = try CryptoReader(url: Self.aside(item.storageID, in: s.directory), master: s.master, expectedID: item.storageID)
        }
        guard result.size == UInt64(item.size) else { result.revoke(); throw FMError.invalidData }
        readers.removeAll { $0.reader == nil }
        readers.append(ReaderLease(storage: item.storageID, reader: result)); return result
    }
    public func release(_ reader: CryptoReader) { reader.revoke(); readers.removeAll { $0.reader == nil || $0.reader === reader } }
    /// Only readers of removed content lose access; other open files keep playing.
    func revokeReaders(_ storages: Set<UUID>) {
        guard !storages.isEmpty else { return }
        readers.removeAll { entry in
            guard let reader = entry.reader else { return true }
            guard storages.contains(entry.storage) else { return false }
            reader.revoke(); return true
        }
    }

    // MARK: Changing the library

    /// A complete encrypted file outside the library, waiting to become the data of `storage`.
    struct StagedBlob { let file: URL; let storage: UUID }

    /// The one way anything changes in a library. The change is validated, new data moves into place,
    /// old data is set aside, the record is written durably, and only then does the change count. If a
    /// step fails, every file goes back; a crash in between is settled at the next unlock
    /// (`settleSetAside`, `rescue`), so a deleted file never comes back and a kept one never loses its data.
    func commit(_ change: InventoryChange, adopting staged: [StagedBlob] = [], discarding storages: Set<UUID> = []) throws {
        guard !change.isEmpty else { return }
        let s = try current()
        try s.inventory.check(change)
        try s.ledger.settle(s.inventory.items.values)
        let filesChange = !staged.isEmpty || !storages.isEmpty
            || change.upserts.contains { !$0.folder && s.inventory[$0.id]?.storageID != $0.storageID }
            || change.removals.contains { s.inventory[$0]?.folder == false }
        var adopted: [StagedBlob] = [], setAside: [UUID] = []
        do {
            if !staged.isEmpty || !storages.isEmpty { try beginBlobChanges(s) }
            for entry in staged {
                try FileSystemSupport.move(entry.file, to: Self.blob(entry.storage, in: s.directory))
                adopted.append(entry)
            }
            for id in storages {
                let data = Self.blob(id, in: s.directory), aside = Self.aside(id, in: s.directory)
                guard try FileSystemSupport.Stamp.existing(data) != nil else { continue }
                // An unresolved collision can hold the only readable copy of a damaged record.
                // Never overwrite it to make room for another delete or content replacement.
                if try FileSystemSupport.Stamp.existing(aside) != nil { s.needsRecovery = true; throw FMError.conflict }
                try FileSystemSupport.move(data, to: aside)
                setAside.append(id)
            }
            if filesChange { try FileSystemSupport.synchronizeDirectory(s.directory) }
            try s.ledger.append(change)
        } catch {
            // If the outcome is unknown, leave both versions for recovery. Moving an old blob back
            // or removing a new one can contradict a record that reached storage before the error.
            if s.ledger.uncertainAppend { s.needsRecovery = true; throw error }
            for entry in adopted.reversed() {
                do { try FileSystemSupport.move(Self.blob(entry.storage, in: s.directory), to: entry.file) }
                catch { s.needsRecovery = true }
            }
            for id in setAside.reversed() {
                do { try FileSystemSupport.move(Self.aside(id, in: s.directory), to: Self.blob(id, in: s.directory)) }
                catch { s.needsRecovery = true }
            }
            throw error
        }
        s.inventory.apply(change)
        discard(setAside, s)
        // A change only appends its record. The snapshot is rewritten when the library
        // locks (in the background), so no change waits for it.
        if s.ledger.mustCompact { try? s.ledger.compact(s.inventory.items.values) }
    }
    func beginBlobChanges(_ s: Session) throws {
        try requireOpen(s)
        try s.ledger.checkFiles()
        if s.marked, try FileSystemSupport.Stamp.existing(s.directory.appendingPathComponent(Self.sessionMarker)) != nil { return }
        try VaultLedger.markRecovery(in: s.directory)
        s.marked = true
    }

    /// Removes data whose deletion is recorded: a few files at once, thousands in small steps so the
    /// library stays responsive. Locking removes the rest.
    private func discard(_ ids: [UUID], _ s: Session) {
        s.doomed += ids.map { Self.aside($0, in: s.directory) }
        emptyDoomed(s)
    }
    private func emptyDoomed(_ s: Session) {
        guard s.holds == 0, !s.emptying, !s.doomed.isEmpty else { return }
        if s.doomed.count <= 64 { removeDoomed(s); return }
        s.emptying = true
        let token = s.albumSession
        Task(priority: .utility) {
            while let open = session, open.albumSession == token {
                guard open.holds == 0, !open.doomed.isEmpty else { open.emptying = false; return }
                removeDoomed(open, limit: 64)
                await Task.yield()
            }
        }
    }
    private func removeDoomed(_ s: Session, limit: Int = .max) {
        for _ in 0..<min(limit, s.doomed.count) {
            let file = s.doomed.removeLast()
            do { try FileSystemSupport.remove(file) }
            catch let error where FileSystemSupport.isMissing(error) {}
            catch { s.needsRecovery = true }
        }
    }
    /// Keeps the data of files deleted meanwhile until `resumeRemoval`, for a job that reads a
    /// consistent picture of the library over a long time.
    func suspendRemoval(_ s: Session) { s.holds += 1 }
    func resumeRemoval(_ s: Session) {
        s.holds -= 1
        if session === s { emptyDoomed(s) }
    }

    // MARK: Names and selections

    /// Distinct items that are not inside another listed item, in their order: what a move,
    /// copy or deletion of `ids` acts on.
    public func topLevel(_ ids: [UUID]) throws -> [UUID] { topLevel(ids, in: try inventory) }
    func topLevel(_ ids: [UUID], in inventory: Inventory) -> [UUID] {
        var seen = Set<UUID>()
        let unique = ids.filter { seen.insert($0).inserted }
        return unique.filter { id in
            var cursor = inventory[id]?.parent, depth = 0
            while let current = cursor, depth <= Inventory.maximumDepth {
                if seen.contains(current) { return false }
                depth += 1; cursor = inventory[current]?.parent
            }
            return true
        }
    }
    func uniqueName(_ name: String, folder: Bool, parent: UUID?) throws -> String {
        let index = try inventory
        return try FileNaming.unique(name, folder: folder) { index.owner(ofName: FileNaming.key($0), in: parent) != nil }
    }
    func check(name: String, parent: UUID?, excluding: UUID? = nil) throws {
        let inventory = try inventory
        try PathPolicy.filename(name)
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        if let owner = inventory.owner(ofName: FileNaming.key(name), in: parent), owner != excluding { throw FMError.nameTaken }
    }
    /// Every record, deleted ones included (tests and diagnostics).
    func records() throws -> [LibraryItem] { Array(try inventory.items.values) }
}

/// The library's key for one long job outside the actor. Locking takes the key back and stops the
/// file being read at its next record, so nothing private is decrypted after the library closed.
final class KeyLease: TransferCredential, @unchecked Sendable {
    let directory: URL
    private let mutex = NSLock()
    private var key: SymmetricKey?
    private var held: [ObjectIdentifier: any TransferCredential] = [:]
    init(master: SymmetricKey, directory: URL) { key = master; self.directory = directory }

    func master() throws -> SymmetricKey {
        guard let key = mutex.withLock({ key }) else { throw FMError.locked }
        return key
    }
    /// Opens a file for the length of `body`.
    func read<Value>(_ url: URL, id: UUID, _ body: (CryptoReader) throws -> Value) throws -> Value {
        let reader = try CryptoReader(url: url, master: try master(), expectedID: id)
        return try hold(reader) { try body(reader) }
    }
    /// Lets `credential` work for the length of `body`; the lock takes it back with this lease.
    func hold<Value>(_ credential: any TransferCredential, _ body: () throws -> Value) throws -> Value {
        let open = mutex.withLock { () -> Bool in
            guard key != nil else { return false }
            held[ObjectIdentifier(credential)] = credential
            return true
        }
        defer { mutex.withLock { held[ObjectIdentifier(credential)] = nil }; credential.revoke() }
        guard open else { throw FMError.locked }
        do { return try body() } catch let error where !(error is CancellationError) {
            // The lock closes the file in the middle of a read: whatever that looked like, the lock ended it.
            _ = try master()
            throw error
        }
    }
    /// The data of `storage`, also when a deletion recorded meanwhile has set it aside.
    func readStored<Value>(_ storage: UUID, _ body: (CryptoReader) throws -> Value) throws -> Value {
        do { return try read(VaultStore.blob(storage, in: directory), id: storage, body) }
        // Set aside just before it was opened, or while it was being opened.
        catch let error where FileSystemSupport.isMissing(error) || (error as? FMError) == .conflict {
            let aside = VaultStore.aside(storage, in: directory)
            guard try FileSystemSupport.Stamp.existing(aside) != nil else { throw error }
            return try read(aside, id: storage, body)
        }
    }
    func revoke() {
        let open = mutex.withLock { () -> [any TransferCredential] in key = nil; defer { held.removeAll() }; return Array(held.values) }
        for credential in open { credential.revoke() }
    }
}
