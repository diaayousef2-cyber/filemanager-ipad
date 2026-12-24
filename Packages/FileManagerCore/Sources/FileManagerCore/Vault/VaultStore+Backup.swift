import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Encrypted backups of the open library (and, from the main one, of the second).
extension VaultStore {
    /// One library as it was when the backup began.
    private struct Source: @unchecked Sendable {
        let directory: URL, target: URL
        let records: [UUID: LibraryItem]
        let main: Bool, vault: UUID
        let lease: KeyLease
    }
    /// Copies the open library, still encrypted, into a new folder inside `parent`, and
    /// authenticates every chunk on the way. The copy opens with the passcode on any device
    /// and in the Windows recovery tool. A damaged file does not stop the backup: it is
    /// left out and named in the report, and everything else is copied.
    ///
    /// The small files that must agree with each other are copied in one actor turn. File data never
    /// changes once written, so it is copied outside the actor: the library stays usable, whatever is
    /// changed meanwhile belongs to the next backup, and locking stops this one.
    @discardableResult
    public func backup(into parent: URL, session token: UUID? = nil, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> BackupReport {
        let s = try current(session: token)
        try requireOutside(parent)
        try s.ledger.settle(s.inventory.items.values)
        try s.ledger.checkFiles()
        let name = try Self.stampedName("Private Library Backup", in: parent)
        let staging = try Self.makeStage(".FileManager-backup-", in: parent)
        defer { Self.dropStage(staging) }
        let index = staging.appendingPathComponent("Index", isDirectory: true)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)

        let main = Source(directory: s.directory, target: index, records: s.inventory.exportSnapshot().items, main: true, vault: s.catalog.vaultID, lease: lease(s))
        suspendRemoval(s)
        defer { retire(main.lease); resumeRemoval(s) }
        try Self.copyDocuments(of: main)
        let second = s.main ? s.spare : nil, directory = parent.appendingPathComponent(name, isDirectory: true)
        // The main library is open, so nothing changes the second one while it is read.
        let spareLease = second.map { KeyLease(master: $0.master, directory: $0.directory(in: root)) }
        if let spareLease { register(spareLease) }
        defer { if let spareLease { retire(spareLease) } }
        let damaged = try await BackgroundWork.run(priority: .utility) { () throws -> [String] in
            var sources = [main]
            // Check the small required documents for *both* libraries before spending
            // hours copying media. Neither a partial nor an invalid backup is published.
            if let second, let spareLease { sources.append(try Self.secondSource(second, lease: spareLease, index: index)) }
            let total = sources.reduce(Int64(0)) { $0 + $1.records.values.reduce(0) { $0 + ($1.folder ? 0 : $1.size) } }
            try FileSystemSupport.requireSpace(UInt64(max(0, total)), near: staging)
            var done: Int64 = 0, damaged: [String] = []
            for source in sources {
                try Self.copyData(of: source, done: &done, total: total, damaged: &damaged, progress: progress)
                let lost = try Self.copyReading(from: source.directory, to: source.target) { try source.lease.master() }
                if lost > 0 { damaged.append(source.main ? "Saved web pages (\(lost))" : "Second library file") }
                try FileSystemSupport.synchronizeDirectory(source.target)
            }
            try Self.sealStage(staging, index: index)
            return damaged
        }
        // Nothing appears after a lock or a cancellation, and once it has appeared the backup is done.
        try requireOpen(s)
        try Self.finishStage(staging, as: directory)
        return BackupReport(folder: directory, damaged: damaged)
    }
    private static func secondSource(_ spare: SpareLibrary, lease: KeyLease, index: URL) throws -> Source {
        let loaded = try VaultLedger.load(from: lease.directory, master: spare.master)
        guard loaded.ledger.pending == nil else {
            throw FMError.unsupported("The second library needs recovery before backup. Open it first.")
        }
        let target = spare.directory(in: index)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let source = Source(directory: lease.directory, target: target, records: loaded.items, main: false, vault: spare.vault, lease: lease)
        try copyDocuments(of: source)
        try loaded.ledger.checkFiles()
        return source
    }
    /// The catalog, the inventory with its journal, and the sealed documents, all checked.
    private static func copyDocuments(of library: Source) throws {
        let fm = FileManager.default, master = try library.lease.master()
        let plain = [VaultCatalog.fileName, VaultCatalog.copyName, VaultLedger.journalName]
        for name in plain + Document.all.map(\.name) {
            try Task.checkCancellation()
            let source = library.directory.appendingPathComponent(name), target = library.target.appendingPathComponent(name)
            guard let stamp = try FileSystemSupport.Stamp.existing(source) else {
                if name == VaultLedger.journalName { throw FMError.conflict }
                continue
            }
            if let document = Document.all.first(where: { $0.name == name }) {
                // A checked backup must satisfy the same contract as a strict restore. Write the original
                // verified bytes, never encrypt again. Removable volumes may not support iPad
                // file-protection attributes; these bytes are already encrypted.
                try document.verified(at: source, master: master).write(to: target, options: .withoutOverwriting)
            } else { try fm.copyItem(at: source, to: target) }
            guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            try FileSystemSupport.synchronizeData(handle, at: target)
        }
        guard try VaultCatalog.read(library.target).vaultID == library.vault else { throw FMError.conflict }
        let snapshot = library.directory.appendingPathComponent(VaultLedger.snapshotName)
        let reader = try CryptoReader(url: snapshot, master: master, domain: VaultLedger.domain)
        defer { reader.revoke() }
        try reader.copyVerified(to: library.target.appendingPathComponent(VaultLedger.snapshotName), master: master, domain: VaultLedger.domain)
    }
    private static func copyData(of library: Source, done: inout Int64, total: Int64, damaged: inout [String], progress: @Sendable (Int64, Int64) -> Void) throws {
        for item in library.records.values where !item.folder {
            try Task.checkCancellation()
            let master = try library.lease.master(), before = done
            do {
                try library.lease.readStored(item.storageID) { reader in
                    try reader.copyVerified(to: blob(item.storageID, in: library.target), master: master, expectedSize: UInt64(item.size)) { bytes in
                        progress(before + min(bytes, item.size), total)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                guard isDamagedSource(error, item.storageID, in: library.directory) else { throw error }
                damaged.append(library.main ? item.name : "Second library file")
            }
            done += item.size; progress(done, total)
        }
    }
    /// The file itself is gone or damaged, as opposed to a device that cannot be read or written:
    /// a missing path only counts when it is the source that is missing, not an unplugged destination.
    static func isDamagedSource(_ error: Error, _ storage: UUID, in directory: URL) -> Bool {
        if KeyDerivation.isDamage(error) || error is CryptoKitError { return true }
        let fm = FileManager.default
        return FileSystemSupport.isMissing(error) && !fm.fileExists(atPath: blob(storage, in: directory).path)
            && !fm.fileExists(atPath: aside(storage, in: directory).path)
    }
}
