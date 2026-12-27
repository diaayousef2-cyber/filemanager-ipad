import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Files and data entering the library. Everything is encrypted outside the actor into the staging
/// area; a file becomes visible only with its record, in one step.
extension VaultStore {
    /// Encrypts a file into the library. A name already in use receives a numbered suffix.
    @discardableResult
    public func importFile(_ source: URL, name: String? = nil, parent: UUID?, session token: UUID? = nil, committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in }) async throws -> LibraryItem {
        let result = try await importBatch([.file(source, name: name)], parent: parent, session: token, committed: committed, progress: { _, _ in })
        if let failure = result.failures.first { throw FMError.unsupported(failure.message) }
        guard let item = result.items.first else { throw FMError.invalidData }
        return item
    }
    /// Imports many files with a bounded number of journal records. A file that cannot be read
    /// is reported in the result and the rest go on; files that finished before a cancellation
    /// or a lock stay in the library.
    @discardableResult
    public func importFiles(_ sources: [URL], parent: UUID?, session token: UUID? = nil, committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in }, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> VaultImport {
        try await importBatch(sources.map { .file($0) }, parent: parent, session: token, committed: committed, progress: progress)
    }
    @discardableResult public func importSources(_ sources: [VaultImportSource], parent: UUID?, session token: UUID,
                                                committed: @escaping @Sendable ([LibraryItem]) -> Void = { _ in },
                                                progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> VaultImport {
        try await importBatch(sources, parent: parent, session: token, committed: committed, progress: progress)
    }

    private struct Encrypted: Sendable { let size: Int64; let modified: Date?; let created: Date? }
    private struct Outcome: Sendable { let index: Int; let result: Result<Encrypted, Error> }
    /// A few files are encrypted at a time. They are taken in the order of `sources`, so what is in
    /// the library after a cancellation is always the first part of the list, and recorded in
    /// groups of up to 32 files or once a second, each time choosing names against the folder as it is then.
    private func importBatch(_ sources: [VaultImportSource], parent: UUID?, session token: UUID?, committed: @escaping @Sendable ([LibraryItem]) -> Void, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> VaultImport {
        let s = try current(session: token)
        guard s.inventory.isLiveFolder(parent) else { throw FMError.invalidPath }
        let master = s.master
        /// Each file's future record and where its encrypted data is staged.
        let stages = try StagingArea.freshURLs(sources.count)
        let drafts = zip(sources, stages).map { (item: LibraryItem(parent: parent, name: FileNaming.accepted($0.name)), stage: $1) }
        defer { for draft in drafts { try? fm.removeItem(at: draft.stage) } }
        var ready: [(item: LibraryItem, stage: URL)] = [], result = VaultImport()
        var lastCommit = ProcessInfo.processInfo.systemUptime
        func flush() throws {
            guard !ready.isEmpty else { return }
            defer { ready.removeAll() }
            try requireOpen(s)
            guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The folder was deleted while files were being imported.") }
            var names = NameClaims(s.inventory)
            let items = try ready.map { entry -> LibraryItem in
                var item = entry.item
                item.name = try names.claim(item.name, folder: false, in: parent)
                return item
            }
            try commit(InventoryChange(upserts: items), adopting: ready.map { StagedBlob(file: $0.stage, storage: $0.item.storageID) })
            result.items += items
            committed(items)
            lastCommit = ProcessInfo.processInfo.systemUptime
        }
        do {
            try await withThrowingTaskGroup(of: Outcome.self) { group in
                var next = 0, turn = 0, finished: [Int: Result<Encrypted, Error>] = [:]
                // Reading and sealing block. On Swift's shared threads, as few as there are cores, they would hold
                // up the library itself: a listing waited for the whole import.
                let threads = BlockingThreads.at(.userInitiated)
                while turn < sources.count {
                    // Never far ahead of the file whose turn it is: staged data is bounded too.
                    while next < sources.count, next < turn + 4 {
                        let index = next, source = sources[index], stage = drafts[index].stage, id = drafts[index].item.storageID
                        next += 1
                        group.addTask(executorPreference: threads, priority: .userInitiated) {
                            Outcome(index: index, result: Result { try Self.encrypt(source, to: stage, master: master, id: id) })
                        }
                    }
                    // Every file has to answer: one that never did is told of below, not left out in silence.
                    guard let outcome = try await group.next() else { break }
                    finished[outcome.index] = outcome.result
                    while let outcome = finished.removeValue(forKey: turn) {
                        try Task.checkCancellation()
                        try requireOpen(s)
                        switch outcome {
                        case .success(let facts):
                            var item = drafts[turn].item
                            item.size = facts.size
                            // The original's dates travel with it; `added` is the moment of import.
                            if let modified = facts.modified { item.modified = modified }
                            item.created = facts.created ?? item.modified
                            ready.append((item, drafts[turn].stage))
                        case .failure(let error):
                            // A full disk affects every following file: preserve
                            // finished work and return rather than retry every input.
                            if error is CancellationError || FileSystemSupport.outOfSpace(error) { throw error }
                            result.failures.append(ItemFailure(name: drafts[turn].item.name, message: error.localizedDescription))
                        }
                        turn += 1
                        progress(turn, sources.count)
                        if ready.count >= 32 || ProcessInfo.processInfo.systemUptime - lastCommit >= 1 { try flush() }
                    }
                }
            }
            try flush()
            for draft in drafts.dropFirst(result.items.count + result.failures.count) {
                result.failures.append(ItemFailure(name: draft.item.name, message: "This file was not imported. Try again."))
            }
        } catch {
            try? flush() // Keep what finished.
            throw error
        }
        return result
    }
    /// Encrypts one file. Runs off the actor.
    private static func encrypt(_ source: VaultImportSource, to destination: URL, master: SymmetricKey, id: UUID) throws -> Encrypted {
        try Task.checkCancellation()
        func finite(_ date: Date?) -> Date? { date.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } }
        switch source.payload {
        case .file(let url):
            let scoped = FileSystemSupport.beginAccess(url)
            defer { if scoped { FileSystemSupport.endAccess(url) } }
            let values = try? url.freshResourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            try CryptoReader.write(from: url, to: destination, master: master, id: id)
            guard let size = CryptoReader.plainSize(ofEncrypted: try FileSystemSupport.Stamp(destination).length) else { throw FMError.invalidData }
            return Encrypted(size: Int64(size), modified: finite(values?.contentModificationDate), created: finite(values?.creationDate))
        case .memory(let data, let modified, let created):
            try CryptoReader.write(data: data, to: destination, master: master, id: id)
            return Encrypted(size: Int64(data.count), modified: finite(modified), created: finite(created))
        }
    }

    // MARK: Data and streams

    @discardableResult
    public func createText(name: String, text: String, parent: UUID?, uniquing: Bool = false, session token: UUID? = nil) async throws -> LibraryItem {
        _ = try current(session: token)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        return try await importData(Data(text.utf8), name: name, parent: parent, uniquing: uniquing, session: token)
    }
    /// Stores `data` as a new file. With `itemID` the call may be repeated after an interruption: a
    /// file already stored under that identity is returned as it is.
    @discardableResult
    public func importData(_ data: Data, name: String, parent: UUID?, uniquing: Bool = false, itemID: UUID? = nil, session token: UUID? = nil) async throws -> LibraryItem {
        let s = try current(session: token)
        if let id = itemID, let committed = try committedTransfer(id, in: s) { return committed }
        // Refuse a taken name or a missing folder before encrypting anything.
        if uniquing { _ = try uniqueName(name, folder: false, parent: parent) } else { try check(name: name, parent: parent) }
        var item = LibraryItem(id: itemID ?? UUID(), parent: parent, name: name, size: Int64(data.count))
        // Ordinary imports keep separate content revisions; transfer outputs
        // bind their first blob to a stable ID so interrupted finalization
        // remains idempotent.
        if itemID == nil { item.contentID = UUID() }
        return try await store(item, uniquing: uniquing, in: s) { [id = item.storageID] stage, master in
            try CryptoReader.write(data: data, to: stage, master: master, id: id)
        }
    }
    /// Encrypts `length` bytes read in order from `source` into a new library file.
    public func importStream(length: Int64, name: String, parent: UUID?, source: MediaByteSource, itemID: UUID? = nil, session token: UUID? = nil) async throws -> LibraryItem {
        let s = try current(session: token)
        if let id = itemID, let existing = try committedTransfer(id, in: s) {
            guard existing.size == length else { throw FMError.conflict }
            return existing
        }
        try requireDownloadFolder(parent, s)
        try PathPolicy.filename(name)
        guard length >= 0, length <= 1 << 40 else { throw FMError.tooLarge }
        let item = LibraryItem(id: itemID ?? UUID(), parent: parent, name: name, size: length)
        let input = SendableSource(source)
        return try await store(item, uniquing: true, in: s) { [id = item.storageID] stage, master in
            try CryptoReader.write(length: UInt64(length), to: stage, master: master, id: id) { _, amount in try input.source.read(amount) }
        }
    }
    /// Encrypts one new file off the actor and records it, when nothing changed that forbids it.
    private func store(_ item: LibraryItem, uniquing: Bool, in s: Session,
                       encrypt: @escaping @Sendable (URL, SymmetricKey) throws -> Void) async throws -> LibraryItem {
        guard s.inventory[item.id] == nil else { throw FMError.conflict }
        let stage = try StagingArea.freshURL(), master = s.master
        defer { try? fm.removeItem(at: stage) }
        try await BackgroundWork.run { try encrypt(stage, master) }
        try requireOpen(s)
        // The same output may have been stored by another attempt meanwhile.
        if let existing = try committedTransfer(item.id, in: s) {
            guard existing.size == item.size else { throw FMError.conflict }
            return existing
        }
        return try record(item, uniquing: uniquing, data: stage, in: s)
    }
    /// Records a new file whose encrypted data is complete at `data`; it moves into the library.
    func record(_ item: LibraryItem, uniquing: Bool, data: URL, in s: Session) throws -> LibraryItem {
        guard s.inventory[item.id] == nil else { throw FMError.conflict }
        try requireDownloadFolder(item.parent, s)
        var item = item
        if uniquing { item.name = try uniqueName(item.name, folder: false, parent: item.parent) }
        else { try check(name: item.name, parent: item.parent) }
        try commit(InventoryChange(upserts: [item]), adopting: [StagedBlob(file: data, storage: item.storageID)])
        return item
    }
    func requireDownloadFolder(_ parent: UUID?, _ s: Session) throws {
        guard s.inventory.isLiveFolder(parent) else { throw FMError.unsupported("The folder was deleted meanwhile. Choose another folder and try again.") }
    }
}

private final class SendableSource: @unchecked Sendable {
    let source: MediaByteSource
    init(_ source: MediaByteSource) { self.source = source }
}
