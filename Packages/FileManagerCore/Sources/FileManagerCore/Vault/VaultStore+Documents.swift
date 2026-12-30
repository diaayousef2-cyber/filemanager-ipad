import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The library's own small documents (albums, picture groups, positions, folder order, the private
/// browser), each one sealed file. They hold no file contents, and losing one never affects a file.
extension VaultStore {
    /// How a document is sealed and how large it may be.
    struct Document {
        let name: String
        let domain: Data
        let limit: Int
        init(_ name: String, _ domain: String, limit: Int) { self.name = name; self.domain = Data(domain.utf8); self.limit = limit }
        init(_ part: VaultBrowserPart) { name = part.filename; domain = part.domain; limit = 16 * 1_048_576 }

        static let albums = Document("playlists.dat", "FileManager/playlists/v1", limit: 32 * 1_048_576 - 28)
        static let groups = Document("groups.dat", "FileManager/picture-groups/v1", limit: PictureGroups.storageLimit)
        static let positions = Document("resume.dat", "FileManager/resume/v2", limit: ResumeBook.maximumEncodedBytes)
        static let order = Document("order.dat", "FileManager/order/v1", limit: FolderOrdering.byteLimit)
        static let reading = Document("reading.dat", "FileManager/reading/v1", limit: 16 * 1_048_576)
        static let downloads = Document("downloads.dat", "FileManager/downloads/v1", limit: 1_048_000)
        /// How the library shows itself (`LibraryLook`).
        static let look = Document("look.dat", "FileManager/look/v1", limit: 4_096)
        /// Written only by one intermediate version; its contents move into the inventory.
        static let annotations = Document("annotations.dat", "FileManager/annotations/v1", limit: 32 * 1_048_576)
        /// What the owner calls it, inside a sentence.
        var title: String {
            switch name {
            case Self.albums.name: "albums"
            case Self.groups.name: "picture groups"
            case Self.positions.name: "playback positions"
            case Self.order.name: "the order of items arranged by hand"
            case Self.downloads.name: "unfinished downloads"
            case Self.reading.name: "the reading list"
            case Self.look.name: "the color of the folders"
            case Self.annotations.name: "descriptions of files"
            case Document(.sessions).name: "open browser tabs"
            case Document(.history).name: "browser history"
            case Document(.library).name: "bookmarks and browser settings"
            case Document(.websiteData).name: "sign-ins of websites"
            default: name
            }
        }
        /// Everything a backup carries besides the files, their records and the catalog.
        static let all = [albums, groups, positions, order, downloads, reading, look, annotations] + VaultBrowserPart.allCases.map { Document($0) }

        /// Only established content errors can be skipped. Unreadable volumes, cancellation,
        /// concurrent replacement and failed output writes must still abort the operation.
        static func isDamagedContent(_ error: Error) -> Bool {
            if let error = error as? FMError { return error == .invalidData || error == .invalidPath || error == .tooLarge }
            return error is DecodingError || KeyDerivation.isDamage(error)
        }

        /// The sealed bytes, after checking that they open and still mean something to this version.
        func verified(at url: URL, master: SymmetricKey) throws -> Data {
            let sealed = try BoundedIO.read(url, limit: limit + 28)
            let plain = try KeyDerivation.open(sealed, key: master, aad: domain)
            switch name {
            case Self.albums.name: _ = try VaultStore.decodeAlbums(plain)
            case Self.groups.name: _ = try VaultStore.decodePictureGroups(plain)
            case Self.annotations.name: _ = try VaultStore.decodeAnnotations(plain)
            case Self.positions.name: _ = try ResumeBook.decode(plain)
            case Self.order.name:
                let values = try JSONDecoder().decode(FolderOrdering.Map.self, from: plain)
                guard values.count <= FolderOrdering.folderLimit else { throw FMError.tooLarge }
                _ = try FolderOrdering.replacing(values, in: [:])
            default: break // Browser/download codecs live in the app; bytes are authenticated.
            }
            return sealed
        }
    }

