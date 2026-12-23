import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Something holding a key of the open library for a download; revoked when it locks.
public protocol TransferCredential: AnyObject, Sendable {
    func revoke()
}
extension CryptoBlobWriter: TransferCredential {}
extension SealedSpool: TransferCredential {}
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
        let s = try current(session: token)
        var raw = id.uuid
        let salt = withUnsafeBytes(of: &raw) { Data($0) }
        return CryptoBlobKeys(id: id, payload: CryptoReader.derive(s.master, salt: salt), header: CryptoReader.derive(s.master, salt: salt, purpose: "header"))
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
        transferCredentials.removeAll { $0.value == nil }
        transferCredentials.append(WeakTransferCredential(spool))
        return spool
    }

    /// Saves a download's state (sealed; memory and the encrypted folder only).
    public func saveTransferState(_ id: UUID, _ data: Data, session token: UUID? = nil) throws {
        let s = try current(session: token)
        try writeMetadata(data, filename: Self.incomingFile(id, "state"),
                          domain: Data("FileManager/transfer/v1".utf8) + KeyDerivation.uuidBytes(id),
                          limit: 32 * 1_048_576, in: s, directory: try incoming(s),
                          protection: .completeFileProtectionUntilFirstUserAuthentication)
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
        return try? readMetadata(Self.incomingFile(id, "state"),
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
        let unique = try FileNaming.unique(name, folder: true) { s.inventory.owner(ofName: FileNaming.key($0), in: parent) != nil }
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
            try fm.removeItem(at: folder.appendingPathComponent(name))
        }
        try FileSystemSupport.synchronizeDirectory(folder)
        if names.contains(state) { try fm.removeItem(at: folder.appendingPathComponent(state)) }
        try FileSystemSupport.synchronizeDirectory(folder)
        s.metadataRevisions[state] = nil
    }

    /// The folder `names` under `parent`, made where missing (for "Downloads/Videos").
    public func folder(_ names: [String], under parent: UUID?, session token: UUID? = nil) throws -> UUID? {
        _ = try current(session: token)
        var location = parent
        for name in names {
            try PathPolicy.filename(name)
            let inventory = try current().inventory
            if let existing = inventory.owner(ofName: FileNaming.key(name), in: location), inventory[existing]?.folder == true { location = existing; continue }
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
        let master = s.master
        let stamp = try FileSystemSupport.Stamp(source)
        let size = try await BackgroundWork.run { () -> Int64 in
            let reader = try CryptoReader(url: source, master: master, expectedID: id)
            defer { reader.revoke() }
            var offset: UInt64 = 0
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { throw FMError.invalidData }
                offset += UInt64(piece.count)
            }
            guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
            return Int64(reader.size)
        }
        guard session === s else { throw FMError.locked }
        if let existing = try committedTransfer(id, in: s) { return existing }
        guard try FileSystemSupport.Stamp(source) == stamp else { throw FMError.conflict }
        guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The download folder was deleted. Choose another folder and try again.") }
        try PathPolicy.filename(name)
        var item = LibraryItem(id: id, parent: parent, name: name, size: size)
        guard s.inventory[id] == nil else { throw FMError.conflict }
        let target = Self.blob(id, in: s.directory)
        guard !FileManager.default.fileExists(atPath: target.path) else { throw FMError.conflict }
        item.name = try FileNaming.unique(name, folder: false) { s.inventory.owner(ofName: FileNaming.key($0), in: parent) != nil }
        try beginBlobChanges(s)
        try FileManager.default.moveItem(at: source, to: target)
        do { try commit(InventoryChange(upserts: [item])) }
        catch {
            if !s.ledger.uncertainAppend { do { try FileManager.default.moveItem(at: target, to: source) } catch { s.needsRecovery = true } }
            throw error
        }
        return item
    }

    /// Encrypts `length` bytes read in order from `source` into a new library file.
    public func importStream(length: Int64, name: String, parent: UUID?, source: MediaByteSource, itemID: UUID? = nil, session token: UUID? = nil) async throws -> LibraryItem {
        let s = try current(session: token)
        if let id = itemID, let existing = try committedTransfer(id, in: s) {
            guard existing.size == length else { throw FMError.conflict }
            return existing
        }
        guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The download folder was deleted. Choose another folder and try again.") }
        try PathPolicy.filename(name)
        var item = LibraryItem(id: itemID ?? UUID(), parent: parent, name: name, size: length)
        guard s.inventory[item.id] == nil else { throw FMError.conflict }
        let target = Self.blob(item.storageID, in: s.directory), master = s.master, id = item.storageID
        guard length >= 0, length <= 1 << 40 else { throw FMError.tooLarge }
        let stage = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: stage) }
        let reader = SendableSource(source)
        try await BackgroundWork.run {
            try CryptoReader.write(length: UInt64(length), to: stage, master: master, id: id) { _, amount in
                let data = try reader.source.read(amount)
                guard data.count == amount else { throw FMError.invalidData }
                return data
            }
        }
        guard session === s, s.inventory.isLiveFolder(parent) else { throw FMError.locked }
        if let id = itemID, let existing = try committedTransfer(id, in: s) {
            guard existing.size == length else { throw FMError.conflict }
            return existing
        }
        guard s.inventory[item.id] == nil else { throw FMError.conflict }
        item.name = try FileNaming.unique(name, folder: false) { s.inventory.owner(ofName: FileNaming.key($0), in: parent) != nil }
        try beginBlobChanges(s)
        try FileManager.default.moveItem(at: stage, to: target)
        do { try commit(InventoryChange(upserts: [item])) }
        catch {
            if !s.ledger.uncertainAppend { do { try FileManager.default.removeItem(at: target) } catch { s.needsRecovery = true } }
            throw error
        }
        return item
    }

    /// Download preferences of this library (its default folder), sealed.
    public func downloadSettings() -> Data? {
        guard let s = session else { return nil }
        return try? readMetadata("downloads.dat", domain: Data("FileManager/downloads/v1".utf8), limit: 1_048_000, in: s)
    }
    public func saveDownloadSettings(_ data: Data, session token: UUID? = nil) throws {
        let s = try current(session: token)
        try writeMetadata(data, filename: "downloads.dat", domain: Data("FileManager/downloads/v1".utf8), limit: 1_048_000, in: s)
    }
}

private final class SendableSource: @unchecked Sendable {
    let source: MediaByteSource
    init(_ source: MediaByteSource) { self.source = source }
}
