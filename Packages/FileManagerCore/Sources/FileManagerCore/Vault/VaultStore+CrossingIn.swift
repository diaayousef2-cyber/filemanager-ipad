import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Public files are encrypted into the private library.
extension VaultStore {
    private func runIntoVault(_ run: CrossingRun, _ s: Session) async throws -> CrossingResult {
        let plan = run.plan, fm = FileManager.default
        guard s.inventory.isLiveFolder(plan.parent) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        var arrived: [Int] = [], lastFlush = ProcessInfo.processInfo.systemUptime
        var result = CrossingResult()
        func flush() async throws {
            guard !arrived.isEmpty else { return }
            guard session === s else { throw FMError.locked }
            try run.hit("commit")
            try recordArrivals(arrived.filter { plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }, plan: plan, s: s)
            try run.hit("committed")
            try await finishArrivals(arrived, run: run, s: s, result: &result)
            arrived.removeAll(); lastFlush = ProcessInfo.processInfo.systemUptime
        }
        for (index, node) in plan.nodes.enumerated() where !node.folder {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            if run.journal.state.done.contains(index) || run.journal.state.failed[index] != nil { continue }
            guard let target = node.target, let path = node.source else { continue }
            run.current(node.name)
            if s.inventory[target] != nil || fm.fileExists(atPath: Self.blob(target, in: s.directory).path) {
                // Recorded, or moved into the library just before an interruption.
                let blob = Self.blob(target, in: s.directory)
                let master = s.master
                let valid = try await BackgroundWork.run { try Self.completeBlob(blob, master: master, id: target) }
                guard session === s else { throw FMError.locked }
                try Task.checkCancellation()
                guard valid, s.inventory[target].map({ $0.storageID == target }) ?? true else { throw FMError.invalidData }
                arrived.append(index)
            } else {
                do {
                    try await encryptNode(index, node: node, target: target, path: path, run: run, s: s)
                    arrived.append(index)
                } catch let error where Self.itemProblem(error) {
                    try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
                    run.finished(index); run.publish(force: true)
                    continue
                }
            }
            if arrived.count >= Self.crossingBatch || ProcessInfo.processInfo.systemUptime - lastFlush >= 1 || node.size >= 16 * 1_048_576 { try await flush() }
        }
        try await flush()
        guard session === s else { throw FMError.locked }
        // Folders that hold nothing (or only failed files) still arrive.
        let folders = plan.nodes.indices.filter { plan.nodes[$0].folder && plan.nodes[$0].target.map { s.inventory[$0] == nil } ?? false }
        if !folders.isEmpty { try recordArrivals(folders, plan: plan, s: s) }
        if !plan.copy {
            // Source folders are removed once they hold nothing but what a computer leaves behind.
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
        return result
    }

    /// Encrypts one public file into the crossing's folder, continuing from its last checkpoint,
    /// verifies every record, then moves it into the library (a rename; recorded at the next flush).
    private func encryptNode(_ index: Int, node: CrossingPlan.Node, target: UUID, path: String, run: CrossingRun, s: Session) async throws {
        let fm = FileManager.default
        let source = try PathPolicy.child(path, of: run.publicRoot)
        guard let attributes = try? fm.attributesOfItem(atPath: source.path), attributes[.type] as? FileAttributeType == .typeRegular else {
            throw CrossingItemError.sourceMissing
        }
        guard node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source) else {
            throw CrossingItemError.sourceChanged
        }
        let stamp = try FileSystemSupport.Stamp(source)
        let size = Int64(stamp.length), modified = stamp.modified
        guard size <= 1 << 40 else { throw FMError.tooLarge }
        let expected = run.journal.state.changed[index] ?? (node.size, node.modified)
        if size != expected.size || !Self.sameDate(modified, expected.modified) {
            // Edited since it was planned (or since the last attempt): start this file again.
            try run.journal.append([.init(kind: .changed, node: index, value: size, date: modified)])
            run.changed(index, from: expected.size, to: size)
        }
        let partial = run.folder.appendingPathComponent(target.uuidString.lowercased() + ".dat")
        let durable = run.journal.state.bytes[index] ?? 0
        let keys = try blobKeys(target)
        let master = s.master, journal = run.journal
        let opened: OpenedWriter? = size > 0 ? try Self.openWriter(partial, keys: keys, size: UInt64(size), durable: durable) : nil
        if let opened { transferCredentials.removeAll { $0.value == nil }; transferCredentials.append(WeakTransferCredential(opened.writer)) }
        defer { if let opened { opened.writer.revoke(); transferCredentials.removeAll { $0.value == nil || $0.value === opened.writer } } }
        let checkpoint = opened?.resumeChunk ?? 0
        try await BackgroundWork.run {
            if let writer = opened?.writer {
                // Authenticate each saved chunk AND compare it with the current
                // source. Same-size/same-date external edits must not make a hybrid file.
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                var resumeAt = 0
                while resumeAt < checkpoint {
                    try Task.checkCancellation()
                    guard let saved = try writer.read(chunk: resumeAt),
                          try BoundedIO.readUpTo(input, count: saved.count) == saved else { break }
                    resumeAt += 1
                }
                run.advance(0, node: index, at: Int64(resumeAt) * Int64(CryptoBlobWriter.chunkSize))
                try input.seek(toOffset: UInt64(resumeAt) * UInt64(CryptoBlobWriter.chunkSize))
                var sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
                for chunk in resumeAt..<writer.chunks {
                    try Task.checkCancellation()
                    let length = writer.length(of: chunk)
                    let plain = try BoundedIO.readUpTo(input, count: length)
                    guard plain.count == length else { throw CrossingItemError.sourceChanged }
                    try writer.write(chunk: chunk, plain)
                    run.advance(Int64(length), node: index, at: Int64(chunk) * Int64(CryptoBlobWriter.chunkSize) + Int64(length))
                    try run.hit("chunk")
                    sinceCheckpoint += 1
                    if chunk + 1 < writer.chunks, sinceCheckpoint >= Self.checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                        try writer.synchronize()
                        try run.hit("checkpoint")
                        try journal.append([.init(kind: .bytes, node: index, value: Int64(chunk + 1) * Int64(CryptoBlobWriter.chunkSize))])
                        sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
                    }
                }
                guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw CrossingItemError.sourceChanged }
                try writer.synchronize()
            } else {
                try? FileManager.default.removeItem(at: partial)
                try CryptoReader.write(data: Data(), to: partial, master: master, id: target)
            }
            guard try FileSystemSupport.Stamp(source) == stamp else { throw CrossingItemError.sourceChanged }
            // A copy must be internally consistent as well as authenticated.
            // Compare the final plaintext for a copy; a move compares again
            // immediately before retirement, after inventory publication.
            if run.plan.copy {
                guard try Self.matchPlaintext(source, stamp: stamp, to: partial, master: master, id: target) else {
                    throw CrossingItemError.sourceChanged
                }
                return
            }
            // Every record must open before the file may stand in for its source.
            let reader = try CryptoReader(url: partial, master: master, expectedID: target)
            defer { reader.revoke() }
            guard reader.size == UInt64(size) else { throw FMError.invalidData }
            var offset: UInt64 = 0
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { throw FMError.invalidData }
                offset += UInt64(piece.count)
            }
        }
        guard session === s else { throw FMError.locked }
        try beginBlobChanges(s)
        try run.hit("adopt")
        try fm.moveItem(at: partial, to: Self.blob(target, in: s.directory))
        try run.hit("adopted")
    }
    private struct OpenedWriter: @unchecked Sendable { let writer: CryptoBlobWriter; let resumeChunk: Int }
    /// The partial file of a big file, reopened at its last durable checkpoint when that checkpoint
    /// still reads back, or started again.
    private static func openWriter(_ url: URL, keys: CryptoBlobKeys, size: UInt64, durable: Int64) throws -> OpenedWriter {
        let chunk = Int64(CryptoBlobWriter.chunkSize)
        let resume = Int(max(0, durable) / chunk)
        if resume > 0, FileManager.default.fileExists(atPath: url.path), let writer = try? CryptoBlobWriter(url: url, keys: keys, size: size, create: false) {
            if resume <= writer.chunks { return OpenedWriter(writer: writer, resumeChunk: resume) }
            writer.revoke()
        }
        return OpenedWriter(writer: try CryptoBlobWriter(url: url, keys: keys, size: size, create: true), resumeChunk: 0)
    }

    /// Records arrived nodes (files whose data is in the library, and folders) with the folders
    /// above them, in one change. Top-level names are made unique against the destination. With
    /// `anywhere` (salvage), a destination that is gone is replaced by the top level.
    private func recordArrivals(_ indices: [Int], plan: CrossingPlan, s: Session, anywhere: Bool = false) throws {
        guard !indices.isEmpty else { return }
        let inventory = s.inventory
        let destination = anywhere && !inventory.isLiveFolder(plan.parent) ? nil : plan.parent
        var upserts: [LibraryItem] = [], planned: [UUID: Int] = [:], taken: [UUID?: Set<String>] = [:]
        func parentID(_ node: CrossingPlan.Node) -> UUID? { node.parent.flatMap { plan.nodes[$0].target } ?? (node.parent == nil ? destination : nil) }
        func place(_ index: Int) throws {
            let node = plan.nodes[index]
            guard let target = node.target, inventory[target] == nil, planned[target] == nil else { return }
            if let parent = node.parent { try place(parent) }
            let parent = parentID(node)
            var item = LibraryItem(id: target, parent: parent, name: node.name, folder: node.folder)
            item.name = try FileNaming.unique(node.name, folder: node.folder) {
                let key = FileNaming.key($0)
                return taken[parent]?.contains(key) == true || inventory.owner(ofName: key, in: parent) != nil
            }
            taken[parent, default: []].insert(FileNaming.key(item.name))
            if let modified = node.modified, modified.timeIntervalSinceReferenceDate.isFinite { item.modified = modified }
            item.created = node.created.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } ?? item.modified
            item.thumbnail = node.thumbnailData.flatMap(ThumbnailChoice.init(encoded:))
            item.annotation = node.annotation
            if !node.folder {
                let blob = Self.blob(target, in: s.directory)
                let reader = try CryptoReader(url: blob, master: s.master, expectedID: target)
                item.size = Int64(reader.size); reader.revoke()
            }
            planned[target] = upserts.count; upserts.append(item)
        }
        guard inventory.isLiveFolder(destination) else { throw FMError.unsupported("The destination folder is no longer in the private library.") }
        for index in indices { try place(index) }
        try commit(InventoryChange(upserts: upserts))
    }
    /// After their records are durable: a move removes each source that is still the file that
    /// was encrypted; then the nodes are marked done.
    private func finishArrivals(_ indices: [Int], run: CrossingRun, s: Session, result: inout CrossingResult) async throws {
        let plan = run.plan, fm = FileManager.default
        var records: [CrossingJournal.Record] = []
        for index in indices {
            let node = plan.nodes[index]
            guard let target = node.target, s.inventory[target] != nil else { continue }
            if node.metadataCaptured != true {
                records.append(.init(kind: .failed, node: index, text: (node.metadataIssue ?? "Item metadata could not be verified.") + (plan.copy ? " Media was copied." : " Media was copied and the original was kept.")))
                run.finished(index); continue
            }
            if !plan.copy, let path = node.source {
                let source = try PathPolicy.child(path, of: run.publicRoot)
                if let stamp = try FileSystemSupport.Stamp.existing(source) {
                    guard node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source) else {
                        records.append(.init(kind: .failed, node: index, text: "A different original now occupies this path and was kept."))
                        run.finished(index); continue
                    }
                    let blob = Self.blob(target, in: s.directory), master = s.master
                    let blobStamp = try FileSystemSupport.Stamp(blob)
                    run.current("Verifying " + node.name)
                    try run.hit("removeSource")
                    let verified = try await BackgroundWork.run {
                        try Self.matchPlaintext(source, stamp: stamp, to: blob, master: master, id: target)
                    }
                    guard session === s else { throw FMError.locked }
                    try Task.checkCancellation()
                    // Check again after suspension and immediately before deletion.
                    // A new item at an old path, or modified source, is never retired.
                    if let final = try FileSystemSupport.Stamp.existing(source), verified,
                       final == stamp, (try? FileSystemSupport.Stamp(blob)) == blobStamp,
                       node.publicIdentity == nil || node.publicIdentity == PublicFileIdentity.read(source),
                       Self.publicMetadataMatches(node, url: source),
                       s.inventory[target]?.storageID == target {
                        do {
                            try fm.removeItem(at: source)
                            try FileSystemSupport.synchronizeDirectory(source.deletingLastPathComponent())
                            if node.parent == nil { result.removedSources.append(path) }
                        } catch {
                            records.append(.init(kind: .failed, node: index, text: "Copied into the private library, but the original could not be removed."))
                            run.finished(index); continue
                        }
                    } else {
                        records.append(.init(kind: .failed, node: index, text: "The original no longer matched the authenticated copy and was kept."))
                        run.finished(index); continue
                    }
                }
            }
            records.append(.init(kind: .done, node: index))
            run.finished(index)
        }
        try run.hit("done")
        try run.journal.append(records)
        run.publish(force: false)
    }

    /// Compare the current public bytes with the authenticated vault copy in bounded
    /// chunks. This is deliberately required before irreversible source retirement.
    static func matchPlaintext(_ source: URL, stamp: FileSystemSupport.Stamp, to blob: URL, master: SymmetricKey, id: UUID) throws -> Bool {
        guard try FileSystemSupport.Stamp(source) == stamp else { return false }
        let blobStamp = try FileSystemSupport.Stamp(blob)
        let reader = try CryptoReader(url: blob, master: master, expectedID: id)
        defer { reader.revoke() }
        guard reader.size == stamp.length else { return false }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var offset: UInt64 = 0
        while offset < reader.size {
            try Task.checkCancellation()
            let expected = try reader.read(offset: offset, count: CryptoReader.chunkSize)
            guard !expected.isEmpty, try BoundedIO.readUpTo(handle, count: expected.count) == expected else { return false }
            offset += UInt64(expected.count)
        }
        guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { return false }
        return try FileSystemSupport.Stamp(source) == stamp && FileSystemSupport.Stamp(blob) == blobStamp
    }
}
