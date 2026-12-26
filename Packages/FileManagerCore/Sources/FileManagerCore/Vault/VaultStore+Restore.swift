import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Restoring a backup: into a fresh installation, or in place of the library that is there.
extension VaultStore {
    /// The Index folder inside whatever the person picked: the Index itself, a backup
    /// folder that holds it, or the folder above.
    static func indexFolder(in chosen: URL) throws -> URL {
        if VaultCatalog.exists(in: chosen) { return chosen }
        for name in ["Private", "Index"] {
            let candidate = chosen.appendingPathComponent(name, isDirectory: true)
            if VaultCatalog.exists(in: candidate) { return candidate }
        }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: chosen.path) {
            for name in names.sorted().reversed() where name.hasPrefix(Self.backupTitle) {
                let candidate = chosen.appendingPathComponent(name, isDirectory: true).appendingPathComponent("Index", isDirectory: true)
                if VaultCatalog.exists(in: candidate) { return candidate }
            }
        }
        throw FMError.unsupported("This folder does not contain a private library backup. Choose the backup folder or its Index folder.")
    }

    public func restoreSession(from source: URL, passcode: String, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) throws -> (report: RestoreReport, session: UUID) {
        let report = try restore(from: source, passcode: passcode, progress: progress)
        return (report, try current().albumSession)
    }
    /// Restores a backed-up Index folder into a fresh installation with its passcode, then
    /// opens it. Every chunk is authenticated before anything is published; files whose
    /// data is missing or damaged are reported and everything else is restored. Existing
    /// data is never replaced.
    @discardableResult
    public func restore(from chosen: URL, passcode: String, progress: @Sendable (Int64, Int64) -> Void = { _, _ in }) throws -> RestoreReport {
        try restoreCopy(from: chosen, passcode: passcode, strict: false, progress: progress)
    }

    // MARK: Replacing the library

    /// Owned staging directory. Dropping a cancelled preparation releases only its
    /// unpublished copy. After an exchange the same path contains the retired vault.
    public final class Replacement: Sendable {
        fileprivate let staged: URL
        fileprivate let original: UUID
        fileprivate let originalDirectories: [URL]
        fileprivate let previousSpare: UUID?
        fileprivate let restored: UUID
        fileprivate let restoredSpare: UUID?
        public let report: RestoreReport

        fileprivate init(staged: URL, original: UUID, originalDirectories: [URL], previousSpare: UUID?, restored: UUID, restoredSpare: UUID?, report: RestoreReport) {
            self.staged = staged
            self.original = original
            self.originalDirectories = originalDirectories
            self.previousSpare = previousSpare
            self.restored = restored
            self.restoredSpare = restoredSpare
            self.report = report
        }
        deinit { try? FileManager.default.removeItem(at: staged) }
    }

    /// Settings only. Verify into a separate library while the original remains
    /// usable. A partial salvage of files is acceptable only for a fresh installation;
    /// damaged small lists are left out and named in the report, to ask before `installReplacement`.
    public func prepareReplacement(from chosen: URL, passcode: String, session token: UUID? = nil, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Replacement {
        let s = try current(session: token)
        guard s.main, activeCrossings.isEmpty else { throw FMError.unsupported("Open the main library and pause transfers before restoring.") }
        try s.ledger.checkFiles()
        let originalDirectories = [s.directory] + (s.spare.map { [$0.directory(in: root)] } ?? [])
        for location in originalDirectories { try Self.requireNoUnsettledCopies(in: location) }
        let source = try Self.indexFolder(in: chosen).resolvingSymlinksInPath().standardizedFileURL
        let live = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard source.path != live, !source.path.hasPrefix(live + "/") else { throw FMError.invalidPath }
        let stage = try StagingArea.freshURL()
        let candidate = VaultStore(root: stage, keys: MemoryDeviceKeyStore())
        do {
            let report = try await candidate.restoreCopy(from: source, passcode: passcode, strict: true, progress: progress)
            let restored = try await candidate.currentIDs()
            await candidate.lock()
            try Task.checkCancellation()
            try requireOpen(s)
            guard activeCrossings.isEmpty else { throw FMError.unsupported("Open the main library and pause transfers before restoring.") }
            try s.ledger.checkFiles()
            let result = Replacement(staged: stage, original: s.mainID, originalDirectories: originalDirectories, previousSpare: s.spare?.vault,
                                     restored: restored.0, restoredSpare: restored.1, report: report)
            pendingReplacement = result
            return result
        } catch {
            await candidate.lock()
            try? fm.removeItem(at: stage)
            throw error
        }
    }
    private func currentIDs() throws -> (UUID, UUID?) {
        let s = try current()
        return (s.mainID, s.spare?.vault)
    }

    static let retiredPrefix = ".FileManager-restore-"
    /// The UI first closes players and downloads and waits for the lock barrier.
    /// Consume the ticket once. A failed exchange leaves the original in place.
    @discardableResult
    public func installReplacement(_ replacement: Replacement) throws -> URL? {
        guard session == nil, pendingReplacement === replacement, activeCrossings.isEmpty,
              try VaultCatalog.read(root).vaultID == replacement.original,
              try VaultCatalog.read(replacement.staged).vaultID == replacement.restored else { throw FMError.conflict }
        try Task.checkCancellation()
        // The user may spend time reviewing the candidate. A conflict created in the
        // meantime (including in the unopened second library) still protects the original.
        for location in replacement.originalDirectories { try Self.requireNoUnsettledCopies(in: location) }
        // Move the candidate out of the launch-cleaned temporary directory first.
        // After the swap this sibling holds the retired *original*, not scratch data.
        let parent = root.deletingLastPathComponent()
        let retired = parent.appendingPathComponent(Self.retiredPrefix + UUID().uuidString, isDirectory: true)
        try FileSystemSupport.move(replacement.staged, to: retired)
        // Either side may occupy the retired name after a crash. Mark both identities for
        // this exact generated name; an unrelated similarly named folder must survive.
        StageOwnership.mark(retired)
        StageOwnership.mark(root, named: retired.lastPathComponent)
        pendingReplacement = nil
        do {
            try FileSystemSupport.synchronizeDirectory(parent)
            try FileSystemSupport.exchange(root, retired)
        } catch {
            // Exchange either succeeded atomically or did not run; on failure the
            // live root is unchanged. Only the unpublished candidate is disposable.
            if (try? VaultCatalog.read(root).vaultID) == replacement.original {
                StageOwnership.clear(root); try? fm.removeItem(at: retired)
            }
            throw error
        }
        // No throwing return after the exchange: the new root is already installed.
        // If flushing fails, keep the old encrypted library at a durable sibling.
        StageOwnership.clear(root)
        let durable = (try? FileSystemSupport.synchronizeDirectory(parent)) != nil
        let ids = Set([replacement.original, replacement.previousSpare, replacement.restored, replacement.restoredSpare].compactMap { $0 })
        for id in ids {
            keys.deleteBiometricKey(for: id)
            try? keys.saveAttempts(UnlockAttempts(), for: id)
            if durable, let transferRoot { try? fm.removeItem(at: transferRoot.appendingPathComponent(id.uuidString.lowercased())) }
        }
        uptimeLock = nil; repair = nil
        if durable {
            do { try fm.removeItem(at: retired); return nil } catch {}
        }
        retainedLibraries.insert(retired.lastPathComponent)
        return retired
    }
    /// A replacement that was interrupted right after the exchange left the old library, or its
    /// unused candidate, hidden beside the new one. Now that the new one has opened, that is only
    /// space nobody can see. One that this run chose to keep stays.
    func removeRetiredLibraries() {
        let parent = root.deletingLastPathComponent(), prefix = Self.retiredPrefix
        let leftovers = ((try? fm.contentsOfDirectory(atPath: parent.path)) ?? []).filter {
            $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil && !retainedLibraries.contains($0)
        }
        guard !leftovers.isEmpty else { return }
        Task.detached(priority: .utility) {
            for name in leftovers {
                let url = parent.appendingPathComponent(name, isDirectory: true)
                if StageOwnership.matches(url) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    // MARK: Copying a backup

    /// Checks the inventories, and the presence and length of every file, before a replacement
    /// spends hours copying. Authentication remains in the single streaming copy.
    /// During a stopped update, only payloads claimed by an authenticated intended or previous inventory
    /// may be ignored. A working directory name alone is not a reason to ignore an unlisted member.
    private static func preflight(_ directory: URL, _ key: SymmetricKey, intent: URL?) throws -> VaultLedger.Loaded {
        let loaded = try VaultLedger.load(from: directory, master: key)
        if intent != nil, loaded.ledger.pending == .emptyJournal, !loaded.damaged { loaded.ledger.pending = nil }
        guard loaded.ledger.pending == nil,
              try FileSystemSupport.Stamp.existing(directory.appendingPathComponent(VaultLedger.repairMarker)) == nil else {
            throw FMError.unsupported("The backup needs recovery. Your current library was kept.")
        }
        _ = try Inventory(records: loaded.items, strictNames: false)
        var checked = 0, referenced = Set<UUID>()
        for item in loaded.items.values where !item.folder {
            checked += 1; if checked & 255 == 0 { try Task.checkCancellation() }
            guard try FileSystemSupport.Stamp(blob(item.storageID, in: directory)).length == CryptoReader.encryptedLength(UInt64(item.size)) else { throw FMError.invalidData }
            referenced.insert(item.storageID)
        }
        var extra = Set<UUID>()
        try FileSystemSupport.forEachChild(in: directory) { url in
            let name = url.lastPathComponent
            if name.hasSuffix(".deleted") {
                throw FMError.unsupported("The backup contains unlisted files. Recover them before replacing the library.")
            }
            if name.hasSuffix(".dat"), let id = UUID(uuidString: String(name.dropLast(4))) {
                guard name == blob(id, in: directory).lastPathComponent, referenced.contains(id) || intent != nil else {
                    throw FMError.unsupported("The backup contains unlisted files. Recover them before replacing the library.")
                }
                if !referenced.contains(id) { extra.insert(id) }
            }
        }
        if let intent, !extra.isEmpty {
            try proveUpdatePayloads([directory.appendingPathComponent(VaultLedger.previousName), intent], master: key, remaining: &extra)
            guard extra.isEmpty else {
                throw FMError.unsupported("This backup contains files not named by the update. Recover them before replacing the library.")
            }
        }
        return loaded
    }

    func restoreCopy(from chosen: URL, passcode: String, strict: Bool, progress: @Sendable (Int64, Int64) -> Void) throws -> RestoreReport {
        guard !exists else { throw FMError.unsupported("Restore is available before a private library is created. Existing libraries are never replaced.") }
        try requireVacantRoot()
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Enter the passcode of the backup, digits only.") }
        let source = try Self.indexFolder(in: chosen)
        // A wrong passcode fails before copying any data. Either copy of the catalog may be the sound one.
        let copies = try VaultCatalog.copies(source)
        guard let (catalog, master) = copies.lazy.compactMap({ copy in copy.open(digits).map { (copy, $0) } }).first else { throw FMError.wrongPasscode }
        let reference = copies.lazy.compactMap { try? $0.openSpare(using: master) }.first
        let hasSpare = copies.contains { $0.spare != nil }
        var checkedMain: VaultLedger.Loaded?, checkedSpare: VaultLedger.Loaded?
        var combinedTotal: Int64 = 0
        if strict {
            let updating = try Self.isBeingUpdated(source, vault: catalog.vaultID, master: master)
            let workspace = Self.updateWorkspace(in: source, vault: catalog.vaultID, master: master)
            let intent = updating ? Self.updateIntent(in: workspace, vault: catalog.vaultID) : nil
            checkedMain = try Self.preflight(source, master, intent: intent)
            if hasSpare {
                guard let reference, let spareCatalog = try? VaultCatalog.read(reference.directory(in: source)), spareCatalog.vaultID == reference.vault else {
                    throw FMError.unsupported("The second library is missing or damaged. Your current library was kept.")
                }
                checkedSpare = try Self.preflight(reference.directory(in: source), reference.master,
                                                  intent: updating ? Self.updateIntent(in: workspace, vault: reference.vault) : nil)
            }
            var required: UInt64 = 16 * 1_048_576
            for loaded in [checkedMain, checkedSpare].compactMap({ $0 }) {
                required += loaded.ledger.snapshotBytes + loaded.ledger.journalBytes
                for item in loaded.items.values where !item.folder {
                    combinedTotal += item.size
                    required += CryptoReader.encryptedLength(UInt64(item.size))
                }
            }
            do { try FileSystemSupport.requireSpace(required, near: root) }
            catch { throw FMError.unsupported("Not enough free space to verify a replacement while keeping the current library safe.") }
        }
        let staged = try stageForNewLibrary()
        defer { try? fm.removeItem(at: staged) }
        var report = RestoreReport(files: 0, bytes: 0, missing: [], incomplete: false)
        var hints: [UUID: LibraryItem] = [:]
        var lastUpdate: TimeInterval = 0, completedLibraries: Int64 = 0
        /// Copies one library into the staged restore.
        func copyLibrary(from directory: URL, to target: URL, master: SymmetricKey, counted: Bool, prechecked: VaultLedger.Loaded?) throws {
            let loaded = try prechecked ?? VaultLedger.load(from: directory, master: master)
            let (inventory, adjusted) = try Self.openable(loaded, in: directory)
            let uncertain = loaded.rebuilt || loaded.damaged || adjusted
            /// A fresh restore says nothing of the second library but that something is missing.
            func leftOut(_ list: String) { if counted { report.lists.append(list) } else if strict { report.secondLists.append(list) } }
            if strict {
                guard !uncertain else { throw FMError.unsupported("The backup inventory is incomplete. Your current library was kept.") }
                try loaded.ledger.checkFiles()
            }
            report.incomplete = report.incomplete || uncertain
            if counted { hints = loaded.hints }
            var items = Array(inventory.items.values)
            let total = items.reduce(Int64(0)) { $0 + ($1.folder ? 0 : $1.size) }
            var done: Int64 = 0, lost = Set<UUID>()
            func update(_ amount: Int64) {
                guard counted || strict else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if amount == total || now - lastUpdate >= 0.25 {
                    lastUpdate = now
                    progress(strict ? completedLibraries + amount : amount, strict ? combinedTotal : total)
                }
            }
            for item in items where !item.folder {
                try Task.checkCancellation()
                do {
                    let input = strict ? Self.blob(item.storageID, in: directory)
                        : try Self.recoverableInput(item.storageID, in: directory, size: UInt64(item.size), master: master)
                    try CryptoReader.verifiedCopy(from: input, to: Self.blob(item.storageID, in: target), master: master, id: item.storageID, expectedSize: UInt64(item.size)) { bytes in
                        update(done + min(bytes, item.size))
                    }
                    if counted { report.files += 1 }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if strict || !Self.isDamagedSource(error, item.storageID, in: directory) { throw error }
                    lost.insert(item.id)
                    if counted { report.missing.append(item.name) }
                    else { report.incomplete = true } // Never reveal names from another library.
                }
                done += item.size; update(done)
            }
            if !lost.isEmpty { items.removeAll { lost.contains($0.id) } }
            var needsRescue = false
            if !strict {
                // Even a *healthy* journal can have an unpublished blob from
                // an interrupted import. Fresh restore must bring it along.
                // Only consider unreferenced set-aside deletions if the
                // inventory itself was damaged; otherwise the journal says
                // those files were intentionally removed.
                var referenced = Set(items.lazy.filter { !$0.folder }.map(\.storageID))
                for name in try fm.contentsOfDirectory(atPath: directory.path) {
                    try Task.checkCancellation()
                    guard let suffix = [".dat", ".deleted"].first(where: name.hasSuffix), suffix == ".dat" || uncertain,
                          let id = UUID(uuidString: String(name.dropLast(suffix.count))), !referenced.contains(id) else { continue }
                    let input = directory.appendingPathComponent(name)
                    do {
                        try CryptoReader.verifiedCopy(from: input, to: Self.blob(id, in: target), master: master, id: id)
                        referenced.insert(id); needsRescue = true
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        // A bad or foreign blob is not salvageable. Disk-full,
                        // protection and other transport errors must not be
                        // mistaken for an invalid blob and silently skipped.
                        guard Self.isDamagedSource(error, id, in: directory) || (error as? FMError) == .invalidPath else { throw error }
                    }
                }
            }
            if needsRescue { report.incomplete = true }
            if counted { report.bytes = items.reduce(Int64(0)) { $0 + ($1.folder ? 0 : $1.size) } }
            if strict { try loaded.ledger.checkFiles(); completedLibraries += total }
            try VaultLedger.create(in: target, master: master, items: items)
            // Mark every library that still has orphan ciphertext, including
            // the second one. A crash after publication cannot strand it.
            if needsRescue { try VaultLedger.markRecovery(in: target, repair: true) }
            // Authenticate the exact bounded ciphertext in memory and publish
            // those same bytes. A damaged one is left out and named: it must
            // not cost the owner every file (owner's decision, 24 December).
            // Neither path writes an unverified copy or reencrypts unchanged data.
            let omitted: Set<String>
            do { omitted = try Self.backupOmissions(in: directory, master: master) }
            catch let error where Document.isDamagedContent(error) {
                // Even a broken receipt must disclose the uncertainty before a replacement.
                // It never decides which data to discard: verify each real list below.
                omitted = []
                report.incomplete = true
                leftOut("details of lists omitted from the backup")
            }
            for document in Document.all {
                let original = directory.appendingPathComponent(document.name)
                let ciphertext: Data
                do {
                    guard let stamp = try FileSystemSupport.Stamp.existing(original) else {
                        if omitted.contains(document.name) { report.incomplete = true; leftOut(document.title) }
                        continue
                    }
                    ciphertext = try document.verified(at: original, master: master)
                    guard try FileSystemSupport.Stamp(original) == stamp else { throw FMError.conflict }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let formatError = (error as? FMError).map { $0 == .invalidData || $0 == .invalidPath || $0 == .tooLarge } ?? false
                    // A conflict, disappearance or other I/O failure means the
                    // backup cannot be read consistently. Abort rather than
                    // convert a transient race into permanent omission.
                    if !(formatError || error is DecodingError || error is CryptoKitError) { throw error }
                    report.incomplete = true
                    leftOut(document.title)
                    continue
                }
                let output = target.appendingPathComponent(document.name)
                try ciphertext.write(to: output, options: [.withoutOverwriting, .completeFileProtection])
                let handle = try FileHandle(forUpdating: output)
                defer { try? handle.close() }
                try FileSystemSupport.synchronizeData(handle, at: output)
            }
            // Saved web pages: one that cannot be read is left out and named, never a reason to give up the files.
            let lostPages = try Self.copyReading(from: directory, to: target) { master }
            if lostPages > 0 { report.incomplete = true; leftOut(lostPages == 1 ? "1 saved web page" : "\(lostPages) saved web pages") }
            try FileSystemSupport.synchronizeDirectory(target)
        }
        try copyLibrary(from: source, to: staged, master: master, counted: true, prechecked: checkedMain)
        var restoredCatalog = catalog
        restoredCatalog.spareFolder = nil
        // The second library comes along when it is readable; otherwise a new empty one.
        var spareRestored = false
        if let reference, let spareCatalog = try? VaultCatalog.read(reference.directory(in: source)), spareCatalog.vaultID == reference.vault {
            let target = reference.directory(in: staged)
            try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            do {
                try copyLibrary(from: reference.directory(in: source), to: target, master: reference.master, counted: false, prechecked: checkedSpare)
                try spareCatalog.write(to: target, replacing: false)
                try restoredCatalog.setSpare(master: reference.master, folder: reference.folder, vault: reference.vault, using: master)
                spareRestored = true
            } catch let error where !strict && KeyDerivation.isDamage(error) { try? fm.removeItem(at: target) }
        }
        if !spareRestored {
            if strict && hasSpare { throw FMError.unsupported("The second library is missing or damaged. Your current library was kept.") }
            if hasSpare { report.incomplete = true }
            let fresh = try createSpare(in: staged)
            try restoredCatalog.setSpare(master: fresh.master, folder: fresh.folder, vault: fresh.vault, using: master)
        }
        try restoredCatalog.write(to: staged, replacing: false)
        FileSystemSupport.excludeFromBackup(staged)
        try Task.checkCancellation()
        try publish(staged)
        try? keys.saveAttempts(UnlockAttempts(), for: restoredCatalog.vaultID)
        lock()
        try openMain(master: master, catalog: restoredCatalog, recoveryHints: hints)
        if report.incomplete {
            // Opening reconciles pending orphan files, including a retry
            // after interruption. Report the final authenticated inventory.
            let restored = try current().inventory.items.values
            report.files = restored.reduce(0) { $0 + ($1.folder ? 0 : 1) }
            report.bytes = restored.reduce(Int64(0)) { $0 + ($1.folder ? 0 : $1.size) }
        }
        return report
    }
}
