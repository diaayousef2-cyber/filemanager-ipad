import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Setup, unlocking, passcodes and Face ID.
extension VaultStore {
    // MARK: Sessions

    /// Opening and returning its session capability in the same actor turn
    /// avoids a second lookup accidentally identifying a newer unlock.
    public func unlockSession(passcode: String) throws -> UUID {
        try unlock(passcode: passcode)
        return try current().albumSession
    }
    public func unlockBiometricSession(reason: String) async throws -> UUID {
        try await openBiometricSession(reason: reason)
    }
    public func setupSession(passcode: String) throws -> UUID {
        try setup(passcode: passcode)
        return try current().albumSession
    }
    public func matchesSession(_ token: UUID) -> Bool { session?.albumSession == token }
    public func openingNotices(session token: UUID) throws -> (repair: VaultRepair?, failures: UnlockAttempts?) {
        _ = try current(session: token)
        return (takeRepairNotice(), takeFailureNotice())
    }
    /// Failed passcode entries made before this unlock, reported once.
    public func takeFailureNotice() -> UnlockAttempts? {
        defer { failuresBeforeUnlock = nil }
        return failuresBeforeUnlock
    }
    /// What the last unlock repaired, reported once.
    public func takeRepairNotice() -> VaultRepair? {
        defer { repair = nil }
        return repair
    }

    // MARK: Setup

    /// Creates the library. The passcode is the only thing needed to open it, anywhere.
    public func setup(passcode: String) throws {
        guard !exists else { throw FMError.unsupported("A private library already exists.") }
        let digits = try Passcode.new(passcode)
        lock()
        let staged = try stageForNewLibrary()
        defer { try? fm.removeItem(at: staged) }
        let master = SymmetricKey(size: .bits256)
        var catalog = VaultCatalog()
        let spare = try createSpare(in: staged)
        try catalog.setSpare(master: spare.master, folder: spare.folder, vault: spare.vault, using: master)
        try catalog.setPasscode(digits, master: master)
        try VaultLedger.create(in: staged, master: master, items: [])
        try catalog.write(to: staged, replacing: false)
        FileSystemSupport.excludeFromBackup(staged)
        try Task.checkCancellation()
        try publish(staged)
        try? keys.saveAttempts(UnlockAttempts(), for: catalog.vaultID)
        uptimeLock = nil
        // Through openMain, so the second library is known from the first session on.
        try openMain(master: master, catalog: catalog)
    }

    // MARK: Unlocking

    public func lockoutStatus() -> LockoutStatus {
        guard let catalog = try? VaultCatalog.read(root) else { return LockoutStatus(failures: 0, remaining: 0) }
        let attempts = keys.attempts(for: catalog.vaultID)
        return LockoutStatus(failures: attempts.failures, remaining: remainingLock(attempts))
    }

    /// Opens the main library, or the second library when the passcode is its passcode.
    public func unlock(passcode: String) throws {
        lock()
        let copies = try VaultCatalog.copies(root)
        guard let catalog = copies.first else { throw FMError.invalidData }
        let spareURL = spareDirectory(copies)
        let spareCopies = spareURL.flatMap { try? VaultCatalog.copies($0) } ?? []
        let attempts = keys.attempts(for: catalog.vaultID)
        let wait = remainingLock(attempts)
        guard wait <= 0 else { throw FMError.lockedOut(seconds: Int(wait.rounded(.up))) }
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Enter your passcode, digits only.") }
        // Both keys are always derived, side by side, so the time taken never depends on which exists.
        let opened = try Parallel.map(2) { Self.attempt($0 == 0 ? copies : spareCopies, digits) }
        if let main = opened[0] {
            try openMain(master: main.master, catalog: main.catalog, copies: copies)
        } else if let second = opened[1], let spareURL {
            try openSession(directory: spareURL, master: second.master, catalog: second.catalog, main: false, mainID: catalog.vaultID)
        } else {
            try recordFailure(catalog)
        }
        finishUnlock(attempts, catalog)
    }
    private func finishUnlock(_ attempts: UnlockAttempts, _ catalog: VaultCatalog) {
        failuresBeforeUnlock = attempts.failures > 0 ? attempts : nil
        if attempts.failures > 0 { try? keys.saveAttempts(UnlockAttempts(), for: catalog.vaultID) }
        uptimeLock = nil
    }

