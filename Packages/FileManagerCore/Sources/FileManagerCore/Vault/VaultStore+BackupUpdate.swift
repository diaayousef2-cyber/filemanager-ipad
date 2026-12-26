import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Bringing an earlier backup up to date: only new files are written, instead of the whole library once more.
///
/// The backup is complete and can be restored wherever this is stopped (the app ends, the drive is pulled out or
/// full, the library locks). `updateFolder` in it says that an update began; what no record names is then ignored.
/// 1. New files, and those the backup holds only damaged, are written under other names and moved in, each in one rename.
///    Every file that is there already is read and authenticated, never taken for good by its size or date.
/// 2. The new inventory takes the place of the old one in one rename. Its journal is empty and the inventory before
///    it stays as `inventory-previous.dat`, as after a compaction, so an old journal beside it means nothing.
/// 3. Lists, saved pages and the catalog follow, and only then what the library no longer has is removed.
extension VaultStore {
    static let updateFolder = ".backup-update"
    static func isBeingUpdated(_ index: URL) -> Bool { (try? FileSystemSupport.requireDirectory(index.appendingPathComponent(updateFolder))) != nil }

    /// An earlier backup of the open library, and how it differs from the library now.
    public struct BackupUpdate: Sendable {
        /// The backup's own folder.
        public let folder: URL
        /// Files to be written, and their bytes.
        public fileprivate(set) var added = 0, bytes: Int64 = 0
        /// Files of the backup that are no longer in the library.
        public fileprivate(set) var removed = 0
        fileprivate let index: URL, session: UUID
    }

    /// The newest backup of the open library in the chosen folder, or the chosen folder itself. Nothing is changed.
    public func backupToUpdate(in chosen: URL, session token: UUID? = nil) async throws -> BackupUpdate? {
        let s = try current(session: token), vault = s.catalog.vaultID
        func ours(_ index: URL) -> Bool { ((try? VaultCatalog.copies(index)) ?? []).contains { $0.vaultID == vault } }
        let names = ((try? fm.contentsOfDirectory(atPath: chosen.path)) ?? []).filter { $0.hasPrefix(Self.backupTitle) }.sorted().reversed()
        let places = [(chosen, chosen), (chosen, chosen.appendingPathComponent("Index", isDirectory: true))]
            + names.map { chosen.appendingPathComponent($0, isDirectory: true) }.map { ($0, $0.appendingPathComponent("Index", isDirectory: true)) }
        guard let (folder, index) = places.first(where: { ours($0.1) }) else { return nil }
        try requireOutside(index)
        let second = s.main ? s.spare : nil, records = s.inventory.exportSnapshot().items
        let lease = lease(s), spareLease = second.map { KeyLease(master: $0.master, directory: $0.directory(in: root)) }
        if let spareLease { register(spareLease) }
        defer { retire(lease); if let spareLease { retire(spareLease) } }
        let session = s.albumSession
        let update = try await BackgroundWork.run { () throws -> BackupUpdate in
            var update = BackupUpdate(folder: folder, index: index, session: session)
            func compare(_ now: [UUID: LibraryItem], _ folder: URL, _ master: SymmetricKey) throws {
                // One that cannot be read is written again completely.
                let old: [UUID: LibraryItem]
                do { old = try VaultLedger.load(from: folder, master: master).items }
                catch let error where !(error is CancellationError) { _ = error; old = [:] }
                for item in now.values where !item.folder {
                    if try FileSystemSupport.Stamp.existing(Self.blob(item.storageID, in: folder)) == nil { update.added += 1; update.bytes += item.size }
                }
                for item in old.values where !item.folder && now[item.id] == nil { update.removed += 1 }
            }
            try compare(records, index, lease.master())
            if let second, let spareLease {
                try compare(VaultLedger.load(from: spareLease.directory, master: spareLease.master()).items, second.directory(in: index), spareLease.master())
            }
            return update
        }
        try requireOpen(s)
        return update
    }

