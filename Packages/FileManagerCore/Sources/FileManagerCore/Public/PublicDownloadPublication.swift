import Foundation
import CGuard

/// Finishing a download is a transaction, not just a move to the first free name.
/// This identity follows a file/directory across the exclusive same-volume rename.
public struct PublishedDownload: Codable, Sendable {
    public let path: String
    public let identity: PublicFileIdentity
    public let directory: Bool
    public let bytes: Int64
    public static func identity(at url: URL) -> PublicFileIdentity? { try? DownloadObject.read(url)?.identity }
}

public struct OriginalDownloadTrack: Sendable {
    public let index: Int, name: String, bytes: Int64
    public init(index: Int, name: String, bytes: Int64) { self.index = index; self.name = name; self.bytes = bytes }
}

private struct PublicationIntent: Codable {
    let id: UUID, staged: String, name: String, parent: PublicFileIdentity
    var result: PublishedDownload
}

private extension PublicFileIdentity {
    init(downloadDevice: UInt64, inode: UInt64, created: Date) {
        device = downloadDevice; self.inode = inode; self.created = created
    }
}

private struct DownloadObject {
    let identity: PublicFileIdentity, directory: Bool, bytes: Int64
    static func read(_ url: URL) throws -> Self? {
        var info = FMDownloadObject()
        let code = url.withUnsafeFileSystemRepresentation { fm_download_object($0!, &info) }
        if code == ENOENT { return nil }
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        guard info.inode != 0, info.birth_nanos < 1_000_000_000, info.bytes >= 0 else { throw FMError.invalidData }
        let birth = Date(timeIntervalSince1970: Double(info.birth_seconds) + Double(info.birth_nanos) / 1_000_000_000)
        let identity = PublicFileIdentity(downloadDevice: info.device, inode: info.inode, created: birth)
        return Self(identity: identity, directory: info.directory != 0, bytes: info.bytes)
    }
}

extension PublicStore {
    enum PublicationStep { case prepared, renamed, flushed }
    private static let publicationConflict = FMError.unsupported("The saved download or its folder was moved or replaced. No file was overwritten or downloaded again.")

    /// A nil result means no transaction was ever prepared for this output.
    /// A prepared but unaccounted-for output is an error, never a fresh download.
    public func recoverDownload(in job: URL, output id: UUID) throws -> PublishedDownload? {
        let journal = try PathPolicy.child("publish-" + id.uuidString + ".json", of: job)
        guard try FileSystemSupport.Stamp.existing(journal) != nil else { return nil }
        let intent = try JSONDecoder().decode(PublicationIntent.self, from: BoundedIO.read(journal, limit: 64 * 1024))
        guard intent.id == id else { throw FMError.invalidData }
        do { return try finish(intent, job: job, journal: journal, after: { _ in }) }
        catch let error as FMError where error == Self.publicationConflict {
            // Stopped before the file moved, and its folder is another one or gone since. The file still lies here,
            // so nothing was published: it may be saved anew, wherever downloads go now.
            let staged = try PathPolicy.child(intent.staged, of: job)
            guard let left = try DownloadObject.read(staged), left.identity == intent.result.identity, left.directory || left.bytes == intent.result.bytes else { throw error }
            try FileSystemSupport.remove(journal)
            try FileSystemSupport.synchronizeDirectory(job)
            return nil
        }
    }

    public func publishDownload(staged: String, bytes: Int64, named name: String, in folder: String,
                                job: URL, output id: UUID) throws -> PublishedDownload {
        try publishDownload(staged: staged, bytes: bytes, named: name, in: folder, job: job, output: id, after: { _ in })
    }

    func publishDownload(staged: String, bytes: Int64, named name: String, in folder: String, job: URL, output id: UUID,
                         after: (PublicationStep) throws -> Void) throws -> PublishedDownload {
        if let finished = try recoverDownload(in: job, output: id) { return finished }
        try PathPolicy.filename(staged); try PathPolicy.filename(name)
        let source = try PathPolicy.child(staged, of: job)
        let parentURL = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        guard bytes >= 0, let item = try DownloadObject.read(source), item.directory || item.bytes == bytes,
              let parent = try DownloadObject.read(parentURL), parent.directory else { throw FMError.invalidData }
        let unique = try freeDownloadName(name, directory: item.directory, in: parentURL)
        let output = PublishedDownload(path: Self.join(folder, unique), identity: item.identity, directory: item.directory, bytes: bytes)
        let journal = try PathPolicy.child("publish-" + id.uuidString + ".json", of: job)
        let intent = PublicationIntent(id: id, staged: staged, name: name, parent: parent.identity, result: output)
        try DurableMetadata.write(JSONEncoder().encode(intent), to: journal)
        // A new per-download directory must itself be recognizable after a crash.
        try FileSystemSupport.synchronizeDirectory(job.deletingLastPathComponent())
        try after(.prepared)
        return try finish(intent, job: job, journal: journal, after: after)
    }