    /// True when Face ID was turned on for one of the libraries.
    public func biometricUnlockAvailable() -> Bool {
        guard keys.biometricKind() != .none, let copies = try? VaultCatalog.copies(root) else { return false }
        if copies.contains(where: { keys.hasBiometricKey(for: $0.vaultID) }) { return true }
        guard let spare = spareDirectory(copies).flatMap({ try? VaultCatalog.copies($0) }) else { return false }
        return spare.contains { keys.hasBiometricKey(for: $0.vaultID) }
    }
    /// Opens whichever library Face ID was turned on for. A lockout someone else caused
    /// does not block it.
    public func unlockWithBiometrics(reason: String) async throws {
        _ = try await openBiometricSession(reason: reason)
    }
    private func openBiometricSession(reason: String) async throws -> UUID {
        lock()
        let attempt = accessGeneration
        let copies = try VaultCatalog.copies(root)
        guard let catalog = copies.first else { throw FMError.invalidData }
        let spareURL = spareDirectory(copies)
        let spareCopies = spareURL.flatMap { try? VaultCatalog.copies($0) } ?? []
        let main = copies.first { keys.hasBiometricKey(for: $0.vaultID) }
        guard let target = main ?? spareCopies.first(where: { keys.hasBiometricKey(for: $0.vaultID) }) else {
            throw FMError.unsupported("Face ID is not turned on for the private library.")
        }
        let raw = try await keys.biometricKey(for: target.vaultID, reason: reason)
        try Task.checkCancellation()
        // A new access or the Lock action can run while the prompt is
        // visible. Never close/reopen that newer session on a late reply.
        guard accessGeneration == attempt, session == nil else { throw FMError.locked }
        let key = SymmetricKey(data: raw)
        let candidates = main == nil ? spareCopies : copies
        guard let opened = candidates.lazy.compactMap({ copy in copy.openPasscode(with: key).map { (catalog: copy, master: $0) } }).first else {
            // The passcode changed since Face ID was turned on.
            keys.deleteBiometricKey(for: target.vaultID)
            throw FMError.unsupported("Face ID needs to be turned on again. Enter your passcode.")
        }
        if main != nil { try openMain(master: opened.master, catalog: opened.catalog, copies: copies) }
        else if let spareURL { try openSession(directory: spareURL, master: opened.master, catalog: opened.catalog, main: false, mainID: catalog.vaultID) }
        finishUnlock(keys.attempts(for: catalog.vaultID), catalog)
        return try current().albumSession
    }

    /// The first copy of a library's catalog that `digits` opens. A copy damaged inside a key looks
    /// like a wrong passcode, so a second, different copy is tried before giving up.
    private static func attempt(_ copies: [VaultCatalog], _ digits: String) -> (catalog: VaultCatalog, master: SymmetricKey)? {
        guard copies.contains(where: { $0.passcode != nil }) else {
            // Same work as a real attempt.
            _ = try? KeyDerivation.pbkdf2(Array(digits.utf8), salt: KeyDerivation.randomData(16), rounds: VaultCatalog.iterations)
            return nil
        }
        for catalog in copies { if let master = catalog.open(digits) { return (catalog, master) } }
        return nil
    }
    private func remainingLock(_ attempts: UnlockAttempts) -> TimeInterval {
        var wait = attempts.remaining(now: Date().timeIntervalSince1970)
        if let lock = uptimeLock { wait = max(wait, lock.until - ProcessInfo.processInfo.systemUptime) }
        return max(0, wait)
    }
    private func recordFailure(_ catalog: VaultCatalog) throws -> Never {
        var attempts = keys.attempts(for: catalog.vaultID)
        attempts.recordFailure(now: Date().timeIntervalSince1970)
        try? keys.saveAttempts(attempts, for: catalog.vaultID)
        uptimeLock = (ProcessInfo.processInfo.systemUptime + UnlockAttempts.delay(afterFailures: attempts.failures), attempts.failures)
        throw FMError.wrongPasscode
    }

