import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Something outside the actor that holds a key of the open library; revoked when it locks.
public protocol TransferCredential: AnyObject, Sendable {
    func revoke()
}
extension CryptoBlobWriter: TransferCredential {}
extension SealedSpool: TransferCredential {}
extension CryptoReader: TransferCredential {}
final class WeakTransferCredential {
    weak var value: (any TransferCredential)?
    init(_ value: any TransferCredential) { self.value = value }
}

/// Private downloads (A10). Unfinished data stays encrypted in the open library's `Incoming`
/// folder: a direct file is written in place as a vault file (adopted with one record when
/// complete), a stream collects in sealed spools. Small sealed states let a download continue
/// after a lock or a relaunch. Nothing plain reaches the disk.
extension VaultStore {
    static let incomingName = "Incoming"

    func incoming(_ s: Session, create: Bool = true) throws -> URL {
        let folder = s.directory.appendingPathComponent(Self.incomingName, isDirectory: true)
        if create, !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            FileSystemSupport.excludeFromBackup(folder)
            try FileSystemSupport.synchronizeDirectory(s.directory)
        }
        let flags = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
        return folder
    }

    static func incomingFile(_ id: UUID, _ suffix: String) -> String { id.uuidString.lowercased() + "." + suffix }

    /// The identity bound into each record of a download's spool `track`.
    public static func spoolIdentity(_ id: UUID, track: Int) -> UUID {
        var identity = id.uuid
        withUnsafeMutableBytes(of: &identity) { $0[15] ^= UInt8(truncatingIfNeeded: track) }
        return UUID(uuid: identity)
    }

    /// Where a private download's encrypted data lives (`suffix`: "dat" for a file, "t0"… for spools).
    public func incomingLocation(_ id: UUID, suffix: String, session token: UUID? = nil) throws -> URL {
        guard suffix.count <= 8, suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw FMError.invalidPath }
        return try incoming(try current(session: token)).appendingPathComponent(Self.incomingFile(id, suffix))
    }

    /// The keys of the library file a private download becomes.
    public func blobKeys(_ id: UUID, session token: UUID? = nil) throws -> CryptoBlobKeys {
        CryptoBlobKeys(id: id, master: try current(session: token).master)
    }

    /// The key of a private download's spools (sealed spools of unknown-length files and streams).
    public func spoolKey(_ id: UUID, session token: UUID? = nil) throws -> SymmetricKey {
        KeyDerivation.hkdf(try current(session: token).master, salt: KeyDerivation.uuidBytes(id), info: "FileManager/transfer-spool/v1")
    }

    /// An encrypted spool for one track of a private stream download.
    public func sealedSpool(for id: UUID, track: Int, committedLength: Int64? = nil, session token: UUID? = nil) throws -> SealedSpool {
        let s = try current(session: token)
        guard (0..<256).contains(track) else { throw FMError.invalidPath }
        let url = try incoming(s).appendingPathComponent(Self.incomingFile(id, "t\(track)"))
        let spool = try SealedSpool(url: url, key: try spoolKey(id), identity: Self.spoolIdentity(id, track: track), committedLength: committedLength)
        register(spool)
        return spool
    }

    /// Saves a download's state (sealed; memory and the encrypted folder only).
    public func saveTransferState(_ id: UUID, _ data: Data, session token: UUID? = nil) throws {
        let s = try current(session: token)
        try writeOwned(data, filename: Self.incomingFile(id, "state"),
                       domain: Data("FileManager/transfer/v1".utf8) + KeyDerivation.uuidBytes(id),
                       limit: 32 * 1_048_576, in: s, directory: try incoming(s))
    }

    /// Enumerate identifiers only. A transfer plan can contain up to 32 MiB of
    /// JSON; decrypting every plan into one dictionary can exceed iPad RAM.
    /// The session token prevents an in-flight loader from crossing a lock.
    public func transferStateIndex() -> (ids: [UUID], session: UUID)? {
        guard let s = session else { return nil }
        guard let folder = try? incoming(s, create: false),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return ([], s.albumSession) }
        // A committed main file is not proof that requested subtitles or
        // additional tracks were published. Only the coordinator's explicit
        // completion can discard the state/spools; a restart will resume
        // finalization using the stable output IDs, even if media exists.
        let ids = names.compactMap { name -> UUID? in
            guard name.hasSuffix(".state"), let id = UUID(uuidString: String(name.dropLast(6))),
                  name == Self.incomingFile(id, "state") else { return nil }
            return id
        }
        return (ids, s.albumSession)
    }

    /// Authenticate just one state, and leave unreadable ciphertext untouched
    /// so temporary I/O errors cannot silently retire resumable downloads.
    public func transferState(_ id: UUID, session token: UUID) -> Data? {
        guard let s = session, s.albumSession == token, let folder = try? incoming(s, create: false) else { return nil }
        return try? readOwned(Self.incomingFile(id, "state"),
                              domain: Data("FileManager/transfer/v1".utf8) + KeyDerivation.uuidBytes(id),
                              limit: 32 * 1_048_576, in: s, directory: folder)
    }

    func committedTransfer(_ id: UUID, in s: Session) throws -> LibraryItem? {
        guard let item = s.inventory[id], !item.folder else { return nil }
        let reader = try CryptoReader(url: Self.blob(item.storageID, in: s.directory), master: s.master, expectedID: item.storageID)
        defer { reader.revoke() }
        guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
        return item
    }

    /// A stable output from an interrupted download. Existing user-edited
    /// files remain their own items and must not be recreated or overwritten.
    public func completedTransferItem(_ id: UUID, session token: UUID? = nil) throws -> LibraryItem? {
        try committedTransfer(id, in: current(session: token))
    }

    /// Deterministic, independent identities for outputs belonging to one
    /// download (main media retains the original transfer UUID). A retry
    /// cannot create a duplicate subtitle, track or container folder.
    public nonisolated static func transferOutputID(_ transfer: UUID, role: String, index: Int) -> UUID {
        let bytes = Checksum.sha256(KeyDerivation.uuidBytes(transfer) + Data(("FileManager/transfer-output/v1/" + role + "/" + String(index)).utf8))
        var b = Array(bytes.prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// A fallback stream folder belongs to this transfer, not any unrelated
    /// folder with the same display name.
    public func transferFolder(_ id: UUID, name: String, under parent: UUID?, session token: UUID? = nil) throws -> LibraryItem {
        let s = try current(session: token)
        if let old = s.inventory[id] {
            guard old.folder, s.inventory.isVisible(id) else { throw FMError.conflict }
            return old
        }
        try PathPolicy.filename(name)
        guard s.inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let unique = try uniqueName(name, folder: true, parent: parent)
        let made = LibraryItem(id: id, parent: parent, name: unique, folder: true)
        try commit(InventoryChange(upserts: [made]))
        return made
    }

    /// The caller has explicitly cancelled or verified every requested
    /// output. Remove the resumable state last, so a failed cleanup never
    /// hides leftover encrypted data or leaves it multiplying silently.
    public func discardTransfer(_ id: UUID, session token: UUID? = nil) throws {
        let s = try current(session: token), fm = FileManager.default
        let base = s.directory.appendingPathComponent(Self.incomingName, isDirectory: true)
        guard fm.fileExists(atPath: base.path) else { return }
        let folder = try incoming(s, create: false)
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        let prefix = id.uuidString.lowercased() + ".", state = Self.incomingFile(id, "state")
        for name in names where name.hasPrefix(prefix) && name != state {
            try FileSystemSupport.remove(folder.appendingPathComponent(name))
            s.metadataRevisions[name] = nil
        }
        try FileSystemSupport.synchronizeDirectory(folder)
        if names.contains(state) { try FileSystemSupport.remove(folder.appendingPathComponent(state)) }
        try FileSystemSupport.synchronizeDirectory(folder)
        s.metadataRevisions[state] = nil
    }

    /// The folder `names` under `parent`, made where missing (for "Downloads/Videos").
    public func folder(_ names: [String], under parent: UUID?, session token: UUID? = nil) throws -> UUID? {
        _ = try current(session: token)
        var location = parent
        for name in names {
            try PathPolicy.filename(name)
            let inventory = try current().inventory, parent = location
            // A file of that name is no obstacle: the folder is the next number, the same one each time.
            var folder: UUID?
            _ = try FileNaming.unique(name, folder: true) { candidate in
                guard let owner = inventory.owner(ofName: FileNaming.key(candidate), in: parent) else { return false }
                if inventory[owner]?.folder == true { folder = owner; return false }
                return true
            }
            if let folder { location = folder; continue }
            location = try createFolder(name: name, parent: location, uniquing: true).id
        }
        return location
    }

    /// Makes a finished private download a library item: every record is authenticated, then
    /// the file moves into place and one record is written. Nothing is copied.
    public func adoptBlob(_ id: UUID, name: String, parent: UUID?, session token: UUID? = nil) async throws -> LibraryItem {
        let s = try current(session: token)
        if let existing = try committedTransfer(id, in: s) { return existing }
        let source = try incoming(s).appendingPathComponent(Self.incomingFile(id, "dat"))
        // The bytes must stay the same, not the attribute time, which the system changes too.
        let stamp = try FileSystemSupport.Stamp(source), lease = lease(s)
        defer { retire(lease) }
        let size = try await BackgroundWork.run { () -> Int64 in
            try lease.read(source, id: id) { reader in
                try reader.authenticate()
                guard try FileSystemSupport.Stamp(source).sameContent(as: stamp) else { throw FMError.conflict }
                return Int64(reader.size)
            }
        }
        try requireOpen(s)
        if let existing = try committedTransfer(id, in: s) { return existing }
        guard try FileSystemSupport.Stamp(source).sameContent(as: stamp) else { throw FMError.conflict }
        return try record(LibraryItem(id: id, parent: parent, name: name, size: size), uniquing: true, data: source, in: s)
    }

    // MARK: Plan parts

    /// Immutable, job-owned journal objects. The private filename accepts only our
    /// two object kinds followed by a SHA-256 hex digest; no user paths or URLs.
    static func validDownloadPart(_ name: String) -> Bool {
        let bytes = name.utf8
        return bytes.count == 65 && (bytes.first == 109 || bytes.first == 112) &&
            bytes.dropFirst().allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func planDomain(_ id: UUID, _ part: String) -> Data {
        Data("FileManager/download-plan/v1/".utf8) + KeyDerivation.uuidBytes(id) + Data(part.utf8)
    }
    public func saveDownloadPart(_ id: UUID, part: String, data: Data, session token: UUID) throws {
        guard Self.validDownloadPart(part) else { throw FMError.invalidPath }
        let s = try current(session: token)
        try writeOwned(data, filename: Self.incomingFile(id, part), domain: Self.planDomain(id, part),
                       limit: 4 * 1_048_576, in: s, directory: try incoming(s))
    }
    public func readDownloadPart(_ id: UUID, part: String, session token: UUID) throws -> Data {
        guard Self.validDownloadPart(part) else { throw FMError.invalidPath }
        let s = try current(session: token)
        guard let data = try readOwned(Self.incomingFile(id, part), domain: Self.planDomain(id, part),
                                       limit: 4 * 1_048_576, in: s, directory: try incoming(s, create: false)) else { throw FMError.invalidData }
        return data
    }
    /// Called only after the small record durably points at its replacement manifest.
    public func pruneDownloadParts(_ id: UUID, keeping: Set<String>, session token: UUID) throws {
        let s = try current(session: token), folder = try incoming(s, create: false)
        let prefix = id.uuidString.lowercased() + "."
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        var changed = false
        for name in files where name.hasPrefix(prefix) {
            let part = String(name.dropFirst(prefix.count))
            guard Self.validDownloadPart(part), !keeping.contains(part) else { continue }
            try FileSystemSupport.remove(folder.appendingPathComponent(name))
            s.metadataRevisions[name] = nil; changed = true
        }
        if changed { try FileSystemSupport.synchronizeDirectory(folder) }
    }
}
