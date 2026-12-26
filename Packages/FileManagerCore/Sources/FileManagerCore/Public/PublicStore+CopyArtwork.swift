import Foundation

extension PublicStore {
    private struct CopyRoot: Sendable {
        let path: String; let destination: String; let original: URL; let staged: URL; let folder: Bool
    }
    private struct ReferenceTarget: Sendable { let index: Int; let suffix: String; let identity: PublicFileIdentity }
    private struct CopiedFolder: Sendable { let index: Int; let suffix: String; let staged: URL }
    private struct CoverFix: Sendable { let folder: CopiedFolder; let annotation: ItemAnnotation; let target: ReferenceTarget }

    /// Only batches containing a folder need relational metadata fixups. All
    /// copy/scan work is outside the actor. Original files are never modified.
    nonisolated func copyWithArtwork(_ jobs: [(String, String)]) async throws -> [String] {
        try await copyArtworkPublications(jobs).map(\.path)
    }
    nonisolated func copyArtworkPublications(_ jobs: [(String, String)], expected: [String: PublicFileIdentity] = [:]) async throws -> [PublicPublication] {
        let fm = FileManager.default
        var roots: [CopyRoot] = []
        defer { for root in roots { try? fm.removeItem(at: root.staged) } }
        for (path, destination) in jobs {
            try Task.checkCancellation()
            let source = try fileURL(path), target = destination.isEmpty ? root : try fileURL(destination)
            let src = Self.fileSystemKey(path), dst = Self.fileSystemKey(destination)
            guard src != dst, !dst.hasPrefix(src + "/"), Self.isDirectory(target) else { throw FMError.invalidPath }
            guard let initial = PublicFileIdentity.read(source), expected[path] == nil || expected[path] == initial else { throw FMError.conflict }
            let isFolder = Self.isDirectory(source)
            guard isFolder || Self.isRegularFile(source) else { throw FMError.invalidPath }
            let stage = try StagingArea.freshURL()
            roots.append(CopyRoot(path: path, destination: destination, original: source, staged: stage, folder: isFolder))
            try await BackgroundWork.run { try FileManager.default.copyItem(at: source, to: stage) }
            guard PublicFileIdentity.read(source) == initial else { throw FMError.conflict }
        }
        let fixes = try plannedCoverFixes(roots)
        try Task.checkCancellation()
        return try await publishArtworkCopies(roots, fixes: fixes)
    }

    private nonisolated func plannedCoverFixes(_ roots: [CopyRoot]) throws -> [CoverFix] {
        var pending: [(CopiedFolder, ItemAnnotation, PlaylistReference)] = []
        func inspect(_ folder: CopiedFolder) {
            // Unknown/unreadable metadata was copied verbatim. Do not rewrite it.
            guard let note = try? ItemAttributes.strictAnnotation(at: folder.staged.path, kind: .folder),
                  let cover = note.folderArtwork, cover.source.path != nil else { return }
            pending.append((folder, note, cover.source))
        }
        for (index, item) in roots.enumerated() where item.folder {
            inspect(.init(index: index, suffix: "", staged: item.staged))
            guard let e = FileManager.default.enumerator(atPath: item.staged.path) else { continue }
            for case let relative as String in e {
                try Task.checkCancellation()
                let type = e.fileAttributes?[.type] as? FileAttributeType
                if (relative as NSString).lastPathComponent.hasPrefix(".") || type == .typeSymbolicLink { e.skipDescendants(); continue }
                if type == .typeDirectory { inspect(.init(index: index, suffix: relative, staged: item.staged.appendingPathComponent(relative))) }
            }
        }
        guard !pending.isEmpty else { return [] }
        // Look up a selected root by path components, not a scan across all
        // selected files per folder. Target paths can refer to separately selected siblings.
        let indices = Dictionary(roots.enumerated().map { (Self.fileSystemKey($0.element.path), $0.offset) }, uniquingKeysWith: { first, _ in first })
        func target(_ path: String, expected: PublicFileIdentity?) -> ReferenceTarget? {
            var prefix = path, tail: [String] = []
            while !prefix.isEmpty {
                if let i = indices[Self.fileSystemKey(prefix)] {
                    let suffix = tail.reversed().joined(separator: "/"), item = roots[i]
                    let original = suffix.isEmpty ? item.original : try? PathPolicy.child(suffix, of: item.original)
                    let staged = suffix.isEmpty ? item.staged : try? PathPolicy.child(suffix, of: item.staged)
                    guard let original, let staged, Self.isRegularFile(original), Self.isRegularFile(staged),
                          [.image, .video].contains(FileKind(extension: (path as NSString).pathExtension)),
                          let old = PublicFileIdentity.read(original), expected == nil || old == expected,
                          let new = PublicFileIdentity.read(staged) else { return nil }
                    return ReferenceTarget(index: i, suffix: suffix, identity: new)
                }
                tail.append((prefix as NSString).lastPathComponent); prefix = Self.parent(of: prefix)
            }
            return nil
        }
        var fixes: [CoverFix] = [], unresolved: [PublicFileIdentity: [(CopiedFolder, ItemAnnotation)]] = [:]
        for (folder, note, reference) in pending {
            guard let path = reference.path else { continue }
            if let found = target(path, expected: reference.identity) { fixes.append(.init(folder: folder, annotation: note, target: found)) }
            else if let id = reference.identity, (try? fileURL(path)).flatMap(PublicFileIdentity.read) != id {
                unresolved[id, default: []].append((folder, note))
            }
        }
        // A Files.app rename may have left a stale path. Only then walk the
        // SELECTED tree for the identities that matter; never scan the whole library.
        func discover(_ url: URL, path: String) {
            guard [.image, .video].contains(FileKind(extension: url.pathExtension)), let id = PublicFileIdentity.read(url),
                  let notes = unresolved[id], let found = target(path, expected: id) else { return }
            unresolved.removeValue(forKey: id)
            for (folder, note) in notes { fixes.append(.init(folder: folder, annotation: note, target: found)) }
        }
        for item in roots where !unresolved.isEmpty {
            if !item.folder { discover(item.original, path: item.path); continue }
            guard let e = FileManager.default.enumerator(atPath: item.original.path) else { continue }
            for case let relative as String in e {
                try Task.checkCancellation()
                let type = e.fileAttributes?[.type] as? FileAttributeType
                if (relative as NSString).lastPathComponent.hasPrefix(".") || type == .typeSymbolicLink { e.skipDescendants(); continue }
                if type == .typeRegular { discover(item.original.appendingPathComponent(relative), path: Self.join(item.path, relative)) }
                if unresolved.isEmpty { break }
            }
        }
        return fixes
    }

