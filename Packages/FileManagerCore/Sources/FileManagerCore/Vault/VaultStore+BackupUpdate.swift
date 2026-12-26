import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Bringing an earlier backup up to date: only new files are written, instead of the whole library once more.
///
/// The backup can be restored from its committed inventory when stopped. The temporary inventory in the
/// authenticated work folder and the previous inventory prove which otherwise unlisted payloads belong to an update.
/// 1. New files, and those the backup holds only damaged, are written under other names and moved in, each in one rename.
///    Every file that is there already is read and authenticated, never taken for good by its size or date.
/// 2. The new inventory takes the place of the old one in one rename. Its journal is empty and the inventory before
///    it stays as `inventory-previous.dat`, as after a compaction, so an old journal beside it means nothing.
/// 3. Lists, saved pages and the catalog follow, and only then what the library no longer has is removed.
extension VaultStore {
    static let updateFolder = ".backup-update"
    private static var backupAsideError: FMError {
        .unsupported("This backup contains a set-aside file. It was not removed. Keep this backup and choose a different folder for a new one.")
    }
    // Unlike a filesystem attribute, this ownership witness survives backup drives without xattrs.
    // A coincidentally named user folder is never authority to empty it, or to relax restore checks.
    static func updateWorkspace(in index: URL, vault: UUID, master: SymmetricKey) -> URL {
        let domain = Data(("FileManager/backup-workspace/v1/" + vault.uuidString.lowercased()).utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: domain, using: master).prefix(16).map { String(format: "%02x", $0) }.joined()
        return index.appendingPathComponent(updateFolder, isDirectory: true).appendingPathComponent("work-" + tag, isDirectory: true)
    }
    static func isBeingUpdated(_ index: URL, vault: UUID, master: SymmetricKey) throws -> Bool {
        let work = updateWorkspace(in: index, vault: vault, master: master)
        guard try exists(work.deletingLastPathComponent()) else { return false }
        return try exists(work)
    }
    static func updateIntent(in workspace: URL, vault: UUID) -> URL {
        workspace.appendingPathComponent("intent-" + vault.uuidString.lowercased() + ".dat")
    }
    private static func retirementIntent(in workspace: URL, vault: UUID) -> URL {
        workspace.appendingPathComponent("retire-" + vault.uuidString.lowercased() + ".dat")
    }
    static func updateProofs(in workspace: URL, vault: UUID) -> [URL] {
        [retirementIntent(in: workspace, vault: vault), updateIntent(in: workspace, vault: vault)]
    }
    /// Stream an authenticated snapshot only when actual unlisted payloads need proof.
    static func proveUpdatePayloads(_ urls: [URL], master: SymmetricKey, remaining: inout Set<UUID>) throws {
        for url in urls where !remaining.isEmpty {
            guard try FileSystemSupport.Stamp.existing(url) != nil else { continue }
            let reader = try CryptoReader(url: url, master: master, domain: VaultLedger.domain)
            defer { reader.revoke() }
            try InventoryCodec.decodeSnapshot(reader, maximum: VaultLedger.maximumSnapshot) {
                if !$0.folder { remaining.remove($0.storageID) }
            }
            guard reader.stillMatchesScan(reader.openingRevision) else { throw FMError.conflict }
        }
    }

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
        try requireOutside(chosen)
        let found = try await BackgroundWork.run(priority: .utility) { () throws -> (URL, URL)? in
            func ours(_ index: URL) throws -> Bool {
                // Missing catalogs are normal in a parent folder. Permission or decoding failures aren't.
                for name in [VaultCatalog.fileName, VaultCatalog.copyName] {
                    if try FileSystemSupport.Stamp.existing(index.appendingPathComponent(name)) != nil {
                        return try VaultCatalog.copies(index).contains { $0.vaultID == vault }
                    }
                }
                return false
            }
            func childIndex(_ parent: URL) -> URL { parent.appendingPathComponent("Index", isDirectory: true) }
            // A directly selected Index can have millions of files. Two small catalog reads suffice.
            if try ours(chosen) { return (chosen, chosen) }
            if try ours(childIndex(chosen)) { return (chosen, childIndex(chosen)) }
            var names: [String] = []
            try FileSystemSupport.forEachChild(in: chosen) { url in
                if url.lastPathComponent.hasPrefix(Self.backupTitle) { names.append(url.lastPathComponent) }
            }
            for name in names.sorted(by: >) {
                try Task.checkCancellation()
                let folder = chosen.appendingPathComponent(name, isDirectory: true)
                if try ours(childIndex(folder)) { return (folder, childIndex(folder)) }
            }
            return nil
        }
        try requireOpen(s)
        guard let (folder, index) = found else { return nil }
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
                catch let error where FileSystemSupport.isMissing(error) || KeyDerivation.isDamage(error) { old = [:] }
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
        guard let earlier = try VaultCatalog.copies(index).first(where: { $0.vaultID == s.catalog.vaultID }) else { throw FMError.conflict }
        // A retired secondary library is not disposable solely because its parent has a matching
        // layout. Keep that backup intact; ordinary updates never need to scan or erase sibling directories.
        if let prior = try earlier.openSpare(using: s.master), prior.vault != s.spare?.vault || prior.folder != s.spare?.folder {
            throw FMError.unsupported("The libraries in this backup have changed. Keep the earlier backup and choose a different folder for a new one.")
        }
        let stage = Self.updateWorkspace(in: index, vault: s.catalog.vaultID, master: s.master), wrapper = stage.deletingLastPathComponent()
        let resumed = try Self.isBeingUpdated(index, vault: s.catalog.vaultID, master: s.master)
        if try Self.exists(wrapper) {
            try FileSystemSupport.forEachChild(in: wrapper) { url in
                guard url.lastPathComponent == stage.lastPathComponent else {
                    throw FMError.unsupported("This backup contains an older or unrecognized update folder. Nothing in it was removed. Keep this backup for recovery and choose a different folder for a new backup.")
                }
            }
        } else { try fm.createDirectory(at: wrapper, withIntermediateDirectories: false) }
        var begun = false
        defer { if !begun, !resumed { try? Self.finishWorkspace(stage) } }
        if resumed {
            // Keep authenticated intent snapshots while resetting scratch: they prove the custody
            // of published payloads from a previous interruption, even when the source changed since.
            let ids = [s.catalog.vaultID] + (s.spare.map { [$0.vault] } ?? [])
            let plans = Set(ids.flatMap { Self.updateProofs(in: stage, vault: $0) }.map(\.lastPathComponent))
            try FileSystemSupport.forEachChild(in: stage) { url in
                if plans.contains(url.lastPathComponent) { return }
                if url.lastPathComponent.hasPrefix("intent-") || url.lastPathComponent.hasPrefix("retire-") {
                    throw FMError.unsupported("This backup contains an unrecognized update plan. Nothing in that plan was removed. Choose a different folder for a new backup.")
                }
                try FileSystemSupport.remove(url)
            }
        } else { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        try FileSystemSupport.synchronizeDirectory(wrapper)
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
            // Prove the ownership of every proposed deletion before publishing either inventory.
            let removals = try prepared.libraries.map { try Self.removals(from: $0.source, in: $0.place, workspace: stage, resumed: resumed) }
            // A resumed update can still have payloads named only by the previous snapshot.
            // Retire them durably before replacing that witness again, even on a second interruption.
            for (i, library) in prepared.libraries.enumerated() {
                if !removals[i].retired.isEmpty {
                    try Self.pruneBlobs(in: library.place, allowed: removals[i].retired)
                }
            }
            for (i, library) in prepared.libraries.enumerated() {
                let (source, place) = library
                if try !Self.exists(place) {
                    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
                    try FileSystemSupport.synchronizeDirectory(place.deletingLastPathComponent())
                }
                // Install the intent before the first payload gets a visible storage name.
                // The same snapshot inode later becomes the committed inventory; no duplicate
                // snapshot data is written or retained on a completed update.
                try Self.prepareUpdateInventory(source, workspace: stage)
                try Self.prepareRetirementProof(source, workspace: stage, records: removals[i].claims)
                try Self.addMissing(from: source, to: place, done: &done, total: total, written: &written, progress: progress)
            }
            // The second library first: the main one's catalog names it.
            for (source, place) in prepared.libraries {
                try Self.requireNoUnsettledCopies(in: source.directory)
                try Self.switchOver(source, place: place, workspace: stage, issues: prepared.issues)
                let lost = try Self.updateReading(from: source, to: place)
                if lost > 0 { damaged.append(source.main ? "Saved web pages (\(lost))" : "Second library file") }
            }
            try Self.sealStage(index.deletingLastPathComponent(), index: index)
            for (i, library) in prepared.libraries.enumerated() {
                try Self.removeUnneeded(library.source, in: library.place, allowed: removals[i].current)
            }
            try FileSystemSupport.synchronizeDirectory(index)
            try Self.finishWorkspace(stage)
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
    private static func finishWorkspace(_ stage: URL) throws {
        // Never recursively remove the outer folder: a user may have placed files beside the work.
        let wrapper = stage.deletingLastPathComponent()
        try FileSystemSupport.remove(stage)
        try FileSystemSupport.synchronizeDirectory(wrapper)
        try FileSystemSupport.removeEmptyDirectory(wrapper)
        try FileSystemSupport.synchronizeDirectory(wrapper.deletingLastPathComponent())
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
        } catch let error where KeyDerivation.isDamage(error) {
            _ = try lease.master()
            return false
        }
    }
    private static func addMissing(from library: Source, to place: URL, done: inout Int64, total: Int64, written: inout Int,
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
                    // Updating an existing backup is not salvage. A new inventory would point to
                    // missing bytes, and pruning would then erase the last readable earlier edition.
                    let file = library.main ? item.name : "a second-library file"
                    throw FMError.unsupported("Could not back up \(file). The previous inventory was kept. To save the other readable files, make a new backup in a different folder.")
                }
            }
            done += item.size; progress(done, total)
        }
        try FileSystemSupport.synchronizeDirectory(place)
    }
    private static func prepareUpdateInventory(_ library: Source, workspace: URL) throws {
        let stage = library.target, master = try library.lease.master()
        try VaultLedger.create(in: stage, master: master, items: Array(library.records.values))
        for name in [VaultLedger.snapshotName, VaultLedger.journalName] { try syncBackupFile(stage.appendingPathComponent(name)) }
        try FileSystemSupport.replace(updateIntent(in: workspace, vault: library.vault), with: stage.appendingPathComponent(VaultLedger.snapshotName))
        try FileSystemSupport.synchronizeDirectory(workspace)
    }
    /// The old backup might be an uncompacted snapshot plus journal. Its raw snapshot alone cannot
    /// prove the identity of a just-imported or edited file after its old journal has been replaced.
    /// Retain only the actual proposed retirements from the replayed authenticated inventory.
    private static func prepareRetirementProof(_ library: Source, workspace: URL, records: [LibraryItem]) throws {
        let proof = retirementIntent(in: workspace, vault: library.vault)
        if records.isEmpty {
            if try FileSystemSupport.Stamp.existing(proof) != nil {
                try FileSystemSupport.unlinkFile(proof)
                try FileSystemSupport.synchronizeDirectory(workspace)
            }
        } else {
            try InventoryCodec.writeSnapshot(records, count: records.count, maximum: VaultLedger.maximumSnapshot,
                                             to: proof, master: library.lease.master(), id: UUID(), replacing: true)
            try FileSystemSupport.synchronizeDirectory(workspace)
        }
    }
    private static func switchOver(_ library: Source, place: URL, workspace: URL, issues: [BackupListReview.Entry]) throws {
        let stage = library.target, fm = FileManager.default, master = try library.lease.master()
        func put(_ name: String, as target: String? = nil) throws {
            try FileSystemSupport.replace(place.appendingPathComponent(target ?? name), with: stage.appendingPathComponent(name))
            try FileSystemSupport.synchronizeDirectory(place)
        }
        // Publish new omissions before the inventory switches; never drop an earlier omission
        // until a verified list has actually been installed in this library's destination.
        let previous = try backupOmissions(in: place, master: master)
        var omitted = previous
        for issue in issues where issue.vault == library.vault {
            if try FileSystemSupport.Stamp.existing(place.appendingPathComponent(issue.name)) == nil { omitted.insert(issue.name) }
        }
        func putOmissions(_ names: Set<String>) throws {
            try recordBackupOmissions(names.sorted(), in: stage, master: master)
            try put(omissionFile)
        }
        if omitted != previous { try putOmissions(omitted) }
        if try FileSystemSupport.Stamp.existing(place.appendingPathComponent(VaultLedger.snapshotName)) != nil {
            let copy = stage.appendingPathComponent(VaultLedger.previousName)
            try StorageFaults.pass(.write(copy))
            try fm.copyItem(at: place.appendingPathComponent(VaultLedger.snapshotName), to: copy)
            try syncBackupFile(copy)
            try put(VaultLedger.previousName)
        }
        try FileSystemSupport.replace(place.appendingPathComponent(VaultLedger.snapshotName), with: updateIntent(in: workspace, vault: library.vault))
        try FileSystemSupport.synchronizeDirectory(place)
        try FileSystemSupport.synchronizeDirectory(workspace)
        try put(VaultLedger.journalName)
        // A list that is damaged in the library, or gone from it, stays as the backup has it.
        var remaining = omitted
        for document in Document.all where try FileSystemSupport.Stamp.existing(stage.appendingPathComponent(document.name)) != nil {
            try put(document.name)
            remaining.remove(document.name)
        }
        if remaining != omitted {
            if remaining.isEmpty {
                try FileSystemSupport.unlinkFile(place.appendingPathComponent(omissionFile))
                try FileSystemSupport.synchronizeDirectory(place)
            } else { try putOmissions(remaining) }
        }
        for name in [VaultCatalog.copyName, VaultCatalog.fileName] where try FileSystemSupport.Stamp.existing(stage.appendingPathComponent(name)) != nil { try put(name) }
    }
    /// Saved web pages never change once written, unless one was saved again: then its files differ.
    private static func updateReading(from library: Source, to place: URL) throws -> Int {
        let key: @Sendable () throws -> SymmetricKey = { try library.lease.master() }
        let source = readingFolders(in: library.directory, key: key), copied = readingFolders(in: library.target, key: key), output = readingFolders(in: place, key: key)
        // This slot is OUTSIDE disposable scratch. After a restart either edition can remain in
        // it, but the actual page was always present, whole; never recursively discard the slot.
        let tag = updateWorkspace(in: place, vault: library.vault, master: try key()).lastPathComponent
        let prefix = ".page-" + tag + "-", retiredPrefix = ".retired-page-" + tag + "-"
        if try exists(output.root) {
            try FileSystemSupport.forEachChild(in: output.root) { slot in
                let name = slot.lastPathComponent
                let isRetired = name.hasPrefix(retiredPrefix)
                let kind = isRetired ? retiredPrefix : prefix
                guard name.hasPrefix(kind), let id = UUID(uuidString: String(name.dropFirst(kind.count))),
                      name == kind + id.uuidString.lowercased() else { return }
                // Replacement slots are discarded only when a complete visible edition exists.
                // A retirement slot was already removed from the backup's visible inventory in one move.
                if !isRetired { _ = try backupPageProof(id, at: output.folder(id), in: output, complete: true) }
                try discardPage(at: slot, proof: backupPageProof(id, at: slot, in: output))
            }
        }
        let lost = try copyReading(from: library.directory, to: library.target, key: key) { id, now, entry in
            guard try exists(output.folder(id)) else { return false }
            var old = Set<String>()
            try FileSystemSupport.forEachChild(in: output.folder(id)) { file in
                guard ReadingPacket.allowed(file.lastPathComponent) else { throw unfamiliarBackupPage }
                old.insert(file.lastPathComponent)
            }
            guard old == now else { return false }
            return try now.allSatisfy { name in
                try Task.checkCancellation()
                let bytes: Data
                if name == ReadingPacket.entryFile { bytes = entry }
                else {
                    bytes = try BoundedIO.read(source.folder(id).appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28)
                    _ = try source.open(bytes, id, name)
                }
                return try BoundedIO.read(output.folder(id).appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28) == bytes
            }
        }
        let new = try copied.pages()
        guard !new.isEmpty else { return lost }
        if try !exists(output.root) { try FileManager.default.createDirectory(at: output.root, withIntermediateDirectories: false) }
        for id in new {
            let target = output.folder(id), page = copied.folder(id)
            guard try exists(target) else { try FileSystemSupport.move(page, to: target); continue }
            let prior = try backupPageProof(id, at: target, in: output)
            let slot = output.root.appendingPathComponent(prefix + id.uuidString.lowercased(), isDirectory: true)
            try FileSystemSupport.move(page, to: slot)
            try FileSystemSupport.synchronizeDirectory(output.root)
            do { try FileSystemSupport.exchange(slot, target) }
            catch let e as POSIXError where [.ENOTSUP, .EINVAL, .EXDEV, .ENOSYS].contains(e.code) {
                throw FMError.unsupported("This drive cannot replace a saved web page in one step. The previous page was kept. Choose a different folder for a new backup.")
            }
            try FileSystemSupport.synchronizeDirectory(output.root)
            try discardPage(at: slot, proof: prior)
        }
        try FileSystemSupport.synchronizeDirectory(output.root)
        return lost
    }
    private static var unfamiliarBackupPage: FMError {
        .unsupported("A saved-page folder in this backup contains unrecognized data. It was kept. Recover it first, or choose a different folder for a new backup.")
    }
    /// Authenticated entry and individual files, not a UUID-looking folder name, establish
    /// ownership. An interrupted cleanup may have removed members, but never the entry first.
    private static func backupPageProof(_ id: UUID, at folder: URL, in pages: ReadingFolders, complete: Bool = false) throws -> [String: FileSystemSupport.Stamp] {
        var proof: [String: FileSystemSupport.Stamp] = [:]
        try FileSystemSupport.forEachChild(in: folder) { file in
            let name = file.lastPathComponent
            guard ReadingPacket.allowed(name) else { throw unfamiliarBackupPage }
            proof[name] = try FileSystemSupport.Stamp(file)
        }
        if proof.isEmpty && !complete { return [:] }
        let entryName = ReadingPacket.entryFile
        guard proof[entryName] != nil else { throw unfamiliarBackupPage }
        func read(_ name: String) throws -> Data {
            let file = folder.appendingPathComponent(name)
            let data = try pages.open(BoundedIO.read(file, limit: ReadingPacket.fileLimit + 28), id, name)
            guard try FileSystemSupport.Stamp(file) == proof[name] else { throw FMError.conflict }
            return data
        }
        do {
            let required = try requiredReadingMembers(read(entryName), id: id), actual = Set(proof.keys)
            guard actual.isSubset(of: required), !complete || actual == required else { throw unfamiliarBackupPage }
            for name in actual where name != entryName { try Task.checkCancellation(); _ = try read(name) }
        } catch let error where KeyDerivation.isDamage(error) { throw unfamiliarBackupPage }
        return proof
    }
    private static func discardPage(at folder: URL, proof: [String: FileSystemSupport.Stamp]) throws {
        let entry = ReadingPacket.entryFile
        func remove(_ name: String) throws {
            try Task.checkCancellation()
            let file = folder.appendingPathComponent(name)
            guard try FileSystemSupport.Stamp(file) == proof[name] else { throw FMError.conflict }
            try FileSystemSupport.unlinkFile(file)
        }
        for name in proof.keys where name != entry { try remove(name) }
        // If power is lost, the remaining files always still have their authenticated entry,
        // or the folder is entirely empty. Do not let it lose its ownership witness first.
        try FileSystemSupport.synchronizeDirectory(folder)
        if proof[entry] != nil {
            try remove(entry)
            try FileSystemSupport.synchronizeDirectory(folder)
        }
        // A foreign file added during the check stays on disk, including across relaunch.
        try FileSystemSupport.removeEmptyDirectory(folder)
        try FileSystemSupport.synchronizeDirectory(folder.deletingLastPathComponent())
    }
    /// Filename shape alone cannot distinguish an abandoned payload from one the backup
    /// really owned. Record only actual removal candidates, not a second copy of the full inventory.
    private typealias BlobProof = [UUID: FileSystemSupport.Stamp]
    private static func removals(from library: Source, in place: URL, workspace: URL, resumed: Bool) throws -> (current: BlobProof, retired: BlobProof, claims: [LibraryItem]) {
        guard try exists(place) else { return ([:], [:], []) }
        let kept = Set(library.records.values.lazy.filter { !$0.folder }.map(\.storageID))
        var candidates: [UUID: FileSystemSupport.Stamp] = [:]
        try FileSystemSupport.forEachChild(in: place) { file in
            let name = file.lastPathComponent
            if name.hasSuffix(".deleted"), UUID(uuidString: String(name.dropLast(8))) != nil { throw backupAsideError }
            guard name.hasSuffix(".dat"), let id = UUID(uuidString: String(name.dropLast(4))) else { return }
            guard name == blob(id, in: place).lastPathComponent, candidates[id] == nil else { throw FMError.conflict }
            guard !kept.contains(id) else { return }
            candidates[id] = try FileSystemSupport.Stamp(file)
        }
        guard !candidates.isEmpty else { return ([:], [:], []) }
        var unknown = Set(candidates.keys)
        var claims: [LibraryItem] = []
        let master = try library.lease.master()
        do {
            let old = try VaultLedger.load(from: place, master: master)
            guard !old.damaged, !old.rebuilt else {
                throw FMError.unsupported("This backup needs recovery before removing any old files. Choose a different folder for a new backup.")
            }
            for item in old.items.values where !item.folder {
                if unknown.remove(item.storageID) != nil { claims.append(item) }
            }
        }
        let retired = unknown
        if resumed, !unknown.isEmpty {
            // Either the previous committed generation or a durable unpublished intent must claim them.
            try proveUpdatePayloads(updateProofs(in: workspace, vault: library.vault) + [place.appendingPathComponent(VaultLedger.previousName)],
                                    master: master, remaining: &unknown)
        }
        guard unknown.isEmpty else {
            throw FMError.unsupported("This backup contains unlisted files. They were kept. Recover them first, or choose a different folder for a new backup.")
        }
        return (candidates.filter { !retired.contains($0.key) }, candidates.filter { retired.contains($0.key) }, claims)
    }
    private static func pruneBlobs(in place: URL, allowed: BlobProof) throws {
        for (id, expected) in allowed {
            try Task.checkCancellation()
            let file = blob(id, in: place)
            guard let actual = try FileSystemSupport.Stamp.existing(file) else { continue }
            guard actual == expected else { throw FMError.conflict }
            guard try FileSystemSupport.Stamp.existing(aside(id, in: place)) == nil else { throw backupAsideError }
            try FileSystemSupport.unlinkFile(file)
        }
        // Establish every deletion before its previous inventory witness can be removed or overwritten.
        try FileSystemSupport.synchronizeDirectory(place)
    }
    private static func removeUnneeded(_ library: Source, in place: URL, allowed: BlobProof) throws {
        try pruneBlobs(in: place, allowed: allowed)
        let previous = place.appendingPathComponent(VaultLedger.previousName)
        if try FileSystemSupport.Stamp.existing(previous) != nil { try FileSystemSupport.unlinkFile(previous) }
        let source = readingFolders(in: library.directory) { try library.lease.master() }, output = readingFolders(in: place) { try library.lease.master() }
        let tag = updateWorkspace(in: place, vault: library.vault, master: try library.lease.master()).lastPathComponent
        for id in try output.pages().subtracting(source.pages()) {
            let target = output.folder(id), proof = try backupPageProof(id, at: target, in: output)
            // A live page disappears in one directory rename, not as a sequence of missing files.
            let slot = output.root.appendingPathComponent(".retired-page-" + tag + "-" + id.uuidString.lowercased(), isDirectory: true)
            try FileSystemSupport.move(target, to: slot)
            try FileSystemSupport.synchronizeDirectory(output.root)
            try discardPage(at: slot, proof: proof)
        }
        try FileSystemSupport.synchronizeDirectory(place)
    }
}
