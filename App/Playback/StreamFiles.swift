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
    private let folder: UUID?
    private var listings: [UUID?: [String: LibraryItem]] = [:]
    private var open: [(path: String, file: ReaderStreamFile)] = []
    private var closed = false
    init(vault: VaultStore, folder: UUID?) { self.vault = vault; self.folder = folder }
    func open(_ path: [String]) async throws -> StreamFile {
        guard !closed, !path.isEmpty else { throw FMError.locked }
        let key = path.joined(separator: "/")
        if let index = open.firstIndex(where: { $0.path == key }) {
            let entry = open.remove(at: index); open.append(entry); entry.file.retain(); return entry.file
        }
        var parent = folder
        for (index, name) in path.enumerated() {
            let children = try await children(of: parent)
            guard let item = children[name] else { throw FMError.invalidPath }
            if index == path.count - 1 {
                guard !item.folder else { throw FMError.invalidPath }
                let reader = try await vault.reader(for: item.id)
                guard !closed else { await vault.release(reader); throw FMError.locked }
                let file = ReaderStreamFile(reader: reader)
                file.retain()
                open.append((key, file))
                // Keep at most eight readers, never releasing one a response is still reading.
                while open.count > 8, let index = open.firstIndex(where: { !$0.file.inUse }) {
                    let old = open.remove(at: index); await vault.release(old.file.reader)
                }
                return file
            }
            guard item.folder else { throw FMError.invalidPath }
            parent = item.id
        }
        throw FMError.invalidPath
    }
    private func children(of parent: UUID?) async throws -> [String: LibraryItem] {
        if let cached = listings[parent] { return cached }
        let items = try await vault.list(parent: parent)
        var map: [String: LibraryItem] = [:]
        for item in items where map[item.name] == nil { map[item.name] = item }
        if listings.count > 64 { listings.removeAll() }
        listings[parent] = map
        return map
    }
    func close() async {
        closed = true
        for entry in open { await vault.release(entry.file.reader) }
        open.removeAll(); listings.removeAll()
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
            let item = try await vault.item(id)
            return (VaultStreamFiles(vault: vault, folder: item.parent), [item.name])
        }
        return nil
    }
}
