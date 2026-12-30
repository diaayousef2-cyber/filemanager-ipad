import Foundation
import FileManagerCore

/// What a direct download keeps between runs (memory, plus a checkpoint file or sealed state).
struct FileCheckpoint: Codable, Sendable {
    var url: URL
    var total: Int64?
    var ranges = false
    var etag: String?
    var modified: String?
    /// The server's clock when it gave `modified`.
    var date: String?
    var blocks: BlockMap?
    /// How much of a block that is not finished is written, by block: a stop costs no bytes.
    var tails: [Int: Int]?
    /// Bytes written in order (unknown length).
    var sequential: Int64 = 0
    /// The host refuses range requests (403/400 for any `Range`): every request asks for the
    /// whole file; on resume its retained bytes are compared before any new gaps can be published.
    var rangesRefused: Bool?
    var name: String
    var mime: String?
    /// Names never prove that an on-disk block map still describes this file.
    var publicPayloadID: PublicFileIdentity?
    /// The person gave a new address (or a mirror took over): what is saved is compared with it first.
    var relinked: Bool?
    /// Other addresses of the same file, tried when this one stops working.
    var mirrors: [URL]?
    /// What the finished file must add up to, from the person or the server.
    var checksum: ChecksumClaim?

    init(url: URL, name: String) { self.url = url; self.name = name }

    var entity: RemoteEntity {
        get { RemoteEntity(total: total, etag: etag, modified: modified, date: date) }
        set { etag = newValue.etag; modified = newValue.modified; date = newValue.date }
    }
    var strong: Bool { DownloadPolicy.strongETag(etag) != nil }
    /// Continues with another address of the same file.
    mutating func relink(_ address: URL) {
        guard address != url else { return }
        url = address
        if done > 0 || tails?.isEmpty == false { relinked = true }
        rangesRefused = nil
    }

    /// Highest byte the map claims exists, not merely the count of downloaded bytes.
    var claimedExtent: Int64 {
        guard let blocks, let total else { return max(0, sequential) }
        var extent = blocks.lastPresent.map { max(0, min(total, Int64($0 + 1) * BlockMap.size)) } ?? 0
        if let tails {
            for (index, count) in tails where validTail(index, count, in: blocks) {
                extent = max(extent, Int64(index) * BlockMap.size + Int64(count))
            }
        }
        return extent
    }
    func requirePublicPayload(at url: URL) throws {
        guard let expected = publicPayloadID, let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              PublicFileIdentity.read(url) == expected,
              let size = attrs[.size] as? NSNumber, size.int64Value >= claimedExtent else { throw MissingDownloadPayload() }
    }
    var complete: Bool {
        guard let total, (0...DownloadPolicy.maximum).contains(total) else { return false }
        if let blocks { return blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size) && blocks.complete }
        return sequential == total
    }
    var done: Int64 {
        if let blocks, let total {
            guard (0...DownloadPolicy.maximum).contains(total), blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size) else { return 0 }
            var bytes = Int64(blocks.done) * BlockMap.size
            if blocks.count > 0, blocks.contains(blocks.count - 1) { bytes -= Int64(blocks.count) * BlockMap.size - total }
            return max(0, bytes)
        }
        return (0...DownloadPolicy.maximum).contains(sequential) ? sequential : 0
    }
    /// Checkpoints can be displayed before a transfer has normalized them. Never sum raw
    /// decoded integers. Each counted prefix belongs to a distinct, incomplete, in-bounds block.
    var saved: Int64 {
        guard let tails, let blocks, let total, (0...DownloadPolicy.maximum).contains(total),
              blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size) else { return done }
        return tails.reduce(into: done) { bytes, tail in
            if validTail(tail.key, tail.value, in: blocks) { bytes += Int64(tail.value) }
        }
    }

    /// The length of block `index`, nil outside the file.
    func length(of index: Int) -> Int? {
        guard index >= 0, index <= Int(DownloadPolicy.maximum / BlockMap.size) else { return nil }
        guard let total else { return Int(BlockMap.size) }
        guard (0...DownloadPolicy.maximum).contains(total) else { return nil }
        let start = Int64(index) * BlockMap.size
        guard start < total else { return nil }
        return Int(min(BlockMap.size, total - start))
    }
    private func validTail(_ index: Int, _ count: Int, in blocks: BlockMap) -> Bool {
        index >= 0 && index < blocks.count && count > 0 && !blocks.contains(index)
            && length(of: index).map { count < $0 } == true
    }
    /// Drops parts that cannot be right (a checkpoint is read back from storage).
    mutating func tidyTails() {
        guard let blocks else { tails = nil; return }
        tails = tails?.filter { validTail($0.key, $0.value, in: blocks) }
        if tails?.isEmpty == true { tails = nil }
    }
}
