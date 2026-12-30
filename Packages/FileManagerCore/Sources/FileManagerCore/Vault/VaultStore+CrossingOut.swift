import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Private files are decrypted into the public area.
///
/// A file is decrypted into the crossing's own folder, gets its public name in one rename that was
/// journaled first, and is read back. Only then is the private original of a move deleted.
extension VaultStore {
    func runIntoPublic(_ run: CrossingRun, _ s: Session, retire replaced: CrossingRetire? = nil) async throws -> CrossingResult {
        let plan = run.plan, fm = FileManager.default
        var result = CrossingResult()
        var directories: [Int: String] = [:]
        var folderIDs: [Int: PublicFileIdentity] = [:], unverified = Set<Int>()
        var folderReceipts: [CrossingJournal.Record] = []
        func flushFolderReceipts() throws {
            guard !folderReceipts.isEmpty else { return }
            do { try run.journal.append(folderReceipts) }
            catch {
                // Without a receipt nobody could tell later that these folders are ours. They are still empty.
                for receipt in folderReceipts.reversed() {
                    if let path = receipt.text, let url = try? PathPolicy.child(path, of: run.publicRoot) { try? FileSystemSupport.removeEmptyDirectory(url) }
                }
                throw error
            }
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
            if let merged = node.mergePath {
                // Old journals with no witness can still be cancelled; never adopt a new folder by name.
                try run.requireMergeFolders(CollectionOfOne(index))
                folderIDs[index] = node.mergeIdentity
                directories[index] = merged
                return merged
            }
            let path: String
            if let parent = node.parent { path = try directory(of: parent) + "/" + node.name }
            else if let named = run.journal.state.named[index],
                    run.journal.state.folderIdentities[index] != nil || Self.isDirectoryOrMissing(named, root: run.publicRoot) { path = named }
            else {
                let base = try Self.publicURL(plan.folder, root: run.publicRoot)
                let name = try Self.freePublicName(node.name, in: base, folder: true)
                path = PublicPath.join(plan.folder, name)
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
        func fail(_ index: Int, _ error: Error) throws {
            try run.journal.append([.init(kind: .failed, node: index, text: Self.describe(error))])
            run.finished(index); run.publish(force: true)
        }
        for group in Self.groups(plan, journal: run.journal) {
            try Task.checkCancellation()
            try requireOpen(s)
            try run.requireMergeFolders(group)
            run.current(plan.nodes[group[0]].name)
            // Named before an interruption: finish the rename (it may have happened already).
            var published = group.filter { run.journal.state.publishing[$0] != nil }
            for index in published { if let path = run.journal.state.publishing[index] { try Self.finishPublishing(index, path: path, run: run) } }
            var places: [Int: String] = [:], retained = Set<Int>()
            for index in group where run.journal.state.publishing[index] == nil {
                let node = plan.nodes[index]
                do {
                    places[index] = try node.parent.map { try directory(of: $0) } ?? plan.folder
                    if let id = node.sourceID, s.inventory[id]?.storageID == node.storage { retained.insert(index) }
                } catch let error where Self.itemProblem(error) { try fail(index, error) }
            }
            // Before anything goes into the new folders: after an interruption their receipts are what
            // allows the private folders to be removed.
            try flushFolderReceipts()
            var ready: [(index: Int, directory: String, digest: String)] = []
            if !places.isEmpty {
                let lease = lease(s)
                suspendRemoval(s)
                defer { retire(lease); resumeRemoval(s) }
                for (index, outcome) in try await Self.each(places.keys.sorted(), { [retained] index in try Self.decryptNode(index, retained: retained.contains(index), run: run, lease: lease) }) {
                    switch outcome {
                    case .success(let digest): ready.append((index, places[index] ?? plan.folder, digest))
                    case .failure(let error): try fail(index, error)
                    }
                }
                try requireOpen(s)
            }
            if !ready.isEmpty {
                if let replaced {
                    for entry in ready {
                        guard let old = plan.nodes[entry.index].replaces, let path = old.path, let identity = old.identity, PublicPath.parent(of: path) == entry.directory,
                              let url = try? PathPolicy.child(path, of: run.publicRoot), PublicFileIdentity.read(url) == identity else { continue }
                        try run.requireMergeFolders(CollectionOfOne(entry.index))
                        // What cannot go stays, and the new file gets a number.
                        do { try await replaced(path, identity) } catch let error where Self.itemProblem(error) {}
                    }
                    try requireOpen(s)
                }
                try Self.publish(ready, run: run)
                published += ready.map(\.index)
            }
            if !published.isEmpty { try await finishPublished(published, run: run, s: s) }
        }
        try requireOpen(s)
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
            guard !unverified.contains(index), node.mergePath == nil, var annotation = node.annotation else { continue }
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
                      Self.privateMetadataMatches(node, item: item),
                      // What was deleted from it before stays in Recently Deleted (`deletePermanently`).
                      s.inventory.childIDs(of: id).allSatisfy({ s.inventory[$0]?.trashed != nil }) else { continue }
                if unverified.contains(index) {
                    result.failures.append(ItemFailure(name: node.name, message: "The destination folder could not be identified. The private folder was kept."))
                    continue
                }
                try run.hit("removeFolder")
                try Task.checkCancellation()
                try run.requireMergeFolders(CollectionOfOne(index))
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
    /// Returns the SHA-256 of its contents. Runs outside the actor.
    private static func decryptNode(_ index: Int, retained: Bool, run: CrossingRun, lease: KeyLease) throws -> String {
        let node = run.plan.nodes[index], part = draft(index, in: run.folder)
        guard let storage = node.storage else { throw CrossingItemError.sourceMissing }
        run.current(node.name)
        let partial = try FileSystemSupport.Stamp.existing(part)
        let original = try retained && (FileSystemSupport.Stamp.existing(blob(storage, in: lease.directory)) != nil
            || FileSystemSupport.Stamp.existing(aside(storage, in: lease.directory)) != nil)
        guard original else {
            // A private revision can disappear while a transfer is paused. Keep the already complete
            // decrypted draft instead of failing the node and erasing its only copy.
            guard let partial else { throw CrossingItemError.sourceMissing }
            guard partial.length == UInt64(node.size) else { throw CrossingRecoveryError.incompleteOriginal }
            let digest = try Checksum.digests(of: part, kinds: [.sha256])[.sha256]
            guard let digest, try FileSystemSupport.Stamp(part) == partial else { throw CrossingRecoveryError.unverifiedOriginal }
            let output = try FileHandle(forUpdating: part)
            defer { try? output.close() }
            try FileSystemSupport.synchronizeData(output, at: part)
            return digest
        }
        do { return try lease.readStored(storage) { try decrypt($0, to: part, node: index, run: run) } }
        catch let error where KeyDerivation.isDamage(error) {
            // The ciphertext may have become damaged after this draft was
            // completed. Don't erase it on a failed retry.
            if let partial, partial.length == UInt64(node.size) { throw CrossingRecoveryError.unverifiedOriginal }
            throw error
        }
    }
    private static func decrypt(_ reader: CryptoReader, to part: URL, node index: Int, run: CrossingRun) throws -> String {
        let fm = FileManager.default, node = run.plan.nodes[index], durable = run.journal.bytes(index)
        guard reader.size == UInt64(node.size) else { throw FMError.invalidData }
        if durable == 0 || !fm.fileExists(atPath: part.path) {
            try? fm.removeItem(at: part)
            guard fm.createFile(atPath: part.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidPath }
        }
        let output = try FileHandle(forUpdating: part)
        defer { try? output.close() }
        let existing = try output.seekToEnd(), chunk = UInt64(CryptoReader.chunkSize)
        let checkpoint = min(existing, UInt64(max(0, durable)), reader.size) / chunk
        var hash = SHA256(), first: UInt64 = 0
        try output.seek(toOffset: 0)
        // The partial plaintext lives on disk specifically so a paused transfer
        // can resume. Verify its prefix before trusting any of those bytes.
        while first < checkpoint {
            try Task.checkCancellation()
            let expected = try reader.read(offset: first * chunk, count: CryptoReader.chunkSize)
            guard try BoundedIO.readUpTo(output, count: expected.count) == expected else { break }
            hash.update(data: expected)
            first += 1
        }
        run.advance(node: index, to: Int64(first * chunk))
        if existing != first * chunk { try output.truncate(atOffset: first * chunk) }
        try output.seek(toOffset: first * chunk)
        var written = first * chunk, sinceCheckpoint = 0, lastCheckpoint = ProcessInfo.processInfo.systemUptime
        try reader.forEachRecord(from: first) { _, plain in
            try output.write(contentsOf: plain)
            hash.update(data: plain)
            written += UInt64(plain.count)
            run.advance(node: index, to: Int64(written))
            try run.hit("chunk")
            sinceCheckpoint += 1
            if written < reader.size, sinceCheckpoint >= checkpointChunks || ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 3 {
                try FileSystemSupport.synchronizeData(output, at: part)
                try run.hit("checkpoint")
                try run.journal.append([.init(kind: .bytes, node: index, value: Int64(written))])
                sinceCheckpoint = 0; lastCheckpoint = ProcessInfo.processInfo.systemUptime
            }
        }
        guard written == reader.size, try output.seekToEnd() == reader.size else { throw FMError.invalidData }
        var dates: [FileAttributeKey: Any] = [:]
        if let modified = node.modified, modified.timeIntervalSinceReferenceDate.isFinite { dates[.modificationDate] = modified }
        if let created = node.created, created.timeIntervalSinceReferenceDate.isFinite { dates[.creationDate] = created }
        if !dates.isEmpty { try? fm.setAttributes(dates, ofItemAtPath: part.path) }
        if let bytes = node.thumbnailData, ThumbnailChoice(encoded: bytes) != nil {
            try ItemAttributes.set(ItemAttributes.thumbnail, bytes, at: part.path)
        }
        if var annotation = node.annotation {
            annotation.folderArtwork = nil; annotation.folderTone = nil // Files have neither.
            if !annotation.isEmpty { try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false), at: part.path) }
        }
        // Attribute writes belong to the eventual permanent file; flush
        // them before the journal records publication.
        try FileSystemSupport.synchronizeData(output, at: part)
        try output.close()
        return Checksum.hex(hash.finalize())
    }

    /// Chooses the public names of decrypted files, journals them together, then renames each file.
    private static func publish(_ ready: [(index: Int, directory: String, digest: String)], run: CrossingRun) throws {
        var records: [CrossingJournal.Record] = [], paths: [(index: Int, path: String)] = [], chosen: [String: Set<String>] = [:]
        for entry in ready {
            let folder = try publicURL(entry.directory, root: run.publicRoot)
            let name = try FileNaming.unique(run.plan.nodes[entry.index].name, folder: false) { candidate in
                chosen[entry.directory]?.contains(FileNaming.key(candidate)) == true
                    || FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path)
            }
            chosen[entry.directory, default: []].insert(FileNaming.key(name))
            let path = PublicPath.join(entry.directory, name), stamp = try FileSystemSupport.Stamp(draft(entry.index, in: run.folder))
            records.append(.init(kind: .publishing, node: entry.index, text: path, date: stamp.modified, inode: stamp.inode, digest: entry.digest))
            paths.append((entry.index, path))
        }
        try run.hit("publishing")
        try run.journal.append(records)
        for entry in paths {
            try run.hit("rename")
            try finishPublishing(entry.index, path: entry.path, run: run)
        }
    }
    /// Renames a decrypted file to its journaled path. Done already when the partial file is gone.
    private static func finishPublishing(_ index: Int, path: String, run: CrossingRun) throws {
        let part = draft(index, in: run.folder)
        guard try FileSystemSupport.Stamp.existing(part) != nil else { return }
        try run.requireMergeFolders(CollectionOfOne(index))
        let destination = try PathPolicy.child(path, of: run.publicRoot), folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do { try FileSystemSupport.move(part, to: destination) }
        catch FMError.nameTaken {
            // Something took the name after it was chosen: choose again, journaled first.
            let name = try freePublicName(destination.lastPathComponent, in: folder, folder: false)
            let again = PublicPath.join(PublicPath.parent(of: path), name)
            try run.journal.append([.init(kind: .publishing, node: index, text: again)])
            try FileSystemSupport.move(part, to: try PathPolicy.child(again, of: run.publicRoot))
        }
    }
    /// Verify every published copy (including Copy, not merely Move). Journal
    /// failures durably, so a second interruption cannot turn a failed copy
    /// into a successful result or remove an unrelated source.
    private func finishPublished(_ indices: [Int], run: CrossingRun, s: Session) async throws {
        let plan = run.plan, lease = lease(s)
        suspendRemoval(s)
        defer { retire(lease); resumeRemoval(s) }
        run.current("Verifying " + plan.nodes[indices[0]].name)
        let checks = try await Self.each(indices) { index -> (url: URL, stamp: FileSystemSupport.Stamp)? in
            let node = plan.nodes[index]
            guard let path = run.journal.state.publishing[index], let url = try? PathPolicy.child(path, of: run.publicRoot),
                  let stamp = try? FileSystemSupport.Stamp(url), let (inode, modified) = run.journal.state.publishedIdentity[index],
                  stamp.inode == inode, stamp.modified == modified, stamp.length == UInt64(node.size) else { throw CrossingItemError.sourceMissing }
            var digest = run.journal.state.publishedDigest[index]
            if digest == nil, let storage = node.storage {
                digest = try lease.readStored(storage) { reader in
                    var hash = SHA256()
                    try reader.forEachRecord { _, plain in hash.update(data: plain) }
                    return Checksum.hex(hash.finalize())
                }
            }
            guard let digest, try Checksum.digests(of: url, kinds: [.sha256])[.sha256] == digest, try FileSystemSupport.Stamp(url) == stamp else { return nil }
            return (url, stamp)
        }
        try requireOpen(s)
        var verified: [(index: Int, url: URL, stamp: FileSystemSupport.Stamp)] = [], failures: [Int: String] = [:]
        for (index, check) in checks {
            switch check {
            case .success(let file?): verified.append((index, file.url, file.stamp))
            case .failure(CrossingItemError.sourceMissing): failures[index] = "The decrypted copy changed or was removed. Any private original was kept."
            default: failures[index] = "The decrypted copy did not match its authenticated source. Any private original was kept."
            }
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
            try run.requireMergeFolders(indices)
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

private extension CrossingRun {
    /// Check only the merge folders used by this batch. Also check their merged ancestors:
    /// a genuine nested folder can be moved into a different parent with the same name.
    func requireMergeFolders<S: Sequence>(_ indices: S) throws where S.Element == Int {
        guard hasPublicMerges else { return }
        var seen = Set<Int>()
        for index in indices {
            var next: Int? = plan.nodes[index].folder ? index : plan.nodes[index].parent
            while let i = next, seen.insert(i).inserted {
                let node = plan.nodes[i]
                if let path = node.mergePath {
                    guard let expected = node.mergeIdentity, let url = try? PathPolicy.child(path, of: publicRoot),
                          PublicFileIdentity.read(url) == expected else { throw CrossingRecoveryError.publicMergeChanged }
                }
                next = node.parent
            }
        }
    }
}
