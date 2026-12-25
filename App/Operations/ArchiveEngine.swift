import Foundation
import FileManagerCore
import LibArchive

/// Reads archives of every kind: the app's own libarchive for most, iPadOS' library for those it was built without
/// (`SystemArchive`). Whichever reads, `ArchiveUnpacker` decides about names and writes.
enum ArchiveEngine {
    /// What an archive holds. A ZIP says so at its end, which also works for a private one; other kinds have to be
    /// read from front to back, from a readable file. Nil when only extracting can tell.
    static func contents(_ file: OpenFile) throws -> [ArchiveMember]? {
        if file.entry.isZip {
            do {
                let source = try FileBytes(file)
                return try ZipDirectory(size: source.size, read: source.read).entries.filter { !ArchiveUnpacker.isLeftover($0.path) }
                    .map { ArchiveMember(path: $0.path, size: $0.size, folder: $0.folder) }
            } catch let error where file.url == nil || error is CancellationError { throw error } catch { /* Some ZIPs can only be read from the front. */ }
        }
        guard let url = file.url else { return nil }
        let unpacker = ArchiveUnpacker(output: nil)
        try walk(url, unpacker)
        return unpacker.members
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
    /// Unpacks into a new folder, which appears only when everything is there. Returns the links it left out.
    @discardableResult
    static func extract(url: URL, destination: URL, progress: ((Int64) -> Void)? = nil) throws -> [String] {
        let staging = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? FileManager.default.removeItem(at: staging) }
        let unpacker = ArchiveUnpacker(output: staging, progress: progress)
        try walk(url, unpacker)
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.nameTaken }
        try FileManager.default.moveItem(at: staging, to: destination)
        return unpacker.skipped
    }
}