    /// Brings `update.folder` up to date. The report says how many files were written.
    public func updateBackup(_ update: BackupUpdate, skipping approved: BackupListReview? = nil,
                             progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> BackupReport {
        let s = try current(session: update.session), index = update.index
        if let approved, approved.session != s.albumSession { throw FMError.locked }
        try requireOutside(index)
        let place = index.standardizedFileURL.path
        guard updatingBackups.insert(place).inserted else { throw FMError.unsupported("This backup is being updated already. Wait until that is done.") }
        defer { updatingBackups.remove(place) }
        try Self.requireNoUnsettledCopies(in: s.directory)
        try s.ledger.settle(s.inventory.items.values)
        try s.ledger.checkFiles()
        guard try VaultCatalog.copies(index).contains(where: { $0.vaultID == s.catalog.vaultID }) else { throw FMError.conflict }
        let stage = index.appendingPathComponent(Self.updateFolder, isDirectory: true), resumed = Self.isBeingUpdated(index)
        // An unfinished update is known by this folder: it is emptied, never away for a moment.
        if resumed { for name in try fm.contentsOfDirectory(atPath: stage.path) { try FileSystemSupport.remove(stage.appendingPathComponent(name)) } }
        else { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        var begun = false
        // Until something else in the backup has changed it is the finished one it was.
        defer { if !begun, !resumed { try? fm.removeItem(at: stage) } }
        try FileSystemSupport.synchronizeDirectory(index)

        let known = Set(s.metadataRevisions.compactMap { $0.value.stamp != nil ? $0.key : nil })
        let main = Source(directory: s.directory, target: stage, records: s.inventory.exportSnapshot().items, main: true, vault: s.catalog.vaultID, knownLists: known, lease: lease(s))
        suspendRemoval(s)
        defer { retire(main.lease); resumeRemoval(s) }
        let mainIssues = try Self.copyDocuments(of: main, approved: approved, inventory: false)
        let second = s.main ? s.spare : nil, sessionID = s.albumSession
        let spareLease = second.map { KeyLease(master: $0.master, directory: $0.directory(in: root)) }
        if let spareLease { register(spareLease) }
        defer { if let spareLease { retire(spareLease) } }
        let prepared = try await BackgroundWork.run(priority: .utility) { () throws -> (libraries: [(source: Source, place: URL)], issues: [BackupListReview.Entry]) in
            var libraries: [(source: Source, place: URL)] = [], issues = mainIssues
            if let second, let spareLease {
                let (spare, more) = try Self.secondSource(second, lease: spareLease, index: stage, approved: approved, inventory: false)
                libraries.append((spare, second.directory(in: index))); issues += more
            }
            libraries.append((main, index))
            guard issues.allSatisfy({ approved?.entries.contains($0) == true }) else { throw BackupListReview(session: sessionID, entries: issues) }
            return (libraries, issues)
        }
        begun = true
        let result = try await BackgroundWork.run(priority: .utility) { () throws -> (written: Int, damaged: [String]) in
            try FileSystemSupport.requireSpace(UInt64(max(0, update.bytes)), near: stage)
            let total = prepared.libraries.reduce(Int64(0)) { $0 + $1.source.records.values.reduce(0) { $0 + ($1.folder ? 0 : $1.size) } }
            var done: Int64 = 0, written = 0, damaged: [String] = []
            for (source, place) in prepared.libraries {
                if try !Self.exists(place) {
                    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
                    try FileSystemSupport.synchronizeDirectory(place.deletingLastPathComponent())
                }
                try Self.addMissing(from: source, to: place, done: &done, total: total, written: &written, damaged: &damaged, progress: progress)
            }
            // The second library first: the main one's catalog names it.
            for (source, place) in prepared.libraries {
                try Self.requireNoUnsettledCopies(in: source.directory)
                try Self.switchOver(source, place: place)
                let lost = try Self.updateReading(from: source, to: place)
                if lost > 0 { damaged.append(source.main ? "Saved web pages (\(lost))" : "Second library file") }
            }
            try Self.sealStage(index.deletingLastPathComponent(), index: index)
            for (source, place) in prepared.libraries { try Self.removeUnneeded(source, in: place) }
            if let second {
                // A second library that was erased since.
                for name in try FileManager.default.contentsOfDirectory(atPath: index.path) where UUID(uuidString: name) != nil && name != second.folder.uuidString.lowercased() {
                    let old = index.appendingPathComponent(name, isDirectory: true)
                    if VaultCatalog.exists(in: old) { try FileSystemSupport.remove(old) }
                }
            }
            try FileSystemSupport.synchronizeDirectory(index)
            try FileSystemSupport.remove(stage)
            try FileSystemSupport.synchronizeDirectory(index)
            return (written, damaged)
        }
        // Finished, also when the library closed just now. Its name says of when it is, where it may be changed.
        var folder = update.folder
        let parent = folder.deletingLastPathComponent()
        if folder.lastPathComponent.hasPrefix(Self.backupTitle), let name = try? Self.stampedName(Self.backupTitle, in: parent),
           case let renamed = parent.appendingPathComponent(name, isDirectory: true), (try? FileSystemSupport.move(folder, to: renamed)) != nil {
            folder = renamed
            try? FileSystemSupport.synchronizeDirectory(parent)
        }
        return BackupReport(folder: folder, damaged: result.damaged, skippedLists: prepared.issues.map(\.label), updated: result.written)
    }

    private static func exists(_ folder: URL) throws -> Bool {
        do { try FileSystemSupport.requireDirectory(folder); return true }
        catch let error where FileSystemSupport.isMissing(error) { return false }
    }
    /// Every record of the file opens and it is as long as it should be. Whatever else it is, it is written again.
    private static func isSound(_ file: URL, _ item: LibraryItem, lease: KeyLease, progress: (Int64) -> Void) throws -> Bool {
        let master = try lease.master()
        do {
            guard try FileSystemSupport.Stamp.existing(file) != nil else { return false }
            let reader = try CryptoReader(url: file, master: master, expectedID: item.storageID)
            return try lease.hold(reader) {
                guard reader.size == UInt64(item.size) else { return false }
                try reader.forEachRecord { index, _ in if index & 15 == 15 { progress(Int64((index + 1) * UInt64(CryptoReader.chunkSize))) } }
                return true
            }
        } catch is CancellationError { throw CancellationError() } catch {
            _ = try lease.master() // Closed meanwhile: that is no damage.
            return false
        }
    }
    private static func addMissing(from library: Source, to place: URL, done: inout Int64, total: Int64, written: inout Int, damaged: inout [String],
                                   progress: @Sendable (Int64, Int64) -> Void) throws {
        for item in library.records.values where !item.folder {
            try Task.checkCancellation()
            let before = done, file = blob(item.storageID, in: place), part = library.target.appendingPathComponent(item.storageID.uuidString.lowercased() + ".part")
            func report(_ bytes: Int64) { progress(before + min(bytes, item.size), total) }
            if try !isSound(file, item, lease: library.lease, progress: report) {
                do {
                    let master = try library.lease.master()
                    try library.lease.readStored(item.storageID) { try $0.copyVerified(to: part, master: master, expectedSize: UInt64(item.size), progress: report) }
                    try FileSystemSupport.replace(file, with: part)
                    written += 1
                } catch is CancellationError { throw CancellationError() } catch {
                    guard isDamagedSource(error, item.storageID, in: library.directory) else { throw error }
                    damaged.append(library.main ? item.name : "Second library file")
                }
            }
            done += item.size; progress(done, total)
        }
        try FileSystemSupport.synchronizeDirectory(place)
    }
    private static func switchOver(_ library: Source, place: URL) throws {
        let stage = library.target, fm = FileManager.default, master = try library.lease.master()
        func put(_ name: String, as target: String? = nil) throws {
            try FileSystemSupport.replace(place.appendingPathComponent(target ?? name), with: stage.appendingPathComponent(name))
            try FileSystemSupport.synchronizeDirectory(place)
        }
        try VaultLedger.create(in: stage, master: master, items: Array(library.records.values))
        for name in [VaultLedger.snapshotName, VaultLedger.journalName] { try syncBackupFile(stage.appendingPathComponent(name)) }
        if try FileSystemSupport.Stamp.existing(place.appendingPathComponent(VaultLedger.snapshotName)) != nil {
            let copy = stage.appendingPathComponent(VaultLedger.previousName)
            try StorageFaults.pass(.write(copy))
            try fm.copyItem(at: place.appendingPathComponent(VaultLedger.snapshotName), to: copy)
            try syncBackupFile(copy)
            try put(VaultLedger.previousName)
        }
        try put(VaultLedger.snapshotName)
        try put(VaultLedger.journalName)
        // A list that is damaged in the library, or gone from it, stays as the backup has it.
        for document in Document.all where try FileSystemSupport.Stamp.existing(stage.appendingPathComponent(document.name)) != nil { try put(document.name) }
        let receipt = place.appendingPathComponent(omissionFile)
        if try FileSystemSupport.Stamp.existing(receipt) != nil, let omitted = try? backupOmissions(in: place, master: master),
           omitted.allSatisfy({ fm.fileExists(atPath: place.appendingPathComponent($0).path) }) { try FileSystemSupport.unlinkFile(receipt) }
        for name in [VaultCatalog.copyName, VaultCatalog.fileName] where try FileSystemSupport.Stamp.existing(stage.appendingPathComponent(name)) != nil { try put(name) }
    }
    /// Saved web pages never change once written, unless one was saved again: then its files differ.
    private static func updateReading(from library: Source, to place: URL) throws -> Int {
        let key: @Sendable () throws -> SymmetricKey = { try library.lease.master() }
        let source = readingFolders(in: library.directory, key: key), copied = readingFolders(in: library.target, key: key), output = readingFolders(in: place, key: key)
        let lost = try copyReading(from: library.directory, to: library.target, key: key) { id in
            guard let old = try? FileManager.default.contentsOfDirectory(atPath: output.folder(id).path), let now = try? FileManager.default.contentsOfDirectory(atPath: source.folder(id).path),
                  Set(old) == Set(now) else { return false }
            return now.allSatisfy { name in
                guard let bytes = try? BoundedIO.read(source.folder(id).appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28) else { return false }
                return (try? BoundedIO.read(output.folder(id).appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28)) == bytes
            }
        }
        let new = try copied.pages()
        guard !new.isEmpty else { return lost }
        if try !exists(output.root) { try FileManager.default.createDirectory(at: output.root, withIntermediateDirectories: false) }
        for id in new {
            let target = output.folder(id), page = copied.folder(id)
            guard try exists(target) else { try FileSystemSupport.move(page, to: target); continue }
            // Not every drive can exchange two folders. File by file, none is ever missing.
            let names = Set(try FileManager.default.contentsOfDirectory(atPath: page.path))
            for name in names.sorted(by: >) { try FileSystemSupport.replace(target.appendingPathComponent(name), with: page.appendingPathComponent(name)) }
            for name in try FileManager.default.contentsOfDirectory(atPath: target.path) where !names.contains(name) { try FileSystemSupport.unlinkFile(target.appendingPathComponent(name)) }
            try FileSystemSupport.synchronizeDirectory(target)
        }
        try FileSystemSupport.synchronizeDirectory(output.root)
        return lost
    }
    private static func removeUnneeded(_ library: Source, in place: URL) throws {
        let kept = Set(library.records.values.lazy.filter { !$0.folder }.map(\.storageID))
        for name in try FileManager.default.contentsOfDirectory(atPath: place.path) {
            guard let suffix = [".dat", ".deleted"].first(where: name.hasSuffix), let id = UUID(uuidString: String(name.dropLast(suffix.count))),
                  suffix == ".deleted" || !kept.contains(id) else { continue }
            try FileSystemSupport.unlinkFile(place.appendingPathComponent(name))
        }
        let previous = place.appendingPathComponent(VaultLedger.previousName)
        if try FileSystemSupport.Stamp.existing(previous) != nil { try FileSystemSupport.unlinkFile(previous) }
        let source = readingFolders(in: library.directory) { try library.lease.master() }, output = readingFolders(in: place) { try library.lease.master() }
        try output.remove(output.pages().subtracting(source.pages()))
        try FileSystemSupport.synchronizeDirectory(place)
    }
}
