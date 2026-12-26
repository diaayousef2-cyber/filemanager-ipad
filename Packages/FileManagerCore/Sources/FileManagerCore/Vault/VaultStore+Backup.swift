import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Encrypted backups of the open library (and, from the main one, of the second).
extension VaultStore {
    static let backupTitle = "Private Library Backup"
    /// One library as it was when the backup began.
    struct Source: @unchecked Sendable {
        let directory: URL, target: URL
        let records: [UUID: LibraryItem]
        let main: Bool, vault: UUID
        let knownLists: Set<String>
        let lease: KeyLease
    }
    /// A one-session review of the exact damaged optional lists. Callers cannot manufacture
    /// approval for a different list, library or revision. No keys or file contents leave the actor.
    public struct BackupListReview: LocalizedError, Sendable {
        struct Entry: Equatable, Sendable {
            let vault: UUID, name: String, label: String
            let stamp: FileSystemSupport.Stamp?
        }
        let session: UUID
        let entries: [Entry]
        public var lists: [String] { entries.map(\.label) }
        public var errorDescription: String? { "Some lists cannot be backed up: " + lists.joined(separator: ", ") + "." }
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
    public func backup(into parent: URL, session token: UUID? = nil, skipping approved: BackupListReview? = nil, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> BackupReport {
        let s = try current(session: token)
        if let approved, approved.session != s.albumSession { throw FMError.locked }
        let sessionID = s.albumSession
        try requireOutside(parent)
        try Self.requireNoUnsettledCopies(in: s.directory)
        try s.ledger.settle(s.inventory.items.values)
        try s.ledger.checkFiles()
        let name = try Self.stampedName(Self.backupTitle, in: parent)
        let staging = try Self.makeStage(".FileManager-backup-", in: parent)
        defer { Self.dropStage(staging) }
        let index = staging.appendingPathComponent("Index", isDirectory: true)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)

        let known = Set(s.metadataRevisions.compactMap { $0.value.stamp != nil ? $0.key : nil })
        let main = Source(directory: s.directory, target: index, records: s.inventory.exportSnapshot().items, main: true, vault: s.catalog.vaultID, knownLists: known, lease: lease(s))
        suspendRemoval(s)
        defer { retire(main.lease); resumeRemoval(s) }
        let mainIssues = try Self.copyDocuments(of: main, approved: approved)
        try s.ledger.checkFiles()
        let second = s.main ? s.spare : nil, directory = parent.appendingPathComponent(name, isDirectory: true)
        // The main library is open, so nothing changes the second one while it is read.
        let spareLease = second.map { KeyLease(master: $0.master, directory: $0.directory(in: root)) }
        if let spareLease { register(spareLease) }
        defer { if let spareLease { retire(spareLease) } }
        let result = try await BackgroundWork.run(priority: .utility) { () throws -> (damaged: [String], skipped: [String]) in
            var sources = [main], issues = mainIssues
            // Review both libraries together, before copying any file contents. If the user
            // declines, times out or locks, no finished backup or suspended operation remains.
            if let second, let spareLease {
                let (spare, more) = try Self.secondSource(second, lease: spareLease, index: index, approved: approved)
                sources.append(spare)
                issues += more
            }
            try Task.checkCancellation()
            guard issues.allSatisfy({ approved?.entries.contains($0) == true }) else {
                throw BackupListReview(session: sessionID, entries: issues)
            }
            let total = sources.reduce(Int64(0)) { $0 + $1.records.values.reduce(0) { $0 + ($1.folder ? 0 : $1.size) } }
            try FileSystemSupport.requireSpace(UInt64(max(0, total)), near: staging)
            var done: Int64 = 0, damaged: [String] = []
            for source in sources {
                let omitted = issues.filter { $0.vault == source.vault }.map(\.name)
                if !omitted.isEmpty { try Self.recordBackupOmissions(omitted, in: source.target, master: source.lease.master()) }
                try Self.copyData(of: source, done: &done, total: total, damaged: &damaged, progress: progress)
                let lost = try Self.copyReading(from: source.directory, to: source.target) { try source.lease.master() }
                if lost > 0 { damaged.append(source.main ? "Saved web pages (\(lost))" : "Second library file") }
                try FileSystemSupport.synchronizeDirectory(source.target)
            }
            try Self.sealStage(staging, index: index)
            return (damaged, issues.map(\.label))
        }
        // Revalidate *both* sources after all copying. While the spare was copying or the
        // stage was sealing, Files could have added an alternate to the already-copied main
        // library. Move the existing checks here; do not add another pass through either tree.
        try requireOpen(s)
        try Self.requireNoUnsettledCopies(in: s.directory)
        if let spareLease { try Self.requireNoUnsettledCopies(in: spareLease.directory) }
        try Task.checkCancellation()
        try Self.finishStage(staging, as: directory)
        return BackupReport(folder: directory, damaged: result.damaged, skippedLists: result.skipped)
    }
    static func secondSource(_ spare: SpareLibrary, lease: KeyLease, index: URL, approved: BackupListReview?, inventory: Bool = true) throws -> (Source, [BackupListReview.Entry]) {
        try requireNoUnsettledCopies(in: lease.directory)
        let loaded = try VaultLedger.load(from: lease.directory, master: spare.master)
        guard loaded.ledger.pending == nil else {
            throw FMError.unsupported("The second library needs recovery before backup. Open it first.")
        }
        let target = spare.directory(in: index)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let source = Source(directory: lease.directory, target: target, records: loaded.items, main: false, vault: spare.vault, knownLists: [], lease: lease)
        let issues = try copyDocuments(of: source, approved: approved, inventory: inventory)
        try loaded.ledger.checkFiles()
        return (source, issues)
    }
    /// The catalog, the inventory with its journal, and the sealed documents, all checked. An update of an earlier
    /// backup writes an inventory of its own.
    static func copyDocuments(of library: Source, approved: BackupListReview?, inventory: Bool = true) throws -> [BackupListReview.Entry] {
        let fm = FileManager.default, master = try library.lease.master()
        var issues: [BackupListReview.Entry] = []
        for document in Document.all {
            try Task.checkCancellation()
            let source = library.directory.appendingPathComponent(document.name)
            // A list that was never saved isn't damaged. Files that are not regular or no
            // longer accessible are not permission to silently omit an entire library either.
            let label = library.main ? document.title : document.title + " (second library)"
            guard let stamp = try FileSystemSupport.Stamp.existing(source) else {
                if library.knownLists.contains(document.name) ||
                    approved?.entries.contains(where: { $0.vault == library.vault && $0.name == document.name }) == true {
                    issues.append(.init(vault: library.vault, name: document.name, label: label, stamp: nil))
                }
                continue
            }
            let bytes: Data
            do { bytes = try document.verified(at: source, master: master) }
            catch let error where Document.isDamagedContent(error) {
                guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
                issues.append(.init(vault: library.vault, name: document.name, label: label, stamp: stamp))
                continue
            }
            guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
            let target = library.target.appendingPathComponent(document.name)
            // Write exactly the verified ciphertext once. An output I/O error is never an
            // optional-list failure, even when the user previously approved omissions.
            try bytes.write(to: target, options: .withoutOverwriting)
            try syncBackupFile(target)
        }
        // No need to copy the (possibly large) inventory when a new decision is necessary.
        guard issues.allSatisfy({ approved?.entries.contains($0) == true }) else { return issues }
        let plain = [VaultCatalog.fileName, VaultCatalog.copyName] + (inventory ? [VaultLedger.journalName] : [])
        for name in plain {
            try Task.checkCancellation()
            let source = library.directory.appendingPathComponent(name), target = library.target.appendingPathComponent(name)
            guard let stamp = try FileSystemSupport.Stamp.existing(source) else {
                if name == VaultLedger.journalName { throw FMError.conflict }
                continue
            }
            try fm.copyItem(at: source, to: target)
            guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
            try syncBackupFile(target)
        }
        guard try VaultCatalog.read(library.target).vaultID == library.vault else { throw FMError.conflict }
        guard inventory else { return issues }
        let snapshot = library.directory.appendingPathComponent(VaultLedger.snapshotName)
        let reader = try CryptoReader(url: snapshot, master: master, domain: VaultLedger.domain)
        defer { reader.revoke() }
        try reader.copyVerified(to: library.target.appendingPathComponent(VaultLedger.snapshotName), master: master, domain: VaultLedger.domain)
        return issues
    }
    /// Without this receipt, a restore could quietly replace good lists with empty ones:
    /// a deliberately skipped document is otherwise indistinguishable from one never created.
    /// Only incomplete backups get it. It never becomes live metadata.
    static let omissionFile = "backup-omissions.dat"
    private static let omissionDomain = Data("FileManager/backup-omissions/v1".utf8)
    private static func recordBackupOmissions(_ names: [String], in folder: URL, master: SymmetricKey) throws {
        let url = folder.appendingPathComponent(omissionFile), data = Data(names.joined(separator: "\n").utf8)
        try KeyDerivation.seal(data, key: master, aad: omissionDomain).write(to: url, options: .withoutOverwriting)
        try syncBackupFile(url)
    }
    static func backupOmissions(in folder: URL, master: SymmetricKey) throws -> Set<String> {
        let url = folder.appendingPathComponent(omissionFile)
        guard let stamp = try FileSystemSupport.Stamp.existing(url) else { return [] } // healthy and older backups
        let data = try KeyDerivation.open(BoundedIO.read(url, limit: 4096), key: master, aad: omissionDomain)
        guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { throw FMError.invalidData }
        let rows = text.components(separatedBy: "\n"), names = Set(rows)
        guard names.count == rows.count, names.isSubset(of: Set(Document.all.map(\.name))) else { throw FMError.invalidData }
        return names
    }
    static func syncBackupFile(_ target: URL) throws {
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try FileSystemSupport.synchronizeData(handle, at: target)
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
