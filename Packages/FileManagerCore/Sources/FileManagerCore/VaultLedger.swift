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
/// Incomplete appends stop at the last whole frame. Authentication failures are
/// damage, including the last frame. Preserve damaged metadata before rebuilding.
/// Cancellation, protection errors and I/O failures must never initiate repair.
final class VaultLedger {
    static let snapshotName = "inventory.dat"
    static let journalName = "journal.dat"
    static let recoveryMarker = ".open-session"
    static let repairMarker = ".recovery-pending"
    /// Written before any repair changes the durable ledger. If repair is interrupted,
    /// the next open must still reconcile the ciphertext that the repaired index omitted.
    static func markRecovery(in directory: URL, repair: Bool = false) throws {
        let marker = directory.appendingPathComponent(repair ? repairMarker : recoveryMarker)
        if try FileSystemSupport.Stamp.existing(marker) == nil {
            try FileSystemSupport.publish(Data(), to: marker, replacing: false)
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
    /// The journal on disk does not belong to the current snapshot; it must be replaced
    /// before the next record.
    private var journalStale = false
    private var snapshotStamp: FileSystemSupport.Stamp?
    private var journalStamp: FileSystemSupport.Stamp?

    func checkFiles() throws {
        try FileSystemSupport.requireDirectory(directory)
        guard let snapshotStamp, let journalStamp,
              try FileSystemSupport.Stamp(snapshotURL) == snapshotStamp,
              try FileSystemSupport.Stamp(journalURL) == journalStamp else {
            throw FMError.unsupported("The private library changed outside the app. Lock and reopen it before making changes.")
        }
    }

    var snapshotURL: URL { directory.appendingPathComponent(Self.snapshotName) }
    var journalURL: URL { directory.appendingPathComponent(Self.journalName) }
    var records: UInt64 { sequence }
    /// A failed append whose rollback could not be verified must retain all associated blobs.
    private(set) var uncertainAppend = false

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
    static let previousName = "inventory-previous.dat"
    /// Owns the decoded storage. For a journal with records, validation builds
    /// only UUID → row offset, never a second collection of full LibraryItems.
    /// Snapshot order is unchanged on a clean open. Inventory rows otherwise
    /// have no implicit display order; lookups and mutations are by identity.
    private final class ReplayRows {
        let id: UUID
        private var items: [LibraryItem]
        private var positions: [UUID: Int]
        init(id: UUID = UUID(), items: [LibraryItem] = [], positions: [UUID: Int] = [:]) {
            self.id = id; self.items = items; self.positions = positions
        }
        func remove(_ id: UUID) {
            guard let at = positions.removeValue(forKey: id) else { return }
            let last = items.removeLast()
            if at < items.count { items[at] = last; positions[last.id] = at }
        }
        func apply(_ change: InventoryChange) throws {
            // Validate the entire removal set before changing even one row.
            // Duplicate removals of an initially present item are harmless.
            guard change.removals.allSatisfy({ positions[$0] != nil }) else { throw FMError.invalidData }
            for id in change.removals { remove(id) }
            for item in change.upserts {
                if let at = positions[item.id] {
                    items[at] = item
                } else {
                    guard items.count < InventoryCodec.maximumItems else { throw FMError.tooLarge }
                    positions[item.id] = items.count
                    items.append(item)
                }
            }
        }
        func takeItems() -> [LibraryItem] {
            positions.removeAll()
            let result = items
            items = []
            return result
        }
    }

    /// A readable snapshot and its ID, or nil when it is missing or damaged. Unsupported
    /// authenticated records must abort the load before repair can rewrite them.
    private static func readSnapshot(_ url: URL, master: SymmetricKey, journalBytes: Int) throws -> ReplayRows? {
        guard try FileSystemSupport.Stamp.existing(url) != nil else { return nil }
        let id: UUID
        let items: [LibraryItem]
        do {
            let reader = try CryptoReader(url: url, master: master, domain: domain)
            defer { reader.revoke() }
            id = reader.id
            // A few journal insertions should not double a large, exactly-sized
            // decoded array. The hint is capped at 1,024 uninitialized slots.
            items = try InventoryCodec.decodeSnapshot(reader, maximum: maximumSnapshot,
                                                       extraCapacity: min(1_024, journalBytes / 64))
        } catch FMError.invalidData { return nil }
        catch CryptoKitError.authenticationFailure { return nil }
        catch let error as CryptoKitError {
            #if !canImport(CryptoKit)
            if case .underlyingCoreCryptoError = error { return nil }
            #endif
            throw error
        }
        if journalBytes > 0 {
            var positions = [UUID: Int](minimumCapacity: items.count)
            for (index, item) in items.enumerated() {
                if index & 4_095 == 0 { try Task.checkCancellation() }
                guard positions.updateValue(index, forKey: item.id) == nil else { return nil }
            }
            return ReplayRows(id: id, items: items, positions: positions)
        }
        // Header-only and missing journals need uniqueness validation, not a
        // replay index. Retain none of these IDs after the validation completes.
        var seen = Set<UUID>(minimumCapacity: items.count)
        for (index, item) in items.enumerated() {
            if index & 4_095 == 0 { try Task.checkCancellation() }
            guard seen.insert(item.id).inserted else { return nil }
        }
        return ReplayRows(id: id, items: items)
    }
    /// Consume each authenticated change immediately instead of retaining a second
    /// copy of the library and the complete history of all edits.
    private static func replay(_ input: JournalInput, snapshot: UUID, master: SymmetricKey,
                               apply: (InventoryChange) throws -> Void) throws -> (end: Int, stop: Stop?) {
        let key = journalKey(master, snapshot: snapshot)
        var sequence: UInt64 = 0
        while input.remaining > 0 {
            let start = input.offset
            if sequence & 1023 == 0 { try Task.checkCancellation() }
            guard input.remaining >= 4 else { return (start, .crashTail) }
            let length = try input.length()
            if length == 0 {
                while input.remaining > 0 {
                    guard try input.take(min(input.remaining, 128 * 1024)).allSatisfy({ $0 == 0 }) else { return (start, .damage) }
                }
                return (start, .crashTail)
            }
            guard length >= 28, length <= maximumRecord else { return (start, .damage) }
            guard length <= input.remaining else { return (start, .crashTail) }
            let sealed = try input.take(length)
            do {
                let plain = try KeyDerivation.open(sealed, key: key, aad: aad(snapshot: snapshot, sequence: sequence))
                try apply(InventoryCodec.decodeChange(plain))
            } catch CryptoKitError.authenticationFailure { return (start, .damage) }
            catch let error as CryptoKitError {
                #if !canImport(CryptoKit)
                if case .underlyingCoreCryptoError = error { return (start, .damage) }
                #endif
                throw error
            }
            catch FMError.invalidData { return (start, .damage) }
            sequence += 1
        }
        return (input.offset, nil)
    }

    static func preserveMetadata(in directory: URL) throws {
        let fm = FileManager.default
        let kept = directory.appendingPathComponent("damaged-" + UUID().uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: kept, withIntermediateDirectories: false)
        for name in [snapshotName, journalName, previousName] {
            let source = directory.appendingPathComponent(name)
            if try FileSystemSupport.Stamp.existing(source) != nil {
                let copy = kept.appendingPathComponent(name)
                try fm.copyItem(at: source, to: copy)
                let handle = try FileHandle(forUpdating: copy)
                defer { try? handle.close() }
                try FileSystemSupport.synchronizeCommit(handle)
            }
        }
        try FileSystemSupport.synchronizeDirectory(kept)
        try FileSystemSupport.synchronizeDirectory(directory)
    }

    /// Reads the snapshot and replays the journal. It never refuses to open for damaged
    /// metadata: it falls back to the previous snapshot, then to an empty base with
    /// naming hints, so the caller can rescue every file from its blob. With `readOnly`,
    /// nothing in `directory` changes (backups being restored).
    static func load(from directory: URL, master: SymmetricKey, readOnly: Bool = false) throws -> Loaded {
        try Task.checkCancellation()
        try FileSystemSupport.requireDirectory(directory)
        let snapshotURL = directory.appendingPathComponent(snapshotName)
        let journalURL = directory.appendingPathComponent(journalName)
        let snapshotStamp = try FileSystemSupport.Stamp.existing(snapshotURL)
        let journalStamp = try FileSystemSupport.Stamp.existing(journalURL)
        var journal: (input: JournalInput, id: UUID)?
        if let journalStamp, journalStamp.length >= headerLength {
            let input = try JournalInput(journalURL, length: journalStamp.length, limit: maximumJournal)
            let data = try input.take(headerLength)
            if data.prefix(4).elementsEqual(journalMagic) {
                guard data[4..<8].elementsEqual([1, 0, 0, 0]) else { throw FMError.unsupported("Unknown private journal format.") }
                var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: data[8..<24]) }
                journal = (input, UUID(uuid: raw))
            }
        }
        func confirmFilesUnchanged() throws {
            try Task.checkCancellation()
            guard try FileSystemSupport.Stamp.existing(snapshotURL) == snapshotStamp,
                  try FileSystemSupport.Stamp.existing(journalURL) == journalStamp else { throw FMError.conflict }
        }
        var usedPrevious = false, rebuilt = false
        let bytesToReplay = journal?.input.remaining ?? 0
        var base = try readSnapshot(snapshotURL, master: master, journalBytes: bytesToReplay)
        // A freshly created or compacted inventory has no changes to replay. Reuse
        // the decoded array rather than constructing a second full inventory map
        // and an unordered copy of its values, especially on large cold opens.
        if let base, let journal, let snapshotStamp, let journalStamp, journal.id == base.id,
           journalStamp.length == UInt64(headerLength), journal.input.remaining == 0 {
            try journal.input.handle.close()
            try confirmFilesUnchanged()
            let ledger = VaultLedger(directory: directory, master: master, snapshotID: base.id,
                                     snapshotBytes: snapshotStamp.length, sequence: 0, journalBytes: journalStamp.length)
            ledger.snapshotStamp = snapshotStamp
            ledger.journalStamp = journalStamp
            return Loaded(ledger: ledger, items: base.takeItems(), repaired: false, damaged: false, rebuilt: false, hints: [:])
        }
        if base == nil, let previous = try readSnapshot(directory.appendingPathComponent(previousName), master: master, journalBytes: bytesToReplay) {
            // An interrupted compaction leaves exactly this: the previous snapshot with its journal.
            base = previous; usedPrevious = true
            if journal?.id != previous.id { rebuilt = true }
        }
        if base == nil { rebuilt = true }
        let snapshot = base ?? ReplayRows()
        // A journal that exists but cannot be read lost its changes: their files are rescued.
        var good = UInt64(headerLength), sequence: UInt64 = 0, stale = journal == nil, truncate = false
        var damaged = journal == nil
        var hints: [UUID: LibraryItem] = [:]
        if let journal, journal.id == snapshot.id {
            let result = try replay(journal.input, snapshot: snapshot.id, master: master) { change in
                try snapshot.apply(change)
                sequence += 1
            }
            good = UInt64(result.end)
            switch result.stop { case .crashTail?: truncate = true; case .damage?: damaged = true; case nil: break }
        } else if let journal {
            stale = true
            // A successful compaction leaves the old snapshot alongside its
            // matching journal. An unrelated journal may contain missing files.
            if !rebuilt {
                let prior = try? CryptoReader(url: directory.appendingPathComponent(previousName), master: master, domain: domain)
                damaged = prior?.id != journal.id
                prior?.revoke()
            }
            if rebuilt || damaged {
                // The journal belongs to a snapshot that is gone; its records still name files.
                var storageOf: [UUID: UUID] = [:]
                _ = try replay(journal.input, snapshot: journal.id, master: master) { change in
                    for item in change.upserts where !item.folder {
                        if let old = storageOf[item.id], old != item.storageID { hints.removeValue(forKey: old) }
                        hints[item.storageID] = item; storageOf[item.id] = item.storageID
                    }
                    for id in change.removals {
                        if let storage = storageOf.removeValue(forKey: id) { hints.removeValue(forKey: storage) }
                        // Deletions apply to the older base too: removed files stay removed.
                        if rebuilt { snapshot.remove(id) }
                    }
                }
            }
        }
        try journal?.input.handle.close()
        try confirmFilesUnchanged()
        let items = snapshot.takeItems()
        var ledger = VaultLedger(directory: directory, master: master, snapshotID: snapshot.id, snapshotBytes: snapshotStamp?.length ?? 0, sequence: sequence, journalBytes: good)
        if readOnly {
            ledger.snapshotStamp = snapshotStamp
            ledger.journalStamp = journalStamp
        } else {
            if rebuilt || usedPrevious || damaged {
                try markRecovery(in: directory, repair: true)
                try preserveMetadata(in: directory)
                ledger = try create(in: directory, master: master, items: items, replacing: true)
            } else {
                ledger.snapshotStamp = snapshotStamp
                ledger.journalStamp = journalStamp
                if stale {
                    try markRecovery(in: directory, repair: true)
                    try ledger.writeEmptyJournal(replacing: true)
                } else if truncate {
                    try markRecovery(in: directory, repair: true)
                    let handle = try FileHandle(forUpdating: journalURL)
                    defer { try? handle.close() }
                    try handle.truncate(atOffset: good)
                    try FileSystemSupport.synchronizeCommit(handle)
                    ledger.journalStamp = try FileSystemSupport.Stamp(journalURL)
                }
            }
        }
        return Loaded(ledger: ledger, items: items, repaired: truncate || stale || usedPrevious, damaged: damaged, rebuilt: rebuilt, hints: hints)
    }

