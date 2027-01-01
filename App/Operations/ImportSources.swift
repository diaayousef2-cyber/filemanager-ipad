import Darwin
import Foundation
import FileManagerCore

/// An import or drag belongs to the library in which it began. Entering the private
/// library changes mode without changing epoch; locking changes epoch even if the
/// same passcode is used again. Ordinary navigation within a library changes neither.
struct FileInteractionSession: Equatable, Sendable {
    let epoch: UUID
    let privateMode: Bool
}

/// Only Files’ asCopy results and the item provider’s private staging copies
/// may be consumed. Bind cleanup to those exact objects, not to names that
/// may have acquired a new occupant while a conflict sheet was open.
struct DisposableImports {
    private(set) var sources: [URL: PublicFileIdentity] = [:]
    private var containers: [URL: PublicFileIdentity] = [:]
    /// Copies that are links, also to nothing. Only the link itself is ever removed.
    private var links: [URL] = []
    init(_ urls: [URL], cleanup: [URL], excluded: [URL]) {
        guard !cleanup.isEmpty else { return }
        func key(_ url: URL) -> [String] { url.standardizedFileURL.resolvingSymlinksInPath().pathComponents }
        let fm = FileManager.default
        let allowed = ([fm.temporaryDirectory] + fm.urls(for: .documentDirectory, in: .userDomainMask).map { $0.appendingPathComponent("Inbox") }).map(key)
        let protected = excluded.map(key)
        let owned = Set(cleanup.map { $0.standardizedFileURL })
        func safe(_ url: URL) -> Bool {
            let parts = key(url)
            return allowed.contains { parts.count > $0.count && parts.starts(with: $0) }
                && !protected.contains { parts.starts(with: $0) || $0.starts(with: parts) }
        }
        for source in urls {
            let slot = source.deletingLastPathComponent()
            let ownsSource = owned.contains(source.standardizedFileURL)
            guard ownsSource || owned.contains(slot.standardizedFileURL), safe(source) else { continue }
            if Self.isLink(source), safe(slot) { links.append(source) }
            else if let id = PublicFileIdentity.read(source) { sources[source] = id }
            else { continue }
            if !ownsSource, safe(slot), let container = PublicFileIdentity.read(slot) { containers[slot] = container }
        }
    }
    private static func isLink(_ url: URL) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil }
    func discard() {
        for url in links where Self.isLink(url) { try? FileManager.default.removeItem(at: url) }
        for (url, expected) in sources where PublicFileIdentity.read(url) == expected { try? FileManager.default.removeItem(at: url) }
        // rmdir removes only an empty private envelope. Never recurse into an
        // unexpected file supplied after the import.
        for (slot, id) in containers where PublicFileIdentity.read(slot) == id {
            _ = slot.withUnsafeFileSystemRepresentation { $0.map { Darwin.rmdir($0) } }
        }
    }
}

/// Only roots actually committed by this job may become its Undo. Complete folder
/// witnesses are retained as one root value, not an array of descendant records.
final class ImportReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var roots: [VaultUndoReceipt] = [], publications: [PublicPublication] = []
    func vaultBatch(_ batch: [FileManagerCore.LibraryItem], session: UUID) {
        lock.withLock { roots.append(contentsOf: batch.map { .init(published: $0, session: session) }) }
    }
    func folder(_ value: VaultUndoReceipt) { lock.withLock { roots.append(value) } }
    func published(_ value: PublicPublication) { lock.withLock { publications.append(value) } }
    func snapshot() -> (vault: [VaultUndoReceipt], files: [PublicPublication]) { lock.withLock { (roots, publications) } }
}

/// A single directory, including partial commits before cancellation. Batches may arrive on
/// the vault actor; the owner finishes the receipt once the awaited child imports have returned.
final class ImportChildReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var children = VaultUndoChildren()
    func folder(_ child: VaultUndoReceipt) { lock.withLock { children.append(child) } }
    func files(_ rows: [FileManagerCore.LibraryItem], session: UUID) {
        lock.withLock { for row in rows { children.append(.init(published: row, session: session)) } }
    }
    func finish(_ root: FileManagerCore.LibraryItem, session: UUID) -> VaultUndoReceipt {
        lock.withLock { children.finish(root: root, session: session) }
    }
}