    /// A replacement already has a final name. For a copied public directory,
    /// remap internal targets to the staged objects’ identities before the
    /// atomic exchange. No write touches the originals or unrelated covers.
    nonisolated func prepareReplacementArtwork(from original: URL, staged: URL, to destination: String) throws {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let components = original.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard components.count > base.count, components.map(Self.fileSystemKey).starts(with: base.map(Self.fileSystemKey)) else { return }
        let path = components.dropFirst(base.count).joined(separator: "/")
        guard (try? fileURL(path)) != nil else { return }
        let item = CopyRoot(path: path, destination: destination, original: original, staged: staged, folder: true)
        for fix in try plannedCoverFixes([item]) {
            try Task.checkCancellation()
            try applyCopyArtwork(fix, base: destination, to: fix.folder.staged)
        }
    }
    private nonisolated func applyCopyArtwork(_ fix: CoverFix, base: String, to folder: URL) throws {
        var note = fix.annotation
        guard var cover = note.folderArtwork else { return }
        cover.source = PlaylistReference(path: fix.target.suffix.isEmpty ? base : Self.join(base, fix.target.suffix), identity: fix.target.identity)
        note.folderArtwork = cover
        try ItemAttributes.set(ItemAttributes.annotation, note.encoded(privateMode: false, kind: .folder), at: folder.path)
        try FileSystemSupport.synchronizeItemMetadata(folder)
    }

    /// Assign final collision-resolved names together. Write only deliberately
    /// changed cover xattrs, on staged copies, before their folders become visible.
    private func publishArtworkCopies(_ roots: [CopyRoot], fixes: [CoverFix]) throws -> [PublicPublication] {
        var paths: [String] = [], reserved: Set<String> = [], parents = Set<URL>()
        for item in roots {
            let directory = item.destination.isEmpty ? root : try fileURL(item.destination)
            guard Self.isDirectory(directory) else { throw FMError.invalidPath }
            let name = try FileNaming.unique(FileNaming.accepted(item.original.lastPathComponent), folder: item.folder,
                style: Self.parent(of: item.path) == item.destination ? .copy : .number) {
                reserved.contains(Self.fileSystemKey(Self.join(item.destination, $0))) || FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
            let path = Self.join(item.destination, name)
            reserved.insert(Self.fileSystemKey(path)); paths.append(path); parents.insert(directory)
        }
        let receipts = try Swift.zip(roots, paths).map { item, path in
            guard let identity = PublicFileIdentity.read(item.staged) else { throw FMError.conflict }
            return PublicPublication(path: path, identity: identity)
        }
        let order = roots.indices.filter { !roots[$0].folder } + roots.indices.filter { roots[$0].folder }
        let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var deferred: [CoverFix] = []
        for fix in fixes {
            try Task.checkCancellation()
            if (ranks[fix.target.index] ?? 0) > (ranks[fix.folder.index] ?? 0) {
                // Across two directories there is no atomic multi-root rename.
                // Keep the original reference if an interruption prevents the
                // later sibling from being published. Update it after both exist.
                deferred.append(fix)
            } else { try applyCopyArtwork(fix, base: paths[fix.target.index], to: fix.folder.staged) }
        }
        try Task.checkCancellation()
        do {
            for i in order {
                let destination = try fileURL(paths[i])
                try FileSystemSupport.renameExclusively(roots[i].staged, to: destination)
                parents.insert(roots[i].staged.deletingLastPathComponent())
            }
            for fix in deferred {
                let ownerRoot = paths[fix.folder.index], targetRoot = paths[fix.target.index]
                let folder = try fileURL(fix.folder.suffix.isEmpty ? ownerRoot : Self.join(ownerRoot, fix.folder.suffix))
                let target = try fileURL(fix.target.suffix.isEmpty ? targetRoot : Self.join(targetRoot, fix.target.suffix))
                guard PublicFileIdentity.read(target) == fix.target.identity,
                      try ItemAttributes.strictAnnotation(at: folder.path, kind: .folder) == fix.annotation else { continue }
                try applyCopyArtwork(fix, base: paths[fix.target.index], to: folder)
            }
        } catch {
            // Earlier selected roots may already be visible. Do not remove a
            // user-modifiable copy or defer durability to a subsequent launch.
            for directory in parents { try? FileSystemSupport.synchronizeDirectory(directory) }
            throw error
        }
        for directory in parents { try FileSystemSupport.synchronizeDirectory(directory) }
        return receipts
    }
}