    /// The small persistent side documents are independent from file data.
    /// Authenticate and remember their revisions on read; identical writes
    /// then skip encryption and disk entirely. An externally changed document
    /// is never overwritten by an old in-memory copy.
    func readMetadata(_ filename: String, domain: Data, limit: Int, in s: Session) throws -> Data? {
        let url = s.directory.appendingPathComponent(filename)
        var observed: FileSystemSupport.Stamp?
        do {
            guard let stamp = try FileSystemSupport.Stamp.existing(url) else {
                s.metadataRevisions[filename] = MetadataRevision(stamp: nil, digest: nil)
                return nil
            }
            observed = stamp
            let data = try KeyDerivation.open(BoundedIO.read(url, limit: limit + 28), key: s.master, aad: domain)
            guard data.count <= limit, let after = try FileSystemSupport.Stamp.existing(url), after.sameContent(as: stamp) else { throw FMError.conflict }
            s.metadataRevisions[filename] = MetadataRevision(stamp: after, digest: Checksum.sha256(data))
            return data
        } catch {
            // An unreadable existing file is not equivalent to verified
            // absence. Do not let a UI default replace its only saved data.
            var previous = s.metadataRevisions[filename] ?? MetadataRevision(stamp: nil, digest: nil)
            previous.damaged = false
            if KeyDerivation.isDamage(error), let observed, (try? FileSystemSupport.Stamp(url)) == observed {
                // Only these exact bytes were found damaged. Someone may replace them with
                // a recovered copy through Files before an old screen next asks to save.
                previous = MetadataRevision(stamp: observed, digest: nil)
                previous.damaged = true
            }
            previous.readFailed = true
            s.metadataRevisions[filename] = previous
            throw error
        }
    }

    /// The system also changes files here (it indexes the folder, keeps its own attributes): then only
    /// the attribute time differs. That is not an edit: the same file with the same bytes is accepted.
    func writeMetadata(_ data: Data, filename: String, domain: Data, limit: Int, in s: Session) throws {
        guard data.count <= limit else { throw FMError.tooLarge }
        let url = s.directory.appendingPathComponent(filename)
        var stamp = try FileSystemSupport.Stamp.existing(url)
        if s.metadataRevisions[filename] == nil, stamp != nil {
            do { _ = try readMetadata(filename, domain: domain, limit: limit, in: s) }
            catch let error where KeyDerivation.isDamage(error) { /* Set aside below. */ }
        }
        let digest = Checksum.sha256(data)
        if let previous = s.metadataRevisions[filename] {
            if previous.damaged, let damaged = stamp {
                // Never quarantine a different revision, especially a good replacement that
                // arrived through Files after the app detected damaged content.
                guard previous.stamp == damaged else { throw FMError.conflict }
                let kept = s.directory.appendingPathComponent("damaged-" + UUID().uuidString.lowercased(), isDirectory: true)
                try fm.createDirectory(at: kept, withIntermediateDirectories: false)
                let saved = kept.appendingPathComponent(filename)
                do { try FileSystemSupport.move(url, to: saved) }
                catch { try? FileSystemSupport.removeEmptyDirectory(kept); throw error }
                guard (try? FileSystemSupport.Stamp(saved))?.sameContent(as: damaged) == true else {
                    // A simultaneous Files edit won the rename. Put it back without overwriting
                    // anything. If another file is already there, both revisions are retained.
                    try? FileSystemSupport.move(saved, to: url)
                    throw FMError.conflict
                }
                s.metadataRevisions[filename] = MetadataRevision(stamp: nil, digest: nil); stamp = nil
            } else if previous.readFailed {
                throw FMError.unsupported("Existing metadata could not be read. The original was kept; reopen the library before trying again.")
            } else {
                if stamp != previous.stamp {
                    guard let now = stamp, let then = previous.stamp, now.sameContent(as: then),
                          let present = try? KeyDerivation.open(BoundedIO.read(url, limit: limit + 28), key: s.master, aad: domain),
                          Checksum.sha256(present) == previous.digest else { throw FMError.conflict }
                    s.metadataRevisions[filename] = MetadataRevision(stamp: stamp, digest: previous.digest)
                }
                if previous.digest == digest { return }
            }
        }
        let sealed = try KeyDerivation.seal(data, key: s.master, aad: domain)
        try FileSystemSupport.publish(sealed, to: url, replacing: stamp != nil, durability: .ordered, protection: .completeFileProtection, validate: { [stamp] in
            guard try FileSystemSupport.Stamp.existing(url) == stamp else { throw FMError.conflict }
        })
        try remember(filename, at: url, digest: digest, in: s)
    }
    /// The new file is in place, so its revision is known from here on, also when the flush after it
    /// fails: a revision that is out of date would refuse every later change until the next unlock.
    private func remember(_ filename: String, at url: URL, digest: Data, in s: Session) throws {
        let stamp = try? FileSystemSupport.Stamp(url)
        // Without a digest the next save writes again, whatever it holds.
        s.metadataRevisions[filename] = stamp.map { MetadataRevision(stamp: $0, digest: nil) }
        try FileSystemSupport.synchronizeDirectory(url.deletingLastPathComponent())
        if let stamp { s.metadataRevisions[filename] = MetadataRevision(stamp: stamp, digest: digest) }
    }

