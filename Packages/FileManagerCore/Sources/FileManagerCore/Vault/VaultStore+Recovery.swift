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
                let fm = FileManager.default
                if !fm.fileExists(atPath: blob(item.storageID, in: directory).path), !fm.fileExists(atPath: aside(item.storageID, in: directory).path) {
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
    func settleSetAside(_ s: Session, uncertain: Bool) throws {
        let suffix = ".deleted"
        for name in try fm.contentsOfDirectory(atPath: s.directory.path) where name.hasSuffix(suffix) {
            guard let id = UUID(uuidString: String(name.dropLast(suffix.count))) else { continue }
            let file = s.directory.appendingPathComponent(name), data = Self.blob(id, in: s.directory)
            do {
                try Task.checkCancellation()
                guard try FileSystemSupport.Stamp.existing(file) != nil else { continue }
                if s.inventory.ownsStorage(id) || uncertain {
                    if try FileSystemSupport.Stamp.existing(data) == nil { try FileSystemSupport.move(file, to: data); continue }
                    // Both exist: data never changes, so either will do as long as it is whole.
                    if (try? CryptoReader(url: data, master: s.master, expectedID: id)) == nil,
                       (try? CryptoReader(url: file, master: s.master, expectedID: id)) != nil {
                        try FileSystemSupport.replace(data, with: file); continue
                    }
                }
                try FileSystemSupport.remove(file)
            } catch is CancellationError { throw CancellationError() }
            catch FMError.invalidPath { continue } // Not a file of ours.
            catch { s.needsRecovery = true }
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
