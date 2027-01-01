import Foundation
import FileManagerCore

/// Where a direct download writes: 1 MiB blocks at their place (random order with byte
/// ranges), or in order when the server cannot send ranges.
protocol BlockStore: AnyObject, Sendable {
    var publicIdentity: PublicFileIdentity? { get }
    /// Writes a whole block (the last block of a file may be shorter).
    func write(block: Int, _ data: Data) throws
    /// The first `length` bytes of a written block, for checking that the remote file did not change.
    func read(block: Int, length: Int) throws -> Data?
    func synchronize() throws
    func close()
}

extension BlockStore { var publicIdentity: PublicFileIdentity? { nil } }

/// Do not turn a saved map into a zero-filled sparse file after a move,
/// replacement or truncation. The user can explicitly restart without reusing it.
struct MissingDownloadPayload: LocalizedError {
    var errorDescription: String? { "The stored partial file couldn’t be verified. It was not changed. Restart to download a fresh copy." }
}

final class PlainBlockStore: BlockStore, @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    let publicIdentity: PublicFileIdentity?
    init(url: URL, resuming checkpoint: FileCheckpoint? = nil) throws {
        try checkpoint?.requirePublicPayload(at: url)
        if checkpoint == nil, !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        let opened = try FileHandle(forUpdating: url)
        do {
            try checkpoint?.requirePublicPayload(at: url)
            if let checkpoint, try opened.seekToEnd() < UInt64(checkpoint.claimedExtent) { throw MissingDownloadPayload() }
        } catch { try? opened.close(); throw error }
        publicIdentity = PublicFileIdentity.read(url)
        handle = opened
    }
    func write(block: Int, _ data: Data) throws {
        try lock.withLock {
            guard let handle else { throw CancellationError() }
            try handle.seek(toOffset: UInt64(block) * UInt64(BlockMap.size))
            try handle.write(contentsOf: data)
        }
    }
    func read(block: Int, length: Int) throws -> Data? {
        try lock.withLock {
            guard let handle else { throw CancellationError() }
            try handle.seek(toOffset: UInt64(block) * UInt64(BlockMap.size))
            let data = try handle.read(upToCount: length)
            return data?.count == length ? data : nil
        }
    }
    func synchronize() throws {
        try lock.withLock { guard let handle else { throw CancellationError() }; try handle.synchronize() }
    }
    func close() { lock.withLock { try? handle?.close(); handle = nil } }
}

/// A private download of known length, written in place as an encrypted library file.
final class VaultBlockStore: BlockStore, @unchecked Sendable {
    let writer: CryptoBlobWriter
    init(writer: CryptoBlobWriter) { self.writer = writer }
    func write(block: Int, _ data: Data) throws { try writer.write(chunk: block, data) }
    func read(block: Int, length: Int) throws -> Data? { try writer.read(chunk: block).flatMap { $0.count >= length ? $0.prefix(length) : nil } }
    func synchronize() throws { try writer.synchronize() }
    func close() { writer.revoke() }
}

/// A download of unknown length, written in order to a spool (plain or sealed).
final class SpoolBlockStore: BlockStore, @unchecked Sendable {
    let spool: TransferSpool
    let publicIdentity: PublicFileIdentity?
    init(spool: TransferSpool, publicIdentity: PublicFileIdentity? = nil) { self.spool = spool; self.publicIdentity = publicIdentity }
    func write(block: Int, _ data: Data) throws {
        guard Int64(block) * BlockMap.size == spool.length else { throw FMError.invalidData }
        try spool.append(data)
    }
    private var replay: MediaByteSource?
    private var replayBlock = 0
    func read(block: Int, length: Int) throws -> Data? {
        if replay == nil || block < replayBlock { replay = try spool.reader(); replayBlock = 0 }
        guard let replay else { return nil }
        while replayBlock < block {
            guard try replay.read(Int(BlockMap.size)).count == Int(BlockMap.size) else { return nil }
            replayBlock += 1
        }
        let bytes = try replay.read(length); replayBlock += 1
        if length < Int(BlockMap.size) { self.replay = nil } // Not at a block's start any more.
        return bytes.count == length ? bytes : nil
    }
    func synchronize() throws { _ = try spool.commit() }
    func close() { spool.close() }
}
