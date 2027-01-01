import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The private inventory on disk: an encrypted snapshot (`inventory.dat`) plus an
/// append-only encrypted journal of changes (`journal.dat`). A change writes one small
/// record and synchronizes it; the snapshot is rewritten only when the journal grows.
///
/// - `inventory.dat`: chunked blob format (see `CryptoReader`) in the "inventory" key
///   domain. Its header UUID is the snapshot ID. Plaintext: `InventoryCodec` snapshot.
/// - `journal.dat`: `FMJ2`, UInt32 version 1, the snapshot ID (16 bytes), then records:
///   UInt32 length and AES-GCM combined data (nonce ‖ ciphertext ‖ tag). Key: HKDF-SHA256
///   of the master key, salt = snapshot ID, info "FileManager/journal/v2". AAD:
///   "FileManager/journal/v2" ‖ snapshot ID ‖ UInt64 record number. Plaintext:
///   `InventoryCodec` change.
///
/// Reading and repair are in `VaultLedger+Loading.swift`.
final class VaultLedger {
    static let snapshotName = "inventory.dat"
    static let journalName = "journal.dat"
    static let previousName = "inventory-previous.dat"
    static let recoveryMarker = ".open-session"
    static let repairMarker = ".recovery-pending"
    /// Written before any repair changes the durable ledger. If repair is interrupted,
    /// the next open must still reconcile the ciphertext that the repaired index omitted.
    static func markRecovery(in directory: URL, repair: Bool = false) throws {
        let marker = directory.appendingPathComponent(repair ? repairMarker : recoveryMarker)
        if try FileSystemSupport.Stamp.existing(marker) == nil {
            try FileSystemSupport.publish(Data(), to: marker, replacing: false, durability: .ordered)
            try FileSystemSupport.synchronizeDirectory(directory)
        }
    }
    static let domain = "inventory"
    static let headerLength = 24
    static let maximumRecord = 64 * 1_048_576
    static let maximumSnapshot = 768 * 1_048_576
    static let maximumJournal: UInt64 = 1 << 30
    static let journalMagic: [UInt8] = Array("FMJ2".utf8)

    let directory: URL
    private let master: SymmetricKey
    private(set) var snapshotID: UUID
    private(set) var snapshotBytes: UInt64
    private var key: SymmetricKey
    private var sequence: UInt64
    /// End of the last complete record. Everything after it is ignored and overwritten.
    private(set) var journalBytes: UInt64
    private var handle: FileHandle?
    var snapshotStamp: FileSystemSupport.Stamp?
    var journalStamp: FileSystemSupport.Stamp?

    /// What must be written before the next change can be recorded. Opening tries it at once and
    /// goes on without it on a full disk, so the library can still be read and files deleted.
    enum Pending {
        /// The files on disk are damaged or from two different moments: keep a copy, start fresh ones.
        case rewrite
        /// The journal belongs to an earlier snapshot, which already holds all of it.
        case emptyJournal
        /// An interrupted append left bytes after the last whole record.
        case truncate
    }
    var pending: Pending?

    var snapshotURL: URL { directory.appendingPathComponent(Self.snapshotName) }
    var journalURL: URL { directory.appendingPathComponent(Self.journalName) }
    var records: UInt64 { sequence }
    /// A failed append whose rollback could not be verified must retain all associated blobs.
    private(set) var uncertainAppend = false

    init(directory: URL, master: SymmetricKey, snapshotID: UUID = UUID(), snapshotBytes: UInt64 = 0, sequence: UInt64 = 0, journalBytes: UInt64 = UInt64(headerLength)) {
        self.directory = directory; self.master = master; self.snapshotID = snapshotID; self.snapshotBytes = snapshotBytes
        self.sequence = sequence; self.journalBytes = journalBytes
        key = Self.journalKey(master, snapshot: snapshotID)
    }
    deinit { try? handle?.close() }

    static func journalKey(_ master: SymmetricKey, snapshot: UUID) -> SymmetricKey {
        KeyDerivation.hkdf(master, salt: KeyDerivation.uuidBytes(snapshot), info: "FileManager/journal/v2")
    }
    static func aad(snapshot: UUID, sequence: UInt64) -> Data {
        var data = Data("FileManager/journal/v2".utf8) + KeyDerivation.uuidBytes(snapshot)
        withUnsafeBytes(of: sequence.littleEndian) { data.append(contentsOf: $0) }
        return data
    }
    static func journalHeader(_ snapshot: UUID) -> Data {
        var writer = ByteWriter(capacity: headerLength)
        writer.bytes(journalMagic); writer.u32(1); writer.uuid(snapshot)
        return writer.data
    }

