import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// `catalog.dat` of vault format v2: how the random master key is wrapped.
///
/// ```text
/// master key (random 256-bit)
/// └─ passcode slot: AES-GCM key = HKDF-SHA256(PBKDF2-SHA256(digits, salt, iterations),
///                   salt: vault ID, info "FileManager/passcode/v2");
///                   AAD "FileManager/master/passcode/v2" ‖ vault ID
/// ```
/// The passcode alone opens the library anywhere. A main library also holds `spare`: the
/// second library's master key and folder, sealed with its own master key (AAD
/// "FileManager/spare/v2" ‖ vault ID).
///
/// The catalog is written twice, to `catalog.dat` and a hidden `.catalog-copy.dat`, and
/// read from whichever copy is intact.
struct VaultCatalog: Codable, Equatable {
    static let fileName = "catalog.dat"
    static let copyName = ".catalog-copy.dat"
    static let formatName = "File Manager private library"
    static let iterations = 600_000
    struct Slot: Codable, Equatable {
        var salt: Data
        var iterations: Int
        var wrappedKey: Data
    }
    var format = VaultCatalog.formatName
    var version = 2
    var vaultID: UUID
    var created: Date
    var passcode: Slot?
    var spare: Data?
    // Lookup hint only. The actual folder and key remain bound by the sealed spare.
    var spareFolder: UUID?

    init(vaultID: UUID = UUID()) { self.vaultID = vaultID; created = Date() }

    static func exists(in directory: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appendingPathComponent(fileName).path) || fm.fileExists(atPath: directory.appendingPathComponent(copyName).path)
    }
    /// The intact copy of the catalog. Damage to one copy is repaired from the other the
    /// next time the catalog is written.
    static func read(_ directory: URL) throws -> VaultCatalog {
        try FileSystemSupport.requireDirectory(directory)
        var failure: Error = FMError.invalidData
        for name in [fileName, copyName] {
            do { return try readFile(directory.appendingPathComponent(name)) } catch { if name == fileName { failure = error } }
        }
        throw failure
    }
    private static func readFile(_ url: URL) throws -> VaultCatalog {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let catalog: VaultCatalog
        do { catalog = try JSONDecoder().decode(VaultCatalog.self, from: BoundedIO.read(url, limit: 16_384)) }
        catch let error as FMError { throw error }
        catch { throw FMError.unsupported("This folder does not contain a library this version can open.") }
        try catalog.validate()
        return catalog
    }
    func validate() throws {
        guard format == Self.formatName, version == 2, created.timeIntervalSinceReferenceDate.isFinite else { throw FMError.unsupported("This folder does not contain a library this version can open.") }
        if let passcode {
            guard passcode.salt.count == 16, passcode.wrappedKey.count == 60, (100_000...10_000_000).contains(passcode.iterations) else { throw FMError.invalidData }
        }
        if let spare { guard spare.count == 12 + 64 + 16 else { throw FMError.invalidData } }
    }
    /// Both copies, each through a complete staged file and an atomic swap.
    func write(to directory: URL, replacing: Bool) throws {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        try FileSystemSupport.requireDirectory(directory)
        // Publish the fallback first. If the primary fails, callers still have the
        // old primary. Never report success with an obsolete fallback passcode.
        let copy = directory.appendingPathComponent(Self.copyName)
        let primary = directory.appendingPathComponent(Self.fileName)
        if replacing, !FileManager.default.fileExists(atPath: primary.path) {
            // The fallback could be the only surviving wrap of the master key.
            try FileSystemSupport.publish(data, to: primary, replacing: false)
            try FileSystemSupport.synchronizeDirectory(directory)
            try FileSystemSupport.publish(data, to: copy, replacing: true)
        } else {
            try FileSystemSupport.publish(data, to: copy, replacing: replacing)
            try FileSystemSupport.synchronizeDirectory(directory)
            try FileSystemSupport.publish(data, to: primary, replacing: replacing)
        }
        // A successful passcode or recovery-key change must survive power
        // loss, not merely appear as a rename in the running process.
        try FileSystemSupport.synchronizeDirectory(directory)
    }

    // MARK: Keys

    var idBytes: Data { KeyDerivation.uuidBytes(vaultID) }
    func passcodeKey(_ digits: String, slot: Slot) throws -> SymmetricKey {
        let stretched = try KeyDerivation.pbkdf2(Array(digits.utf8), salt: slot.salt, rounds: slot.iterations)
        return KeyDerivation.hkdf(stretched, salt: idBytes, info: "FileManager/passcode/v2")
    }
    var passcodeAAD: Data { Data("FileManager/master/passcode/v2".utf8) + idBytes }
    var spareAAD: Data { Data("FileManager/spare/v2".utf8) + idBytes }

    /// Replaces the passcode slot. Returns the wrap key, which Face ID may keep.
    @discardableResult
    mutating func setPasscode(_ digits: String, master: SymmetricKey) throws -> SymmetricKey {
        let slot = Slot(salt: KeyDerivation.randomData(16), iterations: Self.iterations, wrappedKey: Data())
        let key = try passcodeKey(digits, slot: slot)
        passcode = Slot(salt: slot.salt, iterations: slot.iterations, wrappedKey: try KeyDerivation.seal(KeyDerivation.bytes(master), key: key, aad: passcodeAAD))
        return key
    }
    /// The master key, or nil when `key` does not open the passcode slot.
    func openPasscode(with key: SymmetricKey) -> SymmetricKey? {
        guard let slot = passcode, let raw = try? KeyDerivation.open(slot.wrappedKey, key: key, aad: passcodeAAD), raw.count == 32 else { return nil }
        return SymmetricKey(data: raw)
    }
    /// The master key when `digits` is this library's passcode.
    func open(_ digits: String) -> SymmetricKey? {
        guard let slot = passcode, let key = try? passcodeKey(digits, slot: slot) else { return nil }
        return openPasscode(with: key)
    }
    mutating func setSpare(master spareMaster: SymmetricKey, folder: UUID, vault: UUID, using master: SymmetricKey) throws {
        spareFolder = folder
        spare = try KeyDerivation.seal(KeyDerivation.bytes(spareMaster) + KeyDerivation.uuidBytes(folder) + KeyDerivation.uuidBytes(vault), key: master, aad: spareAAD)
    }
    func openSpare(using master: SymmetricKey) throws -> SpareLibrary? {
        guard let spare else { return nil }
        let raw = try KeyDerivation.open(spare, key: master, aad: spareAAD)
        guard raw.count == 64 else { throw FMError.invalidData }
        func uuid(_ bytes: Data) -> UUID {
            var value: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes) }
            return UUID(uuid: value)
        }
        return SpareLibrary(master: SymmetricKey(data: raw.prefix(32)), folder: uuid(raw.subdata(in: 32..<48)), vault: uuid(raw.subdata(in: 48..<64)))
    }
}

/// The second library that a second passcode opens. It always exists, so its folder
/// reveals nothing about whether a second passcode is set.
struct SpareLibrary {
    let master: SymmetricKey
    let folder: UUID
    let vault: UUID
    func directory(in root: URL) -> URL { root.appendingPathComponent(folder.uuidString.lowercased(), isDirectory: true) }
}
