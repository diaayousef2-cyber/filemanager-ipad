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
/// Crash safety: replay stops at the first record that cannot be read. When everything
/// from there to the end could come from an interrupted append (an incomplete record,
/// zero bytes, or a final record that fails authentication), it is a crash tail: the
/// file is truncated to the last complete record. Anything else is damage: the library
/// opens in the last consistent state, the journal is kept beside it for recovery, and
/// the caller is told. A journal naming another snapshot is left over from a compaction
/// that finished writing the new snapshot, which already holds every change.
final class VaultLedger {
    static let snapshotName = "inventory.dat"
    static let journalName = "journal.dat"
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
    /// The journal on disk does not belong to the current snapshot; it must be replaced
    /// before the next record.
    private var journalStale = false
    /// A failed write left bytes after `journalBytes`; truncate before the next record.
    private var dirtyTail = false

    var snapshotURL: URL { directory.appendingPathComponent(Self.snapshotName) }
    var journalURL: URL { directory.appendingPathComponent(Self.journalName) }
    var records: UInt64 { sequence }

    private init(directory: URL, master: SymmetricKey, snapshotID: UUID, snapshotBytes: UInt64, sequence: UInt64, journalBytes: UInt64) {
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

    // MARK: Creating and loading

    /// Writes a new snapshot of `items` and an empty journal into `directory`.
    @discardableResult
    static func create(in directory: URL, master: SymmetricKey, items: [LibraryItem], replacing: Bool = false) throws -> VaultLedger {
        let ledger = VaultLedger(directory: directory, master: master, snapshotID: UUID(), snapshotBytes: 0, sequence: 0, journalBytes: UInt64(headerLength))
        try ledger.writeSnapshot(items, count: items.count, replacing: replacing)
        try ledger.writeEmptyJournal(replacing: replacing)
        return ledger
    }

    struct Loaded {
        let ledger: VaultLedger
        let items: [LibraryItem]
        /// A crash tail was dropped, a stale journal replaced, or the previous snapshot used.
        let repaired: Bool
        /// Records after a damaged one could not be read.
        let damaged: Bool
        /// Neither snapshot could be used with the journal. `items` is the best surviving
        /// base; files missing from it must be rescued from their blobs.
        let rebuilt: Bool
        /// The newest journal record per storage ID, read leniently, to name rescued files.
        let hints: [UUID: LibraryItem]
    }
    enum Stop { case crashTail, damage }
    /// Where replay of `data` must stop, given that the record at `offset` is unreadable.
    static func classify(_ data: Data, offset: Int, length: Int?, authenticationFailed: Bool) -> Stop {
        let tail = data[(data.startIndex + offset)...]
        if tail.allSatisfy({ $0 == 0 }) { return .crashTail }
        guard let length else { return .crashTail }                 // fewer than 4 bytes left
        if length > data.count - offset - 4 { return .crashTail }     // runs past the end
        if authenticationFailed && offset + 4 + length == data.count { return .crashTail }
        return .damage
    }
    static let previousName = "inventory-previous.dat"
    /// A readable snapshot and its ID, or nil when it is missing or damaged. Unsupported
    /// authenticated records must abort the load before repair can rewrite them.
    private static func readSnapshot(_ url: URL, master: SymmetricKey) throws -> (items: [LibraryItem], id: UUID)? {
        guard let flags = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), flags.isRegularFile == true, flags.isSymbolicLink != true,
              let reader = try? CryptoReader(url: url, master: master, domain: domain) else { return nil }
        defer { reader.revoke() }
        guard reader.size <= UInt64(maximumSnapshot), let data = try? reader.all(limit: maximumSnapshot) else { return nil }
        let items: [LibraryItem]
        do { items = try InventoryCodec.decodeSnapshot(data) }
        catch FMError.invalidData { return nil }
        guard Set(items.map(\.id)).count == items.count else { return nil }
        return (items, reader.id)
    }
    /// Journal records in order until the first one that cannot be used.
    private static func records(_ data: Data, snapshot: UUID, master: SymmetricKey) throws -> (changes: [InventoryChange], end: Int, stop: Stop?) {
        let key = journalKey(master, snapshot: snapshot)
        var changes: [InventoryChange] = [], offset = headerLength, sequence: UInt64 = 0
        while offset < data.count {
            guard data.count - offset >= 4 else { return (changes, offset, classify(data, offset: offset, length: nil, authenticationFailed: false)) }
            let base = data.startIndex + offset
            let length = Int(data[base]) | Int(data[base + 1]) << 8 | Int(data[base + 2]) << 16 | Int(data[base + 3]) << 24
            guard length >= 28, length <= maximumRecord, length <= data.count - offset - 4 else {
                return (changes, offset, classify(data, offset: offset, length: length, authenticationFailed: false))
            }
            let sealed = data.subdata(in: (base + 4)..<(base + 4 + length))
            guard let plain = try? KeyDerivation.open(sealed, key: key, aad: aad(snapshot: snapshot, sequence: sequence)) else {
                return (changes, offset, classify(data, offset: offset, length: length, authenticationFailed: true))
            }
            do { changes.append(try InventoryCodec.decodeChange(plain)) }
            catch FMError.invalidData { return (changes, offset, .damage) }
            sequence += 1; offset += 4 + length
        }
        return (changes, offset, nil)
    }
    /// Reads the snapshot and replays the journal. It never refuses to open for damaged
    /// metadata: it falls back to the previous snapshot, then to an empty base with
    /// naming hints, so the caller can rescue every file from its blob. With `readOnly`,
    /// nothing in `directory` changes (backups being restored).
    static func load(from directory: URL, master: SymmetricKey, readOnly: Bool = false) throws -> Loaded {
        let fm = FileManager.default
        let journalURL = directory.appendingPathComponent(journalName)
        var journal: (data: Data, id: UUID)?
        if let flags = try? journalURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), flags.isRegularFile == true, flags.isSymbolicLink != true,
           let data = try? BoundedIO.read(journalURL, limit: Int(maximumJournal)), data.count >= headerLength,
           Array(data.prefix(8)) == journalMagic + [1, 0, 0, 0] {
            var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: data.subdata(in: 8..<24)) }
            journal = (data, UUID(uuid: raw))
        }
        var usedPrevious = false, rebuilt = false
        var base = try readSnapshot(directory.appendingPathComponent(snapshotName), master: master)
        if base == nil, let previous = try readSnapshot(directory.appendingPathComponent(previousName), master: master) {
            // An interrupted compaction leaves exactly this: the previous snapshot with its journal.
            base = previous; usedPrevious = true
            if journal?.id != previous.id { rebuilt = true }
        }
        if base == nil { rebuilt = true }
        let snapshot = base ?? (items: [], id: UUID())

        var map = [UUID: LibraryItem](minimumCapacity: snapshot.items.count)
        for item in snapshot.items { map[item.id] = item }
        // A journal that exists but cannot be read lost its changes: their files are rescued.
        var good = UInt64(headerLength), sequence: UInt64 = 0, stale = journal == nil, truncate = false
        var damaged = journal == nil && fm.fileExists(atPath: journalURL.path)
        var hints: [UUID: LibraryItem] = [:]
        if let journal, journal.id == snapshot.id {
            let replay = try records(journal.data, snapshot: snapshot.id, master: master)
            for change in replay.changes {
                // A removal of an unknown record means the journal does not fit the snapshot.
                guard change.removals.allSatisfy({ map[$0] != nil }) else { damaged = true; break }
                for id in change.removals { map.removeValue(forKey: id) }
                for item in change.upserts { map[item.id] = item }
                sequence += 1
            }
            if !damaged {
                good = UInt64(replay.end)
                switch replay.stop { case .crashTail?: truncate = true; case .damage?: damaged = true; case nil: break }
            }
        } else if let journal {
            stale = true
            if rebuilt {
                // The journal belongs to a snapshot that is gone; its records still name files.
                var storageOf: [UUID: UUID] = [:]
                for change in try records(journal.data, snapshot: journal.id, master: master).changes {
                    for item in change.upserts where !item.folder {
                        if let old = storageOf[item.id], old != item.storageID { hints.removeValue(forKey: old) }
                        hints[item.storageID] = item; storageOf[item.id] = item.storageID
                    }
                    for id in change.removals {
                        if let storage = storageOf.removeValue(forKey: id) { hints.removeValue(forKey: storage) }
                        // Deletions apply to the older base too: removed files stay removed.
                        map.removeValue(forKey: id)
                    }
                }
            }
        }
        let snapshotSize = UInt64((try? directory.appendingPathComponent(snapshotName).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        var ledger = VaultLedger(directory: directory, master: master, snapshotID: snapshot.id, snapshotBytes: snapshotSize, sequence: sequence, journalBytes: good)
        if !readOnly {
            if rebuilt || usedPrevious || damaged {
                // Keep everything that could not be used for the recovery tool, then start a
                // clean snapshot of the consistent state. If that cannot be written, the
                // journal is cut at the last good record before the next change instead.
                let kept = directory.appendingPathComponent("damaged-" + UUID().uuidString.lowercased().prefix(8), isDirectory: true)
                try? fm.createDirectory(at: kept, withIntermediateDirectories: false)
                for name in [snapshotName, journalName] where fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
                    try? fm.copyItem(at: directory.appendingPathComponent(name), to: kept.appendingPathComponent(name))
                }
                if rebuilt || usedPrevious { ledger = try create(in: directory, master: master, items: Array(map.values), replacing: true) }
                else { do { try ledger.compact(map.values, count: map.count) } catch { ledger.dirtyTail = true } }
            } else if stale {
                try ledger.writeEmptyJournal(replacing: true)
            } else if truncate {
                let handle = try FileHandle(forUpdating: journalURL)
                defer { try? handle.close() }
                try handle.truncate(atOffset: good); try handle.synchronize()
            }
        }
        return Loaded(ledger: ledger, items: Array(map.values), repaired: truncate || stale || usedPrevious, damaged: damaged, rebuilt: rebuilt, hints: hints)
    }

    // MARK: Writing

    /// Appends one change durably. On failure nothing is recorded and the file is left
    /// ready for the next record.
    func append(_ change: InventoryChange) throws {
        if journalStale { try writeEmptyJournal(replacing: true) }
        let payload = InventoryCodec.encodeChange(change)
        let sealed = try KeyDerivation.seal(payload, key: key, aad: Self.aad(snapshot: snapshotID, sequence: sequence))
        guard sealed.count <= Self.maximumRecord, journalBytes + UInt64(sealed.count) + 4 <= Self.maximumJournal else { throw FMError.tooLarge }
        var record = ByteWriter(capacity: sealed.count + 4)
        record.u32(UInt32(sealed.count)); record.bytes(sealed)
        let file = try openHandle()
        do {
            if dirtyTail { try file.truncate(atOffset: journalBytes); dirtyTail = false }
            try file.seek(toOffset: journalBytes)
            try file.write(contentsOf: record.data)
            try file.synchronize()
        } catch {
            dirtyTail = true
            if (try? file.truncate(atOffset: journalBytes)) != nil { dirtyTail = false }
            closeHandle()
            throw error
        }
        journalBytes += UInt64(record.data.count); sequence += 1
    }
    /// Smallest journal worth compacting (tests lower it).
    nonisolated(unsafe) static var compactionFloor: UInt64 = 4 * 1_048_576
    /// Hard cap: past this a change compacts at once, whatever it costs. Normal use never
    /// gets here, because the library compacts each time it locks.
    var mustCompact: Bool { journalBytes > 256 * 1_048_576 || sequence >= 1_000_000 }
    /// True when replaying the journal costs more than rewriting the snapshot.
    var needsCompaction: Bool {
        journalBytes > max(Self.compactionFloor, snapshotBytes / 2) || sequence >= 50_000
    }
    /// Writes a new snapshot of the whole inventory and starts an empty journal.
    func compact<S: Sequence>(_ items: S, count: Int) throws where S.Element == LibraryItem {
        closeHandle()
        let previous = (snapshotID, snapshotBytes, key, sequence, journalBytes)
        snapshotID = UUID(); key = Self.journalKey(master, snapshot: snapshotID)
        // The current snapshot becomes the previous one: a fallback if the new one is ever
        // damaged, and with the journal it still describes the whole library until the
        // new snapshot is in place.
        let previousURL = directory.appendingPathComponent(Self.previousName)
        let kept = (try? FileSystemSupport.replace(previousURL, with: snapshotURL)) != nil
        do { try writeSnapshot(items, count: count, replacing: true) }
        catch {
            if kept { try? FileSystemSupport.replace(snapshotURL, with: previousURL) }
            // The old snapshot and journal are untouched.
            (snapshotID, snapshotBytes, key, sequence, journalBytes) = previous
            throw error
        }
        // From here the new snapshot holds everything. If the journal cannot be replaced
        // now, the stale one is ignored at load and replaced before the next record.
        sequence = 0; journalBytes = UInt64(Self.headerLength)
        do { try writeEmptyJournal(replacing: true) } catch { journalStale = true }
    }
    func close() { closeHandle() }

    private func writeSnapshot<S: Sequence>(_ items: S, count: Int, replacing: Bool) throws where S.Element == LibraryItem {
        let data = InventoryCodec.encodeSnapshot(items, count: count)
        guard data.count <= Self.maximumSnapshot else { throw FMError.tooLarge }
        try CryptoReader.write(length: UInt64(data.count), to: snapshotURL, master: master, id: snapshotID, domain: Self.domain, replacing: replacing) { offset, amount in
            data.subdata(in: Int(offset)..<(Int(offset) + amount))
        }
        let chunks = (data.count + CryptoReader.chunkSize - 1) / CryptoReader.chunkSize
        snapshotBytes = UInt64(64 + data.count + chunks * 28)
    }
    private func writeEmptyJournal(replacing: Bool) throws {
        closeHandle()
        let header = Self.journalHeader(snapshotID)
        if replacing {
            let staged = try StagingArea.freshURL()
            defer { try? FileManager.default.removeItem(at: staged) }
            try header.write(to: staged, options: [.withoutOverwriting, .completeFileProtection])
            try FileSystemSupport.replace(journalURL, with: staged)
        } else {
            try header.write(to: journalURL, options: [.withoutOverwriting, .completeFileProtection])
        }
        sequence = 0; journalBytes = UInt64(Self.headerLength); journalStale = false; dirtyTail = false
    }
    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        let opened = try FileHandle(forUpdating: journalURL)
        handle = opened; return opened
    }
    private func closeHandle() { try? handle?.close(); handle = nil }
}
