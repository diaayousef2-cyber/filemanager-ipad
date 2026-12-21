import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Failed-entry state for the passcode screen.
public struct LockoutStatus: Sendable, Equatable {
    public var failures: Int
    /// Seconds until another passcode may be entered.
    public var remaining: TimeInterval
}

/// Security state of the open library, for Settings.
public struct VaultSecurity: Sendable, Equatable {
    /// Face ID (or Touch ID) opens this library after the folder sequence.
    public var biometrics: Bool
    public var biometricKind: BiometricKind
    /// The main library manages the second passcode.
    public var mainLibrary: Bool
    public var secondPasscode: Bool
}

public struct BackupReport: Sendable, Equatable {
    public var folder: URL
    /// Files that were damaged in the library and could not be copied.
    public var damaged: [String]
}

public struct RestoreReport: Sendable, Equatable {
    public var files: Int
    public var bytes: Int64
    /// Files whose data was missing or damaged in the backup. Everything else was restored.
    public var missing: [String]
    /// The backup's file list was damaged; files were recovered from their data.
    public var incomplete: Bool
}

/// A file that could not be brought into the library, and why. The rest of its batch goes on.
public struct ItemFailure: Sendable, Equatable {
    public var name: String
    public var message: String
    public init(name: String, message: String) { self.name = name; self.message = message }
}

/// Files imported in one call, and the ones that failed.
public struct VaultImport: Sendable {
    public var items: [LibraryItem] = []
    public var failures: [ItemFailure] = []
}

/// A bounded, owned snapshot of short-lived provider bytes, or a URL whose owner
/// keeps it alive until import returns. Both use the same durable batch publication.
public struct VaultImportSource: Sendable {
    public static let memoryLimit = 4 * 1_048_576
    fileprivate enum Payload: Sendable { case file(URL), memory(Data, modified: Date, created: Date?) }
    fileprivate let payload: Payload
    public let name: String
    public var memoryBytes: Int? { if case .memory(let data, _, _) = payload { return data.count }; return nil }

    public static func file(_ url: URL, name: String? = nil) -> Self {
        Self(payload: .file(url), name: name ?? url.lastPathComponent)
    }
    /// Only known, regular files no larger than four MiB may enter RAM. The open
    /// descriptor and provider name must still identify the original after reading.
    /// A larger file returns nil without opening or reading any payload bytes.
    public static func capturingSmallFile(_ url: URL, named name: String) throws -> Self? {
        try Task.checkCancellation()
        try PathPolicy.filename(name)
        let original = try FileSystemSupport.Stamp(url)
        guard original.length <= UInt64(memoryLimit) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func verify() throws {
            guard try FileSystemSupport.Stamp(url) == original else { throw FMError.conflict }
            #if canImport(Darwin) || canImport(Glibc)
            guard try FileSystemSupport.Stamp(descriptor: handle.fileDescriptor) == original else { throw FMError.conflict }
            #endif
        }
        try verify()
        let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        let data = try BoundedIO.readUpTo(handle, count: Int(original.length) + 1)
        guard data.count == Int(original.length) else { throw FMError.conflict }
        try verify()
        try Task.checkCancellation()
        return Self(payload: .memory(data, modified: original.modified, created: created), name: name)
    }
}

/// What opening the library had to repair. Nothing is ever deleted by a repair.
public struct VaultRepair: Sendable, Equatable {
    /// Recent changes after a damaged change record were left out.
    public var droppedChanges: Bool
    /// The file list was rebuilt from the previous one and from the files themselves.
    public var rebuilt: Bool
    /// Files found without a record and placed in "Recovered Files".
    public var recoveredFiles: Int
}

/// The private library: an encrypted catalog, inventory and file blobs in one folder
/// (Documents/Private in the app). Only ciphertext and operational metadata are shared.
///
/// The passcode is the only secret and works on any device. The folder always contains a
/// second, separately keyed library in a subfolder; a second passcode opens it instead of
/// the main library, and every unlock derives both passcode keys so timing does not
/// reveal whether a second passcode exists.
///
/// Recovery of an unreadable file list falls back to the
/// previous one, and file data without a record is rescued into "Recovered Files".
public enum VaultBrowserPart: String, CaseIterable, Sendable {
    case sessions, history, library, websiteData

    fileprivate var filename: String { "browser-" + rawValue + ".dat" }
    fileprivate var domain: Data { Data(("FileManager/browser/v1/" + rawValue).utf8) }
}

