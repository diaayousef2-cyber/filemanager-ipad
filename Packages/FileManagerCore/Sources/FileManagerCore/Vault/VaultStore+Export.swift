import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Copies of the library outside the app: a decrypted tree, or the encrypted folder as it is.
extension VaultStore {
    /// Export and backup folders are assembled under hidden names beside their final place. One that
    /// an interruption left there is only wasted space (and plain files, for an export).
    static let stagingPrefixes = [".FileManager-export-", ".FileManager-backup-", ".FileManager-recovery-"]
    private static let activeStages = ActiveStages()

    /// A hidden folder in `parent` for work in progress, after removing what earlier interrupted runs left.
    static func makeStage(_ prefix: String, in parent: URL) throws -> URL {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] {
            guard let prefix = stagingPrefixes.first(where: name.hasPrefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let leftover = parent.appendingPathComponent(name, isDirectory: true)
            guard !activeStages.contains(leftover) else { continue }
            // A filename chosen by the app is not proof of ownership. This parent may be
            // someone's USB drive, a shared Files folder or another installation's destination.
            if StageOwnership.matches(leftover) { try? fm.removeItem(at: leftover) }
        }
        let name = prefix + UUID().uuidString, stage = parent.appendingPathComponent(name, isDirectory: true)
        // The destination's own policy applies: USB and file providers may not support Apple's
        // file protection attributes.
        activeStages.insert(stage) // before the path becomes visible to another operation
        do { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        catch { activeStages.remove(stage); throw error }
        do { try activeStages.recordIdentity(of: stage) }
        catch {
            // With no proof of identity we can remove an empty directory, never its contents.
            try? FileSystemSupport.removeEmptyDirectory(stage)
            activeStages.remove(stage); throw error
        }
        StageOwnership.mark(stage)
        return stage
    }
    static func dropStage(_ stage: URL) {
        if activeStages.stillOwns(stage) { try? FileManager.default.removeItem(at: stage) }
        activeStages.remove(stage)
    }
    /// Files' "Show Hidden Files" is for the owner's items, never scratch folders that an
    /// export or backup is filling. A similarly named ordinary directory remains visible.
    static func isManagedStage(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix(".FileManager-"), let prefix = stagingPrefixes.first(where: name.hasPrefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { return false }
        return activeStages.stillOwns(url) || StageOwnership.matches(url)
    }
    /// The folder must exist and lie outside the library.
    func requireOutside(_ parent: URL) throws {
        try FileSystemSupport.requireDirectory(parent)
        let target = parent.resolvingSymlinksInPath().standardizedFileURL.path, library = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard target != library, !target.hasPrefix(library + "/") else { throw FMError.invalidPath }
    }
    static func stampedName(_ title: String, in parent: URL) throws -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return try FileNaming.unique(title + " " + formatter.string(from: Date()), folder: true) {
            FileManager.default.fileExists(atPath: parent.appendingPathComponent($0).path)
        }
    }
    /// Gives a finished stage its name. Until then nothing visible exists at the destination.
    static func finishStage(_ stage: URL, as destination: URL) throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.nameTaken }
        guard activeStages.stillOwns(stage) else { throw FMError.conflict }
        try FileSystemSupport.move(stage, to: destination)
        activeStages.removeFallbackWitness(of: stage, at: destination)
        StageOwnership.clear(destination)
        try FileSystemSupport.synchronizeDirectory(destination.deletingLastPathComponent())
    }

    /// A new, complete plaintext tree of everything visible, as the library was when this began. The
    /// encrypted store is never changed. Listing, playing and locking go on meanwhile; locking stops
    /// the export. A file that cannot be read stops it too: a partial tree is never published.
    public func exportDecrypted(to destination: URL, session token: UUID? = nil, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws {
        let s = try current(session: token)
        let parent = destination.deletingLastPathComponent()
        try requireOutside(parent)
        guard !fm.fileExists(atPath: destination.path), destination.standardizedFileURL != root.standardizedFileURL else { throw FMError.invalidPath }
        let (items, hidden) = s.inventory.exportSnapshot(), lease = lease(s)
        suspendRemoval(s)
        defer { retire(lease); resumeRemoval(s) }
        let staging = try Self.makeStage(".FileManager-export-", in: parent)
        defer { Self.dropStage(staging) }
        try await BackgroundWork.run(priority: .utility) {
            try Self.writeTree(items, hidden: hidden, into: staging, lease: lease, progress: progress)
        }
        // Nothing appears after a lock or a cancellation, and once it has appeared the export is done.
        try requireOpen(s)
        try Self.finishStage(staging, as: destination)
    }
    private static func writeTree(_ items: [UUID: LibraryItem], hidden: Set<UUID>, into staging: URL, lease: KeyLease,
                                  progress: @Sendable (Int, Int) -> Void) throws {
        let fm = FileManager.default
        var paths: [UUID: String] = [:], directories: Set<URL> = [staging], declared = Set<String>()
        var lastFile: URL?, completed = 0
        func path(_ item: LibraryItem) throws -> String {
            if let value = paths[item.id] { return value }
            let value: String
            if let parent = item.parent, let folder = items[parent] { value = try path(folder) + "/" + item.name } else { value = item.name }
            try PathPolicy.validate(value)
            if item.folder { paths[item.id] = value }
            return value
        }
        func ensureDirectory(_ directory: URL) throws {
            if directories.insert(directory).inserted { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        }
        let total = items.count - hidden.count
        try FileSystemSupport.requireSpace(items.values.reduce(0) { $0 + ($1.folder || hidden.contains($1.id) ? 0 : UInt64($1.size)) }, near: staging)
        for item in items.values where !hidden.contains(item.id) {
            try Task.checkCancellation()
            let relative = try path(item), target = try PathPolicy.child(relative, of: staging)
            if item.folder {
                // A repaired inventory may contain old conflicting folder names.
                // Never silently merge distinct folders in a reported complete export.
                guard declared.insert(FileNaming.key(relative)).inserted else { throw FMError.nameTaken }
                try ensureDirectory(target)
            } else {
                try ensureDirectory(target.deletingLastPathComponent())
                try lease.readStored(item.storageID) { reader in
                    guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
                    try reader.decrypt(to: target, protection: [], durable: true)
                }
                lastFile = target
            }
            completed += 1; progress(completed, total)
        }
        for directory in directories { try Task.checkCancellation(); try FileSystemSupport.synchronizeDirectory(directory) }
        if let lastFile {
            let handle = try FileHandle(forUpdating: lastFile)
            defer { try? handle.close() }
            try FileSystemSupport.synchronize(handle, at: lastFile, .full)
        }
    }

    /// Copies the library folder exactly as it is, still encrypted and without needing the
    /// passcode. Omit incomplete transfers and operational markers.
    @discardableResult
    public func copyEncryptedIndex(into parent: URL) throws -> URL {
        guard session == nil else { throw FMError.unsupported("Lock the private library before copying it for recovery.") }
        guard exists else { throw FMError.unsupported("There is no private library on this iPad.") }
        try FileSystemSupport.requireDirectory(root)
        try requireOutside(parent)
        let name = try Self.stampedName("Private Library for Recovery", in: parent)
        let staging = try Self.makeStage(".FileManager-recovery-", in: parent)
        defer { Self.dropStage(staging) }
        let index = staging.appendingPathComponent("Index", isDirectory: true)
        func copy(_ source: URL, to target: URL) throws {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileResourceIdentifierKey, .isDirectoryKey, .isSymbolicLinkKey]
            let before = try source.freshResourceValues(forKeys: keys)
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
                    try FileSystemSupport.synchronizeData(handle, at: output)
                }
            }
            // ResourceValues may be cached on a URL. A fresh URL catches a
            // directory changed by Files or a computer during the raw copy.
            let after = try source.freshResourceValues(forKeys: keys)
            guard before.contentModificationDate == after.contentModificationDate,
                  (before.fileResourceIdentifier as? NSObject) == (after.fileResourceIdentifier as? NSObject) else { throw FMError.conflict }
            try FileSystemSupport.synchronizeDirectory(target)
        }
        try copy(root, to: index)
        try Self.sealStage(staging, index: index)
        try Task.checkCancellation()
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        try Self.finishStage(staging, as: destination)
        return destination
    }
    /// Every file is already synchronized. One full commit at the end flushes the destination's
    /// volume without imposing that cost on every file.
    static func sealStage(_ staging: URL, index: URL) throws {
        try FileSystemSupport.synchronizeDirectory(index)
        try FileSystemSupport.synchronizeDirectory(staging)
        let primary = index.appendingPathComponent(VaultCatalog.fileName)
        let catalog = FileManager.default.fileExists(atPath: primary.path) ? primary : index.appendingPathComponent(VaultCatalog.copyName)
        let handle = try FileHandle(forUpdating: catalog)
        defer { try? handle.close() }
        try FileSystemSupport.synchronize(handle, at: catalog, .full)
    }
}