    /// Writes a new snapshot of `items` and an empty journal into `directory`.
    @discardableResult
    static func create(in directory: URL, master: SymmetricKey, items: [LibraryItem], replacing: Bool = false) throws -> VaultLedger {
        let ledger = VaultLedger(directory: directory, master: master)
        try ledger.writeSnapshot(items, replacing: replacing)
        try ledger.writeEmptyJournal(replacing: replacing)
        return ledger
    }

    /// The files on disk are the ones this ledger wrote or read.
    func checkFiles() throws {
        guard !uncertainAppend else {
            throw FMError.unsupported("The last change to the private library could not be finished, probably because the iPad is out of space. Lock and open the library again before changing anything.")
        }
        try FileSystemSupport.requireDirectory(directory)
        guard pending == nil, let snapshotStamp, let journalStamp,
              try FileSystemSupport.Stamp(snapshotURL) == snapshotStamp,
              try FileSystemSupport.Stamp(journalURL) == journalStamp else {
            throw FMError.unsupported("The private library changed outside the app. Lock and reopen it before making changes.")
        }
    }
    /// Finishes a repair that opening had to postpone. Nothing is recorded before it succeeds.
    func settle<S: Collection>(_ items: S) throws where S.Element == LibraryItem {
        guard let pending else { return }
        switch pending {
        case .rewrite:
            try Self.markRecovery(in: directory, repair: true)
            try Self.preserveMetadata(in: directory)
            begin(UUID())
            try writeSnapshot(items, replacing: true)
            try writeEmptyJournal(replacing: true)
        case .emptyJournal:
            try writeEmptyJournal(replacing: true)
        case .truncate:
            let file = try FileHandle(forUpdating: journalURL)
            defer { try? file.close() }
            try StorageFaults.pass(.truncate(journalURL))
            try file.truncate(atOffset: journalBytes)
            try FileSystemSupport.synchronize(file, at: journalURL, .full)
            journalStamp = try FileSystemSupport.Stamp(journalURL)
        }
        self.pending = nil
    }

    // MARK: Writing

    /// Appends one change durably. On failure nothing is recorded and the file is left
    /// ready for the next record.
    func append(_ change: InventoryChange) throws {
        try checkFiles()
        let payload = InventoryCodec.encodeChange(change)
        guard payload.count <= Self.maximumRecord - 28 else { throw FMError.tooLarge }
        let sealed = try KeyDerivation.seal(payload, key: key, aad: Self.aad(snapshot: snapshotID, sequence: sequence))
        let next = journalBytes + UInt64(sealed.count) + 4
        guard sealed.count <= Self.maximumRecord, next <= Self.maximumJournal else { throw FMError.tooLarge }
        var frame = Data(capacity: sealed.count + 4)
        withUnsafeBytes(of: UInt32(sealed.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(sealed)
        let file = try openHandle()
        guard try file.seekToEnd() == journalBytes else { throw FMError.conflict }
        do {
            try StorageFaults.pass(.append(journalURL))
            try file.write(contentsOf: frame)
            try FileSystemSupport.synchronize(file, at: journalURL, .full)
            let stamp = try FileSystemSupport.Stamp(journalURL)
            guard stamp.inode == journalStamp?.inode, stamp.device == journalStamp?.device, stamp.length == next else { throw FMError.conflict }
            journalStamp = stamp
        } catch {
            let original = journalStamp
            journalStamp = nil
            uncertainAppend = true
            do {
                try StorageFaults.pass(.truncate(journalURL))
                try file.truncate(atOffset: journalBytes)
                try FileSystemSupport.synchronize(file, at: journalURL, .full)
                let now = try FileSystemSupport.Stamp(journalURL)
                if now.inode == original?.inode && now.device == original?.device && now.length == journalBytes {
                    journalStamp = now
                    uncertainAppend = false
                }
            } catch { /* An uncertain rollback blocks further writes until reload. */ }
            closeHandle()
            throw error
        }
        journalBytes = next
        sequence += 1
    }
    /// Smallest journal worth compacting (tests lower it).
    nonisolated(unsafe) static var compactionFloor: UInt64 = 4 * 1_048_576
    /// Hard cap: past this a change compacts at once, whatever it costs. Normal use never
    /// gets here, because the library compacts each time it locks.
    var mustCompact: Bool { journalBytes > 256 * 1_048_576 || sequence >= 1_000_000 }
    /// True when replaying the journal costs more than rewriting the snapshot.
    var needsCompaction: Bool {
        pending == nil && (journalBytes > max(Self.compactionFloor, snapshotBytes / 2) || sequence >= 50_000)
    }
    /// Writes a new snapshot of the whole inventory and starts an empty journal.
    func compact<S: Collection>(_ items: S) throws where S.Element == LibraryItem {
        try checkFiles()
        closeHandle()
        // Retain the old inode without ever moving the live snapshot out of
        // place. The new snapshot is installed by a single atomic rename.
        let link = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: link) }
        let old = snapshotStamp
        do {
            #if os(Windows)
            try FileManager.default.copyItem(at: snapshotURL, to: link)
            #else
            do { try FileManager.default.linkItem(at: snapshotURL, to: link) }
            catch { try FileManager.default.copyItem(at: snapshotURL, to: link) }
            #endif
            try FileSystemSupport.replace(directory.appendingPathComponent(Self.previousName), with: link)
            // The old snapshot must be durable under its recovery name before
            // replacing the active snapshot; both directory entries matter.
            try FileSystemSupport.synchronizeDirectory(directory)
        } catch { restamp(old); throw error }
        let previous = (snapshotID, snapshotBytes, key)
        snapshotID = UUID()
        key = Self.journalKey(master, snapshot: snapshotID)
        do { try writeSnapshot(items, replacing: true) }
        catch {
            // A full disk must not also block the small changes that could free it.
            (snapshotID, snapshotBytes, key) = previous
            restamp(old)
            throw error
        }
        // From here the new snapshot holds everything. If the journal cannot be replaced
        // now, the stale one is ignored at load and replaced before the next record.
        sequence = 0; journalBytes = UInt64(Self.headerLength)
        do { try writeEmptyJournal(replacing: true) } catch { pending = .emptyJournal }
    }
    /// Linking the live snapshot changes its attribute time but not its contents: it is still the
    /// file this ledger wrote, and changes may go on being recorded against it.
    private func restamp(_ old: FileSystemSupport.Stamp?) {
        guard let old, let now = try? FileSystemSupport.Stamp(snapshotURL), now.sameContent(as: old) else { return }
        snapshotStamp = now
    }
    func close() { closeHandle() }