    /// A record that only this app writes, of work that is in memory now (an unfinished download).
    /// Memory is newer than whatever lies on disk, so nothing there is a reason to refuse: not a
    /// changed stamp, not a read that failed or was cancelled earlier. It is written again.
    func writeOwned(_ data: Data, filename: String, domain: Data, limit: Int, in s: Session, directory: URL) throws {
        guard data.count <= limit else { throw FMError.tooLarge }
        let url = directory.appendingPathComponent(filename), digest = Checksum.sha256(data)
        if let known = s.metadataRevisions[filename], !known.readFailed, known.digest == digest, let stamp = known.stamp,
           (try? FileSystemSupport.Stamp.existing(url)) == stamp { return }
        let sealed = try KeyDerivation.seal(data, key: s.master, aad: domain)
        try FileSystemSupport.publish(sealed, to: url, replacing: true, durability: .ordered,
                                      protection: .completeFileProtectionUntilFirstUserAuthentication)
        try remember(filename, at: url, digest: digest, in: s)
    }
    /// The same for reading: the seal says whether the bytes are right, whatever happens to the file's times.
    func readOwned(_ filename: String, domain: Data, limit: Int, in s: Session, directory: URL) throws -> Data? {
        let url = directory.appendingPathComponent(filename)
        guard let stamp = try FileSystemSupport.Stamp.existing(url) else { return nil }
        let data = try KeyDerivation.open(BoundedIO.read(url, limit: limit + 28), key: s.master, aad: domain)
        guard data.count <= limit else { throw FMError.tooLarge }
        s.metadataRevisions[filename] = MetadataRevision(stamp: stamp, digest: Checksum.sha256(data))
        return data
    }
    func read(_ document: Document, in s: Session) throws -> Data? {
        try readMetadata(document.name, domain: document.domain, limit: document.limit, in: s)
    }
    func write(_ data: Data, to document: Document, in s: Session) throws {
        try writeMetadata(data, filename: document.name, domain: document.domain, limit: document.limit, in: s)
    }

    // MARK: Albums