    /// Opens the main library with the catalog copy its key came from.
    func openMain(master: SymmetricKey, catalog: VaultCatalog, copies: [VaultCatalog] = [], recoveryHints: [UUID: LibraryItem] = [:]) throws {
        var catalog = catalog
        var spare = try? catalog.openSpare(using: master)
        // The reference to the second library may be damaged in this copy only. Even when it is lost,
        // the main library opens; the second one keeps its folder and its own passcode.
        for other in copies where spare == nil {
            guard let found = try? other.openSpare(using: master) else { continue }
            spare = found; catalog.spare = other.spare; catalog.spareFolder = other.spareFolder
        }
        try openSession(directory: root, master: master, catalog: catalog, main: true, mainID: catalog.vaultID, recoveryHints: recoveryHints)
        session?.spare = spare
        if let session { removeErasedLibraries(session) }
        removeRetiredLibraries()
    }
    private func openSession(directory: URL, master: SymmetricKey, catalog: VaultCatalog, main: Bool, mainID: UUID,
                             recoveryHints: [UUID: LibraryItem] = [:]) throws {
        let marker = directory.appendingPathComponent(Self.sessionMarker), repairMarker = directory.appendingPathComponent(VaultLedger.repairMarker)
        let unclean = try FileSystemSupport.Stamp.existing(marker) != nil
        let interrupted = try FileSystemSupport.Stamp.existing(repairMarker) != nil
        let loaded = try VaultLedger.load(from: directory, master: master)
        let (inventory, adjusted) = try Self.openable(loaded, in: directory)
        let opened = Session(directory: directory, master: master, catalog: catalog, main: main, mainID: mainID, ledger: loaded.ledger, inventory: inventory)
        opened.marked = unclean
        try Task.checkCancellation()
        pendingReplacement = nil
        session = opened
        let uncertain = loaded.damaged || loaded.rebuilt || adjusted || interrupted
        var result = VaultRepair(droppedChanges: loaded.damaged, rebuilt: loaded.rebuilt || adjusted, recoveredFiles: 0)
        // Whatever goes wrong from here (a full disk, one unreadable file) must not keep the owner out:
        // the markers stay and the next unlock tries again. Only a cancelled unlock closes again.
        do {
            do { try opened.ledger.settle(inventory.items.values) }
            catch { try postpone(error, opened) }
            if unclean || uncertain { result.conflictingCopies = try settleSetAside(opened, uncertain: uncertain) }
            if unclean || uncertain {
                do { result.recoveredFiles = try rescue(opened, hints: loaded.hints.merging(recoveryHints, uniquingKeysWith: { _, newer in newer })) }
                catch { try postpone(error, opened) }
            }
            if !opened.needsRecovery, try FileSystemSupport.Stamp.existing(repairMarker) != nil {
                do {
                    try FileSystemSupport.synchronizeDirectory(directory)
                    try FileSystemSupport.remove(repairMarker)
                } catch { try postpone(error, opened) }
            }
        } catch {
            opened.ledger.close()
            session = nil
            throw error
        }
        repair = result.droppedChanges || result.rebuilt || result.recoveredFiles > 0 || result.conflictingCopies > 0 ? result : nil
        // A copy of the catalog that is missing or damaged is written again now, not when it is needed.
        if !catalog.isStored(in: directory) { try? catalog.write(to: directory, replacing: true) }
        // Only the intermediate sidecar release needs this. Leave a damaged
        // sidecar untouched so opening and recovering the original media
        // remains possible. Normal releases do not write anything here.
        try? migrateAnnotationsIfNeeded(opened)
        sweepCrossings(opened)
        if loaded.ledger.mustCompact { try? loaded.ledger.compact(inventory.items.values) }
    }
    private func postpone(_ error: Error, _ s: Session) throws {
        if error is CancellationError { throw error }
        s.needsRecovery = true
    }

    // MARK: The second library's folder