    private func begin(_ id: UUID) {
        closeHandle()
        snapshotID = id; key = Self.journalKey(master, snapshot: id)
        sequence = 0; journalBytes = UInt64(Self.headerLength)
    }
    private func writeSnapshot<S: Collection>(_ items: S, replacing: Bool) throws where S.Element == LibraryItem {
        try InventoryCodec.writeSnapshot(items, count: items.count, maximum: Self.maximumSnapshot,
                                         to: snapshotURL, master: master, id: snapshotID, replacing: replacing)
        try FileSystemSupport.synchronizeDirectory(directory)
        snapshotStamp = try FileSystemSupport.Stamp(snapshotURL)
        snapshotBytes = snapshotStamp?.length ?? 0
    }
    private func writeEmptyJournal(replacing: Bool) throws {
        closeHandle()
        try FileSystemSupport.publish(Self.journalHeader(snapshotID), to: journalURL, replacing: replacing)
        try FileSystemSupport.synchronizeDirectory(directory)
        journalStamp = try FileSystemSupport.Stamp(journalURL)
        sequence = 0; journalBytes = UInt64(Self.headerLength); pending = nil
    }
    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        let opened = try FileHandle(forUpdating: journalURL)
        handle = opened; return opened
    }
    private func closeHandle() { try? handle?.close(); handle = nil }

    /// Copies metadata that could not be used, for the recovery tool, before anything replaces it.
    static func preserveMetadata(in directory: URL) throws {
        let fm = FileManager.default
        let kept = directory.appendingPathComponent("damaged-" + UUID().uuidString.lowercased(), isDirectory: true)
        try StorageFaults.pass(.write(kept))
        try fm.createDirectory(at: kept, withIntermediateDirectories: false)
        do {
            for name in [snapshotName, journalName, previousName] {
                let source = directory.appendingPathComponent(name)
                guard try FileSystemSupport.Stamp.existing(source) != nil else { continue }
                let copy = kept.appendingPathComponent(name)
                try StorageFaults.pass(.write(copy))
                try fm.copyItem(at: source, to: copy)
                let handle = try FileHandle(forUpdating: copy)
                defer { try? handle.close() }
                try FileSystemSupport.synchronize(handle, at: copy, .ordered)
            }
            try FileSystemSupport.synchronizeDirectory(kept)
            try FileSystemSupport.synchronizeDirectory(directory)
        } catch {
            // Half a copy helps nobody, least of all on a full disk.
            try? FileSystemSupport.remove(kept)
            throw error
        }
    }
}
