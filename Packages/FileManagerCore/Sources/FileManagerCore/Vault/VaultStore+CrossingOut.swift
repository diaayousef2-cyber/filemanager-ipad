import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Private files are decrypted into the public area.
extension VaultStore {
    private func runIntoPublic(_ run: CrossingRun, _ s: Session) async throws -> CrossingResult {
        let plan = run.plan, fm = FileManager.default
        var result = CrossingResult()
        // Decrypted files waiting for their names, then for their originals to be removed.
        var ready: [(index: Int, directory: String, digest: String)] = [], published: [Int] = []
        var readyBytes: Int64 = 0, lastFlush = ProcessInfo.processInfo.systemUptime
        var directories: [Int: String] = [:]
        var folderIDs: [Int: PublicFileIdentity] = [:], unverified = Set<Int>()
        var folderReceipts: [CrossingJournal.Record] = []
        func flushFolderReceipts() throws {
            guard !folderReceipts.isEmpty else { return }
            try run.journal.append(folderReceipts)
            folderReceipts.removeAll(keepingCapacity: true)
        }
        func folderIdentity(_ url: URL) throws -> PublicFileIdentity {
            try FileSystemSupport.requireDirectory(url)
            guard let id = PublicFileIdentity.read(url) else { throw FMError.conflict }
            return id
        }
        /// Cache newly created folders by identity, and retain this proof across
        /// pauses for moves. A name left behind without a receipt is ambiguous:
        /// it can still be shown, but must not justify deleting the private folder.
        func directory(of index: Int) throws -> String {
            if let known = directories[index] { return known }
            let node = plan.nodes[index]
            let path: String
            if let parent = node.parent { path = try directory(of: parent) + "/" + node.name }
            else if let named = run.journal.state.named[index],
                    run.journal.state.folderIdentities[index] != nil || Self.isDirectoryOrMissing(named, root: run.publicRoot) { path = named }
            else {
                let base = try Self.publicURL(plan.folder, root: run.publicRoot)
                let name = try Self.freePublicName(node.name, in: base, folder: true)
                path = Self.join(plan.folder, name)
                try run.journal.append([.init(kind: .named, node: index, text: path)])
                try run.hit("named")
            }
            let url = try PathPolicy.child(path, of: run.publicRoot)
            let prior = run.journal.state.folderIdentities[index]
            let existed = fm.fileExists(atPath: url.path)
            if !existed {
                // A previously published directory disappeared outside the app.
                // Never silently attach an old move to a new object at its name.
                guard prior == nil else { throw FMError.conflict }
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            }
            let identity = try folderIdentity(url)
            if let prior {
                guard prior == identity, run.journal.state.named[index] == path else { throw FMError.conflict }
            } else if !plan.copy {
                if existed || node.parent.map({ unverified.contains($0) }) == true {
                    unverified.insert(index)
                } else {
                    folderReceipts.append(.init(kind: .named, node: index, text: path, folderIdentity: identity))
                    if folderReceipts.count >= Self.crossingBatch { try flushFolderReceipts() }
                }
            }
            directories[index] = path; folderIDs[index] = identity
            return path
        }
        func verifiedDirectory(_ index: Int) throws -> URL {
            guard let path = directories[index], let expected = folderIDs[index] else { throw FMError.invalidData }
            let url = try PathPolicy.child(path, of: run.publicRoot)
            guard try folderIdentity(url) == expected else { throw FMError.conflict }
            return url
        }
        func publishReady() throws {
            guard !ready.isEmpty else { return }
            var records: [CrossingJournal.Record] = [], paths: [(index: Int, path: String)] = []
            var chosen: [String: Set<String>] = [:]
            for entry in ready {
                let folder = try Self.publicURL(entry.directory, root: run.publicRoot)
                var names = chosen[entry.directory] ?? []
                let name = try FileNaming.unique(plan.nodes[entry.index].name, folder: false) { candidate in
                    names.contains(FileNaming.key(candidate)) || fm.fileExists(atPath: folder.appendingPathComponent(candidate).path)
                }
                names.insert(FileNaming.key(name)); chosen[entry.directory] = names
                let path = Self.join(entry.directory, name)
                let part = run.folder.appendingPathComponent("\(entry.index).part")
                let stamp = try FileSystemSupport.Stamp(part)
                records.append(.init(kind: .publishing, node: entry.index, text: path, date: stamp.modified, inode: stamp.inode, digest: entry.digest))
                paths.append((entry.index, path))
            }
            try run.hit("publishing")
            try run.journal.append(records)
            for entry in paths {
                try run.hit("rename")
                try Self.finishPublishing(entry.index, path: entry.path, run: run)
                published.append(entry.index)
            }
            ready.removeAll(); readyBytes = 0
        }
        func flush() async throws {
            try publishReady()
            guard !published.isEmpty else { return }
            guard session === s else { throw FMError.locked }
            try await finishPublished(published, run: run, s: s)
            published.removeAll(); lastFlush = ProcessInfo.processInfo.systemUptime
        }
        for (index, node) in plan.nodes.enumerated() where !node.folder {
            try Task.checkCancellation()
            guard session === s else { throw FMError.locked }
            if run.journal.state.done.contains(index) || run.journal.state.failed[index] != nil { continue }
            run.current(node.name)
            if let path = run.journal.state.publishing[index] {
                // Named before an interruption: finish the rename (it may have happened already).
                try Self.finishPublishing(index, path: path, run: run)
                published.append(index)
            } else {
                do {
                    let folder = try node.parent.map { try directory(of: $0) } ?? plan.folder
                    let part = run.folder.appendingPathComponent("\(index).part")
                    let original = node.storage.map { Self.blob($0, in: s.directory) }
                    let retained = node.sourceID.flatMap { s.inventory[$0] }?.storageID == node.storage
                    let originalExists = try original.map { try FileSystemSupport.Stamp.existing($0) != nil } ?? false
                    let digest: String
                    if (!retained || !originalExists), let partial = try FileSystemSupport.Stamp.existing(part) {
                        // A private revision can disappear while a transfer is
                        // paused. Keep the already complete decrypted draft
                        // instead of failing the node and erasing its only copy.
                        guard partial.length == UInt64(node.size) else {
                            throw CrossingRecoveryError.incompleteOriginal
                        }
                        let checksum = try await BackgroundWork.run { try Checksum.digests(of: part, kinds: [.sha256])[.sha256] }
                        guard session === s else { throw FMError.locked }
                        guard let checksum, try FileSystemSupport.Stamp(part) == partial else { throw CrossingRecoveryError.unverifiedOriginal }
                        let output = try FileHandle(forUpdating: part)
                        defer { try? output.close() }
                        try FileSystemSupport.synchronizeCommit(output)
                        try output.close()
                        digest = checksum
                    } else {
                        digest = try await decryptNode(index, node: node, run: run, s: s)
                    }
                    ready.append((index, folder, digest)); readyBytes += node.size
                } catch let error where Self.itemProblem(error) {
                    let part = run.folder.appendingPathComponent("\(index).part")
                    if let stamp = try FileSystemSupport.Stamp.existing(part), stamp.length == UInt64(node.size),
                       (error as? FMError) == .invalidData || error is CryptoKitError {
                        // The ciphertext may have become damaged after this
                        // draft was completed. Don't erase it on a failed retry.
                        throw CrossingRecoveryError.unverifiedOriginal
                    }
                    try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
                    run.finished(index); run.publish(force: true)
                    continue
                }
            }
            if ready.count + published.count >= Self.crossingBatch || readyBytes >= 64 * 1_048_576 || ProcessInfo.processInfo.systemUptime - lastFlush >= 1 { try await flush() }
        }
        try await flush()
        guard session === s else { throw FMError.locked }
        var directoryFences = Set<String>()
        for index in plan.nodes.indices where plan.nodes[index].folder {
            try Task.checkCancellation()
            _ = try directory(of: index)
            let url = try verifiedDirectory(index)
            directoryFences.insert(url.deletingLastPathComponent().path)
        }
        try flushFolderReceipts()
        // All files now have their final collision-resolved paths. Convert a
        // folder's artwork reference only when that media crossed with it.
        let originalIndices = Dictionary(plan.nodes.enumerated().compactMap { index, node in node.sourceID.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
        var copiedFolderMetadata: [Int: ItemAnnotation] = [:]
        for (index, node) in plan.nodes.enumerated() where node.folder {
            try Task.checkCancellation()
            guard !unverified.contains(index), var annotation = node.annotation else { continue }
            if var artwork = annotation.folderArtwork {
                if let source = artwork.source.item, let member = originalIndices[source],
                   run.journal.state.done.contains(member), let destination = run.journal.state.publishing[member],
                   let url = try? PathPolicy.child(destination, of: run.publicRoot),
                   let stamp = try? FileSystemSupport.Stamp(url),
                   let (inode, modified) = run.journal.state.publishedIdentity[member],
                   stamp.inode == inode, stamp.modified == modified, stamp.length == UInt64(plan.nodes[member].size),
                   [.image, .video].contains(FileKind(extension: url.pathExtension)),
                   let identity = PublicFileIdentity.read(url) {
                    artwork.source = PlaylistReference(path: destination, identity: identity); annotation.folderArtwork = artwork
                } else { annotation.folderArtwork = nil }
            }
            if !annotation.isEmpty {
                let url = try verifiedDirectory(index)
                let prior = try ItemAttributes.strictAnnotation(at: url.path, kind: .folder)
                copiedFolderMetadata[index] = annotation
                if prior != annotation {
                    guard prior == nil else { throw FMError.conflict }
                    try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false, kind: .folder), at: url.path)
                    directoryFences.insert(url.path)
                }
            }
        }
        // finishPublished fences parents of regular files only. Empty folders
        // (including empty siblings created after the final file batch) need
        // their own parent entry to be durable before we retire a private name.
        if !directoryFences.isEmpty { try run.hit("folderFences") }
        for path in directoryFences {
            try Task.checkCancellation()
            try FileSystemSupport.synchronizeDirectory(URL(fileURLWithPath: path, isDirectory: true))
        }
        if !plan.copy {
            for index in plan.nodes.indices.reversed() where plan.nodes[index].folder {
                let node = plan.nodes[index]
                guard let id = node.sourceID, let item = s.inventory[id],
                      Self.privateMetadataMatches(node, item: item), s.inventory.childIDs(of: id).isEmpty else { continue }
                if unverified.contains(index) {
                    result.failures.append(ItemFailure(name: node.name, message: "The destination folder could not be identified. The private folder was kept."))
                    continue
                }
                try run.hit("removeFolder")
                try Task.checkCancellation()
                let url = try verifiedDirectory(index)
                if let expected = copiedFolderMetadata[index],
                   try ItemAttributes.strictAnnotation(at: url.path, kind: .folder) != expected { throw FMError.conflict }
                try deletePermanently([id])
            }
        }
        for (index, node) in plan.nodes.enumerated() where node.parent == nil {
            if node.folder { if let path = directories[index] { result.publicPaths.append(path) } }
            else if run.journal.state.done.contains(index), let path = run.journal.state.publishing[index] { result.publicPaths.append(path) }
        }
        result.failures = Self.journaledFailures(run) + result.failures
        return result
    }

