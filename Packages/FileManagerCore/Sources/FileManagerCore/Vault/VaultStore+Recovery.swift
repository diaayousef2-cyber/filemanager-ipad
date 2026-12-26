import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Putting back what an interruption or damage separated: files without a record, records without a
/// valid place, and data set aside for a deletion. Nothing here deletes a file anyone kept.
extension VaultStore {
    /// The records to go on with, as a valid inventory. After damage, records may come from
    /// different moments: those whose data is gone are left out (a later deletion was lost, not the
    /// file), and the rest is put in order. `adjusted` is true when sound files needed that too.
    static func openable(_ loaded: VaultLedger.Loaded, in directory: URL) throws -> (inventory: Inventory, adjusted: Bool) {
        let uncertain = loaded.damaged || loaded.rebuilt
        var records = loaded.items
        if uncertain {
            var checked = 0
            for item in loaded.items.values where !item.folder {
                checked += 1; if checked & 255 == 0 { try Task.checkCancellation() }
                // Only a definitive absence permits dropping the record: permission, protection
                // or a transient I/O error is not evidence that the owner's file was deleted.
                if try FileSystemSupport.Stamp.existing(blob(item.storageID, in: directory)) == nil,
                   try FileSystemSupport.Stamp.existing(aside(item.storageID, in: directory)) == nil {
                    records[item.id] = nil
                }
            }
        }
        do { return (try Inventory(records: records, strictNames: uncertain), false) }
        catch let error as FMError where error == .invalidData || error == .invalidPath || error == .nameTaken {
            let inventory = try Inventory(records: Inventory.repaired(records), strictNames: true)
            loaded.ledger.pending = .rewrite
            return (inventory, !uncertain)
        }
    }

    /// After an unclean end: data set aside for a deletion that was recorded is deleted; data of a
    /// change that never was recorded goes back. When the records themselves are uncertain, all of
    /// it goes back, and what no record names is rescued.
    func settleSetAside(_ s: Session, uncertain: Bool) throws -> Int {
        let suffix = ".deleted"
        var conflicts = 0
        for name in try fm.contentsOfDirectory(atPath: s.directory.path) where name.hasSuffix(suffix) {
            guard let id = UUID(uuidString: String(name.dropLast(suffix.count))) else { continue }
            let file = s.directory.appendingPathComponent(name), data = Self.blob(id, in: s.directory)
            do {
                try Task.checkCancellation()
                guard let asideStamp = try FileSystemSupport.Stamp.existing(file) else { continue }
                if s.inventory.ownsStorage(id) || uncertain {
                    guard let liveStamp = try FileSystemSupport.Stamp.existing(data) else { try FileSystemSupport.move(file, to: data); continue }
                    // A header and matching length don't tell us whether the *last* record is intact.
                    // Pay the full bounded read only for this exceptional interrupted operation.
                    let size = s.inventory.size(ofStorage: id)
                    let choice = try Self.recoveryChoice(live: data, saved: file, id: id, expectedSize: size, master: s.master)
                    try Task.checkCancellation()
                    guard try FileSystemSupport.Stamp(data) == liveStamp, try FileSystemSupport.Stamp(file) == asideStamp else { throw FMError.conflict }
                    switch choice {
                    case .saved: try FileSystemSupport.replace(data, with: file); continue
                    case .live: break // The complete, inventory-compatible original survives.
                    case .unsettled:
                        // Different authentic bytes, or two damaged copies that may have different
                        // readable regions: there is no safe winner. Never discard either.
                        conflicts += 1; s.needsRecovery = true; continue
                    }
                }
                try FileSystemSupport.unlinkFile(file)
            } catch is CancellationError { throw CancellationError() }
            catch FMError.invalidPath { continue } // Not a file of ours.
            catch { s.needsRecovery = true }
        }
        return conflicts
    }

    private enum RecoveryChoice { case live, saved, unsettled }

