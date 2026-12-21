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

/// Private downloads (A10). Unfinished data stays encrypted in the open library's `Incoming`
/// folder: a direct file is written in place as a vault file (adopted with one record when
/// complete), a stream collects in sealed spools. Small sealed states let a download continue
/// after a lock or a relaunch. Nothing plain reaches the disk.
extension VaultStore {
    static let incomingName = "Incoming"

    private func incoming(_ s: Session, create: Bool = true) throws -> URL {
        let folder = s.directory.appendingPathComponent(Self.incomingName, isDirectory: true)
        if create, !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            FileSystemSupport.excludeFromBackup(folder)
        }
        let flags = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
        return folder
    }

    private static func incomingFile(_ id: UUID, _ suffix: String) -> String { id.uuidString.lowercased() + "." + suffix }

    /// The identity bound into each record of a download's spool `track`.
    public static func spoolIdentity(_ id: UUID, track: Int) -> UUID {
        var identity = id.uuid
        withUnsafeMutableBytes(of: &identity) { $0[15] ^= UInt8(truncatingIfNeeded: track) }
        return UUID(uuid: identity)
    }

    /// Where a private download's encrypted data lives (`suffix`: "dat" for a file, "t0"… for spools).
    public func incomingLocation(_ id: UUID, suffix: String) throws -> URL {
        guard suffix.count <= 8, suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw FMError.invalidPath }
        return try incoming(try current()).appendingPathComponent(Self.incomingFile(id, suffix))
    }

    /// The keys of the library file a private download becomes.
    public func blobKeys(_ id: UUID) throws -> CryptoBlobKeys {
        let s = try current()
        var raw = id.uuid
        let salt = withUnsafeBytes(of: &raw) { Data($0) }
        return CryptoBlobKeys(id: id, payload: CryptoReader.derive(s.master, salt: salt), header: CryptoReader.derive(s.master, salt: salt, purpose: "header"))
    }

    /// The key of a private download's spools (sealed spools of unknown-length files and streams).
    public func spoolKey(_ id: UUID) throws -> SymmetricKey {
        KeyDerivation.hkdf(try current().master, salt: KeyDerivation.uuidBytes(id), info: "FileManager/transfer-spool/v1")
    }

    /// An encrypted spool for one track of a private stream download.
    public func sealedSpool(for id: UUID, track: Int) throws -> SealedSpool {
        let s = try current()
        let url = try incoming(s).appendingPathComponent(Self.incomingFile(id, "t\(max(0, min(track, 99)))"))
        let spool = try SealedSpool(url: url, key: try spoolKey(id), identity: Self.spoolIdentity(id, track: track))
        transferCredentials.append(spool)
        return spool
    }

    /// Saves a download's state (sealed; memory and the encrypted folder only).
    public func saveTransferState(_ id: UUID, _ data: Data) throws {
        let s = try current()
        guard data.count <= 32 * 1_048_576 else { throw FMError.tooLarge }
        let sealed = try KeyDerivation.seal(data, key: s.master, aad: Data("FileManager/transfer/v1".utf8) + KeyDerivation.uuidBytes(id))
        try sealed.write(to: try incoming(s).appendingPathComponent(Self.incomingFile(id, "state")), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// States of the open library's unfinished downloads. A transient read error must not erase resumable data.
    public func transferStates() -> [UUID: Data] {
        guard let s = session, let folder = try? incoming(s, create: false), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var result: [UUID: Data] = [:]
        for name in names where name.hasSuffix(".state") {
            guard let id = UUID(uuidString: String(name.dropLast(6))), result.count < 2000 else { continue }
            let url = folder.appendingPathComponent(name)
            if let sealed = try? BoundedIO.read(url, limit: 32 * 1_048_576 + 28),
               let data = try? KeyDerivation.open(sealed, key: s.master, aad: Data("FileManager/transfer/v1".utf8) + KeyDerivation.uuidBytes(id)) {
                result[id] = data
            }
        }
        return result
    }

    /// Removes a download's encrypted data and state.
    public func discardTransfer(_ id: UUID) {
        guard let s = session, let folder = try? incoming(s, create: false), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let prefix = id.uuidString.lowercased() + "."
        for name in names where name.hasPrefix(prefix) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// The folder `names` under `parent`, made where missing (for "Downloads/Videos").
    public func folder(_ names: [String], under parent: UUID?) throws -> UUID? {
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
    public func adoptBlob(_ id: UUID, name: String, parent: UUID?) async throws -> LibraryItem {
        let s = try current()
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
    public func importStream(length: Int64, name: String, parent: UUID?, source: MediaByteSource) async throws -> LibraryItem {
        let s = try current()
        guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The download folder was deleted. Choose another folder and try again.") }
        try PathPolicy.filename(name)
        var item = LibraryItem(parent: parent, name: name, size: length)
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
        let url = s.directory.appendingPathComponent("downloads.dat")
        guard let sealed = try? BoundedIO.read(url, limit: 1_048_576) else { return nil }
        return try? KeyDerivation.open(sealed, key: s.master, aad: Data("FileManager/downloads/v1".utf8))
    }
    public func saveDownloadSettings(_ data: Data) throws {
        let s = try current()
        guard data.count <= 1_048_000 else { throw FMError.tooLarge }
        try KeyDerivation.seal(data, key: s.master, aad: Data("FileManager/downloads/v1".utf8))
            .write(to: s.directory.appendingPathComponent("downloads.dat"), options: [.atomic, .completeFileProtection])
    }
}

private final class SendableSource: @unchecked Sendable {
    let source: MediaByteSource
    init(_ source: MediaByteSource) { self.source = source }
}