    public func playlists() throws -> [FileAlbum] {
        let s = try current()
        let url = s.directory.appendingPathComponent(Document.albums.name)
        let actual = try FileSystemSupport.Stamp.existing(url)
        if let cached = s.albumCache, actual == s.albumStamp { return cached }
        let lists = try read(.albums, in: s).map(Self.decodeAlbums) ?? []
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
    public func savePlaylists(_ lists: [FileAlbum], session token: UUID? = nil) throws {
        let s = try current(session: token)
        if s.albumCache == nil { _ = try playlists() }
        // Only touched from outside: `writeMetadata` compares the contents before it replaces them.
        let present = try FileSystemSupport.Stamp.existing(s.directory.appendingPathComponent(Document.albums.name))
        guard present == s.albumStamp || s.albumStamp.map({ present?.sameContent(as: $0) == true }) == true else { throw FMError.conflict }
        if s.albumCache == lists { return }
        try FileAlbum.validate(lists, privateMode: true)
        try write(JSONEncoder().encode(lists), to: .albums, in: s)
        s.albumStamp = s.metadataRevisions[Document.albums.name]?.stamp; s.albumCache = lists
    }
    static func decodeAlbums(_ data: Data) throws -> [FileAlbum] {
        let lists = try JSONDecoder().decode([FileAlbum].self, from: data)
        try FileAlbum.validate(lists, privateMode: true); return lists
    }

    // MARK: Picture groups

    /// Saved picture groups, sealed with the library key. Members refer to items by identity, so
    /// they follow moves; items gone from the library are left out when a group opens.
    public func pictureGroups() throws -> [PictureGroup] {
        try read(.groups, in: try current()).map(Self.decodePictureGroups) ?? []
    }
    public func savePictureGroups(_ groups: [PictureGroup], session token: UUID? = nil) throws {
        let s = try current(session: token)
        if s.metadataRevisions[Document.groups.name] == nil, try pictureGroups() == groups { return }
        try PictureGroups.validate(groups, privateMode: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970; encoder.outputFormatting = [.sortedKeys]
        try write(encoder.encode(groups), to: .groups, in: s)
    }
    static func decodePictureGroups(_ data: Data) throws -> [PictureGroup] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let groups = try decoder.decode([PictureGroup].self, from: data)
        try PictureGroups.validate(groups, privateMode: true); return groups
    }

    // MARK: Item annotations

    static func decodeAnnotations(_ data: Data) throws -> [UUID: ItemAnnotation] {
        let result = try JSONDecoder().decode([UUID: ItemAnnotation].self, from: data)
        guard result.count <= InventoryCodec.maximumItems else { throw FMError.tooLarge }
        for value in result.values { try value.validate(privateMode: true) }
        return result
    }
    /// One-time, idempotent migration for the intermediate encrypted sidecar.
    /// The inventory journal now carries metadata in the same authenticated
    /// record as each file, so one description edit appends only one item.
    func migrateAnnotationsIfNeeded(_ s: Session) throws {
        guard !s.annotationMigrationChecked else { return }
        let url = s.directory.appendingPathComponent(Document.annotations.name)
        guard try FileSystemSupport.Stamp.existing(url) != nil else { s.annotationMigrationChecked = true; return }
        let legacy = try Self.decodeAnnotations(KeyDerivation.open(BoundedIO.read(url, limit: Document.annotations.limit + 28), key: s.master, aad: Document.annotations.domain))
        var batch: [LibraryItem] = []
        for (id, annotation) in legacy {
            guard var item = s.inventory[id], item.annotation == nil else { continue }
            item.annotation = annotation.isEmpty ? nil : annotation
            batch.append(item)
            if batch.count >= 128 { try commit(InventoryChange(upserts: batch)); batch.removeAll(keepingCapacity: true) }
        }
        if !batch.isEmpty { try commit(InventoryChange(upserts: batch)) }
        // Journal commits were durable before removing the old copy. If
        // interrupted halfway, already migrated entries are skipped on retry.
        try FileSystemSupport.remove(url)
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
        let s = try current(session: token)
        try migrateAnnotationsIfNeeded(s)
        try setAnnotation(id, value: patch.applying(to: s.inventory[id]?.annotation), session: token)
    }
    public func setAnnotation(_ id: UUID, value: ItemAnnotation?, session token: UUID) throws {
        let s = try current(session: token)
        try migrateAnnotationsIfNeeded(s)
        guard var item = s.inventory[id], !s.inventory.isHidden(id) else { throw FMError.invalidPath }
        let next = value.flatMap { $0.isEmpty ? nil : $0 }
        if let next { try next.validate(privateMode: true, kind: item.kind) }
        guard item.annotation != next else { return }
        item.annotation = next
        try commit(InventoryChange(upserts: [item]))
    }

    /// Colors folders in one step; nil follows the library. Returns what each had before, for Undo. Folders that are gone are left out.
    public func setFolderTones(_ tones: [UUID: String?], session token: UUID) throws -> [UUID: String?] {
        let s = try current(session: token)
        try migrateAnnotationsIfNeeded(s)
        var before: [UUID: String?] = [:], changed: [LibraryItem] = []
        for (id, tone) in tones {
            guard var item = s.inventory[id], item.folder, !s.inventory.isHidden(id) else { continue }
            let next = ItemAnnotationPatch.folderTone(tone).applying(to: item.annotation)
            guard next != item.annotation else { continue }
            try next?.validate(privateMode: true, kind: .folder)
            before[id] = .some(item.annotation?.folderTone); item.annotation = next
            changed.append(item)
        }
        if !changed.isEmpty { try commit(InventoryChange(upserts: changed)) }
        return before
    }
    /// How this library shows itself; the standard when nothing is stored or it cannot be read.
    public func look(session token: UUID? = nil) throws -> LibraryLook {
        let s = try current(session: token)
        return (try? read(.look, in: s)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(LibraryLook.self, from: $0) } ?? LibraryLook()
    }
    public func saveLook(_ look: LibraryLook, session token: UUID) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try write(encoder.encode(look), to: .look, in: try current(session: token))
    }