    /// An intact original only supersedes the other if every independently readable region
    /// of the other agrees. Never pool their records. The inventory describes the expected
    /// generation, not the length to assume for an independently authenticated envelope.
    private static func recoveryChoice(live: URL, saved: URL, id: UUID, expectedSize: UInt64?, master: SymmetricKey) throws -> RecoveryChoice {
        func open(_ url: URL) throws -> CryptoReader? {
            do { return try CryptoReader(url: url, master: master, expectedID: id) }
            catch let error where KeyDerivation.isDamage(error) { return nil }
        }
        let a = try open(live); defer { a?.revoke() }
        let b = try open(saved); defer { b?.revoke() }
        // A truncated container can still have good early records. If we cannot open
        // both safely at all, leave both to the recovery tool, rather than deleting one.
        guard let a, let b else { return .unsettled }
        var goodA = true, goodB = true, differ = a.size != b.size
        let chunk = UInt64(CryptoReader.chunkSize)
        func record(_ reader: CryptoReader, _ offset: UInt64, intact: inout Bool) throws -> Data? {
            guard offset < reader.size else { return nil }
            do { return try reader.read(offset: offset, count: Int(min(chunk, reader.size - offset))) }
            catch let error where KeyDerivation.isDamage(error) { intact = false; return nil }
        }
        var offset: UInt64 = 0
        while offset < max(a.size, b.size) {
            try Task.checkCancellation()
            let first = try record(a, offset, intact: &goodA), second = try record(b, offset, intact: &goodB)
            if let first, let second, first != second { differ = true }
            offset += chunk
        }
        guard a.stillMatchesScan(a.openingRevision), b.stillMatchesScan(b.openingRevision) else { throw FMError.conflict }
        guard !differ else { return .unsettled }
        if goodA, expectedSize == nil || expectedSize == a.size { return .live }
        if goodB, expectedSize == nil || expectedSize == b.size { return .saved }
        return .unsettled
    }

