import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Reading the inventory. It never refuses to open for damaged metadata: every record that still
/// authenticates is used, wherever it is, and the caller rescues files that no record names.
/// Cancellation, protection errors and I/O failures never start a repair.
extension VaultLedger {
    typealias Records = [UUID: LibraryItem]

    struct Loaded {
        let ledger: VaultLedger
        /// The records by ID. After damage they may no longer form a valid tree
        /// (see `Inventory.repaired`), and may name files whose data is gone.
        let items: Records
        /// An interrupted write was settled: a torn change dropped, a stale journal replaced, or
        /// the previous snapshot used with its own journal. Nothing that was recorded is missing.
        let repaired: Bool
        /// Some changes could not be read. Every other one was kept.
        let damaged: Bool
        /// The snapshot was unreadable, whole or in part: `items` was put together from what
        /// survived of it, the snapshot before it and the journal.
        let rebuilt: Bool
        /// Records of a journal that fits neither snapshot, by storage ID. They may be older than
        /// `items`, so they only name files that no record mentions.
        let hints: [UUID: LibraryItem]
    }

    private enum Snapshot {
        case missing
        case intact(UUID, Records)
        /// `id` when at least the header authenticates.
        case damaged(id: UUID?, Records)
        var id: UUID? {
            switch self { case .missing: return nil; case .intact(let id, _): return id; case .damaged(let id, _): return id }
        }
        var records: Records {
            switch self { case .missing: return [:]; case .intact(_, let records), .damaged(_, let records): return records }
        }
    }
    /// Reads and decodes one snapshot file. Unsupported authenticated records abort the load before a repair can rewrite them.
    private static func read(_ url: URL, master: SymmetricKey) throws -> Snapshot {
        guard try FileSystemSupport.Stamp.existing(url) != nil else { return .missing }
        let reader: CryptoReader
        do { reader = try CryptoReader(url: url, master: master, domain: domain) }
        catch let error where KeyDerivation.isDamage(error) { return .damaged(id: nil, [:]) }
        defer { reader.revoke() }
        do {
            var records = Records(), count = 0
            try InventoryCodec.decodeSnapshot(reader, maximum: maximumSnapshot, prepare: { records.reserveCapacity($0) }) { item in
                records[item.id] = item; count += 1
            }
            guard records.count == count else { throw FMError.invalidData }
            guard reader.stillMatchesScan(reader.openingRevision) else { throw FMError.conflict }
            return .intact(reader.id, records)
        } catch let error where KeyDerivation.isDamage(error) {
            var records = Records()
            try InventoryCodec.visitSurvivors(reader, maximum: maximumSnapshot) { records[$0.id] = $0 }
            guard reader.stillMatchesScan(reader.openingRevision) else { throw FMError.conflict }
            return .damaged(id: reader.id, records)
        }
    }

