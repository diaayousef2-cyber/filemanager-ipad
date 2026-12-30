import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The private browser's reading list: the list is one of the library's sealed documents, and every page a folder of
/// sealed files in "reading". The second library has its own, like everything else.
extension VaultStore {
    static let readingName = "reading"

    /// Every file is sealed for its page and its place in it, so none can be taken for another.
    static func readingFolders(in directory: URL, key: @escaping @Sendable () throws -> SymmetricKey) -> ReadingFolders {
        @Sendable func aad(_ id: UUID, _ name: String) -> Data { Data(("FileManager/reading/v1/" + id.uuidString.lowercased() + "/" + name).utf8) }
        return ReadingFolders(root: directory.appendingPathComponent(readingName, isDirectory: true),
                              seal: { try KeyDerivation.seal($0, key: key(), aad: aad($1, $2)) }, open: { try KeyDerivation.open($0, key: key(), aad: aad($1, $2)) })
    }
    private func readingFolders(_ s: Session) -> ReadingFolders { let master = s.master; return Self.readingFolders(in: s.directory) { master } }

    public func readingList(session token: UUID) throws -> (data: Data?, damaged: Bool) {
        let s = try current(session: token)
        do { return (try read(.reading, in: s), false) }
        catch let error where KeyDerivation.isDamage(error) { return (nil, true) }
    }
    public func saveReadingList(_ data: Data, session token: UUID) throws { try write(data, to: .reading, in: try current(session: token)) }

    /// Sealing and writing happen outside the actor; a lock takes the key back and nothing appears after it.
    public func publishReading(_ packet: ReadingPacket, session token: UUID) async throws {
        let s = try current(session: token), lease = self.lease(s)
        defer { retire(lease) }
        let folders = Self.readingFolders(in: s.directory) { try lease.master() }
        try await BackgroundWork.run(priority: .utility) { try folders.publish(packet) }
        try requireOpen(s)
    }
    public func readingFile(_ id: UUID, _ name: String, session token: UUID) throws -> Data { try readingFolders(current(session: token)).file(id, name) }
    public func removeReading(_ ids: Set<UUID>, session token: UUID) throws { try readingFolders(current(session: token)).remove(ids) }
    public func readingPages(session token: UUID) throws -> Set<UUID> { try readingFolders(current(session: token)).pages() }
    /// Once for each unlock, before anything is saved: another window may be saving a page when it reads the list.
    public func cleanReading(session token: UUID) throws {
        let s = try current(session: token)
        if !s.readingCleaned { s.readingCleaned = true; readingFolders(s).clean() }
    }

    /// The authenticated entry is also the inventory for this page. Authenticating only the
    /// files that happen to be present misses a removed body, thumbnail, or numbered picture.
    static func requiredReadingMembers(_ bytes: Data, id: UUID) throws -> Set<String> {
        guard let entry = try? JSONDecoder().decode(ReadingEntry.self, from: bytes), entry.id == id,
              entry.pictures.count <= ReadingPacket.pictureLimit else { throw FMError.invalidData }
        var names: Set<String> = [ReadingPacket.entryFile, ReadingPacket.bodyFile, ReadingPacket.textFile]
        if entry.pictured { names.insert(ReadingPacket.thumbnailFile) }
        for number in entry.pictures.indices { names.insert(ReadingPacket.pictureFile(number)) }
        return names
    }

    /// Copies the saved pages of one library, still sealed, for a backup or from one. Every file is checked; a page
    /// with a damaged one is left out and counted. Pages deleted meanwhile are simply not in the copy.
    /// `skipping`: pages that need no copy.
    static func copyReading(from directory: URL, to target: URL, key: @escaping @Sendable () throws -> SymmetricKey,
                            skipping: (UUID, Set<String>, Data) throws -> Bool = { _, _, _ in false }) throws -> Int {
        let source = readingFolders(in: directory, key: key), output = readingFolders(in: target, key: key), files = FileManager.default
        var damaged = 0
        for id in try source.pages().sorted(by: { $0.uuidString < $1.uuidString }) {
            let folder = source.folder(id), copy = output.folder(id)
            do {
                try Task.checkCancellation()
                let names = Set(try files.contentsOfDirectory(atPath: folder.path).filter(ReadingPacket.allowed))
                let entryName = ReadingPacket.entryFile, entryURL = folder.appendingPathComponent(entryName)
                guard names.contains(entryName) else { throw FMError.invalidData }
                let initial = try FileSystemSupport.Stamp(entryURL)
                let entry = try BoundedIO.read(entryURL, limit: ReadingPacket.fileLimit + 28)
                guard try requiredReadingMembers(source.open(entry, id, entryName), id: id).isSubset(of: names) else { throw FMError.invalidData }
                if try skipping(id, names, entry) {
                    guard try FileSystemSupport.Stamp(entryURL) == initial else { throw FMError.conflict }
                    continue
                }
                try files.createDirectory(at: copy, withIntermediateDirectories: true)
                for name in names {
                    try Task.checkCancellation()
                    let sealed: Data
                    if name == entryName { sealed = entry }
                    else {
                        sealed = try BoundedIO.read(folder.appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28)
                        _ = try source.open(sealed, id, name)
                    }
                    let url = copy.appendingPathComponent(name)
                    try sealed.write(to: url, options: .withoutOverwriting)
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try FileSystemSupport.synchronizeData(handle, at: url)
                }
                // Saving the page again exchanges its whole directory. Never publish a
                // body and pictures copied from two different editions of the same page.
                guard try FileSystemSupport.Stamp(entryURL) == initial else { throw FMError.conflict }
                try FileSystemSupport.synchronizeDirectory(copy)
            } catch let error where KeyDerivation.isDamage(error) || (FileSystemSupport.isMissing(error) && !files.fileExists(atPath: folder.path)) {
                do { try FileSystemSupport.remove(copy) } catch let removal where FileSystemSupport.isMissing(removal) {}
                if files.fileExists(atPath: folder.path) { damaged += 1 }
            }
        }
        if files.fileExists(atPath: output.root.path) { try FileSystemSupport.synchronizeDirectory(output.root) }
        return damaged
    }
}

/// The reading list of one unlocked library, for as long as it stays open.
public struct VaultReadingStore: ReadingStore {
    private let vault: VaultStore, session: UUID
    public init(vault: VaultStore, session: UUID) { self.vault = vault; self.session = session }

    public func list() async throws -> (data: Data?, damaged: Bool) {
        try await vault.cleanReading(session: session)
        return try await vault.readingList(session: session)
    }
    public func saveList(_ data: Data) async throws { try await vault.saveReadingList(data, session: session) }
    /// The library sets a damaged document aside by itself when the next one is written.
    public func setListAside() async throws {}
    public func publish(_ packet: ReadingPacket) async throws { try await vault.publishReading(packet, session: session) }
    public func file(_ id: UUID, _ name: String) async throws -> Data { try await vault.readingFile(id, name, session: session) }
    public func remove(_ ids: Set<UUID>) async throws { try await vault.removeReading(ids, session: session) }
    public func pages() async throws -> Set<UUID> { try await vault.readingPages(session: session) }
}