    /// A normal backup records one payload per storage ID. It cannot represent an
    /// unresolved pair, and no later replacement may dispose of such a library.
    /// Scan names only, without materializing a million names or opening live media.
    static func requireNoUnsettledCopies(in directory: URL) throws {
        try FileSystemSupport.requireDirectory(directory)
        final class Failure: @unchecked Sendable { var error: Error? }
        let failure = Failure() // the enumerator calls back on this thread
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [],
            options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in failure.error = error; return false }) else {
            throw FMError.invalidPath
        }
        for (offset, entry) in entries.enumerated() {
            if offset & 1023 == 0 { try Task.checkCancellation() }
            guard let url = entry as? URL else { continue }
            let name = url.lastPathComponent
            guard name.hasSuffix(".deleted"), let id = UUID(uuidString: String(name.dropLast(8))) else { continue }
            if try FileSystemSupport.Stamp.existing(blob(id, in: directory)) != nil,
               try FileSystemSupport.Stamp.existing(url) != nil { throw unsettledCopiesError }
        }
        if let error = failure.error { throw error }
    }
    private static var unsettledCopiesError: FMError {
        .unsupported("Two copies of a private file still need review. No library was replaced. Lock the library and use Copy Encrypted Library, or copy the entire encrypted library folder in Files, to keep both copies.")
    }
    /// Fresh recovery accepts a raw, locked copy as its input. Without changing that
    /// input, choose one only when its *entire* contents establish a safe winner.
    static func recoverableInput(_ id: UUID, in directory: URL, size: UInt64, master: SymmetricKey) throws -> URL {
        let live = blob(id, in: directory), saved = aside(id, in: directory)
        guard let savedStamp = try FileSystemSupport.Stamp.existing(saved) else { return live }
        guard let liveStamp = try FileSystemSupport.Stamp.existing(live) else { return saved }
        let choice = try recoveryChoice(live: live, saved: saved, id: id, expectedSize: size, master: master)
        guard try FileSystemSupport.Stamp(live) == liveStamp, try FileSystemSupport.Stamp(saved) == savedStamp else {
            throw FMError.conflict
        }
        switch choice {
        case .live: return live
        case .saved: return saved
        case .unsettled: throw unsettledCopiesError
        }
    }

    // MARK: Files without a record

    /// Encrypted file data that no record references: files of an import interrupted by a
    /// crash, or of changes lost to damage.
    public func unreferencedData(session token: UUID? = nil) throws -> FolderStatistics {
        let s = try current(session: token)
        var result = FolderStatistics()
        for orphan in try orphans(s) {
            guard let stamp = try? FileSystemSupport.Stamp(orphan.url) else { continue }
            result.files += 1; result.bytes += Int64(stamp.length)
        }
        return result
    }
    /// Only names are read, however large the library; the data of unfinished crossings is theirs.
    private func orphans(_ s: Session) throws -> [(url: URL, id: UUID)] {
        var found: [(url: URL, id: UUID)] = [], count = 0
        for name in try fm.contentsOfDirectory(atPath: s.directory.path) {
            count += 1; if count & 1023 == 0 { try Task.checkCancellation() }
            guard name.utf8.count == 40, name.hasSuffix(".dat"), let id = UUID(uuidString: String(name.dropLast(4))),
                  name == id.uuidString.lowercased() + ".dat", !s.inventory.ownsStorage(id) else { continue }
            found.append((s.directory.appendingPathComponent(name), id))
        }
        guard !found.isEmpty else { return [] }
        let claimed = Self.crossingClaims(in: transferDirectory(s), master: s.master)
        return found.filter { !claimed.contains($0.id) }
    }
    /// Gives every authentic file without a record a record again, in "Recovered Files"
    /// (or back in its folder, under its name, when a surviving change record says where
    /// it was). Nothing is deleted. Returns how many files were recovered.
    @discardableResult
    public func recoverLostFiles(session token: UUID? = nil) throws -> Int { try rescue(try current(session: token), hints: [:]) }

    func rescue(_ s: Session, hints: [UUID: LibraryItem]) throws -> Int {
        let inventory = s.inventory
        var upserts: [LibraryItem] = [], rescued = 0
        var folder: UUID?, names = NameClaims(inventory)
        /// "Recovered Files" at the top level: the existing folder, or a new one.
        func recoveredFolder() throws -> UUID {
            if let folder { return folder }
            let name = "Recovered Files"
            if let existing = inventory.owner(ofName: FileNaming.key(name), in: nil), inventory[existing]?.folder == true {
                folder = existing; return existing
            }
            var made = LibraryItem(name: name, folder: true)
            made.name = try names.claim(name, folder: true, in: nil)
            upserts.append(made); folder = made.id
            return made.id
        }
        func record() throws {
            try commit(InventoryChange(upserts: upserts))
            upserts.removeAll(keepingCapacity: true); names = NameClaims(inventory)
        }
        for orphan in try orphans(s) {
            try Task.checkCancellation()
            let size: Int64, head: Data
            do {
                let reader = try CryptoReader(url: orphan.url, master: s.master, expectedID: orphan.id)
                defer { reader.revoke() }
                size = Int64(reader.size)
                // A damaged first record must not hide all the authentic ones after it.
                do { head = try reader.read(offset: 0, count: FileSniffer.prefix) }
                catch let error where KeyDerivation.isDamage(error) { head = Data() }
            } catch let error where KeyDerivation.isDamage(error) || (error as? FMError) == .invalidPath { continue } // Foreign or broken: not ours to adopt.
            catch is CancellationError { throw CancellationError() }
            catch { s.needsRecovery = true; continue } // It may read next time; the others need not wait for it.

            var item: LibraryItem, parent: UUID?
            if let hint = hints[orphan.id], hint.size == size, hint.parent == nil || inventory.isLiveFolder(hint.parent) {
                // Back where it was, under its name.
                item = hint; item.trashed = nil; parent = hint.parent
                if inventory[item.id] != nil { item.id = UUID() }
            } else {
                item = LibraryItem(id: inventory[orphan.id] == nil ? orphan.id : UUID(), name: "Recovered File." + FileSniffer.fileExtension(for: head), size: size)
                item.modified = (try? FileSystemSupport.Stamp(orphan.url))?.modified ?? item.modified
                if let hint = hints[orphan.id], hint.size == size { item.name = hint.name; item.modified = hint.modified; item.annotation = hint.annotation; item.thumbnail = hint.thumbnail }
                parent = try recoveredFolder()
            }
            item.contentID = item.id == orphan.id ? nil : orphan.id
            item.parent = parent
            item.name = try names.claim(for: item)
            upserts.append(item); rescued += 1
            // Large rescues are recorded in steps, so progress survives an interruption.
            if upserts.count >= 5_000 { try record() }
        }
        if !upserts.isEmpty { try record() }
        return rescued
    }

    // MARK: Checking

    /// Reads every file completely and returns those that no longer hold what was written. Nothing is changed, the
    /// library stays usable meanwhile, and locking stops it. `progress`: bytes done and all, files done and all.
    public func verifyFiles(session token: UUID? = nil, progress: @escaping @Sendable (Int64, Int64, Int, Int) -> Void = { _, _, _, _ in }) async throws -> [LibraryItem] {
        let s = try current(session: token), lease = lease(s)
        defer { retire(lease) }
        let files = s.inventory.exportSnapshot().items.values.filter { !$0.folder }
        let suspects = try await BackgroundWork.run(priority: .utility) { () throws -> [LibraryItem] in
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            var done: Int64 = 0, found: [LibraryItem] = []
            for (index, item) in files.enumerated() {
                try Task.checkCancellation()
                let before = done
                do {
                    try lease.readStored(item.storageID) { reader in
                        guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
                        try reader.forEachRecord { record, _ in
                            if record & 15 == 15 { progress(before + Int64((record + 1) * UInt64(CryptoReader.chunkSize)), total, index, files.count) }
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { _ = try lease.master(); found.append(item) }
                done += item.size; progress(done, total, index + 1, files.count)
            }
            return found
        }
        try requireOpen(s)
        // A file replaced or deleted meanwhile was not damaged.
        return suspects.filter { s.inventory[$0.id]?.storageID == $0.storageID }
    }

    /// Reads random chunks of random files to find damage early. Returns the names of
    /// files that failed authentication.
    public func verifySample(files limit: Int = 24, session token: UUID? = nil) async throws -> [String] {
        let s = try current(session: token)
        guard limit > 0 else { return [] }
        // Reservoir sampling: one pass, no copy of a 2,000,000-item inventory.
        var files: [LibraryItem] = [], seen = 0
        for item in s.inventory.items.values where !item.folder {
            seen += 1
            if seen & 4095 == 0 { try Task.checkCancellation() }
            if files.count < limit { files.append(item) }
            else { let slot = Int.random(in: 0..<seen); if slot < limit { files[slot] = item } }
        }
        let lease = lease(s)
        defer { retire(lease) }
        let suspects = try await BackgroundWork.run(priority: .utility) { [files] in
            try files.filter { item in
                try Task.checkCancellation()
                do {
                    try lease.read(Self.blob(item.storageID, in: lease.directory), id: item.storageID) { reader in
                        guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
                        if reader.size > 0 { _ = try reader.read(offset: UInt64.random(in: 0..<reader.size), count: 1) }
                    }
                    return false
                } catch is CancellationError { throw CancellationError() }
                catch FMError.locked { throw FMError.locked }
                catch { return true }
            }
        }
        try requireOpen(s)
        // A file replaced or removed meanwhile was not damaged.
        return suspects.filter { s.inventory[$0.id]?.storageID == $0.storageID }.map(\.name)
    }
}