/// A crash residue must identify this installation, this exact directory and the stage name.
/// The single optional filesystem attribute travels with the directory, never with exported
/// files. No private path, key or name is stored in clear; a portable copy or an unrelated
/// folder of the same name cannot authorize a recursive deletion. Volumes without attributes
/// still support backup/export; they just don't authorize deleting earlier leftovers.
enum StageOwnership {
    private static let attribute = "local.personal.filemanager.stage.v1"
    private static let installation = Checksum.sha256(Data(NSHomeDirectory().utf8)).base64EncodedString()
    private static func token(_ folder: URL, named name: String) -> Data? {
        guard (try? FileSystemSupport.requireDirectory(folder)) != nil,
              let id = PublishedDownload.identity(at: folder) else { return nil }
        let value = "\(installation):\(id.device):\(id.inode):\(id.created.timeIntervalSince1970.bitPattern):\(name)"
        return Checksum.sha256(Data(value.utf8))
    }
    static func mark(_ folder: URL, named name: String? = nil) {
        guard let expected = token(folder, named: name ?? folder.lastPathComponent) else { return }
        try? ItemAttributes.set(attribute, expected, at: folder.path)
    }
    static func matches(_ folder: URL) -> Bool {
        guard let expected = token(folder, named: folder.lastPathComponent) else { return false }
        return ItemAttributes.get(attribute, at: folder.path) == expected
    }
    static func clear(_ folder: URL) { try? ItemAttributes.set(attribute, nil, at: folder.path) }
}