    // MARK: Writing

    /// Appends one change durably. On failure nothing is recorded and the file is left
    /// ready for the next record.
    func append(_ change: InventoryChange) throws {
        try checkFiles()
        if journalStale { try writeEmptyJournal(replacing: true) }
        let payload = InventoryCodec.encodeChange(change)
        guard payload.count <= Self.maximumRecord - 28 else { throw FMError.tooLarge }
        let sealed = try KeyDerivation.seal(payload, key: key, aad: Self.aad(snapshot: snapshotID, sequence: sequence))
        guard sealed.count <= Self.maximumRecord, journalBytes + UInt64(sealed.count) + 4 <= Self.maximumJournal else { throw FMError.tooLarge }
        let file = try openHandle()
        let next = journalBytes + UInt64(sealed.count) + 4
        guard try file.seekToEnd() == journalBytes else { throw FMError.conflict }
        do {
            var length = UInt32(sealed.count).littleEndian
            try file.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
            try file.write(contentsOf: sealed)
            try FileSystemSupport.synchronizeCommit(file)
            let stamp = try FileSystemSupport.Stamp(journalURL)
            guard stamp.inode == journalStamp?.inode, stamp.device == journalStamp?.device, stamp.length == next else { throw FMError.conflict }
            journalStamp = stamp
        } catch {
            let original = journalStamp
            journalStamp = nil
            uncertainAppend = true
            do {
                try file.truncate(atOffset: journalBytes)
                try FileSystemSupport.synchronizeCommit(file)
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
        journalBytes > max(Self.compactionFloor, snapshotBytes / 2) || sequence >= 50_000
    }
    /// Writes a new snapshot of the whole inventory and starts an empty journal.
    func compact<S: Collection>(_ items: S, count: Int) throws where S.Element == LibraryItem {
        try checkFiles()
        closeHandle()
        // Retain the old inode without ever moving the live snapshot out of
        // place. The new snapshot is installed by a single atomic rename.
        let link = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: link) }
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
        let previous = (snapshotID, snapshotBytes, key)
        snapshotID = UUID()
        key = Self.journalKey(master, snapshot: snapshotID)
        do { try writeSnapshot(items, count: count, replacing: true) }
        catch {
            (snapshotID, snapshotBytes, key) = previous
            throw error
        }
        // From here the new snapshot holds everything. If the journal cannot be replaced
        // now, the stale one is ignored at load and replaced before the next record.
        sequence = 0; journalBytes = UInt64(Self.headerLength)
        do { try writeEmptyJournal(replacing: true) } catch { journalStale = true }
    }
    /// A backup can copy a consistent snapshot and its journal without rewriting either.
    func prepareForBackup() throws {
        try checkFiles()
        if journalStale { try writeEmptyJournal(replacing: true) }
    }
    func close() { closeHandle() }

