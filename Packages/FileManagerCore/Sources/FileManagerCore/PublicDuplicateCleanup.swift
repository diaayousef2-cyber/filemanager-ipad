import Foundation

public struct DuplicateTrashReceipt: Sendable {
    public var moved: [String: UUID] = [:]
    public var failures: [String: String] = [:]
    public init() {}
}

extension PublicStore {
    /// A folder may have gained a cover after scanning. Revalidate only on
    /// confirming automatic selections: enumerate directory metadata without
    /// opening any media or re-hashing the library. An unreadable scope aborts.
    public nonisolated func liveDuplicateArtwork() throws -> [PlaylistReference] {
        var problem: Error?
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles], errorHandler: { _, error in problem = error; return false }) else { throw FMError.invalidPath }
        var refs: [PlaylistReference] = [], total = 0
        for case let url as URL in walk {
            total += 1
            if total & 255 == 0 { try Task.checkCancellation() }
            guard total <= 500_000 else { throw FMError.tooLarge }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { walk.skipDescendants(); continue }
            if values.isDirectory == true, let artwork = try ItemAttributes.strictAnnotation(at: url.path, kind: .folder)?.folderArtwork {
                refs.append(artwork.source)
            }
        }
        if let problem { throw problem }
        return refs
    }

    /// Fail closed on unreadable/corrupt metadata; equivalent bytes do not mean
    /// equivalent edits, notes, or persistent A–B ranges.
    public nonisolated func isPlainDuplicate(_ path: String, stamp: DuplicateFileStamp) -> Bool {
        guard let url = try? fileURL(path), stamp.matches(url) else { return false }
        let kind = FileKind(extension: url.pathExtension)
        do {
            let annotation = try ItemAttributes.strictAnnotation(at: url.path, kind: kind)
            let thumbnail = try ItemAttributes.strictThumbnail(at: url.path, video: kind == .video, image: kind == .image)
            return annotation?.isEmpty != false && thumbnail == nil && stamp.matches(url)
        } catch { return false }
    }

    /// Coordinate the confirmed batch with Files. Examine directory names once per
    /// affected ancestor under that coordination, not once per file and not across
    /// the whole library. Per-file/keeper revision guards run at the actual rename.
    public func moveDuplicateCopies(_ paths: [String], expected: [String: PublicFileRevision],
                                    keeping: [String: (path: String, revision: PublicFileRevision)],
                                    progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> DuplicateTrashReceipt {
        let selection = Set(paths.map(Self.fileSystemKey))
        guard expected.count == selection.count, keeping.keys.allSatisfy({ expected[$0] != nil }),
              keeping.values.allSatisfy({ !selection.contains(Self.fileSystemKey($0.path)) }) else { throw FMError.conflict }
        func move() -> DuplicateTrashReceipt {
            var receipt = DuplicateTrashReceipt(), cache: [String: Bool] = [:]
            func checkPackage(_ path: String) throws {
                var parent = Self.parent(of: path)
                while true {
                    let key = Self.fileSystemKey(parent), hasManifest: Bool
                    if let known = cache[key] { hasManifest = known }
                    else {
                        let url = parent.isEmpty ? root : try PathPolicy.child(parent, of: root)
                        // A missing/unreadable directory cannot certify that removal is safe.
                        hasManifest = try FileManager.default.contentsOfDirectory(atPath: url.path).contains(where: DuplicatePackages.isManifest)
                        cache[key] = hasManifest
                    }
                    if hasManifest { throw FMError.unsupported("This file belongs to a playlist folder. Its components were not moved.") }
                    if parent.isEmpty { break }
                    parent = Self.parent(of: parent)
                }
            }
            for (index, path) in paths.enumerated() {
                if Task.isCancelled { break }
                do {
                    guard let revision = expected[path], revision.observation != nil,
                          let url = try? fileURL(path), revision.matches(url) else { throw FMError.conflict }
                    try checkPackage(path)
                    if let keeper = keeping[path] {
                        guard keeper.revision.observation != nil else { throw FMError.conflict }
                        try checkPackage(keeper.path)
                    }
                    guard let id = try moveToTrash([path], expected: expected, keeping: keeping).first else { throw FMError.conflict }
                    receipt.moved[path] = id
                } catch is CancellationError { break }
                catch {
                    if let e = error as? FMError, e == .conflict || e == .invalidPath {
                        receipt.failures[path] = "The file or the identical copy you kept moved or changed. Scan it again."
                    } else { receipt.failures[path] = error.localizedDescription }
                }
                if index & 15 == 0 || index == paths.count - 1 { progress(index + 1, paths.count) }
            }
            return receipt
        }
        #if canImport(Darwin)
        let coordinator = NSFileCoordinator()
        guard let directoryID = PublicFileIdentity.read(root) else { throw FMError.conflict }
        var error: NSError?, result: DuplicateTrashReceipt?
        coordinator.coordinate(writingItemAt: root, options: [], error: &error) { url in
            // URL equality is sensitive to a directory's trailing slash; root identity
            // accepts that harmless spelling difference but rejects a substituted root.
            if PublicFileIdentity.read(url) == directoryID, PublicFileIdentity.read(self.root) == directoryID { result = move() }
        }
        if let result { return result }
        if let error { throw error }
        throw FMError.conflict
        #else
        return move()
        #endif
    }
}
