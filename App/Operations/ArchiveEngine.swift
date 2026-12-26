import Foundation
import FileManagerCore
import LibArchive

/// Reads archives of every kind: the app's own libarchive for most, iPadOS' library for those it was built without
/// (`SystemArchive`). Whichever reads, `ArchiveUnpacker` decides about names and writes.
enum ArchiveEngine {
    /// What an archive holds. Nil: only extracting can tell.
    struct Listing: Sendable {
        var members: [ArchiveMember]?
        /// Why it cannot be read to its end, or at all. `members` are then those before the damage.
        var damage: String?
    }
    /// What could not be extracted: links, and what is missing of a damaged archive.
    struct Outcome: Sendable {
        var skipped: [String] = [], damaged: [String] = []
        /// False: something is missing, also when nobody can tell what (the archive ends too early).
        var whole = true
    }
    /// Reading failed. What is whole in the archive may still come out (`extract(salvaging:)`).
    struct Damage: LocalizedError {
        static let reason = "The archive is damaged, was not downloaded completely, or is packed in a way the app can’t read."
        var errorDescription: String? { Self.reason + " Nothing was extracted." }
    }
    /// What an archive holds. A ZIP says so at its end, which also works for a private one; other kinds have to be
    /// read from front to back, from a readable file.
    static func contents(_ file: OpenFile) throws -> Listing {
        let source = file.entry.isZip ? try FileBytes(file) : nil
        if let source {
            do { return Listing(members: try directory(source).filter { !ArchiveUnpacker.isLeftover($0.path) }.map { ArchiveMember(path: $0.path, size: $0.size, folder: $0.folder) }) }
            catch is CancellationError { throw CancellationError() } catch FMError.locked { throw FMError.locked } catch { /* Some ZIPs can only be read from the front. */ }
        }
        guard let url = file.url else { return Listing(members: nil, damage: source == nil ? nil : Damage.reason) }
        let unpacker = ArchiveUnpacker(output: nil)
        do { try walk(url, unpacker) } catch let error where ArchiveUnpacker.isDamage(error) { return Listing(members: unpacker.members, damage: Damage.reason) }
        // Zeros or a web page saved under this name: nothing complains, and nothing is there.
        return Listing(members: unpacker.members, damage: source != nil && unpacker.members.isEmpty ? Damage.reason : nil)
    }
    private static func directory(_ source: FileBytes) throws -> [ZipDirectory.Entry] { try ZipDirectory(size: source.size, read: source.read).entries }
    /// A ZIP without a table of contents and without a file in it is no empty ZIP.
    private static func isEmptyZip(_ url: URL) -> Bool {
        let entry = ExplorerEntry(id: url.path, name: url.lastPathComponent, kind: .archive, size: 0, modified: .distantPast)
        guard entry.isZip else { return true }
        return (try? directory(FileBytes(OpenFile(entry: entry, url: url)))) != nil
    }

    /// One pass over the archive.
    private static func walk(_ url: URL, _ unpacker: ArchiveUnpacker) throws {
        let handle = try FileHandle(forReadingFrom: url)
        let head = try handle.read(upToCount: 16) ?? Data()
        try handle.close()
        if SystemArchive.wants(head), let system = SystemArchive.shared { try system.read(url, into: unpacker); return }
        try ArchiveReader().readDataBlocks(in: url, selecting: { entry in
            let folder = entry.fileType == .directory
            let item = ArchiveItem(path: entry.path, size: entry.size, folder: folder, ordinary: entry.symlinkTarget == nil && entry.hardlinkTarget == nil && (folder || entry.fileType == .regular),
                                   encrypted: entry.isDataEncrypted || entry.isMetadataEncrypted, modified: entry.modificationDate)
            return try unpacker.begin(item) ? .read : .skip
        }, didFinishEntry: { _, eof in
            guard eof else { throw FMError.invalidData }
            try unpacker.finish()
        }, { _, block in
            try unpacker.write(block.data, at: block.offset)
            return .continueReading
        })
    }
    /// Unpacks into a new folder, which appears only when everything is there.
    /// - Parameter salvaging: of a damaged archive, everything that can be read.
    @discardableResult
    static func extract(url: URL, destination: URL, salvaging: Bool = false, progress: ((Int64) -> Void)? = nil) throws -> Outcome {
        let staging = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? FileManager.default.removeItem(at: staging) }
        let unpacker = ArchiveUnpacker(output: staging, progress: progress)
        do {
            // The system's library goes on behind a damaged file.
            if salvaging, let system = SystemArchive.shared { try system.read(url, into: unpacker, salvaging: true) } else { try walk(url, unpacker) }
        } catch let error where ArchiveUnpacker.isDamage(error) { throw Damage() }
        guard !unpacker.members.isEmpty || !unpacker.broken && isEmptyZip(url) else { throw Damage() }
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.nameTaken }
        try FileManager.default.moveItem(at: staging, to: destination)
        return Outcome(skipped: unpacker.skipped, damaged: unpacker.damaged, whole: !unpacker.broken)
    }
}