    private func writeSnapshot<S: Collection>(_ items: S, count: Int, replacing: Bool) throws where S.Element == LibraryItem {
        try InventoryCodec.writeSnapshot(items, count: count, maximum: Self.maximumSnapshot,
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
        sequence = 0; journalBytes = UInt64(Self.headerLength); journalStale = false
    }
    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        let opened = try FileHandle(forUpdating: journalURL)
        handle = opened; return opened
    }
    private func closeHandle() { try? handle?.close(); handle = nil }
}

extension InventoryCodec {
    /// The snapshot length is authenticated by the encrypted container. Produce one
    /// chunk at a time, retaining at most one chunk and the overflow record.
    static func writeSnapshot<C: Collection>(_ items: C, count: Int, maximum: Int,
                                               to url: URL, master: SymmetricKey, id: UUID,
                                               replacing: Bool) throws where C.Element == LibraryItem {
        guard count == items.count, count <= maximumItems else { throw FMError.tooLarge }
        var length = 16
        for (index, item) in items.enumerated() {
            if index & 4095 == 0 { try Task.checkCancellation() }
            length += encodedSize(item)
            guard length <= maximum else { throw FMError.tooLarge }
        }
        var header = ByteWriter(capacity: 16)
        header.bytes(snapshotMagic); header.u32(1); header.u64(UInt64(count))
        var next = items.makeIterator(), pending = header.data, position = 0
        try CryptoReader.write(length: UInt64(length), to: url, master: master, id: id,
                               domain: VaultLedger.domain, replacing: replacing) { offset, amount in
            guard offset == UInt64(position) else { throw FMError.invalidData }
            var writer = ByteWriter(capacity: amount + InventoryCodec.maximumRecordBytes)
            writer.bytes(pending)
            while writer.data.count < amount {
                guard let item = next.next() else { throw FMError.invalidData }
                encode(item, into: &writer)
            }
            let bytes = writer.data
            pending = Data(bytes.dropFirst(amount))
            position += amount
            if position == length {
                guard pending.isEmpty, next.next() == nil else { throw FMError.invalidData }
            }
            return bytes.count == amount ? bytes : Data(bytes.prefix(amount))
        }
    }

