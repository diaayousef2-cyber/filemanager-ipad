import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Public files are encrypted into the private library.
///
/// A file is encrypted into the crossing's own folder, read back, and moves into the library together
/// with its record. Only then is the public original of a move removed, and only while it is provably
/// still the file that was encrypted.
extension VaultStore {
    /// What proves that an encrypted copy holds the bytes of its source: every record authenticated
    /// after writing, and the source did not change from before the first read to after the last.
    private struct Proof: Sendable { let source: FileSystemSupport.Stamp; let copy: FileSystemSupport.Stamp }

    /// Captured at the publishing mutation, not by rereading records after an await.
    /// Like the rest of private Undo, these records are in memory for the current unlock only.
    struct CrossingUndo {
        var added: [Int: LibraryItem] = [:]
        var displaced: [Int: LibraryItem] = [:]
    }

    func runIntoVault(_ run: CrossingRun, _ s: Session) async throws -> CrossingResult {
        let plan = run.plan
        guard s.inventory.isLiveFolder(plan.parent) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        var result = CrossingResult()
        for group in Self.groups(plan, journal: run.journal) {
            try Task.checkCancellation()
            try requireOpen(s)
            run.current(plan.nodes[group[0]].name)
            // Already in the library before an interruption: with its record, or one step before it.
            var arrived: [Int] = [], fresh: [Int] = [], proofs: [Int: Proof] = [:]
            for index in group {
                guard let target = plan.nodes[index].target else { continue }
                let blob = Self.blob(target, in: s.directory)
                if s.inventory[target] != nil { arrived.append(index); continue }
                do {
                    try CryptoReader(url: blob, master: s.master, expectedID: target).revoke()
                    arrived.append(index)
                } catch let error where FileSystemSupport.isMissing(error) { fresh.append(index) }
                catch let error where KeyDerivation.isDamage(error) {
                    // A damaged copy makes room for a new one, but only while there is a source to make it from.
                    if let path = plan.nodes[index].source, try FileSystemSupport.Stamp.existing(plan.source(path, in: run.publicRoot)) != nil {
                        try FileSystemSupport.remove(blob)
                    }
                    fresh.append(index)
                }
            }
            if !fresh.isEmpty {
                let lease = lease(s)
                defer { retire(lease) }
                let outcomes = try await Self.each(fresh) { index in try Self.encryptNode(index, run: run, lease: lease) }
                try requireOpen(s)
                for (index, outcome) in outcomes {
                    switch outcome {
                    case .success(let proof): proofs[index] = proof; arrived.append(index)
                    case .failure(let error):
                        try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
                        run.finished(index); run.publish(force: true)
                    }
                }
            }
            guard !arrived.isEmpty else { continue }
            try run.hit("commit")
            try recordArrivals(arrived.filter { plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }, plan: plan, folder: run.folder, s: s)
            try run.hit("committed")
            try await finishArrivals(arrived, proofs: proofs, run: run, s: s, result: &result)
        }
        try requireOpen(s)
        // Folders that hold nothing (or only failed files) still arrive.
        let folders = plan.nodes.indices.filter { plan.nodes[$0].folder && plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }
        if !folders.isEmpty { try recordArrivals(folders, plan: plan, folder: run.folder, s: s) }
        if !plan.copy {
            // Source folders are removed once they hold nothing but what a Mac leaves behind.
            for node in plan.nodes.reversed() where node.folder {
                guard let path = node.source, let url = try? PathPolicy.child(path, of: run.publicRoot),
                      node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(url) else { continue }
                guard Self.publicMetadataMatches(node, url: url) else {
                    result.failures.append(ItemFailure(name: node.name, message: "Folder metadata changed or could not be verified; the original folder was kept."))
                    continue
                }
                if Self.removeIfEmpty(url), node.parent == nil { result.removedSources.append(path) }
            }
        }
        if plan.copy {
            for node in plan.nodes where node.folder && node.metadataCaptured != true {
                result.failures.append(ItemFailure(name: node.name, message: node.metadataIssue ?? "Folder metadata could not be verified."))
            }
        }
        for node in plan.nodes where node.parent == nil {
            if let target = node.target, s.inventory[target] != nil { result.vaultItems.append(target) }
        }
        result.failures = Self.journaledFailures(run) + result.failures
        addReceipts(run, s, to: &result)
        return result
    }
    /// Only what this crossing made: another window's later edit, move or addition stops Undo.
    private func addReceipts(_ run: CrossingRun, _ s: Session, to result: inout CrossingResult) {
        let plan = run.plan
        guard let saved = s.crossingUndo[plan.id], !saved.added.isEmpty else { return }
        // After a lock/restart there is no immutable publication for an earlier arrival.
        // Do not claim an incomplete tree, but keep Undo for independently witnessed roots.
        // A merge boundary belongs to another operation and is never an Undo root itself.
        var roots = [Int](repeating: -1, count: plan.nodes.count), unproven = Set<Int>()
        for (index, node) in plan.nodes.enumerated() where node.merges != true {
            let root = node.parent.map { roots[$0] }.flatMap { $0 < 0 ? nil : $0 } ?? index
            roots[index] = root
            if saved.added[index] == nil,
               run.journal.state.done.contains(index) || node.target.map({ s.inventory[$0] != nil }) == true {
                unproven.insert(root)
            }
        }
        var children: [Int: VaultUndoChildren] = [:]
        // Children come after their folder. Their original records form its original subtree receipt.
        for (index, node) in plan.nodes.enumerated().reversed() where roots[index] >= 0 && !unproven.contains(roots[index]) {
            guard let item = saved.added[index] else { continue }
            let receipt = node.folder ? (children.removeValue(forKey: index) ?? .init()).finished(root: item, session: s.albumSession) : VaultUndoReceipt(published: item, session: s.albumSession)
            if let above = node.parent, plan.nodes[above].merges != true { children[above, default: .init()].append(receipt) }
            else { result.added.append(receipt) }
            if let old = saved.displaced[index] { result.displaced.append(VaultUndoReceipt(published: old, session: s.albumSession)) }
        }
    }