    /// The second library's folder: the one the catalog names, or a subfolder named by a UUID that
    /// holds a catalog, preferring one with a passcode.
    private func spareDirectory(_ copies: [VaultCatalog]) -> URL? {
        let named = copies.compactMap(\.spareFolder).map { root.appendingPathComponent($0.uuidString.lowercased(), isDirectory: true) }
        if !named.isEmpty { return named.first { VaultCatalog.exists(in: $0) } }
        let candidates = spareCandidates()
        return candidates.first { (try? VaultCatalog.read($0))?.passcode != nil } ?? candidates.first
    }
    private func spareCandidates() -> [URL] {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name in
            guard UUID(uuidString: name) != nil, name == name.lowercased() else { return nil }
            let url = root.appendingPathComponent(name, isDirectory: true)
            guard (try? FileSystemSupport.requireDirectory(url)) != nil, VaultCatalog.exists(in: url) else { return nil }
            return url
        }
    }
    func createSpare(in parent: URL) throws -> SpareLibrary {
        let folder = UUID(), master = SymmetricKey(size: .bits256)
        let directory = parent.appendingPathComponent(folder.uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        let catalog = VaultCatalog()
        try VaultLedger.create(in: directory, master: master, items: [])
        try catalog.write(to: directory, replacing: false)
        return SpareLibrary(master: master, folder: folder, vault: catalog.vaultID)
    }

    // MARK: Security settings

    public func security() throws -> VaultSecurity {
        let s = try current()
        var second = false
        if s.main, let spare = s.spare { second = (try? VaultCatalog.read(spare.directory(in: root)))?.passcode != nil }
        return VaultSecurity(biometrics: keys.hasBiometricKey(for: s.catalog.vaultID), biometricKind: keys.biometricKind(),
                             mainLibrary: s.main, secondPasscode: second)
    }
    /// Checks a passcode against the open library without counting a failure.
    private func verify(_ passcode: String, _ s: Session) throws -> SymmetricKey {
        guard let digits = Passcode.normalize(passcode), let slot = s.catalog.passcode,
              let key = try? s.catalog.passcodeKey(digits, slot: slot), s.catalog.openPasscode(with: key) != nil else { throw FMError.wrongPasscode }
        return key
    }
    /// True when `digits` opens the other library, which would make one of them unreachable.
    private func opensOtherLibrary(_ digits: String, _ s: Session) -> Bool {
        if s.main {
            guard let spare = s.spare, let catalog = try? VaultCatalog.read(spare.directory(in: root)) else { return false }
            return catalog.open(digits) != nil
        }
        return (try? VaultCatalog.read(root))?.open(digits) != nil
    }
    /// Says at once whether a passcode is the open library's, before a new one is asked for. Counts no failure.
    public func checkPasscode(_ passcode: String, session token: UUID? = nil) throws { _ = try verify(passcode, current(session: token)) }
    public func changePasscode(current: String, new: String, session token: UUID? = nil) throws {
        let s = try self.current(session: token)
        let digits = try Passcode.new(new)
        _ = try verify(current, s)
        guard !opensOtherLibrary(digits, s) else { throw FMError.unsupported(s.main ? "Choose a passcode that is different from your second passcode." : "Choose a different passcode.") }
        var catalog = s.catalog
        let key = try catalog.setPasscode(digits, master: s.master)
        try catalog.write(to: s.directory, replacing: true)
        s.catalog = catalog
        if keys.hasBiometricKey(for: catalog.vaultID) { try? keys.saveBiometricKey(KeyDerivation.bytes(key), for: catalog.vaultID) }
    }
    /// Face ID releases this library's passcode key. Only one library uses Face ID.
    public func enableBiometrics(passcode: String, session token: UUID? = nil) throws {
        let s = try current(session: token)
        let key = try verify(passcode, s)
        try keys.saveBiometricKey(KeyDerivation.bytes(key), for: s.catalog.vaultID)
        // Face ID opens one library: the one it was turned on in last.
        if s.main, let spare = s.spare { keys.deleteBiometricKey(for: spare.vault) }
        if !s.main { keys.deleteBiometricKey(for: s.mainID) }
    }
    public func disableBiometrics(session token: UUID? = nil) throws {
        let s = try current(session: token)
        keys.deleteBiometricKey(for: s.catalog.vaultID)
    }

    // MARK: Second passcode (main library only)

    private func mainSession(_ token: UUID?) throws -> Session {
        let s = try current(session: token)
        guard s.main else { throw FMError.unsupported("Open the main library to change this setting.") }
        return s
    }
    /// Sets or changes the passcode that opens the second library.
    public func setSecondPasscode(_ passcode: String, session token: UUID? = nil) throws {
        let s = try mainSession(token)
        let digits = try Passcode.new(passcode)
        guard s.catalog.open(digits) == nil else { throw FMError.unsupported("The second passcode must be different from your passcode.") }
        // Only a library whose reference to the second one was lost has none.
        let spare = try s.spare ?? installFreshSpare(s)
        let directory = spare.directory(in: root)
        var catalog = try VaultCatalog.read(directory)
        // Erasing it was interrupted before anything was erased, and now it is wanted again.
        let erased = directory.appendingPathComponent(Self.erasedMarker)
        if fm.fileExists(atPath: erased.path) { try FileSystemSupport.unlinkFile(erased); try FileSystemSupport.synchronizeDirectory(directory) }
        let key = try catalog.setPasscode(digits, master: spare.master)
        try catalog.write(to: directory, replacing: true)
        if keys.hasBiometricKey(for: catalog.vaultID) { try? keys.saveBiometricKey(KeyDerivation.bytes(key), for: catalog.vaultID) }
    }
    /// Turns the second passcode off; the second library's files stay and come back with
    /// a new second passcode. With `erasingContents`, they are deleted and a new empty
    /// second library takes their place.
    public func removeSecondPasscode(erasingContents: Bool, session token: UUID? = nil) throws {
        let s = try mainSession(token)
        guard let spare = s.spare else { return }
        let directory = spare.directory(in: root)
        var catalog = try VaultCatalog.read(directory)
        // The old passcode stops working first, whatever happens next.
        catalog.passcode = nil
        try catalog.write(to: directory, replacing: true)
        keys.deleteBiometricKey(for: catalog.vaultID)
        guard erasingContents else { return }
        // Its key goes with the next step, so nobody can ever open it again: an interruption must not leave its files.
        try FileSystemSupport.publish(Data(), to: directory.appendingPathComponent(Self.erasedMarker), replacing: true, durability: .ordered)
        try FileSystemSupport.synchronizeDirectory(directory)
        _ = try installFreshSpare(s)
        try removeErased(directory)
    }
    private static let erasedMarker = ".erased"
    /// The marker goes last, so that also a removal that was interrupted is finished.
    private func removeErased(_ directory: URL) throws {
        let marker = directory.appendingPathComponent(Self.erasedMarker)
        for name in try fm.contentsOfDirectory(atPath: directory.path) where name != Self.erasedMarker { try FileSystemSupport.remove(directory.appendingPathComponent(name)) }
        try FileSystemSupport.unlinkFile(marker)
        try FileSystemSupport.removeEmptyDirectory(directory)
    }
    /// Second libraries whose erasing was interrupted after another one had taken their place, or that never took it.
    private func removeErasedLibraries(_ s: Session) {
        guard s.main, let spare = s.spare else { return }
        let current = spare.folder.uuidString.lowercased()
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where UUID(uuidString: name) != nil && name != current {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard (try? FileSystemSupport.requireDirectory(folder)) != nil, fm.fileExists(atPath: folder.appendingPathComponent(Self.erasedMarker).path) else {
                try? FileSystemSupport.removeEmptyDirectory(folder) // The very last step of an erasing.
                continue
            }
            try? removeErased(folder)
        }
    }
    /// Publishes a new empty second library and points the main one at it in one catalog write, so
    /// an interruption never leaves the main library pointing at nothing.
    private func installFreshSpare(_ s: Session) throws -> SpareLibrary {
        let staged = try StagingArea.freshURL()
        try fm.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? fm.removeItem(at: staged) }
        let fresh = try createSpare(in: staged)
        // Until a passcode opens it there is nothing in it: should the main library never come to name it, it goes.
        try FileSystemSupport.publish(Data(), to: fresh.directory(in: staged).appendingPathComponent(Self.erasedMarker), replacing: true, durability: .ordered)
        try FileSystemSupport.move(fresh.directory(in: staged), to: fresh.directory(in: root))
        var catalog = s.catalog
        try catalog.setSpare(master: fresh.master, folder: fresh.folder, vault: fresh.vault, using: s.master)
        try catalog.write(to: root, replacing: true)
        s.catalog = catalog; s.spare = fresh
        return fresh
    }

    // MARK: The library folder

    func requireVacantRoot() throws {
        guard fm.fileExists(atPath: root.path) else { return }
        guard (try? FileSystemSupport.requireDirectory(root)) != nil, try fm.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw FMError.unsupported("Existing library data will not be replaced. Keep an external backup and restore in a fresh data container.")
        }
    }
    func stageForNewLibrary() throws -> URL {
        try requireVacantRoot()
        let parent = root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        try FileSystemSupport.requireDirectory(parent)
        let staged = try StagingArea.freshURL()
        try fm.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        return staged
    }
    /// Publishes a complete staged library. A partial setup never appears as a library.
    func publish(_ staged: URL) throws {
        try requireVacantRoot()
        // Removing only an empty directory cannot delete data that appeared after the check.
        if fm.fileExists(atPath: root.path) { try FileSystemSupport.removeEmptyDirectory(root) }
        try FileSystemSupport.move(staged, to: root)
        try FileSystemSupport.synchronizeDirectory(root.deletingLastPathComponent())
    }
}