    /// Decrypts one private file into the crossing's folder, continuing from its last checkpoint.
    private func decryptNode(_ index: Int, node: CrossingPlan.Node, run: CrossingRun, s: Session) async throws -> String {
        guard let id = node.sourceID, let storage = node.storage, let item = s.inventory[id], !item.folder, item.storageID == storage else {
            throw CrossingItemError.sourceMissing
        }
        let blob = Self.blob(storage, in: s.directory), master = s.master, journal = run.journal
        let partial = run.folder.appendingPathComponent("\(index).part")
        let durable = run.journal.state.bytes[index] ?? 0
        let reader = try CryptoReader(url: blob, master: master, expectedID: storage)
        readersForCrossing(reader)
        defer { releaseCrossingReader(reader) }
        guard reader.size == UInt64(item.size) else { throw FMError.invalidData }
        let digest = try await BackgroundWork.run {
            let fm = FileManager.default
            if durable == 0 || !fm.fileExists(atPath: partial.path) { try? fm.removeItem(at: partial); guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidPath } }
            let output = try FileHandle(forUpdating: partial)
            defer { try? output.close() }
            let existing = try output.seekToEnd()
            let available = min(existing, UInt64(max(0, durable)), reader.size)
            let checkpoint = available - available % UInt64(CryptoReader.chunkSize)
            var offset: UInt64 = 0
            var hash = SHA256()
            try output.seek(toOffset: 0)
            // The partial plaintext lives on disk specifically so a paused transfer
            // can resume. Verify its prefix before trusting any of those bytes.
            while offset < checkpoint {
                try Task.checkCancellation()
                let expected = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                let actual = try BoundedIO.readUpTo(output, count: expected.count)
                guard actual == expected else { break }
                hash.update(data: expected)
                offset += UInt64(expected.count)
            }
            run.advance(0, node: index, at: Int64(offset))
            if existing != offset { try output.truncate(atOffset: offset) }
            try output.seek(toOffset: offset)
            var sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
            while offset < reader.size {
                try Task.checkCancellation()
                let piece = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                guard !piece.isEmpty else { throw FMError.invalidData }
                try output.write(contentsOf: piece)
                hash.update(data: piece)
                offset += UInt64(piece.count)
                run.advance(Int64(piece.count), node: index, at: Int64(offset))
                try run.hit("chunk")
                sinceCheckpoint += 1
                if offset < reader.size, sinceCheckpoint >= Self.checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                    try output.synchronize()
                    try run.hit("checkpoint")
                    try journal.append([.init(kind: .bytes, node: index, value: Int64(offset))])
                    sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
                }
            }
            guard try output.seekToEnd() == reader.size else { throw FMError.invalidData }
            var dates: [FileAttributeKey: Any] = [:]
            if let modified = node.modified, modified.timeIntervalSinceReferenceDate.isFinite { dates[.modificationDate] = modified }
            if let created = node.created, created.timeIntervalSinceReferenceDate.isFinite { dates[.creationDate] = created }
            if !dates.isEmpty { try? fm.setAttributes(dates, ofItemAtPath: partial.path) }
            if let bytes = node.thumbnailData, ThumbnailChoice(encoded: bytes) != nil {
                try ItemAttributes.set(ItemAttributes.thumbnail, bytes, at: partial.path)
            }
            if var annotation = node.annotation {
                annotation.folderArtwork = nil // non-folder files have no folder cover
                if !annotation.isEmpty {
                    try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false, kind: item.kind), at: partial.path)
                }
            }
            // Attribute writes belong to the eventual permanent file; flush
            // them before the journal records publication.
            try output.synchronize()
            try output.close()
            return Checksum.hex(hash.finalize())
        }
        guard session === s else { throw FMError.locked }
        return digest
    }
    private func readersForCrossing(_ reader: CryptoReader) { crossingReaders.append(reader) }
    private func releaseCrossingReader(_ reader: CryptoReader) { reader.revoke(); crossingReaders.removeAll { $0 === reader } }

    /// Renames a decrypted file to its journaled path. Done already when the partial file is gone.
    private static func finishPublishing(_ index: Int, path: String, run: CrossingRun) throws {
        let fm = FileManager.default
        let part = run.folder.appendingPathComponent("\(index).part")
        guard fm.fileExists(atPath: part.path) else { return }
        var destination = try PathPolicy.child(path, of: run.publicRoot)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            // Something took the name after it was chosen: choose again, journaled first.
            let name = try freePublicName(destination.lastPathComponent, in: destination.deletingLastPathComponent(), folder: false)
            let again = join(parentPath(path), name)
            try run.journal.append([.init(kind: .publishing, node: index, text: again)])
            destination = try PathPolicy.child(again, of: run.publicRoot)
        }
        try fm.moveItem(at: part, to: destination)
    }
    /// Verify every published copy (including Copy, not merely Move). Journal
    /// failures durably, so a second interruption cannot turn a failed copy
    /// into a successful result or remove an unrelated source.
    private func finishPublished(_ indices: [Int], run: CrossingRun, s: Session) async throws {
        let plan = run.plan
        var verified: [(index: Int, url: URL, stamp: FileSystemSupport.Stamp)] = []
        var failures: [Int: String] = [:]
        for index in indices {
            let node = plan.nodes[index]
            guard let path = run.journal.state.publishing[index],
                  let url = try? PathPolicy.child(path, of: run.publicRoot),
                  let stamp = try? FileSystemSupport.Stamp(url),
                  let (inode, modified) = run.journal.state.publishedIdentity[index],
                  stamp.inode == inode, stamp.modified == modified, stamp.length == UInt64(node.size) else {
                failures[index] = "The decrypted copy changed or was removed. Any private original was kept."
                continue
            }
            run.current("Verifying " + node.name)
            let expected = run.journal.state.publishedDigest[index]
            let master = s.master
            let source = node.storage.map { Self.blob($0, in: s.directory) }
            let valid: Bool
            do {
                valid = try await BackgroundWork.run {
                    let digest: String
                    if let expected { digest = expected }
                    else if let source, let storage = node.storage {
                        let reader = try CryptoReader(url: source, master: master, expectedID: storage)
                        defer { reader.revoke() }
                        var sha = SHA256(), offset: UInt64 = 0
                        while offset < reader.size {
                            try Task.checkCancellation()
                            let bytes = try reader.read(offset: offset, count: CryptoReader.chunkSize)
                            guard !bytes.isEmpty else { return false }
                            sha.update(data: bytes); offset += UInt64(bytes.count)
                        }
                        digest = Checksum.hex(sha.finalize())
                    } else { return false }
                    guard try FileSystemSupport.Stamp(url) == stamp else { return false }
                    let actual = try Checksum.digests(of: url, kinds: [.sha256])[.sha256]
                    let after = try FileSystemSupport.Stamp(url)
                    return actual == digest && after == stamp
                }
            } catch {
                if Self.itemProblem(error) { valid = false } else { throw error }
            }
            guard session === s else { throw FMError.locked }
            if valid { verified.append((index, url, stamp)) }
            else { failures[index] = "The decrypted copy did not match its authenticated source. Any private original was kept." }
        }
        if !verified.isEmpty {
            // Persist newly published directory entries for both copies and moves
            // before claiming completion (or retiring an encrypted original).
            var directories = Set<URL>()
            let root = run.publicRoot.resolvingSymlinksInPath().standardizedFileURL
            for file in verified {
                var directory = file.url.deletingLastPathComponent().standardizedFileURL
                while directory.path == root.path || directory.path.hasPrefix(root.path + "/") {
                    directories.insert(directory)
                    if directory.path == root.path { break }
                    directory = directory.deletingLastPathComponent()
                }
            }
            for directory in directories { try FileSystemSupport.synchronizeDirectory(directory) }
            if !plan.copy { try run.hit("removeVault") }
            var removals: [UUID] = []
            for file in verified {
                let node = plan.nodes[file.index]
                // A restarted job has a fresh ctime snapshot. Files may have
                // edited only the xattrs: the payload, inode and mtime could
                // all still match. Never retire the sole original note or cover.
                guard Self.publishedFileMetadataMatches(node, at: file.url) else {
                    failures[file.index] = "The public copy’s thumbnail or details changed or could not be verified. Any private original was kept."
                    continue
                }
                guard (try? FileSystemSupport.Stamp(file.url)) == file.stamp else {
                    failures[file.index] = "The destination changed. Any private original was kept."
                    continue
                }
                if !plan.copy, let id = node.sourceID, let item = s.inventory[id] {
                    guard item.storageID == node.storage, Self.privateMetadataMatches(node, item: item) else {
                        failures[file.index] = "The private source or its metadata changed and was kept."
                        continue
                    }
                    removals.append(id)
                }
            }
            if !removals.isEmpty { try deletePermanently(removals) }
        }
        try run.hit("done")
        try run.journal.append(indices.map { index in
            if let reason = failures[index] { return .init(kind: .failed, node: index, text: reason) }
            return .init(kind: .done, node: index)
        })
        for index in indices { run.finished(index) }
        run.publish(force: false)
    }
}