    // MARK: Resume positions

    /// Callers that may write positions or propose removing media must distinguish a
    /// genuinely absent book from an unreadable one. Never replace the latter with empty data.
    public func checkedResumeBook(session token: UUID? = nil) throws -> ResumeBook {
        try read(.positions, in: try current(session: token)).map(ResumeBook.decode) ?? ResumeBook()
    }
    /// The positions to go on with. A book that is damaged for good gives way to a new one: the next save keeps the old
    /// file aside (`writeMetadata`). Throws while it is only out of reach.
    public func resumeBookToKeep(session token: UUID? = nil) throws -> ResumeBook {
        let s = try current(session: token), name = Document.positions.name
        do { return try checkedResumeBook(session: token) } catch {
            // The seal is right, what it holds is not.
            if s.metadataRevisions[name]?.readFailed == false,
               error is DecodingError || KeyDerivation.isDamage(error) { s.metadataRevisions[name]?.damaged = true }
            guard s.metadataRevisions[name]?.damaged == true else { throw error }
            return ResumeBook()
        }
    }
    public func saveResumeBook(_ book: ResumeBook) throws { try write(book.encoded(), to: .positions, in: try current()) }

    // MARK: Manual folder order

    /// Manual item order per folder ("" is the top level; values are item IDs), sealed with the
    /// library key. Writers must distinguish an absent file from a malformed/unreadable one.
    public func checkedFolderOrders(session token: UUID? = nil) throws -> FolderOrdering.Map {
        try read(.order, in: try current(session: token)).map { try JSONDecoder().decode(FolderOrdering.Map.self, from: $0) } ?? [:]
    }
    public func saveFolderOrders(_ orders: [String: [String]], session token: UUID? = nil) throws {
        let s = try current(session: token)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try write(encoder.encode(orders), to: .order, in: s)
    }

    // MARK: Browser

    public func browserState() throws -> [VaultBrowserPart: Data] {
        let s = try current()
        var result: [VaultBrowserPart: Data] = [:]
        for part in VaultBrowserPart.allCases { if let data = try? read(Document(part), in: s) { result[part] = data } }
        return result
    }
    public func saveBrowserState(_ data: Data, part: VaultBrowserPart, session token: UUID? = nil) throws {
        try write(data, to: Document(part), in: try current(session: token))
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
        guard data.count <= Document(part).limit else { throw FMError.tooLarge }
        if let base, base.count != 32 { throw FMError.invalidData }
        let current = try read(Document(part), in: s)
        if current == data { return }
        guard current.map(Checksum.sha256) == base else { throw FMError.conflict }
        try write(data, to: Document(part), in: s)
    }

    /// User-requested recovery of a conflicting browser draft as a separate
    /// encrypted library file, never as an overwrite of the active profile.
    public func keepBrowserRecoveryCopy(_ data: Data, part: VaultBrowserPart, vaultID: UUID) async throws -> String {
        let s = try current()
        guard s.catalog.vaultID == vaultID else { throw FMError.locked }
        guard data.count <= Document(part).limit else { throw FMError.tooLarge }
        return try await importData(data, name: "Recovered Browser " + part.rawValue + ".json", parent: nil, uniquing: true).name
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

    // MARK: Download preferences

    /// Download preferences of this library (its default folder), sealed.
    public func downloadSettings() -> Data? { session.flatMap { try? read(.downloads, in: $0) } }
    public func saveDownloadSettings(_ data: Data, session token: UUID? = nil) throws {
        try write(data, to: .downloads, in: try current(session: token))
    }
}