    /// Read only a bounded, authenticated window. A record is bounded by the item metadata limit.
    /// The same record decoder is used for the journal and for the old Data API.
    static func decodeSnapshot(_ source: CryptoReader, maximum: Int, extraCapacity: Int = 0) throws -> [LibraryItem] {
        guard maximum >= 16, source.size <= UInt64(maximum) else { throw FMError.tooLarge }
        guard source.size >= 16 else { throw FMError.invalidData }
        var window = try source.read(offset: 0, count: CryptoReader.chunkSize)
        var cursor = 0, consumed: UInt64 = 0
        let count: UInt64 = try window.withUnsafeBytes { raw in
            var reader = ByteReader(raw)
            guard try reader.bytes(4).elementsEqual(snapshotMagic) else { throw FMError.invalidData }
            guard try reader.u32() == 1 else { throw FMError.unsupported("Unknown private inventory version.") }
            let count = try reader.u64()
            cursor = reader.offset; consumed = UInt64(cursor)
            return count
        }
        guard count <= UInt64(maximumItems), count <= (source.size - 16) / 35 else { throw FMError.invalidData }
        // No extra capacity for snapshot-only callers. Journal hint is bounded
        // independently of externally visible file lengths and total row limit.
        let spare = min(1_024, max(0, extraCapacity), maximumItems - Int(count))
        var items: [LibraryItem] = []; items.reserveCapacity(Int(count) + spare)
        for index in 0..<count {
            if index & 4095 == 0 { try Task.checkCancellation() }
            if window.count - cursor < maximumRecordBytes && consumed + UInt64(window.count - cursor) < source.size {
                let nextOffset = consumed + UInt64(window.count - cursor)
                var remaining = Data(window.dropFirst(cursor))
                remaining.append(try source.read(offset: nextOffset, count: CryptoReader.chunkSize))
                window = remaining; cursor = 0
            }
            let record: (LibraryItem, Int) = try window.withUnsafeBytes { raw in
                var reader = ByteReader(UnsafeRawBufferPointer(rebasing: raw[cursor...]))
                let item = try decodeItem(&reader)
                return (item, reader.offset)
            }
            items.append(record.0); cursor += record.1; consumed += UInt64(record.1)
        }
        guard consumed == source.size else { throw FMError.invalidData }
        return items
    }
}
