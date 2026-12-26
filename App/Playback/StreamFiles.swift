import Foundation
import FileManagerCore

/// One readable file of a saved stream folder, opened for one response; `close()` ends that use.
protocol StreamFile: AnyObject, Sendable {
    var size: UInt64 { get }
    func read(offset: UInt64, count: Int) throws -> Data
    func close()
}

/// The files of one saved stream folder, addressed by decoded path components.
protocol StreamFiles: Sendable {
    func open(_ path: [String]) async throws -> StreamFile
    func close() async
}

/// A public stream folder on disk. Paths are resolved with `PathPolicy.child`, which refuses
/// symbolic links in every component, and only regular files are served.
final class FolderStreamFiles: StreamFiles {
    let root: URL
    init(root: URL) { self.root = root }
    func open(_ path: [String]) async throws -> StreamFile {
        let url = try PathPolicy.child(path.joined(separator: "/"), of: root)
        let values = try url.freshResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FMError.invalidPath }
        return try HandleStreamFile(url: url)
    }
    func close() async {}
}

final class HandleStreamFile: StreamFile, @unchecked Sendable {
    let size: UInt64
    private let handle: FileHandle
    private let lock = NSLock()
    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = try handle.seekToEnd()
    }
    func read(offset: UInt64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard offset <= size else { throw FMError.invalidData }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
    func close() { lock.lock(); defer { lock.unlock() }; try? handle.close() }
}

/// A stream folder inside the private library: names are looked up in the inventory and
/// file contents are decrypted chunk by chunk in memory. Readers are leased from the vault,
/// kept for a few reuses and released when the server stops or the library locks.
actor VaultStreamFiles: StreamFiles {
    private let vault: VaultStore
    private let source: VaultPlaybackSource
    private struct Entry {
        let path: [String], segment: VaultPlaybackSegment, file: ReaderStreamFile
    }
    private var entries: [Entry] = []
    private var closed = false
    init(vault: VaultStore, source: VaultPlaybackSource) { self.vault = vault; self.source = source }

    func open(_ path: [String]) async throws -> StreamFile {
        try Task.checkCancellation()
        guard !closed else { throw FMError.locked }
        // Pin an existing candidate through the actor hop. Another request must not evict it
        // between inventory validation and handing its descriptor to the HTTP response.
        let candidate = entries.last(where: { $0.path == path })
        candidate?.file.retain()
        let segment: VaultPlaybackSegment
        do { segment = try await vault.playbackSegment(path, from: source, reusing: candidate?.segment) }
        catch { candidate?.file.close(); throw error }
        candidate?.file.close()
        guard !closed, !Task.isCancelled else {
            if candidate?.file.reader !== segment.reader { await vault.release(segment.reader) }
            if Task.isCancelled { throw CancellationError() }
            throw FMError.locked
        }
        let file: ReaderStreamFile
        var discarded: [CryptoReader] = []
        if let i = entries.lastIndex(where: {
            $0.path == path && $0.segment.reader.id == segment.reader.id &&
                ($0.file.reader === segment.reader || (try? $0.file.reader.read(offset: 0, count: 0)) != nil)
        }) {
            // Concurrent first opens of one segment may each arrive with a new lease.
            let current = entries.remove(at: i)
            if current.file.reader !== segment.reader { discarded.append(segment.reader) }
            entries.append(current); file = current.file
        } else {
            file = ReaderStreamFile(reader: segment.reader)
            entries.append(Entry(path: path, segment: segment, file: file))
        }
        file.retain()
        while entries.count > 8, let i = entries.firstIndex(where: { !$0.file.inUse }) {
            discarded.append(entries.remove(at: i).file.reader)
        }
        for reader in discarded { await vault.release(reader) }
        guard !closed, !Task.isCancelled else {
            file.close()
            if Task.isCancelled { throw CancellationError() }
            throw FMError.locked
        }
        return file
    }
    func close() async {
        closed = true
        let retired = entries; entries.removeAll()
        for entry in retired { await vault.release(entry.file.reader) }
    }
}

final class ReaderStreamFile: StreamFile, @unchecked Sendable {
    let reader: CryptoReader
    var size: UInt64 { reader.size }
    private let lock = NSLock()
    private var users = 0
    init(reader: CryptoReader) { self.reader = reader }
    func retain() { lock.lock(); users += 1; lock.unlock() }
    var inUse: Bool { lock.lock(); defer { lock.unlock() }; return users > 0 }
    func read(offset: UInt64, count: Int) throws -> Data { try reader.read(offset: offset, count: count) }
    func close() { lock.lock(); users = max(0, users - 1); lock.unlock() }
}

/// Saved adaptive streams: `Name-offline/Play.m3u8` with relative segment and key paths.
enum SavedStream {
    /// True for an HLS playlist or DASH manifest the app serves over loopback instead of a
    /// file URL (AVFoundation plays HLS only over HTTP; VLC reads private DASH folders this way).
    static func isPlaylist(_ name: String) -> Bool {
        ["m3u8", "m3u", "mpd"].contains((name as NSString).pathExtension.lowercased())
    }
    /// The files and entry path for a playlist being opened, public or private.
    static func source(for file: OpenFile, vault: VaultStore) async throws -> (StreamFiles, [String])? {
        guard isPlaylist(file.entry.name) else { return nil }
        if let url = file.url, url.isFileURL {
            return (FolderStreamFiles(root: url.deletingLastPathComponent()), [url.lastPathComponent])
        }
        if let id = file.entry.vaultID {
            guard let reader = file.reader else { throw FMError.locked }
            let source = try await vault.playbackSource(for: id, using: reader)
            return (VaultStreamFiles(vault: vault, source: source), [source.name])
        }
        return nil
    }
}