/// The hidden folders that jobs of this process are filling right now.
private final class ActiveStages: @unchecked Sendable {
    private let lock = NSLock()
    private struct Entry { var identity: PublicFileIdentity?; var witness: String? }
    private var entries: [String: Entry] = [:]
    func contains(_ url: URL) -> Bool { lock.withLock { entries[url.standardizedFileURL.path] != nil } }
    func insert(_ url: URL) { lock.withLock { entries[url.standardizedFileURL.path] = Entry() } }
    func recordIdentity(of stage: URL) throws {
        let identity = PublishedDownload.identity(at: stage)
        // Some file providers do not expose a stable directory identity. On those volumes
        // only, a random empty per-operation witness proves that an externally replaced
        // folder isn't the stage we created. Never authorize recursive deletion by path.
        var witness: String?
        if identity == nil {
            let name = ".fm-stage-witness-" + UUID().uuidString
            try Data().write(to: stage.appendingPathComponent(name), options: .withoutOverwriting)
            witness = name
        }
        lock.withLock { entries[stage.standardizedFileURL.path] = Entry(identity: identity, witness: witness) }
    }
    func stillOwns(_ stage: URL) -> Bool {
        guard let entry = lock.withLock({ entries[stage.standardizedFileURL.path] }) else { return false }
        if let identity = entry.identity { return PublishedDownload.identity(at: stage) == identity }
        guard let witness = entry.witness else { return false }
        return (try? FileSystemSupport.Stamp(stage.appendingPathComponent(witness)))?.length == 0
    }
    func removeFallbackWitness(of stage: URL, at destination: URL) {
        guard let witness = lock.withLock({ entries[stage.standardizedFileURL.path]?.witness }) else { return }
        let marker = destination.appendingPathComponent(witness)
        if (try? FileSystemSupport.Stamp(marker))?.length == 0 { try? FileSystemSupport.remove(marker) }
    }
    func remove(_ url: URL) { lock.withLock { _ = entries.removeValue(forKey: url.standardizedFileURL.path) } }
}