    /// Encrypts one public file into the crossing's folder, continuing from its last checkpoint, and
    /// reads the result back. Runs outside the actor; the library's lock takes its keys.
    private static func encryptNode(_ index: Int, run: CrossingRun, lease: KeyLease) throws -> Proof {
        let node = run.plan.nodes[index], journal = run.journal
        guard let target = node.target, let path = node.source else { throw CrossingItemError.sourceMissing }
        run.current(node.name)
        let source = try run.plan.source(path, in: run.publicRoot)
        guard let stamp = try? FileSystemSupport.Stamp(source) else { throw CrossingItemError.sourceMissing }
        guard node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source) else { throw CrossingItemError.sourceChanged }
        let size = Int64(stamp.length)
        guard size <= 1 << 40 else { throw FMError.tooLarge }
        let expected = journal.changed(index) ?? (node.size, node.modified)
        if size != expected.size || !sameDate(stamp.modified, expected.modified) {
            // Edited since it was planned (or since the last attempt): start this file again.
            try journal.append([.init(kind: .changed, node: index, value: size, date: stamp.modified)])
            run.changed(index, from: expected.size, to: size)
        }
        let partial = crossingBlob(target, in: run.folder)
        if size > 0 {
            let (writer, checkpoint) = try openWriter(partial, keys: CryptoBlobKeys(id: target, master: try lease.master()), size: UInt64(size), durable: journal.bytes(index))
            try lease.hold(writer) { try encrypt(source, with: writer, from: checkpoint, node: index, run: run) }
        } else {
            try? FileManager.default.removeItem(at: partial)
            try CryptoReader.write(data: Data(), to: partial, master: try lease.master(), id: target)
        }
        // Every record must open before the file may stand in for its source.
        try lease.read(partial, id: target) { reader in
            guard reader.size == UInt64(size) else { throw FMError.invalidData }
            try reader.authenticate()
        }
        let after = try FileSystemSupport.Stamp(source)
        // Other apps' folders fetch a file when it is read, which touches its attributes.
        guard after == stamp || run.plan.origin != nil && after.length == stamp.length && after.modified == stamp.modified else { throw CrossingItemError.sourceChanged }
        return Proof(source: stamp, copy: try FileSystemSupport.Stamp(partial))
    }
    private static func encrypt(_ source: URL, with writer: CryptoBlobWriter, from checkpoint: Int, node index: Int, run: CrossingRun) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let chunk = CryptoBlobWriter.chunkSize
        // Authenticate each saved chunk AND compare it with the current
        // source. Same-size/same-date external edits must not make a hybrid file.
        var first = 0
        while first < checkpoint {
            try Task.checkCancellation()
            guard let saved = try writer.read(chunk: first), try BoundedIO.readUpTo(input, count: saved.count) == saved else { break }
            first += 1
        }
        run.advance(node: index, to: Int64(first) * Int64(chunk))
        try input.seek(toOffset: UInt64(first) * UInt64(chunk))
        var sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
        try RecordPipeline.run(from: UInt64(first), count: UInt64(writer.chunks), produce: { range in
            let plain = try range.map { index -> Data in
                let length = writer.length(of: Int(index)), piece = try BoundedIO.readUpTo(input, count: length)
                guard piece.count == length else { throw CrossingItemError.sourceChanged }
                return piece
            }
            return try Parallel.map(plain.count) { try writer.seal(chunk: Int(range.lowerBound) + $0, plain[$0]) }
        }, consume: { position, record in
            let next = Int(position) + 1
            try writer.store(chunk: next - 1, record)
            run.advance(node: index, to: min(Int64(next) * Int64(chunk), Int64(writer.size)))
            try run.hit("chunk")
            sinceCheckpoint += 1
            if next < writer.chunks, sinceCheckpoint >= checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                try writer.synchronize()
                try run.hit("checkpoint")
                try run.journal.append([.init(kind: .bytes, node: index, value: Int64(next) * Int64(chunk))])
                sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
            }
        })
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw CrossingItemError.sourceChanged }
        try writer.synchronize()
    }
    /// The partial file of a big file, reopened at its last durable checkpoint when that checkpoint
    /// still reads back, or started again.
    private static func openWriter(_ url: URL, keys: CryptoBlobKeys, size: UInt64, durable: Int64) throws -> (writer: CryptoBlobWriter, resumeAt: Int) {
        let resume = Int(max(0, durable) / Int64(CryptoBlobWriter.chunkSize))
        if resume > 0, FileManager.default.fileExists(atPath: url.path), let writer = try? CryptoBlobWriter(url: url, keys: keys, size: size, create: false) {
            if resume <= writer.chunks { return (writer, resume) }
            writer.revoke()
        }
        return (try CryptoBlobWriter(url: url, keys: keys, size: size, create: true), 0)
    }
    static func crossingBlob(_ target: UUID, in folder: URL) -> URL { folder.appendingPathComponent(target.uuidString.lowercased() + ".dat") }

    /// Records arrived nodes (files whose data is complete, and folders) with the folders above them,
    /// in one change; data still in the crossing's folder moves into the library with it. Top-level
    /// names are made unique against the destination. With `anywhere` (salvage), a destination that is
    /// gone is replaced by the top level.
    func recordArrivals(_ indices: [Int], plan: CrossingPlan, folder: URL, s: Session, anywhere: Bool = false) throws {
        guard !indices.isEmpty else { return }
        let inventory = s.inventory
        let destination = anywhere && !inventory.isLiveFolder(plan.parent) ? nil : plan.parent
        guard inventory.isLiveFolder(destination) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        var upserts: [LibraryItem] = [], planned = Set<UUID>(), replaced = Set<UUID>(), names = NameClaims(inventory), staged: [StagedBlob] = []
        var witnessed = CrossingUndo()
        /// The folder a node goes into. One that was there before may have been deleted meanwhile.
        func home(of index: Int) throws -> UUID? {
            guard let above = plan.nodes[index].parent else { return destination }
            guard plan.nodes[above].merges == true else { try place(above); return plan.nodes[above].target }
            if inventory.isLiveFolder(plan.nodes[above].target) { return plan.nodes[above].target }
            guard anywhere else { throw FMError.unsupported("The folder “\(plan.nodes[above].name)” is no longer in the private library.") }
            return destination
        }
        func place(_ index: Int) throws {
            let node = plan.nodes[index]
            guard let target = node.target, inventory[target] == nil, !planned.contains(target) else { return }
            let parent = try home(of: index)
            var item = LibraryItem(id: target, parent: parent, name: node.name, folder: node.folder)
            if let old = node.replaces?.item, var previous = inventory[old], previous.parent == parent, previous.storageID == node.replaces?.storage,
               inventory.isVisible(old), inventory.owner(ofName: FileNaming.key(node.name), in: parent) == old, replaced.insert(old).inserted {
                // Exactly the file that was there when Replace was chosen, in the same change.
                item.name = previous.name
                previous.trashed = s.removalDate(); upserts.append(previous)
                if !anywhere { witnessed.displaced[index] = previous }
            } else { item.name = try names.claim(node.name, folder: node.folder, in: parent) }
            func finite(_ date: Date?) -> Date? { date.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } }
            if let modified = finite(node.modified) { item.modified = modified }
            item.created = finite(node.created) ?? item.modified
            item.thumbnail = node.thumbnailData.flatMap(ThumbnailChoice.init(encoded:))
            item.annotation = node.annotation
            if !node.folder {
                var data = Self.blob(target, in: s.directory)
                if try FileSystemSupport.Stamp.existing(data) == nil {
                    data = Self.crossingBlob(target, in: folder)
                    staged.append(StagedBlob(file: data, storage: target))
                }
                let reader = try CryptoReader(url: data, master: s.master, expectedID: target)
                item.size = Int64(reader.size); reader.revoke()
            }
            planned.insert(target); upserts.append(item)
            if !anywhere { witnessed.added[index] = item }
        }
        for index in indices { try place(index) }
        try commit(InventoryChange(upserts: upserts), adopting: staged)
        if !witnessed.added.isEmpty {
            // A second attempt must not rewrite the evidence of an earlier publication.
            s.crossingUndo[plan.id, default: .init()].added.merge(witnessed.added) { first, _ in first }
            s.crossingUndo[plan.id, default: .init()].displaced.merge(witnessed.displaced) { first, _ in first }
        }
    }

    /// After their records are durable: a move removes each source that is still the file that
    /// was encrypted; then the nodes are marked done.
    private func finishArrivals(_ indices: [Int], proofs: [Int: Proof], run: CrossingRun, s: Session, result: inout CrossingResult) async throws {
        let plan = run.plan
        var records: [CrossingJournal.Record] = [], emptied = Set<URL>()
        for index in indices {
            let node = plan.nodes[index]
            guard let target = node.target, s.inventory[target] != nil else { continue }
            func refuse(_ text: String) { records.append(.init(kind: .failed, node: index, text: text)) }
            if node.metadataCaptured != true {
                refuse((node.metadataIssue ?? "Item metadata could not be verified.") + (plan.copy ? " Media was copied." : " Media was copied and the original was kept."))
            } else if !plan.copy, let path = node.source, case let source = try PathPolicy.child(path, of: run.publicRoot),
                      let stamp = try FileSystemSupport.Stamp.existing(source) {
                if node.publicIdentity != nil, node.publicIdentity != PublicFileIdentity.read(source) {
                    refuse("A different original now occupies this path and was kept.")
                } else {
                    try run.hit("removeSource")
                    if try await provesSource(index, proofs[index], source: source, stamp: stamp, target: target, run: run, s: s),
                       // Checked again after any suspension and immediately before deletion.
                       // A new item at an old path, or modified source, is never retired.
                       try FileSystemSupport.Stamp.existing(source) == stamp,
                       node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source),
                       Self.publicMetadataMatches(node, url: source), s.inventory[target]?.storageID == target {
                        do {
                            try FileSystemSupport.remove(source)
                            emptied.insert(source.deletingLastPathComponent())
                            if node.parent == nil { result.removedSources.append(path) }
                            records.append(.init(kind: .done, node: index))
                        } catch { refuse("Copied into the private library, but the original could not be removed.") }
                    } else { refuse("The original no longer matched the authenticated copy and was kept.") }
                }
            } else { records.append(.init(kind: .done, node: index)) }
            run.finished(index)
        }
        for folder in emptied { try FileSystemSupport.synchronizeDirectory(folder) }
        try run.hit("done")
        try run.journal.append(records)
        run.publish(force: false)
    }
    /// The library's copy holds exactly the source's current bytes. Within one run the proof from
    /// encrypting is enough, as long as neither file changed since (the attribute time shows any
    /// write); after an interruption both are read and compared.
    private func provesSource(_ index: Int, _ proof: Proof?, source: URL, stamp: FileSystemSupport.Stamp, target: UUID, run: CrossingRun, s: Session) async throws -> Bool {
        let blob = Self.blob(target, in: s.directory), blobStamp = try FileSystemSupport.Stamp(blob)
        if FileSystemSupport.Stamp.showsEveryWrite, let proof, proof.source == stamp, blobStamp.sameContent(as: proof.copy) { return true }
        run.current("Verifying " + run.plan.nodes[index].name)
        let lease = lease(s)
        defer { retire(lease) }
        let matches = try await BackgroundWork.run { try Self.matchPlaintext(source, stamp: stamp, to: blob, id: target, lease: lease) }
        try requireOpen(s)
        return matches && (try? FileSystemSupport.Stamp(blob)) == blobStamp
    }

    /// Compare the current public bytes with the authenticated vault copy in bounded
    /// chunks. This is deliberately required before irreversible source retirement.
    static func matchPlaintext(_ source: URL, stamp: FileSystemSupport.Stamp, to blob: URL, id: UUID, lease: KeyLease) throws -> Bool {
        struct Different: Error {}
        guard try FileSystemSupport.Stamp(source) == stamp else { return false }
        let blobStamp = try FileSystemSupport.Stamp(blob)
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let equal = try lease.read(blob, id: id) { reader -> Bool in
            guard reader.size == stamp.length else { return false }
            do { try reader.forEachRecord { _, plain in guard try BoundedIO.readUpTo(handle, count: plain.count) == plain else { throw Different() } } }
            catch is Different { return false }
            return (try handle.read(upToCount: 1) ?? Data()).isEmpty
        }
        return try equal && FileSystemSupport.Stamp(source) == stamp && FileSystemSupport.Stamp(blob) == blobStamp
    }
}