    private func freeDownloadName(_ name: String, directory: Bool, in folder: URL) throws -> String {
        // The iPad's volume tells "a.bin" from "A.bin"; people, and most other places a file goes to, do not.
        let present = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).map(FileNaming.key))
        return try FileNaming.unique(name, folder: directory) { candidate in
            if present.contains(FileNaming.key(candidate)) { return true }
            do { _ = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(candidate).path); return true }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return false }
            catch let error as POSIXError where error.code == .ENOENT { return false }
        }
    }

    private func finish(_ prepared: PublicationIntent, job: URL, journal: URL, after: (PublicationStep) throws -> Void) throws -> PublishedDownload {
        var intent = prepared
        try PathPolicy.filename(intent.staged); try PathPolicy.filename(intent.name)
        let source = try PathPolicy.child(intent.staged, of: job)
        let folder = Self.parent(of: intent.result.path)
        let parentURL = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        guard intent.result.bytes >= 0 else { throw FMError.invalidData }
        for _ in 0..<16 { // Only racing Files/Finder writers can consume these attempts.
            try Task.checkCancellation()
            guard try DownloadObject.read(parentURL)?.identity == intent.parent else { throw Self.publicationConflict }
            let dest = try PathPolicy.child(intent.result.path, of: root)
            let atTarget = try DownloadObject.read(dest)
            // Media modified in place *after* publication is still the person's item.
            if atTarget?.identity == intent.result.identity {
                try FileSystemSupport.synchronizeDirectory(parentURL)
                try FileSystemSupport.synchronizeDirectory(job)
                return intent.result
            }
            guard let stored = try DownloadObject.read(source), stored.identity == intent.result.identity,
                  stored.directory == intent.result.directory, stored.directory || stored.bytes == intent.result.bytes else {
                throw Self.publicationConflict
            }
            if atTarget != nil {
                let free = try freeDownloadName(intent.name, directory: stored.directory, in: parentURL)
                intent.result = PublishedDownload(path: Self.join(folder, free), identity: stored.identity, directory: stored.directory, bytes: intent.result.bytes)
                try DurableMetadata.write(JSONEncoder().encode(intent), to: journal)
                continue
            }
            // Never use an overwriting rename (or a copying cross-volume move) for this commit.
            let code = source.withUnsafeFileSystemRepresentation { from in
                parentURL.withUnsafeFileSystemRepresentation { parent in
                    dest.lastPathComponent.withCString { fm_download_publish_in(from!, parent!, $0, intent.parent.device, intent.parent.inode) }
                }
            }
            if code != 0 {
                if code == EEXIST { continue }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            try after(.renamed)
            // The native exclusive rename already flushed its pinned destination
            // directory. Flush the source directory as well, then verify paths.
            try FileSystemSupport.synchronizeDirectory(job)
            guard try DownloadObject.read(parentURL)?.identity == intent.parent,
                  try DownloadObject.read(dest)?.identity == intent.result.identity else { throw Self.publicationConflict }
            try after(.flushed)
            return intent.result
        }
        throw Self.publicationConflict
    }

    /// WebKit has closed a complete one-shot response. Flush it before giving
    /// it a durable "ready" name; an unconfirmed partial is never imported.
    public nonisolated static func confirmWebDownload(in job: URL) throws {
        let receiving = try PathPolicy.child("web-receiving", of: job), ready = try PathPolicy.child("web-ready", of: job)
        guard let source = try DownloadObject.read(receiving), !source.directory else { throw FMError.invalidData }
        let handle = try FileHandle(forUpdating: receiving)
        defer { try? handle.close() }
        try FileSystemSupport.synchronize(handle, at: receiving, .ordered)
        try handle.close()
        guard try DownloadObject.read(receiving)?.identity == source.identity else { throw FMError.conflict }
        let code = receiving.withUnsafeFileSystemRepresentation { from in ready.withUnsafeFileSystemRepresentation { fm_download_rename_exclusive(from!, $0!) } }
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        try FileSystemSupport.synchronizeDirectory(job)
    }

    public nonisolated static func readyWebDownloadBytes(in job: URL) throws -> Int64? {
        let url = try PathPolicy.child("web-ready", of: job)
        guard let ready = try DownloadObject.read(url) else { return nil }
        guard !ready.directory else { throw FMError.invalidData }
        return ready.bytes
    }

    /// No stream payload is copied. A completed plain spool is already the final
    /// original file; hard links give a group its display names while every source
    /// remains available for retry until the terminal receipt is durable.
    public nonisolated static func stageDownloadOriginals(_ tracks: [OriginalDownloadTrack], in job: URL) throws -> Int64 {
        guard !tracks.isEmpty, tracks.count <= 256, Set(tracks.map(\.index)).count == tracks.count,
              Set(tracks.map { FileNaming.key($0.name) }).count == tracks.count else { throw FMError.invalidData }
        let stage = try PathPolicy.child("originals", of: job), group = tracks.count > 1
        let fm = FileManager.default
        if group {
            if let current = try DownloadObject.read(stage) { guard current.directory else { throw FMError.invalidData } }
            else { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
            let allowed = Set(tracks.map(\.name))
            guard Set(try fm.contentsOfDirectory(atPath: stage.path)).isSubset(of: allowed) else { throw FMError.invalidData }
        }
        var total: Int64 = 0
        for track in tracks {
            try Task.checkCancellation(); try PathPolicy.filename(track.name)
            guard track.index >= 0, track.bytes >= 0, track.bytes <= .max - total else { throw FMError.invalidData }
            let source = try PathPolicy.child("t\(track.index)", of: job)
            let alias = group ? try PathPolicy.child(track.name, of: stage) : stage
            guard let stored = try DownloadObject.read(source), !stored.directory, stored.bytes == track.bytes else { throw FMError.invalidData }
            if let existing = try DownloadObject.read(alias) {
                guard existing.identity == stored.identity else { throw FMError.invalidData }
            } else {
                try fm.linkItem(at: source, to: alias)
                guard try DownloadObject.read(alias)?.identity == stored.identity else { throw FMError.invalidData }
            }
            total += track.bytes
        }
        if group { try FileSystemSupport.synchronizeDirectory(stage) }
        try FileSystemSupport.synchronizeDirectory(job)
        return total
    }
}