public actor VaultStore {
    public nonisolated let root: URL
    public nonisolated let keys: DeviceKeyStore
    final class Session {
        let directory: URL
        let master: SymmetricKey
        var catalog: VaultCatalog
        let main: Bool
        /// The main library's ID: attempts and Face ID are recorded under it.
        let mainID: UUID
        let ledger: VaultLedger
        let inventory: Inventory
        let albumSession = UUID()
        var albumCache: [FileAlbum]?
        var albumStamp: FileSystemSupport.Stamp?
        var annotationMigrationChecked = false
        /// Only a digest and filesystem revision, never another plaintext
        /// copy of a potentially large browser or presentation document.
        var metadataRevisions: [String: MetadataRevision] = [:]
        var spare: SpareLibrary?
        var marked = false
        var needsRecovery = false
        init(directory: URL, master: SymmetricKey, catalog: VaultCatalog, main: Bool, mainID: UUID, ledger: VaultLedger, inventory: Inventory) {
            self.directory = directory; self.master = master; self.catalog = catalog; self.main = main; self.mainID = mainID
            self.ledger = ledger; self.inventory = inventory
        }
    }
    struct MetadataRevision {
        let stamp: FileSystemSupport.Stamp?
        let digest: Data?
        var readFailed = false
    }
    private(set) var session: Session?
    /// A biometric prompt suspends the actor; a later access or lock must
    /// invalidate that prompt rather than let its old result close/reopen
    /// whichever library is active afterwards.
    private var accessGeneration = UUID()
    /// Writers and spools of unfinished private downloads; they lose their keys at lock.
    var transferCredentials: [WeakTransferCredential] = []
    private final class ReaderLease {
        let storage: UUID
        weak var reader: CryptoReader?
        init(storage: UUID, reader: CryptoReader) { self.storage = storage; self.reader = reader }
    }
    private var readers: [ReaderLease] = []
    /// Crossings running now (see `VaultCrossing.swift`), and the readers they decrypt with.
    var activeCrossings = Set<UUID>()
    var crossingReaders: [CryptoReader] = []
    /// Monotonic lock for the running process, so changing the clock does not help.
    private var uptimeLock: (until: TimeInterval, failures: Int)?
    /// What the last unlock repaired, reported once.
    private var repair: VaultRepair?
    /// Failed passcode entries made before the last successful unlock.
    private var failuresBeforeUnlock: UnlockAttempts?
    private let fm = FileManager.default
    /// Only sessions publishing or retiring blobs need a crash marker.
    static let sessionMarker = VaultLedger.recoveryMarker

    func beginBlobChanges(_ s: Session) throws {
        guard session === s else { throw FMError.locked }
        try s.ledger.checkFiles()
        if s.marked, try FileSystemSupport.Stamp.existing(s.directory.appendingPathComponent(Self.sessionMarker)) != nil { return }
        try VaultLedger.markRecovery(in: s.directory)
        s.marked = true
    }

    let transferRoot: URL?
    public init(root: URL, keys: DeviceKeyStore, transferRoot: URL? = nil) {
        self.root = root
        self.keys = keys
        self.transferRoot = transferRoot
    }
    public var exists: Bool { VaultCatalog.exists(in: root) }
    public var unlocked: Bool { session != nil }

    // MARK: Setup and unlocking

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
    public func restoreSession(from source: URL, passcode: String) throws -> (report: RestoreReport, session: UUID) {
        let report = try restore(from: source, passcode: passcode)
        return (report, try current().albumSession)
    }
    public func matchesSession(_ token: UUID) -> Bool { session?.albumSession == token }
    public func lock(ifSession token: UUID) {
        guard session?.albumSession == token else { return }
        lock()
    }
    public func purgeTrashOnOpen(olderThan date: Date, session token: UUID) throws -> Int {
        guard try current().albumSession == token else { throw FMError.locked }
        return try purgeTrash(olderThan: date)
    }
    public func openingNotices(session token: UUID) throws -> (repair: VaultRepair?, failures: UnlockAttempts?) {
        guard try current().albumSession == token else { throw FMError.locked }
        return (takeRepairNotice(), takeFailureNotice())
    }

    /// Creates the library. The passcode is the only thing needed to open it, anywhere.
    public func setup(passcode: String) throws {
        guard !exists else { throw FMError.unsupported("A private library already exists.") }
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Use a passcode of 4 to 16 digits.") }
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

    public func lockoutStatus() -> LockoutStatus {
        guard let catalog = try? VaultCatalog.read(root) else { return LockoutStatus(failures: 0, remaining: 0) }
        let attempts = keys.attempts(for: catalog.vaultID)
        return LockoutStatus(failures: attempts.failures, remaining: remainingLock(attempts))
    }

    /// Opens the main library, or the second library when the passcode is its passcode.
    public func unlock(passcode: String) throws {
        lock()
        let catalog = try VaultCatalog.read(root)
        let spareURL = spareDirectory(catalog)
        let spareCatalog = spareURL.flatMap { try? VaultCatalog.read($0) }
        let attempts = keys.attempts(for: catalog.vaultID)
        let wait = remainingLock(attempts)
        guard wait <= 0 else { throw FMError.lockedOut(seconds: Int(wait.rounded(.up))) }
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Enter your 4 to 16 digit passcode.") }
        // Both keys are always derived, so the time taken never depends on which exists.
        let main = attempt(catalog, digits)
        let second = attempt(spareCatalog, digits)
        if let main {
            try openMain(master: main, catalog: catalog)
        } else if let second, let spareURL, let spareCatalog {
            try openSession(directory: spareURL, master: second, catalog: spareCatalog, main: false, mainID: catalog.vaultID)
        } else {
            try recordFailure(catalog)
        }
        failuresBeforeUnlock = attempts.failures > 0 ? attempts : nil
        if attempts.failures > 0 { try? keys.saveAttempts(UnlockAttempts(), for: catalog.vaultID) }
        uptimeLock = nil
    }

    /// True when Face ID was turned on for one of the libraries.
    public func biometricUnlockAvailable() -> Bool {
        guard keys.biometricKind() != .none, let catalog = try? VaultCatalog.read(root) else { return false }
        if keys.hasBiometricKey(for: catalog.vaultID) { return true }
        guard let spare = spareDirectory(catalog).flatMap({ try? VaultCatalog.read($0) }) else { return false }
        return keys.hasBiometricKey(for: spare.vaultID)
    }
    /// Opens whichever library Face ID was turned on for. A lockout someone else caused
    /// does not block it.
    public func unlockWithBiometrics(reason: String) async throws {
        _ = try await openBiometricSession(reason: reason)
    }
    private func openBiometricSession(reason: String) async throws -> UUID {
        lock()
        let attempt = accessGeneration
        let catalog = try VaultCatalog.read(root)
        let spareURL = spareDirectory(catalog)
        let spareCatalog = spareURL.flatMap { try? VaultCatalog.read($0) }
        let target: VaultCatalog
        if keys.hasBiometricKey(for: catalog.vaultID) { target = catalog }
        else if let spareCatalog, keys.hasBiometricKey(for: spareCatalog.vaultID) { target = spareCatalog }
        else { throw FMError.unsupported("Face ID is not turned on for the private library.") }
        let raw = try await keys.biometricKey(for: target.vaultID, reason: reason)
        try Task.checkCancellation()
        // A new access or the Lock action can run while the prompt is
        // visible. Never close/reopen that newer session on a late reply.
        guard accessGeneration == attempt, session == nil else { throw FMError.locked }
        guard let master = target.openPasscode(with: SymmetricKey(data: raw)) else {
            // The passcode changed since Face ID was turned on.
            keys.deleteBiometricKey(for: target.vaultID)
            throw FMError.unsupported("Face ID needs to be turned on again. Enter your passcode.")
        }
        if target.vaultID == catalog.vaultID { try openMain(master: master, catalog: catalog) }
        else if let spareURL { try openSession(directory: spareURL, master: master, catalog: target, main: false, mainID: catalog.vaultID) }
        let previous = keys.attempts(for: catalog.vaultID)
        failuresBeforeUnlock = previous.failures > 0 ? previous : nil
        if previous.failures > 0 { try? keys.saveAttempts(UnlockAttempts(), for: catalog.vaultID) }
        uptimeLock = nil
        return try current().albumSession
    }

    public func lock() {
        accessGeneration = UUID()
        readers.forEach { $0.reader?.revoke() }; readers.removeAll()
        transferCredentials.forEach { $0.value?.revoke() }; transferCredentials.removeAll()
        crossingReaders.forEach { $0.revoke() }; crossingReaders.removeAll()
        if let open = session {
            // Housekeeping happens here, after the person has left the library.
            if open.ledger.needsCompaction { try? open.ledger.compact(open.inventory.items.values, count: open.inventory.count) }
            open.ledger.close()
            let marker = open.directory.appendingPathComponent(Self.sessionMarker)
            if open.marked, !open.needsRecovery, (try? FileSystemSupport.Stamp(marker)) != nil {
                // All prior directory changes must reach storage before clearing recovery.
                do {
                    try open.ledger.checkFiles()
                    try FileSystemSupport.synchronizeDirectory(open.directory)
                    try fm.removeItem(at: marker)
                } catch { /* Keep the marker for the next open. */ }
            }
        }
        session = nil
        failuresBeforeUnlock = nil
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

    private func attempt(_ catalog: VaultCatalog?, _ digits: String) -> SymmetricKey? {
        guard let catalog, catalog.passcode != nil else {
            // Same work as a real attempt.
            _ = try? KeyDerivation.pbkdf2(Array(digits.utf8), salt: KeyDerivation.randomData(16), rounds: VaultCatalog.iterations)
            return nil
        }
        return catalog.open(digits)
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
    private func openMain(master: SymmetricKey, catalog: VaultCatalog, recoveryHints: [UUID: LibraryItem] = [:]) throws {
        // Validate the sealed spare reference before installing any session.
        // A shared catalog's unauthenticated retired list must never authorize deletion.
        let spare = try catalog.openSpare(using: master)
        try openSession(directory: root, master: master, catalog: catalog, main: true, mainID: catalog.vaultID, recoveryHints: recoveryHints)
        session?.spare = spare
    }
    private func openSession(directory: URL, master: SymmetricKey, catalog: VaultCatalog, main: Bool, mainID: UUID,
                             recoveryHints: [UUID: LibraryItem] = [:]) throws {
        let marker = directory.appendingPathComponent(Self.sessionMarker)
        let unclean = try FileSystemSupport.Stamp.existing(marker) != nil
        var loaded = try VaultLedger.load(from: directory, master: master)
        var inventory: Inventory
        var rebuilt = loaded.rebuilt
        do { inventory = try Inventory(loaded.items, strictNames: false) }
        catch let error as FMError {
            switch error {
            case .invalidData, .invalidPath, .conflict: break
            default: throw error
            }
            try VaultLedger.markRecovery(in: directory, repair: true)
            try VaultLedger.preserveMetadata(in: directory)
            inventory = Inventory(); rebuilt = true
            loaded = VaultLedger.Loaded(ledger: try VaultLedger.create(in: directory, master: master, items: [], replacing: true),
                                        items: [], repaired: true, damaged: loaded.damaged, rebuilt: true, hints: loaded.hints)
        }
        let opened = Session(directory: directory, master: master, catalog: catalog, main: main, mainID: mainID, ledger: loaded.ledger, inventory: inventory)
        try Task.checkCancellation()
        opened.marked = try FileSystemSupport.Stamp.existing(marker) != nil
        let pendingRepair = try FileSystemSupport.Stamp.existing(directory.appendingPathComponent(VaultLedger.repairMarker)) != nil
        pendingReplacement = nil
        session = opened
        var result = VaultRepair(droppedChanges: loaded.damaged, rebuilt: rebuilt, recoveredFiles: 0)
        do {
            if opened.marked || pendingRepair { try settleSetAside(uncertain: pendingRepair || rebuilt || loaded.damaged || loaded.repaired) }
            if rebuilt || loaded.damaged || loaded.repaired || unclean || pendingRepair {
                try beginBlobChanges(opened)
                result.recoveredFiles = try rescueFiles(hints: loaded.hints.merging(recoveryHints, uniquingKeysWith: { _, newer in newer }))
                if pendingRepair {
                    try FileSystemSupport.synchronizeDirectory(directory)
                    try fm.removeItem(at: directory.appendingPathComponent(VaultLedger.repairMarker))
                }
            }
        } catch {
            // Keep the marker for retry. A failed unlock never leaves a usable session.
            opened.ledger.close()
            session = nil
            throw error
        }
        repair = result.droppedChanges || result.rebuilt || result.recoveredFiles > 0 ? result : nil
        // Only the intermediate sidecar release needs this. Leave a damaged
        // sidecar untouched so opening and recovering the original media
        // remains possible. Normal releases do not write anything here.
        try? migrateAnnotationsIfNeeded(opened)
        if loaded.ledger.mustCompact { try? loaded.ledger.compact(inventory.items.values, count: inventory.count) }
    }
    /// The second library's folder: the subfolder named by a UUID that holds a catalog,
    /// preferring one with a passcode.
    private func spareDirectory(_ catalog: VaultCatalog) -> URL? {
        if let folder = catalog.spareFolder {
            let url = root.appendingPathComponent(folder.uuidString.lowercased(), isDirectory: true)
            return VaultCatalog.exists(in: url) ? url : nil
        }
        let candidates = spareCandidates()
        return candidates.first { (try? VaultCatalog.read($0))?.passcode != nil } ?? candidates.first
    }
    private func spareCandidates() -> [URL] {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name in
            guard UUID(uuidString: name) != nil, name == name.lowercased() else { return nil }
            let url = root.appendingPathComponent(name, isDirectory: true)
            guard let flags = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), flags.isDirectory == true, flags.isSymbolicLink != true,
                  VaultCatalog.exists(in: url) else { return nil }
            return url
        }
    }
    private func createSpare(in parent: URL) throws -> SpareLibrary {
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
    public func changePasscode(current: String, new: String, session token: UUID? = nil) throws {
        let s = try self.current(session: token)
        guard let digits = Passcode.normalize(new) else { throw FMError.unsupported("Use a passcode of 4 to 16 digits.") }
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

    /// Sets or changes the passcode that opens the second library.
    public func setSecondPasscode(_ passcode: String, session token: UUID? = nil) throws {
        let s = try current(session: token)
        guard s.main, let spare = s.spare else { throw FMError.unsupported("Open the main library to change this setting.") }
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Use a passcode of 4 to 16 digits.") }
        guard s.catalog.open(digits) == nil else { throw FMError.unsupported("The second passcode must be different from your passcode.") }
        let directory = spare.directory(in: root)
        var catalog = try VaultCatalog.read(directory)
        let key = try catalog.setPasscode(digits, master: spare.master)
        try catalog.write(to: directory, replacing: true)
        if keys.hasBiometricKey(for: catalog.vaultID) { try? keys.saveBiometricKey(KeyDerivation.bytes(key), for: catalog.vaultID) }
    }
    /// Turns the second passcode off; the second library's files stay and come back with
    /// a new second passcode. With `erasingContents`, they are deleted and a new empty
    /// second library takes their place.
    public func removeSecondPasscode(erasingContents: Bool, session token: UUID? = nil) throws {
        let s = try current(session: token)
        guard s.main, let spare = s.spare else { throw FMError.unsupported("Open the main library to change this setting.") }
        let directory = spare.directory(in: root)
        var catalog = try VaultCatalog.read(directory)
        // The old passcode stops working first, whatever happens next.
        catalog.passcode = nil
        try catalog.write(to: directory, replacing: true)
        keys.deleteBiometricKey(for: catalog.vaultID)
        guard erasingContents else { return }
        // Publish the new empty library and retire the old one in one catalog write, so
        // an interruption never leaves the main library pointing at nothing.
        let staged = try StagingArea.freshURL()
        try fm.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? fm.removeItem(at: staged) }
        let fresh = try createSpare(in: staged)
        try fm.moveItem(at: fresh.directory(in: staged), to: fresh.directory(in: root))
        var mainCatalog = s.catalog
        try mainCatalog.setSpare(master: fresh.master, folder: fresh.folder, vault: fresh.vault, using: s.master)
        try mainCatalog.write(to: root, replacing: true)
        s.catalog = mainCatalog; s.spare = fresh
        try fm.removeItem(at: directory)
    }

    // MARK: Browsing

    func current() throws -> Session {
        guard let session else { throw FMError.locked }
        return session
    }
    /// Validate the initiating unlock generation in the same actor turn as mutation.
    func current(session token: UUID?) throws -> Session {
        let s = try current()
        if let token, s.albumSession != token { throw FMError.locked }
        return s
    }
    private var inventory: Inventory { get throws { try current().inventory } }

    /// Visible children of a folder. Deleted items and their contents are excluded.
    public func list(parent: UUID?, session token: UUID? = nil) throws -> [LibraryItem] { try current(session: token).inventory.visibleChildren(of: parent) }
    /// Comparison keys (`FileNaming.key`) of the visible names in a folder.
    public func nameKeys(in parent: UUID?) throws -> Set<String> { try inventory.liveNameKeys(in: parent) }
    /// The visible items in `parent` that already use one of `names`, by name.
    public func owners(ofNames names: [String], in parent: UUID?) throws -> [String: UUID] {
        let inventory = try inventory
        var result: [String: UUID] = [:]
        for name in names { if let id = inventory.owner(ofName: FileNaming.key(name), in: parent) { result[name] = id } }
        return result
    }
    public func allFiles() throws -> [LibraryItem] { try visible { !$0.folder } }
    /// Every visible folder, for destination pickers.
    public func folders() throws -> [LibraryItem] { try visible { $0.folder } }
    private func visible(_ include: (LibraryItem) -> Bool) throws -> [LibraryItem] {
        let inventory = try inventory
        var result: [LibraryItem] = [], examined = 0
        for item in inventory.items.values {
            examined += 1; if examined & 4095 == 0 { try Task.checkCancellation() }
            if include(item), !inventory.isHidden(item.id) { result.append(item) }
        }
        return result
    }
    /// Visible child counts for every folder that has visible children.
    public func childCounts() throws -> [UUID: Int] { try inventory.visibleCounts }
    public func isVisible(_ id: UUID) -> Bool { session?.inventory.isVisible(id) ?? false }
    /// Names matching the query anywhere in the visible library.
    public func search(_ query: String, limit: Int = 2_000, kinds: Set<FileKind>? = nil) throws -> [LibraryItem] {
        let inventory = try inventory
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0, kinds?.isEmpty != true else { return [] }
        var result: [LibraryItem] = [], examined = 0
        for item in inventory.items.values {
            examined += 1; if examined & 1023 == 0 { try Task.checkCancellation() }
            guard kinds?.contains(item.kind) != false, !inventory.isHidden(item.id),
                  item.name.localizedStandardContains(needle) || item.annotation?.note?.localizedStandardContains(needle) == true else { continue }
            result.append(item); if result.count >= limit { break }
        }
        return result
    }
    /// The folder path that contains each item, such as "Trips/2024". Root items map to "".
    public func locations(for ids: [UUID]) throws -> [UUID: String] {
        let inventory = try inventory
        var memo: [UUID: String] = [:], result: [UUID: String] = [:]
        func path(_ folder: UUID?, depth: Int) -> String {
            guard let folder, depth <= Inventory.maximumDepth, let item = inventory[folder] else { return "" }
            if let known = memo[folder] { return known }
            let parent = path(item.parent, depth: depth + 1)
            let value = parent.isEmpty ? item.name : parent + "/" + item.name
            memo[folder] = value; return value
        }
        for id in ids { if let item = inventory[id] { result[id] = path(item.parent, depth: 0) } }
        return result
    }
    /// Containing folders from the outermost to the direct parent.
    public func ancestors(of id: UUID) throws -> [LibraryItem] {
        let inventory = try inventory
        guard inventory[id] != nil else { throw FMError.invalidPath }
        return inventory.ancestors(of: id)
    }
    /// Totals for a folder subtree, a single file, or the whole visible library when `id` is nil.
    public func statistics(of id: UUID?, includingDeleted: Bool = false) throws -> FolderStatistics {
        let inventory = try inventory
        var stats = FolderStatistics()
        func add(_ item: LibraryItem) { if item.folder { stats.folders += 1 } else { stats.files += 1; stats.bytes += item.size } }
        guard let id else {
            for item in inventory.items.values where includingDeleted || !inventory.isHidden(item.id) { add(item) }
            return stats
        }
        guard let item = inventory[id] else { throw FMError.invalidPath }
        if !item.folder { return FolderStatistics(files: 1, bytes: item.size) }
        for (offset, child) in inventory.descendants(of: id, liveOnly: !includingDeleted).enumerated() {
            if offset & 4095 == 0 { try Task.checkCancellation() }
            if let value = inventory[child] { add(value) }
        }
        return stats
    }
    /// Totals for many items in one call, such as every folder listed in Recently Deleted.
    public func statistics(of ids: [UUID], includingDeleted: Bool = false) throws -> [UUID: FolderStatistics] {
        let inventory = try inventory
        var result: [UUID: FolderStatistics] = [:]
        for (offset, id) in ids.enumerated() {
            if offset & 255 == 0 { try Task.checkCancellation() }
            guard result[id] == nil, inventory[id] != nil else { continue }
            result[id] = try statistics(of: id, includingDeleted: includingDeleted)
        }
        return result
    }
    /// Every record, deleted ones included (tests and diagnostics).
    func records() throws -> [LibraryItem] { Array(try inventory.items.values) }
    public func item(_ id: UUID) throws -> LibraryItem {
        guard let item = try inventory[id] else { throw FMError.invalidPath }
        return item
    }

    // MARK: Recently Deleted

    /// Items explicitly moved to Recently Deleted, newest first.
    public func trashedItems() throws -> [LibraryItem] {
        let inv = try inventory
        return inv.directlyTrashed.compactMap { inv[$0] }.sorted { ($0.trashed ?? .distantPast) > ($1.trashed ?? .distantPast) }
    }
    /// How many items wait in Recently Deleted, without sorting or copying them.
    public func trashedCount() throws -> Int {
        try inventory.directlyTrashed.count
    }
    public func moveToTrash(_ ids: [UUID], expectedStorage: [UUID: UUID] = [:],
                            keeping: [UUID: (id: UUID, storage: UUID)] = [:],
                            scanStamps: [UUID: DuplicateFileStamp] = [:], session token: UUID? = nil) throws {
        let state = try current(session: token), inventory = state.inventory
        // Check retained copies in the same actor transaction as the trash mutation.
        let requested = keeping.isEmpty ? Set<UUID>() : Set(ids)
        var checkedStorage: Set<UUID> = [], packageCache: [UUID?: Bool] = [:]
        let now = Date()
        var upserts: [LibraryItem] = []
        // A selected item inside another selected folder stays with that folder.
        for id in topLevel(ids, in: inventory) {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            if let expected = expectedStorage[id], item.storageID != expected { throw FMError.conflict }
            if !scanStamps.isEmpty {
                guard scanStamps[id]?.matches(blob(item.storageID, in: state.directory)) == true else { throw FMError.conflict }
                try requireOutsideDuplicatePackage(item, inventory: inventory, cache: &packageCache)
            }
            if let keeper = keeping[id] {
                guard let retained = inventory[keeper.id], !retained.folder, retained.storageID == keeper.storage,
                      inventory.isVisible(keeper.id), !requested.contains(keeper.id),
                      inventory.ancestors(of: keeper.id).allSatisfy({ !requested.contains($0.id) }) else { throw FMError.conflict }
                if checkedStorage.insert(keeper.storage).inserted {
                    if !scanStamps.isEmpty {
                        guard scanStamps[keeper.id]?.matches(blob(keeper.storage, in: state.directory)) == true else { throw FMError.conflict }
                        try requireOutsideDuplicatePackage(retained, inventory: inventory, cache: &packageCache)
                    }
                    // Documents can be edited outside the app: a surviving inventory entry
                    // is insufficient if its actual blob has vanished or been truncated.
                    // Reader initialization verifies the header and exact encrypted length;
                    // it does not re-read a multi-gigabyte duplicate.
                    guard retained.size >= 0, let reader = try? CryptoReader(url: blob(keeper.storage, in: state.directory),
                          master: state.master, expectedID: keeper.storage) else { throw FMError.conflict }
                    defer { reader.revoke() }
                    guard reader.size == UInt64(retained.size) else { throw FMError.conflict }
                }
            }
            item.trashed = now; upserts.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
    }
    /// Puts items back in their original folder, or the top level when that folder is gone.
    /// A name taken in the meantime receives a numbered suffix.
    @discardableResult
    public func restoreFromTrash(_ ids: [UUID], session token: UUID? = nil) throws -> [LibraryItem] {
        let inventory = try current(session: token).inventory
        // Folders restored in the same request receive their own children.
        let ordered = Set(ids).sorted { inventory.ancestors(of: $0).count < inventory.ancestors(of: $1).count }
        var restored: [UUID: LibraryItem] = [:], order: [UUID] = [], taken: [UUID?: Set<String>] = [:]
        /// A folder is live in the result when it and every ancestor are not deleted
        /// or are being restored now.
        func live(_ folder: UUID?) -> Bool {
            var cursor = folder, depth = 0
            while let current = cursor {
                guard depth <= Inventory.maximumDepth, let item = restored[current] ?? inventory[current], item.folder, item.trashed == nil else { return false }
                depth += 1; cursor = item.parent
            }
            return true
        }
        for id in ordered {
            guard var item = inventory[id], item.trashed != nil else { continue }
            let parent = live(item.parent) ? item.parent : nil
            item.name = try FileNaming.unique(item.name, folder: item.folder) {
                let key = FileNaming.key($0)
                return taken[parent]?.contains(key) == true || inventory.owner(ofName: key, in: parent) != nil
            }
            taken[parent, default: []].insert(FileNaming.key(item.name))
            item.parent = parent; item.trashed = nil
            restored[id] = item; order.append(id)
        }
        let result = order.compactMap { restored[$0] }
        try commit(InventoryChange(upserts: result))
        return result
    }
    /// A restored or re-trashed item is not the tombstone the user confirmed.
    public func deleteFromTrash(_ ids: [UUID], expectedDeleted: [UUID: Date], session token: UUID) throws {
        let s = try current(session: token)
        for id in Set(ids) {
            guard let deleted = expectedDeleted[id], s.inventory[id]?.trashed == deleted else { throw FMError.conflict }
        }
        try deletePermanently(ids)
    }

    /// Removes items and all of their contents, including their encrypted data.
    public func deletePermanently(_ ids: [UUID]) throws {
        let s = try current(), inventory = s.inventory
        var doomed = Set<UUID>(), order: [UUID] = []
        for id in topLevel(ids, in: inventory) where inventory[id] != nil {
            for member in [id] + inventory.descendants(of: id, liveOnly: false) where doomed.insert(member).inserted { order.append(member) }
        }
        guard !order.isEmpty else { return }
        let storages = Set(order.compactMap { inventory[$0] }.filter { !$0.folder }.map(\.storageID))
        try commit(InventoryChange(removals: order), discarding: storages, in: s.directory)
        revokeReaders(storages)
    }
    public func emptyTrash(session token: UUID? = nil) throws {
        try deletePermanently(Array(current(session: token).inventory.directlyTrashed))
    }
    /// Automatic cleanup, as in Files: items deleted before `date` are removed.
    @discardableResult
    public func purgeTrash(olderThan date: Date) throws -> Int {
        let inv = try inventory
        var expired: [UUID] = []
        for id in inv.directlyTrashed {
            if let removed = inv[id]?.trashed, removed < date { expired.append(id) }
        }
        if !expired.isEmpty { try deletePermanently(expired) }
        return expired.count
    }

    // MARK: Maintenance

    /// Encrypted file data that no record references: files of an import interrupted by a
    /// crash, or of changes lost to damage.
    public func unreferencedData(session token: UUID? = nil) throws -> FolderStatistics {
        _ = try current(session: token)
        var result = FolderStatistics()
        try forEachOrphanBlob { _, _, size in result.files += 1; result.bytes += size }
        return result
    }
    /// Reuse the inventory's authenticated storage index; stream directory entries.
    private func forEachOrphanBlob(_ visit: (URL, UUID, Int64) throws -> Void) throws {
        let s = try current()
        let crossing = Self.crossingClaims(in: transferDirectory(s), master: s.master)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var enumerationError: Error?
        guard let entries = fm.enumerator(at: s.directory, includingPropertiesForKeys: keys, options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in
            enumerationError = error; return false
        }) else { throw FMError.invalidPath }
        var count = 0
        for case let url as URL in entries {
            count += 1
            if count & 255 == 0 { try Task.checkCancellation() }
            let name = url.lastPathComponent
            guard name.hasSuffix(".dat"), name == name.lowercased(), let id = UUID(uuidString: String(name.dropLast(4))),
                  !s.inventory.ownsStorage(id), !crossing.contains(id) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try visit(url, id, Int64(values.fileSize ?? 0))
        }
        if let enumerationError { throw enumerationError }
    }
    private func orphanBlobs() throws -> [(url: URL, id: UUID, size: Int64)] {
        var result: [(URL, UUID, Int64)] = []
        try forEachOrphanBlob { result.append(($0, $1, $2)) }
        return result
    }
    /// Gives every authentic file without a record a record again, in "Recovered Files"
    /// (or back in its folder, under its name, when a surviving change record says where
    /// it was). Nothing is deleted. Returns how many files were recovered.
    @discardableResult
    public func recoverLostFiles(session token: UUID? = nil) throws -> Int { _ = try current(session: token); return try rescueFiles(hints: [:]) }
    private func rescueFiles(hints: [UUID: LibraryItem]) throws -> Int {
        let s = try current(), inventory = s.inventory
        var upserts: [LibraryItem] = [], rescued = 0
        var stagedIDs = Set<UUID>()
        var folder: UUID?
        var taken: [UUID?: Set<String>] = [:]
        var saturatedNames: [UUID?: Set<String>] = [:]
        /// "Recovered Files" at the top level: the existing folder, or a new one.
        func recoveredFolder() throws -> UUID {
            if let folder { return folder }
            if let existing = inventory.owner(ofName: FileNaming.key("Recovered Files"), in: nil), inventory[existing]?.folder == true {
                folder = existing; return existing
            }
            let created = LibraryItem(parent: nil, name: "Recovered Files", folder: true)
            let reserved = inventory.liveNameKeys(in: nil)
            var named = created
            named.name = try FileNaming.unique(created.name, folder: true) { reserved.contains(FileNaming.key($0)) }
            upserts.append(named); stagedIDs.insert(named.id); folder = named.id; taken[named.id] = []
            return named.id
        }
        for orphan in try orphanBlobs() {
            try Task.checkCancellation()
            // A foreign or broken header is not a recoverable file. I/O
            // errors must instead abort recovery, leaving the marker for retry.
            let reader: CryptoReader
            do { reader = try CryptoReader(url: orphan.url, master: s.master, expectedID: orphan.id) }
            catch FMError.invalidData { continue }
            let head: Data
            let size = Int64(reader.size)
            do {
                defer { reader.revoke() }
                // A damaged first chunk must not hide all later authentic
                // chunks. Keep the file with an unknown extension in that case.
                do { head = try reader.read(offset: 0, count: FileSniffer.prefix) }
                catch FMError.invalidData { head = Data() }
                catch CryptoKitError.authenticationFailure { head = Data() }
                catch let error as CryptoKitError {
                    #if !canImport(CryptoKit)
                    if case .underlyingCoreCryptoError = error { head = Data() }
                    else { throw error }
                    #else
                    throw error
                    #endif
                }
            }
            var item: LibraryItem
            var parent: UUID?, placed = false
            if var hint = hints[orphan.id], hint.size == size, !hint.folder {
                // Back where it was, under its name, when that place still exists.
                if inventory[hint.id] != nil || stagedIDs.contains(hint.id) { hint.id = UUID() }
                hint.contentID = hint.id == orphan.id ? nil : orphan.id
                hint.trashed = nil
                if hint.parent == nil { placed = true }
                else if let original = hint.parent, inventory.isLiveFolder(original) { parent = original; placed = true }
                item = hint
            } else {
                let id = inventory[orphan.id] == nil ? orphan.id : UUID()
                item = LibraryItem(id: id, name: "Recovered File." + FileSniffer.fileExtension(for: head), size: size)
                if id != orphan.id { item.contentID = orphan.id }
                item.modified = (try? orphan.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            }
            if !placed { parent = try recoveredFolder() }
            item.parent = parent
            func unavailable(_ name: String) -> Bool {
                let key = FileNaming.key(name)
                return taken[parent]?.contains(key) == true || inventory.owner(ofName: key, in: parent) != nil
            }
            // Journal hints keep their original names whenever possible.
            // For thousands of identical names, stop searching numeric suffixes
            // and use the stable storage identity. Recovery must not hit the
            // generic 10,000-name collision limit or quadratic retry cost.
            let originalKey = FileNaming.key(item.name)
            func fallbackName() throws -> String {
                let extensionName = FileSniffer.fileExtension(for: head)
                let fallback = "Recovered File " + orphan.id.uuidString.lowercased() + "." + extensionName
                return try FileNaming.unique(fallback, folder: false, taken: unavailable)
            }
            if saturatedNames[parent]?.contains(originalKey) == true {
                item.name = try fallbackName()
            } else {
                do { item.name = try FileNaming.unique(item.name, folder: false, limit: 32, taken: unavailable) }
                catch FMError.conflict {
                    saturatedNames[parent, default: []].insert(originalKey)
                    item.name = try fallbackName()
                }
            }
            taken[parent, default: []].insert(FileNaming.key(item.name))
            upserts.append(item); stagedIDs.insert(item.id); rescued += 1
            // Large rescues are recorded in steps, so progress survives an interruption.
            if upserts.count >= 5_000 {
                try commit(InventoryChange(upserts: upserts))
                upserts.removeAll(keepingCapacity: true)
                stagedIDs.removeAll(keepingCapacity: true)
                taken.removeAll(keepingCapacity: true)
            }
        }
        if !upserts.isEmpty { try commit(InventoryChange(upserts: upserts)) }
        return rescued
    }
    /// Reads random chunks of random files to find damage early. Returns the names of
    /// files that failed authentication.
    public func verifySample(files limit: Int = 24, session token: UUID? = nil) async throws -> [String] {
        let s = try current(session: token)
        guard limit > 0 else { return [] }
        var damaged: [String] = []
        // Reservoir sampling: one pass, no copy of a 2,000,000-item inventory.
        var files: [LibraryItem] = [], seen = 0
        for item in s.inventory.items.values where !item.folder {
            seen += 1
            if seen & 4095 == 0 { try Task.checkCancellation() }
            if files.count < limit { files.append(item) }
            else { let slot = Int.random(in: 0..<seen); if slot < limit { files[slot] = item } }
        }
        for item in files {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            guard s.inventory[item.id]?.storageID == item.storageID else { continue }
            do {
                // Registered reader is revoked on lock, and disk/decryption
                // don't hold the vault actor while the library is in use.
                let opened = try reader(for: item.id)
                defer { release(opened) }
                guard opened.size == UInt64(item.size) else { throw FMError.invalidData }
                if opened.size > 0 {
                    _ = try await BackgroundWork.run {
                        try opened.read(offset: UInt64.random(in: 0..<opened.size), count: 1)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                guard session === s else { throw FMError.locked }
                if s.inventory[item.id]?.storageID == item.storageID { damaged.append(item.name) }
            }
        }
        guard session === s else { throw FMError.locked }
        return damaged
    }
    /// Releases rebuildable indexes after a memory warning.
    public func dropCaches() { session?.inventory.dropCaches() }

    // MARK: Removing data safely

    /// Removes file data around a change: set aside first, put back if the change fails,
    /// deleted once it is recorded. A crash in between is settled at the next unlock
    /// (`settleSetAside`), so a deleted file never comes back as "recovered" and a kept
    /// file never loses its data.
    private func commit(_ change: InventoryChange, discarding storages: Set<UUID>, in directory: URL) throws {
        let s = try current()
        try s.ledger.checkFiles()
        if !storages.isEmpty { try beginBlobChanges(s) }
        var setAside: [UUID] = []
        do {
            for id in storages {
                let source = blob(id, in: directory)
                guard try FileSystemSupport.Stamp.existing(source) != nil else { continue }
                try fm.moveItem(at: source, to: aside(id, in: directory))
                setAside.append(id)
            }
            try commit(change)
        }
        catch {
            // If the commit outcome is unknown, leave both versions for recovery.
            // Moving an old blob back or deleting a new blob can contradict a record
            // that actually reached storage before the I/O error.
            if s.ledger.uncertainAppend { s.needsRecovery = true; throw error }
            for id in setAside {
                do { try fm.moveItem(at: aside(id, in: directory), to: blob(id, in: directory)) }
                catch { s.needsRecovery = true }
            }
            throw error
        }
        for id in setAside {
            do { try fm.removeItem(at: aside(id, in: directory)) }
            catch { s.needsRecovery = true }
        }
    }
    private func aside(_ id: UUID, in directory: URL) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".deleted") }
    /// After an unclean end: data set aside for a change that was recorded is deleted;
    /// data of a change that never was recorded goes back.
    private func settleSetAside(uncertain: Bool) throws {
        let s = try current()
        let names = try fm.contentsOfDirectory(atPath: s.directory.path)
        for name in names where name.hasSuffix(".deleted") {
            guard let id = UUID(uuidString: String(name.dropLast(8))) else { continue }
            let file = s.directory.appendingPathComponent(name)
            _ = try FileSystemSupport.Stamp(file)
            if s.inventory.ownsStorage(id) || uncertain {
                try fm.moveItem(at: file, to: blob(id, in: s.directory))
            } else { try fm.removeItem(at: file) }
        }
    }

    // MARK: Albums (portable, encrypted metadata; never file contents)

    public func playlists() throws -> [FileAlbum] {
        let s = try current()
        let url = s.directory.appendingPathComponent("playlists.dat")
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached = s.albumCache, actual == s.albumStamp { return cached }
        let lists = actual != nil ? try Self.decodePlaylists(at: url, key: s.master) : []
        guard try FileSystemSupport.Stamp.existing(url) == actual else { throw FMError.conflict }
        s.albumStamp = actual; s.albumCache = lists
        return lists
    }
    /// A capability for metadata queued by the currently open session.
    public func metadataSession() throws -> UUID { try current().albumSession }
    public func albumSnapshot() throws -> (albums: [FileAlbum], token: UUID) {
        let s = try current()
        return (try playlists(), s.albumSession)
    }
    /// One actor hop for all references, rather than enumerating the entire library.
    public func albumItems(_ ids: [UUID]) throws -> [LibraryItem] {
        let inventory = try current().inventory
        return ids.compactMap { inventory.isVisible($0) ? inventory[$0] : nil }
    }
    public func savePlaylists(_ lists: [FileAlbum], session token: UUID? = nil) throws {
        let s = try current()
        if let token, token != s.albumSession { throw FMError.locked }
        if s.albumCache == nil { _ = try playlists() }
        let url = s.directory.appendingPathComponent("playlists.dat")
        guard try FileSystemSupport.Stamp.existing(url) == s.albumStamp else { throw FMError.conflict }
        if s.albumCache == lists { return }
        try FileAlbum.validate(lists, privateMode: true)
        let data = try JSONEncoder().encode(lists)
        guard data.count < 32 * 1_048_576 - 28 else { throw FMError.tooLarge }
        guard try FileSystemSupport.Stamp.existing(url) == s.albumStamp else { throw FMError.conflict }
        try FileSystemSupport.publish(KeyDerivation.seal(data, key: s.master, aad: Data("FileManager/playlists/v1".utf8)),
                                      to: url, replacing: s.albumStamp != nil, validate: {
            guard try FileSystemSupport.Stamp.existing(url) == s.albumStamp else { throw FMError.conflict }
        })
        try FileSystemSupport.synchronizeDirectory(s.directory)
        s.albumStamp = try FileSystemSupport.Stamp(url); s.albumCache = lists
    }
    private static func decodePlaylists(at url: URL, key: SymmetricKey) throws -> [FileAlbum] {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let sealed = try BoundedIO.read(url, limit: 32 * 1_048_576)
        let data = try KeyDerivation.open(sealed, key: key, aad: Data("FileManager/playlists/v1".utf8))
        let lists = try JSONDecoder().decode([FileAlbum].self, from: data)
        try FileAlbum.validate(lists, privateMode: true); return lists
    }

    /// The small persistent side documents are independent from file data.
    /// Authenticate and remember their revisions on read; identical writes
    /// then skip encryption and disk entirely. An externally changed document
    /// is never overwritten by an old in-memory copy.
    func readMetadata(_ filename: String, domain: Data, limit: Int, in s: Session, directory: URL? = nil) throws -> Data? {
        let url = (directory ?? s.directory).appendingPathComponent(filename)
        do {
            guard let stamp = try FileSystemSupport.Stamp.existing(url) else {
                s.metadataRevisions[filename] = MetadataRevision(stamp: nil, digest: nil)
                return nil
            }
            let data = try KeyDerivation.open(BoundedIO.read(url, limit: limit + 28), key: s.master, aad: domain)
            guard data.count <= limit, try FileSystemSupport.Stamp.existing(url) == stamp else { throw FMError.conflict }
            s.metadataRevisions[filename] = MetadataRevision(stamp: stamp, digest: Checksum.sha256(data))
            return data
        } catch {
            // An unreadable existing file is not equivalent to verified
            // absence. Do not let a UI default replace its only saved data.
            var previous = s.metadataRevisions[filename] ?? MetadataRevision(stamp: nil, digest: nil)
            previous.readFailed = true
            s.metadataRevisions[filename] = previous
            throw error
        }
    }

    func writeMetadata(_ data: Data, filename: String, domain: Data, limit: Int, in s: Session,
                       directory: URL? = nil, protection: Data.WritingOptions = .completeFileProtection) throws {
        guard data.count <= limit else { throw FMError.tooLarge }
        let parent = directory ?? s.directory
        let url = parent.appendingPathComponent(filename)
        let stamp = try FileSystemSupport.Stamp.existing(url)
        if s.metadataRevisions[filename] == nil, stamp != nil {
            _ = try readMetadata(filename, domain: domain, limit: limit, in: s, directory: directory)
        }
        let digest = Checksum.sha256(data)
        if let previous = s.metadataRevisions[filename] {
            guard !previous.readFailed else {
                throw FMError.unsupported("Existing metadata could not be read. The original was kept; reopen the library before trying again.")
            }
            guard stamp == previous.stamp else { throw FMError.conflict }
            if previous.digest == digest { return }
        }
        let sealed = try KeyDerivation.seal(data, key: s.master, aad: domain)
        try FileSystemSupport.publish(sealed, to: url, replacing: stamp != nil, protection: protection, validate: {
            guard try FileSystemSupport.Stamp.existing(url) == stamp else { throw FMError.conflict }
        })
        try FileSystemSupport.synchronizeDirectory(parent)
        s.metadataRevisions[filename] = MetadataRevision(stamp: try FileSystemSupport.Stamp(url), digest: digest)
    }

    // MARK: Picture groups

    static let pictureGroupsDomain = Data("FileManager/picture-groups/v1".utf8)
    /// Saved picture groups, sealed with the library key. Members refer to items by identity, so
    /// they follow moves; items gone from the library are left out when a group opens.
    public func pictureGroups() throws -> [PictureGroup] {
        let s = try current()
        guard let data = try readMetadata("groups.dat", domain: Self.pictureGroupsDomain, limit: PictureGroups.storageLimit, in: s) else { return [] }
        return try Self.decodePictureGroups(data)
    }
    public func savePictureGroups(_ groups: [PictureGroup], session token: UUID? = nil) throws {
        let s = try current()
        if let token, token != s.albumSession { throw FMError.locked }
        if s.metadataRevisions["groups.dat"] == nil, try pictureGroups() == groups { return }
        try PictureGroups.validate(groups, privateMode: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970; encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(groups)
        try writeMetadata(data, filename: "groups.dat", domain: Self.pictureGroupsDomain, limit: PictureGroups.storageLimit, in: s)
    }
    static func decodePictureGroups(at url: URL, key: SymmetricKey) throws -> [PictureGroup] {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let sealed = try BoundedIO.read(url, limit: PictureGroups.storageLimit + 28)
        return try decodePictureGroups(KeyDerivation.open(sealed, key: key, aad: pictureGroupsDomain))
    }
    private static func decodePictureGroups(_ data: Data) throws -> [PictureGroup] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let groups = try decoder.decode([PictureGroup].self, from: data)
        try PictureGroups.validate(groups, privateMode: true); return groups
    }

    // MARK: Sparse private item annotations

    private static let annotationFile = "annotations.dat"
    private static let annotationDomain = Data("FileManager/annotations/v1".utf8)
    private static let annotationLimit = 32 * 1_048_576
    private static func decodeAnnotations(at url: URL, key: SymmetricKey) throws -> [UUID: ItemAnnotation] {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let sealed = try BoundedIO.read(url, limit: annotationLimit + 28)
        let plain = try KeyDerivation.open(sealed, key: key, aad: annotationDomain)
        let result = try JSONDecoder().decode([UUID: ItemAnnotation].self, from: plain)
        guard result.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }
        for value in result.values { try value.validate(privateMode: true) }
        return result
    }
    /// One-time, idempotent migration for the intermediate encrypted sidecar.
    /// The inventory journal now carries metadata in the same authenticated
    /// record as each file, so one description edit appends only one item.
    func migrateAnnotationsIfNeeded(_ s: Session) throws {
        guard !s.annotationMigrationChecked else { return }
        let url = s.directory.appendingPathComponent(Self.annotationFile)
        guard try FileSystemSupport.Stamp.existing(url) != nil else { s.annotationMigrationChecked = true; return }
        let legacy = try Self.decodeAnnotations(at: url, key: s.master)
        var batch: [LibraryItem] = []
        for (id, annotation) in legacy {
            guard var item = s.inventory[id], item.annotation == nil else { continue }
            try annotation.validate(privateMode: true, kind: item.kind)
            item.annotation = annotation.isEmpty ? nil : annotation
            batch.append(item)
            if batch.count >= 128 { try commit(InventoryChange(upserts: batch)); batch.removeAll(keepingCapacity: true) }
        }
        if !batch.isEmpty { try commit(InventoryChange(upserts: batch)) }
        // Journal commits were durable before removing the old copy. If
        // interrupted halfway, already migrated entries are skipped on retry.
        try fm.removeItem(at: url)
        try FileSystemSupport.synchronizeDirectory(s.directory)
        s.annotationMigrationChecked = true
    }

    public func itemAnnotations() throws -> [UUID: ItemAnnotation] {
        let s = try current()
        try migrateAnnotationsIfNeeded(s)
        return Dictionary(s.inventory.items.values.compactMap { item in item.annotation.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }
    public func itemAnnotations(for ids: [UUID]) throws -> [UUID: ItemAnnotation] {
        let s = try current()
        try migrateAnnotationsIfNeeded(s)
        return Dictionary(ids.compactMap { id in s.inventory[id]?.annotation.map { (id, $0) } }, uniquingKeysWith: { first, _ in first })
    }
    public func updateAnnotation(_ id: UUID, patch: ItemAnnotationPatch, session token: UUID) throws {
        let s = try current()
        guard s.albumSession == token else { throw FMError.locked }
        try migrateAnnotationsIfNeeded(s)
        try setAnnotation(id, value: patch.applying(to: s.inventory[id]?.annotation), session: token)
    }
    public func setAnnotation(_ id: UUID, value: ItemAnnotation?, session token: UUID) throws {
        let s = try current()
        guard s.albumSession == token else { throw FMError.locked }
        try migrateAnnotationsIfNeeded(s)
        guard var item = s.inventory[id], !s.inventory.isHidden(id) else { throw FMError.invalidPath }
        let next = value.flatMap { $0.isEmpty ? nil : $0 }
        if let next { try next.validate(privateMode: true, kind: item.kind) }
        guard item.annotation != next else { return }
        item.annotation = next
        try commit(InventoryChange(upserts: [item]))
    }

    // MARK: Resume positions

    /// Ordinary playback can start from the beginning if the position book is unreadable.
    public func resumeBook() -> ResumeBook { (try? checkedResumeBook()) ?? ResumeBook() }
    /// Callers that may write positions or propose removing media must distinguish a
    /// genuinely absent book from an unreadable one. Never replace the latter with empty data.
    public func checkedResumeBook(session token: UUID? = nil) throws -> ResumeBook {
        let s = try current(session: token)
        guard let data = try readMetadata("resume.dat", domain: Data("FileManager/resume/v2".utf8), limit: ResumeBook.maximumEncodedBytes, in: s) else { return ResumeBook() }
        return try ResumeBook.decode(data)
    }
    public func saveResumeBook(_ book: ResumeBook) throws {
        let s = try current()
        try writeMetadata(book.encoded(), filename: "resume.dat", domain: Data("FileManager/resume/v2".utf8), limit: ResumeBook.maximumEncodedBytes, in: s)
    }

    // MARK: Manual folder order

    static let orderLimit = FolderOrdering.byteLimit
    /// Manual item order per folder ("" is the top level; values are item IDs), sealed with the
    /// library key. Missing or damaged data is no order: items fall back to import order.
    public func folderOrders(session token: UUID? = nil) -> [String: [String]] {
        (try? checkedFolderOrders(session: token)) ?? [:]
    }
    /// Writers must distinguish an absent file from a malformed/unreadable one.
    public func checkedFolderOrders(session token: UUID? = nil) throws -> FolderOrdering.Map {
        let s = try current()
        if let token, token != s.albumSession { throw FMError.locked }
        guard let data = try readMetadata("order.dat", domain: Data("FileManager/order/v1".utf8), limit: Self.orderLimit, in: s) else { return [:] }
        return try JSONDecoder().decode(FolderOrdering.Map.self, from: data)
    }
    public func saveFolderOrders(_ orders: [String: [String]], session token: UUID? = nil) throws {
        let s = try current()
        if let token, token != s.albumSession { throw FMError.locked }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try writeMetadata(encoder.encode(orders), filename: "order.dat", domain: Data("FileManager/order/v1".utf8), limit: Self.orderLimit, in: s)
    }
    static func decodeOrders(at url: URL, key: SymmetricKey) -> [String: [String]]? {
        guard let flags = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), flags.isRegularFile == true, flags.isSymbolicLink != true,
              let sealed = try? BoundedIO.read(url, limit: orderLimit + 28),
              let data = try? KeyDerivation.open(sealed, key: key, aad: Data("FileManager/order/v1".utf8)) else { return nil }
        return try? JSONDecoder().decode([String: [String]].self, from: data)
    }

    // MARK: Browser

    private static let browserLimit = 16 * 1_048_576

    public func browserState() throws -> [VaultBrowserPart: Data] {
        let s = try current()
        var result: [VaultBrowserPart: Data] = [:]
        for part in VaultBrowserPart.allCases {
            if let data = try? readMetadata(part.filename, domain: part.domain, limit: Self.browserLimit, in: s) { result[part] = data }
        }
        return result
    }

    public func saveBrowserState(_ data: Data, part: VaultBrowserPart, session token: UUID? = nil) throws {
        let s = try current(session: token)
        try writeMetadata(data, filename: part.filename, domain: part.domain, limit: Self.browserLimit, in: s)
    }

    /// Recovery envelopes are keyed to the *actual* open library, not the
    /// main catalog ID shared by its separate secondary library. Unknown or
    /// unreadable partitions cannot authorize an overwrite of saved data.
    public func browserRecoveryContext() throws -> (vaultID: UUID, unreadable: Set<VaultBrowserPart>) {
        let s = try current()
        let unreadable = Set(VaultBrowserPart.allCases.filter { part in
            s.metadataRevisions[part.filename]?.readFailed != false
        })
        return (s.catalog.vaultID, unreadable)
    }

    /// The last authenticated browser revision or a verified missing file.
    /// Used only on a failed final save; successful saves need no second hash.
    public func browserRecoveryBase(_ part: VaultBrowserPart, session token: UUID? = nil) throws -> Data? {
        let s = try current(session: token)
        guard let known = s.metadataRevisions[part.filename], !known.readFailed else { throw FMError.conflict }
        return known.digest
    }

    /// Replay a sealed, RAM-only recovery draft only against its last verified
    /// baseline. Re-read the actual file rather than trusting an old stamp from
    /// a prior unlock; idempotent replay performs no persistent write.
    public func restoreBrowserDraft(_ data: Data, part: VaultBrowserPart, base: Data?, vaultID: UUID? = nil) throws {
        let s = try current()
        guard vaultID == nil || vaultID == s.catalog.vaultID else { throw FMError.locked }
        guard data.count <= Self.browserLimit else { throw FMError.tooLarge }
        if let base, base.count != 32 { throw FMError.invalidData }
        let current = try readMetadata(part.filename, domain: part.domain, limit: Self.browserLimit, in: s)
        if current == data { return }
        guard current.map(Checksum.sha256) == base else { throw FMError.conflict }
        try writeMetadata(data, filename: part.filename, domain: part.domain, limit: Self.browserLimit, in: s)
    }

    /// User-requested recovery of a conflicting browser draft as a separate
    /// encrypted library file, never as an overwrite of the active profile.
    public func keepBrowserRecoveryCopy(_ data: Data, part: VaultBrowserPart, vaultID: UUID) throws -> String {
        let s = try current()
        guard s.catalog.vaultID == vaultID else { throw FMError.locked }
        guard data.count <= Self.browserLimit else { throw FMError.tooLarge }
        return try importData(data, name: "Recovered Browser " + part.rawValue + ".json", parent: nil, uniquing: true).name
    }

    private static func readBrowserPart(_ part: VaultBrowserPart, at url: URL, key: SymmetricKey) throws -> Data {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let sealed = try BoundedIO.read(url, limit: browserLimit + 28)
        return try KeyDerivation.open(sealed, key: key, aad: part.domain)
    }

    // MARK: Workspace

    /// Session recovery is authenticated ciphertext in RAM, never a disk draft or saved key.
    public func sealWorkspace(_ data: Data, session token: UUID? = nil) throws -> Data {
        let s = try current(session: token)
        guard data.count <= 64 * 1_048_576 else { throw FMError.tooLarge }
        return try KeyDerivation.seal(data, key: workspaceKey(s.master), aad: Data("workspace/v1".utf8))
    }
    public func openWorkspace(_ sealed: Data) throws -> Data {
        let s = try current()
        guard sealed.count <= 64 * 1_048_576 + 28 else { throw FMError.tooLarge }
        return try KeyDerivation.open(sealed, key: workspaceKey(s.master), aad: Data("workspace/v1".utf8))
    }
    private func workspaceKey(_ master: SymmetricKey) -> SymmetricKey {
        KeyDerivation.hkdf(master, salt: Data(), info: "FileManager/workspace/v1")
    }

    // MARK: Metadata

    /// A thumbnail editor can outlive a content replacement or a second editor.
    /// Distinguish an automatic (nil revision) baseline from an unwitnessed change.
    public struct ThumbnailBaseline: Sendable {
        public let storage: UUID, revision: UUID?
        public init(storage: UUID, revision: UUID?) { self.storage = storage; self.revision = revision }
    }
    /// The media's thumbnail choice; nil returns it to the automatic still.
    /// Returns whether a journal entry was written and cached artwork needs invalidation.
    @discardableResult public func setThumbnail(_ id: UUID, choice: ThumbnailChoice?, baseline: ThumbnailBaseline? = nil,
                                                session token: UUID? = nil) throws -> Bool {
        let state = try current(session: token)
        guard choice?.valid ?? true else { throw FMError.invalidData }
        guard state.inventory.isVisible(id), var item = state.inventory[id], !item.folder else { throw FMError.invalidPath }
        if let baseline, baseline.storage != item.storageID { throw FMError.conflict }
        guard item.thumbnail != choice else { return false }
        if let old = item.thumbnail, let choice, old.samePresentation(as: choice) { return false }
        if let baseline, baseline.revision != item.thumbnail?.revision { throw FMError.conflict }
        item.thumbnail = choice
        try commit(InventoryChange(upserts: [item]))
        return true
    }

    public func thumbnailSealer(session token: UUID? = nil) throws -> ThumbnailSealer { ThumbnailSealer(master: try current(session: token).master) }
    /// One session-consistent snapshot includes custom album slots. If album
    /// metadata is unreadable, refuse eviction rather than dropping those caches.
    public func thumbnailMaintenanceItems(session token: UUID) throws -> ThumbnailMaintenanceItems {
        let s = try current(session: token)
        var originals = [UUID](), items = [String]()
        originals.reserveCapacity(s.inventory.items.count)
        for item in s.inventory.items.values {
            originals.append(item.id)
            if item.annotation?.folderArtwork != nil { items.append("folder-artwork-" + item.id.uuidString) }
        }
        for group in try pictureGroups() {
            items.append("group-cover-" + group.id.uuidString)
            for member in group.members { items.append("group-member-\(group.id.uuidString)-\(member.id.uuidString)") }
        }
        for album in try playlists() {
            if album.cover?.thumbnail != nil || album.cover?.automaticThumbnail == true { items.append(album.coverCacheIdentity) }
            for style in album.shortcutStyles ?? [] where style.artwork != nil || style.thumbnail != nil || style.automaticThumbnail == true {
                items.append(album.shortcutCacheIdentity(style))
            }
        }
        return ThumbnailMaintenanceItems(originalIDs: originals, customSlots: items)
    }

    // MARK: Reading

    /// An explicitly requested encrypted-file export. This is the original
    /// authenticated container, not a plaintext stream or a vault key/catalog.
    /// The caller may present it as a file URL; never delete the returned URL.
    public func encryptedFileURL(for id: UUID, session token: UUID? = nil, expectedStorage: UUID? = nil) throws -> URL {
        let s = try current(session: token)
        guard let item = s.inventory[id], !item.folder, s.inventory.isVisible(id) else { throw FMError.invalidPath }
        guard expectedStorage == nil || item.storageID == expectedStorage else { throw FMError.conflict }
        let url = blob(item.storageID, in: s.directory)
        let stamp = try FileSystemSupport.Stamp(url)
        let reader = try CryptoReader(url: url, master: s.master, expectedID: item.storageID)
        defer { reader.revoke() }
        guard reader.size == UInt64(item.size), try FileSystemSupport.Stamp(url) == stamp else { throw FMError.invalidData }
        return url
    }

    public func reader(for id: UUID, session token: UUID? = nil, expectedStorage: UUID? = nil) throws -> CryptoReader {
        let s = try current(session: token)
        guard let item = s.inventory[id], !item.folder else { throw FMError.invalidPath }
        guard expectedStorage == nil || item.storageID == expectedStorage else { throw FMError.conflict }
        let result = try CryptoReader(url: blob(item.storageID, in: s.directory), master: s.master, expectedID: item.storageID)
        guard result.size == UInt64(item.size) else { result.revoke(); throw FMError.invalidData }
        readers.removeAll { $0.reader == nil }
        readers.append(ReaderLease(storage: item.storageID, reader: result)); return result
    }
    public func release(_ reader: CryptoReader) { reader.revoke(); readers.removeAll { $0.reader == nil || $0.reader === reader } }
    /// Only readers of removed content lose access; other open files keep playing.
    private func revokeReaders(_ storages: Set<UUID>) {
        guard !storages.isEmpty else { return }
        readers.removeAll { entry in
            guard let reader = entry.reader else { return true }
            guard storages.contains(entry.storage) else { return false }
            reader.revoke(); return true
        }
    }

    // MARK: Creating

    @discardableResult
    public func createFolder(name: String, parent: UUID?, uniquing: Bool = false, session token: UUID? = nil) throws -> LibraryItem {
        _ = try current(session: token)
        let name = uniquing ? try uniqueName(name, folder: true, parent: parent) : name
        try check(name: name, parent: parent)
        let folder = LibraryItem(parent: parent, name: name, folder: true)
        try commit(InventoryChange(upserts: [folder]))
        return folder
    }
    /// Publish a complete candidate and retire the original in one journal transaction.
    public func commitImportReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                        parent: UUID?, session token: UUID, expectedOriginalStorage: UUID? = nil) throws {
        try publishReplacement(candidate: candidate, replacing: original, named: name, from: parent, to: parent,
                               session: token, expectedOriginalStorage: expectedOriginalStorage, expectedCandidateStorage: nil)
    }
    public func commitMoveReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                      from sourceParent: UUID?, to parent: UUID?, session token: UUID,
                                      expectedOriginalStorage: UUID? = nil, expectedCandidateStorage: UUID? = nil) throws {
        try publishReplacement(candidate: candidate, replacing: original, named: name, from: sourceParent, to: parent,
                               session: token, expectedOriginalStorage: expectedOriginalStorage, expectedCandidateStorage: expectedCandidateStorage)
    }
    private func publishReplacement(candidate: UUID, replacing original: UUID, named name: String,
                                    from sourceParent: UUID?, to parent: UUID?, session token: UUID,
                                    expectedOriginalStorage: UUID?, expectedCandidateStorage: UUID?) throws {
        let s = try current(session: token), inventory = s.inventory
        try PathPolicy.filename(name)
        guard candidate != original, inventory.isLiveFolder(parent),
              var replacement = inventory[candidate], var previous = inventory[original],
              inventory.isVisible(candidate), inventory.isVisible(original),
              replacement.parent == sourceParent, previous.parent == parent,
              expectedOriginalStorage == nil || previous.storageID == expectedOriginalStorage,
              expectedCandidateStorage == nil || replacement.storageID == expectedCandidateStorage,
              inventory.owner(ofName: FileNaming.key(name), in: parent) == original else { throw FMError.conflict }
        guard !inventory.ancestors(of: candidate).contains(where: { $0.id == original }),
              parent != candidate,
              parent.map({ !inventory.ancestors(of: $0).contains(where: { $0.id == candidate }) }) ?? true else { throw FMError.invalidPath }
        replacement.name = name; replacement.parent = parent
        previous.trashed = Date()
        try commit(InventoryChange(upserts: [previous, replacement]))
    }
    /// Encrypts a file into the library. A name already in use receives a numbered suffix.
    @discardableResult
    public func importFile(_ source: URL, name: String? = nil, parent: UUID?, session token: UUID? = nil, committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in }) async throws -> LibraryItem {
        let result = try await importBatch([.file(source, name: name)], parent: parent, session: token, committed: committed, progress: { _, _ in })
        if let failure = result.failures.first { throw FMError.unsupported(failure.message) }
        guard let item = result.items.first else { throw FMError.invalidData }
        return item
    }
    /// Imports many files with a bounded number of journal records. A file that cannot be read
    /// is reported in the result and the rest go on; files that finished before a cancellation
    /// or a lock stay in the library.
    @discardableResult
    public func importFiles(_ sources: [URL], parent: UUID?, session token: UUID? = nil, committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in }, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> VaultImport {
        try await importBatch(sources.map { .file($0) }, parent: parent, session: token, committed: committed, progress: progress)
    }
    @discardableResult public func importSources(_ sources: [VaultImportSource], parent: UUID?, session token: UUID,
                                                committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in },
                                                progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> VaultImport {
        try await importBatch(sources, parent: parent, session: token, committed: committed, progress: progress)
    }
    /// Encryption runs off the actor, one file at a time, so the library stays responsive;
    /// records are committed on the actor in groups of up to 32 files or once a second, each
    /// time choosing names against the folder as it is then.
    private func importBatch(_ sources: [VaultImportSource], parent: UUID?, session token: UUID?, committed: @escaping @Sendable ([LibraryItem]) -> Void, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> VaultImport {
        let s = try current(session: token)
        guard s.inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let directory = s.directory, master = s.master
        var pending: [(item: LibraryItem, wanted: String, stage: URL)] = [], result = VaultImport()
        var lastCommit = ProcessInfo.processInfo.systemUptime
        func flush() throws {
            guard !pending.isEmpty else { return }
            guard session === s else { throw FMError.locked }
            guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The folder was deleted while files were being imported.") }
            var taken = Set<String>(), items: [LibraryItem] = []
            for entry in pending {
                var item = entry.item
                item.name = try FileNaming.unique(entry.wanted, folder: false) {
                    let key = FileNaming.key($0)
                    return taken.contains(key) || s.inventory.owner(ofName: key, in: parent) != nil
                }
                taken.insert(FileNaming.key(item.name)); items.append(item)
            }
            // Ciphertext becomes visible only after the session and destination have
            // been revalidated. No suspension between publication and journal commit.
            try beginBlobChanges(s)
            var published: [URL] = []
            do {
                for entry in pending {
                    let target = Self.blob(entry.item.storageID, in: directory)
                    try fm.moveItem(at: entry.stage, to: target)
                    published.append(target)
                }
                try commit(InventoryChange(upserts: items))
            } catch {
                if !s.ledger.uncertainAppend {
                    for url in published {
                        do { try fm.removeItem(at: url) } catch { s.needsRecovery = true }
                    }
                }
                for entry in pending { try? fm.removeItem(at: entry.stage) }
                pending.removeAll()
                throw error
            }
            result.items += items; pending.removeAll()
            committed(items)
            lastCommit = ProcessInfo.processInfo.systemUptime
        }
        do {
            for (offset, source) in sources.enumerated() {
                try Task.checkCancellation()
                let wanted = source.name
                var item = LibraryItem(parent: parent, name: wanted)
                let target = try StagingArea.freshURL()
                do {
                    try PathPolicy.filename(wanted)
                    let id = item.storageID
                    let facts = try await BackgroundWork.run { try Self.encrypt(source, to: target, master: master, id: id) }
                    item.size = facts.size
                    // The original's dates travel with it; `added` is the moment of import.
                    if let modified = facts.modified { item.modified = modified }
                    item.created = facts.created ?? item.modified
                } catch is CancellationError {
                    try? fm.removeItem(at: target); throw CancellationError()
                } catch {
                    try? fm.removeItem(at: target)
                    guard session === s else { throw FMError.locked }
                    // Capacity exhaustion affects all following files: preserve
                    // finished work and return rather than retry every input.
                    if Self.outOfSpace(error) { throw error }
                    result.failures.append(ItemFailure(name: wanted, message: error.localizedDescription))
                    progress(offset + 1, sources.count)
                    continue
                }
                guard session === s else { try? fm.removeItem(at: target); throw FMError.locked }
                pending.append((item: item, wanted: wanted, stage: target))
                progress(offset + 1, sources.count)
                if pending.count >= 32 || ProcessInfo.processInfo.systemUptime - lastCommit >= 1 { try flush() }
            }
            try flush()
        } catch {
            // Keep what finished; remove ciphertext that no record will reference.
            do { try flush() } catch { for entry in pending { try? fm.removeItem(at: entry.stage) } }
            throw error
        }
        return result
    }
    /// Encrypts one file and checks the result. Runs off the actor.
    private static func encrypt(_ source: VaultImportSource, to destination: URL, master: SymmetricKey, id: UUID) throws -> (size: Int64, modified: Date?, created: Date?) {
        let modified: Date?, created: Date?
        switch source.payload {
        case .file(let url):
            let scoped = FileSystemSupport.beginAccess(url)
            defer { if scoped { FileSystemSupport.endAccess(url) } }
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            modified = values?.contentModificationDate; created = values?.creationDate
            try CryptoReader.write(from: url, to: destination, master: master, id: id)
        case .memory(let data, let mtime, let birth):
            modified = mtime; created = birth
            try CryptoReader.write(data: data, to: destination, master: master, id: id)
        }
        do {
            let reader = try CryptoReader(url: destination, master: master, expectedID: id)
            defer { reader.revoke() }
            let finite: (Date?) -> Date? = { date in date.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } }
            return (Int64(reader.size), finite(modified), finite(created))
        } catch { try? FileManager.default.removeItem(at: destination); throw error }
    }
    @discardableResult
    public func createText(name: String, text: String, parent: UUID?, uniquing: Bool = false, session token: UUID? = nil) throws -> LibraryItem {
        _ = try current(session: token)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        return try importData(Data(text.utf8), name: name, parent: parent, uniquing: uniquing, session: token)
    }
    @discardableResult
    public func importData(_ data: Data, name: String, parent: UUID?, uniquing: Bool = false, itemID: UUID? = nil, session token: UUID? = nil) throws -> LibraryItem {
        let s = try current(session: token)
        if let id = itemID, let committed = try committedTransfer(id, in: s) { return committed }
        let name = uniquing ? try uniqueName(name, folder: false, parent: parent) : name
        try check(name: name, parent: parent)
        var item = LibraryItem(id: itemID ?? UUID(), parent: parent, name: name, size: Int64(data.count))
        guard s.inventory[item.id] == nil else { throw FMError.conflict }
        // Ordinary imports keep separate content revisions; transfer outputs
        // bind their first blob to a stable ID so interrupted finalization
        // remains idempotent.
        if itemID == nil { item.contentID = UUID() }
        let target = blob(item.storageID, in: s.directory)
        try beginBlobChanges(s)
        try CryptoReader.write(data: data, to: target, master: s.master, id: item.storageID)
        do { try commit(InventoryChange(upserts: [item])) }
        catch {
            if !s.ledger.uncertainAppend {
                do { try fm.removeItem(at: target) } catch { s.needsRecovery = true }
            }
            throw error
        }
        return item
    }

    // MARK: Changing

    public func rename(_ id: UUID, name: String, session token: UUID? = nil) throws {
        let inventory = try current(session: token).inventory
        guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
        guard item.name != name else { return }
        try check(name: name, parent: item.parent, excluding: id)
        item.name = name; item.modified = Date()
        try commit(InventoryChange(upserts: [item]))
    }
    /// Renames many items in one change. Swapping two names in one folder works.
    public func rename(_ changes: [UUID: String], session token: UUID? = nil) throws {
        let inventory = try current(session: token).inventory
        var upserts: [LibraryItem] = []
        for (id, name) in changes {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            guard item.name != name else { continue }
            try PathPolicy.filename(name)
            item.name = name; item.modified = Date(); upserts.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
    }
    public func saveText(_ id: UUID, text: String, expectedDigest: Data? = nil, session token: UUID? = nil) throws {
        let s = try current(session: token)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        guard var item = s.inventory[id], !item.folder, item.kind == .text else { throw FMError.invalidPath }
        let data = Data(text.utf8), contentID = UUID(), old = item.storageID
        let original = blob(old, in: s.directory)
        let baselineStamp = try expectedDigest.map { _ in try FileSystemSupport.Stamp(original) }
        if let expectedDigest {
            let reader = try CryptoReader(url: blob(old, in: s.directory), master: s.master, expectedID: old)
            defer { reader.revoke() }
            guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
            let current = try reader.all(limit: 8 * 1_048_576)
            guard Checksum.sha256(current) == expectedDigest else { throw FMError.conflict }
            if current == data { return }
        } else if item.size == Int64(data.count), let reader = try? CryptoReader(url: blob(old, in: s.directory), master: s.master, expectedID: old) {
            defer { reader.revoke() }
            if try reader.read(offset: 0, count: data.count) == data { return }
        }
        let target = blob(contentID, in: s.directory)
        try beginBlobChanges(s)
        try CryptoReader.write(data: data, to: target, master: s.master, id: contentID)
        item.contentID = contentID; item.size = Int64(data.count); item.modified = Date()
        // Existing preview leases may finish reading their immutable old inode.
        do {
            if let baselineStamp, try FileSystemSupport.Stamp(original) != baselineStamp { throw FMError.conflict }
            try commit(InventoryChange(upserts: [item]), discarding: [old], in: s.directory)
        }
        catch {
            if !s.ledger.uncertainAppend {
                do { try fm.removeItem(at: target) } catch { s.needsRecovery = true }
            }
            throw error
        }
    }
    /// Moves or copies items, keeping both when a name is taken. Copying into the same
    /// folder produces "Name copy". Selected items inside another selected folder travel with it.
    @discardableResult
    public func transfer(_ ids: [UUID], to parent: UUID?, copy: Bool, session token: UUID? = nil) async throws -> [LibraryItem] {
        let s = try current(session: token)
        return copy ? try await copyItems(ids, to: parent, session: s.albumSession) : try move(ids, to: parent)
    }
    /// Moves are record changes only: one journal entry for the whole selection.
    private func move(_ ids: [UUID], to parent: UUID?) throws -> [LibraryItem] {
        let inventory = try inventory
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let destinationChain = parent.map { Set(inventory.ancestors(of: $0).map(\.id) + [$0]) } ?? []
        var taken = inventory.liveNameKeys(in: parent)
        var upserts: [LibraryItem] = [], results: [LibraryItem] = []
        for id in topLevel(ids, in: inventory) {
            guard var item = inventory[id], !inventory.isHidden(id) else { throw FMError.invalidPath }
            if item.folder, destinationChain.contains(id) { throw FMError.unsupported("A folder cannot be placed inside itself.") }
            if item.parent == parent { results.append(item); continue }
            item.name = try FileNaming.unique(item.name, folder: item.folder) { taken.contains(FileNaming.key($0)) }
            taken.insert(FileNaming.key(item.name))
            item.parent = parent
            upserts.append(item); results.append(item)
        }
        try commit(InventoryChange(upserts: upserts))
        return results
    }
    /// Copies are planned on the actor, re-encrypted off it (each copy is bound to its own
    /// record), and committed at the end against the folder as it is then.
    private func copyItems(_ ids: [UUID], to parent: UUID?, session token: UUID) async throws -> [LibraryItem] {
        let s = try current(session: token), inventory = s.inventory
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let directory = s.directory, master = s.master
        var upserts: [LibraryItem] = [], roots: [(index: Int, wanted: String, style: FileNaming.Style)] = []
        var blobs: [(from: UUID, to: UUID)] = []
        let selectedRoots = topLevel(ids, in: inventory)
        // The map is shared across the whole selection. A folder can use
        // artwork in a separately selected sibling, so a per-root map would
        // continue referencing the original rather than the copy.
        var mapping: [UUID: UUID] = [:]
        for id in selectedRoots {
            try Task.checkCancellation()
            guard inventory[id] != nil, !inventory.isHidden(id) else { throw FMError.invalidPath }
            mapping[id] = UUID()
            for child in inventory.descendants(of: id, liveOnly: true) { mapping[child] = UUID() }
        }
        for id in selectedRoots {
            try Task.checkCancellation()
            guard let selected = inventory[id] else { throw FMError.invalidPath }
            let style: FileNaming.Style = selected.parent == parent ? .copy : .number
            let members = [id] + inventory.descendants(of: id, liveOnly: true)
            for original in members {
                guard var item = inventory[original], let newID = mapping[original] else { throw FMError.invalidData }
                let oldStorage = item.storageID
                item.id = newID
                if var annotation = item.annotation, var artwork = annotation.folderArtwork,
                   let old = artwork.source.item, let replacement = mapping[old] {
                    artwork.source = PlaylistReference(item: replacement); annotation.folderArtwork = artwork; item.annotation = annotation
                }
                item.parent = original == id ? parent : item.parent.flatMap { mapping[$0] }
                item.trashed = nil
                // A copy enters the library now; its original's creation date stays.
                item.created = item.created ?? item.added ?? item.modified
                item.added = Date()
                if !item.folder { item.contentID = UUID(); blobs.append((from: oldStorage, to: item.storageID)) }
                if original == id { roots.append((index: upserts.count, wanted: selected.name, style: style)) }
                upserts.append(item)
            }
        }
        var staged: [(stage: URL, target: URL)] = [], created: [URL] = []
        defer { for file in staged { try? fm.removeItem(at: file.stage) } }
        do {
            for blob in blobs {
                try Task.checkCancellation()
                guard session === s else { throw FMError.locked }
                let source = Self.blob(blob.from, in: directory), target = try StagingArea.freshURL()
                staged.append((target, Self.blob(blob.to, in: directory)))
                try await BackgroundWork.run {
                    let reader = try CryptoReader(url: source, master: master, expectedID: blob.from)
                    defer { reader.revoke() }
                    try CryptoReader.copy(reader: reader, to: target, master: master, id: blob.to)
                }
            }
            guard session === s else { throw FMError.locked }
            guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The destination folder was deleted during the copy.") }
            var taken = s.inventory.liveNameKeys(in: parent)
            for root in roots {
                let name = try FileNaming.unique(root.wanted, folder: upserts[root.index].folder, style: root.style) { taken.contains(FileNaming.key($0)) }
                taken.insert(FileNaming.key(name)); upserts[root.index].name = name
            }
            if !staged.isEmpty {
                try beginBlobChanges(s)
                for file in staged {
                    try fm.moveItem(at: file.stage, to: file.target)
                    created.append(file.target)
                }
            }
            try commit(InventoryChange(upserts: upserts))
        } catch {
            if !s.ledger.uncertainAppend {
                for url in created { do { try fm.removeItem(at: url) } catch { s.needsRecovery = true } }
            }
            throw error
        }
        return roots.map { upserts[$0.index] }
    }
    @discardableResult
    public func duplicate(_ ids: [UUID], session token: UUID? = nil) async throws -> [LibraryItem] {
        let s = try current(session: token), inventory = s.inventory
        var results: [LibraryItem] = []
        // Group by folder so every duplicate lands beside its original.
        var groups: [UUID?: [UUID]] = [:], order: [UUID?] = []
        for id in ids {
            guard let item = inventory[id] else { throw FMError.invalidPath }
            if groups[item.parent] == nil { order.append(item.parent) }
            groups[item.parent, default: []].append(id)
        }
        for parent in order { results += try await copyItems(groups[parent] ?? [], to: parent, session: s.albumSession) }
        return results
    }
    public func delete(_ id: UUID) throws { try deletePermanently([id]) }

    // MARK: Export, backup and restore

    /// A new, complete plaintext tree. The encrypted store is never changed.
    /// Read one authenticated file at a time off the actor. The immutable COW
    /// inventory snapshot keeps path/identity consistent while listing and lock
    /// remain responsive. A changed or removed source aborts the whole staged
    /// export, never publishing a misleading partial tree.
    public func exportDecrypted(to destination: URL, session token: UUID? = nil, progress: @Sendable (Int, Int) -> Void = { _, _ in }) async throws {
        let s = try current(session: token)
        let parent = destination.deletingLastPathComponent()
        let canonicalParent = parent.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let flags = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true,
              !fm.fileExists(atPath: destination.path),
              canonicalParent != canonicalRoot, !canonicalParent.hasPrefix(canonicalRoot + "/"),
              !destination.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"), destination != root else { throw FMError.invalidPath }
        let staging = parent.appendingPathComponent(".FileManager-export-" + UUID().uuidString, isDirectory: true)
        // Explicit plaintext export inherits the destination's policy (USB and
        // file providers may not support Apple's file protection attributes).
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let snapshot = s.inventory.exportSnapshot()
        let visibleCount = snapshot.items.count - snapshot.hidden.count
        var paths: [UUID: String] = [:]
        var directories: Set<URL> = [staging]
        var declaredFolders = Set<String>()
        var lastFile: URL?, completed = 0
        func path(_ item: LibraryItem) throws -> String {
            if let value = paths[item.id] { return value }
            let value: String
            if let parent = item.parent, let folder = snapshot.items[parent] { value = try path(folder) + "/" + item.name }
            else { value = item.name }
            try PathPolicy.validate(value)
            if item.folder { paths[item.id] = value }
            return value
        }
        func ensureDirectory(_ directory: URL) throws {
            if directories.insert(directory).inserted { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
            else { try FileSystemSupport.requireDirectory(directory) }
        }
        for item in snapshot.items.values where !snapshot.hidden.contains(item.id) {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            let relative = try path(item), target = try PathPolicy.child(relative, of: staging)
            if item.folder {
                // A repaired inventory may contain old conflicting folder names.
                // Never silently merge distinct folders in a reported complete export.
                guard declaredFolders.insert(FileNaming.key(relative)).inserted else { throw FMError.conflict }
                try ensureDirectory(target)
            } else {
                try ensureDirectory(target.deletingLastPathComponent())
                let opened = try reader(for: item.id, session: s.albumSession, expectedStorage: item.storageID)
                defer { release(opened) }
                guard opened.size == UInt64(item.size) else { throw FMError.invalidData }
                try await BackgroundWork.run(priority: .utility) {
                    // Exclusive creation prevents a second recovered record or
                    // external replacement from silently truncating an output.
                    try Data().write(to: target, options: [.withoutOverwriting])
                    let output = try FileHandle(forWritingTo: target)
                    defer { try? output.close() }
                    var offset: UInt64 = 0
                    while offset < opened.size {
                        try Task.checkCancellation()
                        let data = try opened.read(offset: offset, count: CryptoReader.chunkSize)
                        guard !data.isEmpty else { throw FMError.invalidData }
                        try output.write(contentsOf: data); offset += UInt64(data.count)
                    }
                    try output.synchronize()
                    try output.close()
                }
                guard session === s else { throw FMError.locked }
                lastFile = target
            }
            completed += 1; progress(completed, visibleCount)
            if completed & 255 == 0 { await Task.yield() }
        }
        try Task.checkCancellation()
        let flushDirectories = directories, flushFile = lastFile
        try await BackgroundWork.run(priority: .utility) {
            for directory in flushDirectories {
                try Task.checkCancellation()
                try FileSystemSupport.synchronizeDirectory(directory)
            }
            if let flushFile {
                let handle = try FileHandle(forUpdating: flushFile)
                defer { try? handle.close() }
                try FileSystemSupport.synchronizeCommit(handle)
            }
        }
        guard session === s else { throw FMError.locked }
        try Task.checkCancellation()
        guard !fm.fileExists(atPath: destination.path) else { throw FMError.conflict }
        try fm.moveItem(at: staging, to: destination)
        try FileSystemSupport.synchronizeDirectory(parent)
    }

    private static func isDamagedSource(_ error: Error) -> Bool {
        if case FMError.invalidData = error { return true }
        if let error = error as? CocoaError { return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile }
        if let error = error as? POSIXError { return error.code == .ENOENT }
        return error is CryptoKitError
    }

    /// Copies the open library, still encrypted, into a new folder inside `parent`, and
    /// authenticates every chunk on the way. The copy opens with the passcode on any device
    /// and in the Windows recovery tool. A damaged file does not stop the backup: it is
    /// left out and named in the report, and everything else is copied.
    @discardableResult
    public func backup(into parent: URL, session token: UUID? = nil, progress: @Sendable (Int64, Int64) -> Void = { _, _ in }) throws -> BackupReport {
        let s = try current(session: token)
        let canonicalParent = parent.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalParent != canonicalRoot, !canonicalParent.hasPrefix(canonicalRoot + "/") else { throw FMError.invalidPath }
        // A snapshot plus its matching journal is already self-contained.
        try s.ledger.prepareForBackup()
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = try FileNaming.unique("Private Library Backup " + formatter.string(from: Date()), folder: true) { self.fm.fileExists(atPath: parent.appendingPathComponent($0).path) }
        let staging = parent.appendingPathComponent(".FileManager-backup-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let index = staging.appendingPathComponent("Index", isDirectory: true)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)

        // A checked backup runs in one actor turn. Borrow the existing index for
        // the main library and the decoded rows for the second, never a second
        // full-width array of potentially millions of records.
        enum BackupRecords {
            case open(Inventory)
            case snapshot([LibraryItem])
            func files(_ visit: (LibraryItem) throws -> Void) rethrows {
                func walk<C: Collection>(_ entries: C) throws where C.Element == LibraryItem {
                    for entry in entries where !entry.folder { try visit(entry) }
                }
                switch self {
                case .open(let inventory): try walk(inventory.items.values)
                case .snapshot(let rows): try walk(rows)
                }
            }
        }
        var libraries: [(source: URL, target: URL, master: SymmetricKey, items: BackupRecords, main: Bool, ledger: VaultLedger, id: UUID)] = [
            (s.directory, index, s.master, .open(s.inventory), true, s.ledger, s.catalog.vaultID)
        ]
        if s.main, let spare = s.spare {
            let source = spare.directory(in: root)
            let loaded = try VaultLedger.load(from: source, master: spare.master, readOnly: true)
            guard !loaded.damaged, !loaded.rebuilt, !loaded.repaired else {
                throw FMError.unsupported("The second library needs recovery before backup. Open it first.")
            }
            loaded.ledger.close()
            let target = spare.directory(in: index)
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            libraries.append((source, target, spare.master, .snapshot(loaded.items), false, loaded.ledger, spare.vault))
        }
        let total = libraries.reduce(into: Int64(0)) { sum, library in library.items.files { sum += $0.size } }
        var done: Int64 = 0, damaged: [String] = []
        for library in libraries {
            for name in [VaultCatalog.fileName, VaultCatalog.copyName, VaultLedger.journalName] + Self.sideDocumentNames {
                try Task.checkCancellation()
                let source = library.source.appendingPathComponent(name)
                guard let stamp = try FileSystemSupport.Stamp.existing(source) else {
                    if name == VaultLedger.journalName { throw FMError.conflict }
                    continue
                }
                let target = library.target.appendingPathComponent(name)
                if name == VaultCatalog.fileName || name == VaultCatalog.copyName || name == VaultLedger.journalName {
                    try fm.copyItem(at: source, to: target)
                } else {
                    // A checked backup must satisfy the same metadata contract as
                    // strict restore. Write the original verified bytes, never reencrypt.
                    let sealed = try Self.validatedSideDocument(name, at: source, master: library.master)
                    // Removable volumes may not support iPad file-protection
                    // attributes. These bytes are already encrypted.
                    try sealed.write(to: target, options: .withoutOverwriting)
                }
                guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                try handle.synchronize()
            }
            guard try VaultCatalog.read(library.target).vaultID == library.id else { throw FMError.conflict }
        }
        // Check the small required documents for *both* libraries before spending
        // hours copying media. Neither a partial nor an invalid backup is published.
        for library in libraries {
            // The snapshot and every file are authenticated chunk by chunk while copying.
            let snapshot = try CryptoReader(url: library.source.appendingPathComponent(VaultLedger.snapshotName), master: library.master, domain: VaultLedger.domain)
            let snapshotID = snapshot.id; snapshot.revoke()
            try CryptoReader.verifiedCopy(from: library.source.appendingPathComponent(VaultLedger.snapshotName), to: library.target.appendingPathComponent(VaultLedger.snapshotName),
                                          master: library.master, id: snapshotID, domain: VaultLedger.domain)
            try library.items.files { item in
                try Task.checkCancellation()
                let file = item.storageID.uuidString.lowercased() + ".dat"
                do {
                    try CryptoReader.verifiedCopy(from: library.source.appendingPathComponent(file), to: library.target.appendingPathComponent(file),
                                                  master: library.master, id: item.storageID, expectedSize: UInt64(item.size)) { bytes in
                        progress(done + min(bytes, item.size), total)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    guard Self.isDamagedSource(error) else { throw error }
                    damaged.append(library.main ? item.name : "Second library file")
                }
                done += item.size; progress(done, total)
            }
        }
        try Task.checkCancellation()
        for library in libraries { try library.ledger.checkFiles(); try FileSystemSupport.synchronizeDirectory(library.target) }
        try FileSystemSupport.synchronizeDirectory(index)
        try FileSystemSupport.synchronizeDirectory(staging)
        // Every file is already synchronized. One full commit at the end
        // flushes the backup volume without imposing that cost on every blob.
        let primaryCatalog = index.appendingPathComponent(VaultCatalog.fileName)
        let finalCatalog = fm.fileExists(atPath: primaryCatalog.path) ? primaryCatalog : index.appendingPathComponent(VaultCatalog.copyName)
        let finalHandle = try FileHandle(forUpdating: finalCatalog)
        defer { try? finalHandle.close() }
        try FileSystemSupport.synchronizeCommit(finalHandle)
        try finalHandle.close()
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        guard !fm.fileExists(atPath: destination.path) else { throw FMError.conflict }
        try fm.moveItem(at: staging, to: destination)
        try FileSystemSupport.synchronizeDirectory(parent)
        return BackupReport(folder: destination, damaged: damaged)
    }
    /// Copies the library folder exactly as it is, still encrypted and without needing the
    /// passcode. Omit incomplete transfers and operational markers.
    @discardableResult
    public func copyEncryptedIndex(into parent: URL) throws -> URL {
        guard session == nil else { throw FMError.unsupported("Lock the private library before copying it for recovery.") }
        guard exists else { throw FMError.unsupported("There is no private library on this iPad.") }
        try FileSystemSupport.requireDirectory(root)
        let sourcePath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
        guard targetPath != sourcePath, !targetPath.hasPrefix(sourcePath + "/") else { throw FMError.invalidPath }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = try FileNaming.unique("Private Library for Recovery " + formatter.string(from: Date()), folder: true) { self.fm.fileExists(atPath: parent.appendingPathComponent($0).path) }
        let staging = parent.appendingPathComponent(".FileManager-recovery-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let index = staging.appendingPathComponent("Index", isDirectory: true)
        func copy(_ source: URL, to target: URL) throws {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileResourceIdentifierKey, .isDirectoryKey, .isSymbolicLinkKey]
            let before = try source.resourceValues(forKeys: keys)
            guard before.isDirectory == true, before.isSymbolicLink != true else { throw FMError.invalidPath }
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for name in try fm.contentsOfDirectory(atPath: source.path) where name != Self.crossingsName && name != Self.incomingName && name != Self.sessionMarker {
                try Task.checkCancellation()
                let item = source.appendingPathComponent(name)
                let flags = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
                guard flags.isSymbolicLink != true else { throw FMError.invalidPath }
                let output = target.appendingPathComponent(name)
                if flags.isDirectory == true { try copy(item, to: output) }
                else if flags.isRegularFile == true {
                    let stamp = try FileSystemSupport.Stamp(item)
                    try fm.copyItem(at: item, to: output)
                    guard try FileSystemSupport.Stamp(item) == stamp,
                          try FileSystemSupport.Stamp(output).length == stamp.length else { throw FMError.conflict }
                    let handle = try FileHandle(forUpdating: output)
                    defer { try? handle.close() }
                    try handle.synchronize()
                }
            }
            // ResourceValues may be cached on a URL. A fresh URL catches a
            // directory changed by Files or a computer during the raw copy.
            let after = try URL(fileURLWithPath: source.path).resourceValues(forKeys: keys)
            guard before.contentModificationDate == after.contentModificationDate,
                  (before.fileResourceIdentifier as? NSObject) == (after.fileResourceIdentifier as? NSObject) else { throw FMError.conflict }
            try FileSystemSupport.synchronizeDirectory(target)
        }
        try copy(root, to: index)
        try FileSystemSupport.synchronizeDirectory(staging)
        let catalogName = fm.fileExists(atPath: index.appendingPathComponent(VaultCatalog.fileName).path) ? VaultCatalog.fileName : VaultCatalog.copyName
        let handle = try FileHandle(forUpdating: index.appendingPathComponent(catalogName))
        defer { try? handle.close() }
        try FileSystemSupport.synchronizeCommit(handle)
        try handle.close()
        try Task.checkCancellation()
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        try fm.moveItem(at: staging, to: destination)
        try FileSystemSupport.synchronizeDirectory(parent)
        return destination
    }

    /// The Index folder inside whatever the person picked: the Index itself, a backup
    /// folder that holds it, or the folder above.
    static func indexFolder(in chosen: URL) throws -> URL {
        if VaultCatalog.exists(in: chosen) { return chosen }
        for name in ["Private", "Index"] {
            let candidate = chosen.appendingPathComponent(name, isDirectory: true)
            if VaultCatalog.exists(in: candidate) { return candidate }
        }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: chosen.path) {
            for name in names.sorted().reversed() where name.hasPrefix("Private Library Backup") {
                let candidate = chosen.appendingPathComponent(name, isDirectory: true).appendingPathComponent("Index", isDirectory: true)
                if VaultCatalog.exists(in: candidate) { return candidate }
            }
        }
        throw FMError.unsupported("This folder does not contain a private library backup. Choose the backup folder or its Index folder.")
    }

    /// Owned staging directory. Dropping a cancelled preparation releases only its
    /// unpublished copy. After an exchange the same path contains the retired vault.
    public final class Replacement: Sendable {
        fileprivate let staged: URL
        fileprivate let original: UUID
        fileprivate let previousSpare: UUID?
        fileprivate let restored: UUID
        fileprivate let restoredSpare: UUID?
        public let report: RestoreReport

        fileprivate init(staged: URL, original: UUID, previousSpare: UUID?, restored: UUID, restoredSpare: UUID?, report: RestoreReport) {
            self.staged = staged
            self.original = original
            self.previousSpare = previousSpare
            self.restored = restored
            self.restoredSpare = restoredSpare
            self.report = report
        }
        deinit { try? FileManager.default.removeItem(at: staged) }
    }

    /// Settings only. Verify into a separate library while the original remains
    /// usable. A partial salvage is acceptable only for a fresh installation.
    public func prepareReplacement(from chosen: URL, passcode: String, session token: UUID? = nil, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Replacement {
        let s = try current(session: token)
        guard s.main, activeCrossings.isEmpty else { throw FMError.unsupported("Open the main library and pause transfers before restoring.") }
        try s.ledger.checkFiles()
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
            guard session === s, activeCrossings.isEmpty else { throw FMError.locked }
            try s.ledger.checkFiles()
            let result = Replacement(staged: stage, original: s.mainID, previousSpare: s.spare?.vault,
                                     restored: restored.0, restoredSpare: restored.1, report: report)
            pendingReplacement = result
            return result
        } catch {
            await candidate.lock()
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private weak var pendingReplacement: Replacement?
    private func currentIDs() throws -> (UUID, UUID?) {
        let s = try current()
        return (s.mainID, s.spare?.vault)
    }

    /// The UI first closes players and downloads and waits for the lock barrier.
    /// Consume the ticket once. A failed exchange leaves the original in place.
    @discardableResult
    public func installReplacement(_ replacement: Replacement) throws -> URL? {
        guard session == nil, pendingReplacement === replacement, activeCrossings.isEmpty,
              try VaultCatalog.read(root).vaultID == replacement.original,
              try VaultCatalog.read(replacement.staged).vaultID == replacement.restored else { throw FMError.conflict }
        try Task.checkCancellation()
        // Move the candidate out of the launch-cleaned temporary directory first.
        // After the swap this sibling holds the retired *original*, not scratch data.
        let parent = root.deletingLastPathComponent()
        let retired = parent.appendingPathComponent(".FileManager-restore-" + UUID().uuidString, isDirectory: true)
        try fm.moveItem(at: replacement.staged, to: retired)
        pendingReplacement = nil
        do {
            try FileSystemSupport.synchronizeDirectory(parent)
            try FileSystemSupport.exchangeDirectories(root, retired)
        } catch {
            // Exchange either succeeded atomically or did not run; on failure the
            // live root is unchanged. Only the unpublished candidate is disposable.
            try? fm.removeItem(at: retired)
            throw error
        }
        // No throwing return after the exchange: the new root is already installed.
        // If flushing fails, keep the old encrypted library at a durable sibling.
        let durable = (try? FileSystemSupport.synchronizeDirectory(parent)) != nil
        let ids = Set([replacement.original, replacement.previousSpare, replacement.restored, replacement.restoredSpare].compactMap { $0 })
        for id in ids {
            keys.deleteBiometricKey(for: id)
            try? keys.saveAttempts(UnlockAttempts(), for: id)
            if durable, let transferRoot { try? fm.removeItem(at: transferRoot.appendingPathComponent(id.uuidString.lowercased())) }
        }
        uptimeLock = nil; repair = nil
        if durable {
            do { try fm.removeItem(at: retired); return nil } catch { return retired }
        }
        return retired
    }

    /// Restores a backed-up Index folder into a fresh installation with its passcode, then
    /// opens it. Every chunk is authenticated before anything is published; files whose
    /// data is missing or damaged are reported and everything else is restored. Existing
    /// data is never replaced.
    @discardableResult
    public func restore(from chosen: URL, passcode: String, progress: @Sendable (Int64, Int64) -> Void = { _, _ in }) throws -> RestoreReport {
        try restoreCopy(from: chosen, passcode: passcode, strict: false, progress: progress)
    }

    private static let sideDocumentNames = ["playlists.dat", "groups.dat", "resume.dat", "order.dat", "downloads.dat", annotationFile] + VaultBrowserPart.allCases.map(\.filename)

    private static func validatedSideDocument(_ name: String, at url: URL, master: SymmetricKey) throws -> Data {
        let domain: Data, limit: Int
        switch name {
        case "playlists.dat": domain = Data("FileManager/playlists/v1".utf8); limit = 32 * 1_048_576
        case "groups.dat": domain = pictureGroupsDomain; limit = PictureGroups.storageLimit + 28
        case annotationFile: domain = annotationDomain; limit = annotationLimit + 28
        case "resume.dat": domain = Data("FileManager/resume/v2".utf8); limit = ResumeBook.maximumEncodedBytes + 28
        case "order.dat": domain = Data("FileManager/order/v1".utf8); limit = orderLimit + 28
        case "downloads.dat": domain = Data("FileManager/downloads/v1".utf8); limit = 1_048_576
        default:
            guard let part = VaultBrowserPart.allCases.first(where: { $0.filename == name }) else { throw FMError.invalidData }
            domain = part.domain; limit = browserLimit + 28
        }
        let sealed = try BoundedIO.read(url, limit: limit)
        let plain = try KeyDerivation.open(sealed, key: master, aad: domain)
        switch name {
        case "playlists.dat":
            try FileAlbum.validate(JSONDecoder().decode([FileAlbum].self, from: plain), privateMode: true)
        case "groups.dat": _ = try decodePictureGroups(plain)
        case annotationFile:
            let values = try JSONDecoder().decode([UUID: ItemAnnotation].self, from: plain)
            guard values.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }
            for annotation in values.values { try annotation.validate(privateMode: true) }
        case "resume.dat": _ = try ResumeBook.decode(plain)
        case "order.dat":
            let values = try JSONDecoder().decode(FolderOrdering.Map.self, from: plain)
            guard values.count <= FolderOrdering.folderLimit else { throw FMError.tooLarge }
            _ = try FolderOrdering.replacing(values, in: [:])
        default: break // Browser/download codecs live in the app; bytes are authenticated.
        }
        return sealed
    }

    private func restoreCopy(from chosen: URL, passcode: String, strict: Bool, progress: @Sendable (Int64, Int64) -> Void) throws -> RestoreReport {
        guard !exists else { throw FMError.unsupported("Restore is available before a private library is created. Existing libraries are never replaced.") }
        try requireVacantRoot()
        guard let digits = Passcode.normalize(passcode) else { throw FMError.unsupported("Enter the backup's 4 to 16 digit passcode.") }
        let source = try Self.indexFolder(in: chosen)
        // A wrong passcode fails before creating or copying any data.
        let catalog = try VaultCatalog.read(source)
        guard let master = catalog.open(digits) else { throw FMError.wrongPasscode }
        // A replacement must validate both inventories before spending hours copying
        // a large main library only to discover that the second library is missing.
        var checkedMain: VaultLedger.Loaded?
        var checkedSpare: VaultLedger.Loaded?
        var combinedTotal: Int64 = 0
        func preflight(_ directory: URL, _ key: SymmetricKey) throws -> VaultLedger.Loaded {
            let loaded = try VaultLedger.load(from: directory, master: key, readOnly: true)
            guard !loaded.rebuilt, !loaded.damaged, !loaded.repaired,
                  try FileSystemSupport.Stamp.existing(directory.appendingPathComponent(VaultLedger.repairMarker)) == nil else {
                throw FMError.unsupported("The backup needs recovery. Your current library was kept.")
            }
            _ = try Inventory(loaded.items, strictNames: false)
            // A cheap extent check finds missing/truncated blobs before copying.
            // Authentication remains in the single streaming copy.
            for (index, item) in loaded.items.enumerated() where !item.folder {
                if index & 4095 == 0 { try Task.checkCancellation() }
                let bytes = UInt64(item.size)
                let expected = 64 + bytes + 28 * ((bytes + UInt64(CryptoReader.chunkSize) - 1) / UInt64(CryptoReader.chunkSize))
                guard try FileSystemSupport.Stamp(Self.blob(item.storageID, in: directory)).length == expected else { throw FMError.invalidData }
            }
            let referenced = Set(loaded.items.lazy.filter { !$0.folder }.map(\.storageID))
            for name in try fm.contentsOfDirectory(atPath: directory.path) {
                if name.hasSuffix(".deleted") || (name.hasSuffix(".dat") && UUID(uuidString: String(name.dropLast(4))).map({ !referenced.contains($0) }) == true) {
                    throw FMError.unsupported("The backup contains unlisted files. Recover them before replacing the library.")
                }
            }
            return loaded
        }
        if strict {
            checkedMain = try preflight(source, master)
            if catalog.spare != nil {
                guard let reference = try catalog.openSpare(using: master),
                      let spareCatalog = try? VaultCatalog.read(reference.directory(in: source)), spareCatalog.vaultID == reference.vault else {
                    throw FMError.unsupported("The second library is missing or damaged. Your current library was kept.")
                }
                checkedSpare = try preflight(reference.directory(in: source), reference.master)
            }
            let ledgers = [checkedMain, checkedSpare].compactMap { $0 }
            var required: UInt64 = 16 * 1_048_576
            for loaded in ledgers {
                required += loaded.ledger.snapshotBytes + loaded.ledger.journalBytes
                for item in loaded.items where !item.folder {
                    let bytes = UInt64(item.size)
                    combinedTotal += item.size
                    required += 64 + bytes + 28 * ((bytes + UInt64(CryptoReader.chunkSize) - 1) / UInt64(CryptoReader.chunkSize))
                }
            }
            #if canImport(Darwin)
            if let available = try? root.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               available >= 0, UInt64(available) < required {
                throw FMError.unsupported("Not enough free space to verify a replacement while keeping the current library safe.")
            }
            #endif
        }
        let staged = try stageForNewLibrary()
        defer { try? fm.removeItem(at: staged) }
        var report = RestoreReport(files: 0, bytes: 0, missing: [], incomplete: false)
        var hints: [UUID: LibraryItem] = [:]
        var lastUpdate: TimeInterval = 0, completedLibraries: Int64 = 0
        /// Copies one library into the staged restore.
        func copyLibrary(from directory: URL, to target: URL, master: SymmetricKey, counted: Bool, prechecked: VaultLedger.Loaded?) throws {
            let loaded = try prechecked ?? VaultLedger.load(from: directory, master: master, readOnly: true)
            var items = loaded.items
            if prechecked == nil {
                do { _ = try Inventory(items, strictNames: false) }
                catch is FMError { items = [] }
            } else { try loaded.ledger.checkFiles() }
            let damagedList = loaded.rebuilt || loaded.damaged || loaded.repaired || items.count != loaded.items.count
            if strict { guard !damagedList else { throw FMError.unsupported("The backup inventory is incomplete. Your current library was kept.") } }
            if counted { report.incomplete = report.incomplete || damagedList; hints = loaded.hints }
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
                let name = item.storageID.uuidString.lowercased() + ".dat"
                do {
                    let canonical = directory.appendingPathComponent(name)
                    let aside = directory.appendingPathComponent(item.storageID.uuidString.lowercased() + ".deleted")
                    // A crash may have set an encrypted original aside before
                    // committing its deletion. A fresh recovery prefers the
                    // authenticated referenced blob, including its set-aside name.
                    var input = canonical
                    if !strict, try FileSystemSupport.Stamp.existing(canonical) == nil, try FileSystemSupport.Stamp.existing(aside) != nil { input = aside }
                    try CryptoReader.verifiedCopy(from: input, to: target.appendingPathComponent(name), master: master, id: item.storageID, expectedSize: UInt64(item.size)) { bytes in
                        update(done + min(bytes, item.size))
                    }
                    if counted { report.files += 1 }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if strict || !Self.isDamagedSource(error) { throw error }
                    lost.insert(item.id)
                    if counted { report.missing.append(item.name) }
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
                let names = try fm.contentsOfDirectory(atPath: directory.path)
                for name in names {
                    try Task.checkCancellation()
                    let suffixLength: Int
                    if name.hasSuffix(".dat") { suffixLength = 4 }
                    else if damagedList && name.hasSuffix(".deleted") { suffixLength = 8 }
                    else { continue }
                    guard let id = UUID(uuidString: String(name.dropLast(suffixLength))), !referenced.contains(id) else { continue }
                    let input = directory.appendingPathComponent(name), output = Self.blob(id, in: target)
                    do {
                        try CryptoReader.verifiedCopy(from: input, to: output, master: master, id: id)
                        referenced.insert(id); needsRescue = true
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        // A bad or foreign blob is not salvageable. Disk-full,
                        // protection and other transport errors must not be
                        // mistaken for an invalid blob and silently skipped.
                        guard Self.isDamagedSource(error) || (error as? FMError) == .invalidPath else { throw error }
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
            // those same bytes. A fresh salvage may omit a corrupt sidecar
            // with an explicit warning; a replacement rejects it entirely.
            // Neither path writes an unverified copy or reencrypts unchanged data.
            for name in Self.sideDocumentNames {
                let original = directory.appendingPathComponent(name)
                let ciphertext: Data
                do {
                    guard let stamp = try FileSystemSupport.Stamp.existing(original) else { continue }
                    ciphertext = try Self.validatedSideDocument(name, at: original, master: master)
                    guard try FileSystemSupport.Stamp(original) == stamp else { throw FMError.conflict }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let formatError = (error as? FMError).map { $0 == .invalidData || $0 == .invalidPath || $0 == .tooLarge } ?? false
                    // A conflict, disappearance or other I/O failure means the
                    // backup cannot be read consistently. Abort rather than
                    // convert a transient race into permanent omission.
                    if strict || !(formatError || error is DecodingError || error is CryptoKitError) { throw error }
                    report.incomplete = true
                    if counted { report.missing.append("Metadata: " + name) }
                    continue
                }
                let output = target.appendingPathComponent(name)
                try ciphertext.write(to: output, options: [.withoutOverwriting, .completeFileProtection])
                let handle = try FileHandle(forUpdating: output)
                defer { try? handle.close() }
                try handle.synchronize()
            }
            try FileSystemSupport.synchronizeDirectory(target)
        }
        try copyLibrary(from: source, to: staged, master: master, counted: true, prechecked: checkedMain)
        var restoredCatalog = catalog
        restoredCatalog.spareFolder = nil
        // The second library comes along when it is readable; otherwise a new empty one.
        var spareRestored = false
        if let reference = try? catalog.openSpare(using: master), let spareCatalog = try? VaultCatalog.read(reference.directory(in: source)), spareCatalog.vaultID == reference.vault {
            let target = reference.directory(in: staged)
            try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            let copied: Bool
            do {
                try copyLibrary(from: reference.directory(in: source), to: target, master: reference.master, counted: false, prechecked: checkedSpare)
                copied = true
            } catch FMError.unsupported(let message) { throw FMError.unsupported(message) }
            catch { if strict || !Self.isDamagedSource(error) { throw error }; copied = false }
            if copied {
                try spareCatalog.write(to: target, replacing: false)
                restoredCatalog.spareFolder = reference.folder
                spareRestored = true
            } else { try? fm.removeItem(at: target) }
        }
        if !spareRestored {
            if strict && catalog.spare != nil { throw FMError.unsupported("The second library is missing or damaged. Your current library was kept.") }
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

    // MARK: Inventory

    /// Validates, records durably, then applies a change. Nothing changes in memory when
    /// the journal write fails.
    func commit(_ change: InventoryChange) throws {
        guard !change.isEmpty else { return }
        let s = try current()
        try s.inventory.check(change)
        if change.upserts.contains(where: { !$0.folder && s.inventory[$0.id]?.storageID != $0.storageID })
            || change.removals.contains(where: { s.inventory[$0]?.folder == false }) {
            try FileSystemSupport.synchronizeDirectory(s.directory)
        }
        do { try s.ledger.append(change) }
        catch {
            if s.ledger.uncertainAppend { s.needsRecovery = true }
            throw error
        }
        s.inventory.apply(change)
        // A change only appends its record. The snapshot is rewritten when the library
        // locks (in the background), so no change waits for it.
        if s.ledger.mustCompact { try? s.ledger.compact(s.inventory.items.values, count: s.inventory.count) }
    }
    /// Distinct items that are not inside another listed item, in their order: what a move,
    /// copy or deletion of `ids` acts on.
    public func topLevel(_ ids: [UUID]) throws -> [UUID] { topLevel(ids, in: try inventory) }
    func topLevel(_ ids: [UUID], in inventory: Inventory) -> [UUID] {
        var seen = Set<UUID>()
        let unique = ids.filter { seen.insert($0).inserted }
        return unique.filter { id in
            var cursor = inventory[id]?.parent, depth = 0
            while let current = cursor, depth <= Inventory.maximumDepth {
                if seen.contains(current) { return false }
                depth += 1; cursor = inventory[current]?.parent
            }
            return true
        }
    }
    private func uniqueName(_ name: String, folder: Bool, parent: UUID?) throws -> String {
        let index = try inventory
        return try FileNaming.unique(name, folder: folder) { index.owner(ofName: FileNaming.key($0), in: parent) != nil }
    }
    private func check(name: String, parent: UUID?, excluding: UUID? = nil) throws {
        let inventory = try inventory
        try PathPolicy.filename(name)
        guard inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        if let owner = inventory.owner(ofName: FileNaming.key(name), in: parent), owner != excluding { throw FMError.conflict }
    }
    private func blob(_ id: UUID, in directory: URL) -> URL { Self.blob(id, in: directory) }
    static func blob(_ id: UUID, in directory: URL) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".dat") }

    private func requireVacantRoot() throws {
        guard fm.fileExists(atPath: root.path) else { return }
        let flags = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true, try fm.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw FMError.unsupported("Existing library data will not be replaced. Keep an external backup and restore in a fresh data container.")
        }
    }
    private func stageForNewLibrary() throws -> URL {
        try requireVacantRoot()
        let parent = root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let flags = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
        let staged = try StagingArea.freshURL()
        try fm.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        return staged
    }
    /// Publishes a complete staged library. A partial setup never appears as a library.
    private func publish(_ staged: URL) throws {
        try requireVacantRoot()
        // Removing only an empty directory cannot delete data that appeared after the check.
        if fm.fileExists(atPath: root.path) { try FileSystemSupport.removeEmptyDirectory(root) }
        try fm.moveItem(at: staged, to: root)
        try FileSystemSupport.synchronizeDirectory(root.deletingLastPathComponent())
    }
}
