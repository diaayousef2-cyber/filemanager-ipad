import Foundation
import FileManagerCore
import LibArchive

struct ArchiveMember: Sendable {
    let path: String
    let size: Int64
    let folder: Bool
    var name: String { (path as NSString).lastPathComponent }
}

/// Reads archives of every kind through libarchive; all output goes through the app's own rules for names.
enum ArchiveEngine {
    static let maximumMembers = 200_000

    /// What an archive holds. A ZIP says so at its end, which also works for a private one; other kinds have to be
    /// read from front to back, from a readable file. Nil when only extracting can tell.
    static func contents(_ file: OpenFile) throws -> [ArchiveMember]? {
        if file.entry.isZip {
            do {
                let source = try FileBytes(file)
                return try ZipDirectory(size: source.size, read: source.read).entries.filter { !isLeftover($0.path) }
                    .map { ArchiveMember(path: $0.path, size: $0.size, folder: $0.folder) }
            } catch let error where file.url == nil || error is CancellationError { throw error } catch { /* Some ZIPs can only be read from the front. */ }
        }
        guard let url = file.url else { return nil }
        return try walk(url: url).members
    }

    /// What a Mac packs beside the files for itself.
    private static func isLeftover(_ path: String) -> Bool { path == "__MACOSX" || path.hasPrefix("__MACOSX/") || path.hasSuffix(".DS_Store") }

    /// One pass over the archive; with `output` everything is unpacked into that folder. Links are left out and
    /// named in `skipped`. `progress` hears of the bytes written.
    static func walk(url: URL, output: URL? = nil, progress: ((Int64) -> Void)? = nil) throws -> (members: [ArchiveMember], skipped: [String]) {
        var members: [ArchiveMember] = [], names = Set<String>(), skipped: [String] = []
        var expanded: Int64 = 0, written: Int64 = 0, total: Int64 = 0
        var handle: FileHandle?, target: URL?, activePath: String?
        defer { try? handle?.close() }
        try ArchiveReader().readDataBlocks(in: url, selecting: { entry in
            try Task.checkCancellation()
            guard !entry.isDataEncrypted, !entry.isMetadataEncrypted else { throw FMError.unsupported("This archive is protected by a password, which the app cannot open.") }
            // "./folder/file" is how tar often names things.
            var path = entry.path.split(separator: "/", omittingEmptySubsequences: false).drop { $0 == "." }.joined(separator: "/")
            let directory = entry.fileType == .directory
            if directory { while path.hasSuffix("/") { path.removeLast() } }
            if path.isEmpty ? directory : isLeftover(path) { return .skip }
            // Names from other systems get the nearest one allowed here; a path that leads out of the folder is refused.
            path = path.split(separator: "/", omittingEmptySubsequences: false).map { ["", ".", ".."].contains($0) ? String($0) : FileNaming.accepted(String($0)) }.joined(separator: "/")
            try PathPolicy.validate(path)
            guard members.count < maximumMembers else { throw FMError.tooLarge }
            guard entry.symlinkTarget == nil, entry.hardlinkTarget == nil, directory || entry.fileType == .regular else { skipped.append(path); return .skip }
            if directory {
                // A folder may be listed again and again.
                if names.insert(FileNaming.key(path)).inserted { members.append(ArchiveMember(path: path, size: 0, folder: true)) }
                if let output { try FileManager.default.createDirectory(at: PathPolicy.child(path, of: output), withIntermediateDirectories: true) }
                return .skip
            }
            // Two names that differ only in their capitals are one name here: both files are kept.
            if !names.insert(FileNaming.key(path)).inserted {
                let folder = PublicPath.parent(of: path)
                let free = try FileNaming.unique((path as NSString).lastPathComponent, folder: false) { names.contains(FileNaming.key(PublicPath.join(folder, $0))) }
                path = PublicPath.join(folder, free); names.insert(FileNaming.key(path))
            }
            let size = entry.size
            guard size >= 0, size <= 1 << 40 else { throw FMError.tooLarge }
            expanded += size
            guard expanded <= 1 << 41 else { throw FMError.tooLarge }
            members.append(ArchiveMember(path: path, size: size, folder: false))
            guard let output else { return .skip }
            let destination = try PathPolicy.child(path, of: output)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: destination, options: [.withoutOverwriting, .completeFileProtection])
            handle = try FileHandle(forWritingTo: destination); target = destination; activePath = entry.path; written = 0
            return .read
        }, didFinishEntry: { entry, eof in
            guard eof, activePath == entry.path, let open = handle else { throw FMError.invalidData }
            try open.truncate(atOffset: UInt64(entry.size)); try open.close(); handle = nil; activePath = nil
            // The file is as old as it was when it was packed.
            if let target, let date = entry.modificationDate { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        }, { entry, block in
            try Task.checkCancellation()
            guard activePath == entry.path, let open = handle, block.offset >= written, block.offset <= entry.size, Int64(block.data.count) <= entry.size - block.offset else { throw FMError.invalidData }
            try open.seek(toOffset: UInt64(block.offset)); try open.write(contentsOf: block.data)
            written = block.offset + Int64(block.data.count); total += Int64(block.data.count)
            progress?(total)
            return .continueReading
        })
        return (members, skipped)
    }
    /// Unpacks into a new folder, which appears only when everything is there. Returns the links it left out.
    @discardableResult
    static func extract(url: URL, destination: URL, progress: ((Int64) -> Void)? = nil) throws -> [String] {
        let staging = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? FileManager.default.removeItem(at: staging) }
        let skipped = try walk(url: url, output: staging, progress: progress).skipped
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.nameTaken }
        try FileManager.default.moveItem(at: staging, to: destination)
        return skipped
    }
}