    private struct Journal {
        let input: JournalInput
        /// The snapshot its changes follow.
        let id: UUID
        /// The header reads as this app writes it.
        let sound: Bool
    }
    private struct JournalFile {
        let url: URL, length: UInt64
        /// What the header says. Nothing authenticates it, but every record is bound to its snapshot.
        let id: UUID, sound: Bool
        func open(as id: UUID, sound: Bool) throws -> Journal {
            let input = try JournalInput(url, length: length, limit: maximumJournal)
            _ = try input.take(headerLength)
            return Journal(input: input, id: id, sound: sound)
        }
        /// The journal with the snapshot it really follows: the one its header names, or one of
        /// `known` when that name is damaged and the first record opens with the other.
        func resolved(_ known: [UUID?], master: SymmetricKey) throws -> Journal {
            for candidate in known.compactMap({ $0 }) {
                if candidate == id { break }
                if try firstRecordOpens(candidate, master: master) { return try open(as: candidate, sound: false) }
            }
            return try open(as: id, sound: sound)
        }
        private func firstRecordOpens(_ snapshot: UUID, master: SymmetricKey) throws -> Bool {
            let input = try open(as: snapshot, sound: false).input
            defer { try? input.handle.close() }
            guard input.remaining >= 4, case let count = try input.length(), (28...maximumRecord).contains(count), count <= input.remaining else { return false }
            let sealed = try input.take(count) // I/O errors must never be treated as metadata that failed authentication.
            do { _ = try KeyDerivation.open(sealed, key: journalKey(master, snapshot: snapshot), aad: aad(snapshot: snapshot, sequence: 0)); return true }
            catch let error where KeyDerivation.isDamage(error) { return false }
        }
    }
    private enum Ending { case clean, torn, damaged }
    /// Applies every authenticated change in order. The first unreadable one ends the exact history:
    /// `exact` turns false and what follows is applied as far as it still makes sense, because each
    /// later record holds the complete new state of the items it names.
    private static func replay(_ input: JournalInput, snapshot: UUID, master: SymmetricKey,
                               _ apply: (InventoryChange, _ exact: Bool) throws -> Void) throws -> (end: Int, records: UInt64, ending: Ending) {
        let key = journalKey(master, snapshot: snapshot)
        var sequence: UInt64 = 0, end = input.offset, exact = true, applied: UInt64 = 0
        func finish(_ ending: Ending) -> (end: Int, records: UInt64, ending: Ending) { (end, applied, exact ? ending : .damaged) }
        while input.remaining > 0 {
            if sequence & 1023 == 0 { try Task.checkCancellation() }
            guard input.remaining >= 4 else { return finish(.torn) }
            let length = try input.length()
            if length == 0 {
                while input.remaining > 0 {
                    guard try input.take(min(input.remaining, 128 * 1024)).allSatisfy({ $0 == 0 }) else { return finish(.damaged) }
                }
                return finish(.torn)
            }
            guard length >= 28, length <= maximumRecord else { return finish(.damaged) }
            guard length <= input.remaining else { return finish(.torn) }
            let sealed = try input.take(length)
            do {
                let plain = try KeyDerivation.open(sealed, key: key, aad: aad(snapshot: snapshot, sequence: sequence))
                try apply(InventoryCodec.decodeChange(plain), exact)
                if exact { end = input.offset; applied += 1 }
            } catch let error where KeyDerivation.isDamage(error) { exact = false }
            sequence += 1
        }
        return finish(.clean)
    }
    /// Applies a change exactly as it was recorded, or not at all.
    private static func apply(_ change: InventoryChange, to records: inout Records) throws {
        // Duplicate removals of an initially present item are harmless.
        guard change.removals.allSatisfy({ records[$0] != nil }) else { throw FMError.invalidData }
        for id in change.removals { records[id] = nil }
        for item in change.upserts { records[item.id] = item }
        guard records.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }
    }
    /// Applies what a change says after an earlier one was lost.
    private static func applySurviving(_ change: InventoryChange, to records: inout Records) {
        for id in change.removals { records[id] = nil }
        for item in change.upserts where records[item.id] != nil || records.count < InventoryCodec.maximumItems { records[item.id] = item }
    }

    /// Reads the snapshot and replays the journal. Nothing in `directory` changes: what an
    /// interruption or damage left to do waits in `ledger.pending` for `settle`.
    static func load(from directory: URL, master: SymmetricKey) throws -> Loaded {
        try Task.checkCancellation()
        try FileSystemSupport.requireDirectory(directory)
        let snapshotURL = directory.appendingPathComponent(snapshotName), journalURL = directory.appendingPathComponent(journalName)
        let snapshotStamp = try FileSystemSupport.Stamp.existing(snapshotURL), journalStamp = try FileSystemSupport.Stamp.existing(journalURL)
        let file = try journalFile(journalURL, stamp: journalStamp)

        let current = try read(snapshotURL, master: master)
        var records = current.records, hints: [UUID: LibraryItem] = [:]
        var damaged = false, rebuilt = false, usedPrevious = false
        var state: (id: UUID, end: Int, sequence: UInt64) = (current.id ?? UUID(), headerLength, 0)
        var pending: Pending?
        /// Replays the journal over `records`, which are exactly the snapshot it follows.
        func follow(_ journal: Journal) throws {
            let result = try replay(journal.input, snapshot: journal.id, master: master) { change, exact in
                if exact { try apply(change, to: &records) } else { applySurviving(change, to: &records) }
            }
            state = (journal.id, result.end, result.records)
            switch result.ending {
            case .clean: break
            case .torn: pending = .truncate
            case .damaged: damaged = true
            }
        }
        if case .intact(let id, _) = current {
            let journal = try file?.resolved([id], master: master)
            if let journal, journal.id == id { try follow(journal); if !journal.sound { damaged = true } }
            else if let journal {
                // A finished compaction leaves the old snapshot with its journal. Any other journal
                // may name files that this snapshot does not know.
                pending = .emptyJournal
                if try snapshotID(directory.appendingPathComponent(previousName), master: master) != journal.id {
                    damaged = true
                    hints = try names(in: journal, master: master)
                }
            } else { damaged = true } // A journal that is missing or not one lost its changes.
        } else {
            let previous = try read(directory.appendingPathComponent(previousName), master: master)
            let journal = try file?.resolved([current.id, previous.id], master: master)
            if case .intact(let id, let base) = previous, let journal, journal.id == id {
                // An interrupted compaction leaves exactly this: nothing is lost.
                records = base; usedPrevious = true
                try follow(journal)
            } else {
                // Older records first, then what survives of the newer snapshot, then every change since.
                rebuilt = true
                records = previous.records.merging(current.records) { _, newer in newer }
                if let journal {
                    _ = try replay(journal.input, snapshot: journal.id, master: master) { change, _ in applySurviving(change, to: &records) }
                }
            }
        }
        if damaged || rebuilt || usedPrevious { pending = .rewrite }
        try Task.checkCancellation()
        guard try FileSystemSupport.Stamp.existing(snapshotURL) == snapshotStamp,
              try FileSystemSupport.Stamp.existing(journalURL) == journalStamp else { throw FMError.conflict }

        let ledger = VaultLedger(directory: directory, master: master, snapshotID: state.id, snapshotBytes: snapshotStamp?.length ?? 0,
                                 sequence: state.sequence, journalBytes: UInt64(state.end))
        ledger.snapshotStamp = snapshotStamp; ledger.journalStamp = journalStamp; ledger.pending = pending
        return Loaded(ledger: ledger, items: records, repaired: pending != nil, damaged: damaged, rebuilt: rebuilt, hints: hints)
    }

    private static func journalFile(_ url: URL, stamp: FileSystemSupport.Stamp?) throws -> JournalFile? {
        guard let stamp, stamp.length >= headerLength else { return nil }
        let input = try JournalInput(url, length: stamp.length, limit: maximumJournal)
        defer { try? input.handle.close() }
        return try input.take(headerLength).withUnsafeBytes { raw in
            var reader = ByteReader(raw)
            let sound = try reader.bytes(4).elementsEqual(journalMagic) && reader.u32() == 1
            reader.skip(to: 8)
            return JournalFile(url: url, length: stamp.length, id: try reader.uuid(), sound: sound)
        }
    }
    private static func snapshotID(_ url: URL, master: SymmetricKey) throws -> UUID? {
        guard try FileSystemSupport.Stamp.existing(url) != nil else { return nil }
        let reader: CryptoReader
        do { reader = try CryptoReader(url: url, master: master, domain: domain) }
        catch let error where KeyDerivation.isDamage(error) { return nil }
        defer { reader.revoke() }
        return reader.id
    }
    /// The newest record of each file in a journal, without the files it removed.
    private static func names(in journal: Journal, master: SymmetricKey) throws -> [UUID: LibraryItem] {
        var records = Records()
        _ = try replay(journal.input, snapshot: journal.id, master: master) { change, _ in applySurviving(change, to: &records) }
        return Dictionary(records.values.lazy.filter { !$0.folder }.map { ($0.storageID, $0) }, uniquingKeysWith: { _, last in last })
    }
}
